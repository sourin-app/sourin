// Compact configurations use the POST variant.
// Object configurations keep the original GET protocol in app_get.rs.
use super::*;
use super::super::http_context::bounded_response_text;

// Compact configurations have no device field. Use a per-process, per-site
// guest label instead of forwarding a shared identifier or a hardware ID.
fn compact_guest_id(site: &str) -> String {
    use std::collections::hash_map::RandomState;
    use std::hash::BuildHasher;
    static SESSION: std::sync::OnceLock<RandomState> = std::sync::OnceLock::new();
    let session = SESSION.get_or_init(RandomState::new);
    format!("{:016x}{:016x}", session.hash_one((site, 0)), session.hash_one((site, 1)))
}

pub(super) fn parse_config(ext: &str) -> Result<Option<Cfg>, String> {
    let text = serde_json::from_str::<String>(ext).unwrap_or_else(|_| ext.trim().to_string());
    if !(text.starts_with("http://") || text.starts_with("https://")) { return Ok(None); }
    let parts: Vec<_> = text.split('|').collect();
    if !(2..=4).contains(&parts.len()) {
        return Err("AppGet 配置应为地址|密钥，可附加版本和 Token".into());
    }
    let site = parts[0].trim();
    let url = reqwest::Url::parse(site).map_err(|_| "AppGet 地址无效")?;
    if url.host_str().is_none() || !url.username().is_empty() || url.password().is_some() {
        return Err("AppGet 地址无效".into());
    }
    let cfg = Cfg { site: site.into(), data_key: parts[1].into(), data_iv: parts[1].into(),
        device_id: compact_guest_id(site),
        version: parts.get(2).copied().unwrap_or_default().into(),
        token: parts.get(3).copied().unwrap_or_default().into(),
        ua: "okhttp/3.14.9".into(), compact: true };
    validate_key(&cfg)?;
    Ok(Some(cfg))
}

pub(super) fn validate_key(cfg: &Cfg) -> Result<(), String> {
    if cfg.data_iv.len() != 16 { return Err("dataIv 必须是 16 字节；紧凑配置的密钥同时作为 IV".into()); }
    if !matches!(cfg.data_key.len(), 16 | 24 | 32) { return Err("dataKey 必须是 16/24/32 字节".into()); }
    Ok(())
}

fn encrypt(plain: &str, cfg: &Cfg) -> Result<String, String> {
    use aes::cipher::{block_padding::Pkcs7, BlockEncryptMut, KeyIvInit};
    // Unlike App99, this wire format does not prepend the IV to the ciphertext.
    let mut bytes = vec![0; plain.len() + 16];
    bytes[..plain.len()].copy_from_slice(plain.as_bytes());
    let cipher = cbc::Encryptor::<aes::Aes128>::new_from_slices(cfg.data_key.as_bytes(), cfg.data_iv.as_bytes())
        .map_err(|_| "parse: AppGet AES 参数无效")?
        .encrypt_padded_mut::<Pkcs7>(&mut bytes, plain.len())
        .map_err(|_| "parse: AppGet 请求加密失败")?;
    Ok(b64_encode(cipher))
}

pub(super) fn detail(mut data: Value, id: &str, cfg: &Cfg) -> Result<CspDetail, String> {
    if let Some(lines) = data.get_mut("vod_play_list").and_then(Value::as_array_mut) {
        for line in lines {
            let parse = line["player_info"]["parse"].as_str().unwrap_or_default().to_string();
            if let Some(episodes) = line.get_mut("urls").and_then(Value::as_array_mut) {
                for episode in episodes {
                    let endpoint = episode["parse_api_url"].as_str().unwrap_or_default();
                    let url = if endpoint.starts_with("http://") || endpoint.starts_with("https://") {
                        endpoint.to_string()
                    } else {
                        let Some(raw) = episode["url"].as_str().filter(|url| !url.trim().is_empty()) else {
                            continue;
                        };
                        let token = episode["token"].as_str().unwrap_or_default();
                        reqwest::Url::parse("http://unused.invalid").unwrap().query_pairs_mut()
                            .append_pair("parse_api", &parse).append_pair("url", &encrypt(raw, cfg)?)
                            .append_pair("token", token).finish().query().unwrap().to_string()
                    };
                    episode["url"] = Value::String(url);
                }
            }
        }
    }
    detail_of(&data, id).map_err(|error| format!("parse: {error}"))
}

impl AppGet {
    pub(super) async fn config(&self, ext: &str) -> Result<Cfg, String> {
        let mut cfg = Cfg::parse(ext).map_err(|error| format!("parse: {error}"))?;
        if cfg.compact {
            self.client.check_url(&cfg.site).map_err(|error| format!("parse: {error}"))?;
            let url = reqwest::Url::parse(&cfg.site).map_err(|_| "parse: AppGet 地址无效")?;
            if !url.path().trim_matches('/').is_empty() {
                let response = self.client.client()?.get(url).send().await
                    .map_err(|error| format!("network: AppGet 地址文件请求失败：{}", error.without_url()))?;
                if !response.status().is_success() {
                    return Err(format!("network: AppGet 地址文件返回 HTTP {}", response.status()));
                }
                let text = bounded_response_text(response, 64 * 1024, "AppGet 地址文件").await?;
                // Dispatch responses list the preferred endpoint first.
                cfg.site = text.lines().next().unwrap_or_default().trim().to_string();
                self.client.check_url(&cfg.site).map_err(|error| format!("parse: {error}"))?;
            }
            cfg.site = cfg.site.trim_end_matches('/').to_string();
        }
        Ok(cfg)
    }

    pub(super) async fn compact_post(&self, cfg: &Cfg, path: &str, body: String, signed: bool) -> Result<Value, String> {
        let url = format!("{}{path}", cfg.site);
        self.client.check_url(&url).map_err(|error| format!("parse: {error}"))?;
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)
            .map_err(|_| "parse: 系统时间无效")?.as_secs().to_string();
        let mut request = self.client.client()?.post(url).body(body)
            .header("User-Agent", &cfg.ua).header("Connection", "Keep-Alive")
            .header("Content-Type", "application/x-www-form-urlencoded")
            .header("app-version-code", &cfg.version).header("app-ui-mode", "light")
            .header("app-user-device-id", &cfg.device_id).header("app-api-verify-time", &now);
        if signed {
            request = request.header("app-api-verify-sign", encrypt(&now, cfg)?);
        } else {
            request = request.header("app-user-token", &cfg.token);
        }
        let response = request.send().await
            .map_err(|error| format!("network: AppGet 请求失败：{}", error.without_url()))?;
        if !response.status().is_success() {
            return Err(format!("network: AppGet 返回 HTTP {}", response.status()));
        }
        let text = bounded_response_text(response, 2 * 1024 * 1024, "AppGet").await?;
        let value = serde_json::from_str(&text).map_err(|_| "parse: AppGet 响应不是合法 JSON")?;
        decode_body(&value, cfg, "AppGet").map_err(|_| "parse: AppGet 响应解密或结构校验失败".into())
    }

    async fn compact_json_url(&self, url: &str, nested: bool) -> Result<String, String> {
        self.client.check_url(url).map_err(|error| format!("parse: {error}"))?;
        let response = self.client.client()?.get(url).header("User-Agent", "okhttp/3.14.9").send().await
            .map_err(|error| format!("network: AppGet 解析请求失败：{}", error.without_url()))?;
        if !response.status().is_success() {
            return Err(format!("network: AppGet 解析接口返回 HTTP {}", response.status()));
        }
        let text = bounded_response_text(response, 2 * 1024 * 1024, "AppGet 解析").await?;
        let value: Value = serde_json::from_str(&text).map_err(|_| "parse: AppGet 解析响应不是合法 JSON")?;
        let value = if nested { &value["data"] } else { &value };
        value["url"].as_str().filter(|url| !url.is_empty()).map(str::to_string)
            .ok_or_else(|| "parse: AppGet 解析接口未返回媒体地址".into())
    }

    pub(super) async fn compact_play(&self, cfg: &Cfg, flag: &str, id: &str) -> Result<Vec<CspPlay>, String> {
        let resolved = self.compact_play_with_origin(cfg, flag, id).await?;
        Ok(resolved.into_iter().map(|(play, _)| play).collect())
    }

    pub(super) async fn compact_play_with_origin(
        &self,
        cfg: &Cfg,
        flag: &str,
        id: &str,
    ) -> Result<Vec<(CspPlay, crate::model::StreamOrigin)>, String> {
        let (_, line, _, payload) = split_ep_id(id).ok_or("parse: AppGet 取流需要完整选集")?;
        let (url, origin) = if payload.starts_with("http://") || payload.starts_with("https://") {
            if payload.contains("?url=") || payload.contains("?key=") {
                (self.compact_json_url(&payload, false).await?, crate::model::StreamOrigin::Parser)
            } else { (payload, crate::model::StreamOrigin::Source) }
        } else {
            let pairs: std::collections::HashMap<_, _> = reqwest::Url::parse(&format!("http://unused.invalid/?{payload}"))
                .map_err(|_| "parse: AppGet 选集参数无效")?.query_pairs().into_owned().collect();
            let parse = pairs.get("parse_api").ok_or("parse: AppGet 选集缺少解析参数")?;
            if parse.contains("?url=") || parse.contains("?key=") || parse.contains("html") {
                let cipher = pairs.get("url").ok_or("parse: AppGet 选集缺少地址")?;
                let plain = aes_cbc_decrypt(cipher, &cfg.data_key, &cfg.data_iv)?;
                let raw = String::from_utf8(plain).map_err(|_| "parse: AppGet 选集地址编码无效")?;
                let mut parser = reqwest::Url::parse(parse).map_err(|_| "parse: AppGet 解析接口地址无效")?;
                parser.query_pairs_mut().append_pair("url", &raw);
                (self.compact_json_url(parser.as_str(), true).await?, crate::model::StreamOrigin::Parser)
            } else {
                let data = self.compact_post(cfg, P_VOD_PARSE, payload, true).await?;
                let parsed = match &data["json"] {
                    Value::String(text) => serde_json::from_str::<Value>(text)
                        .map_err(|_| "parse: AppGet 解析结果不是合法 JSON")?,
                    Value::Object(_) => data["json"].clone(),
                    _ => data,
                };
                let resolved = parsed["url"].as_str().filter(|url| !url.is_empty()).ok_or("parse: AppGet 未返回媒体地址")?.to_string();
                (resolved, crate::model::StreamOrigin::Parser)
            }
        };
        self.client.check_url(&url).map_err(|error| format!("parse: {error}"))?;
        if needs_parse(&url) { return Err("parse: AppGet 返回了播放网页，未取得媒体地址".into()); }
        Ok(vec![(
            CspPlay { url, label: Some(if line.is_empty() { flag.into() } else { line }),
                headers: vec![("User-Agent".into(), cfg.ua.clone())] },
            origin,
        )])
    }
}

#[cfg(test)]
#[path = "app_get_compact_tests.rs"]
mod tests;

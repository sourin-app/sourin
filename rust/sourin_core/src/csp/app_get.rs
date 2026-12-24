// AppGet 的接口地址、响应解码参数和可选请求头由订阅配置提供。
// 对象配置使用 GET 目录接口；紧凑配置的请求与选集处理见 compact。
// 本适配器不提供宿主弹幕代理（appdanmu），播放地址保持上游原值。

use async_trait::async_trait;
use serde_json::Value;

use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};
use super::app99::{b64_decode, b64_encode};

#[path = "app_get_compact.rs"]
mod compact;

const P_VOD_PARSE: &str = "/api.php/getappapi.index/vodParse";
const P_INIT: &str = "/api.php/getappapi.index/initV119";
const P_FILTER: &str = "/api.php/getappapi.index/typeFilterVodList";
const P_SEARCH: &str = "/api.php/getappapi.index/searchList";
const P_DETAIL: &str = "/api.php/getappapi.index/vodDetail";

// ═══════════════════════════════════════════════════════════════════════
//  ext 解析
// ═══════════════════════════════════════════════════════════════════════

/// 对象配置与紧凑配置共用的请求参数。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Cfg {
    pub site: String,
    pub data_key: String,
    pub data_iv: String,
    pub device_id: String,
    pub version: String,
    pub ua: String,
    pub token: String,
    pub compact: bool,
}

/// 从 ext 文本里取 `key` 的值（对象/字符串两种形态都认；剥引号）
pub fn key_of(ext: &str, key: &str) -> Option<String> {
    let t = ext.trim();
    if t.is_empty() {
        return None;
    }
    if let Ok(Value::Object(object)) = serde_json::from_str::<Value>(t) {
        return object.get(key).and_then(|value| match value {
            Value::String(text) => Some(text.trim().to_string()),
            Value::Number(number) => Some(number.to_string()),
            _ => None,
        }).filter(|text| !text.is_empty());
    }
    // 兼容对象片段中的带引号键。
    let pat = format!("\"{key}\"");
    if let Some(pos) = t.find(&pat) {
        let after = t[pos + pat.len()..].trim_start();
        if let Some(rest) = after.strip_prefix(':') {
            let rest = rest.trim_start();
            if let Some(r) = rest.strip_prefix('"') {
                if let Some(end) = r.find('"') {
                    let v = r[..end].trim();
                    if !v.is_empty() {
                        return Some(v.to_string());
                    }
                }
            } else {
                let v = rest
                    .split([',', '}', '\n'])
                    .next()
                    .unwrap_or("")
                    .trim()
                    .trim_matches('"');
                if !v.is_empty() {
                    return Some(v.to_string());
                }
            }
        }
    }
    // 兼容裸键值字符串。
    for seg in t.split(['&', '?', ',', '{', '}']) {
        let s = seg.trim().trim_matches('"');
        if let Some(rest) = s.strip_prefix(key) {
            if let Some(v) = rest.strip_prefix('=').or_else(|| rest.strip_prefix(':')) {
                let v = v.trim().trim_matches('"').trim();
                if !v.is_empty() {
                    return Some(v.to_string());
                }
            }
        }
    }
    None
}

impl Cfg {
    /// 对象配置必须提供接口地址、dataKey 和 dataIv，缺失时在请求前报错。
    pub fn parse(ext: &str) -> Result<Self, String> {
        if let Some(cfg) = compact::parse_config(ext)? { return Ok(cfg); }
        let site = key_of(ext, "url")
            .or_else(|| key_of(ext, "site"))
            .map(|s| s.trim_end_matches('/').to_string())
            .filter(|s| !s.is_empty())
            .ok_or_else(|| "缺少接口地址，请检查订阅配置".to_string())?;
        super::shared::configured_endpoint(&site)?;
        let data_key = key_of(ext, "dataKey").ok_or_else(|| {
            "ext 里缺 dataKey（本站响应体是 AES/CBC 密文，缺密钥无法解）".to_string()
        })?;
        let data_iv = key_of(ext, "dataIv")
            .ok_or_else(|| "ext 里缺 dataIv（AES/CBC 需要 IV）".to_string())?;
        Ok(Self {
            site,
            data_key,
            data_iv,
            device_id: key_of(ext, "deviceId").unwrap_or_default(),
            version: key_of(ext, "version").unwrap_or_default(),
            ua: key_of(ext, "ua").unwrap_or_else(|| "okhttp/3.14.9".to_string()),
            token: key_of(ext, "token").unwrap_or_default(),
            compact: false,
        })
    }
}

// ═══════════════════════════════════════════════════════════════════════
//  解码（纯函数，全部可离线测）
// ═══════════════════════════════════════════════════════════════════════

/// AES-CBC 使用 UTF-8 字节，密钥长度为 16/24/32 字节，IV 为 16 字节。
pub fn aes_cbc_decrypt(b64: &str, key: &str, iv: &str) -> Result<Vec<u8>, String> {
    use aes::cipher::{block_padding::Pkcs7, BlockDecryptMut, KeyIvInit};
    use cbc::Decryptor;
    let raw = b64_decode(b64.trim())?;
    if raw.is_empty() {
        return Err("密文解码后是空（响应 data 不是有效 Base64？）".to_string());
    }
    if raw.len() % 16 != 0 {
        return Err(format!(
            "密文长度 {} 不是 16 的整数倍（AES/CBC 需要块对齐）",
            raw.len()
        ));
    }
    let kb = key.as_bytes();
    let ivb = iv.as_bytes();
    if ivb.len() != 16 {
        return Err(format!("dataIv 必须是 16 字节（实际 {} 字节）", ivb.len()));
    }
    // 当前依赖未启用 alloc，使用原位解密。
    let mut buf = raw;
    let pt = match kb.len() {
        16 => Decryptor::<aes::Aes128>::new_from_slices(kb, ivb)
            .map_err(|e| format!("AES-128 初始化失败：{e}"))?
            .decrypt_padded_mut::<Pkcs7>(&mut buf)
            .map_err(|_| "AES-128-CBC 解密失败（密钥/IV 不对，或响应不是 AES/CBC 密文）".to_string())?
            .to_vec(),
        24 => Decryptor::<aes::Aes192>::new_from_slices(kb, ivb)
            .map_err(|e| format!("AES-192 初始化失败：{e}"))?
            .decrypt_padded_mut::<Pkcs7>(&mut buf)
            .map_err(|_| "AES-192-CBC 解密失败".to_string())?
            .to_vec(),
        32 => Decryptor::<aes::Aes256>::new_from_slices(kb, ivb)
            .map_err(|e| format!("AES-256 初始化失败：{e}"))?
            .decrypt_padded_mut::<Pkcs7>(&mut buf)
            .map_err(|_| "AES-256-CBC 解密失败".to_string())?
            .to_vec(),
        n => return Err(format!("dataKey 必须是 16/24/32 字节（实际 {n} 字节）")),
    };
    Ok(pt)
}

/// data 可以是明文对象，也可以是以 Base64 编码的 AES-CBC 密文。
pub fn decode_body(v: &Value, cfg: &Cfg, what: &str) -> Result<Value, String> {
    match v.get("code").and_then(|c| c.as_i64()) {
        Some(1) => {}
        Some(c) => {
            let msg = v.get("msg").and_then(|m| m.as_str()).unwrap_or("").trim();
            return Err(if msg.is_empty() {
                format!("上游 {what} 返回 code={c}")
            } else {
                format!("上游 {what} 返回 code={c}（{msg}）")
            });
        }
        None => {
            return Err(format!(
                "上游 {what} 响应里没有 code 字段（可能被拦或改协议了）"
            ))
        }
    }
    let d = v
        .get("data")
        .ok_or_else(|| format!("上游 {what} 响应里没有 data"))?;
    if let Some(obj) = d.as_object() {
        return Ok(Value::Object(obj.clone()));
    }
    let s = d
        .as_str()
        .ok_or_else(|| format!("上游 {what} 的 data 既不是对象也不是字符串"))?;
    if s.trim().is_empty() {
        // ★ 空串**不当成功**（那会变成"解密出空"⇒ 上层拿到 0 条却不知道原因）
        return Err(format!("上游 {what} 的 data 是空串（解密不出内容）"));
    }
    let pt = aes_cbc_decrypt(s, &cfg.data_key, &cfg.data_iv)
        .map_err(|e| format!("上游 {what} 的 data 解密失败：{e}"))?;
    let txt = String::from_utf8_lossy(&pt).to_string();
    serde_json::from_str(&txt)
        .map_err(|_| format!("上游 {what} 解密后不是合法 JSON"))
}

/// `type_list[]` → 分类；显式空数组是当前空目录，非空但无法解析仍报错。
pub fn cats_of(d: &Value) -> Result<Vec<CspCategory>, String> {
    let arr = d
        .get("type_list")
        .and_then(|x| x.as_array())
        .ok_or_else(|| {
            format!(
                "首页 data 里没有 type_list（实际键：{:?}）",
                d.as_object()
                    .map(|o| o.keys().take(10).cloned().collect::<Vec<_>>())
                    .unwrap_or_default()
            )
        })?;
    // 排除不提供常规视频列表的分类。
    let skip = ["正版QQ群", "伦理", "福利", "小影院"];
    let out: Vec<CspCategory> = arr
        .iter()
        .filter_map(|o| {
            let id = o.get("type_id").map(|x| x.to_string().trim_matches('"').to_string())?;
            let name = o.get("type_name").and_then(|x| x.as_str())?.trim().to_string();
            if id.is_empty() || name.is_empty() || skip.contains(&name.as_str()) {
                return None;
            }
            Some(CspCategory { id, name })
        })
        .collect();
    if out.is_empty() && !arr.is_empty() {
        return Err(format!(
            "首页 type_list 解析出 0 个可用分类（type_list 有 {} 项）",
            arr.len()
        ));
    }
    Ok(out)
}

fn filter_label(key: &str) -> Option<&'static str> {
    match key {
        "class" => Some("类型"), "area" => Some("地区"), "lang" => Some("语言"),
        "year" => Some("年份"), "sort" => Some("排序"), _ => None,
    }
}

/// Names, dimension order and choices come from initV119, not a local year/region list.
fn source_filters(category: &Value) -> Result<Vec<crate::model::CategoryFilter>, String> {
    use crate::model::{CategoryFilter, CategoryFilterOption};
    let groups = match category.get("filter_type_list") {
        None | Some(Value::Null) => return Ok(Vec::new()),
        Some(value) => value.as_array().ok_or("filter_type_list 必须为数组")?,
    };
    let mut result = Vec::new();
    let mut keys = std::collections::HashSet::new();
    for group in groups {
        let key = group.get("name").and_then(Value::as_str).ok_or("筛选维度缺少 name")?;
        let Some(label) = filter_label(key) else { continue; };
        let values = group.get("list").and_then(Value::as_array).ok_or("筛选维度 list 必须为数组")?;
        if !keys.insert(key) { continue; }
        let mut seen = std::collections::HashSet::new();
        let mut options = Vec::new();
        for value in values {
            let value = value.as_str().ok_or("筛选选项必须为字符串")?;
            if !value.trim().is_empty() && seen.insert(value) {
                options.push(CategoryFilterOption { label: value.into(), value: value.into() });
            }
        }
        if !options.is_empty() {
            result.push(CategoryFilter { key: key.into(), name: label.into(), options, default: None });
        }
    }
    Ok(result)
}

fn categories_with_filters(d: &Value) -> Result<Vec<crate::model::Category>, String> {
    let categories = cats_of(d)?;
    let rows = d["type_list"].as_array().expect("cats_of validated the directory");
    categories.into_iter().map(|category| {
        let row = rows.iter().find(|row| row.get("type_id").is_some_and(|id|
            id.to_string().trim_matches('"') == category.id)).expect("category came from this directory");
        Ok(crate::model::Category {
            id: category.id, name: category.name, children: Vec::new(), filters: source_filters(row)?,
        })
    }).collect()
}

/// `recommend_list[]` / `search_list[]` → 条目；显式空数组是正常的零结果。
pub fn items_of(d: &Value, key: &str, what: &str) -> Result<Vec<CspItem>, String> {
    let arr = d.get(key).and_then(|x| x.as_array()).ok_or_else(|| {
        format!(
            "上游 {what} 的 data 里没有 {key}（实际键：{:?}）",
            d.as_object()
                .map(|o| o.keys().take(10).cloned().collect::<Vec<_>>())
                .unwrap_or_default()
        )
    })?;
    let out: Vec<CspItem> = arr
        .iter()
        .filter_map(|o| {
            let id = o.get("vod_id").map(|x| x.to_string().trim_matches('"').to_string())?;
            let title = o.get("vod_name").and_then(|x| x.as_str())?.trim().to_string();
            if id.is_empty() || title.is_empty() {
                return None;
            }
            Some(CspItem {
                id,
                title,
                cover: o
                    .get("vod_pic")
                    .and_then(|x| x.as_str())
                    .filter(|s| !s.trim().is_empty())
                    .map(|s| s.trim().to_string()),
                subtitle: o
                    .get("vod_remarks")
                    .and_then(|x| x.as_str())
                    .filter(|s| !s.trim().is_empty())
                    .map(|s| s.trim().to_string()),
            })
        })
        .collect();
    if out.is_empty() && !arr.is_empty() {
        return Err(format!(
            "上游 {what} 的 {key} 解析出 0 条（{key} 有 {} 项）",
            arr.len()
        ));
    }
    Ok(out)
}

/// 详情从 vod 取元数据，从 vod_play_list 的 player_info.show 和 urls 取线路与选集。
pub fn detail_of(d: &Value, id: &str) -> Result<CspDetail, String> {
    let vod = d
        .get("vod")
        .and_then(|x| x.as_object())
        .ok_or_else(|| "详情 data 里没有 vod 对象".to_string())?;
    let title = vod
        .get("vod_name")
        .and_then(|x| x.as_str())
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(id)
        .trim()
        .to_string();
    let lines = play_lines_of(d);
    if lines.is_empty() {
        return Err(format!(
            "上游详情 {id} 的 vod_play_list 解析出 0 集（键名或结构可能变了）"
        ));
    }
    let mut eps = Vec::new();
    for (flag, list) in &lines {
        for (i, (name, url)) in list.iter().enumerate() {
            let ep_name = if name.trim().is_empty() {
                format!("第{}集", i + 1)
            } else {
                name.clone()
            };
            /*
             * 集 id 编码 `{vodId}@{flag}|{idx}|{url}`：
             * 详情里给的地址可能带时效，取流端**有时**要再走一次 `vodParse`，
             * 所以两条信息都带上（`play()` 见机行事）。
             */
            eps.push(CspEpisode {
                id: format!("{id}@{flag}|{i}|{url}"),
                title: ep_name,
                flag: flag.clone(),
            });
        }
    }
    Ok(CspDetail {
        id: id.to_string(),
        title,
        cover: vod.get("vod_pic").and_then(|x| x.as_str()).map(String::from),
        description: vod
            .get("vod_content")
            .or_else(|| vod.get("vod_blurb"))
            .and_then(|x| x.as_str())
            .filter(|s| !s.trim().is_empty())
            .map(|s| s.trim().to_string()),
        episodes: eps,
    })
}

/// `vod_play_list[]` → `[(线路名, [(集名, 地址)])]`
///
/// 线路名 = `player_info.show`；集在 `urls[]`（`name` / `url`）
pub fn play_lines_of(d: &Value) -> Vec<(String, Vec<(String, String)>)> {
    let mut out = Vec::new();
    let Some(arr) = d.get("vod_play_list").and_then(|x| x.as_array()) else {
        return out;
    };
    for (li, line) in arr.iter().enumerate() {
        let flag = line
            .get("player_info")
            .and_then(|p| p.get("show"))
            .and_then(|x| x.as_str())
            .filter(|s| !s.trim().is_empty())
            .map(|s| s.trim().to_string())
            .unwrap_or_else(|| format!("线路{}", li + 1));
        let mut eps = Vec::new();
        if let Some(urls) = line.get("urls").and_then(|x| x.as_array()) {
            for (i, u) in urls.iter().enumerate() {
                let url = u
                    .get("url")
                    .and_then(|x| x.as_str())
                    .map(|s| s.trim().to_string())
                    .unwrap_or_default();
                if url.is_empty() {
                    continue;
                }
                let name = u
                    .get("name")
                    .and_then(|x| x.as_str())
                    .filter(|s| !s.trim().is_empty())
                    .map(|s| s.trim().to_string())
                    .unwrap_or_else(|| format!("第{}集", i + 1));
                eps.push((name, url));
            }
        }
        if !eps.is_empty() {
            out.push((flag, eps));
        }
    }
    out
}

/// 仅以路径的网页后缀提示解析，不根据站点、查询参数或片段推断动态接口的类型。
pub fn needs_parse(url: &str) -> bool {
    let raw = url.trim();
    let parsed = reqwest::Url::parse(raw);
    let path = match &parsed {
        Ok(url) => url.path(),
        Err(_) => raw.split(['?', '#']).next().unwrap_or_default(),
    };
    let path = path.to_ascii_lowercase();
    path.ends_with(".html") || path.ends_with(".htm") || path.ends_with(".shtml")
}

/// 给 `label` 加上"需 parse"的说明（若需要）
pub fn label_with_parse_hint(label: &str, url: &str) -> String {
    if needs_parse(url) {
        if label.is_empty() {
            "需 parse（第三方播放页）".to_string()
        } else {
            format!("{label}（需 parse）")
        }
    } else if label.is_empty() {
        "默认".to_string()
    } else {
        label.to_string()
    }
}

/// 拆集 id（`{vodId}@{flag}|{idx}|{url}`）；url 里可能含 `|` ⇒ 只用前两个分隔
pub fn split_ep_id(ep: &str) -> Option<(String, String, usize, String)> {
    let (vid, rest) = ep.split_once('@')?;
    let mut it = rest.splitn(3, '|');
    let flag = it.next()?.to_string();
    let idx: usize = it.next()?.parse().ok()?;
    let url = it.next().unwrap_or("").to_string();
    if vid.is_empty() {
        return None;
    }
    Some((vid.to_string(), flag, idx, url))
}

/// 从取流响应里取第一个真地址（`vodParse` 的常见形态）
pub fn parse_url_of(v: &Value) -> Result<String, String> {
    let d = v
        .get("data")
        .ok_or_else(|| "取流响应里没有 data".to_string())?;
    // 形态 A：data 直接是地址字符串
    if let Some(s) = d.as_str() {
        if s.starts_with("http") {
            return Ok(s.to_string());
        }
        // 形态 B：data 里是 `{"url":"…"}` 的 JSON 文本
        if s.trim_start().starts_with('{') {
            if let Ok(j) = serde_json::from_str::<Value>(s) {
                if let Some(u) = j.get("url").and_then(|x| x.as_str()).filter(|u| !u.is_empty()) {
                    return Ok(u.to_string());
                }
            }
        }
    }
    // 形态 C：data 对象里有 url
    if let Some(u) = d.get("url").and_then(|x| x.as_str()).filter(|u| !u.is_empty()) {
        return Ok(u.to_string());
    }
    if let Some(a) = d.get("urls").and_then(|x| x.as_array()) {
        if let Some(u) = a
            .iter()
            .find_map(|o| o.get("url").and_then(|x| x.as_str()))
            .filter(|u| !u.is_empty())
        {
            return Ok(u.to_string());
        }
    }
    Err("取流响应里找不到可用地址（data 形态变了或该集无源）".to_string())
}

// ═══════════════════════════════════════════════════════════════════════
//  站点实现
// ═══════════════════════════════════════════════════════════════════════

pub struct AppGet {
    client: super::http_context::CspHttpContext,
}

impl AppGet {
    pub const CLASS: &'static str = "AppGet";

    pub fn new() -> Self {
        let client = super::http_context::CspHttpContext::new(|| reqwest::Client::builder()
            // Unbound sites remain direct; the context applies the current app policy.
            .no_proxy()
            .timeout(std::time::Duration::from_secs(20))
        );
        Self { client }
    }

    /// 对象配置的公共请求头。
    fn headers(&self, cfg: &Cfg) -> Vec<(String, String)> {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0)
            .to_string();
        let mut h = vec![
            ("User-Agent".to_string(), cfg.ua.clone()),
            ("Connection".to_string(), "Keep-Alive".to_string()),
            (
                "Content-Type".to_string(),
                "application/x-www-form-urlencoded".to_string(),
            ),
            ("app-version-code".to_string(), cfg.version.clone()),
            ("app-ui-mode".to_string(), "light".to_string()),
            ("app-user-device-id".to_string(), cfg.device_id.clone()),
            ("app-api-verify-time".to_string(), now),
            // 校验头需显式发送空值，与省略该头不同。
            ("app-api-verify-sign".to_string(), String::new()),
        ];
        if !cfg.token.trim().is_empty() {
            h.push(("app-user-token".to_string(), cfg.token.clone()));
        }
        h
    }

    async fn get_decoded(&self, cfg: &Cfg, path_with_query: &str, what: &str) -> Result<Value, String> {
        let url = format!("{}{}", cfg.site.trim_end_matches('/'), path_with_query);
        // CspSite returns strings; preserve the existing bridge's explicit
        // error-kind prefix instead of making it guess from translated text.
        let mut req = self.client.client().map_err(|e| format!("network: {e}"))?.get(&url);
        for (k, v) in self.headers(cfg) {
            req = req.header(k, v);
        }
        let resp = req
            .send()
            .await
            .map_err(|e| Self::request_failure(what, &e))?;
        let status = resp.status();
        if !status.is_success() {
            return Err(format!("network: AppGet {what}返回 HTTP {status}"));
        }
        let body = resp
            .text()
            .await
            .map_err(|_| format!("network: AppGet {what}读取上游响应失败"))?;
        let v: Value = serde_json::from_str(&body)
            .map_err(|_| format!("parse: AppGet {what}响应不是合法 JSON"))?;
        decode_body(&v, cfg, what).map_err(|e| format!("parse: {e}"))
    }

    fn request_failure(stage: &str, error: &reqwest::Error) -> String {
        let reason = if error.is_timeout() {
            "请求上游超时"
        } else if error.is_connect() {
            "连接上游失败"
        } else {
            "请求上游失败"
        };
        format!("network: AppGet {stage}{reason}")
    }
}

impl Default for AppGet {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl CspSite for AppGet {
    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy { self.client.set_discovery_proxy(proxy); }
        true
    }
    fn needs_ext(&self) -> bool { true }

    fn validate_config(&self, ext: &str) -> Result<(), String> {
        let cfg = Cfg::parse(ext).map_err(|error| format!("AppGet 待配置：{error}"))?;
        compact::validate_key(&cfg).map_err(|error| format!("AppGet 待配置：{error}"))
    }

    fn set_http_context(&self, proxy: std::sync::Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.client.set_proxy(proxy, provider);
    }

    fn class(&self) -> &'static str {
        Self::CLASS
    }

    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let cfg = self.config(ext).await?;
        let d = if cfg.compact {
            self.compact_post(&cfg, P_INIT, "{}".into(), false).await?
        } else { self.get_decoded(&cfg, P_INIT, "首页").await? };
        let categories = cats_of(&d).map_err(|e| format!("parse: {e}"))?;
        // 首页预取（`recommend_list`）；取不到 ⇒ 空（分类已可用，不是错）
        let items = items_of(&d, "recommend_list", "首页").unwrap_or_default();
        Ok(CspHome { categories, items })
    }

    async fn categories(&self, ext: &str) -> Result<Vec<crate::model::Category>, String> {
        let cfg = self.config(ext).await?;
        let data = if cfg.compact {
            self.compact_post(&cfg, P_INIT, "{}".into(), false).await?
        } else { self.get_decoded(&cfg, P_INIT, "分类").await? };
        categories_with_filters(&data).map_err(|e| format!("parse: {e}"))
    }

    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        self.list_filtered(tid, page, &Default::default(), ext).await
    }

    async fn list_filtered(&self, tid: &str, page: u32, filters: &std::collections::HashMap<String, String>, ext: &str) -> Result<CspList, String> {
        if filters.keys().any(|key| filter_label(key).is_none()) {
            return Err("unsupported: AppGet 不支持该筛选维度".into());
        }
        let cfg = self.config(ext).await?;
        if cfg.compact {
            let mut body = serde_json::json!({"type_id":tid});
            for (key, value) in filters { body[key] = Value::String(value.clone()); }
            let data = self.compact_post(&cfg, &format!("{P_FILTER}?page={page}"), body.to_string(), false).await?;
            return Ok(CspList { items: items_of(&data, "recommend_list", "分类")
                .map_err(|error| format!("parse: {error}"))?, page, page_count: None,
                total: data.get("total").and_then(Value::as_u64) });
        }
        let mut path = if tid.trim().is_empty() {
            format!("{P_FILTER}?page={page}")
        } else {
            format!("{P_FILTER}?page={page}&type_id={}", urlencoding::encode(tid.trim()))
        };
        let mut ordered: Vec<_> = filters.iter().collect();
        ordered.sort_by(|a, b| a.0.cmp(b.0));
        for (key, value) in ordered {
            path.push_str(&format!("&{}={}", urlencoding::encode(key), urlencoding::encode(value)));
        }
        let d = self
            .get_decoded(&cfg, &path, &format!("分类 {tid} 第 {page} 页"))
            .await?;
        let items = items_of(&d, "recommend_list", &format!("分类 {tid}"))
            .map_err(|e| format!("parse: {e}"))?;
        Ok(CspList {
            items,
            page,
            page_count: None,
            total: d.get("total").and_then(|x| x.as_u64()),
        })
    }

    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let cfg = self.config(ext).await?;
        let path = format!(
            "{P_SEARCH}?keywords={}&page={page}",
            urlencoding::encode(kw)
        );
        let d = if cfg.compact {
            self.compact_post(&cfg, P_SEARCH,
                serde_json::json!({"type_id":0,"keywords":kw,"page":page}).to_string(), false).await?
        } else { self.get_decoded(&cfg, &path, "搜索").await? };
        let items = items_of(&d, "search_list", "搜索").map_err(|e| format!("parse: {e}"))?;
        Ok(CspList {
            items,
            page,
            page_count: None,
            total: None,
        })
    }

    fn supports_search(&self) -> bool {
        true
    }

    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        let cfg = self.config(ext).await?;
        if cfg.compact {
            let data = self.compact_post(&cfg, P_DETAIL,
                serde_json::json!({"vod_id":id}).to_string(), false).await?;
            return compact::detail(data, id, &cfg);
        }
        let path = format!("{P_DETAIL}?vod_id={id}");
        let d = self
            .get_decoded(&cfg, &path, &format!("详情 {id}"))
            .await?;
        detail_of(&d, id)
    }

    /// 优先使用选集地址；仅有 vodId 或地址为空时请求 vodParse。
    async fn play(&self, flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        let resolved = self.play_resolved(flag, id, ext).await?;
        Ok(resolved.into_iter().map(|(play, _)| play).collect())
    }

    async fn play_resolved(
        &self,
        flag: &str,
        id: &str,
        ext: &str,
    ) -> Result<Vec<(CspPlay, crate::model::StreamOrigin)>, String> {
        let cfg = self.config(ext).await?;
        if cfg.compact { return self.compact_play_with_origin(&cfg, flag, id).await; }
        if let Some((vid, f, _idx, url)) = split_ep_id(id) {
            if !url.trim().is_empty() {
                let u = url.trim().to_string();
                let lab: String = if f.is_empty() {
                    flag.to_string()
                } else {
                    f.clone()
                };
                return Ok(vec![(CspPlay {
                    label: Some(label_with_parse_hint(&lab, &u)),
                    url: u,
                    headers: vec![("User-Agent".to_string(), cfg.ua.clone())],
                }, crate::model::StreamOrigin::Source)]);
            }
            // 有 id 但没地址 ⇒ 走 vodParse（用 vodId）
            let plays = self.vod_parse(&cfg, &vid, flag).await?;
            return Ok(plays.into_iter().map(|p| (p, crate::model::StreamOrigin::Parser)).collect());
        }
        // 只给了 vodId（可能是聚合层/调用方直接传的）
        let plays = self.vod_parse(&cfg, id, flag).await?;
        Ok(plays.into_iter().map(|p| (p, crate::model::StreamOrigin::Parser)).collect())
    }
}

impl AppGet {
    async fn vod_parse(&self, cfg: &Cfg, vid: &str, flag: &str) -> Result<Vec<CspPlay>, String> {
        if vid.trim().is_empty() {
            return Err("取流 id 里没有 vodId，无法请求 vodParse".to_string());
        }
        let url = format!("{}{P_VOD_PARSE}", cfg.site.trim_end_matches('/'));
        let mut req = self.client.client()?.post(&url);
        for (k, v) in self.headers(cfg) {
            req = req.header(k, v);
        }
        // 对象配置的取流接口直接接收 JSON 参数。
        req = req.body(format!("{{\"url\":\"{vid}\"}}"));
        let resp = req
            .send()
            .await
            .map_err(|e| Self::request_failure("取流", &e))?;
        let status = resp.status();
        if !status.is_success() {
            return Err(format!("network: AppGet 取流返回 HTTP {status}"));
        }
        let body = resp
            .text()
            .await
            .map_err(|_| "network: AppGet 读取取流响应失败".to_string())?;
        let v: Value = serde_json::from_str(&body)
            .map_err(|_| "parse: AppGet 取流响应不是合法 JSON".to_string())?;
        let u = parse_url_of(&v).map_err(|e| format!("parse: {e}"))?;
        Ok(vec![CspPlay {
            label: Some(label_with_parse_hint(flag, &u)),
            url: u,
            headers: vec![("User-Agent".to_string(), cfg.ua.clone())],
        }])
    }
}

// ═══════════════════════════════════════════════════════════════════════
//  ★★★ 自注册
// ═══════════════════════════════════════════════════════════════════════
crate::csp::register_site!(AppGet);

// ═══════════════════════════════════════════════════════════════════════
//  测试
// ═══════════════════════════════════════════════════════════════════════

#[cfg(test)]
#[path = "app_get_proxy_tests.rs"]
mod proxy_tests;

#[cfg(test)]
#[path = "app_get_filters_tests.rs"]
mod filters_tests;

#[cfg(test)]
mod tests {
    use super::*;

    const TEST_EXT: &str = r#"{"url":"https://catalog.invalid/api","dataKey":"fixture-key-0001","dataIv":"fixture-iv-00001"}"#;

    #[test]
    fn aes_cbc_roundtrip_with_distinct_fixture_key_and_iv() {
        use aes::cipher::{block_padding::Pkcs7, BlockEncryptMut, KeyIvInit};
        let cfg = Cfg::parse(TEST_EXT).unwrap();
        let key = cfg.data_key.as_str();
        let iv = cfg.data_iv.as_str();
        assert_ne!(key, iv);
        let plain = b"{\"typeId\":1}\r\n";
        let mut buf = vec![0u8; plain.len() + 16];
        buf[..plain.len()].copy_from_slice(plain);
        let ct = cbc::Encryptor::<aes::Aes128>::new_from_slices(key.as_bytes(), iv.as_bytes())
            .expect("new_from_slices")
            .encrypt_padded_mut::<Pkcs7>(&mut buf, plain.len())
            .expect("encrypt")
            .to_vec();
        let b64 = b64_encode(&ct);
        let got = aes_cbc_decrypt(&b64, key, iv).expect("应解密成功");
        assert_eq!(got, plain, "★ 解密结果必须等于原文");
        // 换 IV ⇒ 明文不同（第一块错）—— 证明 IV 真的参与了
        let wrong = aes_cbc_decrypt(&b64, key, "fixture-iv-00002");
        assert!(wrong.is_err() || wrong.unwrap() != plain, "★ 换 IV 不该得到同一明文");
    }

    #[test]
    fn aes_key_lengths_are_validated_not_guessed() {
        use aes::cipher::{block_padding::Pkcs7, BlockEncryptMut, KeyIvInit};
        let iv = "fixture-iv-00001";
        for (key, label, sz) in [
            ("0123456789abcdef", "128", 16),
            ("0123456789abcdef01234567", "192", 24),
            ("0123456789abcdef0123456789abcdef", "256", 32),
        ] {
            let plain = b"abcdefghijklmnop";
            let mut buf = vec![0u8; plain.len() + 16];
            buf[..plain.len()].copy_from_slice(plain);
            let ct = match sz {
                16 => cbc::Encryptor::<aes::Aes128>::new_from_slices(key.as_bytes(), iv.as_bytes())
                    .unwrap()
                    .encrypt_padded_mut::<Pkcs7>(&mut buf, plain.len())
                    .unwrap()
                    .to_vec(),
                24 => cbc::Encryptor::<aes::Aes192>::new_from_slices(key.as_bytes(), iv.as_bytes())
                    .unwrap()
                    .encrypt_padded_mut::<Pkcs7>(&mut buf, plain.len())
                    .unwrap()
                    .to_vec(),
                _ => cbc::Encryptor::<aes::Aes256>::new_from_slices(key.as_bytes(), iv.as_bytes())
                    .unwrap()
                    .encrypt_padded_mut::<Pkcs7>(&mut buf, plain.len())
                    .unwrap()
                    .to_vec(),
            };
            let b64 = b64_encode(&ct);
            assert_eq!(
                aes_cbc_decrypt(&b64, key, iv).unwrap(),
                plain.to_vec(),
                "★ Aes{label} 必须支持"
            );
        }
        // 使用块对齐的密文，避免长度检查先于密钥和 IV 检查失败。
        let aligned = b64_encode(&[0u8; 16]);
        let e = aes_cbc_decrypt(&aligned, "short", iv)
            .expect_err("★ 5 字节密钥必须 Err");
        assert!(e.contains("16/24/32"), "{e}");
        let e2 = aes_cbc_decrypt(&aligned, "fixture-key-0001", "short")
            .expect_err("★ IV 必须 16 字节");
        assert!(e2.contains("16 字节"), "{e2}");
        // 密文不对齐 ⇒ 单独一条判据（也必须有牙）
        let e3 = aes_cbc_decrypt("AAAA", "fixture-key-0001", iv)
            .expect_err("★ 不对齐的密文必须 Err");
        assert!(e3.contains("16 的整数倍"), "{e3}");
    }

    #[test]
    fn missing_aes_keys_are_reported_by_name() {
        assert!(Cfg::parse(r#"{"site":""}"#).err().unwrap().contains("地址"));
        let e = Cfg::parse(r#"{"url":"https://catalog.invalid"}"#).expect_err("缺 dataKey 必须 Err");
        assert!(e.contains("dataKey"), "要点名缺的键：{e}");
        let e2 = Cfg::parse(r#"{"url":"https://catalog.invalid","dataKey":"fixture-key-0001"}"#)
            .expect_err("★ 缺 dataIv 必须 Err");
        assert!(e2.contains("dataIv"), "{e2}");

        let c = Cfg::parse(TEST_EXT).unwrap();
        assert_eq!(c.site, "https://catalog.invalid/api");
        assert_eq!(c.data_key, "fixture-key-0001");
        assert_eq!(c.data_iv, "fixture-iv-00001");
        assert_eq!(c.ua, "okhttp/3.14.9");
        assert_eq!(c.token, "", "没给 token ⇒ 空（空就不发那个头）");
        assert_eq!(c.device_id, "");
        assert_eq!(c.version, "");
    }

    #[test]
    fn token_header_only_when_non_empty_and_sign_is_blank() {
        let s = AppGet::new();
        let base = Cfg {
            site: "https://catalog.invalid".into(),
            data_key: "k".into(),
            data_iv: "i".into(),
            device_id: "dev".into(),
            version: "1.0.0".into(),
            ua: "okhttp/3.14.9".into(),
            token: String::new(),
            compact: false,
        };
        let h = s.headers(&base);
        let has = |k: &str| h.iter().any(|(kk, _)| kk == k);
        let get = |k: &str| h.iter().find(|(kk, _)| kk == k).map(|(_, v)| v.clone());

        assert!(!has("app-user-token"), "★ token 为空 ⇒ 不该发这个头");
        assert_eq!(
            get("app-api-verify-sign").as_deref(),
            Some(""),
            "★ verify-sign 是**空串**（不是缺头）"
        );
        assert!(has("app-api-verify-time"), "要发时间戳");
        assert!(get("app-api-verify-time").unwrap().len() >= 13, "毫秒时间戳");
        assert_eq!(get("app-ui-mode").as_deref(), Some("light"));
        assert_eq!(get("Content-Type").as_deref(), Some("application/x-www-form-urlencoded"));
        assert_eq!(get("Connection").as_deref(), Some("Keep-Alive"));
        assert_eq!(get("User-Agent").as_deref(), Some("okhttp/3.14.9"));
        assert_eq!(get("app-version-code").as_deref(), Some("1.0.0"));

        // token 非空 ⇒ 必须发
        let with = Cfg { token: "T0K3N".into(), ..base };
        let h2 = s.headers(&with);
        assert!(
            h2.iter().any(|(k, v)| k == "app-user-token" && v == "T0K3N"),
            "★ token 非空时必须发"
        );
    }

    /// 空目录/零结果与格式错误分开；无可播放剧集或地址仍是错误。
    #[test]
    fn explicit_empty_results_and_invalid_responses_are_distinct() {
        // 分类：缺少字段或条目无法解析仍报错，显式空数组清除旧分类。
        let no: Value = serde_json::from_str(r#"{"banner_list":[]}"#).unwrap();
        let e = cats_of(&no).expect_err("★ 没有 type_list 必须 Err");
        assert!(e.contains("type_list"), "{e}");
        assert!(e.contains("banner_list"), "要带回实际键便于定位：{e}");
        let empty: Value = serde_json::from_str(r#"{"type_list":[]}"#).unwrap();
        assert!(cats_of(&empty).unwrap().is_empty());
        for value in [serde_json::json!(null), serde_json::json!({}),
            serde_json::json!([{"type_name":"Missing ID"}]),
            serde_json::json!([{"type_id":1}])] {
            assert!(cats_of(&serde_json::json!({"type_list":value})).is_err());
        }
        let allskip: Value = serde_json::from_str(
            r#"{"type_list":[{"type_id":9,"type_name":"福利"},{"type_id":8,"type_name":"伦理"}]}"#,
        )
        .unwrap();
        assert!(
            cats_of(&allskip).is_err(),
            "非空分类表全部被过滤时必须报错"
        );

        // 条目
        let no2: Value = serde_json::from_str(r#"{"type_id":1}"#).unwrap();
        assert!(items_of(&no2, "recommend_list", "分类 1").is_err());
        let empty2: Value = serde_json::from_str(r#"{"recommend_list":[]}"#).unwrap();
        assert!(items_of(&empty2, "recommend_list", "分类 1").unwrap().is_empty());
        for key in ["recommend_list", "search_list"] {
            assert!(items_of(&serde_json::json!({key:[]}), key, "结果").unwrap().is_empty());
            for value in [serde_json::json!(null), serde_json::json!({}),
                serde_json::json!([{"vod_name":"Missing ID"}]),
                serde_json::json!([{"vod_id":1}])] {
                assert!(items_of(&serde_json::json!({key:value}), key, "结果").is_err());
            }
        }

        // 剧集
        let det: Value = serde_json::from_str(r#"{"vod":{"vod_name":"x"},"vod_play_list":[]}"#).unwrap();
        let e3 = detail_of(&det, "1").expect_err("★ 0 集必须 Err");
        assert!(e3.contains("0 集"), "{e3}");

        // 取流
        let p: Value = serde_json::from_str(r#"{"code":1,"data":{"foo":1}}"#).unwrap();
        let e4 = parse_url_of(&p).expect_err("★ 找不到地址必须 Err");
        assert!(e4.contains("找不到可用地址"), "{e4}");
    }

    #[test]
    fn non_one_code_and_empty_data_are_errors() {
        let cfg = Cfg::parse(TEST_EXT).unwrap();
        let bad: Value = serde_json::from_str(r#"{"code":0,"msg":"失败"}"#).unwrap();
        let e = decode_body(&bad, &cfg, "首页").expect_err("★ code≠1 必须 Err");
        assert!(e.contains("code=0"), "{e}");
        assert!(e.contains("失败"), "要带上上游 msg：{e}");

        let noreq: Value = serde_json::from_str(r#"{"data":"x"}"#).unwrap();
        assert!(decode_body(&noreq, &cfg, "首页").is_err(), "★ 缺 code 必须 Err");

        let empty: Value = serde_json::from_str(r#"{"code":1,"data":""}"#).unwrap();
        let e2 = decode_body(&empty, &cfg, "首页").expect_err("★ data 空串必须 Err");
        assert!(e2.contains("空串"), "{e2}");

        // 密文损坏 ⇒ Err（而不是静默返回空）
        let junk: Value = serde_json::from_str(r#"{"code":1,"data":"不是base64!!"}"#).unwrap();
        assert!(decode_body(&junk, &cfg, "首页").is_err(), "★ 坏密文必须 Err");
    }

    #[test]
    fn parses_catalog_and_episode_shapes() {
        let home: Value = serde_json::from_str(
            r#"{"banner_list":[{"vod_id":41,"vod_name":"示例横幅"}],
                 "recommend_list":[{"vod_id":42,"vod_name":"示例条目",
                    "vod_pic":"https://images.invalid/cover.webp",
                    "vod_remarks":"示例备注"}],
                 "type_list":[{"type_id":1,"type_name":"电影"},{"type_id":2,"type_name":"连续剧"},
                              {"type_id":9,"type_name":"福利"}]}"#,
        )
        .unwrap();
        let cats = cats_of(&home).unwrap();
        assert_eq!(cats.len(), 2, "应过滤不支持的分类");
        assert_eq!(cats[0].id, "1");
        assert_eq!(cats[0].name, "电影");
        let items = items_of(&home, "recommend_list", "首页").unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].id, "42");
        assert_eq!(items[0].subtitle.as_deref(), Some("示例备注"));

        let det: Value = serde_json::from_str(
            r#"{"vod":{"vod_name":"示例条目","vod_pic":"https://images.invalid/cover.jpg",
                  "vod_content":"简介"},
                 "vod_play_list":[{"player_info":{"show":"线路甲","parse":"","parse_type":"0"},
                                   "url_count":2,
                                   "urls":[{"name":"第1集","url":"https://media.invalid/1.m3u8"},
                                           {"name":"第2集","url":"https://media.invalid/2.m3u8"}]}]}"#,
        )
        .unwrap();
        let d = detail_of(&det, "42").unwrap();
        assert_eq!(d.title, "示例条目");
        assert_eq!(d.episodes.len(), 2);
        assert_eq!(d.episodes[0].flag, "线路甲", "线路名取 player_info.show");
        assert_eq!(d.episodes[1].title, "第2集");
        assert_eq!(d.episodes[0].id, "42@线路甲|0|https://media.invalid/1.m3u8");

        let (vid, f, idx, u) = split_ep_id(&d.episodes[1].id).unwrap();
        assert_eq!(vid, "42");
        assert_eq!(f, "线路甲");
        assert_eq!(idx, 1);
        assert_eq!(u, "https://media.invalid/2.m3u8");
        let (_, _, _, u2) = split_ep_id("1@l|0|https://media.invalid/clip|part").unwrap();
        assert_eq!(u2, "https://media.invalid/clip|part");
    }

    #[test]
    fn parse_url_accepts_supported_data_shapes() {
        use serde_json::json;
        let url = "https://media.invalid/clip.m3u8?part=2";
        for data in [
            json!(url),
            json!(json!({"url": url}).to_string()),
            json!({"url": url}),
            json!({"urls": [{"url": url}]}),
        ] {
            assert_eq!(parse_url_of(&json!({"code": 1, "data": data})).unwrap(), url);
        }
    }

    #[test]
    fn needs_parse_uses_only_the_page_path() {
        for page in [
            " https://catalog.invalid/watch/1.HTML?src=video.mp4#part ",
            "http://catalog.invalid/page.htm#section",
            "https://catalog.invalid/episode.SHTML?quality=hd",
            "https://catalog.invalid/watch.html",
            "/episodes/clip.htm?part=2",
        ] {
            assert!(needs_parse(page), "{page}");
            assert_eq!(label_with_parse_hint("线路", page), "线路（需 parse）");
        }
        for media in [
            "https://media.invalid/stream.m3u8?next=watch.html",
            "https://media.invalid/file.MP4?part=1#page.htm",
            "http://media.invalid/file.flv?origin=https://page.invalid/watch.shtml",
            "https://media.invalid/file.mkv#video",
            "https://media.invalid/play?source=watch.html",
            "https://media.invalid/live.php?channel=1",
            "https://media.invalid/watch.html/segment",
        ] {
            assert!(!needs_parse(media), "{media}");
            assert_eq!(label_with_parse_hint("线路", media), "线路");
        }
    }

    #[test]
    /// ext 两种形态都能取到键（对象 / 裸键值字符串）
    fn ext_key_extraction_both_shapes() {
        assert_eq!(key_of(TEST_EXT, "url").as_deref(), Some("https://catalog.invalid/api"));
        assert_eq!(key_of(TEST_EXT, "dataKey").as_deref(), Some("fixture-key-0001"));
        let pairs = "url=https://catalog.invalid/sub/path&token=fixture";
        assert_eq!(key_of(pairs, "url").as_deref(), Some("https://catalog.invalid/sub/path"));
        assert_eq!(key_of(pairs, "token").as_deref(), Some("fixture"));
        assert_eq!(key_of(TEST_EXT, "不存在的键"), None);
        assert_eq!(key_of("", "url"), None);
    }

    #[test]
    fn no_host_danmaku_proxy_is_glued_on() {
        let production = include_str!("app_get.rs").split("#[cfg(test)]").next().unwrap();
        assert!(production.contains("appdanmu"), "需注明未提供宿主弹幕代理");
        assert!(!production.contains("do=appdanmu"));
        assert!(!production.contains("https://") && !production.contains("http://"));
    }
}

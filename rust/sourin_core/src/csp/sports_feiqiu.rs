use aes::cipher::{block_padding::Pkcs7, BlockDecryptMut, BlockEncryptMut, KeyIvInit};
use async_trait::async_trait;
use cbc::{Decryptor, Encryptor};
use reqwest::{Method, RequestBuilder, Url};
use ring::rand::{SecureRandom, SystemRandom};
use serde_json::{json, Value};
use std::collections::HashSet;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::{Mutex, OnceCell};

use super::http_context::{bounded_response_text, CspHttpContext};
use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

const KEY: &[u8] = b"zNuZTzWqOliEgJAL";
const UA: &str = "okhttp/4.2.2";
const DOMAIN_CFG: &str = "https://pullcfg.butueaa.cn/domain/master/raw/18";
const DEFAULT_HOST: &str = "http://api.j9y5m8k8w7q9h8a.xyz";
const DOMAIN_TTL: Duration = Duration::from_secs(60);
const MAX_RESPONSE: usize = 1024 * 1024;
const CATEGORIES: &[(&str, &str)] = &[("1", "足球"), ("2", "篮球"), ("101", "电竞"), ("3", "其他")];
const ID_SEPARATOR: &str = "|||";

fn encrypt(plain: &str) -> Result<String, String> {
    let mut bytes = vec![0; (plain.len() / 16 + 1) * 16];
    bytes[..plain.len()].copy_from_slice(plain.as_bytes());
    let cipher =
        Encryptor::<aes::Aes128>::new_from_slices(KEY, KEY).map_err(|_| "飞球请求编码失败")?;
    let encrypted = cipher
        .encrypt_padded_mut::<Pkcs7>(&mut bytes, plain.len())
        .map_err(|_| "飞球请求编码失败")?;
    Ok(super::shared::b64_encode(encrypted))
}

fn decrypt(text: &str) -> Result<String, String> {
    let mut bytes = super::shared::b64_decode(&text.trim().replace('\\', ""))
        .map_err(|_| "飞球响应编码无效")?;
    let cipher =
        Decryptor::<aes::Aes128>::new_from_slices(KEY, KEY).map_err(|_| "飞球响应解码失败")?;
    let plain = cipher
        .decrypt_padded_mut::<Pkcs7>(&mut bytes)
        .map_err(|_| "飞球响应解码失败")?;
    String::from_utf8(plain.to_vec()).map_err(|_| "飞球响应文字编码无效".into())
}

fn data(text: &str, stage: &str) -> Result<Value, String> {
    let bad_response = || format!("parse: 飞球{stage}响应格式无效");
    let text = text.trim();
    let mut response: Value = if text.starts_with('{') {
        serde_json::from_str(text).map_err(|_| bad_response())?
    } else {
        let plain = decrypt(text).map_err(|_| bad_response())?;
        serde_json::from_str(&plain).map_err(|_| bad_response())?
    };
    let code = response
        .get("code")
        .and_then(|v| v.as_i64().or_else(|| v.as_str()?.parse::<i64>().ok()))
        .ok_or_else(bad_response)?;
    if code != 200
        || matches!(
            response
                .get("message")
                .or_else(|| response.get("msg"))
                .and_then(Value::as_str),
            Some("参数错误" | "未登录")
        )
    {
        return Err(format!(
            "network: 飞球{stage}被上游拒绝（业务错误码 {code}）"
        ));
    }
    let payload = response["data"].take();
    if payload.is_null() {
        return Err(bad_response());
    }
    Ok(payload)
}

fn origin(text: &str) -> Result<Url, String> {
    let url = Url::parse(text.trim()).map_err(|_| "飞球服务地址无效")?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.authority().contains('@')
        || url.path() != "/"
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err("飞球服务地址必须是有效的 HTTP 服务域名".into());
    }
    Ok(url)
}

fn ext_origin(ext: &str) -> Result<Option<Url>, String> {
    let ext = ext.trim();
    if ext.is_empty() || ext == "null" || ext == "{}" {
        return Ok(None);
    }
    if ext.starts_with("http://") || ext.starts_with("https://") {
        return origin(ext).map(Some);
    }
    let config: Value = serde_json::from_str(ext).map_err(|_| "飞球配置格式无效")?;
    for key in ["host", "apiDomain", "base"] {
        if let Some(host) = config
            .get(key)
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
        {
            return origin(host).map(Some);
        }
    }
    Err("飞球配置缺少有效服务域名".into())
}

fn is_media_url(raw: &str) -> bool {
    if raw
        .chars()
        .any(|ch| ch.is_control() || ch.is_whitespace() || ch == '\\')
    {
        return false;
    }
    let lower = raw.to_ascii_lowercase();
    if lower.as_bytes().windows(3).any(|part| {
        part[0] == b'%'
            && (part[1] == b'0' || part[1] == b'1' || matches!(&part[1..], b"7f" | b"5c"))
    }) {
        return false;
    }
    let Ok(url) = Url::parse(raw) else {
        return false;
    };
    url.scheme() == "rtmp"
        && lower.starts_with("rtmp://")
        && url.host_str().is_some()
        && !raw[7..].split('/').next().unwrap_or("").contains('@')
        && url.port() != Some(0)
        && url.path().len() > 1
        && url.fragment().is_none()
}

fn categories() -> Vec<CspCategory> {
    CATEGORIES
        .iter()
        .map(|&(id, name)| CspCategory {
            id: id.into(),
            name: name.into(),
        })
        .collect()
}

fn valid_sport(id: &str) -> bool {
    CATEGORIES.iter().any(|&(sport, _)| id == sport)
}

fn valid_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 32 && id.bytes().all(|byte| byte.is_ascii_digit())
}

fn text_at<'a>(obj: &'a Value, field: &str) -> &'a str {
    obj.get(field).and_then(Value::as_str).unwrap_or("").trim()
}

fn id_at(obj: &Value, field: &str) -> Option<String> {
    let value = obj.get(field)?;
    let id = value
        .as_str()
        .map(str::to_owned)
        .or_else(|| value.as_u64().map(|id| id.to_string()))?;
    valid_id(&id).then_some(id)
}

fn schedule(payload: &Value) -> Result<Vec<CspItem>, String> {
    let invalid = || "parse: 飞球赛事目录格式无效".to_string();
    let groups = payload
        .get("list")
        .and_then(Value::as_array)
        .ok_or_else(invalid)?;
    let mut items = Vec::new();
    let mut seen = HashSet::new();
    for group in groups {
        let live = text_at(group, "tab").contains("matching");
        for game in group
            .get("list")
            .and_then(Value::as_array)
            .ok_or_else(invalid)?
        {
            let match_id = id_at(game, "match_id").ok_or_else(invalid)?;
            let sport = id_at(game, "sport_id").ok_or_else(invalid)?;
            if !valid_sport(&sport) {
                continue;
            }
            let id = format!("{match_id}{ID_SEPARATOR}{sport}");
            if !seen.insert(id.clone()) {
                continue;
            }
            let home = text_at(game, "home_name");
            let away = text_at(game, "away_name");
            let title = if home.is_empty() && away.is_empty() {
                text_at(game, "alias_name").to_owned()
            } else {
                format!("{home} vs {away}")
            };
            if title.is_empty() {
                return Err(invalid());
            }
            let cover = text_at(game, "home_logo");
            items.push(CspItem {
                id,
                title,
                cover: Url::parse(cover)
                    .ok()
                    .filter(|url| matches!(url.scheme(), "http" | "https"))
                    .map(|url| url.into()),
                subtitle: if live {
                    Some("直播中".into())
                } else {
                    let date = text_at(game, "match_date");
                    (!date.is_empty()).then(|| date.to_owned())
                },
            });
        }
    }
    // Put live events first so automatic selection can start a current match.
    items.sort_by_key(|item| item.subtitle.as_deref() != Some("直播中"));
    Ok(items)
}

struct Session {
    device: String,
    base: String,
}

impl Session {
    fn new() -> Result<Self, String> {
        let mut bytes = [0; 16];
        SystemRandom::new()
            .fill(&mut bytes)
            .map_err(|_| "无法初始化飞球匿名会话")?;
        bytes[6] = (bytes[6] & 0x0f) | 0x40;
        bytes[8] = (bytes[8] & 0x3f) | 0x80;
        let mut device = String::with_capacity(36);
        for (idx, byte) in bytes.iter().enumerate() {
            use std::fmt::Write as _;
            if matches!(idx, 4 | 6 | 8 | 10) {
                device.push('-');
            }
            write!(&mut device, "{byte:02x}").expect("writing to String cannot fail");
        }
        let base = encrypt(
            &json!({
                "api-version": "11", "im-uid": "", "invit-code": "", "version": "2.3.6",
                "os-ver": "9", "imid": "", "phone-model": "22081212C", "imtoken": "",
                "dun-imei": "", "imei": device, "device": "1",
            })
            .to_string(),
        )?;
        Ok(Self { device, base })
    }
}

pub struct SportsFeiqiu {
    http: CspHttpContext,
    session: OnceCell<Session>,
    domain: Mutex<Option<(Instant, Url)>>,
}

impl SportsFeiqiu {
    pub const CLASS: &'static str = "SportsFeiqiu";

    pub fn new() -> Self {
        Self {
            http: CspHttpContext::new(|| {
                reqwest::Client::builder()
                    .user_agent(UA)
                    .connect_timeout(Duration::from_secs(4))
                    .timeout(Duration::from_secs(5))
            })
            .without_redirects(),
            session: OnceCell::new(),
            domain: Mutex::new(None),
        }
    }

    async fn read(request: RequestBuilder, stage: &str) -> Result<String, String> {
        let response = request
            .send()
            .await
            .map_err(|_| format!("network: 飞球{stage}连接失败"))?;
        if !response.status().is_success() {
            return Err(format!(
                "network: 飞球{stage} HTTP {}",
                response.status().as_u16()
            ));
        }
        bounded_response_text(response, MAX_RESPONSE, &format!("飞球{stage}"))
            .await
            .map_err(|error| {
                if error.starts_with("network: ") {
                    format!("network: 飞球{stage}读取未完成")
                } else {
                    error
                }
            })
    }

    async fn configured_origin(&self) -> Result<Url, String> {
        let client = self.http.client()?;
        let text = Self::read(
            client.get(DOMAIN_CFG).timeout(Duration::from_secs(4)),
            "域名下发",
        )
        .await?;
        let plain = decrypt(&text).map_err(|_| "parse: 飞球域名下发格式无效")?;
        let domains: Vec<String> =
            serde_json::from_str(&plain).map_err(|_| "parse: 飞球域名下发格式无效")?;
        first_origin(&domains)
    }

    async fn api_origin(&self, ext: &str) -> Result<Url, String> {
        if let Some(url) = ext_origin(ext)? {
            return Ok(url);
        }
        self.http.check_url(DOMAIN_CFG)?;
        let mut cache = self.domain.lock().await;
        if let Some((_, url)) = cache.as_ref().filter(|(at, _)| at.elapsed() < DOMAIN_TTL) {
            self.http.check_url(url.as_str())?;
            return Ok(url.clone());
        }
        let host = match self.configured_origin().await {
            Ok(host) => host,
            Err(error) if error.starts_with("network: ") && !error.contains(" HTTP ") => {
                log::debug!("飞球域名下发连接未完成，使用内置服务地址");
                origin(DEFAULT_HOST)?
            }
            Err(error) => return Err(error),
        };
        self.http.check_url(host.as_str())?;
        *cache = Some((Instant::now(), host.clone()));
        Ok(host)
    }

    async fn call(
        &self,
        host: &Url,
        path: &str,
        method: Method,
        payload: Option<Value>,
        stage: &str,
    ) -> Result<Value, String> {
        let url = host.join(path).map_err(|_| "飞球接口地址无效")?;
        self.http.check_url(url.as_str())?;
        let session = self
            .session
            .get_or_try_init(|| async { Session::new() })
            .await?;
        let mut request = self
            .http
            .client()?
            .request(method.clone(), url)
            .header("imei", &session.device)
            .header("device", "1")
            .header("platform", "fqzb")
            .header("base", &session.base);
        if let Some(payload) = payload {
            let fields = [("data", encrypt(&payload.to_string())?)];
            request = if method == Method::POST {
                request.form(&fields)
            } else {
                request.query(&fields)
            };
        }
        data(&Self::read(request, stage).await?, stage)
    }

    async fn games(&self, host: &Url, sport: &str) -> Result<Vec<CspItem>, String> {
        let payload = self
            .call(
                host,
                "/v220/schedule",
                Method::GET,
                Some(json!({"sport_id": sport, "tab": "0", "hot": "0"})),
                "赛事目录",
            )
            .await?;
        schedule(&payload)
    }
}

fn first_origin(domains: &[String]) -> Result<Url, String> {
    domains
        .iter()
        .find_map(|host| origin(host).ok())
        .ok_or_else(|| "parse: 飞球未返回有效服务域名".into())
}

impl Default for SportsFeiqiu {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl CspSite for SportsFeiqiu {
    fn class(&self) -> &'static str {
        Self::CLASS
    }

    fn is_live(&self) -> bool {
        true
    }

    fn fixed_live_categories(&self) -> Option<Vec<CspCategory>> {
        Some(categories())
    }

    fn supports_search(&self) -> bool {
        false
    }

    fn validate_config(&self, ext: &str) -> Result<(), String> {
        ext_origin(ext).map(|_| ())
    }

    fn set_http_context(&self, proxy: Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.http.set_proxy(proxy, provider);
    }

    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy {
            self.http.set_discovery_proxy(proxy);
        }
        true
    }

    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let host = self.api_origin(ext).await?;
        // Import must prove it reached the catalogue. An empty day is legitimate.
        self.games(&host, CATEGORIES[0].0).await?;
        Ok(CspHome {
            categories: categories(),
            items: Vec::new(),
        })
    }

    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        if !valid_sport(tid) {
            return Err("飞球赛事分类无效".into());
        }
        if page > 1 {
            return Err("飞球赛事目录不支持翻页".into());
        }
        let host = self.api_origin(ext).await?;
        let items = self.games(&host, tid).await?;
        Ok(CspList {
            total: Some(items.len() as u64),
            items,
            page: 1,
            page_count: Some(1),
        })
    }

    async fn search(&self, _: &str, _: u32, _: &str) -> Result<CspList, String> {
        Err("飞球未提供搜索接口".into())
    }

    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        let (match_id, sport) = id
            .split_once(ID_SEPARATOR)
            .filter(|(match_id, sport)| valid_id(match_id) && valid_sport(sport))
            .ok_or("飞球赛事编号无效")?;
        let host = self.api_origin(ext).await?;
        let rooms = self
            .call(
                &host,
                "/v171/matchs_live",
                Method::GET,
                Some(json!({
                    "sport_id": sport, "match_id": match_id, "page": "0", "page_size": "18",
                })),
                "房间列表",
            )
            .await?;
        let rooms = rooms.as_array().ok_or("parse: 飞球房间列表格式无效")?;
        let title = rooms
            .iter()
            .map(|room| text_at(room, "room_title"))
            .find(|title| !title.is_empty())
            .unwrap_or("飞球赛事");
        let mut episodes = Vec::new();
        let mut seen = HashSet::new();
        for room in rooms {
            let room_id = id_at(room, "chatroom_id").ok_or("parse: 飞球没有有效房间编号")?;
            if !seen.insert(room_id.clone()) {
                continue;
            }
            let name = text_at(room, "user_nickname");
            let name = if name.is_empty() {
                "比赛原声"
            } else {
                name
            };
            episodes.push(CspEpisode {
                id: format!("{room_id}{ID_SEPARATOR}{id}"),
                title: name.into(),
                flag: "飞球".into(),
            });
        }
        Ok(CspDetail {
            id: id.into(),
            title: title.into(),
            episodes,
            ..Default::default()
        })
    }

    async fn play(&self, _: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        let (room, event) = id.split_once(ID_SEPARATOR).ok_or("飞球房间编号无效")?;
        let (match_id, sport) = event.split_once(ID_SEPARATOR).ok_or("飞球赛事编号无效")?;
        if !valid_id(room) || !valid_id(match_id) || !valid_sport(sport) {
            return Err("飞球房间或赛事编号无效".into());
        }
        let host = self.api_origin(ext).await?;
        let init = self
            .call(&host, "/v191/domain", Method::GET, None, "初始化")
            .await?;
        let playback_domains: Vec<String> =
            serde_json::from_value(init["openim_zb_api_list"].clone())
                .map_err(|_| "parse: 飞球播放服务配置无效")?;
        let play_host = first_origin(&playback_domains)?;
        self.http.check_url(play_host.as_str())?;
        let mut payload = json!({"room_id": room, "sport_id": sport, "match_id": match_id});
        let details = self
            .call(
                &host,
                "/v131/room",
                Method::GET,
                Some(payload.clone()),
                "房间详情",
            )
            .await?;
        if !details.is_object() {
            return Err("parse: 飞球房间详情格式无效".into());
        }
        for (field, expected) in [
            ("chatroom_id", room),
            ("match_id", match_id),
            ("sport_id", sport),
        ] {
            if details.get(field).is_some_and(|v| !v.is_null())
                && id_at(&details, field).as_deref() != Some(expected)
            {
                return Err("parse: 飞球返回了其他房间或赛事".into());
            }
        }
        payload["code_id"] = json!("gqzm");
        let playable = self
            .call(
                &play_host,
                "/v230/play/url",
                Method::POST,
                Some(payload),
                "直播取流",
            )
            .await?;
        let url = text_at(&playable, "play_url");
        if !is_media_url(url) {
            return Err("飞球未返回有效的 RTMP 直播地址".into());
        }
        Ok(vec![CspPlay {
            url: url.into(),
            headers: vec![("User-Agent".into(), UA.into())],
            label: None,
        }])
    }
}

crate::csp::register_site!(SportsFeiqiu);

#[cfg(test)]
#[path = "sports_feiqiu_tests.rs"]
mod tests;

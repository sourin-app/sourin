//! 阿里云盘分享展开、选集、临时转存与原画/转码播放取流。

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};

use crate::pan::PanKind;
use crate::pan_auth::PanCredential;

use super::pan_drive::DriveEntry;
use super::pan_episode_select::EpisodeSpec;
use super::pan_playback_guard::{self, PlaybackOwner};
use super::CspPlay;

const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
                  (KHTML, like Gecko) Chrome/151.0.0.0 Safari/537.36";
const REFERER: &str = "https://www.alipan.com/";
const ORIGIN: &str = "https://www.alipan.com";
const TEMP_DIR_NAME: &str = "sourin-temp";
pub const QUOTA_FULL_HINT: &str =
    "阿里云盘剩余空间不足以转存该文件，请清理网盘空间（含回收站）或切换其他免转存播放源";
static STARTUP_TEMP_SWEPT: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

const SHARE_MAX_DEPTH: usize = 4;
const SHARE_MAX_REQUESTS: usize = 128;
const SHARE_LIST_BUDGET: Duration = Duration::from_secs(60);
const REFRESH_LEEWAY_SECS: i64 = 60;

#[derive(Debug, Clone)]
pub struct AliyunEndpoints {
    pub auth: String,
    pub api: String,
    pub user: String,
}

impl AliyunEndpoints {
    #[cfg(test)]
    pub fn with_base(base: impl Into<String>) -> Self {
        let base = base.into();
        Self {
            auth: base.clone(),
            api: base.clone(),
            user: base,
        }
    }
}

impl Default for AliyunEndpoints {
    fn default() -> Self {
        #[cfg(test)]
        if let Some(ep) = TEST_ENDPOINTS.with(|slot| slot.borrow().clone()) {
            return ep;
        }
        Self {
            auth: "https://auth.aliyundrive.com".to_string(),
            api: "https://api.aliyundrive.com".to_string(),
            user: "https://user.aliyundrive.com".to_string(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct AliyunTokens {
    pub access_token: String,
    pub refresh_token: Option<String>,
}

fn strip_bearer(raw: &str) -> &str {
    let trimmed = raw.trim();
    if trimmed.len() >= 7 && trimmed[..7].eq_ignore_ascii_case("bearer ") {
        trimmed[7..].trim()
    } else {
        trimmed
    }
}

/// 解析钥匙串里保存的阿里云盘凭据（支持 `access_token=...; refresh_token=...` 与裸 token）。
pub(crate) fn parse_credential(raw: &str) -> Option<AliyunTokens> {
    let raw = raw.trim();
    if raw.is_empty() {
        return None;
    }
    if raw.starts_with('{') {
        if let Ok(json) = serde_json::from_str::<serde_json::Value>(raw) {
            let at = json
                .get("access_token")
                .and_then(|v| v.as_str())
                .map(strip_bearer)
                .unwrap_or("");
            let rt = json
                .get("refresh_token")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|v| !v.is_empty())
                .map(str::to_string);
            if !at.is_empty() {
                return Some(AliyunTokens {
                    access_token: at.to_string(),
                    refresh_token: rt,
                });
            }
            return None;
        }
    }
    let mut access_token = String::new();
    let mut refresh_token: Option<String> = None;
    let mut saw_known_key = false;

    for segment in raw.split(';') {
        let segment = segment.trim();
        if segment.is_empty() {
            continue;
        }
        // 支持 `access_token=Bearer xxx`（含内部空格）以及 `access_token=xxx refresh_token=yyy`（空格分隔多个 kv）。
        let tokens: Vec<&str> = segment.split_whitespace().collect();
        let mut i = 0usize;
        while i < tokens.len() {
            if let Some((k, v)) = tokens[i].split_once('=') {
                let key = k.trim();
                let mut val = v.trim().to_string();
                while i + 1 < tokens.len() && !tokens[i + 1].contains('=') {
                    i += 1;
                    if !val.is_empty() {
                        val.push(' ');
                    }
                    val.push_str(tokens[i]);
                }
                if key.eq_ignore_ascii_case("access_token") {
                    saw_known_key = true;
                    let cleaned = strip_bearer(&val);
                    if !cleaned.is_empty() {
                        access_token = cleaned.to_string();
                    }
                } else if key.eq_ignore_ascii_case("refresh_token") {
                    saw_known_key = true;
                    let cleaned = val.trim();
                    if !cleaned.is_empty() {
                        refresh_token = Some(cleaned.to_string());
                    }
                }
            }
            i += 1;
        }
    }

    if saw_known_key {
        if access_token.is_empty() && refresh_token.is_none() {
            return None;
        }
        return Some(AliyunTokens {
            access_token,
            refresh_token,
        });
    }

    let bare = strip_bearer(raw);
    if bare.is_empty() || bare.contains('=') || bare.contains(';') {
        return None;
    }
    Some(AliyunTokens {
        access_token: bare.to_string(),
        refresh_token: None,
    })
}

pub(crate) fn access_token_of(raw: &str) -> Option<String> {
    parse_credential(raw)
        .map(|t| t.access_token)
        .filter(|t| !t.is_empty())
}

fn format_credential(tokens: &AliyunTokens) -> String {
    match &tokens.refresh_token {
        Some(rt) if !rt.is_empty() => {
            format!("access_token={}; refresh_token={rt}", tokens.access_token)
        }
        _ => format!("access_token={}", tokens.access_token),
    }
}

fn now_unix_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn token_fingerprint(token: &str) -> u64 {
    token
        .bytes()
        .fold(0xcbf29ce484222325u64, |h, b| (h ^ b as u64).wrapping_mul(0x100000001b3))
}

fn drive_id_cache() -> &'static Mutex<HashMap<(String, u64), String>> {
    static CACHE: OnceLock<Mutex<HashMap<(String, u64), String>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn get_cached_drive_id(user_base: &str, token: &str) -> Option<String> {
    if token.is_empty() {
        return None;
    }
    drive_id_cache()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&(user_base.to_string(), token_fingerprint(token)))
        .cloned()
}

fn put_cached_drive_id(user_base: &str, token: &str, drive_id: &str) {
    if token.is_empty() || drive_id.is_empty() {
        return;
    }
    drive_id_cache()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert((user_base.to_string(), token_fingerprint(token)), drive_id.to_string());
}

#[derive(Clone)]
struct SavedTempFile {
    api_base: String,
    account: u64,
    owner: Option<PlaybackOwner>,
    drive_id: String,
    file_id: String,
}

fn temp_saved() -> &'static Mutex<Vec<SavedTempFile>> {
    static TEMP_SAVED: OnceLock<Mutex<Vec<SavedTempFile>>> = OnceLock::new();
    TEMP_SAVED.get_or_init(|| Mutex::new(Vec::new()))
}

fn remember_temp(api_base: &str, account: u64, drive_id: &str, file_id: &str) {
    temp_saved()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .push(SavedTempFile {
            api_base: api_base.to_string(),
            account,
            owner: pan_playback_guard::current_owner(),
            drive_id: drive_id.to_string(),
            file_id: file_id.to_string(),
        });
}

pub(crate) fn http_client_builder() -> reqwest::ClientBuilder {
    reqwest::Client::builder()
        .user_agent(UA)
        .timeout(Duration::from_secs(15))
        .no_proxy()
}

fn http_client() -> reqwest::Client {
    super::pan_episode_select::current_operation()
        .and_then(|operation| operation.aliyun_client())
        .unwrap_or_else(|| {
            http_client_builder()
                .build()
                .expect("HTTP client 构建失败（TLS 后端不可用）")
        })
}

fn need_login_missing() -> String {
    format!("NEED_LOGIN:{}|请先在账号中心登录阿里云盘", PanKind::Aliyun.code())
}

fn need_login_expired() -> String {
    format!(
        "NEED_LOGIN:{}|阿里云盘登录态已过期，请先在账号中心重新登录",
        PanKind::Aliyun.code()
    )
}

fn is_token_error(status: u16, value: Option<&Value>, raw_body: &str) -> bool {
    if status == 401 {
        return true;
    }
    if let Some(code) = value.and_then(|v| v.get("code")).and_then(Value::as_str) {
        if matches!(
            code,
            "AccessTokenExpired" | "AccessTokenInvalid" | "TokenVerifyFailed"
        ) {
            return true;
        }
    }
    let lower = raw_body.to_ascii_lowercase();
    lower.contains("accesstokenexpired")
        || lower.contains("accesstokeninvalid")
        || lower.contains("tokenverifyfailed")
}

struct AuthSession {
    account_name: String,
    tokens: AliyunTokens,
    expires_at: Option<i64>,
    persist: bool,
    account_id: u64,
    drive_id_hint: Option<String>,
}

impl AuthSession {
    fn from_credential(cred: PanCredential, persist: bool) -> Result<Self, String> {
        let tokens = parse_credential(&cred.cookie).ok_or_else(need_login_missing)?;
        let account_seed = tokens
            .refresh_token
            .as_deref()
            .filter(|s| !s.is_empty())
            .unwrap_or(&tokens.access_token);
        let account_id = token_fingerprint(account_seed);
        Ok(Self {
            account_name: if cred.account.trim().is_empty() {
                "阿里云盘".to_string()
            } else {
                cred.account
            },
            tokens,
            expires_at: cred.expires_at,
            persist,
            account_id,
            drive_id_hint: None,
        })
    }

    fn is_expired_or_empty(&self) -> bool {
        if self.tokens.access_token.is_empty() {
            return true;
        }
        matches!(self.expires_at, Some(exp) if now_unix_secs() + REFRESH_LEEWAY_SECS >= exp)
    }

    async fn ensure_fresh(
        &mut self,
        client: &reqwest::Client,
        ep: &AliyunEndpoints,
    ) -> Result<(), String> {
        if !self.is_expired_or_empty() {
            return Ok(());
        }
        if self.tokens.refresh_token.is_some() {
            self.refresh(client, ep).await
        } else if self.tokens.access_token.is_empty() {
            Err(need_login_missing())
        } else {
            Err(need_login_expired())
        }
    }

    async fn refresh(
        &mut self,
        client: &reqwest::Client,
        ep: &AliyunEndpoints,
    ) -> Result<(), String> {
        let Some(rt) = self.tokens.refresh_token.clone().filter(|s| !s.is_empty()) else {
            return Err(need_login_expired());
        };
        let url = format!("{}/v2/account/token", ep.auth.trim_end_matches('/'));
        let resp = client
            .post(&url)
            .header("Referer", REFERER)
            .header("Origin", ORIGIN)
            .header("Accept", "application/json, text/plain, */*")
            .json(&json!({
                "grant_type": "refresh_token",
                "refresh_token": rt,
            }))
            .send()
            .await
            .map_err(|e| format!("阿里云盘刷新令牌请求失败：{}", e.without_url()))?;
        let status = resp.status().as_u16();
        let body = resp
            .text()
            .await
            .map_err(|e| format!("读取阿里云盘刷新令牌响应失败：{}", e.without_url()))?;
        let parsed: Option<Value> = serde_json::from_str(&body).ok();
        if !(200..300).contains(&status) {
            return Err(need_login_expired());
        }
        let v = parsed.ok_or_else(|| "阿里云盘刷新令牌响应不是有效 JSON".to_string())?;
        let new_access = v
            .get("access_token")
            .and_then(Value::as_str)
            .map(strip_bearer)
            .filter(|s| !s.is_empty())
            .ok_or_else(need_login_expired)?
            .to_string();
        let new_refresh = v
            .get("refresh_token")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .or_else(|| self.tokens.refresh_token.clone());
        let expires_in = v
            .get("expires_in")
            .and_then(|x| x.as_i64().or_else(|| x.as_u64().map(|u| u as i64)));
        let now = now_unix_secs();
        self.tokens = AliyunTokens {
            access_token: new_access,
            refresh_token: new_refresh,
        };
        self.expires_at = expires_in.map(|secs| now + secs);

        if let Some(drive_id) = extract_drive_id(&v) {
            put_cached_drive_id(&ep.user, &self.tokens.access_token, &drive_id);
            self.drive_id_hint = Some(drive_id);
        }

        if let Some(nick) = v
            .get("nick_name")
            .or_else(|| v.get("user_name"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            self.account_name = nick.to_string();
        }

        if self.persist {
            let updated = PanCredential {
                kind: PanKind::Aliyun,
                account: self.account_name.clone(),
                cookie: format_credential(&self.tokens),
                saved_at: now,
                expires_at: self.expires_at,
            };
            if let Err(err) = crate::pan_auth::save(&updated) {
                crate::applog::write_file_log(
                    "PAN",
                    &format!("[ALI-PLAY] 保存刷新后的凭据失败：{err}"),
                );
            }
        }
        Ok(())
    }
}

fn extract_drive_id(v: &Value) -> Option<String> {
    v.get("resource_drive_id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| {
            v.get("default_drive_id")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
        })
        .map(str::to_string)
}

async fn post_authed_json(
    client: &reqwest::Client,
    ep: &AliyunEndpoints,
    session: &mut AuthSession,
    url: &str,
    share_token: Option<&str>,
    body: &Value,
) -> Result<Value, String> {
    session.ensure_fresh(client, ep).await?;

    for attempt in 0..2 {
        let mut req = client
            .post(url)
            .bearer_auth(&session.tokens.access_token)
            .header("Referer", REFERER)
            .header("Origin", ORIGIN)
            .header("Accept", "application/json, text/plain, */*")
            .json(body);
        if let Some(st) = share_token {
            req = req.header("x-share-token", st);
        }
        let resp = req
            .send()
            .await
            .map_err(|e| format!("阿里云盘请求失败：{}", e.without_url()))?;
        let status = resp.status().as_u16();
        let text = resp
            .text()
            .await
            .map_err(|e| format!("读取阿里云盘响应失败：{}", e.without_url()))?;
        let parsed: Option<Value> = serde_json::from_str(&text).ok();

        if is_token_error(status, parsed.as_ref(), &text) {
            if attempt == 0 && session.tokens.refresh_token.is_some() {
                session.refresh(client, ep).await?;
                continue;
            }
            return Err(need_login_expired());
        }

        if !(200..300).contains(&status) {
            return Err(format_api_error(status, parsed.as_ref()));
        }
        if text.trim().is_empty() {
            return Ok(Value::Null);
        }
        return parsed.ok_or_else(|| "阿里云盘响应不是有效 JSON，请稍后重试".to_string());
    }

    Err(need_login_expired())
}

fn format_api_error(status: u16, value: Option<&Value>) -> String {
    let code = value
        .and_then(|v| v.get("code"))
        .and_then(Value::as_str)
        .unwrap_or("");
    let msg = value
        .and_then(|v| v.get("message").or_else(|| v.get("display_message")))
        .and_then(Value::as_str)
        .unwrap_or("");
    let combined = format!("{code} {msg}").to_lowercase();

    if combined.contains("passcode")
        || combined.contains("share_pwd")
        || combined.contains("sharepwd")
        || combined.contains("提取码")
        || combined.contains("密码")
    {
        return format!(
            "阿里云盘分享提取码错误或需要提取码（HTTP {status}{}）",
            if code.is_empty() { String::new() } else { format!(" / {code}") }
        );
    }
    if combined.contains("sharelink.forbidden") || combined.contains("share_link is forbidden") {
        return format!(
            "阿里云盘分享链接已失效或被官方封禁（HTTP {status} / {code}）{}",
            if msg.is_empty() { String::new() } else { format!("：{msg}") }
        );
    }
    if combined.contains("sharelink.cancelled")
        || combined.contains("sharelink.expired")
        || combined.contains("sharelink.notfound")
        || combined.contains("sharelink.illegal")
        || combined.contains("sharenotfound")
        || combined.contains("notfound.sharelink")
        || combined.contains("分享已取消")
        || combined.contains("分享已过期")
        || combined.contains("失效")
    {
        return "阿里云盘分享链接失效或不存在".to_string();
    }
    if is_storage_quota_error(code, &combined) {
        return format!(
            "阿里云盘存储空间不足（HTTP {status}{}）{}",
            if code.is_empty() { String::new() } else { format!(" / {code}") },
            if msg.is_empty() { String::new() } else { format!("：{msg}") }
        );
    }
    if !code.is_empty() && !msg.is_empty() {
        format!("阿里云盘接口失败（HTTP {status} / {code}）：{msg}")
    } else if !code.is_empty() {
        format!("阿里云盘接口失败（HTTP {status} / {code}）")
    } else {
        format!("阿里云盘返回 HTTP {status}，请稍后重试")
    }
}

pub fn is_storage_quota_error(code: &str, text: &str) -> bool {
    let c = code.trim().to_ascii_lowercase();
    let t = text.to_lowercase();
    c.contains("quotaexhausted")
        || c.contains("drivespacefull")
        || c.contains("exceedcapacity")
        || c.contains("insufficientstorage")
        || [
            "quotaexhausted",
            "drivespacefull",
            "drive space is full",
            "exceedcapacity",
            "insufficient storage",
            "insufficient space",
            "no enough space",
            "空间不足",
            "容量不足",
            "存储空间",
            "空间已满",
            "容量已满",
        ]
        .iter()
        .any(|k| t.contains(k))
}

async fn resolve_drive_id(
    client: &reqwest::Client,
    ep: &AliyunEndpoints,
    session: &mut AuthSession,
) -> Result<String, String> {
    if let Some(id) = session.drive_id_hint.clone().filter(|s| !s.is_empty()) {
        return Ok(id);
    }
    if let Some(id) = get_cached_drive_id(&ep.user, &session.tokens.access_token) {
        session.drive_id_hint = Some(id.clone());
        return Ok(id);
    }
    let url = format!("{}/v2/user/get", ep.user.trim_end_matches('/'));
    let v = post_authed_json(client, ep, session, &url, None, &json!({})).await?;
    let drive_id = extract_drive_id(&v)
        .ok_or_else(|| "阿里云盘用户信息缺少 drive_id，无法转存播放".to_string())?;
    put_cached_drive_id(&ep.user, &session.tokens.access_token, &drive_id);
    session.drive_id_hint = Some(drive_id.clone());
    Ok(drive_id)
}

async fn get_share_token(
    client: &reqwest::Client,
    ep: &AliyunEndpoints,
    share_id: &str,
    passcode: &str,
) -> Result<String, String> {
    let share_id = share_id.trim();
    if share_id.is_empty() {
        return Err("阿里云盘分享 id 为空".to_string());
    }
    let url = format!(
        "{}/v2/share_link/get_share_token",
        ep.api.trim_end_matches('/')
    );
    let resp = client
        .post(&url)
        .header("Referer", REFERER)
        .header("Origin", ORIGIN)
        .header("Accept", "application/json, text/plain, */*")
        .json(&json!({
            "share_id": share_id,
            "share_pwd": passcode.trim(),
        }))
        .send()
        .await
        .map_err(|e| format!("阿里云盘获取分享令牌失败：{}", e.without_url()))?;
    let status = resp.status().as_u16();
    let text = resp
        .text()
        .await
        .map_err(|e| format!("读取阿里云盘分享令牌响应失败：{}", e.without_url()))?;
    let parsed: Option<Value> = serde_json::from_str(&text).ok();
    if !(200..300).contains(&status) {
        return Err(format_api_error(status, parsed.as_ref()));
    }
    let v = parsed.ok_or_else(|| "阿里云盘分享令牌响应不是有效 JSON".to_string())?;
    v.get("share_token")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .ok_or_else(|| format_api_error(status, Some(&v)))
}

struct ShareListing {
    files: Vec<DriveEntry>,
    share_token: String,
}

async fn list_share_with(
    client: &reqwest::Client,
    ep: &AliyunEndpoints,
    share_id: &str,
    passcode: &str,
) -> Result<ShareListing, String> {
    tokio::time::timeout(SHARE_LIST_BUDGET, async {
        pan_playback_guard::check_current()?;
        let share_token = get_share_token(client, ep, share_id, passcode).await?;
        let list_url = format!(
            "{}/adrive/v2/file/list_by_share",
            ep.api.trim_end_matches('/')
        );

        let mut folders = VecDeque::from([("root".to_string(), 0usize)]);
        let mut visited_folders = HashSet::from(["root".to_string()]);
        let mut seen_files = HashSet::new();
        let mut files = Vec::new();
        let mut requests = 0usize;

        while let Some((folder_id, depth)) = folders.pop_front() {
            let mut marker = String::new();
            let mut markers_seen = HashSet::new();
            loop {
                pan_playback_guard::check_current()?;
                requests += 1;
                if requests > SHARE_MAX_REQUESTS {
                    return Err("阿里云盘分享目录过大，未能完整列出文件，请使用更具体的分享目录".to_string());
                }
                let resp = client
                    .post(&list_url)
                    .header("x-share-token", &share_token)
                    .header("Referer", REFERER)
                    .header("Origin", ORIGIN)
                    .header("Accept", "application/json, text/plain, */*")
                    .json(&json!({
                        "share_id": share_id.trim(),
                        "parent_file_id": folder_id,
                        "limit": 100,
                        "order_by": "name",
                        "order_direction": "ASC",
                        "marker": marker,
                    }))
                    .send()
                    .await
                    .map_err(|e| format!("阿里云盘列分享目录失败：{}", e.without_url()))?;
                let status = resp.status().as_u16();
                let text = resp
                    .text()
                    .await
                    .map_err(|e| format!("读取阿里云盘分享目录响应失败：{}", e.without_url()))?;
                let parsed: Option<Value> = serde_json::from_str(&text).ok();
                if !(200..300).contains(&status) {
                    return Err(format_api_error(status, parsed.as_ref()));
                }
                let v = parsed.ok_or_else(|| "阿里云盘分享目录响应不是有效 JSON".to_string())?;
                let items = v
                    .get("items")
                    .and_then(Value::as_array)
                    .ok_or_else(|| "阿里云盘分享目录响应缺少 items 列表".to_string())?;

                for item in items {
                    let file_id = item
                        .get("file_id")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .unwrap_or("");
                    if file_id.is_empty() || file_id.chars().any(char::is_control) {
                        continue;
                    }
                    let name = item
                        .get("name")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .unwrap_or("");
                    let item_type = item.get("type").and_then(Value::as_str).unwrap_or("");
                    if item_type.eq_ignore_ascii_case("folder") {
                        if visited_folders.insert(file_id.to_string()) {
                            if depth >= SHARE_MAX_DEPTH {
                                return Err(
                                    "阿里云盘分享目录层级过深，未能完整列出文件，请使用更具体的分享目录"
                                        .to_string(),
                                );
                            }
                            folders.push_back((file_id.to_string(), depth + 1));
                        }
                    } else if item_type.eq_ignore_ascii_case("file")
                        && super::pan_drive::is_video_name(name)
                        && seen_files.insert(file_id.to_string())
                    {
                        let size = item
                            .get("size")
                            .and_then(|x| x.as_u64().or_else(|| x.as_str()?.parse().ok()))
                            .unwrap_or(0);
                        files.push(DriveEntry {
                            fid: file_id.to_string(),
                            name: name.to_string(),
                            size,
                            is_dir: false,
                            fid_token: None,
                        });
                    }
                }

                let next_marker = v
                    .get("next_marker")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                if next_marker.is_empty() {
                    break;
                }
                if !markers_seen.insert(next_marker.to_string()) {
                    return Err("阿里云盘分享分页游标未推进，请稍后重试".to_string());
                }
                marker = next_marker.to_string();
            }
        }

        if files.is_empty() {
            return Err("阿里云盘分享里没有可播放的视频文件".to_string());
        }
        Ok(ShareListing { files, share_token })
    })
    .await
    .map_err(|_| "阿里云盘分享文件列举超时，请稍后重试".to_string())?
}

pub async fn list_share_files(share_id: &str, passcode: &str) -> Result<Vec<DriveEntry>, String> {
    list_share_files_with_client(share_id, passcode, http_client()).await
}

pub(crate) async fn list_share_files_with_client(
    share_id: &str,
    passcode: &str,
    client: reqwest::Client,
) -> Result<Vec<DriveEntry>, String> {
    let ep = AliyunEndpoints::default();
    list_share_with(&client, &ep, share_id, passcode)
        .await
        .map(|listing| listing.files)
}

async fn ensure_temp_dir(
    client: &reqwest::Client,
    ep: &AliyunEndpoints,
    session: &mut AuthSession,
    drive_id: &str,
) -> Result<String, String> {
    pan_playback_guard::check_current()?;
    let url = format!(
        "{}/adrive/v2/file/createWithFolders",
        ep.api.trim_end_matches('/')
    );
    let v = post_authed_json(
        client,
        ep,
        session,
        &url,
        None,
        &json!({
            "drive_id": drive_id,
            "parent_file_id": "root",
            "name": TEMP_DIR_NAME,
            "check_name_mode": "refuse",
            "type": "folder",
        }),
    )
    .await?;
    let file_id = v
        .get("file_id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.chars().any(char::is_control))
        .ok_or_else(|| "阿里云盘未返回临时目录 file_id，不能安全转存".to_string())?;
    Ok(file_id.to_string())
}

async fn copy_share_file(
    client: &reqwest::Client,
    ep: &AliyunEndpoints,
    session: &mut AuthSession,
    share_id: &str,
    share_token: &str,
    file_id: &str,
    drive_id: &str,
    temp_dir_id: &str,
) -> Result<(String, String), String> {
    pan_playback_guard::check_current()?;
    let url = format!("{}/adrive/v2/file/copy", ep.api.trim_end_matches('/'));
    let v = post_authed_json(
        client,
        ep,
        session,
        &url,
        Some(share_token),
        &json!({
            "file_id": file_id,
            "share_id": share_id,
            "auto_rename": true,
            "to_parent_file_id": temp_dir_id,
            "to_drive_id": drive_id,
        }),
    )
    .await?;
    let copied_file_id = v
        .get("file_id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.chars().any(char::is_control))
        .ok_or_else(|| "阿里云盘转存未返回新文件 file_id".to_string())?
        .to_string();
    let copied_drive_id = v
        .get("drive_id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(drive_id)
        .to_string();
    remember_temp(&ep.api, session.account_id, &copied_drive_id, &copied_file_id);
    Ok((copied_drive_id, copied_file_id))
}

fn is_valid_media_url(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.chars().any(char::is_control) {
        return false;
    }
    reqwest::Url::parse(trimmed)
        .ok()
        .is_some_and(|u| matches!(u.scheme(), "http" | "https") && u.host_str().is_some())
}

fn playback_headers() -> Vec<(String, String)> {
    vec![
        ("Referer".to_string(), REFERER.to_string()),
        ("User-Agent".to_string(), UA.to_string()),
    ]
}

fn transcode_rank_and_label(template_id: &str) -> (u8, String) {
    match template_id.trim().to_ascii_uppercase().as_str() {
        "UHD" | "4K" => (1, "4K".to_string()),
        "QHD" | "2K" => (2, "2K".to_string()),
        "FHD" | "1080P" => (3, "1080P".to_string()),
        "HD" | "720P" => (4, "720P".to_string()),
        "SD" | "480P" => (5, "480P".to_string()),
        "LD" | "360P" => (6, "360P".to_string()),
        "" => (7, "转码".to_string()),
        other => (7, other.to_string()),
    }
}

async fn fetch_play_candidates(
    client: &reqwest::Client,
    ep: &AliyunEndpoints,
    session: &mut AuthSession,
    drive_id: &str,
    file_id: &str,
) -> Result<Vec<CspPlay>, String> {
    let mut candidates: Vec<(u8, CspPlay)> = Vec::new();
    let mut seen_urls = HashSet::new();
    let mut last_error: Option<String> = None;

    // 1. 原画直链（优先）
    let download_url_ep = format!("{}/v2/file/get_download_url", ep.api.trim_end_matches('/'));
    match post_authed_json(
        client,
        ep,
        session,
        &download_url_ep,
        None,
        &json!({
            "drive_id": drive_id,
            "file_id": file_id,
        }),
    )
    .await
    {
        Ok(v) => {
            if let Some(url) = v
                .get("url")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|u| is_valid_media_url(u))
            {
                if seen_urls.insert(url.to_string()) {
                    candidates.push((
                        0,
                        CspPlay {
                            url: url.to_string(),
                            headers: playback_headers(),
                            label: Some("原画".to_string()),
                        },
                    ));
                }
            }
        }
        Err(err) => {
            if err.starts_with("NEED_LOGIN:") {
                return Err(err);
            }
            last_error = Some(err);
        }
    }

    // 2. 转码播放流（多画质降序回退）
    let preview_url_ep = format!(
        "{}/v2/file/get_video_preview_play_info",
        ep.api.trim_end_matches('/')
    );
    match post_authed_json(
        client,
        ep,
        session,
        &preview_url_ep,
        None,
        &json!({
            "drive_id": drive_id,
            "file_id": file_id,
            "category": "live_transcoding",
            "template_id": "",
            "get_subtitle_info": true,
        }),
    )
    .await
    {
        Ok(v) => {
            if let Some(tasks) = v
                .get("video_preview_play_info")
                .and_then(|p| p.get("live_transcoding_task_list"))
                .and_then(Value::as_array)
            {
                for task in tasks {
                    let status_ok = task
                        .get("status")
                        .and_then(Value::as_str)
                        .is_none_or(|s| s.eq_ignore_ascii_case("finished"));
                    if !status_ok {
                        continue;
                    }
                    let Some(url) = task
                        .get("url")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|u| is_valid_media_url(u))
                    else {
                        continue;
                    };
                    if !seen_urls.insert(url.to_string()) {
                        continue;
                    }
                    let template_id = task
                        .get("template_id")
                        .and_then(Value::as_str)
                        .unwrap_or("");
                    let (rank, label) = transcode_rank_and_label(template_id);
                    candidates.push((
                        rank,
                        CspPlay {
                            url: url.to_string(),
                            headers: playback_headers(),
                            label: Some(label),
                        },
                    ));
                }
            }
        }
        Err(err) => {
            if err.starts_with("NEED_LOGIN:") {
                return Err(err);
            }
            if last_error.is_none() {
                last_error = Some(err);
            }
        }
    }

    candidates.sort_by_key(|(rank, _)| *rank);
    let plays: Vec<CspPlay> = candidates.into_iter().map(|(_, play)| play).collect();
    if plays.is_empty() {
        return Err(last_error.unwrap_or_else(|| {
            "阿里云盘未返回可用播放地址（可能正在转码或账号受限），请稍后重试".to_string()
        }));
    }
    Ok(plays)
}

async fn purge_previous(
    client: &reqwest::Client,
    ep: &AliyunEndpoints,
    session: &mut AuthSession,
    target: &Option<PlaybackOwner>,
) {
    let entries: Vec<SavedTempFile> = temp_saved()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .iter()
        .filter(|saved| {
            saved.api_base == ep.api
                && saved.account == session.account_id
                && pan_playback_guard::cleanup_matches(&saved.owner, target)
        })
        .cloned()
        .collect();

    if entries.is_empty() {
        return;
    }

    let trash_url = format!("{}/v2/recyclebin/trash", ep.api.trim_end_matches('/'));
    let hard_delete_url = format!("{}/v3/file/delete", ep.api.trim_end_matches('/'));
    for saved in entries {
        let req_result = post_authed_json(
            client,
            ep,
            session,
            &trash_url,
            None,
            &json!({
                "drive_id": saved.drive_id,
                "file_id": saved.file_id,
            }),
        )
        .await;

        // 定向彻底销毁该临时转存副本（不占回收站配额，绝不触碰用户回收站其他私人文件；测试未配路由时静默忽略）
        let _ = post_authed_json(
            client,
            ep,
            session,
            &hard_delete_url,
            None,
            &json!({
                "drive_id": saved.drive_id,
                "file_id": saved.file_id,
                "permanently": true,
            }),
        )
        .await;

        let should_forget = match &req_result {
            Ok(_) => true,
            Err(err) => {
                err.contains("HTTP 404")
                    || err.contains("HTTP 410")
                    || err.contains("NotFound")
            }
        };

        if should_forget {
            temp_saved()
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .retain(|entry| {
                    !(entry.api_base == saved.api_base
                        && entry.account == saved.account
                        && entry.owner == saved.owner
                        && entry.drive_id == saved.drive_id
                        && entry.file_id == saved.file_id)
                });
            crate::applog::write_file_log(
                "PAN",
                &format!("[ALI-PLAY] 已彻底清理上次临时转存 file_id={}", saved.file_id),
            );
        } else if let Err(err) = req_result {
            crate::applog::write_file_log(
                "PAN",
                &format!(
                    "[ALI-PLAY] 清理临时转存失败 file_id={}：{err}",
                    saved.file_id
                ),
            );
        }
    }
}

/// 列出并彻底删除 `sourin-temp` 专用目录内的全部残留条目（排除其他活跃播放会话）。
pub(crate) async fn sweep_temp_dir_all(
    client: &reqwest::Client,
    ep: &AliyunEndpoints,
    session: &mut AuthSession,
    drive_id: &str,
    temp_dir_id: &str,
) -> usize {
    if temp_dir_id.trim().is_empty() || temp_dir_id == "root" {
        return 0;
    }
    let active_fids: HashSet<String> = {
        let cur_owner = pan_playback_guard::current_owner();
        temp_saved()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .filter(|s| {
                s.api_base == ep.api
                    && s.account == session.account_id
                    && s.owner.is_some()
                    && s.owner != cur_owner
            })
            .map(|s| s.file_id.clone())
            .collect()
    };

    let list_url = format!("{}/adrive/v3/file/list", ep.api.trim_end_matches('/'));
    let Ok(v) = post_authed_json(
        client,
        ep,
        session,
        &list_url,
        None,
        &json!({
            "drive_id": drive_id,
            "parent_file_id": temp_dir_id,
            "limit": 100,
            "order_by": "name",
            "order_direction": "ASC",
            "marker": "",
        }),
    )
    .await
    else {
        return 0;
    };
    let Some(items) = v.get("items").and_then(Value::as_array) else {
        return 0;
    };
    let trash_url = format!("{}/v2/recyclebin/trash", ep.api.trim_end_matches('/'));
    let hard_delete_url = format!("{}/v3/file/delete", ep.api.trim_end_matches('/'));
    let mut cleaned = 0usize;

    for item in items {
        let Some(fid) = item
            .get("file_id")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty() && *s != temp_dir_id)
        else {
            continue;
        };
        if active_fids.contains(fid) {
            continue;
        }
        let tr = post_authed_json(
            client,
            ep,
            session,
            &trash_url,
            None,
            &json!({"drive_id": drive_id, "file_id": fid}),
        )
        .await;
        let hd = post_authed_json(
            client,
            ep,
            session,
            &hard_delete_url,
            None,
            &json!({"drive_id": drive_id, "file_id": fid, "permanently": true}),
        )
        .await;
        if tr.is_ok() || hd.is_ok() {
            cleaned += 1;
            temp_saved()
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .retain(|s| !(s.api_base == ep.api && s.account == session.account_id && s.file_id == fid));
        }
    }
    if cleaned > 0 {
        crate::applog::write_file_log(
            "PAN",
            &format!("[ALI-PLAY] 已彻底清空 sourin-temp 中 {cleaned} 个历史残留临时文件"),
        );
    }
    cleaned
}

/// 供 `PanAli` 个人网盘使用：自动解析并缓存 `default_drive_id` / `resource_drive_id`（兼容 Web PDS 与 OpenAPI）。
pub(crate) async fn resolve_personal_drive_id_with(
    client: &reqwest::Client,
    ep: &AliyunEndpoints,
    openapi_base: &str,
    cred: PanCredential,
    persist_refresh: bool,
) -> Result<(String, String), String> {
    let mut session = AuthSession::from_credential(cred, persist_refresh)?;
    session.ensure_fresh(client, ep).await?;

    if let Some(cached) = get_cached_drive_id(&ep.user, &session.tokens.access_token)
        .or_else(|| get_cached_drive_id(openapi_base, &session.tokens.access_token))
    {
        return Ok((session.tokens.access_token, cached));
    }

    // 1. Web PDS user/get（账号中心扫码登录产出的 Bearer token 标准端点）
    for url in [
        format!("{}/v2/user/get", ep.user.trim_end_matches('/')),
        format!("{}/adrive/v2/user/get", ep.api.trim_end_matches('/')),
        format!("{}/adrive/v1.0/user/get", openapi_base.trim_end_matches('/')),
    ] {
        if let Ok(v) = post_authed_json(client, ep, &mut session, &url, None, &json!({})).await {
            if let Some(drive_id) = extract_drive_id(&v) {
                put_cached_drive_id(&ep.user, &session.tokens.access_token, &drive_id);
                put_cached_drive_id(openapi_base, &session.tokens.access_token, &drive_id);
                return Ok((session.tokens.access_token, drive_id));
            }
        }
    }

    Err("阿里云盘用户信息缺少 drive_id，请检查登录态或在源配置中提供 drive_id".to_string())
}

/// 供 `PanAli` 个人网盘使用：直接播放个人网盘文件（原画直链置顶 + 多档转码 HLS 回退/并列，兼容 Web PDS 与 OpenAPI）。
pub(crate) async fn play_personal_file_with(
    client: &reqwest::Client,
    ep: &AliyunEndpoints,
    openapi_base: &str,
    cred: PanCredential,
    explicit_drive_id: &str,
    file_id: &str,
    persist_refresh: bool,
) -> Result<Vec<CspPlay>, String> {
    let mut session = AuthSession::from_credential(cred.clone(), persist_refresh)?;
    let drive_id = if !explicit_drive_id.trim().is_empty() {
        session.ensure_fresh(client, ep).await?;
        explicit_drive_id.trim().to_string()
    } else {
        let (tok, did) =
            resolve_personal_drive_id_with(client, ep, openapi_base, cred, persist_refresh).await?;
        session.tokens.access_token = tok;
        did
    };

    // 1. 优先尝试 Web PDS 播放链（get_download_url + get_video_preview_play_info）
    if let Ok(plays) = fetch_play_candidates(client, ep, &mut session, &drive_id, file_id).await {
        if !plays.is_empty() {
            return Ok(plays);
        }
    }

    // 2. 兼容 OpenAPI 端点（openFile/getDownloadUrl + openFile/getVideoPreviewPlayInfo）
    let mut candidates: Vec<(u8, CspPlay)> = Vec::new();
    let mut seen_urls = HashSet::new();
    let mut last_err = None;
    let base = openapi_base.trim_end_matches('/');

    let dl_ep = format!("{base}/adrive/v1.0/openFile/getDownloadUrl");
    match post_authed_json(
        client,
        ep,
        &mut session,
        &dl_ep,
        None,
        &json!({"drive_id": drive_id, "file_id": file_id}),
    )
    .await
    {
        Ok(v) => {
            if let Some(url) = v
                .get("url")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|u| is_valid_media_url(u))
            {
                if seen_urls.insert(url.to_string()) {
                    candidates.push((
                        0,
                        CspPlay {
                            url: url.to_string(),
                            headers: playback_headers(),
                            label: Some("原画".to_string()),
                        },
                    ));
                }
            }
        }
        Err(e) => {
            if e.starts_with("NEED_LOGIN:") {
                return Err(e);
            }
            last_err = Some(e);
        }
    }

    let pv_ep = format!("{base}/adrive/v1.0/openFile/getVideoPreviewPlayInfo");
    match post_authed_json(
        client,
        ep,
        &mut session,
        &pv_ep,
        None,
        &json!({
            "drive_id": drive_id,
            "file_id": file_id,
            "category": "live_transcoding",
            "template_id": "",
            "get_subtitle_info": true,
        }),
    )
    .await
    {
        Ok(v) => {
            if let Some(tasks) = v
                .get("video_preview_play_info")
                .and_then(|p| p.get("live_transcoding_task_list"))
                .and_then(Value::as_array)
            {
                for task in tasks {
                    let status_ok = task
                        .get("status")
                        .and_then(Value::as_str)
                        .is_none_or(|s| s.eq_ignore_ascii_case("finished"));
                    if !status_ok {
                        continue;
                    }
                    let Some(url) = task
                        .get("url")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|u| is_valid_media_url(u))
                    else {
                        continue;
                    };
                    if !seen_urls.insert(url.to_string()) {
                        continue;
                    }
                    let tpl = task.get("template_id").and_then(Value::as_str).unwrap_or("");
                    let (rank, label) = transcode_rank_and_label(tpl);
                    candidates.push((
                        rank,
                        CspPlay {
                            url: url.to_string(),
                            headers: playback_headers(),
                            label: Some(label),
                        },
                    ));
                }
            }
        }
        Err(e) => {
            if candidates.is_empty() && e.starts_with("NEED_LOGIN:") {
                return Err(e);
            }
            if last_err.is_none() {
                last_err = Some(e);
            }
        }
    }

    candidates.sort_by_key(|(rank, _)| *rank);
    let plays: Vec<CspPlay> = candidates.into_iter().map(|(_, p)| p).collect();
    if plays.is_empty() {
        return Err(last_err.unwrap_or_else(|| {
            "阿里云盘未返回可用播放地址（可能正在转码或账号受限），请稍后重试".to_string()
        }));
    }
    Ok(plays)
}

pub async fn purge_for_owner(target: Option<PlaybackOwner>) {
    let Some(cred) = crate::pan_auth::load(PanKind::Aliyun) else {
        return;
    };
    let Ok(mut session) = AuthSession::from_credential(cred, true) else {
        return;
    };
    let _mutation = pan_playback_guard::mutation_lock("aliyun").await;
    purge_previous(&http_client(), &AliyunEndpoints::default(), &mut session, &target).await;
}

pub async fn resolve_selected(
    share_id: &str,
    passcode: &str,
    fid: Option<&str>,
    spec: &EpisodeSpec,
) -> Result<Vec<CspPlay>, String> {
    let cred = crate::pan_auth::load(PanKind::Aliyun);
    resolve_selected_with(
        &AliyunEndpoints::default(),
        cred,
        share_id,
        passcode,
        fid,
        spec,
        true,
    )
    .await
}

pub async fn resolve_selected_with(
    ep: &AliyunEndpoints,
    credential: Option<PanCredential>,
    share_id: &str,
    passcode: &str,
    fid: Option<&str>,
    spec: &EpisodeSpec,
    persist_refresh: bool,
) -> Result<Vec<CspPlay>, String> {
    pan_playback_guard::check_current()?;
    let cred = credential.ok_or_else(need_login_missing)?;
    let mut session = AuthSession::from_credential(cred, persist_refresh)?;
    let client = http_client();

    let listing = list_share_with(&client, ep, share_id, passcode).await?;
    let selected = super::pan_episode_select::pick_episode_file(spec, &listing.files, fid)?;
    let drive_id = resolve_drive_id(&client, ep, &mut session).await?;

    let _mutation = pan_playback_guard::mutation_lock("aliyun").await;
    pan_playback_guard::check_current()?;
    purge_previous(&client, ep, &mut session, &pan_playback_guard::current_owner()).await;
    pan_playback_guard::check_current()?;

    let temp_dir_id = ensure_temp_dir(&client, ep, &mut session, &drive_id).await?;
    if !STARTUP_TEMP_SWEPT.swap(true, std::sync::atomic::Ordering::SeqCst) {
        sweep_temp_dir_all(&client, ep, &mut session, &drive_id, &temp_dir_id).await;
    }
    let (copied_drive_id, copied_file_id) = match copy_share_file(
        &client,
        ep,
        &mut session,
        share_id.trim(),
        &listing.share_token,
        &selected.fid,
        &drive_id,
        &temp_dir_id,
    )
    .await
    {
        Ok(copied) => copied,
        Err(err) if is_storage_quota_error("", &err) => {
            crate::applog::write_file_log(
                "PAN",
                "[ALI-PLAY] 转存触发空间不足，启动紧急清空 sourin-temp 历史残留并重试 1 次",
            );
            sweep_temp_dir_all(&client, ep, &mut session, &drive_id, &temp_dir_id).await;
            pan_playback_guard::check_current()?;
            match copy_share_file(
                &client,
                ep,
                &mut session,
                share_id.trim(),
                &listing.share_token,
                &selected.fid,
                &drive_id,
                &temp_dir_id,
            )
            .await
            {
                Ok(copied) => copied,
                Err(retry_err) if is_storage_quota_error("", &retry_err) => {
                    return Err(QUOTA_FULL_HINT.to_string());
                }
                Err(retry_err) => return Err(retry_err),
            }
        }
        Err(err) => return Err(err),
    };

    let plays = fetch_play_candidates(&client, ep, &mut session, &copied_drive_id, &copied_file_id)
        .await?;
    pan_playback_guard::check_current()?;
    Ok(plays)
}

#[cfg(test)]
thread_local! {
    static TEST_ENDPOINTS: std::cell::RefCell<Option<AliyunEndpoints>> = const {
        std::cell::RefCell::new(None)
    };
}

#[cfg(test)]
pub(crate) struct TestEndpointGuard {
    previous: Option<AliyunEndpoints>,
    _thread_bound: std::marker::PhantomData<std::rc::Rc<()>>,
}

#[cfg(test)]
impl Drop for TestEndpointGuard {
    fn drop(&mut self) {
        TEST_ENDPOINTS.with(|slot| *slot.borrow_mut() = self.previous.take());
    }
}

#[cfg(test)]
pub(crate) fn debug_override_endpoints(ep: AliyunEndpoints) -> TestEndpointGuard {
    let previous = TEST_ENDPOINTS.with(|slot| slot.replace(Some(ep)));
    TestEndpointGuard {
        previous,
        _thread_bound: std::marker::PhantomData,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::to_bytes;
    use axum::extract::Request;
    use axum::http::StatusCode;
    use axum::response::IntoResponse;
    use axum::Router;
    use std::sync::{Arc, Mutex as StdMutex};

    fn test_cred(cookie: &str, expires_at: Option<i64>) -> PanCredential {
        PanCredential {
            kind: PanKind::Aliyun,
            account: "测试阿里号".to_string(),
            cookie: cookie.to_string(),
            saved_at: 1_700_000_000,
            expires_at,
        }
    }

    #[test]
    fn credential_parsing_handles_kv_and_bare_token() {
        let parsed = parse_credential("access_token=AT123; refresh_token=RT456").unwrap();
        assert_eq!(parsed.access_token, "AT123");
        assert_eq!(parsed.refresh_token.as_deref(), Some("RT456"));
        assert_eq!(
            access_token_of("access_token=Bearer AT789; refresh_token=RT"),
            Some("AT789".to_string())
        );

        let bare = parse_credential("BARE_TOKEN_VALUE").unwrap();
        assert_eq!(bare.access_token, "BARE_TOKEN_VALUE");
        assert_eq!(bare.refresh_token, None);

        let bearer_bare = parse_credential("Bearer BARE_2").unwrap();
        assert_eq!(bearer_bare.access_token, "BARE_2");

        let only_rt = parse_credential("refresh_token=ONLY_RT").unwrap();
        assert_eq!(only_rt.access_token, "");
        assert_eq!(only_rt.refresh_token.as_deref(), Some("ONLY_RT"));
        assert_eq!(access_token_of("refresh_token=ONLY_RT"), None);

        assert!(parse_credential("").is_none());
        assert!(parse_credential("   ").is_none());
        assert!(parse_credential("foo=bar").is_none());
    }

    #[tokio::test]
    async fn missing_credential_returns_need_login_aliyun() {
        let err = resolve_selected_with(
            &AliyunEndpoints::with_base("http://127.0.0.1:1"),
            None,
            "share123",
            "",
            None,
            &EpisodeSpec::default(),
            false,
        )
        .await
        .expect_err("未登录必须返回 NEED_LOGIN");
        assert_eq!(err, "NEED_LOGIN:aliyun|请先在账号中心登录阿里云盘");
    }

    #[tokio::test]
    async fn full_pipeline_refresh_list_copy_play_and_trash() {
        let log: Arc<StdMutex<Vec<String>>> = Arc::new(StdMutex::new(Vec::new()));
        let log_srv = log.clone();

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());

        let app = Router::new().fallback(move |req: Request| {
            let log = log_srv.clone();
            async move {
                let path = req.uri().path().to_string();
                let auth = req
                    .headers()
                    .get("authorization")
                    .and_then(|v| v.to_str().ok())
                    .unwrap_or("")
                    .to_string();
                let share_token = req
                    .headers()
                    .get("x-share-token")
                    .and_then(|v| v.to_str().ok())
                    .unwrap_or("")
                    .to_string();
                let bytes = to_bytes(req.into_body(), 65536).await.unwrap();
                let body: Value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
                log.lock().unwrap().push(format!("{path}|{auth}|{share_token}"));

                match path.as_str() {
                    "/v2/share_link/get_share_token" => {
                        assert_eq!(body["share_id"], "s_ali_1");
                        assert_eq!(body["share_pwd"], "6688");
                        (StatusCode::OK, json!({"share_token": "ST_OK"}).to_string()).into_response()
                    }
                    "/adrive/v2/file/list_by_share" => {
                        assert_eq!(share_token, "ST_OK");
                        let parent = body["parent_file_id"].as_str().unwrap_or("");
                        let marker = body["marker"].as_str().unwrap_or("");
                        if parent == "root" && marker.is_empty() {
                            (
                                StatusCode::OK,
                                json!({
                                    "items": [
                                        {"file_id": "dir_s1", "name": "第一季", "type": "folder"},
                                        {"file_id": "nfo_1", "name": "readme.txt", "type": "file", "size": 120}
                                    ],
                                    "next_marker": "page2"
                                })
                                .to_string(),
                            )
                                .into_response()
                        } else if parent == "root" && marker == "page2" {
                            (
                                StatusCode::OK,
                                json!({
                                    "items": [
                                        {"file_id": "vid_01", "name": "第01集.mkv", "type": "file", "size": 1000}
                                    ],
                                    "next_marker": ""
                                })
                                .to_string(),
                            )
                                .into_response()
                        } else if parent == "dir_s1" {
                            (
                                StatusCode::OK,
                                json!({
                                    "items": [
                                        {"file_id": "vid_02", "name": "第02集.mp4", "type": "file", "size": 2000}
                                    ],
                                    "next_marker": ""
                                })
                                .to_string(),
                            )
                                .into_response()
                        } else {
                            (StatusCode::NOT_FOUND, "{}").into_response()
                        }
                    }
                    "/v2/user/get" => {
                        if auth == "Bearer EXPIRED_AT" {
                            return (
                                StatusCode::UNAUTHORIZED,
                                json!({"code": "AccessTokenExpired", "message": "expired"})
                                    .to_string(),
                            )
                                .into_response();
                        }
                        assert_eq!(auth, "Bearer FRESH_AT");
                        (
                            StatusCode::OK,
                            json!({
                                "default_drive_id": "drv_default",
                                "resource_drive_id": "drv_resource"
                            })
                            .to_string(),
                        )
                            .into_response()
                    }
                    "/v2/account/token" => {
                        assert_eq!(body["grant_type"], "refresh_token");
                        assert_eq!(body["refresh_token"], "OLD_RT");
                        (
                            StatusCode::OK,
                            json!({
                                "access_token": "FRESH_AT",
                                "refresh_token": "NEW_RT",
                                "expires_in": 7200
                            })
                            .to_string(),
                        )
                            .into_response()
                    }
                    "/adrive/v2/file/createWithFolders" => {
                        assert_eq!(auth, "Bearer FRESH_AT");
                        assert_eq!(body["drive_id"], "drv_resource");
                        assert_eq!(body["parent_file_id"], "root");
                        assert_eq!(body["name"], "sourin-temp");
                        assert_eq!(body["check_name_mode"], "refuse");
                        (StatusCode::CREATED, json!({"file_id": "temp_dir_1"}).to_string())
                            .into_response()
                    }
                    "/adrive/v2/file/copy" => {
                        assert_eq!(auth, "Bearer FRESH_AT");
                        assert_eq!(share_token, "ST_OK");
                        assert_eq!(body["file_id"], "vid_02");
                        assert_eq!(body["to_parent_file_id"], "temp_dir_1");
                        assert_eq!(body["to_drive_id"], "drv_resource");
                        (
                            StatusCode::OK,
                            json!({"drive_id": "drv_resource", "file_id": "copied_vid_02"})
                                .to_string(),
                        )
                            .into_response()
                    }
                    "/v2/file/get_download_url" => {
                        assert_eq!(body["drive_id"], "drv_resource");
                        assert_eq!(body["file_id"], "copied_vid_02");
                        (
                            StatusCode::OK,
                            json!({"url": "https://cdn.alipan.example/original.mp4"}).to_string(),
                        )
                            .into_response()
                    }
                    "/v2/file/get_video_preview_play_info" => {
                        (
                            StatusCode::OK,
                            json!({
                                "video_preview_play_info": {
                                    "live_transcoding_task_list": [
                                        {"template_id": "HD", "status": "finished", "url": "https://cdn.alipan.example/720p.m3u8"},
                                        {"template_id": "UHD", "status": "finished", "url": "https://cdn.alipan.example/4k.m3u8"},
                                        {"template_id": "FHD", "status": "finished", "url": "https://cdn.alipan.example/1080p.m3u8"},
                                        {"template_id": "QHD", "status": "running", "url": "https://cdn.alipan.example/not_ready.m3u8"}
                                    ]
                                }
                            })
                            .to_string(),
                        )
                            .into_response()
                    }
                    "/v2/recyclebin/trash" => {
                        assert_eq!(body["drive_id"], "drv_resource");
                        assert_eq!(body["file_id"], "copied_vid_02");
                        (StatusCode::NO_CONTENT, "").into_response()
                    }
                    _ => (StatusCode::NOT_FOUND, "{}").into_response(),
                }
            }
        });

        let server = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        let ep = AliyunEndpoints::with_base(base);
        let owner = PlaybackOwner {
            consumer: "ali-full-pipeline-test".to_string(),
            generation: 1,
        };
        pan_playback_guard::register(Some(owner.clone())).unwrap();

        let plays = pan_playback_guard::with_scope(Some(owner.clone()), async {
            resolve_selected_with(
                &ep,
                Some(test_cred("access_token=EXPIRED_AT; refresh_token=OLD_RT", None)),
                "s_ali_1",
                "6688",
                None,
                &EpisodeSpec {
                    title: "第2集".to_string(),
                    order: Some(2),
                },
                false,
            )
            .await
        })
        .await
        .expect("全链路应成功");

        assert_eq!(plays.len(), 4);
        assert_eq!(plays[0].label.as_deref(), Some("原画"));
        assert_eq!(plays[0].url, "https://cdn.alipan.example/original.mp4");
        assert_eq!(plays[1].label.as_deref(), Some("4K"));
        assert_eq!(plays[1].url, "https://cdn.alipan.example/4k.m3u8");
        assert_eq!(plays[2].label.as_deref(), Some("1080P"));
        assert_eq!(plays[2].url, "https://cdn.alipan.example/1080p.m3u8");
        assert_eq!(plays[3].label.as_deref(), Some("720P"));
        assert_eq!(plays[3].url, "https://cdn.alipan.example/720p.m3u8");
        for play in &plays {
            assert!(play
                .headers
                .iter()
                .any(|(k, v)| k == "Referer" && v == "https://www.alipan.com/"));
            assert!(play.headers.iter().any(|(k, _)| k == "User-Agent"));
        }

        // 验证清理出口通过 recyclebin/trash 回收已登记的临时转存文件
        let mut session = AuthSession::from_credential(
            test_cred("access_token=FRESH_AT; refresh_token=OLD_RT", None),
            false,
        )
        .unwrap();
        purge_previous(&http_client(), &ep, &mut session, &Some(owner)).await;

        let calls = log.lock().unwrap().clone();
        assert!(calls.iter().any(|c| c.starts_with("/v2/account/token|")));
        assert!(calls.iter().any(|c| c.starts_with("/v2/recyclebin/trash|")));

        server.abort();
        let _ = server.await;
    }

    #[tokio::test]
    async fn transcode_fallback_works_when_download_url_fails() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());

        let app = Router::new().fallback(|req: Request| async move {
            match req.uri().path() {
                "/v2/share_link/get_share_token" => {
                    (StatusCode::OK, json!({"share_token": "ST_FALLBACK"}).to_string())
                        .into_response()
                }
                "/adrive/v2/file/list_by_share" => (
                    StatusCode::OK,
                    json!({
                        "items": [{"file_id": "v1", "name": "电影.mp4", "type": "file", "size": 500}],
                        "next_marker": ""
                    })
                    .to_string(),
                )
                    .into_response(),
                "/v2/user/get" => (
                    StatusCode::OK,
                    json!({"default_drive_id": "drv_1"}).to_string(),
                )
                    .into_response(),
                "/adrive/v2/file/createWithFolders" => {
                    (StatusCode::OK, json!({"file_id": "tmp_1"}).to_string()).into_response()
                }
                "/adrive/v2/file/copy" => (
                    StatusCode::OK,
                    json!({"drive_id": "drv_1", "file_id": "cp_1"}).to_string(),
                )
                    .into_response(),
                "/v2/file/get_download_url" => (
                    StatusCode::FORBIDDEN,
                    json!({"code": "Forbidden", "message": "download disabled"}).to_string(),
                )
                    .into_response(),
                "/v2/file/get_video_preview_play_info" => (
                    StatusCode::OK,
                    json!({
                        "video_preview_play_info": {
                            "live_transcoding_task_list": [
                                {"template_id": "FHD", "status": "finished", "url": "https://cdn.alipan.example/only_1080p.m3u8"}
                            ]
                        }
                    })
                    .to_string(),
                )
                    .into_response(),
                _ => (StatusCode::NOT_FOUND, "{}").into_response(),
            }
        });

        let server = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        let ep = AliyunEndpoints::with_base(base);
        let plays = resolve_selected_with(
            &ep,
            Some(test_cred("access_token=TOK_FB", None)),
            "share_fb",
            "",
            None,
            &EpisodeSpec::default(),
            false,
        )
        .await
        .expect("原画失败时应回退到转码流");

        assert_eq!(plays.len(), 1);
        assert_eq!(plays[0].label.as_deref(), Some("1080P"));
        assert_eq!(plays[0].url, "https://cdn.alipan.example/only_1080p.m3u8");

        server.abort();
        let _ = server.await;
    }

    #[tokio::test]
    async fn quota_exhausted_sweeps_sourin_temp_and_retries_once_or_reports_friendly_hint() {
        use std::sync::atomic::{AtomicUsize, Ordering};

        assert!(is_storage_quota_error("QuotaExhausted.Drive", ""));
        assert!(is_storage_quota_error("DriveSpaceFull", ""));
        assert!(is_storage_quota_error("", "网盘容量不足"));
        assert!(!is_storage_quota_error("NotFound", "file not found"));

        let copy_calls = Arc::new(AtomicUsize::new(0));
        let hard_deleted: Arc<StdMutex<Vec<String>>> = Arc::new(StdMutex::new(Vec::new()));
        let copy_srv = copy_calls.clone();
        let del_srv = hard_deleted.clone();

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());

        let app = Router::new().fallback(move |req: Request| {
            let copy_srv = copy_srv.clone();
            let del_srv = del_srv.clone();
            async move {
                let path = req.uri().path().to_string();
                let bytes = to_bytes(req.into_body(), 65536).await.unwrap();
                let body: Value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
                match path.as_str() {
                    "/v2/share_link/get_share_token" => {
                        (StatusCode::OK, json!({"share_token": "ST_Q"}).to_string()).into_response()
                    }
                    "/adrive/v2/file/list_by_share" => (
                        StatusCode::OK,
                        json!({
                            "items": [{"file_id": "v_q", "name": "4k.mkv", "type": "file", "size": 9000}],
                            "next_marker": ""
                        })
                        .to_string(),
                    )
                        .into_response(),
                    "/v2/user/get" => {
                        (StatusCode::OK, json!({"resource_drive_id": "drv_q"}).to_string()).into_response()
                    }
                    "/adrive/v2/file/createWithFolders" => {
                        (StatusCode::OK, json!({"file_id": "tmp_q"}).to_string()).into_response()
                    }
                    "/adrive/v3/file/list" => {
                        assert_eq!(body["parent_file_id"], "tmp_q");
                        (
                            StatusCode::OK,
                            json!({
                                "items": [
                                    {"file_id": "stale_old_1", "name": "old1.mkv", "type": "file"},
                                    {"file_id": "stale_old_2", "name": "old2.mkv", "type": "file"}
                                ]
                            })
                            .to_string(),
                        )
                            .into_response()
                    }
                    "/v2/recyclebin/trash" => (StatusCode::NO_CONTENT, "").into_response(),
                    "/v3/file/delete" => {
                        if let Some(fid) = body["file_id"].as_str() {
                            del_srv.lock().unwrap().push(fid.to_string());
                        }
                        (StatusCode::NO_CONTENT, "").into_response()
                    }
                    "/adrive/v2/file/copy" => {
                        let n = copy_srv.fetch_add(1, Ordering::SeqCst);
                        if n == 0 {
                            (
                                StatusCode::FORBIDDEN,
                                json!({"code": "QuotaExhausted.Drive", "message": "The drive space is full"})
                                    .to_string(),
                            )
                                .into_response()
                        } else {
                            (
                                StatusCode::OK,
                                json!({"drive_id": "drv_q", "file_id": "copied_after_sweep"}).to_string(),
                            )
                                .into_response()
                        }
                    }
                    "/v2/file/get_download_url" => (
                        StatusCode::OK,
                        json!({"url": "https://cdn.alipan.example/recovered.mkv"}).to_string(),
                    )
                        .into_response(),
                    "/v2/file/get_video_preview_play_info" => (StatusCode::OK, "{}").into_response(),
                    _ => (StatusCode::NOT_FOUND, "{}").into_response(),
                }
            }
        });
        let server = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        // 预先置为 true，专门检验 copy 报 QuotaExhausted.Drive 时的紧急腾挪重试分支
        STARTUP_TEMP_SWEPT.store(true, std::sync::atomic::Ordering::SeqCst);
        let ep = AliyunEndpoints::with_base(base);
        let plays = resolve_selected_with(
            &ep,
            Some(test_cred("access_token=TOK_Q", None)),
            "share_q",
            "",
            None,
            &EpisodeSpec::default(),
            false,
        )
        .await
        .expect("空间不足清空 sourin-temp 后自动重试应成功");

        assert_eq!(plays[0].url, "https://cdn.alipan.example/recovered.mkv");
        assert_eq!(copy_calls.load(Ordering::SeqCst), 2);
        let deleted = hard_deleted.lock().unwrap().clone();
        assert!(deleted.contains(&"stale_old_1".to_string()));
        assert!(deleted.contains(&"stale_old_2".to_string()));

        server.abort();
        let _ = server.await;
    }
}

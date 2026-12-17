//! 站点源登录凭据管理与登录协议层。
//! 凭据仅保存在系统钥匙串（遵循 `SOURIN_KEYRING_SERVICE` 隔离命名空间），不写入数据目录。

use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::Serialize;
use serde_json::Value;

use crate::model::ProviderManifest;

const KEYRING_SERVICE: &str = "dsh-media-client-site-account";
const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
                  (KHTML, like Gecko) Chrome/151.0.0.0 Safari/537.36";
const LOGIN_TIMEOUT: Duration = Duration::from_secs(20);
const JUYING_DEFAULT_HOST: &str = "https://www.jying.top";
const WN4K_DEFAULT_HOST: &str = "https://wn4k.com";

fn service_name() -> Result<String, String> {
    crate::credential_namespace::service_name(
        KEYRING_SERVICE,
        crate::credential_namespace::CredentialRole::SiteAccount,
    )
}

fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SiteAccountKind {
    Juying,
    Wn4k,
    RenRen,
    BiliYs,
}

impl SiteAccountKind {
    pub const ALL: [SiteAccountKind; 4] = [
        SiteAccountKind::Juying,
        SiteAccountKind::Wn4k,
        SiteAccountKind::RenRen,
        SiteAccountKind::BiliYs,
    ];

    pub fn code(self) -> &'static str {
        match self {
            Self::Juying => "juying",
            Self::Wn4k => "wn4k",
            Self::RenRen => "renren",
            Self::BiliYs => "bili_ys",
        }
    }

    pub fn from_code(raw: &str) -> Result<Self, String> {
        let normalized = raw.trim().to_ascii_lowercase();
        let normalized = normalized.strip_prefix("site:").unwrap_or(&normalized);
        match normalized {
            "juying" | "csp_juying" | "csp-juying" => Ok(Self::Juying),
            "wn4k" | "csp_wn4k" | "csp-wn4k" => Ok(Self::Wn4k),
            "renren" | "ren_ren" | "ren-ren" | "csp_renren" | "csp-renren" | "csp-ren-ren" => {
                Ok(Self::RenRen)
            }
            "bili_ys" | "biliys" | "bili-ys" | "csp_biliys" | "csp-biliys" | "csp-bili-ys" => {
                Ok(Self::BiliYs)
            }
            other => Err(format!("不支持的站点账号类型：{other}")),
        }
    }

    pub fn display(self) -> &'static str {
        match self {
            Self::Juying => "聚影资源",
            Self::Wn4k => "蜗牛 4K",
            Self::RenRen => "人人影视",
            Self::BiliYs => "哔哩影视",
        }
    }

    pub fn csp_class(self) -> &'static str {
        match self {
            Self::Juying => "Juying",
            Self::Wn4k => "Wn4k",
            Self::RenRen => "RenRen",
            Self::BiliYs => "BiliYS",
        }
    }

    pub fn auth_mode(self) -> &'static str {
        match self {
            Self::Juying => "password_or_token",
            Self::Wn4k => "password_or_cookie",
            Self::RenRen | Self::BiliYs => "cookie",
        }
    }

    pub fn credential_kind(self) -> &'static str {
        match self {
            Self::Juying => "token",
            Self::Wn4k | Self::RenRen | Self::BiliYs => "cookie",
        }
    }

    pub fn supports_password_login(self) -> bool {
        matches!(self, Self::Juying | Self::Wn4k)
    }

    pub fn reuse_scope(self) -> &'static str {
        match self {
            Self::Juying => "所有聚影站点源共享此登录态（列表、搜索与详情资源获取）",
            Self::Wn4k => "所有蜗牛 4K 站点源共享此登录态（详情网盘链接解锁）",
            Self::RenRen => "所有人人影视站点源共享此登录态（详情网盘链接访问）",
            Self::BiliYs => "所有哔哩影视站点源共享此登录态（优先使用源 ext Cookie，缺失时自动回退）",
        }
    }

    pub fn login_hint(self) -> &'static str {
        match self {
            Self::Juying => "使用聚影站点账号密码登录，或直接粘贴 Token 凭据",
            Self::Wn4k => "使用蜗牛 4K 账号密码登录，或直接粘贴浏览器 Cookie",
            Self::RenRen => "粘贴已登录的站点 Cookie 凭据，保存后立即在详情页复用",
            Self::BiliYs => "粘贴已登录的站点 Cookie 凭据，源未配置或拉取失败时自动复用",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SiteCredential {
    pub kind: SiteAccountKind,
    pub account: String,
    pub secret: String,
    pub saved_at: i64,
    pub expires_at: Option<i64>,
}

impl SiteCredential {
    pub fn is_expired(&self, now_ts: i64) -> bool {
        matches!(self.expires_at, Some(t) if now_ts >= t)
    }

    pub fn remaining(&self, now_ts: i64) -> Option<i64> {
        self.expires_at.map(|t| (t - now_ts).max(0))
    }
}

fn entry(kind: SiteAccountKind) -> Result<keyring::Entry, String> {
    keyring::Entry::new(&service_name()?, &format!("site/{}", kind.code()))
        .map_err(|e| format!("系统钥匙串不可用：{e}"))
}

fn encode(c: &SiteCredential) -> String {
    format!(
        "{}\u{1f}{}\u{1f}{}\u{1f}{}\u{1f}{}",
        c.kind.code(),
        c.saved_at,
        c.expires_at.map(|v| v.to_string()).unwrap_or_default(),
        c.account,
        c.secret,
    )
}

fn decode(raw: &str) -> Option<SiteCredential> {
    let parts: Vec<&str> = raw.split('\u{1f}').collect();
    if parts.len() != 5 {
        return None;
    }
    let kind = match parts[0] {
        "juying" => SiteAccountKind::Juying,
        "wn4k" => SiteAccountKind::Wn4k,
        "renren" => SiteAccountKind::RenRen,
        "bili_ys" => SiteAccountKind::BiliYs,
        _ => return None,
    };
    let saved_at = parts[1].parse().ok()?;
    let expires_at = if parts[2].is_empty() {
        None
    } else {
        Some(parts[2].parse().ok()?)
    };
    Some(SiteCredential {
        kind,
        account: parts[3].to_string(),
        secret: parts[4].to_string(),
        saved_at,
        expires_at,
    })
}

fn sanitize_account(raw: &str) -> String {
    raw.trim()
        .chars()
        .filter(|c| !c.is_control())
        .collect()
}

fn validate_secret(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("凭据内容为空".to_string());
    }
    if trimmed.chars().any(|c| c == '\u{1f}' || c == '\r' || c == '\n') {
        return Err("凭据包含非法换行或分隔符，请移除后重试".to_string());
    }
    Ok(trimmed.to_string())
}

/// 保存站点源凭据至系统钥匙串（空 secret 视为清除）。
pub fn save(cred: &SiteCredential) -> Result<(), String> {
    let cleaned_secret = cred.secret.trim();
    if cleaned_secret.is_empty() {
        return clear(cred.kind);
    }
    let secret = validate_secret(cleaned_secret)?;
    let normalized = SiteCredential {
        kind: cred.kind,
        account: sanitize_account(&cred.account),
        secret,
        saved_at: cred.saved_at,
        expires_at: cred.expires_at,
    };

    #[cfg(test)]
    if test_store_save(&normalized) {
        return Ok(());
    }

    let e = entry(normalized.kind)?;
    e.set_password(&encode(&normalized))
        .map_err(|e| format!("写入系统钥匙串失败：{e}"))
}

/// 读取站点源凭据（无记录或钥匙串不可用返回 None）。
pub fn load(kind: SiteAccountKind) -> Option<SiteCredential> {
    #[cfg(test)]
    if let Some(overridden) = test_store_load(kind) {
        return overridden;
    }

    let e = entry(kind).ok()?;
    let raw = e.get_password().ok()?;
    decode(&raw).filter(|c| !c.secret.trim().is_empty())
}

/// 读取未过期且非空的站点源敏感凭据（token/cookie），供各 CSP 源复用。
pub fn load_secret(kind: SiteAccountKind) -> Option<String> {
    load(kind)
        .filter(|c| !c.is_expired(now()))
        .map(|c| c.secret)
        .filter(|s| !s.trim().is_empty())
}

/// 清除系统钥匙串中的站点源凭据。
pub fn clear(kind: SiteAccountKind) -> Result<(), String> {
    #[cfg(test)]
    if test_store_clear(kind) {
        return Ok(());
    }

    let e = entry(kind)?;
    match e.delete_credential() {
        Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
        Err(_) => Err("系统钥匙串删除失败，请重试注销".into()),
    }
}

/// 探测系统钥匙串是否可用。
pub fn keyring_available() -> bool {
    #[cfg(test)]
    if test_store_active() {
        return true;
    }

    let Ok(service) = service_name() else {
        return false;
    };
    match keyring::Entry::new(&service, "__probe__") {
        Ok(e) => match e.get_password() {
            Ok(_) => true,
            Err(keyring::Error::NoEntry) => true,
            Err(_) => false,
        },
        Err(_) => false,
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SiteAccountRow {
    pub kind: &'static str,
    pub kind_name: &'static str,
    pub csp_class: &'static str,
    pub auth_mode: &'static str,
    pub logged_in: bool,
    pub account: String,
    pub expired: bool,
    pub keyring_available: bool,
    pub reuse_scope: &'static str,
    pub login_hint: &'static str,
    pub matched_providers: Vec<String>,
    pub matched_names: Vec<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SiteAuthStatus {
    pub accounts: Vec<SiteAccountRow>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProviderAccountRow {
    pub id: String,
    pub name: String,
    pub kind: String,
    pub enabled: bool,
    pub login_required: bool,
    pub login_supported: bool,
    pub login_needs_username: bool,
    pub login_qr_supported: bool,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SiteActionResult {
    pub kind: &'static str,
    pub kind_name: &'static str,
    pub logged_in: bool,
    pub account: String,
    pub message: String,
}

fn contains_token(haystack: &str, token: &str) -> bool {
    for (idx, _) in haystack.match_indices(token) {
        let before_ok = haystack[..idx]
            .chars()
            .next_back()
            .map(|c| !c.is_ascii_alphanumeric() && c != '_')
            .unwrap_or(true);
        let after_ok = haystack[idx + token.len()..]
            .chars()
            .next()
            .map(|c| !c.is_ascii_alphanumeric() && c != '_')
            .unwrap_or(true);
        if before_ok && after_ok {
            return true;
        }
    }
    false
}

pub fn manifest_matches_kind(manifest: &ProviderManifest, kind: SiteAccountKind) -> bool {
    let id = manifest.id.trim().to_ascii_lowercase();
    let id_matched = match kind {
        SiteAccountKind::Juying => id == "csp-juying" || id.starts_with("csp-juying-"),
        SiteAccountKind::Wn4k => id == "csp-wn4k" || id.starts_with("csp-wn4k-"),
        SiteAccountKind::RenRen => {
            id == "csp-ren-ren"
                || id == "csp-renren"
                || id.starts_with("csp-ren-ren-")
                || id.starts_with("csp-renren-")
        }
        SiteAccountKind::BiliYs => {
            id == "csp-bili-ys"
                || id == "csp-biliys"
                || id.starts_with("csp-bili-ys-")
                || id.starts_with("csp-biliys-")
        }
    };
    if id_matched {
        return true;
    }

    if let Some(desc) = manifest.description.as_deref() {
        let api_token = format!("csp_{}", kind.csp_class());
        let class_note = format!("（{} 的", kind.csp_class());
        if contains_token(desc, &api_token) || desc.contains(&class_note) {
            return true;
        }
    }
    false
}

fn is_pan_provider(manifest: &ProviderManifest) -> bool {
    let id = manifest.id.trim().to_ascii_lowercase();
    if id == "csp-pan"
        || id.starts_with("csp-pan-")
        || id.starts_with("csp-pan")
        || id.starts_with("pan-")
    {
        return true;
    }
    if let Some(desc) = manifest.description.as_deref() {
        if desc.contains("csp_Pan") || desc.contains("（Pan") {
            return true;
        }
    }
    false
}

pub fn command_status(manifests: &[ProviderManifest]) -> SiteAuthStatus {
    let keyring_ok = keyring_available();
    let ts = now();
    let accounts = SiteAccountKind::ALL
        .into_iter()
        .map(|kind| {
            let cred = load(kind);
            let mut matched_ids = Vec::new();
            let mut matched_names = Vec::new();
            for m in manifests {
                if manifest_matches_kind(m, kind) {
                    matched_ids.push(m.id.clone());
                    matched_names.push(m.name.clone());
                }
            }
            SiteAccountRow {
                kind: kind.code(),
                kind_name: kind.display(),
                csp_class: kind.csp_class(),
                auth_mode: kind.auth_mode(),
                logged_in: cred.is_some(),
                account: cred.as_ref().map(|c| c.account.clone()).unwrap_or_default(),
                expired: cred.as_ref().map(|c| c.is_expired(ts)).unwrap_or(false),
                keyring_available: keyring_ok,
                reuse_scope: kind.reuse_scope(),
                login_hint: kind.login_hint(),
                matched_providers: matched_ids,
                matched_names,
            }
        })
        .collect();
    SiteAuthStatus { accounts }
}

/// 汇总已安装且支持或需要登录的非网盘源，供账号中心展示。
pub fn collect_login_provider_accounts(manifests: &[ProviderManifest]) -> Vec<ProviderAccountRow> {
    manifests
        .iter()
        .filter(|m| {
            (m.capabilities.login_required || m.capabilities.login_supported)
                && !is_pan_provider(m)
        })
        .map(|m| ProviderAccountRow {
            id: m.id.clone(),
            name: m.name.clone(),
            kind: m.kind.clone(),
            enabled: m.enabled.unwrap_or(true),
            login_required: m.capabilities.login_required,
            login_supported: m.capabilities.login_supported,
            login_needs_username: m.capabilities.login_needs_username,
            login_qr_supported: m.capabilities.login_qr_supported,
        })
        .collect()
}

fn resolve_host(host: Option<&str>, default_host: &str) -> Result<String, String> {
    match host.map(str::trim).filter(|s| !s.is_empty()) {
        None => Ok(default_host.to_string()),
        Some(raw) => {
            if !raw.starts_with("http://") && !raw.starts_with("https://") {
                return Err("站点地址必须以 http:// 或 https:// 开头".to_string());
            }
            Ok(raw.trim_end_matches('/').to_string())
        }
    }
}

fn extract_json_str<'a>(v: &'a Value, path: &[&str]) -> Option<&'a str> {
    let mut cur = v;
    for key in path {
        cur = cur.get(*key)?;
    }
    cur.as_str().map(str::trim).filter(|s| !s.is_empty())
}

fn sanitize_remote_message(raw: &str, secret_inputs: &[&str]) -> String {
    let mut cleaned: String = raw
        .trim()
        .chars()
        .map(|c| if c == '\r' || c == '\n' { ' ' } else { c })
        .take(160)
        .collect();
    for secret in secret_inputs {
        if !secret.is_empty() && cleaned.contains(secret) {
            cleaned = cleaned.replace(secret, "***");
        }
    }
    cleaned
}

fn merge_set_cookies(headers: &reqwest::header::HeaderMap) -> Option<String> {
    let mut pairs: Vec<(String, String)> = Vec::new();
    for value in headers.get_all(reqwest::header::SET_COOKIE) {
        let Ok(raw) = value.to_str() else {
            continue;
        };
        let first = raw.split(';').next().unwrap_or("").trim();
        let Some((name, val)) = first.split_once('=') else {
            continue;
        };
        let name = name.trim();
        let val = val.trim();
        if name.is_empty() || val.is_empty() || val.eq_ignore_ascii_case("deleted") {
            continue;
        }
        if let Some(existing) = pairs.iter_mut().find(|(k, _)| k == name) {
            existing.1 = val.to_string();
        } else {
            pairs.push((name.to_string(), val.to_string()));
        }
    }
    if pairs.is_empty() {
        return None;
    }
    Some(
        pairs
            .into_iter()
            .map(|(k, v)| format!("{k}={v}"))
            .collect::<Vec<_>>()
            .join("; "),
    )
}

async fn login_juying(
    account: &str,
    password: &str,
    host: Option<&str>,
) -> Result<SiteActionResult, String> {
    let base = resolve_host(host, JUYING_DEFAULT_HOST)?;
    let url = format!("{base}/api/app/login/");
    let client = reqwest::Client::builder()
        .user_agent(UA)
        .timeout(LOGIN_TIMEOUT)
        .no_proxy()
        .build()
        .map_err(|e| format!("初始化登录客户端失败：{e}"))?;
    let resp = client
        .post(&url)
        .header(reqwest::header::ACCEPT, "application/json")
        .header(reqwest::header::REFERER, format!("{base}/"))
        .json(&serde_json::json!({
            "username": account,
            "password": password,
        }))
        .send()
        .await
        .map_err(|e| format!("聚影资源登录请求失败：{e}"))?;
    let status = resp.status();
    let text = resp
        .text()
        .await
        .map_err(|e| format!("读取聚影资源登录响应失败：{e}"))?;
    let json = serde_json::from_str::<Value>(&text).ok();
    let remote_msg = json
        .as_ref()
        .and_then(|v| {
            extract_json_str(v, &["message"])
                .or_else(|| extract_json_str(v, &["msg"]))
                .or_else(|| extract_json_str(v, &["error"]))
                .or_else(|| extract_json_str(v, &["data", "message"]))
        })
        .map(|m| sanitize_remote_message(m, &[password]));

    if !status.is_success() {
        let detail = remote_msg.unwrap_or_else(|| format!("HTTP {}", status.as_u16()));
        return Err(format!("聚影资源登录失败：{detail}"));
    }
    let Some(v) = json else {
        return Err("聚影资源登录响应格式异常（非 JSON）".to_string());
    };
    if let Some(st) = extract_json_str(&v, &["status"]) {
        if !st.eq_ignore_ascii_case("success") && !st.eq_ignore_ascii_case("ok") {
            let detail = remote_msg.unwrap_or_else(|| format!("status={st}"));
            return Err(format!("聚影资源登录失败：{detail}"));
        }
    }
    let token = extract_json_str(&v, &["token"])
        .or_else(|| extract_json_str(&v, &["access_token"]))
        .or_else(|| extract_json_str(&v, &["data", "token"]))
        .or_else(|| extract_json_str(&v, &["data", "access_token"]))
        .ok_or_else(|| {
            let detail = remote_msg.unwrap_or_else(|| "响应未返回有效令牌".to_string());
            format!("聚影资源登录失败：{detail}")
        })?;
    let display_account = extract_json_str(&v, &["user", "username"])
        .or_else(|| extract_json_str(&v, &["user", "nickname"]))
        .or_else(|| extract_json_str(&v, &["data", "user", "username"]))
        .or_else(|| extract_json_str(&v, &["data", "user", "nickname"]))
        .or_else(|| extract_json_str(&v, &["username"]))
        .unwrap_or(account);
    let display_account = sanitize_account(display_account);
    let cred = SiteCredential {
        kind: SiteAccountKind::Juying,
        account: display_account.clone(),
        secret: token.to_string(),
        saved_at: now(),
        expires_at: None,
    };
    save(&cred)?;
    log::info!(
        "site_auth: login ok kind={} secret_len={}",
        SiteAccountKind::Juying.code(),
        cred.secret.len()
    );
    Ok(SiteActionResult {
        kind: SiteAccountKind::Juying.code(),
        kind_name: SiteAccountKind::Juying.display(),
        logged_in: true,
        account: display_account,
        message: "聚影资源登录成功".to_string(),
    })
}

async fn login_wn4k(
    account: &str,
    password: &str,
    host: Option<&str>,
) -> Result<SiteActionResult, String> {
    let base = resolve_host(host, WN4K_DEFAULT_HOST)?;
    let url = format!("{base}/user/login.html");
    let client = reqwest::Client::builder()
        .user_agent(UA)
        .timeout(LOGIN_TIMEOUT)
        .redirect(reqwest::redirect::Policy::none())
        .no_proxy()
        .build()
        .map_err(|e| format!("初始化登录客户端失败：{e}"))?;
    let resp = client
        .post(&url)
        .header(reqwest::header::ACCEPT, "application/json, text/html, */*")
        .header(reqwest::header::REFERER, format!("{base}/user/login/"))
        .header("X-Requested-With", "XMLHttpRequest")
        .form(&[("user_name", account), ("user_pwd", password)])
        .send()
        .await
        .map_err(|e| format!("蜗牛 4K 登录请求失败：{e}"))?;
    let status = resp.status();
    let cookie_header = merge_set_cookies(resp.headers());
    let text = resp
        .text()
        .await
        .map_err(|e| format!("读取蜗牛 4K 登录响应失败：{e}"))?;
    let json = serde_json::from_str::<Value>(&text).ok();
    let remote_msg = json
        .as_ref()
        .and_then(|v| {
            extract_json_str(v, &["msg"])
                .or_else(|| extract_json_str(v, &["message"]))
                .or_else(|| extract_json_str(v, &["error"]))
        })
        .map(|m| sanitize_remote_message(m, &[password]));

    if status.is_client_error() || status.is_server_error() {
        let detail = remote_msg.unwrap_or_else(|| format!("HTTP {}", status.as_u16()));
        return Err(format!("蜗牛 4K 登录失败：{detail}"));
    }
    if let Some(v) = json.as_ref() {
        if let Some(code) = v.get("code").and_then(|c| c.as_i64()) {
            if code != 1 && code != 0 && code != 200 {
                let detail = remote_msg.unwrap_or_else(|| format!("code={code}"));
                return Err(format!("蜗牛 4K 登录失败：{detail}"));
            }
        }
    }
    let Some(cookie) = cookie_header else {
        let detail = remote_msg.unwrap_or_else(|| "响应未返回有效会话 Cookie".to_string());
        return Err(format!("蜗牛 4K 登录失败：{detail}"));
    };
    let display_account = sanitize_account(account);
    let cred = SiteCredential {
        kind: SiteAccountKind::Wn4k,
        account: display_account.clone(),
        secret: cookie,
        saved_at: now(),
        expires_at: None,
    };
    save(&cred)?;
    log::info!(
        "site_auth: login ok kind={} secret_len={}",
        SiteAccountKind::Wn4k.code(),
        cred.secret.len()
    );
    Ok(SiteActionResult {
        kind: SiteAccountKind::Wn4k.code(),
        kind_name: SiteAccountKind::Wn4k.display(),
        logged_in: true,
        account: display_account,
        message: "蜗牛 4K 登录成功".to_string(),
    })
}

/// 站点账号密码登录（支持 Juying 与 Wn4k；其余类型返回明确指引）。
pub async fn command_login(
    kind_code: &str,
    account: &str,
    password: &str,
    host: Option<&str>,
) -> Result<SiteActionResult, String> {
    let kind = SiteAccountKind::from_code(kind_code)?;
    let account = account.trim();
    if account.is_empty() {
        return Err("账号不能为空".to_string());
    }
    if password.is_empty() {
        return Err("密码不能为空".to_string());
    }
    match kind {
        SiteAccountKind::Juying => login_juying(account, password, host).await,
        SiteAccountKind::Wn4k => login_wn4k(account, password, host).await,
        SiteAccountKind::RenRen | SiteAccountKind::BiliYs => Err(format!(
            "{} 暂不支持账号密码登录，请保存站点 Cookie 凭据",
            kind.display()
        )),
    }
}

/// 手动保存站点源凭据（Token 或 Cookie）至系统钥匙串。
pub fn command_save(
    kind_code: &str,
    account: &str,
    secret: &str,
) -> Result<SiteActionResult, String> {
    let kind = SiteAccountKind::from_code(kind_code)?;
    let cleaned_secret = validate_secret(secret)?;
    let display_account = sanitize_account(account);
    let cred = SiteCredential {
        kind,
        account: display_account.clone(),
        secret: cleaned_secret,
        saved_at: now(),
        expires_at: None,
    };
    save(&cred)?;
    log::info!(
        "site_auth: saved kind={} secret_len={}",
        kind.code(),
        cred.secret.len()
    );
    Ok(SiteActionResult {
        kind: kind.code(),
        kind_name: kind.display(),
        logged_in: true,
        account: display_account,
        message: format!("已保存 {} 登录凭据", kind.display()),
    })
}

/// 退出指定站点源账号并清除系统钥匙串条目。
pub fn command_logout(kind_code: &str) -> Result<SiteActionResult, String> {
    let kind = SiteAccountKind::from_code(kind_code)?;
    clear(kind)?;
    log::info!("site_auth: cleared kind={}", kind.code());
    Ok(SiteActionResult {
        kind: kind.code(),
        kind_name: kind.display(),
        logged_in: false,
        account: String::new(),
        message: format!("已退出 {} 账号", kind.display()),
    })
}

#[cfg(test)]
thread_local! {
    static TEST_CREDENTIALS: std::cell::RefCell<Option<Vec<SiteCredential>>> = const {
        std::cell::RefCell::new(None)
    };
}

#[cfg(test)]
fn test_store_active() -> bool {
    TEST_CREDENTIALS.with(|slot| slot.borrow().is_some())
}

#[cfg(test)]
fn test_store_load(kind: SiteAccountKind) -> Option<Option<SiteCredential>> {
    TEST_CREDENTIALS.with(|slot| {
        slot.borrow().as_ref().map(|all| {
            all.iter()
                .find(|c| c.kind == kind && !c.secret.trim().is_empty())
                .cloned()
        })
    })
}

#[cfg(test)]
fn test_store_save(cred: &SiteCredential) -> bool {
    TEST_CREDENTIALS.with(|slot| {
        let mut guard = slot.borrow_mut();
        let Some(all) = guard.as_mut() else {
            return false;
        };
        if let Some(existing) = all.iter_mut().find(|c| c.kind == cred.kind) {
            *existing = cred.clone();
        } else {
            all.push(cred.clone());
        }
        true
    })
}

#[cfg(test)]
fn test_store_clear(kind: SiteAccountKind) -> bool {
    TEST_CREDENTIALS.with(|slot| {
        let mut guard = slot.borrow_mut();
        let Some(all) = guard.as_mut() else {
            return false;
        };
        all.retain(|c| c.kind != kind);
        true
    })
}

#[cfg(test)]
pub(crate) struct TestCredentialGuard {
    previous: Option<Vec<SiteCredential>>,
    _thread_bound: std::marker::PhantomData<std::rc::Rc<()>>,
}

#[cfg(test)]
impl Drop for TestCredentialGuard {
    fn drop(&mut self) {
        TEST_CREDENTIALS.with(|slot| *slot.borrow_mut() = self.previous.take());
    }
}

/// 线程局部凭据存储覆盖，测试期间完全隔离系统钥匙串。
#[cfg(test)]
pub(crate) fn debug_override_credentials(credentials: Vec<SiteCredential>) -> TestCredentialGuard {
    let previous = TEST_CREDENTIALS.with(|slot| slot.replace(Some(credentials)));
    TestCredentialGuard {
        previous,
        _thread_bound: std::marker::PhantomData,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{Capabilities, ProviderManifest};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    fn sample_manifest(id: &str, name: &str, kind: &str, desc: Option<&str>, caps: Capabilities) -> ProviderManifest {
        ProviderManifest {
            id: id.to_string(),
            name: name.to_string(),
            version: "1.0.0".to_string(),
            kind: kind.to_string(),
            description: desc.map(str::to_string),
            icon: None,
            id_prefixes: Vec::new(),
            capabilities: caps,
            hidden: false,
            cover_headers: Vec::new(),
            config: Vec::new(),
            api_version: 1,
            theme_color: None,
            working: true,
            broken_reason: None,
            enabled: Some(true),
        }
    }

    #[test]
    fn encode_decode_roundtrips_all_kinds_verbatim() {
        for kind in SiteAccountKind::ALL {
            let cred = SiteCredential {
                kind,
                account: "alice@example.com".to_string(),
                secret: r#"sid=123; token="a=b;c""#.to_string(),
                saved_at: 1_760_000_000,
                expires_at: Some(1_760_003_600),
            };
            let decoded = decode(&encode(&cred)).expect("every site kind must decode");
            assert_eq!(decoded, cred);
        }
        assert!(decode("").is_none());
        assert!(decode("unknown\u{1f}1\u{1f}\u{1f}a\u{1f}s").is_none());
        assert!(decode("juying\u{1f}not-a-number\u{1f}\u{1f}a\u{1f}s").is_none());
    }

    #[test]
    fn service_name_uses_site_account_namespace_suffix() {
        let _ = crate::credential_namespace::CredentialRole::SiteAccount;
        let name = service_name().expect("default or valid env service name");
        if let Ok(base) = std::env::var("SOURIN_KEYRING_SERVICE") {
            assert_eq!(name, format!("{base}-site-account"));
        } else {
            assert_eq!(name, KEYRING_SERVICE);
        }
    }

    #[test]
    fn save_load_clear_and_expiration_work_in_isolated_store() {
        let _guard = debug_override_credentials(Vec::new());
        assert!(load(SiteAccountKind::Juying).is_none());
        assert!(load_secret(SiteAccountKind::Juying).is_none());

        let res = command_save("juying", "u1", "tok_live_1").expect("save should succeed");
        assert!(res.logged_in);
        assert_eq!(res.account, "u1");
        let res_json = serde_json::to_string(&res).unwrap();
        assert!(!res_json.contains("tok_live_1"), "result must never echo secret");
        assert_eq!(load_secret(SiteAccountKind::Juying).as_deref(), Some("tok_live_1"));

        // 过期凭据不会通过 load_secret 复用
        save(&SiteCredential {
            kind: SiteAccountKind::BiliYs,
            account: "expired_u".to_string(),
            secret: "SESSDATA=old".to_string(),
            saved_at: 100,
            expires_at: Some(200),
        })
        .unwrap();
        assert!(load(SiteAccountKind::BiliYs).is_some());
        assert!(load_secret(SiteAccountKind::BiliYs).is_none());

        let out = command_logout("juying").expect("logout should succeed");
        assert!(!out.logged_in);
        assert!(load(SiteAccountKind::Juying).is_none());
    }

    #[test]
    fn status_matches_builtin_and_imported_csp_and_filters_pan_providers() {
        let _guard = debug_override_credentials(vec![SiteCredential {
            kind: SiteAccountKind::Wn4k,
            account: "wn_user".to_string(),
            secret: "PHPSESSID=abc".to_string(),
            saved_at: now(),
            expires_at: None,
        }]);
        let manifests = vec![
            sample_manifest(
                "csp-juying",
                "Juying",
                "tvbox",
                Some("由 TVBox 配置导入（Juying 的 Rust 重写实现）：csp_Juying"),
                Capabilities::default(),
            ),
            sample_manifest(
                "csp-juying-deadbeef",
                "聚影导入源",
                "tvbox",
                Some("由 TVBox 配置导入（Juying 的 Rust 重写实现）：csp_Juying"),
                Capabilities::default(),
            ),
            sample_manifest(
                "csp-wn4k",
                "蜗牛4K",
                "tvbox",
                Some("由 TVBox 配置导入（Wn4k 的 Rust 重写实现）：csp_Wn4k"),
                Capabilities::default(),
            ),
            sample_manifest(
                "csp-bili-9999",
                "普通源",
                "tvbox",
                Some("由 TVBox 配置导入（Bili 的 Rust 重写实现）：csp_Bili"),
                Capabilities::default(),
            ),
            sample_manifest(
                "csp-biliys-1234",
                "哔哩影视导入",
                "tvbox",
                Some("由 TVBox 配置导入（BiliYS 的 Rust 重写实现）：csp_BiliYS"),
                Capabilities::default(),
            ),
            sample_manifest(
                "csp-pan-quark",
                "夸克网盘",
                "tvbox",
                Some("由 TVBox 配置导入（PanQuark 的 Rust 重写实现）：csp_PanQuark"),
                Capabilities {
                    login_required: true,
                    login_supported: true,
                    ..Default::default()
                },
            ),
            sample_manifest(
                "plugin-media-a",
                "示例登录源",
                "plugin",
                None,
                Capabilities {
                    login_supported: true,
                    login_needs_username: false,
                    login_qr_supported: true,
                    ..Default::default()
                },
            ),
        ];

        let status = command_status(&manifests);
        assert_eq!(status.accounts.len(), 4);
        let juying = status.accounts.iter().find(|r| r.kind == "juying").unwrap();
        assert_eq!(juying.auth_mode, "password_or_token");
        assert_eq!(juying.matched_providers.len(), 2);
        assert!(!juying.logged_in);

        let wn4k = status.accounts.iter().find(|r| r.kind == "wn4k").unwrap();
        assert_eq!(wn4k.auth_mode, "password_or_cookie");
        assert!(wn4k.logged_in);
        assert_eq!(wn4k.account, "wn_user");
        assert_eq!(wn4k.matched_providers, vec!["csp-wn4k".to_string()]);
        assert_eq!(wn4k.matched_names, vec!["蜗牛4K".to_string()]);

        let bili_ys = status.accounts.iter().find(|r| r.kind == "bili_ys").unwrap();
        assert_eq!(bili_ys.kind_name, "哔哩影视");
        assert_eq!(bili_ys.auth_mode, "cookie");
        assert_eq!(bili_ys.matched_providers, vec!["csp-biliys-1234".to_string()]);

        let provider_rows = collect_login_provider_accounts(&manifests);
        assert_eq!(provider_rows.len(), 1);
        assert_eq!(provider_rows[0].id, "plugin-media-a");
        assert_eq!(provider_rows[0].name, "示例登录源");
        assert!(!provider_rows[0].login_needs_username);
        assert!(provider_rows[0].login_qr_supported);
    }

    async fn spawn_single_response_server(raw_response: String) -> (String, tokio::task::JoinHandle<String>) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = format!("http://{}", listener.local_addr().unwrap());
        let handle = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = vec![0u8; 4096];
            let n = socket.read(&mut buf).await.unwrap_or(0);
            let req = String::from_utf8_lossy(&buf[..n]).to_string();
            let _ = socket.write_all(raw_response.as_bytes()).await;
            let _ = socket.shutdown().await;
            req
        });
        (addr, handle)
    }

    #[tokio::test]
    async fn juying_login_saves_token_and_masks_password_on_error() {
        let _guard = debug_override_credentials(Vec::new());
        let ok_body = r#"{"status":"success","token":"jy_tok_987","user":{"username":"jy_nick"}}"#;
        let ok_resp = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            ok_body.len(),
            ok_body
        );
        let (base, handle) = spawn_single_response_server(ok_resp).await;
        let result = command_login("juying", "alice", "s3cr3t!", Some(&base))
            .await
            .expect("juying login should succeed");
        let req_text = handle.await.unwrap();
        assert!(req_text.starts_with("POST /api/app/login/ HTTP/1.1"));
        assert!(result.logged_in);
        assert_eq!(result.account, "jy_nick");
        let json_out = serde_json::to_string(&result).unwrap();
        assert!(!json_out.contains("jy_tok_987"), "result must not leak token");
        assert_eq!(load_secret(SiteAccountKind::Juying).as_deref(), Some("jy_tok_987"));

        let err_body = r#"{"status":"error","message":"invalid password s3cr3t!"}"#;
        let err_resp = format!(
            "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            err_body.len(),
            err_body
        );
        let (err_base, err_handle) = spawn_single_response_server(err_resp).await;
        let err = command_login("juying", "alice", "s3cr3t!", Some(&err_base))
            .await
            .expect_err("401 must fail");
        err_handle.await.unwrap();
        assert!(!err.contains("s3cr3t!"), "error must never leak password: {err}");
    }

    #[tokio::test]
    async fn wn4k_login_merges_set_cookies_and_rejects_cookie_only_kinds() {
        let _guard = debug_override_credentials(Vec::new());
        let body = r#"{"code":1,"msg":"登录成功"}"#;
        let resp = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nSet-Cookie: PHPSESSID=s1; Path=/; HttpOnly\r\nSet-Cookie: user_id=42; Path=/\r\nSet-Cookie: PHPSESSID=s2; Path=/\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            body.len(),
            body
        );
        let (base, handle) = spawn_single_response_server(resp).await;
        let res = command_login("wn4k", "bob", "pw_secret", Some(&base))
            .await
            .expect("wn4k login should succeed");
        let req_text = handle.await.unwrap();
        assert!(req_text.starts_with("POST /user/login.html HTTP/1.1"));
        assert!(req_text.contains("user_name=bob"));
        assert!(res.logged_in);
        let json_out = serde_json::to_string(&res).unwrap();
        assert!(!json_out.contains("PHPSESSID"), "result must not leak cookie");
        assert_eq!(
            load_secret(SiteAccountKind::Wn4k).as_deref(),
            Some("PHPSESSID=s2; user_id=42")
        );

        let renren_err = command_login("renren", "bob", "pw", None)
            .await
            .expect_err("renren does not support password login");
        assert!(renren_err.contains("Cookie"));
        let bili_err = command_login("bili_ys", "bob", "pw", None)
            .await
            .expect_err("bili_ys does not support password login");
        assert!(bili_err.contains("Cookie"));
    }

    #[test]
    fn production_source_contains_no_file_writes() {
        let source = include_str!("site_auth.rs");
        let impl_part = source
            .split("#[cfg(test)]")
            .next()
            .expect("site_auth.rs should contain #[cfg(test)]");
        for forbidden in [
            "std::fs::write",
            "fs::write",
            "OpenOptions",
            "File::create",
            "tokio::fs",
        ] {
            assert!(
                !impl_part.contains(forbidden),
                "site_auth 实现区禁止文件写入调用：{forbidden}"
            );
        }
    }
}

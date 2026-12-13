//! Credentials never enter discovery JSON or default HTTP client headers.
use reqwest::{header::{HeaderMap, HeaderValue, AUTHORIZATION}, Client, StatusCode, Url};

fn entry() -> Result<keyring::Entry, String> {
    let service = crate::credential_namespace::service_name(
        "dsh-media-client-github-discovery", crate::credential_namespace::CredentialRole::GithubDiscovery,
    )?;
    keyring::Entry::new(&service, "github-token").map_err(|_| "无法打开系统凭据库".into())
}

pub(super) fn authorization(token: &str) -> Result<HeaderValue, String> {
    if !(1..=1024).contains(&token.len())
        || !token.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_') {
        return Err("请输入有效的 GitHub Token".into());
    }
    let mut header = HeaderValue::from_str(&format!("Bearer {token}"))
        .map_err(|_| "请输入有效的 GitHub Token")?;
    header.set_sensitive(true);
    Ok(header)
}

fn load_entry(entry: &keyring::Entry) -> Result<Option<String>, String> {
    match entry.get_password() {
        Ok(value) => { authorization(&value)?; Ok(Some(value)) }
        Err(keyring::Error::NoEntry) => Ok(None),
        Err(_) => Err("无法读取 GitHub Token，请检查系统凭据库".into()),
    }
}

pub(super) fn load() -> Result<Option<String>, String> {
    // Unit tests must never read the user's platform credentials.
    #[cfg(test)]
    { Ok(None) }
    #[cfg(not(test))]
    { load_entry(&entry()?) }
}

pub(super) fn authorization_for_scan(loaded: Result<Option<String>, String>) -> Option<HeaderValue> {
    loaded.ok().flatten().and_then(|value| authorization(&value).ok())
}

pub(super) fn save(token: &str) -> Result<(), String> {
    authorization(token)?;
    entry()?.set_password(token).map_err(|_| "无法保存 GitHub Token，原授权未更改".into())
}

pub(super) fn clear() -> Result<(), String> {
    match entry()?.delete_credential() {
        Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
        Err(_) => Err("无法移除 GitHub Token".into()),
    }
}

fn official_api(url: &Url) -> bool {
    url.scheme() == "https" && url.host_str() == Some("api.github.com")
        && url.port_or_known_default() == Some(443)
        && url.username().is_empty() && url.password().is_none()
}

pub(super) fn request(client: &Client, url: Url, token: Option<&HeaderValue>) -> reqwest::RequestBuilder {
    let use_token = official_api(&url);
    let request = client.get(url);
    match token.filter(|_| use_token) {
        Some(token) => request.header(AUTHORIZATION, token.clone()),
        None => request,
    }
}

pub(super) fn redirect_allowed(previous: &[Url], next: &Url) -> bool {
    !previous.iter().any(official_api) || official_api(next)
}

pub(super) fn http_error(url: &Url, status: StatusCode, headers: &HeaderMap) -> String {
    if !official_api(url) { return format!("HTTP {}", status.as_u16()); }
    if status == StatusCode::UNAUTHORIZED {
        return "GitHub Token 无效或已过期（HTTP 401），请更换或移除 Token".into();
    }
    if matches!(status, StatusCode::FORBIDDEN | StatusCode::TOO_MANY_REQUESTS) {
        let exhausted = headers.get("x-ratelimit-remaining").is_some_and(|v| v == "0");
        if exhausted || headers.contains_key("retry-after") || status == StatusCode::TOO_MANY_REQUESTS {
            let seconds = headers.get("retry-after").and_then(|v| v.to_str().ok())
                .and_then(|v| v.parse::<u64>().ok())
                .or_else(|| headers.get("x-ratelimit-reset").and_then(|v| v.to_str().ok())
                    .and_then(|v| v.parse::<u64>().ok())
                    .map(|reset| reset.saturating_sub(super::now() as u64)));
            let wait = seconds.filter(|s| *s > 0 && *s <= 86400)
                .map(|s| format!("，约 {} 分钟后再试", s.div_ceil(60)))
                .unwrap_or_else(|| "，请稍后重试".into());
            return format!("GitHub 请求额度已用完或触发限流（HTTP {}）{wait}", status.as_u16());
        }
        return "GitHub 拒绝请求（HTTP 403），请检查 Token 权限或稍后重试".into();
    }
    format!("GitHub 请求失败（HTTP {}）", status.as_u16())
}

#[cfg(test)]
#[path = "source_discovery_token_tests.rs"]
mod tests;

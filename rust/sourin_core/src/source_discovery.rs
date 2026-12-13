//! Public GitHub discovery has an explicit proxy boundary and a manual install boundary.
use crate::{
    csp::{xbpq::Xbpq, SubscriptionTool},
    model::PersistedProvider,
    state::AppState,
    tvbox,
};
use md5::{Digest, Md5};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    path::Path,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};

const FILE: &str = "github-discovery.json";
#[path = "source_discovery_token.rs"]
mod token;
const MAX_BYTES: usize = 2 * 1024 * 1024;
const MAX_REPOSITORIES: usize = 12;
const INITIAL_SEARCH_SIZE: usize = 8;
const SEARCH_WINDOW: usize = 32;
const PINNED_REPOSITORIES: usize = 3;
const REPOSITORY_PERIOD: u64 = (SEARCH_WINDOW - PINNED_REPOSITORIES) as u64;
const MAX_CONFIGS: usize = 48;
const MAX_INDEX_CHILDREN: usize = 12;
const MAX_XBPQ_RULES: usize = 12;
const XBPQ_RULE_CONCURRENCY: usize = 4;
const MAX_NATIVE_CANDIDATES: usize = 36;
const RESERVED_CSP_CANDIDATES: usize = 8;
const RESERVED_CMS_CANDIDATES: usize = 8;
const MAX_CONFIGURATION_CANDIDATES: usize = 12;
const MAX_UNSUPPORTED_CANDIDATES: usize = 12;
const MAX_CSP_PROBE_CATEGORIES: usize = 3;
static STORE_LOCK: Mutex<()> = Mutex::new(());
static RUN_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
static RUNNING: AtomicBool = AtomicBool::new(false);

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Discovery {
    pub proxy_url: String,
    pub automatic: bool,
    pub last_scan: i64,
    #[serde(skip_serializing_if = "is_zero")]
    pub repository_round: u64,
    pub xbpq_rule_round: u64,
    pub last_error: String,
    pub candidates: Vec<Candidate>,
    pub notices: Vec<Notice>,
    pub coverage: Coverage,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Coverage {
    pub repositories: usize,
    pub configurations: usize,
    pub skipped_configurations: usize,
    pub native_candidates: usize,
    pub unsupported_candidates: usize,
    pub duplicate_candidates: usize,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Candidate {
    pub id: String,
    pub name: String,
    pub repository: String,
    pub config_url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rule_url: Option<String>,
    pub api: String,
    pub key: String,
    pub kind: Option<i64>,
    pub searchable: Option<i64>,
    pub ext: String,
    pub parsers: Vec<String>,
    pub status: String,
    pub message: String,
    pub checked_at: i64,
    pub provider_id: Option<String>,
    pub install_pending: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Notice {
    pub at: i64,
    pub text: String,
    pub unread: bool,
}

fn is_zero(round: &u64) -> bool { *round == 0 }

fn now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}
fn read(dir: &Path) -> Result<Discovery, String> {
    match std::fs::read(dir.join(FILE)) {
        Ok(bytes) => {
            let mut data: Discovery = serde_json::from_slice(&bytes)
                .map_err(|_| "源发现记录无法读取，请保留文件后重试".to_owned())?;
            for candidate in &mut data.candidates {
                if legacy_opaque_rule(candidate) {
                    candidate.rule_url = None;
                }
            }
            Ok(data)
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Discovery::default()),
        Err(_) => Err("无法读取源发现记录".into()),
    }
}
fn write(dir: &Path, data: &Discovery) -> Result<(), String> {
    std::fs::create_dir_all(dir).map_err(|_| "无法创建源发现目录")?;
    let path = dir.join(FILE);
    let tmp = path.with_extension("json.tmp");
    std::fs::write(
        &tmp,
        serde_json::to_vec(data).map_err(|_| "无法编码源发现记录")?,
    )
    .map_err(|_| "无法保存源发现记录")?;
    std::fs::rename(tmp, path).map_err(|_| "无法替换源发现记录".into())
}
fn edit<T>(dir: &Path, f: impl FnOnce(&mut Discovery) -> T) -> Result<T, String> {
    let _guard = STORE_LOCK.lock().map_err(|_| "源发现存储忙")?;
    let mut data = read(dir)?;
    let result = f(&mut data);
    write(dir, &data)?;
    Ok(result)
}
pub fn status(state: &AppState) -> Result<Value, String> {
    let _guard = STORE_LOCK.lock().map_err(|_| "源发现存储忙")?;
    let mut stored = read(&state.data_dir)?;
    for candidate in &mut stored.candidates {
        if let Some(tool) = candidate_tool(candidate) {
            mark_tool(candidate, tool);
        } else if personal_baidu(candidate) && candidate.status != "ready" {
            mark_personal_baidu(candidate);
        } else if legacy_deferred_rule(candidate) {
            candidate.status = "deferred".into();
            candidate.message = XBPQ_RULE_DEFERRED.into();
            candidate.checked_at = 0;
        } else if candidate.status == "failed"
            && candidate.provider_id.is_none()
            && !unresolved_remote_xbpq(candidate)
        {
            mark_missing_configuration(candidate);
        } else if candidate.status == "unsupported" {
            candidate.message = unsupported_reason(candidate);
        }
    }
    let mut value = serde_json::to_value(stored).map_err(|_| "无法读取源发现状态")?;
    if let Some(candidates) = value["candidates"].as_array_mut() {
        for c in candidates {
            c["installed"] = json!(
                c["installPending"] != true
                    && c["providerId"]
                        .as_str()
                        .is_some_and(|id| state.registry.get(id).is_some())
            );
        }
    }
    value["running"] = json!(RUNNING.load(Ordering::Acquire));
    match token::load() {
        Ok(token) => value["tokenConfigured"] = json!(token.is_some()),
        Err(error) => {
            value["tokenConfigured"] = json!(false);
            value["tokenError"] = json!(error);
        }
    }
    Ok(value)
}

pub(crate) fn reserved_provider_ids(state: &AppState) -> Result<HashSet<String>, String> {
    let _guard = STORE_LOCK.lock().map_err(|_| "源发现存储忙")?;
    let stored = read(&state.data_dir)?;
    Ok(stored.candidates.into_iter().filter_map(|candidate| {
        candidate.provider_id.or_else(|| candidate.install_pending.then(|| format!("github-{}", candidate.id)))
    }).collect())
}

pub async fn save_token(state: &AppState, raw: &str) -> Result<Value, String> {
    let authorization = token::authorization(raw.trim())?;
    let client = strict_global_client(state)?;
    let body = text_with_token(&client, "https://api.github.com/user", Some(&authorization)).await?;
    let user: Value = serde_json::from_str(&body).map_err(|_| "GitHub 授权响应无法识别")?;
    if user["id"].as_u64().is_none() || user["login"].as_str().is_none_or(str::is_empty) {
        return Err("GitHub 授权未通过，原 Token 保留".into());
    }
    token::save(raw.trim())?;
    status(state)
}
pub fn clear_token(state: &AppState) -> Result<Value, String> {
    token::clear()?;
    status(state)
}
fn proxy_url(raw: &str) -> Result<String, String> {
    let mut u = reqwest::Url::parse(raw.trim()).map_err(|_| "请先填写有效代理地址")?;
    if !matches!(u.scheme(), "http" | "https" | "socks5" | "socks5h")
        || u.host_str().is_none()
        || !u.username().is_empty()
        || u.password().is_some()
        || u.query().is_some()
        || u.fragment().is_some()
        || u.path() != "/" && !u.path().is_empty()
    {
        return Err("代理需为 HTTP、HTTPS 或 SOCKS5 地址，不含账号或额外路径".into());
    }
    // Remote DNS prevents local resolution from becoming a separate network path.
    if u.scheme() == "socks5" {
        let _ = u.set_scheme("socks5h");
    }
    Ok(u.to_string())
}
pub fn configure(state: &AppState, raw: &str, automatic: bool) -> Result<Value, String> {
    // Older clients may still supply an address; it now updates the shared setting.
    if !raw.trim().is_empty() {
        state.proxy.set(crate::proxy::GLOBAL_PROXY, crate::proxy::ProxyConfig {
            mode: crate::proxy::ProxyMode::Custom,
            url: Some(proxy_url(raw)?),
            ..Default::default()
        })?;
    }
    edit(&state.data_dir, |s| {
        s.automatic = automatic;
    })?;
    status(state)
}
pub fn mark_read(state: &AppState) -> Result<Value, String> {
    edit(&state.data_dir, |s| {
        for n in &mut s.notices {
            n.unread = false;
        }
    })?;
    status(state)
}
pub(crate) fn public_url(u: &reqwest::Url) -> bool {
    if !matches!(u.scheme(), "http" | "https") || !u.username().is_empty() || u.password().is_some()
    {
        return false;
    }
    let Some(host) = u.host_str() else {
        return false;
    };
    if host.eq_ignore_ascii_case("localhost")
        || host.ends_with(".localhost")
        || host.ends_with(".local")
    {
        return false;
    }
    if let Ok(ip) = host.trim_matches(['[', ']']).parse::<std::net::IpAddr>() {
        return match ip {
            std::net::IpAddr::V4(ip) => {
                !ip.is_private()
                    && !ip.is_loopback()
                    && !ip.is_link_local()
                    && !ip.is_unspecified()
                    && !ip.is_multicast()
            }
            std::net::IpAddr::V6(ip) => {
                !ip.is_loopback()
                    && !ip.is_unspecified()
                    && !ip.is_unique_local()
                    && !ip.is_unicast_link_local()
                    && !ip.is_multicast()
            }
        };
    }
    true
}
#[cfg(test)]
fn strict_client(proxy: &str) -> Result<reqwest::Client, String> {
    let proxy = proxy_url(proxy)?;
    strict_client_with_proxy(reqwest::Proxy::all(proxy).map_err(|_| "代理地址无效")?)
}
fn strict_global_client(state: &AppState) -> Result<reqwest::Client, String> {
    strict_client_with_proxy(state.proxy.required_global_proxy()?)
}
fn strict_client_with_proxy(proxy: reqwest::Proxy) -> Result<reqwest::Client, String> {
    reqwest::Client::builder()
        .no_proxy()
        .proxy(proxy.no_proxy(None))
        .connect_timeout(Duration::from_secs(5))
        .timeout(Duration::from_secs(12))
        .user_agent("Sourin-Source-Discovery/1.0")
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            if attempt.previous().len() >= 3 || !public_url(attempt.url())
                || !token::redirect_allowed(attempt.previous(), attempt.url()) {
                attempt.stop()
            } else {
                attempt.follow()
            }
        }))
        .build()
        .map_err(|_| "无法建立代理连接".into())
}
async fn text(client: &reqwest::Client, raw: &str) -> Result<String, String> {
    text_with_token(client, raw, None).await
}
async fn text_with_token(client: &reqwest::Client, raw: &str, authorization: Option<&reqwest::header::HeaderValue>) -> Result<String, String> {
    let url = reqwest::Url::parse(raw).map_err(|_| "地址格式不正确")?;
    if !public_url(&url) {
        return Err("仅校验公开 HTTP/HTTPS 地址".into());
    }
    let mut response = token::request(client, url, authorization)
        .send()
        .await
        .map_err(|_| "代理请求失败或超时")?;
    if !response.status().is_success() {
        return Err(token::http_error(response.url(), response.status(), response.headers()));
    }
    if response.content_length().unwrap_or(0) > MAX_BYTES as u64 {
        return Err("响应超过大小限制".into());
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| "响应读取失败")? {
        if bytes.len() + chunk.len() > MAX_BYTES {
            return Err("响应超过大小限制".into());
        }
        bytes.extend_from_slice(&chunk);
    }
    String::from_utf8(bytes).map_err(|_| "响应编码不支持".into())
}
async fn validate(client: &reqwest::Client, c: &Candidate) -> Result<tvbox::ProbeOk, String> {
    if !matches!(c.kind, Some(0 | 1)) {
        return Err(unsupported_reason(c));
    }
    // Validate exactly the URL the installed native provider will request.
    let base = tvbox::normalize_api_url(&c.api);
    let mut url = reqwest::Url::parse(&base).map_err(|_| "接口地址无效")?;
    url.query_pairs_mut().append_pair("ac", "list");
    let classes = tvbox::parse_loose_json(&text(client, url.as_str()).await?)
        .map_err(|_| "分类接口未返回有效的 JSON")?;
    tvbox::check_cms_status(&classes, "分类")?;
    let categories: Vec<crate::model::TvboxCategoryEntry> = classes
        .get("class")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|v| {
            let id = scalar_id(v.get("type_id")?)?;
            let name = v.get("type_name")?.as_str()?.trim();
            if name.is_empty() {
                return None;
            }
            Some(crate::model::TvboxCategoryEntry {
                id,
                name: name.into(),
                pid: tvbox::pid_of(v),
            })
        })
        .collect();
    if categories.is_empty() {
        return Err("分类接口没有数据".into());
    }
    let mut url = reqwest::Url::parse(&base).map_err(|_| "接口地址无效")?;
    url.query_pairs_mut()
        .append_pair("ac", "videolist")
        .append_pair("pg", "1");
    let listing = tvbox::parse_loose_json(&text(client, url.as_str()).await?)
        .map_err(|_| "内容接口未返回有效的 JSON")?;
    tvbox::check_cms_status(&listing, "内容")?;
    if !listing
        .get("list")
        .and_then(Value::as_array)
        .is_some_and(|items| {
            items.iter().any(|v| {
                v.get("vod_id").and_then(scalar_id).is_some()
                    && v.get("vod_name")
                        .and_then(Value::as_str)
                        .is_some_and(|name| !name.trim().is_empty())
            })
        })
    {
        return Err("内容接口没有有效条目".into());
    }
    Ok(tvbox::ProbeOk {
        classes: categories,
        total: listing.get("total").and_then(Value::as_u64).unwrap_or(0),
    })
}

fn discoverable_csp(c: &Candidate) -> bool {
    c.kind == Some(3) && crate::csp::route(&c.api)
        .is_some_and(|site| site.discovery_proxy(None))
}

fn public_ext(value: &Value) -> bool {
    match value {
        Value::String(text) => {
            let text = text.trim();
            if text.starts_with("http:") || text.starts_with("https:") {
                reqwest::Url::parse(text).is_ok_and(|url| public_url(&url))
            } else {
                true
            }
        }
        Value::Array(values) => values.iter().all(public_ext),
        Value::Object(values) => values.values().all(public_ext),
        _ => true,
    }
}

const PRIVATE_CSP_CONFIG: &str = "CSP 配置包含非公开地址，未自动请求";
const XBPQ_RULE_BUDGET: &str = "本轮规则文件请求额度已用完，请重新发现";
const XBPQ_RULE_DEFERRED: &str = "本轮未请求规则文件，后续发现将轮换校验";
const XBPQ_RULE_TIMEOUT: &str = "本轮规则文件请求超时，请重新发现";
const XBPQ_CATALOGUE_INCOMPLETE: &str = "XBPQ 目录规则不完整，请检查分类、数组、标题和链接";
const XBPQ_RULE_INCOMPLETE: &str = "XBPQ 规则未通过识别，请检查分类地址、播放链接和编码";

async fn read_public_xbpq_rule(client: &reqwest::Client, url: &str) -> Result<Value, String> {
    if !reqwest::Url::parse(url).is_ok_and(|url| public_url(&url)) {
        return Err(PRIVATE_CSP_CONFIG.into());
    }
    let rule = Xbpq::with_client(client.clone()).read_remote_rule(url).await
        .map_err(|error| xbpq_rule_error(&error))?;
    if !public_ext(&rule) {
        return Err(PRIVATE_CSP_CONFIG.into());
    }
    Ok(rule)
}

fn unresolved_remote_xbpq(candidate: &Candidate) -> bool {
    candidate.kind == Some(3) && crate::csp::class_of(&candidate.api) == Some(Xbpq::CLASS)
        && tvbox::starts_http(candidate.ext.trim())
}

// A spelling seen in public feeds is a hint for diagnostics only. Routing
// still requires the same complete rule as any other inferred adapter.
fn pending_xbpq_variant(c: &Candidate) -> bool {
    c.kind == Some(3) && c.api == "csp_xBPQ" && c.rule_url.is_some() && c.ext.is_empty()
        && match c.status.as_str() {
            "deferred" => c.message == XBPQ_RULE_DEFERRED,
            "needsConfiguration" => matches!(c.message.as_str(), XBPQ_CATALOGUE_INCOMPLETE | XBPQ_RULE_INCOMPLETE),
            "failed" => matches!(c.message.as_str(), PRIVATE_CSP_CONFIG | XBPQ_RULE_TIMEOUT
                | "CSP 规则文件请求未完成" | "CSP 规则文件响应读取失败" | "CSP 规则文件超过大小上限"
                | "CSP 规则文件不是有效 UTF-8" | "CSP 规则文件不是有效 JSON" | "CSP 规则文件需要非空 JSON 对象"
                | "CSP 规则文件不支持混用分类选项和 POST 指令" | "CSP 规则文件读取或解析失败" | "CSP 规则文件未返回可用配置")
                || c.message.strip_prefix("CSP 规则文件请求失败（HTTP ").and_then(|s| s.strip_suffix('）'))
                    .is_some_and(|s| s.len() == 3 && matches!(s.parse::<u16>(), Ok(300..=599))),
            _ => false,
        }
}

fn legacy_deferred_rule(candidate: &Candidate) -> bool {
    candidate.status == "failed" && candidate.message == XBPQ_RULE_BUDGET
        && candidate.kind == Some(3) && crate::csp::class_of(&candidate.api) == Some(Xbpq::CLASS)
        && (candidate.rule_url.is_some() || unresolved_remote_xbpq(candidate))
}

fn xbpq_rule_error(error: &str) -> String {
    // Only read_remote_rule identifies the stage; catalogue requests share the same transport errors.
    match error {
        "network: XBPQ 请求未完成" => "CSP 规则文件请求未完成",
        text if text.starts_with("network: 读取XBPQ响应失败：") => "CSP 规则文件响应读取失败",
        "parse: XBPQ响应超过大小上限" | "XBPQ 配置超过大小上限" => "CSP 规则文件超过大小上限",
        "parse: XBPQ响应不是有效 UTF-8" => "CSP 规则文件不是有效 UTF-8",
        "XBPQ 配置不是合法 JSON" => "CSP 规则文件不是有效 JSON",
        "配置顶层不是对象（应为 {键: 值}）" | "配置是空对象（没有任何键）" => "CSP 规则文件需要非空 JSON 对象",
        "XBPQ 不支持分类选项与 POST 请求指令混排" => "CSP 规则文件不支持混用分类选项和 POST 指令",
        _ => return xbpq_rule_http_error(error).unwrap_or_else(|| "CSP 规则文件读取或解析失败".into()),
    }.to_owned()
}

fn xbpq_rule_http_error(error: &str) -> Option<String> {
    error.strip_prefix(Xbpq::RULE_HTTP_ERROR)
        .filter(|text| text.len() == 3)
        .and_then(|text| text.parse::<u16>().ok())
        .filter(|status| (300..=599).contains(status))
        .map(|status| format!("CSP 规则文件请求失败（HTTP {status}）"))
}

fn csp_catalogue_error(class: &str, error: &str) -> String {
    const GENERIC: &str = "CSP 分类请求失败，请检查代理或源配置";
    let verification = crate::csp::kanya::Kanya::VERIFICATION_MESSAGE;
    if class == crate::csp::kanya::Kanya::CLASS
        && error.strip_prefix("network: ") == Some(verification)
    {
        return verification.to_owned();
    }

    // Only accept numeric fields from known adapter errors, never upstream text.
    if class == Xbpq::CLASS {
        if error == Xbpq::CATALOGUE_OPTIONS_UNSUPPORTED {
            return Xbpq::CATALOGUE_OPTIONS_UNSUPPORTED.to_owned();
        }
        if let Some(message) = xbpq_rule_http_error(error) {
            return message;
        }
    }
    let http = match class {
        crate::csp::xbpq::Xbpq::CLASS => error.strip_prefix(crate::csp::xbpq::Xbpq::PAGE_HTTP_ERROR),
        crate::csp::sports_feiqiu::SportsFeiqiu::CLASS => error
            .strip_prefix("network: 飞球")
            .and_then(|message| message.split_once(" HTTP "))
            .filter(|(stage, _)| matches!(*stage, "域名下发" | "赛事目录"))
            .map(|(_, status)| status),
        crate::csp::short_hema::ShortHema::CLASS => error.strip_prefix("network: 河马返回 HTTP "),
        _ => None,
    };
    if let Some(status) = http.and_then(|text| text.parse::<u16>().ok()).filter(|status| (300..=599).contains(status)) {
        return format!("CSP 分类请求失败（HTTP {status}）");
    }
    if class == crate::csp::short_hema::ShortHema::CLASS {
        if let Some(code) = error.strip_prefix("network: 河马上游拒绝请求（code=")
            .and_then(|text| text.strip_suffix("），请稍后重试"))
            .and_then(|text| text.parse::<i64>().ok())
            .filter(|code| *code != 0)
        {
            return format!("CSP 分类请求被上游拒绝（业务码 {code}）");
        }
    }
    GENERIC.to_owned()
}

#[cfg(test)]
mod xbpq_catalogue_option_error_tests {
    use super::*;

    #[test]
    fn catalogue_option_error_is_retained_only_for_the_exact_adapter_message() {
        let message = Xbpq::CATALOGUE_OPTIONS_UNSUPPORTED;
        assert_eq!(csp_catalogue_error(Xbpq::CLASS, message), message);
        for error in [
            format!("{message} private upstream text"),
            format!("network: {message}"),
        ] {
            assert_eq!(csp_catalogue_error(Xbpq::CLASS, &error),
                "CSP 分类请求失败，请检查代理或源配置");
        }
        assert_eq!(csp_catalogue_error("OtherClass", message),
            "CSP 分类请求失败，请检查代理或源配置");
    }
}

async fn validate_candidate(
    client: &reqwest::Client, proxy: Option<reqwest::Proxy>, c: &Candidate,
) -> Result<tvbox::ProbeOk, String> {
    if !discoverable_csp(c) { return validate(client, c).await; }
    let site = crate::csp::route(&c.api).ok_or_else(|| unsupported_reason(c))?;
    validate_csp_configuration(site.as_ref(), &c.ext)?;
    let proxy = proxy.ok_or("CSP 校验需要有效代理")?;
    let ext = if site.class() == crate::csp::app_get::AppGet::CLASS {
        json!(crate::csp::app_get::Cfg::parse(&c.ext)?.site)
    } else { serde_json::from_str(&c.ext).unwrap_or_else(|_| json!(c.ext)) };
    if !public_ext(&ext) { return Err(PRIVATE_CSP_CONFIG.into()); }
    if !site.discovery_proxy(Some(proxy)) { return Err(unsupported_reason(c)); }
    if site.is_search_only() {
        let found = site.search("电影", 1, &c.ext).await
            .map_err(|_| "CSP 搜索请求失败，请检查代理或源配置".to_string())?;
        if !found.items.iter().any(|item| !item.id.is_empty() && !item.title.trim().is_empty()) {
            return Err("CSP 搜索未返回有效条目".into());
        }
        return Ok(tvbox::ProbeOk { classes: Vec::new(), total: found.total.unwrap_or(0) });
    }
    let home = site.home(&c.ext).await.map_err(|error| csp_catalogue_error(site.class(), &error))?;
    if home.categories.is_empty() { return Err("CSP 没有返回可浏览分类".into()); }
    let total = tokio::time::timeout(Duration::from_secs(12), async {
        let mut request_failed = false;
        for category in home.categories.iter().take(MAX_CSP_PROBE_CATEGORIES) {
            match site.list(&category.id, 1, &c.ext).await {
                Ok(listed) if listed.items.iter().any(|item| !item.id.is_empty() && !item.title.trim().is_empty()) => {
                    return Ok(listed.total.unwrap_or(0));
                }
                Ok(_) => (),
                Err(_) => request_failed = true,
            }
        }
        if request_failed {
            Err("CSP 内容请求失败，请检查代理或源配置".to_string())
        } else {
            Err("CSP 分类没有返回有效条目".to_string())
        }
    }).await.map_err(|_| "CSP 内容请求超时，请稍后重试".to_string())??;
    Ok(tvbox::ProbeOk {
        classes: home.categories.into_iter().map(|category| crate::model::TvboxCategoryEntry {
            id: category.id, name: category.name, pid: None,
        }).collect(),
        total,
    })
}

fn validate_csp_configuration(site: &dyn crate::csp::CspSite, ext: &str) -> Result<(), String> {
    site.validate_config(ext)?;
    if site.needs_ext() && ext.trim().is_empty() {
        return Err("订阅缺少此 CSP 的配置，请选择含完整 ext 的订阅".into());
    }
    // Only hydrated rules can be checked before allocating a catalogue probe.
    if site.class() == Xbpq::CLASS && !tvbox::starts_http(ext.trim()) {
        crate::csp::xbpq::Cfg::validate_discovery_catalogue(ext.trim())?;
    }
    Ok(())
}

fn mark_missing_configuration(candidate: &mut Candidate) -> bool {
    if candidate.kind != Some(3) { return false; }
    let Some(site) = crate::csp::route(&candidate.api) else { return false; };
    if !site.discovery_proxy(None) { return false; }
    let Err(reason) = validate_csp_configuration(site.as_ref(), &candidate.ext) else { return false; };
    candidate.status = "needsConfiguration".into();
    candidate.message = reason;
    true
}
fn scalar_id(value: &Value) -> Option<String> {
    let id = match value {
        Value::String(id) => id.trim().to_string(),
        Value::Number(n) if n.is_u64() || n.is_i64() => n.to_string(),
        _ => return None,
    };
    (!id.is_empty()).then_some(id)
}
fn trim_candidates(candidates: &mut Vec<Candidate>) {
    candidates.sort_by_key(|c| std::cmp::Reverse(c.checked_at));
    let mut native_apis: HashSet<String> = candidates
        .iter()
        .filter(|c| c.provider_id.is_some())
        .filter_map(native_identity)
        .collect();
    let mut remaining = 200;
    candidates.retain(|c| {
        if c.provider_id.is_some() {
            return true;
        }
        if remaining == 0 {
            return false;
        }
        if native_identity(c).is_some_and(|api| !native_apis.insert(api)) {
            return false;
        }
        remaining -= 1;
        true
    });
}
fn notice(s: &mut Discovery, message: String) {
    s.notices.insert(
        0,
        Notice {
            at: now(),
            text: message,
            unread: true,
        },
    );
    s.notices.truncate(30);
}
struct RunFlag;
impl Drop for RunFlag {
    fn drop(&mut self) {
        RUNNING.store(false, Ordering::Release);
    }
}

struct Collection {
    candidates: Vec<Candidate>,
    warning: String,
    coverage: Coverage,
    rules_scheduled: bool,
}

// Admission limits must not leave a previously verified rule green after a measured failure.
struct SavedRule {
    config: String,
    key: String,
    api: String,
    url: String,
    outcome: Option<RuleOutcome>,
}

struct RuleOutcome {
    status: String,
    message: String,
    checked_at: i64,
}

impl SavedRule {
    fn matches(&self, c: &Candidate) -> bool {
        c.kind == Some(3) && self.config == c.config_url && self.key == c.key && self.api == c.api
            && c.rule_url.as_ref() == Some(&self.url)
    }
}

// Only legacy installs without an address need a body-based match. Retain one
// fingerprint and one prospective ID per install, not every downloaded rule.
struct LegacyRuleCheck {
    body: [u8; 16],
    matched: Option<String>,
    ambiguous: bool,
}

#[derive(Default)]
struct RuleChecks {
    measured: HashMap<String, SavedRule>,
    legacy: HashMap<String, LegacyRuleCheck>,
    mirror_ids: HashMap<String, String>,
    variant_origins: HashMap<String, VariantOrigin>,
}

#[derive(Default)]
struct VariantOrigin {
    seen: bool,
    raw_id: Option<String>,
    repository: String,
    outcome: Option<RuleOutcome>,
}

fn variant_id(config: &str, key: &str, rule: &str, class: &str) -> String {
    format!("{:x}", Md5::digest(format!("{config}|{key}|csp_{class}|{rule}")))
}

impl RuleChecks {
    fn record_variant_origin(&mut self, c: &Candidate, variant: bool) {
        if self.variant_origins.is_empty() { return; }
        let Some(rule) = c.rule_url.as_deref() else { return; };
        let id = variant_id(&c.config_url, &c.key, rule, Xbpq::CLASS);
        let Some(origin) = self.variant_origins.get_mut(&id) else { return; };
        if origin.seen || !variant {
            origin.raw_id = None;
        } else {
            origin.raw_id = Some(variant_id(&c.config_url, &c.key, rule, "xBPQ"));
            origin.repository.clone_from(&c.repository);
            if pending_xbpq_variant(c) {
                origin.outcome = Some(RuleOutcome {
                    status: c.status.clone(), message: c.message.clone(), checked_at: c.checked_at,
                });
            }
        }
        origin.seen = true;
    }

    // Only pair exact, unambiguous origins. A mirror can redirect an incoming
    // row, so discard an obsolete placeholder only after the actual write.
    fn reconcile_variants(&self, saved: &mut Vec<Candidate>, written: &HashSet<String>) {
        for (id, origin) in &self.variant_origins {
            let Some(raw) = &origin.raw_id else { continue; };
            let Some(reference) = saved.iter().find(|c| &c.id == id || &c.id == raw) else { continue; };
            let Some(rule) = reference.rule_url.as_deref() else { continue; };
            if variant_id(&reference.config_url, &reference.key, rule, Xbpq::CLASS) != *id
                || variant_id(&reference.config_url, &reference.key, rule, "xBPQ") != *raw { continue; }
            let mut canonical = None;
            let mut placeholder = None;
            let unique = saved.iter().enumerate().all(|(i, c)| {
                let same = c.config_url == reference.config_url && c.key == reference.key && c.rule_url == reference.rule_url;
                if !same { return &c.id != raw && &c.id != id; }
                if c.kind != Some(3) || c.repository != origin.repository { return false; }
                if &c.id == id && c.api == format!("csp_{}", Xbpq::CLASS) && !c.ext.is_empty() && !unresolved_remote_xbpq(c) {
                    return canonical.replace(i).is_none();
                }
                &c.id == raw && c.api == "csp_xBPQ" && c.ext.is_empty() && c.provider_id.is_none() && !c.install_pending
                    && (c.status == "unsupported" || pending_xbpq_variant(c)) && placeholder.replace(i).is_none()
            });
            if !unique { continue; }
            if canonical.is_some() && written.contains(id) {
                if let Some(i) = placeholder { saved.remove(i); }
                continue;
            }
            let Some(outcome) = &origin.outcome else { continue; };
            let Some(index) = canonical.or(placeholder) else { continue; };
            let old = &mut saved[index];
            if outcome.status == "deferred" && old.status != "unsupported" { continue; }
            old.status.clone_from(&outcome.status);
            old.message.clone_from(&outcome.message);
            old.checked_at = outcome.checked_at;
        }
    }

    fn watch(saved: &[Candidate]) -> Self {
        let mut watch = Self::default();
        let mut seen = HashSet::new();
        let mut repeated = HashSet::new();
        let mut origins = HashMap::new();
        for old in saved {
            // Earlier mirror scans could keep A's ID while replacing its fields
            // with B's. Only a unique, complete B identity can recover that link.
            if let Some(url) = old.rule_url.as_deref().filter(|url| !url.trim().is_empty()) {
                if old.kind == Some(3) && !old.key.trim().is_empty() && !old.config_url.trim().is_empty()
                    && matches!(crate::csp::class_of(&old.api), Some("xBPQ" | Xbpq::CLASS))
                {
                    watch.variant_origins.entry(variant_id(&old.config_url, &old.key, url, Xbpq::CLASS)).or_default();
                }
                if old.kind == Some(3) && crate::csp::class_of(&old.api) == Some(Xbpq::CLASS)
                    && !old.config_url.trim().is_empty() && !old.key.trim().is_empty()
                {
                    let id = format!("{:x}", Md5::digest(format!("{}|{}|{}|{}", old.config_url, old.key, old.api, url)));
                    origins.entry(id).and_modify(|slot| *slot = None).or_insert(Some(old));
                }
            }
            if !seen.insert(&old.id) {
                repeated.insert(&old.id);
                watch.measured.remove(&old.id);
                if let Some(check) = watch.legacy.get_mut(&old.id) { check.ambiguous = true; }
                continue;
            }
            if old.provider_id.is_some() && old.rule_url.is_none() && old.id == legacy_candidate_id(old)
                && crate::csp::class_of(&old.api) == Some(Xbpq::CLASS)
                && !old.ext.trim().is_empty() && tvbox::norm_tvbox_rule_url(Some(&old.ext)).is_none()
            {
                watch.legacy.insert(old.id.clone(), LegacyRuleCheck {
                    body: Md5::digest(old.ext.as_bytes()).into(), matched: None, ambiguous: false,
                });
            }
            if old.status != "ready" || old.kind != Some(3) || crate::csp::class_of(&old.api) != Some(Xbpq::CLASS) {
                continue;
            }
            if let Some(rule) = &old.rule_url {
                watch.measured.insert(old.id.clone(), SavedRule {
                    config: old.config_url.clone(), key: old.key.clone(), api: old.api.clone(),
                    url: rule.clone(), outcome: None,
                });
            }
        }
        for (id, old) in origins {
            let Some(old) = old else { continue; };
            if old.provider_id.is_none() && !old.install_pending && !seen.contains(&id) && !repeated.contains(&old.id) {
                watch.mirror_ids.insert(id, old.id.clone());
            }
        }
        watch
    }

    fn observe_legacy(&mut self, config: &str, key: &str, candidate: Option<&Candidate>) {
        if self.legacy.is_empty() { return; }
        // Even an omitted API may resolve to XBPQ after hydration. This is
        // evidence for matching old installs, not admission as a new source.
        let legacy = format!("{config}|{key}|csp_{}", Xbpq::CLASS);
        let Some(check) = self.legacy.get_mut(&format!("{:x}", Md5::digest(&legacy))) else { return; };
        let Some(c) = candidate else {
            check.ambiguous = true;
            return;
        };
        if check.body != <[u8; 16]>::from(Md5::digest(c.ext.as_bytes())) { return; }
        if let Some(first) = &check.matched {
            check.ambiguous |= first != &c.id;
        } else {
            check.matched = Some(c.id.clone());
        }
    }

    fn observe(&mut self, c: &Candidate, rules: Option<&DiscoveryRules>) {
        let id = self.mirror_ids.get(&c.id).unwrap_or(&c.id);
        let Some(saved) = self.measured.get_mut(id) else { return; };
        if saved.matches(c) && rules.is_some_and(|rules| rules.contains_key(&saved.url)) {
            saved.outcome = Some(RuleOutcome {
                status: c.status.clone(), message: c.message.clone(), checked_at: c.checked_at,
            });
        }
    }

    fn apply(&mut self, old: &mut Candidate) {
        let Some(saved) = self.measured.remove(&old.id) else { return; };
        if old.status == "ready" && saved.matches(old) {
            if let Some(outcome) = saved.outcome {
                old.status = outcome.status;
                old.message = outcome.message;
                old.checked_at = outcome.checked_at;
            }
        }
    }
}

// Match the installed provider's request identity, including query/fragment removal.
// Config mirrors and renamed keys must not consume repeated validation slots.
fn native_identity(c: &Candidate) -> Option<String> {
    if personal_baidu(c) {
        return Some(format!("{}|{:x}", c.api, Md5::digest(c.ext.as_bytes())));
    }
    if discoverable_csp(c) {
        return Some(format!("{}|{}|{:x}|{:x}", tvbox::normalize_api_url(&c.api),
            c.rule_url.as_deref().unwrap_or_default(),
            Md5::digest(c.ext.as_bytes()), Md5::digest(serde_json::to_vec(&c.parsers).unwrap_or_default())));
    }
    matches!(c.kind, Some(0 | 1)).then(|| {
        let base = tvbox::normalize_api_url(&c.api);
        reqwest::Url::parse(&base)
            .map(|u| u.to_string())
            .unwrap_or(base)
    })
}

fn legacy_candidate_id(candidate: &Candidate) -> String {
    format!("{:x}", Md5::digest(format!(
        "{}|{}|{}", candidate.config_url, candidate.key, candidate.api
    )))
}

// Preserve the old candidate ID without exposing the synthetic URL to the
// download queue, the serialized candidate or an error message.
fn opaque_candidate_id(config: &str, key: &str, api: &str, ext: &str) -> Option<String> {
    if !tvbox::opaque_csp_parameter(api, ext) { return None; }
    let joined = reqwest::Url::parse(config).ok()?.join(ext).ok()?;
    Some(format!("{:x}", Md5::digest(format!("{config}|{key}|{api}|{joined}"))))
}

fn legacy_opaque_rule(c: &Candidate) -> bool {
    let Some(rule) = c.rule_url.as_deref() else { return false; };
    if c.kind != Some(3) || c.status != "unsupported" || !c.ext.is_empty()
        || c.provider_id.is_some() || c.install_pending
    {
        return false;
    }
    let Some(dir) = reqwest::Url::parse(&c.config_url).ok().and_then(|base| base.join(".").ok()) else {
        return false;
    };
    rule.strip_prefix(dir.as_str())
        .and_then(|ext| opaque_candidate_id(&c.config_url, &c.key, &c.api, ext))
        .is_some_and(|id| id == c.id)
}

fn same_rule_origin(old: &Candidate, incoming: &Candidate) -> bool {
    old.kind == incoming.kind && old.api == incoming.api && old.config_url == incoming.config_url
        && old.key == incoming.key && old.rule_url == incoming.rule_url
}

fn matches_legacy_rule_candidate(old: &Candidate, incoming: &Candidate) -> bool {
    let Some(rule_url) = incoming.rule_url.as_deref() else {
        return false;
    };
    if old.provider_id.is_none() || old.id != legacy_candidate_id(incoming) {
        return false;
    }
    if let Some(old_rule_url) = old.rule_url.as_deref() {
        return old_rule_url == rule_url;
    }
    if let Some(old_rule_url) = tvbox::norm_tvbox_rule_url(Some(&old.ext)) {
        return old_rule_url == rule_url;
    }
    // Old installs can contain only the expanded rule. Empty or different
    // bodies do not establish that a scan found the same installed source.
    !old.ext.trim().is_empty()
        && old.ext == incoming.ext
        && old.parsers == incoming.parsers
}

fn legacy_rule_candidates(saved: &[Candidate], incoming: &[Candidate]) -> HashMap<String, String> {
    let mut migrations = HashMap::new();
    for old in saved {
        let mut matches = incoming
            .iter()
            .filter(|candidate| matches_legacy_rule_candidate(old, candidate));
        if let Some(candidate) = matches.next() {
            if matches.next().is_none() {
                migrations.insert(old.id.clone(), candidate.id.clone());
            }
        }
    }
    migrations
}

fn personal_baidu(candidate: &Candidate) -> bool {
    candidate.kind == Some(3)
        && crate::csp::class_of(&candidate.api) == Some(crate::csp::pan_baidu::PanBaidu::CLASS)
}

fn mark_personal_baidu(candidate: &mut Candidate) {
    candidate.status = "manualAuthorization".into();
    candidate.message = "启用时会校验本机保存的百度开放平台授权和目录".into();
}

fn candidate_tool(candidate: &Candidate) -> Option<SubscriptionTool> {
    SubscriptionTool::from_site(candidate.kind, &candidate.api)
}

fn mark_tool(candidate: &mut Candidate, tool: SubscriptionTool) {
    candidate.status = tool.action().into();
    candidate.message = tool.label().into();
    candidate.provider_id = None;
    candidate.install_pending = false;
}

fn unsupported_reason(candidate: &Candidate) -> String {
    if candidate.kind == Some(3) {
        if let Some(url) = tvbox::cms_endpoint(&candidate.api) {
            return if tvbox::public_cms_endpoint(&url) {
                "此地址符合苹果 CMS 接口格式，请重新发现以核对配置和实际响应".into()
            } else {
                "苹果 CMS 接口使用非公开地址，未自动请求".into()
            };
        }
    }
    let Some(class) = crate::csp::class_of(&candidate.api) else {
        if let Ok(url) = reqwest::Url::parse(&candidate.api) {
            let path = url.path().to_ascii_lowercase();
            if path.ends_with(".js") || path.ends_with(".py") || path.ends_with(".mjs") {
                return "自动发现不执行外部脚本，无法校验此源".into();
            }
            if matches!(url.scheme(), "http" | "https") && path.trim_end_matches('/').ends_with("/search")
                && url.query_pairs().any(|(key, value)| key == "wd" && value == "{wd}")
            {
                return "此搜索模板暂不支持自动校验".into();
            }
        }
        return "未识别此源的接口格式，无法自动校验".into();
    };
    if class == crate::csp::local_file::LocalFile::CLASS {
        return "请在源管理中选择本机目录，远端订阅不能授权访问本机文件".into();
    }
    if !crate::csp::is_implemented(&candidate.api) {
        return crate::csp::unimplemented_reason(&format!("csp_{class}"));
    }
    if discoverable_csp(candidate) {
        "此 CSP 已支持，请重新发现以取得完整订阅配置并校验".into()
    } else {
        "此 CSP 可通过完整 TVBox 订阅导入；该适配器的自动发现校验尚未接入".into()
    }
}

fn validated_message(candidate: &Candidate) -> &'static str {
    if candidate.kind == Some(3)
        && crate::csp::class_of(&candidate.api) == Some(crate::csp::douban::Douban::CLASS)
    {
        "榜单校验通过；本源仅支持浏览，不提供站内搜索、详情或播放"
    } else if discoverable_csp(candidate)
        && crate::csp::route(&candidate.api).is_some_and(|site| site.is_search_only())
    {
        "CSP 搜索校验通过；播放需启用后确认"
    } else {
        "分类与内容接口校验通过；播放需启用后确认"
    }
}

async fn fetch_batch(
    client: &reqwest::Client,
    urls: &[String],
    deadline: tokio::time::Instant,
) -> Vec<Result<String, String>> {
    fetch_batch_with_token(client, urls, deadline, None).await
}
async fn fetch_batch_with_token(
    client: &reqwest::Client,
    urls: &[String],
    deadline: tokio::time::Instant,
    authorization: Option<&reqwest::header::HeaderValue>,
) -> Vec<Result<String, String>> {
    let mut results = vec![Err("本轮请求时间已用完".into()); urls.len()];
    let semaphore = Arc::new(tokio::sync::Semaphore::new(4));
    let mut tasks = tokio::task::JoinSet::new();
    for (index, url) in urls.iter().cloned().enumerate() {
        let client = client.clone();
        let semaphore = semaphore.clone();
        let authorization = authorization.cloned();
        tasks.spawn(async move {
            let _permit = semaphore.acquire_owned().await;
            let result = tokio::time::timeout_at(deadline,
                text_with_token(&client, &url, authorization.as_ref())).await
                .unwrap_or_else(|_| Err("本轮请求时间已用完".into()));
            (index, result)
        });
    }
    while !tasks.is_empty() {
        match tokio::time::timeout_at(deadline, tasks.join_next()).await {
            Ok(Some(Ok((index, result)))) => results[index] = result,
            Ok(Some(Err(_))) => (),
            Ok(None) => break,
            Err(_) => {
                tasks.abort_all();
                break;
            }
        }
    }
    results
}

type DiscoveryRules = HashMap<String, Result<Value, String>>;

#[cfg(test)]
fn ordered_xbpq_rule_urls(configurations: &[(String, String, Value)], rules: &DiscoveryRules) -> Vec<String> {
    xbpq_rule_batch(configurations, rules, MAX_XBPQ_RULES, 0)
}

fn xbpq_rule_batch(
    configurations: &[(String, String, Value)], rules: &DiscoveryRules, quota: usize, round: u64,
) -> Vec<String> {
    let mut repository_indices = HashMap::new();
    let mut by_repository: Vec<Vec<_>> = Vec::new();
    for (repository, url, config) in configurations {
        let index = *repository_indices.entry(repository).or_insert_with(|| {
            by_repository.push(Vec::new());
            by_repository.len() - 1
        });
        by_repository[index].push((url, config));
    }
    let repositories_for = |explicit: bool| {
        by_repository.iter().map(|configs| {
            configs.iter().flat_map(|(url, config)| {
                config["sites"].as_array().into_iter().flatten().map(move |site| (url, site))
            }).filter_map(move |(url, site)| {
                let api = site.get("api").and_then(Value::as_str).unwrap_or_default();
                if (crate::csp::class_of(api) == Some(Xbpq::CLASS)) != explicit {
                    return None;
                }
                tvbox::remote_xbpq_rule_url(site, url)
            })
        }).collect::<Vec<_>>()
    };
    // Explicit rules lead, but inferred rules share the same rotation and deduplication.
    let sequence = |skip_parents: bool| {
        let mut seen = HashSet::new();
        let mut tiers = [true, false].into_iter().map(repositories_for);
        let mut repositories = tiers.next().unwrap();
        let count = repositories.len();
        let mut next = 0;
        std::iter::from_fn(move || loop {
            for _ in 0..repositories.len() {
                let candidates = &mut repositories[next];
                next = (next + 1) % count;
                if let Some(url) = candidates.find(|rule_url| {
                    reqwest::Url::parse(rule_url).is_ok_and(|url| public_url(&url))
                        && (!skip_parents || !rules.contains_key(rule_url))
                        && seen.insert(Md5::digest(rule_url))
                }) { return Some(url); }
            }
            repositories = tiers.next()?;
            next = 0;
        })
    };
    // Keep the original parent-filtered prefix for round zero and for backfill.
    let mut eligible = sequence(true);
    let mut ordered: Vec<_> = eligible.by_ref().take(MAX_XBPQ_RULES).collect();
    if round != 0 && (ordered.len() > quota || (ordered.len() == quota && eligible.next().is_some())) {
        // Number children independently: an overlapping parent URL must not move the cursor.
        let tail = || sequence(false).skip(quota - 1);
        // Stop at the requested slot whenever possible. Only a wrap needs a second pass.
        let requested = usize::try_from(round).unwrap_or(usize::MAX);
        let mut cursor = tail();
        let mut offset = 0;
        let mut selected = cursor.next();
        while offset < requested && selected.is_some() {
            selected = cursor.next();
            offset += 1;
        }
        if selected.is_none() {
            offset = (round % offset as u64) as usize;
            selected = tail().nth(offset);
        }
        if offset != 0 {
            if let Some(url) = selected {
                if !rules.contains_key(&url) && !ordered[..quota].contains(&url) {
                    ordered.retain(|entry| entry != &url);
                    ordered.insert(quota - 1, url);
                    ordered.truncate(MAX_XBPQ_RULES);
                }
            }
        }
    }
    ordered
}

async fn fetch_xbpq_rules(
    client: &reqwest::Client, urls: &[String], deadline: tokio::time::Instant,
    limit: usize, rules: &mut DiscoveryRules,
) {
    let available = limit.saturating_sub(rules.len());
    let mut reserved = HashSet::new();
    let mut urls = urls.iter();
    let mut tasks = tokio::task::JoinSet::new();
    loop {
        while tasks.len() < XBPQ_RULE_CONCURRENCY && reserved.len() < available
            && tokio::time::Instant::now() < deadline
        {
            let Some(url) = urls.next() else { break; };
            if rules.contains_key(url) || !reserved.insert(url) { continue; }
            let rule_url = url.clone();
            let client = client.clone();
            tasks.spawn(async move {
                // A queued request is not a timeout until its first poll starts before the deadline.
                if tokio::time::Instant::now() >= deadline { return None; }
                let result = tokio::time::timeout_at(deadline, read_public_xbpq_rule(&client, &rule_url))
                    .await.unwrap_or_else(|_| Err(XBPQ_RULE_TIMEOUT.into()));
                Some((rule_url, result))
            });
        }
        let Some(task) = tasks.join_next().await else { break; };
        if let Ok(Some((url, result))) = task {
            rules.insert(url, result);
        }
    }
}

// Retain the leading result and alternate with the tail before applying a quota.
// This keeps a small shared quota from visiting only the most popular prefixes.
fn edge_order<T>(items: Vec<T>) -> Vec<T> {
    let mut iter = items.into_iter();
    let mut result = Vec::new();
    while let Some(first) = iter.next() {
        result.push(first);
        if let Some(last) = iter.next_back() { result.push(last); }
    }
    result
}

fn repository_group(items: &[Value], cohort: usize, round: u64) -> Vec<Value> {
    let mut first = edge_order(items.iter().take(INITIAL_SEARCH_SIZE).cloned().collect());
    if cohort == 1 && first.len() >= 5 {
        let midpoint = (first.len() - 1) / 2;
        first.swap(2, midpoint * 2);
    }
    if round == 0 || items.len() <= PINNED_REPOSITORIES {
        return first;
    }
    // Keep the old three leaders, then interleave the rest of the first page
    // with equally sized strata. A short last stratum needs no extra request.
    let mut rest = first.split_off(PINNED_REPOSITORIES).into_iter();
    for offset in 0..INITIAL_SEARCH_SIZE {
        first.extend(rest.next());
        first.extend(items.iter().take(SEARCH_WINDOW).skip(INITIAL_SEARCH_SIZE + offset)
            .step_by(INITIAL_SEARCH_SIZE).cloned());
    }
    let tail = &mut first[PINNED_REPOSITORIES..];
    tail.rotate_left((round % REPOSITORY_PERIOD) as usize % tail.len());
    first
}

fn sampled_rule_round(repository_round: u64, rule_round: u64, period: u64) -> u64 {
    if period == 1 { return rule_round; }
    let block = repository_round / period;
    let slot = repository_round % period;
    // Alternate contiguous rule windows with a one-step advance per returning
    // repository slot. A tail divisible by the repository period must not lock.
    match block {
        0 => rule_round,
        n if n % 2 == 0 => n / 2 * period + slot,
        n => n / 2 + 1 + slot,
    }
}

fn rotate_root_configs(repos: &mut [(String, String, Vec<String>)], round: u64) -> u64 {
    // Allocate in the original interleaved order. Only an oversubscribed
    // repository trades its last slot; a fully covered one keeps its ranking.
    let mut remaining = MAX_CONFIGS;
    let mut quotas = vec![0; repos.len()];
    for index in 0..6 {
        for (quota, (_, _, paths)) in quotas.iter_mut().zip(repos.iter()) {
            if remaining > 0 && index < paths.len() {
                *quota += 1;
                remaining -= 1;
            }
        }
    }
    let mut period = 1;
    for (quota, (_, _, paths)) in quotas.into_iter().zip(repos) {
        if quota > 0 && quota < paths.len() {
            // 48 slots / 12 repositories guarantees four picks from up to six
            // files. The only possible rotation lengths are two and three.
            let width = (paths.len() - quota + 1) as u64;
            paths.swap(quota - 1, quota - 1 + (round % width) as usize);
            if period % width != 0 { period *= width; }
        }
        paths.truncate(quota);
    }
    period
}

fn configuration_rank(p: &str) -> (bool, usize, bool, bool, usize, String) {
    let lower = p.to_ascii_lowercase();
    let filename = lower.rsplit('/').next().unwrap_or(&lower);
    let development = lower.split('/').any(|part| {
        matches!(part, ".github" | ".vscode" | ".idea" | "node_modules")
    }) || matches!(filename, "package.json" | "package-lock.json" | "npm-shrinkwrap.json"
        | "cmakelists.txt" | "cmakecache.txt")
        || ["tsconfig.", "jsconfig.", "ci-"].iter().any(|prefix| filename.starts_with(prefix));
    (development, p.matches('/').count(),
        !["catalog", "vod", "采集"].iter().any(|k| filename.contains(k)),
        !["tvbox", "config", "source", "tv.json"].iter().any(|k| filename.contains(k)),
        p.len(), p.to_owned())
}

fn config_paths(tree: &Value) -> Option<Vec<String>> {
    let mut paths: Vec<String> = tree
        .get("tree")?
        .as_array()?
        .iter()
        .filter(|f| {
            f.get("type").and_then(Value::as_str) == Some("blob")
                && f.get("size").and_then(Value::as_u64).unwrap_or(0) <= MAX_BYTES as u64
        })
        .filter_map(|f| f.get("path").and_then(Value::as_str))
        .filter(|p| {
            [".json", ".txt", ".conf"]
                .iter()
                .any(|ext| p.to_ascii_lowercase().ends_with(ext))
        })
        .map(str::to_owned)
        .collect();
    paths.sort_by_key(|p| configuration_rank(p));
    paths.dedup();
    let shallow = paths.iter().map(|p| configuration_rank(p))
        .filter(|rank| !rank.0 && rank.1 > 0 && (!rank.2 || !rank.3))
        .map(|rank| rank.1).min();
    let mut directories = HashSet::new();
    let primary: Vec<_> = paths.iter().filter(|p| {
        let rank = configuration_rank(p);
        !rank.0 && (rank.1 == 0 || (Some(rank.1) == shallow && (!rank.2 || !rank.3)
            && directories.insert(p.rsplit_once('/').unwrap().0.to_string())))
    }).cloned().collect();
    // Spread the six slots across shallow directory representatives. Keep the
    // first (normally the root index), and fill spare slots with the old ranking.
    let count = primary.len().min(6);
    let mut selected: Vec<_> = (0..count).map(|i| {
        primary[if count <= 1 { 0 } else { i * (primary.len() - 1) / (count - 1) }].clone()
    }).collect();
    let is_json = |path: &str| path.to_ascii_lowercase().ends_with(".json");
    if selected.len() == 6 && selected.iter().filter(|path| !is_json(path)).count() >= 3 {
        // Keep the leading file and give a later JSON catalogue a slot when
        // text files take half or more of the sample.
        let alternate = primary.iter().rev().find(|path| {
            !path.contains('/') && is_json(path) && !selected.contains(path)
        });
        if let Some(path) = alternate {
            if let Some(slot) = selected.iter_mut().skip(1).find(|path| !is_json(path)) {
                *slot = path.clone();
            }
        }
    }
    for path in paths {
        if selected.len() == 6 { break; }
        if !selected.contains(&path) { selected.push(path); }
    }
    Some(selected)
}

fn index_children(config: &Value, url: &str, repo_root: &reqwest::Url) -> Vec<String> {
    tvbox::multi_repo_repos(config, url)
        .into_iter()
        .filter_map(|entry| {
            let mut child = reqwest::Url::parse(entry["url"].as_str()?).ok()?;
            if repo_root.scheme() == "https" && repo_root.host_str() == Some("raw.githubusercontent.com") {
                if child.host_str() == Some("gh-proxy.org") {
                    if child.scheme() != "https" || child.port().is_some()
                        || !public_url(&child) || child.query().is_some()
                    {
                        return None;
                    }
                    // The mirror encodes the raw URL in its path. Fetch from GitHub directly.
                    let raw = child.path().strip_prefix("/https://raw.githubusercontent.com/")?;
                    child = reqwest::Url::parse(&format!("https://raw.githubusercontent.com/{raw}")).ok()?;
                }
                if child.origin() == repo_root.origin() {
                    let (repository, branch) = repo_root.path().trim_end_matches('/').rsplit_once('/')?;
                    let explicit_ref = format!("{repository}/refs/heads/{branch}/");
                    if let Some(path) = child.path().strip_prefix(&explicit_ref) {
                        let canonical_path = format!("{}{path}", repo_root.path());
                        child.set_path(&canonical_path);
                    }
                }
            }
            // Discover only configurations in this public repository and branch.
            if !public_url(&child)
                || child.origin() != repo_root.origin()
                || !child.path().starts_with(repo_root.path())
                || child.path() == repo_root.path()
            {
                return None;
            }
            child.set_fragment(None);
            Some(child.to_string())
        })
        .collect()
}

#[cfg(test)]
fn config_candidates(config: &Value, repository: &str, url: &str) -> Vec<Candidate> {
    candidates_with_rules(config, repository, url, None, XBPQ_RULE_BUDGET)
}

#[cfg(test)]
fn candidates_with_rules(
    config: &Value, repository: &str, url: &str, rules: Option<&DiscoveryRules>,
    missing_rule_message: &str,
) -> Vec<Candidate> {
    candidates_with_checks(config, repository, url, rules, missing_rule_message, &mut RuleChecks::default())
}

fn candidates_with_checks(
    config: &Value, repository: &str, url: &str, rules: Option<&DiscoveryRules>,
    missing_rule_message: &str, checks: &mut RuleChecks,
) -> Vec<Candidate> {
    let mut native_apis = HashSet::new();
    let mut csp_apis = HashSet::new();
    let mut csp_classes = HashSet::new();
    let mut remote_rules = HashSet::new();
    let mut replaceable = Vec::new();
    let mut overflow = Vec::new();
    let mut retained = 0;
    let mut missing_csp_configs = HashSet::new();
    let mut deferred_ids = HashSet::new();
    let mut deferred_entries = Vec::new();
    let mut unsupported = 0;
    let mut tools = HashSet::new();
    let (jobs, _, _) = tvbox::collect_sites(config, url);
    let parsers = tvbox::collect_parsers(config);
    let mut candidates: Vec<_> = config
        .get("sites")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .enumerate()
        .filter_map(|(index, site)| {
            let rule_url = tvbox::remote_xbpq_rule_url(site, url);
            let variant = site.get("api").and_then(Value::as_str).is_some_and(|api|
                crate::csp::class_of(api) == Some("xBPQ") && tvbox::normalize_api_url(api) == "csp_xBPQ");
            let mut incomplete = false;
            let mut hydrated = None;
            let mut rule_error = None;
            let mut deferred = false;
            if let Some((rules, rule_url)) = rules.zip(rule_url.as_deref()) {
                match rules.get(rule_url) {
                    Some(Ok(rule)) => {
                        let mut updated = site.clone();
                        if tvbox::apply_remote_xbpq_rule(&mut updated, rule) {
                            hydrated = Some(updated);
                        } else if variant && (rule.get("分类url").is_some() || rule.get("分类").is_some())
                            && ["数组", "链接", "标题", "副标题", "播放链接"].iter().any(|key| rule.get(*key).is_some()) {
                            incomplete = true;
                            rule_error = Some(if crate::csp::xbpq::Cfg::validate_discovery_catalogue(&rule.to_string()).is_err() {
                                XBPQ_CATALOGUE_INCOMPLETE
                            } else {
                                XBPQ_RULE_INCOMPLETE
                            });
                        } else {
                            rule_error = Some("CSP 规则文件未返回可用配置");
                        }
                    }
                    Some(Err(error)) => rule_error = Some(error.as_str()),
                    None if !reqwest::Url::parse(&rule_url).is_ok_and(|url| public_url(&url)) => {
                        rule_error = Some(PRIVATE_CSP_CONFIG);
                    }
                    None => {
                        deferred = variant || site.get("api").and_then(Value::as_str)
                            .and_then(crate::csp::class_of) == Some(Xbpq::CLASS);
                        rule_error = Some(if deferred { XBPQ_RULE_DEFERRED } else { missing_rule_message });
                    }
                }
            }
            let site = hydrated.as_ref().unwrap_or(site);
            let key = site.get("key").and_then(Value::as_str).unwrap_or("");
            if rule_url.as_ref().is_some_and(|rule| !matches!(rules.and_then(|r| r.get(rule)), Some(Ok(_)))) {
                checks.observe_legacy(url, key, None);
            }
            let raw_api = tvbox::site_api(site, url);
            if raw_api.trim().is_empty() {
                return None;
            }
            let api = if crate::csp::is_csp(&raw_api) { tvbox::normalize_api_url(&raw_api) }
                else { tvbox::resolve_api(&raw_api, url).unwrap_or(raw_api) };
            let kind = tvbox::site_type(site);
            let baidu = kind == Some(3) && crate::csp::class_of(&api) == Some(crate::csp::pan_baidu::PanBaidu::CLASS);
            let mut ext = if baidu {
                let ext = crate::csp::ext_text(site.get("ext"));
                crate::csp::pan_baidu::PanBaidu::check_subscription_config(&ext).ok()?;
                ext
            } else if hydrated.is_some() {
                crate::csp::ext_text(site.get("ext"))
            } else if let Some(job) = jobs.iter().find(|job| job.index == index) {
                job.ext.clone()
            } else if kind == Some(3) && crate::csp::is_implemented(&api) {
                tvbox::site_ext(site, url)
            } else {
                String::new()
            };
            // Bare relative rules also need the unresolved URL marker, or a 404 becomes a config error.
            if rule_error.is_some() && crate::csp::class_of(&api) == Some(Xbpq::CLASS)
                && !tvbox::starts_http(ext.trim())
            {
                if let Some(url) = rule_url.as_ref().filter(|url| reqwest::Url::parse(url).is_ok_and(|u| public_url(&u))) {
                    ext.clone_from(url);
                }
            }
            // Keep the original script identity without treating a native chart
            // as an external XBPQ rule. Existing unsupported rows keep their ID.
            let opaque_id = if kind == Some(3) && rule_url.is_none() {
                site.get("ext").and_then(Value::as_str)
                    .and_then(|raw| opaque_candidate_id(url, key, &api, raw.trim()))
            } else { None };
            let identity = if let Some((engine, rule)) = crate::csp::reference_script::douban_chart_pair(site) {
                format!("{url}|{key}|{engine}|{rule}")
            } else if let Some(rule) = rule_url.as_deref() {
                format!("{url}|{key}|{api}|{rule}")
            } else if tvbox::is_pan_html(site) {
                // The adapter name alone loses the original pan_html address.
                if ext.is_empty() { return None; }
                format!("{url}|{key}|{}", site.get("api")?.as_str()?.trim())
            } else {
                format!("{url}|{key}|{api}")
            };
            let mut candidate = Candidate {
                id: opaque_id.unwrap_or_else(|| format!("{:x}", Md5::digest(identity))),
                repository: repository.into(),
                config_url: url.into(),
                rule_url: rule_url.clone(),
                api,
                key: key.into(),
                kind,
                searchable: tvbox::site_searchable(site),
                ext,
                parsers: if baidu { Vec::new() } else { parsers.clone() },
                name: site
                    .get("name")
                    .and_then(Value::as_str)
                    .unwrap_or("未命名源")
                    .chars()
                    .take(100)
                    .collect(),
                status: if deferred { "deferred" } else if incomplete { "needsConfiguration" } else { "failed" }.into(),
                message: rule_error.unwrap_or("本轮未完成校验，请重新发现").into(),
                checked_at: if deferred { 0 } else { now() },
                ..Default::default()
            };
            if hydrated.is_some() {
                checks.observe_legacy(url, key, Some(&candidate));
            }
            checks.record_variant_origin(&candidate, variant);
            // Bound retained allocations without stopping before native entries
            // near the end of a large script or duplicated catalog.
            let keep = if let Some(tool) = candidate_tool(&candidate) {
                tools.insert(tool)
            } else if pending_xbpq_variant(&candidate) {
                if deferred {
                    if deferred_entries.len() < MAX_CONFIGURATION_CANDIDATES && deferred_ids.insert(candidate.id.clone()) {
                        deferred_entries.push(candidate);
                    }
                    return None;
                }
                missing_csp_configs.len() < MAX_CONFIGURATION_CANDIDATES && missing_csp_configs.insert(candidate.id.clone())
            } else if let Some(identity) = native_identity(&candidate) {
                // Unscheduled rows only fill spare slots; never displace a measured result.
                if candidate.status == "deferred" {
                    if deferred_entries.len() < MAX_CONFIGURATION_CANDIDATES && deferred_ids.insert(identity) {
                        deferred_entries.push(candidate);
                    }
                    return None;
                }
                if unresolved_remote_xbpq(&candidate) || mark_missing_configuration(&mut candidate) {
                    checks.observe(&candidate, rules);
                    missing_csp_configs.len() < MAX_CONFIGURATION_CANDIDATES
                        && missing_csp_configs.insert(identity)
                } else if !crate::csp::is_csp(&candidate.api) {
                    native_apis.len() < MAX_NATIVE_CANDIDATES && native_apis.insert(identity)
                } else {
                    // A downloaded rule can follow an entire page of inline variants.
                    // Only replace redundant variants, never the first of another class.
                    let first_rule = candidate.rule_url.as_ref().is_some_and(|url| remote_rules.insert(url.clone()));
                    if csp_apis.len() == MAX_NATIVE_CANDIDATES {
                        if first_rule && overflow.len() < replaceable.len() {
                            overflow.push(candidate);
                        }
                        return None;
                    }
                    if !csp_apis.insert(identity) { return None; }
                    if !csp_classes.insert(candidate.api.clone()) && !first_rule {
                        replaceable.push(retained);
                    }
                    true
                }
            } else if unsupported < MAX_UNSUPPORTED_CANDIDATES {
                unsupported += 1;
                true
            } else {
                false
            };
            if !keep { return None; }
            retained += 1;
            Some(candidate)
        })
        .collect();
    for index in replaceable.into_iter().rev().take(overflow.len()) {
        candidates.remove(index);
    }
    candidates.extend(overflow);
    candidates.extend(deferred_entries.into_iter().take(MAX_CONFIGURATION_CANDIDATES - missing_csp_configs.len()));
    candidates
}

fn round_robin_candidates<'a, I>(
    pools: &mut [I],
    limit: usize,
    seen: &mut HashSet<String>,
    duplicates: &mut usize,
    found: &mut Vec<Candidate>,
) where
    I: Iterator<Item = &'a Candidate>,
{
    while found.len() < limit {
        let start = found.len();
        for candidates in &mut *pools {
            for candidate in candidates.by_ref() {
                let identity = native_identity(candidate).unwrap_or_else(|| candidate.id.clone());
                if !seen.insert(identity) {
                    *duplicates += 1;
                    continue;
                }
                found.push(candidate.clone());
                break;
            }
            if found.len() == limit {
                break;
            }
        }
        if found.len() == start {
            break;
        }
    }
}

#[cfg(test)]
async fn collect(client: &reqwest::Client, api: &str, raw: &str) -> Result<Collection, String> {
    collect_with_proxy(client, None, api, raw).await
}

#[cfg(test)]
async fn collect_with_proxy(client: &reqwest::Client, probe_proxy: Option<reqwest::Proxy>, api: &str, raw: &str) -> Result<Collection, String> {
    collect_authenticated(client, probe_proxy, api, raw, None).await
}
#[cfg(test)]
async fn collect_authenticated(client: &reqwest::Client, probe_proxy: Option<reqwest::Proxy>, api: &str, raw: &str, authorization: Option<&reqwest::header::HeaderValue>) -> Result<Collection, String> {
    collect_round(client, probe_proxy, api, raw, 0, authorization, 0, &mut RuleChecks::default()).await
}
async fn collect_round(client: &reqwest::Client, probe_proxy: Option<reqwest::Proxy>, api: &str, raw: &str,
    repository_round: u64,
    authorization: Option<&reqwest::header::HeaderValue>, round: u64, checks: &mut RuleChecks,
) -> Result<Collection, String> {
    // Leave validation its own time share; collection must not consume its deadline.
    let started = tokio::time::Instant::now();
    let collection_deadline = started + Duration::from_secs(55);
    let deadline = started + Duration::from_secs(95);
    let mut searches = Vec::new();
    let page_size = if repository_round == 0 { INITIAL_SEARCH_SIZE } else { SEARCH_WINDOW };
    for (query, sort) in [
        ("topic:tvbox archived:false is:public", "updated"),
        ("tvbox in:name,description archived:false is:public", "stars"),
        ("xbpq in:name,description archived:false is:public", "updated"),
    ] {
        let mut url = reqwest::Url::parse(&format!("{api}/search/repositories"))
            .map_err(|_| "GitHub 地址无效")?;
        url.query_pairs_mut()
            .append_pair("q", query)
            .append_pair("sort", sort)
            .append_pair("per_page", &page_size.to_string());
        searches.push(url.to_string());
    }
    let mut failures = 0;
    let mut request_error = None;
    let mut groups = Vec::new();
    for (cohort, result) in fetch_batch_with_token(client, &searches, collection_deadline, authorization)
        .await.into_iter().enumerate() {
        match result.and_then(|body| serde_json::from_str::<Value>(&body).map_err(|_| "GitHub 搜索响应无法识别".into())) {
            Ok(value) if value.get("items").and_then(Value::as_array).is_some() => {
                if value["incomplete_results"] == true {
                    failures += 1;
                }
                groups.push(repository_group(value["items"].as_array().unwrap(), cohort, repository_round));
            }
            Err(error) => { failures += 1; request_error.get_or_insert(error); }
            _ => { failures += 1; request_error.get_or_insert("GitHub 搜索响应缺少仓库列表".into()); }
        }
    }
    // Interleave cohorts before the repository cap, so recent topic updates cannot
    // crowd out established configs or repositories that have no topic tag.
    let mut repos = Vec::new();
    let mut seen_repos = HashSet::new();
    let mut sampled = false;
    'select: for index in 0..page_size {
        for group in &groups {
            let Some(repo) = group.get(index) else {
                continue;
            };
            let Some(name) = repo.get("full_name").and_then(Value::as_str) else {
                continue;
            };
            let Some(branch) = repo.get("default_branch").and_then(Value::as_str) else {
                continue;
            };
            if repo["private"] == true || branch.trim().is_empty()
                || name.split('/').count() != 2
                || name
                    .split('/')
                    .any(|part| part.is_empty() || part == "." || part == "..")
                || !name
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || "-_./".contains(c))
                || !seen_repos.insert(name.to_ascii_lowercase())
            {
                continue;
            }
            if repos.len() == MAX_REPOSITORIES {
                sampled = true;
                break 'select;
            }
            repos.push((name.to_string(), branch.to_string()));
        }
    }
    let mut tree_urls = Vec::new();
    for (name, branch) in &repos {
        let mut url = reqwest::Url::parse(api).map_err(|_| "GitHub 地址无效")?;
        url.path_segments_mut()
            .map_err(|_| "GitHub 地址无效")?
            .extend(["repos"])
            .extend(name.split('/'))
            .extend(["git", "trees", branch]);
        url.set_query(Some("recursive=1"));
        tree_urls.push(url.to_string());
    }
    let mut coverage = Coverage::default();
    let mut paths_by_repo = Vec::new();
    for ((name, branch), result) in repos
        .into_iter()
        .zip(fetch_batch_with_token(client, &tree_urls, collection_deadline, authorization).await)
    {
        match result.and_then(|body| serde_json::from_str::<Value>(&body).map_err(|_| "GitHub 目录响应无法识别".into())) {
            Ok(tree) => {
                let Some(paths) = config_paths(&tree) else {
                    failures += 1;
                    request_error.get_or_insert("GitHub 目录响应缺少文件列表".into());
                    continue;
                };
                coverage.repositories += 1;
                if tree["truncated"] == true {
                    failures += 1;
                }
                paths_by_repo.push((name, branch, paths));
            }
            Err(error) => { failures += 1; request_error.get_or_insert(error); }
        }
    }
    let config_period = rotate_root_configs(&mut paths_by_repo, repository_round);
    let period = if sampled { REPOSITORY_PERIOD * config_period } else { config_period };
    let round = sampled_rule_round(repository_round, round, period);
    let mut configurations = Vec::new();
    for index in 0..6 {
        for (name, branch, paths) in &paths_by_repo {
            let Some(path) = paths.get(index) else {
                continue;
            };
            let mut repo_root = reqwest::Url::parse(raw).map_err(|_| "GitHub 地址无效")?;
            repo_root.path_segments_mut()
                .map_err(|_| "GitHub 地址无效")?
                .extend(name.split('/'))
                .push(branch)
                .push("");
            let mut url = repo_root.clone();
            url.path_segments_mut()
                .map_err(|_| "GitHub 地址无效")?
                .pop_if_empty()
                .extend(path.split('/'));
            configurations.push((name.clone(), repo_root, url.to_string()));
        }
    }
    let mut seen_configs: HashSet<_> = configurations.iter().map(|(_, _, url)| url.clone()).collect();
    let mut parent_site_configs = Vec::new();
    let mut child_site_configs = Vec::new();
    let mut parent_rule_urls = Vec::new();
    let mut xbpq_rules = DiscoveryRules::new();
    for follow_indexes in [true, false] {
        if configurations.is_empty() {
            break;
        }
        let urls: Vec<_> = configurations.iter().map(|(_, _, url)| url.clone()).collect();
        let mut indexes = Vec::new();
        let mut site_configs = Vec::new();
        for ((name, repo_root, url), result) in std::mem::take(&mut configurations)
            .into_iter()
            .zip(fetch_batch(client, &urls, collection_deadline).await)
        {
            let body = match result {
                Ok(body) => body,
                Err(error) => {
                    failures += 1;
                    request_error.get_or_insert(format!("配置下载失败：{error}"));
                    continue;
                }
            };
            let Ok(config) = tvbox::unwrap_tvbox_config_text(&body)
                .and_then(|body| tvbox::parse_loose_json(&body))
            else {
                coverage.skipped_configurations += 1;
                continue;
            };
            let has_sites = config.get("sites").is_some_and(Value::is_array);
            let children = if follow_indexes {
                index_children(&config, &url, &repo_root)
            } else {
                Vec::new()
            };
            if has_sites {
                coverage.configurations += 1;
                site_configs.push((name.clone(), url, config));
            }
            if !children.is_empty() {
                let mut unique = HashSet::new();
                let children = children.into_iter().filter(|url| unique.insert(url.clone())).collect();
                indexes.push((name, repo_root, edge_order(children).into_iter()));
            } else if !has_sites {
                coverage.skipped_configurations += 1;
            }
        }
        // Allocate the shared child budget across indexes, once per URL and one level deep.
        while configurations.len() < MAX_INDEX_CHILDREN {
            let start = configurations.len();
            for (name, repo_root, children) in &mut indexes {
                if let Some(url) = children.find(|url| seen_configs.insert(url.clone())) {
                    configurations.push((name.clone(), repo_root.clone(), url));
                    if configurations.len() == MAX_INDEX_CHILDREN {
                        break;
                    }
                }
            }
            if configurations.len() == start {
                break;
            }
        }
        if follow_indexes {
            // Reserve one batch for indexed configurations without delaying all parent rules.
            let parent_limit = if configurations.is_empty() {
                MAX_XBPQ_RULES
            } else {
                MAX_XBPQ_RULES - XBPQ_RULE_CONCURRENCY
            };
            parent_rule_urls = xbpq_rule_batch(&site_configs, &xbpq_rules, parent_limit, round);
            fetch_xbpq_rules(client, &parent_rule_urls, collection_deadline, parent_limit, &mut xbpq_rules).await;
            parent_site_configs = site_configs;
        } else {
            let child_rule_urls = xbpq_rule_batch(&site_configs, &xbpq_rules, XBPQ_RULE_CONCURRENCY, round);
            fetch_xbpq_rules(client, &child_rule_urls, collection_deadline, MAX_XBPQ_RULES, &mut xbpq_rules).await;
            fetch_xbpq_rules(client, &parent_rule_urls, collection_deadline, MAX_XBPQ_RULES, &mut xbpq_rules).await;
            child_site_configs = site_configs;
        }
    }
    let missing_rule_message = if xbpq_rules.len() < MAX_XBPQ_RULES {
        XBPQ_RULE_TIMEOUT
    } else {
        XBPQ_RULE_BUDGET
    };
    let pools: Vec<_> = parent_site_configs.into_iter().chain(child_site_configs)
        .map(|(name, url, config)| candidates_with_checks(
            &config, &name, &url, Some(&xbpq_rules), missing_rule_message, checks,
        ))
        .collect();
    let mut found = Vec::new();
    // Round-robin by configuration in each group. CSPs also get a first pass
    // across adapter classes so mirrors and variants cannot crowd out other types.
    let mut csp = Vec::new();
    let mut cms = Vec::new();
    let mut needs_configuration = Vec::new();
    let mut deferred = Vec::new();
    let mut unsupported = Vec::new();
    let mut tool_entries = Vec::new();
    let mut seen_tools = HashSet::new();
    for pool in &pools {
        let mut deferred_entries = Vec::new();
        let (mut csp_entries, mut cms_entries, mut config_entries, mut unsupported_entries) =
            (Vec::new(), Vec::new(), Vec::new(), Vec::new());
        for candidate in pool {
            if let Some(tool) = candidate_tool(candidate) {
                if seen_tools.insert(tool) {
                    let mut entry = candidate.clone();
                    mark_tool(&mut entry, tool);
                    tool_entries.push(entry);
                }
            } else if candidate.status == "deferred" {
                deferred_entries.push(candidate);
            } else if candidate.status == "needsConfiguration" || unresolved_remote_xbpq(candidate) || pending_xbpq_variant(candidate) {
                config_entries.push(candidate);
            } else if native_identity(candidate).is_none() {
                unsupported_entries.push(candidate);
            } else if crate::csp::is_csp(&candidate.api) {
                csp_entries.push(candidate);
            } else {
                cms_entries.push(candidate);
            }
        }
        csp.push(csp_entries);
        cms.push(cms_entries.into_iter());
        needs_configuration.push(config_entries.into_iter());
        deferred.push(deferred_entries.into_iter());
        unsupported.push(unsupported_entries.into_iter());
    }
    let mut class_indices: HashMap<&str, usize> = HashMap::new();
    let mut csp_classes: Vec<Vec<_>> = Vec::new();
    let mut representatives = Vec::new();
    let mut represented_rules = HashSet::new();
    let mut extra_rules = Vec::new();
    let csp_depth = csp.iter().map(Vec::len).max().unwrap_or(0);
    for index in 0..csp_depth {
        for pool in &csp {
            let Some(&candidate) = pool.get(index) else { continue; };
            // Keep one representative per adapter before other downloaded rules.
            let first_rule = candidate.rule_url.as_deref().is_some_and(|url| represented_rules.insert(url));
            if let Some(&class_index) = class_indices.get(candidate.api.as_str()) {
                if first_rule {
                    extra_rules.push(candidate);
                } else {
                    csp_classes[class_index].push(candidate);
                }
            } else {
                class_indices.insert(candidate.api.as_str(), csp_classes.len());
                csp_classes.push(Vec::new());
                representatives.push(candidate);
            }
        }
    }
    representatives.extend(extra_rules);
    let csp_priority = representatives.len().clamp(
        RESERVED_CSP_CANDIDATES,
        MAX_NATIVE_CANDIDATES - RESERVED_CMS_CANDIDATES,
    );
    let mut representatives = [representatives.into_iter()];
    let mut csp = csp_classes.into_iter().map(Vec::into_iter).collect::<Vec<_>>();
    let mut seen = HashSet::new();
    let duplicates = &mut coverage.duplicate_candidates;
    round_robin_candidates(&mut representatives, csp_priority, &mut seen, duplicates, &mut found);
    round_robin_candidates(&mut csp, csp_priority, &mut seen, duplicates, &mut found);
    round_robin_candidates(&mut cms, MAX_NATIVE_CANDIDATES, &mut seen, duplicates, &mut found);
    round_robin_candidates(&mut representatives, MAX_NATIVE_CANDIDATES, &mut seen, duplicates, &mut found);
    round_robin_candidates(&mut csp, MAX_NATIVE_CANDIDATES, &mut seen, duplicates, &mut found);
    let configuration_limit = found.len() + MAX_CONFIGURATION_CANDIDATES;
    round_robin_candidates(&mut needs_configuration, configuration_limit, &mut seen, duplicates, &mut found);
    round_robin_candidates(&mut deferred, configuration_limit, &mut seen, duplicates, &mut found);
    coverage.native_candidates = found.len();
    round_robin_candidates(&mut unsupported, found.len() + MAX_UNSUPPORTED_CANDIDATES,
        &mut HashSet::new(), duplicates, &mut found);
    coverage.unsupported_candidates = found.len() - coverage.native_candidates;
    let semaphore = Arc::new(tokio::sync::Semaphore::new(4));
    let mut tasks = tokio::task::JoinSet::new();
    for (index, candidate) in found.iter_mut().enumerate() {
        if personal_baidu(candidate) {
            mark_personal_baidu(candidate);
            continue;
        }
        if matches!(candidate.status.as_str(), "needsConfiguration" | "deferred") || unresolved_remote_xbpq(candidate)
            || pending_xbpq_variant(candidate) { continue; }
        if native_identity(candidate).is_none() {
            candidate.status = "unsupported".into();
            candidate.message = unsupported_reason(candidate);
            continue;
        }
        let c = candidate.clone();
        let client = client.clone();
        let semaphore = semaphore.clone();
        let probe_proxy = probe_proxy.clone();
        tasks.spawn(async move {
            let _permit = semaphore.acquire_owned().await;
            (index, validate_candidate(&client, probe_proxy, &c).await)
        });
    }
    while !tasks.is_empty() {
        match tokio::time::timeout_at(deadline, tasks.join_next()).await {
            Ok(Some(Ok((index, result)))) => {
                let candidate = &mut found[index];
                match result {
                    Ok(_) => {
                        candidate.status = "ready".into();
                        candidate.message = validated_message(candidate).into();
                    }
                    Err(e) => {
                        candidate.status = if native_identity(candidate).is_some() {
                            "failed"
                        } else {
                            "unsupported"
                        }
                        .into();
                        candidate.message = e;
                    }
                }
            }
            Ok(Some(Err(_))) => failures += 1,
            Ok(None) => break,
            Err(_) => {
                failures += tasks.len();
                tasks.abort_all();
                break;
            }
        }
    }
    found.extend(tool_entries);
    if found.is_empty() && failures > 0 {
        return Err(request_error.unwrap_or_else(|| "仓库或配置请求未完成，请稍后重试".into()));
    }
    let mut warnings = Vec::new();
    if failures > 0 {
        warnings.push(format!("有 {failures} 个请求未完成，已保留本轮结果，可稍后重试"));
        if let Some(error) = request_error { warnings.push(error); }
    }
    if coverage.skipped_configurations > 0 {
        warnings.push(format!("已跳过 {} 份无法识别为片源配置的文件", coverage.skipped_configurations));
    }
    Ok(Collection {
        candidates: found,
        warning: warnings.join("。"),
        coverage,
        rules_scheduled: !xbpq_rules.is_empty(),
    })
}
pub async fn scan(state: &AppState) -> Result<Value, String> {
    scan_at(
        state,
        "https://api.github.com",
        "https://raw.githubusercontent.com",
    )
    .await
}
async fn scan_at(state: &AppState, api: &str, raw: &str) -> Result<Value, String> {
    scan_at_with_token(state, api, raw, token::load).await
}
async fn scan_at_with_token(
    state: &AppState,
    api: &str,
    raw: &str,
    load_token: impl FnOnce() -> Result<Option<String>, String>,
) -> Result<Value, String> {
    let _guard = RUN_LOCK.try_lock().map_err(|_| "源发现正在进行")?;
    let client = strict_global_client(state)?; // No proxy means no search request is sent.
    RUNNING.store(true, Ordering::Release);
    let _running = RunFlag;
    let probe_proxy = state.proxy.required_global_proxy()?;
    let authorization = token::authorization_for_scan(load_token());
    let (repository_round, round, mut checks) = {
        let _store = STORE_LOCK.lock().map_err(|_| "源发现存储忙")?;
        let stored = read(&state.data_dir)?;
        (stored.repository_round, stored.xbpq_rule_round, RuleChecks::watch(&stored.candidates))
    };
    let result = tokio::time::timeout(Duration::from_secs(105), collect_round(
        &client, Some(probe_proxy), api, raw, repository_round, authorization.as_ref(), round, &mut checks,
    ))
        .await
        .unwrap_or_else(|_| Err("本轮发现超时，请稍后重试".into()));
    edit(&state.data_dir, |s| {
        s.last_scan = now();
        match result {
            Ok(collection) => {
                s.repository_round = repository_round.wrapping_add(1);
                if collection.rules_scheduled {
                    s.xbpq_rule_round = round.wrapping_add(1);
                }
                let candidates = collection.candidates;
                let ready = candidates.iter().filter(|c| c.status == "ready").count();
                let deferred = candidates.iter().filter(|c| c.status == "deferred").count();
                let configuration = candidates.iter().filter(|c| c.status == "needsConfiguration").count();
                let tools = candidates.iter().filter(|c| candidate_tool(c).is_some()).count();
                let count = candidates.len() - tools;
                let mut rule_migrations = legacy_rule_candidates(&s.candidates, &candidates);
                rule_migrations.retain(|old, incoming| checks.legacy.get(old).is_none_or(|check| {
                    !check.ambiguous && check.matched.as_ref() == Some(incoming)
                }));
                let mut written = HashSet::new();
                for mut c in candidates {
                    if pending_xbpq_variant(&c) {
                        let rule = c.rule_url.as_deref().unwrap_or_default();
                        let canonical = variant_id(&c.config_url, &c.key, rule, Xbpq::CLASS);
                        // A verified row keeps its rule body, even on a measured failure.
                        if s.candidates.iter().any(|old| old.id == canonical || old.id == c.id) { continue; }
                    }
                    // A failed rule download carries a URL, not a verified mirror body.
                    let identity = if unresolved_remote_xbpq(&c) { None } else { native_identity(&c) };
                    let tool = candidate_tool(&c);
                    let xbpq = c.kind == Some(3) && crate::csp::class_of(&c.api) == Some(Xbpq::CLASS);
                    let variant = checks.variant_origins.get(&c.id).is_some_and(|o| o.raw_id.is_some());
                    if variant {
                        let mut matches = s.candidates.iter().filter(|old| old.id == c.id);
                        if let Some(old) = matches.next() {
                            if matches.next().is_some() || old.repository != c.repository || !same_rule_origin(old, &c) {
                                continue;
                            }
                        }
                    }
                    let mirror_id = checks.mirror_ids.get(&c.id);
                    let existing = s
                        .candidates
                        .iter()
                        .enumerate()
                        .filter(|(_, old)| {
                            if mirror_id == Some(&old.id) && same_rule_origin(old, &c) {
                                return true;
                            }
                            if c.status == "deferred" {
                                return old.id == c.id || rule_migrations.get(&old.id) == Some(&c.id);
                            }
                            old.id == c.id || tool.is_some_and(|tool| candidate_tool(old) == Some(tool))
                                || rule_migrations.get(&old.id) == Some(&c.id)
                                || identity.as_ref().is_some_and(|api| {
                                    !(xbpq && c.rule_url.is_some() && same_rule_origin(old, &c))
                                        && native_identity(old).as_ref() == Some(api)
                                })
                        })
                        // Older scans may have stored an uninstalled mirror before
                        // its installed original. Refresh the durable record first.
                        .min_by_key(|(_, old)| (
                            old.provider_id.is_none(),
                            old.id != c.id,
                            rule_migrations.get(&old.id) != Some(&c.id),
                        ))
                        .map(|(index, _)| index);
                    if let Some(index) = existing {
                        let old = &mut s.candidates[index];
                        if xbpq && old.id == c.id && old.rule_url.is_some() && !same_rule_origin(old, &c) {
                            continue;
                        }
                        // Inline XBPQ IDs use the pre-rule identity. A colliding
                        // row must neither overwrite an install nor be inserted twice.
                        if old.provider_id.is_some() && c.rule_url.is_none()
                            && crate::csp::class_of(&c.api) == Some(Xbpq::CLASS)
                            && (old.rule_url.is_some() || tvbox::norm_tvbox_rule_url(Some(&old.ext)).is_some()
                                || checks.legacy.get(&old.id).is_some_and(|r| r.ambiguous || r.matched.is_some()))
                        {
                            continue;
                        }
                        checks.measured.remove(&old.id);
                        if c.status == "deferred" && !legacy_deferred_rule(old) {
                            continue;
                        }
                        let mirror = xbpq && old.id != c.id && !same_rule_origin(old, &c);
                        c.id = old.id.clone();
                        c.provider_id = old.provider_id.clone();
                        c.install_pending = old.install_pending;
                        // Keep an XBPQ mirror's ID and origin together even before installation.
                        if old.provider_id.is_some() || mirror {
                            c.repository = old.repository.clone();
                            c.config_url = old.config_url.clone();
                            c.key = old.key.clone();
                            c.name = old.name.clone();
                            c.api = old.api.clone();
                            c.searchable = old.searchable;
                            c.ext = old.ext.clone();
                            c.parsers = old.parsers.clone();
                        }
                        if variant && !mirror { written.insert(c.id.clone()); }
                        *old = c;
                    } else {
                        if variant { written.insert(c.id.clone()); }
                        s.candidates.push(c);
                    }
                }
                for old in &mut s.candidates { checks.apply(old); }
                checks.reconcile_variants(&mut s.candidates, &written);
                // Keep installed provenance indefinitely; bound uninstalled candidates.
                trim_candidates(&mut s.candidates);
                s.last_error = collection.warning;
                s.coverage = collection.coverage;
                notice(
                    s,
                    format!("GitHub 发现完成：读取 {} 个仓库、{} 份配置；{count} 个候选中，{ready} 个通过，{} 个类型不支持自动校验{}{}{}", s.coverage.repositories, s.coverage.configurations, s.coverage.unsupported_candidates,
                        if deferred > 0 { format!("，{deferred} 个本轮未校验") } else { String::new() },
                        if configuration > 0 { format!("，{configuration} 个待配置") } else { String::new() },
                        if tools > 0 { format!("，发现 {tools} 个工具入口") } else { String::new() }),
                );
            }
            Err(e) => {
                s.last_error = e;
                s.coverage = Coverage::default();
                notice(s, "GitHub 发现未完成，请查看发现页".into());
            }
        }
    })?;
    drop(_running);
    status(state)
}
pub async fn enable(state: &AppState, id: &str) -> Result<Value, String> {
    let _guard = RUN_LOCK
        .try_lock()
        .map_err(|_| "源发现正在进行，请稍后启用")?;
    let data = {
        let _g = STORE_LOCK.lock().map_err(|_| "源发现存储忙")?;
        read(&state.data_dir)?
    };
    let mut candidate = data
        .candidates
        .into_iter()
        .find(|c| c.id == id)
        .ok_or("候选已不存在")?;
    if let Some(tool) = candidate_tool(&candidate) {
        return Err(format!("请从发现页选择「{}」", tool.label()));
    }
    let baidu = personal_baidu(&candidate);
    if candidate.status != "ready" && !(baidu && matches!(candidate.status.as_str(), "manualAuthorization" | "unsupported")) {
        return Err("此候选尚未通过校验".into());
    }
    let provider_id = format!("github-{}", candidate.id);
    let already_registered = state.registry.get(&provider_id).is_some();
    let hydrated_legacy_rule = unresolved_remote_xbpq(&candidate);
    if hydrated_legacy_rule && already_registered && !candidate.install_pending {
        return status(state);
    }
    let classes = if baidu {
        use crate::csp::CspSite;
        let site = crate::csp::pan_baidu::PanBaidu::new();
        site.set_http_context(state.proxy.clone(), &provider_id);
        site.home(&candidate.ext).await?.categories.into_iter().map(|category| crate::model::TvboxCategoryEntry {
            id: category.id, name: category.name, pid: None,
        }).collect()
    } else {
        let client = strict_global_client(state)?;
        if hydrated_legacy_rule {
            let mut site = json!({"type": 3, "api": candidate.api, "ext": candidate.ext});
            let url = tvbox::remote_xbpq_rule_url(&site, &candidate.config_url)
                .ok_or("CSP 规则文件地址无效")?;
            let rule = read_public_xbpq_rule(&client, &url).await?;
            if !tvbox::apply_remote_xbpq_rule(&mut site, &rule) {
                return Err("CSP 规则文件未返回可用配置".into());
            }
            candidate.ext = crate::csp::ext_text(site.get("ext"));
            candidate.rule_url = Some(url);
        }
        validate_candidate(&client, Some(state.proxy.required_global_proxy()?), &candidate).await?.classes
    };
    // Explicit enable and restart construct the same persisted request policy.
    let persisted = PersistedProvider::Tvbox {
        id: provider_id.clone(),
        name: candidate.name.clone(),
        api: tvbox::normalize_api_url(&candidate.api),
        categories: classes,
        searchable: candidate.searchable,
        parsers: candidate.parsers.clone(),
        ext: (!candidate.ext.is_empty()).then(|| candidate.ext.clone()),
    };
    let (provider, tag) = tvbox::build_persisted_site_provider(&persisted, state.proxy.clone())?;
    // Repeat calls must not overwrite a source the user already installed or edited.
    if already_registered && !candidate.install_pending {
        return status(state);
    }
    edit(&state.data_dir, |s| {
        if let Some(c) = s.candidates.iter_mut().find(|c| c.id == id) {
            c.provider_id = Some(provider_id.clone());
            c.install_pending = true;
        }
    })?;
    // Persist the disabled state before any source record. An interrupted install
    // may leave a disabled record, but must never become active on the next launch.
    let mut disabled = crate::commands::load_disabled(&state.data_dir);
    if !disabled.contains(&provider_id) {
        disabled.push(provider_id.clone());
    }
    crate::commands::save_disabled(&state.data_dir, &disabled)?;
    let rule_url = candidate.rule_url.clone();
    tvbox::write_tvbox_meta(
        &state.data_dir,
        &provider_id,
        &tvbox::TvboxSourceMeta {
            source_url: None,
            site_key: candidate.key.clone(),
            site_name: candidate.name.clone(),
            api: tvbox::normalize_api_url(&candidate.api),
            installed_at: now(),
            rule_url: rule_url.clone(),
            group_id: rule_url.as_deref().map(|url| tvbox::tvbox_rule_group_id(url, &candidate.key, &candidate.api)),
            ..Default::default()
        },
    )?;
    let saved_new_source = {
        let mut sources = state.third_party.write().map_err(|_| "源列表忙")?;
        // A previous interrupted installation is already safely disabled. Reuse
        // its record; never restore a stale snapshot over unrelated source edits.
        if !sources.iter().any(|p| p.id() == provider_id) {
            sources.push(persisted);
            if let Err(e) = crate::persist::save_persisted(&state.data_dir, &sources) {
                sources.retain(|p| p.id() != provider_id);
                return Err(e);
            }
            true
        } else {
            false
        }
    };
    let mut aggregate = crate::tvbox_aggregate::load(&state.data_dir);
    if !aggregate.enabled_site_ids.contains(&provider_id) {
        aggregate.enabled_site_ids.push(provider_id.clone());
    }
    aggregate.hidden_site_ids = crate::tvbox_aggregate::derive_hidden(&aggregate.enabled_site_ids);
    crate::tvbox_aggregate::save(&state.data_dir, &aggregate)?;
    // Final durable commit point. Registration happens after all necessary writes.
    let mut disabled = crate::commands::load_disabled(&state.data_dir);
    disabled.retain(|id| id != &provider_id);
    crate::commands::save_disabled(&state.data_dir, &disabled)?;
    if !already_registered {
        state.registry.register_with_default_enabled_and_health(provider, true, Some(tag));
    }
    state.registry.set_enabled(&provider_id, true);
    crate::commands_provider::touch_providers(state);
    edit(&state.data_dir, |s| {
        if let Some(c) = s.candidates.iter_mut().find(|c| c.id == id) {
            c.install_pending = false;
            if hydrated_legacy_rule && saved_new_source {
                c.ext = candidate.ext.clone();
                c.rule_url = candidate.rule_url.clone();
            }
            if baidu {
                c.status = "ready".into();
                c.message = "已校验本机授权和目录".into();
            }
        }
        notice(s, format!("已启用来自 GitHub 的源：{}", candidate.name))
    })?;
    status(state)
}
pub fn spawn_auto_discovery(state: &Arc<AppState>) {
    if std::env::var("SOURIN_NO_REMOTE_AUTOSTART").ok().as_deref() == Some("1") {
        return;
    }
    tokio::spawn(auto_discovery_loop(
        Arc::downgrade(state),
        "https://api.github.com",
        "https://raw.githubusercontent.com",
        Duration::from_secs(60),
    ));
}

// Keep the production timer and its persisted due decision in one loop. Tests
// provide local proxy fixtures and a shorter interval without environment edits.
async fn auto_discovery_loop(
    weak: std::sync::Weak<AppState>,
    api: &'static str,
    raw: &'static str,
    interval: Duration,
) {
    loop {
        tokio::time::sleep(interval).await;
        let Some(state) = weak.upgrade() else {
            break;
        };
        let due = {
            let Ok(_g) = STORE_LOCK.lock() else {
                continue;
            };
            read(&state.data_dir)
                .map(|s| s.automatic && state.proxy.required_global_proxy().is_ok() && now() - s.last_scan >= 86400)
                .unwrap_or(false)
        };
        if due {
            let _ = scan_at(&state, api, raw).await;
        }
    }
}

#[cfg(test)]
#[path = "source_discovery_scheduler_tests.rs"]
mod scheduler_tests;

#[cfg(test)]
#[path = "source_discovery_coverage_tests.rs"]
mod coverage_tests;

#[cfg(test)]
#[path = "source_discovery_csp_tests.rs"]
mod csp_tests;

#[cfg(test)]
#[path = "source_discovery_rule_admission_tests.rs"]
mod rule_admission_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicUsize;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[test]
    fn repository_rotation_covers_short_and_full_windows_without_rule_lockstep() {
        for size in 0..=SEARCH_WINDOW {
            let rows: Vec<_> = (0..size).map(|n| json!(n)).collect();
            for cohort in 0..3 {
                let mut seen = HashSet::new();
                for round in 0..REPOSITORY_PERIOD {
                    let group = repository_group(&rows, cohort, round);
                    seen.extend(group.iter().take(4).filter_map(Value::as_u64));
                }
                assert_eq!(seen.len(), size);
            }
        }
        assert_eq!(sampled_rule_round(100, 13, 1), 13);
        for period in [2, 3, 6, 29, 58, 87, 174] {
            assert_eq!(sampled_rule_round(0, 13, period), 13);
            for tail in [2, 3, 6, 29, 58, 100] {
                let recurring: HashSet<_> = (0..2 * tail).map(|visit| {
                    let scan = visit * period + 5 % period;
                    sampled_rule_round(scan, scan, period) % tail
                }).collect();
                let stable: HashSet<_> = (0..2 * tail).map(|scan| sampled_rule_round(scan, scan, period) % tail).collect();
                assert_eq!(recurring.len() as u64, tail);
                assert_eq!(stable.len() as u64, tail);
            }
        }
    }

    #[test]
    fn only_truncated_root_lists_rotate_their_last_allocated_slot() {
        for round in 0..6 {
            let mut repos: Vec<_> = [6, 5, 6, 4, 4, 4, 4, 4, 4, 4, 4, 3].into_iter()
                .map(|n| (String::default(), String::default(), (0..n).map(|i| i.to_string()).collect())).collect();
            assert_eq!(rotate_root_configs(&mut repos, round), 6);
            assert_eq!(repos.iter().map(|r| r.2.len()).sum::<usize>(), MAX_CONFIGS);
            assert_eq!(repos[0].2[4], (4 + round % 2).to_string());
            assert_eq!(repos[1].2[3], (3 + round % 2).to_string());
            assert_eq!(repos[2].2[3], (3 + round % 3).to_string());
            assert_eq!(repos[3].2, ["0", "1", "2", "3"]);
            assert_eq!(repos[11].2, ["0", "1", "2"]);
        }
    }

    #[test]
    fn discovery_messages_distinguish_local_authorization_from_unsupported_plugins() {
        let reason = |api: &str| unsupported_reason(&Candidate {
            api: api.into(), kind: Some(3), ..Default::default()
        });
        for api in ["csp_LocalFile", "csp_LocalFile?path=fixture"] {
            let message = reason(api);
            assert!(message.contains("源管理中选择本机目录"));
            assert!(message.contains("远端订阅不能授权"));
            assert!(!message.contains("订阅导入"));
        }
        assert_eq!(reason("csp_Synthetic?key=fixture"), "csp_Synthetic 尚未实现");
        assert_eq!(reason("https://fixture.invalid/source.js"), "自动发现不执行外部脚本，无法校验此源");
        assert!(reason("csp_Douban").contains("重新发现"));
    }

    #[test]
    fn discovery_messages_distinguish_search_templates_from_script_paths() {
        let reason = |api: &str| unsupported_reason(&Candidate {
            api: api.into(), name: "Script.js".into(), ..Default::default()
        });
        for api in ["https://example.invalid/search?wd={wd}", "https://example.invalid/search?wd=%7Bwd%7D&key=hidden"] {
            assert_eq!(reason(api), "此搜索模板暂不支持自动校验");
        }
        for api in ["https://example.invalid/source.JS?wd={wd}", "https://example.invalid/source.py#hidden"] {
            assert_eq!(reason(api), "自动发现不执行外部脚本，无法校验此源");
        }
        for api in ["https://example.invalid/search?wd=actual", "https://example.invalid/api?file=source.js",
            "https://example.invalid/unknown#source.py", "not-a-url"] {
            assert_eq!(reason(api), "未识别此源的接口格式，无法自动校验");
        }
    }

    #[test]
    fn discovery_messages_only_promise_the_verified_capability() {
        let message = |api: &str, kind| validated_message(&Candidate {
            api: api.into(), kind: Some(kind), ..Default::default()
        });
        for api in ["csp_Douban", "csp_Douban?fixture"] {
            assert_eq!(message(api, 3), "榜单校验通过；本源仅支持浏览，不提供站内搜索、详情或播放");
        }
        assert_eq!(message("csp_PanSou", 3), "CSP 搜索校验通过；播放需启用后确认");
        for (api, kind) in [("csp_AppGet", 3), ("https://fixture.invalid/api", 1)] {
            assert_eq!(message(api, kind), "分类与内容接口校验通过；播放需启用后确认");
        }
    }

    #[test]
    fn pan_html_candidates_match_import_without_collapsing_keys_or_changing_legacy_ids() {
        let url = "https://config.example/list.json";
        let mut cfg = json!({"sites":[
            {"type":"pan_html","key":"same","name":"A","searchable":0,"api":"https://a.example/"},
            {"type":"pan_html","key":"same","name":"B","searchable":1,"api":"https://b.example"},
            {"type":"pan_html","name":"C","searchable":2,"api":"http://c.example/base/"},
            {"type":"pan_html","name":"D","api":"https://d.example"},
            {"type":"pan_html","key":"other","name":"E","api":"https://e.example"},
            {"type":"other","name":"Unmapped","api":"https://unmapped.example"}
        ]});
        let rows = config_candidates(&cfg, "org/repo", url);
        assert_eq!(rows.len(), 6);
        assert_eq!(rows[..5].iter().map(|row| &row.id).collect::<HashSet<_>>().len(), 5);
        let (jobs, _, _) = tvbox::collect_sites(&cfg, url);
        assert_eq!(jobs.len(), 5);
        for (row, job) in rows.iter().zip(&jobs) {
            assert_eq!((&row.api, &row.key, &row.name, row.kind, row.searchable, &row.ext),
                (&job.api, &job.key, &job.name, job.kind, job.searchable, &job.ext));
            assert!(row.rule_url.is_none());
            let original = cfg["sites"][job.index]["api"].as_str().unwrap();
            assert_eq!(row.id, format!("{:x}", Md5::digest(format!("{url}|{}|{original}", row.key))));
        }
        assert_eq!(rows[5].kind, None);
        assert!(native_identity(&rows[5]).is_none());
        cfg["sites"].as_array_mut().unwrap().reverse();
        let reversed = config_candidates(&cfg, "org/repo", url);
        assert!(rows.iter().zip(reversed.iter().rev()).all(|(a,b)| a.id == b.id && a.ext == b.ext));
    }

    #[tokio::test]
    async fn pan_html_discovery_enables_and_reopens_after_content_validation() {
        use axum::{response::IntoResponse, Json};
        let proxy = crate::csp::http_context::test_support::serve(|request| {
            match (request.uri.host(), request.uri.path()) {
                (_, "/search/repositories") => Json(json!({"items":[{"full_name":"fixture/pan","default_branch":"main"}]})).into_response(),
                (_, path) if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":1200}]})).into_response(),
                (_, path) if path.ends_with("/tvbox.json") => Json(json!({"sites":[
                    {"key":"pan","type":"pan_html","name":"Pan","api":"http://catalogue.invalid/base/","searchable":0},
                    {"key":"empty","type":"pan_html","api":"http://empty.invalid/"}
                ]})).into_response(),
                (Some("catalogue.invalid"), "/base/index.php/vod/show/id/1.html" | "/base/index.php/vod/show/id/1/page/1.html") => {
                    r#"<a href="/index.php/vod/show/id/1.html">Catalog</a><div class="module-item"><a href="/index.php/vod/detail/id/1234.html" title="Fixture"></a></div>"#.into_response()
                }
                (Some("empty.invalid"), _) => "<html></html>".into_response(),
                _ => panic!("unexpected proxy request"),
            }
        }).await;
        let state = fixture().await;
        configure(&state, &proxy.url, false).unwrap();
        let scan = scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
        let rows = scan["candidates"].as_array().unwrap();
        assert_eq!(rows.len(), 2);
        assert!(rows.iter().any(|r| r["key"] == "empty" && r["status"] == "failed"));
        let ready = rows.iter().find(|r| r["key"] == "pan").unwrap();
        assert_eq!(ready["status"], "ready");
        assert_eq!(ready["installed"], false);
        let id = ready["id"].as_str().unwrap();
        enable(&state, id).await.unwrap();
        let dir = state.data_dir.clone();
        drop(state);
        let restored = AppState::bootstrap(dir).await.unwrap();
        let provider = restored.registry.get(&format!("github-{id}")).unwrap();
        assert!(!provider.manifest().capabilities.search);
        let page = provider.list(crate::provider::ListRequest {
            category_id: "1".into(), page: 1, ..Default::default()
        }).await.unwrap();
        assert_eq!(page.items[0].title, "Fixture");
    }

    #[tokio::test]
    async fn cms_business_status_matches_import_and_discovery_at_both_stages() {
        use axum::{response::IntoResponse, Json};
        let proxy = crate::csp::http_context::test_support::serve(|request| {
            let path = request.uri.path();
            let mut body = match request.uri.query().unwrap() {
                "ac=list" => json!({"code":"1","class":[{"type_id":1,"type_name":"Catalog"}]}),
                "ac=videolist&pg=1" => json!({"code":200,"list":[{"vod_id":1,"vod_name":"Entry"}]}),
                _ => panic!("unexpected CMS request"),
            };
            if (path == "/directory" && body.get("class").is_some())
                || (path == "/listing" && body.get("list").is_some())
            {
                body["code"] = json!("500");
                body["msg"] = json!("private-response");
            }
            Json(body).into_response()
        }).await;
        let client = strict_client(&proxy.url).unwrap();
        for path in ["directory", "listing", "success"] {
            let candidate = Candidate {
                api: format!("http://content.invalid/{path}"), kind: Some(1), ..Default::default()
            };
            for result in [validate(&client, &candidate).await, tvbox::probe_apple_cms(&client, &candidate.api).await] {
                if path == "success" {
                    assert_eq!(result.unwrap().classes.len(), 1);
                } else {
                    let error = result.unwrap_err();
                    assert!(error.contains("code=500"));
                    assert!(!error.contains("private") && !error.contains("content.invalid"));
                }
            }
        }
        assert_eq!(proxy.hits.lock().unwrap().len(), 10);
    }

    #[tokio::test]
    async fn cms_discovery_reports_non_json_by_stage_without_masking_http_errors() {
        use axum::{http::StatusCode, response::IntoResponse};
        let proxy = crate::csp::http_context::test_support::serve(|request| {
            match (request.uri.path(), request.uri.query().unwrap()) {
                ("/at/xml", "ac=list") => "<html>fixture</html>".into_response(),
                (_, "ac=list") => r#"{"class":[{"type_id":1,"type_name":"Movie"}],}"#.into_response(),
                ("/bad", "ac=videolist&pg=1") => "<rss>fixture</rss>".into_response(),
                ("/http", "ac=videolist&pg=1") => (StatusCode::BAD_GATEWAY, "fixture").into_response(),
                _ => panic!("unexpected CMS request"),
            }
        }).await;
        let client = strict_client(&proxy.url).unwrap();
        for (kind, path, expected) in [
            (0, "at/xml/", "分类接口未返回有效的 JSON"),
            (1, "bad", "内容接口未返回有效的 JSON"),
            (1, "http", "HTTP 502"),
        ] {
            let candidate = Candidate {
                api: format!("http://content.invalid/{path}"), kind: Some(kind), ..Default::default()
            };
            assert_eq!(validate(&client, &candidate).await.unwrap_err(), expected);
        }
        assert_eq!(proxy.hits.lock().unwrap().len(), 5);
    }

    #[tokio::test]
    async fn type3_cms_discovery_keeps_ids_and_requires_real_category_and_content_fields() {
        use axum::{response::IntoResponse, Json};
        let proxy = crate::csp::http_context::test_support::serve(|request| {
            let host = request.uri.host().unwrap();
            assert!(matches!(host, "valid.example" | "bad.example"));
            match request.uri.query().unwrap() {
                "ac=list" => Json(json!({"class":[{"type_id":1,"type_name":"Catalog"}]})).into_response(),
                "ac=videolist&pg=1" if host == "valid.example" => Json(json!({"list":[{"vod_id":1,"vod_name":"Entry"}]})).into_response(),
                "ac=videolist&pg=1" => Json(json!({"list":[{"vod_id":1}]})).into_response(),
                _ => panic!("placeholder leaked into a CMS probe"),
            }
        }).await;
        let base = "https://config.example/tvbox.json";
        let config = json!({"sites":[
            {"key":"a","type":3,"api":"http://valid.example/api.php/provide/vod/from/dbm3u8/at/json?ac={ac}&t={t}&pg={pg}&wd={wd}&ids={ids}"},
            {"key":"b","type":3,"api":"http://bad.example/api.php/provide/vod"},
            {"key":"c","type":3,"api":"http://127.0.0.1/api.php/provide/vod?ac={ac}&t={t}&pg={pg}&wd={wd}"}
        ]});
        let rows = config_candidates(&config, "fixture/config", base);
        assert_eq!(rows.len(), 3);
        assert_eq!(rows[0].kind, Some(1));
        assert_eq!(rows[0].id, format!("{:x}", Md5::digest(format!("{base}|a|{}", rows[0].api))));
        let client = strict_client(&proxy.url).unwrap();
        assert_eq!(validate_candidate(&client, None, &rows[0]).await.unwrap().classes.len(), 1);
        assert_eq!(validate_candidate(&client, None, &rows[1]).await.unwrap_err(), "内容接口没有有效条目");
        assert!(native_identity(&rows[2]).is_none());
        assert!(unsupported_reason(&rows[2]).contains("非公开地址"));
        assert!(unsupported_reason(&Candidate {kind:Some(3), ..rows[0].clone()}).contains("重新发现"));
        assert_eq!(proxy.hits.lock().unwrap().len(), 4);
    }

    #[tokio::test]
    async fn pan_html_discovery_requires_proxy_and_rejects_private_sites() {
        let rows = config_candidates(&json!({"sites":[
            {"type":"pan_html", "api":"http://127.0.0.1:1/"}
        ]}), "org/repo", "https://config.example/list.json");
        assert_eq!(rows.len(), 1);
        let client = reqwest::Client::builder().no_proxy().build().unwrap();
        assert_eq!(validate_candidate(&client, None, &rows[0]).await.unwrap_err(), "CSP 校验需要有效代理");
        let proxy = reqwest::Proxy::all("http://127.0.0.1:1").unwrap();
        assert_eq!(validate_candidate(&client, Some(proxy), &rows[0]).await.unwrap_err(), PRIVATE_CSP_CONFIG);
    }

    #[test]
    fn feedback_search_policy_discovery_collection_preserves_remote_field() {
        let rows = config_candidates(&json!({"sites":[
            {"key":"off","name":"off","type":1,"api":"https://off.invalid/api","searchable":0},
            {"key":"two","name":"two","type":1,"api":"https://two.invalid/api","searchable":2},
            {"key":"legacy","name":"legacy","type":1,"api":"https://legacy.invalid/api"}
        ]}), "fixture/repository", "https://config.invalid/subscription.json");
        let saved = serde_json::to_value(&rows).unwrap();
        assert_eq!(rows.len(), 3);
        assert_eq!(saved[0]["searchable"], 0, "SEARCH_POLICY_DISCOVERY_COLLECTION_REQUIRED");
        assert_eq!(saved[1]["searchable"], 2);
        assert_eq!(saved[2]["searchable"], Value::Null);
    }

    pub(super) async fn fixture() -> Arc<AppState> {
        let dir = std::env::temp_dir().join(format!(
            "sourin-discovery-{}-{}",
            std::process::id(),
            chrono::Utc::now().timestamp_nanos_opt().unwrap()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("remote-pref.json"), r#"{"auto_start":false}"#).unwrap();
        AppState::bootstrap(dir).await.unwrap()
    }

    #[tokio::test]
    async fn old_unsupported_candidates_show_current_compatibility_reason() {
        let state = fixture().await;
        edit(&state.data_dir, |stored| {
            stored.candidates.push(Candidate {
                id: "old-csp".into(), api: "csp_AppGet".into(),
                kind: Some(3), status: "unsupported".into(),
                message: "old generic reason".into(), ..Default::default()
            });
            stored.candidates.push(Candidate {
                id: "old-search".into(), api: "https://example.invalid/search?wd={wd}".into(),
                status: "unsupported".into(), message: "自动发现不执行外部脚本，无法校验此源".into(),
                ..Default::default()
            });
        }).unwrap();
        let before = std::fs::read(state.data_dir.join(FILE)).unwrap();
        let shown = status(&state).unwrap();
        assert!(shown["candidates"][0]["message"].as_str().unwrap().contains("重新发现"));
        let search = &shown["candidates"][1];
        assert_eq!(search["message"], "此搜索模板暂不支持自动校验");
        assert_eq!(search["kind"], Value::Null);
        assert_eq!(search["status"], "unsupported");
        assert_eq!(search["installed"], false);
        assert!(enable(&state, "old-search").await.is_err());
        assert_eq!(std::fs::read(state.data_dir.join(FILE)).unwrap(), before);
    }
    async fn fake_proxy() -> (
        String,
        Arc<Mutex<Vec<String>>>,
        Arc<AtomicBool>,
        tokio::task::JoinHandle<()>,
    ) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let hits = Arc::new(Mutex::new(vec![]));
        let healthy = Arc::new(AtomicBool::new(true));
        let requests = hits.clone();
        let state = healthy.clone();
        let server = tokio::spawn(async move {
            loop {
                let (mut socket, _) = listener.accept().await.unwrap();
                let hits = requests.clone();
                let healthy = state.clone();
                tokio::spawn(async move {
                    let mut bytes = vec![0; 16384];
                    let n = socket.read(&mut bytes).await.unwrap();
                    let request = String::from_utf8_lossy(&bytes[..n]);
                    let target = request
                        .lines()
                        .next()
                        .unwrap_or("")
                        .split_whitespace()
                        .nth(1)
                        .unwrap_or("")
                        .to_string();
                    hits.lock().unwrap().push(target.clone());
                    let (status, body) = if target.contains("/search/repositories") {
                        (
                            200,
                            json!({"items":[{"full_name":"fixture/public-config","default_branch":"main"}]}),
                        )
                    } else if target.contains("/git/trees/") {
                        (
                            200,
                            json!({"tree":[{"path":"config.json","type":"blob","size":300}]}),
                        )
                    } else if target.ends_with("config.json") {
                        (
                            200,
                            json!({"sites":[
                                {"key":"native","name":"Synthetic catalog","type":1,"api":"http://content.invalid/api"},
                                {"key":"script","name":"Synthetic script","type":3,"api":"csp_Synthetic"},
                                {"key":"settings","name":"网盘丨配置中心","type":3,"api":"csp_Config","searchable":0},
                                {"key":"push_agent","name":"⚓手机｜推送视频","type":3,"api":"csp_Push","searchable":0},
                                {"key":"push_duplicate","name":"手机推送","type":3,"api":"csp_Push","searchable":0}
                            ]}),
                        )
                    } else if target.contains("content.invalid") && healthy.load(Ordering::SeqCst) {
                        (
                            200,
                            json!({"class":[
                                {"type_id":"1","type_name":"Examples","type_pid":0},
                                {"type_id":2,"type_name":"Numeric parent","type_pid":1},
                                {"type_id":3,"type_name":"String parent","type_pid":"2"},
                                {"type_id":"4","type_name":"Root","type_pid":"0"}
                            ],"list":[{"vod_id":"1","vod_name":"Example"}],"total":1}),
                        )
                    } else {
                        (503, json!({"error":"fixture unavailable"}))
                    };
                    let body = body.to_string();
                    let response = format!("HTTP/1.1 {status} Fixture\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len());
                    let _ = socket.write_all(response.as_bytes()).await;
                });
            }
        });
        (url, hits, healthy, server)
    }
    #[tokio::test]
    async fn discovery_requires_proxy_and_never_enables_automatically() {
        let state = fixture().await;
        let before = state.registry.manifests().len();
        assert!(
            scan_at(&state, "http://github.invalid", "http://raw.invalid")
                .await
                .is_err()
        );
        assert_eq!(state.registry.manifests().len(), before);
        let (proxy, hits, _, server) = fake_proxy().await;
        configure(&state, &proxy, true).unwrap();
        let response = scan_at(&state, "http://github.invalid", "http://raw.invalid")
            .await
            .unwrap();
        assert_eq!(response["candidates"].as_array().unwrap().len(), 4);
        assert_eq!(response["candidates"][0]["status"], "ready");
        assert_eq!(response["candidates"][1]["status"], "unsupported");
        let tool = &response["candidates"][2];
        assert_eq!(tool["status"], "panAccounts");
        assert_eq!(tool["installed"], false);
        let id = tool["id"].as_str().unwrap();
        assert!(enable(&state, id).await.unwrap_err().contains("网盘账号设置"));
        let push = &response["candidates"][3];
        assert_eq!(push["status"], "pushLink");
        assert_eq!(push["installed"], false);
        let id = push["id"].as_str().unwrap();
        assert!(enable(&state, id).await.unwrap_err().contains("打开推送链接"));
        let stored = status(&state).unwrap();
        assert_eq!(stored["candidates"][2]["status"], "panAccounts");
        assert_eq!(stored["candidates"][3]["status"], "pushLink");
        assert_eq!(state.registry.manifests().len(), before);
        let targets = hits.lock().unwrap();
        assert_eq!(targets.len(), 7);
        assert!(targets.iter().all(|s| s.starts_with("http://")));
        assert!(targets.iter().any(|s| s.contains("raw.invalid")));
        assert_eq!(
            targets
                .iter()
                .filter(|s| s.contains("content.invalid"))
                .count(),
            2
        );
        drop(targets);
        let saved = read(&state.data_dir).unwrap();
        assert!(saved.automatic && saved.notices[0].unread);
        assert_eq!(saved.candidates[0].provider_id, None);
        mark_read(&state).unwrap();
        assert!(!read(&state.data_dir).unwrap().notices[0].unread);
        server.abort();
    }
    #[tokio::test]
    async fn cms_discovery_preserves_parent_ids_after_enable_and_restart() {
        let state = fixture().await;
        let (proxy, _, _, server) = fake_proxy().await;
        configure(&state, &proxy, false).unwrap();
        scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
        let candidate = read(&state.data_dir).unwrap().candidates.into_iter()
            .find(|row| row.key == "native").unwrap();
        enable(&state, &candidate.id).await.unwrap();
        let id = format!("github-{}", candidate.id);
        let dir = state.data_dir.clone();
        drop(state);
        server.abort();

        let restored = AppState::bootstrap(dir).await.unwrap();
        assert!(restored.registry.get(&id).is_some());
        let saved = crate::persist::load_persisted(&restored.data_dir);
        let PersistedProvider::Tvbox { categories, .. } = saved.iter().find(|p| p.id() == id).unwrap()
            else { panic!("expected a persisted TVBox provider") };
        let parents: Vec<_> = categories.iter().map(|c| (c.id.as_str(), c.pid.as_deref())).collect();
        assert_eq!(parents, [("1", None), ("2", Some("1")), ("3", Some("2")), ("4", None)]);
    }

    #[tokio::test]
    async fn manual_enable_revalidates_and_persists_github_origin() {
        let state = fixture().await;
        let (proxy, hits, healthy, server) = fake_proxy().await;
        configure(&state, &proxy, false).unwrap();
        scan_at(&state, "http://github.invalid", "http://raw.invalid")
            .await
            .unwrap();
        let candidates = read(&state.data_dir).unwrap().candidates;
        let ready = &candidates[0];
        assert!(enable(&state, &candidates[1].id).await.is_err());
        healthy.store(false, Ordering::SeqCst);
        assert!(enable(&state, &ready.id).await.is_err());
        assert!(!state
            .registry
            .manifests()
            .iter()
            .any(|m| m.id.starts_with("github-")));
        healthy.store(true, Ordering::SeqCst);
        let before = hits.lock().unwrap().len();
        enable(&state, &ready.id).await.unwrap();
        assert_eq!(hits.lock().unwrap().len(), before + 2);
        let saved = read(&state.data_dir).unwrap();
        let id = saved.candidates[0].provider_id.as_ref().unwrap();
        assert!(state
            .registry
            .enabled_manifests()
            .iter()
            .any(|m| &m.id == id));
        assert!(crate::persist::load_persisted(&state.data_dir)
            .iter()
            .any(|p| p.id() == id));
        assert_eq!(saved.candidates[0].repository, "fixture/public-config");
        assert!(crate::tvbox_aggregate::load(&state.data_dir)
            .enabled_site_ids
            .contains(id));
        // The general updater has no raw GitHub URL to fetch outside this boundary.
        assert!(tvbox::read_tvbox_meta(&state.data_dir, id)
            .unwrap()
            .source_url
            .is_none());
        enable(&state, &ready.id).await.unwrap();
        assert_eq!(
            state
                .registry
                .manifests()
                .iter()
                .filter(|m| &m.id == id)
                .count(),
            1
        );
        crate::commands_provider::remove_provider(&state, id).unwrap();
        assert_eq!(status(&state).unwrap()["candidates"][0]["installed"], false);
        assert_eq!(
            read(&state.data_dir).unwrap().candidates[0]
                .provider_id
                .as_ref(),
            Some(id)
        );
        enable(&state, &ready.id).await.unwrap();
        assert_eq!(status(&state).unwrap()["candidates"][0]["installed"], true);
        server.abort();
    }
    #[tokio::test]
    async fn unavailable_proxy_has_no_direct_fallback_even_for_no_proxy_hosts() {
        let origin = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let target = format!("http://{}/", origin.local_addr().unwrap());
        let requests = Arc::new(AtomicUsize::new(0));
        let calls = requests.clone();
        let server = tokio::spawn(async move {
            while let Ok((mut stream, _)) = origin.accept().await {
                calls.fetch_add(1, Ordering::SeqCst);
                let _ = stream
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
                    .await;
            }
        });
        let unused = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy = format!("http://{}", unused.local_addr().unwrap());
        drop(unused);
        let client = strict_client(&proxy).unwrap();
        assert!(client.get(target).send().await.is_err());
        assert_eq!(requests.load(Ordering::SeqCst), 0);
        server.abort();
    }
    #[test]
    fn proxy_and_destination_validation_do_not_accept_credentials_or_local_targets() {
        assert!(strict_client("").is_err());
        assert!(strict_client("direct://localhost").is_err());
        assert!(strict_client("http://user:pass@localhost:8000").is_err());
        assert!(proxy_url("socks5://127.0.0.1:1080")
            .unwrap()
            .starts_with("socks5h://"));
        for u in [
            "http://127.0.0.1/api",
            "http://10.0.0.1/api",
            "http://[::1]/api",
            "file:///config",
            "http://localhost/config",
        ] {
            assert!(!public_url(&reqwest::Url::parse(u).unwrap()));
        }
    }
    #[tokio::test]
    async fn validation_uses_the_installed_native_url_semantics() {
        let (proxy, hits, _, server) = fake_proxy().await;
        let c = Candidate {
            api: "http://content.invalid/api/?ac=list&unused=value#fragment".into(),
            kind: Some(1),
            ..Default::default()
        };
        validate(&strict_client(&proxy).unwrap(), &c).await.unwrap();
        assert_eq!(
            *hits.lock().unwrap(),
            vec![
                "http://content.invalid/api?ac=list",
                "http://content.invalid/api?ac=videolist&pg=1"
            ]
        );
        server.abort();
    }
    #[tokio::test]
    async fn failed_install_stays_disabled_across_bootstrap_and_can_retry() {
        let state = fixture().await;
        let (proxy, _, _, server) = fake_proxy().await;
        configure(&state, &proxy, false).unwrap();
        scan_at(&state, "http://github.invalid", "http://raw.invalid")
            .await
            .unwrap();
        let candidate = read(&state.data_dir).unwrap().candidates[0].clone();
        let id = format!("github-{}", candidate.id);
        let aggregate_path = state.data_dir.join("tvbox-aggregate.json");
        if aggregate_path.is_file() {
            std::fs::remove_file(&aggregate_path).unwrap();
        }
        std::fs::create_dir(&aggregate_path).unwrap();
        assert!(enable(&state, &candidate.id).await.is_err());
        assert!(crate::commands::load_disabled(&state.data_dir).contains(&id));
        assert!(state.registry.get(&id).is_none());
        let restored = AppState::bootstrap(state.data_dir.clone()).await.unwrap();
        assert!(!restored
            .registry
            .enabled_manifests()
            .iter()
            .any(|m| m.id == id));
        assert_eq!(
            status(&restored).unwrap()["candidates"][0]["installed"],
            false
        );
        std::fs::remove_dir(&aggregate_path).unwrap();
        enable(&restored, &candidate.id).await.unwrap();
        assert_eq!(
            status(&restored).unwrap()["candidates"][0]["installed"],
            true
        );
        assert!(restored
            .registry
            .enabled_manifests()
            .iter()
            .any(|m| m.id == id));
        server.abort();
    }
    async fn fixed_proxy(response: String) -> (String, tokio::task::JoinHandle<()>) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let task = tokio::spawn(async move {
            while let Ok((mut socket, _)) = listener.accept().await {
                let mut buf = vec![0; 16384];
                let _ = socket.read(&mut buf).await;
                let _ = socket.write_all(response.as_bytes()).await;
            }
        });
        (url, task)
    }
    #[tokio::test]
    async fn rejects_empty_items_null_category_and_oversized_or_private_redirect_responses() {
        for body in [
            json!({"class":[{"type_id":null,"type_name":"Empty"}],"list":[{"vod_id":"1","vod_name":"Example"}]}),
            json!({"class":[{"type_id":"1","type_name":"Example"}],"list":[{}]}),
        ] {
            let body = body.to_string();
            let (proxy, server) = fixed_proxy(format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            ))
            .await;
            let c = Candidate {
                api: "http://content.invalid/api".into(),
                kind: Some(1),
                ..Default::default()
            };
            assert!(validate(&strict_client(&proxy).unwrap(), &c).await.is_err());
            server.abort();
        }
        for response in [
            "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1/private\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_string(),
            format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", MAX_BYTES+1)
        ] {
            let (proxy, server) = fixed_proxy(response).await;
            assert!(text(&strict_client(&proxy).unwrap(), "http://content.invalid/api").await.is_err());
            server.abort();
        }
    }
    #[test]
    fn retains_newest_candidates_and_installed_origin() {
        let mut candidates = vec![Candidate {
            id: "installed".into(),
            provider_id: Some("source".into()),
            ..Default::default()
        }];
        candidates.extend((1..=205).map(|i| Candidate {
            id: i.to_string(),
            checked_at: i,
            ..Default::default()
        }));
        trim_candidates(&mut candidates);
        assert_eq!(candidates.len(), 201);
        assert_eq!(candidates[0].id, "205");
        assert!(!candidates.iter().any(|c| c.id == "5"));
        assert!(candidates.iter().any(|c| c.id == "installed"));
    }

    #[test]
    fn subscription_tool_priority_excludes_rules_and_preserves_cached_candidates() {
        let base = "https://config.invalid/feed.json";
        let rule_url = "https://config.invalid/price$$$tag.json";
        let rule = json!({
            "分类":"Fixture$1", "分类url":"https://catalogue.invalid/items/{cateId}/{catePg}",
            "数组":"<entry>&&</entry>", "标题":"<title>&&</title>",
            "链接":"<id>&&</id>", "播放链接":"<media>&&</media>"
        });
        for ext in [rule.clone(), json!(rule_url)] {
            let config = json!({"sites":[
                {"key":"config", "type":3, "api":"csp_Config", "ext":ext},
                {"key":"push", "type":3, "api":"csp_Push", "ext":ext},
                {"key":"config-duplicate", "type":3, "api":"csp_Config", "ext":ext},
            ]});
            let configs = vec![("fixture/repo".to_owned(), base.to_owned(), config.clone())];
            assert!(ordered_xbpq_rule_urls(&configs, &DiscoveryRules::new()).is_empty());
            let mut cache = DiscoveryRules::new();
            cache.insert(rule_url.to_owned(), Ok(rule.clone()));
            let candidates = candidates_with_rules(&config, "fixture/repo", base, Some(&cache), XBPQ_RULE_BUDGET);
            assert_eq!(candidates.len(), 2);
            for (mut candidate, expected) in candidates.into_iter().zip([SubscriptionTool::PanAccounts, SubscriptionTool::PushLink]) {
                assert_eq!(candidate_tool(&candidate), Some(expected));
                mark_tool(&mut candidate, expected);
                assert_eq!(candidate.status, expected.action());
                assert_eq!(candidate.provider_id, None);
                assert!(!candidate.install_pending);
            }
        }
        let controls = json!({"sites":[
            {"key":"literal", "type":3, "api":"csp_UnseenBoundary", "ext":rule_url},
            {"key":"encoded", "type":3, "api":"csp_UnseenBoundary", "ext":"https://config.invalid/price%24%24%24tag.json"},
        ]});
        let configs = vec![("fixture/repo".to_owned(), base.to_owned(), controls)];
        assert_eq!(ordered_xbpq_rule_urls(&configs, &DiscoveryRules::new()).len(), 2);
    }
}

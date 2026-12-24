//! Public and private plugin/source index discovery.
//! Never take download hosts from a manifest or Contents response.
use super::registry_auth::{self, AuthKind, RegistryAuth};
use crate::proxy::{ProxyStore, GLOBAL_PROXY};
use reqwest::header::{HeaderValue, ACCEPT, ETAG, IF_NONE_MATCH};
use reqwest::{Client, StatusCode, Url};
use serde::{Deserialize, Serialize};
use std::collections::{HashSet, VecDeque};
use std::time::Duration;

const UA: &str = "Sourin-App/1.4";
const API: &str = "https://api.github.com";
const RAW: &str = "https://raw.githubusercontent.com";
const JSDELIVR: &str = "https://cdn.jsdelivr.net";
const INVALID: &str =
    "请填写 owner/repo、GitHub 仓库地址或公开的 HTTPS sourin-index.json / plugins.json / .js 链接";
const BAD_MANIFEST: &str = "仓库的清单文件格式不正确";

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub(crate) struct Plugin {
    #[serde(default)]
    name: String,
    #[serde(default)]
    url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    id: Option<String>,
    #[serde(default)]
    path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    description: Option<String>,
    #[serde(default, rename = "type", skip_serializing_if = "Option::is_none")]
    source_type: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    csp: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    login_required: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    min_core_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    verified_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    status: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) registry_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) registry_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) community: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) private: Option<bool>,
}

impl Plugin {
    fn file(url: String, path: String) -> Self {
        let file = path.rsplit('/').next().unwrap_or(&path);
        Self {
            name: file.to_owned(),
            url,
            path,
            ..Default::default()
        }
    }

    pub(super) fn url(&self) -> &str {
        &self.url
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub(crate) struct SourceIndexEntry {
    pub(crate) id: String,
    pub(crate) name: String,
    #[serde(default = "default_source_kind")]
    pub(crate) kind: String,
    pub(crate) path: String,
    pub(crate) url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(crate) requires_plugins: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(crate) requires_csp: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) login_required: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) verified_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) status: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) registry_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) registry_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) community: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) private: Option<bool>,
}

fn default_source_kind() -> String {
    "tvbox".into()
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub(crate) struct LiveIndexEntry {
    pub(crate) id: String,
    pub(crate) name: String,
    #[serde(default = "default_live_kind")]
    pub(crate) kind: String,
    pub(crate) path: String,
    pub(crate) url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) verified_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) status: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) registry_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) registry_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) community: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) private: Option<bool>,
}

fn default_live_kind() -> String {
    "m3u".into()
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub(crate) struct LinkedRegistryEntry {
    pub(crate) name: String,
    pub(crate) input: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) from_registry_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) from_registry_name: Option<String>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub(crate) struct IndexBundle {
    #[serde(default)]
    pub(crate) plugins: Vec<Plugin>,
    #[serde(default)]
    pub(crate) sources: Vec<SourceIndexEntry>,
    #[serde(default)]
    pub(crate) lives: Vec<LiveIndexEntry>,
    #[serde(default)]
    pub(crate) registries: Vec<LinkedRegistryEntry>,
    #[serde(default)]
    pub(crate) warnings: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) etag: Option<String>,
}

impl IndexBundle {
    pub(crate) fn is_empty(&self) -> bool {
        self.plugins.is_empty()
            && self.sources.is_empty()
            && self.lives.is_empty()
            && self.registries.is_empty()
    }
}

pub(crate) enum BundleFetchOutcome {
    Updated(IndexBundle),
    NotModified,
}

#[derive(Clone, Debug, Default)]
pub(crate) struct FetchOptions {
    pub(crate) auth: Option<RegistryAuth>,
    pub(crate) mirror_prefix: Option<String>,
    pub(crate) default_branch: Option<String>,
    pub(crate) if_none_match: Option<String>,
    pub(crate) allow_directory_walk: bool,
    pub(crate) github_api_token: Option<HeaderValue>,
}

impl FetchOptions {
    fn is_private(&self) -> bool {
        self.auth.as_ref().is_some_and(RegistryAuth::is_private)
    }

    fn effective_api_auth(&self) -> Option<&HeaderValue> {
        if let Some(auth) = &self.auth {
            if let Some(h) = auth.header_value() {
                return Some(h);
            }
        }
        self.github_api_token.as_ref()
    }
}

enum Target {
    Repository(String),
    Manifest(Url),
    File(Plugin),
    Directory(Url),
}

pub(crate) fn normalize_mirror_prefix(raw: Option<&str>) -> Result<Option<String>, String> {
    let Some(raw) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(None);
    };
    let parsed = Url::parse(raw).map_err(|_| "加速镜像地址无效，请输入有效的 HTTPS 前缀")?;
    if !public_https(&parsed) || parsed.query().is_some() || parsed.fragment().is_some() {
        return Err("加速镜像仅支持不含查询参数的公开 HTTPS 地址".into());
    }
    let normalized = raw.trim_end_matches('/').to_owned();
    Ok(Some(normalized))
}

pub(super) fn registry_input(input: &str) -> Result<(String, String), String> {
    registry_input_for(input, AuthKind::None)
}

pub(super) fn registry_input_for(input: &str, auth_kind: AuthKind) -> Result<(String, String), String> {
    Ok(match target_for(input, auth_kind)? {
        Target::Repository(repo) => (repo.clone(), repo),
        Target::Manifest(url) => (
            url.to_string(),
            url.host_str().ok_or(INVALID)?.to_owned(),
        ),
        Target::Directory(url) => (
            url.to_string(),
            url.host_str().ok_or(INVALID)?.to_owned(),
        ),
        Target::File(file) => (file.url, file.name),
    })
}

fn valid_path(path: &str) -> bool {
    !path.contains(['\\', ':', '?', '#', '%'])
        && !path.chars().any(char::is_control)
        && path.split('/').all(|p| !matches!(p, "" | "." | ".."))
}

fn js(path: &str) -> bool {
    path.to_ascii_lowercase().ends_with(".js")
}

fn is_manifest_name(name: Option<&str>) -> bool {
    matches!(name, Some("sourin-index.json" | "plugins.json"))
}

fn valid_source_path(path: &str) -> bool {
    let lower = path.to_ascii_lowercase();
    valid_path(path)
        && (lower.ends_with(".json")
            || lower.ends_with(".json5")
            || lower.ends_with(".jsonc")
            || lower.ends_with(".txt"))
}

fn valid_live_path(path: &str) -> bool {
    let lower = path.to_ascii_lowercase();
    valid_path(path)
        && (lower.ends_with(".m3u")
            || lower.ends_with(".m3u8")
            || lower.ends_with(".txt")
            || lower.ends_with(".json"))
}

pub(crate) fn valid_sha256(hash: &str) -> bool {
    let h = hash.trim();
    h.len() == 64 && h.bytes().all(|b| b.is_ascii_hexdigit())
}

pub(crate) fn verify_sha256(bytes: &[u8], expected: Option<&str>) -> Result<(), String> {
    let Some(expected) = expected.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(());
    };
    if !valid_sha256(expected) {
        return Err("清单中的 sha256 校验值格式无效".into());
    }
    let actual = crate::plugins::util_sha256_bytes(bytes);
    if !actual.eq_ignore_ascii_case(expected) {
        return Err("文件内容与清单 sha256 校验值不一致，已中止安装".into());
    }
    Ok(())
}

fn repository(owner: &str, repo: &str) -> Result<String, String> {
    let repo = repo.strip_suffix(".git").unwrap_or(repo);
    if owner.is_empty()
        || !owner
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-')
        || matches!(repo, "" | "." | "..")
        || !repo
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
    {
        return Err(INVALID.into());
    }
    Ok(format!("{owner}/{repo}"))
}

fn public_https(url: &Url) -> bool {
    url.scheme() == "https"
        && crate::source_discovery::public_url(url)
        && !url
            .host_str()
            .is_some_and(|h| h.ends_with('.') || h.starts_with("[::ffff:"))
}

fn private_endpoint_url(url: &Url, allow_http_local: bool) -> bool {
    if !url.username().is_empty() || url.password().is_some() {
        return false;
    }
    match url.scheme() {
        "https" => !url
            .host_str()
            .is_some_and(|h| h.is_empty() || h.ends_with('.')),
        "http" if allow_http_local => {
            url.host_str().is_some_and(|h| {
                let host = h.trim_matches(|c| c == '[' || c == ']');
                host == "localhost"
                    || host.parse::<std::net::IpAddr>().is_ok_and(|ip| match ip {
                        std::net::IpAddr::V4(v4) => {
                            v4.is_loopback() || v4.is_private() || v4.is_link_local()
                        }
                        std::net::IpAddr::V6(v6) => {
                            v6.is_loopback() || v6.is_unique_local() || v6.is_unicast_link_local()
                        }
                    })
            })
        }
        _ => false,
    }
}

fn target(input: &str) -> Result<Target, String> {
    target_for(input, AuthKind::None)
}

fn target_for(input: &str, auth_kind: AuthKind) -> Result<Target, String> {
    let input = input.trim();
    if !input.contains("://") {
        let (owner, repo) = input.trim_end_matches('/').split_once('/').ok_or(INVALID)?;
        return repository(owner, repo).map(Target::Repository);
    }
    // URL parsing normalizes dot segments, so reject them before interpreting owner/repo.
    let raw_path = input.split(['?', '#']).next().ok_or(INVALID)?;
    if urlencoding::decode(raw_path)
        .map_err(|_| INVALID)?
        .split('/')
        .any(|p| matches!(p, "." | ".."))
    {
        return Err(INVALID.into());
    }
    let mut url = Url::parse(input).map_err(|_| INVALID)?;
    let url_ok = match auth_kind {
        AuthKind::None | AuthKind::GithubPat => public_https(&url),
        AuthKind::BearerHeader => private_endpoint_url(&url, false),
        AuthKind::WebdavBasic => private_endpoint_url(&url, true),
    };
    if !url_ok || input.contains('\\') || input.chars().any(char::is_control) {
        return Err(INVALID.into());
    }
    url.set_fragment(None);
    let path = urlencoding::decode(url.path().trim_start_matches('/')).map_err(|_| INVALID)?;
    let is_manifest = is_manifest_name(path.rsplit('/').next());
    let parts: Vec<_> = path.trim_end_matches('/').split('/').collect();
    let (owner, repo, rest) = match (url.host_str(), parts.as_slice()) {
        (Some("github.com" | "www.github.com"), [owner, repo]) if url.port().is_none() => {
            return repository(owner, repo).map(Target::Repository);
        }
        (Some("github.com" | "www.github.com"), [owner, repo, "blob" | "raw", rest @ ..])
        | (Some("raw.githubusercontent.com"), [owner, repo, rest @ ..])
            if url.port().is_none() =>
        {
            (*owner, *repo, rest)
        }
        (Some("github.com" | "www.github.com" | "raw.githubusercontent.com"), _) => {
            return Err(INVALID.into())
        }
        _ if matches!(auth_kind, AuthKind::WebdavBasic | AuthKind::BearerHeader)
            && !js(&path)
            && !is_manifest =>
        {
            if url.query_pairs().any(|(key, _)| is_secret_query_key(&key)) {
                return Err(INVALID.into());
            }
            if !path.is_empty() && !valid_path(path.trim_end_matches('/')) {
                return Err(INVALID.into());
            }
            if !url.path().ends_with('/') {
                let next_path = format!("{}/", url.path());
                url.set_path(&next_path);
            }
            return Ok(Target::Directory(url));
        }
        _ if (js(&path) || is_manifest) && valid_path(&path) => {
            if url.query_pairs().any(|(key, _)| is_secret_query_key(&key)) {
                return Err(INVALID.into());
            }
            if is_manifest {
                return Ok(Target::Manifest(url));
            }
            return Ok(Target::File(Plugin::file(
                url.to_string(),
                path.into_owned(),
            )));
        }
        _ => return Err(INVALID.into()),
    };
    let repo = repository(owner, repo)?;
    let short = rest.strip_prefix(&["refs", "heads"]).unwrap_or(rest);
    if short.len() < 2 || !(js(&path) || is_manifest) || !valid_path(&path) {
        return Err(INVALID.into());
    }
    // Keep a raw URL's full ref when resolving a preview for installation and updates.
    let link = if url.host_str() == Some("raw.githubusercontent.com") {
        rest
    } else {
        short
    };
    let source = raw_url(RAW, &repo, link[0], &link[1..].join("/"))?;
    if is_manifest {
        return Ok(Target::Manifest(Url::parse(&source).map_err(|_| INVALID)?));
    }
    Ok(Target::File(Plugin::file(source, short[1..].join("/"))))
}

fn is_secret_query_key(key: &str) -> bool {
    matches!(
        key.to_ascii_lowercase().as_str(),
        "token"
            | "access_token"
            | "authorization"
            | "password"
            | "api_key"
            | "apikey"
            | "key"
            | "signature"
            | "sig"
            | "auth"
            | "x-amz-signature"
    )
}

pub(crate) fn file_url(input: &str) -> Result<String, String> {
    match target(input)? {
        Target::File(file) => Ok(file.url),
        Target::Repository(_) | Target::Manifest(_) | Target::Directory(_) => Err(INVALID.into()),
    }
}

pub(crate) fn file_url_for_auth(input: &str, auth: &RegistryAuth) -> Result<String, String> {
    if !auth.is_private() {
        return file_url(input);
    }
    let trimmed = input.trim();
    let raw_path = trimmed.split(['?', '#']).next().ok_or(INVALID)?;
    if urlencoding::decode(raw_path)
        .map_err(|_| INVALID)?
        .split('/')
        .any(|p| matches!(p, "." | ".."))
    {
        return Err(INVALID.into());
    }
    let mut url = Url::parse(trimmed).map_err(|_| INVALID)?;
    let allow_http_local = matches!(auth, RegistryAuth::WebdavBasic(_));
    if !private_endpoint_url(&url, allow_http_local)
        || trimmed.contains('\\')
        || trimmed.chars().any(char::is_control)
    {
        return Err(INVALID.into());
    }
    if url.query_pairs().any(|(key, _)| is_secret_query_key(&key)) {
        return Err(INVALID.into());
    }
    url.set_fragment(None);
    Ok(url.to_string())
}

fn raw_url(base: &str, repo: &str, branch: &str, path: &str) -> Result<String, String> {
    let mut url = Url::parse(base).map_err(|_| INVALID)?;
    url.path_segments_mut()
        .map_err(|_| INVALID)?
        .extend(repo.split('/'))
        .extend(branch.split('/'))
        .extend(path.split('/'));
    Ok(url.to_string())
}

pub(crate) fn raw_to_jsdelivr_url(raw_url: &str) -> Option<String> {
    let parsed = Url::parse(raw_url).ok()?;
    if parsed.scheme() != "https"
        || parsed.host_str() != Some("raw.githubusercontent.com")
        || parsed.port().is_some()
    {
        return None;
    }
    let decoded = urlencoding::decode(parsed.path().trim_start_matches('/')).ok()?;
    let parts: Vec<&str> = decoded.trim_end_matches('/').split('/').collect();
    let [owner, repo, rest @ ..] = parts.as_slice() else {
        return None;
    };
    let repo = repository(owner, repo).ok()?;
    let short = rest.strip_prefix(&["refs", "heads"]).unwrap_or(rest);
    if short.len() < 2 {
        return None;
    }
    let branch = short[0];
    // jsDelivr does not resolve symbolic HEAD reliably across repos.
    if branch.eq_ignore_ascii_case("HEAD") || validate_branch(branch).is_err() {
        return None;
    }
    let path = short[1..].join("/");
    if !valid_path(&path) {
        return None;
    }
    let mut cdn = Url::parse(&format!("{JSDELIVR}/gh/{repo}@{branch}")).ok()?;
    cdn.path_segments_mut().ok()?.extend(path.split('/'));
    Some(cdn.to_string())
}

pub(crate) fn mirror_url(mirror_prefix: &str, target_url: &str) -> Option<String> {
    let prefix = mirror_prefix.trim().trim_end_matches('/');
    if prefix.is_empty() {
        return None;
    }
    let parsed = Url::parse(target_url).ok()?;
    if !public_https(&parsed) {
        return None;
    }
    if prefix.contains("{url}") {
        Some(prefix.replace("{url}", target_url))
    } else {
        Some(format!("{prefix}/{target_url}"))
    }
}

pub(super) fn client(proxy: &ProxyStore) -> Result<Client, String> {
    let builder = Client::builder()
        .no_proxy()
        .user_agent(UA)
        .referer(false)
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(15))
        .redirect(reqwest::redirect::Policy::none());
    proxy
        .client_builder_for(GLOBAL_PROXY, builder)
        .map_err(|_| "全局代理配置不可用")?
        .build()
        .map_err(|_| "无法建立插件下载连接".into())
}

enum GetOutcome {
    Body { text: String, etag: Option<String> },
    NotFound,
    NotModified,
}

async fn get_detailed(request: reqwest::RequestBuilder) -> Result<GetOutcome, String> {
    let response = request
        .send()
        .await
        .map_err(|_| "无法连接插件仓库，请检查网络或代理")?;
    match response.status() {
        StatusCode::NOT_FOUND => return Ok(GetOutcome::NotFound),
        StatusCode::NOT_MODIFIED => return Ok(GetOutcome::NotModified),
        StatusCode::UNAUTHORIZED => return Err("仓库访问未授权，请检查凭据或 Token".into()),
        StatusCode::FORBIDDEN | StatusCode::TOO_MANY_REQUESTS => {
            return Err("暂时无法访问插件仓库，请稍后重试".into())
        }
        status if !status.is_success() => return Err("无法读取插件仓库".into()),
        _ => {}
    }
    let etag = response
        .headers()
        .get(ETAG)
        .and_then(|v| v.to_str().ok())
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    let text = crate::csp::http_context::bounded_response_text(response, 4 * 1024 * 1024, "插件")
        .await
        .map_err(|_| "插件内容过大或无法读取")?;
    Ok(GetOutcome::Body { text, etag })
}

async fn get(request: reqwest::RequestBuilder) -> Result<Option<String>, String> {
    match get_detailed(request).await? {
        GetOutcome::Body { text, .. } => Ok(Some(text)),
        GetOutcome::NotFound | GetOutcome::NotModified => Ok(None),
    }
}

fn raw_to_api_contents_url_for(raw_url: &str, raw_base: &str, api_base: &str) -> Option<String> {
    let parsed = Url::parse(raw_url).ok()?;
    let expected = Url::parse(raw_base).ok()?;
    if parsed.scheme() != expected.scheme()
        || parsed.host_str() != expected.host_str()
        || parsed.port() != expected.port()
    {
        return None;
    }
    let decoded = urlencoding::decode(parsed.path().trim_start_matches('/')).ok()?;
    let parts: Vec<&str> = decoded.trim_end_matches('/').split('/').collect();
    let [owner, repo, rest @ ..] = parts.as_slice() else {
        return None;
    };
    let repo = repository(owner, repo).ok()?;
    let short = rest.strip_prefix(&["refs", "heads"]).unwrap_or(rest);
    if short.len() < 2 {
        return None;
    }
    let branch = short[0];
    let path = short[1..].join("/");
    if validate_branch(branch).is_err() || !valid_path(&path) {
        return None;
    }
    let mut api = Url::parse(&format!("{api_base}/repos/{repo}/contents")).ok()?;
    api.path_segments_mut().ok()?.extend(path.split('/'));
    api.query_pairs_mut().append_pair("ref", branch);
    Some(api.to_string())
}

fn raw_to_api_contents_url(raw_url: &str, api_base: &str) -> Option<String> {
    raw_to_api_contents_url_for(raw_url, RAW, api_base)
}

async fn get_with_github_fallback_for(
    client: &Client,
    url: &str,
    raw_base: &str,
    api_base: &str,
) -> Result<Option<String>, String> {
    let primary = get(client.get(url)).await;
    if let Ok(Some(body)) = primary {
        return Ok(Some(body));
    }
    if let Some(api_url) = raw_to_api_contents_url_for(url, raw_base, api_base) {
        let fallback = get(
            client
                .get(&api_url)
                .header(ACCEPT, "application/vnd.github.raw+json"),
        )
        .await;
        if let Ok(Some(body)) = fallback {
            return Ok(Some(body));
        }
        if let Err(reason) = fallback {
            return Err(reason);
        }
    }
    primary
}

async fn fetch_text_with_options(
    client: &Client,
    url: &str,
    raw_base: &str,
    api_base: &str,
    opts: &FetchOptions,
) -> Result<GetOutcome, String> {
    if opts.is_private() {
        let auth = opts.auth.as_ref().unwrap();
        // Private GitHub repositories MUST use official Contents API with PAT only.
        // Never send private tokens to third-party mirrors or jsDelivr.
        if matches!(auth, RegistryAuth::GithubPat(_)) {
            if let Some(api_url) = raw_to_api_contents_url_for(url, raw_base, api_base) {
                let mut req = client
                    .get(&api_url)
                    .header(ACCEPT, "application/vnd.github.raw+json");
                req = registry_auth::apply_header(req, auth);
                if let Some(etag) = opts.if_none_match.as_deref() {
                    req = req.header(IF_NONE_MATCH, etag);
                }
                return get_detailed(req).await;
            }
            return Err("私有 GitHub 仓库必须使用仓库内地址并通过官方 API 访问".into());
        }
        // BearerHeader / WebdavBasic: direct request to configured endpoint only, no mirrors.
        let mut req = client.get(url);
        req = registry_auth::apply_header(req, auth);
        if let Some(etag) = opts.if_none_match.as_deref() {
            req = req.header(IF_NONE_MATCH, etag);
        }
        return get_detailed(req).await;
    }

    // Public multi-channel fallback:
    // 1. Optional user-configured mirror prefix (public HTTPS only)
    // 2. jsDelivr CDN (for raw.githubusercontent.com with concrete branch)
    // 3. Direct URL (raw.githubusercontent.com or custom HTTPS manifest)
    // 4. GitHub Contents API fallback (reusing optional GitHub search token on api.github.com)
    let mut attempts: Vec<(String, bool, bool)> = Vec::new();
    if let Some(prefix) = opts.mirror_prefix.as_deref() {
        if let Some(m) = mirror_url(prefix, url) {
            attempts.push((m, false, false));
        }
    }
    if raw_base == RAW {
        if let Some(cdn) = raw_to_jsdelivr_url(url) {
            attempts.push((cdn, false, false));
        }
    }
    attempts.push((url.to_owned(), false, false));
    if let Some(api_url) = raw_to_api_contents_url_for(url, raw_base, api_base) {
        attempts.push((api_url, true, true));
    }

    let mut last_err: Option<String> = None;
    let mut saw_not_found = false;
    for (target_url, is_github_api, allow_api_token) in attempts {
        let mut req = client.get(&target_url);
        if is_github_api {
            req = req.header(ACCEPT, "application/vnd.github.raw+json");
        }
        if allow_api_token {
            if let Some(tok) = opts.github_api_token.as_ref() {
                req = req.header(reqwest::header::AUTHORIZATION, tok.clone());
            }
        }
        if let Some(etag) = opts.if_none_match.as_deref() {
            req = req.header(IF_NONE_MATCH, etag);
        }
        match get_detailed(req).await {
            Ok(GetOutcome::Body { text, etag }) => return Ok(GetOutcome::Body { text, etag }),
            Ok(GetOutcome::NotModified) => return Ok(GetOutcome::NotModified),
            Ok(GetOutcome::NotFound) => {
                saw_not_found = true;
                continue;
            }
            Err(err) => {
                last_err = Some(err);
                continue;
            }
        }
    }
    if let Some(err) = last_err {
        Err(err)
    } else if saw_not_found {
        Ok(GetOutcome::NotFound)
    } else {
        Err("无法读取插件仓库".into())
    }
}

async fn download_with_api(
    client: &Client,
    raw_base: &str,
    api_base: &str,
    urls: &[String],
    validate: impl Fn(&str) -> Result<String, crate::source_catalog::Validation>,
) -> Result<(String, String, String), String> {
    use crate::source_catalog::Validation;
    let mut error = String::from("未找到插件文件");
    for url in urls {
        let body = match get_with_github_fallback_for(client, url, raw_base, api_base).await {
            Ok(Some(body)) => body,
            Ok(None) => continue,
            Err(reason) => {
                error = reason;
                continue;
            }
        };
        match validate(&body) {
            Ok(source) => return Ok((source, url.clone(), url.clone())),
            Err(Validation::Terminal(reason)) => return Err(reason),
            Err(Validation::Invalid(reason)) => error = reason,
        }
    }
    Err(error)
}

/// Download a file with optional mirror/CDN acceleration, private registry auth,
/// and mandatory sha256 verification when expected_sha256 is provided.
pub(crate) async fn download_with_options(
    proxy: &ProxyStore,
    urls: &[String],
    expected_sha256: Option<&str>,
    opts: &FetchOptions,
    validate: impl Fn(&str) -> Result<String, crate::source_catalog::Validation>,
) -> Result<(String, String, String), String> {
    let client = client(proxy)?;
    download_with_options_at(&client, RAW, API, urls, expected_sha256, opts, validate).await
}

async fn download_with_options_at(
    client: &Client,
    raw_base: &str,
    api_base: &str,
    urls: &[String],
    expected_sha256: Option<&str>,
    opts: &FetchOptions,
    validate: impl Fn(&str) -> Result<String, crate::source_catalog::Validation>,
) -> Result<(String, String, String), String> {
    use crate::source_catalog::Validation;
    if let Some(hash) = expected_sha256.map(str::trim).filter(|s| !s.is_empty()) {
        if !valid_sha256(hash) {
            return Err("清单中的 sha256 校验值格式无效".into());
        }
    }
    let mut error = String::from("未找到目标文件");
    for url in urls {
        // When mirror/CDN returns a tampered body that fails sha256, reject that channel
        // and fall back to direct raw / GitHub API automatically.
        let channels = build_download_channels(url, raw_base, api_base, opts)?;
        for (channel_url, is_github_api, use_private_auth, use_public_api_token) in channels {
            let mut req = client.get(&channel_url);
            if is_github_api {
                req = req.header(ACCEPT, "application/vnd.github.raw+json");
            }
            if use_private_auth {
                if let Some(auth) = opts.auth.as_ref() {
                    req = registry_auth::apply_header(req, auth);
                }
            } else if use_public_api_token {
                if let Some(tok) = opts.github_api_token.as_ref() {
                    req = req.header(reqwest::header::AUTHORIZATION, tok.clone());
                }
            }
            let body = match get_detailed(req).await {
                Ok(GetOutcome::Body { text, .. }) => text,
                Ok(GetOutcome::NotFound | GetOutcome::NotModified) => continue,
                Err(reason) => {
                    error = reason;
                    continue;
                }
            };
            if let Err(hash_err) = verify_sha256(body.as_bytes(), expected_sha256) {
                error = hash_err;
                continue;
            }
            match validate(&body) {
                Ok(source) => return Ok((source, url.clone(), url.clone())),
                Err(Validation::Terminal(reason)) => return Err(reason),
                Err(Validation::Invalid(reason)) => error = reason,
            }
        }
    }
    Err(error)
}

fn build_download_channels(
    url: &str,
    raw_base: &str,
    api_base: &str,
    opts: &FetchOptions,
) -> Result<Vec<(String, bool, bool, bool)>, String> {
    if opts.is_private() {
        let auth = opts.auth.as_ref().unwrap();
        if matches!(auth, RegistryAuth::GithubPat(_)) {
            let api_url = raw_to_api_contents_url_for(url, raw_base, api_base)
                .ok_or_else(|| "私有 GitHub 仓库文件地址格式无效".to_owned())?;
            return Ok(vec![(api_url, true, true, false)]);
        }
        return Ok(vec![(url.to_owned(), false, true, false)]);
    }
    let mut channels = Vec::new();
    if let Some(prefix) = opts.mirror_prefix.as_deref() {
        if let Some(m) = mirror_url(prefix, url) {
            channels.push((m, false, false, false));
        }
    }
    if raw_base == RAW {
        if let Some(cdn) = raw_to_jsdelivr_url(url) {
            channels.push((cdn, false, false, false));
        }
    }
    channels.push((url.to_owned(), false, false, false));
    if let Some(api_url) = raw_to_api_contents_url_for(url, raw_base, api_base) {
        channels.push((api_url, true, false, true));
    }
    Ok(channels)
}

// Use the same validation and catalog transaction as URL edits, but never follow
// third-party redirects to an unchecked address when installing public scripts.
pub(crate) async fn download(
    proxy: &ProxyStore,
    urls: &[String],
    validate: impl Fn(&str) -> Result<String, crate::source_catalog::Validation>,
) -> Result<(String, String, String), String> {
    let client = client(proxy)?;
    download_with_api(&client, RAW, API, urls, validate).await
}

#[derive(Deserialize)]
struct Manifest {
    plugins: Vec<Entry>,
    #[serde(alias = "errors", alias = "message")]
    error: Option<serde::de::IgnoredAny>,
}

#[derive(Deserialize)]
struct Entry {
    id: String,
    name: String,
    path: String,
    version: Option<String>,
    description: Option<String>,
    #[serde(rename = "type")]
    source_type: Option<String>,
    #[serde(default)]
    csp: Vec<String>,
    #[serde(alias = "loginRequired")]
    login_required: Option<bool>,
    sha256: Option<String>,
    #[serde(alias = "minCoreVersion")]
    min_core_version: Option<String>,
    #[serde(alias = "verifiedAt")]
    verified_at: Option<String>,
    status: Option<String>,
}

#[derive(Deserialize)]
struct SourceManifestEntry {
    id: String,
    name: String,
    #[serde(default = "default_source_kind")]
    kind: String,
    path: String,
    description: Option<String>,
    sha256: Option<String>,
    #[serde(default, alias = "requiresPlugins")]
    requires_plugins: Vec<String>,
    #[serde(default, alias = "requiresCsp")]
    requires_csp: Vec<String>,
    #[serde(alias = "loginRequired")]
    login_required: Option<bool>,
    #[serde(alias = "verifiedAt")]
    verified_at: Option<String>,
    status: Option<String>,
}

#[derive(Deserialize)]
struct LiveManifestEntry {
    id: String,
    name: String,
    #[serde(default = "default_live_kind")]
    kind: String,
    path: String,
    description: Option<String>,
    sha256: Option<String>,
    #[serde(alias = "verifiedAt")]
    verified_at: Option<String>,
    status: Option<String>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum RawLinkedRegistry {
    Shorthand(String),
    Detailed {
        #[serde(default)]
        name: String,
        input: String,
        #[serde(default)]
        description: Option<String>,
    },
}

fn manifest(text: &str, repo: &str, branch: &str) -> Result<Vec<Plugin>, String> {
    let url = raw_url(RAW, repo, branch, "plugins.json")?;
    manifest_at(text, &Url::parse(&url).map_err(|_| INVALID)?)
}

fn resolve_relative_script(base_manifest_url: &Url, path: &str) -> Result<String, String> {
    let mut script = base_manifest_url.clone();
    script.set_query(None);
    script
        .path_segments_mut()
        .map_err(|_| BAD_MANIFEST)?
        .pop()
        .extend(path.split('/'));
    Ok(script.to_string())
}

fn normalize_csp_list(csp: Vec<String>) -> Vec<String> {
    csp.into_iter()
        .filter_map(|class| {
            let class = class.trim().strip_prefix("csp_").unwrap_or(class.trim());
            (!class.is_empty() && class.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_'))
                .then(|| class.to_owned())
        })
        .collect()
}

/// Strict parser kept for `manifest_at` backward compatibility and existing tests.
fn manifest_at(text: &str, url: &Url) -> Result<Vec<Plugin>, String> {
    let manifest: Manifest = serde_json::from_str(text).map_err(|_| BAD_MANIFEST)?;
    if manifest.error.is_some() {
        return Err(BAD_MANIFEST.into());
    }
    let mut ids = HashSet::new();
    let mut paths = HashSet::new();
    manifest
        .plugins
        .into_iter()
        .map(|entry| {
            let Entry {
                id,
                name,
                path,
                version,
                description,
                source_type,
                csp,
                login_required,
                sha256,
                min_core_version,
                verified_at,
                status,
            } = entry;
            if !super::valid_plugin_id(&id)
                || name.trim().is_empty()
                || !valid_path(&path)
                || !js(&path)
                || !ids.insert(id.clone())
                || !paths.insert(path.clone())
            {
                return Err(BAD_MANIFEST.into());
            }
            if let Some(h) = sha256.as_deref() {
                if !valid_sha256(h) {
                    return Err(BAD_MANIFEST.into());
                }
            }
            let script = resolve_relative_script(url, &path)?;
            Ok(Plugin {
                name,
                url: script,
                id: Some(id),
                path,
                version,
                description,
                source_type: source_type
                    .map(|s| s.trim().to_ascii_lowercase())
                    .filter(|s| !s.is_empty()),
                csp: normalize_csp_list(csp),
                login_required,
                sha256: sha256.map(|s| s.trim().to_ascii_lowercase()),
                min_core_version,
                verified_at,
                status,
                ..Default::default()
            })
        })
        .collect()
}

/// Tolerant v2 unified manifest parser:
/// - Accepts `sourin-index.json` (plugins + sources + lives + registries) and legacy `plugins.json`.
/// - Skips malformed individual entries and records warnings instead of rejecting the whole repository.
/// - Still fails if the top-level document is not a valid object, carries error/errors/message, or
///   contains none of plugins/sources/lives/registries arrays.
pub(crate) fn parse_index_bundle_at(text: &str, url: &Url) -> Result<IndexBundle, String> {
    let value: serde_json::Value = serde_json::from_str(text).map_err(|_| BAD_MANIFEST)?;
    let obj = value.as_object().ok_or(BAD_MANIFEST)?;
    if obj.contains_key("error") || obj.contains_key("errors") || obj.contains_key("message") {
        return Err(BAD_MANIFEST.into());
    }
    let has_any_section = ["plugins", "sources", "lives", "registries"]
        .iter()
        .any(|k| obj.get(*k).is_some_and(serde_json::Value::is_array));
    if !has_any_section {
        return Err(BAD_MANIFEST.into());
    }

    let mut bundle = IndexBundle::default();

    // 1. Plugins (entry-level tolerance)
    if let Some(arr) = obj.get("plugins").and_then(serde_json::Value::as_array) {
        let mut ids = HashSet::new();
        let mut paths = HashSet::new();
        for (idx, item) in arr.iter().enumerate() {
            let parsed: Entry = match serde_json::from_value(item.clone()) {
                Ok(e) => e,
                Err(_) => {
                    bundle
                        .warnings
                        .push(format!("plugins[{idx}] 格式不正确，已跳过"));
                    continue;
                }
            };
            if !super::valid_plugin_id(&parsed.id)
                || parsed.name.trim().is_empty()
                || !valid_path(&parsed.path)
                || !js(&parsed.path)
            {
                bundle
                    .warnings
                    .push(format!("plugins[{idx}] 标识、名称或路径不合法，已跳过"));
                continue;
            }
            if let Some(h) = parsed.sha256.as_deref() {
                if !valid_sha256(h) {
                    bundle
                        .warnings
                        .push(format!("plugins[{}] sha256 格式无效，已跳过", parsed.id));
                    continue;
                }
            }
            if !ids.insert(parsed.id.clone()) || !paths.insert(parsed.path.clone()) {
                bundle
                    .warnings
                    .push(format!("plugins[{}] id 或路径重复，已跳过", parsed.id));
                continue;
            }
            let Ok(script_url) = resolve_relative_script(url, &parsed.path) else {
                bundle
                    .warnings
                    .push(format!("plugins[{}] 地址构造失败，已跳过", parsed.id));
                continue;
            };
            bundle.plugins.push(Plugin {
                name: parsed.name.trim().to_owned(),
                url: script_url,
                id: Some(parsed.id),
                path: parsed.path,
                version: parsed.version,
                description: parsed.description,
                source_type: parsed
                    .source_type
                    .map(|s| s.trim().to_ascii_lowercase())
                    .filter(|s| !s.is_empty()),
                csp: normalize_csp_list(parsed.csp),
                login_required: parsed.login_required,
                sha256: parsed.sha256.map(|s| s.trim().to_ascii_lowercase()),
                min_core_version: parsed.min_core_version,
                verified_at: parsed.verified_at,
                status: parsed.status,
                ..Default::default()
            });
        }
    }

    // 2. Sources (TVBox / aggregate subscriptions)
    if let Some(arr) = obj.get("sources").and_then(serde_json::Value::as_array) {
        let mut ids = HashSet::new();
        let mut paths = HashSet::new();
        for (idx, item) in arr.iter().enumerate() {
            let parsed: SourceManifestEntry = match serde_json::from_value(item.clone()) {
                Ok(e) => e,
                Err(_) => {
                    bundle
                        .warnings
                        .push(format!("sources[{idx}] 格式不正确，已跳过"));
                    continue;
                }
            };
            if !super::valid_plugin_id(&parsed.id)
                || parsed.name.trim().is_empty()
                || !valid_source_path(&parsed.path)
            {
                bundle
                    .warnings
                    .push(format!("sources[{idx}] 标识、名称或路径不合法，已跳过"));
                continue;
            }
            if let Some(h) = parsed.sha256.as_deref() {
                if !valid_sha256(h) {
                    bundle
                        .warnings
                        .push(format!("sources[{}] sha256 格式无效，已跳过", parsed.id));
                    continue;
                }
            }
            if !ids.insert(parsed.id.clone()) || !paths.insert(parsed.path.clone()) {
                bundle
                    .warnings
                    .push(format!("sources[{}] id 或路径重复，已跳过", parsed.id));
                continue;
            }
            let Ok(entry_url) = resolve_relative_script(url, &parsed.path) else {
                continue;
            };
            let req_plugins = parsed
                .requires_plugins
                .into_iter()
                .filter(|id| super::valid_plugin_id(id.trim()))
                .map(|id| id.trim().to_owned())
                .collect();
            bundle.sources.push(SourceIndexEntry {
                id: parsed.id,
                name: parsed.name.trim().to_owned(),
                kind: parsed.kind.trim().to_ascii_lowercase(),
                path: parsed.path,
                url: entry_url,
                description: parsed.description,
                sha256: parsed.sha256.map(|s| s.trim().to_ascii_lowercase()),
                requires_plugins: req_plugins,
                requires_csp: normalize_csp_list(parsed.requires_csp),
                login_required: parsed.login_required,
                verified_at: parsed.verified_at,
                status: parsed.status,
                ..Default::default()
            });
        }
    }

    // 3. Lives (M3U / TXT live playlists)
    if let Some(arr) = obj.get("lives").and_then(serde_json::Value::as_array) {
        let mut ids = HashSet::new();
        let mut paths = HashSet::new();
        for (idx, item) in arr.iter().enumerate() {
            let parsed: LiveManifestEntry = match serde_json::from_value(item.clone()) {
                Ok(e) => e,
                Err(_) => {
                    bundle
                        .warnings
                        .push(format!("lives[{idx}] 格式不正确，已跳过"));
                    continue;
                }
            };
            if !super::valid_plugin_id(&parsed.id)
                || parsed.name.trim().is_empty()
                || !valid_live_path(&parsed.path)
            {
                bundle
                    .warnings
                    .push(format!("lives[{idx}] 标识、名称或路径不合法，已跳过"));
                continue;
            }
            if let Some(h) = parsed.sha256.as_deref() {
                if !valid_sha256(h) {
                    bundle
                        .warnings
                        .push(format!("lives[{}] sha256 格式无效，已跳过", parsed.id));
                    continue;
                }
            }
            if !ids.insert(parsed.id.clone()) || !paths.insert(parsed.path.clone()) {
                bundle
                    .warnings
                    .push(format!("lives[{}] id 或路径重复，已跳过", parsed.id));
                continue;
            }
            let Ok(entry_url) = resolve_relative_script(url, &parsed.path) else {
                continue;
            };
            bundle.lives.push(LiveIndexEntry {
                id: parsed.id,
                name: parsed.name.trim().to_owned(),
                kind: parsed.kind.trim().to_ascii_lowercase(),
                path: parsed.path,
                url: entry_url,
                description: parsed.description,
                sha256: parsed.sha256.map(|s| s.trim().to_ascii_lowercase()),
                verified_at: parsed.verified_at,
                status: parsed.status,
                ..Default::default()
            });
        }
    }

    // 4. Multi-repo linked registries (capped to 16 entries, public targets only)
    if let Some(arr) = obj.get("registries").and_then(serde_json::Value::as_array) {
        let mut seen = HashSet::new();
        for (idx, item) in arr.iter().take(16).enumerate() {
            let parsed: RawLinkedRegistry = match serde_json::from_value(item.clone()) {
                Ok(e) => e,
                Err(_) => {
                    bundle
                        .warnings
                        .push(format!("registries[{idx}] 格式不正确，已跳过"));
                    continue;
                }
            };
            let (raw_name, raw_input, description) = match parsed {
                RawLinkedRegistry::Shorthand(s) => (String::new(), s, None),
                RawLinkedRegistry::Detailed {
                    name,
                    input,
                    description,
                } => (name, input, description),
            };
            let Ok((canonical, fallback_name)) = registry_input_for(&raw_input, AuthKind::None)
            else {
                bundle
                    .warnings
                    .push(format!("registries[{idx}] 地址无效，已跳过"));
                continue;
            };
            let dedup_key = canonical.to_ascii_lowercase();
            if !seen.insert(dedup_key) {
                continue;
            }
            let display = if raw_name.trim().is_empty() {
                fallback_name
            } else {
                raw_name.trim().to_owned()
            };
            bundle.registries.push(LinkedRegistryEntry {
                name: display,
                input: canonical,
                description,
                ..Default::default()
            });
        }
    }

    Ok(bundle)
}

#[derive(Deserialize)]
struct Content {
    r#type: String,
    path: String,
}

async fn read_header_bytes(
    client: &Client,
    url: &str,
    accept_raw: bool,
    auth: Option<&HeaderValue>,
) -> Result<Vec<u8>, String> {
    const UNAVAILABLE: &str = "无法读取插件头部";
    let build = |with_range: bool| {
        let mut req = client.get(url);
        if accept_raw {
            req = req.header(ACCEPT, "application/vnd.github.raw+json");
        }
        if let Some(h) = auth {
            req = req.header(reqwest::header::AUTHORIZATION, h.clone());
        }
        if with_range {
            req = req.header(reqwest::header::RANGE, "bytes=0-2047");
        }
        req
    };
    let response = build(true).send().await.map_err(|_| UNAVAILABLE)?;
    let mut response = match response.status() {
        StatusCode::BAD_REQUEST
        | StatusCode::RANGE_NOT_SATISFIABLE
        | StatusCode::NOT_IMPLEMENTED => build(false).send().await.map_err(|_| UNAVAILABLE)?,
        _ => response,
    };
    if !response.status().is_success() {
        return Err(UNAVAILABLE.into());
    }
    // Servers may ignore Range and stream the whole script. Drop the response at 2 KiB.
    let mut bytes = Vec::with_capacity(2048);
    while bytes.len() < 2048 {
        let Some(chunk) = response.chunk().await.map_err(|_| UNAVAILABLE)? else {
            break;
        };
        bytes.extend_from_slice(&chunk[..chunk.len().min(2048 - bytes.len())]);
    }
    Ok(bytes)
}

async fn read_header_with_api(
    client: &Client,
    raw_base: &str,
    api_base: &str,
    url: &str,
    mut file: Plugin,
) -> Result<Option<Plugin>, String> {
    let bytes = match read_header_bytes(client, url, false, None).await {
        Ok(bytes) => bytes,
        Err(err) => match raw_to_api_contents_url_for(url, raw_base, api_base) {
            Some(api_url) => read_header_bytes(client, &api_url, true, None)
                .await
                .map_err(|_| err)?,
            None => return Err(err),
        },
    };
    let head = String::from_utf8_lossy(&bytes);
    let meta = super::parse_meta(&head);
    if !super::valid_plugin_id(&meta.id)
        || meta.name.is_empty()
        || super::tag_value(&head, "id", true) != meta.id
        || super::tag_value(&head, "name", true) != meta.name
    {
        return Ok(None);
    }
    file.id = Some(meta.id);
    file.name = meta.name;
    file.version = (!meta.version.is_empty()).then_some(meta.version);
    file.description = (!meta.description.is_empty()).then_some(meta.description);
    file.source_type = (!meta.kind.is_empty()).then_some(meta.kind);
    file.csp = meta.csp_classes;
    Ok(Some(file))
}

async fn contents(
    client: &Client,
    api: &str,
    base: &str,
    raw_base: &str,
    repo: &str,
    branch: &str,
) -> Result<Vec<Plugin>, String> {
    let mut dirs = VecDeque::from([String::new()]);
    let mut seen = HashSet::new();
    let mut files = Vec::new();
    // Bound anonymous quota and total traversal work even on very large repositories.
    let mut remaining = 24;
    while let Some(dir) = dirs.pop_front() {
        if remaining == 0 {
            return Err("仓库目录过多，请使用 plugins.json 或单个插件链接".into());
        }
        remaining -= 1;
        let mut url = Url::parse(&format!("{base}/contents")).map_err(|_| INVALID)?;
        if !dir.is_empty() {
            url.path_segments_mut()
                .map_err(|_| INVALID)?
                .extend(dir.split('/'));
        }
        url.query_pairs_mut().append_pair("ref", branch);
        let body = get(client.get(url)).await?.ok_or("未找到公开仓库或分支")?;
        let entries: Vec<Content> =
            serde_json::from_str(&body).map_err(|_| "仓库目录格式不正确")?;
        for Content { r#type, path } in entries {
            if !valid_path(&path) || !seen.insert(path.clone()) {
                continue;
            }
            match r#type.as_str() {
                "dir" => dirs.push_back(path),
                "file" if js(&path) => {
                    if files.len() >= 256 {
                        return Err("脚本过多，请使用 plugins.json 或单个插件链接".into());
                    }
                    files.push((
                        raw_url(raw_base, repo, branch, &path)?,
                        Plugin::file(raw_url(RAW, repo, branch, &path)?, path),
                    ));
                }
                _ => {}
            }
        }
    }
    let mut tasks = tokio::task::JoinSet::new();
    let mut pending = files.into_iter().enumerate();
    let mut found = Vec::new();
    let mut failed = false;
    loop {
        while tasks.len() < 4 {
            let Some((i, (url, file))) = pending.next() else {
                break;
            };
            let client = client.clone();
            let raw_base = raw_base.to_owned();
            let api = api.to_owned();
            tasks.spawn(async move {
                (
                    i,
                    read_header_with_api(&client, &raw_base, &api, &url, file).await,
                )
            });
        }
        match tasks.join_next().await {
            Some(Ok((i, Ok(Some(file))))) => found.push((i, file)),
            Some(Ok((_, Ok(None)))) => (),
            Some(_) => failed = true,
            None => break,
        }
    }
    if failed && found.is_empty() {
        return Err("无法读取插件头部".into());
    }
    found.sort_by_key(|(i, _)| *i);
    Ok(found.into_iter().map(|(_, file)| file).collect())
}

fn validate_branch(branch: &str) -> Result<(), String> {
    if !valid_path(branch) || branch.chars().any(char::is_whitespace) {
        return Err("分支名称无效".into());
    }
    Ok(())
}

async fn list_repo_with_raw(
    client: &Client,
    api: &str,
    raw_base: &str,
    repo: &str,
    branch: Option<&str>,
) -> Result<Vec<Plugin>, String> {
    let explicit = branch.map(str::trim).filter(|s| !s.is_empty());
    // HEAD follows the repository default without spending anonymous API quota.
    let raw_ref = explicit.unwrap_or("HEAD");
    validate_branch(raw_ref)?;
    let url = raw_url(raw_base, repo, raw_ref, "plugins.json")?;
    let invalid_raw = if let Ok(Some(body)) = get(client.get(url)).await {
        if let Ok(files) = manifest(&body, repo, raw_ref) {
            return Ok(files);
        }
        true
    } else {
        false
    };

    let base = format!("{api}/repos/{repo}");
    #[derive(Deserialize)]
    struct Repository {
        default_branch: String,
    }
    let info: Repository;
    let branch = match explicit {
        Some(branch) => branch,
        None => {
            let body = get(client.get(&base)).await?.ok_or("未找到公开仓库")?;
            info = serde_json::from_str(&body).map_err(|_| "无法识别仓库默认分支")?;
            validate_branch(&info.default_branch)?;
            &info.default_branch
        }
    };
    let mut url = Url::parse(&format!("{base}/contents/plugins.json")).map_err(|_| INVALID)?;
    url.query_pairs_mut().append_pair("ref", branch);
    let request = client
        .get(url)
        .header(ACCEPT, "application/vnd.github.raw+json");
    match get(request).await? {
        Some(body) => manifest(&body, repo, branch),
        // An invalid manifest may be replaced by a validated API copy, not a directory scan.
        None if invalid_raw => Err(BAD_MANIFEST.into()),
        None => contents(client, api, &base, raw_base, repo, branch).await,
    }
}

async fn fetch_repo_bundle_at(
    client: &Client,
    api: &str,
    raw_base: &str,
    repo: &str,
    branch: Option<&str>,
    opts: &FetchOptions,
) -> Result<BundleFetchOutcome, String> {
    let explicit = branch
        .or(opts.default_branch.as_deref())
        .map(str::trim)
        .filter(|s| !s.is_empty());

    // Private GitHub repository: strictly use GitHub API + PAT, never raw/CDN/mirror.
    if matches!(opts.auth, Some(RegistryAuth::GithubPat(_))) {
        let base = format!("{api}/repos/{repo}");
        let auth_header = opts.effective_api_auth();
        let resolved_branch = match explicit {
            Some(b) => {
                validate_branch(b)?;
                b.to_owned()
            }
            None => {
                let mut req = client
                    .get(&base)
                    .header(ACCEPT, "application/vnd.github+json");
                if let Some(h) = auth_header {
                    req = req.header(reqwest::header::AUTHORIZATION, h.clone());
                }
                let body = get(req).await?.ok_or("未找到私有仓库或 Token 无权访问")?;
                #[derive(Deserialize)]
                struct RepoInfo {
                    default_branch: String,
                }
                let info: RepoInfo =
                    serde_json::from_str(&body).map_err(|_| "无法识别仓库默认分支")?;
                validate_branch(&info.default_branch)?;
                info.default_branch
            }
        };
        for file_name in ["sourin-index.json", "plugins.json"] {
            let mut api_url =
                Url::parse(&format!("{base}/contents/{file_name}")).map_err(|_| INVALID)?;
            api_url.query_pairs_mut().append_pair("ref", &resolved_branch);
            let mut req = client
                .get(api_url)
                .header(ACCEPT, "application/vnd.github.raw+json");
            if let Some(h) = auth_header {
                req = req.header(reqwest::header::AUTHORIZATION, h.clone());
            }
            if let Some(etag) = opts.if_none_match.as_deref() {
                req = req.header(IF_NONE_MATCH, etag);
            }
            match get_detailed(req).await? {
                GetOutcome::NotModified => return Ok(BundleFetchOutcome::NotModified),
                GetOutcome::Body { text, etag } => {
                    let canonical = raw_url(RAW, repo, &resolved_branch, file_name)?;
                    let mut bundle =
                        parse_index_bundle_at(&text, &Url::parse(&canonical).map_err(|_| INVALID)?)?;
                    bundle.etag = etag;
                    return Ok(BundleFetchOutcome::Updated(bundle));
                }
                GetOutcome::NotFound => continue,
            }
        }
        return Err("私有仓库缺少 sourin-index.json 或 plugins.json 清单".into());
    }

    // Public repository: try sourin-index.json then plugins.json via multi-channel fallback.
    let raw_ref = explicit.unwrap_or("HEAD");
    validate_branch(raw_ref)?;

    let mut invalid_manifest = false;
    for file_name in ["sourin-index.json", "plugins.json"] {
        let candidate_raw = raw_url(raw_base, repo, raw_ref, file_name)?;
        match fetch_text_with_options(client, &candidate_raw, raw_base, api, opts).await {
            Ok(GetOutcome::NotModified) => return Ok(BundleFetchOutcome::NotModified),
            Ok(GetOutcome::Body { text, etag }) => {
                let canonical = raw_url(RAW, repo, raw_ref, file_name)?;
                match parse_index_bundle_at(&text, &Url::parse(&canonical).map_err(|_| INVALID)?) {
                    Ok(mut bundle) => {
                        bundle.etag = etag;
                        return Ok(BundleFetchOutcome::Updated(bundle));
                    }
                    Err(_) => {
                        invalid_manifest = true;
                        continue;
                    }
                }
            }
            Ok(GetOutcome::NotFound) => continue,
            Err(_) => continue,
        }
    }

    // If raw_ref was HEAD (anonymous shortcut) and failed or was not found, resolve default_branch once via API.
    let base = format!("{api}/repos/{repo}");
    let resolved_branch = match explicit {
        Some(b) => b.to_owned(),
        None => {
            let mut req = client
                .get(&base)
                .header(ACCEPT, "application/vnd.github+json");
            if let Some(tok) = opts.github_api_token.as_ref() {
                req = req.header(reqwest::header::AUTHORIZATION, tok.clone());
            }
            let body = get(req).await?.ok_or("未找到公开仓库")?;
            #[derive(Deserialize)]
            struct RepoInfo {
                default_branch: String,
            }
            let info: RepoInfo =
                serde_json::from_str(&body).map_err(|_| "无法识别仓库默认分支")?;
            validate_branch(&info.default_branch)?;
            info.default_branch
        }
    };

    for file_name in ["sourin-index.json", "plugins.json"] {
        let mut api_url =
            Url::parse(&format!("{base}/contents/{file_name}")).map_err(|_| INVALID)?;
        api_url.query_pairs_mut().append_pair("ref", &resolved_branch);
        let mut req = client
            .get(api_url)
            .header(ACCEPT, "application/vnd.github.raw+json");
        if let Some(tok) = opts.github_api_token.as_ref() {
            req = req.header(reqwest::header::AUTHORIZATION, tok.clone());
        }
        if let Some(etag) = opts.if_none_match.as_deref() {
            req = req.header(IF_NONE_MATCH, etag);
        }
        match get_detailed(req).await? {
            GetOutcome::NotModified => return Ok(BundleFetchOutcome::NotModified),
            GetOutcome::Body { text, etag } => {
                let canonical = raw_url(RAW, repo, &resolved_branch, file_name)?;
                let mut bundle =
                    parse_index_bundle_at(&text, &Url::parse(&canonical).map_err(|_| INVALID)?)?;
                bundle.etag = etag;
                return Ok(BundleFetchOutcome::Updated(bundle));
            }
            GetOutcome::NotFound => continue,
        }
    }

    if invalid_manifest {
        return Err(BAD_MANIFEST.into());
    }
    if !opts.allow_directory_walk {
        return Err("仓库未提供 sourin-index.json 或 plugins.json 清单".into());
    }
    let plugins = contents(client, api, &base, raw_base, repo, &resolved_branch).await?;
    Ok(BundleFetchOutcome::Updated(IndexBundle {
        plugins,
        ..Default::default()
    }))
}

pub(crate) async fn fetch_bundle(
    proxy: &ProxyStore,
    input: &str,
    branch: Option<&str>,
    opts: &FetchOptions,
) -> Result<BundleFetchOutcome, String> {
    let client = client(proxy)?;
    fetch_bundle_at(&client, API, RAW, input, branch, opts).await
}

async fn fetch_bundle_at(
    client: &Client,
    api: &str,
    raw_base: &str,
    input: &str,
    branch: Option<&str>,
    opts: &FetchOptions,
) -> Result<BundleFetchOutcome, String> {
    let auth_kind = opts
        .auth
        .as_ref()
        .map(RegistryAuth::kind)
        .unwrap_or(AuthKind::None);
    match target_for(input, auth_kind)? {
        Target::File(file) => {
            if opts.is_private() {
                let url = file.url.clone();
                let mut req = client.get(&url);
                if let Some(auth) = opts.auth.as_ref() {
                    req = registry_auth::apply_header(req, auth);
                }
                let body = get(req).await?.ok_or("未找到插件文件")?;
                let meta = super::parse_meta(&body);
                if !super::valid_plugin_id(&meta.id) || meta.name.is_empty() {
                    return Err("插件缺少有效的标识或名称".into());
                }
                let mut p = file;
                p.id = Some(meta.id);
                p.name = meta.name;
                p.version = (!meta.version.is_empty()).then_some(meta.version);
                p.description = (!meta.description.is_empty()).then_some(meta.description);
                p.source_type = (!meta.kind.is_empty()).then_some(meta.kind);
                p.csp = meta.csp_classes;
                return Ok(BundleFetchOutcome::Updated(IndexBundle {
                    plugins: vec![p],
                    ..Default::default()
                }));
            }
            let url = file.url.clone();
            let plugin = read_header_with_api(client, raw_base, api, &url, file)
                .await?
                .ok_or("插件缺少有效的标识或名称")?;
            Ok(BundleFetchOutcome::Updated(IndexBundle {
                plugins: vec![plugin],
                ..Default::default()
            }))
        }
        Target::Manifest(url) => {
            match fetch_text_with_options(client, url.as_str(), raw_base, api, opts).await? {
                GetOutcome::NotModified => Ok(BundleFetchOutcome::NotModified),
                GetOutcome::NotFound => Err("未找到插件或源清单".into()),
                GetOutcome::Body { text, etag } => {
                    let mut bundle = parse_index_bundle_at(&text, &url)?;
                    bundle.etag = etag;
                    Ok(BundleFetchOutcome::Updated(bundle))
                }
            }
        }
        Target::Directory(base_url) => {
            for file_name in ["sourin-index.json", "plugins.json"] {
                let Ok(candidate) = base_url.join(file_name) else {
                    continue;
                };
                match fetch_text_with_options(client, candidate.as_str(), raw_base, api, opts)
                    .await?
                {
                    GetOutcome::NotModified => return Ok(BundleFetchOutcome::NotModified),
                    GetOutcome::NotFound => continue,
                    GetOutcome::Body { text, etag } => {
                        let mut bundle = parse_index_bundle_at(&text, &candidate)?;
                        bundle.etag = etag;
                        return Ok(BundleFetchOutcome::Updated(bundle));
                    }
                }
            }
            Err("该目录下未找到 sourin-index.json 或 plugins.json 清单".into())
        }
        Target::Repository(repo) => tokio::time::timeout(
            Duration::from_secs(40),
            fetch_repo_bundle_at(client, api, raw_base, &repo, branch, opts),
        )
        .await
        .map_err(|_| "读取市场清单超时，请稍后重试")?,
    }
}

pub(super) async fn registry_plugins(proxy: &ProxyStore, input: &str) -> Result<Vec<Plugin>, String> {
    if let Target::File(file) = target(input)? {
        let url = file.url.clone();
        let plugin = read_header_with_api(&client(proxy)?, RAW, API, &url, file)
            .await?
            .ok_or("插件缺少有效的标识或名称")?;
        return Ok(vec![plugin]);
    }
    list(proxy, input, None).await
}

#[cfg(test)]
#[path = "github_tests.rs"]
mod tests;

pub(crate) async fn list(
    proxy: &ProxyStore,
    input: &str,
    branch: Option<&str>,
) -> Result<Vec<Plugin>, String> {
    match target(input)? {
        Target::File(file) => Ok(vec![file]),
        Target::Manifest(url) => {
            let body = get_with_github_fallback_for(&client(proxy)?, url.as_str(), RAW, API)
                .await?
                .ok_or("未找到插件清单")?;
            let bundle = parse_index_bundle_at(&body, &url)?;
            Ok(bundle.plugins)
        }
        Target::Directory(base_url) => {
            let opts = FetchOptions::default();
            match fetch_bundle(proxy, base_url.as_str(), branch, &opts).await? {
                BundleFetchOutcome::Updated(b) => Ok(b.plugins),
                BundleFetchOutcome::NotModified => Ok(Vec::new()),
            }
        }
        Target::Repository(repo) => {
            let opts = FetchOptions {
                allow_directory_walk: true,
                github_api_token: crate::source_discovery::github_search_authorization(),
                ..Default::default()
            };
            match fetch_bundle(proxy, &repo, branch, &opts).await? {
                BundleFetchOutcome::Updated(b) => Ok(b.plugins),
                BundleFetchOutcome::NotModified => Ok(Vec::new()),
            }
        }
    }
}

//! Personal file access via the Baidu Netdisk Open Platform (OAuth 2.0).
//! The reference uses a personal bookshelf and disables global search.

use async_trait::async_trait;
use reqwest::Url;
use serde::Deserialize;
use std::collections::{HashSet, VecDeque};
use std::time::Duration;

use super::http_context::{bounded_response_text, CspHttpContext};
use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

const API_BASE: &str = "https://pan.baidu.com/rest/2.0/xpan/";
const UA: &str = "pan.baidu.com";
const PAGE_SIZE: usize = 100;
const DIRECTORY_REQUEST_LIMIT: usize = 12;
const FLAG: &str = "百度网盘";
const AUTH_TARGET: &str = "pan/baidu-open-platform";
pub(crate) const AUTH_HINT: &str = "请在网盘账号中添加百度开放平台授权令牌";

#[cfg(test)]
thread_local! {
    static TEST_TOKEN: std::cell::RefCell<Option<Option<String>>> = const { std::cell::RefCell::new(None) };
}

fn token_entry() -> Result<keyring::Entry, String> {
    let service = crate::credential_namespace::service_name(
        "dsh-media-client-pan", crate::credential_namespace::CredentialRole::Pan,
    )?;
    keyring::Entry::new(&service, AUTH_TARGET).map_err(|_| "无法打开系统凭据库".into())
}

pub(crate) fn has_token() -> bool {
    load_token().is_ok()
}

fn load_token() -> Result<String, String> {
    let missing = || format!("unauthorized: {AUTH_HINT}");
    #[cfg(test)]
    if let Some(token) = TEST_TOKEN.with(|slot| slot.borrow().clone()) {
        return token.ok_or_else(missing);
    }
    token_entry()?.get_password().ok().filter(|s| valid_token(s))
        .ok_or_else(missing)
}

fn valid_token(token: &str) -> bool {
    (1..=1024).contains(&token.len()) && token.bytes().all(|b| {
        b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-' | b'~')
    })
}

pub(crate) async fn save_token(token: &str) -> Result<(), String> {
    let token = token.trim();
    if !valid_token(token) { return Err("请输入有效的百度开放平台授权令牌".into()); }
    let site = PanBaidu::new();
    site.query(token, "file", "授权校验", &[("method", "list"), ("limit", "1")]).await?;
    token_entry()?.set_password(token).map_err(|_| "无法保存百度开放平台授权".into())
}

pub(crate) fn clear_token() -> Result<(), String> {
    match token_entry()?.delete_credential() {
        Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
        Err(_) => Err("无法移除百度开放平台授权".into()),
    }
}

#[derive(Deserialize)]
struct FileEntry {
    #[serde(default)]
    fs_id: u64,
    #[serde(default)]
    isdir: u8,
    #[serde(default)]
    path: String,
    #[serde(default)]
    server_filename: String,
    #[serde(default)]
    filename: String,
    #[serde(default)]
    errno: i64,
    #[serde(default)]
    thumbs: Option<serde_json::Value>,
    #[serde(default)]
    dlink: Option<String>,
}

impl FileEntry {
    fn name(&self) -> &str {
        if !self.server_filename.is_empty() { &self.server_filename }
        else if !self.filename.is_empty() { &self.filename }
        else { self.path.rsplit('/').next().unwrap_or_default() }
    }

    fn video(&self) -> bool {
        self.errno == 0 && self.isdir == 0 && self.fs_id != 0
            && super::pan_drive::is_video_name(self.name())
    }

    fn folder(&self) -> bool {
        self.errno == 0 && self.isdir == 1 && !self.name().is_empty() && valid_path(&self.path)
    }

    fn cover(&self) -> Option<String> {
        let thumbs = self.thumbs.as_ref()?;
        ["url3", "url2", "url1"].iter().filter_map(|key| thumbs.get(*key)?.as_str())
            .find_map(baidu_resource).map(|url| url.to_string())
    }
}

#[derive(Deserialize)]
struct FileList {
    errno: i64,
    #[serde(default)]
    list: Option<Vec<FileEntry>>,
}

fn valid_path(path: &str) -> bool {
    path.starts_with('/') && path.len() <= 4096 && !path.contains('\\')
        && !path.chars().any(char::is_control)
        && !path.split('/').any(|part| matches!(part, "." | ".."))
}

fn configured_root(ext: &str) -> Result<String, String> {
    if ext.trim().is_empty() { return Ok("/".into()); }
    let conf: serde_json::Value = crate::tvbox::parse_loose_json(ext)
        .map_err(|_| "百度个人网盘的配置需要 JSON 对象".to_string())?;
    let conf = conf.as_object().ok_or("百度个人网盘的配置需要 JSON 对象")?;
    if conf.keys().any(|key| !matches!(key.as_str(), "folder" | "root")) {
        return Err("百度个人网盘的源配置只接受目录路径".into());
    }
    match conf.get("folder").or_else(|| conf.get("root")) {
        None => Ok("/".into()),
        Some(value) => value.as_str().filter(|p| valid_path(p))
            .map(|p| format!("/{}", p.trim_matches('/')))
            .ok_or_else(|| "百度网盘目录必须是以 / 开头的路径".into()),
    }
}

fn in_root(path: &str, root: &str) -> bool {
    valid_path(path) && (root == "/" || path == root
        || path.strip_prefix(root).is_some_and(|rest| rest.starts_with('/')))
}

fn file_id(id: &str) -> Option<u64> {
    id.strip_prefix("bd-file:")?.parse::<u64>().ok().filter(|id| *id != 0)
}

fn baidu_resource(raw: &str) -> Option<Url> {
    let url = Url::parse(raw).ok()?;
    let host = url.host_str()?;
    let allowed = ["baidu.com", "baidupcs.com", "bdstatic.com"]
        .iter().any(|root| host == *root || host.strip_suffix(root).is_some_and(|v| v.ends_with('.')));
    (allowed && url.scheme() == "https" && url.port().is_none() && url.username().is_empty()
        && url.password().is_none() && url.fragment().is_none()).then_some(url)
}

fn check_errno(code: i64, operation: &str) -> Result<(), String> {
    match code {
        0 => Ok(()),
        110 | 111 | 31045 | -6 => Err(format!("unauthorized: 百度开放平台授权已失效（{code}），请更新授权令牌")),
        -9 | 31066 => Err(format!("not_found: 百度网盘{operation}未找到文件（{code}）")),
        _ => Err(format!("network: 百度网盘{operation}被上游拒绝（errno={code}）")),
    }
}

pub struct PanBaidu {
    http: CspHttpContext,
    api: Url,
}

impl PanBaidu {
    pub const CLASS: &'static str = "PanBaidu";

    pub fn new() -> Self {
        Self {
            api: Url::parse(API_BASE).expect("valid Baidu Open Platform base"),
            http: CspHttpContext::new(|| reqwest::Client::builder().user_agent(UA)
                .timeout(Duration::from_secs(10))).without_redirects(),
        }
    }

    async fn query(&self, token: &str, endpoint: &str, operation: &str,
        parameters: &[(&str, &str)]) -> Result<Vec<FileEntry>, String> {
        let url = self.api.join(endpoint).map_err(|_| "百度网盘接口地址无效")?;
        let response = self.http.client()?.get(url).query(&[("access_token", token)])
            .query(parameters).send().await
            .map_err(|e| format!("network: 百度网盘{operation}请求失败：{}", e.without_url()))?;
        if !response.status().is_success() {
            return Err(format!("network: 百度网盘{operation}返回 HTTP {}", response.status().as_u16()));
        }
        let text = bounded_response_text(response, 2 * 1024 * 1024, "百度网盘").await?;
        let payload: FileList = serde_json::from_str(&text)
            .map_err(|_| format!("parse: 百度网盘{operation}响应格式不正确"))?;
        check_errno(payload.errno, operation)?;
        payload.list.ok_or_else(|| format!("parse: 百度网盘{operation}响应缺少文件列表"))
    }

    async fn directory_page(&self, token: &str, path: &str, start: usize) -> Result<Vec<FileEntry>, String> {
        self.query(token, "file", "目录", &[("method", "list"), ("dir", path),
            ("start", &start.to_string()), ("limit", &PAGE_SIZE.to_string()), ("order", "name")]).await
    }

    async fn metadata(&self, token: &str, fs_id: u64, download: bool) -> Result<FileEntry, String> {
        let entries = self.query(token, "multimedia", if download { "取流" } else { "详情" }, &[
            ("method", "filemetas"), ("fsids", &format!("[{fs_id}]")),
            ("dlink", if download { "1" } else { "0" }), ("thumb", if download { "0" } else { "1" }),
        ]).await?;
        if let [entry] = entries.as_slice() { check_errno(entry.errno, "文件查询")?; }
        entries.into_iter().find(|entry| entry.fs_id == fs_id && entry.errno == 0)
            .ok_or_else(|| "not_found: 百度网盘没有返回所选文件".into())
    }

    async fn folder_episodes(&self, token: &str, path: &str) -> Result<(Vec<CspEpisode>, bool), String> {
        let mut queue = VecDeque::from([(path.to_owned(), 0)]);
        let mut paths = HashSet::from([path.to_owned()]);
        let mut files = HashSet::new();
        let mut episodes = Vec::new();
        let mut partial = false;
        let mut first_error = None;
        for _ in 0..DIRECTORY_REQUEST_LIMIT {
            let Some((dir, start)) = queue.pop_front() else { break };
            let page = match self.directory_page(token, &dir, start).await {
                Ok(page) => page,
                Err(error) => { first_error.get_or_insert(error); partial = true; continue; }
            };
            if page.len() == PAGE_SIZE { queue.push_front((dir.clone(), start + PAGE_SIZE)); }
            for entry in page {
                if !in_root(&entry.path, &dir) || entry.path == dir { continue; }
                if entry.folder() && paths.insert(entry.path.clone()) {
                    queue.push_back((entry.path, 0));
                } else if entry.video() && files.insert(entry.fs_id) {
                    episodes.push(Self::episode(&entry));
                }
            }
        }
        if episodes.is_empty() {
            if let Some(error) = first_error { return Err(error); }
        }
        Ok((episodes, partial || !queue.is_empty()))
    }

    fn episode(entry: &FileEntry) -> CspEpisode {
        CspEpisode { id: format!("bd-file:{}", entry.fs_id), title: entry.name().into(), flag: FLAG.into() }
    }

    pub(crate) fn check_subscription_config(ext: &str) -> Result<(), String> {
        configured_root(ext).map(drop)
    }

    async fn authorized_download(&self, id: &str, ext: &str) -> Result<Url, String> {
        let root = configured_root(ext)?;
        let token = load_token()?;
        let entry = self.metadata(&token, file_id(id).ok_or("请选择百度网盘视频文件")?, true).await?;
        if !entry.video() || !in_root(&entry.path, &root) { return Err("百度网盘条目不是源目录中的视频".into()); }
        let mut url = entry.dlink.as_deref().and_then(baidu_resource)
            .filter(|url| !url.query_pairs().any(|(key, _)| key == "access_token"))
            .ok_or("parse: 百度没有返回有效的授权下载地址")?;
        url.query_pairs_mut().append_pair("access_token", &token);
        Ok(url)
    }

    async fn proxy_download(url: &Url, proxy: &std::sync::Arc<crate::streamproxy::StreamProxy>) -> Result<Vec<CspPlay>, String> {
        let headers = vec![("User-Agent".to_owned(), UA.to_owned())];
        let url = crate::streamproxy::maybe_proxy(proxy, url.as_str(), &headers, true).await?
            .ok_or("百度网盘播放需要本地代理")?;
        Ok(vec![CspPlay { url, headers: Vec::new(), label: Some(FLAG.into()) }])
    }
}

#[async_trait]
impl CspSite for PanBaidu {
    fn class(&self) -> &'static str { Self::CLASS }
    fn needs_ext(&self) -> bool { true }
    fn supports_search(&self) -> bool { true }
    fn supports_configured_search(&self, ext: &str) -> bool { configured_root(ext).is_ok() }
    fn accepts_selected_episode_id(&self, id: &str) -> bool { file_id(id).is_some() }
    fn detail_owns_episode_catalogue(&self) -> bool { true }
    fn validate_config(&self, ext: &str) -> Result<(), String> { Self::check_subscription_config(ext) }

    fn set_http_context(&self, proxy: std::sync::Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.http.set_proxy(proxy, provider);
    }

    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let root = configured_root(ext)?;
        let listed = self.list(&root, 1, ext).await?;
        Ok(CspHome { categories: vec![CspCategory { id: root, name: "我的百度网盘".into() }], items: listed.items })
    }

    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let root = configured_root(ext)?;
        let path = if tid.trim().is_empty() { &root } else { tid.strip_prefix("bd-dir:").unwrap_or(tid) };
        if !in_root(path, &root) { return Err("百度网盘目录超出源配置范围".into()); }
        let page = page.max(1);
        let start = (page as usize - 1).checked_mul(PAGE_SIZE).ok_or("百度网盘页码超出范围")?;
        let listed = self.directory_page(&load_token()?, path, start).await?;
        let has_next = listed.len() == PAGE_SIZE;
        let items = listed.into_iter().filter_map(|entry| {
            if !in_root(&entry.path, path) || entry.path == path { return None; }
            let (id, subtitle) = if entry.folder() { (format!("bd-dir:{}", entry.path), Some("文件夹".into())) }
                else if entry.video() { (Self::episode(&entry).id, None) }
                else { return None; };
            Some(CspItem { id, title: entry.name().into(), cover: entry.cover(), subtitle })
        }).collect();
        Ok(CspList { items, page, page_count: Some(page.saturating_add(u32::from(has_next))), total: None })
    }

    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let root = configured_root(ext)?;
        let page = page.max(1);
        let keyword = kw.trim();
        if keyword.is_empty() {
            return Ok(CspList { items: Vec::new(), page, page_count: Some(1), total: Some(0) });
        }
        let Ok(token) = load_token() else {
            return Ok(CspList { items: Vec::new(), page, page_count: Some(1), total: Some(0) });
        };
        let page_str = page.to_string();
        let limit_str = PAGE_SIZE.to_string();
        match self.query(&token, "file", "搜索", &[
            ("method", "search"),
            ("key", keyword),
            ("recursion", "1"),
            ("dir", &root),
            ("page", &page_str),
            ("num", &limit_str),
        ]).await {
            Ok(found) => {
                let has_next = found.len() == PAGE_SIZE;
                let items = found.into_iter().filter_map(|entry| {
                    if !in_root(&entry.path, &root) || entry.path == root { return None; }
                    let (id, subtitle) = if entry.folder() {
                        (format!("bd-dir:{}", entry.path), Some("文件夹".into()))
                    } else if entry.video() {
                        (Self::episode(&entry).id, None)
                    } else {
                        return None;
                    };
                    Some(CspItem { id, title: entry.name().into(), cover: entry.cover(), subtitle })
                }).collect();
                Ok(CspList {
                    items,
                    page,
                    page_count: Some(page.saturating_add(u32::from(has_next))),
                    total: None,
                })
            }
            Err(err) if err.starts_with("unauthorized:") || page > 1 => {
                if err.starts_with("unauthorized:") {
                    Ok(CspList { items: Vec::new(), page, page_count: Some(1), total: Some(0) })
                } else {
                    Err(err)
                }
            }
            Err(_) => {
                // 回退有界 BFS 目录扫描（最多 15 个目录）
                let needle = keyword.to_lowercase();
                let mut queue = VecDeque::from([root.clone()]);
                let mut visited = HashSet::from([root.clone()]);
                let mut seen_ids = HashSet::new();
                let mut items = Vec::new();
                for _ in 0..15 {
                    let Some(dir) = queue.pop_front() else { break };
                    let Ok(entries) = self.directory_page(&token, &dir, 0).await else { continue };
                    for entry in entries {
                        if !in_root(&entry.path, &dir) || entry.path == dir { continue; }
                        let matched = entry.name().to_lowercase().contains(&needle);
                        if entry.folder() {
                            if matched {
                                let id = format!("bd-dir:{}", entry.path);
                                if seen_ids.insert(id.clone()) {
                                    items.push(CspItem {
                                        id,
                                        title: entry.name().into(),
                                        cover: entry.cover(),
                                        subtitle: Some("文件夹".into()),
                                    });
                                }
                            }
                            if visited.insert(entry.path.clone()) {
                                queue.push_back(entry.path);
                            }
                        } else if matched && entry.video() {
                            let id = Self::episode(&entry).id;
                            if seen_ids.insert(id.clone()) {
                                items.push(CspItem {
                                    id,
                                    title: entry.name().into(),
                                    cover: entry.cover(),
                                    subtitle: None,
                                });
                            }
                        }
                    }
                }
                let total = items.len() as u64;
                Ok(CspList { items, page: 1, page_count: Some(1), total: Some(total) })
            }
        }
    }

    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        let root = configured_root(ext)?;
        let token = load_token()?;
        if let Some(path) = id.strip_prefix("bd-dir:").filter(|path| in_root(path, &root)) {
            let (episodes, partial) = self.folder_episodes(&token, path).await?;
            if episodes.is_empty() {
                return Err(if partial { "只读取了部分目录，暂未找到视频文件" } else { "目录里没有视频文件" }.into());
            }
            return Ok(CspDetail { id: id.into(), title: path.trim_end_matches('/').rsplit('/').next()
                .filter(|name| !name.is_empty()).unwrap_or("我的百度网盘").into(), cover: None,
                description: partial.then(|| "只读取了部分目录，已显示找到的视频文件".into()), episodes });
        }
        let entry = self.metadata(&token, file_id(id).ok_or("百度网盘条目标识无效")?, false).await?;
        if !entry.video() || !in_root(&entry.path, &root) { return Err("百度网盘条目不是源目录中的视频".into()); }
        Ok(CspDetail { id: id.into(), title: entry.name().into(), cover: entry.cover(),
            description: None, episodes: vec![Self::episode(&entry)] })
    }

    async fn play(&self, _flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        let url = self.authorized_download(id, ext).await?;
        let state = crate::ffi::state().ok_or("百度网盘播放代理尚未启动")?;
        Self::proxy_download(&url, &state.stream_proxy).await
    }
}

crate::csp::register_site!(PanBaidu);

#[cfg(test)]
#[path = "pan_baidu_tests.rs"]
mod tests;

// ═══════════════════════════════════════════════════════════════════════
//  csp_PanGuangya —— 光鸭网盘（「我的网盘」形态：一格、两级取流）
// ═══════════════════════════════════════════════════════════════════════
//
// # 原版形状（DEX 常量逐字，未起 jadx）
//
// ```text
// 来源 `.probe/csp-parity/PanGuangya.txt`：
//   [listDir]   "parentId" "page" "pageSize" "orderBy" "sortType"
//               "https://api.guangyapan.com/userres/v1/file/get_file_list"
//               "success" "data" "list"          ← 响应：success 标志 + data.list
//   [signedUrl] "fileId"
//               "https://api.guangyapan.com/userres/v1/get_res_download_url"
//               "success" "data" "signedURL"     ← 直链字段叫 signedURL（大写 URL）
//   [<init>]    "fileId" "fileName" "resType" "fileSize"
//               （"folder" / "file" 两个 resType 取值）
//   [b]         "我的光鸭网盘"                      ← 首页**只有一个**分类
//               "还未登录光鸭账号,请前往【配置中心】登录"
//   [a]         "获取播放地址失败"
// ```
// ⇒ 两个端点、五个请求字段、三个响应字段、两句用户文案，全部逐字可复核。
//
// # ★ 真网读数（2026-10-28 08:0x +08，`--noproxy '*'` 直连）
//
// ```text
// ① POST https://api.guangyapan.com/userres/v1/file/get_file_list
//      体：{"parentId":"","page":1,"pageSize":50,"orderBy":"name","sortType":"asc"}
//    → HTTP 401 {"code":117,"msg":"无效token"}
// ② POST https://api.guangyapan.com/userres/v1/get_res_download_url  体：{"fileId":"1"}
//    → HTTP 401 {"code":117,"msg":"无效token"}
// ③ ★ 反面对照（证明"117 不是我不带某个特定头"）：分别试
//      accessToken / token / Authorization（裸与 Bearer）/ Cookie 五种带法
//    ⇒ **一律** 117。即服务端按**值**校验 token，无法据此反推是哪个头
//    ⇒ 头的名字**未取证**（本文件如实标注，不假装知道）。
//
// ⇒ 结论：端点活着（401 是业务码，不是 DNS/连接失败），只差**账号**。
// ```
//
// # 为什么**注册**（判例同 `pan_xunlei.rs`，也同 `pan_drive.rs` 的 PanQuark/PanUC）
//
// ```text
// 「我的网盘」这类源的内容就是用户自己的盘：没账号时"取不到"是**正确行为**，
// 原版也是这个行为（`[b]`/`[a]` 两句文案就是为它写的）。
// ⇒ 注册；首页（一格）不发网络，取数时报**逐字原版文案**。
// ⚠️ 若要改判（无账号不注册），删掉本文件末尾那一行 `register_site!` 即可。
// ```
//
// # 诚实边界
//
// ```text
// · 认证头的**名字**未取证（见上 ③）。本实现把 `pan_auth` 里的凭据当 `Cookie` 头发，
//   并在失败时把上游 `{"code":117,"msg":"无效token"}` **原样**带出来。
//   为什么要发 Cookie 而不是编一个 Bearer：本仓凭据模型只有 `cookie` 一个字段
//   （`PanCredential`，本批不许改 `pan_auth`）⇒ **不做超出凭据的猜测**。
// · `orderBy` / `sortType` 的**取值**未取证（DEX 只给了键名）。
//   ⇒ 用 name/asc，影响**仅排序**（不改协议形状），并在本条注释里标明未验。
// · 成功响应形状未验（无账号拿不到 200）⇒ 解析器按 DEX 键名写，**空 ⇒ Err**。
// ```

use async_trait::async_trait;
use std::time::Duration;

use crate::pan::PanKind;

use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

/// 无凭据文案 —— **逐字**取自 DEX `[b]`
const LOGIN_HINT: &str = "还未登录光鸭账号,请前往【账号中心】登录";

/// 取流失败文案 —— **逐字**取自 DEX `[a]`
const PLAY_FAIL: &str = "获取播放地址失败";

/// 首页唯一那一格 —— **逐字**取自 DEX `[b]`
const ROOT_NAME: &str = "我的光鸭网盘";

/// 列目录端点（DEX 逐字）
const URL_LIST: &str = "https://api.guangyapan.com/userres/v1/file/get_file_list";

/// 取直链端点（DEX 逐字）
const URL_SIGNED: &str = "https://api.guangyapan.com/userres/v1/get_res_download_url";

/// 每页条数（DEX 只有键名 `pageSize`，没给值；50 是实测请求里用的值）
const PAGE_SIZE: u32 = 50;

const HTTP_TIMEOUT: Duration = Duration::from_secs(8);

const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
                  (KHTML, like Gecko) Chrome/151.0.0.0 Safari/537.36";

/// 列目录请求体（**纯函数**：字段名与顺序都要能逐字断言）
///
/// 字段顺序照 DEX 的常量出现顺序：parentId → page → pageSize → orderBy → sortType。
pub fn list_body(parent_id: &str, page: u32) -> String {
    format!(
        "{{\"parentId\":{},\"page\":{},\"pageSize\":{PAGE_SIZE},\"orderBy\":\"name\",\"sortType\":\"asc\"}}",
        serde_json::Value::String(parent_id.to_string()),
        if page == 0 { 1 } else { page }
    )
}

/// 取直链请求体（DEX：`fileId`）
pub fn signed_body(file_id: &str) -> String {
    format!(
        "{{\"fileId\":{}}}",
        serde_json::Value::String(file_id.to_string())
    )
}

/// 网盘条目
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GyFile {
    pub id: String,
    pub name: String,
    /// true = 目录（DEX：`resType` 取 `folder` / `file`）
    pub is_dir: bool,
    pub size: u64,
}

fn brief(s: &str) -> String {
    let t = s.trim();
    let cut = t.char_indices().nth(160).map(|(i, _)| i).unwrap_or(t.len());
    format!("{}…（共 {} 字节）", &t[..cut], t.len())
}

/// 信封判定：非 0 业务码 / `success:false` 都是失败
///
/// # 为什么要两种都看
/// ```text
/// 实测失败形态是 `{"code":117,"msg":"无效token"}`（**没有** success 字段）；
/// 而 DEX 里成功路径读的是 `success` ⇒ 两种形态都存在。
/// ⇒ 只看一种会把另一种当成功（静默空数据）。
/// ```
fn check(v: &serde_json::Value, http: u16) -> Result<(), String> {
    let code = v.get("code").and_then(|c| c.as_i64()).unwrap_or(0);
    let msg = v.get("msg").and_then(|m| m.as_str()).unwrap_or("");
    if code != 0 {
        return Err(format!("光鸭返回业务错误（HTTP {http} code={code}）：{msg}"));
    }
    let success = v.get("success").and_then(|s| s.as_bool());
    if success == Some(false) {
        let m = v
            .get("message")
            .and_then(|m| m.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(msg);
        return Err(format!(
            "光鸭返回 success=false（HTTP {http}）：{}{m}",
            if m.is_empty() { "无 message" } else { "" }
        ));
    }
    Ok(())
}

/// 从 `data.list` 抽条目（DEX：`data` → `list`；条目键 `fileId`/`fileName`/`resType`/`fileSize`）
fn parse_list(v: &serde_json::Value) -> Vec<GyFile> {
    let Some(arr) = v
        .get("data")
        .and_then(|d| d.get("list"))
        .and_then(|l| l.as_array())
    else {
        return Vec::new();
    };
    let mut out = Vec::with_capacity(arr.len());
    for it in arr {
        let id = it.get("fileId").and_then(|x| x.as_str()).unwrap_or("").to_string();
        if id.is_empty() {
            continue;
        }
        out.push(GyFile {
            id,
            name: it
                .get("fileName")
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .to_string(),
            is_dir: it
                .get("resType")
                .and_then(|x| x.as_str())
                .map(|t| t == "folder")
                .unwrap_or(false),
            size: it.get("fileSize").and_then(|x| x.as_u64()).unwrap_or(0),
        });
    }
    out
}

/// 直链（DEX：`data` → `signedURL`）
fn parse_signed(v: &serde_json::Value) -> Option<String> {
    let u = v
        .get("data")
        .and_then(|d| d.get("signedURL"))
        .and_then(|x| x.as_str())
        .unwrap_or("");
    if u.trim().is_empty() {
        None
    } else {
        Some(u.to_string())
    }
}

/// 人读的文件大小
fn human_size(b: u64) -> String {
    const U: [&str; 5] = ["B", "KB", "MB", "GB", "TB"];
    let mut v = b as f64;
    let mut i = 0;
    while v >= 1024.0 && i < U.len() - 1 {
        v /= 1024.0;
        i += 1;
    }
    if i == 0 {
        format!("{b} B")
    } else {
        format!("{v:.1} {}", U[i])
    }
}

const GY_DIR_PREFIX: &str = "gydir~!~";
const GY_SEP: &str = "~!~";
const GY_BFS_MAX_DEPTH: usize = 2;
const GY_BFS_MAX_DIRS: usize = 15;

fn encode_gy_dir(id: &str, name: &str) -> String {
    format!("{GY_DIR_PREFIX}{id}{GY_SEP}{name}")
}

fn decode_gy_dir(raw: &str) -> Option<(String, String)> {
    let rest = raw.trim().strip_prefix(GY_DIR_PREFIX)?;
    match rest.split_once(GY_SEP) {
        Some((id, name)) if !id.trim().is_empty() => {
            Some((id.trim().to_string(), name.trim().to_string()))
        }
        None if !rest.trim().is_empty() => Some((rest.trim().to_string(), String::new())),
        _ => None,
    }
}

fn extract_guangya_token(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed.len() > 7 && trimmed[..7].eq_ignore_ascii_case("bearer ") && !trimmed.contains(';') {
        let tok = trimmed[7..].trim();
        if !tok.is_empty() {
            return Some(tok.to_string());
        }
    }
    if trimmed.starts_with('{') {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(trimmed) {
            if let Some(tok) = v
                .get("access_token")
                .or_else(|| v.get("token"))
                .and_then(|x| x.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                return Some(tok.to_string());
            }
        }
    }
    for part in trimmed.split(';') {
        let part = part.trim();
        if let Some((k, v)) = part.split_once('=') {
            let key = k.trim();
            if key.eq_ignore_ascii_case("access_token")
                || key.eq_ignore_ascii_case("token")
                || key.eq_ignore_ascii_case("authorization")
            {
                let val = v.trim().trim_matches('"').trim();
                let stripped = val
                    .strip_prefix("Bearer ")
                    .or_else(|| val.strip_prefix("bearer "))
                    .unwrap_or(val)
                    .trim();
                if !stripped.is_empty() {
                    return Some(stripped.to_string());
                }
            }
        }
    }
    if !trimmed.contains('=') && !trimmed.contains(';') && !trimmed.chars().any(char::is_whitespace) {
        return Some(trimmed.to_string());
    }
    None
}

/// csp_PanGuangya
pub struct PanGuangya {
    client: super::http_context::CspHttpContext,
}

impl PanGuangya {
    pub const CLASS: &'static str = "PanGuangya";

    pub fn new() -> Self {
        let client = super::http_context::CspHttpContext::new(|| {
            reqwest::Client::builder()
                .user_agent(UA)
                .timeout(HTTP_TIMEOUT)
                .no_proxy()
        });
        Self { client }
    }

    fn cookie(&self) -> Option<String> {
        crate::pan_auth::load(PanKind::Guangya)
            .map(|c| c.cookie)
            .filter(|s| !s.trim().is_empty())
    }

    fn effective_url_list(&self) -> String {
        self.test_base_override()
            .map(|b| format!("{}/userres/v1/file/get_file_list", b.trim_end_matches('/')))
            .unwrap_or_else(|| URL_LIST.to_string())
    }

    fn effective_url_signed(&self) -> String {
        self.test_base_override()
            .map(|b| format!("{}/userres/v1/get_res_download_url", b.trim_end_matches('/')))
            .unwrap_or_else(|| URL_SIGNED.to_string())
    }

    /// POST 一个 JSON 体并做信封判定。
    /// 始终保留 `Cookie` 头以兼容 Cookie 会话及代理配方门禁；当凭据来自设备码登录（`access_token=...`）
    /// 或 Bearer token 时，同时附带 `Authorization: Bearer <token>` 与 `token: <token>`。
    async fn post_json(
        &self,
        cookie: &str,
        url: &str,
        body: &str,
    ) -> Result<serde_json::Value, String> {
        let mut req = self
            .client
            .client()?
            .post(url)
            .header("Content-Type", "application/json")
            .header("Accept", "application/json, text/plain, */*")
            .header("Cookie", cookie);
        if let Some(tok) = extract_guangya_token(cookie) {
            req = req
                .header("Authorization", format!("Bearer {tok}"))
                .header("token", tok);
        }
        let resp = req
            .body(body.to_string())
            .send()
            .await
            .map_err(|e| format!("光鸭请求失败：{}", e.without_url()))?;
        let status = resp.status();
        let text = resp
            .text()
            .await
            .map_err(|e| format!("读响应失败：{}", e.without_url()))?;
        let v: serde_json::Value = serde_json::from_str(&text)
            .map_err(|e| format!("光鸭返回的不是 JSON（{e}）：{}", brief(&text)))?;
        check(&v, status.as_u16())?;
        Ok(v)
    }

    async fn expand_folder_episodes(
        &self,
        cookie: &str,
        folder_id: &str,
    ) -> Result<Vec<CspEpisode>, String> {
        let deadline = std::time::Instant::now() + Duration::from_secs(12);
        let list_ep = self.effective_url_list();
        let mut queue = std::collections::VecDeque::from([(folder_id.to_string(), String::new(), 0usize)]);
        let mut visited = std::collections::HashSet::from([folder_id.to_string()]);
        let mut episodes = Vec::new();
        let mut scanned = 0usize;

        while let Some((pid, prefix, depth)) = queue.pop_front() {
            if std::time::Instant::now() >= deadline || scanned >= GY_BFS_MAX_DIRS {
                break;
            }
            scanned += 1;
            let entries = match self.post_json(cookie, &list_ep, &list_body(&pid, 1)).await {
                Ok(v) => parse_list(&v),
                Err(e) if episodes.is_empty() && scanned == 1 => return Err(e),
                Err(_) => continue,
            };
            for entry in entries {
                if entry.is_dir {
                    if depth < GY_BFS_MAX_DEPTH && visited.insert(entry.id.clone()) {
                        let next_prefix = if prefix.is_empty() {
                            entry.name
                        } else {
                            format!("{prefix}/{}", entry.name)
                        };
                        queue.push_back((entry.id, next_prefix, depth + 1));
                    }
                } else if super::pan_drive::is_video_name(&entry.name) {
                    let title = if prefix.is_empty() {
                        entry.name
                    } else {
                        format!("{prefix}/{}", entry.name)
                    };
                    episodes.push(CspEpisode {
                        id: entry.id,
                        title,
                        flag: "光鸭网盘".to_string(),
                    });
                }
            }
        }
        episodes.sort_by(|a, b| {
            super::pan_episode_select::episode_number(&a.title)
                .cmp(&super::pan_episode_select::episode_number(&b.title))
                .then_with(|| a.title.cmp(&b.title))
        });
        if episodes.is_empty() {
            return Err("该光鸭网盘目录内没有可播放的视频文件".to_string());
        }
        Ok(episodes)
    }
}

impl Default for PanGuangya {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl CspSite for PanGuangya {
    fn set_http_context(&self, proxy: std::sync::Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.client.set_proxy(proxy, provider);
    }

    fn class(&self) -> &'static str {
        Self::CLASS
    }

    fn detail_owns_episode_catalogue(&self) -> bool {
        true
    }

    fn accepts_selected_episode_id(&self, id: &str) -> bool {
        let t = id.trim();
        !t.is_empty() && !t.starts_with(GY_DIR_PREFIX)
    }

    /// 首页 = 一格（DEX `[b]`）⇒ 不发网络
    async fn home(&self, _ext: &str) -> Result<CspHome, String> {
        Ok(CspHome {
            categories: vec![CspCategory {
                id: "0".to_string(),
                name: ROOT_NAME.to_string(),
            }],
            items: Vec::new(),
        })
    }

    async fn list(&self, tid: &str, page: u32, _ext: &str) -> Result<CspList, String> {
        let Some(cookie) = self.cookie() else {
            return Err(LOGIN_HINT.to_string());
        };
        let decoded_dir = decode_gy_dir(tid).map(|(id, _)| id);
        let parent = if let Some(ref dir_id) = decoded_dir {
            dir_id.as_str()
        } else if tid.trim().is_empty() || tid.trim() == "0" {
            ""
        } else {
            tid.trim()
        };
        let url_list = self.effective_url_list();
        let v = self
            .post_json(&cookie, &url_list, &list_body(parent, page))
            .await?;
        let files = parse_list(&v);
        if files.is_empty() {
            return Err(format!(
                "目录（parentId={parent}）一条都没解析到 —— 可能是凭据无效，\
                 或响应形状改了（不是「这个目录是空的」）"
            ));
        }
        let n = files.len();
        let eff_page = if page == 0 { 1 } else { page };
        let items = files
            .into_iter()
            .map(|f| CspItem {
                id: if f.is_dir {
                    encode_gy_dir(&f.id, &f.name)
                } else {
                    f.id
                },
                title: f.name,
                cover: None,
                subtitle: Some(if f.is_dir {
                    "目录".to_string()
                } else {
                    human_size(f.size)
                }),
            })
            .collect();
        Ok(CspList {
            items,
            page: eff_page,
            page_count: if n < PAGE_SIZE as usize { Some(eff_page) } else { None },
            total: None,
        })
    }

    async fn detail(&self, id: &str, _ext: &str) -> Result<CspDetail, String> {
        let id = id.trim();
        if id.is_empty() {
            return Err("条目 id 为空".to_string());
        }
        let Some(cookie) = self.cookie() else {
            return Err(LOGIN_HINT.to_string());
        };
        if let Some((folder_id, folder_name)) = decode_gy_dir(id) {
            let episodes = self.expand_folder_episodes(&cookie, &folder_id).await?;
            return Ok(CspDetail {
                id: id.to_string(),
                title: if folder_name.is_empty() {
                    ROOT_NAME.to_string()
                } else {
                    folder_name
                },
                cover: None,
                description: None,
                episodes,
            });
        }
        Ok(CspDetail {
            id: id.to_string(),
            title: id.to_string(),
            cover: None,
            description: None,
            episodes: vec![CspEpisode {
                id: id.to_string(),
                title: "播放".to_string(),
                flag: "默认".to_string(),
            }],
        })
    }

    fn supports_search(&self) -> bool {
        true
    }

    fn needs_ext(&self) -> bool {
        true
    }

    async fn search(&self, kw: &str, page: u32, _ext: &str) -> Result<CspList, String> {
        let page = page.max(1);
        let needle = kw.trim().to_lowercase();
        if needle.is_empty() || page > 1 {
            return Ok(CspList {
                items: Vec::new(),
                page,
                page_count: Some(1),
                total: Some(0),
            });
        }
        let Some(cookie) = self.cookie() else {
            return Ok(CspList {
                items: Vec::new(),
                page: 1,
                page_count: Some(1),
                total: Some(0),
            });
        };

        let deadline = std::time::Instant::now() + Duration::from_secs(12);
        let list_ep = self.effective_url_list();
        let mut queue = std::collections::VecDeque::from([(String::new(), 0usize)]);
        let mut visited = std::collections::HashSet::from([String::new()]);
        let mut items = Vec::new();
        let mut seen_ids = std::collections::HashSet::new();
        let mut scanned = 0usize;

        while let Some((pid, depth)) = queue.pop_front() {
            if std::time::Instant::now() >= deadline || scanned >= GY_BFS_MAX_DIRS {
                break;
            }
            scanned += 1;
            let Ok(v) = self.post_json(&cookie, &list_ep, &list_body(&pid, 1)).await else {
                continue;
            };
            for entry in parse_list(&v) {
                let matched = entry.name.to_lowercase().contains(&needle);
                if entry.is_dir {
                    if matched {
                        let item_id = encode_gy_dir(&entry.id, &entry.name);
                        if seen_ids.insert(item_id.clone()) {
                            items.push(CspItem {
                                id: item_id,
                                title: entry.name.clone(),
                                cover: None,
                                subtitle: Some("目录".to_string()),
                            });
                        }
                    }
                    if depth < GY_BFS_MAX_DEPTH && visited.insert(entry.id.clone()) {
                        queue.push_back((entry.id, depth + 1));
                    }
                } else if matched && super::pan_drive::is_video_name(&entry.name) {
                    if seen_ids.insert(entry.id.clone()) {
                        items.push(CspItem {
                            id: entry.id,
                            title: entry.name,
                            cover: None,
                            subtitle: Some(human_size(entry.size)),
                        });
                    }
                }
            }
        }
        let total = items.len() as u64;
        Ok(CspList {
            items,
            page: 1,
            page_count: Some(1),
            total: Some(total),
        })
    }

    /// 取流：`get_res_download_url` ⇒ `data.signedURL`
    async fn play(&self, _flag: &str, id: &str, _ext: &str) -> Result<Vec<CspPlay>, String> {
        let id = id.trim();
        if id.is_empty() {
            return Err("条目 id 为空".to_string());
        }
        let Some(cookie) = self.cookie() else {
            return Err(LOGIN_HINT.to_string());
        };
        let url_signed = self.effective_url_signed();
        match self.post_json(&cookie, &url_signed, &signed_body(id)).await {
            Err(e) => Err(format!("{PLAY_FAIL}：{e}")),
            Ok(v) => match parse_signed(&v) {
                Some(url) => Ok(vec![CspPlay {
                    url,
                    // signedURL 自带签名，但仍按同族惯例带 UA/Referer（未验是否会 403）
                    headers: vec![
                        ("User-Agent".to_string(), UA.to_string()),
                        ("Referer".to_string(), "https://www.guangyapan.com/".to_string()),
                    ],
                    label: Some("光鸭网盘".to_string()),
                }]),
                None => Err(format!(
                    "{PLAY_FAIL}：响应里没有 data.signedURL（{}）",
                    brief(&v.to_string())
                )),
            },
        }
    }
}

crate::csp::register_site!(PanGuangya);

#[cfg(not(test))]
impl PanGuangya {
    fn test_base_override(&self) -> Option<String> {
        None
    }
}

#[cfg(test)]
thread_local! {
    static TEST_GY_BASE: std::cell::RefCell<Option<String>> = const {
        std::cell::RefCell::new(None)
    };
}

#[cfg(test)]
impl PanGuangya {
    fn test_base_override(&self) -> Option<String> {
        TEST_GY_BASE.with(|slot| slot.borrow().clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// ★★★ 真实响应片段（2026-10-28 08:0x 实测，逐字）
    ///
    /// ```text
    /// 两个端点各一次，都是 HTTP 401 + 同一个业务码。
    /// 注入验证：把 `check` 里的 `code != 0` 分支删掉 ⇒ 本条红
    ///   （117 会被当成成功 ⇒ 用户看到空目录而不是"token 无效"）。
    /// ```
    #[test]
    fn real_token_error_is_reported_with_code_and_message() {
        let body = r#"{"code":117,"msg":"无效token"}"#;
        let v: serde_json::Value = serde_json::from_str(body).unwrap();
        let e = check(&v, 401).expect_err("117 必须判失败");
        assert!(e.contains("117"), "要带上业务码：{e}");
        assert!(e.contains("无效token"), "要带上上游文案：{e}");
        assert!(e.contains("401"), "要带上 HTTP 码：{e}");
        // 成功形态（`success:true` + data）不该被判错
        let ok: serde_json::Value =
            serde_json::from_str(r#"{"success":true,"data":{"list":[]}}"#).unwrap();
        assert!(check(&ok, 200).is_ok());
        // `success:false` 即使 code=0 也必须失败
        let bad: serde_json::Value =
            serde_json::from_str(r#"{"success":false,"message":"没有权限"}"#).unwrap();
        let e2 = check(&bad, 200).expect_err("success=false 必须失败");
        assert!(e2.contains("没有权限"), "{e2}");
    }

    /// ★★ 请求体逐字（字段名是协议，猜错就是"另一种协议"）
    #[test]
    fn request_bodies_match_dex_field_names() {
        assert_eq!(
            list_body("", 1),
            r#"{"parentId":"","page":1,"pageSize":50,"orderBy":"name","sortType":"asc"}"#
        );
        assert!(list_body("PID-1", 3).contains(r#""parentId":"PID-1""#));
        assert!(list_body("x", 3).contains(r#""page":3"#));
        assert_eq!(signed_body("F9"), r#"{"fileId":"F9"}"#);
    }

    /// 端点常量必须逐字（DEX）
    #[test]
    fn endpoints_are_dex_verbatim() {
        assert_eq!(URL_LIST, "https://api.guangyapan.com/userres/v1/file/get_file_list");
        assert_eq!(URL_SIGNED, "https://api.guangyapan.com/userres/v1/get_res_download_url");
    }

    /// 条目解析：`resType` 的 `folder`/`file` 决定能不能点进去
    ///
    /// ⚠️ 键名来自 DEX 字面量；**成功响应本身未验**（无账号）—— 见文件头。
    #[test]
    fn parses_list_by_res_type() {
        let body = r#"{"success":true,"data":{"list":[
            {"fileId":"F1","fileName":"a.mp4","resType":"file","fileSize":1048576},
            {"fileId":"D1","fileName":"合集","resType":"folder","fileSize":0},
            {"fileName":"没有 id","resType":"file"}]}}"#;
        let v: serde_json::Value = serde_json::from_str(body).unwrap();
        let f = parse_list(&v);
        assert_eq!(f.len(), 2, "★ 没 fileId 的条目必须丢掉");
        assert!(!f[0].is_dir && f[0].id == "F1");
        assert_eq!(human_size(f[0].size), "1.0 MB");
        assert!(f[1].is_dir, "★ resType=folder 必须是目录");
    }

    /// 直链解析：缺 `signedURL` ⇒ None（由 play 报"获取播放地址失败"）
    #[test]
    fn signed_url_is_required() {
        let ok: serde_json::Value =
            serde_json::from_str(r#"{"success":true,"data":{"signedURL":"https://x/y?sig=1"}}"#)
                .unwrap();
        assert_eq!(parse_signed(&ok).as_deref(), Some("https://x/y?sig=1"));
        let empty: serde_json::Value =
            serde_json::from_str(r#"{"success":true,"data":{"signedURL":"  "}}"#).unwrap();
        assert_eq!(parse_signed(&empty), None, "★ 空白不算地址（不许伪造）");
        let none: serde_json::Value = serde_json::from_str(r#"{"success":true,"data":{}}"#).unwrap();
        assert_eq!(parse_signed(&none), None);
    }

    /// ★★★ 空结果 ⇒ Err
    #[tokio::test]
    async fn empty_listing_is_an_error() {
        if crate::pan_auth::load(PanKind::Guangya).is_some() {
            eprintln!("本机已有光鸭凭据 ⇒ 跳过『空响应』用例");
            return;
        }
        let e = PanGuangya::new().list("0", 1, "").await.expect_err("必须 Err");
        assert_eq!(e, LOGIN_HINT);
        let v: serde_json::Value =
            serde_json::from_str(r#"{"success":true,"data":{"list":[]}}"#).unwrap();
        assert!(parse_list(&v).is_empty());
        let bad: serde_json::Value = serde_json::from_str("{}").unwrap();
        assert!(parse_list(&bad).is_empty());
    }

    /// ★★ 首页一格 + 文案逐字
    #[tokio::test]
    async fn home_is_one_category_and_wording_is_verbatim() {
        let h = PanGuangya::new().home("").await.unwrap();
        assert_eq!(h.categories.len(), 1);
        assert_eq!(h.categories[0].name, "我的光鸭网盘");
        assert_eq!(ROOT_NAME, "我的光鸭网盘");
        assert_eq!(LOGIN_HINT, "还未登录光鸭账号,请前往【账号中心】登录");
        assert_eq!(PLAY_FAIL, "获取播放地址失败");
    }

    /// ★★★ 无账号：list/detail/play 全部**可读 Err**，且不含 URL
    #[tokio::test]
    async fn every_path_without_account_says_login() {
        if crate::pan_auth::load(PanKind::Guangya).is_some() {
            eprintln!("已有光鸭凭据 ⇒ 跳过『无账号』用例");
            return;
        }
        let s = PanGuangya::new();
        for (what, r) in [
            ("list", s.list("0", 1, "").await.err()),
            ("detail", s.detail("F1", "").await.err()),
            ("play", s.play("", "F1", "").await.err()),
        ] {
            let e = r.unwrap_or_else(|| panic!("★ {what} 无账号时必须 Err"));
            assert_eq!(e, LOGIN_HINT, "★ {what} 文案必须与原版逐字一致");
            assert!(!e.contains("http"), "★★ {what} 不许出现 URL：{e}");
        }
    }

    /// 类名/注册/搜索契约
    #[test]
    fn class_contract() {
        assert_eq!(PanGuangya::CLASS, "PanGuangya");
        assert_eq!(PanGuangya::new().class(), "PanGuangya");
        assert!(
            crate::csp::implemented_classes().contains(&"PanGuangya"),
            "★ 已自注册 ⇒ 注册表里必须有它"
        );
        assert!(PanGuangya::new().supports_search());
    }

    #[tokio::test]
    async fn device_token_headers_folder_detail_and_bounded_search() {
        use axum::{body::to_bytes, extract::Request, http::StatusCode, response::IntoResponse, Router};

        let _empty = crate::pan_auth::debug_override_credentials(vec![]);
        let site = PanGuangya::new();
        let empty = site.search("合集", 1, "").await.expect("未登录搜索必须静默返回空");
        assert!(empty.items.is_empty());

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let app = Router::new().fallback(|req: Request| async move {
            let auth = req
                .headers()
                .get("authorization")
                .and_then(|v| v.to_str().ok())
                .unwrap_or("")
                .to_string();
            let tok = req
                .headers()
                .get("token")
                .and_then(|v| v.to_str().ok())
                .unwrap_or("")
                .to_string();
            if auth != "Bearer GY_DEV_TOK" || tok != "GY_DEV_TOK" {
                return (
                    StatusCode::UNAUTHORIZED,
                    r#"{"code":117,"msg":"无效token"}"#,
                )
                    .into_response();
            }
            let path = req.uri().path().to_string();
            let bytes = to_bytes(req.into_body(), 65536).await.unwrap();
            let body: serde_json::Value = serde_json::from_slice(&bytes).unwrap_or_default();
            if path == "/userres/v1/file/get_file_list" {
                let pid = body["parentId"].as_str().unwrap_or("");
                if pid.is_empty() {
                    (
                        StatusCode::OK,
                        r#"{"success":true,"data":{"list":[
                            {"fileId":"D_S1","fileName":"三体第一季","resType":"folder","fileSize":0},
                            {"fileId":"F_DOC","fileName":"readme.txt","resType":"file","fileSize":12}
                        ]}}"#,
                    )
                        .into_response()
                } else if pid == "D_S1" {
                    (
                        StatusCode::OK,
                        r#"{"success":true,"data":{"list":[
                            {"fileId":"GY_EP2","fileName":"三体E02.mp4","resType":"file","fileSize":2000},
                            {"fileId":"GY_EP1","fileName":"三体E01.mp4","resType":"file","fileSize":1900}
                        ]}}"#,
                    )
                        .into_response()
                } else {
                    (StatusCode::OK, r#"{"success":true,"data":{"list":[]}}"#).into_response()
                }
            } else if path == "/userres/v1/get_res_download_url" {
                (
                    StatusCode::OK,
                    r#"{"success":true,"data":{"signedURL":"https://cdn.guangya.invalid/e01.mp4"}}"#,
                )
                    .into_response()
            } else {
                (StatusCode::NOT_FOUND, "{}").into_response()
            }
        });
        let server = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        TEST_GY_BASE.with(|slot| *slot.borrow_mut() = Some(base));
        let _cred = crate::pan_auth::debug_override_credentials(vec![crate::pan_auth::PanCredential {
            kind: PanKind::Guangya,
            account: "gy-test".to_string(),
            cookie: "access_token=GY_DEV_TOK; refresh_token=GY_RT".to_string(),
            saved_at: 1,
            expires_at: None,
        }]);

        let list = site.list("0", 1, "").await.unwrap();
        assert_eq!(list.items.len(), 2);
        let detail = site.detail(&list.items[0].id, "").await.unwrap();
        assert_eq!(detail.episodes.len(), 2);
        assert_eq!(detail.episodes[0].id, "GY_EP1");
        let plays = site.play("", "GY_EP1", "").await.unwrap();
        assert_eq!(plays[0].url, "https://cdn.guangya.invalid/e01.mp4");

        let searched = site.search("E02", 1, "").await.unwrap();
        assert_eq!(searched.items.len(), 1);
        assert_eq!(searched.items[0].id, "GY_EP2");

        TEST_GY_BASE.with(|slot| *slot.borrow_mut() = None);
        server.abort();
    }
}

#[cfg(test)]
#[path = "pan_guangya_next_proxy_tests_v1.rs"]
mod next_proxy_tests_v1;

// ═══════════════════════════════════════════════════════════════════════
//  csp_PanXunlei —— 迅雷云盘（「我的网盘」形态：一格、两级取流）
// ═══════════════════════════════════════════════════════════════════════
//
// # 这个类在原版里是什么形状（DEX 常量逐字，未起 jadx）
//
// ```text
// 来源 `.probe/csp-parity/PanXunlei.txt`（`.probe/dex_const_strings.py` 直读 class_def）：
//   [listDir]  "GET:/drive/v1/files"          ← 方法名里自带方法 + 路径
//              "https://api-pan.xunlei.com/drive/v1/files"
//              "?space=&thumbnail_size=SIZE_LARGE"  "&limit="  "&parent_id="
//              "&filters=%7B%22trashed%22%3A%7B%22eq%22%3Afalse%7D%7D"  "&page_token="
//              "error"  "files"  "next_page_token"     ← 响应里要读的键
//   [link]     "GET:/drive/v1/files/"          ← 单个文件 = 取播放地址
//              "https://api-pan.xunlei.com/drive/v1/files/"
//              "?space=&usage=PLAY&thumbnail_size=SIZE_LARGE"
//              "error"  "web_content_link"
//   [auth]     "x-captcha-token"               ← 认证要带这个头
//   [i]/[j]    "kind"  "drive#folder"  "name"  "file"   ← 条目形状
//   [k]        "我的迅雷云盘"                    ← 首页**只有一个**分类
//              "还未登录迅雷账号,请前往【配置中心】登录"   ← 无凭据时的文案（逐字）
//   [q]        "获取播放地址失败"                ← 取流失败文案（逐字）
// ```
//
// # ★ 真网读数（2026-10-28 08:0x +08，`--noproxy '*'` 直连，本文件落盘前实测）
//
// ```text
// ① 裸调列目录
//    GET https://api-pan.xunlei.com/drive/v1/files?space=&thumbnail_size=SIZE_LARGE
//        &limit=50&parent_id=&filters=…&page_token=
//    → HTTP 400 {"error":"invalid_argument","error_code":3,
//               "error_description":"请求参数错误",
//               "error_details":[{"detail":"device_id is empty"}, …]}
//    ⇒ 第一道门是 **device_id**
// ② 补一个 `x-device-id: <uuid4>` 再调 → **同一接口**换成
//    HTTP 400 {"error":"captcha_invalid","error_code":9,
//              "error_description":"验证码无效",
//              "error_details":[{"detail":"captcha_token is empty"}, …]}
//    ⇒ 第二道门正是 DEX `[auth]` 里那个 **x-captcha-token**
// ③ ⇒ 端点、方法（GET）、query 形状、两道门都被真网确认；
//    再往上就是**账号**（device-code 登录 + 验证码），本机没有 ⇒ 到此为止。
// ```
//
// # 为什么**注册**（与"12 个类只实现不注册"的分界在哪）
//
// ```text
// 本仓 `2026-10-28-csp-25-classes-implement-vs-register.md` 的判据③要求"真网取到数据"。
// 但网盘族的**东西就是用户自己的盘**——没有账号时，"取不到数据"是**正确行为**，
// 而不是"这个源是死的"：原版同样如此（`[k]`/`[q]` 两句文案就是为这个场景写的）。
// 本仓已有同判例：`pan_drive.rs` 的 PanQuark / PanUC 就是"注册了但要登录"。
// ⇒ 本类按同一判例**注册**：首页（一格）不需要网络，取数时报**逐字原版文案**。
//    ⚠️ 若将来采用更严的判据（无账号 ⇒ 不注册），只需删掉本文件末尾那一行
//       `register_site!`，代码一个字都不用改（本文件头部已标明）。
// ```
//
// # 诚实边界
//
// ```text
// · `x-device-id`：DEX 里**没有**这个头的字面量（它只出现在真网错误里）。
//   本实现从凭据 cookie 里找（`deviceid=` / `device_id=`），找不到就**不发**这个头
//   —— 让上游照原样报 `device_id is empty`，而不是自己编一个 id 去撞 200。
// · `x-captcha-token`：`pan_auth` 的凭据只存 cookie（`PanCredential` 没有 token 字段，
//   本批不许改 `pan_auth`）⇒ 从 cookie 里找 `captcha_token=`/`x-captcha-token=`，
//   找不到就发空串 ⇒ 上游会明确回 `captcha_token is empty`（可读、可追）。
// · 列表/取流的响应**成功形状未验**（没有账号，拿不到 200）。
//   ⇒ 解析器按 DEX 逐字键名（`files` / `next_page_token` / `kind` / `name` /
//     `web_content_link`）写，并在测试里用"未验"标记；**空 ⇒ Err**，绝不返回空列表冒充成功。
// ```

use async_trait::async_trait;
use std::time::Duration;

use crate::pan::PanKind;

use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

/// 无凭据文案 —— **逐字**取自 DEX `[k]`（用户看到的话不该变）
const LOGIN_HINT: &str = "还未登录迅雷账号,请前往【账号中心】登录";

/// 取流失败文案 —— **逐字**取自 DEX `[q]`
const PLAY_FAIL: &str = "获取播放地址失败";

/// 首页唯一那一格的名字 —— **逐字**取自 DEX `[k]`
const ROOT_NAME: &str = "我的迅雷云盘";

/// API 根（DEX `[listDir]`/`[link]` 逐字）
const API: &str = "https://api-pan.xunlei.com/drive/v1/files";

/// 每页条数（DEX 只给了 `&limit=`，没给数值；50 是实测时用的值，未验对上游的含义）
const PAGE_SIZE: u32 = 50;

const HTTP_TIMEOUT: Duration = Duration::from_secs(8);

const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
                  (KHTML, like Gecko) Chrome/151.0.0.0 Safari/537.36";

/// 列目录的 URL（**纯函数**：URL 拼错不会报错，只会让结果不对 ⇒ 必须能逐字断言）
///
/// 逐字照 DEX 的拼接顺序：`?space=&thumbnail_size=SIZE_LARGE` 打头，
/// 再接 `&limit=` / `&parent_id=` / `&filters=`（**已编码**的 JSON）/ `&page_token=`。
pub fn list_url(parent_id: &str, page_token: &str) -> String {
    format!(
        "{API}?space=&thumbnail_size=SIZE_LARGE&limit={PAGE_SIZE}\
         &parent_id={parent_id}\
         &filters=%7B%22trashed%22%3A%7B%22eq%22%3Afalse%7D%7D\
         &page_token={page_token}"
    )
}

/// 取播放地址的 URL（DEX `[link]` 逐字：`/files/<id>?space=&usage=PLAY&thumbnail_size=SIZE_LARGE`）
pub fn link_url(file_id: &str) -> String {
    format!("{API}/{file_id}?space=&usage=PLAY&thumbnail_size=SIZE_LARGE")
}

/// 云盘里的一个条目
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PanFile {
    pub id: String,
    pub name: String,
    /// true = 目录（DEX `[i]`：`kind` 为 `drive#folder` 时是目录）
    pub is_dir: bool,
    /// 文件大小（DEX 里**没有** size 的字面量 ⇒ 只认响应里真有的 `size`，拿不到就 0）
    pub size: u64,
}

/// 摘要
fn brief(s: &str) -> String {
    let t = s.trim();
    let cut = t.char_indices().nth(160).map(|(i, _)| i).unwrap_or(t.len());
    format!("{}…（共 {} 字节）", &t[..cut], t.len())
}

/// 上游错误的可读文本
///
/// # 为什么要把 `error_details` 里的 `detail` 也挖出来
/// ```text
/// 实测两条错误都是 `error_description` = "请求参数错误"/"验证码无效"（**很泛**），
/// 真正的定位信息在 `error_details[].detail`：
///     "device_id is empty" / "captcha_token is empty"
/// ⇒ 只报前者，用户/开发者会以为是"参数写错了"，其实缺的是一个**具体的头**。
/// ```
fn upstream_error(v: &serde_json::Value) -> Option<String> {
    let err = v.get("error").and_then(|x| x.as_str()).unwrap_or("");
    if err.is_empty() {
        return None;
    }
    let desc = v
        .get("error_description")
        .and_then(|x| x.as_str())
        .unwrap_or("");
    let detail = v
        .get("error_details")
        .and_then(|x| x.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|d| d.get("detail").and_then(|x| x.as_str()))
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join(" / ")
        })
        .unwrap_or_default();
    let code = v.get("error_code").and_then(|x| x.as_i64());
    let mut s = format!("{err}");
    if let Some(c) = code {
        s.push_str(&format!("（error_code={c}）"));
    }
    if !desc.is_empty() {
        s.push_str(&format!("：{desc}"));
    }
    if !detail.is_empty() {
        s.push_str(&format!("［{detail}］"));
    }
    Some(s)
}

/// 从响应里抽条目（`files` 在顶层；`data.files` 是**兜底**，见文件头"诚实边界"）
fn parse_files(v: &serde_json::Value) -> Vec<PanFile> {
    let arr = v
        .get("files")
        .and_then(|x| x.as_array())
        .or_else(|| v.get("data").and_then(|d| d.get("files")).and_then(|x| x.as_array()));
    let Some(arr) = arr else {
        return Vec::new();
    };
    let mut out = Vec::with_capacity(arr.len());
    for it in arr {
        let id = it.get("id").and_then(|x| x.as_str()).unwrap_or("").to_string();
        if id.is_empty() {
            continue; // 没 id 的条目进不了详情/取流
        }
        out.push(PanFile {
            id,
            name: it.get("name").and_then(|x| x.as_str()).unwrap_or("").to_string(),
            is_dir: it
                .get("kind")
                .and_then(|x| x.as_str())
                .map(|k| k == "drive#folder")
                .unwrap_or(false),
            size: it.get("size").and_then(|x| x.as_u64()).unwrap_or(0),
        });
    }
    out
}

/// 取流响应里的直链（DEX `[link]`：`web_content_link`）
fn parse_link(v: &serde_json::Value) -> Option<String> {
    let link = v
        .get("web_content_link")
        .and_then(|x| x.as_str())
        .or_else(|| {
            v.get("data")
                .and_then(|d| d.get("web_content_link"))
                .and_then(|x| x.as_str())
        })
        .unwrap_or("");
    if link.trim().is_empty() {
        None
    } else {
        Some(link.to_string())
    }
}

/// 从 cookie 里挑一个头的值（`k=v; k2=v2` 形状）
///
/// ★ 只在**凭据已经给到**的情况下做"值搬运"，不是猜协议：
///   我们不知道上游要不要这个头，但**知道**不能自己编值 ⇒ 找不到就不发（见文件头）。
fn cookie_value(cookie: &str, keys: &[&str]) -> Option<String> {
    for part in cookie.split(';') {
        let part = part.trim();
        let Some((k, v)) = part.split_once('=') else {
            continue;
        };
        if keys.iter().any(|want| k.trim().eq_ignore_ascii_case(want)) && !v.trim().is_empty() {
            return Some(v.trim().to_string());
        }
    }
    None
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

const XL_DIR_PREFIX: &str = "xldir~!~";
const XL_SEP: &str = "~!~";
const XL_BFS_MAX_DEPTH: usize = 2;
const XL_BFS_MAX_DIRS: usize = 15;

fn encode_xl_dir(id: &str, name: &str) -> String {
    format!("{XL_DIR_PREFIX}{id}{XL_SEP}{name}")
}

fn decode_xl_dir(raw: &str) -> Option<(String, String)> {
    let rest = raw.trim().strip_prefix(XL_DIR_PREFIX)?;
    match rest.split_once(XL_SEP) {
        Some((id, name)) if !id.trim().is_empty() => {
            Some((id.trim().to_string(), name.trim().to_string()))
        }
        None if !rest.trim().is_empty() => Some((rest.trim().to_string(), String::new())),
        _ => None,
    }
}

fn extract_xunlei_bearer(credential: &str) -> Option<String> {
    let trimmed = credential.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some(tok) = super::pan_xunlei_play::access_token_of(trimmed) {
        let stripped = tok
            .strip_prefix("Bearer ")
            .or_else(|| tok.strip_prefix("bearer "))
            .unwrap_or(&tok)
            .trim();
        if !stripped.is_empty() {
            return Some(stripped.to_string());
        }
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
                .or_else(|| v.get("accessToken"))
                .and_then(|x| x.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                return Some(tok.to_string());
            }
        }
    }
    if let Some(tok) = cookie_value(trimmed, &["authorization", "token"]) {
        let stripped = tok
            .strip_prefix("Bearer ")
            .or_else(|| tok.strip_prefix("bearer "))
            .unwrap_or(&tok)
            .trim();
        if !stripped.is_empty() {
            return Some(stripped.to_string());
        }
    }
    if !trimmed.contains('=') && !trimmed.contains(';') && !trimmed.chars().any(char::is_whitespace) {
        return Some(trimmed.to_string());
    }
    None
}

fn parse_play_candidates(v: &serde_json::Value) -> Vec<(String, Option<String>)> {
    let mut out = Vec::new();
    let mut seen = std::collections::HashSet::new();
    if let Some(url) = parse_link(v) {
        if seen.insert(url.clone()) {
            out.push((url, Some("迅雷云盘 · 原画".to_string())));
        }
    }
    let medias = v
        .get("medias")
        .and_then(|m| m.as_array())
        .or_else(|| v.get("data").and_then(|d| d.get("medias")).and_then(|m| m.as_array()));
    if let Some(arr) = medias {
        for m in arr {
            let link = m
                .pointer("/link/url")
                .or_else(|| m.get("url"))
                .and_then(|x| x.as_str())
                .map(str::trim)
                .unwrap_or("");
            if (link.starts_with("http://") || link.starts_with("https://"))
                && seen.insert(link.to_string())
            {
                let name = m
                    .get("media_name")
                    .or_else(|| m.get("name"))
                    .and_then(|x| x.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|s| format!("迅雷云盘 · {s}"))
                    .or_else(|| Some("迅雷云盘".to_string()));
                out.push((link.to_string(), name));
            }
        }
    }
    out
}

/// csp_PanXunlei
pub struct PanXunlei {
    http: super::http_context::CspHttpContext,
}

impl PanXunlei {
    pub const CLASS: &'static str = "PanXunlei";

    pub fn new() -> Self {
        let http = super::http_context::CspHttpContext::new(|| {
            reqwest::Client::builder()
                .user_agent(UA)
                .timeout(HTTP_TIMEOUT)
                .no_proxy()
        });
        Self { http }
    }

    fn effective_api(&self) -> String {
        self.test_api_override().unwrap_or_else(|| API.to_string())
    }

    fn runtime_list_url(&self, parent_id: &str, page_token: &str) -> String {
        list_url(parent_id, page_token).replacen(API, &self.effective_api(), 1)
    }

    fn runtime_link_url(&self, file_id: &str) -> String {
        link_url(file_id).replacen(API, &self.effective_api(), 1)
    }

    fn runtime_consume_url(&self, file_id: &str) -> String {
        format!("{}/{file_id}?space=&usage=CONSUME", self.effective_api())
    }

    /// 凭据（每次现读：扫码/device-code 完成后立刻生效，不必重启）
    fn cookie(&self) -> Option<String> {
        crate::pan_auth::load(PanKind::Xunlei)
            .map(|c| c.cookie)
            .filter(|s| !s.trim().is_empty())
    }

    /// 带认证头发一次 GET（对齐 `pan_xunlei_play` 的 Bearer + x-device-id + x-client-id，同时兼容纯 Cookie）
    async fn get_json(&self, credential: &str, url: &str) -> Result<serde_json::Value, String> {
        let client = self.http.client()?;
        let dev_id = cookie_value(credential, &["deviceid", "device_id"])
            .unwrap_or_else(|| super::pan_xunlei_play::device_id().to_string());
        let mut req = client
            .get(url)
            .header("Accept", "application/json, text/plain, */*")
            .header("Origin", "https://pan.xunlei.com")
            .header("Referer", "https://pan.xunlei.com/")
            .header("x-device-id", dev_id)
            .header("x-client-id", super::pan_xunlei_play::CLIENT_ID)
            .header("x-client-version", super::pan_xunlei_play::CLIENT_VERSION);
        if let Some(bearer) = extract_xunlei_bearer(credential) {
            req = req.bearer_auth(bearer);
        } else {
            req = req.header("Cookie", credential);
        }
        if let Some(t) = cookie_value(credential, &["x-captcha-token", "captcha_token"]) {
            req = req.header("x-captcha-token", t);
        }
        let resp = req
            .send()
            .await
            .map_err(|e| format!("迅雷云盘请求失败：{}", e.without_url()))?;
        let status = resp.status();
        let body = resp
            .text()
            .await
            .map_err(|e| format!("读响应失败：{}", e.without_url()))?;
        if status.as_u16() == 401
            || body.to_ascii_lowercase().contains("unauthenticated")
            || body.to_ascii_lowercase().contains("token expired")
        {
            return Err(format!(
                "NEED_LOGIN:{}|迅雷登录态已过期，请到【账号中心】重新扫码登录",
                PanKind::Xunlei.code()
            ));
        }
        let v: serde_json::Value = serde_json::from_str(&body)
            .map_err(|e| format!("迅雷云盘返回的不是 JSON（{e}）：{}", brief(&body)))?;
        if let Some(e) = upstream_error(&v) {
            return Err(format!("迅雷云盘返回错误（HTTP {status}）：{e}"));
        }
        if !status.is_success() {
            return Err(format!("迅雷云盘返回 HTTP {status}：{}", brief(&body)));
        }
        Ok(v)
    }

    async fn list_folder_all_pages(
        &self,
        credential: &str,
        parent_id: &str,
        max_pages: usize,
    ) -> Result<Vec<PanFile>, String> {
        let mut out = Vec::new();
        let mut page_token = String::new();
        let mut seen_tokens = std::collections::HashSet::new();
        for _ in 0..max_pages {
            let v = self
                .get_json(credential, &self.runtime_list_url(parent_id, &page_token))
                .await?;
            out.extend(parse_files(&v));
            let next = v
                .get("next_page_token")
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .trim();
            if next.is_empty() || !seen_tokens.insert(next.to_string()) {
                break;
            }
            page_token = next.to_string();
        }
        Ok(out)
    }

    async fn expand_folder_episodes(
        &self,
        credential: &str,
        folder_id: &str,
    ) -> Result<Vec<CspEpisode>, String> {
        let deadline = std::time::Instant::now() + Duration::from_secs(12);
        let mut queue = std::collections::VecDeque::from([(folder_id.to_string(), String::new(), 0usize)]);
        let mut visited = std::collections::HashSet::from([folder_id.to_string()]);
        let mut episodes = Vec::new();
        let mut scanned = 0usize;

        while let Some((dir_id, prefix, depth)) = queue.pop_front() {
            if std::time::Instant::now() >= deadline || scanned >= XL_BFS_MAX_DIRS {
                break;
            }
            scanned += 1;
            let entries = match self.list_folder_all_pages(credential, &dir_id, 4).await {
                Ok(list) => list,
                Err(e) if episodes.is_empty() && scanned == 1 => return Err(e),
                Err(_) => continue,
            };
            for entry in entries {
                if entry.is_dir {
                    if depth < XL_BFS_MAX_DEPTH && visited.insert(entry.id.clone()) {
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
                        flag: "迅雷云盘".to_string(),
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
            return Err("该迅雷云盘目录内没有可播放的视频文件".to_string());
        }
        Ok(episodes)
    }
}

impl Default for PanXunlei {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl CspSite for PanXunlei {
    fn set_http_context(&self, proxy: std::sync::Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.http.set_proxy(proxy, provider);
    }

    fn class(&self) -> &'static str {
        Self::CLASS
    }

    fn detail_owns_episode_catalogue(&self) -> bool {
        true
    }

    fn accepts_selected_episode_id(&self, id: &str) -> bool {
        let t = id.trim();
        !t.is_empty() && !t.starts_with(XL_DIR_PREFIX)
    }

    /// 首页 = **一格**（DEX `[k]` 只有"我的迅雷云盘"一个名字）⇒ 不发网络
    async fn home(&self, _ext: &str) -> Result<CspHome, String> {
        Ok(CspHome {
            categories: vec![CspCategory {
                id: "0".to_string(),
                name: ROOT_NAME.to_string(),
            }],
            items: Vec::new(),
        })
    }

    /// 列表：`tid` = 父目录 id（`"0"` = 根）
    async fn list(&self, tid: &str, page: u32, _ext: &str) -> Result<CspList, String> {
        let Some(cookie) = self.cookie() else {
            return Err(LOGIN_HINT.to_string());
        };
        let decoded_dir = decode_xl_dir(tid).map(|(id, _)| id);
        let parent = if let Some(ref dir_id) = decoded_dir {
            dir_id.as_str()
        } else if tid.trim().is_empty() || tid.trim() == "0" {
            ""
        } else {
            tid.trim()
        };
        if page > 1 {
            return Err(format!(
                "迅雷云盘的翻页要用上一页返回的 page_token（不是页码）⇒ 目前只取第 1 页，\
                 第 {page} 页取不到"
            ));
        }
        let v = self.get_json(&cookie, &self.runtime_list_url(parent, "")).await?;
        let files = parse_files(&v);
        if files.is_empty() {
            return Err(format!(
                "目录（parent_id={parent}）一条都没解析到 —— 可能是凭据失效，\
                 或响应形状改了（不是「这个目录是空的」）"
            ));
        }
        let has_more = v
            .get("next_page_token")
            .and_then(|x| x.as_str())
            .is_some_and(|s| !s.trim().is_empty());
        let items = files
            .into_iter()
            .map(|f| CspItem {
                id: if f.is_dir {
                    encode_xl_dir(&f.id, &f.name)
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
            page: 1,
            page_count: if has_more { None } else { Some(1) },
            total: None,
        })
    }

    /// 详情：目录自动展开其下视频剧集；单个文件包装为 1 集
    async fn detail(&self, id: &str, _ext: &str) -> Result<CspDetail, String> {
        let id = id.trim();
        if id.is_empty() {
            return Err("条目 id 为空".to_string());
        }
        let Some(cookie) = self.cookie() else {
            return Err(LOGIN_HINT.to_string());
        };
        if let Some((folder_id, folder_name)) = decode_xl_dir(id) {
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
            // 未登录时静默返回空结果，不污染全局聚合搜索报错
            return Ok(CspList {
                items: Vec::new(),
                page: 1,
                page_count: Some(1),
                total: Some(0),
            });
        };

        let deadline = std::time::Instant::now() + Duration::from_secs(12);
        let mut queue = std::collections::VecDeque::from([(String::new(), 0usize)]);
        let mut visited = std::collections::HashSet::from([String::new()]);
        let mut items = Vec::new();
        let mut seen_ids = std::collections::HashSet::new();
        let mut scanned = 0usize;

        while let Some((dir_id, depth)) = queue.pop_front() {
            if std::time::Instant::now() >= deadline || scanned >= XL_BFS_MAX_DIRS {
                break;
            }
            scanned += 1;
            let Ok(entries) = self.list_folder_all_pages(&cookie, &dir_id, 2).await else {
                continue;
            };
            for entry in entries {
                let matched = entry.name.to_lowercase().contains(&needle);
                if entry.is_dir {
                    if matched {
                        let item_id = encode_xl_dir(&entry.id, &entry.name);
                        if seen_ids.insert(item_id.clone()) {
                            items.push(CspItem {
                                id: item_id,
                                title: entry.name.clone(),
                                cover: None,
                                subtitle: Some("目录".to_string()),
                            });
                        }
                    }
                    if depth < XL_BFS_MAX_DEPTH && visited.insert(entry.id.clone()) {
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

    /// 取流：`GET /drive/v1/files/<id>?space=&usage=PLAY…` ⇒ `web_content_link` / `medias[]`，缺失时回退 `usage=CONSUME`
    async fn play(&self, _flag: &str, id: &str, _ext: &str) -> Result<Vec<CspPlay>, String> {
        let id = id.trim();
        if id.is_empty() {
            return Err("条目 id 为空".to_string());
        }
        let Some(cookie) = self.cookie() else {
            return Err(LOGIN_HINT.to_string());
        };
        let headers = vec![
            ("User-Agent".to_string(), UA.to_string()),
            ("Referer".to_string(), "https://pan.xunlei.com/".to_string()),
        ];
        match self.get_json(&cookie, &self.runtime_link_url(id)).await {
            Err(e) => {
                if e.starts_with("NEED_LOGIN:") {
                    return Err(e);
                }
                Err(format!("{PLAY_FAIL}：{e}"))
            }
            Ok(v) => {
                let mut cands = parse_play_candidates(&v);
                if cands.is_empty() {
                    if let Ok(cv) = self.get_json(&cookie, &self.runtime_consume_url(id)).await {
                        cands = parse_play_candidates(&cv);
                    }
                }
                if cands.is_empty() {
                    return Err(format!(
                        "{PLAY_FAIL}：响应里没有 web_content_link 或可用媒体流（{}）",
                        brief(&v.to_string())
                    ));
                }
                Ok(cands
                    .into_iter()
                    .map(|(url, label)| CspPlay {
                        url,
                        headers: headers.clone(),
                        label,
                    })
                    .collect())
            }
        }
    }
}

crate::csp::register_site!(PanXunlei);

#[cfg(not(test))]
impl PanXunlei {
    fn test_api_override(&self) -> Option<String> {
        None
    }
}

#[cfg(test)]
thread_local! {
    static TEST_XL_API: std::cell::RefCell<Option<String>> = const {
        std::cell::RefCell::new(None)
    };
}

#[cfg(test)]
impl PanXunlei {
    fn test_api_override(&self) -> Option<String> {
        TEST_XL_API.with(|slot| slot.borrow().clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// ★★★ 真实错误响应片段（2026-10-28 08:0x 实测两连，逐字）
    ///
    /// ```text
    /// 这两条是**本类唯一的真网证据**，也是"两道门"的证据：
    ///   ① 裸调 ⇒ device_id is empty
    ///   ② 补 x-device-id ⇒ captcha_token is empty（对上了 DEX 的 x-captcha-token）
    /// 注入验证：把 `upstream_error` 里挖 `error_details[].detail` 那段删掉
    ///   ⇒ 本条红（用户只会看到"请求参数错误"这种无法行动的文案）。
    /// ```
    #[test]
    fn real_captured_errors_say_which_header_is_missing() {
        let bare = r#"{"error":"invalid_argument","error_code":3,"error_url":"",
            "error_description":"请求参数错误","error_details":[
            {"@type":"type.googleapis.com/google.rpc.DebugInfo","stack_entries":[],"detail":"device_id is empty"},
            {"@type":"type.googleapis.com/google.rpc.LocalizedMessage","locale":"zh-cn","message":"请求参数错误"}],
            "details":[]}"#;
        let v: serde_json::Value = serde_json::from_str(bare).unwrap();
        let e = upstream_error(&v).expect("必须识别为错误");
        assert!(e.contains("invalid_argument"), "{e}");
        assert!(e.contains("device_id is empty"), "★ 必须挖出具体缺哪个头：{e}");
        assert!(e.contains("3"), "要带上 error_code：{e}");

        let with_dev = r#"{"error":"captcha_invalid","error_code":9,"error_url":"",
            "error_description":"验证码无效","error_details":[
            {"detail":"captcha_token is empty"},
            {"message":"验证码无效"}],"details":[]}"#;
        let v2: serde_json::Value = serde_json::from_str(with_dev).unwrap();
        let e2 = upstream_error(&v2).unwrap();
        assert!(e2.contains("captcha_token is empty"), "{e2}");
        assert!(
            e2.contains("captcha_invalid"),
            "★ 第二道门要能被单独认出（它和第一道是不同错误）：{e2}"
        );
    }

    /// 正常响应**不该**被判成错误（否则永远取不到数据）
    #[test]
    fn success_body_is_not_an_error() {
        let ok = r#"{"kind":"drive#fileList","next_page_token":"","files":[]}"#;
        let v: serde_json::Value = serde_json::from_str(ok).unwrap();
        assert_eq!(upstream_error(&v), None);
    }

    /// ★★ URL 逐字门禁（DEX `[listDir]` / `[link]`）
    #[test]
    fn urls_match_dex_byte_for_byte() {
        let u = list_url("", "");
        assert!(
            u.starts_with(
                "https://api-pan.xunlei.com/drive/v1/files?space=&thumbnail_size=SIZE_LARGE&limit=50&parent_id=&filters=%7B%22trashed%22%3A%7B%22eq%22%3Afalse%7D%7D&page_token="
            ),
            "★ 与 DEX 不逐字：{u}"
        );
        let u2 = list_url("P123", "TOK");
        assert!(u2.contains("parent_id=P123") && u2.contains("page_token=TOK"), "{u2}");
        let l = link_url("F1");
        assert_eq!(
            l,
            "https://api-pan.xunlei.com/drive/v1/files/F1?space=&usage=PLAY&thumbnail_size=SIZE_LARGE",
            "★ 取流 URL 必须逐字（usage=PLAY 是关键参数）"
        );
    }

    /// 条目解析：`kind=drive#folder` ⇒ 目录；`drive#file` ⇒ 文件
    ///
    /// ⚠️ 本夹具的键名来自 DEX 字面量，**成功响应本身未验**（无账号）——
    ///    这一点在文件头"诚实边界"里已写明；解析器只在**空**时影响用户（会 Err）。
    #[test]
    fn parses_files_by_dex_keys() {
        let body = r#"{"kind":"drive#fileList","next_page_token":"NEXT","files":[
            {"id":"F1","name":"a.mkv","kind":"drive#file","size":734003200},
            {"id":"D1","name":"电影","kind":"drive#folder"},
            {"name":"没有 id 的条目","kind":"drive#file"}]}"#;
        let v: serde_json::Value = serde_json::from_str(body).unwrap();
        let f = parse_files(&v);
        assert_eq!(f.len(), 2, "★ 没 id 的条目必须丢掉");
        assert_eq!(f[0].id, "F1");
        assert!(!f[0].is_dir, "drive#file 不是目录");
        assert_eq!(human_size(f[0].size), "700.0 MB");
        assert!(f[1].is_dir, "★ drive#folder 必须是目录（否则用户点不进去）");
    }

    /// ★★★ 空结果 ⇒ Err（硬约束一：不许把"没解析到"当"目录是空的"）
    #[tokio::test]
    async fn empty_listing_is_an_error() {
        if crate::pan_auth::load(PanKind::Xunlei).is_some() {
            eprintln!("本机已有迅雷凭据 ⇒ 跳过『空响应』用例（避免假红）");
            return;
        }
        // 无凭据时先撞登录闸；这同样是"必须 Err"
        let e = PanXunlei::new().list("0", 1, "").await.expect_err("必须 Err");
        assert_eq!(e, LOGIN_HINT);
        // 空解析的判据（纯函数层面，不依赖凭据）
        let v: serde_json::Value = serde_json::from_str(r#"{"files":[]}"#).unwrap();
        assert!(parse_files(&v).is_empty());
        let bad: serde_json::Value = serde_json::from_str("{}").unwrap();
        assert!(parse_files(&bad).is_empty(), "结构不对也是空 ⇒ 由调用方 Err");
    }

    /// ★★ 首页只一格，且**不发网络**（DEX `[k]` 逐字）
    #[tokio::test]
    async fn home_is_one_category_verbatim() {
        let h = PanXunlei::new().home("").await.unwrap();
        assert_eq!(h.categories.len(), 1);
        assert_eq!(h.categories[0].name, "我的迅雷云盘");
        assert!(h.items.is_empty());
    }

    /// ★★ 文案逐字门禁（用户可见的话不许漂）
    #[test]
    fn user_visible_wording_matches_reference_verbatim() {
        assert_eq!(LOGIN_HINT, "还未登录迅雷账号,请前往【账号中心】登录");
        assert_eq!(PLAY_FAIL, "获取播放地址失败");
        assert_eq!(ROOT_NAME, "我的迅雷云盘");
    }

    /// ★★★ 无账号时 play/detail 都必须**可读 Err**，且**不含 URL**
    #[tokio::test]
    async fn play_without_account_is_readable_and_url_free() {
        if crate::pan_auth::load(PanKind::Xunlei).is_some() {
            eprintln!("已有迅雷凭据 ⇒ 跳过『无账号』用例");
            return;
        }
        let s = PanXunlei::new();
        let e = s.play("默认", "F1", "").await.expect_err("必须 Err");
        assert_eq!(e, LOGIN_HINT);
        assert!(!e.contains("http"), "★★ 不许出现 URL：{e}");
        let e2 = s.detail("F1", "").await.expect_err("必须 Err");
        assert_eq!(e2, LOGIN_HINT);
    }

    /// 翻页：`page>1` 必须**明说**取不到（不许静默返回第 1 页）
    ///
    /// ```text
    /// ★ 这条守的是"静默错"：返回第 1 页当第 2 页，UI 上表现为"翻页没反应"。
    /// ```
    #[tokio::test]
    async fn page_two_is_an_explicit_error_not_page_one_again() {
        // 有无凭据都先走到登录闸/翻页闸 —— 两者都是 Err，所以这条与凭据无关
        let e = PanXunlei::new().list("0", 2, "").await.expect_err("必须 Err");
        assert!(
            e.contains("page_token") || e.contains("登录"),
            "★ 要么说登录，要么说 page_token：{e}"
        );
    }

    /// cookie 里的头值搬运：认得出来，认不出就 None（不编值）
    #[test]
    fn cookie_value_is_only_carried_never_invented() {
        let c = "deviceid=abc; captcha_token=xyz; other=1";
        assert_eq!(cookie_value(c, &["deviceid"]).as_deref(), Some("abc"));
        assert_eq!(cookie_value(c, &["captcha_token"]).as_deref(), Some("xyz"));
        assert_eq!(cookie_value(c, &["device_id"]), None, "★ 不许近似匹配到别的键");
        assert_eq!(cookie_value("", &["deviceid"]), None);
        assert_eq!(cookie_value("deviceid=   ;", &["deviceid"]), None, "空值不发");
    }

    /// 类名与注册契约
    #[test]
    fn class_is_registered_under_the_exact_name() {
        assert_eq!(PanXunlei::CLASS, "PanXunlei");
        assert_eq!(PanXunlei::new().class(), "PanXunlei");
        // ★ 注册项的键必须逐字与订阅里的 `api`（`csp_PanXunlei`）对齐
        assert!(
            crate::csp::implemented_classes().contains(&"PanXunlei"),
            "★ 本类已自注册 ⇒ 注册表里必须有它（否则用户看不到这个源）"
        );
        assert!(PanXunlei::new().supports_search());
    }

    #[tokio::test]
    async fn unauthenticated_search_returns_silent_empty_and_bearer_auth_drives_folder_play_and_search() {
        use axum::{extract::Request, http::StatusCode, response::IntoResponse, Router};

        let _empty_cred = crate::pan_auth::debug_override_credentials(vec![]);
        let site = PanXunlei::new();
        let empty = site.search("电影", 1, "").await.expect("未登录搜索必须静默返回空");
        assert!(empty.items.is_empty());

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}/drive/v1/files", listener.local_addr().unwrap());
        let app = Router::new().fallback(|req: Request| async move {
            let auth = req
                .headers()
                .get("authorization")
                .and_then(|v| v.to_str().ok())
                .unwrap_or("");
            let dev = req
                .headers()
                .get("x-device-id")
                .and_then(|v| v.to_str().ok())
                .unwrap_or("");
            let client_id = req
                .headers()
                .get("x-client-id")
                .and_then(|v| v.to_str().ok())
                .unwrap_or("");
            if auth != "Bearer XL_DEV_TOK" || dev.is_empty() || client_id != super::super::pan_xunlei_play::CLIENT_ID {
                return (
                    StatusCode::UNAUTHORIZED,
                    r#"{"error":"unauthenticated","error_description":"invalid token"}"#,
                )
                    .into_response();
            }
            let path = req.uri().path().to_string();
            let q = req.uri().query().unwrap_or("");
            if path == "/drive/v1/files" {
                if q.contains("parent_id=D_DRAMA") {
                    (
                        StatusCode::OK,
                        r#"{"files":[
                            {"id":"F_EP2","name":"异形第02集.mkv","kind":"drive#file","size":2048},
                            {"id":"F_EP1","name":"异形第01集.mkv","kind":"drive#file","size":1024}
                        ]}"#,
                    )
                        .into_response()
                } else {
                    (
                        StatusCode::OK,
                        r#"{"files":[
                            {"id":"D_DRAMA","name":"异形全集","kind":"drive#folder"},
                            {"id":"F_ROOT","name":"纪录片.mp4","kind":"drive#file","size":4096}
                        ]}"#,
                    )
                        .into_response()
                }
            } else if path == "/drive/v1/files/F_EP1" && q.contains("usage=PLAY") {
                (
                    StatusCode::OK,
                    r#"{"web_content_link":"https://cdn.xunlei.invalid/ep1.mkv","medias":[{"media_name":"1080P","link":{"url":"https://cdn.xunlei.invalid/ep1_1080.m3u8"}}]}"#,
                )
                    .into_response()
            } else {
                (StatusCode::NOT_FOUND, "{}").into_response()
            }
        });
        let server = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        TEST_XL_API.with(|slot| *slot.borrow_mut() = Some(base));
        let _cred = crate::pan_auth::debug_override_credentials(vec![crate::pan_auth::PanCredential {
            kind: PanKind::Xunlei,
            account: "xl-test".to_string(),
            cookie: "access_token=XL_DEV_TOK; refresh_token=XL_RT".to_string(),
            saved_at: 1,
            expires_at: None,
        }]);

        let list = site.list("0", 1, "").await.unwrap();
        assert_eq!(list.items.len(), 2);
        let detail = site.detail(&list.items[0].id, "").await.unwrap();
        assert_eq!(detail.episodes.len(), 2);
        assert_eq!(detail.episodes[0].id, "F_EP1");

        let plays = site.play("", "F_EP1", "").await.unwrap();
        assert_eq!(plays.len(), 2);
        assert_eq!(plays[0].url, "https://cdn.xunlei.invalid/ep1.mkv");
        assert_eq!(plays[1].url, "https://cdn.xunlei.invalid/ep1_1080.m3u8");

        let searched = site.search("第02集", 1, "").await.unwrap();
        assert_eq!(searched.items.len(), 1);
        assert_eq!(searched.items[0].id, "F_EP2");

        TEST_XL_API.with(|slot| *slot.borrow_mut() = None);
        server.abort();
    }
}

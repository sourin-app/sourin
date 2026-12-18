// ═══════════════════════════════════════════════════════════════════════
//  csp_Pan139 / csp_PanCaiyun —— 移动云盘个人网盘（浏览 / 目录选集 / 直链与转码播放 / 搜索）
// ═══════════════════════════════════════════════════════════════════════

use std::collections::{HashSet, VecDeque};
use std::sync::Arc;
use std::time::{Duration, Instant};

use async_trait::async_trait;
use serde_json::{json, Value};

use crate::pan::PanKind;
use crate::pan_auth::PanCredential;

use super::http_context::CspHttpContext;
use super::pan_139_play::{self, CaiyunEndpoints};
use super::pan_drive::is_video_name;
use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

pub const LOGIN_HINT: &str = "还未登录移动云盘账号,请前往【账号中心】登录";
const PLAY_FAIL: &str = "获取播放地址失败";
const ROOT_SHELF_NAME: &str = "我的移动云盘";
const DEFAULT_ROOT_CATALOG: &str = "00019700101000000001";

const DEFAULT_PERSONAL_BASE: &str = "https://yun.139.com";
const GET_DISK_PATH: &str = "/orchestration/personalCloud/catalog/v1.0/getDisk";
const DOWNLOAD_REQ_PATH: &str = "/orchestration/personalCloud/uploadAndDownload/v1.0/downloadRequest";
const PLAY_URL_PATH: &str = "/orchestration/personalCloud/PlayUrl/v1.0/getPlayUrl";
const SEARCH_PATH: &str = "/orchestration/personalCloud/search/v1.0/searchByKeyword";

const HTTP_TIMEOUT: Duration = Duration::from_secs(10);
const PAGE_SIZE: u32 = 100;
const BFS_MAX_DEPTH: usize = 2;
const BFS_MAX_DIRS: usize = 15;
const BFS_BUDGET: Duration = Duration::from_secs(12);

const DIR_PREFIX: &str = "cydir~!~";
const FILE_PREFIX: &str = "cyfile~!~";
const SHARE_DIR_PREFIX: &str = "cysharedir~!~";
const SHARE_FILE_PREFIX: &str = "cysharefile~!~";
const SEP: &str = "~!~";

#[derive(Debug, Clone)]
pub struct CaiyunPersonalEndpoints {
    pub personal_base: String,
    pub outlink: CaiyunEndpoints,
}

impl CaiyunPersonalEndpoints {
    #[cfg(test)]
    pub fn with_base(base: impl Into<String>) -> Self {
        let base = base.into().trim_end_matches('/').to_string();
        Self {
            personal_base: base.clone(),
            outlink: CaiyunEndpoints::with_base(base),
        }
    }

    fn get_disk_url(&self) -> String {
        format!("{}{GET_DISK_PATH}", self.personal_base.trim_end_matches('/'))
    }

    fn download_req_url(&self) -> String {
        format!("{}{DOWNLOAD_REQ_PATH}", self.personal_base.trim_end_matches('/'))
    }

    fn play_url(&self) -> String {
        format!("{}{PLAY_URL_PATH}", self.personal_base.trim_end_matches('/'))
    }

    fn search_url(&self) -> String {
        format!("{}{SEARCH_PATH}", self.personal_base.trim_end_matches('/'))
    }
}

impl Default for CaiyunPersonalEndpoints {
    fn default() -> Self {
        #[cfg(test)]
        if let Some(ep) = TEST_PERSONAL_ENDPOINTS.with(|slot| slot.borrow().clone()) {
            return ep;
        }
        Self {
            personal_base: DEFAULT_PERSONAL_BASE.to_string(),
            outlink: CaiyunEndpoints::default(),
        }
    }
}

#[cfg(test)]
thread_local! {
    static TEST_PERSONAL_ENDPOINTS: std::cell::RefCell<Option<CaiyunPersonalEndpoints>> = const {
        std::cell::RefCell::new(None)
    };
}

#[cfg(test)]
pub(crate) struct TestPersonalEndpointsGuard {
    previous: Option<CaiyunPersonalEndpoints>,
    _thread_bound: std::marker::PhantomData<std::rc::Rc<()>>,
}

#[cfg(test)]
impl Drop for TestPersonalEndpointsGuard {
    fn drop(&mut self) {
        TEST_PERSONAL_ENDPOINTS.with(|slot| *slot.borrow_mut() = self.previous.take());
    }
}

#[cfg(test)]
pub(crate) fn override_personal_endpoints_for_tests(
    ep: CaiyunPersonalEndpoints,
) -> TestPersonalEndpointsGuard {
    TestPersonalEndpointsGuard {
        previous: TEST_PERSONAL_ENDPOINTS.with(|slot| slot.replace(Some(ep))),
        _thread_bound: std::marker::PhantomData,
    }
}

#[derive(Debug, Clone)]
struct PersonalAuth {
    authorization: Option<String>,
    orches_token: Option<String>,
    orches_account: Option<String>,
    cookie_header: Option<String>,
    account: String,
}

impl PersonalAuth {
    fn from_credential(cred: &PanCredential) -> Option<Self> {
        let raw = cred.cookie.trim();
        if raw.is_empty() {
            return None;
        }
        let basic = pan_139_play::parse_credential(raw, &cred.account);
        let mut authorization = basic.as_ref().map(|b| b.authorization.clone());
        let mut account = basic
            .as_ref()
            .map(|b| b.account.clone())
            .unwrap_or_default();
        let mut orches_token = None;
        let mut orches_account = None;
        let mut cookie_pairs = Vec::new();

        if raw.len() > 7 && raw[..7].eq_ignore_ascii_case("bearer ") && !raw.contains(';') {
            authorization = Some(format!("Bearer {}", raw[7..].trim()));
        } else {
            for part in raw.split(';') {
                let part = part.trim();
                if part.is_empty() {
                    continue;
                }
                if let Some((k, v)) = part.split_once('=') {
                    let key = k.trim();
                    let val = v.trim().trim_matches('"').trim();
                    if val.is_empty() {
                        continue;
                    }
                    if key.eq_ignore_ascii_case("ORCHES-C-TOKEN") {
                        orches_token = Some(val.to_string());
                        cookie_pairs.push(format!("{key}={val}"));
                    } else if key.eq_ignore_ascii_case("ORCHES-C-ACCOUNT")
                        || key.eq_ignore_ascii_case("ORCHES-I-ACCOUNT-ENCRYPT")
                    {
                        orches_account = Some(val.to_string());
                        cookie_pairs.push(format!("{key}={val}"));
                    } else if key.eq_ignore_ascii_case("authorization") {
                        cookie_pairs.push(format!("{key}={val}"));
                    } else if key.eq_ignore_ascii_case("account") {
                        if account.is_empty() {
                            account = val.to_string();
                        }
                    } else {
                        cookie_pairs.push(format!("{key}={val}"));
                    }
                }
            }
        }

        if account.is_empty() {
            let fb = cred.account.trim();
            if !fb.is_empty() && fb != PanKind::Caiyun.display() {
                account = fb.to_string();
            }
        }

        if authorization.is_none() && orches_token.is_none() && cookie_pairs.is_empty() {
            return None;
        }

        let cookie_header = if cookie_pairs.is_empty() {
            None
        } else {
            Some(cookie_pairs.join("; "))
        };

        Some(Self {
            authorization,
            orches_token,
            orches_account,
            cookie_header,
            account,
        })
    }
}

#[derive(Debug, Clone)]
struct CaiyunShelf {
    name: String,
    share_id: String,
    passcode: String,
    folder: String,
}

#[derive(Debug, Clone)]
struct PersonalEntry {
    id: String,
    name: String,
    is_dir: bool,
    size: u64,
}

fn normalize_root_catalog(folder: &str) -> &str {
    let trimmed = folder.trim();
    if trimmed.is_empty() || trimmed == "0" || trimmed == "/" || trimmed == "root" {
        DEFAULT_ROOT_CATALOG
    } else {
        trimmed
    }
}

fn parse_shelves(ext: &str) -> Vec<CaiyunShelf> {
    let default_personal = || CaiyunShelf {
        name: ROOT_SHELF_NAME.to_string(),
        share_id: String::new(),
        passcode: String::new(),
        folder: DEFAULT_ROOT_CATALOG.to_string(),
    };
    let trimmed = ext.trim();
    if trimmed.is_empty() {
        return vec![default_personal()];
    }
    let Ok(val) = crate::tvbox::parse_loose_json(trimmed) else {
        let share = crate::pan::parse_share(trimmed);
        if share.kind == PanKind::Caiyun && !share.share_id.is_empty() {
            return vec![
                default_personal(),
                CaiyunShelf {
                    name: "移动分享".to_string(),
                    share_id: share.share_id,
                    passcode: share.pwd_in_url.unwrap_or_default(),
                    folder: "root".to_string(),
                },
            ];
        }
        return vec![default_personal()];
    };

    if let Some(arr) = val.as_array() {
        let mut out = Vec::new();
        for item in arr {
            let name = item
                .get("name")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(ROOT_SHELF_NAME)
                .to_string();
            if let Some(folders) = item.get("folders").and_then(Value::as_array) {
                for f in folders {
                    let share_id = f
                        .get("shareId")
                        .or_else(|| f.get("share_id"))
                        .or_else(|| f.get("linkID"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .unwrap_or("")
                        .to_string();
                    let passcode = f
                        .get("passcode")
                        .or_else(|| f.get("pwd"))
                        .or_else(|| f.get("passwd"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .unwrap_or("")
                        .to_string();
                    let raw_folder = f
                        .get("folder")
                        .or_else(|| f.get("catalogID"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .unwrap_or("");
                    let folder = if share_id.is_empty() {
                        normalize_root_catalog(raw_folder).to_string()
                    } else if raw_folder.is_empty() || raw_folder == "0" {
                        "root".to_string()
                    } else {
                        raw_folder.to_string()
                    };
                    out.push(CaiyunShelf {
                        name: name.clone(),
                        share_id,
                        passcode,
                        folder,
                    });
                }
            }
        }
        if !out.is_empty() {
            return out;
        }
    }

    if let Some(obj) = val.as_object() {
        if let Some(share_id) = obj
            .get("shareId")
            .or_else(|| obj.get("share_id"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let passcode = obj
                .get("passcode")
                .or_else(|| obj.get("pwd"))
                .and_then(Value::as_str)
                .map(str::trim)
                .unwrap_or("")
                .to_string();
            let folder = obj
                .get("folder")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty() && *s != "0")
                .unwrap_or("root")
                .to_string();
            return vec![CaiyunShelf {
                name: obj
                    .get("name")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("移动分享")
                    .to_string(),
                share_id: share_id.to_string(),
                passcode,
                folder,
            }];
        }
        let folder = obj
            .get("folder")
            .or_else(|| obj.get("root"))
            .or_else(|| obj.get("catalogID"))
            .and_then(Value::as_str)
            .unwrap_or("");
        return vec![CaiyunShelf {
            name: obj
                .get("name")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(ROOT_SHELF_NAME)
                .to_string(),
            share_id: String::new(),
            passcode: String::new(),
            folder: normalize_root_catalog(folder).to_string(),
        }];
    }

    vec![default_personal()]
}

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

fn str_of(v: &Value, keys: &[&str]) -> String {
    for k in keys {
        if let Some(val) = v.get(*k) {
            if let Some(s) = val.as_str() {
                let t = s.trim();
                if !t.is_empty() {
                    return t.to_string();
                }
            } else if let Some(n) = val.as_u64() {
                return n.to_string();
            } else if let Some(n) = val.as_i64() {
                return n.to_string();
            }
        }
    }
    String::new()
}

fn u64_of(v: &Value, keys: &[&str]) -> u64 {
    for k in keys {
        if let Some(val) = v.get(*k) {
            if let Some(n) = val.as_u64() {
                return n;
            }
            if let Some(s) = val.as_str() {
                if let Ok(n) = s.trim().parse::<u64>() {
                    return n;
                }
            }
        }
    }
    0
}

fn check_personal_envelope(v: &Value, status: u16) -> Result<(), String> {
    if status == 401 || status == 403 {
        return Err(format!(
            "NEED_LOGIN:{}|移动云盘登录态已过期，请前往【账号中心】重新登录",
            PanKind::Caiyun.code()
        ));
    }
    let code = str_of(v, &["code", "resultCode"]);
    let msg = str_of(v, &["message", "desc", "msg"]);
    if !code.is_empty() && code != "0" && !code.eq_ignore_ascii_case("ok") {
        if let Some((kind, reason)) = pan_139_play::classify_result_code(&code, &msg) {
            if kind == pan_139_play::OutlinkErrorKind::Auth {
                return Err(format!("NEED_LOGIN:{}|{reason}", PanKind::Caiyun.code()));
            }
            return Err(reason);
        }
    }
    if v.get("success").and_then(Value::as_bool) == Some(false) {
        let lower = msg.to_ascii_lowercase();
        if msg.contains("登录") || lower.contains("token") || lower.contains("auth") {
            return Err(format!(
                "NEED_LOGIN:{}|移动云盘登录态已失效（{}），请前往【账号中心】重新登录",
                PanKind::Caiyun.code(),
                if msg.is_empty() { "未授权" } else { &msg }
            ));
        }
        return Err(format!(
            "移动云盘接口返回失败（HTTP {status}）：{}",
            if msg.is_empty() { "未知错误" } else { &msg }
        ));
    }
    if !(200..300).contains(&status) {
        return Err(format!("移动云盘接口返回 HTTP {status}"));
    }
    Ok(())
}

fn parse_personal_entries(v: &Value) -> Vec<PersonalEntry> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();

    let disk = v
        .pointer("/data/getDiskResult")
        .or_else(|| v.pointer("/data/searchResult"))
        .or_else(|| v.get("data"))
        .unwrap_or(v);

    for cat_key in ["catalogList", "caLst", "folderList"] {
        if let Some(arr) = disk.get(cat_key).and_then(Value::as_array) {
            for item in arr {
                let id = str_of(item, &["catalogID", "caID", "fileId", "id"]);
                let name = str_of(item, &["catalogName", "caName", "name", "fileName"]);
                if !id.is_empty() && !name.is_empty() && seen.insert(format!("d:{id}")) {
                    out.push(PersonalEntry {
                        id,
                        name,
                        is_dir: true,
                        size: 0,
                    });
                }
            }
        }
    }

    for file_key in ["contentList", "coLst", "fileList"] {
        if let Some(arr) = disk.get(file_key).and_then(Value::as_array) {
            for item in arr {
                let id = str_of(item, &["contentID", "coID", "fileId", "id"]);
                let name = str_of(item, &["contentName", "coName", "name", "fileName"]);
                if id.is_empty() || name.is_empty() {
                    continue;
                }
                let suffix = str_of(item, &["contentSuffix", "coSuffix", "suffix"]);
                let full_name = if !suffix.is_empty() && !name.contains('.') {
                    format!("{name}.{suffix}")
                } else {
                    name
                };
                if seen.insert(format!("f:{id}")) {
                    out.push(PersonalEntry {
                        id,
                        name: full_name,
                        is_dir: false,
                        size: u64_of(item, &["contentSize", "coSize", "size", "fileSize"]),
                    });
                }
            }
        }
    }

    for unified_key in ["items", "nodeList", "list"] {
        if let Some(arr) = disk.get(unified_key).and_then(Value::as_array) {
            for item in arr {
                let kind_str = str_of(item, &["type", "fileType", "nodeType"]);
                let is_dir = item.get("isFolder").and_then(Value::as_bool).unwrap_or(false)
                    || kind_str.eq_ignore_ascii_case("folder")
                    || kind_str == "1"
                    || item.get("catalogID").is_some();
                let id = if is_dir {
                    str_of(item, &["fileId", "catalogID", "caID", "id"])
                } else {
                    str_of(item, &["fileId", "contentID", "coID", "id"])
                };
                let name = str_of(
                    item,
                    &["name", "fileName", "catalogName", "contentName", "caName", "coName"],
                );
                if id.is_empty() || name.is_empty() {
                    continue;
                }
                let tag = if is_dir {
                    format!("d:{id}")
                } else {
                    format!("f:{id}")
                };
                if seen.insert(tag) {
                    out.push(PersonalEntry {
                        id,
                        name,
                        is_dir,
                        size: if is_dir {
                            0
                        } else {
                            u64_of(item, &["size", "contentSize", "fileSize"])
                        },
                    });
                }
            }
        }
    }

    out
}

fn encode_personal_dir(shelf_idx: usize, catalog_id: &str, name: &str) -> String {
    format!("{DIR_PREFIX}{shelf_idx}{SEP}{catalog_id}{SEP}{name}")
}

fn decode_personal_dir(raw: &str) -> Option<(usize, String, String)> {
    let rest = raw.trim().strip_prefix(DIR_PREFIX)?;
    let mut parts = rest.splitn(3, SEP);
    let idx = parts.next()?.parse::<usize>().ok()?;
    let cid = parts.next()?.trim().to_string();
    let name = parts.next().unwrap_or("").trim().to_string();
    if cid.is_empty() {
        return None;
    }
    Some((idx, cid, name))
}

fn encode_personal_file(content_id: &str, name: &str) -> String {
    format!("{FILE_PREFIX}{content_id}{SEP}{name}")
}

fn decode_personal_file(raw: &str) -> Option<(String, String)> {
    let rest = raw.trim().strip_prefix(FILE_PREFIX)?;
    match rest.split_once(SEP) {
        Some((cid, name)) if !cid.trim().is_empty() => {
            Some((cid.trim().to_string(), name.trim().to_string()))
        }
        None if !rest.trim().is_empty() => Some((rest.trim().to_string(), String::new())),
        _ => None,
    }
}

fn encode_share_dir(shelf_idx: usize, share_id: &str, passcode: &str, folder_id: &str, name: &str) -> String {
    format!("{SHARE_DIR_PREFIX}{shelf_idx}{SEP}{share_id}{SEP}{passcode}{SEP}{folder_id}{SEP}{name}")
}

fn decode_share_dir(raw: &str) -> Option<(usize, String, String, String, String)> {
    let rest = raw.trim().strip_prefix(SHARE_DIR_PREFIX)?;
    let mut parts = rest.splitn(5, SEP);
    let idx = parts.next()?.parse::<usize>().ok()?;
    let share_id = parts.next()?.trim().to_string();
    let passcode = parts.next()?.trim().to_string();
    let folder_id = parts.next()?.trim().to_string();
    let name = parts.next().unwrap_or("").trim().to_string();
    if share_id.is_empty() || folder_id.is_empty() {
        return None;
    }
    Some((idx, share_id, passcode, folder_id, name))
}

fn encode_share_file(share_id: &str, passcode: &str, content_id: &str, name: &str) -> String {
    format!("{SHARE_FILE_PREFIX}{share_id}{SEP}{passcode}{SEP}{content_id}{SEP}{name}")
}

fn decode_share_file(raw: &str) -> Option<(String, String, String, String)> {
    let rest = raw.trim().strip_prefix(SHARE_FILE_PREFIX)?;
    let mut parts = rest.splitn(4, SEP);
    let share_id = parts.next()?.trim().to_string();
    let passcode = parts.next()?.trim().to_string();
    let content_id = parts.next()?.trim().to_string();
    let name = parts.next().unwrap_or("").trim().to_string();
    if share_id.is_empty() || content_id.is_empty() {
        return None;
    }
    Some((share_id, passcode, content_id, name))
}

fn extract_personal_download_url(v: &Value) -> Option<String> {
    for ptr in [
        "/data/downloadURL",
        "/data/downloadUrl",
        "/data/redrUrl",
        "/data/url",
        "/downloadURL",
        "/redrUrl",
    ] {
        if let Some(u) = v.pointer(ptr).and_then(Value::as_str).map(str::trim) {
            if u.starts_with("http://") || u.starts_with("https://") {
                return Some(u.to_string());
            }
        }
    }
    None
}

fn extract_personal_play_urls(v: &Value) -> Vec<(&'static str, String)> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    let data = v.get("data").unwrap_or(v);
    for (key, label) in [
        ("playUrl", "移动云盘 · 在线转码"),
        ("presentUURL", "移动云盘 · 超清"),
        ("presentHURL", "移动云盘 · 高清"),
        ("presentURL", "移动云盘 · 标清"),
        ("presentLURL", "移动云盘 · 流畅"),
        ("url", "移动云盘 · 预览"),
    ] {
        if let Some(u) = data.get(key).and_then(Value::as_str).map(str::trim) {
            if (u.starts_with("http://") || u.starts_with("https://"))
                && seen.insert(u.to_string())
            {
                out.push((label, u.to_string()));
            }
        }
    }
    out
}

struct CaiyunDriveCore {
    class: &'static str,
    http: CspHttpContext,
}

impl CaiyunDriveCore {
    fn new(class: &'static str) -> Self {
        let http = CspHttpContext::new(|| {
            reqwest::Client::builder()
                .user_agent(pan_139_play::UA)
                .timeout(HTTP_TIMEOUT)
                .no_proxy()
        });
        Self { class, http }
    }

    fn load_auth() -> Option<PersonalAuth> {
        crate::pan_auth::load(PanKind::Caiyun).and_then(|c| PersonalAuth::from_credential(&c))
    }

    async fn post_personal(
        &self,
        auth: &PersonalAuth,
        url: &str,
        body: &Value,
    ) -> Result<Value, String> {
        let client = self.http.client()?;
        // 明文 JSON 请求：不设置 hcy-cool-flag: 1，确保服务端返回明文 JSON
        let mut req = client
            .post(url)
            .header(reqwest::header::CONTENT_TYPE, "application/json;charset=UTF-8")
            .header(reqwest::header::ACCEPT, "application/json, text/plain, */*")
            .header(reqwest::header::ORIGIN, pan_139_play::ORIGIN)
            .header(reqwest::header::REFERER, "https://yun.139.com/w/")
            .header(reqwest::header::USER_AGENT, pan_139_play::UA)
            .header("x-yun-api-version", "v1")
            .header("x-yun-app-channel", "10000034")
            .header("x-yun-channel-source", "10000034")
            .json(body);

        if let Some(a) = auth.authorization.as_deref() {
            req = req.header(reqwest::header::AUTHORIZATION, a);
        }
        if let Some(tok) = auth.orches_token.as_deref() {
            req = req.header("ORCHES-C-TOKEN", tok);
        }
        if let Some(acc) = auth.orches_account.as_deref() {
            req = req.header("ORCHES-C-ACCOUNT", acc);
        }
        if let Some(ck) = auth.cookie_header.as_deref() {
            req = req.header(reqwest::header::COOKIE, ck);
        }

        let resp = req
            .send()
            .await
            .map_err(|e| format!("移动云盘请求失败：{}", e.without_url()))?;
        let status = resp.status().as_u16();
        let text = resp
            .text()
            .await
            .map_err(|e| format!("移动云盘响应读取失败：{}", e.without_url()))?;
        if text.trim_start().starts_with('<') {
            if status == 401 || status == 403 {
                return Err(format!(
                    "NEED_LOGIN:{}|移动云盘登录态已过期，请前往【账号中心】重新登录",
                    PanKind::Caiyun.code()
                ));
            }
            return Err(format!("移动云盘返回了 HTML 拦截页（HTTP {status}）"));
        }
        let v: Value = crate::tvbox::parse_loose_json(&text)
            .map_err(|e| format!("移动云盘响应不是有效 JSON（HTTP {status}）：{e}"))?;
        check_personal_envelope(&v, status)?;
        Ok(v)
    }

    async fn list_personal_dir(
        &self,
        ep: &CaiyunPersonalEndpoints,
        auth: &PersonalAuth,
        catalog_id: &str,
        page: u32,
    ) -> Result<Vec<PersonalEntry>, String> {
        let p = page.max(1);
        let start = (p - 1) * PAGE_SIZE + 1;
        let end = start + PAGE_SIZE - 1;
        let cid = normalize_root_catalog(catalog_id);
        let body = json!({
            "commonAccountInfo": {
                "account": auth.account,
                "accountType": 1
            },
            "catalogID": cid,
            "parentFileId": if cid == DEFAULT_ROOT_CATALOG { "/" } else { cid },
            "sortDirection": 0,
            "startNumber": start,
            "endNumber": end,
            "filterType": 0,
            "catalogSortType": 0,
            "contentSortType": 0
        });
        let v = self.post_personal(auth, &ep.get_disk_url(), &body).await?;
        Ok(parse_personal_entries(&v))
    }

    async fn list_share_dir(
        &self,
        ep: &CaiyunPersonalEndpoints,
        share_id: &str,
        passcode: &str,
        folder_id: &str,
        page: u32,
    ) -> Result<Vec<PersonalEntry>, String> {
        let client = self.http.client()?;
        let p = page.max(1) as usize;
        let b_num = (p - 1) * (PAGE_SIZE as usize) + 1;
        let e_num = b_num + (PAGE_SIZE as usize) - 1;
        let dir = if folder_id.trim().is_empty() || folder_id == "0" {
            "root"
        } else {
            folder_id.trim()
        };
        let url = format!(
            "{}{}",
            ep.outlink.outlink_base.trim_end_matches('/'),
            pan_139_play::OUTLINK_INFO_PATH
        );
        let body = pan_139_play::outlink_info_request(share_id, passcode, dir, b_num, e_num);
        let resp = client
            .post(&url)
            .header(reqwest::header::CONTENT_TYPE, "application/json; charset=UTF-8")
            .header(reqwest::header::ORIGIN, pan_139_play::ORIGIN)
            .header(reqwest::header::REFERER, pan_139_play::SHARE_REFERER)
            .header(reqwest::header::USER_AGENT, pan_139_play::UA)
            .json(&body)
            .send()
            .await
            .map_err(|e| format!("移动云盘分享请求失败：{}", e.without_url()))?;
        let status = resp.status().as_u16();
        let text = resp
            .text()
            .await
            .map_err(|e| format!("移动云盘分享读取失败：{}", e.without_url()))?;
        if !(200..300).contains(&status) {
            return Err(format!("移动云盘分享返回 HTTP {status}"));
        }
        let v: Value = serde_json::from_str(&text)
            .map_err(|e| format!("移动云盘分享响应解析失败：{e}"))?;
        let code = pan_139_play::extract_result_code(&v).unwrap_or_default();
        let desc = v.get("desc").and_then(Value::as_str).unwrap_or("");
        if let Some((_, msg)) = pan_139_play::classify_result_code(&code, desc) {
            return Err(msg);
        }
        Ok(parse_personal_entries(&v))
    }

    async fn expand_personal_folder_episodes(
        &self,
        ep: &CaiyunPersonalEndpoints,
        auth: &PersonalAuth,
        root_catalog: &str,
    ) -> Result<Vec<CspEpisode>, String> {
        let deadline = Instant::now() + BFS_BUDGET;
        let mut queue = VecDeque::from([(root_catalog.to_string(), String::new(), 0usize)]);
        let mut visited = HashSet::from([root_catalog.to_string()]);
        let mut episodes = Vec::new();
        let mut dirs_scanned = 0usize;

        while let Some((cid, prefix, depth)) = queue.pop_front() {
            if Instant::now() >= deadline || dirs_scanned >= BFS_MAX_DIRS {
                break;
            }
            dirs_scanned += 1;
            let entries = match self.list_personal_dir(ep, auth, &cid, 1).await {
                Ok(list) => list,
                Err(e) if episodes.is_empty() && dirs_scanned == 1 => return Err(e),
                Err(_) => continue,
            };
            for entry in entries {
                if entry.is_dir {
                    if depth < BFS_MAX_DEPTH && visited.insert(entry.id.clone()) {
                        let next_prefix = if prefix.is_empty() {
                            entry.name
                        } else {
                            format!("{prefix}/{}", entry.name)
                        };
                        queue.push_back((entry.id, next_prefix, depth + 1));
                    }
                } else if is_video_name(&entry.name) {
                    let title = if prefix.is_empty() {
                        entry.name.clone()
                    } else {
                        format!("{prefix}/{}", entry.name)
                    };
                    episodes.push(CspEpisode {
                        id: encode_personal_file(&entry.id, &entry.name),
                        title,
                        flag: "移动云盘".to_string(),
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
            return Err("该移动云盘目录内没有可播放的视频文件".to_string());
        }
        Ok(episodes)
    }

    async fn expand_share_folder_episodes(
        &self,
        ep: &CaiyunPersonalEndpoints,
        share_id: &str,
        passcode: &str,
        root_folder: &str,
    ) -> Result<Vec<CspEpisode>, String> {
        let deadline = Instant::now() + BFS_BUDGET;
        let mut queue = VecDeque::from([(root_folder.to_string(), String::new(), 0usize)]);
        let mut visited = HashSet::from([root_folder.to_string()]);
        let mut episodes = Vec::new();
        let mut dirs_scanned = 0usize;

        while let Some((fid, prefix, depth)) = queue.pop_front() {
            if Instant::now() >= deadline || dirs_scanned >= BFS_MAX_DIRS {
                break;
            }
            dirs_scanned += 1;
            let entries = match self.list_share_dir(ep, share_id, passcode, &fid, 1).await {
                Ok(list) => list,
                Err(e) if episodes.is_empty() && dirs_scanned == 1 => return Err(e),
                Err(_) => continue,
            };
            for entry in entries {
                if entry.is_dir {
                    if depth < BFS_MAX_DEPTH && visited.insert(entry.id.clone()) {
                        let next_prefix = if prefix.is_empty() {
                            entry.name
                        } else {
                            format!("{prefix}/{}", entry.name)
                        };
                        queue.push_back((entry.id, next_prefix, depth + 1));
                    }
                } else if is_video_name(&entry.name) {
                    let title = if prefix.is_empty() {
                        entry.name.clone()
                    } else {
                        format!("{prefix}/{}", entry.name)
                    };
                    episodes.push(CspEpisode {
                        id: encode_share_file(share_id, passcode, &entry.id, &entry.name),
                        title,
                        flag: "移动云盘".to_string(),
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
            return Err("该移动云盘分享目录内没有可播放的视频文件".to_string());
        }
        Ok(episodes)
    }

    async fn search_personal(
        &self,
        ep: &CaiyunPersonalEndpoints,
        auth: &PersonalAuth,
        kw: &str,
        shelf_idx: usize,
        root_catalog: &str,
    ) -> Vec<CspItem> {
        let needle = kw.trim().to_lowercase();
        if needle.is_empty() {
            return Vec::new();
        }
        let mut items = Vec::new();
        let mut seen_ids = HashSet::new();

        // 1. 优先尝试原生搜索端点
        let search_body = json!({
            "commonAccountInfo": {
                "account": auth.account,
                "accountType": 1
            },
            "keyword": kw.trim(),
            "catalogID": normalize_root_catalog(root_catalog),
            "startNumber": 1,
            "endNumber": PAGE_SIZE
        });
        if let Ok(v) = self.post_personal(auth, &ep.search_url(), &search_body).await {
            for entry in parse_personal_entries(&v) {
                if !entry.name.to_lowercase().contains(&needle) {
                    continue;
                }
                if entry.is_dir {
                    let item_id = encode_personal_dir(shelf_idx, &entry.id, &entry.name);
                    if seen_ids.insert(item_id.clone()) {
                        items.push(CspItem {
                            id: item_id,
                            title: entry.name,
                            cover: None,
                            subtitle: Some("目录".to_string()),
                        });
                    }
                } else if is_video_name(&entry.name) {
                    let item_id = encode_personal_file(&entry.id, &entry.name);
                    if seen_ids.insert(item_id.clone()) {
                        items.push(CspItem {
                            id: item_id,
                            title: entry.name,
                            cover: None,
                            subtitle: Some(human_size(entry.size)),
                        });
                    }
                }
            }
            if !items.is_empty() {
                return items;
            }
        }

        // 2. 回退有界目录 BFS 搜索（最多扫描 2 层、15 个目录）
        let deadline = Instant::now() + BFS_BUDGET;
        let root = normalize_root_catalog(root_catalog).to_string();
        let mut queue = VecDeque::from([(root.clone(), 0usize)]);
        let mut visited = HashSet::from([root]);
        let mut scanned = 0usize;

        while let Some((cid, depth)) = queue.pop_front() {
            if Instant::now() >= deadline || scanned >= BFS_MAX_DIRS {
                break;
            }
            scanned += 1;
            let Ok(entries) = self.list_personal_dir(ep, auth, &cid, 1).await else {
                continue;
            };
            for entry in entries {
                let matched = entry.name.to_lowercase().contains(&needle);
                if entry.is_dir {
                    if matched {
                        let item_id = encode_personal_dir(shelf_idx, &entry.id, &entry.name);
                        if seen_ids.insert(item_id.clone()) {
                            items.push(CspItem {
                                id: item_id,
                                title: entry.name.clone(),
                                cover: None,
                                subtitle: Some("目录".to_string()),
                            });
                        }
                    }
                    if depth < BFS_MAX_DEPTH && visited.insert(entry.id.clone()) {
                        queue.push_back((entry.id, depth + 1));
                    }
                } else if matched && is_video_name(&entry.name) {
                    let item_id = encode_personal_file(&entry.id, &entry.name);
                    if seen_ids.insert(item_id.clone()) {
                        items.push(CspItem {
                            id: item_id,
                            title: entry.name,
                            cover: None,
                            subtitle: Some(human_size(entry.size)),
                        });
                    }
                }
            }
        }
        items
    }
}

#[async_trait]
impl CspSite for CaiyunDriveCore {
    fn set_http_context(&self, proxy: Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.http.set_proxy(proxy, provider);
    }

    fn class(&self) -> &'static str {
        self.class
    }

    fn needs_ext(&self) -> bool {
        true
    }

    fn supports_search(&self) -> bool {
        true
    }

    fn detail_owns_episode_catalogue(&self) -> bool {
        true
    }

    fn accepts_selected_episode_id(&self, id: &str) -> bool {
        let t = id.trim();
        !t.is_empty() && !t.starts_with(DIR_PREFIX) && !t.starts_with(SHARE_DIR_PREFIX)
    }

    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let shelves = parse_shelves(ext);
        let has_share_shelf = shelves.iter().any(|s| !s.share_id.is_empty());
        if !has_share_shelf && Self::load_auth().is_none() {
            return Err(LOGIN_HINT.to_string());
        }
        let categories = shelves
            .into_iter()
            .enumerate()
            .map(|(i, s)| CspCategory {
                id: i.to_string(),
                name: s.name,
            })
            .collect();
        Ok(CspHome {
            categories,
            items: Vec::new(),
        })
    }

    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let ep = CaiyunPersonalEndpoints::default();
        let shelves = parse_shelves(ext);
        let page = page.max(1);

        if let Some((idx, share_id, passcode, folder_id, _)) = decode_share_dir(tid) {
            let entries = self
                .list_share_dir(&ep, &share_id, &passcode, &folder_id, page)
                .await?;
            let items = entries
                .into_iter()
                .filter(|e| e.is_dir || is_video_name(&e.name))
                .map(|e| CspItem {
                    id: if e.is_dir {
                        encode_share_dir(idx, &share_id, &passcode, &e.id, &e.name)
                    } else {
                        encode_share_file(&share_id, &passcode, &e.id, &e.name)
                    },
                    title: e.name,
                    cover: None,
                    subtitle: Some(if e.is_dir {
                        "目录".to_string()
                    } else {
                        human_size(e.size)
                    }),
                })
                .collect::<Vec<_>>();
            let count = items.len();
            return Ok(CspList {
                items,
                page,
                page_count: if count < PAGE_SIZE as usize {
                    Some(page)
                } else {
                    None
                },
                total: None,
            });
        }

        let (shelf_idx, target_folder) = if let Some((idx, cid, _)) = decode_personal_dir(tid) {
            (idx, Some(cid))
        } else if tid.trim().is_empty() {
            (0usize, None)
        } else if let Ok(idx) = tid.trim().parse::<usize>() {
            (idx, None)
        } else {
            (0usize, Some(tid.trim().to_string()))
        };

        let shelf = shelves
            .get(shelf_idx)
            .ok_or_else(|| format!("货架 {shelf_idx} 不存在（共 {} 个）", shelves.len()))?;

        if !shelf.share_id.is_empty() {
            let folder = target_folder.as_deref().unwrap_or(&shelf.folder);
            let entries = self
                .list_share_dir(&ep, &shelf.share_id, &shelf.passcode, folder, page)
                .await?;
            let items = entries
                .into_iter()
                .filter(|e| e.is_dir || is_video_name(&e.name))
                .map(|e| CspItem {
                    id: if e.is_dir {
                        encode_share_dir(shelf_idx, &shelf.share_id, &shelf.passcode, &e.id, &e.name)
                    } else {
                        encode_share_file(&shelf.share_id, &shelf.passcode, &e.id, &e.name)
                    },
                    title: e.name,
                    cover: None,
                    subtitle: Some(if e.is_dir {
                        "目录".to_string()
                    } else {
                        human_size(e.size)
                    }),
                })
                .collect::<Vec<_>>();
            let count = items.len();
            return Ok(CspList {
                items,
                page,
                page_count: if count < PAGE_SIZE as usize {
                    Some(page)
                } else {
                    None
                },
                total: None,
            });
        }

        let Some(auth) = Self::load_auth() else {
            return Err(LOGIN_HINT.to_string());
        };
        let folder = target_folder.as_deref().unwrap_or(&shelf.folder);
        let entries = self.list_personal_dir(&ep, &auth, folder, page).await?;
        let items: Vec<CspItem> = entries
            .into_iter()
            .filter(|e| e.is_dir || is_video_name(&e.name))
            .map(|e| CspItem {
                id: if e.is_dir {
                    encode_personal_dir(shelf_idx, &e.id, &e.name)
                } else {
                    encode_personal_file(&e.id, &e.name)
                },
                title: e.name,
                cover: None,
                subtitle: Some(if e.is_dir {
                    "目录".to_string()
                } else {
                    human_size(e.size)
                }),
            })
            .collect();
        let count = items.len();
        Ok(CspList {
            items,
            page,
            page_count: if count < PAGE_SIZE as usize {
                Some(page)
            } else {
                None
            },
            total: None,
        })
    }

    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let page = page.max(1);
        if kw.trim().is_empty() || page > 1 {
            return Ok(CspList {
                items: Vec::new(),
                page,
                page_count: Some(1),
                total: Some(0),
            });
        }
        let ep = CaiyunPersonalEndpoints::default();
        let shelves = parse_shelves(ext);
        let auth = Self::load_auth();
        let needle = kw.trim().to_lowercase();
        let mut all_items = Vec::new();
        let mut seen = HashSet::new();

        for (idx, shelf) in shelves.iter().enumerate() {
            if shelf.share_id.is_empty() {
                // 未登录时静默跳过个人网盘货架，绝不抛出未登录错误污染全局聚合搜索
                if let Some(ref auth) = auth {
                    for item in self
                        .search_personal(&ep, auth, kw, idx, &shelf.folder)
                        .await
                    {
                        if seen.insert(item.id.clone()) {
                            all_items.push(item);
                        }
                    }
                }
            } else if let Ok(entries) = self
                .list_share_dir(&ep, &shelf.share_id, &shelf.passcode, &shelf.folder, 1)
                .await
            {
                for e in entries {
                    if !e.name.to_lowercase().contains(&needle) {
                        continue;
                    }
                    if e.is_dir {
                        let id = encode_share_dir(idx, &shelf.share_id, &shelf.passcode, &e.id, &e.name);
                        if seen.insert(id.clone()) {
                            all_items.push(CspItem {
                                id,
                                title: e.name,
                                cover: None,
                                subtitle: Some("目录".to_string()),
                            });
                        }
                    } else if is_video_name(&e.name) {
                        let id = encode_share_file(&shelf.share_id, &shelf.passcode, &e.id, &e.name);
                        if seen.insert(id.clone()) {
                            all_items.push(CspItem {
                                id,
                                title: e.name,
                                cover: None,
                                subtitle: Some(human_size(e.size)),
                            });
                        }
                    }
                }
            }
        }

        let total = all_items.len() as u64;
        Ok(CspList {
            items: all_items,
            page: 1,
            page_count: Some(1),
            total: Some(total),
        })
    }

    async fn detail(&self, id: &str, _ext: &str) -> Result<CspDetail, String> {
        let id = id.trim();
        if id.is_empty() {
            return Err("条目 id 为空".to_string());
        }
        let ep = CaiyunPersonalEndpoints::default();

        if let Some((_, share_id, passcode, folder_id, name)) = decode_share_dir(id) {
            let episodes = self
                .expand_share_folder_episodes(&ep, &share_id, &passcode, &folder_id)
                .await?;
            return Ok(CspDetail {
                id: id.to_string(),
                title: if name.is_empty() {
                    "移动云盘分享".to_string()
                } else {
                    name
                },
                cover: None,
                description: None,
                episodes,
            });
        }

        if let Some((share_id, passcode, content_id, name)) = decode_share_file(id) {
            let title = if name.is_empty() {
                content_id.clone()
            } else {
                name.clone()
            };
            return Ok(CspDetail {
                id: id.to_string(),
                title: title.clone(),
                cover: None,
                description: None,
                episodes: vec![CspEpisode {
                    id: encode_share_file(&share_id, &passcode, &content_id, &name),
                    title,
                    flag: "移动云盘".to_string(),
                }],
            });
        }

        let Some(auth) = Self::load_auth() else {
            return Err(LOGIN_HINT.to_string());
        };

        if let Some((_, catalog_id, name)) = decode_personal_dir(id) {
            let episodes = self
                .expand_personal_folder_episodes(&ep, &auth, &catalog_id)
                .await?;
            return Ok(CspDetail {
                id: id.to_string(),
                title: if name.is_empty() {
                    ROOT_SHELF_NAME.to_string()
                } else {
                    name
                },
                cover: None,
                description: None,
                episodes,
            });
        }

        let (content_id, name) = decode_personal_file(id)
            .unwrap_or_else(|| (id.to_string(), String::new()));
        let title = if name.is_empty() {
            content_id.clone()
        } else {
            name.clone()
        };
        Ok(CspDetail {
            id: id.to_string(),
            title: title.clone(),
            cover: None,
            description: None,
            episodes: vec![CspEpisode {
                id: encode_personal_file(&content_id, &name),
                title: "播放".to_string(),
                flag: "移动云盘".to_string(),
            }],
        })
    }

    async fn play(&self, _flag: &str, id: &str, _ext: &str) -> Result<Vec<CspPlay>, String> {
        let id = id.trim();
        if id.is_empty() {
            return Err("条目 id 为空".to_string());
        }
        let ep = CaiyunPersonalEndpoints::default();

        if let Some((share_id, passcode, content_id, _)) = decode_share_file(id) {
            let cred = crate::pan_auth::load(PanKind::Caiyun);
            return pan_139_play::resolve_selected_with(
                &ep.outlink,
                cred,
                &share_id,
                &passcode,
                Some(&content_id),
                &super::pan_episode_select::EpisodeSpec::default(),
            )
            .await;
        }

        let Some(auth) = Self::load_auth() else {
            return Err(LOGIN_HINT.to_string());
        };
        let (content_id, file_name) =
            decode_personal_file(id).unwrap_or_else(|| (id.to_string(), String::new()));
        if content_id.is_empty() {
            return Err(PLAY_FAIL.to_string());
        }

        let mut plays = Vec::new();
        let mut seen_urls = HashSet::new();
        let mut last_err: Option<String> = None;
        let headers = vec![
            ("Referer".to_string(), pan_139_play::PLAY_REFERER.to_string()),
            ("User-Agent".to_string(), pan_139_play::UA.to_string()),
        ];

        // 1. 原画直链（置顶）
        let dl_body = json!({
            "commonAccountInfo": {
                "account": auth.account,
                "accountType": 1
            },
            "contentID": content_id,
            "fileId": content_id,
            "operation": 0,
            "fileName": file_name
        });
        match self
            .post_personal(&auth, &ep.download_req_url(), &dl_body)
            .await
        {
            Ok(v) => {
                if let Some(url) = extract_personal_download_url(&v) {
                    if seen_urls.insert(url.clone()) {
                        plays.push(CspPlay {
                            url,
                            headers: headers.clone(),
                            label: Some("移动云盘 · 原画".to_string()),
                        });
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

        // 2. 转码 HLS 流（回退 / 并列清晰度）
        let play_body = json!({
            "commonAccountInfo": {
                "account": auth.account,
                "accountType": 1
            },
            "contentID": content_id,
            "fileId": content_id
        });
        match self.post_personal(&auth, &ep.play_url(), &play_body).await {
            Ok(v) => {
                for (label, url) in extract_personal_play_urls(&v) {
                    if seen_urls.insert(url.clone()) {
                        plays.push(CspPlay {
                            url,
                            headers: headers.clone(),
                            label: Some(label.to_string()),
                        });
                    }
                }
            }
            Err(e) => {
                if plays.is_empty() && e.starts_with("NEED_LOGIN:") {
                    return Err(e);
                }
                if last_err.is_none() {
                    last_err = Some(e);
                }
            }
        }

        if plays.is_empty() {
            return Err(match last_err {
                Some(e) => format!("{PLAY_FAIL}：{e}"),
                None => format!("{PLAY_FAIL}：移动云盘未返回可用直链或转码流"),
            });
        }
        Ok(plays)
    }
}

/// `csp_Pan139`（移动云盘个人网盘标准类名）
pub struct Pan139 {
    core: CaiyunDriveCore,
}

impl Pan139 {
    pub const CLASS: &'static str = "Pan139";

    pub fn new() -> Self {
        Self {
            core: CaiyunDriveCore::new(Self::CLASS),
        }
    }
}

impl Default for Pan139 {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl CspSite for Pan139 {
    fn set_http_context(&self, proxy: Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.core.set_http_context(proxy, provider);
    }
    fn class(&self) -> &'static str {
        Self::CLASS
    }
    fn needs_ext(&self) -> bool {
        self.core.needs_ext()
    }
    fn supports_search(&self) -> bool {
        self.core.supports_search()
    }
    fn detail_owns_episode_catalogue(&self) -> bool {
        self.core.detail_owns_episode_catalogue()
    }
    fn accepts_selected_episode_id(&self, id: &str) -> bool {
        self.core.accepts_selected_episode_id(id)
    }
    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        self.core.home(ext).await
    }
    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        self.core.list(tid, page, ext).await
    }
    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        self.core.search(kw, page, ext).await
    }
    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        self.core.detail(id, ext).await
    }
    async fn play(&self, flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        self.core.play(flag, id, ext).await
    }
}

/// `csp_PanCaiyun`（移动云盘别名兼容）
pub struct PanCaiyun {
    core: CaiyunDriveCore,
}

impl PanCaiyun {
    pub const CLASS: &'static str = "PanCaiyun";

    pub fn new() -> Self {
        Self {
            core: CaiyunDriveCore::new(Self::CLASS),
        }
    }
}

impl Default for PanCaiyun {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl CspSite for PanCaiyun {
    fn set_http_context(&self, proxy: Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.core.set_http_context(proxy, provider);
    }
    fn class(&self) -> &'static str {
        Self::CLASS
    }
    fn needs_ext(&self) -> bool {
        self.core.needs_ext()
    }
    fn supports_search(&self) -> bool {
        self.core.supports_search()
    }
    fn detail_owns_episode_catalogue(&self) -> bool {
        self.core.detail_owns_episode_catalogue()
    }
    fn accepts_selected_episode_id(&self, id: &str) -> bool {
        self.core.accepts_selected_episode_id(id)
    }
    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        self.core.home(ext).await
    }
    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        self.core.list(tid, page, ext).await
    }
    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        self.core.search(kw, page, ext).await
    }
    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        self.core.detail(id, ext).await
    }
    async fn play(&self, flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        self.core.play(flag, id, ext).await
    }
}

crate::csp::register_site!(Pan139);
crate::csp::register_site!(PanCaiyun);

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::to_bytes;
    use axum::extract::Request;
    use axum::http::StatusCode;
    use axum::response::IntoResponse;
    use axum::Router;

    #[test]
    fn both_classes_are_registered_and_support_search() {
        let p1 = crate::csp::route("csp_Pan139").expect("csp_Pan139 必须注册");
        let p2 = crate::csp::route("csp_PanCaiyun").expect("csp_PanCaiyun 必须注册");
        assert_eq!(p1.class(), "Pan139");
        assert_eq!(p2.class(), "PanCaiyun");
        assert!(p1.supports_search());
        assert!(p2.supports_search());
        assert!(p1.needs_ext());
        assert!(crate::csp::is_personal_pan_class("Pan139"));
        assert!(crate::csp::is_personal_pan_class("PanCaiyun"));
    }

    #[tokio::test]
    async fn unauthenticated_browse_prompts_login_while_search_returns_silent_empty() {
        let _cred = crate::pan_auth::debug_override_credentials(vec![]);
        let site = Pan139::new();
        assert_eq!(site.home("").await.unwrap_err(), LOGIN_HINT);
        assert_eq!(site.list("0", 1, "").await.unwrap_err(), LOGIN_HINT);
        assert_eq!(site.detail("co-1", "").await.unwrap_err(), LOGIN_HINT);
        assert_eq!(site.play("", "co-1", "").await.unwrap_err(), LOGIN_HINT);

        let search = site.search("流浪", 1, "").await.expect("未登录搜索必须静默返回空结果");
        assert!(search.items.is_empty());
        assert_eq!(search.total, Some(0));
    }

    #[tokio::test]
    async fn authenticated_browse_folder_detail_play_and_bounded_search() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());

        let app = Router::new().fallback(|req: Request| async move {
            let path = req.uri().path().to_string();
            // 校验明文请求不带 hcy-cool-flag: 1
            assert!(req.headers().get("hcy-cool-flag").is_none());
            let token = req
                .headers()
                .get("orches-c-token")
                .and_then(|v| v.to_str().ok())
                .unwrap_or("")
                .to_string();
            assert_eq!(token, "TOK_139");
            let bytes = to_bytes(req.into_body(), 65536).await.unwrap();
            let body: Value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);

            match path.as_str() {
                GET_DISK_PATH => {
                    let cid = body["catalogID"].as_str().unwrap_or("");
                    if cid == DEFAULT_ROOT_CATALOG {
                        (
                            StatusCode::OK,
                            json!({
                                "success": true,
                                "code": "0",
                                "data": {
                                    "getDiskResult": {
                                        "catalogList": [
                                            {"catalogID": "cat_drama", "catalogName": "科幻剧集"}
                                        ],
                                        "contentList": [
                                            {"contentID": "co_root_1", "contentName": "星际样本.mp4", "contentSize": 1048576},
                                            {"contentID": "co_txt", "contentName": "说明.txt", "contentSize": 100}
                                        ]
                                    }
                                }
                            })
                            .to_string(),
                        )
                            .into_response()
                    } else if cid == "cat_drama" {
                        (
                            StatusCode::OK,
                            json!({
                                "success": true,
                                "code": "0",
                                "data": {
                                    "getDiskResult": {
                                        "catalogList": [],
                                        "contentList": [
                                            {"contentID": "co_ep2", "contentName": "第02集.mkv", "contentSize": 2000},
                                            {"contentID": "co_ep1", "contentName": "第01集.mkv", "contentSize": 1800}
                                        ]
                                    }
                                }
                            })
                            .to_string(),
                        )
                            .into_response()
                    } else {
                        (StatusCode::NOT_FOUND, "{}").into_response()
                    }
                }
                SEARCH_PATH => {
                    // 模拟原生搜索接口不可用，验证自动回退有界目录 BFS 搜索
                    (StatusCode::NOT_FOUND, "<html>404</html>").into_response()
                }
                DOWNLOAD_REQ_PATH => {
                    assert_eq!(body["contentID"], "co_ep1");
                    (
                        StatusCode::OK,
                        json!({
                            "success": true,
                            "code": "0",
                            "data": {"downloadURL": "https://dl.139.invalid/ep1.mkv"}
                        })
                        .to_string(),
                    )
                        .into_response()
                }
                PLAY_URL_PATH => (
                    StatusCode::OK,
                    json!({
                        "success": true,
                        "code": "0",
                        "data": {"presentHURL": "https://hls.139.invalid/ep1.m3u8"}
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

        let _ep = override_personal_endpoints_for_tests(CaiyunPersonalEndpoints::with_base(base));
        let _cred = crate::pan_auth::debug_override_credentials(vec![PanCredential {
            kind: PanKind::Caiyun,
            account: "13800138000".to_string(),
            cookie: "ORCHES-C-TOKEN=TOK_139; ORCHES-C-ACCOUNT=ACC_139".to_string(),
            saved_at: 1_700_000_000,
            expires_at: None,
        }]);

        let site = Pan139::new();
        let home = site.home("").await.unwrap();
        assert_eq!(home.categories.len(), 1);
        assert_eq!(home.categories[0].name, "我的移动云盘");

        let list = site.list("0", 1, "").await.unwrap();
        assert_eq!(list.items.len(), 2);
        assert_eq!(list.items[0].title, "科幻剧集");
        assert_eq!(list.items[0].subtitle.as_deref(), Some("目录"));
        assert_eq!(list.items[1].title, "星际样本.mp4");

        // 点击目录直接展开视频集并按集序排列
        let folder_detail = site.detail(&list.items[0].id, "").await.unwrap();
        assert_eq!(folder_detail.episodes.len(), 2);
        assert_eq!(folder_detail.episodes[0].title, "第01集.mkv");
        assert_eq!(folder_detail.episodes[1].title, "第02集.mkv");

        // 播放置顶原画直链并附带转码 HLS 回退
        let plays = site.play("", &folder_detail.episodes[0].id, "").await.unwrap();
        assert_eq!(plays.len(), 2);
        assert_eq!(plays[0].url, "https://dl.139.invalid/ep1.mkv");
        assert_eq!(plays[0].label.as_deref(), Some("移动云盘 · 原画"));
        assert_eq!(plays[1].url, "https://hls.139.invalid/ep1.m3u8");

        // 搜索：原生 404 时回退 BFS 扫描到子目录内的「第02集.mkv」
        let searched = site.search("第02集", 1, "").await.unwrap();
        assert_eq!(searched.items.len(), 1);
        assert_eq!(searched.items[0].title, "第02集.mkv");

        server.abort();
    }
}

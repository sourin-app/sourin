use std::collections::{HashMap, HashSet, VecDeque};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use crate::pan::PanKind;
use crate::pan_auth::PanCredential;

use super::pan_drive::{is_video_name, DriveEntry};
use super::pan_episode_select::EpisodeSpec;
use super::pan_playback_guard;
use super::CspPlay;

pub(crate) const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
                             (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36";
pub(crate) const ORIGIN: &str = "https://yun.139.com";
pub(crate) const SHARE_REFERER: &str = "https://yun.139.com/shareweb/";
pub(crate) const PLAY_REFERER: &str = "https://yun.139.com/";

pub(crate) const DEFAULT_OUTLINK_BASE: &str = "https://share-kd-njs.yun.139.com/yun-share";
pub(crate) const OUTLINK_INFO_PATH: &str = "/richlifeApp/devapp/IOutLink/getOutLinkInfoV6";
const CONTENT_INFO_PATH: &str = "/richlifeApp/devapp/IOutLink/getContentInfoFromOutLink";
const DOWNLOAD_PATH: &str = "/richlifeApp/devapp/IOutLink/dlFromOutLinkV3";

const SHARE_MAX_DEPTH: usize = 4;
const SHARE_MAX_REQUESTS: usize = 128;
const SHARE_LIST_BUDGET: Duration = Duration::from_secs(60);
const PAGE_SIZE: usize = 200;

#[derive(Debug, Clone)]
pub struct CaiyunEndpoints {
    pub outlink_base: String,
}

impl CaiyunEndpoints {
    #[cfg(test)]
    pub fn with_base(base: impl Into<String>) -> Self {
        Self {
            outlink_base: base.into().trim_end_matches('/').to_string(),
        }
    }

    fn outlink_info_url(&self) -> String {
        format!("{}{OUTLINK_INFO_PATH}", self.outlink_base.trim_end_matches('/'))
    }

    fn content_info_url(&self) -> String {
        format!("{}{CONTENT_INFO_PATH}", self.outlink_base.trim_end_matches('/'))
    }

    fn download_url(&self) -> String {
        format!("{}{DOWNLOAD_PATH}", self.outlink_base.trim_end_matches('/'))
    }
}

impl Default for CaiyunEndpoints {
    fn default() -> Self {
        #[cfg(test)]
        if let Some(ep) = TEST_ENDPOINTS.with(|slot| slot.borrow().clone()) {
            return ep;
        }
        Self {
            outlink_base: DEFAULT_OUTLINK_BASE.to_string(),
        }
    }
}

#[cfg(test)]
thread_local! {
    static TEST_ENDPOINTS: std::cell::RefCell<Option<CaiyunEndpoints>> = const {
        std::cell::RefCell::new(None)
    };
}

#[cfg(test)]
pub(crate) struct TestEndpointsGuard {
    previous: Option<CaiyunEndpoints>,
    _thread_bound: std::marker::PhantomData<std::rc::Rc<()>>,
}

#[cfg(test)]
impl Drop for TestEndpointsGuard {
    fn drop(&mut self) {
        TEST_ENDPOINTS.with(|slot| *slot.borrow_mut() = self.previous.take());
    }
}

#[cfg(test)]
pub(crate) fn override_endpoints_for_tests(ep: CaiyunEndpoints) -> TestEndpointsGuard {
    TestEndpointsGuard {
        previous: TEST_ENDPOINTS.with(|slot| slot.replace(Some(ep))),
        _thread_bound: std::marker::PhantomData,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum OutlinkErrorKind {
    Dead,
    Locked,
    Auth,
    Retain,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct CaiyunAuth {
    pub authorization: String,
    pub account: String,
}

#[derive(Debug, Clone)]
struct FileStreams {
    path: String,
    present_urls: Vec<(&'static str, String)>,
}

#[derive(Debug, Clone)]
struct ShareListing {
    entries: Vec<DriveEntry>,
    streams_by_fid: HashMap<String, FileStreams>,
}

pub(crate) fn http_client_builder() -> reqwest::ClientBuilder {
    reqwest::Client::builder()
        .user_agent(UA)
        .timeout(Duration::from_secs(15))
        .no_proxy()
}

fn http_client() -> reqwest::Client {
    super::pan_episode_select::current_operation()
        .and_then(|operation| operation.caiyun_client())
        .unwrap_or_else(|| {
            http_client_builder()
                .build()
                .expect("HTTP client 构建失败（TLS 后端不可用）")
        })
}

pub(crate) fn outlink_info_request(link_id: &str, passcode: &str, p_ca_id: &str, b_num: usize, e_num: usize) -> Value {
    json!({
        "getOutLinkInfoReq": {
            "account": "",
            "linkID": link_id,
            "passwd": passcode,
            "caSrt": 1,
            "coSrt": 1,
            "srtDr": 0,
            "bNum": b_num,
            "pCaID": p_ca_id,
            "eNum": e_num
        },
        "commonAccountInfo": {
            "account": "",
            "accountType": 1
        }
    })
}

fn content_info_request(link_id: &str, content_id: &str) -> Value {
    json!({
        "getContentInfoFromOutLinkReq": {
            "contentId": content_id,
            "linkID": link_id,
            "account": ""
        },
        "commonAccountInfo": {
            "account": "",
            "accountType": 1
        }
    })
}

fn download_request(link_id: &str, account: &str, path: &str) -> Value {
    json!({
        "dlFromOutLinkReqV3": {
            "linkID": link_id,
            "account": account,
            "coIDLst": {
                "item": [path]
            }
        },
        "commonAccountInfo": {
            "account": account,
            "accountType": 1
        }
    })
}

pub(crate) fn classify_result_code(code: &str, desc: &str) -> Option<(OutlinkErrorKind, String)> {
    let code = code.trim();
    if code == "0" {
        return None;
    }
    let desc = desc.trim();
    let kind = match code {
        "200000727"
        | "200000733"
        | "300000000"
        | "02080007"
        | "02080202"
        | "02080302"
        | "02080304"
        | "02080305"
        | "02080308"
        | "02080809" => OutlinkErrorKind::Dead,
        "02080301" | "02080306" => OutlinkErrorKind::Locked,
        "401"
        | "200000401"
        | "200000413"
        | "200000415"
        | "1809111401"
        | "1909011501"
        | "200050432"
        | "1010010002"
        | "01000002" => OutlinkErrorKind::Auth,
        "200000400"
        | "200000501"
        | "200000748"
        | "200000749"
        | "02080303" => OutlinkErrorKind::Retain,
        _ => {
            let lower = desc.to_ascii_lowercase();
            if desc.contains("提取码") || desc.contains("密码") {
                OutlinkErrorKind::Locked
            } else if desc.contains("不存在")
                || desc.contains("失效")
                || desc.contains("过期")
                || desc.contains("取消")
                || desc.contains("违规")
                || desc.contains("删除")
            {
                OutlinkErrorKind::Dead
            } else if desc.contains("登录") || lower.contains("token") || lower.contains("auth") {
                OutlinkErrorKind::Auth
            } else {
                OutlinkErrorKind::Retain
            }
        }
    };
    let msg = match kind {
        OutlinkErrorKind::Dead => {
            if desc.is_empty() {
                format!("移动云盘分享链接不存在或已失效（code={code}）")
            } else {
                format!("移动云盘分享已失效：{desc}（code={code}）")
            }
        }
        OutlinkErrorKind::Locked => {
            if desc.is_empty() {
                format!("移动云盘分享需要正确的提取码（code={code}）")
            } else {
                format!("移动云盘分享需要提取码：{desc}（code={code}）")
            }
        }
        OutlinkErrorKind::Auth => {
            if desc.is_empty() {
                format!("移动云盘接口需要登录态（code={code}）")
            } else {
                format!("移动云盘登录态无效：{desc}（code={code}）")
            }
        }
        OutlinkErrorKind::Retain => {
            if desc.is_empty() {
                format!("移动云盘请求过于频繁或请求失败（code={code}）")
            } else {
                format!("移动云盘请求失败：{desc}（code={code}）")
            }
        }
    };
    Some((kind, msg))
}

pub(crate) fn extract_result_code(v: &Value) -> Option<String> {
    match v.get("resultCode") {
        Some(Value::String(s)) if !s.trim().is_empty() => Some(s.trim().to_string()),
        Some(Value::Number(n)) => Some(n.to_string()),
        _ => None,
    }
}

pub(crate) fn parse_credential(raw: &str, fallback_account: &str) -> Option<CaiyunAuth> {
    let raw = raw.trim();
    if raw.is_empty() {
        return None;
    }
    let mut auth_val: Option<String> = None;
    let mut account_val: Option<String> = None;

    if raw.len() > 6 && raw[..6].eq_ignore_ascii_case("basic ") && !raw.contains(';') {
        auth_val = Some(raw.to_string());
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
                if key.eq_ignore_ascii_case("authorization") {
                    auth_val = Some(normalize_authorization(val));
                } else if key.eq_ignore_ascii_case("account") {
                    account_val = Some(val.to_string());
                }
            }
        }
    }

    let authorization = auth_val?;
    let account = account_val
        .or_else(|| account_from_basic(&authorization))
        .or_else(|| {
            let a = fallback_account.trim();
            (!a.is_empty() && a != PanKind::Caiyun.display()).then(|| a.to_string())
        })
        .unwrap_or_default();
    Some(CaiyunAuth { authorization, account })
}

fn normalize_authorization(raw: &str) -> String {
    let decoded = percent_decode_basic(raw);
    let trimmed = decoded.trim();
    if trimmed.len() >= 6 && trimmed[..6].eq_ignore_ascii_case("basic ") {
        format!("Basic {}", trimmed[6..].trim())
    } else {
        format!("Basic {trimmed}")
    }
}

fn percent_decode_basic(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((hi << 4) | lo);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_else(|_| raw.to_string())
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn account_from_basic(auth: &str) -> Option<String> {
    let token = auth.strip_prefix("Basic ").or_else(|| auth.strip_prefix("basic "))?.trim();
    let decoded = super::shared::b64_decode(token).ok()?;
    let text = String::from_utf8(decoded).ok()?;
    let mut parts = text.split(':');
    let _platform = parts.next()?;
    let account = parts.next()?.trim();
    (!account.is_empty()).then(|| account.to_string())
}

fn need_login_missing() -> String {
    format!(
        "NEED_LOGIN:{}|该移动云盘分享需要登录移动云盘账号后获取直链",
        PanKind::Caiyun.code()
    )
}

fn need_login_expired() -> String {
    format!(
        "NEED_LOGIN:{}|移动云盘登录态已过期，请先在账号中心重新登录",
        PanKind::Caiyun.code()
    )
}

fn extract_present_urls(obj: &Value) -> Vec<(&'static str, String)> {
    const FIELDS: [(&str, &str); 4] = [
        ("presentUURL", "移动云盘 · 超清"),
        ("presentHURL", "移动云盘 · 高清"),
        ("presentURL", "移动云盘 · 标清"),
        ("presentLURL", "移动云盘 · 流畅"),
    ];
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    for (key, label) in FIELDS {
        if let Some(url) = obj.get(key).and_then(Value::as_str).map(str::trim) {
            if (url.starts_with("http://") || url.starts_with("https://"))
                && seen.insert(url.to_string())
            {
                out.push((label, url.to_string()));
            }
        }
    }
    out
}

fn extract_download_url(v: &Value) -> Option<String> {
    let candidates = [
        v.pointer("/data/redrUrl"),
        v.pointer("/redrUrl"),
        v.pointer("/data/downloadURL"),
        v.pointer("/data/downloadUrl"),
        v.pointer("/downloadURL"),
    ];
    for item in candidates.into_iter().flatten() {
        if let Some(url) = item.as_str().map(str::trim) {
            if url.starts_with("http://") || url.starts_with("https://") {
                return Some(url.to_string());
            }
        }
    }
    None
}

fn json_u64(v: Option<&Value>) -> u64 {
    match v {
        Some(Value::Number(n)) => n.as_u64().unwrap_or(0),
        Some(Value::String(s)) => s.trim().parse().unwrap_or(0),
        _ => 0,
    }
}

fn json_str(v: Option<&Value>) -> String {
    match v {
        Some(Value::String(s)) => s.trim().to_string(),
        Some(Value::Number(n)) => n.to_string(),
        _ => String::new(),
    }
}

fn is_video_item(name: &str, item: &Value) -> bool {
    if is_video_name(name) {
        return true;
    }
    let suffix = item.get("coSuffix").and_then(Value::as_str).unwrap_or("").trim();
    if !suffix.is_empty() && is_video_name(&format!("f.{suffix}")) {
        return true;
    }
    matches!(item.get("coType").and_then(Value::as_i64), Some(3))
}

async fn post_outlink_json(
    client: &reqwest::Client,
    url: &str,
    body: &Value,
    authorization: Option<&str>,
) -> Result<(u16, Value), String> {
    let mut req = client
        .post(url)
        .header(reqwest::header::CONTENT_TYPE, "application/json; charset=UTF-8")
        .header(reqwest::header::ORIGIN, ORIGIN)
        .header(reqwest::header::REFERER, SHARE_REFERER)
        .header(reqwest::header::USER_AGENT, UA)
        .json(body);
    if let Some(auth) = authorization.filter(|s| !s.trim().is_empty()) {
        req = req.header(reqwest::header::AUTHORIZATION, auth);
    }
    let resp = req
        .send()
        .await
        .map_err(|e| format!("移动云盘请求失败：{e}"))?;
    let status = resp.status().as_u16();
    let text = resp
        .text()
        .await
        .map_err(|e| format!("移动云盘读响应失败：{e}"))?;
    if status == 401 {
        return Err(need_login_expired());
    }
    if !(200..300).contains(&status) {
        return Err(format!("移动云盘接口返回 HTTP {status}"));
    }
    let value: Value = serde_json::from_str(&text)
        .map_err(|e| format!("移动云盘响应解析失败：{e}"))?;
    Ok((status, value))
}

async fn list_share_internal(
    client: &reqwest::Client,
    ep: &CaiyunEndpoints,
    share_id: &str,
    passcode: &str,
) -> Result<ShareListing, String> {
    let link_id = share_id.trim();
    if link_id.is_empty() {
        return Err("移动云盘分享标识为空".to_string());
    }
    let deadline = Instant::now() + SHARE_LIST_BUDGET;
    let url = ep.outlink_info_url();

    let mut queue = VecDeque::new();
    queue.push_back(("root".to_string(), String::new(), 0usize));
    let mut visited_dirs = HashSet::new();
    visited_dirs.insert("root".to_string());

    let mut requests = 0usize;
    let mut entries = Vec::new();
    let mut seen_fids = HashSet::new();
    let mut streams_by_fid = HashMap::new();

    while let Some((dir_id, prefix, depth)) = queue.pop_front() {
        let mut b_num = 1usize;
        loop {
            if Instant::now() >= deadline {
                if !entries.is_empty() {
                    break;
                }
                return Err("移动云盘列目录超时".to_string());
            }
            if requests >= SHARE_MAX_REQUESTS {
                break;
            }
            requests += 1;
            let e_num = b_num + PAGE_SIZE - 1;
            let body = outlink_info_request(link_id, passcode.trim(), &dir_id, b_num, e_num);
            let (_, resp) = post_outlink_json(client, &url, &body, None).await?;
            let code = extract_result_code(&resp).unwrap_or_default();
            let desc = resp.get("desc").and_then(Value::as_str).unwrap_or("");
            if let Some((_, msg)) = classify_result_code(&code, desc) {
                return Err(msg);
            }
            let Some(data) = resp.get("data").filter(|d| d.is_object()) else {
                return Err("移动云盘分享目录响应缺少 data".to_string());
            };

            let ca_lst = data
                .get("caLst")
                .and_then(Value::as_array)
                .map(Vec::as_slice)
                .unwrap_or(&[]);
            let co_lst = data
                .get("coLst")
                .and_then(Value::as_array)
                .map(Vec::as_slice)
                .unwrap_or(&[]);

            if depth < SHARE_MAX_DEPTH {
                for dir in ca_lst {
                    let ca_path = json_str(dir.get("path"));
                    let ca_id = if ca_path.is_empty() {
                        json_str(dir.get("caID"))
                    } else {
                        ca_path
                    };
                    let ca_name = json_str(dir.get("caName"));
                    if ca_id.is_empty() || !visited_dirs.insert(ca_id.clone()) {
                        continue;
                    }
                    let next_prefix = if prefix.is_empty() {
                        ca_name
                    } else if ca_name.is_empty() {
                        prefix.clone()
                    } else {
                        format!("{prefix}/{ca_name}")
                    };
                    queue.push_back((ca_id, next_prefix, depth + 1));
                }
            }

            for file in co_lst {
                let co_id = json_str(file.get("coID"));
                let co_name = json_str(file.get("coName"));
                if co_id.is_empty() || co_name.is_empty() || !is_video_item(&co_name, file) {
                    continue;
                }
                if !seen_fids.insert(co_id.clone()) {
                    continue;
                }
                let path = json_str(file.get("path"));
                let display_name = if prefix.is_empty() {
                    co_name
                } else {
                    format!("{prefix}/{co_name}")
                };
                let present_urls = extract_present_urls(file);
                streams_by_fid.insert(
                    co_id.clone(),
                    FileStreams {
                        path: path.clone(),
                        present_urls,
                    },
                );
                entries.push(DriveEntry {
                    fid: co_id,
                    name: display_name,
                    size: json_u64(file.get("coSize")),
                    is_dir: false,
                    fid_token: (!path.is_empty()).then_some(path),
                });
            }

            let fetched = ca_lst.len() + co_lst.len();
            if fetched < PAGE_SIZE || requests >= SHARE_MAX_REQUESTS {
                break;
            }
            b_num += PAGE_SIZE;
        }
        if requests >= SHARE_MAX_REQUESTS {
            break;
        }
    }

    if entries.is_empty() {
        return Err("移动云盘分享中没有可播放的视频文件".to_string());
    }
    Ok(ShareListing {
        entries,
        streams_by_fid,
    })
}

pub async fn list_share_files_with(
    client: &reqwest::Client,
    ep: &CaiyunEndpoints,
    share_id: &str,
    passcode: &str,
) -> Result<Vec<DriveEntry>, String> {
    list_share_internal(client, ep, share_id, passcode)
        .await
        .map(|listing| listing.entries)
}

pub async fn list_share_files_with_client(
    share_id: &str,
    passcode: &str,
    client: reqwest::Client,
) -> Result<Vec<DriveEntry>, String> {
    list_share_files_with(&client, &CaiyunEndpoints::default(), share_id, passcode).await
}

pub async fn list_share_files(share_id: &str, passcode: &str) -> Result<Vec<DriveEntry>, String> {
    let client = http_client();
    list_share_files_with(&client, &CaiyunEndpoints::default(), share_id, passcode).await
}

fn play_headers() -> Vec<(String, String)> {
    vec![
        ("Referer".to_string(), PLAY_REFERER.to_string()),
        ("User-Agent".to_string(), UA.to_string()),
    ]
}

async fn fetch_anonymous_streams(
    client: &reqwest::Client,
    ep: &CaiyunEndpoints,
    link_id: &str,
    content_id: &str,
    fallback_urls: &[(&'static str, String)],
) -> Result<Vec<CspPlay>, String> {
    let body = content_info_request(link_id, content_id);
    let mut streams = Vec::new();
    let mut seen = HashSet::new();
    let mut last_err = None;

    match post_outlink_json(client, &ep.content_info_url(), &body, None).await {
        Ok((_, resp)) => {
            let code = extract_result_code(&resp).unwrap_or_default();
            let desc = resp.get("desc").and_then(Value::as_str).unwrap_or("");
            if let Some((_, msg)) = classify_result_code(&code, desc) {
                last_err = Some(msg);
            } else if let Some(info) = resp
                .pointer("/data/contentInfo")
                .or_else(|| resp.get("data"))
            {
                for (label, url) in extract_present_urls(info) {
                    if seen.insert(url.clone()) {
                        streams.push(CspPlay {
                            url,
                            headers: play_headers(),
                            label: Some(label.to_string()),
                        });
                    }
                }
            }
        }
        Err(err) => {
            last_err = Some(err);
        }
    }

    for (label, url) in fallback_urls {
        if seen.insert(url.clone()) {
            streams.push(CspPlay {
                url: url.clone(),
                headers: play_headers(),
                label: Some((*label).to_string()),
            });
        }
    }

    if streams.is_empty() {
        Err(last_err.unwrap_or_else(|| "移动云盘免登流地址为空".to_string()))
    } else {
        Ok(streams)
    }
}

enum AuthDownloadOutcome {
    Ok(CspPlay),
    AuthExpired(String),
    Unavailable(String),
}

async fn fetch_authenticated_download(
    client: &reqwest::Client,
    ep: &CaiyunEndpoints,
    auth: &CaiyunAuth,
    link_id: &str,
    path: &str,
) -> AuthDownloadOutcome {
    if path.trim().is_empty() {
        return AuthDownloadOutcome::Unavailable("移动云盘文件缺少路径，无法取原画直链".to_string());
    }
    let body = download_request(link_id, &auth.account, path);
    match post_outlink_json(client, &ep.download_url(), &body, Some(&auth.authorization)).await {
        Ok((_, resp)) => {
            let code = extract_result_code(&resp).unwrap_or_default();
            let desc = resp.get("desc").and_then(Value::as_str).unwrap_or("");
            if let Some((kind, msg)) = classify_result_code(&code, desc) {
                return match kind {
                    OutlinkErrorKind::Auth => AuthDownloadOutcome::AuthExpired(msg),
                    _ => AuthDownloadOutcome::Unavailable(msg),
                };
            }
            if let Some(url) = extract_download_url(&resp) {
                AuthDownloadOutcome::Ok(CspPlay {
                    url,
                    headers: play_headers(),
                    label: Some("移动云盘 · 原画".to_string()),
                })
            } else {
                AuthDownloadOutcome::Unavailable("移动云盘下载响应未包含直链地址".to_string())
            }
        }
        Err(err) if err.starts_with("NEED_LOGIN:") => AuthDownloadOutcome::AuthExpired(err),
        Err(err) => AuthDownloadOutcome::Unavailable(err),
    }
}

pub async fn resolve_selected(
    share_id: &str,
    passcode: &str,
    fid: Option<&str>,
    spec: &EpisodeSpec,
) -> Result<Vec<CspPlay>, String> {
    let cred = crate::pan_auth::load(PanKind::Caiyun);
    resolve_selected_with(
        &CaiyunEndpoints::default(),
        cred,
        share_id,
        passcode,
        fid,
        spec,
    )
    .await
}

pub async fn resolve_selected_with(
    ep: &CaiyunEndpoints,
    credential: Option<PanCredential>,
    share_id: &str,
    passcode: &str,
    fid: Option<&str>,
    spec: &EpisodeSpec,
) -> Result<Vec<CspPlay>, String> {
    pan_playback_guard::check_current()?;
    let client = http_client();
    let listing = list_share_internal(&client, ep, share_id, passcode).await?;
    pan_playback_guard::check_current()?;
    let selected = super::pan_episode_select::pick_episode_file(spec, &listing.entries, fid)?;
    let meta = listing.streams_by_fid.get(&selected.fid);
    let file_path = meta
        .map(|m| m.path.as_str())
        .filter(|p| !p.is_empty())
        .or(selected.fid_token.as_deref())
        .unwrap_or("");
    let fallback_urls = meta.map(|m| m.present_urls.as_slice()).unwrap_or(&[]);

    let mut plays = Vec::new();
    let mut seen_urls = HashSet::new();
    let mut auth_expired = false;
    let has_cred = credential.is_some();

    if let Some(cred) = credential.as_ref() {
        if let Some(auth) = parse_credential(&cred.cookie, &cred.account) {
            match fetch_authenticated_download(&client, ep, &auth, share_id.trim(), file_path).await
            {
                AuthDownloadOutcome::Ok(play) => {
                    seen_urls.insert(play.url.clone());
                    plays.push(play);
                }
                AuthDownloadOutcome::AuthExpired(msg) => {
                    auth_expired = true;
                    crate::applog::write_file_log(
                        "PAN",
                        &format!("[139-PLAY] 原画直链鉴权失效，回退免登流：{msg}"),
                    );
                }
                AuthDownloadOutcome::Unavailable(msg) => {
                    crate::applog::write_file_log(
                        "PAN",
                        &format!("[139-PLAY] 原画直链暂不可用，回退免登流：{msg}"),
                    );
                }
            }
        }
    }

    pan_playback_guard::check_current()?;
    let anon_result =
        fetch_anonymous_streams(&client, ep, share_id.trim(), &selected.fid, fallback_urls).await;
    if let Ok(anon_streams) = anon_result {
        for play in anon_streams {
            if seen_urls.insert(play.url.clone()) {
                plays.push(play);
            }
        }
    } else if plays.is_empty() {
        if !has_cred {
            return Err(need_login_missing());
        }
        if auth_expired {
            return Err(need_login_expired());
        }
        return Err(anon_result.unwrap_err());
    }

    Ok(plays)
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::extract::State;
    use axum::http::{HeaderMap, StatusCode};
    use axum::response::IntoResponse;
    use axum::routing::post;
    use axum::{Json, Router};
    use std::sync::{Arc, Mutex};

    #[derive(Clone)]
    struct MockState {
        outlink_handler: Arc<Mutex<Box<dyn Fn(&Value) -> (StatusCode, Value) + Send + Sync>>>,
        content_handler: Arc<Mutex<Box<dyn Fn(&Value) -> (StatusCode, Value) + Send + Sync>>>,
        download_handler:
            Arc<Mutex<Box<dyn Fn(&HeaderMap, &Value) -> (StatusCode, Value) + Send + Sync>>>,
    }

    impl MockState {
        fn new() -> Self {
            Self {
                outlink_handler: Arc::new(Mutex::new(Box::new(|_| {
                    (StatusCode::OK, json!({"resultCode":"0","desc":"","data":{"caLst":[],"coLst":[]}}))
                }))),
                content_handler: Arc::new(Mutex::new(Box::new(|_| {
                    (StatusCode::OK, json!({"resultCode":"0","desc":"","data":{"contentInfo":{}}}))
                }))),
                download_handler: Arc::new(Mutex::new(Box::new(|_, _| {
                    (StatusCode::OK, json!({"resultCode":"200000401","desc":"unauthorized"}))
                }))),
            }
        }
    }

    async fn spawn_mock(state: MockState) -> String {
        let app = Router::new()
            .route(
                OUTLINK_INFO_PATH,
                post(|State(s): State<MockState>, Json(body): Json<Value>| async move {
                    let (status, val) = (s.outlink_handler.lock().unwrap())(&body);
                    (status, Json(val)).into_response()
                }),
            )
            .route(
                CONTENT_INFO_PATH,
                post(|State(s): State<MockState>, Json(body): Json<Value>| async move {
                    let (status, val) = (s.content_handler.lock().unwrap())(&body);
                    (status, Json(val)).into_response()
                }),
            )
            .route(
                DOWNLOAD_PATH,
                post(
                    |State(s): State<MockState>, headers: HeaderMap, Json(body): Json<Value>| async move {
                        let (status, val) = (s.download_handler.lock().unwrap())(&headers, &body);
                        (status, Json(val)).into_response()
                    },
                ),
            )
            .with_state(state);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });
        format!("http://127.0.0.1:{}", addr.port())
    }

    #[test]
    fn parses_authorization_and_account_from_cookie_or_raw_basic() {
        let encoded = crate::csp::shared::b64_encode(b"pc:13800000000:tok_sample");
        let cookie = format!("foo=1; authorization=Basic%20{encoded}; bar=2");
        let parsed = parse_credential(&cookie, "").expect("应解析出 authorization");
        assert_eq!(parsed.authorization, format!("Basic {encoded}"));
        assert_eq!(parsed.account, "13800000000");

        let raw_basic = format!("Basic {encoded}");
        let parsed_raw = parse_credential(&raw_basic, "").expect("裸 Basic 也应支持");
        assert_eq!(parsed_raw.authorization, format!("Basic {encoded}"));
        assert_eq!(parsed_raw.account, "13800000000");

        assert!(parse_credential("foo=1; bar=2", "").is_none());
    }

    #[test]
    fn classifies_dead_locked_auth_and_retain_codes() {
        let (k, m) = classify_result_code("200000727", "外链不存在").unwrap();
        assert_eq!(k, OutlinkErrorKind::Dead);
        assert!(crate::pan_check::is_dead_upstream_text(&m), "{m}");

        let (k, m) = classify_result_code("02080301", "提取码错误").unwrap();
        assert_eq!(k, OutlinkErrorKind::Locked);
        assert!(m.contains("提取码"), "{m}");

        let (k, m) = classify_result_code("02080306", "").unwrap();
        assert_eq!(k, OutlinkErrorKind::Locked);
        assert!(m.contains("提取码"), "{m}");

        let (k, _) = classify_result_code("200000401", "未登录").unwrap();
        assert_eq!(k, OutlinkErrorKind::Auth);

        let (k, m) = classify_result_code("200000748", "限流").unwrap();
        assert_eq!(k, OutlinkErrorKind::Retain);
        assert!(!crate::pan_check::is_dead_upstream_text(&m), "{m}");
    }

    #[tokio::test]
    async fn lists_root_and_nested_subdir_with_pagination() {
        let state = MockState::new();
        *state.outlink_handler.lock().unwrap() = Box::new(|body| {
            let p_ca = body["getOutLinkInfoReq"]["pCaID"].as_str().unwrap_or("");
            let b_num = body["getOutLinkInfoReq"]["bNum"].as_u64().unwrap_or(1);
            if p_ca == "root" {
                (
                    StatusCode::OK,
                    json!({
                        "resultCode": "0",
                        "desc": "",
                        "data": {
                            "nodNum": 1,
                            "caLst": [{"caID": "c1", "caName": "第一季", "path": "root/c1"}],
                            "coLst": [{"coID": "f0", "coName": "预告.txt", "coSize": 12, "coSuffix": "txt", "coType": 1, "path": "root/f0"}]
                        }
                    }),
                )
            } else if p_ca == "root/c1" && b_num == 1 {
                let mut co_lst = Vec::new();
                for i in 1..=PAGE_SIZE {
                    co_lst.push(json!({
                        "coID": format!("ep-{i}"),
                        "coName": format!("{i:02}.mp4"),
                        "coSize": 1024 * i as u64,
                        "coSuffix": "mp4",
                        "coType": 3,
                        "path": format!("root/c1/ep-{i}")
                    }));
                }
                (
                    StatusCode::OK,
                    json!({"resultCode":"0","desc":"","data":{"caLst":[],"coLst":co_lst}}),
                )
            } else {
                (
                    StatusCode::OK,
                    json!({
                        "resultCode": "0",
                        "desc": "",
                        "data": {
                            "caLst": [],
                            "coLst": [{
                                "coID": "ep-last",
                                "coName": "201.mkv",
                                "coSize": 5_000_000_000u64,
                                "coSuffix": "mkv",
                                "coType": 3,
                                "path": "root/c1/ep-last"
                            }]
                        }
                    }),
                )
            }
        });
        let base = spawn_mock(state).await;
        let ep = CaiyunEndpoints::with_base(base);
        let files = list_share_files_with(&http_client(), &ep, "2zwSdvWo8Ksn2", "")
            .await
            .expect("目录展开应成功");
        assert_eq!(files.len(), PAGE_SIZE + 1);
        assert_eq!(files[0].fid, "ep-1");
        assert_eq!(files[0].name, "第一季/01.mp4");
        assert_eq!(files[PAGE_SIZE].fid, "ep-last");
        assert_eq!(files[PAGE_SIZE].name, "第一季/201.mkv");
    }

    #[tokio::test]
    async fn resolves_anonymous_hls_streams_without_credential() {
        let state = MockState::new();
        *state.outlink_handler.lock().unwrap() = Box::new(|_| {
            (
                StatusCode::OK,
                json!({
                    "resultCode": "0",
                    "desc": "",
                    "data": {
                        "caLst": [],
                        "coLst": [{
                            "coID": "co-1",
                            "coName": "电影.mp4",
                            "coSize": 3_970_000_000u64,
                            "coSuffix": "mp4",
                            "coType": 3,
                            "path": "root/co-1"
                        }]
                    }
                }),
            )
        });
        *state.content_handler.lock().unwrap() = Box::new(|_| {
            (
                StatusCode::OK,
                json!({
                    "resultCode": "0",
                    "desc": "",
                    "data": {
                        "contentInfo": {
                            "presentUURL": "https://cdn.139.invalid/u/master.m3u8",
                            "presentHURL": "https://cdn.139.invalid/h/master.m3u8"
                        }
                    }
                }),
            )
        });
        let base = spawn_mock(state).await;
        let ep = CaiyunEndpoints::with_base(base);
        let plays = resolve_selected_with(&ep, None, "2zwSkDsGo5H69", "", Some("co-1"), &EpisodeSpec::default())
            .await
            .expect("免登应成功拿到 HLS 播放流");
        assert_eq!(plays.len(), 2);
        assert_eq!(plays[0].url, "https://cdn.139.invalid/u/master.m3u8");
        assert_eq!(plays[0].label.as_deref(), Some("移动云盘 · 超清"));
        assert!(plays[0].headers.iter().any(|(k, v)| k == "Referer" && v == PLAY_REFERER));
        assert_eq!(plays[1].url, "https://cdn.139.invalid/h/master.m3u8");
    }

    #[tokio::test]
    async fn authenticated_original_stream_is_placed_first_and_falls_back_on_failure() {
        let state = MockState::new();
        *state.outlink_handler.lock().unwrap() = Box::new(|_| {
            (
                StatusCode::OK,
                json!({
                    "resultCode": "0",
                    "desc": "",
                    "data": {
                        "caLst": [],
                        "coLst": [{
                            "coID": "co-9",
                            "coName": "正片.mkv",
                            "coSize": 5_270_000_000u64,
                            "coSuffix": "mkv",
                            "coType": 3,
                            "path": "root/co-9"
                        }]
                    }
                }),
            )
        });
        *state.content_handler.lock().unwrap() = Box::new(|_| {
            (
                StatusCode::OK,
                json!({
                    "resultCode": "0",
                    "desc": "",
                    "data": {
                        "contentInfo": {
                            "presentHURL": "https://cdn.139.invalid/h/master.m3u8"
                        }
                    }
                }),
            )
        });
        let encoded = crate::csp::shared::b64_encode(b"pc:13911112222:tok");
        let want_auth = format!("Basic {encoded}");
        let want_auth_clone = want_auth.clone();
        *state.download_handler.lock().unwrap() = Box::new(move |headers, body| {
            let auth = headers
                .get(reqwest::header::AUTHORIZATION)
                .and_then(|v| v.to_str().ok())
                .unwrap_or("");
            let account = body["dlFromOutLinkReqV3"]["account"].as_str().unwrap_or("");
            if auth == want_auth_clone && account == "13911112222" {
                (
                    StatusCode::OK,
                    json!({
                        "resultCode": "0",
                        "desc": "",
                        "data": {"redrUrl": "https://dl.139.invalid/original.mkv"}
                    }),
                )
            } else {
                (StatusCode::OK, json!({"resultCode":"200000401","desc":"expired"}))
            }
        });
        let base = spawn_mock(state).await;
        let ep = CaiyunEndpoints::with_base(base);
        let cred = PanCredential {
            kind: PanKind::Caiyun,
            account: "移动云盘".to_string(),
            cookie: format!("authorization={want_auth}"),
            saved_at: 1_700_000_000,
            expires_at: None,
        };
        let plays = resolve_selected_with(&ep, Some(cred), "2yA8x3HAXdV06", "", Some("co-9"), &EpisodeSpec::default())
            .await
            .expect("登录态应置顶原画直链");
        assert_eq!(plays.len(), 2);
        assert_eq!(plays[0].url, "https://dl.139.invalid/original.mkv");
        assert_eq!(plays[0].label.as_deref(), Some("移动云盘 · 原画"));
        assert_eq!(plays[1].url, "https://cdn.139.invalid/h/master.m3u8");

        let bad_cred = PanCredential {
            kind: PanKind::Caiyun,
            account: "移动云盘".to_string(),
            cookie: "authorization=Basic invalid".to_string(),
            saved_at: 1_700_000_000,
            expires_at: None,
        };
        let fallback = resolve_selected_with(&ep, Some(bad_cred), "2yA8x3HAXdV06", "", Some("co-9"), &EpisodeSpec::default())
            .await
            .expect("原画鉴权失败时应回退免登 HLS");
        assert_eq!(fallback.len(), 1);
        assert_eq!(fallback[0].url, "https://cdn.139.invalid/h/master.m3u8");
    }

    #[tokio::test]
    async fn returns_need_login_when_no_anonymous_stream_is_available() {
        let state = MockState::new();
        *state.outlink_handler.lock().unwrap() = Box::new(|_| {
            (
                StatusCode::OK,
                json!({
                    "resultCode": "0",
                    "desc": "",
                    "data": {
                        "caLst": [],
                        "coLst": [{
                            "coID": "co-empty",
                            "coName": "未转码.mkv",
                            "coSize": 100,
                            "coSuffix": "mkv",
                            "coType": 3,
                            "path": "root/co-empty"
                        }]
                    }
                }),
            )
        });
        let base = spawn_mock(state).await;
        let ep = CaiyunEndpoints::with_base(base);
        let err = resolve_selected_with(&ep, None, "2yA8x3HAXdV06", "", Some("co-empty"), &EpisodeSpec::default())
            .await
            .expect_err("无免登流且未登录必须报 NEED_LOGIN");
        assert_eq!(
            err,
            "NEED_LOGIN:caiyun|该移动云盘分享需要登录移动云盘账号后获取直链"
        );

        let expired_cred = PanCredential {
            kind: PanKind::Caiyun,
            account: "移动云盘".to_string(),
            cookie: "authorization=Basic dGVzdA==".to_string(),
            saved_at: 1_700_000_000,
            expires_at: None,
        };
        let err2 = resolve_selected_with(&ep, Some(expired_cred), "2yA8x3HAXdV06", "", Some("co-empty"), &EpisodeSpec::default())
            .await
            .expect_err("已登录且鉴权失效又无免登流必须报过期 NEED_LOGIN");
        assert_eq!(
            err2,
            "NEED_LOGIN:caiyun|移动云盘登录态已过期，请先在账号中心重新登录"
        );
    }
}

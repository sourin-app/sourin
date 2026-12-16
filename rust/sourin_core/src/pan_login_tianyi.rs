// ═══════════════════════════════════════════════════════════════════════
//  天翼云盘（PanKind::Tianyi）—— 4 步扫码登录链路
// ═══════════════════════════════════════════════════════════════════════
//
// 协议链路（天翼 logbox `App.51a13ab1.js` + 实网验证）：
//   ① GET  cloud.189.cn/api/portal/loginUrl.action?redirectURL=...（跟随重定向）
//          -> 最终 URL 含 `lt` / `reqId`，同时收集会话 Cookie
//   ② POST open.e.189.cn/api/logbox/oauth2/appConf.do (version=2.0, appKey=cloud)
//          -> data.paramId, data.returnUrl
//   ③ POST open.e.189.cn/api/logbox/oauth2/getUUID.do (appId=cloud)
//          -> uuid(原值), encryuuid, encodeuuid(两层 URL 解码即二维码内容)
//   ④ POST open.e.189.cn/api/logbox/oauth2/qrcodeLoginState.do
//          -> status == 0 + redirectUrl -> 跟随回调换取 cloud.189.cn 登录态 Cookie

use std::collections::{BTreeMap, HashMap};
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

use crate::pan::PanKind;
use crate::pan_auth::PanCredential;

use super::pan_login::{PollOutcome, QrSession, QrStatus};

const HTTP_TIMEOUT: Duration = Duration::from_secs(15);
const SESSION_TTL_SECS: i64 = 300;
const MAX_REDIRECT_HOPS: usize = 10;

const UA_TIANYI: &str = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 \
                         (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

const DEFAULT_LOGIN_URL: &str = "https://cloud.189.cn/api/portal/loginUrl.action?\
                                 redirectURL=https%3A%2F%2Fcloud.189.cn%2Fweb%2Fredirect.html%3FreturnURL%3D%2Fmain.action";
const DEFAULT_OPEN_ORIGIN: &str = "https://open.e.189.cn";
const DEFAULT_CLOUD_MAIN_URL: &str = "https://cloud.189.cn/web/main";

/// 天翼端点集合（生产用默认值，离线测试可注入本地 mock 服务地址）。
#[derive(Debug, Clone)]
struct TianyiEndpoints {
    login_url: String,
    open_origin: String,
    cloud_main_url: String,
}

impl Default for TianyiEndpoints {
    fn default() -> Self {
        Self {
            login_url: DEFAULT_LOGIN_URL.to_string(),
            open_origin: DEFAULT_OPEN_ORIGIN.to_string(),
            cloud_main_url: DEFAULT_CLOUD_MAIN_URL.to_string(),
        }
    }
}

impl TianyiEndpoints {
    fn app_conf_url(&self) -> String {
        format!("{}/api/logbox/oauth2/appConf.do", self.open_origin)
    }

    fn get_uuid_url(&self) -> String {
        format!("{}/api/logbox/oauth2/getUUID.do", self.open_origin)
    }

    fn qr_state_url(&self) -> String {
        format!("{}/api/logbox/oauth2/qrcodeLoginState.do", self.open_origin)
    }
}

/// 轻量作用域 Cookie 容器（reqwest 未启用 `cookies` feature，显式按域维护 Cookie）。
#[derive(Debug, Default, Clone)]
struct ScopedCookieJar {
    /// domain(小写去前导点) -> (name -> value)
    by_domain: BTreeMap<String, BTreeMap<String, String>>,
}

impl ScopedCookieJar {
    fn ingest_headers(&mut self, url: &reqwest::Url, headers: &reqwest::header::HeaderMap) {
        let Some(req_host) = url.host_str().map(|h| h.to_ascii_lowercase()) else {
            return;
        };
        for value in headers.get_all(reqwest::header::SET_COOKIE).iter() {
            let Ok(raw) = value.to_str() else { continue };
            let mut parts = raw.split(';');
            let Some(kv) = parts.next().map(str::trim) else { continue };
            let Some((name, val)) = kv.split_once('=') else { continue };
            let name = name.trim();
            let val = val.trim();
            if name.is_empty() {
                continue;
            }
            let mut domain = req_host.clone();
            let mut expired = false;
            for attr in parts {
                let attr = attr.trim();
                if let Some((k, v)) = attr.split_once('=') {
                    let k = k.trim().to_ascii_lowercase();
                    let v = v.trim();
                    if k == "domain" {
                        let d = v.trim_start_matches('.').to_ascii_lowercase();
                        if !d.is_empty() {
                            domain = d;
                        }
                    } else if k == "max-age" && v.parse::<i64>().is_ok_and(|n| n <= 0) {
                        expired = true;
                    }
                }
            }
            let entry = self.by_domain.entry(domain).or_default();
            if expired {
                entry.remove(name);
            } else {
                entry.insert(name.to_string(), val.to_string());
            }
        }
    }

    fn cookie_header_for(&self, url: &reqwest::Url) -> Option<String> {
        let host = url.host_str()?.to_ascii_lowercase();
        let mut merged: BTreeMap<String, String> = BTreeMap::new();
        for (domain, kvs) in &self.by_domain {
            if domain_matches(&host, domain) {
                for (k, v) in kvs {
                    merged.insert(k.clone(), v.clone());
                }
            }
        }
        if merged.is_empty() {
            return None;
        }
        Some(
            merged
                .into_iter()
                .map(|(k, v)| format!("{k}={v}"))
                .collect::<Vec<_>>()
                .join("; "),
        )
    }

    fn all_cookies_for_host(&self, host: &str) -> String {
        let host = host.to_ascii_lowercase();
        let mut merged: BTreeMap<String, String> = BTreeMap::new();
        for (domain, kvs) in &self.by_domain {
            if domain_matches(&host, domain) {
                for (k, v) in kvs {
                    merged.insert(k.clone(), v.clone());
                }
            }
        }
        merged
            .into_iter()
            .map(|(k, v)| format!("{k}={v}"))
            .collect::<Vec<_>>()
            .join("; ")
    }
}

fn domain_matches(host: &str, cookie_domain: &str) -> bool {
    if host == cookie_domain {
        return true;
    }
    host.len() > cookie_domain.len()
        && host.ends_with(cookie_domain)
        && host.as_bytes()[host.len() - cookie_domain.len() - 1] == b'.'
}

#[derive(Clone)]
struct TianyiSession {
    client: reqwest::Client,
    jar: ScopedCookieJar,
    endpoints: TianyiEndpoints,
    lt: String,
    req_id: String,
    referer: String,
    param_id: String,
    return_url: String,
    raw_uuid: String,
    encryuuid: String,
    created_at: i64,
}

static TIANYI_SESSIONS: OnceLock<Mutex<HashMap<String, TianyiSession>>> = OnceLock::new();

fn sessions() -> &'static Mutex<HashMap<String, TianyiSession>> {
    TIANYI_SESSIONS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn now_secs() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn now_millis() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn build_client() -> Result<reqwest::Client, String> {
    reqwest::Client::builder()
        .user_agent(UA_TIANYI)
        .timeout(HTTP_TIMEOUT)
        .redirect(reqwest::redirect::Policy::none())
        .no_proxy()
        .build()
        .map_err(|e| format!("建天翼 HTTP 客户端失败：{e}"))
}

/// 手动跟随重定向并在每一跳收集/回传作用域 Cookie，返回最终 URL。
async fn get_following_redirects(
    client: &reqwest::Client,
    jar: &mut ScopedCookieJar,
    start_url: &str,
    referer: Option<&str>,
) -> Result<(reqwest::Url, reqwest::StatusCode, String), String> {
    let mut current = reqwest::Url::parse(start_url)
        .map_err(|e| format!("天翼登录地址无效：{e}"))?;
    let mut prev_referer = referer.map(str::to_string);

    for _ in 0..=MAX_REDIRECT_HOPS {
        let mut req = client
            .get(current.clone())
            .header("Accept", "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8");
        if let Some(cookie) = jar.cookie_header_for(&current) {
            req = req.header(reqwest::header::COOKIE, cookie);
        }
        if let Some(ref r) = prev_referer {
            req = req.header(reqwest::header::REFERER, r);
        }
        let resp = req
            .send()
            .await
            .map_err(|e| format!("请求天翼页面失败：{e}"))?;
        jar.ingest_headers(&current, resp.headers());
        let status = resp.status();
        if status.is_redirection() {
            let Some(loc) = resp.headers().get(reqwest::header::LOCATION).and_then(|v| v.to_str().ok()) else {
                let body = resp.text().await.unwrap_or_default();
                return Ok((current, status, body));
            };
            prev_referer = Some(current.to_string());
            current = current
                .join(loc)
                .map_err(|e| format!("天翼重定向地址无效：{e}"))?;
            continue;
        }
        let body = resp
            .text()
            .await
            .map_err(|e| format!("读取天翼响应失败：{e}"))?;
        return Ok((current, status, body));
    }
    Err("天翼登录重定向次数过多".to_string())
}

/// 发送天翼 logbox 表单 POST 请求（附带 `Origin`/`Referer`/`lt`/`REQID` 与会话 Cookie）。
async fn post_logbox_form(
    client: &reqwest::Client,
    jar: &mut ScopedCookieJar,
    url: &str,
    origin: &str,
    referer: &str,
    lt: &str,
    req_id: &str,
    form: &[(&str, &str)],
) -> Result<String, String> {
    let parsed = reqwest::Url::parse(url).map_err(|e| format!("天翼接口地址无效：{e}"))?;
    let mut req = client
        .post(parsed.clone())
        .header("Accept", "application/json, text/plain, */*")
        .header("Origin", origin)
        .header("Referer", referer)
        .header("lt", lt)
        .header("REQID", req_id)
        .form(form);
    if let Some(cookie) = jar.cookie_header_for(&parsed) {
        req = req.header(reqwest::header::COOKIE, cookie);
    }
    let resp = req
        .send()
        .await
        .map_err(|e| format!("请求天翼接口失败：{e}"))?;
    jar.ingest_headers(&parsed, resp.headers());
    let status = resp.status();
    let body = resp
        .text()
        .await
        .map_err(|e| format!("读取天翼接口响应失败：{e}"))?;
    if !status.is_success() {
        return Err(format!("天翼接口返回 HTTP {status}"));
    }
    Ok(body)
}

/// 天翼的这一族判别（`pan_login::qr_login_poll` 用它分流；目前只有天翼自己）
pub fn is_tianyi_login(kind: PanKind) -> bool {
    matches!(kind, PanKind::Tianyi)
}

/// 从 `getUUID.do` 的响应里取 `(二维码内容, new_uuid短key, encryuuid)`
pub fn tianyi_qr_from_getuuid_body(body: &str) -> Option<(String, String, String)> {
    let (qr, short_uuid, _raw_uuid, enc) = parse_getuuid_body(body)?;
    Some((qr, short_uuid, enc))
}

fn parse_getuuid_body(body: &str) -> Option<(String, String, String, String)> {
    let v: serde_json::Value = serde_json::from_str(body).ok()?;
    let enc = v.get("encryuuid")?.as_str()?.trim().to_string();
    if enc.is_empty() {
        return None;
    }
    let raw_uuid = v.get("uuid")?.as_str()?.trim().to_string();
    if raw_uuid.is_empty() {
        return None;
    }
    // `encodeuuid` 是两层编码（真读数里是 `%253D`）⇒ 解两次才是可扫的 URL
    let once = url_decode(v.get("encodeuuid")?.as_str()?);
    let decoded = if once.contains('%') { url_decode(&once) } else { once };
    if decoded.is_empty() {
        return None;
    }
    // `uuid` 字段里带 `new_uuid%3D…`（编码过）⇒ 解码提取短 key，但轮询时仍传 raw_uuid 原值
    let decoded_uuid = url_decode(&raw_uuid);
    let short_uuid = decoded_uuid
        .split("new_uuid=")
        .nth(1)
        .unwrap_or(&decoded_uuid)
        .split('&')
        .next()
        .unwrap_or("")
        .trim()
        .to_string();
    if short_uuid.is_empty() {
        return None;
    }
    Some((decoded, short_uuid, raw_uuid, enc))
}

/// `qrcodeLoginState.do` 状态码判定结果
#[derive(Debug, Clone, PartialEq, Eq)]
enum TianyiPollState {
    Pending,
    Scanned,
    Expired,
    Confirmed { redirect_url: String },
}

fn parse_qrcode_login_state(body: &str) -> Result<TianyiPollState, String> {
    let v: serde_json::Value =
        serde_json::from_str(body).map_err(|e| format!("解析天翼轮询响应失败：{e}"))?;
    let status = v.get("status").and_then(|x| x.as_i64());
    let result = v.get("result").and_then(|x| x.as_i64());

    if status == Some(0) {
        let redirect_url = v
            .get("redirectUrl")
            .and_then(|x| x.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| "天翼已确认扫码，但未返回 redirectUrl".to_string())?;
        return Ok(TianyiPollState::Confirmed {
            redirect_url: redirect_url.to_string(),
        });
    }
    if status == Some(-11002) {
        return Ok(TianyiPollState::Scanned);
    }
    if status == Some(-11001) || result == Some(-20099) {
        return Ok(TianyiPollState::Expired);
    }
    Ok(TianyiPollState::Pending)
}

/// 最小 URL 解码（`%XX` + `+`；`%` 后不完整就原样保留）
fn url_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out: Vec<u8> = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        match b[i] {
            b'%' if i + 2 < b.len() => {
                let hex = std::str::from_utf8(&b[i + 1..i + 3]).unwrap_or("");
                match u8::from_str_radix(hex, 16) {
                    Ok(v) => {
                        out.push(v);
                        i += 3;
                    }
                    Err(_) => {
                        out.push(b[i]);
                        i += 1;
                    }
                }
            }
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            c => {
                out.push(c);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).to_string()
}

/// 发起天翼云盘扫码登录（Step 1~3）
pub async fn tianyi_start() -> Result<QrSession, String> {
    tianyi_start_with_endpoints(TianyiEndpoints::default()).await
}

async fn tianyi_start_with_endpoints(endpoints: TianyiEndpoints) -> Result<QrSession, String> {
    let client = build_client()?;
    let mut jar = ScopedCookieJar::default();

    // Step 1: 跟随 loginUrl 重定向获取 lt / reqId 与会话 Cookie
    let (final_url, status, _) =
        get_following_redirects(&client, &mut jar, &endpoints.login_url, None).await?;
    if !status.is_success() {
        return Err(format!("天翼登录入口返回 HTTP {status}"));
    }
    let mut lt = String::new();
    let mut req_id = String::new();
    for (k, v) in final_url.query_pairs() {
        match k.as_ref() {
            "lt" => lt = v.into_owned(),
            "reqId" => req_id = v.into_owned(),
            _ => {}
        }
    }
    if lt.is_empty() || req_id.is_empty() {
        return Err("天翼登录入口未返回 lt 或 reqId 参数".to_string());
    }
    let referer = final_url.to_string();

    // Step 2: 获取 paramId 与 returnUrl
    let app_conf_body = post_logbox_form(
        &client,
        &mut jar,
        &endpoints.app_conf_url(),
        &endpoints.open_origin,
        &referer,
        &lt,
        &req_id,
        &[("version", "2.0"), ("appKey", "cloud")],
    )
    .await?;
    let app_conf: serde_json::Value = serde_json::from_str(&app_conf_body)
        .map_err(|e| format!("解析天翼 appConf 响应失败：{e}"))?;
    let param_id = app_conf
        .pointer("/data/paramId")
        .and_then(|x| x.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "天翼 appConf 响应缺少 data.paramId".to_string())?
        .to_string();
    let return_url = app_conf
        .pointer("/data/returnUrl")
        .and_then(|x| x.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "天翼 appConf 响应缺少 data.returnUrl".to_string())?
        .to_string();

    // Step 3: 获取二维码 uuid / encryuuid / encodeuuid
    let uuid_body = post_logbox_form(
        &client,
        &mut jar,
        &endpoints.get_uuid_url(),
        &endpoints.open_origin,
        &referer,
        &lt,
        &req_id,
        &[("appId", "cloud")],
    )
    .await?;
    let (qr_url, short_key, raw_uuid, encryuuid) = parse_getuuid_body(&uuid_body)
        .ok_or_else(|| "天翼 getUUID 响应缺少有效二维码字段".to_string())?;
    let svg = crate::remote::qr_svg_for(&qr_url).unwrap_or_default();
    let created_at = now_secs();

    sessions()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(
            short_key.clone(),
            TianyiSession {
                client,
                jar,
                endpoints,
                lt,
                req_id,
                referer,
                param_id,
                return_url,
                raw_uuid,
                encryuuid,
                created_at,
            },
        );

    Ok(QrSession {
        key: short_key,
        url: qr_url,
        svg,
        hint: "用天翼云盘 App 扫这个码".to_string(),
        created_at,
    })
}

/// 轮询天翼云盘扫码状态并在确认后换取 `cloud.189.cn` 登录态 Cookie（Step 4）
pub async fn tianyi_poll(key: &str) -> Result<PollOutcome, String> {
    let key = key.trim();
    let mut session = {
        let mut map = sessions().lock().unwrap_or_else(|e| e.into_inner());
        match map.get(key) {
            None => {
                return Ok(PollOutcome {
                    status: QrStatus::Expired,
                    message: "二维码已失效，请重新获取".to_string(),
                    credential: None,
                });
            }
            Some(s) if now_secs() - s.created_at > SESSION_TTL_SECS => {
                map.remove(key);
                return Ok(PollOutcome {
                    status: QrStatus::Expired,
                    message: "二维码已失效，请重新获取".to_string(),
                    credential: None,
                });
            }
            Some(s) => s.clone(),
        }
    };

    let date_str = chrono::Local::now().format("%Y-%m-%d %H:%M:%S").to_string();
    let ts_str = now_millis().to_string();
    let body = post_logbox_form(
        &session.client,
        &mut session.jar,
        &session.endpoints.qr_state_url(),
        &session.endpoints.open_origin,
        &session.referer,
        &session.lt,
        &session.req_id,
        &[
            ("appId", "cloud"),
            ("encryuuid", session.encryuuid.as_str()),
            ("date", date_str.as_str()),
            ("uuid", session.raw_uuid.as_str()),
            ("returnUrl", session.return_url.as_str()),
            ("clientType", "1"),
            ("timeStamp", ts_str.as_str()),
            ("cb_SaveName", "3"),
            ("isOauth2", "false"),
            ("state", ""),
            ("paramId", session.param_id.as_str()),
        ],
    )
    .await?;

    match parse_qrcode_login_state(&body)? {
        TianyiPollState::Pending => {
            sessions()
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(key.to_string(), session);
            Ok(PollOutcome {
                status: QrStatus::Pending,
                message: "等待扫码…".to_string(),
                credential: None,
            })
        }
        TianyiPollState::Scanned => {
            sessions()
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(key.to_string(), session);
            Ok(PollOutcome {
                status: QrStatus::Scanned,
                message: "已扫码，请在手机上确认".to_string(),
                credential: None,
            })
        }
        TianyiPollState::Expired => {
            sessions()
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(key);
            Ok(PollOutcome {
                status: QrStatus::Expired,
                message: "二维码已失效，请重新获取".to_string(),
                credential: None,
            })
        }
        TianyiPollState::Confirmed { redirect_url } => {
            let (after_redirect, _, _) = get_following_redirects(
                &session.client,
                &mut session.jar,
                &redirect_url,
                Some(&session.referer),
            )
            .await?;

            let target_host = reqwest::Url::parse(&session.endpoints.cloud_main_url)
                .ok()
                .and_then(|u| u.host_str().map(str::to_string))
                .or_else(|| after_redirect.host_str().map(str::to_string))
                .unwrap_or_else(|| "cloud.189.cn".to_string());

            let mut cookie = session.jar.all_cookies_for_host(&target_host);
            if cookie.is_empty() || !cookie.contains("COOKIE_LOGIN_USER=") {
                let _ = get_following_redirects(
                    &session.client,
                    &mut session.jar,
                    &session.endpoints.cloud_main_url,
                    Some(after_redirect.as_str()),
                )
                .await;
                cookie = session.jar.all_cookies_for_host(&target_host);
            }
            if cookie.is_empty() {
                return Err("天翼已确认扫码，但未换取到有效登录态 Cookie".to_string());
            }

            sessions()
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(key);

            Ok(PollOutcome {
                status: QrStatus::Confirmed,
                message: "登录成功：天翼云盘".to_string(),
                credential: Some(PanCredential {
                    kind: PanKind::Tianyi,
                    account: "天翼云盘".to_string(),
                    cookie,
                    saved_at: now_secs(),
                    expires_at: None,
                }),
            })
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn getuuid_body_yields_qr_content() {
        let body = r#"{"result":0,"msg":"操作成功",
            "uuid":"https://open.e.189.cn/api/account/qrClinentLogin.do?paras=new_uuid%3D93vss0mgrm8g9k78",
            "encryuuid":"B8151BCF6E53","encodeuuid":"https%3A%2F%2Fopen.e.189.cn%2Fapi%2Faccount%2FqrClinentLogin.do%3Fparas%3Dnew_uuid%253D93vss0mgrm8g9k78"}"#;
        let (qr, uuid, enc) = tianyi_qr_from_getuuid_body(body).expect("真报文必须能解析");
        assert!(
            qr.starts_with("https://open.e.189.cn/api/account/qrClinentLogin.do?paras=new_uuid="),
            "{qr}"
        );
        assert_eq!(uuid, "93vss0mgrm8g9k78", "★ uuid 要从 URL 里取出来");
        assert_eq!(enc, "B8151BCF6E53");
    }

    #[test]
    fn is_tianyi_login_is_exactly_one_kind() {
        assert!(is_tianyi_login(PanKind::Tianyi));
        for k in [PanKind::Quark, PanKind::Uc, PanKind::Guangya, PanKind::Xunlei] {
            assert!(!is_tianyi_login(k));
        }
    }

    #[test]
    fn url_decode_handles_percent_and_plus() {
        assert_eq!(url_decode("a%20b+c"), "a b c");
        assert_eq!(url_decode("%E4%B8%AD"), "中");
        assert_eq!(url_decode("%4"), "%4", "不完整就原样保留");
    }

    #[test]
    fn qrcode_login_state_maps_all_protocol_codes() {
        assert_eq!(
            parse_qrcode_login_state(r#"{"status":-106,"msg":"未扫描"}"#).unwrap(),
            TianyiPollState::Pending
        );
        assert_eq!(
            parse_qrcode_login_state(r#"{"status":-11002,"msg":"已扫码待确认"}"#).unwrap(),
            TianyiPollState::Scanned
        );
        assert_eq!(
            parse_qrcode_login_state(r#"{"status":-11001,"msg":"二维码过期"}"#).unwrap(),
            TianyiPollState::Expired
        );
        assert_eq!(
            parse_qrcode_login_state(r#"{"result":-20099,"msg":"页面已过期"}"#).unwrap(),
            TianyiPollState::Expired
        );
        assert_eq!(
            parse_qrcode_login_state(
                r#"{"status":0,"redirectUrl":"https://cloud.189.cn/api/portal/callback.action?ticket=abc"}"#
            )
            .unwrap(),
            TianyiPollState::Confirmed {
                redirect_url: "https://cloud.189.cn/api/portal/callback.action?ticket=abc"
                    .to_string(),
            }
        );
    }

    #[tokio::test(flavor = "current_thread")]
    async fn tianyi_four_step_qr_login_flow_exchanges_cookie() {
        use std::sync::{
            atomic::{AtomicUsize, Ordering},
            Arc,
        };
        use axum::http::{header, StatusCode};
        use axum::response::IntoResponse;

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let base_for_server = base.clone();
        let poll_count = Arc::new(AtomicUsize::new(0));
        let poll_count_srv = poll_count.clone();

        let server = tokio::spawn(async move {
            let app = axum::Router::new().fallback(move |req: axum::extract::Request| {
                let base = base_for_server.clone();
                let poll_count = poll_count_srv.clone();
                async move {
                    let path = req.uri().path().to_string();
                    let headers = req.headers().clone();
                    let body_bytes = axum::body::to_bytes(req.into_body(), 16 * 1024)
                        .await
                        .unwrap_or_default();
                    let body = String::from_utf8_lossy(&body_bytes).to_string();

                    match path.as_str() {
                        "/api/portal/loginUrl.action" => (
                            StatusCode::FOUND,
                            [
                                (
                                    header::LOCATION,
                                    format!(
                                        "{base}/api/logbox/separate/web/index.html?appId=cloud&lt=LT_TEST_123&reqId=REQ_TEST_456"
                                    ),
                                ),
                                (header::SET_COOKIE, "INIT_SID=s0; Path=/".to_string()),
                            ],
                            "",
                        )
                            .into_response(),
                        "/api/logbox/separate/web/index.html" => (
                            StatusCode::OK,
                            [(header::SET_COOKIE, "LOGBOX_SID=lb1; Path=/".to_string())],
                            "<html>login</html>",
                        )
                            .into_response(),
                        "/api/logbox/oauth2/appConf.do" => {
                            assert_eq!(headers.get("lt").and_then(|v| v.to_str().ok()), Some("LT_TEST_123"));
                            assert_eq!(headers.get("REQID").and_then(|v| v.to_str().ok()), Some("REQ_TEST_456"));
                            assert!(body.contains("version=2.0") && body.contains("appKey=cloud"), "{body}");
                            r#"{"result":0,"data":{"paramId":"PARAM_789","returnUrl":"https://cloud.189.cn/web/main"}}"#
                                .into_response()
                        }
                        "/api/logbox/oauth2/getUUID.do" => {
                            assert_eq!(headers.get("lt").and_then(|v| v.to_str().ok()), Some("LT_TEST_123"));
                            assert_eq!(headers.get("REQID").and_then(|v| v.to_str().ok()), Some("REQ_TEST_456"));
                            assert!(body.contains("appId=cloud"), "{body}");
                            r#"{"result":0,"uuid":"https://open.e.189.cn/api/account/qrClinentLogin.do?paras=new_uuid%3Dmockkey001","encryuuid":"ENC_MOCK_01","encodeuuid":"https%3A%2F%2Fopen.e.189.cn%2Fapi%2Faccount%2FqrClinentLogin.do%3Fparas%3Dnew_uuid%253Dmockkey001"}"#
                                .into_response()
                        }
                        "/api/logbox/oauth2/qrcodeLoginState.do" => {
                            assert_eq!(headers.get("lt").and_then(|v| v.to_str().ok()), Some("LT_TEST_123"));
                            assert_eq!(headers.get("REQID").and_then(|v| v.to_str().ok()), Some("REQ_TEST_456"));
                            assert!(body.contains("encryuuid=ENC_MOCK_01"), "{body}");
                            assert!(body.contains("paramId=PARAM_789"), "{body}");
                            assert!(
                                body.contains("qrClinentLogin.do"),
                                "轮询必须传 Step 3 的原始完整 uuid：{body}"
                            );
                            let n = poll_count.fetch_add(1, Ordering::SeqCst);
                            match n {
                                0 => r#"{"status":-106,"msg":"等待扫码"}"#.into_response(),
                                1 => r#"{"status":-11002,"msg":"已扫码"}"#.into_response(),
                                _ => format!(
                                    r#"{{"status":0,"redirectUrl":"{base}/api/portal/callback.action?ticket=ok"}}"#
                                )
                                .into_response(),
                            }
                        }
                        "/api/portal/callback.action" => (
                            StatusCode::FOUND,
                            [
                                (header::LOCATION, format!("{base}/web/main")),
                                (
                                    header::SET_COOKIE,
                                    "COOKIE_LOGIN_USER=u_token_xyz; Path=/; HttpOnly".to_string(),
                                ),
                            ],
                            "",
                        )
                            .into_response(),
                        "/web/main" => {
                            let cookie = headers
                                .get(header::COOKIE)
                                .and_then(|v| v.to_str().ok())
                                .unwrap_or("");
                            assert!(cookie.contains("COOKIE_LOGIN_USER=u_token_xyz"), "{cookie}");
                            (
                                StatusCode::OK,
                                [(header::SET_COOKIE, "SESSION_KEY=sk_999; Path=/".to_string())],
                                "main",
                            )
                                .into_response()
                        }
                        _ => StatusCode::NOT_FOUND.into_response(),
                    }
                }
            });
            axum::serve(listener, app).await.unwrap();
        });

        let endpoints = TianyiEndpoints {
            login_url: format!("{base}/api/portal/loginUrl.action"),
            open_origin: base.clone(),
            cloud_main_url: format!("{base}/web/main"),
        };

        let session = tianyi_start_with_endpoints(endpoints).await.unwrap();
        assert_eq!(session.key, "mockkey001");
        assert!(session.url.contains("new_uuid=mockkey001"), "{}", session.url);
        assert!(!session.svg.is_empty());

        let p1 = tianyi_poll(&session.key).await.unwrap();
        assert_eq!(p1.status, QrStatus::Pending);
        assert!(p1.credential.is_none());

        let p2 = tianyi_poll(&session.key).await.unwrap();
        assert_eq!(p2.status, QrStatus::Scanned);
        assert!(p2.credential.is_none());

        let p3 = tianyi_poll(&session.key).await.unwrap();
        assert_eq!(p3.status, QrStatus::Confirmed);
        let cred = p3.credential.expect("确认后必须返回凭据");
        assert_eq!(cred.kind, PanKind::Tianyi);
        assert_eq!(cred.account, "天翼云盘");
        assert!(cred.cookie.contains("COOKIE_LOGIN_USER=u_token_xyz"), "{}", cred.cookie);
        assert!(cred.cookie.contains("SESSION_KEY=sk_999"), "{}", cred.cookie);
        assert!(cred.expires_at.is_none());

        // 确认后会话已清理，再次轮询返回 Expired
        let p4 = tianyi_poll(&session.key).await.unwrap();
        assert_eq!(p4.status, QrStatus::Expired);

        server.abort();
        let _ = server.await;
    }
}

// csp_ShortQimao: native protocol verified against reference JAR 360d7339.
// The two independent signatures cover query parameters and headers.
// The previous request omitted the header signature and mixed store/read hosts.
use async_trait::async_trait;
use serde_json::Value;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};
use crate::csp::shared::{b64_encode, md5_hex, pick_arr, pick_id_str, pick_str};
use crate::tvbox::parse_loose_json;

/// 内容侧 base（DEX `<init>` 字段 `a`）
pub const BASE_STORE: &str = "https://api-store.qmplaylet.com";
/// 阅读侧 base（DEX `<init>` 字段 `b`；用于详情及分集）
pub const BASE_READ: &str = "https://api-read.qmplaylet.com";
/// 当前 store/read 域名配置。
pub const DOMAIN_TABLE: &str = "https://neptune.qmplaylet.com/playlet-domain-android.json";

pub const API_INDEX: &str = "/api/v1/playlet/index";
pub const API_INFO: &str = "/player/api/v1/playlet/info";
pub const API_SEARCH: &str = "/api/v1/playlet/search";

/// 签名密钥（DEX 逐字）
pub const SIGN_KEY: &str = "d3dGiJc651gSQ8w1";
/// 公开参考设备体中的 AUTHORIZATION/wlb-uid，HTTP authorization 保持空。
pub const AUTH: &str = "6bcc46919d10d06a";

/// qm-params 的字母表（DEX 逐字，三张表 + 两个单字符替换）
pub const MAP_DIGIT: &str = "MUlErYWbdJ";
pub const MAP_UPPER: &str = "9saI0oy_HGitgNA8Fk3hfRqC4p";
pub const MAP_LOWER: &str = "mBOuc6Kx5T-2zSZ1VvjQ7DwnLe";

const UA_HDR: &str = "webviewversion/0";
const TIMEOUT: Duration = Duration::from_secs(20);

pub struct ShortQimao {
    client: super::http_context::CspHttpContext,
    domains: Mutex<Option<(Instant, Domains)>>,
    domain_table: String,
}

#[derive(Clone)]
struct Domains { store: String, reader: String }

fn base_url(raw: &str) -> Result<String, String> {
    let url = reqwest::Url::parse(raw.trim()).map_err(|_| "parse: 七猫服务地址无效")?;
    if !matches!(url.scheme(), "http" | "https") || url.host_str().is_none()
        || !url.username().is_empty() || url.password().is_some()
        || url.query().is_some() || url.fragment().is_some() || !matches!(url.path(), "" | "/") {
        return Err("parse: 七猫服务地址无效".into());
    }
    Ok(url.as_str().trim_end_matches('/').to_owned())
}

fn media_url(raw: &str) -> Option<String> {
    let url = reqwest::Url::parse(raw.trim()).ok()?;
    (matches!(url.scheme(), "http" | "https") && url.host_str().is_some()
        && url.username().is_empty() && url.password().is_none()).then(|| url.to_string())
}

fn number_id(raw: &str) -> Result<&str, String> {
    let id = raw.trim();
    if id.is_empty() || id.len() > 20 || !id.bytes().all(|byte| byte.is_ascii_digit()) {
        return Err("parse: 七猫内容或分类编号无效".into());
    }
    Ok(id)
}

impl ShortQimao {
    pub const CLASS: &'static str = "ShortQimao";

    pub fn new() -> Self {
        Self {
            client: super::http_context::CspHttpContext::new(|| reqwest::Client::builder()
                .user_agent(UA_HDR).timeout(TIMEOUT).no_proxy().referer(false))
                .without_redirects(),
            domains: Mutex::new(None), domain_table: DOMAIN_TABLE.to_owned(),
        }
    }

    async fn response(&self, request: reqwest::RequestBuilder) -> Result<Value, String> {
        let response = request.send().await.map_err(|_| "network: 七猫请求未完成")?;
        if !response.status().is_success() {
            return Err(format!("network: 七猫返回 HTTP {}", response.status().as_u16()));
        }
        let text = super::http_context::bounded_response_text(response, 1024 * 1024, "七猫").await?;
        let value = parse_loose_json(&text).map_err(|_| "parse: 七猫响应不是有效 JSON")?;
        require_no_errors(&value)?;
        if !value.get("data").is_some_and(Value::is_object) {
            return Err("parse: 七猫响应缺少业务数据".into());
        }
        Ok(value)
    }

    async fn domains(&self) -> Result<Domains, String> {
        if let Some((at, domains)) = self.domains.lock().map_err(|_| "network: 七猫域名缓存忙")?.as_ref() {
            if at.elapsed() < Duration::from_secs(600) { return Ok(domains.clone()); }
        }
        self.client.check_url(&self.domain_table)?;
        let value = self.response(self.client.client()?.get(&self.domain_table)
            .header("User-Agent", "okhttp/4.10.0")).await?;
        let data = &value["data"];
        let configured = |key: &str, fallback: &str| -> Result<String, String> {
            let raw = match data.get(key) {
                None | Some(Value::Null) => fallback,
                Some(Value::String(raw)) if raw.trim().is_empty() => fallback,
                Some(Value::String(raw)) => raw,
                _ => return Err("parse: 七猫域名配置格式无效".into()),
            };
            let base = base_url(raw)?;
            self.client.check_url(&base)?;
            Ok(base)
        };
        let domains = Domains { store: configured("bc", BASE_STORE)?, reader: configured("ks", BASE_READ)? };
        *self.domains.lock().map_err(|_| "network: 七猫域名缓存忙")? = Some((Instant::now(), domains.clone()));
        Ok(domains)
    }

    /// Query and header signatures are separate fields in the reference.
    async fn get(&self, url: &str, params: &[(String, String)]) -> Result<Value, String> {
        self.client.check_url(url)?;
        let sign = sign_of(params);
        let qm = qm_params(now_millis());
        let mut req = self
            .client.client()?
            .get(url)
            .header("authorization", "")
            .header("reg", "")
            .header("is-white", "")
            .header("user-agent", UA_HDR)
            .header("net-env", "1")
            .header("channel", "va-vivo_lf")
            .header("platform", "android")
            .header("application-id", "com.duoduo.read")
            .header("app-version", "10001")
            .header("sign", header_sign(&qm))
            .header("qm-params", qm)
            .header("no-permiss", "3")
            .header(reqwest::header::ACCEPT, "application/json, text/plain, */*");
        for (k, v) in params {
            req = req.query(&[(k.as_str(), v.as_str())]);
        }
        req = req.query(&[("sign", sign.as_str())]);
        self.response(req).await
    }
}

impl Default for ShortQimao {
    fn default() -> Self {
        Self::new()
    }
}

fn now_millis() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0)
}

// ═══════════════════════════════════════════════════════════════════════
//  纯函数层（离线可测：qm-params / sign / 解析）
// ═══════════════════════════════════════════════════════════════════════

/// 设备体（DEX `a()` 逐字 18 键；`session-id` 是毫秒时间戳）
pub fn device_json(millis: u128) -> Value {
    serde_json::json!({
        "static_score": "0.8",
        "uuid": "00000000-6f7c-e347-0000-000000000000",
        "device-id": "202504012213236fa2ed536aed584e0cc8a6a09fe2f2d4016cdc5bc74f2d5f",
        "mac": "",
        "sourceuid": "9494817a02a93435",
        "refresh-type": "0",
        "model": "M2012K10C",
        "wlb-imei": "",
        "AUTHORIZATION": AUTH,
        "brand": "Redmi",
        "oaid": "",
        "oaid-no-cache": "",
        "sys-ver": "11",
        "trusted-id": "",
        "phone-level": "H",
        "imei": "",
        "wlb-uid": AUTH,
        "session-id": millis.to_string(),
    })
}

/// 自定义 base64 变体（DEX `a()` 里那段逐字符替换）
pub fn scramble(b64: &str) -> String {
    let mut out = String::with_capacity(b64.len());
    for c in b64.chars() {
        match c {
            '+' => out.push('P'),
            '/' => out.push('X'),
            '0'..='9' => {
                let i = (c as u8 - b'0') as usize;
                out.push(MAP_DIGIT.as_bytes()[i] as char);
            }
            'A'..='Z' => {
                let i = (c as u8 - b'A') as usize;
                out.push(MAP_UPPER.as_bytes()[i] as char);
            }
            'a'..='z' => {
                let i = (c as u8 - b'a') as usize;
                out.push(MAP_LOWER.as_bytes()[i] as char);
            }
            other => out.push(other),
        }
    }
    out
}

/// header `qm-params` 的值：紧凑 JSON → base64 → scramble
pub fn qm_params(millis: u128) -> String {
    let body = serde_json::to_string(&device_json(millis)).unwrap_or_default();
    scramble(&b64_encode(body.as_bytes()))
}

/// sign：**按 key 排序**后拼 `k=v`（无分隔符），末尾接密钥，再 md5
pub fn sign_of(params: &[(String, String)]) -> String {
    let mut sorted: Vec<&(String, String)> = params.iter().collect();
    sorted.sort_by(|a, b| a.0.cmp(&b.0));
    let mut s = String::new();
    for (k, v) in sorted {
        s.push_str(k);
        s.push('=');
        s.push_str(v);
    }
    s.push_str(SIGN_KEY);
    md5_hex(&s)
}

fn header_sign(qm: &str) -> String {
    md5_hex(&format!("AUTHORIZATION=app-version=10001application-id=com.duoduo.readchannel=va-vivo_lfis-white=net-env=1platform=androidqm-params={qm}reg={SIGN_KEY}"))
}

/// Only expose the numeric upstream error code, never its arbitrary response text.
pub fn require_no_errors(v: &Value) -> Result<(), String> {
    if let Some(e) = v.get("errors").filter(|e| e.is_object()) {
        let code = pick_id_str(e, &["code"]).filter(|value|
            value.len() <= 12 && value.bytes().all(|byte| byte.is_ascii_digit()))
            .unwrap_or_else(|| "未知".into());
        return Err(format!("network: 七猫上游拒绝请求（code={code}），请稍后重试"));
    }
    Ok(())
}

/// 分类：`data.tag_items[]` {tag_id, tag_name}
pub fn categories_of(v: &Value) -> Vec<CspCategory> {
    pick_arr(v, &["data", "tag_items"])
        .map(|a| {
            a.iter()
                .filter_map(|t| {
                    let id = pick_id_str(t, &["tag_id"])?;
                    number_id(&id).ok()?;
                    let name = pick_str(t, &["tag_name"]).unwrap_or("").trim().to_string();
                    if name.is_empty() {
                        None
                    } else {
                        Some(CspCategory { id, name })
                    }
                })
                .collect()
        })
        .unwrap_or_default()
}

/// `data.list[]` → CspItem（DEX：playlet_id + 去标签的 title + image 五选一 + total_num/sub_title）
pub fn items_of(v: &Value) -> Vec<CspItem> {
    pick_arr(v, &["data", "list"])
        .map(|a| a.iter().filter_map(item_of).collect())
        .unwrap_or_default()
}

fn item_of(row: &Value) -> Option<CspItem> {
    let id = pick_id_str(row, &["playlet_id"]).or_else(|| pick_id_str(row, &["id"]))?;
    let title = strip_tags(pick_str(row, &["title"]).unwrap_or(""));
    if title.is_empty() {
        return None;
    }
    if number_id(&id).is_err() { return None; }
    let cover = ["image_link", "image", "cover", "vertical_cover", "playlet_cover"]
        .iter()
        .filter_map(|k| pick_str(row, &[k]))
        .find_map(media_url);
    let sub = ["total_episode_num", "total_num", "sub_title"]
        .iter()
        .filter_map(|k| pick_str(row, &[k]))
        .map(|s| s.trim().to_string())
        .find(|s| !s.is_empty());
    Some(CspItem {
        id,
        title,
        cover,
        subtitle: sub,
    })
}

/// DEX `<clinit>` 的 `Pattern.compile("<[^>]+>")` 等价物（去 HTML 标签）
///
/// ★ 为什么不用 regex：本类只需要"去掉尖括号标签"，逐字符扫足够，且不引依赖。
pub fn strip_tags(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut depth = 0usize;
    for c in s.chars() {
        match c {
            '<' => depth += 1,
            '>' if depth > 0 => depth -= 1,
            _ if depth == 0 => out.push(c),
            _ => {}
        }
    }
    out.trim().to_string()
}

/// 详情：`data{title,image_link/intro,play_list[{sort,video_url}]}`
pub fn detail_of(v: &Value, id: &str) -> Result<CspDetail, String> {
    let d = v
        .get("data")
        .filter(|d| d.is_object())
        .ok_or_else(|| "parse: 七猫详情没有业务数据".to_owned())?;
    if pick_id_str(d, &["playlet_id"]).is_some_and(|value| value != id) {
        return Err("parse: 七猫返回了其他作品详情".into());
    }
    let title = strip_tags(pick_str(d, &["title"]).unwrap_or(""));
    if title.is_empty() {
        return Err("parse: 七猫详情标题为空".into());
    }
    let mut eps: Vec<CspEpisode> = Vec::new();
    for row in pick_arr(d, &["play_list"]).map(|a| a.as_slice()).unwrap_or(&[]) {
        let Some(url) = pick_str(row, &["video_url"]).and_then(media_url) else { continue };
        let sort = pick_id_str(row, &["sort"]).unwrap_or_default();
        eps.push(CspEpisode {
            id: url,
            title: if sort.is_empty() {
                "正片".to_string()
            } else {
                format!("第{sort}集")
            },
            flag: "七猫".to_string(),
        });
    }
    if eps.is_empty() {
        return Err("parse: 七猫没有可播放分集（play_list 为空）".into());
    }
    eps.sort_by_key(|e| {
        e.title
            .trim_start_matches('第')
            .trim_end_matches('集')
            .parse::<u32>()
            .unwrap_or(u32::MAX)
    });
    Ok(CspDetail {
        id: id.trim().to_string(),
        title,
        cover: ["image_link", "cover", "image"]
            .iter()
            .filter_map(|k| pick_str(d, &[k]))
            .find_map(media_url),
        description: pick_str(d, &["intro"])
            .map(strip_tags)
            .filter(|s| !s.is_empty()),
        episodes: eps,
    })
}

// ═══════════════════════════════════════════════════════════════════════

#[async_trait]
impl CspSite for ShortQimao {
    fn set_http_context(&self, proxy: Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.client.set_proxy(proxy, provider);
    }

    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy { self.client.set_discovery_proxy(proxy); }
        true
    }

    fn class(&self) -> &'static str {
        Self::CLASS
    }

    async fn home(&self, _ext: &str) -> Result<CspHome, String> {
        let url = format!("{}{API_INDEX}", self.domains().await?.store);
        let v = self
            .get(
                &url,
                &[("tag_id".into(), "0".into()), ("playlet_privacy".into(), "1".into()),
                  ("operation".into(), "1".into())],
            )
            .await?;
        let categories = categories_of(&v);
        if categories.is_empty() {
            return Err("parse: 七猫首页没有分类数据".to_string());
        }
        Ok(CspHome {
            categories,
            items: items_of(&v),
        })
    }

    async fn list(&self, tid: &str, page: u32, _ext: &str) -> Result<CspList, String> {
        let tag = number_id(tid)?;
        let page = page.max(1);
        let url = format!("{}{API_INDEX}", self.domains().await?.store);
        let v = self
            .get(
                &url,
                &[("tag_id".into(), tag.to_string()), ("next_id".into(), page.to_string()),
                  ("playlet_privacy".into(), if tag == "0" { "0" } else { "1" }.into())],
            )
            .await?;
        if !v["data"]["list"].is_array() { return Err("parse: 七猫目录列表格式无效".into()); }
        let items = items_of(&v);
        let next = pick_id_str(&v["data"], &["next_id"]).and_then(|value| value.parse::<u32>().ok());
        let page_count = Some(if items.is_empty() || next.is_none_or(|next| next <= page) {
            page
        } else { page.saturating_add(1) });
        Ok(CspList {
            items,
            page,
            page_count,
            total: None,
        })
    }

    async fn detail(&self, id: &str, _ext: &str) -> Result<CspDetail, String> {
        let pid = number_id(id)?;
        let url = format!("{}{API_INFO}", self.domains().await?.reader);
        let v = self
            .get(&url, &[("playlet_id".into(), pid.to_string())])
            .await?;
        detail_of(&v, pid)
    }

    async fn search(&self, kw: &str, page: u32, _ext: &str) -> Result<CspList, String> {
        let kw = kw.trim();
        if kw.is_empty() {
            return Err("搜索关键词为空".to_string());
        }
        let page = page.max(1);
        let url = format!("{}{API_SEARCH}", self.domains().await?.store);
        let v = self
            .get(
                &url,
                &[
                    ("extend".into(), "".into()),
                    ("wd".into(), kw.to_string()),
                    ("page".into(), page.to_string()),
                    ("read_preference".into(), "0".into()),
                    ("0".into(), format!("{AUTH}{}", now_millis())),
                ],
            )
            .await?;
        if !v["data"]["list"].is_array() { return Err("parse: 七猫搜索列表格式无效".into()); }
        // The upstream also returns unrelated recommendations for zero matches.
        let keyword = kw.to_lowercase();
        let items = items_of(&v).into_iter().filter(|item| item.title.to_lowercase().contains(&keyword)).collect();
        let total_pages = pick_id_str(&v["data"]["meta"], &["total_pages"])
            .and_then(|value| value.parse::<u32>().ok()).unwrap_or(page).max(page);
        Ok(CspList {
            items,
            page,
            page_count: Some(total_pages),
            total: None,
        })
    }

    fn supports_search(&self) -> bool {
        true
    }

    async fn play(&self, _flag: &str, id: &str, _ext: &str) -> Result<Vec<CspPlay>, String> {
        let raw = media_url(id).ok_or("parse: 七猫播放地址无效")?;
        Ok(vec![CspPlay {
            url: raw,
            headers: vec![("User-Agent".to_string(), UA_HDR.to_string())],
            label: Some("七猫".to_string()),
        }])
    }
}

super::register_site!(ShortQimao);

#[cfg(test)]
#[path = "short_qimao_protocol_tests.rs"]
mod protocol_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    // ── ① 真实响应片段（2026-10-27 实测原文）──

    const REAL_SIGN_FAIL: &str = r#"{"errors":{"id":"0","code":"44010120","level":"1","status":"200","title":"验签失败","popup_title":"","details":"验签失败"}}"#;

    #[test]
    fn real_sign_failure_is_an_error_with_code() {
        let v = parse_loose_json(REAL_SIGN_FAIL).expect("真实响应必须是合法 JSON");
        let e = require_no_errors(&v).expect_err("★ 验签失败必须 Err");
        assert!(e.contains("44010120"), "{e}");
        assert!(e.starts_with("network:"), "{e}");
        assert!(!e.contains(API_INDEX), "{e}");
    }

    #[test]
    fn success_shaped_payload_parses() {
        // Reduced fixture for the verified catalogue response shape.
        let v = json!({"data":{
            "tag_items":[{"tag_id":1,"tag_name":"热播"},{"tag_id":2,"tag_name":"新剧"}],
            "list":[{"playlet_id":"9175494588921467958","title":"<b>剧一</b>","image_link":"https://p/1.jpg","total_num":"80"}]}});
        let cats = categories_of(&v);
        assert_eq!(cats.len(), 2);
        assert_eq!(cats[0].id, "1");
        assert_eq!(cats[0].name, "热播");
        let items = items_of(&v);
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].id, "9175494588921467958");
        assert_eq!(items[0].title, "剧一", "★ 标题里的 HTML 标签必须去掉");
        assert_eq!(items[0].subtitle.as_deref(), Some("80"));
    }

    #[test]
    fn detail_parses_play_list_and_sorts() {
        let v = json!({"data":{"title":"剧一","intro":"<p>简介</p>",
            "play_list":[{"sort":"2","video_url":"https://c/2.mp4"},{"sort":"1","video_url":"https://c/1.mp4"}]}});
        let d = detail_of(&v, "p1").expect("真实结构必须能解析");
        assert_eq!(d.description.as_deref(), Some("简介"));
        assert_eq!(d.episodes.len(), 2);
        assert_eq!(d.episodes[0].title, "第1集", "★ 必须按 sort 排好");
        assert_eq!(d.episodes[0].id, "https://c/1.mp4");
    }

    #[test]
    fn empty_or_broken_detail_is_error() {
        assert!(detail_of(&json!({}), "1").unwrap_err().contains("业务数据"));
        let e = detail_of(&json!({"data":{"title":"空"}}), "1").unwrap_err();
        assert!(e.contains("play_list"), "{e}");
    }

    // ── ② qm-params / sign 的形态（"验签"的核心，逐字钉住）──

    #[test]
    fn scramble_replaces_per_the_dex_alphabets() {
        // ★ 断言里写**字面量**，不写常量名 —— 改前错在哪：用 `assert_eq!(scramble("0123456789"), MAP_DIGIT)`
        //   时，把 MAP_DIGIT 改一个字符，左式和右式**一起变** ⇒ 注入不红（判据自己喂饱自己）。
        //   这是"判据不能引用被测对象"那一型，本批实测撞到，已改成字面量。
        assert_eq!(scramble("+/"), "PX");
        assert_eq!(scramble("0123456789"), "MUlErYWbdJ");
        assert_eq!(scramble("ABCDEFGHIJKLMNOPQRSTUVWXYZ"), "9saI0oy_HGitgNA8Fk3hfRqC4p");
        assert_eq!(scramble("abcdefghijklmnopqrstuvwxyz"), "mBOuc6Kx5T-2zSZ1VvjQ7DwnLe");
        assert_eq!(scramble("=="), "==", "填充符不动");
        // 三张表必须**恰好** 10/26/26 个字符，否则按下标取值会 panic 或错位
        assert_eq!(MAP_DIGIT.chars().count(), 10);
        assert_eq!(MAP_UPPER.chars().count(), 26);
        assert_eq!(MAP_LOWER.chars().count(), 26);
        // 且内容**逐字**等于 DEX（长度对了内容也可能错）
        assert_eq!(MAP_DIGIT, "MUlErYWbdJ");
        assert_eq!(MAP_UPPER, "9saI0oy_HGitgNA8Fk3hfRqC4p");
        assert_eq!(MAP_LOWER, "mBOuc6Kx5T-2zSZ1VvjQ7DwnLe");
    }

    #[test]
    fn qm_params_is_scrambled_base64_of_the_device_json() {
        let qm = qm_params(1793116874758);
        // Padding depends on the serialized byte count; verify the decoded body.
        assert!(!qm.contains('+') && !qm.contains('/'), "{qm}");
        let alphabet = b"+/0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
        let mapped = b"PXMUlErYWbdJ9saI0oy_HGitgNA8Fk3hfRqC4pmBOuc6Kx5T-2zSZ1VvjQ7DwnLe";
        let decoded = qm.bytes().map(|byte| mapped.iter().position(|other| *other == byte)
            .map(|index| alphabet[index] as char).unwrap_or(byte as char)).collect::<String>();
        let raw = serde_json::to_string(&device_json(1793116874758)).unwrap();
        assert_eq!(super::super::shared::b64_decode(&decoded).unwrap(), raw.as_bytes());
        assert_eq!(qm.len(), b64_encode(raw.as_bytes()).len());
    }

    #[test]
    fn device_json_has_session_id_as_millis() {
        let j = device_json(1793116874758);
        assert_eq!(j["session-id"], json!("1793116874758"));
        assert_eq!(j["AUTHORIZATION"], json!(AUTH));
        // 设备号是 DEX 里的**逐字**常量（62 位 hex/数字混合，不是标准 UUID）——按字面钉死，
        // 免得"看起来合理"的改写（比如顺手改成 64 位）悄悄改变 qm-params
        assert_eq!(
            j["device-id"],
            json!("202504012213236fa2ed536aed584e0cc8a6a09fe2f2d4016cdc5bc74f2d5f")
        );
        assert_eq!(j["uuid"], json!("00000000-6f7c-e347-0000-000000000000"));
    }

    #[test]
    fn sign_is_md5_over_sorted_pairs_plus_key() {
        let p = vec![
            ("tag_id".to_string(), "1".to_string()),
            ("next_id".to_string(), "0".to_string()),
        ];
        let s = sign_of(&p);
        assert_eq!(s, md5_hex(&format!("next_id=0tag_id=1{SIGN_KEY}")));
        // 顺序无关（TreeMap 语义）
        let mut rev = p.clone();
        rev.reverse();
        assert_eq!(sign_of(&rev), s);
        // 值变 ⇒ 签名变
        let mut other = p.clone();
        other[0].1 = "2".to_string();
        assert_ne!(sign_of(&other), s);
    }

    #[test]
    fn strip_tags_matches_the_dex_pattern() {
        assert_eq!(strip_tags("<b>剧一</b>"), "剧一");
        assert_eq!(strip_tags("  <p>a</p><i>b</i> "), "ab");
        assert_eq!(strip_tags("no tags"), "no tags");
    }

    #[test]
    fn split_hosts_are_different_by_design() {
        // 实测：读侧没有 index 路径（404）⇒ 这两个 base 不能互换
        assert_ne!(BASE_STORE, BASE_READ);
        assert!(DOMAIN_TABLE.contains("neptune.qmplaylet.com"));
    }

    // Registration and input contracts.

    #[test]
    fn registered_with_exact_reference_class() {
        assert!(crate::csp::is_implemented("csp_ShortQimao"));
    }

    #[test]
    fn class_name_is_exact() {
        assert_eq!(ShortQimao::CLASS, "ShortQimao");
    }

    #[test]
    fn client_builder_turns_off_proxy() {
        let src = crate::csp::shared::impl_src_only(include_str!("short_qimao.rs"));
        let t = src.find(".timeout(TIMEOUT)").expect("必须有 timeout");
        let n = src.find(".no_proxy()").expect("★ 必须有 .no_proxy()");
        assert!(t < n);
    }

    #[test]
    fn search_is_declared_supported() {
        assert!(ShortQimao::new().supports_search());
    }

    #[tokio::test]
    async fn empty_inputs_are_rejected_before_network() {
        let s = ShortQimao::new();
        assert!(s.detail(" ", "").await.is_err());
        assert!(s.search("  ", 1, "").await.is_err());
        assert!(s.play("", "not-a-url", "").await.is_err());
        assert!(s.list("", 1, "").await.is_err());
    }
}

// AppRJ 的目录地址来自配置；每个选集保留上游声明的解析接口、请求头和播放数据。
// 不附加宿主弹幕代理（appdanmu），也不补充默认解析服务。

use async_trait::async_trait;
use serde_json::Value;

use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

#[path = "app_rj_playback.rs"]
mod playback;

/// 表单协议使用的签名参数。
pub const SIGN_KEY: &str = "7gp0bnd2sr85ydii2j32pcypscoc4w6c7g5spl";
/// 目录请求和未单独指定请求头的播放请求使用的 UA。
pub const APP_UA: &str = "okhttp-okgo/jeasonlzy";

const P_TOP_TYPE: &str = "/v3/type/top_type";
const P_TYPE_SEARCH: &str = "/v3/home/type_search";
const P_SEARCH: &str = "/v3/home/search";
const P_VOD_DETAILS: &str = "/v3/home/vod_details";

/// 本地分类表独立于首页预取结果。
pub fn cats() -> Vec<CspCategory> {
    [
        ("1", "电影"),
        ("2", "电视剧"),
        ("3", "综艺"),
        ("4", "动漫"),
        ("5", "纪录片"),
    ]
    .iter()
    .map(|(i, n)| CspCategory {
        id: (*i).to_string(),
        name: (*n).to_string(),
    })
    .collect()
}

// ═══════════════════════════════════════════════════════════════════════
//  纯函数层（签名 / 解析；全部可离线测）
// ═══════════════════════════════════════════════════════════════════════

/// 返回补零的小写十六进制摘要。
pub fn md5_hex(s: &str) -> String {
    use md5::{Digest, Md5};
    let mut h = Md5::new();
    h.update(s.as_bytes());
    let d = h.finalize();
    let mut out = String::with_capacity(32);
    for b in d {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

/// 表单时间戳以秒为单位。
pub fn sign_of(timestamp: &str) -> String {
    md5_hex(&format!("{SIGN_KEY}{timestamp}"))
}

pub fn ts_secs() -> u64 {
    use std::time::{SystemTime, UNIX_EPOCH};
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// 接口基址支持对象的 url 字段、JSON 字符串和裸 URL。
pub fn base_of(ext: &str) -> Result<String, String> {
    let t = ext.trim();
    if t.is_empty() {
        return Err("ext 里没有接口地址".to_string());
    }
    if let Ok(Value::Object(o)) = serde_json::from_str::<Value>(t) {
        if let Some(u) = o.get("url").and_then(|x| x.as_str()).filter(|s| !s.trim().is_empty()) {
            return Ok(u.trim().trim_end_matches('/').to_string());
        }
        return Err("ext 对象缺少有效的 url 字段".to_string());
    }
    if let Ok(Value::String(s)) = serde_json::from_str::<Value>(t) {
        let s = s.trim().trim_end_matches('/');
        return if s.is_empty() {
            Err("ext 字符串是空".to_string())
        } else {
            Ok(s.to_string())
        };
    }
    if t.starts_with("http") {
        return Ok(t.trim_end_matches('/').to_string());
    }
    Err("ext 应为包含 url 的 JSON 对象或接口地址".to_string())
}

/// 上游判据：**只有 `code == 1` 是成功**；缺 `code` 必须 Err
///
/// Public errors retain structural facts without upstream text or a diagnosis.
pub fn ensure_ok<'a>(v: &'a Value, _what: &str) -> Result<&'a Value, String> {
    match v.get("code").and_then(|c| c.as_i64()) {
        Some(1) => Ok(v),
        Some(c @ (401 | 403)) => Err(format!(
            "上游返回 code={c}，当前请求被拒绝，请切换来源"
        )),
        Some(c) => Err(format!(
            "上游返回 code={c}，请稍后重试或切换来源"
        )),
        None => Err("上游响应里没有 code 字段，请稍后重试或切换来源".to_string()),
    }
}

/// `data.list[]` → 条目；**0 条 ⇒ Err**
pub fn items_of(v: &Value, what: &str) -> Result<Vec<CspItem>, String> {
    ensure_ok(v, what)?;
    let arr = v
        .pointer("/data/list")
        .and_then(|l| l.as_array())
        .ok_or_else(|| {
            format!(
                "上游 {what} 的 data.list 取不到（data 键：{:?}）",
                v.pointer("/data")
                    .and_then(|d| d.as_object())
                    .map(|o| o.keys().take(8).cloned().collect::<Vec<_>>())
                    .unwrap_or_default()
            )
        })?;
    let out: Vec<CspItem> = arr
        .iter()
        .filter_map(|o| {
            let id = o.get("vod_id").map(|x| x.to_string().trim_matches('"').to_string())?;
            let title = o.get("vod_name").and_then(|x| x.as_str())?.trim().to_string();
            if id.is_empty() || title.is_empty() {
                return None;
            }
            Some(CspItem {
                id,
                title,
                cover: o
                    .get("vod_pic")
                    .and_then(|x| x.as_str())
                    .filter(|s| !s.trim().is_empty())
                    .map(|s| s.trim().to_string()),
                subtitle: o
                    .get("vod_remarks")
                    .and_then(|x| x.as_str())
                    .filter(|s| !s.trim().is_empty())
                    .map(|s| s.trim().to_string()),
            })
        })
        .collect();
    if out.is_empty() {
        return Err(format!(
            "上游 {what} 的 data.list 解析出 0 条（list 有 {} 项）",
            arr.len()
        ));
    }
    Ok(out)
}

/// 从 data.list 提取分类，空数组不能当作有效的分类表。
pub fn cats_of(v: &Value) -> Result<Vec<CspCategory>, String> {
    ensure_ok(v, "分类")?;
    let arr = v
        .pointer("/data/list")
        .and_then(|l| l.as_array())
        .ok_or_else(|| "上游分类响应里取不到 data.list".to_string())?;
    let out: Vec<CspCategory> = arr
        .iter()
        .filter_map(|o| {
            let id = o.get("type_id").map(|x| x.to_string().trim_matches('"').to_string())?;
            let name = o.get("type_name").and_then(|x| x.as_str())?.trim().to_string();
            if id.is_empty() || name.is_empty() {
                return None;
            }
            Some(CspCategory { id, name })
        })
        .collect();
    if out.is_empty() {
        return Err(format!("上游分类解析出 0 个（list 有 {} 项）", arr.len()));
    }
    Ok(out)
}

/// Parse detail and retain a self-contained recipe for every selected episode.
/// The versioned id includes the existing direct-episode delimiter; legacy ids
/// remain readable by split_ep_id and the playback adapter.
pub fn detail_of(v: &Value, id: &str) -> Result<CspDetail, String> {
    ensure_ok(v, "详情")?;
    let d = v.get("data").ok_or_else(|| "详情响应里没有 data".to_string())?;
    let title = d
        .get("vod_name")
        .and_then(|x| x.as_str())
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(id)
        .trim()
        .to_string();
    let eps = playback::episodes(d, id)?;
    if eps.is_empty() {
        return Err(format!("上游详情 {id} 的 vod_play_list 解析出 0 集（键名或结构可能变了）"));
    }
    Ok(CspDetail {
        id: id.to_string(),
        title,
        cover: d.get("vod_pic").and_then(|x| x.as_str()).map(String::from),
        description: d
            .get("vod_content")
            .or_else(|| d.get("vod_blurb"))
            .and_then(|x| x.as_str())
            .filter(|s| !s.trim().is_empty())
            .map(|s| s.trim().to_string()),
        episodes: eps,
    })
}

/// `vod_play_list[]` → `[(线路名, [(集名, url, nid, parse_url)])]`
pub fn play_lines_of(d: &Value) -> Vec<(String, Vec<(String, String, String, String)>)> {
    playback::compatibility_lines(d)
}

/// 兼容结构化选集和旧格式 `{vodId}@{flag}|{idx}|{nid}|{parse_url}|{url}`。
/// 旧格式只切分前四个分隔符，保留播放数据内的竖线。
pub fn split_ep_id(ep: &str) -> Option<(String, String, usize, String, String, String)> {
    if let Some(recipe) = playback::structured(ep) {
        return Some((recipe.content, recipe.line, recipe.index, recipe.nid,
            recipe.parsers.first().cloned().unwrap_or_default(), recipe.value));
    }
    let (vid, rest) = ep.split_once('@')?;
    let mut it = rest.splitn(5, '|');
    let flag = it.next()?.to_string();
    let idx: usize = it.next()?.parse().ok()?;
    let nid = it.next().unwrap_or("").to_string();
    let parse_url = it.next().unwrap_or("").to_string();
    let url = it.next().unwrap_or("").to_string();
    if vid.is_empty() || url.is_empty() {
        return None;
    }
    Some((vid.to_string(), flag, idx, nid, parse_url, url))
}

/// Compose a declared parser prefix and payload. Playback adds the current
/// signature/timestamp and resolves the response before returning a candidate.
pub fn play_request_of(url: &str, parse_url: &str) -> (String, String) {
    if parse_url.trim().is_empty() {
        // ★ **不编一个解析地址** —— 如实交回原串并说明
        (
            url.to_string(),
            "上游未给解析接口（本仓无解析能力位）".to_string(),
        )
    } else {
        // 兼容完整参数前缀、已有查询和不带查询的解析接口。
        let p = parse_url.trim();
        let joiner = if p.ends_with("url=") {
            ""
        } else if p.ends_with('?') || p.ends_with('&') {
            "url="
        } else if p.contains('?') {
            "&url="
        } else {
            "?url="
        };
        (
            format!("{p}{joiner}{url}"),
            "需经解析接口".to_string(),
        )
    }
}

// ═══════════════════════════════════════════════════════════════════════
//  站点实现
// ═══════════════════════════════════════════════════════════════════════

pub struct AppRJ {
    client: super::http_context::CspHttpContext,
}

impl AppRJ {
    pub const CLASS: &'static str = "AppRJ";

    pub fn new() -> Self {
        let client = super::http_context::CspHttpContext::new(|| reqwest::Client::builder()
            // Ignore environment proxies; an injected context applies the app's policy.
            .no_proxy()
            .referer(false)
            .user_agent(APP_UA)
            .timeout(std::time::Duration::from_secs(20))
        );
        Self { client }
    }

    /// 目录接口统一使用表单 POST。
    async fn post_form(&self, base: &str, path: &str, fields: Vec<(String, String)>) -> Result<Value, String> {
        let ts = ts_secs().to_string();
        let sign = sign_of(&ts);
        let mut form: Vec<(String, String)> = fields;
        form.push(("timestamp".to_string(), ts));
        form.push(("sign".to_string(), sign));
        let url = format!("{}{path}", base.trim_end_matches('/'));
        let resp = self
            .client
            .client()?
            .post(&url)
            .header(reqwest::header::REFERER, format!("{}/", base.trim_end_matches('/')))
            .form(&form) // reqwest 的 `.form()` = application/x-www-form-urlencoded
            .send()
            .await
            .map_err(|_| "请求上游失败，请稍后重试或切换来源".to_string())?;
        let status = resp.status();
        // A received status is authoritative even when its error body is unreadable.
        if !status.is_success() {
            let action = if matches!(status.as_u16(), 401 | 403) {
                "当前请求被拒绝，请切换来源"
            } else {
                "请稍后重试或切换来源"
            };
            return Err(format!("上游返回 HTTP {status}，{action}"));
        }
        let body = resp
            .text()
            .await
            .map_err(|_| "读取上游响应失败，请稍后重试或切换来源".to_string())?;
        serde_json::from_str(&body)
            .map_err(|_| "上游响应不是合法 JSON，请稍后重试或切换来源".to_string())
    }
}

impl Default for AppRJ {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl CspSite for AppRJ {
    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy { self.client.set_discovery_proxy(proxy); }
        true
    }
    fn needs_ext(&self) -> bool { true }

    fn set_http_context(&self, proxy: std::sync::Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.client.set_proxy(proxy, provider);
    }

    fn class(&self) -> &'static str {
        Self::CLASS
    }

    /// 首页预取失败不影响本地分类。
    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let categories = cats();
        let items = match base_of(ext) {
            Ok(base) => match self.post_form(&base, P_TOP_TYPE, vec![]).await {
                Ok(v) => items_of(&v, "首页").unwrap_or_default(),
                Err(_) => Vec::new(),
            },
            Err(_) => Vec::new(),
        };
        Ok(CspHome { categories, items })
    }

    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let base = base_of(ext)?;
        if tid.trim().is_empty() {
            return Err("分类 id 不能为空（上游 `type_search` 需要 type_id）".to_string());
        }
        let v = self
            .post_form(
                &base,
                P_TYPE_SEARCH,
                vec![
                    ("type_id".into(), tid.trim().to_string()),
                    ("page".into(), page.to_string()),
                    ("limit".into(), "12".into()),
                    ("area".into(), String::new()),
                    ("lang".into(), String::new()),
                    ("class".into(), String::new()),
                    ("year".into(), String::new()),
                    ("extend".into(), String::new()),
                ],
            )
            .await?;
        Ok(CspList {
            items: items_of(&v, &format!("分类 {tid}"))?,
            page,
            page_count: None,
            total: None,
        })
    }

    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let base = base_of(ext)?;
        let v = self
            .post_form(
                &base,
                P_SEARCH,
                vec![
                    ("keyword".into(), kw.to_string()),
                    ("page".into(), page.to_string()),
                ],
            )
            .await?;
        Ok(CspList {
            items: items_of(&v, "搜索")?,
            page,
            page_count: None,
            total: None,
        })
    }

    fn supports_search(&self) -> bool {
        true
    }

    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        let base = base_of(ext)?;
        let v = self
            .post_form(
                &base,
                P_VOD_DETAILS,
                vec![("vod_id".into(), id.trim().to_string())],
            )
            .await?;
        detail_of(&v, id.trim())
    }

    /// Resolve only the selected recipe through the current application route.
    async fn play(&self, flag: &str, id: &str, _ext: &str) -> Result<Vec<CspPlay>, String> {
        self.resolve_selected(flag, id).await
    }

    async fn play_resolved(
        &self,
        flag: &str,
        id: &str,
        _ext: &str,
    ) -> Result<Vec<(CspPlay, crate::model::StreamOrigin)>, String> {
        self.resolve_selected_with_origin(flag, id).await
    }
}

crate::csp::register_site!(AppRJ);

#[cfg(test)]
#[path = "app_rj_proxy_tests.rs"]
mod proxy_tests;

#[cfg(test)]
#[path = "app_rj_playback_tests.rs"]
mod playback_tests;

#[cfg(test)]
#[path = "app_rj_error_tests.rs"]
mod error_tests;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn md5_is_lowercase_padded_hex() {
        assert_eq!(md5_hex(""), "d41d8cd98f00b204e9800998ecf8427e");
        assert_eq!(md5_hex("abc"), "900150983cd24fb0d6963f7d28e17f72");
        for s in ["", "a", "abc", SIGN_KEY] {
            let h = md5_hex(s);
            assert_eq!(h.len(), 32, "摘要必须补齐到 32 位");
            assert!(h.chars().all(|c| c.is_ascii_hexdigit() && !c.is_uppercase()));
        }
    }

    #[test]
    fn sign_is_md5_of_key_then_seconds_timestamp() {
        // 用固定 timestamp 做**可复算**的判据（不依赖当前时间）
        let ts = "1700000000";
        let expect = md5_hex(&format!("{SIGN_KEY}{ts}"));
        assert!(sign_of(ts) == expect, "时间戳必须按协议顺序参与签名");
        // ★ 顺序不可换
        assert!(sign_of(ts) != md5_hex(&format!("{ts}{SIGN_KEY}")));
        // ★ 秒 vs 毫秒：毫秒串必须得到**不同**的签名（否则说明我没区分）
        let ms = format!("{ts}000");
        assert!(sign_of(ts) != sign_of(&ms));
        // ★ 现行时间戳必须是**10 位**（秒），不是 13 位（毫秒）
        let now = ts_secs();
        assert!(
            (1_600_000_000..2_000_000_000).contains(&now),
            "应为秒级时间戳，实际 {now}"
        );
        let now_str = now.to_string();
        assert_eq!(now_str.len(), 10, "★ 必须是 10 位秒级时间戳：{now_str}");
        // 签名长度
        assert_eq!(sign_of(&now_str).len(), 32);
    }

    #[test]
    fn ext_parsing_and_missing_url_is_error() {
        assert_eq!(base_of(r#"{"url":"https://catalog.invalid"}"#).unwrap(), "https://catalog.invalid");
        assert_eq!(base_of(r#"{"url":"https://catalog.invalid/base/"}"#).unwrap(), "https://catalog.invalid/base");
        assert_eq!(base_of(r#""http://catalog.invalid""#).unwrap(), "http://catalog.invalid");
        assert_eq!(base_of("https://catalog.invalid/").unwrap(), "https://catalog.invalid");
        // ★ 缺 url ⇒ Err（不许默认到一个猜的站）
        let e = base_of(r#"{"foo":1}"#).expect_err("★ 对象缺 url 必须 Err");
        assert!(e.contains("url"), "{e}");
        assert!(base_of("").is_err());
        assert!(base_of(r#""""#).is_err());
        let error = base_of("not-an-address-private-fixture").unwrap_err();
        assert!(!error.contains("private-fixture"));
    }

    #[test]
    fn empty_parses_are_errors() {
        let empty: Value = serde_json::from_str(r#"{"code":1,"data":{"list":[]}}"#).unwrap();
        assert!(items_of(&empty, "搜索").is_err(), "★ 0 条必须 Err");
        assert!(cats_of(&empty).is_err(), "★ 0 分类必须 Err");

        let no_list: Value = serde_json::from_str(r#"{"code":1,"data":{}}"#).unwrap();
        let e = items_of(&no_list, "搜索").expect_err("★ 缺 data.list 必须 Err");
        assert!(e.contains("data.list"), "{e}");

        let no_ep: Value =
            serde_json::from_str(r#"{"code":1,"data":{"vod_name":"x","vod_play_list":[]}}"#)
                .unwrap();
        let e2 = detail_of(&no_ep, "1").expect_err("★ 0 集必须 Err");
        assert!(e2.contains("0 集"), "{e2}");
    }

    #[test]
    fn non_one_code_and_missing_code_are_errors() {
        let bad: Value = serde_json::from_str(r#"{"code":0,"msg":"no"}"#).unwrap();
        let e = ensure_ok(&bad, "搜索").expect_err("★ code≠1 必须 Err");
        assert!(e.contains("code=0") && !e.contains("no"), "business code remains visible without raw msg");

        let miss: Value = serde_json::from_str(r#""not found""#).unwrap();
        let e2 = ensure_ok(&miss, "搜索").expect_err("★ 缺 code 必须 Err");
        assert!(
            e2.contains("code") && e2.contains("没有") && !e2.contains("sign") && !e2.contains("405"),
            "missing code must report structure without inventing a signature failure"
        );
    }

    #[test]
    fn parses_catalog_and_episode_shapes() {
        use serde_json::json;
        let categories = cats_of(&json!({"code": 1, "data": {"list": [{
            "type_id": 7, "type_name": "示例分类", "extend": ["全部", "分类甲"],
            "area": ["全部"], "lang": ["全部"], "year": ["全部"]
        }]}})).unwrap();
        assert_eq!(categories[0].id, "7");
        assert_eq!(categories[0].name, "示例分类");

        let search = json!({"code": 1, "data": {"list": [{
            "vod_id": 42, "vod_pic": "https://images.invalid/cover.jpg",
            "vod_name": "示例条目", "vod_remarks": "00:01:23", "vod_year": "2040"
        }]}});
        let items = items_of(&search, "搜索").unwrap();
        assert_eq!(items[0].id, "42", "数字 ID 应转为字符串");
        assert_eq!(items[0].title, "示例条目");
        assert_eq!(items[0].subtitle.as_deref(), Some("00:01:23"));

        let detail = json!({"code": 1, "data": {
            "vod_name": "示例条目", "vod_pic": "https://images.invalid/cover.jpg",
            "vod_play_list": [{
                "flag": "a", "name": "线路甲", "sid": 3, "ua": "FixtureUA/1",
                "parse_urls": ["https://parser.invalid/resolve?mode=test&url="],
                "urls": [{"name": "高清", "nid": 1, "form": "a", "url": "opaque-first|part|end"}]
            }, {
                "flag": "b", "name": "线路乙", "parse_urls": [],
                "urls": [{"name": "标清", "nid": 2, "url": "opaque-second|part"}]
            }]
        }});
        let det = detail_of(&detail, "42").unwrap();
        assert_eq!(det.title, "示例条目");
        assert_eq!(det.episodes.len(), 2);
        assert_eq!(det.episodes[0].flag, "线路甲");
        assert_eq!(det.episodes[1].flag, "线路乙");
        let (vid, flag, idx, nid, pu, url) = split_ep_id(&det.episodes[0].id).unwrap();
        assert_eq!(vid, "42");
        assert_eq!(flag, "线路甲");
        assert_eq!(idx, 0);
        assert_eq!(nid, "1");
        assert_eq!(pu, "https://parser.invalid/resolve?mode=test&url=");
        assert_eq!(url, "opaque-first|part|end");
        let (_, _, _, _, parser, value) = split_ep_id(&det.episodes[1].id).unwrap();
        assert!(parser.is_empty());
        assert_eq!(value, "opaque-second|part");
    }

    #[test]
    fn play_request_never_invents_a_parser() {
        for (prefix, expected) in [
            ("/resolve?mode=test&url=", "/resolve?mode=test&url=opaque|part"),
            ("/resolve?", "/resolve?url=opaque|part"),
            ("/resolve", "/resolve?url=opaque|part"),
            ("/resolve?mode=test", "/resolve?mode=test&url=opaque|part"),
            ("/resolve?mode=test&", "/resolve?mode=test&url=opaque|part"),
        ] {
            let (url, hint) = play_request_of("opaque|part", &format!("https://parser.invalid{prefix}"));
            assert_eq!(url, format!("https://parser.invalid{expected}"));
            assert!(hint.contains("解析接口"));
        }
        let (value, hint) = play_request_of("opaque|part", "");
        assert_eq!(value, "opaque|part");
        assert!(hint.contains("未给解析接口"));
        assert!(!hint.contains("http"));
    }

    #[tokio::test]
    async fn segments_validate_their_inputs() {
        let s = AppRJ::new();
        assert!(s.supports_search(), "★ 搜索是真做的");
        // 分类来自内嵌常量 ⇒ 无 ext 也应给得出
        let h = s.home("").await.expect("home 不该 Err（分类是常量）");
        assert!(!h.categories.is_empty(), "★ 分类表不该空");
        // list 缺 tid ⇒ Err
        let e = s.list("", 1, r#"{"url":"http://catalog.invalid"}"#).await.expect_err("空 tid 必须 Err");
        assert!(e.contains("type_id") || e.contains("不能为空"), "{e}");
        // play 形态不对 ⇒ Err
        let e2 = s.play("", "42", "").await.expect_err("裸 vodId 必须 Err");
        assert!(e2.contains("形态"), "{e2}");
        // A legacy direct-media recipe remains readable without network work.
        let p = s.play("", "42@线路一|0|1||https://media.invalid/direct.m3u8", "")
            .await.expect("legacy direct media should stay usable");
        assert_eq!(p[0].url, "https://media.invalid/direct.m3u8");
        assert_eq!(p[0].headers, vec![("User-Agent".into(), APP_UA.into())]);
    }

    #[test]
    fn no_danmaku_proxy_and_no_hardcoded_parser_key() {
        let adapter = include_str!("app_rj.rs").split("#[cfg(test)]").next().unwrap();
        assert!(adapter.contains("appdanmu"), "需注明未提供宿主弹幕代理");
        for source in [adapter, include_str!("app_rj_playback.rs")] {
            assert!(!source.contains("do=appdanmu"));
            assert!(!source.contains("https://") && !source.contains("http://"));
        }
    }
}

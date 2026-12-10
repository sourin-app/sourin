// ═══════════════════════════════════════════════════════════════════════
//  csp_Mipansou —— 「觅盘」网盘聚合搜索（**纯搜索源**）的 Rust 重写
// ═══════════════════════════════════════════════════════════════════════
//
// 参考实现没有内置地址（逐条列过：
// `.probe/csp24-dex-Mipansou.txt` 里只有 `""`/`quark`/`X-Mipan-Token`/`/api/search`…），
// 它继承 `Lcom/github/catvod/spider/Pan;`，站点由父类 `init(Context, String ext)` 从
// **ext** 取（`site`）。而订阅这条 **没有 ext**：
// ```json
// {"key":"觅盘","name":"🔍觅盘｜网盘搜索","api":"csp_Mipansou","searchable":1,
//  "quickSearch":0,"filterable":0,"timeout":60}      ← 没有 ext ⇒ 没有 host
// ```
// 订阅填入有效地址后才能搜索。此参考条目仍待配置。
//
// # 协议（DEX 方法级常量逐字还原）
// ```text
// search   POST {site}/api/search                       ← `[search]`
//          headers  X-Mipan-Token: <token> · User-Agent · Referer: {site}/
//          body     {"kw":"<关键字>"}                    ← DEX 逐字 `{"kw":"` + kw + `"}`
//          若 body 里出现 `token_required` ⇒ GET {site}/api/token → {"token":…,"ttl":…}
//          取到 token 后**重试一次**
//   响应    data.merged_by_type.{quark|uc|aliyun|baidu|tianyi|123|xunlei|115|guangya|mobile}[]
//           每条 {url, password, note, datetime, …}
// 组合分享链接  `[withPwd]` 的逐字常量：pwd= / password= / code=
//           · 115    → ?password=
//           · guangya→ ?code=
//           · mobile → ?pwd=
//           · 其余   → ?pwd=
// 盘名/图标      `[label]`/`[icon]` 逐字（夸克/UC/阿里/百度/天翼/123/迅雷/115/光鸭/移动）
// ```
//
// # ⚠️ 取证局限（如实写，别当成"实测过"）
// ```text
// 本类**没有真网样本**：没有 host ⇒ 取不到响应。
// 因此 tests 里的响应 fixture 是**由 DEX 常量还原的形状**（`data`→`merged_by_type`→
// `_json` 的分层与字段名），不是真网 body。它证明的是"分层与字段名对得上"，
// 不证明"上游现在这么回" ⇒ 真网一有 host，必须补一条 CSP_LIVE 用例复测。
// ```

use async_trait::async_trait;
use serde_json::Value;
use std::time::Duration;

use super::http_context::{CspHttpContext, bounded_response_text};
use super::pan_sou::{configured_host, merged_map, share_detail, share_play, share_url};
use super::{CspDetail, CspHome, CspItem, CspList, CspPlay, CspSite};

/// DEX `[head]` 的 UA（逐字）
const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
(KHTML, like Gecko) Chrome/151.0.0.0 Safari/537.36";

const TIMEOUT: Duration = Duration::from_secs(20);

/// 一次搜索最多收多少条（纯内存上限，防某天上游一次回几万条）
const MAX_ITEMS: usize = 300;
const MAX_SEARCH_BODY: usize = 2 * 1024 * 1024;
const MAX_TOKEN_BODY: usize = 16 * 1024;

// ── 盘名与图标（DEX `[label]` / `[icon]` 逐字）──
const CLOUDS: &[(&str, &str, &str)] = &[
    (
        "quark",
        "夸克",
        "https://pic7.fukit.cn/autoupload/gE6Y0Af2tjXBCNig6CtNDI12_FRYNb81z6UPhMWD8iI/20260503/LX2y/1200X800/quark.jpg/webp",
    ),
    (
        "uc",
        "UC",
        "https://img.51shazhu.com/autoupload/gE6Y0Af2tjXBCNig6CtNDI12_FRYNb81z6UPhMWD8iI/20260503/kbEn/1200X800/uc.jpg/webp",
    ),
    (
        "aliyun",
        "阿里",
        "https://img.51shazhu.com/autoupload/gE6Y0Af2tjXBCNig6CtNDI12_FRYNb81z6UPhMWD8iI/20260503/8Yr6/1200X800/aliyun.jpg/webp",
    ),
    (
        "baidu",
        "百度",
        "https://img.51shazhu.com/autoupload/g1b6f/20260806/V6JN/1200X800/baidu.jpg/webp",
    ),
    (
        "tianyi",
        "天翼",
        "https://img.51shazhu.com/autoupload/g1b6f/20260807/kltE/1200X800/189.jpg/webp",
    ),
    (
        "123",
        "123",
        "https://img.51shazhu.com/autoupload/g1b6f/20260806/bp2h/1200X800/123.jpg/webp",
    ),
    (
        "xunlei",
        "迅雷",
        "https://img.51shazhu.com/autoupload/gE6Y0Af2tjXBCNig6CtNDI12_FRYNb81z6UPhMWD8iI/20260623/4oPO/1200X800/xunlei.jpg/webp",
    ),
    (
        "115",
        "115",
        "https://img.meituan.net/content/d7da8a8163ebca219968a6f88f5a49097860.webp",
    ),
    (
        "guangya",
        "光鸭",
        "https://img.51shazhu.com/autoupload/gE6Y0Af2tjXBCNig6CtNDI12_FRYNb81z6UPhMWD8iI/20260625/kqrL/1200X800/guangya.jpg/webp",
    ),
    (
        "mobile",
        "移动",
        "https://img.51shazhu.com/autoupload/gE6Y0Af2tjXBCNig6CtNDI12_FRYNb81z6UPhMWD8iI/20260503/D9nT/1200X800/139.jpg/webp",
    ),
];

pub struct Mipansou {
    http: CspHttpContext,
}

impl Mipansou {
    pub const CLASS: &'static str = "Mipansou";

    pub fn new() -> Self {
        Self {
            http: CspHttpContext::new(|| reqwest::Client::builder().user_agent(UA).timeout(TIMEOUT))
                .without_redirects(),
        }
    }

    /// host 只能从 ext 取（DEX 里零 host 字面量；站点由父类 `Pan.init` 从 ext 的 `site` 拿）
    pub fn host_of(ext: &str) -> Option<String> {
        configured_host(ext, &["site", "host", "url"])
    }

    pub(crate) fn need_host(ext: &str) -> Result<String, String> {
        Self::host_of(ext).ok_or_else(|| {
            "觅盘待配置：请在订阅的 ext 中填写有效的 site（HTTP 或 HTTPS 地址）".into()
        })
    }

    /// Only the server's challenge field or a plain challenge body requests a token.
    pub fn needs_token(body: &str) -> bool {
        if body.trim() == "token_required" {
            return true;
        }
        let Ok(value) = crate::tvbox::parse_loose_json(body) else {
            return false;
        };
        value.as_str() == Some("token_required") || ["error", "message", "msg", "code"]
            .iter().any(|key| value.get(*key).and_then(Value::as_str) == Some("token_required"))
    }

    async fn post_search(
        &self,
        client: &reqwest::Client,
        host: &str,
        keyword: &str,
        token: Option<&reqwest::header::HeaderValue>,
    ) -> Result<(reqwest::StatusCode, String), String> {
        let url = format!("{host}/api/search");
        self.http.check_url(&url)?;
        let mut req = client.post(&url)
            .header(reqwest::header::REFERER, format!("{host}/"))
            .json(&serde_json::json!({"kw": keyword}));
        if let Some(t) = token {
            req = req.header("X-Mipan-Token", t.clone());
        }
        let resp = req
            .send()
            .await
            .map_err(|e| format!("network: 觅盘搜索请求失败：{}", e.without_url()))?;
        let status = resp.status();
        if !status.is_success() && !matches!(status.as_u16(), 401 | 403) {
            return Err(format!("network: 觅盘搜索返回 HTTP {}", status.as_u16()));
        }
        Ok((status, response_text(resp, MAX_SEARCH_BODY).await?))
    }

    /// `GET {host}/api/token` → `{"token":"…","ttl":N}`
    async fn fetch_token(
        &self, client: &reqwest::Client, host: &str,
    ) -> Result<reqwest::header::HeaderValue, String> {
        let url = format!("{host}/api/token");
        self.http.check_url(&url)?;
        let resp = client.get(&url)
            .header(reqwest::header::REFERER, format!("{host}/"))
            .send()
            .await
            .map_err(|e| format!("network: 觅盘令牌请求失败：{}", e.without_url()))?;
        if !resp.status().is_success() {
            return Err(format!("network: 觅盘令牌请求返回 HTTP {}", resp.status().as_u16()));
        }
        let text = response_text(resp, MAX_TOKEN_BODY).await?;
        let v = crate::tvbox::parse_loose_json(&text)
            .map_err(|_| "parse: 觅盘令牌响应不是有效 JSON")?;
        let mut token = v.get("token")
            .and_then(|t| t.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .and_then(|s| reqwest::header::HeaderValue::from_str(s).ok())
            .ok_or("parse: 觅盘令牌响应缺少有效 token")?;
        token.set_sensitive(true);
        Ok(token)
    }
}

impl Default for Mipansou {
    fn default() -> Self {
        Self::new()
    }
}

async fn response_text(response: reqwest::Response, limit: usize) -> Result<String, String> {
    bounded_response_text(response, limit, "觅盘").await
}

fn icon_of(cloud: &str) -> Option<&'static str> {
    CLOUDS
        .iter()
        .find(|(k, _, _)| *k == cloud)
        .map(|(_, _, url)| *url)
}

fn label_of(cloud: &str) -> &str {
    CLOUDS
        .iter()
        .find(|(k, _, _)| *k == cloud)
        .map(|(_, name, _)| *name)
        .unwrap_or(cloud)
}

/// 把提取码拼进分享链接（DEX `[withPwd]` 逐字：115→`password=`、光鸭→`code=`、其余→`pwd=`）
pub fn with_pwd(url: &str, cloud: &str, pwd: &str) -> String {
    let pwd = pwd.trim();
    let Ok(mut parsed) = reqwest::Url::parse(url) else {
        return url.to_string();
    };
    let has_pwd = |key: &str| ["pwd", "password", "passcode", "code"].contains(&key);
    if pwd.is_empty() || parsed.query_pairs().any(|(key, _)| has_pwd(&key))
        || parsed.fragment().is_some_and(|fragment| {
            fragment.split('&').filter_map(|part| part.split_once('=')).any(|(key, _)| has_pwd(key))
        }) {
        return url.to_string();
    }
    let key = match cloud {
        "115" => "password",
        "guangya" => "code",
        _ => "pwd",
    };
    parsed.query_pairs_mut().append_pair(key, pwd);
    parsed.into()
}

/// `data.merged_by_type` → 条目列表（DEX 的分层：`data` → `merged_by_type` → 每家盘一个数组）
///
/// # 为什么按 CLOUDS 的固定顺序遍历（而不是直接遍历 JSON 的键）
/// ```text
/// 上游把"盘"放在一个 object 里，object 的键序由 JSON 实现决定（不保证稳定）。
/// DEX `[<clinit>]` 里盘名是**固定顺序**的常量表 ⇒ 这里照着排，
/// 让"同一份响应每次渲染顺序一致"（用户不会看到列表忽左忽右）。
/// 表外但可识别的网盘追加在末尾。
/// ```
pub fn parse_merged(v: &Value) -> Vec<CspItem> {
    let Some(map) = merged_map(v) else {
        return Vec::new();
    };
    let mut out: Vec<CspItem> = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut push_cloud = |cloud: &str, arr: &[Value], out: &mut Vec<CspItem>| {
        for it in arr {
            if out.len() >= MAX_ITEMS {
                return;
            }
            let Some((url, _)) = it.get("url").and_then(Value::as_str).and_then(share_url) else {
                continue;
            };
            let pwd = it
                .get("password")
                .and_then(|p| p.as_str())
                .unwrap_or_default();
            let url = with_pwd(url.as_str(), cloud, pwd);
            if !seen.insert(url.clone()) {
                continue;
            }
            let title = it
                .get("note")
                .and_then(|n| n.as_str())
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| format!("{}（无标题）", label_of(cloud)));
            out.push(CspItem {
                id: format!("mipansou:{}", serde_json::json!([&url, &title, cloud])),
                title,
                cover: icon_of(cloud).map(|s| s.to_string()),
                subtitle: it
                    .get("datetime")
                    .and_then(|d| d.as_str())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty()),
            });
        }
    };
    for (cloud, _, _) in CLOUDS {
        if let Some(arr) = map.get(*cloud).and_then(|a| a.as_array()) {
            push_cloud(cloud, arr, &mut out);
        }
    }
    // 表外的盘：追加（上游加盘时不许静默丢）
    for (cloud, arr) in map {
        if CLOUDS.iter().any(|(k, _, _)| *k == cloud.as_str()) {
            continue;
        }
        if let Some(arr) = arr.as_array() {
            push_cloud(cloud.as_str(), arr, &mut out);
        }
    }
    out
}

crate::csp::register_site!(Mipansou);

#[async_trait]
impl CspSite for Mipansou {
    fn class(&self) -> &'static str {
        Self::CLASS
    }

    fn set_http_context(&self, proxy: std::sync::Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.http.set_proxy(proxy, provider);
    }

    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy {
            self.http.set_discovery_proxy(proxy);
        }
        true
    }

    fn needs_ext(&self) -> bool { true }

    fn is_search_only(&self) -> bool { true }

    fn validate_config(&self, ext: &str) -> Result<(), String> {
        Self::need_host(ext).map(drop)
    }

    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        // 先把"缺 host"说清楚（这比"没有分类"更根本）
        let _ = Self::need_host(ext)?;
        Err("Mipansou 是纯搜索源（DEX 只有 search）：没有分类表".to_string())
    }

    async fn list(&self, tid: &str, _page: u32, ext: &str) -> Result<CspList, String> {
        let _ = Self::need_host(ext)?;
        Err(format!("Mipansou 是纯搜索源，没有分类列表（收到 tid={tid}）"))
    }

    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let kw = kw.trim();
        if kw.is_empty() {
            return Err("搜索关键词为空".to_string());
        }
        let host = Self::need_host(ext)?;
        if page > 1 {
            return Ok(CspList { page, page_count: Some(1), ..Default::default() });
        }
        let client = self.http.client().map_err(|e| format!("network: 觅盘 {e}"))?;
        let (mut status, mut text) = self.post_search(&client, &host, kw, None).await?;
        if Self::needs_token(&text) {
            let token = self.fetch_token(&client, &host).await?;
            (status, text) = self.post_search(&client, &host, kw, Some(&token)).await?;
            if Self::needs_token(&text) {
                return Err("network: 觅盘服务重新要求令牌，搜索未通过".into());
            }
        }
        if !status.is_success() {
            return Err(format!("network: 觅盘搜索返回 HTTP {}", status.as_u16()));
        }
        let v = crate::tvbox::parse_loose_json(&text)
            .map_err(|_| "parse: 觅盘搜索结果不是有效 JSON")?;
        if let Some(code) = v.get("code").and_then(Value::as_i64).filter(|code| *code != 200) {
            return Err(format!("network: 觅盘搜索接口返回 code={code}"));
        }
        let items = parse_merged(&v);
        if items.is_empty() && merged_map(&v).is_none() {
            return Err("parse: 觅盘搜索结果缺少 data.merged_by_type".into());
        }
        let total = items.len() as u64;
        Ok(CspList {
            items,
            page: 1,
            page_count: Some(1),
            total: Some(total),
        })
    }

    fn supports_search(&self) -> bool {
        true
    }

    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        Self::need_host(ext)?;
        share_detail(id, "mipansou:", icon_of)
    }

    async fn play(&self, flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        Self::need_host(ext)?;
        share_play(flag, id)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// ⚠️ **不是真网响应**（本类无 host，取不到）：这是按 DEX 常量还原的**分层与字段名**
    /// （`data` → `merged_by_type` → 每家盘一个数组；条目里有 url/password/note/datetime）
    const SHAPE_FIXTURE: &str = r#"{"code":200,"data":{"merged_by_type":{
        "quark":[{"url":"https://pan.quark.cn/s/90e6692f0e25","password":"","note":"三体 全集 4K","datetime":"2026-10-01 10:00:00"}],
        "baidu":[{"url":"https://pan.baidu.com/s/1ROthCWgXlaMvGQeb_EmPBA","password":"i5e4","note":"三体 1080P","datetime":"2026-09-30 09:00:00"}]
    }}}"#;

    #[test]
    fn class_name_is_exact() {
        assert_eq!(Mipansou::CLASS, "Mipansou");
    }

    #[test]
    fn registers_as_a_configured_search_source() {
        let site = crate::csp::route("csp_Mipansou").unwrap();
        assert!(site.needs_ext() && site.is_search_only());
        assert!(site.validate_config("").unwrap_err().contains("待配置"));
    }

    #[test]
    fn host_only_comes_from_ext() {
        assert_eq!(
            Mipansou::host_of(r#"{"site":"https://mipan.example.com/"}"#).as_deref(),
            Some("https://mipan.example.com")
        );
        assert_eq!(
            Mipansou::host_of(r#"{"url":"https://u.example.com"}"#).as_deref(),
            Some("https://u.example.com")
        );
        // 订阅这条就是没有 ext
        assert_eq!(Mipansou::host_of(""), None);
        assert_eq!(Mipansou::host_of("{}"), None);
        assert_eq!(Mipansou::host_of(r#"{"site":"not-a-url"}"#), None);
    }

    #[tokio::test]
    async fn merged_by_type_is_parsed_in_the_dex_cloud_order() {
        let v = crate::tvbox::parse_loose_json(SHAPE_FIXTURE).unwrap();
        let source = Mipansou::new();
        let ext = r#"{"site":"https://mipan.example.com"}"#;
        let items = parse_merged(&v);
        assert_eq!(items.len(), 2);
        // CLOUDS 的固定顺序是 quark 在 baidu 之前（DEX `[<clinit>]`）
        assert_eq!(source.detail(&items[0].id, ext).await.unwrap().episodes[0].id,
            "https://pan.quark.cn/s/90e6692f0e25");
        assert_eq!(items[0].title, "三体 全集 4K");
        assert!(items[0]
            .cover
            .as_deref()
            .unwrap_or_default()
            .contains("quark.jpg"));
        // 百度那条带提取码 ⇒ 必须拼进 URL（DEX `[withPwd]`）
        assert_eq!(
            source.detail(&items[1].id, ext).await.unwrap().episodes[0].id,
            "https://pan.baidu.com/s/1ROthCWgXlaMvGQeb_EmPBA?pwd=i5e4"
        );
        assert_eq!(items[1].subtitle.as_deref(), Some("2026-09-30 09:00:00"));
    }

    #[test]
    fn pwd_key_differs_per_cloud() {
        assert_eq!(
            with_pwd("https://pan.quark.cn/s/a", "quark", "x1"),
            "https://pan.quark.cn/s/a?pwd=x1"
        );
        assert_eq!(
            with_pwd("https://115.com/s/a", "115", "x1"),
            "https://115.com/s/a?password=x1"
        );
        assert_eq!(
            with_pwd("https://www.guangyapan.com/s/a", "guangya", "x1"),
            "https://www.guangyapan.com/s/a?code=x1"
        );
        assert_eq!(
            with_pwd("https://caiyun.139.com/w/i/a", "mobile", "x1"),
            "https://caiyun.139.com/w/i/a?pwd=x1"
        );
        // 已经有 pwd 的不重复拼
        assert_eq!(
            with_pwd("https://pan.baidu.com/s/1abc?pwd=old", "baidu", "new"),
            "https://pan.baidu.com/s/1abc?pwd=old"
        );
        // 没提取码 ⇒ 原样
        assert_eq!(
            with_pwd("https://pan.quark.cn/s/a", "quark", "  "),
            "https://pan.quark.cn/s/a"
        );
    }

    #[test]
    fn empty_merged_container_is_not_the_same_as_a_missing_one() {
        let empty =
            crate::tvbox::parse_loose_json(r#"{"code":200,"data":{"merged_by_type":{}}}"#).unwrap();
        assert!(parse_merged(&empty).is_empty());
        assert!(
            empty
                .get("data")
                .and_then(|d| d.get("merged_by_type"))
                .and_then(|m| m.as_object())
                .is_some(),
            "★ 容器在 ⇒ 真没结果"
        );
        let broken = crate::tvbox::parse_loose_json(r#"{"code":500,"msg":"err"}"#).unwrap();
        assert!(
            broken
                .get("data")
                .and_then(|d| d.get("merged_by_type"))
                .is_none(),
            "★ 容器不在 ⇒ 接口改版（search 里会 Err）"
        );
    }

    #[test]
    fn token_required_is_detected_from_the_body() {
        assert!(Mipansou::needs_token(r#"{"error":"token_required"}"#));
        assert!(!Mipansou::needs_token(
            r#"{"code":200,"data":{"merged_by_type":{}}}"#
        ));
    }

    #[tokio::test]
    async fn every_segment_reports_the_missing_host() {
        let s = Mipansou::new();
        for e in [
            s.home("").await.err(),
            s.list("1", 1, "").await.err(),
            s.search("三体", 1, "").await.err(),
            s.detail("x", "").await.err(),
            s.play("夸克", "https://pan.quark.cn/s/a", "").await.err(),
        ] {
            let msg = e.expect("无 host 必须 Err");
            assert!(msg.contains("ext"), "{msg}");
            assert!(msg.contains("待配置"), "{msg}");
        }
    }

    #[tokio::test]
    async fn play_refuses_non_share_ids() {
        let s = Mipansou::new();
        let e = s
            .play(
                "夸克",
                "https://example.com/a.m3u8",
                r#"{"site":"https://h.example.com"}"#,
            )
            .await
            .expect_err("★ 非分享页必须 Err");
        assert!(e.contains("有效的网盘分享地址"), "{e}");
    }

    #[tokio::test]
    async fn authenticated_search_stops_at_redirect() {
        use axum::{http::StatusCode, response::IntoResponse};
        let fixture = super::super::http_context::test_support::serve(|request| {
            match request.uri.path() {
                "/api/token" => r#"{"token":"fixture-token"}"#.into_response(),
                "/api/search" if request.headers.contains_key("x-mipan-token") => (
                    StatusCode::TEMPORARY_REDIRECT,
                    [("location", "http://different.invalid/other")],
                ).into_response(),
                "/api/search" => (StatusCode::UNAUTHORIZED, r#"{"error":"token_required"}"#).into_response(),
                _ => panic!("search must stop at redirect"),
            }
        }).await;
        let site = Mipansou::new();
        site.discovery_proxy(Some(reqwest::Proxy::all(&fixture.url).unwrap()));
        let error = site.search("example", 1, r#"{"site":"http://source.invalid"}"#).await.unwrap_err();
        assert!(error.contains("HTTP 307"), "{error}");
        assert_eq!(fixture.hits.lock().unwrap().len(), 3);
    }
}

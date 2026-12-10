// ═══════════════════════════════════════════════════════════════════════
//  csp_JuheSo —— 「聚合」网盘搜索（**纯搜索源**）的 Rust 重写
// ═══════════════════════════════════════════════════════════════════════
//
// # 参考条目与旧地址的取证
// ```text
// ① 订阅里这 1 站   ✓（{"key":"聚合","api":"csp_JuheSo","searchable":1}）
// ② 有可用 host     ✓（DEX `[E]` 硬编码 https://so.n13.club）
// ③ 真网取到数据     ✗ ★ 缺的是这一条：host 的 DNS **不存在**
// ```
//
// # 第 ③ 条的取证（2026-10-27 直连，**不是"我打错了"**）
// ```text
// $ curl -sS --noproxy '*' -m 25 -A <Chrome UA> \
//     'https://so.n13.club/api/search.php?kw=三体&format=merged&page_size=50&page=1'
//   curl: (6) Could not resolve host: so.n13.club
//
// ⇒ 换公共解析器复核（排除本机 DNS 被劫持/污染这种"假死"）：
// $ curl -sS --noproxy '*' 'https://dns.alidns.com/resolve?name=so.n13.club&type=A'
//   {"Status":3, …,"Authority":[{"name":"club.", … "data":"ns1.dns.nic.club. …"}]}
//     ★ Status=3 = **NXDOMAIN**（权威侧说这个域名不存在，不是超时、不是 5xx）
// $ nslookup n13.club → *** Non-existent domain      ← 连父域 n13.club 都不存在
// ```
// ⇒ 站点是**整体下线**（父域没了），不是"风控壳页"也不是"要带某个头"。
//   适配器需要用户明确配置可用的 `ext.site`，不会自动请求旧地址。
//
// # 协议（DEX `[E]` = searchContent 逐字）
// ```text
// GET {host}/api/search.php?kw=<关键字>&format=merged&page_size=50&page=1
//     请求头只有 User-Agent（DEX 里没有 Referer / Origin）
// 响应 { "code":200, "data":{ "merged_by_type":{ "aliyun":[…], "quark":[…], … } } }
//      条目键：vod_id / url / vod_name / note / vod_remarks / datetime / vod_pic
//      ★ DEX 里还有 `_json`：`merged_by_type` 可能是**一段 JSON 字符串**
// ```
// ★ DEX 只提供了旧地址，参考订阅没有 ext。
//
// # ⚠️ 取证局限
// ```text
// 没有真网响应可取 ⇒ tests 的 fixture 是**由 DEX 常量还原的形状**，不是真网 body。
// 域名活过来后，第一件事是补一条 CSP_LIVE 用例（真取一次 merged_by_type）。
// ```

use async_trait::async_trait;
use serde_json::Value;
use std::collections::HashSet;
use std::time::Duration;

use super::http_context::{CspHttpContext, bounded_response_text};
use super::pan_sou::{configured_host, share_detail, share_play, share_url};
use super::{CspDetail, CspHome, CspItem, CspList, CspPlay, CspSite};

/// DEX `[E]` 的 UA（逐字）
const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
(KHTML, like Gecko) Chrome/151.0.0.0 Safari/537.36";

const TIMEOUT: Duration = Duration::from_secs(20);
const MAX_SEARCH_BODY: usize = 2 * 1024 * 1024;

/// DEX 逐字：`&format=merged&page_size=50&page=1`
const QUERY_TAIL: &str = "&format=merged&page_size=50&page=1";

const MAX_ITEMS: usize = 300;

// ── 盘名/图标（DEX `[E]`/`[getCloudIcon]` 逐字；多一个 guangya）──
const CLOUDS: &[(&str, &str, &str)] = &[
    (
        "aliyun",
        "阿里",
        "https://img.51shazhu.com/autoupload/gE6Y0Af2tjXBCNig6CtNDI12_FRYNb81z6UPhMWD8iI/20260503/8Yr6/1200X800/aliyun.jpg/webp",
    ),
    (
        "quark",
        "夸克",
        "https://img.51shazhu.com/autoupload/g1b6f/20260807/bsds/1200X800/quark.jpg/webp",
    ),
    (
        "uc",
        "UC",
        "https://img.51shazhu.com/autoupload/gE6Y0Af2tjXBCNig6CtNDI12_FRYNb81z6UPhMWD8iI/20260503/kbEn/1200X800/uc.jpg/webp",
    ),
    (
        "baidu",
        "百度",
        "https://img.51shazhu.com/autoupload/g1b6f/20260806/V6JN/1200X800/baidu.jpg/webp",
    ),
    (
        "xunlei",
        "迅雷",
        "https://img.51shazhu.com/autoupload/gE6Y0Af2tjXBCNig6CtNDI12_FRYNb81z6UPhMWD8iI/20260623/4oPO/1200X800/xunlei.jpg/webp",
    ),
    (
        "guangya",
        "光鸭",
        "https://img.51shazhu.com/autoupload/gE6Y0Af2tjXBCNig6CtNDI12_FRYNb81z6UPhMWD8iI/20260625/kqrL/1200X800/guangya.jpg/webp",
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
        "mobile",
        "移动",
        "https://img.51shazhu.com/autoupload/gE6Y0Af2tjXBCNig6CtNDI12_FRYNb81z6UPhMWD8iI/20260503/D9nT/1200X800/139.jpg/webp",
    ),
    (
        "115",
        "115",
        "https://img.meituan.net/content/d7da8a8163ebca219968a6f88f5a49097860.webp",
    ),
];

pub struct JuheSo {
    http: CspHttpContext,
}

impl JuheSo {
    pub const CLASS: &'static str = "JuheSo";

    pub fn new() -> Self {
        Self {
            http: CspHttpContext::new(|| reqwest::Client::builder().user_agent(UA).timeout(TIMEOUT)),
        }
    }

    fn host_of(ext: &str) -> Option<String> {
        configured_host(ext, &["site", "host"])
    }

    pub(crate) fn need_host(ext: &str) -> Result<String, String> {
        Self::host_of(ext).ok_or_else(|| {
            "聚合网盘搜索待配置：请在订阅的 ext 中填写有效的 site（HTTP 或 HTTPS 地址）".into()
        })
    }

    /// 搜索 URL（DEX 逐字拼法：`?kw=` + kw + `&format=merged&page_size=50&page=1`）
    pub fn search_url(host: &str, kw: &str) -> String {
        format!(
            "{host}/api/search.php?kw={}{QUERY_TAIL}",
            urlencoding::encode(kw)
        )
    }
}

impl Default for JuheSo {
    fn default() -> Self {
        Self::new()
    }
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

/// `merged_by_type`：对象或（DEX 的 `_json`）一段 JSON 字符串
pub fn merged_map(v: &Value) -> Option<serde_json::Map<String, Value>> {
    let raw = v.get("data")?.get("merged_by_type")?;
    if let Some(m) = raw.as_object() {
        return Some(m.clone());
    }
    let s = raw.as_str()?;
    crate::tvbox::parse_loose_json(s).ok()?.as_object().cloned()
}

/// 解析成条目（键名照 DEX `[E]` 逐字：url / note / vod_name / vod_remarks / datetime）
pub fn parse_merged(v: &Value) -> Vec<CspItem> {
    let Some(map) = merged_map(v) else {
        return Vec::new();
    };
    let mut out: Vec<CspItem> = Vec::new();
    let mut seen = HashSet::new();
    let mut push = |cloud: &str, arr: &[Value], out: &mut Vec<CspItem>| {
        for it in arr {
            if out.len() >= MAX_ITEMS {
                return;
            }
            let Some((mut url, _)) = it.get("url").and_then(Value::as_str).and_then(share_url) else {
                continue;
            };
            if !url.query_pairs().any(|(key, _)| key == "pwd") {
                if let Some(password) = it.get("password").and_then(Value::as_str)
                    .map(str::trim).filter(|password| !password.is_empty()) {
                    url.query_pairs_mut().append_pair("pwd", password);
                }
            }
            if !seen.insert(url.to_string()) {
                continue;
            }
            let title = it
                .get("note")
                .and_then(|n| n.as_str())
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .or_else(|| {
                    it.get("vod_name")
                        .and_then(|n| n.as_str())
                        .map(|s| s.trim().to_string())
                        .filter(|s| !s.is_empty())
                })
                .unwrap_or_else(|| format!("{}（无标题）", label_of(cloud)));
            let subtitle = it
                .get("datetime")
                .and_then(|d| d.as_str())
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .or_else(|| {
                    it.get("vod_remarks")
                        .and_then(|d| d.as_str())
                        .map(|s| s.trim().to_string())
                        .filter(|s| !s.is_empty())
                });
            out.push(CspItem {
                id: format!("juheso:{}", serde_json::json!([url.as_str(), &title, cloud])),
                title,
                cover: icon_of(cloud).map(|s| s.to_string()),
                subtitle,
            });
        }
    };
    for (cloud, _, _) in CLOUDS {
        if let Some(arr) = map.get(*cloud).and_then(|a| a.as_array()) {
            push(cloud, arr, &mut out);
        }
    }
    // 表外的盘：追加（上游加盘时不许静默丢）
    for (cloud, arr) in map {
        if CLOUDS.iter().any(|(k, _, _)| *k == cloud.as_str()) {
            continue;
        }
        if let Some(arr) = arr.as_array() {
            push(cloud.as_str(), arr, &mut out);
        }
    }
    out
}

crate::csp::register_site!(JuheSo);

#[async_trait]
impl CspSite for JuheSo {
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
        Self::need_host(ext)?;
        Err("JuheSo 是纯搜索源（DEX 只有 search）：没有分类表".to_string())
    }

    async fn list(&self, tid: &str, _page: u32, ext: &str) -> Result<CspList, String> {
        Self::need_host(ext)?;
        Err(format!("JuheSo 是纯搜索源，没有分类列表（收到 tid={tid}）"))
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
        let url = Self::search_url(&host, kw);
        self.http.check_url(&url)?;
        let resp = self
            .http.client().map_err(|e| format!("network: 聚合网盘搜索 {e}"))?
            .get(&url)
            .send()
            .await
            .map_err(|e| format!("network: 聚合网盘搜索请求失败：{}", e.without_url()))?;
        let status = resp.status();
        if !status.is_success() {
            return Err(format!("network: 聚合网盘搜索返回 HTTP {}", status.as_u16()));
        }
        let text = bounded_response_text(resp, MAX_SEARCH_BODY, "聚合网盘搜索").await?;
        let v = crate::tvbox::parse_loose_json(&text)
            .map_err(|_| "parse: 聚合网盘搜索结果不是有效 JSON")?;
        let code = v.get("code").and_then(|c| c.as_i64()).unwrap_or(200);
        if code != 200 {
            return Err(format!("network: 聚合网盘搜索接口返回 code={code}"));
        }
        let items = parse_merged(&v);
        if items.is_empty() && merged_map(&v).is_none() {
            return Err("parse: 聚合网盘搜索结果缺少 data.merged_by_type".into());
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
        share_detail(id, "juheso:", icon_of)
    }

    async fn play(&self, flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        Self::need_host(ext)?;
        share_play(flag, id)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const CONFIG: &str = r#"{"site":"https://fixture.invalid/juhe"}"#;

    /// ⚠️ 不是真网响应（host NXDOMAIN ⇒ 取不到）：按 DEX 常量还原的分层与字段名
    const SHAPE_FIXTURE: &str = r#"{"code":200,"data":{"merged_by_type":{
        "aliyun":[{"url":"https://www.alipan.com/s/abc","note":"三体 4K","datetime":"2026-10-01"}],
        "guangya":[{"url":"https://www.guangyapan.com/s/g1","note":"三体 光鸭","datetime":"2026-09-29"}],
        "115":[{"url":"https://115.com/s/xyz","note":"三体 115","datetime":"2026-09-28"}]
    }}}"#;

    #[test]
    fn class_name_is_exact() {
        assert_eq!(JuheSo::CLASS, "JuheSo");
    }

    #[test]
    fn registers_as_configured_search_only() {
        let site = crate::csp::route("csp_JuheSo").unwrap();
        assert!(site.needs_ext() && site.is_search_only() && site.supports_search());
        assert!(site.validate_config("").unwrap_err().contains("待配置"));
        assert!(site.validate_config(CONFIG).is_ok());
    }

    #[test]
    fn host_requires_explicit_http_configuration() {
        assert_eq!(JuheSo::host_of(""), None);
        assert_eq!(JuheSo::host_of("{}"), None);
        assert_eq!(
            JuheSo::host_of(r#"{"site":"https://so2.example.com/"}"#).as_deref(),
            Some("https://so2.example.com")
        );
        assert_eq!(JuheSo::host_of(r#"{"site":"https://user@example.com/"}"#), None);
        assert_eq!(JuheSo::host_of(r#"{"site":"https://example.com/?key=abc"}"#), None);
        assert_eq!(JuheSo::host_of(r#"{"site":"nope"}"#), None);
    }

    #[test]
    fn search_url_matches_the_dex_shape_verbatim() {
        assert_eq!(
            JuheSo::search_url("https://so.n13.club", "三体"),
            "https://so.n13.club/api/search.php?kw=%E4%B8%89%E4%BD%93&format=merged&page_size=50&page=1"
        );
    }

    #[test]
    fn merged_by_type_is_parsed_with_cloud_labels_and_icons() {
        let v = crate::tvbox::parse_loose_json(SHAPE_FIXTURE).unwrap();
        let items = parse_merged(&v);
        assert_eq!(items.len(), 3);
        let detail = share_detail(&items[0].id, "juheso:", icon_of).unwrap();
        assert_eq!(detail.episodes[0].id, "https://www.alipan.com/s/abc");
        assert_eq!(items[0].title, "三体 4K");
        assert_eq!(items[0].subtitle.as_deref(), Some("2026-10-01"));
        assert!(items[0].cover.as_deref().unwrap_or_default().contains("aliyun.jpg"));
        // 光鸭（DEX 里多出来的那家）也要有名字与图标
        assert!(items[1].cover.as_deref().unwrap_or_default().contains("guangya.jpg"));
        assert!(items[2].cover.as_deref().unwrap_or_default().contains("meituan.net"));
    }

    #[test]
    fn merged_by_type_may_arrive_as_a_json_string() {
        let inner = r#"{"quark":[{"url":"https://pan.quark.cn/s/str","note":"字符串形态"}]}"#;
        let outer = format!(
            r#"{{"code":200,"data":{{"merged_by_type":{}}}}}"#,
            serde_json::Value::String(inner.to_string())
        );
        let v = crate::tvbox::parse_loose_json(&outer).unwrap();
        let items = parse_merged(&v);
        assert_eq!(items.len(), 1, "★ 字符串形态必须也认（DEX 的 `_json`）");
        let detail = share_detail(&items[0].id, "juheso:", icon_of).unwrap();
        assert_eq!(detail.episodes[0].id, "https://pan.quark.cn/s/str");
    }

    #[test]
    fn missing_container_is_distinguishable_from_an_empty_one() {
        let empty =
            crate::tvbox::parse_loose_json(r#"{"code":200,"data":{"merged_by_type":{}}}"#).unwrap();
        assert!(parse_merged(&empty).is_empty());
        assert!(merged_map(&empty).is_some(), "★ 容器在 ⇒ 真没结果");
        let broken = crate::tvbox::parse_loose_json(r#"{"code":404}"#).unwrap();
        assert!(merged_map(&broken).is_none(), "★ 容器不在 ⇒ Err 路径");
    }

    #[tokio::test]
    async fn search_only_source_reports_what_it_does_not_have() {
        let s = JuheSo::new();
        let h = s.home(CONFIG).await.expect_err("没有 homeContent");
        assert!(h.contains("纯搜索源"), "{h}");
        let l = s.list("1", 1, CONFIG).await.expect_err("没有 categoryContent");
        assert!(l.contains("没有分类列表"), "{l}");
        // 空关键词在网络前就拦掉（否则会打到死域名上，错误文案会误导成"网络问题"）
        assert!(s.search("  ", 1, "").await.is_err());
        assert!(s.search("三体", 2, CONFIG).await.unwrap().items.is_empty());
    }

    #[tokio::test]
    async fn play_refuses_non_share_ids() {
        let s = JuheSo::new();
        let e = s
            .play("夸克", "https://example.com/s/pan.quark.cn", CONFIG)
            .await
            .expect_err("★ 非分享页必须 Err");
        assert!(e.contains("缺少有效的网盘分享地址"), "{e}");
        let ok = s
            .play("夸克", "https://pan.quark.cn/s/abc", CONFIG)
            .await
            .expect("分享页应可用");
        assert_eq!(ok[0].label.as_deref(), Some("夸克"));
        assert!(s.play("阿里", "https://www.alipan.com/s/abc", CONFIG).await
            .unwrap_err().starts_with("unsupported:"));
    }

    #[test]
    fn detail_preserves_search_metadata_and_escapes_share_password() {
        let result = serde_json::json!({"data":{"merged_by_type":{"quark":[
            {"url":"https://pan.quark.cn/s/abc", "note":"选集验收", "password":"a+b&c"},
            {"url":"https://pan.quark.cn/s/abc?pwd=a%2Bb%26c"},
            {"url":"https://example.com/s/pan.quark.cn"}
        ]}}});
        let items = parse_merged(&result);
        assert_eq!(items.len(), 1);
        let detail = share_detail(&items[0].id, "juheso:", icon_of).unwrap();
        assert_eq!(detail.title, "选集验收");
        assert_eq!(detail.cover, items[0].cover);
        assert_eq!(detail.episodes[0].id, "https://pan.quark.cn/s/abc?pwd=a%2Bb%26c");
    }
}

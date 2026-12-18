//! Configured PanSou search. The reference adapter gets `pansouUrl` from its local
//! `/peizhi.json`; Sourin accepts an explicit subscription `ext` instead.

use async_trait::async_trait;
use serde_json::Value;
use std::time::Duration;

use super::http_context::CspHttpContext;
use super::{CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};
use crate::pan::{self, PanKind};

/// DEX 里的 UA（`[E]` / `[F]` 逐字）
const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
(KHTML, like Gecko) Chrome/151.0.0.0 Safari/537.36";

const TIMEOUT: Duration = Duration::from_secs(20);

/// DEX 逐字的云盘清单（顺序也是逐字）
pub const CLOUD_TYPES: &str = "aliyun,quark,uc,baidu,tianyi,123,xunlei,mobile,115";

const MAX_ITEMS: usize = 300;

const ICON_ALI: &str =
    "https://img.51shazhu.com/autoupload/gE6Y0Af2tjXBCNig6CtNDI12_FRYNb81z6UPhMWD8iI/20260503/8Yr6/1200X800/aliyun.jpg/webp";
const ICON_QUARK: &str =
    "https://img.51shazhu.com/autoupload/g1b6f/20260807/bsds/1200X800/quark.jpg/webp";
const ICON_UC: &str =
    "https://img.51shazhu.com/autoupload/gE6Y0Af2tjXBCNig6CtNDI12_FRYNb81z6UPhMWD8iI/20260503/kbEn/1200X800/uc.jpg/webp";
const ICON_BAIDU: &str =
    "https://img.51shazhu.com/autoupload/g1b6f/20260806/V6JN/1200X800/baidu.jpg/webp";
const ICON_XUNLEI: &str =
    "https://img.51shazhu.com/autoupload/gE6Y0Af2tjXBCNig6CtNDI12_FRYNb81z6UPhMWD8iI/20260623/4oPO/1200X800/xunlei.jpg/webp";
const ICON_TIANYI: &str =
    "https://img.51shazhu.com/autoupload/g1b6f/20260807/kltE/1200X800/189.jpg/webp";
const ICON_123: &str =
    "https://img.51shazhu.com/autoupload/g1b6f/20260806/bp2h/1200X800/123.jpg/webp";
const ICON_MOBILE: &str =
    "https://img.51shazhu.com/autoupload/gE6Y0Af2tjXBCNig6CtNDI12_FRYNb81z6UPhMWD8iI/20260503/D9nT/1200X800/139.jpg/webp";
const ICON_115: &str = "https://img.meituan.net/content/d7da8a8163ebca219968a6f88f5a49097860.webp";

pub struct PanSou {
    http: CspHttpContext,
}

impl PanSou {
    pub const CLASS: &'static str = "PanSou";

    pub fn new() -> Self {
        Self {
            http: CspHttpContext::new(|| reqwest::Client::builder().user_agent(UA).timeout(TIMEOUT)),
        }
    }

    /// host：ext 的 `pansouUrl` 优先（DEX 里这个键名逐字），退到 `site`/`host`
    pub fn host_of(ext: &str) -> Option<String> {
        configured_host(ext, &["pansouUrl", "site", "host"])
    }

    pub(crate) fn need_host(ext: &str) -> Result<String, String> {
        Self::host_of(ext).ok_or_else(|| {
            "盘搜待配置：请在订阅的 ext 中填写有效的 pansouUrl（HTTP 或 HTTPS 地址）".into()
        })
    }

    /// 搜索 URL（DEX 逐字：`/api/search?kw=` + kw + `&cloud_types=` + 9 家）
    pub fn search_url(host: &str, kw: &str) -> String {
        format!(
            "{host}/api/search?kw={}&cloud_types={CLOUD_TYPES}",
            urlencoding::encode(kw)
        )
    }
}

impl Default for PanSou {
    fn default() -> Self {
        Self::new()
    }
}

fn icon_of(cloud: &str) -> Option<&'static str> {
    match cloud {
        "aliyun" => Some(ICON_ALI),
        "quark" => Some(ICON_QUARK),
        "uc" => Some(ICON_UC),
        "baidu" => Some(ICON_BAIDU),
        "xunlei" => Some(ICON_XUNLEI),
        "tianyi" => Some(ICON_TIANYI),
        "123" => Some(ICON_123),
        "mobile" => Some(ICON_MOBILE),
        "115" => Some(ICON_115),
        _ => None,
    }
}

/// `merged_by_type` 可能是**对象**，也可能是**一段 JSON 字符串**（DEX 里的 `_json`）
pub fn merged_map(v: &Value) -> Option<serde_json::Map<String, Value>> {
    let raw = v.get("data")?.get("merged_by_type")?;
    if let Some(m) = raw.as_object() {
        return Some(m.clone());
    }
    let s = raw.as_str()?;
    let parsed = crate::tvbox::parse_loose_json(s).ok()?;
    parsed.as_object().cloned()
}

/// 解析成条目（`url`/`note`/`source`/`vod_name` 逐字按 DEX `[F]` 读的键）
pub fn parse_merged(v: &Value) -> Vec<CspItem> {
    let Some(map) = merged_map(v) else {
        return Vec::new();
    };
    let mut out: Vec<CspItem> = Vec::new();
    let mut seen = std::collections::HashSet::new();
    // 顺序按 DEX 的 cloud_types 串（用户看到的顺序稳定）
    for cloud in CLOUD_TYPES.split(',') {
        let Some(arr) = map.get(cloud).and_then(|a| a.as_array()) else {
            continue;
        };
        for it in arr {
            if out.len() >= MAX_ITEMS {
                return out;
            }
            let Some((mut url, _)) = it.get("url").and_then(Value::as_str).and_then(share_url) else {
                continue;
            };
            if pan::parse_share(url.as_str()).pwd_in_url.is_none() {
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
                .unwrap_or_else(|| format!("{cloud}（无标题）"));
            let subtitle = it
                .get("source")
                .and_then(|s| s.as_str())
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .or_else(|| {
                    it.get("vod_remarks")
                        .and_then(|s| s.as_str())
                        .map(|s| s.trim().to_string())
                        .filter(|s| !s.is_empty())
                });
            out.push(CspItem {
                id: format!("pansou:{}", serde_json::json!([url.as_str(), &title, cloud])),
                title,
                cover: icon_of(cloud).map(|s| s.to_string()),
                subtitle,
            });
        }
    }
    out
}

pub(super) fn configured_host(ext: &str, keys: &[&str]) -> Option<String> {
    let config = crate::tvbox::parse_loose_json(ext).ok()?;
    keys.iter().find_map(|key| {
        let url = reqwest::Url::parse(config.get(*key)?.as_str()?.trim()).ok()?;
        (matches!(url.scheme(), "http" | "https") && url.host_str().is_some()
            && url.username().is_empty() && url.password().is_none()
            && url.query().is_none() && url.fragment().is_none())
            .then(|| url.as_str().trim_end_matches('/').to_string())
    })
}

pub(super) fn share_url(text: &str) -> Option<(reqwest::Url, PanKind)> {
    let url = reqwest::Url::parse(text.trim()).ok()?;
    if !matches!(url.scheme(), "http" | "https") || !url.username().is_empty()
        || url.password().is_some() {
        return None;
    }
    let mut share_target = url.clone();
    share_target.set_query(None);
    let share = pan::parse_share(share_target.as_str());
    let path = url.path();
    if share.kind == PanKind::Caiyun {
        let has_caiyun_path = path.starts_with("/w/i/")
            || path.starts_with("/m/i/")
            || url.fragment().is_some_and(|f| f.starts_with("/w/i/") || f.starts_with("/m/i/"));
        if !has_caiyun_path {
            return None;
        }
    } else {
        if !(path.starts_with("/s/") || path.starts_with("/t/")) {
            return None;
        }
        share_target.set_fragment(None);
    }
    let share = if share.kind == PanKind::Caiyun { share } else { pan::parse_share(share_target.as_str()) };
    if share.kind == PanKind::Unknown || share.share_id.is_empty() {
        return None;
    }
    if matches!(share.kind, PanKind::Quark | PanKind::Uc)
        && super::pan_share_play::parse_share_page(url.as_str()).is_none() {
        return None;
    }
    Some((url, share.kind))
}

pub(super) fn share_detail(
    id: &str, prefix: &str, cover_for: impl Fn(&str) -> Option<&'static str>,
) -> Result<CspDetail, String> {
    let (raw_url, title, cloud) = if let Some(metadata) = id.strip_prefix(prefix) {
        serde_json::from_str::<(String, String, String)>(metadata)
            .map_err(|_| "parse: 网盘搜索条目无效，请重新搜索".to_string())?
    } else {
        (id.to_string(), String::new(), String::new())
    };
    let (url, kind) = share_url(&raw_url).ok_or("条目缺少有效的网盘分享地址")?;
    let title = if title.is_empty() { kind.display().to_string() } else { title };
    Ok(CspDetail {
        id: id.to_string(),
        title,
        cover: cover_for(&cloud).map(str::to_owned),
        episodes: vec![CspEpisode {
            id: url.to_string(),
            title: "查看分享文件".into(),
            flag: kind.display().into(),
        }],
        ..Default::default()
    })
}

pub(super) fn share_play(flag: &str, id: &str) -> Result<Vec<CspPlay>, String> {
    let (url, kind) = share_url(id).ok_or("剧集缺少有效的网盘分享地址")?;
    if !matches!(kind, PanKind::Quark | PanKind::Uc | PanKind::Baidu | PanKind::Xunlei | PanKind::Caiyun) {
        return Err(format!("unsupported: {}的分享播放尚未接入", kind.display()));
    }
    // CspProvider resolves the share using its selected episode and account context.
    Ok(vec![CspPlay {
        url: url.to_string(),
        headers: Vec::new(),
        label: (!flag.is_empty()).then(|| flag.to_string()),
    }])
}

crate::csp::register_site!(PanSou);

#[async_trait]
impl CspSite for PanSou {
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
        let _ = Self::need_host(ext)?;
        Err("PanSou 是纯搜索源（DEX 只有 search）：没有分类表".to_string())
    }

    async fn list(&self, tid: &str, _page: u32, ext: &str) -> Result<CspList, String> {
        let _ = Self::need_host(ext)?;
        Err(format!("PanSou 是纯搜索源，没有分类列表（收到 tid={tid}）"))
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
            .http.client().map_err(|e| format!("network: 盘搜 {e}"))?
            .get(&url)
            .send()
            .await
            .map_err(|e| format!("network: 盘搜搜索请求失败：{}", e.without_url()))?;
        let status = resp.status();
        if !status.is_success() {
            return Err(format!("network: 盘搜搜索返回 HTTP {}", status.as_u16()));
        }
        let text = resp.text().await
            .map_err(|e| format!("network: 读取盘搜搜索结果失败：{}", e.without_url()))?;
        let v = crate::tvbox::parse_loose_json(&text)
            .map_err(|_| "parse: 盘搜搜索结果不是有效 JSON".to_string())?;
        let code = v.get("code").and_then(|c| c.as_i64()).unwrap_or(200);
        if code != 200 {
            return Err(format!("network: 盘搜搜索接口返回 code={code}"));
        }
        let items = parse_merged(&v);
        if items.is_empty() && merged_map(&v).is_none() {
            // ★ 容器不在 ⇒ 接口改版（不是"没这个片"）
            return Err("parse: 盘搜搜索结果缺少 data.merged_by_type".into());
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
        share_detail(id, "pansou:", icon_of)
    }

    async fn play(&self, flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        Self::need_host(ext)?;
        share_play(flag, id)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// ⚠️ 不是真网响应（无 pansouUrl ⇒ 取不到）：按 DEX 常量还原的分层与字段名
    const SHAPE_FIXTURE: &str = r#"{"code":200,"data":{"merged_by_type":{
        "aliyun":[{"url":"https://www.alipan.com/s/abc","note":"三体 4K 阿里","source":"源A"}],
        "quark":[{"url":"https://pan.quark.cn/s/90e6","note":"三体 1080P","source":"源B"}],
        "115":[{"url":"https://115.com/s/xyz","note":"三体 原盘","source":"源C"}]
    }}}"#;

    #[test]
    fn class_name_is_exact() {
        assert_eq!(PanSou::CLASS, "PanSou");
    }

    #[test]
    fn registers_only_as_a_configured_search_source() {
        let site = crate::csp::route("csp_PanSou").unwrap();
        assert!(site.needs_ext());
        assert!(site.is_search_only());
        assert!(site.validate_config("").is_err());
    }

    #[test]
    fn host_comes_from_pansou_url_then_site() {
        assert_eq!(
            PanSou::host_of(r#"{"pansouUrl":"https://p.example.com/"}"#).as_deref(),
            Some("https://p.example.com")
        );
        // pansouUrl 优先于 site
        assert_eq!(
            PanSou::host_of(r#"{"site":"https://s.example.com","pansouUrl":"https://p.example.com"}"#)
                .as_deref(),
            Some("https://p.example.com")
        );
        assert_eq!(
            PanSou::host_of(r#"{"site":"https://s.example.com"}"#).as_deref(),
            Some("https://s.example.com")
        );
        assert_eq!(PanSou::host_of(""), None);
        assert_eq!(PanSou::host_of("{}"), None);
        assert_eq!(PanSou::host_of(r#"{"pansouUrl":"https://x.invalid/?key=a"}"#), None);
        assert_eq!(PanSou::host_of(r#"{"pansouUrl":"https://user@x.invalid"}"#), None);
    }

    #[test]
    fn search_url_keeps_the_dex_cloud_types_verbatim() {
        assert_eq!(
            PanSou::search_url("https://p.example.com", "三体"),
            "https://p.example.com/api/search?kw=%E4%B8%89%E4%BD%93&cloud_types=aliyun,quark,uc,baidu,tianyi,123,xunlei,mobile,115"
        );
        assert!(CLOUD_TYPES.contains("115") && CLOUD_TYPES.contains("mobile"));
    }

    #[test]
    fn merged_by_type_object_is_parsed_in_cloud_order() {
        let v = crate::tvbox::parse_loose_json(SHAPE_FIXTURE).unwrap();
        let items = parse_merged(&v);
        assert_eq!(items.len(), 3);
        // DEX 的 cloud_types 顺序：aliyun 在 quark 之前，115 在最后
        assert_eq!(items[0].title, "三体 4K 阿里");
        assert_eq!(items[0].subtitle.as_deref(), Some("源A"));
        assert_eq!(items[1].title, "三体 1080P");
        assert_eq!(items[2].title, "三体 原盘");
        assert!(items[1].cover.as_deref().unwrap_or_default().contains("quark.jpg"));
    }

    /// ★ DEX 里的 `_json`：`merged_by_type` 有可能是一段 **JSON 字符串**
    #[test]
    fn merged_by_type_may_arrive_as_a_json_string() {
        let inner = r#"{"quark":[{"url":"https://pan.quark.cn/s/str","note":"字符串形态"}]}"#;
        let outer = format!(r#"{{"code":200,"data":{{"merged_by_type":{}}}}}"#,
            serde_json::Value::String(inner.to_string()));
        let v = crate::tvbox::parse_loose_json(&outer).unwrap();
        let items = parse_merged(&v);
        assert_eq!(items.len(), 1, "★ 字符串形态必须也认（DEX 的 `_json`）");
        assert_eq!(items[0].title, "字符串形态");
    }

    #[test]
    fn missing_container_is_not_the_same_as_an_empty_one() {
        let empty =
            crate::tvbox::parse_loose_json(r#"{"code":200,"data":{"merged_by_type":{}}}"#).unwrap();
        assert!(parse_merged(&empty).is_empty());
        assert!(merged_map(&empty).is_some(), "★ 容器在 ⇒ 真没结果");
        let broken = crate::tvbox::parse_loose_json(r#"{"code":500}"#).unwrap();
        assert!(merged_map(&broken).is_none(), "★ 容器不在 ⇒ Err 路径");
    }

    #[tokio::test]
    async fn every_segment_reports_the_missing_pansou_url() {
        let s = PanSou::new();
        for e in [
            s.home("").await.err(),
            s.list("1", 1, "").await.err(),
            s.search("三体", 1, "").await.err(),
            s.detail("x", "").await.err(),
            s.play("夸克", "https://pan.quark.cn/s/a", "").await.err(),
        ] {
            let msg = e.expect("无 host 必须 Err");
            assert!(msg.contains("pansouUrl"), "{msg}");
            assert!(msg.contains("待配置"), "{msg}");
        }
    }

    #[tokio::test]
    async fn play_refuses_non_share_ids() {
        let s = PanSou::new();
        let e = s
            .play(
                "夸克",
                "https://example.com/a.m3u8",
                r#"{"pansouUrl":"https://p.example.com"}"#,
            )
            .await
            .expect_err("★ 非分享页必须 Err");
        assert!(e.contains("有效的网盘分享地址"), "{e}");
    }

    #[test]
    fn share_links_are_validated_on_the_actual_host_and_path() {
        assert!(share_url("https://pan.quark.cn/s/valid").is_some());
        for bad in [
            "https://pan.quark.cn.invalid/s/no",
            "https://unrelated.invalid/?u=https://pan.quark.cn/s/no",
            "https://pan.quark.cn@unrelated.invalid/s/no",
            "https://pan.quark.cn/redirect/s/no",
            "https://pan.quark.cn/s/",
        ] {
            assert!(share_url(bad).is_none(), "{bad}");
        }
    }
}

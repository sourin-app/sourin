//! Pomo's current numeric detail routes and the legacy .html routes from its CSP.
use async_trait::async_trait;
use regex::Regex;
use std::collections::HashSet;
use std::sync::{Arc, OnceLock};

use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};
use super::sao_huo::attr_of;
use super::libvio::strip_tags;

const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0 Safari/537.36";
const CATEGORIES: &[(&str, &str)] = &[
    ("latest", "最新"), ("huayurm", "华语热门"), ("jiating", "家庭影院"),
    ("donghuadadiany", "动画大电影"), ("lengmenjiapian", "冷门佳片"),
    ("paihangbang", "TOP250"), ("sort/12", "蓝光原盘"), ("dianshiju", "剧集"),
];

pub struct Pomo {
    client: super::http_context::CspHttpContext,
}

impl Pomo {
    pub const CLASS: &'static str = "Pomo";

    pub fn new() -> Self {
        Self { client: super::http_context::CspHttpContext::new(|| reqwest::Client::builder()
            .user_agent(UA).timeout(std::time::Duration::from_secs(15)).no_proxy()) }
    }

    fn base(ext: &str) -> Result<reqwest::Url, String> {
        let config = if ext.trim().is_empty() { serde_json::Value::Null }
            else { serde_json::from_str(ext).unwrap_or_else(|_| serde_json::Value::String(ext.into())) };
        let site = config.get("site").unwrap_or(&config);
        let raw = site.as_str().or_else(|| site.as_array()?.first()?.as_str()).unwrap_or("https://pomo.mom");
        let url = reqwest::Url::parse(raw.trim()).map_err(|_| "Pomo 站点地址无效")?;
        if !matches!(url.scheme(), "http" | "https") || url.host_str().is_none()
            || !url.username().is_empty() || url.password().is_some() {
            return Err("Pomo 站点地址无效".into());
        }
        Ok(url)
    }

    async fn get(&self, url: reqwest::Url) -> Result<String, String> {
        let mut response = self.client.client()?.get(url).send().await
            .map_err(|_| "Pomo 页面请求未完成，请检查源连接或代理")?;
        if !response.status().is_success() {
            return Err(format!("Pomo 站点返回 HTTP {}", response.status().as_u16()));
        }
        let mut body = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|_| "Pomo 页面未完整接收")? {
            if body.len() + chunk.len() > 4 * 1024 * 1024 { return Err("Pomo 页面超过读取上限".into()); }
            body.extend_from_slice(&chunk);
        }
        String::from_utf8(body).map_err(|_| "Pomo 页面编码无效".into())
    }
}

fn image_tags() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?is)<img\b[^>]*>").unwrap())
}

fn image_url(tag: &str, base: &reqwest::Url) -> Option<String> {
    ["data-src", "data-original", "src"].iter().find_map(|key| {
        let raw = attr_of(tag, key)?;
        let url = base.join(&raw.replace("&amp;", "&")).ok()?;
        matches!(url.scheme(), "http" | "https").then(|| url.to_string())
    })
}

fn detail_path(path: &str) -> bool {
    let id = path.trim_matches('/');
    let id = id.strip_suffix(".html").unwrap_or(id);
    !id.is_empty() && id.bytes().all(|byte| byte.is_ascii_digit())
}

fn parse_items(html: &str, base: &reqwest::Url) -> Vec<CspItem> {
    static LINKS: OnceLock<Regex> = OnceLock::new();
    let links = LINKS.get_or_init(|| Regex::new(r"(?is)<a\b([^>]*)>(.*?)</a\s*>").unwrap());
    let mut seen = HashSet::new();
    links.captures_iter(html).filter_map(|link| {
        let url = base.join(&attr_of(&link[1], "href")?).ok()?;
        if url.origin() != base.origin() || !detail_path(url.path()) { return None; }
        let image = image_tags().find(&link[2])?;
        let title = strip_tags(&attr_of(image.as_str(), "alt")?);
        if title.is_empty() { return None; }
        let cover = image_url(image.as_str(), base);
        if !seen.insert(url.path().to_string()) { return None; }
        Some(CspItem { id: url.path().into(), title, cover, subtitle: None })
    }).collect()
}

fn parse_detail(html: &str, base: &reqwest::Url, id: &str) -> Result<CspDetail, String> {
    static HEADINGS: OnceLock<Regex> = OnceLock::new();
    static META: OnceLock<Regex> = OnceLock::new();
    static URLS: OnceLock<Regex> = OnceLock::new();
    let headings = HEADINGS.get_or_init(|| Regex::new(r"(?is)<h[12]\b([^>]*)>(.*?)</h[12]\s*>").unwrap());
    let title = headings.captures_iter(html)
        .find(|heading| attr_of(&heading[1], "class").is_some_and(|classes| classes.split_whitespace().any(|c| c == "x-dbjs-title")))
        .or_else(|| headings.captures(html)).map(|heading| strip_tags(&heading[2]))
        .filter(|title| !title.is_empty()).ok_or("Pomo 详情缺少标题，站点结构可能已变化")?;
    let cover = image_tags().find_iter(html).find_map(|image| {
        (strip_tags(&attr_of(image.as_str(), "alt")?) == title).then(|| image_url(image.as_str(), base)).flatten()
    });
    let meta = META.get_or_init(|| Regex::new(r"(?is)<meta\b[^>]*>").unwrap());
    let description = meta.find_iter(html).find_map(|tag| {
        (attr_of(tag.as_str(), "name")?.eq_ignore_ascii_case("description"))
            .then(|| attr_of(tag.as_str(), "content").map(|v| strip_tags(&v))).flatten()
    });
    let urls = URLS.get_or_init(|| Regex::new(r#"https?://[^\s"'<>\\]+"#).unwrap());
    let mut seen = HashSet::new();
    let episodes = urls.find_iter(html).filter_map(|value| {
        let url = value.as_str().replace("&amp;", "&");
        let share = crate::pan::parse_share(&url);
        if share.kind == crate::pan::PanKind::Unknown || share.share_id.is_empty() || !seen.insert(url.clone()) { return None; }
        Some(CspEpisode { id: url, title: format!("{}（分享页）", share.kind.display()), flag: share.kind.display().into() })
    }).collect();
    Ok(CspDetail { id: id.into(), title, cover, description, episodes })
}

fn page_url(base: &reqwest::Url, category: &str, page: u32, keyword: Option<&str>) -> Result<reqwest::Url, String> {
    if !CATEGORIES.iter().any(|(key, _)| *key == category) { return Err("Pomo 分类不存在".into()); }
    let category = if category == "latest" { "" } else { category };
    let path = if page <= 1 { format!("/{category}") }
        else { format!("/{}/page/{page}", category.trim_matches('/')).replace("//", "/") };
    let mut url = base.join(&path).map_err(|_| "Pomo 分类地址无效")?;
    if let Some(keyword) = keyword { url.query_pairs_mut().append_pair("keyword", keyword); }
    Ok(url)
}

fn page_result(html: &str, base: &reqwest::Url, page: u32) -> CspList {
    let has_next = html.contains(&format!("/page/{}", page + 1));
    CspList { items: parse_items(html, base), page, page_count: (!has_next).then_some(page), total: None }
}

#[async_trait]
impl CspSite for Pomo {
    fn class(&self) -> &'static str { Self::CLASS }
    fn supports_search(&self) -> bool { true }
    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy { self.client.set_discovery_proxy(proxy); }
        true
    }
    fn set_http_context(&self, proxy: Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.client.set_proxy(proxy, provider);
    }
    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let base = Self::base(ext)?;
        let html = self.get(base.clone()).await?;
        let items = parse_items(&html, &base);
        if items.is_empty() { return Err("Pomo 首页没有可识别内容，站点结构可能已变化".into()); }
        Ok(CspHome { categories: CATEGORIES.iter().map(|(id, name)| CspCategory {
            id: (*id).into(), name: (*name).into(),
        }).collect(), items })
    }
    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let base = Self::base(ext)?;
        let page = page.max(1);
        let html = self.get(page_url(&base, tid, page, None)?).await?;
        Ok(page_result(&html, &base, page))
    }
    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        if kw.trim().is_empty() { return Err("搜索词为空".into()); }
        let base = Self::base(ext)?;
        let page = page.max(1);
        let html = self.get(page_url(&base, "latest", page, Some(kw.trim()))?).await?;
        Ok(page_result(&html, &base, page))
    }
    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        if !detail_path(id) { return Err("Pomo 详情编号无效，请重新选择".into()); }
        let base = Self::base(ext)?;
        let url = base.join(&format!("/{}", id.trim_matches('/'))).map_err(|_| "Pomo 详情地址无效")?;
        let html = self.get(url).await?;
        parse_detail(&html, &base, id)
    }
    async fn play(&self, _flag: &str, id: &str, _ext: &str) -> Result<Vec<CspPlay>, String> {
        super::pan_share_play::share_page_play(id, UA).map(|play| vec![play])
            .ok_or_else(|| "Pomo 此网盘分享的播放解析尚未接入，请选择已支持的网盘线路".into())
    }
}

crate::csp::register_site!(Pomo);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cards_accept_current_and_legacy_routes_without_navigation_links() {
        let base = reqwest::Url::parse("https://pomo.mom/").unwrap();
        let html = r#"<a href="/3684"><img src="data:image/gif;base64,A" data-src="/cover.png" alt="Film &amp; Name"></a>
            <a href="/3684"><img src="/other.png" alt="duplicate"></a>
            <a href="/123.html"><img src="/legacy.jpg" alt="Old"></a>
            <a href="https://elsewhere.invalid/333"><img alt="Offsite"></a>
            <a href="/sort/12"><img alt="Category"></a>"#;
        let items = parse_items(html, &base);
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].id, "/3684");
        assert_eq!(items[0].title, "Film & Name");
        assert_eq!(items[0].cover.as_deref(), Some("https://pomo.mom/cover.png"));
        assert_eq!(items[1].id, "/123.html");
    }

    #[tokio::test]
    async fn detail_preserves_share_codes_and_hands_play_to_native_resolution() {
        let base = reqwest::Url::parse("https://pomo.mom/").unwrap();
        let html = r#"<meta name="description" content="Synopsis"><img src="/poster.jpg" alt="Film">
            <h2 class="x-dbjs-title">Film</h2><a href="https://pan.quark.cn/s/abc?pwd=1234&amp;x=1">Q</a>
            <a href="https://pan.quark.cn.evil.invalid/s/abc">Bad</a>"#;
        let detail = parse_detail(html, &base, "/7").unwrap();
        assert_eq!(detail.cover.as_deref(), Some("https://pomo.mom/poster.jpg"));
        assert_eq!(detail.episodes.len(), 1);
        assert_eq!(detail.description.as_deref(), Some("Synopsis"));
        let play = Pomo::new().play("", &detail.episodes[0].id, "").await.unwrap();
        assert_eq!(play[0].url, "https://pan.quark.cn/s/abc?pwd=1234&x=1");
        assert!(Pomo::new().detail("../settings", "").await.is_err());
    }

    #[test]
    fn search_and_pagination_keep_query_and_configured_site() {
        let base = Pomo::base(r#"{"site":["https://mirror.invalid"]}"#).unwrap();
        let url = page_url(&base, "latest", 2, Some("a&b 中文")).unwrap();
        assert_eq!(url.host_str(), Some("mirror.invalid"));
        assert_eq!(url.path(), "/page/2");
        assert_eq!(url.query_pairs().next().unwrap().1, "a&b 中文");
        assert!(page_url(&base, "../../bad", 1, None).is_err());
        assert!(crate::csp::route("csp_Pomo").unwrap().discovery_proxy(None));
    }
}

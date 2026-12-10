//! XingGuang's public catalogue uses client-side filtering and pagination.
use async_trait::async_trait;
use regex::Regex;
use std::collections::HashSet;
use std::sync::{Arc, OnceLock};

use super::libvio::strip_tags;
use super::sao_huo::attr_of;
use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0 Safari/537.36";
const CATEGORIES: &[&str] = &["全部", "电影", "电视剧", "动漫", "综艺", "纪录片"];
const PAGE_SIZE: usize = 20;

pub struct XingGuang {
    client: super::http_context::CspHttpContext,
}

impl XingGuang {
    pub const CLASS: &'static str = "XingGuang";

    pub fn new() -> Self {
        Self { client: super::http_context::CspHttpContext::new(|| reqwest::Client::builder()
            .user_agent(UA).timeout(std::time::Duration::from_secs(20)).no_proxy()) }
    }

    fn base(ext: &str) -> Result<reqwest::Url, String> {
        let config: serde_json::Value = if ext.trim().is_empty() { serde_json::Value::Null }
            else { serde_json::from_str(ext).unwrap_or_else(|_| ext.into()) };
        let site = config.get("site").unwrap_or(&config);
        let raw = site.as_str().or_else(|| site.as_array()?.first()?.as_str())
            .unwrap_or("https://xkykmovie.com");
        let url = reqwest::Url::parse(raw.trim()).map_err(|_| "星光站点地址无效")?;
        if !matches!(url.scheme(), "http" | "https") || url.host_str().is_none()
            || !url.username().is_empty() || url.password().is_some() {
            return Err("星光站点地址无效".into());
        }
        Ok(url)
    }

    async fn get(&self, url: reqwest::Url) -> Result<String, String> {
        let mut response = self.client.client()?.get(url).send().await
            .map_err(|_| "network: 星光页面请求未完成，请检查源连接或代理")?;
        if !response.status().is_success() {
            return Err(format!("星光站点返回 HTTP {}", response.status().as_u16()));
        }
        let mut body = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|_| "network: 星光页面未完整接收")? {
            if body.len() + chunk.len() > 8 * 1024 * 1024 { return Err("星光页面超过读取上限".into()); }
            body.extend_from_slice(&chunk);
        }
        String::from_utf8(body).map_err(|_| "星光页面编码无效".into())
    }

    async fn catalogue(&self, ext: &str) -> Result<Vec<Card>, String> {
        let base = Self::base(ext)?;
        let html = self.get(base.join("/explore").map_err(|_| "星光站点地址无效")?).await?;
        parse_cards(&html, &base)
    }
}

struct Card {
    item: CspItem,
    category: String,
    actors: String,
    unreleased: bool,
}

fn valid_id(id: &str) -> bool {
    id.len() == 36 && id.bytes().enumerate().all(|(index, byte)| {
        if matches!(index, 8 | 13 | 18 | 23) { byte == b'-' } else { byte.is_ascii_hexdigit() }
    })
}

fn web_url(base: &reqwest::Url, raw: &str) -> Option<String> {
    let url = base.join(&raw.replace("&amp;", "&")).ok()?;
    (matches!(url.scheme(), "http" | "https") && url.host_str().is_some()
        && url.username().is_empty() && url.password().is_none()).then(|| url.to_string())
}

fn parse_cards(html: &str, base: &reqwest::Url) -> Result<Vec<Card>, String> {
    static ARTICLES: OnceLock<Regex> = OnceLock::new();
    static IMAGES: OnceLock<Regex> = OnceLock::new();
    let articles = ARTICLES.get_or_init(|| Regex::new(r"(?is)<article\b([^>]*)>(.*?)</article\s*>").unwrap());
    let images = IMAGES.get_or_init(|| Regex::new(r"(?is)<img\b[^>]*>").unwrap());
    let mut seen = HashSet::new();
    let mut cards: Vec<_> = articles.captures_iter(html).filter_map(|article| {
        let id = attr_of(&article[1], "data-resource-id")?;
        let title = strip_tags(&attr_of(&article[1], "data-resource-title")?);
        if !valid_id(&id) || title.is_empty() || !seen.insert(id.clone()) { return None; }
        let cover = images.find_iter(&article[2]).find_map(|tag| {
            ["data-src", "data-original", "src"].iter().find_map(|key| {
                web_url(base, &attr_of(tag.as_str(), key)?)
            })
        });
        let subtitle = if attr_of(&article[1], "data-savable").as_deref() == Some("true") {
            Some("网盘资源".into())
        } else if attr_of(&article[1], "data-playable").as_deref() == Some("true") {
            Some("仅网页预览，暂无网盘资源".into())
        } else { Some("待补资源".into()) };
        Some(Card {
            item: CspItem { id, title, cover, subtitle },
            category: attr_of(&article[1], "data-category").unwrap_or_default(),
            actors: strip_tags(&attr_of(&article[1], "data-actors").unwrap_or_default()),
            unreleased: attr_of(&article[1], "data-released").as_deref() == Some("false"),
        })
    }).collect();
    if cards.is_empty() { return Err("星光首页没有可识别内容，站点结构可能已变化".into()); }
    cards.sort_by_key(|card| card.unreleased);
    Ok(cards)
}

fn page_of(cards: Vec<Card>, category: &str, keyword: &str, page: u32) -> CspList {
    let keyword = keyword.trim().to_lowercase();
    let items: Vec<_> = cards.into_iter().filter(|card| {
        (category == "全部" || card.category == category) &&
            (keyword.is_empty() || card.item.title.to_lowercase().contains(&keyword)
                || card.actors.to_lowercase().contains(&keyword))
    }).map(|card| card.item).collect();
    let total = items.len();
    let page = page.max(1);
    CspList {
        items: items.into_iter().skip((page as usize - 1).saturating_mul(PAGE_SIZE)).take(PAGE_SIZE).collect(),
        page, page_count: Some(total.div_ceil(PAGE_SIZE).max(1) as u32), total: Some(total as u64),
    }
}

fn parse_detail(html: &str, base: &reqwest::Url, id: &str) -> Result<CspDetail, String> {
    static H1: OnceLock<Regex> = OnceLock::new();
    static META: OnceLock<Regex> = OnceLock::new();
    static LINKS: OnceLock<Regex> = OnceLock::new();
    let meta = META.get_or_init(|| Regex::new(r"(?is)<meta\b[^>]*>").unwrap());
    let metadata = |key: &str, name: &str| meta.find_iter(html).find_map(|tag| {
        attr_of(tag.as_str(), key).filter(|value| value.eq_ignore_ascii_case(name))?;
        attr_of(tag.as_str(), "content")
    });
    // XingGuang serves its homepage with status 200 for some stale movie IDs.
    if metadata("property", "og:type").as_deref() == Some("website")
        && metadata("property", "og:url")
            .and_then(|raw| base.join(&raw).ok())
            .is_some_and(|url| url.path() == "/")
    {
        return Err("not_found: 星光未找到这部影片，请从目录或搜索结果重新选择".into());
    }
    let h1 = H1.get_or_init(|| Regex::new(r"(?is)<h1\b[^>]*>(.*?)</h1\s*>").unwrap());
    let title = h1.captures(html).map(|heading| strip_tags(&heading[1]))
        .filter(|title| !title.is_empty()).ok_or("星光详情缺少标题，站点结构可能已变化")?;
    let cover = metadata("property", "og:image").and_then(|raw| web_url(base, &raw));
    let mut description = metadata("name", "description").map(|text| strip_tags(&text));
    let links = LINKS.get_or_init(|| Regex::new(r"(?is)<a\b[^>]*>").unwrap());
    let mut seen = HashSet::new();
    let episodes: Vec<_> = links.find_iter(html).filter_map(|link| {
        let tag = link.as_str();
        if attr_of(tag, "data-resource-id").is_some_and(|other| other != id) { return None; }
        let url = web_url(base, &attr_of(tag, "href")?)?;
        let share = crate::pan::parse_share(&url);
        if share.kind == crate::pan::PanKind::Unknown || share.share_id.is_empty() || !seen.insert(url.clone()) { return None; }
        Some(CspEpisode { id: url, title: format!("{}（分享页）", share.kind.display()), flag: share.kind.display().into() })
    }).collect();
    // The site's web preview is time-limited; do not expose it as a full movie.
    if episodes.is_empty() {
        let note = if html.contains("artplayer-app") { "本站目前仅提供网页预览，暂无可用网盘资源。" }
            else { "本站暂未补齐此影片的网盘资源。" };
        description = Some(format!("{}\n{note}", description.unwrap_or_default()).trim().into());
    }
    Ok(CspDetail { id: id.into(), title, cover, description, episodes })
}

#[async_trait]
impl CspSite for XingGuang {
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
        let cards = self.catalogue(ext).await?;
        Ok(CspHome {
            categories: CATEGORIES.iter().map(|name| CspCategory { id: (*name).into(), name: (*name).into() }).collect(),
            items: page_of(cards, "全部", "", 1).items,
        })
    }
    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        if !CATEGORIES.contains(&tid) { return Err("星光分类不存在".into()); }
        Ok(page_of(self.catalogue(ext).await?, tid, "", page))
    }
    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        if kw.trim().is_empty() { return Err("搜索词为空".into()); }
        Ok(page_of(self.catalogue(ext).await?, "全部", kw, page))
    }
    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        if !valid_id(id) { return Err("星光详情编号无效，请重新选择".into()); }
        let base = Self::base(ext)?;
        let url = base.join(&format!("/movie/{id}")).map_err(|_| "星光详情地址无效")?;
        parse_detail(&self.get(url).await?, &base, id)
    }
    async fn play(&self, _flag: &str, id: &str, _ext: &str) -> Result<Vec<CspPlay>, String> {
        super::pan_share_play::share_page_play(id, UA).map(|play| vec![play])
            .ok_or_else(|| "星光此分享尚未接入播放解析，请选择已支持的网盘线路".into())
    }
}

crate::csp::register_site!(XingGuang);

#[cfg(test)]
mod tests {
    use super::*;
    const ID: &str = "867fdd8b-356e-4637-ae92-80e354fc0a34";

    fn card(index: usize, attrs: &str) -> String {
        format!(r#"<article data-resource-id="867fdd8b-356e-4637-ae92-{index:012}" data-resource-title="Film {index}" data-category="电影" {attrs}><img src="data:placeholder" data-src="/PosterCase.jpg"></article>"#)
    }

    #[test]
    fn catalogue_filters_and_paginates_without_repeating_the_first_page() {
        let base = XingGuang::base("").unwrap();
        let html: String = (0..42).map(|index| card(index, r#"data-savable="true" data-actors="Actor &amp; Name""#)).collect();
        let first = page_of(parse_cards(&html, &base).unwrap(), "电影", "", 1);
        let second = page_of(parse_cards(&html, &base).unwrap(), "电影", "", 2);
        assert_eq!(first.items.len(), 20);
        assert_eq!(second.items.len(), 20);
        assert_ne!(first.items[0].id, second.items[0].id);
        assert_eq!(first.items[0].cover.as_deref(), Some("https://xkykmovie.com/PosterCase.jpg"));
        assert_eq!(first.total, Some(42));
        assert_eq!(first.page_count, Some(3));
        assert_eq!(page_of(parse_cards(&html, &base).unwrap(), "全部", "Actor & Name", 3).items.len(), 2);
        assert!(page_of(parse_cards(&html, &base).unwrap(), "动漫", "", 1).items.is_empty());
        assert!(page_of(parse_cards(&html, &base).unwrap(), "全部", "absent", 1).items.is_empty());
        assert!(page_of(parse_cards(&html, &base).unwrap(), "全部", "", u32::MAX).items.is_empty());
    }

    #[test]
    fn availability_and_unreleased_order_follow_site_metadata() {
        let base = XingGuang::base("").unwrap();
        let html = card(1, r#"data-released="false""#) + &card(2, r#"data-playable="true""#) + &card(3, r#"data-savable="true""#);
        let page = page_of(parse_cards(&html, &base).unwrap(), "全部", "", 1);
        assert_eq!(page.items[0].title, "Film 2");
        assert_eq!(page.items[0].subtitle.as_deref(), Some("仅网页预览，暂无网盘资源"));
        assert_eq!(page.items[1].subtitle.as_deref(), Some("网盘资源"));
        assert_eq!(page.items[2].subtitle.as_deref(), Some("待补资源"));
        assert!(parse_cards("<html>challenge</html>", &base).is_err());
    }

    #[tokio::test]
    async fn detail_preserves_metadata_and_own_shares_but_not_preview_or_related_links() {
        let base = XingGuang::base(r#"{"site":["https://mirror.invalid"]}"#).unwrap();
        let html = format!(r#"<h1>Film &amp; Name</h1><meta property="og:image" content="/Cover.jpg"><meta name="description" content="Synopsis">
            <a href="https://pan.quark.cn/s/abc?pwd=AB12&amp;x=1" data-resource-id="{ID}">Share</a>
            <a href="https://pan.quark.cn/s/abc?pwd=AB12&amp;x=1">Duplicate</a>
            <a href="https://pan.quark.cn/s/another" data-resource-id="another">Related</a>
            <a href="https://pan.quark.cn.evil.invalid/s/bad">Bad host</a>
            <div id="artplayer-app" data-url="https://preview.invalid/film.m3u8"></div>"#);
        let detail = parse_detail(&html, &base, ID).unwrap();
        assert_eq!(detail.title, "Film & Name");
        assert_eq!(detail.cover.as_deref(), Some("https://mirror.invalid/Cover.jpg"));
        assert_eq!(detail.episodes.len(), 1);
        let plays = XingGuang::new().play("", &detail.episodes[0].id, "").await.unwrap();
        assert_eq!(plays[0].url, "https://pan.quark.cn/s/abc?pwd=AB12&x=1");
        let preview = parse_detail("<h1>Preview</h1><div id='artplayer-app'></div>", &base, ID).unwrap();
        assert!(preview.episodes.is_empty());
        assert!(preview.description.unwrap().contains("仅提供网页预览"));
        assert!(XingGuang::new().detail("../settings", "").await.is_err());
        assert!(XingGuang::new().play("", "https://preview.invalid/film.m3u8", "").await.is_err());
        assert!(crate::csp::route("csp_XingGuang").unwrap().discovery_proxy(None));
    }

    #[test]
    fn detail_rejects_homepage_fallback_but_keeps_a_film_without_shares() {
        let base = XingGuang::base("").unwrap();
        let homepage = r#"<meta property="og:type" content="website">
            <meta property="og:url" content="https://xkykmovie.com/">
            <h1>Explore movies</h1>"#;
        assert_eq!(
            parse_detail(homepage, &base, ID).err().as_deref(),
            Some("not_found: 星光未找到这部影片，请从目录或搜索结果重新选择")
        );

        let film = format!(r#"<meta property="og:type" content="video.movie">
            <meta property="og:url" content="https://xkykmovie.com/movie/{ID}/">
            <h1>Film</h1>"#);
        let detail = parse_detail(&film, &base, ID).unwrap();
        assert_eq!(detail.title, "Film");
        assert!(detail.episodes.is_empty());
    }

    #[test]
    #[ignore = "Requires the separately recorded public HTML, not a live network test"]
    fn recorded_public_catalogue_and_detail() {
        let dir = std::path::PathBuf::from(std::env::var("SOURIN_XINGGUANG_FIXTURE_DIR").unwrap());
        let html = std::fs::read_to_string(dir.join("xingguang-search-r1.html")).unwrap();
        let base = XingGuang::base("").unwrap();
        let cards = parse_cards(&html, &base).unwrap();
        assert_eq!(cards.len(), 1700);
        let search = page_of(cards, "全部", "龙珠", 1);
        assert!(!search.items.is_empty());
        assert!(search.items.iter().all(|item| item.title.contains("龙珠")));
        let html = std::fs::read_to_string(dir.join("xingguang-detail-1204.html")).unwrap();
        let detail = parse_detail(&html, &base, ID).unwrap();
        assert!(detail.title.contains("龙珠"));
        assert!(detail.cover.is_some() && detail.description.is_some());
        assert_eq!(detail.episodes.len(), 2);
        assert!(detail.episodes.iter().all(|episode| {
            super::super::pan_share_play::share_page_play(&episode.id, UA).is_some()
        }));
    }
}

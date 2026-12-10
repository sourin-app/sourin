//! Qiwei's current catalogue pages and native cloud-share playback handoff.
use async_trait::async_trait;
use regex::Regex;
use std::collections::HashSet;
use std::sync::{Arc, LazyLock};

use super::libvio::strip_tags;
use super::sao_huo::attr_of;
use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0 Safari/537.36";
const CATEGORIES: &[(&str, &str)] = &[("1", "电影"), ("2", "剧集"), ("3", "综艺"), ("4", "动漫"), ("30", "短剧")];
static LINKS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<a\b([^>]*)>(.*?)</a\s*>").unwrap());
static IMAGES: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<img\b[^>]*>").unwrap());
static COMMENTS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?s)<!--.*?-->").unwrap());
static DETAILS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^/mv/([0-9]+)\.html$").unwrap());

pub struct Qiwei {
    client: super::http_context::CspHttpContext,
}

impl Qiwei {
    pub const CLASS: &'static str = "Qiwei";

    pub fn new() -> Self {
        Self { client: super::http_context::CspHttpContext::new(|| reqwest::Client::builder()
            .user_agent(UA).timeout(std::time::Duration::from_secs(40)).no_proxy()) }
    }

    fn base(ext: &str) -> Result<reqwest::Url, String> {
        let value = if ext.trim().is_empty() { serde_json::Value::Null }
            else { serde_json::from_str(ext).unwrap_or_else(|_| serde_json::Value::String(ext.into())) };
        let site = value.get("site").or_else(|| value.get("siteUrl")).unwrap_or(&value);
        let raw = site.as_str().or_else(|| site.as_array()?.first()?.as_str()).unwrap_or("https://www.qwmkv.com");
        let url = reqwest::Url::parse(raw.trim()).map_err(|_| "Qiwei 站点地址无效")?;
        if !matches!(url.scheme(), "http" | "https") || url.host_str().is_none()
            || !url.username().is_empty() || url.password().is_some() {
            return Err("Qiwei 站点地址无效".into());
        }
        Ok(url)
    }

    async fn get(&self, url: reqwest::Url) -> Result<String, String> {
        let mut response = self.client.client()?.get(url).send().await
            .map_err(|_| "network: Qiwei 页面请求未完成，请检查源连接或代理")?;
        if !response.status().is_success() {
            return Err(format!("Qiwei 站点返回 HTTP {}", response.status().as_u16()));
        }
        let mut body = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|_| "network: Qiwei 页面未完整接收")? {
            if body.len() + chunk.len() > 4 * 1024 * 1024 { return Err("Qiwei 页面超过读取上限".into()); }
            body.extend_from_slice(&chunk);
        }
        let html = String::from_utf8(body).map_err(|_| "Qiwei 页面编码无效")?;
        check_verification(&html)?;
        Ok(COMMENTS.replace_all(&html, "").into_owned())
    }
}

fn check_verification(html: &str) -> Result<(), String> {
    if html.contains("系统安全验证") || (html.contains("mac_verify") && html.contains("请输入验证码")) {
        return Err("Qiwei 站点要求验证码，当前请求未取得内容".into());
    }
    Ok(())
}

fn image_url(tag: &str, base: &reqwest::Url) -> Option<String> {
    ["data-original", "data-src", "src"].iter().find_map(|key| {
        let url = base.join(&attr_of(tag, key)?.replace("&amp;", "&")).ok()?;
        matches!(url.scheme(), "http" | "https").then(|| url.to_string())
    })
}

fn parse_items(html: &str, base: &reqwest::Url) -> Vec<CspItem> {
    let clean = COMMENTS.replace_all(html, "");
    let mut items: Vec<CspItem> = Vec::new();
    for link in LINKS.captures_iter(&clean) {
        let Some(raw) = attr_of(&link[1], "href") else { continue; };
        let Ok(url) = base.join(&raw) else { continue; };
        if url.origin() != base.origin() || !DETAILS.is_match(url.path()) { continue; }
        let image = IMAGES.find(&link[2]);
        let title = attr_of(&link[1], "title")
            .or_else(|| image.and_then(|img| attr_of(img.as_str(), "alt")))
            .unwrap_or_else(|| if image.is_none() { strip_tags(&link[2]) } else { String::new() });
        let title = strip_tags(&title);
        let cover = image.and_then(|img| image_url(img.as_str(), base));
        if let Some(item) = items.iter_mut().find(|item| item.id == url.path()) {
            if item.title.is_empty() { item.title = title; }
            if item.cover.is_none() { item.cover = cover; }
        } else {
            items.push(CspItem { id: url.path().into(), title, cover, subtitle: None });
        }
    }
    items.into_iter().filter(|item| !item.title.is_empty()).collect()
}

fn page_url(base: &reqwest::Url, category: &str, page: u32, keyword: Option<&str>) -> Result<reqwest::Url, String> {
    let path = if keyword.is_some() { "/vs/-------------.html".to_string() }
        else if CATEGORIES.iter().any(|(id, _)| *id == category) {
            if page <= 1 { format!("/vt/{category}.html") } else { format!("/vt/{category}-{page}.html") }
        } else { return Err("Qiwei 分类不存在".into()); };
    let mut url = base.join(&path).map_err(|_| "Qiwei 页面地址无效")?;
    if let Some(keyword) = keyword {
        url.query_pairs_mut().append_pair("wd", keyword);
        if page > 1 { url.query_pairs_mut().append_pair("page", &page.to_string()); }
    }
    Ok(url)
}

fn page_result(html: &str, base: &reqwest::Url, page: u32) -> CspList {
    let has_next = LINKS.captures_iter(html).any(|link| strip_tags(&link[2]) == "下一页"
        && attr_of(&link[1], "href").is_some_and(|href| href != "#" && !href.is_empty()));
    CspList { items: parse_items(html, base), page, page_count: (!has_next).then_some(page), total: None }
}

fn parse_detail(html: &str, base: &reqwest::Url, id: &str) -> Result<CspDetail, String> {
    check_verification(html)?;
    static HEADING: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<h1\b[^>]*>(.*?)</h1>").unwrap());
    static SPANS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<span\b[^>]*>.*?</span>").unwrap());
    static META: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<meta\b[^>]*>").unwrap());
    static ROWS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<li\b([^>]*)>(.*?)</li>").unwrap());
    let title = HEADING.captures(html).map(|heading| strip_tags(&SPANS.replace_all(&heading[1], "")))
        .filter(|title| !title.is_empty()).ok_or("Qiwei 详情缺少标题，站点结构可能已变化")?;
    let cover = IMAGES.find_iter(html).find_map(|image| {
        (strip_tags(&attr_of(image.as_str(), "alt")?) == title).then(|| image_url(image.as_str(), base)).flatten()
    });
    let description = META.find_iter(html).find_map(|tag| {
        (attr_of(tag.as_str(), "name")?.eq_ignore_ascii_case("description"))
            .then(|| attr_of(tag.as_str(), "content").map(|value| strip_tags(&value))).flatten()
    });
    let mut seen = HashSet::new();
    let mut episodes = Vec::new();
    for row in ROWS.captures_iter(html) {
        if !attr_of(&row[1], "class").is_some_and(|value| value.split_whitespace().any(|class| class == "down-list2")) { continue; }
        for link in LINKS.captures_iter(&row[2]) {
            let Some(raw) = attr_of(&link[1], "href") else { continue; };
            let raw = raw.replace("&amp;", "&");
            let name = strip_tags(&attr_of(&link[1], "title").unwrap_or_else(|| strip_tags(&link[2])));
            let share = crate::pan::parse_share(&format!("{raw}\n{name}"));
            if share.kind == crate::pan::PanKind::Unknown || share.share_id.is_empty() { continue; }
            let Ok(mut url) = reqwest::Url::parse(&raw) else { continue; };
            if let Some(pwd) = share.pwd_in_url.as_ref().filter(|_| crate::pan::parse_share(&raw).pwd_in_url.is_none()) {
                url.query_pairs_mut().append_pair("pwd", pwd);
            }
            // The same row repeats its share in the copy link.
            if !seen.insert((share.kind.code().to_string(), share.share_id.clone())) { continue; }
            episodes.push(CspEpisode { id: url.to_string(),
                title: if name.is_empty() { share.kind.display().into() } else { name },
                flag: share.kind.display().into() });
        }
    }
    Ok(CspDetail { id: id.into(), title, cover, description, episodes })
}

#[async_trait]
impl CspSite for Qiwei {
    fn class(&self) -> &'static str { Self::CLASS }
    fn supports_search(&self) -> bool { true }
    fn share_expansion_budget(&self) -> std::time::Duration {
        std::time::Duration::from_secs(8)
    }
    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy { self.client.set_discovery_proxy(proxy); }
        true
    }
    fn set_http_context(&self, store: Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.client.set_proxy(store, provider);
    }
    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let base = Self::base(ext)?;
        let html = self.get(base.clone()).await?;
        let items = parse_items(&html, &base);
        if items.is_empty() { return Err("Qiwei 首页没有可识别内容，站点结构可能已变化".into()); }
        Ok(CspHome { categories: CATEGORIES.iter().map(|(id, name)| CspCategory { id:(*id).into(), name:(*name).into() }).collect(), items })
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
        let html = self.get(page_url(&base, "", page, Some(kw.trim()))?).await?;
        Ok(page_result(&html, &base, page))
    }
    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        if !DETAILS.is_match(id) { return Err("Qiwei 详情编号无效，请重新选择".into()); }
        let base = Self::base(ext)?;
        let html = self.get(base.join(id).map_err(|_| "Qiwei 详情地址无效")?).await?;
        parse_detail(&html, &base, id)
    }
    async fn play(&self, _flag: &str, id: &str, _ext: &str) -> Result<Vec<CspPlay>, String> {
        super::pan_share_play::share_page_play(id, UA).map(|play| vec![play])
            .ok_or_else(|| "Qiwei 此网盘分享的播放解析尚未接入，请选择已支持的网盘线路".into())
    }
}

crate::csp::register_site!(Qiwei);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cards_merge_split_home_links_and_preserve_case() {
        let base = reqwest::Url::parse("https://qiwei.invalid").unwrap();
        let html = r#"<a href='/mv/1.html'><img src='/AbC.jpg?sig=XyZ'></a><a href='/mv/1.html'>Film &amp; One</a>
            <a href='/mv/2.html' title='Second'><img src='/2.jpg' alt='Second'></a>
            <!-- <a href='/mv/3.html' title='Hidden'>Hidden</a> -->
            <a href='https://other.invalid/mv/4.html'>Foreign</a>"#;
        let items = parse_items(html, &base);
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].title, "Film & One");
        assert_eq!(items[0].cover.as_deref(), Some("https://qiwei.invalid/AbC.jpg?sig=XyZ"));
    }

    #[tokio::test]
    async fn detail_keeps_cloud_password_and_routes_to_native_resolution() {
        let base = reqwest::Url::parse("https://qiwei.invalid").unwrap();
        let html = r#"<h1>Film<span class='year'>(2026)</span></h1><img src='/Poster.jpg' alt='Film'>
            <meta name='description' content='Synopsis'><li class='down-list2'>
            <a href='https://pan.quark.cn/s/AbC' title='HD 提取码：xY12'>HD</a>
            <a href='https://pan.quark.cn/s/AbC'>Copy</a></li>
            <li class='down-list2'><a href='magnet:?xt=1'>Magnet</a></li>
            <li class='down-list2'><a href='https://pan.quark.cn.evil.invalid/s/AbC'>Fake</a></li>"#;
        let detail = parse_detail(html, &base, "/mv/1.html").unwrap();
        assert_eq!(detail.title, "Film");
        assert_eq!(detail.cover.as_deref(), Some("https://qiwei.invalid/Poster.jpg"));
        assert_eq!(detail.description.as_deref(), Some("Synopsis"));
        assert_eq!(detail.episodes.len(), 1);
        let plays = Qiwei::new().play("", &detail.episodes[0].id, "").await.unwrap();
        assert_eq!(plays[0].url, "https://pan.quark.cn/s/AbC?pwd=xY12");
        assert!(Qiwei::new().detail("//foreign.invalid/mv/1.html", "").await.is_err());
    }

    #[test]
    fn pagination_search_and_verification_are_distinct() {
        let base = Qiwei::base(r#"{"siteUrl":"https://mirror.invalid"}"#).unwrap();
        assert_eq!(page_url(&base, "1", 2, None).unwrap().path(), "/vt/1-2.html");
        let search = page_url(&base, "", 2, Some("a&b 中文")).unwrap();
        assert_eq!(search.query_pairs().collect::<Vec<_>>(), vec![("wd".into(), "a&b 中文".into()), ("page".into(), "2".into())]);
        assert!(check_verification("<title>系统安全验证</title>").unwrap_err().contains("验证码"));
        assert!(page_result("<a href='/vt/1-2.html'>下一页</a>", &base, 1).page_count.is_none());
        assert_eq!(page_result("", &base, 2).page_count, Some(2));
        assert!(crate::csp::route("csp_Qiwei").unwrap().discovery_proxy(None));
        assert_eq!(Qiwei::new().share_expansion_budget(), std::time::Duration::from_secs(8));
    }

    #[test]
    #[ignore = "Requires current local public-page evidence via QIWEI_FIXTURE_DIR"]
    fn observed_public_pages_parse_without_counting_captcha_as_search_results() {
        let root = std::path::PathBuf::from(std::env::var("QIWEI_FIXTURE_DIR").expect("fixture directory required"));
        let base = Qiwei::base("").unwrap();
        let category = std::fs::read_to_string(root.join("category.html")).unwrap();
        let items = parse_items(&category, &base);
        assert!(items.len() >= 10);
        assert!(items.iter().all(|item| item.cover.is_some()));
        let detail = parse_detail(&std::fs::read_to_string(root.join("detail.html")).unwrap(), &base, "/mv/469621.html").unwrap();
        assert_eq!(detail.title, "欢迎来龙餐馆");
        assert!(detail.cover.is_some() && detail.episodes.len() >= 5);
        assert!(detail.episodes.iter().any(|episode| episode.flag == crate::pan::PanKind::Quark.display()));
        assert!(check_verification(&std::fs::read_to_string(root.join("search.html")).unwrap()).is_err());
        eprintln!("Observed category items={}, detail cloud shares={}; search requires verification", items.len(), detail.episodes.len());
    }
}

//! Ixcyy's public catalogue, migration landing pages and MacCMS play metadata.
use async_trait::async_trait;
use regex::Regex;
use serde_json::Value;
use std::collections::HashSet;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use super::libvio::strip_tags;
use super::sao_huo::attr_of;
use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0 Safari/537.36";
const CATEGORIES: &[(&str, &str)] = &[("1", "电影"), ("2", "电视剧"), ("3", "综艺"), ("4", "动漫"), ("5", "短剧")];

pub struct Ixcyy {
    client: super::http_context::CspHttpContext,
    resolved: Mutex<Option<(String, reqwest::Url, Instant)>>,
}

impl Ixcyy {
    pub const CLASS: &'static str = "Ixcyy";

    pub fn new() -> Self {
        Self {
            client: super::http_context::CspHttpContext::new(|| reqwest::Client::builder()
                .user_agent(UA).timeout(Duration::from_secs(15)).no_proxy()),
            resolved: Mutex::new(None),
        }
    }

    fn configured_base(ext: &str) -> Result<reqwest::Url, String> {
        let value: Value = if ext.trim().is_empty() { Value::Null }
            else { serde_json::from_str(ext).unwrap_or_else(|_| Value::String(ext.into())) };
        let site = value.get("site").unwrap_or(&value);
        let raw = site.as_str().or_else(|| site.as_array()?.first()?.as_str())
            .unwrap_or("https://www.ixcyy.tv/");
        http_url(raw).ok_or_else(|| "Ixcyy 站点地址无效".into())
    }

    async fn get(&self, url: reqwest::Url) -> Result<(reqwest::Url, String), String> {
        self.client.check_url(url.as_str())?;
        let mut response = self.client.client()?.get(url).send().await
            .map_err(|_| "Ixcyy 页面请求未完成，请检查源连接或代理")?;
        if !response.status().is_success() {
            return Err(format!("Ixcyy 站点返回 HTTP {}", response.status().as_u16()));
        }
        let url = response.url().clone();
        let mut bytes = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|_| "Ixcyy 页面未完整接收")? {
            if bytes.len() + chunk.len() > 4 * 1024 * 1024 { return Err("Ixcyy 页面超过读取上限".into()); }
            bytes.extend_from_slice(&chunk);
        }
        let html = String::from_utf8(bytes).map_err(|_| "Ixcyy 页面编码无效")?;
        Ok((url, html))
    }

    async fn base(&self, ext: &str) -> Result<reqwest::Url, String> {
        let configured = Self::configured_base(ext)?;
        if let Some((key, url, at)) = self.resolved.lock().map_err(|_| "Ixcyy 地址缓存不可用")?.as_ref() {
            if key == configured.as_str() && at.elapsed() < Duration::from_secs(600) { return Ok(url.clone()); }
        }
        let mut next = configured.clone();
        let mut visited = HashSet::new();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(25);
        for _ in 0..6 {
            if !visited.insert(next.to_string()) { return Err("Ixcyy 新入口循环跳转".into()); }
            let (url, html) = tokio::time::timeout_at(deadline, self.get(next)).await
                .map_err(|_| "Ixcyy 新入口读取超时，请稍后重试")??;
            if !parse_items(&html, &url).is_empty() {
                let mut base = url;
                base.set_path("/"); base.set_query(None); base.set_fragment(None);
                *self.resolved.lock().map_err(|_| "Ixcyy 地址缓存不可用")? =
                    Some((configured.to_string(), base.clone(), Instant::now()));
                return Ok(base);
            }
            next = landing_target(&html, &url).ok_or("Ixcyy 未返回影片目录，可能是验证页或站点改版")?;
        }
        Err("Ixcyy 新入口跳转次数过多".into())
    }
}

fn http_url(raw: &str) -> Option<reqwest::Url> {
    let url = reqwest::Url::parse(raw.trim()).ok()?;
    (matches!(url.scheme(), "http" | "https") && url.host_str().is_some()
        && url.username().is_empty() && url.password().is_none()).then_some(url)
}

fn links() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?is)<a\b([^>]*)>(.*?)</a\s*>").unwrap())
}

fn images() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?is)<img\b[^>]*>").unwrap())
}

fn image_url(tag: &str, base: &reqwest::Url) -> Option<String> {
    ["data-src", "data-original", "src"].iter().find_map(|key| {
        let raw = attr_of(tag, key)?.replace("&amp;", "&");
        let url = base.join(&raw).ok()?;
        http_url(url.as_str()).map(|url| url.to_string())
    })
}

fn detail_id(path: &str) -> Option<&str> {
    let id = path.strip_prefix("/d-")?.strip_suffix(".html")?;
    (!id.is_empty() && id.bytes().all(|b| b.is_ascii_digit())).then_some(id)
}

fn episode_parts(path: &str) -> Option<(&str, &str, &str)> {
    let mut parts = path.strip_prefix("/p/")?.strip_suffix(".html")?.split('-');
    let result = (parts.next()?, parts.next()?, parts.next()?);
    if parts.next().is_some() || [result.0, result.1, result.2].iter()
        .any(|part| part.is_empty() || !part.bytes().all(|b| b.is_ascii_digit())) { return None; }
    Some(result)
}

fn landing_target(html: &str, base: &reqwest::Url) -> Option<reqwest::Url> {
    static REDIRECT: OnceLock<Regex> = OnceLock::new();
    let redirect = REDIRECT.get_or_init(|| Regex::new(r#"window\.location\.replace\(\s*["'](https?://[^"']+)["']\s*\)"#).unwrap());
    // Read only the declared landing target; never execute page scripts.
    if let Some(target) = redirect.captures(html) { return http_url(&target[1]); }
    links().captures_iter(html).find_map(|link| {
        let path = attr_of(&link[1], "href")?;
        let url = base.join(&path).ok()?;
        (url.origin() == base.origin() && url.path() == "/go.html").then_some(url)
    })
}

fn parse_items(html: &str, base: &reqwest::Url) -> Vec<CspItem> {
    let mut seen = HashSet::new();
    links().captures_iter(html).filter_map(|link| {
        let url = base.join(&attr_of(&link[1], "href")?).ok()?;
        if url.origin() != base.origin() || detail_id(url.path()).is_none() { return None; }
        let image = images().find(&link[2])?;
        let title = attr_of(&link[1], "title").or_else(|| attr_of(image.as_str(), "alt"))?;
        let title = strip_tags(&title).trim_end_matches("封面图").to_owned();
        if title.is_empty() || !seen.insert(url.path().to_string()) { return None; }
        Some(CspItem { id: url.path().into(), title, cover: image_url(image.as_str(), base), subtitle: None })
    }).collect()
}

fn search_results_html(html: &str) -> Option<&str> {
    static DIV: OnceLock<Regex> = OnceLock::new();
    let div = DIV.get_or_init(|| Regex::new(r"(?is)<div\b[^>]*>").unwrap());
    let mut start = None;
    // The recommendations column also contains valid detail links and covers.
    for tag in div.find_iter(html) {
        let Some(classes) = attr_of(tag.as_str(), "class") else { continue };
        if start.is_none() && classes.split_whitespace().any(|name| name == "row-right") {
            start = Some(tag.end());
        } else if let Some(start) = start {
            if classes.split_whitespace().any(|name| name == "row-1") {
                return Some(&html[start..tag.start()]);
            }
        }
    }
    None
}

fn page_result(html: &str, base: &reqwest::Url, page: u32, search: bool) -> Result<CspList, String> {
    let html = if search {
        search_results_html(html).ok_or("Ixcyy 未返回搜索结果区，可能是验证页或站点改版")?
    } else {
        html
    };
    let items = parse_items(html, base);
    if items.is_empty() && !(search && (html.contains("没有找到") || html.contains("没有相关内容") || html.contains("共0条"))) {
        return Err("Ixcyy 未返回影片列表，可能是验证页或站点改版".into());
    }
    let mut last = page;
    for link in links().captures_iter(html) {
        if attr_of(&link[1], "class").is_some_and(|c| c.split_whitespace().any(|c| c == "page-link")) {
            let label = attr_of(&link[1], "title").unwrap_or_default();
            let raw = attr_of(&link[1], "href").unwrap_or_default();
            if let Some(number) = label.strip_prefix('第').and_then(|s| s.strip_suffix('页')).and_then(|s| s.parse::<u32>().ok()) {
                last = last.max(number);
            }
            if label == "尾页" {
                static PAGE: OnceLock<Regex> = OnceLock::new();
                let pattern = PAGE.get_or_init(|| Regex::new(r"(?:--------|/page/)(\d+)").unwrap());
                if let Some(number) = pattern.captures(&raw).and_then(|c| c[1].parse::<u32>().ok()) { last = last.max(number); }
            }
        }
    }
    Ok(CspList { items, page, page_count: Some(last), total: None })
}

fn parse_detail(html: &str, base: &reqwest::Url, id: &str) -> Result<CspDetail, String> {
    static HEADINGS: OnceLock<Regex> = OnceLock::new();
    static LISTS: OnceLock<Regex> = OnceLock::new();
    static BADGE: OnceLock<Regex> = OnceLock::new();
    static META: OnceLock<Regex> = OnceLock::new();
    let headings = HEADINGS.get_or_init(|| Regex::new(r"(?is)<h[1-3]\b([^>]*)>(.*?)</h[1-3]\s*>").unwrap());
    let title = headings.captures_iter(html).find(|heading| attr_of(&heading[1], "class")
        .is_some_and(|c| c.split_whitespace().any(|c| c == "slide-info-title")))
        .map(|heading| strip_tags(&heading[2])).filter(|title| !title.is_empty())
        .ok_or("Ixcyy 详情缺少影片标题")?;
    let cover = images().find_iter(html).find_map(|image| {
        (attr_of(image.as_str(), "alt")? == title).then(|| image_url(image.as_str(), base)).flatten()
    });
    let meta = META.get_or_init(|| Regex::new(r"(?is)<meta\b[^>]*>").unwrap());
    let description = meta.find_iter(html).find_map(|tag| {
        (attr_of(tag.as_str(), "name")?.eq_ignore_ascii_case("description"))
            .then(|| attr_of(tag.as_str(), "content").map(|s| strip_tags(&s))).flatten()
    });
    let tabs = html.find("anthology-tab").and_then(|start| {
        html[start..].find("anthology-list").map(|end| &html[start..start + end])
    }).unwrap_or("");
    let badge = BADGE.get_or_init(|| Regex::new(r"(?is)<span\b[^>]*>.*?</span\s*>").unwrap());
    let labels: Vec<_> = links().captures_iter(tabs).map(|link| strip_tags(&badge.replace_all(&link[2], "")).trim().to_owned()).collect();
    let lists = LISTS.get_or_init(|| Regex::new(r"(?is)<ul\b([^>]*)>(.*?)</ul\s*>").unwrap());
    let mut episodes = Vec::new();
    let mut seen = HashSet::new();
    for (index, list) in lists.captures_iter(html).filter(|list| attr_of(&list[1], "class")
        .is_some_and(|c| c.split_whitespace().any(|c| c == "anthology-list-play"))).enumerate() {
        for link in links().captures_iter(&list[2]) {
            let Some(url) = attr_of(&link[1], "href").and_then(|path| base.join(&path).ok()) else { continue; };
            let Some((content, line, _)) = episode_parts(url.path()) else { continue; };
            if url.origin() != base.origin() || Some(content) != detail_id(id) || !seen.insert(url.path().to_owned()) { continue; }
            let name = labels.get(index).filter(|s| !s.is_empty()).cloned().unwrap_or_else(|| "线路".into());
            episodes.push(CspEpisode { id: url.path().into(), title: strip_tags(&link[2]), flag: format!("{name} · {line}") });
        }
    }
    if episodes.is_empty() { return Err("Ixcyy 详情未返回可选集数".into()); }
    Ok(CspDetail { id: id.into(), title, cover, description, episodes })
}

fn player_number(value: &Value, key: &str) -> Result<i64, String> {
    match value.get(key) {
        None | Some(Value::Null) => Some(0),
        Some(Value::String(text)) => text.trim().parse::<i64>().ok(),
        Some(number) => number.as_i64(),
    }.filter(|number| *number >= 0).ok_or_else(|| format!("Ixcyy 播放配置 {key} 无效"))
}

fn play_url(html: &str) -> Result<String, String> {
    static PLAYER: OnceLock<Regex> = OnceLock::new();
    let pattern = PLAYER.get_or_init(|| Regex::new(r"(?is)<script\b[^>]*>\s*var\s+player_[a-zA-Z0-9_]+\s*=\s*(\{.*?)</script\s*>").unwrap());
    let capture = pattern.captures(html).ok_or("Ixcyy 播放页缺少媒体配置")?;
    let value: Value = serde_json::Deserializer::from_str(&capture[1]).into_iter::<Value>()
        .next().ok_or("Ixcyy 播放配置为空")?.map_err(|_| "Ixcyy 播放配置格式无效")?;
    if player_number(&value, "points")? > 0 || player_number(&value, "trysee")? > 0 {
        return Err("Ixcyy 当前线路需要站点授权，请选择公开线路".into());
    }
    let raw = value.get("url").and_then(Value::as_str).ok_or("Ixcyy 播放配置缺少媒体地址")?;
    let decoded = match player_number(&value, "encrypt")? {
        0 => raw.to_owned(),
        1 => urlencoding::decode(raw).map_err(|_| "Ixcyy 媒体地址编码无效")?.into_owned(),
        2 => {
            let bytes = super::shared::b64_decode(raw).map_err(|_| "Ixcyy 媒体地址编码无效")?;
            let text = String::from_utf8(bytes).map_err(|_| "Ixcyy 媒体地址编码无效")?;
            urlencoding::decode(&text).map_err(|_| "Ixcyy 媒体地址编码无效")?.into_owned()
        }
        _ => return Err("Ixcyy 当前线路的媒体编码尚未兼容".into()),
    };
    let url = http_url(&decoded).ok_or("Ixcyy 媒体地址无效")?;
    let path = url.path().to_ascii_lowercase();
    if ![".m3u8", ".mp4", ".mkv", ".flv"].iter().any(|suffix| path.ends_with(suffix)) {
        return Err("Ixcyy 当前线路返回解析页面，请选择直接播放线路".into());
    }
    Ok(url.into())
}

#[async_trait]
impl CspSite for Ixcyy {
    fn class(&self) -> &'static str { Self::CLASS }
    fn supports_search(&self) -> bool { true }
    fn accepts_selected_episode_id(&self, id: &str) -> bool { episode_parts(id).is_some() }
    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy { self.client.set_discovery_proxy(proxy); }
        true
    }
    fn set_http_context(&self, proxy: Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.client.set_proxy(proxy, provider);
    }
    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let base = self.base(ext).await?;
        let (_, html) = self.get(base.clone()).await?;
        let items = parse_items(&html, &base);
        if items.is_empty() { return Err("Ixcyy 首页未返回影片目录".into()); }
        Ok(CspHome { categories: CATEGORIES.iter().map(|(id, name)| CspCategory { id: (*id).into(), name: (*name).into() }).collect(), items })
    }
    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        if !CATEGORIES.iter().any(|(id, _)| *id == tid) { return Err("Ixcyy 分类不存在".into()); }
        let page = page.max(1);
        let base = self.base(ext).await?;
        let path = format!("/vs/{tid}--------{page}---.html");
        let (_, html) = self.get(base.join(&path).map_err(|_| "Ixcyy 分类地址无效")?).await?;
        page_result(&html, &base, page, false)
    }
    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        if kw.trim().is_empty() { return Err("搜索词为空".into()); }
        let page = page.max(1);
        let base = self.base(ext).await?;
        let mut url = base.join("/s.html").map_err(|_| "Ixcyy 搜索地址无效")?;
        url.query_pairs_mut().append_pair("wd", kw.trim()).append_pair("page", &page.to_string());
        let (_, html) = self.get(url).await?;
        page_result(&html, &base, page, true)
    }
    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        if detail_id(id).is_none() { return Err("Ixcyy 影片编号无效，请重新选择".into()); }
        let base = self.base(ext).await?;
        let (_, html) = self.get(base.join(id).map_err(|_| "Ixcyy 详情地址无效")?).await?;
        parse_detail(&html, &base, id)
    }
    async fn play(&self, flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        if episode_parts(id).is_none() { return Err("Ixcyy 集数编号无效，请重新选择".into()); }
        let base = self.base(ext).await?;
        let (_, html) = self.get(base.join(id).map_err(|_| "Ixcyy 播放页地址无效")?).await?;
        Ok(vec![CspPlay { url: play_url(&html)?, headers: vec![("Referer".into(), base.into()),
            ("User-Agent".into(), UA.into())], label: Some(flag.into()) }])
    }
}

crate::csp::register_site!(Ixcyy);

#[cfg(test)]
mod tests {
    use super::*;

    const CARD: &str = r#"<a class="public-list-exp" href="/d-7.html" title="Film &amp; Name"><img src="/placeholder.webp" data-src="https://images.invalid/Cover.webp?Sign=AbC" alt="Film &amp; Name封面图"></a>"#;
    const DETAIL: &str = r#"<div class="detail-pic"><img alt="Film" data-src="/RealCover.webp"></div><h3 class="slide-info-title hide">Film</h3>
        <div class="anthology-tab"><div><a><i> </i>&nbsp;Mars<span class="badge">2</span></a><a>Venus<span>1</span></a></div></div>
        <div class="anthology-list"><ul class="anthology-list-play"><li><a href="/p/7-5-1.html">Episode 1</a></li><li><a href="/p/7-5-2.html">Episode 2</a></li></ul>
        <ul class="anthology-list-play"><li><a href="/p/7-2-1.html">Episode 1</a></li><li><a href="/p/9-2-1.html">Wrong content</a></li><li><a href="https://other.invalid/p/7-2-3.html">Offsite</a></li></ul></div>"#;

    #[test]
    fn cards_keep_case_sensitive_cover_and_deduplicate() {
        let base = reqwest::Url::parse("https://catalog.invalid/").unwrap();
        let cards = parse_items(&format!("{CARD}{CARD}<a href='/v/1.html'><img alt='Nav'></a>"), &base);
        assert_eq!(cards.len(), 1);
        assert_eq!(cards[0].title, "Film & Name");
        assert_eq!(cards[0].cover.as_deref(), Some("https://images.invalid/Cover.webp?Sign=AbC"));
    }

    #[test]
    fn detail_binds_line_names_to_actual_groups_and_content() {
        let base = reqwest::Url::parse("https://catalog.invalid/").unwrap();
        let detail = parse_detail(DETAIL, &base, "/d-7.html").unwrap();
        assert_eq!(detail.cover.as_deref(), Some("https://catalog.invalid/RealCover.webp"));
        assert_eq!(detail.episodes.len(), 3);
        assert_eq!(detail.episodes[0].flag, "Mars · 5");
        assert_eq!(detail.episodes[2].flag, "Venus · 2");
        assert_eq!(detail.episodes[1].id, "/p/7-5-2.html");
    }

    #[test]
    fn media_json_preserves_nested_fields_and_rejects_non_media_or_gated_line() {
        let valid = r#"<script>var player_aaaa={"encrypt":0,"points":0,"vod_data":{"title":"nested"},"url":"https://cdn.invalid/Video.m3u8?Sign=AbC"};</script>"#;
        assert_eq!(play_url(valid).unwrap(), "https://cdn.invalid/Video.m3u8?Sign=AbC");
        for bad in [valid.replace("\"points\":0", "\"points\":1"),
                    valid.replace("\"points\":0", "\"points\":\"1\""),
                    valid.replace("\"points\":0", "\"trysee\":\"30\""),
                    valid.replace("\"points\":0", "\"points\":\"invalid\""),
                    valid.replace("\"points\":0", "\"points\":-1"),
                    valid.replace("https://cdn.invalid/Video.m3u8?Sign=AbC", "https://cdn.invalid/player.html"),
                    valid.replace("https://cdn.invalid/Video.m3u8?Sign=AbC", "file:///private.mp4")] {
            assert!(play_url(&bad).is_err());
        }
        let encoded = super::super::shared::b64_encode(b"https%3A%2F%2Fcdn.invalid%2FCase.mp4%3Fs%3DAbC");
        let html = format!(r#"<script>var player_x={{"encrypt":2,"url":"{encoded}"}}</script>"#);
        assert_eq!(play_url(&html).unwrap(), "https://cdn.invalid/Case.mp4?s=AbC");
        assert_eq!(play_url(&html.replace("\"encrypt\":2", "\"encrypt\":\"2\"")).unwrap(), "https://cdn.invalid/Case.mp4?s=AbC");
    }

    #[test]
    fn migrations_are_declared_targets_and_ids_cannot_be_urls() {
        let base = reqwest::Url::parse("https://old.invalid/").unwrap();
        assert_eq!(landing_target("<a href='go.html'>New</a>", &base).unwrap().path(), "/go.html");
        assert_eq!(landing_target(r#"<script>window.location.replace("https://new.invalid/");</script>"#, &base).unwrap().host_str(), Some("new.invalid"));
        assert!(landing_target("<a href='https://ad.invalid/'>Ad</a>", &base).is_none());
        assert!(episode_parts("/p/7-1-2.html").is_some());
        assert!(episode_parts("//other.invalid/p/7-1-2.html").is_none());
        assert!(detail_id("/d-7.html?x=1").is_none());
    }

    #[test]
    fn page_count_uses_tail_link_and_verification_is_not_empty_success() {
        let base = reqwest::Url::parse("https://catalog.invalid/").unwrap();
        let html = format!(r#"{CARD}<a class="page-link box" href="/vs/1--------1255---.html" title="尾页">尾页</a>"#);
        assert_eq!(page_result(&html, &base, 1, false).unwrap().page_count, Some(1255));
        assert!(page_result("captcha", &base, 1, true).is_err());
        assert!(page_result("没有相关内容", &base, 1, false).is_err());
    }

    #[test]
    fn search_does_not_return_sidebar_recommendations() {
        let base = reqwest::Url::parse("https://catalog.invalid/").unwrap();
        let page = |results| format!(r#"<div class="row-9"><div class="row-right">{results}</div></div>
            <div class="row-1 wap-hide">{CARD}</div>"#);
        assert!(page_result(&page("没有相关内容，是否留言反馈？"), &base, 1, true)
            .unwrap().items.is_empty());
        assert!(page_result(&page("Please verify"), &base, 1, true).is_err());
        let matched = CARD.replace("/d-7.html", "/d-8.html");
        let items = page_result(&page(&matched), &base, 1, true).unwrap().items;
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].id, "/d-8.html");
    }

    #[tokio::test]
    async fn selected_episode_and_all_requests_use_the_required_proxy() {
        use axum::response::IntoResponse;
        let proxy = super::super::http_context::test_support::serve(|request| {
            let body = match request.uri.path() {
                "/" => CARD,
                "/d-7.html" => DETAIL,
                "/p/7-5-2.html" => r#"<script>var player_aaaa={"url":"https://cdn.invalid/selected.mp4"}</script>"#,
                _ => panic!("unexpected request {}", request.uri),
            };
            body.into_response()
        }).await;
        let site = Ixcyy::new();
        site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
        assert_eq!(site.home("http://catalog.invalid").await.unwrap().categories.len(), 5);
        let detail = site.detail("/d-7.html", "http://catalog.invalid").await.unwrap();
        let selected = &detail.episodes[1];
        let streams = site.play(&selected.flag, &selected.id, "http://catalog.invalid").await.unwrap();
        assert_eq!(streams[0].url, "https://cdn.invalid/selected.mp4");
        assert!(streams[0].headers.iter().any(|(key, value)| key == "Referer" && value == "http://catalog.invalid/"));
        drop(proxy);
        assert!(site.home("http://catalog.invalid").await.is_err());
    }

    #[test]
    #[ignore = "Saved public pages; set IXCYY_SAVED_PAGES inside task workspace"]
    fn saved_public_pages_match_catalogue_details_and_media() {
        let root = std::path::PathBuf::from(std::env::var("IXCYY_SAVED_PAGES").unwrap());
        let load = |name| std::fs::read_to_string(root.join(format!("next-ixcyy1-{name}-1205-r1.html"))).unwrap();
        let base = reqwest::Url::parse("https://www.ixcyy1.com/").unwrap();
        assert!(parse_items(&load("home"), &base).len() > 20);
        let page = page_result(&load("page1"), &base, 1, false).unwrap();
        assert!(page.items.len() >= 20 && page.page_count.unwrap() > 100);
        let second = page_result(&load("page2"), &base, 2, false).unwrap();
        assert!(second.items.len() >= 20 && second.page == 2);
        let first_ids: HashSet<_> = page.items.iter().map(|item| &item.id).collect();
        // Captured six minutes apart; the upstream update order moved three items.
        assert_eq!(second.items.iter().filter(|item| first_ids.contains(&item.id)).count(), 3);
        assert!(second.items.iter().filter(|item| !first_ids.contains(&item.id)).count() >= 50);
        assert!(page_result(&load("empty-search"), &base, 1, true).unwrap().items.is_empty());
        let detail = parse_detail(&load("detail"), &base, "/d-181163.html").unwrap();
        assert_eq!(detail.title, "诸神黄昏");
        assert_eq!(detail.episodes.len(), 80);
        assert!(detail.episodes[0].flag.starts_with("天王"));
        assert!(page_result(&load("search"), &base, 1, true).unwrap().items.iter().any(|item| item.title == "诸神黄昏"));
        assert!(play_url(&load("play")).unwrap().contains("/50088_"));
    }
}

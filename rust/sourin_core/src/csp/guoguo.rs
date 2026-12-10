//! Anonymous catalogue and previews published on the official site.
use super::http_context::{bounded_response_text, CspHttpContext};
use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};
use async_trait::async_trait;
use regex::Regex;
use reqwest::{header, Url};
use serde::Deserialize;
use serde_json::Value;
use std::collections::HashSet;
use std::sync::{Arc, LazyLock};
use std::time::Duration;

const SITE: &str = "https://hongguoduanju.com/";
const CATEGORY: &str = "real-drama";
const CATEGORY_PATH: &str = "/category/real-drama";
const FLAG: &str = "官网公开预览";
const MAX_HTML: usize = 2 * 1024 * 1024;
const MAX_SUGGESTIONS: usize = 128 * 1024;
const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

// Read only the server-rendered HTML and JSON. Skip raw-text containers and
// comments so a video tag in a script string cannot become a playable source.
static HTML_TOKENS: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r#"(?is)<!--.*?(?:-->|\z)|"#,
        r#"<script\b(?:[^>"']|"[^"]*"|'[^']*')*>(?P<script>.*?)</script\s*>|"#,
        r#"<(?:style|textarea|template|noscript|title)\b[^>]*>.*?</(?:style|textarea|template|noscript|title)\s*>|"#,
        r#"<video(?P<video>\s(?:[^>"']|"[^"]*"|'[^']*')*)>|"#,
        r#"<[a-z/!](?:[^>"']|"[^"]*"|'[^']*')*>"#,
    ))
    .unwrap()
});
static ROUTER_ASSIGNMENT: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"\A\s*(?:window\.)?_ROUTER_DATA\s*=\s*").unwrap()
});
static ATTRIBUTE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"\s+([^\s=/<>'"]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?"#)
        .unwrap()
});

pub struct Guoguo {
    http: CspHttpContext,
}

impl Guoguo {
    pub const CLASS: &'static str = "Guoguo";

    pub fn new() -> Self {
        Self {
            http: CspHttpContext::new(|| {
                reqwest::Client::builder()
                    .user_agent(UA)
                    .connect_timeout(Duration::from_secs(5))
                    .timeout(Duration::from_secs(12))
            })
            .without_redirects(),
        }
    }

    async fn get(&self, base: &Url, url: Url, limit: usize) -> Result<String, String> {
        self.http.check_url(url.as_str())?;
        let response = self
            .http
            .client()?
            .get(url)
            .header(header::REFERER, base.as_str())
            .send()
            .await
            .map_err(|_| "network: 果果短剧请求未完成")?;
        if !response.status().is_success() {
            return Err(format!("network: 果果短剧返回 HTTP {}", response.status().as_u16()));
        }
        bounded_response_text(response, limit, "果果短剧").await
    }

    async fn catalogue(&self, page: u32, base: &Url) -> Result<CspList, String> {
        let mut url = endpoint(base, CATEGORY_PATH)?;
        if page > 1 {
            url.query_pairs_mut().append_pair("page", &page.to_string());
        }
        catalogue(&self.get(base, url, MAX_HTML).await?, base, page)
    }

    async fn preview(&self, base: &Url, series: &str, vid: &str) -> Result<Option<Url>, String> {
        super::pan_playback_guard::check_current()?;
        let url = endpoint(base, &format!("/player/{series}"))?;
        let html = self.get(base, url, MAX_HTML).await?;
        super::pan_playback_guard::check_current()?;
        public_preview(&html, base, series, vid)
    }
}

fn site(ext: &str) -> Result<Url, String> {
    let ext = ext.trim();
    let error = "果果短剧站点地址无效，请填写站点首页地址";
    let value = if ext.is_empty() {
        Value::Null
    } else {
        serde_json::from_str(ext).unwrap_or_else(|_| Value::String(ext.into()))
    };
    let raw = match &value {
        Value::Null => SITE,
        Value::String(raw) => raw,
        Value::Object(fields) => match (fields.get("url"), fields.get("site")) {
            (None, None) if fields.is_empty() => SITE,
            (Some(value), None) | (None, Some(value)) if fields.len() == 1 => {
                value.as_str().ok_or(error)?
            }
            _ => return Err(error.into()),
        },
        _ => return Err(error.into()),
    };
    Url::parse(raw.trim())
        .ok()
        .filter(|url| http_url(url) && url.path() == "/" && url.query().is_none() && url.fragment().is_none())
        .ok_or_else(|| error.into())
}

fn http_url(url: &Url) -> bool {
    matches!(url.scheme(), "http" | "https")
        && url.host_str().is_some()
        && url.username().is_empty()
        && url.password().is_none()
}

fn endpoint(base: &Url, path: &str) -> Result<Url, String> {
    base.join(path).map_err(|_| "果果短剧请求地址无效".into())
}

fn series_id(id: &str) -> bool {
    id.len() == 19 && id.bytes().all(|byte| byte.is_ascii_digit())
}

fn video_id(id: &str) -> bool {
    id.strip_prefix("v1_").is_some_and(|id| {
        id.len() == 27 && id.bytes().all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
    })
}

fn preview_id(id: &str) -> Option<(&str, &str)> {
    let (series, vid) = id.strip_prefix("guoguo-preview:")?.split_once(':')?;
    (series_id(series) && video_id(vid)).then_some((series, vid))
}

fn demo(value: &Value) -> bool {
    value["previewMock"] == true || value["isMsiteDemoMode"] == true
}

fn route(html: &str, key: &str) -> Result<Value, String> {
    let mut assignments = HTML_TOKENS.captures_iter(html).filter_map(|token| {
        let script = token.name("script")?.as_str();
        let start = ROUTER_ASSIGNMENT.find(script)?.end();
        Some(&script[start..])
    });
    let json = assignments.next().ok_or("parse: 果果短剧页面缺少资料")?;
    if assignments.next().is_some() {
        return Err("parse: 果果短剧页面资料不唯一".into());
    }
    let mut stream = serde_json::Deserializer::from_str(json);
    let mut data = Value::deserialize(&mut stream).map_err(|_| "parse: 果果短剧页面资料无效")?;
    if demo(&data) {
        return Err("parse: 果果短剧页面未返回有效资料".into());
    }
    let page = data.get_mut("loaderData").and_then(|routes| routes.get_mut(key))
        .map(Value::take).unwrap_or_default();
    if page["isSuccess"] != true || demo(&page) {
        return Err("parse: 果果短剧页面未返回有效资料".into());
    }
    Ok(page)
}

fn text<'a>(value: &'a Value, field: &str) -> Option<&'a str> {
    value[field].as_str().map(str::trim).filter(|text| !text.is_empty())
}

fn cover(value: &Value, base: &Url) -> Option<String> {
    base.join(text(value, "series_cover")?)
        .ok()
        .filter(http_url)
        .map(Into::into)
}

fn catalogue(html: &str, base: &Url, page: u32) -> Result<CspList, String> {
    let data = route(html, "category_$")?;
    let pagination = &data["pagination"];
    let error = "parse: 果果短剧目录分页无效";
    let total = pagination["total"].as_u64().ok_or(error)?;
    let page_count = pagination["totalPages"].as_u64()
        .and_then(|count| u32::try_from(count).ok()).ok_or(error)?;
    let page_size = pagination["pageSize"].as_u64().filter(|&size| (1..=100).contains(&size)).ok_or(error)?;
    let rows = data["recommendList"].as_array().ok_or(error)?;
    if data["categoryRoute"]["contentType"] != CATEGORY
        || pagination["pageNum"] != page
        || (total != 0 && (page > page_count || rows.is_empty()))
        || (total == 0 && !rows.is_empty())
        || rows.len() as u64 > page_size
    {
        return Err(error.into());
    }
    let mut seen = HashSet::new();
    let items: Vec<_> = rows.iter().filter_map(|row| {
        let id = text(row, "series_id").filter(|id| series_id(id))?;
        let title = text(row, "series_name")?;
        seen.insert(id).then(|| CspItem {
            id: id.into(),
            title: title.into(),
            cover: cover(row, base),
            subtitle: Some("官网资料 · 仅支持公开预览".into()),
        })
    }).collect();
    if total != 0 && items.is_empty() {
        return Err("parse: 果果短剧目录没有有效条目".into());
    }
    Ok(CspList { items, page, page_count: Some(page_count.max(1)), total: Some(total) })
}

fn suggestions(body: &str, base: &Url, query: &str) -> Result<Vec<CspItem>, String> {
    let error = "parse: 果果短剧未返回有效的搜索建议";
    let data: Value = serde_json::from_str(body).map_err(|_| error)?;
    if demo(&data) {
        return Err(error.into());
    }
    let query = query.to_lowercase();
    let mut seen = HashSet::new();
    Ok(data["suggestionList"].as_array().ok_or(error)?.iter().filter_map(|row| {
        if demo(row) || row["word_type"] != "short_play_name" {
            return None;
        }
        let video = &row["video_data"];
        let id = text(video, "series_id").filter(|id| series_id(id))?;
        let title = text(row, "name")?;
        if text(row, "keyword") != Some(id) || !title.to_lowercase().contains(&query) || !seen.insert(id) {
            return None;
        }
        Some(CspItem {
            id: id.into(),
            title: title.into(),
            cover: cover(video, base),
            subtitle: Some("官网搜索建议 · 仅支持公开预览".into()),
        })
    }).take(10).collect())
}

fn public_preview(html: &str, base: &Url, series: &str, vid: &str) -> Result<Option<Url>, String> {
    let page = route(html, "player_(series_id)/page")?;
    if page["series_id"] != series || page["vid"] != vid {
        return Err("parse: 果果短剧返回了其他分集".into());
    }
    let seo = &page["publicVideoSeo"];
    if seo["available"] != true {
        return Ok(None);
    }
    let error = "parse: 果果短剧公开预览与所选分集不一致";
    if seo["seriesId"] != series || seo["itemId"] != vid {
        return Err(error.into());
    }
    let mut sources = HTML_TOKENS.captures_iter(html).filter_map(|token| token.name("video"))
        .flat_map(|video| ATTRIBUTE.captures_iter(video.as_str()))
        .filter(|attribute| attribute[1].eq_ignore_ascii_case("src"));
    let Some(src) = sources.next() else { return Ok(None) };
    if sources.next().is_some() {
        return Err(error.into());
    }
    let raw = (2..=4).find_map(|index| src.get(index)).ok_or(error)?.as_str();
    let path = format!("/video/public/{vid}/360p.mp4");
    let absolute = endpoint(base, &path)?;
    if raw != path && raw != absolute.as_str() {
        return Err(error.into());
    }
    Ok(Some(absolute))
}

#[async_trait]
impl CspSite for Guoguo {
    fn class(&self) -> &'static str { Self::CLASS }

    fn supports_search(&self) -> bool { true }

    fn validate_config(&self, ext: &str) -> Result<(), String> { site(ext).map(|_| ()) }

    fn accepts_selected_episode_id(&self, id: &str) -> bool { preview_id(id).is_some() }

    fn detail_owns_episode_catalogue(&self) -> bool { true }

    fn set_http_context(&self, proxy: Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.http.set_proxy(proxy, provider);
    }

    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy {
            self.http.set_discovery_proxy(proxy);
        }
        true
    }

    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let list = self.catalogue(1, &site(ext)?).await?;
        Ok(CspHome {
            categories: vec![CspCategory { id: CATEGORY.into(), name: "真人剧".into() }],
            items: list.items,
        })
    }

    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        if tid != CATEGORY {
            return Err("果果短剧分类不存在".into());
        }
        self.catalogue(page.max(1), &site(ext)?).await
    }

    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let page = page.max(1);
        let mut result = CspList { page, page_count: Some(1), ..Default::default() };
        let query = kw.trim();
        if page > 1 || query.is_empty() {
            return Ok(result);
        }
        let base = site(ext)?;
        let mut url = endpoint(&base, "/api/search/suggestion")?;
        url.query_pairs_mut().append_pair("query", query);
        result.items = suggestions(&self.get(&base, url, MAX_SUGGESTIONS).await?, &base, query)?;
        Ok(result)
    }

    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        if !series_id(id) {
            return Err("果果短剧剧目编号无效".into());
        }
        let base = site(ext)?;
        let mut url = endpoint(&base, "/detail")?;
        url.query_pairs_mut().append_pair("series_id", id);
        let page = route(&self.get(&base, url, MAX_HTML).await?, "detail_page")?;
        let series = &page["seriesDetail"];
        let title = text(series, "series_name").ok_or("parse: 果果短剧详情缺少标题")?;
        if series["series_id"] != id {
            return Err("parse: 果果短剧返回了其他剧目".into());
        }
        let mut episode = None;
        let mut preview_error = None;
        if let Some(vid) = series["vid_list"].get(0).and_then(Value::as_str).filter(|id| video_id(id)) {
            match self.preview(&base, id, vid).await {
                Ok(Some(_)) => episode = Some(CspEpisode {
                    id: format!("guoguo-preview:{id}:{vid}"),
                    title: format!("第 1 集 · {FLAG}"),
                    flag: FLAG.into(),
                }),
                Ok(None) => {},
                Err(error) => preview_error = Some(error),
            }
            super::pan_playback_guard::check_current()?;
        }
        let mut description = Vec::new();
        if let Some(intro) = text(series, "series_intro") {
            description.push(intro.to_owned());
        }
        if let Some(total) = series["episode_cnt"].as_u64().filter(|&n| n > 0) {
            description.push(format!("官网标注共 {total} 集"));
        }
        description.push(if episode.is_some() {
            "可播放第 1 集官网公开预览".into()
        } else if let Some(error) = preview_error {
            format!("公开预览暂无法确认：{}", error.trim_start_matches("network: ").trim_start_matches("parse: "))
        } else {
            "此剧暂无可播放的官网公开预览".into()
        });
        Ok(CspDetail {
            id: id.into(), title: title.into(), cover: cover(series, &base),
            description: Some(description.join("\n")), episodes: episode.into_iter().collect(),
        })
    }

    async fn play(&self, flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        if !flag.is_empty() && flag != FLAG {
            return Err("果果短剧所选线路无效".into());
        }
        let (series, vid) = preview_id(id).ok_or("果果短剧公开预览编号无效")?;
        let base = site(ext)?;
        let url = self.preview(&base, series, vid).await?.ok_or("果果短剧暂无此分集的官网公开预览")?;
        Ok(vec![CspPlay {
            url: url.into(),
            headers: vec![("User-Agent".into(), UA.into()), ("Referer".into(), base.into())],
            label: Some(FLAG.into()),
        }])
    }
}

crate::csp::register_site!(Guoguo);

#[cfg(test)]
#[path = "guoguo_tests.rs"]
mod tests;

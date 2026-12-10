//! Adapter for the reference Kanya catalogue and ordinary playback responses.
use std::collections::HashSet;
use std::sync::{Arc, LazyLock};
use std::time::Duration;

use async_trait::async_trait;
use regex::Regex;
use reqwest::{RequestBuilder, Url};
use serde::Deserialize;

use super::http_context::{bounded_response_text, CspHttpContext};
use super::libvio::strip_tags;
use super::sao_huo::attr_of;
use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

const DEFAULT_SITE: &str = "https://www.kankanya.pro";
const UA: &str =
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0 Safari/537.36";
const CATEGORIES: &[(&str, &str)] = &[("1", "电影"), ("2", "剧集"), ("3", "综艺"), ("4", "动漫")];
static LINKS: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?is)<a\b([^>]*)>(.*?)</a\s*>").unwrap());
static IMAGE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<img\b[^>]*>").unwrap());
static DETAIL: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^/detail/([0-9]{1,20})\.html$").unwrap());
static EPISODE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^/play/([0-9]{1,20})-([0-9]{1,10})-([0-9]{1,10})\.html$").unwrap()
});
static COMMENT: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?s)<!--.*?-->").unwrap());
static VERIFICATION: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?is)<title\b[^>]*>\s*(?:人机验证|安全验证)").unwrap());
static CATEGORY_PAGE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^/show/([1-4])--------([0-9]+)---\.html$").unwrap());
static TITLE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?is)<h1\b[^>]*>(.*?)</h1\s*>").unwrap());
static INTRO: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"(?is)<div\b[^>]*\bclass\s*=\s*["'][^"']*\bmodule-info-introduction-content\b[^"']*["'][^>]*>(.*?)</div\s*>"#).unwrap()
});
static TABS: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r#"(?is)\bdata-dropdown-value\s*=\s*["']([^"']+)["']"#).unwrap());
static PLAYER: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?is)<script\b[^>]*>\s*(?:var\s+)?player_aaaa\s*=\s*(\{.*?\})\s*;?\s*</script\s*>")
        .unwrap()
});

pub struct Kanya {
    client: CspHttpContext,
}

impl Kanya {
    pub const CLASS: &'static str = "Kanya";
    pub(crate) const VERIFICATION_MESSAGE: &'static str = "看鸭要求人机验证，当前未取得内容";

    pub fn new() -> Self {
        Self {
            client: CspHttpContext::new(|| {
                reqwest::Client::builder()
                    .user_agent(UA)
                    .timeout(Duration::from_secs(15))
            }),
        }
    }

    async fn get(&self, url: Url) -> Result<String, String> {
        self.client.check_url(url.as_str())?;
        read(self.client.client()?.get(url)).await
    }
}

fn site(ext: &str) -> Result<Url, String> {
    let ext = ext.trim();
    let value = serde_json::from_str::<serde_json::Value>(ext).ok();
    let raw = match &value {
        Some(value) => value
            .as_str()
            .or_else(|| value.get("site").and_then(|site| site.as_str())),
        None if ext.is_empty() => Some(DEFAULT_SITE),
        None => Some(ext),
    };
    raw.and_then(|raw| Url::parse(raw.trim()).ok())
        .filter(|url| {
            is_http(url) && url.path() == "/" && url.query().is_none() && url.fragment().is_none()
        })
        .ok_or_else(|| "看鸭站点地址无效，请填写站点首页地址".into())
}

fn is_http(url: &Url) -> bool {
    matches!(url.scheme(), "http" | "https")
        && url.host_str().is_some()
        && url.username().is_empty()
        && url.password().is_none()
}

fn link_url(base: &Url, raw: &str) -> Option<Url> {
    base.join(&raw.replace("&amp;", "&")).ok().filter(is_http)
}

fn path_url(base: &Url, path: &str) -> Result<Url, String> {
    base.join(path).map_err(|_| "看鸭页面地址无效".into())
}

async fn read(request: RequestBuilder) -> Result<String, String> {
    let response = request
        .send()
        .await
        .map_err(|_| "network: 看鸭请求未完成")?;
    if !response.status().is_success() {
        return Err(format!(
            "network: 看鸭返回 HTTP {}",
            response.status().as_u16()
        ));
    }
    let body = bounded_response_text(response, 4 * 1024 * 1024, "看鸭").await?;
    let body = COMMENT.replace_all(&body, "");
    if VERIFICATION.is_match(&body) {
        return Err(format!("network: {}", Kanya::VERIFICATION_MESSAGE));
    }
    Ok(body.into_owned())
}

fn cover(tag: &str, base: &Url) -> Option<String> {
    ["data-original", "data-src", "src"]
        .into_iter()
        .find_map(|attribute| link_url(base, &attr_of(tag, attribute)?))
        .map(Into::into)
}

fn cards(html: &str, base: &Url) -> Vec<CspItem> {
    let mut positions = std::collections::HashMap::new();
    let mut items: Vec<CspItem> = Vec::new();
    for link in LINKS.captures_iter(html) {
        let Some(url) = attr_of(&link[1], "href").and_then(|raw| link_url(base, &raw)) else {
            continue;
        };
        if url.origin() != base.origin() {
            continue;
        }
        let Some(matched) = DETAIL.captures(url.path()) else {
            continue;
        };
        let id = matched[1].to_owned();
        let image = IMAGE.find(&link[2]).map(|image| image.as_str());
        let title = attr_of(&link[1], "title")
            .or_else(|| image.and_then(|tag| attr_of(tag, "alt")))
            .map(|text| strip_tags(&text))
            .filter(|text| !text.is_empty())
            .unwrap_or_else(|| strip_tags(&link[2]));
        let cover = image.and_then(|tag| cover(tag, base));
        let index = *positions.entry(id.clone()).or_insert_with(|| {
            items.push(CspItem {
                id,
                title: String::new(),
                cover: None,
                subtitle: None,
            });
            items.len() - 1
        });
        if items[index].title.is_empty() {
            items[index].title = title;
        }
        if items[index].cover.is_none() {
            items[index].cover = cover;
        }
    }
    items.retain(|item| !item.title.is_empty());
    items
}

fn page_result(html: &str, base: &Url, page: u32) -> CspList {
    let category = CATEGORY_PAGE.captures(base.path());
    let mut last_page = page;
    let mut next = false;
    for link in LINKS.captures_iter(html) {
        let Some(target) = attr_of(&link[1], "href").and_then(|raw| link_url(base, &raw)) else {
            continue;
        };
        if target.origin() != base.origin() || &target == base || target.fragment().is_some() {
            continue;
        }
        if let Some(category) = &category {
            let Some(target) = CATEGORY_PAGE.captures(target.path()) else {
                continue;
            };
            if target[1] == category[1] {
                if let Ok(number) = target[2].parse::<u32>() {
                    last_page = last_page.max(number);
                }
            }
        } else if target.path().starts_with("/search/") {
            next |= strip_tags(&link[2]) == "下一页"
                || attr_of(&link[1], "rel")
                    .is_some_and(|rel| rel.split_ascii_whitespace().any(|token| token == "next"));
        }
    }
    CspList {
        items: cards(html, base),
        page,
        page_count: (!next).then_some(last_page),
        total: None,
    }
}

fn parse_detail(html: &str, base: &Url, id: &str) -> Result<CspDetail, String> {
    let title = TITLE
        .captures(html)
        .map(|m| strip_tags(&m[1]))
        .filter(|title| !title.is_empty())
        .ok_or("parse: 看鸭详情没有返回标题")?;
    let cover = IMAGE.find_iter(html).find_map(|m| {
        let tag = m.as_str();
        (attr_of(tag, "alt").is_some_and(|alt| strip_tags(&alt) == title))
            .then(|| cover(tag, base))
            .flatten()
    });
    let description = INTRO
        .captures(html)
        .map(|m| strip_tags(&m[1]))
        .filter(|text| !text.is_empty());
    let tabs: Vec<_> = TABS
        .captures_iter(html)
        .map(|m| strip_tags(&m[1]))
        .collect();
    let mut seen = HashSet::new();
    let mut episodes = Vec::new();
    for link in LINKS.captures_iter(html) {
        let Some(url) = attr_of(&link[1], "href").and_then(|raw| link_url(base, &raw)) else {
            continue;
        };
        if url.origin() != base.origin() {
            continue;
        }
        let Some(parts) = EPISODE.captures(url.path()) else {
            continue;
        };
        if &parts[1] != id || !seen.insert(url.path().to_owned()) {
            continue;
        }
        let index = parts[2].parse::<usize>().unwrap_or_default();
        let flag = index
            .checked_sub(1)
            .and_then(|i| tabs.get(i))
            .filter(|name| !name.is_empty())
            .cloned()
            .unwrap_or_else(|| format!("线路{}", &parts[2]));
        let title = strip_tags(&link[2]);
        episodes.push(CspEpisode {
            id: url.path().into(),
            flag,
            title: if title.is_empty() {
                format!("第{}集", &parts[3])
            } else {
                title
            },
        });
    }
    Ok(CspDetail {
        id: id.into(),
        title,
        cover,
        description,
        episodes,
    })
}

#[derive(Deserialize)]
struct Player {
    url: String,
}

#[derive(Deserialize)]
struct ResolvedPlayer {
    url: String,
    #[serde(default)]
    urlmode: serde_json::Value,
}

#[derive(Deserialize)]
struct PlayResponse {
    data: ResolvedPlayer,
}

fn decode_mode_one(raw: &str) -> Option<String> {
    use super::shared::b64_decode;

    // Kanya.customStrDecode uses the lowercase MD5 hex of "test".
    let unmasked: Vec<_> = b64_decode(raw)
        .ok()?
        .into_iter()
        .zip(b"098f6bcd4621d373cade4e832627b4f6".iter().cycle())
        .map(|(byte, mask)| byte ^ mask)
        .filter(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'+' | b'/' | b'='))
        .collect();
    let fields = String::from_utf8(b64_decode(std::str::from_utf8(&unmasked).ok()?).ok()?).ok()?;
    let mut fields = fields.splitn(3, '/');
    let decoded_alphabet = b64_decode(fields.next()?).ok()?;
    let encoded_alphabet = b64_decode(fields.next()?).ok()?;
    let payload = b64_decode(fields.next()?).ok()?;
    let mut decoded = Vec::with_capacity(payload.len());
    for byte in payload {
        let replacement = if byte.is_ascii_alphabetic() {
            encoded_alphabet
                .iter()
                .position(|candidate| *candidate == byte)
                .and_then(|index| decoded_alphabet.get(index).copied())
        } else {
            None
        };
        decoded.push(replacement.unwrap_or(byte));
    }
    Some(decoded.into_iter().map(char::from).collect())
}

fn decode_mode_two(raw: &str) -> Option<String> {
    const ALPHABET: &[u8] = b"PXhw7UT1B0a9kQDKZsjIASmOezxYG4CHo5Jyfg2b8FLpEvRr3WtVnlqMidu6cN";
    Some(
        super::shared::b64_decode(raw)
            .ok()?
            .into_iter()
            .skip(1)
            .step_by(3)
            .map(|byte| {
                char::from(
                    ALPHABET
                        .iter()
                        .position(|candidate| *candidate == byte)
                        .map_or(byte, |index| ALPHABET[(index + 59) % ALPHABET.len()]),
                )
            })
            .collect(),
    )
}

fn resolve_media_url(page: &Url, raw: &str, mode_two: bool) -> Option<Url> {
    if let Some(url) = media_url(page, raw) {
        return Some(url);
    }
    let (first, second): (fn(&str) -> Option<String>, fn(&str) -> Option<String>) = if mode_two {
        (decode_mode_two, decode_mode_one)
    } else {
        (decode_mode_one, decode_mode_two)
    };
    [first, second]
        .into_iter()
        .find_map(|decode| media_url(page, &decode(raw)?))
}

fn media_url(base: &Url, raw: &str) -> Option<Url> {
    if !["/", "http://", "https://"]
        .into_iter()
        .any(|prefix| raw.starts_with(prefix))
    {
        return None;
    }
    let url = link_url(base, raw)?;
    let path = url.path().to_ascii_lowercase();
    ([".m3u8", ".mpd", ".mp4", ".mkv", ".webm", ".flv", ".ts"]
        .iter()
        .any(|extension| path.ends_with(extension)))
    .then_some(url)
}

#[async_trait]
impl CspSite for Kanya {
    fn class(&self) -> &'static str {
        Self::CLASS
    }

    fn validate_config(&self, ext: &str) -> Result<(), String> {
        site(ext).map(|_| ())
    }

    fn supports_search(&self) -> bool {
        true
    }

    fn accepts_selected_episode_id(&self, id: &str) -> bool {
        EPISODE.is_match(id)
    }

    fn set_http_context(&self, store: Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.client.set_proxy(store, provider);
    }

    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy {
            self.client.set_discovery_proxy(proxy);
        }
        true
    }

    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let base = site(ext)?;
        let items = cards(&self.get(base.clone()).await?, &base);
        if items.is_empty() {
            return Err("parse: 看鸭首页没有可浏览条目".into());
        }
        let categories = CATEGORIES
            .iter()
            .map(|&(id, name)| CspCategory {
                id: id.into(),
                name: name.into(),
            })
            .collect();
        Ok(CspHome { categories, items })
    }

    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        if !CATEGORIES.iter().any(|&(id, _)| id == tid) {
            return Err("看鸭分类不存在".into());
        }
        let page = page.max(1);
        let base = site(ext)?;
        let url = path_url(&base, &format!("/show/{tid}--------{page}---.html"))?;
        let html = self.get(url.clone()).await?;
        Ok(page_result(&html, &url, page))
    }

    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let page = page.max(1);
        let path = if page == 1 {
            "/search/-------------.html".into()
        } else {
            format!("/search/----------{page}---.html")
        };
        let mut url = path_url(&site(ext)?, &path)?;
        url.query_pairs_mut().append_pair("wd", kw.trim());
        let html = self.get(url.clone()).await?;
        Ok(page_result(&html, &url, page))
    }

    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        if id.is_empty() || id.len() > 20 || !id.bytes().all(|byte| byte.is_ascii_digit()) {
            return Err("看鸭详情编号无效".into());
        }
        let base = site(ext)?;
        let url = path_url(&base, &format!("/detail/{id}.html"))?;
        parse_detail(&self.get(url.clone()).await?, &url, id)
    }

    async fn play(&self, _flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        if !EPISODE.is_match(id) {
            return Err("看鸭选集编号无效".into());
        }
        let base = site(ext)?;
        let page = path_url(&base, id)?;
        let html = self.get(page.clone()).await?;
        let player: Player = PLAYER
            .captures(&html)
            .and_then(|m| serde_json::from_str(&m[1]).ok())
            .ok_or("parse: 看鸭播放页没有有效的播放器数据")?;
        let url = if let Some(url) = media_url(&page, &player.url) {
            url
        } else {
            if player.url.trim().is_empty() {
                return Err("parse: 看鸭播放页没有视频标识".into());
            }
            let endpoint = path_url(&base, "/yaplay/api.php")?;
            self.client.check_url(endpoint.as_str())?;
            let parsed = read(
                self.client
                    .client()?
                    .post(endpoint)
                    .header("Referer", page.as_str())
                    .form(&[("vid", player.url.as_str())]),
            )
            .await
            .and_then(|body| {
                let response: PlayResponse =
                    serde_json::from_str(&body).map_err(|_| "parse: 看鸭取流响应缺少有效数据")?;
                let mode_two = response.data.urlmode.as_str() == Some("2")
                    || response.data.urlmode.as_u64() == Some(2);
                resolve_media_url(&page, &response.data.url, mode_two)
                    .ok_or_else(|| "parse: 看鸭未返回可播放的媒体地址".into())
            });
            match parsed {
                Ok(url) => url,
                Err(error) if error.contains(Kanya::VERIFICATION_MESSAGE) => return Err(error),
                Err(error) => resolve_media_url(&page, &player.url, false).ok_or(error)?,
            }
        };
        Ok(vec![CspPlay {
            url: url.into(),
            headers: vec![
                ("Referer".into(), base.into()),
                ("User-Agent".into(), UA.into()),
            ],
            label: None,
        }])
    }
}

crate::csp::register_site!(Kanya);

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csp::http_context::test_support::serve;
    use crate::provider::MediaProvider;
    use axum::{
        http::{Method, StatusCode},
        response::IntoResponse,
    };

    const CARDS: &str = r#"<a href="/detail/42.html"><img data-original="/cover.png"></a>
        <a href="/detail/42.html" title="Series &amp; One">Series</a>
        <a href="https://other.invalid/detail/8.html">Unrelated</a>"#;
    const DETAILS: &str = r#"<h1>Series &amp; One</h1><img src="/cover.png" alt="Series &amp; One">
        <div class="module-info-introduction-content">Synopsis</div>
        <div data-dropdown-value="Blue"></div><div data-dropdown-value="Green"></div>
        <a href="/play/42-1-1.html"><span>第1集</span></a>
        <a href="/play/42-1-2.html"><span>第2集</span></a>
        <a href="/play/42-2-2.html"><span>第2集</span></a>
        <a href="/play/404-1-2.html"><span>Unrelated</span></a>"#;
    // Fixed encodings of /media/second.mp4?signature=AbC.
    const MODE_ONE: &str = "Z29cLVcOEyxiWwNQKV5fRDo2VVVXV3JrfG5oXTFxPANpQ3Y1ezUxEW5yYF0ze3VwNjYQKmYzcmVlXVpjMGMeemVDelJiDjEWe2B0ZzJYR2Y1Cj4yYlRhS1NwQm84TlYPfAhUEmIPFwViB0JEPWZTQAA2IRxRLWpaUGJeBDsFDn1VVGovYAgpD3kEVQA+ZEN0MlAhEmEOYmBTBGB9NwUwQWR/aiB7N1oxeWN4YjJkT3w1Nz4yYwlQa2BbSl81YiMPYGoBK3sINRBjWlZGBWZASTYMVQRnIHIBZVp/BgZjKGNlagENZFEhEm1ceHopZGVGNwxVNGIwSEJnXXcOMmVbCw==";
    const MODE_TWO: &str = "eC95eHp5eFl5eGN5eDZ5eFF5eC95eEF5eFl5eFh5eHl5eE15eGN5eC55eHp5eFJ5eG95eD95eEF5eDZ5eDh5eE15eFF5eGx5eE55eHR5eFl5eD15eE95eEx5eDV5";

    #[tokio::test]
    async fn playback_reads_both_encoded_modes_and_can_use_the_page_value() {
        let fixture = serve(|request| match request.uri.path() {
            "/play/42-1-1.html" => {
                format!(r#"<script>player_aaaa={{"url":"{MODE_ONE}"}}</script>"#).into_response()
            }
            "/play/42-1-2.html" | "/play/42-1-3.html" => {
                r#"<script>player_aaaa={"url":"opaque-id"}</script>"#.into_response()
            }
            "/yaplay/api.php" => {
                let referer = request.headers["referer"].to_str().unwrap();
                if referer.ends_with("/play/42-1-1.html") {
                    return "{}".into_response();
                }
                let (url, mode) = if referer.ends_with("/play/42-1-2.html") {
                    (MODE_ONE, serde_json::json!("1"))
                } else {
                    (MODE_TWO, serde_json::json!(2))
                };
                serde_json::json!({"data":{"url":url,"urlmode":mode}})
                    .to_string()
                    .into_response()
            }
            _ => (StatusCode::NOT_FOUND, "unexpected fixture request").into_response(),
        })
        .await;
        let site = Kanya::new();
        for episode in 1..=3 {
            let streams = site
                .play("", &format!("/play/42-1-{episode}.html"), &fixture.url)
                .await
                .unwrap();
            assert_eq!(
                streams[0].url,
                format!("{}/media/second.mp4?signature=AbC", fixture.url)
            );
        }
        assert_eq!(fixture.hits.lock().unwrap().len(), 6);
    }

    #[test]
    fn category_pages_can_use_numbered_links_without_next_label() {
        let base = Url::parse("https://kanya.invalid/show/2--------2---.html").unwrap();
        let html = r#"<a href="/show/2--------1---.html">1</a><a href="/show/2--------4---.html">4</a>
            <a href="/show/3--------99---.html">99</a><a href="https://other.invalid/show/2--------99---.html">99</a>"#;
        assert_eq!(page_result(html, &base, 2).page_count, Some(4));
        assert_eq!(page_result(html, &base, 4).page_count, Some(4));
    }

    #[tokio::test]
    async fn registered_adapter_lists_searches_and_resolves_only_selected_episode() {
        let fixture = serve(|request| match request.uri.path() {
            "/" | "/show/2--------2---.html" => CARDS.into_response(),
            "/search/-------------.html" => {
                let query = request.uri.query().unwrap();
                assert_eq!(query, "wd=a%26b+%E4%B8%AD");
                CARDS.into_response()
            }
            "/detail/42.html" => DETAILS.into_response(),
            "/play/42-2-2.html" => {
                r#"<script>var player_aaaa={"url":"id+42&2"};</script>"#.into_response()
            }
            "/yaplay/api.php" => {
                assert_eq!(request.method, Method::POST);
                assert!(request.headers["referer"]
                    .to_str()
                    .unwrap()
                    .ends_with("/play/42-2-2.html"));
                assert_eq!(&request.body[..], b"vid=id%2B42%262");
                r#"{"data":{"url":"/media/second.mp4?signature=AbC"}}"#.into_response()
            }
            _ => (StatusCode::NOT_FOUND, "unexpected fixture request").into_response(),
        })
        .await;
        let site = crate::csp::route("csp_Kanya").unwrap();
        assert!(site.discovery_proxy(None));
        assert!(site.supports_search());
        let home = site.home(&fixture.url).await.unwrap();
        assert_eq!(home.categories.len(), 4);
        assert_eq!(home.items.len(), 1);
        assert_eq!(home.items[0].title, "Series & One");
        assert_eq!(
            home.items[0].cover,
            Some(format!("{}/cover.png", fixture.url))
        );
        assert_eq!(
            site.list("2", 2, &fixture.url).await.unwrap().items[0].id,
            "42"
        );
        assert_eq!(
            site.search("a&b 中", 1, &fixture.url).await.unwrap().items[0].id,
            "42"
        );
        let detail = site.detail("42", &fixture.url).await.unwrap();
        assert_eq!(detail.episodes.len(), 3);
        assert_eq!(detail.episodes[2].flag, "Green");
        assert_eq!(detail.description.as_deref(), Some("Synopsis"));
        assert_eq!(detail.cover, home.items[0].cover);
        let provider =
            super::super::provider::CspProvider::for_test("kanya-test", site, &fixture.url);
        let stream = provider
            .resolve(
                &crate::model::MediaId::new("kanya-test", "42"),
                &crate::model::PlayRequest {
                    episode_id: Some(detail.episodes[2].id.clone()),
                    flag: Some("Green".into()),
                    ..Default::default()
                },
            )
            .await
            .unwrap();
        assert_eq!(
            stream[0].url,
            format!("{}/media/second.mp4?signature=AbC", fixture.url)
        );
        assert_eq!(fixture.hits.lock().unwrap().len(), 6);
    }

    #[tokio::test]
    async fn verification_is_an_upstream_failure_and_does_not_request_parser() {
        let fixture = serve(|_| "<TITLE>\n 人机验证</TITLE>".into_response()).await;
        let site = Kanya::new();
        assert_eq!(
            site.home(&fixture.url).await.unwrap_err(),
            "network: 看鸭要求人机验证，当前未取得内容"
        );
        assert!(site
            .play("", "/play/42-1-2.html", &fixture.url)
            .await
            .unwrap_err()
            .contains("人机验证"));
        assert!(site
            .play("", "//other.invalid/play/42-1-2.html", &fixture.url)
            .await
            .is_err());
        assert_eq!(fixture.hits.lock().unwrap().len(), 2);
    }

    #[tokio::test]
    async fn parser_html_and_share_pages_are_not_playable_media() {
        let fixture = serve(|request| match request.uri.path() {
            "/play/42-1-1.html" => {
                r#"<script>player_aaaa={"url":"https://pan.baidu.com/s/abc"}</script>"#
                    .into_response()
            }
            _ => r#"{"data":{"url":"https://other.invalid/watch/1.html"}}"#.into_response(),
        })
        .await;
        let result = Kanya::new()
            .play("", "/play/42-1-1.html", &fixture.url)
            .await;
        assert_eq!(result.unwrap_err(), "parse: 看鸭未返回可播放的媒体地址");
        assert!(site(r#"{"site":"https://user@kanya.invalid"}"#).is_err());
        assert!(site(r#"{"site":"https://kanya.invalid/path"}"#).is_err());
    }
}

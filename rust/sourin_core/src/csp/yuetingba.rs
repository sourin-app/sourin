//! Native equivalent of tushen6/James py/悦听吧.py at 4b0d7902.
use std::collections::{BTreeSet, HashSet};
use std::sync::{Arc, LazyLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use aes::cipher::{block_padding::Pkcs7, BlockDecryptMut, KeyIvInit};
use async_trait::async_trait;
use regex::Regex;
use reqwest::{Response, StatusCode, Url};
use serde_json::Value;

use super::http_context::{bounded_response_text, CspHttpContext};
use super::libvio::{decode_entities, strip_tags};
use super::sao_huo::attr_of;
use super::shared::{b64_decode, md5_hex};
use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

const BASE: &str = "http://yuetingba.cn/";
const UA: &str =
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/120.0.0.0 Safari/537.36";
const FLAG: &str = "悦听吧";
const SERVER_KEY: &str = "le95G3hnFDJsBE+1/v9eYw==";
const SERVER_IV: &str = "IvswQFEUdKYf+d1wKpYLTg==";
const CATEGORIES: &[(&str, &str)] = &[
    ("1", "玄幻"),
    ("2", "历史"),
    ("3", "武侠"),
    ("4", "都市"),
    ("5", "科幻"),
    ("6", "名著"),
    ("7", "女频"),
    ("8", "社科"),
    ("9", "儿童"),
    ("a", "评书"),
];
static UUID: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
        .unwrap()
});
static LINKS: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?is)<a\b([^>]*)>(.*?)</a\s*>").unwrap());
static IMAGE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<img\b[^>]*>").unwrap());
static DIV: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<div\b[^>]*>").unwrap());
static BOOK_LINK: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^/book/detail/([^/]+)/([0-9]+)$").unwrap());
static TOTAL: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"共\s*([0-9]+)\s*条").unwrap());
static TITLE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?is)<h1\b[^>]*>(.*?)</h1\s*>").unwrap());
static EPISODE_CALL: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^\s*testFn\('([^']+)'\)\s*;?\s*$").unwrap());

pub struct Yuetingba {
    client: CspHttpContext,
}

impl Yuetingba {
    pub const CLASS: &'static str = "Yuetingba";

    pub fn new() -> Self {
        Self {
            client: CspHttpContext::new(|| {
                reqwest::Client::builder()
                    .user_agent(UA)
                    .timeout(Duration::from_secs(15))
                    .no_proxy()
            }),
        }
    }

    async fn request(&self, base: &Url, url: Url) -> Result<Response, String> {
        self.client.check_url(url.as_str())?;
        self.client
            .client()?
            .get(url)
            .header("Referer", base.as_str())
            .send()
            .await
            .map_err(|e| format!("network: 悦听吧请求未完成：{}", e.without_url()))
    }

    async fn get(&self, base: &Url, url: Url) -> Result<String, String> {
        Self::response_text(self.request(base, url).await?, 4 * 1024 * 1024).await
    }

    async fn response_text(response: Response, limit: usize) -> Result<String, String> {
        if !response.status().is_success() {
            return Err(format!(
                "network: 悦听吧返回 HTTP {}",
                response.status().as_u16()
            ));
        }
        bounded_response_text(response, limit, FLAG).await
    }

    async fn audio_url(&self, base: &Url, id: &str) -> Result<Option<CspPlay>, String> {
        let response = self
            .request(
                base,
                endpoint(base, &format!("/api/app/docs-listen/{id}/audio-url"))?,
            )
            .await?;
        if matches!(response.status(), StatusCode::NOT_FOUND | StatusCode::GONE) {
            return Ok(None);
        }
        let raw = Self::response_text(response, 8192).await?;
        let raw = raw.trim();
        let url = Url::parse(raw)
            .ok()
            .filter(|url| is_http(url) && !raw.chars().any(char::is_whitespace))
            .ok_or("parse: 悦听吧音频地址无效")?;
        Ok(Some(CspPlay {
            url: url.into(),
            headers: Vec::new(),
            label: Some(FLAG.into()),
        }))
    }

    fn playback_headers(&self, play: &mut CspPlay, base: &Url) -> Result<(), String> {
        self.client.check_url(&play.url)?;
        play.headers = vec![
            ("User-Agent".into(), UA.into()),
            ("Referer".into(), base.to_string()),
        ];
        Ok(())
    }

    async fn detail_pages(&self, id: &str, base: &Url) -> Result<CspDetail, String> {
        let html = self
            .get(base, endpoint(base, &format!("/book/detail/{id}/0"))?)
            .await?;
        let title = TITLE
            .captures(&html)
            .map(|c| strip_tags(&c[1]))
            .filter(|s| !s.is_empty())
            .ok_or("parse: 悦听吧详情缺少书名")?;
        let mut episodes = episodes(&html);
        let mut offsets = BTreeSet::new();
        let count = Regex::new(r#"(?is)集\s*数：?\s*</span>\s*<span\b[^>]*>\s*([0-9]+)"#)
            .unwrap()
            .captures(&html)
            .and_then(|c| c[1].parse::<u32>().ok());
        if let Some(count) = count {
            if count > 25_800 {
                return Err("parse: 悦听吧选集分页超过上限".into());
            }
            offsets.extend((200..count).step_by(200));
        }
        for link in LINKS.captures_iter(&html) {
            let Some(raw) = attr_of(&link[1], "href") else {
                continue;
            };
            let Some(url) = http_link(base, &raw).filter(|u| u.origin() == base.origin()) else {
                continue;
            };
            let Some(parts) = BOOK_LINK.captures(url.path()) else {
                continue;
            };
            if &parts[1] == id {
                if let Ok(offset) = parts[2].parse::<u32>() {
                    offsets.insert(offset);
                }
            }
        }
        offsets.remove(&0);
        if offsets.len() > 128 {
            return Err("parse: 悦听吧选集分页超过上限".into());
        }
        let mut seen: HashSet<_> = episodes.iter().map(|e| e.id.clone()).collect();
        for offset in offsets {
            let more = self
                .get(
                    base,
                    endpoint(base, &format!("/book/detail/{id}/{offset}"))?,
                )
                .await?;
            let next = episodes_from_page(&more)?;
            for episode in next {
                if seen.insert(episode.id.clone()) {
                    episodes.push(episode);
                }
            }
        }
        if episodes.is_empty() {
            return Err("parse: 悦听吧详情没有选集".into());
        }
        let cover =
            Regex::new(r#"(?is)<div\b[^>]*class=["']books-detail-img["'][^>]*>\s*(<img\b[^>]*>)"#)
                .unwrap()
                .captures(&html)
                .and_then(|c| attr_of(&c[1], "src"))
                .and_then(|raw| http_link(base, &raw))
                .map(Into::into);
        let description = Regex::new(
            r#"(?is)内容简介：</h4>.*?<div\b[^>]*\btext-desc-content\b[^>]*>(.*?)</div>"#,
        )
        .unwrap()
        .captures(&html)
        .map(|c| strip_tags(&c[1]))
        .filter(|s| !s.is_empty());
        Ok(CspDetail {
            id: id.into(),
            title,
            cover,
            description,
            episodes,
        })
    }
}

fn site(ext: &str) -> Result<Url, String> {
    let value: Value = if ext.trim().is_empty() {
        Value::Null
    } else {
        serde_json::from_str(ext).unwrap_or_else(|_| Value::String(ext.to_owned()))
    };
    let raw = match &value {
        Value::Null => Some(BASE),
        Value::String(raw) => Some(raw.as_str()),
        Value::Object(map) => match map.get("url").or_else(|| map.get("site")) {
            None => Some(BASE),
            Some(value) => value.as_str(),
        },
        _ => None,
    };
    raw.and_then(|raw| Url::parse(raw.trim()).ok())
        .filter(|url| {
            is_http(url) && url.path() == "/" && url.query().is_none() && url.fragment().is_none()
        })
        .ok_or_else(|| "悦听吧站点地址无效，请填写站点首页地址".into())
}

fn is_http(url: &Url) -> bool {
    matches!(url.scheme(), "http" | "https")
        && url.host_str().is_some()
        && url.username().is_empty()
        && url.password().is_none()
}

fn http_link(base: &Url, raw: &str) -> Option<Url> {
    base.join(&decode_entities(raw)).ok().filter(is_http)
}

fn endpoint(base: &Url, path: &str) -> Result<Url, String> {
    base.join(path).map_err(|_| "悦听吧请求地址无效".into())
}

fn cards(html: &str, base: &Url) -> Vec<CspItem> {
    let starts: Vec<_> = DIV
        .find_iter(html)
        .filter(|tag| {
            attr_of(tag.as_str(), "class").is_some_and(|classes| {
                classes
                    .split_ascii_whitespace()
                    .any(|class| class == "section-box-list-item")
            })
        })
        .map(|m| m.start())
        .chain(std::iter::once(html.len()))
        .collect();
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for pair in starts.windows(2) {
        let block = &html[pair[0]..pair[1]];
        for link in LINKS.captures_iter(block) {
            let Some(url) = attr_of(&link[1], "href")
                .and_then(|s| http_link(base, &s))
                .filter(|u| u.origin() == base.origin())
            else {
                continue;
            };
            let Some(parts) = BOOK_LINK.captures(url.path()) else {
                continue;
            };
            let id = &parts[1];
            let title = strip_tags(&link[2]);
            if !UUID.is_match(id) || title.is_empty() || !seen.insert(id.to_owned()) {
                continue;
            }
            let cover = IMAGE
                .find(block)
                .and_then(|m| attr_of(m.as_str(), "src"))
                .and_then(|s| http_link(base, &s))
                .map(Into::into);
            out.push(CspItem {
                id: id.into(),
                title,
                cover,
                subtitle: None,
            });
        }
    }
    out
}

fn page_result(html: &str, base: &Url, page: u32) -> Result<CspList, String> {
    let items = cards(html, base);
    let total = TOTAL.captures(html).and_then(|m| m[1].parse::<u64>().ok());
    if items.is_empty() && total != Some(0) {
        return Err("parse: 悦听吧页面没有有效书目或空结果标记".into());
    }
    let page_count = total
        .map(|n| n.div_ceil(10).max(1).min(u32::MAX as u64) as u32)
        .or_else(|| {
            Some(if items.len() >= 10 {
                page.saturating_add(1)
            } else {
                page
            })
        });
    Ok(CspList {
        items,
        page,
        page_count,
        total,
    })
}

fn episodes(html: &str) -> Vec<CspEpisode> {
    let mut seen = HashSet::new();
    let mut parsed: Vec<_> = LINKS
        .captures_iter(html)
        .filter_map(|link| {
            let id = attr_of(&link[1], "href")
                .and_then(|href| {
                    href.strip_prefix("/book/ting/")
                        .filter(|id| UUID.is_match(id))
                        .map(str::to_owned)
                })
                .or_else(|| {
                    let call = attr_of(&link[1], "onclick")?;
                    Some(EPISODE_CALL.captures(&call)?[1].to_owned())
                })?;
            let title = attr_of(&link[1], "title")
                .map(|s| strip_tags(&s))
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| strip_tags(&link[2]));
            (UUID.is_match(&id) && !title.is_empty() && seen.insert(id.clone())).then_some(
                CspEpisode {
                    id,
                    title,
                    flag: FLAG.into(),
                },
            )
        })
        .collect();
    if parsed.is_empty() {
        let anchors =
            Regex::new(r#"(?is)\bid=["']item_([^"']+)["'][^>]*>.*?<a\b[^>]*>(.*?)</a>"#).unwrap();
        for item in anchors.captures_iter(html) {
            let id = item[1].to_owned();
            let title = strip_tags(&item[2]);
            if UUID.is_match(&id) && !title.is_empty() && seen.insert(id.clone()) {
                parsed.push(CspEpisode {
                    id,
                    title,
                    flag: FLAG.into(),
                });
            }
        }
    }
    parsed
}

fn episodes_from_page(html: &str) -> Result<Vec<CspEpisode>, String> {
    let parsed = episodes(html);
    if parsed.is_empty() {
        Err("parse: 悦听吧选集分页未返回内容".into())
    } else {
        Ok(parsed)
    }
}

fn js_string(html: &str, name: &str) -> Result<String, String> {
    let re = Regex::new(&format!(
        r#"\b(?:var|let|const)\s+{}\s*=\s*["']([^"']*)["']"#,
        regex::escape(name)
    ))
    .unwrap();
    re.captures(html)
        .map(|c| decode_entities(&c[1]))
        .filter(|s| !s.is_empty())
        .ok_or_else(|| format!("parse: 悦听吧页面缺少 {name}"))
}

fn decrypt(cipher: &str, key: &[u8], iv: &[u8]) -> Result<String, String> {
    let mut bytes = b64_decode(cipher).map_err(|_| "parse: 悦听吧密文不是 Base64")?;
    let plain = match key.len() {
        16 => cbc::Decryptor::<aes::Aes128>::new_from_slices(key, iv)
            .map_err(|_| "parse: 悦听吧密钥无效")?
            .decrypt_padded_mut::<Pkcs7>(&mut bytes),
        32 => cbc::Decryptor::<aes::Aes256>::new_from_slices(key, iv)
            .map_err(|_| "parse: 悦听吧密钥无效")?
            .decrypt_padded_mut::<Pkcs7>(&mut bytes),
        _ => return Err("parse: 悦听吧密钥长度无效".into()),
    }
    .map_err(|_| "parse: 悦听吧响应解密失败")?;
    String::from_utf8(plain.to_vec()).map_err(|_| "parse: 悦听吧解密结果不是 UTF-8".into())
}

fn episode_keys(id: &str, created: &str) -> Result<(Vec<u8>, Vec<u8>), String> {
    if !UUID.is_match(id) {
        return Err("悦听吧选集编号无效".into());
    }
    let id = id.replace('-', "");
    let mut digits: Vec<_> = created.bytes().filter(|b| !b"-:T. ".contains(b)).collect();
    if digits.is_empty() || !digits.iter().all(u8::is_ascii_digit) {
        return Err("parse: 悦听吧选集时间无效".into());
    }
    digits.resize(20, b'0');
    let key = id
        .bytes()
        .enumerate()
        .map(|(i, b)| b + digits[i % 20] - b'0')
        .collect();
    let iv = (5..=20)
        .rev()
        .map(|i| id.as_bytes()[i] + digits[i - 1] - b'0')
        .collect();
    Ok((key, iv))
}

fn text<'a>(v: &'a Value, field: &str) -> Result<&'a str, String> {
    v.get(field)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| format!("parse: 悦听吧响应缺少 {field}"))
}

fn media_urls(
    data: &Value,
    html: &str,
    episode: &str,
    expires: u64,
) -> Result<Vec<CspPlay>, String> {
    if text(data, "id")? != episode {
        return Err("parse: 悦听吧返回了其他选集".into());
    }
    let book = text(data, "bookId")?;
    if !UUID.is_match(book) {
        return Err("parse: 悦听吧书目编号无效".into());
    }
    let (key, iv) = episode_keys(episode, text(data, "creationTime")?)?;
    let path = decrypt(text(data, "efi")?, &key, &iv)?;
    let filename = path
        .trim()
        .trim_end_matches('/')
        .rsplit('/')
        .next()
        .unwrap_or_default();
    let filename = urlencoding::decode(filename).map_err(|_| "parse: 悦听吧音频文件名无效")?;
    if filename.is_empty() || filename.contains(['/', '\\', '\0']) {
        return Err("parse: 悦听吧音频文件名无效".into());
    }
    let salt = js_string(html, "sk")?;
    let py = js_string(html, "py")?;
    let assl = js_string(html, "assl")?.replacen(&salt, "", 1);
    let servers: Value = serde_json::from_str(&decrypt(
        &assl,
        &b64_decode(SERVER_KEY)?,
        &b64_decode(SERVER_IV)?,
    )?)
    .map_err(|_| "parse: 悦听吧音频服务器列表无效")?;
    let servers = servers
        .as_array()
        .ok_or("parse: 悦听吧音频服务器列表无效")?;
    let pool: Vec<_> = servers
        .iter()
        .filter(|s| {
            (s["AsType"] == "1" || s["AsType"] == 1)
                && s["Type"] == "A"
                && s["Ratio"].as_f64().unwrap_or(0.0) > 0.0
        })
        .collect();
    let group = book.rsplit('-').next().unwrap();
    let dedicated = |s: &&Value| match &s["BookIds"] {
        Value::String(ids) => ids.contains(group),
        Value::Array(ids) => ids
            .iter()
            .any(|id| id.as_str().is_some_and(|id| id.contains(group))),
        _ => false,
    };
    let has_dedicated = pool.iter().any(dedicated);
    let token = md5_hex(&format!("{filename}|{expires}|{salt}"));
    let mut out = Vec::new();
    for server in pool
        .iter()
        .filter(|s| {
            if has_dedicated {
                dedicated(s)
            } else {
                s["BookIds"].is_null()
                    || s["BookIds"] == ""
                    || s["BookIds"].as_array().is_some_and(Vec::is_empty)
            }
        })
        .take(8)
    {
        let scheme = text(server, "Scheme")?;
        let host = text(server, "Value")?;
        let port = server["Port"]
            .as_u64()
            .or_else(|| server["Port"].as_str()?.parse().ok())
            .filter(|n| *n > 0 && *n <= u16::MAX as u64)
            .ok_or("parse: 悦听吧音频端口无效")?;
        let mut url = Url::parse(&format!("{scheme}://{host}:{port}/"))
            .map_err(|_| "parse: 悦听吧音频地址无效")?;
        if !is_http(&url) || url.path() != "/" || url.query().is_some() || url.fragment().is_some()
        {
            return Err("parse: 悦听吧音频地址无效".into());
        }
        let name = server["Name"].as_str().unwrap_or_default();
        let path = if name.ends_with("_p") {
            format!("/{py}_{book}/{filename}")
        } else if name.ends_with("_b") {
            format!("/myfiles/host/listen/booksdir/{py}_{book}/{filename}")
        } else {
            urlencoding::decode(path.trim())
                .map_err(|_| "parse: 悦听吧音频路径无效")?
                .into_owned()
        };
        if !path.starts_with('/') || path.contains(['\\', '\0']) {
            return Err("parse: 悦听吧音频路径无效".into());
        }
        let encoded = path
            .split('/')
            .map(|s| urlencoding::encode(s).into_owned())
            .collect::<Vec<_>>()
            .join("/");
        url.set_path(&encoded);
        url.query_pairs_mut()
            .append_pair("token", &token)
            .append_pair("expire", &expires.to_string());
        out.push(CspPlay {
            url: url.into(),
            headers: Vec::new(),
            label: Some(format!("悦听吧 {}", out.len() + 1)),
        });
    }
    if out.is_empty() {
        return Err("parse: 悦听吧没有可用的音频服务器".into());
    }
    Ok(out)
}

#[async_trait]
impl CspSite for Yuetingba {
    fn class(&self) -> &'static str {
        Self::CLASS
    }
    fn validate_config(&self, ext: &str) -> Result<(), String> {
        site(ext).map(|_| ())
    }
    fn supports_search(&self) -> bool {
        true
    }
    fn is_audio_only(&self) -> bool {
        true
    }
    fn accepts_selected_episode_id(&self, id: &str) -> bool {
        UUID.is_match(id)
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
        let html = self.get(&base, base.clone()).await?;
        let items = cards(&html, &base);
        if items.is_empty() {
            return Err("parse: 悦听吧首页没有有效书目".into());
        }
        Ok(CspHome {
            categories: CATEGORIES
                .iter()
                .map(|&(id, name)| CspCategory {
                    id: id.into(),
                    name: name.into(),
                })
                .collect(),
            items,
        })
    }
    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        if !CATEGORIES.iter().any(|&(id, _)| id == tid) {
            return Err("悦听吧分类不存在".into());
        }
        let page = page.max(1);
        let base = site(ext)?;
        let html = self
            .get(&base, endpoint(&base, &format!("/book/{tid}/{page}"))?)
            .await?;
        page_result(&html, &base, page)
    }
    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        if kw.trim().is_empty() {
            return Err("搜索关键词为空".into());
        }
        let page = page.max(1);
        let base = site(ext)?;
        let mut url = endpoint(&base, "/search")?;
        url.query_pairs_mut()
            .append_pair("type", "1")
            .append_pair("name", kw.trim())
            .append_pair("pageIndex", &page.to_string());
        let html = self.get(&base, url).await?;
        page_result(&html, &base, page)
    }
    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        if !UUID.is_match(id) {
            return Err("悦听吧书目编号无效".into());
        }
        tokio::time::timeout(Duration::from_secs(45), self.detail_pages(id, &site(ext)?))
            .await
            .map_err(|_| "network: 悦听吧详情分页请求超时")?
    }
    async fn play(&self, _flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        if !UUID.is_match(id) {
            return Err("悦听吧选集编号无效".into());
        }
        let base = site(ext)?;
        if let Some(mut play) = self.audio_url(&base, id).await? {
            self.playback_headers(&mut play, &base)?;
            return Ok(vec![play]);
        }
        let raw = self
            .get(
                &base,
                endpoint(&base, &format!("/api/app/docs-listen/{id}/ting-with-efi"))?,
            )
            .await?;
        let data: Value =
            serde_json::from_str(&raw).map_err(|_| "parse: 悦听吧取流响应不是 JSON")?;
        let book = text(&data, "bookId")?;
        if !UUID.is_match(book) {
            return Err("parse: 悦听吧书目编号无效".into());
        }
        let offset = data["tingNo"].as_u64().unwrap_or(1).saturating_sub(1) / 200 * 200;
        let html = self
            .get(
                &base,
                endpoint(&base, &format!("/book/detail/{book}/{offset}"))?,
            )
            .await?;
        let expires = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| "系统时间无效")?
            .as_secs()
            + 600;
        let mut plays = media_urls(&data, &html, id, expires)?;
        for play in &mut plays {
            self.playback_headers(play, &base)?;
        }
        Ok(plays)
    }
}

crate::csp::register_site!(Yuetingba);

#[cfg(test)]
#[path = "yuetingba_tests.rs"]
mod tests;

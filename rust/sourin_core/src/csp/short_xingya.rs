// Anonymous session and content protocol verified against reference JAR 360d7339.
use aes::cipher::{BlockEncrypt, KeyInit};
use async_trait::async_trait;
use reqwest::header::HeaderValue;
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::sync::Arc;
use std::time::Duration;

use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};
use super::shared::{b64_encode, pick_id_str, pick_str};

const LOGIN_URL: &str = "https://u.shytkjgs.com/user/v3/account/login";
const BASE: &str = "https://app.whjzjx.cn";
const AES_KEY: &[u8; 16] = b"B@ecf920Od8A4df7";
const PATH_LIST: &str = "/v1/theater/home_page";
const PATH_DETAIL: &str = "/v2/theater_parent/detail";
const PATH_SEARCH: &str = "/v3/search";
const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36";
const PLAY_UA: &str = "Linux; Android 12; Pixel 3 XL) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/98.0.4758.101 Mobile Safari/537.36";
const VERSION_NAME: &str = "3.8.3.1";
const TIMEOUT: Duration = Duration::from_secs(20);
const CATS: &[(&str, &str)] = &[("1","剧场"),("3","新剧"),("2","热播"),("7","星选"),("5","阳光")];

pub struct ShortXingya {
    http: super::http_context::CspHttpContext,
    login_url: String,
    base: String,
    token: tokio::sync::Mutex<Option<HeaderValue>>,
}

impl ShortXingya {
    pub const CLASS: &'static str = "ShortXingya";
    pub fn new() -> Self {
        Self {
            http: super::http_context::CspHttpContext::new(|| reqwest::Client::builder()
                .user_agent(UA).timeout(TIMEOUT).no_proxy().referer(false)).without_redirects(),
            login_url:LOGIN_URL.into(), base:BASE.into(), token:tokio::sync::Mutex::new(None),
        }
    }

    async fn token(&self) -> Result<HeaderValue, String> {
        let mut cached = self.token.lock().await;
        if let Some(value) = cached.as_ref() { return Ok(value.clone()); }
        self.http.check_url(&self.login_url)?;
        let body = encrypt_device(&device_json(chrono::Utc::now().timestamp_millis()))?;
        let response = self.http.client()?.post(&self.login_url)
            .header("platform", "1").header("user_agent", UA)
            .header("Content-Type", "application/json; charset=utf-8").body(body)
            .send().await.map_err(|_| "network: 星芽匿名会话请求未完成")?;
        let value = read_response(response).await?;
        require_ok(&value)?;
        let raw = value["data"]["token"].as_str().filter(|raw| !raw.trim().is_empty() && raw.len() <= 4096)
            .ok_or("network: 星芽暂未返回匿名会话，请稍后重试")?;
        let mut header = HeaderValue::from_str(raw).map_err(|_| "parse: 星芽匿名会话格式无效")?;
        header.set_sensitive(true);
        *cached = Some(header.clone());
        Ok(header)
    }

    async fn invalidate(&self, used: &HeaderValue) {
        let mut cached = self.token.lock().await;
        if cached.as_ref() == Some(used) { *cached = None; }
    }

    async fn request(&self, path: &str, params: &[(&str, String)], body: Option<Value>) -> Result<Value, String> {
        let url = format!("{}{path}", self.base);
        self.http.check_url(&url)?;
        let token = self.token().await?;
        let client = self.http.client()?;
        let request = if let Some(body) = body { client.post(&url).json(&body) } else { client.get(&url).query(params) };
        let response = request.header("authorization", token.clone()).header("platform", "1")
            .header("version_name", VERSION_NAME).send().await.map_err(|_| "network: 星芽内容请求未完成")?;
        if response.status() == reqwest::StatusCode::UNAUTHORIZED { self.invalidate(&token).await; }
        let value = read_response(response).await?;
        if pick_id_str(&value, &["code"]).as_deref() == Some("1040401") { self.invalidate(&token).await; }
        require_ok(&value)?;
        value.get("data").filter(|data| data.is_object()).cloned().ok_or_else(|| "parse: 星芽响应缺少业务数据".into())
    }
}

impl Default for ShortXingya {
    fn default() -> Self { Self::new() }
}

async fn read_response(response: reqwest::Response) -> Result<Value, String> {
    if !response.status().is_success() {
        return Err(format!("network: 星芽返回 HTTP {}", response.status().as_u16()));
    }
    let text = super::http_context::bounded_response_text(response, 2 * 1024 * 1024, "星芽").await?;
    serde_json::from_str(&text).map_err(|_| "parse: 星芽响应不是有效 JSON".into())
}

fn require_ok(value: &Value) -> Result<(), String> {
    let code = pick_id_str(value, &["code"]).ok_or("parse: 星芽响应缺少业务状态")?;
    if matches!(code.as_str(), "ok" | "0") { return Ok(()); }
    let safe = if code.len() <= 12 && code.bytes().all(|byte| byte.is_ascii_digit()) { code.as_str() } else { "未知" };
    Err(format!("network: 星芽上游拒绝请求（code={safe}），请稍后重试"))
}

fn device_json(millis: i64) -> Value {
    // Only the timestamp varies; the descriptor is public reference metadata.
    json!({"device":"2a50580e69d38388c94c93605241fb306", "package_name":"com.jz.xydj",
        "android_id":"ec1280db12795506", "install_first_open":true,
        "first_install_time":0x000001980973d6d1_i64, "last_update_time":0x000001980973d6d1_i64,
        "report_link_url":"", "authorization":"", "timestamp":millis})
}

fn encrypt_device(value: &Value) -> Result<String, String> {
    let cipher = aes::Aes128::new_from_slice(AES_KEY).map_err(|_| "parse: 星芽加密初始化失败")?;
    let mut buffer = serde_json::to_vec(value).map_err(|_| "parse: 星芽请求编码失败")?;
    let padding = 16 - buffer.len() % 16;
    buffer.extend(std::iter::repeat_n(padding as u8, padding));
    for chunk in buffer.chunks_mut(16) {
        cipher.encrypt_block(aes::cipher::generic_array::GenericArray::from_mut_slice(chunk));
    }
    Ok(b64_encode(&buffer))
}

fn number_id(raw: &str) -> Result<&str, String> {
    let id = raw.trim();
    if id.is_empty() || id.len() > 20 || !id.bytes().all(|byte| byte.is_ascii_digit())
        || id.parse::<u64>().ok().is_none_or(|number| number == 0) {
        return Err("parse: 星芽作品编号无效".into());
    }
    Ok(id)
}

fn episode_ids(raw: &str) -> Result<(&str, &str), String> {
    let (book, chapter) = raw.split_once('@').ok_or("parse: 星芽分集编号无效")?;
    number_id(book)?;
    if chapter != "root" { number_id(chapter)?; }
    Ok((book, chapter))
}

fn media_url(raw: &str) -> Option<String> {
    let url = reqwest::Url::parse(raw.trim()).ok()?;
    (matches!(url.scheme(), "http" | "https") && url.host_str().is_some()
        && url.username().is_empty() && url.password().is_none()).then(|| url.to_string())
}

fn item_of(row: &Value) -> Option<CspItem> {
    let id = pick_id_str(row, &["id"])?;
    number_id(&id).ok()?;
    let title = super::short_qimao::strip_tags(pick_str(row, &["title"])?);
    if title.is_empty() { return None; }
    Some(CspItem { id, title, cover:pick_str(row, &["cover_url"]).and_then(media_url),
        subtitle:["theme", "play_amount_str", "score_str"].iter().find_map(|key|
            pick_str(row, &[key]).filter(|raw| !raw.trim().is_empty()).map(str::to_owned)) })
}

fn catalogue(data: &Value, page: u32) -> Result<CspList, String> {
    let rows = data["list"].as_array().ok_or("parse: 星芽目录列表格式无效")?;
    let is_end = data["is_end"].as_bool().ok_or("parse: 星芽目录分页状态无效")?;
    let mut seen = BTreeSet::new();
    let items = rows.iter().filter_map(|row| row.get("theater")).filter_map(item_of)
        .filter(|item| seen.insert(item.id.clone())).collect::<Vec<_>>();
    if !rows.is_empty() && items.is_empty() { return Err("parse: 星芽目录没有有效条目".into()); }
    let page_count = Some(if is_end || items.is_empty() { page } else { page.saturating_add(1) });
    // `total` is sometimes a page count and sometimes a catalogue count.
    Ok(CspList { items, page, page_count, total:None })
}

fn search_result(data: &Value, keyword: &str) -> Result<CspList, String> {
    let rows = data["theater"]["search_data"].as_array().ok_or("parse: 星芽搜索列表格式无效")?;
    let keyword = keyword.to_lowercase();
    let mut seen = BTreeSet::new();
    let items = rows.iter().filter_map(item_of).filter(|item| item.title.to_lowercase().contains(&keyword)
        && seen.insert(item.id.clone())).collect();
    Ok(CspList { items, page:1, page_count:Some(1), total:None })
}

fn episode_rows(data: &Value, id: &str) -> Result<Vec<(CspEpisode, String)>, String> {
    if pick_id_str(data, &["id"]).as_deref() != Some(id) { return Err("parse: 星芽返回了其他作品详情".into()); }
    let rows = match data.get("theaters") {
        Some(Value::Array(rows)) => rows.as_slice(),
        None | Some(Value::Null) => &[],
        _ => return Err("parse: 星芽分集列表格式无效".into()),
    };
    let mut episodes = Vec::new();
    let mut seen = BTreeSet::new();
    let mut chapters = BTreeSet::new();
    for row in rows {
        if row.get("parent_id").is_some() && pick_id_str(row, &["parent_id"]).as_deref() != Some(id) {
            return Err("parse: 星芽返回了其他作品分集".into());
        }
        let num = pick_id_str(row, &["num"]).and_then(|num| num.parse::<u32>().ok()).filter(|num| *num > 0)
            .ok_or("parse: 星芽分集序号无效")?;
        if !seen.insert(num) { return Err("parse: 星芽分集序号重复".into()); }
        let chapter = pick_id_str(row, &["id"]).ok_or("parse: 星芽分集缺少编号")?;
        number_id(&chapter)?;
        if !chapters.insert(chapter.clone()) { return Err("parse: 星芽分集编号重复".into()); }
        let url = pick_str(row, &["son_video_url"]).and_then(media_url)
            .ok_or("parse: 星芽分集没有有效播放地址")?;
        episodes.push((num, CspEpisode { id:format!("{id}@{chapter}"), title:format!("第{num}集"), flag:"星芽".into() }, url));
    }
    // The reference uses a root video only for a work without an episode list.
    if rows.is_empty() {
        if let Some(url) = pick_str(data, &["video_url"]).and_then(media_url) {
            episodes.push((1, CspEpisode { id:format!("{id}@root"), title:"第1集".into(), flag:"星芽".into() }, url));
        }
    }
    if episodes.is_empty() { return Err("parse: 星芽没有可播放分集".into()); }
    episodes.sort_by_key(|(num,_,_)| *num);
    Ok(episodes.into_iter().map(|(_,episode,url)| (episode,url)).collect())
}

fn detail_of(data: &Value, id: &str) -> Result<CspDetail, String> {
    let episodes = episode_rows(data, id)?;
    let title = pick_str(data, &["title"]).unwrap_or("").trim();
    if title.is_empty() { return Err("parse: 星芽详情标题为空".into()); }
    Ok(CspDetail { id:id.into(), title:title.into(), cover:pick_str(data, &["cover_url"]).and_then(media_url),
        description:pick_str(data, &["introduction"]).filter(|raw| !raw.trim().is_empty()).map(str::to_owned),
        episodes:episodes.into_iter().map(|(episode,_)| episode).collect() })
}

#[async_trait]
impl CspSite for ShortXingya {
    fn class(&self) -> &'static str { Self::CLASS }
    fn supports_search(&self) -> bool { true }
    fn accepts_selected_episode_id(&self, id: &str) -> bool { episode_ids(id).is_ok() }
    fn set_http_context(&self, store: Arc<crate::proxy::ProxyStore>, provider: &str) { self.http.set_proxy(store, provider); }
    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy { self.http.set_discovery_proxy(proxy); }
        true
    }
    async fn home(&self, _ext: &str) -> Result<CspHome, String> {
        let data = self.request(PATH_LIST, &[("theater_class_id","1".into()),("class2_id","4".into()),
            ("page_num","1".into()),("page_size","24".into())], None).await?;
        let items = catalogue(&data, 1)?.items;
        if items.is_empty() { return Err("parse: 星芽首页暂未返回内容".into()); }
        Ok(CspHome { categories:CATS.iter().map(|(id,name)| CspCategory { id:(*id).into(),name:(*name).into() }).collect(), items })
    }
    async fn list(&self, tid: &str, page: u32, _ext: &str) -> Result<CspList, String> {
        if !CATS.iter().any(|(id,_)| *id == tid.trim()) { return Err("parse: 星芽分类编号无效".into()); }
        let page = page.max(1);
        let data = self.request(PATH_LIST, &[("theater_class_id",tid.trim().into()),("page_num",page.to_string()),
            ("page_size","24".into())], None).await?;
        catalogue(&data, page)
    }
    async fn detail(&self, id: &str, _ext: &str) -> Result<CspDetail, String> {
        let id = number_id(id)?;
        detail_of(&self.request(PATH_DETAIL, &[("theater_parent_id",id.into())], None).await?, id)
    }
    async fn search(&self, keyword: &str, page: u32, _ext: &str) -> Result<CspList, String> {
        let keyword = keyword.trim();
        if keyword.is_empty() || keyword.len() > 1024 { return Err("parse: 星芽搜索词为空或过长".into()); }
        if page > 1 { return Ok(CspList { items:Vec::new(), page, page_count:Some(1), total:None }); }
        search_result(&self.request(PATH_SEARCH, &[], Some(json!({"text":keyword}))).await?, keyword)
    }
    async fn play(&self, _flag: &str, id: &str, _ext: &str) -> Result<Vec<CspPlay>, String> {
        let (book, _) = episode_ids(id)?;
        // Signed URLs change on every detail response; persist chapter identity instead.
        let data = self.request(PATH_DETAIL, &[("theater_parent_id",book.into())], None).await?;
        let url = episode_rows(&data, book)?.into_iter().find(|(episode,_)| episode.id == id)
            .map(|(_,url)| url).ok_or("parse: 星芽所选分集已不存在，请重新选择")?;
        Ok(vec![CspPlay { url, headers:vec![("User-Agent".into(),PLAY_UA.into())], label:Some("星芽".into()) }])
    }
}

super::register_site!(ShortXingya);

#[cfg(test)]
#[path = "short_xingya_protocol_tests.rs"]
mod protocol_tests;

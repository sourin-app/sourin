// Native protocol verified against reference JAR 360d7339 and anonymous requests.
// The encrypted device belongs in `datas`; the POST body contains business data.
use aes::cipher::{block_padding::Pkcs7, BlockDecryptMut, BlockEncryptMut, KeyIvInit};
use async_trait::async_trait;
use cbc::{Decryptor, Encryptor};
use serde_json::{json, Value};
use std::collections::{BTreeSet, HashMap};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};
use super::shared::{b64_decode, b64_encode, pick_arr, pick_id_str, pick_str};
use crate::model::{Category, CategoryFilter, CategoryFilterOption};
use crate::tvbox::parse_loose_json;

const BASE: &str = "https://freevideo.zqqds.cn";
const KEY: &[u8; 16] = b"dzkjgfyxgshylgzm";
const IV: &[u8; 16] = b"apiupdownedcrypt";
const UA: &str = "okhttp/4.10.0";
const PLAY_UA: &str = "aliplayer(appv=2.7.1&av=7.1.0&av2=7.1.0_46933858&os=android&ov=11&dm=M2012K10C)";
const TIMEOUT: Duration = Duration::from_secs(20);
const API_HOME: &str = "/free-video-portal/portal/1125";
const API_DETAIL: &str = "/free-video-portal/portal/1131";
const API_PLAY: &str = "/free-video-portal/portal/1139";
const API_SEARCH: &str = "/free-video-portal/portal/1803";
const FLAG: &str = "河马";

pub struct ShortHema {
    http: super::http_context::CspHttpContext,
    base: String,
    device: Mutex<Option<String>>,
}

impl ShortHema {
    pub const CLASS: &'static str = "ShortHema";

    pub fn new() -> Self {
        Self {
            http: super::http_context::CspHttpContext::new(|| reqwest::Client::builder()
                .user_agent(UA).timeout(TIMEOUT).no_proxy().referer(false)).without_redirects(),
            base: BASE.into(),
            device: Mutex::new(None),
        }
    }

    fn device_header(&self) -> Result<String, String> {
        let mut cached = self.device.lock().map_err(|_| "network: 河马会话暂不可用")?;
        if let Some(value) = cached.as_ref() { return Ok(value.clone()); }
        let now = chrono::Local::now();
        let value = encode_payload(&device_json(&uuid()?, now.timestamp_millis(),
            &now.format("%Y%m%d%H%M%S").to_string()))?;
        *cached = Some(value.clone());
        Ok(value)
    }

    async fn request(&self, path: &str, body: &Value) -> Result<Value, String> {
        let url = format!("{}{path}", self.base);
        self.http.check_url(&url)?;
        let response = self.http.client()?.post(&url)
            .header("Content-Type", "application/json; charset=utf-8")
            .header("alg", "HG45LKBS")
            .header("datas", self.device_header()?)
            .header("x-request-id", uuid()?)
            .body(encode_payload(body)?)
            .send().await.map_err(|_| "network: 河马请求未完成")?;
        if !response.status().is_success() {
            return Err(format!("network: 河马返回 HTTP {}", response.status().as_u16()));
        }
        let text = super::http_context::bounded_response_text(response, 2 * 1024 * 1024, "河马").await?;
        let value = parse_loose_json(&text).map_err(|_| "parse: 河马响应不是有效 JSON")?;
        decode_envelope(value)
    }
}

impl Default for ShortHema {
    fn default() -> Self { Self::new() }
}

fn uuid() -> Result<String, String> {
    use rsa::rand_core::{OsRng, RngCore};
    let mut bytes = [0u8; 16];
    OsRng.try_fill_bytes(&mut bytes).map_err(|_| "network: 河马会话生成失败")?;
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let hex = bytes.iter().map(|byte| format!("{byte:02x}")).collect::<String>();
    Ok(format!("{}-{}-{}-{}-{}", &hex[..8], &hex[8..12], &hex[12..16], &hex[16..20], &hex[20..]))
}

fn device_json(session: &str, millis: i64, timestamp: &str) -> Value {
    // Public reference constants only; no host identity or account credentials.
    json!({"version":"3.6.0", "pname":"com.dz.hmjc", "channelCode":"HMJC1000001",
        "utdidTmp":format!("A{timestamp}TVBX"), "token":"", "utdid":"7d2e96f3ed64e228ef1b337de386cdce",
        "os":"android", "osv":30, "brand":"Redmi", "model":"M2012K10C", "manu":"Xiaomi",
        "userId":"", "launch":"shortcut", "mchid":"HMJC1000001", "nchid":"HMJC1000004",
        "session1":session, "session2":session, "startScene":"shortcut", "recSwitch":true,
        "installTime":millis, "p":36})
}

fn encode_payload(value: &Value) -> Result<String, String> {
    let plain = serde_json::to_vec(value).map_err(|_| "parse: 河马请求编码失败")?;
    let mut buffer = vec![0u8; (plain.len() / 16 + 1) * 16];
    buffer[..plain.len()].copy_from_slice(&plain);
    let encrypted = Encryptor::<aes::Aes128>::new_from_slices(KEY, IV)
        .map_err(|_| "parse: 河马加密初始化失败")?
        .encrypt_padded_mut::<Pkcs7>(&mut buffer, plain.len())
        .map_err(|_| "parse: 河马请求加密失败")?;
    Ok(b64_encode(encrypted))
}

fn decode_payload(raw: &str) -> Result<Value, String> {
    let mut buffer = b64_decode(raw.trim()).map_err(|_| "parse: 河马响应编码无效")?;
    let plain = Decryptor::<aes::Aes128>::new_from_slices(KEY, IV)
        .map_err(|_| "parse: 河马解密初始化失败")?
        .decrypt_padded_mut::<Pkcs7>(&mut buffer).map_err(|_| "parse: 河马响应解密失败")?;
    serde_json::from_slice(plain).map_err(|_| "parse: 河马业务响应不是有效 JSON".into())
}

fn decode_envelope(mut value: Value) -> Result<Value, String> {
    for _ in 0..3 {
        if !value.is_object() { return Err("parse: 河马业务数据格式无效".into()); }
        if let Some(code) = value.get("code") {
            let code = code.as_i64().or_else(|| code.as_str()?.parse::<i64>().ok())
                .ok_or("parse: 河马业务状态格式无效")?;
            if code != 0 { return Err(format!("network: 河马上游拒绝请求（code={code}），请稍后重试")); }
        }
        match value.get("data").or_else(|| value.get("datas")) {
            Some(Value::String(raw)) => value = decode_payload(raw)?,
            Some(inner) if inner.is_object() => value = inner.clone(),
            Some(_) => return Err("parse: 河马业务数据格式无效".into()),
            None => return Ok(value),
        }
    }
    Err("parse: 河马响应嵌套过深".into())
}

fn number_id(raw: &str) -> Result<&str, String> {
    let id = raw.trim();
    if id.is_empty() || id.len() > 20 || !id.bytes().all(|byte| byte.is_ascii_digit())
        || id.parse::<u64>().ok().is_none_or(|number| number == 0) {
        return Err("parse: 河马内容或分类编号无效".into());
    }
    Ok(id)
}

fn episode_ids(raw: &str) -> Result<(&str, &str), String> {
    let (book, chapter) = raw.trim().split_once('@').ok_or("parse: 河马分集编号无效")?;
    Ok((number_id(book)?, number_id(chapter)?))
}

fn media_url(raw: &str) -> Option<String> {
    let url = reqwest::Url::parse(raw.trim()).ok()?;
    (matches!(url.scheme(), "http" | "https") && url.host_str().is_some()
        && url.username().is_empty() && url.password().is_none()).then(|| url.to_string())
}

fn home_body() -> Value { json!({"recSwitch":true,"pageFlag":"","theaterSubscriptSwitch":true}) }

fn list_body(tid: &str, page: u32, filters: &HashMap<String, String>) -> Result<Value, String> {
    let group = number_id(tid)?.parse::<u64>().map_err(|_| "parse: 河马分类编号无效")?;
    if filters.keys().any(|key| key != "channelId") { return Err("parse: 河马筛选字段无效".into()); }
    let mut body = home_body();
    body["channelGroupId"] = json!(group);
    body["pageFlag"] = json!(if page <= 1 { String::new() } else { (page - 1).to_string() });
    if let Some(channel) = filters.get("channelId").filter(|value| !value.trim().is_empty() && value.trim() != "0") {
        body["channelId"] = json!(number_id(channel)?.parse::<u64>().map_err(|_| "parse: 河马频道编号无效")?);
    }
    Ok(body)
}

fn categories_of(value: &Value) -> Result<Vec<Category>, String> {
    let groups = value["channelGroupData"].as_array().ok_or("parse: 河马首页没有分类数据")?;
    let mut categories = Vec::new();
    let mut seen = BTreeSet::new();
    for group in groups {
        let Some(id) = pick_id_str(group, &["channelGroupId"]).filter(|id| number_id(id).is_ok()) else { continue };
        let name = pick_str(group, &["channelGroupName"]).unwrap_or("").trim();
        if name.is_empty() || !seen.insert(id.clone()) { continue; }
        let mut options = vec![CategoryFilterOption { label:"全部".into(), value:"".into() }];
        let mut channels = BTreeSet::new();
        for channel in pick_arr(group, &["channelData"]).map(Vec::as_slice).unwrap_or(&[]) {
            let Some(value) = pick_id_str(channel, &["channelId"]).filter(|id| number_id(id).is_ok()) else { continue };
            let label = pick_str(channel, &["channelName"]).unwrap_or("").trim();
            if !label.is_empty() && channels.insert(value.clone()) {
                options.push(CategoryFilterOption { label:label.into(), value });
            }
        }
        let filters = if options.len() > 1 { vec![CategoryFilter { key:"channelId".into(), name:"类型".into(), options, default:None }] } else { Vec::new() };
        categories.push(Category { id, name:if name == "全部" { "推荐" } else { name }.into(), children:Vec::new(), filters });
    }
    if categories.is_empty() { return Err("parse: 河马首页没有可用分类".into()); }
    Ok(categories)
}

fn item_of(row: &Value) -> Option<CspItem> {
    let id = pick_id_str(row, &["bookId"])?;
    number_id(&id).ok()?;
    let title = super::short_qimao::strip_tags(pick_str(row, &["bookName"])?);
    if title.is_empty() { return None; }
    let mut subtitles = Vec::new();
    if let Some(count) = pick_id_str(row, &["updateNum"]) { subtitles.push(format!("{count}集")); }
    if let Some(status) = pick_str(row, &["finishStatusCn"]).filter(|raw| !raw.is_empty()) { subtitles.push(status.into()); }
    Some(CspItem { id, title, cover:pick_str(row, &["coverWap"]).and_then(media_url),
        subtitle:(!subtitles.is_empty()).then(|| subtitles.join(" · ")) })
}

fn items_of(value: &Value) -> Result<Vec<CspItem>, String> {
    if !value["columnData"].is_array() && !value["videoData"].is_array() {
        return Err("parse: 河马目录列表格式无效".into());
    }
    let rows = pick_arr(value, &["columnData"]).into_iter().flatten()
        .flat_map(|column| pick_arr(column, &["videoData"]).into_iter().flatten())
        .chain(pick_arr(value, &["videoData"]).into_iter().flatten());
    let mut seen = BTreeSet::new();
    Ok(rows.filter_map(item_of).filter(|item| seen.insert(item.id.clone())).collect())
}

fn has_more(value: &Value) -> bool { value == true || value == 1 || value == "1" || value == "true" }

fn page_of(items: Vec<CspItem>, page: u32, more: bool) -> CspList {
    let page_count = Some(if more && !items.is_empty() { page.saturating_add(1) } else { page });
    CspList { items, page, page_count, total:None }
}

fn search_of(value: &Value, keyword: &str, page: u32) -> Result<CspList, String> {
    let rows = value.get("searchVos").or_else(|| value.get("content")).and_then(Value::as_array)
        .ok_or("parse: 河马搜索列表格式无效")?;
    // The upstream returns unrelated recommendations even for a missing title.
    let keyword = keyword.to_lowercase();
    let mut seen = BTreeSet::new();
    let items = rows.iter().filter_map(item_of).filter(|item| item.title.to_lowercase().contains(&keyword)
        && seen.insert(item.id.clone())).collect();
    Ok(page_of(items, page, has_more(&value["isMore"])))
}

fn check_book(value: &Value, book: &str) -> Result<(), String> {
    if value.get("bookId").is_some() && pick_id_str(value, &["bookId"]).as_deref() != Some(book) {
        return Err("parse: 河马返回了其他作品内容".into());
    }
    Ok(())
}

fn detail_of(value: &Value, book: &str) -> Result<CspDetail, String> {
    let info = value.get("videoInfo").filter(|info| info.is_object()).ok_or("parse: 河马详情没有作品信息")?;
    check_book(value, book)?;
    check_book(info, book)?;
    let title = pick_str(info, &["bookName"]).unwrap_or("").trim();
    if title.is_empty() { return Err("parse: 河马详情标题为空".into()); }
    let mut chapters = value["chapterList"].as_array().ok_or("parse: 河马详情没有分集列表")?.iter().collect::<Vec<_>>();
    chapters.sort_by_key(|row| pick_id_str(row, &["chapterIndex"]).and_then(|raw| raw.parse::<u32>().ok()).unwrap_or(u32::MAX));
    let mut episodes = Vec::new();
    let mut seen = BTreeSet::new();
    for chapter in chapters {
        check_book(chapter, book)?;
        let Some(id) = pick_id_str(chapter, &["chapterId"]).filter(|id| number_id(id).is_ok()) else { continue };
        if !seen.insert(id.clone()) { continue; }
        let name = pick_str(chapter, &["chapterName"]).unwrap_or("").trim();
        let index = pick_id_str(chapter, &["chapterIndex"]).unwrap_or_else(|| (episodes.len() + 1).to_string());
        episodes.push(CspEpisode { id:format!("{book}@{id}"),
            title:if name.is_empty() { format!("第{index}集") } else { name.into() }, flag:FLAG.into() });
    }
    if episodes.is_empty() { return Err("parse: 河马详情没有可播放分集".into()); }
    let description = [pick_str(info, &["protagonist"]).map(|raw| format!("主演：{raw}")),
        pick_str(info, &["introduction"]).map(str::to_owned)].into_iter().flatten().filter(|raw| !raw.trim().is_empty()).collect::<Vec<_>>().join("\n");
    Ok(CspDetail { id:book.into(), title:title.into(), cover:pick_str(info, &["coverWap"]).and_then(media_url),
        description:(!description.is_empty()).then_some(description), episodes })
}

fn play_body(book: &str, chapter: &str) -> Value {
    json!({"bookId":book,"chapterId":chapter,"unClockType":"load","tierPlaySource":null,"chapterIds":[chapter],
        "omap":{"expId":null,"logId":null,"originName":"bigdata_rec","recId":null,"scene":"dzmf_video_sc_reco",
            "sceneId":"dzmf_video_sc_reco","strategyId":"godum7go","strategyName":"omap"}})
}

fn play_of(value: &Value, book: &str, chapter: &str) -> Result<Vec<CspPlay>, String> {
    check_book(value, book)?;
    let rows = match value.get("chapterInfo") {
        Some(Value::Array(rows)) => rows.iter().collect::<Vec<_>>(),
        Some(row) if row.is_object() => vec![row],
        _ => return Err("parse: 河马播放响应没有分集信息".into()),
    };
    let matches = rows.into_iter().filter(|row| pick_id_str(row, &["chapterId"]).as_deref() == Some(chapter)).collect::<Vec<_>>();
    if matches.len() != 1 { return Err("parse: 河马未返回所选分集".into()); }
    let row = matches[0];
    check_book(row, book)?;
    let mut content = row["content"].clone();
    if let Some(raw) = content.as_str() {
        if let Some(url) = media_url(raw) { return Ok(vec![stream(url)]); }
        content = parse_loose_json(raw).map_err(|_| "parse: 河马所选分集没有有效播放地址")?;
    }
    let mut urls = Vec::new();
    if let Some(url) = content["mp4Url"].as_str().and_then(media_url) { urls.push(url); }
    for raw in content["mp4SwitchUrl"].as_array().into_iter().flatten() {
        if let Some(url) = raw.as_str().and_then(media_url) {
            if !urls.contains(&url) { urls.push(url); }
        }
    }
    if urls.is_empty() { return Err("parse: 河马所选分集没有有效播放地址".into()); }
    Ok(urls.into_iter().take(8).map(stream).collect())
}

fn stream(url: String) -> CspPlay {
    CspPlay { url, headers:vec![("User-Agent".into(), PLAY_UA.into())], label:Some(FLAG.into()) }
}

#[async_trait]
impl CspSite for ShortHema {
    fn class(&self) -> &'static str { Self::CLASS }
    fn supports_search(&self) -> bool { true }
    fn accepts_selected_episode_id(&self, id: &str) -> bool { episode_ids(id).is_ok() }
    fn set_http_context(&self, store: Arc<crate::proxy::ProxyStore>, provider: &str) { self.http.set_proxy(store, provider); }
    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy { self.http.set_discovery_proxy(proxy); }
        true
    }
    async fn home(&self, _ext: &str) -> Result<CspHome, String> {
        let value = self.request(API_HOME, &home_body()).await?;
        let categories = categories_of(&value)?.into_iter().map(|row| CspCategory { id:row.id, name:row.name }).collect();
        Ok(CspHome { categories, items:items_of(&value)? })
    }
    async fn categories(&self, _ext: &str) -> Result<Vec<Category>, String> {
        categories_of(&self.request(API_HOME, &home_body()).await?)
    }
    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        self.list_filtered(tid, page, &HashMap::new(), ext).await
    }
    async fn list_filtered(&self, tid: &str, page: u32, filters: &HashMap<String, String>, _ext: &str) -> Result<CspList, String> {
        let page = page.max(1);
        let value = self.request(API_HOME, &list_body(tid, page, filters)?).await?;
        Ok(page_of(items_of(&value)?, page, has_more(&value["hasMore"])))
    }
    async fn search(&self, keyword: &str, page: u32, _ext: &str) -> Result<CspList, String> {
        let keyword = keyword.trim();
        if keyword.is_empty() || keyword.len() > 1024 { return Err("parse: 河马搜索词为空或过长".into()); }
        let page = page.max(1);
        let value = self.request(API_SEARCH, &json!({"keyword":keyword,"page":page,"size":15,"hotWordType":2})).await?;
        search_of(&value, keyword, page)
    }
    async fn detail(&self, id: &str, _ext: &str) -> Result<CspDetail, String> {
        let book = number_id(id)?;
        let value = self.request(API_DETAIL, &json!({"bookId":book,"needNextChapter":0,"isNeedAlias":"","bookAlias":"","resolutionRate":"1080P"})).await?;
        detail_of(&value, book)
    }
    async fn play(&self, _flag: &str, id: &str, _ext: &str) -> Result<Vec<CspPlay>, String> {
        let (book, chapter) = episode_ids(id)?;
        let value = self.request(API_PLAY, &play_body(book, chapter)).await?;
        play_of(&value, book, chapter)
    }
}

super::register_site!(ShortHema);

#[cfg(test)]
#[path = "short_hema_protocol_tests.rs"]
mod protocol_tests;

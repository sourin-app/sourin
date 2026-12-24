//! 仅使用订阅显式提供的站点及应用参数，不自动发现或回退到其他主机。
use async_trait::async_trait;
use reqwest::{header::HeaderMap, Url};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::sync::{atomic::{AtomicU64, Ordering}, Arc, RwLock};
use std::time::{Duration, Instant};

use super::http_context::CspHttpContext;
use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

// The wire primitives are identical; session and business semantics are not.
#[path = "app_drama_wire.rs"]
mod wire;
use wire::Message;

const UA: &str = "okhttp/4.12.0";
const TTL: Duration = Duration::from_secs(900);
const FILTERS: &[(&str, &str, &str, &str)] = &[
    ("showOrder", "extendSort", "vodOrderBy", "排序"),
    ("showCategory", "movieClass", "vodClass", "类型"),
    ("showRegion", "area", "vodArea", "地区"),
    ("showLanguage", "lang", "vodLang", "语言"),
    ("showYear", "year", "vodYear", "年份"),
    ("showState", "state", "vodState", "状态"),
    ("showVersion", "version", "vodVersion", "版本"),
    ("showStar", "star", "vodActor", "明星"),
    ("showDirector", "director", "vodDirector", "导演"),
];
type Route = (usize, u64, String, u64);

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AppParams {
    pkg: String,
    app_name: String,
    version: String,
    version_name: String,
    tenant_id: String,
    channel_id: String,
    public_key: String,
    header_key: [u8; 16],
    data_key: [u8; 32],
    tag_key: [u8; 32],
}

struct Config { host: Url, page_size: u32, app: AppParams }

impl Config {
    fn parse(ext: &str) -> Result<Self, String> {
        let value: Value = serde_json::from_str(ext.trim()).map_err(|_| "parse: App 需要完整的 JSON 配置")?;
        let host = ["host", "base", "url"].iter().find_map(|key| value[*key].as_str())
            .filter(|s| !s.trim().is_empty()).ok_or("parse: App 缺少站点地址")?;
        let host = base(host)?;
        let page_size = match value.get("page_size") {
            None => 24,
            Some(n) => n.as_u64().filter(|n| (5..=60).contains(n))
                .ok_or("parse: App 每页条数应为 5 到 60")? as u32,
        };
        let app: AppParams = serde_json::from_value(value).map_err(|_| "parse: App 协议参数缺失或格式无效")?;
        if [&app.pkg, &app.app_name, &app.version, &app.version_name, &app.tenant_id, &app.channel_id,
            &app.public_key].iter().any(|value| value.trim().is_empty()) {
            return Err("parse: App 协议参数不能为空".into());
        }
        wire::checked_public_key(&app.public_key).map_err(wire_error)?;
        Ok(Self { host, page_size, app })
    }
}

#[derive(Clone)]
struct Session {
    ext: String, route: Route, cfg: Arc<Config>, key: String, device: String,
    client: reqwest::Client, expires: Instant,
}

pub struct XpgApp {
    http: CspHttpContext,
    policy: RwLock<Option<(Arc<crate::proxy::ProxyStore>, String)>>,
    revision: AtomicU64,
    session: tokio::sync::Mutex<Option<Session>>,
}

fn wire_error(error: wire::Failure) -> String { error.public() }
fn base(raw: &str) -> Result<Url, String> {
    let mut url = Url::parse(raw.trim()).map_err(|_| "parse: App 站点地址无效")?;
    if !matches!(url.scheme(), "http" | "https") || url.host_str().is_none()
        || !url.username().is_empty() || url.password().is_some()
        || url.query().is_some() || url.fragment().is_some() {
        return Err("parse: App 站点地址无效".into());
    }
    if !url.path().ends_with('/') { url.set_path(&format!("{}/", url.path())); }
    Ok(url)
}
fn endpoint(base: &Url, path: &str) -> Result<Url, String> {
    base.join(path.trim_start_matches('/')).map_err(|_| "parse: App 请求路径无效".into())
}
fn required(raw: Option<&str>) -> Result<String, String> {
    raw.map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned)
        .ok_or_else(|| "parse: App 响应缺少必需字段".into())
}
fn number_id(raw: &str) -> Result<u64, String> {
    if raw.is_empty() || raw.len() > 19 || !raw.bytes().all(|c| c.is_ascii_digit()) {
        return Err("parse: App 内容编号无效".into());
    }
    raw.parse::<u64>().ok().filter(|n| *n > 0 && *n <= i64::MAX as u64)
        .ok_or_else(|| "parse: App 内容编号无效".into())
}
fn fingerprint(ext: &str) -> String {
    ring::digest::digest(&ring::digest::SHA256, ext.as_bytes()).as_ref().iter()
        .map(|n| format!("{n:02x}")).collect()
}
fn picture(raw: &str) -> Option<String> {
    let raw = if raw.starts_with("//") { format!("https:{raw}") } else { raw.to_owned() };
    let url = Url::parse(&raw).ok()?;
    (matches!(url.scheme(), "http" | "https") && url.username().is_empty() && url.password().is_none())
        .then(|| url.to_string())
}

fn business(data: &[u8]) -> Result<&[u8], String> {
    let message = Message::parse(data).map_err(wire_error)?;
    let code = message.integer(1).map_err(wire_error)?.unwrap_or(0);
    if code != 200 {
        return Err(format!("network: App 上游拒绝请求（业务码 {code}），请稍后重试"));
    }
    message.blob(3).map_err(wire_error)?.ok_or_else(|| "parse: App 响应没有业务数据".into())
}

fn decode_tags(value: Value, app: &AppParams) -> Result<Vec<Value>, String> {
    if value["code"].as_i64() != Some(200) {
        return Err(format!("network: App 栏目请求失败（业务码 {}）", value["code"].as_i64().unwrap_or(0)));
    }
    let encrypted = required(value["data"].as_str())?;
    let first = super::app_drama::aes256_ecb_decrypt(&app.data_key,
        &wire::unb64(&encrypted).map_err(wire_error)?).map_err(|_| "parse: App 栏目解密失败")?;
    let second = super::app_drama::aes256_ecb_decrypt(&app.tag_key,
        &wire::unb64(std::str::from_utf8(&first).map_err(|_| "parse: App 栏目密文无效")?)
            .map_err(wire_error)?).map_err(|_| "parse: App 栏目解密失败")?;
    let tags: Vec<Value> = serde_json::from_slice(&second).map_err(|_| "parse: App 栏目格式无效")?;
    if tags.is_empty() || tags.len() > 64 { return Err("parse: App 栏目数量无效".into()); }
    Ok(tags.into_iter().filter(|v| v["state"].as_i64().unwrap_or(1) == 1).collect())
}

impl XpgApp {
    pub const CLASS: &'static str = "XpgApp";
    pub fn new() -> Self {
        Self { http: CspHttpContext::new(|| reqwest::Client::builder().user_agent(UA)
            .no_proxy().referer(false).timeout(Duration::from_secs(12)))
            .without_redirects(), policy: RwLock::new(None), revision: AtomicU64::new(0),
            session: tokio::sync::Mutex::new(None) }
    }
    fn route(&self) -> Result<Route, String> {
        let policy = self.policy.read().map_err(|_| "network: App 请求策略忙")?;
        let (store, rev, provider) = policy.as_ref().map(|(store, id)|
            (Arc::as_ptr(store) as usize, store.policy_revision(), id.clone())).unwrap_or_default();
        Ok((store, rev, provider, self.revision.load(Ordering::Relaxed)))
    }
    fn current(&self, route: &Route) -> Result<(), String> {
        if &self.route()? != route { return Err("network: App 请求策略已变化，请重试".into()); }
        Ok(())
    }
    async fn response(&self, request: reqwest::RequestBuilder, route: &Route) -> Result<Vec<u8>, String> {
        self.current(route)?;
        let mut response = request.send().await.map_err(|_| "network: App 请求未完成")?;
        self.current(route)?;
        if response.status() != reqwest::StatusCode::OK {
            return Err(format!("network: App 返回 HTTP {}", response.status().as_u16()));
        }
        if response.content_length().is_some_and(|n| n > wire::MAX_BODY as u64) {
            return Err("parse: App 响应超过大小上限".into());
        }
        let mut data = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|_| "network: App 响应读取失败")? {
            if data.len().saturating_add(chunk.len()) > wire::MAX_BODY { return Err("parse: App 响应超过大小上限".into()); }
            data.extend_from_slice(&chunk);
        }
        self.current(route)?;
        Ok(data)
    }
    fn public_params(app: &AppParams, device: &str, key: &str) -> Result<String, String> {
        let fields = vec![
            ("plat".into(), json!("android")), ("vOs".into(), json!("15")), ("_vOsCode".into(), json!("35")),
            ("vApp".into(), json!(app.version)), ("vName".into(), json!(app.version_name)),
            ("subPkg".into(), json!(app.pkg)), ("pkg".into(), json!(app.pkg)),
            ("appName".into(), json!(app.app_name)), ("udid".into(), json!(&device[..15])),
            ("uuid".into(), json!(device.to_uppercase())), ("chid".into(), json!(app.channel_id)),
            ("tenantId".into(), json!(app.tenant_id)), ("v".into(), json!(1)), ("young".into(), json!(0)),
        ];
        wire::public_params(&app.header_key, &fields, !key.is_empty(), key, &app.tag_key,
            wire::now().map_err(wire_error)?, &wire::nonce(16).map_err(wire_error)?).map_err(wire_error)
    }
    async fn create_session(&self, cfg: Config, ext: &str, route: Route) -> Result<Session, String> {
        self.http.check_url(cfg.host.as_str())?;
        let client = self.http.client()?;
        let device = fingerprint(&wire::nonce(32).map_err(wire_error)?)[..32].to_string();
        let body = wire::rsa_request(&cfg.app.public_key, wire::now().map_err(wire_error)?,
            &wire::nonce(16).map_err(wire_error)?, &wire::nonce(16).map_err(wire_error)?,
            &wire::nonce(16).map_err(wire_error)?).map_err(wire_error)?;
        let request = client.post(endpoint(&cfg.host, "/api/v5/find/app/zone")?)
            .header("Content-Type", "application/x-protobuf").header("Accept", "application/x-protobuf")
            .header("publicParams", Self::public_params(&cfg.app, &device, "")?).body(body);
        let raw = self.response(request, &route).await?;
        let key_data = business(&raw)?;
        let key_data = Message::parse(key_data).map_err(wire_error)?;
        let mut key = String::new();
        for n in [1, 3, 4, 5] { key.push_str(&required(key_data.string(n).map_err(wire_error)?)?); }
        wire::checked_public_key(&key).map_err(wire_error)?;
        Ok(Session { ext: ext.into(), route, cfg: Arc::new(cfg), key, device,
            client, expires: Instant::now() + TTL })
    }
    async fn session(&self, ext: &str) -> Result<Session, String> {
        let cfg = Config::parse(ext)?;
        let route = self.route()?;
        let mut cached = self.session.lock().await;
        if let Some(old) = cached.as_ref().filter(|s| s.ext == ext && s.route == route && s.expires > Instant::now()) {
            return Ok(old.clone());
        }
        *cached = None;
        let session = tokio::time::timeout(Duration::from_secs(35), self.create_session(cfg, ext, route))
            .await.map_err(|_| "network: App 初始化超时")??;
        self.current(&session.route)?;
        *cached = Some(session.clone());
        Ok(session)
    }
    async fn json(&self, session: &Session, path: &str) -> Result<Value, String> {
        let raw = self.response(session.client.get(endpoint(&session.cfg.host, path)?)
            .header("publicParams", Self::public_params(&session.cfg.app, &session.device, &session.key)?), &session.route).await?;
        let value: Value = serde_json::from_slice(&raw).map_err(|_| "parse: App 响应不是 JSON")?;
        if value["code"].as_i64().is_some_and(|code| code != 200) {
            self.invalidate(session).await;
        }
        Ok(value)
    }
    async fn invalidate(&self, failed: &Session) {
        let mut cached = self.session.lock().await;
        if cached.as_ref().is_some_and(|s| s.route == failed.route && s.ext == failed.ext
            && s.device == failed.device && s.expires == failed.expires) {
            *cached = None;
        }
    }
    async fn tags(&self, session: &Session) -> Result<Vec<Value>, String> {
        decode_tags(self.json(session, "/api/ex/v3/security/tag/list").await?, &session.cfg.app)
    }
    async fn call(&self, session: &Session, path: &str, params: Vec<(String, String)>) -> Result<Vec<u8>, String> {
        let body = wire::secure_request(&session.cfg.app.data_key, &params, wire::now().map_err(wire_error)?,
            &wire::nonce(8).map_err(wire_error)?, &wire::nonce(20).map_err(wire_error)?).map_err(wire_error)?;
        let raw = self.response(session.client.post(endpoint(&session.cfg.host, path)?)
            .header("Content-Type", "application/x-protobuf").header("Accept", "application/x-protobuf")
            .header("publicParams", Self::public_params(&session.cfg.app, &session.device, &session.key)?).body(body), &session.route).await?;
        let result = business(&raw).map(|data| data.to_vec());
        if result.is_err() { self.invalidate(session).await; }
        result
    }
    async fn resolve_redirect(&self, session: &Session, url: &Url, headers: &HeaderMap) -> Option<String> {
        let resp = session
            .client
            .get(url.clone())
            .headers(headers.clone())
            .timeout(Duration::from_secs(6))
            .send()
            .await
            .ok()?;
        let status = resp.status().as_u16();
        if !matches!(status, 301 | 302 | 303 | 307 | 308) {
            return None;
        }
        let loc = resp.headers().get(reqwest::header::LOCATION)?.to_str().ok()?.trim();
        if loc.is_empty() {
            return None;
        }
        let joined = url.join(loc).ok()?;
        if !matches!(joined.scheme(), "http" | "https") {
            return None;
        }
        let target = joined.to_string();
        self.http.check_url(&target).ok()?;
        Some(target)
    }

    async fn page(&self, ext: &str, path: &str, params: Vec<(String, String)>, page: u32) -> Result<CspList, String> {
        let session = self.session(ext).await?;
        let raw = self.call(&session, path, params).await?;
        let data = Message::parse(&raw).map_err(wire_error)?;
        let total = data.int32(16).map_err(wire_error)?.unwrap_or(0);
        if total < 0 { return Err("parse: App 分页总数无效".into()); }
        let items = data.repeated(1).map_err(wire_error)?.into_iter().map(item_from_pb)
            .collect::<Result<Vec<_>, _>>()?;
        let size = session.cfg.page_size;
        if items.len() > 100 { return Err("parse: App 单页条目过多".into()); }
        let pages = if total > 0 { (total as u32).div_ceil(size) }
            else { page.saturating_add(u32::from(items.len() >= size as usize)) };
        Ok(CspList { items, page, page_count: Some(pages.max(page)), total: Some(total as u64) })
    }
}

fn item_from_pb(raw: &[u8]) -> Result<CspItem, String> {
    let data = Message::parse(raw).map_err(wire_error)?;
    let id = data.integer(3).map_err(wire_error)?.filter(|n| *n > 0).ok_or("parse: App 条目编号缺失")?;
    let cover = data.merged_message(2).map_err(wire_error)?;
    Ok(CspItem { id: id.to_string(), title: required(data.string(5).map_err(wire_error)?)?,
        cover: cover.as_ref().and_then(|v| v.string(1).ok().flatten().or_else(|| v.string(2).ok().flatten())).and_then(picture),
        subtitle: data.string(13).map_err(wire_error)?.filter(|s| !s.is_empty()).map(str::to_owned) })
}
fn section_items(tag: &Value) -> Vec<CspItem> {
    let mut seen = HashSet::new();
    tag["sections"].as_array().into_iter().flatten().flat_map(|section|
        section["vodList"].as_array().into_iter().flatten()).filter_map(|item| {
            let id = item["id"].as_u64().filter(|id| *id > 0)?.to_string();
            let title = item["name"].as_str()?.trim();
            if title.is_empty() || !seen.insert(id.clone()) { return None; }
            Some(CspItem { id, title: title.into(), cover: item["coverImage"]["path"].as_str()
                .or_else(|| item["coverImage"]["thumbnailPath"].as_str()).and_then(picture),
                subtitle: item["remark"].as_str().filter(|s| !s.is_empty()).map(str::to_owned) })
        }).take(500).collect()
}
fn tag_category(tag: &Value) -> Option<CspCategory> {
    let name = tag["name"].as_str()?.trim();
    if name.is_empty() { return None; }
    let id = if tag["mode"].as_u64() == Some(2) {
        if name == "推荐" || tag["sections"].as_array()?.is_empty() { return None; }
        format!("tag:{}", tag["id"].as_u64()?)
    } else { tag["typeId"].as_u64().filter(|n| *n > 0)?.to_string() };
    Some(CspCategory { id, name: name.into() })
}

#[derive(Serialize, Deserialize)]
struct Recipe { content: String, source: String, path: String, flag: String, config: String }
impl Recipe {
    fn id(&self) -> Result<String, String> {
        Ok(format!("xpg:v1|{}", wire::b64(&serde_json::to_vec(self).map_err(|_| "parse: App 分集编码失败")?)))
    }
    fn parse(id: &str) -> Result<Self, String> {
        if id.len() > 16384 { return Err("parse: App 分集编号过长".into()); }
        let data = wire::unb64(id.strip_prefix("xpg:v1|").ok_or("parse: App 分集编号无效")?).map_err(wire_error)?;
        let recipe: Self = serde_json::from_slice(&data).map_err(|_| "parse: App 分集编号无效")?;
        number_id(&recipe.content)?;
        if recipe.source.is_empty() || recipe.path.is_empty() || recipe.flag.is_empty() || recipe.path.len() > 8192 {
            return Err("parse: App 分集信息不完整".into());
        }
        Ok(recipe)
    }
}

fn detail_from_pb(raw: &[u8], id: &str, ext: &str) -> Result<CspDetail, String> {
    let data = Message::parse(raw).map_err(wire_error)?;
    if data.integer(4).map_err(wire_error)? != Some(number_id(id)?) {
        return Err("parse: App 返回了其他作品的详情".into());
    }
    let mut episodes = Vec::new();
    let mut labels = HashMap::<String, String>::new();
    let mut seen = HashSet::new();
    for raw in data.repeated(29).map_err(wire_error)? {
        if episodes.len() >= 4096 { return Err("parse: App 分集数量超过上限".into()); }
        let video = Message::parse(raw).map_err(wire_error)?;
        let source = required(video.string(9).map_err(wire_error)?)?;
        let path = required(video.string(4).map_err(wire_error)?)?;
        let name = video.string(10).map_err(wire_error)?.filter(|s| !s.is_empty()).unwrap_or(&source);
        let flag = match labels.get(name) {
            Some(previous) if previous != &source => format!("{name} ({source})"),
            _ => { labels.insert(name.into(), source.clone()); name.to_string() }
        };
        let short = video.string(2).map_err(wire_error)?.unwrap_or("");
        let old = video.string(3).map_err(wire_error)?.unwrap_or("");
        let title = if !old.is_empty() && (short.is_empty() || short.bytes().all(|c| c.is_ascii_digit())) { old } else { short };
        let title = if title.is_empty() { format!("第{}集", video.integer(13).map_err(wire_error)?.unwrap_or(episodes.len() as u64 + 1)) }
            else { title.to_string() };
        let recipe = Recipe { content: id.into(), source, path, flag: flag.clone(), config: fingerprint(ext) };
        let id = recipe.id()?;
        if seen.insert(id.clone()) { episodes.push(CspEpisode { id, title, flag }); }
    }
    if episodes.is_empty() { return Err("parse: App 详情没有分集".into()); }
    let cover = data.merged_message(2).map_err(wire_error)?;
    Ok(CspDetail { id: id.into(), title: required(data.string(9).map_err(wire_error)?)?,
        cover: cover.as_ref().and_then(|v| v.string(1).ok().flatten().or_else(|| v.string(2).ok().flatten())).and_then(picture),
        description: data.string(6).map_err(wire_error)?.or(data.string(7).map_err(wire_error)?).map(str::to_owned), episodes })
}

#[async_trait]
impl CspSite for XpgApp {
    fn class(&self) -> &'static str { Self::CLASS }
    fn needs_ext(&self) -> bool { true }
    fn supports_search(&self) -> bool { true }
    fn supports_configured_search(&self, ext: &str) -> bool { self.validate_config(ext).is_ok() }
    fn validate_config(&self, ext: &str) -> Result<(), String> { Config::parse(ext).map(|_| ()) }
    fn accepts_selected_episode_id(&self, id: &str) -> bool { Recipe::parse(id).is_ok() }
    fn set_http_context(&self, store: Arc<crate::proxy::ProxyStore>, provider: &str) {
        let mut policy = self.policy.write().unwrap();
        self.http.set_proxy(store.clone(), provider);
        *policy = Some((store, provider.into()));
        self.revision.fetch_add(1, Ordering::Relaxed);
    }
    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy { self.http.set_discovery_proxy(proxy); self.revision.fetch_add(1, Ordering::Relaxed); }
        true
    }
    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let session = self.session(ext).await?;
        let tags = self.tags(&session).await?;
        let categories = tags.iter().filter_map(tag_category).collect::<Vec<_>>();
        if categories.is_empty() { return Err("parse: App 没有可用分类".into()); }
        let items = tags.iter().find(|t| t["name"] == "推荐").map(section_items).unwrap_or_default();
        Ok(CspHome { categories, items })
    }
    async fn categories(&self, ext: &str) -> Result<Vec<crate::model::Category>, String> {
        use crate::model::{Category, CategoryFilter, CategoryFilterOption};
        let session = self.session(ext).await?;
        let tags = self.tags(&session).await?;
        let mut categories = Vec::new();
        for tag in tags.iter().filter(|tag| tag_category(tag).is_some()) {
            let category = tag_category(tag).unwrap();
            let mut filters = Vec::new();
            if !category.id.starts_with("tag:") && FILTERS.iter().any(|(show, _, _, _)| tag[*show] == 1) {
                let response = self.json(&session, &format!("/api/ex/v3/drama/typeExtend?cate={}", category.id)).await?;
                if response["code"] != 200 { return Err("network: App 筛选请求被上游拒绝".into()); }
                for &(show, field, key, label) in FILTERS.iter().filter(|(show, _, _, _)| tag[*show] == 1) {
                    let _ = show;
                    let mut options = vec![CategoryFilterOption { label: "全部".into(), value: "".into() }];
                    for option in response["data"][field].as_str().unwrap_or("").split(',').map(str::trim)
                        .filter(|s| !s.is_empty() && !s.contains(['&', '='])).take(150) {
                        options.push(CategoryFilterOption { label: option.into(), value: option.into() });
                    }
                    if options.len() > 1 { filters.push(CategoryFilter { key: key.into(), name: label.into(), options, default: None }); }
                }
            }
            categories.push(Category { id: category.id, name: category.name, children: Vec::new(), filters });
        }
        if categories.is_empty() { return Err("parse: App 没有可用分类".into()); }
        Ok(categories)
    }
    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        self.list_filtered(tid, page, &HashMap::new(), ext).await
    }
    async fn list_filtered(&self, tid: &str, page: u32, filters: &HashMap<String, String>, ext: &str) -> Result<CspList, String> {
        let page = page.max(1);
        let config = Config::parse(ext)?;
        if let Some(tag_id) = tid.strip_prefix("tag:") {
            number_id(tag_id)?;
            if !filters.is_empty() { return Err("parse: App 板块不支持筛选".into()); }
            let session = self.session(ext).await?;
            let tags = self.tags(&session).await?;
            let tag = tags.iter().find(|t| t["id"].as_u64().map(|n| n.to_string()).as_deref() == Some(tag_id))
                .ok_or("parse: App 板块已不存在")?;
            let items = section_items(tag);
            return Ok(CspList { total: Some(items.len() as u64), items: if page == 1 { items } else { Vec::new() }, page, page_count: Some(1) });
        }
        number_id(tid)?;
        let mut params = vec![("typeId1".into(), tid.into()), ("page".into(), page.to_string()), ("pagesize".into(), config.page_size.to_string())];
        if filters.keys().any(|key| !FILTERS.iter().any(|(_, _, allowed, _)| allowed == key)) {
            return Err("parse: App 筛选字段无效".into());
        }
        for &(_, _, key, _) in FILTERS {
            if let Some(value) = filters.get(key).filter(|s| !s.is_empty()) {
                if value.len() > 256 || value.contains(['&', '=']) { return Err("parse: App 筛选值无效".into()); }
                params.push((key.into(), value.clone()));
            }
        }
        self.page(ext, "/api/proto/v5/drama/category", params, page).await
    }
    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let keyword = kw.replace(['&', '='], " ").trim().to_string();
        if keyword.is_empty() || keyword.len() > 1024 { return Err("parse: App 搜索词为空或过长".into()); }
        let page = page.max(1);
        self.page(ext, "/api/proto/v5/drama/search", vec![("searchKeys".into(), keyword),
            ("page".into(), page.to_string()), ("pagesize".into(), Config::parse(ext)?.page_size.to_string())], page).await
    }
    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        number_id(id)?;
        let session = self.session(ext).await?;
        let raw = self.call(&session, "/api/proto/v5/drama/getDetail", vec![("id".into(), id.into())]).await?;
        detail_from_pb(&raw, id, ext)
    }
    async fn play(&self, flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        let recipe = Recipe::parse(id)?;
        if recipe.config != fingerprint(ext) || (!flag.is_empty() && recipe.flag != flag) {
            return Err("parse: App 来源或线路已变化，请重新选集".into());
        }
        let detail = self.detail(&recipe.content, ext).await?;
        if !detail.episodes.iter().any(|ep| ep.id == id && ep.flag == recipe.flag) {
            return Err("parse: App 所选分集已变化，请刷新详情".into());
        }
        Ok(vec![self.play_recipe(recipe, ext).await?])
    }

    async fn probe_play(&self, content: &str, flag: &str, id: &str, ext: &str) -> Option<CspPlay> {
        self.probe_play_result(content, flag, id, ext).await.and_then(Result::ok)
    }

    async fn probe_play_result(
        &self,
        content: &str,
        flag: &str,
        id: &str,
        ext: &str,
    ) -> Option<Result<CspPlay, String>> {
        let Ok(recipe) = Recipe::parse(id) else {
            return None;
        };
        if recipe.content != content || recipe.config != fingerprint(ext) || recipe.flag != flag {
            return None;
        }
        Some(self.play_recipe(recipe, ext).await)
    }
}

impl XpgApp {
    async fn play_recipe(&self, recipe: Recipe, ext: &str) -> Result<CspPlay, String> {
        let session = self.session(ext).await?;
        let raw = self.call(&session, "/api/proto/v5/videoUsableUrl", vec![("vodPlayFrom".into(), recipe.source),
            ("playUrl".into(), urlencoding::encode(&recipe.path).into_owned())]).await?;
        let data = Message::parse(&raw).map_err(wire_error)?;
        let mut url = required(data.string(1).map_err(wire_error)?.filter(|s| !s.is_empty())
            .or(data.string(10).map_err(wire_error)?))?;
        self.http.check_url(&url)?;
        let mut headers = HeaderMap::new();
        headers.insert(reqwest::header::USER_AGENT, reqwest::header::HeaderValue::from_static(UA));
        for raw in data.repeated(6).map_err(wire_error)? {
            let header = Message::parse(raw).map_err(wire_error)?;
            let name = required(header.string(1).map_err(wire_error)?)?;
            let value = header.string(2).map_err(wire_error)?.unwrap_or("");
            let name = reqwest::header::HeaderName::from_bytes(name.as_bytes()).map_err(|_| "parse: App 媒体请求头无效")?;
            let value = reqwest::header::HeaderValue::from_str(value).map_err(|_| "parse: App 媒体请求头无效")?;
            headers.insert(name, value);
        }
        let direct = data.integer(5).map_err(wire_error)?.unwrap_or(0);
        let parsed = Url::parse(&url).map_err(|_| "parse: App 媒体地址无效")?;
        if direct == 1 || parsed.path().to_ascii_lowercase().ends_with(".php") {
            if let Some(target) = self.resolve_redirect(&session, &parsed, &headers).await {
                url = target;
            }
        }
        let parsed = Url::parse(&url).map_err(|_| "parse: App 媒体地址无效")?;
        if parsed.path().to_lowercase().ends_with(".html") || parsed.path().to_lowercase().ends_with(".shtml") {
            return Err("unsupported: 当前线路返回官网播放页，请选择其他线路".into());
        }
        Ok(CspPlay { url, headers: headers.iter().map(|(key, value)|
            Ok((key.to_string(), value.to_str().map_err(|_| "parse: App 媒体请求头无效")?.to_string())))
            .collect::<Result<Vec<_>, String>>()?, label: Some(recipe.flag) })
    }
}

crate::csp::register_site!(XpgApp);

#[cfg(test)]
#[path = "xpg_app_tests.rs"]
pub(crate) mod tests;

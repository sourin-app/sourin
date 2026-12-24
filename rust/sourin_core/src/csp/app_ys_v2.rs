//! AppYsV2 使用 ext 提供的 API 前缀，例如 https://catalogue.invalid/api.php/app/。
//! 首页组合 nav 与 index_video，列表与搜索分别使用 video 和 search；
//! 详情 video_detail 提供线路及剧集，直链无需再次请求详情。
//! 分类参数是 tid；class 仅用于筛选，即使把分类值误传给 class 仍可能返回非空列表。
//! 宿主的 CspSite 没有 isVideoFormat / manualVideoCheck 对应能力位。

use async_trait::async_trait;
use serde_json::{json, Value};

use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

/// DEX 里的 UA（`h()` 里有 okhttp/Dalvik/Dart 几条，取最常见的 okhttp 那条）
const UA: &str = "okhttp/4.1.0";
/// 仅从当前订阅读取基址，旧的空配置不能隐式连接其他服务。
pub fn base_of(ext: &str) -> Result<String, String> {
    let raw = ext.trim().trim_matches('"').trim();
    super::shared::configured_endpoint(raw)?;
    Ok(format!("{}/", raw.trim_end_matches('/')))
}

/// 上游判据：**`code:1` 才是成功**（本站在用的成功码，不是 200）
///
/// ★ 不把"缺 code"当成功；也不把 `code:2 参数验证失败` 当"空结果"。
pub fn ensure_ok<'a>(v: &'a Value, what: &str) -> Result<&'a Value, String> {
    match v.get("code").and_then(|c| c.as_i64()) {
        Some(1) => Ok(v),
        Some(c) => Err(format!(
            "上游 {what} 返回 code={c}（msg={}）",
            v.get("msg").and_then(|m| m.as_str()).unwrap_or("")
        )),
        None => Err(format!("上游 {what} 响应里没有 code 字段（可能被拦或改协议了）")),
    }
}

/// 列表按 tid 分类，不能用 class 代替或额外追加同值筛选。
pub fn list_url(base: &str, tid: &str, page: u32) -> String {
    format!("{base}video?ac=list&tid={tid}&pg={page}")
}

/// 带筛选的列表 URL（`class/area/lang/year/by` 都是**筛选**维度，全部可选）
pub fn list_url_filtered(
    base: &str,
    tid: &str,
    page: u32,
    class: &str,
    area: &str,
    lang: &str,
    year: &str,
    by: &str,
) -> String {
    let mut u = list_url(base, tid, page);
    for (k, val) in [("class", class), ("area", area), ("lang", lang), ("year", year), ("by", by)] {
        let v = val.trim();
        if !v.is_empty() {
            u.push_str(&format!("&{k}={}", urlencoding::encode(v)));
        }
    }
    u
}

/// 首页导航 URL / 首页视频 URL / 详情 URL / 搜索 URL / 取流（无）
pub fn nav_url(base: &str) -> String {
    format!("{base}nav?token=")
}
pub fn index_video_url(base: &str) -> String {
    format!("{base}index_video?token=")
}
pub fn detail_url(base: &str, id: &str) -> String {
    format!("{base}video_detail?id={id}")
}
pub fn search_url(base: &str, kw: &str, page: u32) -> String {
    format!("{base}search?text={}&pg={page}", urlencoding::encode(kw))
}

/// `nav` 响应 → 分类表（`list[].type_id/type_name`）；**0 条 ⇒ Err**
pub fn cats_of(v: &Value) -> Result<Vec<CspCategory>, String> {
    ensure_ok(v, "首页导航")?;
    let arr = v
        .get("list")
        .and_then(|l| l.as_array())
        .ok_or_else(|| "上游首页导航响应里没有 list（键名可能变了）".to_string())?;
    let out: Vec<CspCategory> = arr
        .iter()
        .filter_map(|o| {
            let id = o.get("type_id").map(|x| x.to_string().trim_matches('"').to_string())?;
            let name = o.get("type_name").and_then(|x| x.as_str())?.to_string();
            if id.is_empty() || name.is_empty() {
                return None;
            }
            Some(CspCategory { id, name })
        })
        .collect();
    if out.is_empty() {
        return Err(format!(
            "上游首页导航 list 解析出 0 个分类（list 有 {} 项）",
            arr.len()
        ));
    }
    Ok(out)
}

/// `list[]` → 条目；**0 条 ⇒ Err**
pub fn items_of(v: &Value, what: &str) -> Result<Vec<CspItem>, String> {
    ensure_ok(v, what)?;
    let arr = v
        .get("list")
        .and_then(|l| l.as_array())
        .ok_or_else(|| format!("上游 {what} 响应里没有 list（键名可能变了）"))?;
    let out: Vec<CspItem> = arr
        .iter()
        .filter_map(|o| {
            let id = o.get("vod_id").map(|x| x.to_string().trim_matches('"').to_string())?;
            let title = o.get("vod_name").and_then(|x| x.as_str())?.to_string();
            if id.is_empty() || title.is_empty() {
                return None;
            }
            Some(CspItem {
                id,
                title,
                cover: o
                    .get("vod_pic")
                    .and_then(|x| x.as_str())
                    .filter(|s| !s.is_empty())
                    .map(String::from),
                subtitle: o
                    .get("vod_remarks")
                    .and_then(|x| x.as_str())
                    .filter(|s| !s.is_empty())
                    .map(String::from),
            })
        })
        .collect();
    if out.is_empty() {
        return Err(format!(
            "上游 {what} 的 list 解析出 0 条（list 有 {} 项）",
            arr.len()
        ));
    }
    Ok(out)
}

/// `index_video` 响应 → 预取条目（`list[].vlist[]` 或 `list[].vod_list[]`）
///
/// ★ 与列表不同：首页这里是**两层**（分类 → vlist），且**允许 0 条**
///   （首页预取不到不影响分类可用 ⇒ 由调用方决定空，不是错）。
pub fn home_items_of(v: &Value) -> Vec<CspItem> {
    let mut out = Vec::new();
    let Some(arr) = v.get("list").and_then(|l| l.as_array()) else {
        return out;
    };
    for group in arr {
        for key in ["vlist", "vod_list"] {
            if let Some(list) = group.get(key).and_then(|l| l.as_array()) {
                for o in list {
                    let Some(id) = o
                        .get("vod_id")
                        .map(|x| x.to_string().trim_matches('"').to_string())
                    else {
                        continue;
                    };
                    let Some(title) = o.get("vod_name").and_then(|x| x.as_str()) else {
                        continue;
                    };
                    if id.is_empty() || title.is_empty() {
                        continue;
                    }
                    out.push(CspItem {
                        id,
                        title: title.to_string(),
                        cover: o.get("vod_pic").and_then(|x| x.as_str()).map(String::from),
                        subtitle: o.get("vod_remarks").and_then(|x| x.as_str()).map(String::from),
                    });
                }
            }
        }
    }
    out
}

/// 常见直链媒体扩展名（通用判断，不含任何具体站点名）
const DIRECT_MEDIA_EXTS: &[&str] = &[
    ".m3u8", ".mp4", ".flv", ".mpd", ".mkv", ".ts", ".webm", ".mov", ".m4v", ".avi",
    ".mp3", ".m4a", ".aac", ".flac", ".ogg", ".wav",
];

fn ends_with_media_ext(value: &str) -> bool {
    let clean = value
        .trim()
        .split('#')
        .next()
        .unwrap_or("")
        .trim_end_matches('/');
    let lower = clean.to_ascii_lowercase();
    DIRECT_MEDIA_EXTS.iter().any(|ext| lower.ends_with(ext))
}

/// 通用直链媒体判断：检查 URL 路径或查询参数值是否包含常见媒体扩展名
pub fn is_direct_media_url(raw: &str) -> bool {
    let trimmed = raw.trim();
    let Ok(url) = reqwest::Url::parse(trimmed) else {
        return false;
    };
    if !matches!(url.scheme(), "http" | "https") {
        return false;
    }
    if ends_with_media_ext(url.path()) {
        return true;
    }
    if url
        .path_segments()
        .is_some_and(|mut segs| segs.any(ends_with_media_ext))
    {
        return true;
    }
    url.query_pairs().any(|(_, val)| {
        let candidate = val.split('?').next().unwrap_or(val.as_ref());
        ends_with_media_ext(candidate)
    })
}

/// `vod_url_with_player` 中单条线路的播放器元数据
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PlayerLineMeta {
    pub code: String,
    pub name: String,
    pub parse_api: Option<String>,
    pub user_agent: Option<String>,
    pub headers: Vec<(String, String)>,
}

fn parse_headers_value(val: &Value) -> Vec<(String, String)> {
    let mut out = Vec::new();
    match val {
        Value::Object(map) => {
            for (k, v) in map {
                let k = k.trim();
                let v = v.as_str().map(str::trim).unwrap_or("");
                if !k.is_empty() && !v.is_empty() {
                    out.push((k.to_string(), v.to_string()));
                }
            }
        }
        Value::String(raw) => {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                return out;
            }
            if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(trimmed) {
                for (k, v) in map {
                    let k = k.trim();
                    let v = v.as_str().map(str::trim).unwrap_or("");
                    if !k.is_empty() && !v.is_empty() {
                        out.push((k.to_string(), v.to_string()));
                    }
                }
            } else {
                for line in trimmed.lines() {
                    if let Some((k, v)) = line.split_once(':') {
                        let k = k.trim();
                        let v = v.trim();
                        if !k.is_empty() && !v.is_empty() {
                            out.push((k.to_string(), v.to_string()));
                        }
                    }
                }
            }
        }
        _ => {}
    }
    out
}

/// 从详情 `data.vod_url_with_player` 提取各线路的 `parse_api` / `user_agent` / `headers`
pub fn player_lines_meta(v: &Value) -> Vec<PlayerLineMeta> {
    let Some(arr) = v
        .get("data")
        .and_then(|d| d.get("vod_url_with_player"))
        .and_then(|x| x.as_array())
    else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in arr {
        let Some(obj) = item.as_object() else {
            continue;
        };
        let code = obj
            .get("code")
            .and_then(|x| x.as_str())
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        let name = obj
            .get("name")
            .and_then(|x| x.as_str())
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        if code.is_empty() && name.is_empty() {
            continue;
        }
        let parse_api = obj
            .get("parse_api")
            .and_then(|x| x.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);
        let user_agent = obj
            .get("user_agent")
            .or_else(|| obj.get("ua"))
            .and_then(|x| x.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);
        let headers = obj
            .get("headers")
            .map(parse_headers_value)
            .unwrap_or_default();
        out.push(PlayerLineMeta {
            code,
            name,
            parse_api,
            user_agent,
            headers,
        });
    }
    out
}

/// 按 `code` 或 `name` 查找线路对应的播放器元数据
pub fn find_player_meta(v: &Value, flag: &str) -> Option<PlayerLineMeta> {
    let target = flag.trim();
    if target.is_empty() {
        return None;
    }
    let list = player_lines_meta(v);
    list.iter()
        .find(|m| m.code == target || m.name == target)
        .or_else(|| {
            list.iter()
                .find(|m| m.code.eq_ignore_ascii_case(target) || m.name.eq_ignore_ascii_case(target))
        })
        .cloned()
}

/// 将包含直链媒体 URL 的线路稳定分区排在非直链线路之前，同组保持原始顺序
pub fn prioritize_direct_lines(
    lines: Vec<(String, Vec<(String, String)>)>,
) -> Vec<(String, Vec<(String, String)>)> {
    let (mut direct, mut indirect): (Vec<_>, Vec<_>) = lines
        .into_iter()
        .partition(|(_, eps)| eps.iter().any(|(_, url)| is_direct_media_url(url)));
    direct.append(&mut indirect);
    direct
}

fn build_play_headers(meta: Option<&PlayerLineMeta>) -> Vec<(String, String)> {
    let mut headers = Vec::new();
    if let Some(m) = meta {
        headers.extend(m.headers.clone());
        if let Some(ua) = m.user_agent.as_deref() {
            if !headers
                .iter()
                .any(|(k, _)| k.eq_ignore_ascii_case("user-agent"))
            {
                headers.push(("User-Agent".to_string(), ua.to_string()));
            }
        }
    }
    if !headers
        .iter()
        .any(|(k, _)| k.eq_ignore_ascii_case("user-agent"))
    {
        headers.push(("User-Agent".to_string(), UA.to_string()));
    }
    headers
}

/// 详情 → `CspDetail`（剧集**直接从 `vod_play_url` 拆**，见 [`lines_of`]）
pub fn detail_of(v: &Value, id: &str) -> Result<CspDetail, String> {
    ensure_ok(v, "详情")?;
    let d = v
        .get("data")
        .and_then(|x| x.as_object())
        .ok_or_else(|| "上游详情响应里没有 data 对象".to_string())?;
    let title = d
        .get("vod_name")
        .and_then(|x| x.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(id)
        .to_string();
    let lines = prioritize_direct_lines(lines_of(v));
    if lines.is_empty() {
        return Err(format!(
            "上游详情 {id} 的 vod_play_url 解析出 0 集（键名或分隔符可能变了）"
        ));
    }
    let mut eps = Vec::new();
    for (flag, list) in &lines {
        for (i, (name, url)) in list.iter().enumerate() {
            let ep_name = if name.trim().is_empty() {
                format!("第{}集", i + 1)
            } else {
                name.clone()
            };
            /*
             * ★ 集 id 编码：`__ysv2__|{vodId}|{flag}|{i}|{url}`。
             *   带上 vodId 让多作品并发详情后 play() 能按作品精确命中缓存或冷启重查详情，
             *   同时 split_nid 保持对旧形态 `flag|idx|url` 的向后兼容。
             */
            let nid = format!("__ysv2__|{id}|{flag}|{i}|{url}");
            eps.push(CspEpisode {
                id: nid,
                title: ep_name,
                flag: flag.clone(),
            });
        }
    }
    Ok(CspDetail {
        id: id.to_string(),
        title,
        cover: d.get("vod_pic").and_then(|x| x.as_str()).map(String::from),
        description: d
            .get("vod_content")
            .or_else(|| d.get("vod_blurb"))
            .and_then(|x| x.as_str())
            .filter(|s| !s.is_empty())
            .map(String::from),
        episodes: eps,
    })
}

/// `vod_play_from` / `vod_play_url` → `[(线路名, [(集名, 地址)])]`
///
/// # 脱敏回放
/// ```text
/// vod_play_from = "fixture_hls"  ← 多条线路用 `$$$` 分隔
/// vod_play_url  = "第1集$https://media.invalid/sample/index.m3u8"  ← 集间用 # 分隔
/// ```
/// 多线路时：`from` 与 `url` 各自用 `$$$` 切，**按位对应**。
///
/// ★ **0 线路/0 集都是合法输入**（由调用方决定是 Err 还是空），本函数只做拆解，
///   不在这里造错误 —— 但会把"切出来的条数"如实返回，便于上游断言。
pub fn lines_of(v: &Value) -> Vec<(String, Vec<(String, String)>)> {
    let d = match v.get("data").and_then(|x| x.as_object()) {
        Some(d) => d,
        None => return Vec::new(),
    };
    let froms: Vec<String> = d
        .get("vod_play_from")
        .and_then(|x| x.as_str())
        .map(|s| s.split("$$$").map(|x| x.trim().to_string()).collect())
        .unwrap_or_default();
    let urls: Vec<String> = d
        .get("vod_play_url")
        .and_then(|x| x.as_str())
        .map(|s| s.split("$$$").map(|x| x.to_string()).collect())
        .unwrap_or_default();
    let n = froms.len().max(urls.len());
    let mut out = Vec::new();
    for i in 0..n {
        let flag = froms
            .get(i)
            .cloned()
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "默认".to_string());
        let mut eps: Vec<(String, String)> = Vec::new();
        if let Some(seg) = urls.get(i) {
            for item in seg.split('#') {
                let item = item.trim();
                if item.is_empty() {
                    continue;
                }
                match item.split_once('$') {
                    Some((name, url)) => eps.push((name.trim().to_string(), url.trim().to_string())),
                    // 没有 `$` ⇒ 整段就是地址，集名留空（由上层按序号补）
                    None => eps.push((String::new(), item.to_string())),
                }
            }
        }
        eps.retain(|(_, u)| !u.is_empty());
        out.push((flag, eps));
    }
    out.retain(|(_, e)| !e.is_empty() || n == 0);
    if out.is_empty() {
        if let Some(arr) = d.get("vod_url_with_player").and_then(|x| x.as_array()) {
            for item in arr {
                let Some(obj) = item.as_object() else {
                    continue;
                };
                let flag = obj
                    .get("code")
                    .or_else(|| obj.get("name"))
                    .and_then(|x| x.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("默认")
                    .to_string();
                let Some(seg) = obj.get("url").and_then(|x| x.as_str()) else {
                    continue;
                };
                let mut eps = Vec::new();
                for entry in seg.split('#') {
                    let entry = entry.trim();
                    if entry.is_empty() {
                        continue;
                    }
                    match entry.split_once('$') {
                        Some((name, url)) => {
                            eps.push((name.trim().to_string(), url.trim().to_string()))
                        }
                        None => eps.push((String::new(), entry.to_string())),
                    }
                }
                eps.retain(|(_, u)| !u.is_empty());
                if !eps.is_empty() {
                    out.push((flag, eps));
                }
            }
        }
    }
    out
}

/// 取流：从详情里已带的 `vod_play_url` 取地址（**不再打上游**）
///
/// # 为什么不做第二次请求
/// ```text
/// DEX 的 `playerContent` 也只是把详情里那段地址+头包装出去 —— 上游详情已经把
/// 直链（含时效签名）给全了。再请求一次反而可能拿到**已失效**的签名地址。
/// ```
pub fn play_urls_of(v: &Value, flag: &str, nid: &str) -> Result<Vec<String>, String> {
    let lines = lines_of(v);
    if lines.is_empty() {
        return Err("详情里没有任何可用线路（vod_play_url 为空）".to_string());
    }
    // `nid` 形态 `flag|idx|url`：优先按它取（最精确），退化按 flag 取第一条
    if let Some((f, idx, url)) = split_nid(nid) {
        if !url.is_empty() {
            return Ok(vec![url]);
        }
        if let Some((_, list)) = lines.iter().find(|(name, _)| *name == f) {
            if let Some((_, u)) = list.get(idx) {
                return Ok(vec![u.clone()]);
            }
        }
    }
    if let Some((_, list)) = lines.iter().find(|(name, _)| *name == flag) {
        return list
            .first()
            .map(|(_, u)| vec![u.clone()])
            .ok_or_else(|| format!("线路 {flag} 里没有集"));
    }
    // flag 对不上 ⇒ 取第一条线路的第一集（并说明是退化）
    lines
        .first()
        .and_then(|(_, l)| l.first())
        .map(|(_, u)| vec![u.clone()])
        .ok_or_else(|| format!("详情里没有可播的地址（flag={flag}）"))
}

/// 拆 `nid`（新形态 `__ysv2__|vod_id|flag|idx|url`，兼容旧形态 `flag|idx|url`）
fn split_nid_with_vod(nid: &str) -> Option<(Option<String>, String, usize, String)> {
    if let Some(rest) = nid.strip_prefix("__ysv2__|") {
        let mut it = rest.splitn(4, '|');
        let vod_id = it.next()?.to_string();
        let flag = it.next()?.to_string();
        let idx: usize = it.next()?.parse().ok()?;
        let url = it.next().unwrap_or("").to_string();
        return Some((Some(vod_id), flag, idx, url));
    }
    let mut it = nid.splitn(3, '|');
    let flag = it.next()?.to_string();
    let idx: usize = it.next()?.parse().ok()?;
    let url = it.next().unwrap_or("").to_string();
    Some((None, flag, idx, url))
}

/// 拆 `nid`（`flag|idx|url` 或 `__ysv2__|vod_id|flag|idx|url`）—— url 里可能含 `|`，只按前导分隔符切
pub fn split_nid(nid: &str) -> Option<(String, usize, String)> {
    split_nid_with_vod(nid).map(|(_, flag, idx, url)| (flag, idx, url))
}

const DETAIL_CACHE_CAPACITY: usize = 32;

// ═══════════════════════════════════════════════════════════════════════
//  站点实现
// ═══════════════════════════════════════════════════════════════════════

pub struct AppYsV2 {
    client: super::http_context::CspHttpContext,
    /// 最近一次拿到的详情（兼容旧形态 nid 与既有测试）
    last_detail: std::sync::Mutex<Option<Value>>,
    /// 按 vod_id 索引的有界详情缓存（防止并发打开多作品时互相覆写）
    detail_cache: std::sync::Mutex<std::collections::VecDeque<(String, Value)>>,
}

impl AppYsV2 {
    pub const CLASS: &'static str = "AppYsV2";

    pub fn new() -> Self {
        let client = super::http_context::CspHttpContext::new(|| reqwest::Client::builder()
            // Unbound sites remain direct; the context applies the current app policy.
            .no_proxy()
            .user_agent(UA)
            .timeout(std::time::Duration::from_secs(20))
        );
        Self {
            client,
            last_detail: std::sync::Mutex::new(None),
            detail_cache: std::sync::Mutex::new(std::collections::VecDeque::new()),
        }
    }

    fn cache_detail(&self, vod_id: &str, v: Value) {
        if let Ok(mut g) = self.last_detail.lock() {
            *g = Some(v.clone());
        }
        if vod_id.is_empty() {
            return;
        }
        if let Ok(mut cache) = self.detail_cache.lock() {
            if let Some(pos) = cache.iter().position(|(k, _)| k == vod_id) {
                cache.remove(pos);
            }
            if cache.len() >= DETAIL_CACHE_CAPACITY {
                cache.pop_front();
            }
            cache.push_back((vod_id.to_string(), v));
        }
    }

    fn get_cached_detail(&self, vod_id: &str) -> Option<Value> {
        let mut cache = self.detail_cache.lock().ok()?;
        let pos = cache.iter().position(|(k, _)| k == vod_id)?;
        let (k, v) = cache.remove(pos)?;
        cache.push_back((k, v.clone()));
        Some(v)
    }

    async fn get_json(&self, url: &str) -> Result<Value, String> {
        let resp = self
            .client
            .client()?
            .get(url)
            .header(reqwest::header::ACCEPT, "application/json")
            .send()
            .await
            .map_err(|e| format!("请求上游失败（{url}）：{e}"))?;
        let status = resp.status();
        let body = resp
            .text()
            .await
            .map_err(|e| format!("读取上游响应失败（{url}）：{e}"))?;
        if !status.is_success() {
            let head = body.chars().take(80).collect::<String>();
            return Err(format!("上游返回 HTTP {status}（{url}）：{head}"));
        }
        serde_json::from_str(&body).map_err(|e| {
            format!(
                "上游响应不是合法 JSON（{url}）：{e}；前 100 字：{}",
                body.chars().take(100).collect::<String>()
            )
        })
    }

    async fn resolve_via_parse_api(&self, parse_api: &str, raw_url: &str) -> Option<String> {
        let client = self.client.client().ok()?;
        for base in parse_api.split(',').map(str::trim) {
            if !base.starts_with("http://") && !base.starts_with("https://") {
                continue;
            }
            let req_url = format!("{base}{}", urlencoding::encode(raw_url));
            let resp = match client.get(&req_url).send().await {
                Ok(r) if r.status().is_success() => r,
                _ => continue,
            };
            let text = match resp.text().await {
                Ok(t) if !t.is_empty() => t,
                _ => continue,
            };
            if let Some(found) = crate::tvbox::extract_parser_media_url(&text, base)
                .or_else(|| crate::tvbox::extract_m3u8(&text, &req_url))
            {
                return Some(found);
            }
        }
        None
    }
}

impl Default for AppYsV2 {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl CspSite for AppYsV2 {
    fn needs_ext(&self) -> bool { true }
    fn validate_config(&self, ext: &str) -> Result<(), String> { base_of(ext).map(|_| ()) }

    fn set_http_context(&self, proxy: std::sync::Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.client.set_proxy(proxy, provider);
    }

    fn class(&self) -> &'static str {
        Self::CLASS
    }

    fn line_has_site_parser(&self, flag: &str) -> bool {
        let has_http_parse = |v: &Value| {
            find_player_meta(v, flag)
                .and_then(|meta| meta.parse_api)
                .is_some_and(|api| {
                    api.split(',')
                        .map(str::trim)
                        .any(|base| base.starts_with("http://") || base.starts_with("https://"))
                })
        };
        if let Ok(guard) = self.detail_cache.lock() {
            if guard.iter().rev().any(|(_, v)| has_http_parse(v)) {
                return true;
            }
        }
        let Ok(guard) = self.last_detail.lock() else {
            return false;
        };
        guard.as_ref().is_some_and(has_http_parse)
    }

    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let base = base_of(ext)?;
        // 分类表：`nav?token=`（**这一步失败就是硬错** —— 没有分类这个源没法用）
        let nav = self.get_json(&nav_url(&base)).await?;
        let categories = cats_of(&nav)?;
        /*
         * 首页预取：`index_video?token=`。**取不到只是空，不是错** ——
         * 分类表已可用（与 DEX homeContent 的容错一致）。
         */
        let items = match self.get_json(&index_video_url(&base)).await {
            Ok(v) => home_items_of(&v),
            Err(_) => Vec::new(),
        };
        Ok(CspHome { categories, items })
    }

    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let base = base_of(ext)?;
        let tid = if tid.trim().is_empty() { "1" } else { tid.trim() };
        // tid 是分类维度，class 仅用于筛选。
        let url = list_url(&base, tid, page);
        let v = self.get_json(&url).await?;
        let items = items_of(&v, "分类列表")?;
        // pagecount、total 均兼容数字与十进制字符串。
        Ok(CspList {
            items,
            page,
            page_count: num_of(&v, "pagecount").map(|n| n as u32),
            total: num_of(&v, "total"),
        })
    }

    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let base = base_of(ext)?;
        let v = self.get_json(&search_url(&base, kw, page)).await?;
        let items = items_of(&v, "搜索")?;
        Ok(CspList {
            items,
            page,
            page_count: num_of(&v, "pagecount").map(|n| n as u32),
            total: num_of(&v, "total"),
        })
    }

    fn supports_search(&self) -> bool {
        true
    }

    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        let base = base_of(ext)?;
        let v = self.get_json(&detail_url(&base, id)).await?;
        let d = detail_of(&v, id)?;
        // 按 vod_id 存进有界缓存给 play()，避免并发多作品互相覆写
        self.cache_detail(id, v);
        Ok(d)
    }

    async fn play(&self, flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        /*
         * ★ `id` 携带 `__ysv2__|vodId|flag|idx|url`（兼容旧形态 `flag|idx|url`）。
         *   优先按 vodId 精确命中本机有界详情缓存，未命中则用真实 vodId 回源拉取，
         *   不再出现多作品并发覆写或把 flag 当 vodId 查上游的问题。
         */
        let parsed_vod = split_nid_with_vod(id).and_then(|(vod, _, _, _)| vod);
        let cached = if let Some(ref vid) = parsed_vod {
            self.get_cached_detail(vid)
        } else {
            self.last_detail.lock().ok().and_then(|g| g.clone())
        };
        let v = match cached {
            Some(v) if !v.is_null() => v,
            _ => {
                let base = base_of(ext)?;
                let vid = parsed_vod
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| id.to_string());
                let v = self.get_json(&detail_url(&base, &vid)).await?;
                self.cache_detail(&vid, v.clone());
                v
            }
        };
        let urls = play_urls_of(&v, flag, id)?;
        let effective_flag = if !flag.trim().is_empty() {
            flag.trim().to_string()
        } else {
            split_nid(id).map(|(f, _, _)| f).unwrap_or_default()
        };
        let meta = find_player_meta(&v, &effective_flag);
        let headers = build_play_headers(meta.as_ref());
        let froms: Vec<String> = v
            .get("data")
            .and_then(|d| d.get("vod_play_from"))
            .and_then(|x| x.as_str())
            .map(|s| s.split("$$$").map(|x| x.trim().to_string()).collect())
            .unwrap_or_default();
        let label = froms
            .iter()
            .find(|x| **x == effective_flag)
            .cloned()
            .or_else(|| {
                meta.as_ref()
                    .map(|m| if !m.name.is_empty() { m.name.clone() } else { m.code.clone() })
                    .filter(|s| !s.is_empty())
            })
            .unwrap_or_else(|| effective_flag.clone());
        let mut out = Vec::with_capacity(urls.len());
        for raw_url in urls {
            let final_url = if !is_direct_media_url(&raw_url) {
                if let Some(parse_api) = meta.as_ref().and_then(|m| m.parse_api.as_deref()) {
                    self.resolve_via_parse_api(parse_api, &raw_url)
                        .await
                        .unwrap_or(raw_url)
                } else {
                    raw_url
                }
            } else {
                raw_url
            };
            out.push(CspPlay {
                url: final_url,
                headers: headers.clone(),
                label: Some(if label.is_empty() {
                    "默认".to_string()
                } else {
                    label.clone()
                }),
            });
        }
        Ok(out)
    }
}

/// pagecount、total 和 limit 既可能是整数，也可能是十进制字符串。
pub fn num_of(v: &Value, key: &str) -> Option<u64> {
    let x = v.get(key)?;
    if let Some(n) = x.as_u64() {
        return Some(n);
    }
    x.as_str().and_then(|s| s.trim().parse::<u64>().ok())
}

/// 供测试：把"取流 id 里没有 URL 时"的退化路径也钉住
pub fn nid_of(flag: &str, idx: usize, url: &str) -> String {
    format!("{flag}|{idx}|{url}")
}

// ═══════════════════════════════════════════════════════════════════════
//  ★★★ 自注册
// ═══════════════════════════════════════════════════════════════════════
crate::csp::register_site!(AppYsV2);

// ═══════════════════════════════════════════════════════════════════════
//  测试
// ═══════════════════════════════════════════════════════════════════════

#[cfg(test)]
#[path = "app_ys_v2_proxy_tests.rs"]
mod proxy_tests;

#[cfg(test)]
mod tests {
    use super::*;

    /// 分类键错误也可能返回数据，因此检查完整请求而非仅判断响应非空。
    #[test]
    fn list_url_uses_tid_not_class() {
        let u = list_url("http://catalogue.invalid/api.php/app/", "1", 1);
        assert_eq!(u, "http://catalogue.invalid/api.php/app/video?ac=list&tid=1&pg=1");
        assert!(u.contains("tid=1"), "★ 分类维度必须是 tid：{u}");
        assert!(!u.contains("class=1"), "★ class 不是分类维度，不许出现在默认列表 URL 里：{u}");

        // 筛选维度是可选的，且**只作为筛选**追加
        let f = list_url_filtered("http://catalogue.invalid/api.php/app/", "1", 2, "喜剧", "大陆", "国语", "2001", "");
        assert!(f.starts_with("http://catalogue.invalid/api.php/app/video?ac=list&tid=1&pg=2"), "{f}");
        assert!(f.contains("&class=%E5%96%9C%E5%89%A7"), "筛选值要 URL 编码：{f}");
        assert!(f.contains("&area="), "{f}");
        // 空筛选不许留空键（上游对"空值键"的处理未验，宁可不发）
        assert!(!f.contains("&by="), "空的筛选维度不该出现：{f}");
    }

    #[test]
    /// ★★ 反空真：列表/搜索/分类/详情剧集 任一 0 条 ⇒ **必须 Err**
    ///
    /// 注入：删掉任一处 `is_empty()` 的 Err ⇒ 对应断言红。
    fn empty_parses_are_errors() {
        // 分类：list 缺失 / 空 / 项缺字段
        assert!(cats_of(&serde_json::from_str::<Value>(r#"{"code":1}"#).unwrap()).is_err());
        let e = cats_of(&serde_json::from_str::<Value>(r#"{"code":1,"list":[]}"#).unwrap())
            .expect_err("★ 0 分类必须 Err");
        assert!(e.contains("0 个分类"), "{e}");
        assert!(
            cats_of(&serde_json::from_str::<Value>(r#"{"code":1,"list":[{"x":1}]}"#).unwrap())
                .is_err()
        );

        // 条目
        assert!(items_of(
            &serde_json::from_str::<Value>(r#"{"code":1,"list":[]}"#).unwrap(),
            "分类列表"
        )
        .is_err());

        // 详情剧集
        let no_ep: Value =
            serde_json::from_str(r#"{"code":1,"data":{"vod_name":"x","vod_play_url":""}}"#).unwrap();
        let e2 = detail_of(&no_ep, "1").expect_err("★ 0 集必须 Err");
        assert!(e2.contains("0 集"), "{e2}");
    }

    #[test]
    /// ★★ `code:1` 才是成功；`code:2 参数验证失败` 必须显式报出来
    ///
    /// 非成功 code 应携带上游消息，不能映射成空列表。
    /// 若把 code≠1 当"空结果"，用户只会看到空列表，永远查不出参数错。
    /// 注入：把 `ensure_ok` 改成恒 `Ok` ⇒ 本条红。
    fn non_one_code_is_rejected_with_msg() {
        let v: Value =
            serde_json::from_str(r#"{"code":2,"msg":"参数验证失败"}"#).unwrap();
        let e = ensure_ok(&v, "分类列表").expect_err("★ 非 1 必须 Err");
        assert!(e.contains("code=2"), "{e}");
        assert!(e.contains("参数验证失败"), "要把上游 msg 带出来：{e}");

        let no_code: Value = serde_json::from_str(r#"{"ok":1}"#).unwrap();
        assert!(ensure_ok(&no_code, "分类列表").is_err(), "★ 缺 code 也必须 Err");
        ensure_ok(&serde_json::from_str::<Value>(r#"{"code":1}"#).unwrap(), "x").expect("1 通过");
    }

    #[test]
    /// 脱敏回放：保留导航、列表、首页嵌套和详情字段形态，不使用外部抓包。
    fn parses_synthetic_shapes() {
        let nav: Value = serde_json::from_str(NAV).unwrap();
        let cats = cats_of(&nav).unwrap();
        assert_eq!(cats.len(), 2);
        assert_eq!(cats[0].id, "1", "数字分类 id 应转换成字符串");
        assert_eq!(cats[0].name, "分类甲");

        let list: Value = serde_json::from_str(LIST).unwrap();
        let items = items_of(&list, "分类列表").unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].id, "41", "数字 vod_id 应转换成字符串");
        assert_eq!(items[0].title, "样片甲");
        assert_eq!(num_of(&list, "pagecount"), Some(3));
        assert_eq!(num_of(&list, "total"), Some(21));
        assert_eq!(num_of(&json!({"pagecount":3}), "pagecount"), Some(3));

        let home: Value = serde_json::from_str(HOME).unwrap();
        let hi = home_items_of(&home);
        assert_eq!(hi.len(), 1, "首页需要读取 list[].vlist[]");
        assert_eq!(hi[0].id, "41");
        assert!(home_items_of(&json!({"code":1,"list":[]})).is_empty());

        let det: Value = serde_json::from_str(DETAIL).unwrap();
        let d = detail_of(&det, "41").unwrap();
        assert_eq!(d.title, "样片甲");
        assert_eq!(d.description.as_deref(), Some("简介"));
        assert_eq!(d.episodes.len(), 1);
        assert_eq!(d.episodes[0].title, "第1集");
        assert_eq!(d.episodes[0].flag, "fixture_hls");
        assert!(d.episodes[0].id.contains("https://media.invalid/sample/index.m3u8"));
    }

    const NAV: &str = r#"{"code":1,"list":[
        {"type_id":1,"type_name":"分类甲","type_extend":{"class":"标签甲,标签乙"}},
        {"type_id":2,"type_name":"分类乙","type_extend":{"class":"标签丙"}}]}"#;
    const LIST: &str = r#"{"code":1,"page":"1","pagecount":"3","limit":"10","total":21,
        "list":[{"vod_id":41,"vod_name":"样片甲","vod_pic":"https://image.invalid/a.jpg","vod_remarks":"HD"}]}"#;
    const HOME: &str = r#"{"code":1,"list":[{"type_name":"分类甲","vlist":[
        {"vod_id":41,"vod_name":"样片甲","vod_pic":"https://image.invalid/a.jpg"}]}]}"#;
    const DETAIL: &str = r#"{"code":1,"data":{"vod_name":"样片甲","vod_pic":"https://image.invalid/a.jpg",
        "vod_content":"简介","vod_play_from":"fixture_hls",
        "vod_play_url":"第1集$https://media.invalid/sample/index.m3u8"}}"#;

    #[test]
    /// 多线路 / 多集拆解（`$$$` 线路、`#` 集、`$` 集名与地址）
    fn lines_split_correctly() {
        let v: Value = serde_json::from_str(
            r#"{"code":1,"data":{"vod_play_from":"l1$$$l2",
                 "vod_play_url":"第1集$a1#第2集$a2$$$正片$b1"}}"#,
        )
        .unwrap();
        let l = lines_of(&v);
        assert_eq!(l.len(), 2);
        assert_eq!(l[0].0, "l1");
        assert_eq!(l[0].1.len(), 2);
        assert_eq!(l[0].1[1], ("第2集".to_string(), "a2".to_string()));
        assert_eq!(l[1].0, "l2");
        assert_eq!(l[1].1[0], ("正片".to_string(), "b1".to_string()));

        // 没有 `$` ⇒ 整段当地址、集名留空（上层按序号补）
        let v2: Value =
            serde_json::from_str(r#"{"code":1,"data":{"vod_play_from":"x","vod_play_url":"u1#u2"}}"#)
                .unwrap();
        let l2 = lines_of(&v2);
        assert_eq!(l2[0].1[0].0, "", "没给集名 ⇒ 空串（由上层补序号）");
        assert_eq!(l2[0].1[0].1, "u1");

        // 空输入 ⇒ 空（不 panic）
        assert!(lines_of(&serde_json::from_str::<Value>(r#"{"code":1,"data":{}}"#).unwrap()).is_empty());
        assert!(lines_of(&serde_json::from_str::<Value>(r#"{"code":1}"#).unwrap()).is_empty());
    }

    #[test]
    /// 取流：从 `nid` 精确复现，退化按 flag 取第一条；全空 ⇒ Err
    fn play_urls_prefers_nid_then_flag() {
        let v: Value = serde_json::from_str(
            r#"{"code":1,"data":{"vod_play_from":"l1$$$l2",
                 "vod_play_url":"第1集$https://media-a.invalid/1.m3u8#第2集$https://media-a.invalid/2.m3u8$$$正片$https://media-b.invalid/1.m3u8"}}"#,
        )
        .unwrap();
        // ① nid 带 url ⇒ 直接用它（**不再打上游**）
        let u = play_urls_of(&v, "l1", &nid_of("l1", 1, "https://media-a.invalid/2.m3u8")).unwrap();
        assert_eq!(u, vec!["https://media-a.invalid/2.m3u8"]);
        // ② nid 不带 url ⇒ 按 flag+idx 取
        let u2 = play_urls_of(&v, "l1", "l1|1|").unwrap();
        assert_eq!(u2, vec!["https://media-a.invalid/2.m3u8"]);
        // ③ 只给 flag ⇒ 该线路第一条
        let u3 = play_urls_of(&v, "l2", "").unwrap();
        assert_eq!(u3, vec!["https://media-b.invalid/1.m3u8"]);
        // ④ flag 对不上 ⇒ 退化到第一条线路（并仍给出东西，不静默空）
        let u4 = play_urls_of(&v, "没这条线", "").unwrap();
        assert_eq!(u4, vec!["https://media-a.invalid/1.m3u8"]);

        // ⑤ 完全没地址 ⇒ Err
        let none: Value =
            serde_json::from_str(r#"{"code":1,"data":{"vod_play_from":"","vod_play_url":""}}"#).unwrap();
        let e = play_urls_of(&none, "l1", "").expect_err("★ 没线路必须 Err");
        assert!(e.contains("没有任何可用线路"), "{e}");
    }

    #[test]
    /// `nid` 里 URL 自带 `|` 也不能被切错（只按前两个 `|` 切）
    fn split_nid_stops_after_two_pipes() {
        let (f, i, u) = split_nid("l1|3|https://media-a.invalid/b.m3u8?x=1|y=2").unwrap();
        assert_eq!(f, "l1");
        assert_eq!(i, 3);
        assert_eq!(u, "https://media-a.invalid/b.m3u8?x=1|y=2", "★ 后面的 | 都属于 URL");
        assert!(split_nid("坏").is_none());
        assert!(split_nid("l1|x|u").is_none(), "idx 非数字 ⇒ None");
    }

    #[test]
    /// ext 归一：补尾斜杠；空/非 http ⇒ 兜底
    fn base_normalization() {
        for ext in ["http://catalogue.invalid/api.php/app/", "http://catalogue.invalid/api.php/app", r#""http://catalogue.invalid/api.php/app""#] {
            assert_eq!(base_of(ext).unwrap(), "http://catalogue.invalid/api.php/app/");
        }
        for bad in ["", "不是网址", "file:///local", "https://host.invalid/a?x=1"] {
            assert!(base_of(bad).is_err());
        }
    }

    #[test]
    /// ★ 冻结：**本仓 `CspSite` 没有 `isVideoFormat` / `manualVideoCheck` 的等价位**
    ///
    /// DEX 里 AppYsV2 **确实有**这两个方法（见 `r3dex-spider.json` 的 methods 清单），
    /// 但本仓 trait 里没有对应能力位 ⇒ 按契约**如实登记"存在但未实现"**。
    /// 这条测试的作用：将来有人补了能力位，它会红 —— 提醒把这里改成真实实现。
    fn dex_only_hooks_are_honestly_unimplemented() {
        let src = include_str!("mod.rs");
        let flat: String = src.chars().filter(|c| !c.is_whitespace()).collect();
        for name in ["isVideoFormat", "manualVideoCheck"] {
            assert!(
                !flat.contains(&format!("fn{name}")),
                "★ mod.rs 里不该有 {name} —— 若有，说明能力位补上了，请把本类的实现也补上并把这条测试改成真断言"
            );
        }
        // 外部方法清单仅用于显式的接口核对，默认测试不查找历史采集目录。
        if let Some(path) = std::env::var_os("SOURIN_TEST_APP_YS_V2_METHODS") {
            let methods = std::fs::read_to_string(path).expect("指定的方法清单必须可读");
            assert!(methods.contains("manualVideoCheck") && methods.contains("isVideoFormat"));
        }
    }

    #[test]
    fn direct_media_url_classification() {
        for ok in [
            "https://cdn.invalid/live/index.m3u8",
            "https://cdn.invalid/live/index.M3U8?sign=abc#frag",
            "http://cdn.invalid/video/film.mp4",
            "https://cdn.invalid/stream.flv?k=1",
            "https://cdn.invalid/manifest.mpd",
            "https://cdn.invalid/clip.mkv",
            "https://cdn.invalid/seg.ts",
            "https://cdn.invalid/movie.webm",
            "https://cdn.invalid/proxy?file=https://origin.invalid/v/play.m3u8",
        ] {
            assert!(is_direct_media_url(ok), "expected direct: {ok}");
        }
        for bad in [
            "https://web.invalid/watch/123.html",
            "https://web.invalid/play/456",
            "https://web.invalid/redirect?url=https://web.invalid/page.html",
            "ftp://cdn.invalid/video.mp4",
            "not-a-url",
        ] {
            assert!(!is_direct_media_url(bad), "expected non-direct: {bad}");
        }
    }

    #[test]
    fn detail_of_prioritizes_direct_lines_stably() {
        let v: Value = serde_json::from_str(
            r#"{
                "code": 1,
                "data": {
                    "vod_name": "测试影片",
                    "vod_play_from": "web_a$$$web_b$$$stream_m3u8$$$web_c$$$stream_mp4",
                    "vod_play_url": "第1集$https://web.invalid/a/1.html$$$第1集$https://web.invalid/b/1$$$HD$https://cdn.invalid/1/index.m3u8$$$第1集$https://web.invalid/c/1.html$$$正片$https://cdn.invalid/2/video.mp4"
                }
            }"#,
        )
        .unwrap();
        let detail = detail_of(&v, "100").unwrap();
        let flags: Vec<&str> = detail.episodes.iter().map(|e| e.flag.as_str()).collect();
        assert_eq!(
            flags,
            vec!["stream_m3u8", "stream_mp4", "web_a", "web_b", "web_c"]
        );
    }

    #[tokio::test]
    async fn vod_url_with_player_parses_meta_and_play_uses_parse_api_and_headers() {
        use axum::{extract::RawQuery, routing::get, Router};
        use std::sync::{
            atomic::{AtomicUsize, Ordering},
            Arc,
        };

        let parse_hits = Arc::new(AtomicUsize::new(0));
        let hits_clone = parse_hits.clone();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let base_for_handler = base.clone();
        let app = Router::new()
            .route(
                "/api.php/app/video_detail",
                get(move || {
                    let b = base_for_handler.clone();
                    async move {
                        serde_json::json!({
                            "code": 1,
                            "data": {
                                "vod_name": "多线路测试",
                                "vod_play_from": "web_line$$$direct_line",
                                "vod_play_url": "正片$https://web.invalid/watch/99.html$$$正片$https://cdn.invalid/direct/index.m3u8",
                                "vod_url_with_player": [
                                    {
                                        "code": "web_line",
                                        "name": "网页线路",
                                        "parse_api": format!("{b}/jx?url="),
                                        "user_agent": "CustomPlayer/2.0",
                                        "headers": "{\"Referer\":\"https://ref.invalid/\"}"
                                    },
                                    {
                                        "code": "direct_line",
                                        "name": "直链线路",
                                        "parse_api": format!("{b}/jx?url="),
                                        "user_agent": "DirectUA/1.0"
                                    }
                                ]
                            }
                        })
                        .to_string()
                    }
                }),
            )
            .route(
                "/jx",
                get(move |RawQuery(q): RawQuery| {
                    let hits = hits_clone.clone();
                    async move {
                        hits.fetch_add(1, Ordering::SeqCst);
                        let q = q.unwrap_or_default();
                        if q.contains("watch%2F99.html") {
                            r#"{"code":200,"url":"https://cdn.invalid/parsed/99.m3u8"}"#.to_string()
                        } else {
                            r#"{"code":404}"#.to_string()
                        }
                    }
                }),
            );
        let server = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        let site = AppYsV2::new();
        let ext = format!("{base}/api.php/app/");
        let detail = site.detail("99", &ext).await.unwrap();
        assert_eq!(detail.episodes[0].flag, "direct_line");
        assert_eq!(detail.episodes[1].flag, "web_line");

        // Direct line returns immediately without calling parse_api, carrying its UA
        let direct_play = site
            .play(&detail.episodes[0].flag, &detail.episodes[0].id, &ext)
            .await
            .unwrap();
        assert_eq!(direct_play[0].url, "https://cdn.invalid/direct/index.m3u8");
        assert_eq!(parse_hits.load(Ordering::SeqCst), 0);
        assert!(direct_play[0]
            .headers
            .iter()
            .any(|(k, v)| k == "User-Agent" && v == "DirectUA/1.0"));

        // Non-direct line resolves through parse_api and attaches custom UA + headers
        let parsed_play = site
            .play(&detail.episodes[1].flag, &detail.episodes[1].id, &ext)
            .await
            .unwrap();
        assert_eq!(parsed_play[0].url, "https://cdn.invalid/parsed/99.m3u8");
        assert_eq!(parse_hits.load(Ordering::SeqCst), 1);
        assert!(parsed_play[0]
            .headers
            .iter()
            .any(|(k, v)| k == "User-Agent" && v == "CustomPlayer/2.0"));
        assert!(parsed_play[0]
            .headers
            .iter()
            .any(|(k, v)| k == "Referer" && v == "https://ref.invalid/"));
        assert!(site.line_has_site_parser("web_line"));
        assert!(site.line_has_site_parser("网页线路"));
        assert!(!site.line_has_site_parser("unknown_line"));

        server.abort();
    }

    #[test]
    fn line_has_site_parser_checks_http_parse_api_in_last_detail() {
        let site = AppYsV2::new();
        assert!(!site.line_has_site_parser("with_http"));
        let detail_json = serde_json::json!({
            "code": 1,
            "data": {
                "vod_name": "测试",
                "vod_url_with_player": [
                    {"code": "with_http", "name": "线路A", "parse_api": "https://jx.invalid/?url="},
                    {"code": "with_multi", "name": "线路B", "parse_api": "invalid, http://jx2.invalid/?url="},
                    {"code": "empty_api", "name": "线路C", "parse_api": ""},
                    {"code": "non_http", "name": "线路D", "parse_api": "javascript:void(0)"}
                ]
            }
        });
        *site.last_detail.lock().unwrap() = Some(detail_json);
        assert!(site.line_has_site_parser("with_http"));
        assert!(site.line_has_site_parser("线路A"));
        assert!(site.line_has_site_parser("with_multi"));
        assert!(!site.line_has_site_parser("empty_api"));
        assert!(!site.line_has_site_parser("non_http"));
        assert!(!site.line_has_site_parser("missing"));
    }

    #[test]
    fn direct_media_url_accepts_audio_extensions() {
        for url in [
            "https://cdn.invalid/audio/track.mp3",
            "https://cdn.invalid/audio/track.m4a?token=abc",
            "https://cdn.invalid/audio/track.aac#t=10",
            "https://cdn.invalid/audio/track.FLAC",
            "https://cdn.invalid/audio/track.ogg?v=1",
            "https://cdn.invalid/audio/track.wav",
        ] {
            assert!(is_direct_media_url(url), "音频直链应直接放行：{url}");
        }
        assert!(!is_direct_media_url("https://cdn.invalid/play/123.html"));
    }

    #[tokio::test]
    async fn replay_app_ys_v2_five_segments() {
        use axum::{http::Uri, routing::get, Router};

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let ext = format!("http://{}/api.php/app/", listener.local_addr().unwrap());
        let app = Router::new()
            .route("/api.php/app/nav", get(|| async { NAV }))
            .route("/api.php/app/index_video", get(|| async { HOME }))
            .route("/api.php/app/video", get(|uri: Uri| async move {
                assert_eq!(uri.query(), Some("ac=list&tid=1&pg=1"));
                LIST
            }))
            .route("/api.php/app/search", get(|uri: Uri| async move {
                assert_eq!(uri.query(), Some("text=sample&pg=1"));
                r#"{"code":1,"list":[{"vod_id":42,"vod_name":"样片乙"}]}"#
            }))
            .route("/api.php/app/video_detail", get(|uri: Uri| async move {
                assert_eq!(uri.query(), Some("id=41"));
                DETAIL
            }));
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let site = AppYsV2::new();
        let home = site.home(&ext).await.unwrap();
        assert_eq!(home.categories.len(), 2);
        assert_eq!(home.items[0].title, "样片甲");
        let list = site.list(&home.categories[0].id, 1, &ext).await.unwrap();
        assert_eq!((list.page_count, list.total), (Some(3), Some(21)));
        assert_eq!(list.items[0].id, "41");
        let search = site.search("sample", 1, &ext).await.unwrap();
        assert_eq!(search.items[0].title, "样片乙");
        let detail = site.detail(&list.items[0].id, &ext).await.unwrap();
        assert_eq!(detail.episodes.len(), 1);
        let ep = &detail.episodes[0];
        let plays = site.play(&ep.flag, &ep.id, &ext).await.unwrap();
        assert_eq!(plays[0].url, "https://media.invalid/sample/index.m3u8");
        server.abort();
    }

    #[tokio::test]
    async fn concurrent_details_keep_per_vod_cache_and_cold_play_refetches_real_vod_id() {
        use axum::{http::Uri, routing::get, Router};
        use std::sync::{Arc, Mutex as StdMutex};

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let ext = format!("http://{addr}/api.php/app/");
        let parse_base = format!("http://{addr}/jx?url=");
        let detail_queries: Arc<StdMutex<Vec<String>>> = Arc::new(StdMutex::new(Vec::new()));
        let dq_srv = detail_queries.clone();
        let pb_srv = parse_base.clone();
        let app = Router::new()
            .route(
                "/api.php/app/video_detail",
                get(move |uri: Uri| {
                    let dq_srv = dq_srv.clone();
                    let pb_srv = pb_srv.clone();
                    async move {
                        let q = uri.query().unwrap_or("").to_string();
                        dq_srv.lock().unwrap().push(q.clone());
                        if q == "id=101" {
                            serde_json::json!({
                                "code": 1,
                                "data": {
                                    "vod_id": 101,
                                    "vod_name": "甲剧",
                                    "vod_url_with_player": [{
                                        "code": "lineA",
                                        "name": "专线A",
                                        "parse_api": format!("{pb_srv}A&raw="),
                                        "url": "第1集$tok-101"
                                    }]
                                }
                            }).to_string()
                        } else {
                            serde_json::json!({
                                "code": 1,
                                "data": {
                                    "vod_id": 202,
                                    "vod_name": "乙剧",
                                    "vod_url_with_player": [{
                                        "code": "lineB",
                                        "name": "专线B",
                                        "parse_api": format!("{pb_srv}B&raw="),
                                        "url": "第1集$tok-202"
                                    }]
                                }
                            }).to_string()
                        }
                    }
                }),
            )
            .route(
                "/jx",
                get(|uri: Uri| async move {
                    let q = uri.query().unwrap_or("");
                    if q.contains("tok-101") && q.contains("url=A") {
                        r#"{"code":200,"url":"https://media.invalid/101/index.m3u8"}"#
                    } else if q.contains("tok-202") && q.contains("url=B") {
                        r#"{"code":200,"url":"https://media.invalid/202/index.m3u8"}"#
                    } else {
                        r#"{"code":500,"url":""}"#
                    }
                }),
            );
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });

        let site = AppYsV2::new();
        let (d1, d2) = tokio::join!(site.detail("101", &ext), site.detail("202", &ext));
        let ep1 = &d1.unwrap().episodes[0];
        let ep2 = &d2.unwrap().episodes[0];
        assert!(ep1.id.starts_with("__ysv2__|101|"), "应携带真实 vod_id: {}", ep1.id);
        assert!(ep2.id.starts_with("__ysv2__|202|"), "应携带真实 vod_id: {}", ep2.id);

        // 并发详情后，两条线路元数据各自命中互不串线
        let p1 = site.play(&ep1.flag, &ep1.id, &ext).await.unwrap();
        let p2 = site.play(&ep2.flag, &ep2.id, &ext).await.unwrap();
        assert_eq!(p1[0].url, "https://media.invalid/101/index.m3u8");
        assert_eq!(p2[0].url, "https://media.invalid/202/index.m3u8");

        // 冷启新实例（空缓存）用已落盘的 ep1.id 直调 play，必须按真实 vod_id=101 回源详情并解析成功
        detail_queries.lock().unwrap().clear();
        let cold = AppYsV2::new();
        let p1_cold = cold.play(&ep1.flag, &ep1.id, &ext).await.unwrap();
        assert_eq!(p1_cold[0].url, "https://media.invalid/101/index.m3u8");
        assert_eq!(detail_queries.lock().unwrap().as_slice(), &["id=101".to_string()]);
        server.abort();
    }
}
// ═══════════════════════════════════════════════════════════════════════
//  csp_Sports88 —— 「88 看球」的原生直播适配
// ═══════════════════════════════════════════════════════════════════════
//
// 2026-12-05：已观察到 /live/<id>/source，解码其线路数据并提取播放器页
// url 参数；仅处理无需分享解锁的线路。接入聚合、发现和直播页。
// 下方为旧版静态按钮失效的历史证据，不能代表当前支持状态。
// # 历史上未注册的原因
// ```text
// ① 订阅里 1 站：`.probe/ref-subscription.json` → api=csp_Sports88（ext 为 null）     ✅
// ② 有可用 host：DEX 常量 `http://www.88kanqiu.la`（今天仍 301 → https，200 / 147KB）  ✅
// ③ **真网真的取到数据**：home/list **有**（60 场，字段齐），但 **detail/play 取不到**
//    —— 见下面"取证"，线路是**混淆脚本渲染**的，静态 HTML 里没有 ✅❌
// ⇒ 按纪律：缺任一条**不注册**；实现照写、按真实形状写，失败时给可读 Err。
// ```
//
// # 取证（2026-10-28 00:0x，全部 `--noproxy '*'` 直连；原始行在 `.probe/csp-sports-live.log`）
// ```text
// · GET /                              → 200 · 147066 B · 60 个 `.group-game-item`
//   其中 1 场是**直播中**（`<a class="btn btn-primary" href='/live/130323/play'>直播中`）
// · GET /live/130323/play              → 200 · 25178 B
//   ★ 页面里 `#livePlaySource` 是**空的**：`<div id="livePlaySource" class="list-group"></div>`
//   ★ 全页 **0 处 `m3u8`**、**0 处 `.btn.btn-primary`**（直播中的那场也没有）
//   ⇒ 线路由页面底部那段 **jsjiami.com.v7 混淆脚本**在浏览器里渲染；
//     一个不执行 JS 的 Spider **拿不到**（这正是 DEX 里 `.btn.btn-primary` 选择器现在失效的原因：
//     站点改版了 —— 旧版是服务端直出按钮，现在是 SPA 式渲染）
// · 试过的取数端点（全 404，不是"我打错了"：路径是照页面/JS 里出现过的形状拼的）
//     /api/live/130323/play · /api/live/130323 · /api/match/130323/lines
//     /live/130323/lines · /api/v1/live/130323 · /live/130323/play?format=json(200 但仍是 HTML)
// ```
//
// # 协议（DEX 常量逐字；home/list 已实测，detail/play 按 DEX 选择器写但**当前站点取不到**）
// ```text
// home    GET {host}/                       → `.category-nav a[href='/match/<id>/live']` 分类
//                                             `.list-group-item.group-game-item` 条目
// list    GET {host}/match/{cateId}/live     （DEX 的 `/match/%s/live`）
// detail  GET {host}/live/{mid}/play         → 标题/队伍/状态（**能取到**）
//                                             `.btn.btn-primary` 的 href（**当前站点没有**）
// play    把 href 当线路地址返回（**当前站点取不到 href ⇒ 走 Err**）
// ```
//
// # 改前错在哪
// ```text
// · 只看首页 http=200 就判"站点活着、类可用" ⇒ 假活：首页是服务端渲染的（有 60 场），
//   而**详情页是 JS 渲染的**。两个页面的可用性根本不是一回事。
// · 把 `/live/{mid}/play` 这个**页面 URL** 当"可播地址"返回 ⇒ 用户拿到的是 HTML 页，
//   播放器只会报"格式不支持"（典型的"假通"）。本实现明确拒绝。
// ```

use async_trait::async_trait;
use regex::Regex;
use std::{sync::Arc, time::Duration};

use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

/// DEX `init()` 的 UA（逐字）
const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
(KHTML, like Gecko) Chrome/151.0.0.0 Safari/537.36";

/// DEX 常量里的 host（逐字，`http://`；今天 301 到 https，客户端跟随即可）
pub const DEFAULT_HOST: &str = "https://www.88kanqiu.la";

/// DEX 里 play 前的判断文案（逐字）：这一场没开始/没线路
pub const NOT_STARTED: &str = "比赛尚未开始";

const TIMEOUT: Duration = Duration::from_secs(25);

/// DEX 的 4 个固定分类（id, 名字）：`4`/`23`/`21` 与"全部"
///
/// ⚠️ 与 live 导航**并存**：live 导航里每个联赛都有自己的 cateId（1=NBA、8=英超…），
/// DEX 这 4 个是旧版的粗分类。本实现以 live 导航为准，DEX 这 4 个只在导航解析失败时兜底。
pub const DEX_CATS: &[(&str, &str)] =
    &[("", "全部直播"), ("23", "篮球直播"), ("21", "足球直播"), ("4", "其他直播")];

pub fn host_of(ext: &str) -> String {
    let t = ext.trim();
    if t.starts_with("http://") || t.starts_with("https://") {
        return t.trim_end_matches('/').to_string();
    }
    if let Ok(j) = crate::tvbox::parse_loose_json(t) {
        for k in ["host", "site", "base"] {
            if let Some(s) = j.get(k).and_then(|v| v.as_str()) {
                let s = s.trim().trim_end_matches('/');
                if !s.is_empty() {
                    return s.to_string();
                }
            }
        }
    }
    DEFAULT_HOST.to_string()
}

fn unescape(s: &str) -> String {
    s.replace("&nbsp;", " ")
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .trim()
        .to_string()
}

/// 分类：live 导航（`/match/<id>/live`）+ 首项"全部直播"
pub fn parse_categories(html: &str) -> Vec<CspCategory> {
    let mut cats: Vec<CspCategory> =
        vec![CspCategory { id: String::new(), name: "全部直播".to_string() }];
    let re = Regex::new(
        r#"(?s)href='/match/(\d+)/live'[^>]*>\s*(?:<img[^>]*>\s*)?([^<]{1,40})"#,
    )
    .unwrap();
    for c in re.captures_iter(html) {
        let id = c.get(1).map(|m| m.as_str()).unwrap_or("");
        let name = c.get(2).map(|m| unescape(m.as_str())).unwrap_or_default();
        if id.is_empty() || name.is_empty() {
            continue;
        }
        if cats.iter().any(|x| x.id == id) {
            continue;
        }
        cats.push(CspCategory { id: id.to_string(), name });
    }
    if cats.len() <= 1 {
        // 导航解析失败 ⇒ 用 DEX 的 4 个固定分类兜底（至少不是"零分类"）
        return DEX_CATS
            .iter()
            .map(|(id, n)| CspCategory { id: (*id).to_string(), name: (*n).to_string() })
            .collect();
    }
    cats
}

/// 直播条目：`li.group-game-item`（**跳过**分隔用的 `live-list-group-time` 日期行）
pub fn parse_items(html: &str, where_: &str) -> Result<Vec<CspItem>, String> {
    let block = Regex::new(r#"(?s)<li class="list-group-item group-game-item">(.*?)</li>"#).unwrap();
    let teams = Regex::new(r#"(?s)class="team-name"[^>]*title="([^"]*)""#).unwrap();
    // ★ 真实标记是 `class="col-md-1 category-game-time"` —— **不是** `class="category-game-time"`。
    //   按整段 class 匹配会一条都取不到（而条目本身仍然解析出来 ⇒ 看起来"只有时间缺失"的静默错）。
    let time = Regex::new(r#"(?s)class="[^"]*\bcategory-game-time\b[^"]*">\s*([0-9:]{0,8})"#).unwrap();
    let league = Regex::new(r#"(?s)class="game-type">([^<]*)</span>"#).unwrap();
    let play = Regex::new(r#"(?s)href='(/live/(\d+)/play)'"#).unwrap();
    let btn = Regex::new(r#"(?s)<a[^>]*class="btn ([^"]*)"[^>]*>\s*([^<]*)"#).unwrap();
    let mut items = Vec::new();
    for c in block.captures_iter(html) {
        let body = c.get(1).map(|m| m.as_str()).unwrap_or("");
        let names: Vec<String> =
            teams.captures_iter(body).map(|m| unescape(&m[1])).filter(|s| !s.is_empty()).collect();
        let mid = play
            .captures(body)
            .and_then(|m| m.get(2))
            .map(|m| m.as_str().to_string())
            .unwrap_or_default();
        if mid.is_empty() || names.is_empty() {
            continue;
        }
        let title = if names.len() >= 2 {
            format!("{} vs {}", names[0], names[1])
        } else {
            names[0].clone()
        };
        let mut sub = String::new();
        if let Some(t) = time.captures(body).and_then(|m| m.get(1)).map(|m| m.as_str().trim().to_string()) {
            if !t.is_empty() {
                sub.push_str(&t);
            }
        }
        if let Some(l) = league.captures(body).and_then(|m| m.get(1)) {
            if !sub.is_empty() {
                sub.push(' ');
            }
            sub.push_str(unescape(l.as_str()).trim());
        }
        // 按钮文案就是状态（"直播中" / "暂无"）—— DEX 的 `.btn.btn-primary` 只标"能点"
        if let Some(b) = btn.captures(body) {
            let cls = b.get(1).map(|m| m.as_str()).unwrap_or("");
            let text = b.get(2).map(|m| m.as_str().trim().to_string()).unwrap_or_default();
            if !text.is_empty() {
                if !sub.is_empty() {
                    sub.push(' ');
                }
                sub.push_str(&text);
            }
            if cls.contains("btn-primary") && !sub.ends_with("直播中") {
                sub.push_str(" 直播中");
            }
        }
        items.push(CspItem {
            id: mid,
            title,
            cover: None,
            subtitle: if sub.trim().is_empty() { None } else { Some(sub.trim().to_string()) },
        });
    }
    if items.is_empty() {
        return Err(format!(
            "{where_} 没解析出比赛（页面 {} 字节）——可能站点改版/风控壳页：\
             `li.list-group-item.group-game-item` 里一个 `href='/live/<id>/play'` 都没有",
            html.len()
        ));
    }
    Ok(items)
}

/// 详情页能拿到的部分（标题/队伍/状态）+ 线路（`.btn.btn-primary`）
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DetailPage {
    pub title: String,
    pub status: Option<String>,
    pub lines: Vec<String>,
}

pub fn parse_detail_page(html: &str) -> Result<DetailPage, String> {
    let title = Regex::new(r"(?s)<title>\s*([^<_]{1,80}?)\s*_")
        .unwrap()
        .captures(html)
        .and_then(|c| c.get(1))
        .map(|m| unescape(m.as_str()))
        .unwrap_or_default();
    let status = Regex::new(r#"(?s)<p class="lred">\s*([^<]*)"#)
        .unwrap()
        .captures(html)
        .and_then(|c| c.get(1))
        .map(|m| unescape(m.as_str()))
        .filter(|s| !s.is_empty());
    let line_re =
        Regex::new(r#"(?s)<a[^>]*class="btn btn-primary"[^>]*href=['"]([^'"]+)['"]"#).unwrap();
    let mut lines: Vec<String> = Vec::new();
    for c in line_re.captures_iter(html) {
        let href = c.get(1).map(|m| m.as_str().trim().to_string()).unwrap_or_default();
        if href.is_empty() || lines.iter().any(|l| *l == href) {
            continue;
        }
        lines.push(href);
    }
    if title.is_empty() {
        return Err(format!(
            "详情页没有 <title>（页面 {} 字节）——可能站点改版/风控壳页",
            html.len()
        ));
    }
    Ok(DetailPage { title, status, lines })
}

fn binary_flag(value: Option<&serde_json::Value>) -> Option<bool> {
    match value? {
        serde_json::Value::Bool(flag) => Some(*flag),
        serde_json::Value::Number(n) if n.as_u64() == Some(0) => Some(false),
        serde_json::Value::Number(n) if n.as_u64() == Some(1) => Some(true),
        serde_json::Value::String(s) if s == "0" => Some(false),
        serde_json::Value::String(s) if s == "1" => Some(true),
        _ => None,
    }
}

/// Both direct streams and the observed player wrapper are accepted; a query
/// merely containing '.m3u8' never makes an HTML page a media stream.
fn media_target(raw: &str, host: &str) -> Result<(reqwest::Url, reqwest::Url), String> {
    let base = reqwest::Url::parse(&format!("{}/", host.trim_end_matches('/')))
        .map_err(|_| "88体育服务地址无效")?;
    let wrapper = base.join(&unescape(raw)).map_err(|_| "88体育线路地址无效")?;
    let valid = |url: &reqwest::Url| matches!(url.scheme(), "http" | "https")
        && url.host_str().is_some() && url.username().is_empty() && url.password().is_none();
    let media = |url: &reqwest::Url| {
        let path = url.path().to_ascii_lowercase();
        path.ends_with(".m3u8") || path.ends_with(".mp4")
    };
    if !valid(&wrapper) { return Err("88体育线路不是有效媒体地址".into()); }
    if media(&wrapper) { return Ok((wrapper, base)); }
    let target = wrapper.query_pairs().find(|(key, _)| key == "url")
        .and_then(|(_, value)| reqwest::Url::parse(&value).ok())
        .filter(|url| valid(url) && media(url))
        .ok_or("88体育线路不是媒体地址")?;
    Ok((target, wrapper))
}

fn parse_source_lines(text: &str, host: &str) -> Result<Vec<CspEpisode>, String> {
    let envelope: serde_json::Value = serde_json::from_str(text)
        .map_err(|_| "88体育线路接口返回了无效数据")?;
    let encoded = envelope.get("data").and_then(|v| v.as_str())
        .filter(|s| s.is_ascii() && s.len() > 8 && s.len() <= 2 * 1024 * 1024)
        .ok_or("88体育线路数据缺失")?;
    // The current page strips six prefix and two suffix characters before base64.
    let bytes = super::shared::b64_decode(&encoded[6..encoded.len()-2])
        .map_err(|_| "88体育线路编码无效")?;
    let payload: serde_json::Value = serde_json::from_slice(&bytes)
        .map_err(|_| "88体育线路内容无效")?;
    let links = payload.get("links").and_then(|v| v.as_array())
        .ok_or("88体育线路列表缺失")?;
    let requires_share = binary_flag(payload.get("shareStatus")) != Some(true)
        && binary_flag(payload.get("shareStatusCheck")) != Some(false);
    let mut episodes = Vec::new();
    let mut gated = 0;
    for link in links {
        if binary_flag(link.get("shareLock")) != Some(false) && requires_share {
            gated += 1;
            continue;
        }
        let Some(raw) = link.get("url").and_then(|v| v.as_str()) else { continue; };
        if media_target(raw, host).is_err() || episodes.iter().any(|e: &CspEpisode| e.id == raw) {
            continue;
        }
        let title = link.get("name").and_then(|v| v.as_str()).map(unescape)
            .filter(|s| !s.is_empty()).unwrap_or_else(|| format!("线路{}", episodes.len() + 1));
        episodes.push(CspEpisode { id: raw.to_string(), flag: title.clone(), title });
    }
    if episodes.is_empty() && gated > 0 {
        return Err("88体育该场线路需要在原站完成分享解锁，当前没有公开线路".into());
    }
    Ok(episodes)
}

pub struct Sports88 {
    client: super::http_context::CspHttpContext,
}

impl Sports88 {
    pub const CLASS: &'static str = "Sports88";

    pub fn new() -> Self {
        let client = super::http_context::CspHttpContext::new(|| reqwest::Client::builder()
            .user_agent(UA)
            .timeout(TIMEOUT)
            .no_proxy());
        Self { client }
    }

    async fn get_text(&self, url: &str) -> Result<String, String> {
        self.client.check_url(url)?;
        let mut resp = self
            .client
            .client()?
            .get(url)
            .header(
                reqwest::header::ACCEPT,
                "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            )
            .send()
            .await
            .map_err(|_| "88体育请求未完成，请稍后重试")?;
        let status = resp.status();
        if !status.is_success() {
            return Err(format!("88体育返回 HTTP {}", status.as_u16()));
        }
        let mut body = Vec::new();
        while let Some(chunk) = resp.chunk().await.map_err(|_| "88体育响应读取未完成")? {
            if body.len() + chunk.len() > 2 * 1024 * 1024 {
                return Err("88体育响应过大".into());
            }
            body.extend_from_slice(&chunk);
        }
        Ok(String::from_utf8_lossy(&body).into_owned())
    }
}

impl Default for Sports88 {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl CspSite for Sports88 {
    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy { self.client.set_discovery_proxy(proxy); }
        true
    }

    fn set_http_context(&self, proxy: Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.client.set_proxy(proxy, provider);
    }

    fn is_live(&self) -> bool { true }

    fn class(&self) -> &'static str {
        Self::CLASS
    }

    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let host = host_of(ext);
        let html = self.get_text(&format!("{host}/")).await?;
        let categories = parse_categories(&html);
        let items = parse_items(&html, "首页直播列表")?;
        Ok(CspHome { categories, items })
    }

    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let cate = tid.trim();
        if !cate.bytes().all(|b| b.is_ascii_digit()) {
            return Err("88体育分类编号无效".into());
        }
        let host = host_of(ext);
        let page = if page == 0 { 1 } else { page };
        if page > 1 {
            // DEX 的路径模板没有页码位；页面按日期分组，没有 page 参数
            return Err(format!("Sports88 不支持翻页（路径模板 `/match/%s/live` 无页码位，请求的是第 {page} 页）"));
        }
        let url = if cate.is_empty() {
            format!("{host}/")
        } else {
            format!("{host}/match/{cate}/live")
        };
        let html = self.get_text(&url).await?;
        let items = parse_items(&html, &format!("分类 {cate} 第 1 页"))?;
        let total = items.len() as u64;
        Ok(CspList { items, page: 1, page_count: Some(1), total: Some(total) })
    }

    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let _ = (kw, page, ext);
        Err("Sports88 不支持搜索（DEX 里 8 个方法没有 searchContent；站点也没有搜索入口）"
            .to_string())
    }

    fn supports_search(&self) -> bool {
        false
    }

    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        let mid = id.trim();
        if mid.is_empty() || !mid.bytes().all(|b| b.is_ascii_digit()) {
            return Err("88体育比赛编号无效".to_string());
        }
        let host = host_of(ext);
        let html = self.get_text(&format!("{host}/live/{mid}/play")).await?;
        let p = parse_detail_page(&html)?;
        let mut episodes: Vec<CspEpisode> = p
            .lines
            .iter()
            .filter(|href| media_target(href, &host).is_ok())
            .enumerate()
            .map(|(i, href)| CspEpisode {
                id: href.clone(),
                title: format!("线路{}", i + 1),
                flag: "直播".to_string(),
            })
            .collect();
        if episodes.is_empty() {
            let text = self.get_text(&format!("{host}/live/{mid}/source")).await?;
            episodes = parse_source_lines(&text, &host)?;
        }
        if episodes.is_empty() {
            return Err(format!("「{}」当前没有可播线路（{}）", p.title,
                p.status.as_deref().unwrap_or(NOT_STARTED)));
        }
        Ok(CspDetail {
            id: mid.to_string(),
            title: p.title,
            cover: None,
            description: p.status,
            episodes,
        })
    }

    async fn play(&self, flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        let host = host_of(ext);
        let (url, referer) = media_target(id.trim(), &host)?;
        self.client.check_url(url.as_str())?;
        Ok(vec![CspPlay {
            url: url.to_string(),
            headers: vec![("Referer".to_string(), referer.to_string()), ("User-Agent".into(), UA.into())],
            label: Some(if flag.trim().is_empty() { "直播".to_string() } else { flag.to_string() }),
        }])
    }
}

crate::csp::register_site!(Sports88);

#[cfg(test)]
mod tests {
    use super::*;

    /// 真实首页片段（2026-10-28 00:0x 直连抓的：live 导航两项 + 两场比赛，
    /// 其中第二场是"直播中"；换行与属性顺序**原样**）
    const REAL_HOME: &str = r#"<ul class="category-nav nav nav-pills nav-stacked live-nav-pills">
    <li class="active">
        <a class="all" href="/">全部直播</a>
    </li>
    <li class="">
        <a style="padding: 0 15px;" href='/match/1/live'>
            <img class="lazyload" src="/static/img/default.png" alt="NBA"
                 referrerPolicy="no-referrer" width="45px"
                 data-src="https://mat1.gtimg.com/sports/sportapp/liansai_logo/NBA.png">NBA
        </a>
    </li>
</ul>
<ul class="list-group">
    <li class="list-group-item live-list-group-time">
        <span class="date"></span>
        2026-10-28
    </li>
    <li class="list-group-item group-game-item">
        <div style="padding:0 17px" class="row">
            <div class="row d-none d-lg-flex">
                <div class="col-md-1 category-game-time">00:00
                </div>
                <div class="col-md-3">
                    <div class=""><span class="game-type">亚冠联2</span></div>
                </div>
                <div class="col-md-4 text-right">
                    <span class="team-name" title="锡卜">锡卜</span>
                </div>
                <div class="col-md-1 text-center">VS</div>
                <div class="col-md-3 text-left">
                    <span class="team-name" title="东孟加拉">东孟加拉</span>
                </div>
                <div data-id="130322" class="col-md-3 pay-btn text-right">
                    <a class="btn btn-default btn-disabled " href='/live/130322/play' role="button">暂无</a>
                </div>
            </div>
        </div>
    </li>
    <li class="list-group-item group-game-item">
        <div style="padding:0 17px" class="row">
            <div class="row d-none d-lg-flex">
                <div class="col-md-1 category-game-time">23:30
                </div>
                <div class="col-md-3"><div class=""><span class="game-type">伊朗超</span></div></div>
                <div class="col-md-4 text-right"><span class="team-name" title="德黑兰独立">德黑兰独立</span></div>
                <div class="col-md-1 text-center">VS</div>
                <div class="col-md-3 text-left"><span class="team-name" title="塞帕汉">塞帕汉</span></div>
                <div data-id="130323" class="col-md-3 pay-btn text-right">
                    <a target="_blank" class="btn btn-primary" href='/live/130323/play' role="button">直播中<i class="glyphicon glyphicon-play"></i></a>
                </div>
            </div>
        </div>
    </li>
</ul>"#;

    /// 真实详情页（直播中的那场）里的 `<title>` 与 `#livePlaySource`（**空的**，这是关键证据）
    const REAL_DETAIL: &str = r#"<!DOCTYPE html>
<html><head>
    <title>锡卜 vs 东孟加拉_视频直播_亚冠直播</title>
</head><body>
    <div class="game-videos-btn-container">
        <div>
            <div id="livePlaySource" class="list-group" role="group" aria-label="...">
            </div>
        </div>
    </div>
    <input type="hidden" id="gameId" value="130322">
</body></html>"#;

    #[test]
    fn class_name_is_exact() {
        assert_eq!(Sports88::CLASS, "Sports88");
    }

    #[test]
    fn registered_as_live_only() {
        assert!(crate::csp::is_implemented("csp_Sports88"));
        let site = Sports88::new();
        assert!(site.is_live());
        assert!(!site.supports_search());
        assert!(site.discovery_proxy(None));
    }

    #[test]
    fn home_fragment_parses_real_response() {
        let cats = parse_categories(REAL_HOME);
        assert_eq!(cats[0].name, "全部直播");
        assert!(cats.iter().any(|c| c.id == "1" && c.name == "NBA"), "live 导航要解析出联赛");

        let items = parse_items(REAL_HOME, "test").expect("真实片段必须能解析");
        assert_eq!(items.len(), 2, "日期分隔行不算条目");
        assert_eq!(items[0].id, "130322");
        assert_eq!(items[0].title, "锡卜 vs 东孟加拉");
        assert!(items[0].subtitle.as_deref().unwrap_or("").contains("00:00"));
        assert!(items[0].subtitle.as_deref().unwrap_or("").contains("亚冠联2"));
        assert!(items[1].subtitle.as_deref().unwrap_or("").contains("直播中"), "{:?}", items[1].subtitle);
    }

    /// ★ 空结果必须 Err（诚实契约第 1 条）
    #[test]
    fn shell_page_is_an_error_not_an_empty_list() {
        let shell = "<html><body><ul class=\"list-group\"><li class=\"list-group-item live-list-group-time\">2026-10-28</li></ul>风控</body></html>";
        let e = parse_items(shell, "分类 1 第 1 页").expect_err("★ 0 场必须 Err");
        assert!(e.contains("风控壳页"), "{e}");
        assert!(parse_items(REAL_HOME, "ok").is_ok(), "反面：真片段不许被判空");
    }

    /// ★ 详情页的现实：标题拿得到、线路**没有**（这就是判据③不成立的原样证据）
    #[test]
    fn detail_page_has_title_but_no_lines() {
        let p = parse_detail_page(REAL_DETAIL).expect("真实详情必须能解析出标题");
        assert!(p.title.starts_with("锡卜 vs 东孟加拉"), "{}", p.title);
        assert!(p.lines.is_empty(), "★ 当前站点详情页没有 .btn.btn-primary（线路由混淆 JS 渲染）");
        // 反面：放一个旧版形态进去，解析器要认（证明"线路 0 条"不是我正则写错导致的恒空）
        let old = REAL_DETAIL.replace(
            r#"<div id="livePlaySource" class="list-group" role="group" aria-label="...">
            </div>"#,
            r#"<a class="btn btn-primary" href="https://live.example/x.m3u8">线路1</a>"#,
        );
        let p2 = parse_detail_page(&old).expect("旧版形态要能解析");
        assert_eq!(p2.lines, vec!["https://live.example/x.m3u8".to_string()]);
    }

    #[test]
    fn play_refuses_a_page_url_instead_of_pretending() {
        let s = Sports88::new();
        let rt = tokio::runtime::Runtime::new().unwrap();
        let e = rt
            .block_on(s.play("直播", "/live/130322/play", ""))
            .expect_err("★ 页面 URL 必须 Err（假通）");
        assert!(e.contains("不是媒体地址"), "{e}");
        // 真流地址则放行
        let ok = rt.block_on(s.play("直播", "https://cdn.example/a.m3u8", "")).expect("m3u8 要放行");
        assert_eq!(ok[0].url, "https://cdn.example/a.m3u8");
        assert!(ok[0].headers.iter().any(|(k, _)| k == "Referer"));
    }

    fn source_payload(value: serde_json::Value) -> String {
        serde_json::json!({"data":format!("abcdef{}ZZ",
            super::super::shared::b64_encode(value.to_string().as_bytes()))}).to_string()
    }

    #[test]
    fn source_decoding_keeps_names_and_excludes_locked_lines() {
        let line = |name: &str, locked: serde_json::Value| serde_json::json!({
            "name":name,"shareLock":locked,
            "url":format!("https://player.invalid/m3u8.html?url=https%3A%2F%2Fcdn.invalid%2F{name}.m3u8%3Fsig%3DAbC")
        });
        let text = source_payload(serde_json::json!({"shareStatus":0,"shareStatusCheck":1,
            "links":[line("open", 0.into()), line("locked",1.into()),line("unknown",serde_json::Value::Null)]}));
        let episodes = parse_source_lines(&text, DEFAULT_HOST).unwrap();
        assert_eq!(episodes.len(),1);
        assert_eq!(episodes[0].title, "open");
        assert_eq!(episodes[0].flag, "open");
        let (url, referer) = media_target(&episodes[0].id, DEFAULT_HOST).unwrap();
        assert_eq!(url.as_str(), "https://cdn.invalid/open.m3u8?sig=AbC");
        assert_eq!(referer.host_str(), Some("player.invalid"));
        let locked = source_payload(serde_json::json!({"shareStatus":0,"shareStatusCheck":1,
            "links":[line("locked",true.into())]}));
        assert!(parse_source_lines(&locked, DEFAULT_HOST).unwrap_err().contains("分享解锁"));
        let permitted = source_payload(serde_json::json!({"shareStatus":0,"shareStatusCheck":0,
            "links":[line("public",1.into())]}));
        assert_eq!(parse_source_lines(&permitted, DEFAULT_HOST).unwrap().len(),1);
    }

    #[test]
    fn malformed_sources_and_disguised_pages_are_rejected() {
        for text in ["<html>error</html>", r#"{"data":"短"}"#, r#"{"data":"abcdef!!!ZZ"}"#] {
            assert!(parse_source_lines(text, DEFAULT_HOST).is_err());
        }
        for raw in ["https://player.invalid/watch?x=a.m3u8",
            "https://player.invalid/watch?url=file%3A%2F%2F%2Fmovie.mp4",
            "https://user:secret@cdn.invalid/a.m3u8", "javascript:evil.m3u8"] {
            assert!(media_target(raw, DEFAULT_HOST).is_err());
        }
        assert!(parse_source_lines(&source_payload(serde_json::json!({"links":[]})), DEFAULT_HOST).unwrap().is_empty());
    }

    #[tokio::test]
    async fn current_detail_endpoint_resolves_through_the_configured_proxy() {
        use axum::response::IntoResponse;
        let proxy = super::super::http_context::test_support::serve(|request| {
            assert_eq!(request.method, reqwest::Method::GET);
            match request.uri.path() {
                "/live/42/play" => REAL_DETAIL.to_string().into_response(),
                "/live/42/source" => source_payload(serde_json::json!({"shareStatus":0,"shareStatusCheck":0,
                    "links":[{"name":"Q1","shareLock":0,"url":"https://player.invalid/m3u8.html?url=https%3A%2F%2Fcdn.invalid%2F42.m3u8"}]})).into_response(),
                _ => panic!("unexpected endpoint"),
            }
        }).await;
        let site = Sports88::new();
        site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
        assert!(site.detail("../42", "http://sports.invalid").await.is_err());
        assert!(proxy.hits.lock().unwrap().is_empty());
        let detail = site.detail("42", "http://sports.invalid").await.unwrap();
        assert_eq!(detail.episodes.len(),1);
        let line = &detail.episodes[0];
        let streams = site.play(&line.flag, &line.id, "http://sports.invalid").await.unwrap();
        assert_eq!(streams[0].url,"https://cdn.invalid/42.m3u8");
        assert_eq!(streams[0].label.as_deref(),Some("Q1"));
        assert_eq!(proxy.hits.lock().unwrap().len(),2);
        drop(proxy);
        assert!(site.detail("42", "http://sports.invalid").await.is_err());
    }

    /// ★ 真网络（默认 ignore）：读数只作取证，不影响"不注册"的结论
    #[tokio::test]
    #[ignore = "真网络：直连 www.88kanqiu.la（不走系统代理），人工触发"]
    async fn live_home_list_and_detail_evidence() {
        let s = Sports88::new();
        let home = s.home("").await.expect("★ live: home 必须取到条目（首页是服务端渲染的）");
        println!(
            "LIVE Sports88 home cats={} items={} first={}",
            home.categories.len(),
            home.items.len(),
            home.items[0].title
        );
        let list = s.list("1", 1, "").await.expect("★ live: NBA 分类页");
        println!("LIVE Sports88 list cat=1 n={} first={}", list.items.len(), list.items[0].title);
        let d = s.detail(&home.items[0].id, "").await;
        match d {
            Ok(d) => println!("LIVE Sports88 detail title={} eps={}", d.title, d.episodes.len()),
            Err(e) => println!("LIVE Sports88 detail Err(如实): {e}"),
        }
    }
}

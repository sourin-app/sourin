// ═══════════════════════════════════════════════════════════════════════
//  csp_FirstAid —— 纯 HTML 抓取源（第19项第 5 个实现类，第 1 个"骨架复用"验证）
// ═══════════════════════════════════════════════════════════════════════
//
// # 取证来源（DEX 指令级：`.probe/final-plan-audit/firstaid.log`）
//
// `Lcom/github/catvod/spider/FirstAid;`（class_def #219，7 个方法）的 const-string 逐条：
// ```text
// <init>            "https://m.youlai.cn"
// a                 "User-Agent" + Chrome/151
// homeContent       "jijiu|0" … "jijiu|7"
//                   急救技能 / 家庭生活 / 急危重症 / 常见损伤 / 动物致伤 / 海洋急救 / 中毒急救 / 意外事故
// categoryContent   "\\|"  "cateId"  "/%s"
//                   .list-br3   .jj-title-li   a[href]   .block100 img[src]   "form"
// detailContent     .video-title.h1-title  .video-cover.list-flex-in img[src]
//                   span.doc-name  .img-text-con
//                   ★ "#video source"[src]   ← 直链 m3u8 就在这里
//                   "#video"[src]            ← 兜底
// playerContent     **无任何 const-string** ⇒ 直接把详情拿到的 m3u8 返回（零解析）
// searchContent     "https://m.youlai.cn/cse/search?q="
//                   .search-video-li.list-br2  a[href]  h5.line-clamp1  dt.logo-bg img[src]
// ```
// ⇒ 无加密、无签名、无登录、无状态。这是**最适合照抄 `pan_web_share` 骨架**的一类。
//
// # 与 `pan_web_share` 的复用（不复制粘贴）
// ```text
// · 站点列表解析：直接调 `PanWebShare::sites_of(ext)`（同一套 ext 形态：{"site":[…]}
//   或字符串里带 http 地址）
// · 失败汇总：直接调 `pan_web_share::summarize_failures`（前 5 条 + 其余计数）
// ```
// 复用的原因不是省代码，而是**同一条纪律只能有一个实现**（本仓铁律），
// 否则"两个 HTML 源的失败文案/镜像策略"迟早漂成两套。
//
// # 历史状态（2026-10-26）：**已实现但未注册（未通电）**
// ```text
// 真网络实测（.probe/firstaid-live4.log）：
//   home   ✅ 8 分类 / 60 条目（首条"人工呼吸"）
//   list   ✅ 60 条
//   play   ✅ 1 条真 mp4（vod.youlai.cn/….mp4）
//   detail ❌ 标题解析命中页面 <style> 里的 CSS 文本（得到 "titleTop) {"）
//          ⇒ 必须先剥 <style>/<script> 再取文本；四段未全通
// 因此按"未通过真网络验证的类不许注册"的规矩：**mod.rs 里已注释掉注册**。
// 修好标题解析后恢复那三行即可通电（其余三段无需改动）。
// 路径形态已校正：DEX 的 `/%s` 只吃前半段 ⇒ `jijiu|0` → `/jijiu`（实测 200）；
// `/jijiu/0`、`/jijiu/0/`、`/jijiu/0.html` 全 404。
// ```

// 2026-12-05: the catalogue is available again. Category anchors, local
// pagination and the current search/detail templates are handled below.

// # 空即 Err（与 App99 / PanWebShare 同一条）
// ```text
// 列表解析出 0 条 ⇒ Err（"页面能打开但没解析出条目"）
// 详情缺标题 ⇒ Err；详情缺 m3u8 ⇒ Err（正文里说清是"没取到直链"还是"页面结构变了"）
// ```
// 站点 200 但模板改版时，**不能**返回 Ok(空) —— 那会让用户看到"这个源没内容"。

use async_trait::async_trait;
use regex::Regex;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use super::pan_web_share::{summarize_failures, PanWebShare};
use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

/// 兜底站点（DEX 的 `<init>` 常量；ext 没给 site 时用它）
const DEFAULT_BASE: &str = "https://m.youlai.cn";

const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
                  (KHTML, like Gecko) Chrome/151.0.0.0 Safari/537.36";

/// 单次抓取预算（8s；HTML 页没必要等 20s，慢站会拖垮"点一下等很久"）
const GET_TIMEOUT: Duration = Duration::from_secs(8);
/// 一次调用里最多试几个镜像
const MAX_MIRRORS: usize = 3;
const PAGE_SIZE: usize = 20;

/// 分类表（DEX 的 homeContent 里**写死**的 8 个）
///
/// ★ 为什么写死而不是抓导航：DEX 就是写死的（`jijiu|0`…`jijiu|7` + 8 个中文名）。
///   抓导航会得到"站点今天想给你看的分类"，与 TVBox 原版行为不同 —— 我们跟着原版。
pub const CATEGORIES: &[(&str, &str)] = &[
    ("jijiu|0", "急救技能"),
    ("jijiu|1", "家庭生活"),
    ("jijiu|2", "急危重症"),
    ("jijiu|3", "常见损伤"),
    ("jijiu|4", "动物致伤"),
    ("jijiu|5", "海洋急救"),
    ("jijiu|6", "中毒急救"),
    ("jijiu|7", "意外事故"),
];

pub struct FirstAid {
    client: super::http_context::CspHttpContext,
}

impl FirstAid {
    pub const CLASS: &'static str = "FirstAid";

    pub fn new() -> Self {
        let client = super::http_context::CspHttpContext::new(|| {
            reqwest::Client::builder()
                .user_agent(UA)
                .timeout(GET_TIMEOUT)
                .no_proxy()
        });
        Self { client }
    }

    /// 站点列表：优先 ext.site，取不到用 DEX 里的默认站点
    pub fn sites_of(ext: &str) -> Vec<String> {
        let mut s = PanWebShare::sites_of(ext);
        if s.is_empty() {
            s.push(DEFAULT_BASE.to_string());
        }
        s
    }

    async fn get_html(&self, url: &str) -> Result<String, String> {
        let mut resp = self
            .client
            .client()?
            .get(url)
            .header(reqwest::header::ACCEPT, "text/html,application/xhtml+xml")
            .send()
            .await
            .map_err(|_| "急救源请求未完成，请检查连接或代理".to_string())?;
        let status = resp.status();
        if !status.is_success() {
            return Err(format!("急救源返回 HTTP {}", status.as_u16()));
        }
        let mut bytes = Vec::new();
        while let Some(chunk) = resp.chunk().await.map_err(|_| "急救源页面接收未完成")? {
            if bytes.len() + chunk.len() > 2 * 1024 * 1024 {
                return Err("急救源页面超过读取上限".into());
            }
            bytes.extend_from_slice(&chunk);
        }
        String::from_utf8(bytes).map_err(|_| "急救源页面编码无效".into())
    }

    /// 依次试镜像（最多 MAX_MIRRORS 个），全失败时用统一的失败汇总
    async fn fetch_first(&self, sites: &[String], path: &str) -> Result<String, String> {
        let mut failures: Vec<String> = Vec::new();
        let n = sites.len().min(MAX_MIRRORS);
        for base in sites.iter().take(n) {
            let base = reqwest::Url::parse(base).map_err(|_| "急救源站点地址无效")?;
            if !matches!(base.scheme(), "http" | "https")
                || base.host_str().is_none()
                || !base.username().is_empty()
                || base.password().is_some()
            {
                return Err("急救源站点地址无效".into());
            }
            let url = base.join(path).map_err(|_| "急救源页面地址无效")?;
            if url.origin() != base.origin() {
                return Err("急救源页面超出站点范围".into());
            }
            match self.get_html(url.as_str()).await {
                Ok(html) => return Ok(html),
                Err(e) => failures.push(e),
            }
        }
        Err(summarize_failures(&failures, n))
    }
}

impl Default for FirstAid {
    fn default() -> Self {
        Self::new()
    }
}

// ═══════════════════════════════════════════════════════════════════════
//  HTML 解析（选择器取自 DEX，见文件头）
// ═══════════════════════════════════════════════════════════════════════

/// 分类页路径
///
/// # 实测校正（2026-10-26）
/// DEX 里是 `cateId` 按 `\|` 拆开 + `String.format("/%s", …)`；**只把前半段拼进路径**：
/// ```text
/// /jijiu             → HTTP 200，8 个 `jj-title-li` 段落、159 条 `list-br3` 条目   ✅
/// /jijiu/0           → HTTP 404                                                   ❌
/// /jijiu|0           → HTTP 404                                                   ❌
/// ```
/// ⇒ `jijiu|0` → `/jijiu`；后半段（0…7）是**子分类序号**，原版也没拼进路径（这里同样不用）。
pub fn path_of_cate(cate_id: &str) -> Option<String> {
    CATEGORIES
        .iter()
        .any(|(id, _)| *id == cate_id)
        .then(|| "/jijiu".into())
}

/// 搜索路径（DEX 里的完整 URL 前缀，这里只取 path+query 以便换镜像）
pub fn search_path(kw: &str) -> String {
    format!("/cse/search?q={}", urlencoding::encode(kw))
}

fn has_class(tag: &str, name: &str) -> bool {
    super::sao_huo::attr_of(tag, "class")
        .is_some_and(|classes| classes.split_whitespace().any(|class| class == name))
}

fn page_of(items: Vec<CspItem>, page: u32) -> CspList {
    let total = items.len();
    let page = page.max(1);
    CspList {
        items: items
            .into_iter()
            .skip((page as usize - 1).saturating_mul(PAGE_SIZE))
            .take(PAGE_SIZE)
            .collect(),
        page,
        page_count: Some(total.div_ceil(PAGE_SIZE).max(1) as u32),
        total: Some(total as u64),
    }
}

fn article_id(tag: &str) -> Option<String> {
    let href = crate::tvbox::decode_entities(&super::sao_huo::attr_of(tag, "href")?);
    (href.starts_with("/jijiu/article/") || href.starts_with("/video/article/")).then_some(href)
}

fn category_html<'a>(html: &'a str, tid: &str) -> Result<&'a str, String> {
    let index = CATEGORIES
        .iter()
        .position(|(id, _)| *id == tid)
        .ok_or("急救源分类不存在")?;
    static DIVS: OnceLock<Regex> = OnceLock::new();
    let divs = DIVS.get_or_init(|| Regex::new(r"(?is)<div\b[^>]*>").unwrap());
    let anchors: Vec<_> = divs
        .find_iter(html)
        .filter_map(|tag| {
            let id = super::sao_huo::attr_of(tag.as_str(), "id")?;
            let number = id.strip_prefix("b-")?.parse::<usize>().ok()?;
            Some((number, tag.start()))
        })
        .collect();
    let start = anchors
        .iter()
        .position(|(number, _)| *number == index + 1)
        .ok_or("急救源分类结构已变化，未找到分类内容")?;
    let end = anchors
        .get(start + 1)
        .map(|(_, offset)| *offset)
        .unwrap_or(html.len());
    Ok(&html[anchors[start].1..end])
}

/// 列表页解析：真实结构是 `li.list-br3 > a[href] > div.line-clamp1`
///
/// 实测 markup（2026-10-26）：
/// ```html
/// <li class="list-br3"><a href="/jijiu/article/944A17mma.html">
///     <div class="line-clamp1">人工呼吸</div></a></li>
/// ```
/// ⚠️ 我一开始把 `.jj-title-li` 当条目锚点 —— 那是**分节标题**（"心肺复苏"），
///    条目在它下面的 `<ul>` 里。这条错判是靠"两条被并成一条"的断言抓出来的。
/// `.jj-title-li` 现在是**分节**信息（可用于副标题），不参与条目识别。
pub fn list_from_html(html: &str, page: u32, path: &str) -> Result<CspList, String> {
    let html = super::sao_huo::strip_script_style(html);
    static ITEMS: OnceLock<Regex> = OnceLock::new();
    static LINKS: OnceLock<Regex> = OnceLock::new();
    static TITLES: OnceLock<Regex> = OnceLock::new();
    let entries = ITEMS.get_or_init(|| Regex::new(r"(?is)<li\b([^>]*)>(.*?)</li\s*>").unwrap());
    let links = LINKS.get_or_init(|| Regex::new(r"(?is)<a\b[^>]*>").unwrap());
    let titles = TITLES.get_or_init(|| Regex::new(r"(?is)<div\b([^>]*)>(.*?)</div\s*>").unwrap());
    let mut items: Vec<CspItem> = Vec::new();
    for entry in entries.captures_iter(&html) {
        if !has_class(&entry[1], "list-br3") {
            continue;
        }
        let Some(id) = links
            .find_iter(&entry[2])
            .find_map(|tag| article_id(tag.as_str()))
        else {
            continue;
        };
        let title = titles
            .captures_iter(&entry[2])
            .find(|tag| has_class(&tag[1], "line-clamp1"))
            .map(|tag| super::libvio::strip_tags(&tag[2]))
            .unwrap_or_default();
        if title.is_empty() || items.iter().any(|item| item.id == id) {
            continue;
        }
        items.push(CspItem {
            id,
            title,
            cover: None,
            subtitle: None,
        });
    }
    if items.is_empty() {
        return Err(format!(
            "{path} 页面能打开但没解析出任何条目（站点模板可能已改版，或被风控页替换）"
        ));
    }
    Ok(page_of(items, page))
}

pub fn search_from_html(html: &str, page: u32) -> Result<CspList, String> {
    let html = super::sao_huo::strip_script_style(html);
    static CARDS: OnceLock<Regex> = OnceLock::new();
    static LINKS: OnceLock<Regex> = OnceLock::new();
    static TITLES: OnceLock<Regex> = OnceLock::new();
    static IMAGES: OnceLock<Regex> = OnceLock::new();
    let cards = CARDS.get_or_init(|| Regex::new(r"(?is)<div\b[^>]*>").unwrap());
    let links = LINKS.get_or_init(|| Regex::new(r"(?is)<a\b([^>]*)>(.*?)</a\s*>").unwrap());
    let titles = TITLES.get_or_init(|| Regex::new(r"(?is)<h5\b([^>]*)>(.*?)</h5\s*>").unwrap());
    let images = IMAGES.get_or_init(|| Regex::new(r"(?is)<img\b[^>]*>").unwrap());
    let mut items: Vec<CspItem> = Vec::new();
    for card in cards
        .find_iter(&html)
        .filter(|tag| has_class(tag.as_str(), "search-video-li"))
    {
        let Some(link) = links.captures(&html[card.end()..]) else {
            continue;
        };
        let Some(id) = article_id(&link[1]) else {
            continue;
        };
        let title = titles
            .captures_iter(&link[2])
            .find(|tag| has_class(&tag[1], "line-clamp1"))
            .map(|tag| super::libvio::strip_tags(&tag[2]))
            .unwrap_or_default();
        if title.is_empty() || items.iter().any(|item| item.id == id) {
            continue;
        }
        let cover = images.find_iter(&link[2]).find_map(|tag| {
            let raw = crate::tvbox::decode_entities(&super::sao_huo::attr_of(tag.as_str(), "src")?);
            let raw = if raw.starts_with("//") {
                format!("https:{raw}")
            } else {
                raw
            };
            crate::tvbox::starts_http(&raw).then_some(raw)
        });
        items.push(CspItem {
            id,
            title,
            cover,
            subtitle: None,
        });
    }
    if items.is_empty() && !html.contains("暂无") && !html.contains("没有找到") {
        return Err("急救源搜索页没有可识别视频，页面结构可能已变化".into());
    }
    Ok(page_of(items, page))
}

/// 详情：标题（h1-title）/ 封面（video 的 poster 或列表封面）/ **直链**
///
/// # 实测 markup（2026-10-26，/jijiu/article/944A17mma.html）
/// ```html
/// <h1 class="video-title h1-title">人工呼吸法</h1>
/// <video id="video" poster="https://file.youlai.cn/…jpeg" … controls>
///   <source src="https://vod.youlai.cn/…/sd.mp4" type="video/mp4">
/// </video>
/// ```
/// ⚠️ 两个实测结论与 DEX 字面不同：
/// ```text
/// ① 真站点给的是 **mp4**（`vod.youlai.cn/….mp4`），不是 m3u8 ⇒ play 必须两种都收
/// ② `.img-text-con` 在真页面里命中 `<style>` 里的 CSS 文本（不是简介）
///    ⇒ 我们不拿它当简介（宁可不给简介，也不把 CSS 当文案）
/// ```
pub fn detail_from_html(html: &str, id: &str) -> Result<CspDetail, String> {
    let body = super::sao_huo::strip_script_style(html);
    static HEADINGS: OnceLock<Regex> = OnceLock::new();
    let headings =
        HEADINGS.get_or_init(|| Regex::new(r"(?is)<h[1-6]\b([^>]*)>(.*?)</h[1-6]\s*>").unwrap());
    let title = headings
        .captures_iter(&body)
        .find_map(|heading| {
            let classes = super::sao_huo::attr_of(&heading[1], "class")?;
            if !classes
                .split_whitespace()
                .any(|name| matches!(name, "h1-title" | "video-title"))
            {
                return None;
            }
            let text = super::libvio::strip_tags(&heading[2]);
            (!text.is_empty()).then_some(text)
        })
        .or_else(|| {
            // Current video pages use a generated CSS class; accept one real h1
            // only when the same page contains the primary video element.
            video_element(&body)?;
            let mut titles = headings.captures_iter(&body).filter(|tag| {
                tag[0]
                    .get(..3)
                    .is_some_and(|prefix| prefix.eq_ignore_ascii_case("<h1"))
            });
            let title = super::libvio::strip_tags(&titles.next()?[2]);
            (!title.is_empty() && titles.next().is_none()).then_some(title)
        })
        .ok_or_else(|| "详情页没解析出标题（模板可能改版）".to_string())?;

    let cover = video_element(&body)
        .and_then(|video| super::sao_huo::attr_of(&video[1], "poster"))
        .map(|url| crate::tvbox::decode_entities(&url))
        .filter(|url| crate::tvbox::starts_http(url));

    let src = find_video_source(html).ok_or_else(|| {
        format!("详情页没找到直链（#video source / #video 两级都没命中；id={id}）")
    })?;

    Ok(CspDetail {
        id: id.to_string(),
        title,
        cover,
        description: None,
        episodes: vec![CspEpisode {
            id: src,
            title: "正片".to_string(),
            flag: "默认".to_string(),
        }],
    })
}

/// 从 HTML 里取视频直链
///
/// 两级选择器（DEX 就是这两级）：
/// ```text
/// ① <video id="video" …><source src="…m3u8" …></video>
/// ② <video id="video" src="…m3u8" …>
/// ```
pub fn find_video_source(html: &str) -> Option<String> {
    let body = super::sao_huo::strip_script_style(html);
    let video = video_element(&body)?;
    static SOURCES: OnceLock<Regex> = OnceLock::new();
    let sources = SOURCES.get_or_init(|| Regex::new(r"(?is)<source\b[^>]*>").unwrap());
    let http_src = |tag: &str| {
        let url = crate::tvbox::decode_entities(&super::sao_huo::attr_of(tag, "src")?);
        crate::tvbox::starts_http(&url).then_some(url)
    };
    sources
        .find_iter(&video[2])
        .find_map(|tag| http_src(tag.as_str()))
        .or_else(|| http_src(&video[1]))
}

fn video_element(html: &str) -> Option<regex::Captures<'_>> {
    static VIDEOS: OnceLock<Regex> = OnceLock::new();
    let videos =
        VIDEOS.get_or_init(|| Regex::new(r"(?is)<video\b([^>]*)>(.*?)</video\s*>").unwrap());
    videos
        .captures_iter(html)
        .find(|video| super::sao_huo::attr_of(&video[1], "id").as_deref() == Some("video"))
}

// ═══════════════════════════════════════════════════════════════════════
//  CspSite
// ═══════════════════════════════════════════════════════════════════════

#[async_trait]
impl CspSite for FirstAid {
    fn class(&self) -> &'static str {
        Self::CLASS
    }

    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy {
            self.client.set_discovery_proxy(proxy);
        }
        true
    }

    fn set_http_context(&self, proxy: Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.client.set_proxy(proxy, provider);
    }

    /// 首页：分类写死 8 个（DEX 行为），首屏条目真抓第一个分类
    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let sites = Self::sites_of(ext);
        let categories: Vec<CspCategory> = CATEGORIES
            .iter()
            .map(|(id, name)| CspCategory {
                id: (*id).to_string(),
                name: (*name).to_string(),
            })
            .collect();
        let path = path_of_cate(&categories[0].id)
            .ok_or_else(|| "内置分类表里的 id 形态不对（应有 '|'）".to_string())?;
        let html = self.fetch_first(&sites, &path).await?;
        let first = list_from_html(category_html(&html, &categories[0].id)?, 1, &path)?;
        Ok(CspHome {
            categories,
            items: first.items,
        })
    }

    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let path = path_of_cate(tid)
            .ok_or_else(|| format!("分类 id 形态不对（应为 '名字|序号'）：{tid}"))?;
        let sites = Self::sites_of(ext);
        let html = self.fetch_first(&sites, &path).await?;
        list_from_html(category_html(&html, tid)?, page, &path)
    }

    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        let id = id.trim();
        if !(id.starts_with("/jijiu/article/") || id.starts_with("/video/article/")) {
            return Err("急救源条目地址无效".to_string());
        }
        let sites = Self::sites_of(ext);
        let html = self.fetch_first(&sites, id).await?;
        detail_from_html(&html, id)
    }

    fn supports_search(&self) -> bool {
        true
    }

    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        if kw.trim().is_empty() {
            return Err("搜索词为空".into());
        }
        let html = self
            .fetch_first(&Self::sites_of(ext), &search_path(kw.trim()))
            .await?;
        search_from_html(&html, page)
    }

    async fn play(&self, _flag: &str, id: &str, _ext: &str) -> Result<Vec<CspPlay>, String> {
        let url = id.trim();
        if !crate::tvbox::starts_http(url) {
            return Err(format!("播放 id 不是 http 地址：{url}"));
        }
        let parsed = reqwest::Url::parse(url).map_err(|_| "急救源媒体地址无效")?;
        let path = parsed.path().to_ascii_lowercase();
        if !matches!(parsed.scheme(), "http" | "https")
            || parsed.host_str().is_none()
            || !parsed.username().is_empty()
            || parsed.password().is_some()
            || (!path.ends_with(".m3u8") && !path.ends_with(".mp4"))
        {
            return Err(format!(
                "这条不是可直接播放的媒体地址（详情页可能给了网页地址）：{url}"
            ));
        }
        Ok(vec![CspPlay {
            url: url.to_string(),
            headers: vec![("User-Agent".to_string(), UA.to_string())],
            label: Some("直链".to_string()),
        }])
    }
}

crate::csp::register_site!(FirstAid);

// ═══════════════════════════════════════════════════════════════════════
//  测试
// ═══════════════════════════════════════════════════════════════════════

#[cfg(test)]
mod tests {
    use super::*;

    // 真实结构（取自 2026-10-26 抓到的 /jijiu 页面）：
    // <li class="list-br3"><a href="/jijiu/article/…html"><div class="line-clamp1">标题</div></a></li>
    const LIST_HTML: &str = r#"
      <div class="jj-title-li"><dl><dt><h5>心肺复苏</h5></dt></dl></div>
      <ul class="list-flex-br">
        <li class="list-br3"><a href="/jijiu/article/944A17mma.html">
            <div class="line-clamp1">人工呼吸</div></a></li>
        <li class="list-br3"><a href="/jijiu/article/A330E95l.html">
            <div class="line-clamp1">婴儿心脏骤停</div></a></li>
      </ul>"#;

    const DETAIL_HTML: &str = r#"
      <h1 class="video-title h1-title">人工呼吸法</h1>
      <video id="video" poster="https://file.example/poster.jpeg" width="100%" controls>
        <source src="https://vod.example/abc/sd.mp4" type="video/mp4">
      </video>"#;

    #[test]
    fn categories_match_dex_table() {
        assert_eq!(CATEGORIES.len(), 8, "DEX 里就是 8 个");
        assert_eq!(CATEGORIES[0], ("jijiu|0", "急救技能"));
        assert_eq!(CATEGORIES[7], ("jijiu|7", "意外事故"));
    }

    #[test]
    fn path_of_cate_splits_on_pipe() {
        // 实测：/jijiu 200、/jijiu/0 404 ⇒ **只拼前半段**
        assert_eq!(path_of_cate("jijiu|0").as_deref(), Some("/jijiu"));
        assert_eq!(path_of_cate("jijiu|7").as_deref(), Some("/jijiu"));
        assert!(path_of_cate("a|7").is_none());
        assert!(path_of_cate("jijiu|8").is_none());
        assert!(path_of_cate("jijiu").is_none(), "没有 | 必须 None（不猜）");
        assert!(path_of_cate("jijiu|").is_none());
    }

    #[test]
    fn sites_fall_back_to_default() {
        assert_eq!(FirstAid::sites_of(""), vec![DEFAULT_BASE.to_string()]);
        assert_eq!(
            FirstAid::sites_of(r#"{"site":["https://x.example"]}"#),
            vec!["https://x.example".to_string()]
        );
    }

    #[test]
    fn list_parses_items_and_errs_when_empty() {
        let l = list_from_html(LIST_HTML, 1, "/jijiu/0").expect("正常页应解析成功");
        assert_eq!(l.items.len(), 2, "两条，实际 {:?}", l.items);
        assert_eq!(l.items[0].id, "/jijiu/article/944A17mma.html");
        assert_eq!(l.items[0].title, "人工呼吸");
        assert_eq!(l.items[1].title, "婴儿心脏骤停");
        assert!(l.items[0].cover.is_none(), "这条样本里没有图，不许编封面");

        // ★ 空即 Err：站点 200 但模板改版
        let shell = "<html><body><div id=app></div></body></html>";
        let err = list_from_html(shell, 2, "/jijiu/0").expect_err("0 条目必须 Err");
        assert!(err.contains("没解析出任何条目"), "{err}");
        assert!(err.contains("/jijiu/0"), "错误里要带上是哪一页：{err}");
    }

    #[test]
    fn category_boundaries_and_pages_do_not_repeat_other_sections() {
        let items: String = (0..23).map(|index| format!(
            "<li class='list-br3'><a href='/jijiu/article/Case{index}.html'><div class='line-clamp1'>Item {index}</div></a></li>"
        )).collect();
        let html = format!("<div id='b-1'></div>{items}<div id='b-2'></div>{LIST_HTML}");
        let first = list_from_html(category_html(&html, "jijiu|0").unwrap(), 1, "/jijiu").unwrap();
        let second = list_from_html(category_html(&html, "jijiu|0").unwrap(), 2, "/jijiu").unwrap();
        assert_eq!(first.items.len(), 20);
        assert_eq!(second.items.len(), 3);
        assert_eq!(first.total, Some(23));
        assert_eq!(second.page_count, Some(2));
        assert_eq!(second.items[0].id, "/jijiu/article/Case20.html");
        let family = list_from_html(category_html(&html, "jijiu|1").unwrap(), 1, "/jijiu").unwrap();
        assert_eq!(family.items.len(), 2);
        assert_eq!(family.items[0].title, "人工呼吸");
        assert!(category_html(&html, "jijiu|7").is_err());
        assert!(list_from_html(&items, u32::MAX, "/jijiu")
            .unwrap()
            .items
            .is_empty());
    }

    #[test]
    fn search_only_returns_video_cards_and_preserves_cover_case() {
        let html = r#"<script>search-video-li</script>
            <a href='/ask/example.html'><h5 class='line-clamp1'>Not a video</h5></a>
            <div class='search-video-li list-br2'><a href='/video/article/AbC.html'>
              <dt><img src='//file.example/Cover.JPG?Token=AbC&amp;x=1'></dt>
              <dd><h5 class='line-clamp1'>Video &amp; demo</h5><p class='line-clamp1'>Doctor</p></dd>
            </a></div>"#;
        let result = search_from_html(html, 1).unwrap();
        assert_eq!(result.items.len(), 1);
        assert_eq!(result.items[0].id, "/video/article/AbC.html");
        assert_eq!(result.items[0].title, "Video & demo");
        assert_eq!(
            result.items[0].cover.as_deref(),
            Some("https://file.example/Cover.JPG?Token=AbC&x=1")
        );
        assert_eq!(result.page_count, Some(1));
        assert!(search_from_html(html, 2).unwrap().items.is_empty());
        assert!(search_from_html("<html>challenge</html>", 1).is_err());
        assert!(search_from_html("<html>暂无相关视频</html>", 1)
            .unwrap()
            .items
            .is_empty());
    }

    #[test]
    fn current_video_heading_requires_primary_video_and_unique_h1() {
        let html = r#"<h1 class='title--fssZN'>什么是人工呼吸</h1>
            <video id='video' src='https://vod.example/Case.mp4' poster='https://file.example/Cover.png'></video>"#;
        assert_eq!(
            detail_from_html(html, "/video/article/AbC.html")
                .unwrap()
                .title,
            "什么是人工呼吸"
        );
        assert!(detail_from_html(&format!("<h1>Unrelated</h1>{html}"), "x").is_err());
    }

    #[test]
    #[ignore = "Requires explicitly supplied public catalogue and search fixtures"]
    fn recorded_current_catalogue_and_search() {
        let fixture = |key| std::fs::read_to_string(std::env::var(key).unwrap()).unwrap();
        let html = fixture("SOURIN_FIRSTAID_HOME_FIXTURE");
        let mut first_ids = std::collections::HashSet::new();
        for (id, _) in CATEGORIES {
            let list = list_from_html(category_html(&html, id).unwrap(), 1, "/jijiu").unwrap();
            assert!(!list.items.is_empty());
            assert!(
                first_ids.insert(list.items[0].id.clone()),
                "Repeated section: {id}"
            );
            eprintln!(
                "[FIXTURE] {id}: total={:?}, first={}",
                list.total, list.items[0].title
            );
        }
        let search = search_from_html(&fixture("SOURIN_FIRSTAID_SEARCH_FIXTURE"), 1).unwrap();
        assert_eq!(search.items.len(), 4);
        assert_eq!(search.items[0].title, "人工呼吸法");
        assert!(search.items.iter().all(|item| item.cover.is_some()));
        let detail = detail_from_html(
            &fixture("SOURIN_FIRSTAID_SEARCH_DETAIL_FIXTURE"),
            &search.items[1].id,
        )
        .unwrap();
        assert_eq!(detail.title, search.items[1].title);
        assert!(detail.episodes[0].id.starts_with("https://vod.youlai.cn/"));
    }

    #[test]
    fn detail_extracts_m3u8_from_video_source() {
        let d = detail_from_html(DETAIL_HTML, "x1").expect("应解析成功");
        assert_eq!(d.title, "人工呼吸法");
        assert_eq!(d.cover.as_deref(), Some("https://file.example/poster.jpeg"));
        assert_eq!(
            d.description, None,
            "真页面里 img-text-con 命中 CSS ⇒ 宁可不给简介"
        );
        assert_eq!(d.episodes.len(), 1);
        assert_eq!(
            d.episodes[0].id, "https://vod.example/abc/sd.mp4",
            "真站点给的是 mp4"
        );
    }

    #[test]
    fn detail_falls_back_to_video_src() {
        let html = r#"<h1 class="h1-title">标题</h1>
                      <video id="video" src="https://cdn.example/x.m3u8"></video>"#;
        let d = detail_from_html(html, "x2").expect("二级兜底应命中");
        assert_eq!(d.episodes[0].id, "https://cdn.example/x.m3u8");
    }

    #[test]
    fn detail_ignores_script_titles_and_unrelated_media() {
        let html = r#"<style>.video-title { color: red }</style>
            <script>$('.h1-title').text(); if (titleTop) { var x = '>'; }</script>
            <video id='advert' poster='https://cdn.example/ad.jpg'>
              <source src='https://cdn.example/ad.mp4'></video>
            <h2 class='video-title h1-title'><span>人工呼吸</span>法 &amp; 演示</h2>
            <video id='video' poster='https://cdn.example/Cover.JPG?Token=AbC&amp;x=1'>
              <source src='https://cdn.example/Main.MP4?Token=AbC&amp;x=1'></video>"#;
        let detail = detail_from_html(html, "example").unwrap();
        assert_eq!(detail.title, "人工呼吸 法 & 演示");
        assert_eq!(
            detail.cover.as_deref(),
            Some("https://cdn.example/Cover.JPG?Token=AbC&x=1")
        );
        assert_eq!(
            detail.episodes[0].id,
            "https://cdn.example/Main.MP4?Token=AbC&x=1"
        );
        assert!(find_video_source(
            r#"<video id="video"></video>
            <img src="https://cdn.example/poster.jpg">
            <video id="advert"><source src="https://cdn.example/ad.mp4"></video>"#
        )
        .is_none());
    }

    #[test]
    #[ignore = "Requires the explicitly supplied public HTML fixture"]
    fn recorded_current_detail() {
        let path = std::env::var("SOURIN_FIRSTAID_DETAIL_FIXTURE").expect("fixture path required");
        let html = std::fs::read_to_string(path).unwrap();
        let detail = detail_from_html(&html, "/jijiu/article/944A17mma.html").unwrap();
        assert_eq!(detail.title, "人工呼吸法");
        assert!(detail
            .cover
            .as_ref()
            .unwrap()
            .starts_with("https://file.youlai.cn/"));
        assert!(detail.episodes[0].id.starts_with("https://vod.youlai.cn/"));
        assert!(detail.episodes[0].id.ends_with(".mp4"));
    }

    #[test]
    fn detail_errs_on_missing_title_or_m3u8() {
        let no_title = r#"<video id="video"><source src="https://cdn.example/a.m3u8"></video>"#;
        let e1 = detail_from_html(no_title, "x").expect_err("缺标题必须 Err");
        assert!(e1.contains("没解析出标题"), "{e1}");

        let no_src = r#"<h1 class="h1-title">标题</h1><div>没有视频标签</div>"#;
        let e2 = detail_from_html(no_src, "x").expect_err("缺 m3u8 必须 Err");
        assert!(e2.contains("没找到直链"), "{e2}");
        assert!(e2.contains("id=x"), "错误里要带上 id：{e2}");
    }

    #[tokio::test]
    async fn play_returns_m3u8_and_rejects_non_media() {
        let s = FirstAid::new();
        let ok = s
            .play("", "https://cdn.example/a.m3u8", "")
            .await
            .expect("m3u8 应直接可用");
        assert_eq!(ok[0].url, "https://cdn.example/a.m3u8");
        let err = s
            .play("", "https://m.youlai.cn/jijiu/0/1.html", "")
            .await
            .expect_err("网页地址不该当直链");
        assert!(err.contains("不是可直接播放"), "{err}");
        let err2 = s
            .play("", "/jijiu/0/1.html", "")
            .await
            .expect_err("相对路径不该当直链");
        assert!(err2.contains("不是 http"), "{err2}");
        assert!(s
            .play("", "https://example.org/page?url=clip.mp4", "")
            .await
            .is_err());
    }

    // ── 真网络（CSP_LIVE=1 + --ignored 才跑；B10 纪律：不给环境变量就 fail）──
    #[tokio::test]
    #[ignore = "真网络：CSP_LIVE=1 cargo test --lib first_aid --release -- --ignored --nocapture"]
    async fn csp_live_firstaid_four_segments() {
        assert_eq!(
            std::env::var("CSP_LIVE").ok().as_deref(),
            Some("1"),
            "★ 这条要真网络：显式跑就必须给 CSP_LIVE=1（不给就失败，不许记成 ok）"
        );
        let s = FirstAid::new();
        let ext = "";

        let home = s.home(ext).await.expect("home 应成功");
        eprintln!(
            "[LIVE] home: 分类 {} 个，首屏条目 {} 个；首条 = {}",
            home.categories.len(),
            home.items.len(),
            home.items
                .first()
                .map(|i| i.title.clone())
                .unwrap_or_default()
        );

        let list = s.list("jijiu|0", 1, ext).await.expect("list 应成功");
        eprintln!("[LIVE] list(jijiu|0): {} 条", list.items.len());
        assert!(!list.items.is_empty());

        let id = list.items[0].id.clone();
        let det = s.detail(&id, ext).await.expect("detail 应成功");
        eprintln!(
            "[LIVE] detail({id}): 标题={} 集数={} 直链={}",
            det.title,
            det.episodes.len(),
            det.episodes
                .first()
                .map(|e| e.id.clone())
                .unwrap_or_default()
        );

        let ep = det.episodes[0].id.clone();
        let plays = s.play("", &ep, ext).await.expect("play 应成功");
        eprintln!("[LIVE] play: {} 条，首条={}", plays.len(), plays[0].url);
        assert!(plays[0].url.starts_with("http"));
        let family = s.list("jijiu|1", 1, ext).await.unwrap();
        assert_ne!(family.items[0].id, list.items[0].id);
        let search = s.search("人工呼吸", 1, ext).await.unwrap();
        assert!(!search.items.is_empty());
        eprintln!("[LIVE] search: {} videos", search.items.len());
        let video = search
            .items
            .iter()
            .find(|item| item.id.starts_with("/video/article/"))
            .unwrap();
        let detail = s.detail(&video.id, ext).await.unwrap();
        assert_eq!(detail.title, video.title);
        assert!(!s
            .play("", &detail.episodes[0].id, ext)
            .await
            .unwrap()
            .is_empty());
    }
}

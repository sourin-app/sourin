// ═══════════════════════════════════════════════════════════════════════
//  csp_Bdjmcc —— 图片卡片式影视站，需要订阅提供站点地址。
// ═══════════════════════════════════════════════════════════════════════
//
// # 参考订阅的地址取证（2026-10-29）
// ```text
// ① 订阅（100 站）里 `csp_Bdjmcc` = **1 站**（🛸北斗丨蓝光秒播，searchable=0/quickSearch=0）✅
// ② host：**拿不到**
//    · 订阅里 ext = **null**
//    · DEX（`.probe/csp26-downloads/lmw_classes.dex`，class_def #169）里
//      逐方法 dump 了全部 const-string（`<clinit>` / `<init>` / abs / buildFilters /
//      empty / head / parseVCards / untag / categoryContent / detailContent /
//      homeContent / playerContent / searchContent / searchContent）
//      ⇒ **没有任何站点地址/域名常量**：`SITE` 字段存在，但全类没有一条字符串赋给它
//        （`__<clinit>__` 只有 8 条正则；`<init>` 一条常量都没有）
//    ⇒ 字段 `SITE` 只能来自 `ext`（父类 `Pan.init`）——而订阅里 ext = null
// ③ 真网取数：无 host ⇒ **无可打的地址** ⇒ 无法取证
// ⇒ 参考条目需另行配置，真实上游未验证。
// ```
// ★ 我**没有**把"猜的域名"写进代码：候选域名（bdjm.cc / bdjmcc.com / bdjm.tv …）
//   全部 DNS 不解析（2026-10-28 实测），把其中一个写死只会制造"能注册"的假象。
//
// # ★★ 2026-10-29 host 追猎（**四路全空**，如实登记；脚本与输出在 `.probe/`）
// ```text
// ① 订阅原文（`https://8815.kstore.vip/tvbox/wmz`，base64 解出，`.probe/bdjmcc-sub.dec.json`）：
//    {"key":"北斗","name":"🛸北斗丨蓝光秒播","api":"csp_Bdjmcc","type":3,
//     "searchable":0,"quickSearch":0,"filterable":1}      ← **没有 ext 字段**
// ② spider jar（订阅里的 `261028.jar`，2.4MB，`.probe/bdjmcc-spider.jar`）：
//    Bdjmcc 的 16 个字段里 `SITE` 的**字段值 = null**（`.probe/bdjmcc-dexscan.out.txt`、
//    `.probe/decompiled/r3dex-spider.json` 的 `"values": ["null", …]`）；
//    `<clinit>` 只有 8 条正则、`<init>` 一条常量都没有 ⇒ 无站点常量
// ③ 模板指纹扫全网候选（Bdjmcc 四个一级分类 code 或 `a.picture[href=/v/…]` 任一命中）：
//    · jar 里 594 条 URL → **247 台主机**全打 `/` ⇒ **0 命中**（`.probe/bdjmcc-hunt.out.txt`）
//    · 订阅里 69 台 ext 主机同样扫 ⇒ **0 命中**（`.probe/bdjmcc-hunt2.out.txt`）
// ④ 域名侧：`bdjm.cc/bdjm.tv/bdjm.top/bdjm.vip/bdjm.app/bdjm.club/bdjm.fun` **NXDOMAIN**；
//    `bdjmcc.com` / `bdjm.net` TLS 握手失败（停放）；`bdjm.xyz` = **停放跳转页**
//    （`<script>window.location.href="/lander"</script>`，114 字节，`.probe/bdjmcc-bdjm-xyz.txt`）
// ⑤ 参考 APK（139MB）的 3 个 dex + **全部 zip 条目**里没有 `csp_Bdjmcc` / `北斗` / `bdjm`
//    ⇒ 客户端不内置站点表（`.probe/bdjmcc-apk-scan.py`）
// ⇒ 当时取得的配置和参考产物均没有提供站点地址。
//    拿到 host 后，可用 `BDJMCC_HOST` 复验真实目录与详情。
// ```
//
// # 协议（DEX 常量逐字还原，按行为重写）
// ```text
// 形态：**图片卡片站**（不是 AppleCMS：路径 /v/<slug>.html、/p/<code>/<n>/<m>.html）
//
// home    GET {host}/
//         → <a class="…picture…" href="/v/<slug>.html" title="<片名>">…</a>
//         分类（buildFilters 逐字，四类）：
//           连续剧 A051pCM47kBg2 / 电影 A1sQHJp3ggh3P
//           动漫   A2yIcGx03608i / 综艺 A1U43X24bwf2t
//         （每个分类还有二级 type 码：A0hLbxS3mdi9Z 国产剧 …，见 .probe/csp25/Bdjmcc.txt）
// list    GET {host}/list/<code>/<page>.html
//         → 卡片 parseVCards：vod_id / vod_name / vod_remarks / vod_pic
//         （封面 data-original="…"，备注 <span class="…">2~20 字</span>）
// detail  GET {host}/v/<slug>.html
//         → <h1 class="title">…</h1>
//           `thumbnailUrl":["…"]`
//           playlist-group-btn > <线路名>
//           href="(/p/<code>/<n>/<m>.html)" > <集名>
// play    ★ GET {host}/p/<code>/<n>/<m>.html → <iframe src="…">
//           再从 iframe src 里取 `v=<id>` 或 `?url=<url>`，交给**站点下发的解析接口**
//         ⚠️ 解析接口地址**不在 DEX 常量里**（`searchvodname` 只是参数名）
//            ⇒ 当前支持 iframe 直接返回媒体的线路，其余线路仍需取证。
// search  DEX 的 searchContent 只出现参数名 `searchvodname`（无路径常量）
//         ⇒ 路径**未取证**；`supports_search()` 声明 false，`search()` 手写可读 Err。
// ```
//
// 请求遵循应用源代理和 GitHub 发现的公开地址策略。

use async_trait::async_trait;
use std::sync::Arc;
use std::time::Duration;

use super::http_context::{bounded_response_text, CspHttpContext};
use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

/// DEX `UA` 字段逐字（Android Chrome/120）
const UA: &str = "Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36 \
                  (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36";

const TIMEOUT: Duration = Duration::from_secs(15);
const MAX_ITEMS: usize = 120;

/// DEX `buildFilters` 的一级分类（type 码逐字）
const CATEGORIES: &[(&str, &str)] = &[
    ("A051pCM47kBg2", "连续剧"),
    ("A1sQHJp3ggh3P", "电影"),
    ("A2yIcGx03608i", "动漫"),
    ("A1U43X24bwf2t", "综艺"),
];

pub struct Bdjmcc {
    http: CspHttpContext,
}

impl Bdjmcc {
    pub const CLASS: &'static str = "Bdjmcc";

    pub fn new() -> Self {
        Self {
            http: CspHttpContext::new(|| {
                reqwest::Client::builder().user_agent(UA).timeout(TIMEOUT)
            }),
        }
    }

    /// 从 ext 取 host（`site` 数组 / `host` / `url` / 任意含 http 的字符串 / 裸字符串）
    ///
    /// 参考订阅里的 ext 为 null。配置提供有效站点地址后才能请求内容。
    ///
    /// # 2026-10-29 扩展：真实订阅里 ext 的三种写法都要认
    /// ```text
    /// {"site":["https://x"]}    ← TVBox csp 常见
    /// {"host":"https://x"}
    /// {"url":"http://x"}        ← 本仓参考订阅里 AppRJ 就是这个形状
    /// "https://x"               ← 裸字符串
    /// ```
    /// 实现：**递归收集 JSON 里的所有字符串**，返回第一条 `http(s)://…`；
    /// JSON 解不出就退回"按分隔符切、找 http 片段"（容错手写配置）。
    ///
    /// ⚠️ 两条路径**互斥**（JSON 解析成功就只走递归）—— 这条纪律是门禁逼出来的：
    ///    若 JSON 分支之后**再**做字符串切分兜底，那"删掉对象分支"这种注入不会让门禁变红
    ///    （切分也能从 `{"url":"http://x"}` 里切出 URL）⇒ 判据就成了假绿。
    pub fn host_of(ext: &str) -> Option<String> {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(ext) {
            let mut found: Option<String> = None;
            collect_host(&v, &mut found);
            return found;
        }
        for piece in ext.split(|c: char| c == '"' || c == '\'' || c == ',' || c == ' ') {
            if let Some(h) = norm(piece) {
                return Some(h);
            }
        }
        None
    }

    pub(crate) fn need_host(ext: &str) -> Result<String, String> {
        Self::host_of(ext)
            .ok_or_else(|| "北斗需要在 ext 中配置有效的站点地址（site、host 或 url）".to_string())
    }

    async fn get_html(&self, url: &str) -> Result<(String, String), String> {
        self.http.check_url(url)?;
        let resp = self
            .http
            .client()?
            .get(url)
            .header(
                reqwest::header::ACCEPT,
                "text/html,application/xhtml+xml,application/json",
            )
            .send()
            .await
            .map_err(|e| format!("network: 北斗请求失败：{}", e.without_url()))?;
        let status = resp.status();
        if !status.is_success() {
            return Err(format!("HTTP {status}（北斗）"));
        }
        let page = resp.url().to_string();
        let html = bounded_response_text(resp, 2 * 1024 * 1024, "北斗页面").await?;
        Ok((html, page))
    }
}

impl Default for Bdjmcc {
    fn default() -> Self {
        Self::new()
    }
}

fn norm(raw: &str) -> Option<String> {
    let u = raw.trim().trim_end_matches('/');
    let url = reqwest::Url::parse(u).ok()?;
    (web_url(&url) && url.query().is_none() && url.fragment().is_none())
        .then(|| url.as_str().trim_end_matches('/').to_owned())
}

fn web_url(url: &reqwest::Url) -> bool {
    matches!(url.scheme(), "http" | "https")
        && url.host_str().is_some()
        && url.username().is_empty()
        && url.password().is_none()
}

fn page_resource(page: &str, value: &str) -> Option<reqwest::Url> {
    let value = value.trim();
    if value.is_empty() {
        return None;
    }
    let url = reqwest::Url::parse(page)
        .ok()?
        .join(&crate::tvbox::decode_entities(value))
        .ok()?;
    web_url(&url).then_some(url)
}

fn resolve_item_covers(page: &str, items: &mut [CspItem]) {
    for item in items {
        item.cover = item
            .cover
            .as_deref()
            .and_then(|cover| page_resource(page, cover))
            .map(Into::into);
    }
}

/// 递归收集 JSON 里的 URL 字符串（优先 `site` / `host` / `url` 三个键）
///
/// 判据：`host_of_accepts_common_ext_shapes`（四种真实 ext 形状逐条）。
fn collect_host(v: &serde_json::Value, out: &mut Option<String>) {
    if out.is_some() {
        return;
    }
    match v {
        serde_json::Value::String(s) => {
            if let Some(h) = norm(s) {
                *out = Some(h);
            }
        }
        serde_json::Value::Array(a) => {
            for x in a {
                collect_host(x, out);
            }
        }
        serde_json::Value::Object(o) => {
            for k in ["site", "host", "url"] {
                if let Some(x) = o.get(k) {
                    collect_host(x, out);
                }
            }
            for (_, x) in o {
                collect_host(x, out);
            }
        }
        _ => {}
    }
}

/// 分类页路径（DEX：`/list/` + code + `/` + page + `.html`）
pub fn list_path(code: &str, page: u32) -> String {
    format!("/list/{}/{}.html", code.trim(), page.max(1))
}

/// 详情页路径（DEX：`/v/<slug>.html`；列表给的是完整 `/v/…` 就原样用）
pub fn detail_path(id: &str) -> String {
    let id = id.trim();
    if id.starts_with('/') {
        id.to_string()
    } else {
        format!("/v/{id}.html")
    }
}

/// 播放页路径（DEX：`/p/<code>/<n>/<m>.html`；详情给的是完整 `/p/…` 就原样用）
pub fn play_path(id: &str) -> String {
    let id = id.trim();
    if id.starts_with('/') {
        id.to_string()
    } else {
        format!("/p/{id}")
    }
}

// ═══════════════════════════════════════════════════════════════════════
//  HTML 解析（纯函数）
// ═══════════════════════════════════════════════════════════════════════

/// 列表/首页条目：DEX 的 `P_VCARD` / `P_WRAP` / `P_IMG` / `P_REMARK`
///
/// ```text
/// <a class="…picture…" href="/v/<slug>.html" title="<片名>">
///   … <img data-original="<封面>"> … <span class="…">2~20 字备注</span> …
/// </a>
/// ```
pub fn parse_cards(html: &str) -> Vec<CspItem> {
    let re_a = regex::Regex::new(
        r#"(?is)<a[^>]+class="[^"]*picture[^"]*"[^>]*href="(/v/[^"]+\.html)"[^>]*title="([^"]*)""#,
    )
    .expect("bd picture");
    let re_pic = regex::Regex::new(r#"(?is)data-original="([^"]+)""#).expect("bd pic");
    let re_remark = regex::Regex::new(r#"(?is)<span class="[^"]*"[^>]*>([^<]{2,20})</span>"#)
        .expect("bd remark");
    let anchors: Vec<(usize, usize, String, String)> = re_a
        .captures_iter(html)
        .filter_map(|c| {
            let m = c.get(0)?;
            Some((
                m.start(),
                m.end(),
                c.get(1)?.as_str().to_string(),
                clean_text(c.get(2)?.as_str()),
            ))
        })
        .collect();

    let mut out: Vec<CspItem> = Vec::new();
    for (i, (_, end, href, title)) in anchors.iter().enumerate() {
        if out.len() >= MAX_ITEMS {
            break;
        }
        let next = anchors.get(i + 1).map(|a| a.0).unwrap_or(html.len());
        let seg = &html[*end..next.max(*end).min(html.len())];
        if title.is_empty() || out.iter().any(|x| x.id == *href) {
            continue;
        }
        out.push(CspItem {
            id: href.clone(),
            title: title.clone(),
            cover: re_pic.captures(seg).map(|c| c[1].to_string()),
            subtitle: re_remark
                .captures(seg)
                .map(|c| clean_text(&c[1]))
                .filter(|s| !s.is_empty()),
        });
    }
    out
}

/// 列表页（`/list/<code>/<page>.html`）
pub fn list_from_html(html: &str, page: u32, what: &str) -> Result<CspList, String> {
    let items = parse_cards(html);
    if items.is_empty() {
        return Err(format!(
            "Bdjmcc {what} 页面能打开，但没解析出任何条目（模板可能已改版，或返回的是风控壳页）"
        ));
    }
    Ok(CspList {
        items,
        page,
        page_count: None,
        total: None,
    })
}

/// 首页：分类（DEX buildFilters 的一级表）+ 首屏卡片
pub fn home_from_html(html: &str) -> Result<CspHome, String> {
    let categories: Vec<CspCategory> = CATEGORIES
        .iter()
        .map(|(id, name)| CspCategory {
            id: (*id).to_string(),
            name: (*name).to_string(),
        })
        .collect();
    let items = parse_cards(html);
    if items.is_empty() {
        return Err(
            "Bdjmcc 首页能打开，但没解析出任何卡片（选择器 `a.picture[href=/v/…]` 可能已改版，\
             或返回的是风控壳页）"
                .to_string(),
        );
    }
    Ok(CspHome { categories, items })
}

/// 详情页：标题 / 封面 / 线路（playlist-group-btn）/ 集（`/p/<code>/<n>/<m>.html`）
pub fn detail_from_html(html: &str, id: &str) -> CspDetail {
    let re_title = regex::Regex::new(r#"(?is)<h1 class="title">([^<]*)</h1>"#).expect("bd title");
    let re_thumb = regex::Regex::new(r#"(?is)thumbnailUrl":\["([^"]+)""#).expect("bd thumb");
    let re_ep = regex::Regex::new(r#"(?is)href="(/p/[^"]+\.html)"[^>]*>([^<]+)<"#).expect("bd ep");
    let re_line = regex::Regex::new(r#"(?is)playlist-group-btn[^>]*>([^<]+)<"#).expect("bd line");

    let title = re_title
        .captures(html)
        .map(|c| clean_text(&c[1]))
        .unwrap_or_default();
    let mut episodes: Vec<CspEpisode> = Vec::new();
    let line = re_line
        .captures(html)
        .map(|c| clean_text(&c[1]))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "默认".to_string());
    for c in re_ep.captures_iter(html) {
        let href = c[1].trim().to_string();
        let name = clean_text(&c[2]);
        if episodes.iter().any(|e| e.id == href) {
            continue;
        }
        episodes.push(CspEpisode {
            id: href,
            title: if name.is_empty() {
                format!("第{}集", episodes.len() + 1)
            } else {
                name
            },
            flag: line.clone(),
        });
        if episodes.len() >= 500 {
            break;
        }
    }

    CspDetail {
        id: id.to_string(),
        title: if title.is_empty() {
            format!("条目 {id}")
        } else {
            title
        },
        cover: re_thumb.captures(html).map(|c| c[1].to_string()),
        description: None,
        episodes,
    }
}

/// 播放页 → iframe 的 `src`
pub fn iframe_src(html: &str) -> Option<String> {
    let re = regex::Regex::new(r#"(?is)<iframe[^>]*src="([^"]+)""#).expect("bd iframe");
    re.captures(html).map(|c| c[1].trim().to_string())
}

/// iframe src → 站点解析参数（DEX：`v=([A-Za-z0-9]+)` 与 `\?url=([^"'\s]+)`）
pub fn parse_token(src: &str) -> Option<String> {
    let re_v = regex::Regex::new(r#"v=([A-Za-z0-9]+)"#).expect("bd v");
    if let Some(c) = re_v.captures(src) {
        return Some(c[1].to_string());
    }
    let re_url = regex::Regex::new(r#"\?url=([^"'\s]+)"#).expect("bd url");
    re_url.captures(src).map(|c| c[1].to_string())
}

fn clean_text(s: &str) -> String {
    let no_tags = crate::tvbox::strip_tags(s);
    crate::tvbox::decode_entities(&no_tags)
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

crate::csp::register_site!(Bdjmcc);

#[async_trait]
impl CspSite for Bdjmcc {
    fn class(&self) -> &'static str {
        Self::CLASS
    }

    fn needs_ext(&self) -> bool {
        true
    }

    fn validate_config(&self, ext: &str) -> Result<(), String> {
        Self::need_host(ext).map(drop)
    }

    fn set_http_context(&self, proxy: Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.http.set_proxy(proxy, provider);
    }

    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy {
            self.http.set_discovery_proxy(proxy);
        }
        true
    }

    fn accepts_selected_episode_id(&self, id: &str) -> bool {
        id.starts_with("/p/") && id.ends_with(".html")
    }

    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let host = Self::need_host(ext)?;
        let page = format!("{host}/");
        let (html, page) = self.get_html(&page).await?;
        let mut home = home_from_html(&html)?;
        resolve_item_covers(&page, &mut home.items);
        Ok(home)
    }

    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let tid = tid.trim();
        if tid.is_empty() {
            return Err("分类 id 为空（首页没给出分类）".to_string());
        }
        let host = Self::need_host(ext)?;
        let page = if page == 0 { 1 } else { page };
        let page_url = format!("{host}{}", list_path(tid, page));
        let (html, page_url) = self.get_html(&page_url).await?;
        let mut items = parse_cards(&html);
        resolve_item_covers(&page_url, &mut items);
        if items.is_empty() {
            if page > 1 {
                return Ok(CspList {
                    items: Vec::new(),
                    page,
                    page_count: Some(page - 1),
                    total: None,
                });
            }
            return Err(format!(
                "Bdjmcc 分类 {tid} 的页面能打开，但没解析出任何卡片（模板可能已改版，或风控壳页）"
            ));
        }
        Ok(CspList {
            items,
            page,
            page_count: None,
            total: None,
        })
    }

    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        let id = id.trim();
        if id.is_empty() {
            return Err("条目 id 为空".to_string());
        }
        let host = Self::need_host(ext)?;
        // id 可能是列表给的完整路径（`/v/<slug>.html`），也可能只是 slug
        let path = detail_path(id);
        let page = format!("{host}{path}");
        let (html, page) = self.get_html(&page).await?;
        let mut d = detail_from_html(&html, id);
        d.cover = d
            .cover
            .as_deref()
            .and_then(|cover| page_resource(&page, cover))
            .map(Into::into);
        if d.episodes.is_empty() {
            return Err(format!(
                "Bdjmcc 条目 {id} 的详情页能打开，但没找到任何 `/p/…html` 播放页链接（模板可能已改版）"
            ));
        }
        Ok(d)
    }

    /// ★ 未取证：DEX 只给了参数名 `searchvodname`，**没有路径常量**
    fn supports_search(&self) -> bool {
        false
    }

    async fn search(&self, _kw: &str, _page: u32, _ext: &str) -> Result<CspList, String> {
        // 不写一个"看起来能搜"的猜测路径：路径没取证，猜错会把 404 说成"没结果"
        Err("北斗参考配置关闭了搜索".to_string())
    }

    /// 取流：从所选集的播放页读取 iframe 直链。
    async fn play(&self, _flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        let host = Self::need_host(ext)?;
        let path = play_path(id);
        let page = format!("{host}{path}");
        let (html, page) = self.get_html(&page).await?;
        let src = iframe_src(&html).ok_or_else(|| "parse: 北斗播放页没有返回线路".to_string())?;
        let stream = page_resource(&page, &src)
            .filter(|url| {
                let path = url.path().to_ascii_lowercase();
                path.ends_with(".m3u8") || path.ends_with(".mp4")
            })
            .ok_or("parse: 北斗线路需要站点解析，未返回媒体地址")?;
        Ok(vec![CspPlay {
            url: stream.into(),
            headers: vec![("User-Agent".into(), UA.into()), ("Referer".into(), page)],
            label: Some("直链".into()),
        }])
    }
}

// ═══════════════════════════════════════════════════════════════════════
//  测试
// ═══════════════════════════════════════════════════════════════════════
//
// ⚠️ 本类是**无 host 类**：真网没有可打的地址 ⇒ 这里**没有**真响应片段可喂。
//    下面的样本按 DEX 常量（选择器逐个逐字）**手工构造**，只证明"解析算法与 DEX 选择器
//    对得上"，不冒充"真站响应"——这一点必须在报告里如实说明。

#[cfg(test)]
mod tests {
    use super::*;

    /// 按 DEX `P_VCARD` / `P_IMG` / `P_REMARK` 构造的卡片块（**非真响应**）
    const CARDS: &str = r#"<div class="row"><a class="picture" href="/v/ab12cd.html" title="示例剧集"><img class="lazy" data-original="https://img.example/a.jpg"><span class="remark">更新至08集</span></a><a class="picture" href="/v/zz99yy.html" title="示例电影"><img data-original="https://img.example/b.jpg"><span class="remark">HD</span></a></div>"#;

    /// 按 DEX 选择器构造的详情块（**非真响应**）
    const DETAIL: &str = r#"<h1 class="title">示例剧集</h1><script>{"thumbnailUrl":["https://img.example/a.jpg"]}</script><div class="playlist-group-btn" data-id="1">线路一</div><a href="/p/ab12cd/1/1.html">第01集</a><a href="/p/ab12cd/1/2.html">第02集</a>"#;

    fn fixture_config(ext: serde_json::Value) -> serde_json::Value {
        serde_json::json!({"sites":[{
            "key":"北斗", "name":"北斗", "api":"csp_Bdjmcc", "type":3, "searchable":0, "ext":ext,
        }]})
    }

    #[tokio::test]
    async fn subscription_import_restart_details_selected_play_and_missing_ext_update() {
        use crate::csp::http_context::test_support::{scratch, serve};
        use crate::{
            model::{ErrorKind, PlayRequest},
            provider::ListRequest,
        };
        use axum::{http::StatusCode, response::IntoResponse, Json};
        use std::sync::atomic::{AtomicBool, Ordering};

        let configured = Arc::new(AtomicBool::new(true));
        let fixture_configured = Arc::clone(&configured);
        let fixture = serve(move |request| match request.uri.path() {
            "/sub.json" => {
                let ext = if fixture_configured.load(Ordering::Relaxed) {
                    serde_json::json!({"site":[format!("http://{}", request.headers["host"].to_str().unwrap())]})
                } else {
                    serde_json::Value::Null
                };
                Json(fixture_config(ext)).into_response()
            }
            "/" | "/list/A051pCM47kBg2/1.html" => CARDS.replace("https://img.example/a.jpg", "/assets/a.jpg").into_response(),
            "/v/ab12cd.html" => DETAIL.replace("https://img.example/a.jpg", "../assets/detail.jpg").into_response(),
            "/p/ab12cd/1/1.html" => r#"<iframe src="/embed?v=abc"></iframe>"#.into_response(),
            "/p/ab12cd/1/2.html" => r#"<iframe src="../../../media/second.mp4?part=2&amp;format=mp4"></iframe>"#.into_response(),
            _ => (StatusCode::NOT_FOUND, "unexpected request").into_response(),
        }).await;
        let data = scratch("bdjmcc-import");
        let state = crate::state::AppState::bootstrap(data.clone())
            .await
            .unwrap();
        let url = format!("{}/sub.json", fixture.url);
        let imported = crate::tvbox::import_tvbox_config(&state, &url)
            .await
            .unwrap();
        let row = &imported["imported"][0];
        assert_eq!(row["categories"], 4, "{imported}");
        assert_eq!(row["persisted"], true);
        let id = row["id"].as_str().unwrap();
        let origin_id = imported["originId"].as_str().unwrap();
        drop(state);

        let restored = crate::state::AppState::bootstrap(data).await.unwrap();
        let source = restored.registry.get(id).unwrap();
        assert!(source.manifest().capabilities.vod);
        assert!(!source.manifest().capabilities.search);
        let categories = source.categories().await.unwrap();
        assert_eq!(categories.len(), 4);
        let listing = source
            .list(ListRequest {
                category_id: categories[0].id.clone(),
                page: 1,
                ..Default::default()
            })
            .await
            .unwrap();
        let item = &listing.items[0];
        assert_eq!(
            item.cover.as_deref(),
            Some(format!("{}/assets/a.jpg", fixture.url).as_str())
        );
        let detail = source.detail(&item.id).await.unwrap();
        assert_eq!(
            detail.cover.as_deref(),
            Some(format!("{}/assets/detail.jpg", fixture.url).as_str())
        );
        assert_eq!(detail.episodes.len(), 2);
        let play = |index: usize| PlayRequest {
            episode_id: Some(detail.episodes[index].id.clone()),
            episode_order: Some(index as u32 + 1),
            flag: Some(detail.episodes[index].flag.clone()),
            ..Default::default()
        };
        let before = fixture.hits.lock().unwrap().len();
        let streams = source.resolve(&item.id, &play(1)).await.unwrap();
        assert_eq!(
            streams[0].url,
            format!("{}/media/second.mp4?part=2&format=mp4", fixture.url)
        );
        assert!(streams[0].headers.contains(&(
            "Referer".into(),
            format!("{}/p/ab12cd/1/2.html", fixture.url)
        )));
        {
            let hits = fixture.hits.lock().unwrap();
            assert_eq!(
                hits.len(),
                before + 1,
                "selected episode must go straight to its page"
            );
            assert_eq!(hits[before].uri.path(), "/p/ab12cd/1/2.html");
        }
        let error = source.resolve(&item.id, &play(0)).await.unwrap_err();
        assert_eq!(error.kind, ErrorKind::Parse);
        assert!(error.message.contains("未返回媒体地址"));

        configured.store(false, Ordering::Relaxed);
        let pending_report = crate::tvbox::import_tvbox_config(
            &restored,
            &fixture_config(serde_json::Value::Null).to_string(),
        )
        .await
        .unwrap();
        assert_eq!(pending_report["skipped"][0]["stage"], "config");
        assert_eq!(pending_report["skipped"][0]["api"], "csp_Bdjmcc");
        let check = crate::tvbox::check_tvbox_updates(&restored, Some(origin_id))
            .await
            .unwrap();
        assert_eq!(check["items"][0]["remoteNeedsConfiguration"], 1, "{check}");
        assert_eq!(check["items"][0]["removed"], serde_json::json!([]));
        let updated = crate::tvbox::update_tvbox_source(&restored, origin_id, true, true)
            .await
            .unwrap();
        assert_eq!(
            updated["needsConfiguration"][0]["stage"], "config",
            "{updated}"
        );
        assert!(restored.registry.get(id).is_some());
    }

    #[tokio::test]
    async fn discovery_uses_its_proxy_and_checks_the_configured_address() {
        use crate::csp::http_context::test_support::serve;
        use axum::response::IntoResponse;

        let proxy = serve(|request| {
            assert_eq!(request.uri.host(), Some("fixture.invalid"));
            CARDS.into_response()
        })
        .await;
        let site = Bdjmcc::new();
        assert!(site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap())));
        let home = site
            .home(r#"{"url":"http://fixture.invalid"}"#)
            .await
            .unwrap();
        assert_eq!(home.categories.len(), 4);
        let error = site
            .home(r#"{"site":["http://127.0.0.1"]}"#)
            .await
            .unwrap_err();
        assert!(error.contains("非公开地址"));
        assert_eq!(proxy.hits.lock().unwrap().len(), 1);
    }

    #[test]
    fn class_name_is_exact() {
        assert_eq!(Bdjmcc::CLASS, "Bdjmcc");
    }

    #[test]
    fn host_only_from_ext_and_absent_everywhere_else() {
        assert_eq!(
            Bdjmcc::host_of(r#"{"site":["https://h.example/"]}"#).as_deref(),
            Some("https://h.example")
        );
        assert_eq!(
            Bdjmcc::host_of(r#"{"host":"https://h2.example"}"#).as_deref(),
            Some("https://h2.example")
        );
        assert_eq!(
            Bdjmcc::host_of("https://h3.example").as_deref(),
            Some("https://h3.example")
        );
        // 订阅里就是 null ⇒ None（这正是判据 ② 不成立的原因）
        assert_eq!(Bdjmcc::host_of("null"), None);
        assert_eq!(Bdjmcc::host_of(""), None);
        // ★ 源码里不许出现任何"猜的域名"
        let flat = crate::csp::shared::impl_src_only(include_str!("bdjmcc.rs"));
        assert!(!flat.contains("bdjm.cc"), "★ 不许写死猜测的域名");
        assert!(!flat.contains("https://www."), "★ 无 host 类不许写死站点");
    }

    #[test]
    fn cards_parse_title_cover_remark_and_id() {
        let items = parse_cards(CARDS);
        assert_eq!(items.len(), 2, "{items:?}");
        assert_eq!(items[0].id, "/v/ab12cd.html");
        assert_eq!(items[0].title, "示例剧集");
        assert_eq!(items[0].cover.as_deref(), Some("https://img.example/a.jpg"));
        assert_eq!(items[0].subtitle.as_deref(), Some("更新至08集"));
        assert_eq!(items[1].title, "示例电影");
        assert!(parse_cards("<html></html>").is_empty());
    }

    #[test]
    fn home_and_list_reject_zero_parsed() {
        let e = home_from_html("<html>维护中</html>").expect_err("0 卡片必须 Err");
        assert!(e.contains("没解析出任何卡片"), "{e}");
        let e2 = list_from_html("<html>403</html>", 1, "分类 1").expect_err("0 条必须 Err");
        assert!(e2.contains("风控壳页"), "{e2}");
        let ok = list_from_html(CARDS, 1, "分类 1").expect("有卡片");
        assert_eq!(ok.items.len(), 2);
        // home 即使没有 CSS 导航也能给出 DEX 的四个一级分类
        let h = home_from_html(CARDS).expect("有卡片");
        assert_eq!(h.categories.len(), 4);
        assert_eq!(h.categories[0].id, "A051pCM47kBg2");
        assert_eq!(h.categories[1].name, "电影");
    }

    #[test]
    fn detail_parses_title_cover_line_and_episodes() {
        let d = detail_from_html(DETAIL, "/v/ab12cd.html");
        assert_eq!(d.title, "示例剧集");
        assert_eq!(d.cover.as_deref(), Some("https://img.example/a.jpg"));
        assert_eq!(d.episodes.len(), 2, "{:?}", d.episodes);
        assert_eq!(d.episodes[0].id, "/p/ab12cd/1/1.html");
        assert_eq!(d.episodes[0].title, "第01集");
        assert_eq!(d.episodes[0].flag, "线路一");
    }

    #[test]
    fn iframe_token_extraction_matches_the_dex_patterns() {
        assert_eq!(
            parse_token("https://player.example/x?v=AbC123&auto=1").as_deref(),
            Some("AbC123"),
            "v= 优先级最高（DEX 里是 Pattern `v=([A-Za-z0-9]+)`）"
        );
        assert_eq!(
            parse_token("https://player.example/?url=https%3A%2F%2Fa.example%2Fx.m3u8").as_deref(),
            Some("https%3A%2F%2Fa.example%2Fx.m3u8")
        );
        assert_eq!(
            iframe_src(r#"<iframe src="https://p.example/x"></iframe>"#).as_deref(),
            Some("https://p.example/x")
        );
        assert!(iframe_src("<div></div>").is_none());
    }

    #[test]
    fn registered_adapter_requires_config_and_keeps_search_disabled() {
        let site = crate::csp::route("csp_Bdjmcc").expect("configured adapter");
        assert_eq!(site.class(), Bdjmcc::CLASS);
        assert!(site.needs_ext());
        assert!(site.discovery_proxy(None));
        assert!(!site.supports_search());
    }

    #[tokio::test]
    async fn every_segment_reports_the_missing_host() {
        let s = Bdjmcc::new();
        for e in [
            s.home("").await.err(),
            s.list("1", 1, "").await.err(),
            s.detail("/v/x.html", "").await.err(),
            s.play("", "/p/x/1/1.html", "").await.err(),
        ] {
            let msg = e.expect("无 host 必须 Err");
            assert!(msg.contains("ext"), "{msg}");
            assert!(msg.contains("站点地址"), "{msg}");
        }
    }

    #[test]
    /// ★★ ext 的四种真实形状都要认（2026-10-29 扩了递归收集）
    ///
    /// 判据来源：参考订阅里 `csp_AppRJ` 的 ext 就是 `{"url":"http://v.rbotv.cn"}`；
    /// TVBox 的 csp 约定是 `{"site":["…"]}`。只认 `site`/`host` 会在别的源上直接失效。
    /// 注入：把 `collect_host` 的对象分支删掉（只留 Array/String）⇒ 本条红。
    fn host_of_accepts_common_ext_shapes() {
        let cases = [
            (
                r#"{"site":["https://a.example/"]}"#,
                Some("https://a.example"),
            ),
            (r#"{"host":"https://b.example"}"#, Some("https://b.example")),
            (r#"{"url":"http://c.example"}"#, Some("http://c.example")),
            (
                r#"{"url":"http://c.example","other":1}"#,
                Some("http://c.example"),
            ),
            (r#"["https://d.example"]"#, Some("https://d.example")),
            ("https://e.example", Some("https://e.example")),
            ("null", None),
            ("", None),
            ("{}", None),
            (r#"{"site":[]}"#, None),
        ];
        for (raw, want) in cases {
            assert_eq!(
                Bdjmcc::host_of(raw).as_deref(),
                want,
                "★ ext={raw} 应解出 {want:?}"
            );
        }
        // 尾巴斜杠要去掉（后面统一拼 `{host}/…`）
        assert_eq!(
            Bdjmcc::host_of(r#"{"site":["https://f.example///"]}"#).as_deref(),
            Some("https://f.example")
        );
    }

    #[test]
    /// ★★ 三个路径形态逐字对 DEX（`/list/<code>/<page>.html`、`/v/<slug>.html`、`/p/<code>/<n>/<m>.html`）
    ///
    /// DEX 常量：`'/list/'` + `'/'` + `'.html'`；详情 `'/v/'`；播放 `'/p/'`。
    /// 注入：把 `list_path` 的 `.html` 去掉 ⇒ 本条红。
    fn paths_match_dex_shapes() {
        assert_eq!(list_path("A051pCM47kBg2", 1), "/list/A051pCM47kBg2/1.html");
        assert_eq!(
            list_path(" A051pCM47kBg2 ", 0),
            "/list/A051pCM47kBg2/1.html"
        );
        assert_eq!(detail_path("/v/ab12cd.html"), "/v/ab12cd.html");
        assert_eq!(detail_path("ab12cd"), "/v/ab12cd.html");
        assert_eq!(play_path("/p/ab12cd/1/2.html"), "/p/ab12cd/1/2.html");
        assert_eq!(play_path("ab12cd/1/2.html"), "/p/ab12cd/1/2.html");
    }

    #[tokio::test]
    #[ignore = "真网络：BDJMCC_HOST=https://… cargo test --lib bdjmcc_live -- --ignored --nocapture"]
    async fn bdjmcc_live_segments_if_host_given() {
        let host = std::env::var("BDJMCC_HOST").expect("需提供已确认的北斗站点地址");
        let ext = serde_json::json!({"url": host}).to_string();
        let s = Bdjmcc::new();
        let home = s.home(&ext).await.expect("北斗首页");
        let list = s
            .list(&home.categories[0].id, 1, &ext)
            .await
            .expect("北斗分类列表");
        let detail = s.detail(&list.items[0].id, &ext).await.expect("北斗详情");
        assert!(!detail.episodes.is_empty());
    }
}

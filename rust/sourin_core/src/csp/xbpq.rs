//! XBPQ 根据 ext 中的内联规则或配置 URL 解析分类、详情和播放列表。
//! 选择器支持前后标记 A&&B、前缀 P+A&&B、通配符及包含/排除过滤。
//! 缺少显式选择器时仅识别受支持的默认目录和静态剧集，不推断搜索规则。
//! 完整内联搜索规则可使用 GET、表单或 JSON。非 UTF-8 配置返回可读错误。

use async_trait::async_trait;
use regex::Regex;
use serde_json::Value;
use std::borrow::Cow;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use super::http_context::{bounded_response_text, CspHttpContext};
use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

/// 配置里 `请求头` 的 `MOBILE_UA` 占位值（DEX 常量里就是这个占位名）
const MOBILE_UA: &str = "Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 \
(KHTML, like Gecko) Chrome/151.0.0.0 Mobile Safari/537.36";

/// 桌面 UA（`请求头` 没写时的兜底）
const DESKTOP_UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
(KHTML, like Gecko) Chrome/151.0.0.0 Safari/537.36";

const TIMEOUT: Duration = Duration::from_secs(25);
const MAX_CONFIG: usize = 128 * 1024;
const MAX_PAGE: usize = 4 * 1024 * 1024;
const EPISODE_PAGE: &str = "xbpq-page:";

pub struct Xbpq {
    http: CspHttpContext,
    page_http: CspHttpContext,
    probe_client: Option<reqwest::Client>,
}

impl Xbpq {
    pub const CLASS: &'static str = "XBPQ";
    pub(crate) const RULE_HTTP_ERROR: &'static str = "network: XBPQ 规则文件返回 HTTP ";
    pub(crate) const PAGE_HTTP_ERROR: &'static str = "network: XBPQ 内容返回 HTTP ";
    pub(crate) const CATALOGUE_OPTIONS_UNSUPPORTED: &'static str =
        "XBPQ 分类选项尚未实现，未请求源站";
    const SEARCH_OPTIONS_UNSUPPORTED: &'static str = "XBPQ 搜索选项尚未实现，未请求源站";
    const PLAY_OPTIONS_UNSUPPORTED: &'static str = "XBPQ 当前实现尚不支持此播放选项";

    pub fn new() -> Self {
        let builder = || reqwest::Client::builder().no_proxy().user_agent(DESKTOP_UA).timeout(TIMEOUT);
        Self {
            http: CspHttpContext::new(builder),
            page_http: CspHttpContext::new(builder).without_redirects(),
            probe_client: None,
        }
    }

    pub(crate) fn with_client(client: reqwest::Client) -> Self {
        Self { probe_client: Some(client), ..Self::new() }
    }

    #[cfg(test)]
    fn with_proxy(self, proxy: Arc<crate::proxy::ProxyStore>, id: String) -> Self {
        self.set_http_context(proxy, &id);
        self
    }

    async fn fetch(&self, url: &str, ua: &str, limit: usize, status_prefix: &str) -> Result<String, String> {
        self.fetch_request(ContentRequest { url: url.to_string(), body: ContentBody::Get },
            ua, limit, status_prefix).await.map(|(_, text)| text)
    }

    async fn fetch_request(&self, request: ContentRequest, ua: &str, limit: usize, status_prefix: &str) -> Result<(reqwest::Url, String), String> {
        self.http.check_url(&request.url)?;
        let client = match &self.probe_client {
            Some(client) => client.clone(),
            None => self.http.client()?,
        };
        let request = match request.body {
            ContentBody::Get => client.get(&request.url),
            ContentBody::Form(fields) => client.post(&request.url).form(&fields),
            ContentBody::Json(value) => client.post(&request.url).json(&value),
        };
        Self::send(request, ua, limit, status_prefix).await
    }

    async fn send(request: reqwest::RequestBuilder, ua: &str, limit: usize, status_prefix: &str) -> Result<(reqwest::Url, String), String> {
        let resp = Self::request(request, ua).await?;
        Self::read_page(resp, limit, status_prefix).await
    }

    async fn request(request: reqwest::RequestBuilder, ua: &str) -> Result<reqwest::Response, String> {
        request
            .header(reqwest::header::ACCEPT, "*/*")
            .header(reqwest::header::USER_AGENT, ua)
            .send()
            .await
            .map_err(|_| "network: XBPQ 请求未完成".to_string())
    }

    async fn read_page(resp: reqwest::Response, limit: usize, status_prefix: &str) -> Result<(reqwest::Url, String), String> {
        let status = resp.status();
        if !status.is_success() {
            return Err(format!("{status_prefix}{}", status.as_u16()));
        }
        let url = resp.url().clone();
        Ok((url, bounded_response_text(resp, limit, "XBPQ").await?))
    }

    async fn same_origin_page(&self, cfg: &Cfg, raw: &str) -> Result<(reqwest::Url, String), String> {
        self.same_origin_page_with_ua(cfg, raw, cfg.ua()).await
    }

    // Check both redirects in the same operation. No persisted mirror, shared
    // origin cache or automatic redirect policy for detail and episode pages.
    async fn explicit_page(&self, cfg: &Cfg, raw: &str) -> Result<(reqwest::Url, String), String> {
        let url = reqwest::Url::parse(raw).map_err(|_| "XBPQ 页面地址无效")?;
        if root_detail_url(cfg, url.path()).as_deref() != Some(raw) {
            return self.same_origin_page(cfg, raw).await;
        }
        self.checked_page(cfg, url, cfg.ua(), false).await
    }

    async fn checked_page(&self, cfg: &Cfg, url: reqwest::Url, ua: &str, search: bool) -> Result<(reqwest::Url, String), String> {
        let invalid = "XBPQ 页面跳转与分类源不一致";
        self.page_http.check_url(url.as_str())?;
        let client = self.page_http.client()?;
        let resp = Self::request(client.get(url.clone()), ua).await?;
        let Some(target) = permanent_target(&url, resp.status(), resp.headers(), search) else {
            return Self::read_page(resp, MAX_PAGE, Self::PAGE_HTTP_ERROR).await;
        };
        if !matches!(ua, DESKTOP_UA | MOBILE_UA) || !matches!(cfg.ua(), DESKTOP_UA | MOBILE_UA)
            || (!search && explicit_page_rule(cfg).is_err()) {
            return Self::read_page(resp, MAX_PAGE, Self::PAGE_HTTP_ERROR).await;
        }
        let template = CategoryTemplate::parse(cfg.s("分类url").ok_or(invalid)?)?;
        let categories = cfg.pairs("分类");
        let first = template.first.unwrap_or(template.request).render(ContentParams::Category(
            &categories.first().ok_or(invalid)?.1, cfg.category_number(1)?,
        ))?;
        let category = reqwest::Url::parse(&first.url).map_err(|_| invalid)?;
        if !matches!(first.body, ContentBody::Get) || category.origin() != url.origin()
            || category.path() == url.path() || category.query().is_some() || category.fragment().is_some()
        { return Err(invalid.into()); }
        self.page_http.check_url(&first.url)?;
        let check = Self::request(client.get(category.clone()), cfg.ua()).await?;
        if confirmed_mirror(&target, &category, check.status(), check.headers()).is_none() {
            return Err(invalid.into());
        }
        drop(resp);
        drop(check);
        self.page_http.check_url(target.as_str())?;
        Self::send(client.get(target), ua, MAX_PAGE, Self::PAGE_HTTP_ERROR).await
    }

    async fn same_origin_page_with_ua(&self, cfg: &Cfg, raw: &str, ua: &str) -> Result<(reqwest::Url, String), String> {
        let invalid = "XBPQ 默认页面地址不属于当前分类源";
        check_encoding(cfg)?;
        let template = CategoryTemplate::parse(cfg.s("分类url").ok_or(invalid)?)?;
        let sample = template.request.render(ContentParams::Category("1", 1))?;
        let origin = reqwest::Url::parse(&sample.url).map_err(|_| invalid)?.origin();
        self.page_http.check_url(raw)?;
        let url = reqwest::Url::parse(raw).map_err(|_| invalid)?;
        if url.origin() != origin || raw.contains([';', '\\', '#', '|']) || raw.chars().any(char::is_control) {
            return Err(invalid.into());
        }
        let request = self.page_http.client()?.get(url);
        Self::send(request, ua, MAX_PAGE, Self::PAGE_HTTP_ERROR).await
    }

    pub(crate) async fn read_remote_rule(&self, url: &str) -> Result<Value, String> {
        let config = self.load_remote(url).await?;
        Ok(Value::Object(config.map))
    }

    async fn load_remote(&self, url: &str) -> Result<Cfg, String> {
        let text = self.fetch(url, DESKTOP_UA, MAX_CONFIG, Self::RULE_HTTP_ERROR).await?;
        Cfg::parse(&text)
    }

    /// 远程规则只解析 JSON；双字段简写仅用于明确 XBPQ 的内联 ext。
    async fn load(&self, ext: &str) -> Result<Cfg, String> {
        let ext = ext.trim();
        if ext.is_empty() {
            return Err(
                "XBPQ 是配置驱动的通用类，需要 ext 里的配置（一个配置 URL，或内联的配置 JSON 文本）。\
                 当前是内置源形态、ext 为空 ⇒ 没有任何站点可打。\
                 订阅里该类的每一个源都自带一份配置 URL，导入订阅后才有站点。"
                    .to_string(),
            );
        }
        if ext.starts_with("http://") || ext.starts_with("https://") {
            self.load_remote(ext).await
        } else {
            Cfg::parse_inline(ext)
        }
    }

    async fn category_page(&self, cfg: &Cfg, cate_id: &str, pg: u32) -> Result<CspList, String> {
        check_encoding(cfg)?;
        let tpl = cfg
            .s("分类url")
            .ok_or_else(|| "配置缺「分类url」——没有分类页模板，取不到列表".to_string())?;
        let template = CategoryTemplate::parse(tpl)?;
        cfg.check_catalogue_options()?;
        let actual = cfg.category_number(pg)?;
        let selected = if pg == 1 { template.first.unwrap_or(template.request) } else { template.request };
        let request = selected.render(ContentParams::Category(cate_id, actual))?;
        let (base, body) = self.fetch_request(request, cfg.ua(), MAX_PAGE, Self::PAGE_HTTP_ERROR).await?;
        // An empty or malformed explicit selector is not an invitation to guess.
        let parsed = if cfg.uses_default_catalogue() {
            self.http.check_url(base.as_str())?;
            default_catalogue(&base, &body).map(|items| CspList { page: pg, items, ..Default::default() })
        } else {
            parse_list(cfg, &body, pg)
        };
        parsed.map_err(|e| format!("分类 {cate_id} 第 {pg} 页：{e}"))
    }
}

impl Default for Xbpq {
    fn default() -> Self {
        Self::new()
    }
}

// ═══════════════════════════════════════════════════════════════════════
//  配置
// ═══════════════════════════════════════════════════════════════════════

/// 一份 XBPQ 配置（起始页可以是 JSON 整数或十进制字符串）
#[derive(Debug, Clone, Default)]
pub struct Cfg {
    map: serde_json::Map<String, Value>,
    context: RuleContext,
}

impl Cfg {
    fn category_number(&self, logical: u32) -> Result<u32, String> {
        let Some(start) = self.context.category_start else { return Ok(logical); };
        // The reference parses both numbers as signed Java integers. Reject
        // overflow instead of wrapping the next request to a negative page.
        i32::try_from(logical).ok().and_then(|page| (page - 1).checked_add(start))
            .and_then(|n| u32::try_from(n).ok()).ok_or_else(|| "XBPQ 分类页码超出范围".into())
    }

    fn uses_default_catalogue(&self) -> bool {
        self.map.keys().all(|key| match key.as_str() {
            "分类" | "分类url" | "请求头" | "编码" | "类型" => true,
            "起始页" | "qishiye" | "firstpage" => self.context.category_start.is_some(),
            "分类值" | "class_name" | "class_value" => !self.has_legacy_categories(),
            _ => false,
        }) && self.s("分类url").is_some() && !self.pairs("分类").is_empty()
    }

    fn has_catalogue_selectors(&self) -> bool {
        let valid = |key| self.s(key).and_then(cut_pattern).is_some();
        valid("数组") && valid("链接") && (valid("标题") || valid("副标题"))
    }

    fn check_catalogue_options(&self) -> Result<(), String> {
        if self.context.supports_extraction() || (self.context.html_k()
            && !self.map.keys().any(|key| key.starts_with("catjson") || key.starts_with("json分类")
                || matches!(key.as_str(), "cat_mode" | "分类模式" | "json数组" | "json链接" | "json标题"))
            && self.explicit_html(["数组", "链接", "标题"]))
        {
            return Ok(());
        }
        Err(Xbpq::CATALOGUE_OPTIONS_UNSUPPORTED.into())
    }

    fn check_search_options(&self) -> Result<(), String> {
        if self.context.supports_extraction() || (self.context.html_k()
            && (!self.map.contains_key("搜索模式") || self.s("搜索模式") == Some("1"))
            && !self.map.keys().any(|key| unsupported_root_search_key(key) && key != "搜索后缀")
            && self.s("搜索url").is_some_and(|url| {
                let lower = url.to_ascii_lowercase();
                !lower.contains("suggest") && !lower.contains("ajax")
            })
            && self.explicit_html(["搜索数组", "搜索链接", "搜索标题"]))
        {
            return Ok(());
        }
        Err(Xbpq::SEARCH_OPTIONS_UNSUPPORTED.into())
    }

    fn html_close_tag(suffix: &str) -> bool {
        // Some row selectors start inside a class attribute. A literal closing
        // tag still identifies the HTML boundary without guessing the left side.
        static CLOSE: OnceLock<Regex> = OnceLock::new();
        let close = CLOSE.get_or_init(|| Regex::new(
            r"\A(?:</(?i-u:a|article|aside|b|dd|div|dl|dt|em|figure|figcaption|footer|header|h[1-6]|i|li|main|nav|ol|p|picture|section|small|span|strong|table|tbody|td|th|tr|ul)>)+\z"
        ).expect("XBPQ HTML closing tags"));
        close.is_match(suffix)
    }

    fn html_rows(&self, array: &str) -> bool {
        let Some(rows) = self.s(array).and_then(cut_pattern) else { return false; };
        let [CutPart::Dynamic { pre, suf }] = rows.parts.as_slice() else { return false; };
        !rows.composite && (Self::html_close_tag(suf) || html_search_open_boundaries(pre, suf))
    }

    fn explicit_html(&self, [array, link, title]: [&str; 3]) -> bool {
        self.html_rows(array) && [link, title].iter().all(|key| self.s(key).and_then(cut_pattern).is_some_and(|pattern| {
            pattern.parts.iter().all(|part| match part {
                CutPart::Literal(_) => true,
                CutPart::Dynamic { pre, suf } => Self::html_close_tag(suf) || (pre.ends_with('>') && suf == "<")
                    || (pre.ends_with("=\"") && suf == "\"") || (pre.ends_with("='") && suf == "'"),
            })
        }))
    }

    pub(crate) fn validate_discovery_catalogue(ext: &str) -> Result<(), String> {
        let cfg = Self::parse_inline(ext)?;
        if cfg.pairs("分类").is_empty() || cfg.s("分类url").is_none() {
            return Err("XBPQ 目录需要有效的「分类」和「分类url」".into());
        }
        if !cfg.uses_default_catalogue() && !cfg.has_catalogue_selectors() {
            return Err("XBPQ 显式目录需要有效的「数组」「链接」和「标题」或「副标题」规则".into());
        }
        Ok(())
    }

    /// 解析配置文本
    ///
    /// 删除整行注释，不影响 JSON 字符串内 URL 的双斜杠。
    pub fn parse(text: &str) -> Result<Self, String> {
        if text.len() > MAX_CONFIG {
            return Err("XBPQ 配置超过大小上限".into());
        }
        let cleaned: String = text
            .lines()
            .filter(|l| !l.trim_start().starts_with("//"))
            .collect::<Vec<_>>()
            .join("\n");
        let v = crate::tvbox::parse_loose_json(&cleaned)
            .map_err(|_| "XBPQ 配置不是合法 JSON".to_string())?;
        let map = v
            .as_object()
            .ok_or_else(|| "配置顶层不是对象（应为 {键: 值}）".to_string())?
            .clone();
        if map.is_empty() {
            return Err("配置是空对象（没有任何键）".to_string());
        }
        let context = match map.get("分类url").and_then(Value::as_str) {
            Some(template) => RuleContext {
                options_raw: CategoryTemplate::parse(template.trim())?.options_raw.to_string(),
                category_start: RuleContext::category_start(&map)?,
            },
            None => RuleContext::default(),
        };
        Ok(Self { map, context })
    }

    fn parse_inline(ext: &str) -> Result<Self, String> {
        if ext.len() > MAX_CONFIG { return Err("XBPQ 配置超过大小上限".into()); }
        if !is_inline_catalogue(ext) { return Self::parse(ext); }
        let map = inline_catalogue(ext.trim()).ok_or("XBPQ 内联分类配置无效")?;
        Ok(Self { map, context: RuleContext::default() })
    }

    pub fn s(&self, k: &str) -> Option<&str> {
        self.map
            .get(k)
            .and_then(|v| v.as_str())
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
    }

    fn explicit_ua(header: &str) -> Option<&str> {
        let (name, value) = header.split_once('$')?;
        let value = value.trim();
        if !name.trim().eq_ignore_ascii_case("User-Agent") || value.is_empty() {
            return None;
        }
        Some(if value.eq_ignore_ascii_case("MOBILE_UA") { MOBILE_UA } else { value })
    }

    fn search_ua(&self) -> Option<&str> {
        if self.map.contains_key("search_header") { return None; }
        let Some(raw) = self.map.get("搜索请求头") else { return Some(self.ua()); };
        let header = raw.as_str()?;
        // Validate before trimming: a trailing newline is not a valid header value.
        if header.contains(['#', '@']) || header.contains("&&") || header.matches('$').count() != 1
            || !header.is_ascii() || header.chars().any(char::is_control)
        {
            return None;
        }
        Self::explicit_ua(header)
    }

    /// 配置里的请求头（`User-Agent$MOBILE_UA` 形态：名$值）
    pub fn ua(&self) -> &str {
        if let Some(h) = self.s("请求头") {
            if let Some(ua) = h.split('#').find_map(Self::explicit_ua) { return ua; }
            if h.eq_ignore_ascii_case("MOBILE_UA") || h == "手机" {
                return MOBILE_UA;
            }
            if h == "电脑" {
                return DESKTOP_UA;
            }
            if !h.contains(['$', '#']) {
                return h;
            }
        }
        if self.context.options_raw.contains('a') {
            MOBILE_UA
        } else {
            DESKTOP_UA
        }
    }

    fn has_legacy_categories(&self) -> bool {
        self.s("分类").is_some_and(|raw| raw.contains(['$', '#']))
    }

    fn paired_categories(&self) -> Option<Vec<(String, String)>> {
        if self.map.contains_key("列表分类") || self.map.contains_key("fenlei") {
            return None;
        }
        let (names, value_key) = match (self.map.get("分类"), self.map.get("class_name")) {
            (Some(Value::String(names)), None) if names.contains('&') && !self.map.contains_key("class_value") => {
                (names.as_str(), "分类值")
            }
            (None, Some(Value::String(names))) if !self.map.contains_key("分类值") => (names.as_str(), "class_value"),
            _ => return None,
        };
        if let Some(template) = self.s("分类url") {
            // CategoryTemplate already validates both origins for a first-page override.
            let category = CategoryTemplate::parse(template).ok()?;
            if category.first.is_none() {
                let (scheme, rest) = category.request.url.split_once("://")?;
                let authority = rest.split(['/', '?', '#']).next()?;
                if !matches!(scheme, "http" | "https") || authority.is_empty()
                    || authority.contains(['{', '}', '@', '%', '\\']) || authority.chars().any(char::is_whitespace)
                {
                    return None;
                }
            }
        }
        // 400XBPQ.NF uses the names as IDs only for the whole missing, empty or '*' column.
        let values = match self.map.get(value_key) {
            None => names,
            Some(Value::String(s)) if s.is_empty() || s == "*" => names,
            Some(value) => value.as_str()?,
        };
        let mut ids = values.split('&');
        let mut pairs = Vec::new();
        for name in names.split('&') {
            let id = ids.next()?;
            if name.trim().is_empty() || name.contains(['#', '$']) || name.chars().any(char::is_control)
                || id.is_empty() || !id.chars().all(|c| c.is_alphanumeric() || matches!(c, '-' | '_' | '+'))
            {
                return None;
            }
            pairs.push((name.trim().to_owned(), id.to_owned()));
        }
        ids.next().is_none().then_some(pairs)
    }

    /// `名$id#名$id` 优先，避免将既有 ID 查询串中的 `&` 误作双列分隔符。
    pub fn pairs(&self, k: &str) -> Vec<(String, String)> {
        if k == "分类" && !self.has_legacy_categories() {
            return self.paired_categories().unwrap_or_default();
        }
        let Some(raw) = self.s(k) else {
            return Vec::new();
        };
        raw.split('#')
            .filter_map(|seg| {
                let seg = seg.trim();
                if seg.is_empty() {
                    return None;
                }
                match seg.split_once('$') {
                    Some((n, id)) if !n.trim().is_empty() && !id.trim().is_empty() => {
                        Some((n.trim().to_string(), id.trim().to_string()))
                    }
                    _ => None,
                }
            })
            .collect()
    }

    /// 编码（只支持 UTF-8；其它值由调用方报可读 Err）
    pub fn encoding(&self) -> &str {
        self.s("编码").unwrap_or("UTF-8")
    }
}

#[derive(Debug, Clone, Default)]
struct RuleContext {
    options_raw: String,
    category_start: Option<i32>,
}

impl RuleContext {
    fn category_start(map: &serde_json::Map<String, Value>) -> Result<Option<i32>, String> {
        let mut values = ["起始页", "qishiye", "firstpage"].into_iter().filter_map(|key| map.get(key));
        let Some(value) = values.next() else { return Ok(None); };
        if values.next().is_some() { return Err("XBPQ 起始页配置重复".into()); }
        let start = match value {
            Value::Number(n) => n.as_u64().and_then(|n| i32::try_from(n).ok()),
            Value::String(s) if s.trim().bytes().all(|b| b.is_ascii_digit()) => s.trim().parse().ok(),
            _ => None,
        };
        start.map(Some).ok_or_else(|| "XBPQ 起始页必须是非负整数且不超出范围".into())
    }

    fn supports_extraction(&self) -> bool {
        // The reference checks m0 only during playback. A bare m does not
        // change extraction; keep its accepted combinations exact.
        if matches!(self.options_raw.as_str(), "m" | "ma" | "am") {
            return true;
        }
        // k needs a separate selector check for each stage.
        let mut rest = self.options_raw.as_str();
        while !rest.is_empty() {
            let Some(next) = rest.strip_prefix('a').or_else(|| rest.strip_prefix("m0")) else {
                return false;
            };
            rest = next;
        }
        true
    }

    fn html_k(&self) -> bool {
        matches!(self.options_raw.as_str(), "k" | "ak" | "ka")
    }

    fn check_html_response(&self, body: &str) -> Result<(), String> {
        if self.html_k() && crate::tvbox::strip_jsonp(body.trim_start_matches('\u{feff}').trim())
            .trim_start().starts_with(['{', '['])
        {
            return Err("XBPQ 当前选项仅支持 HTML 列表".into());
        }
        Ok(())
    }

    fn check_play(&self) -> Result<(), String> {
        if !self.options_raw.contains("m0") {
            Ok(())
        } else {
            // The reference disables one MacPlayer branch. This implementation
            // has no equivalent branch oracle, so m0 remains a capability limit.
            Err(Xbpq::PLAY_OPTIONS_UNSUPPORTED.into())
        }
    }
}

// This is an inline value, not a relative rule URL. It must never identify an
// unknown adapter as XBPQ: the two category fields alone are not distinctive.
pub(crate) fn is_inline_catalogue(ext: &str) -> bool {
    let ext = ext.trim();
    if ext.starts_with(['{', '[', '/']) || ext.starts_with("http://") || ext.starts_with("https://") {
        return false;
    }
    ext.split(',').take(2).any(|field| {
        let key = field.split(':').next().unwrap_or_default().trim();
        !key.contains(['/', '?', '#']) && urlencoding::decode(key).is_ok_and(|name| {
            matches!(name.trim(), "分类url" | "分类")
        })
    })
}

fn inline_catalogue(ext: &str) -> Option<serde_json::Map<String, Value>> {
    let mut fields = ext.split(',');
    let (url_key, template) = fields.next()?.split_once(':')?;
    let (category_key, categories) = fields.next()?.split_once(':')?;
    // Split delimiters before decoding. Unlike form data, '+' is literal and
    // the absolute URL already has its own escaping, including %2F and %25.
    if fields.next().is_some()
        || urlencoding::decode(url_key).ok()? != "分类url"
        || urlencoding::decode(category_key).ok()? != "分类"
        || !template.contains("{cateId}") || template.contains(['#', '\\', ';'])
        || template.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return None;
    }
    CategoryTemplate::parse(template).ok()?;
    let (scheme, rest) = template.split_once("://")?;
    let authority = rest.split(['/', '?']).next()?;
    if !matches!(scheme, "http" | "https") || authority.is_empty() || authority.contains(['{', '}', '%', '@']) {
        return None;
    }
    for suffix in template.split('%').skip(1) {
        if !suffix.get(..2)?.bytes().all(|b| b.is_ascii_hexdigit()) { return None; }
    }
    let sample = ContentParams::Category("1", 1).render(template, ContentPart::Url);
    if sample.contains(['{', '}']) || !crate::source_discovery::public_url(&reqwest::Url::parse(&sample).ok()?) {
        return None;
    }
    let mut pairs = Vec::new();
    for pair in categories.split('#') {
        let (name, id) = pair.split_once('$')?;
        let name = urlencoding::decode(name).ok()?;
        let id = urlencoding::decode(id).ok()?;
        if name.trim().is_empty() || name.contains(['#', '$', '%', ',', ':']) || name.chars().any(char::is_control)
            || id.is_empty() || !id.chars().all(|c| c.is_alphanumeric() || matches!(c, '-' | '_' | '+'))
        {
            return None;
        }
        pairs.push(format!("{name}${id}"));
    }
    Some(serde_json::Map::from_iter([
        ("分类url".to_owned(), Value::from(template)),
        ("分类".to_owned(), Value::from(pairs.join("#"))),
    ]))
}

pub(crate) fn matches_inline_config(ext: &str) -> bool {
    if !ext.trim_start().starts_with('{') {
        return false;
    }
    let Ok(config) = Cfg::parse(ext) else { return false };
    !config.pairs("分类").is_empty()
        && config.s("分类url").is_some_and(|pattern| {
            CategoryTemplate::parse(pattern).is_ok_and(|template|
                template.request.render(ContentParams::Category("1", 1)).is_ok())
        })
        && config.has_catalogue_selectors()
        && config.s("播放链接").and_then(cut_pattern).is_some()
        && check_encoding(&config).is_ok()
}

fn unsupported_root_search_key(key: &str) -> bool {
    if key.starts_with("搜索") {
        return !matches!(key, "搜索模式" | "搜索url" | "搜索数组" | "搜索标题"
            | "搜索链接" | "搜索副标题" | "搜索图片" | "搜索请求头");
    }
    // Alternative spellings can select another mode or a second extraction pass.
    ["ss", "sousuo", "sea_", "search_", "json搜索"].iter().any(|prefix| key.starts_with(prefix))
        || matches!(key, "searchUrl" | "jsid" | "jsname" | "jspic" | "jsonid" | "jsonname" | "jsonpic")
}

fn root_search_url(cfg: &Cfg, path: &str) -> Option<String> {
    let lower = path.to_ascii_lowercase();
    if lower.contains("suggest") || lower.contains("ajax")
        || (cfg.map.contains_key("搜索模式") && cfg.s("搜索模式") != Some("1"))
        || cfg.map.keys().any(|key| unsupported_root_search_key(key))
    {
        return None;
    }
    root_content_url(cfg, path)
}

fn root_detail_url(cfg: &Cfg, id: &str) -> Option<String> {
    // An empty affix is the reference default. Do not guess how to apply an alias.
    let affixes = [
        "链接前缀", "列表链接前缀", "ljqianzhui", "cat_prefix",
        "链接后缀", "列表链接后缀", "ljhouzhui", "cat_suffix",
        "搜索链接前缀", "ssljqianzhui", "search_prefix",
        "ssljhouzhui", "search_suffix",
    ];
    if !cfg.has_catalogue_selectors() || id.contains(['{', '}'])
        || affixes.iter().any(|key| cfg.map.get(*key).is_some_and(|v| v.as_str() != Some("")))
        || (cfg.map.get("搜索链接后缀").is_some_and(|v| v.as_str() != Some(""))
            && SuggestSearch::from_config(cfg).is_none())
    {
        return None;
    }
    // Validate escapes and dot segments without decoding the ID sent to the server.
    for suffix in id.split('%').skip(1) {
        if !suffix.get(..2)?.bytes().all(|b| b.is_ascii_hexdigit()) { return None; }
    }
    let (path, query) = id.split_once('?').unwrap_or((id, ""));
    let path = urlencoding::decode(path).ok()?;
    if path.chars().any(char::is_control) || urlencoding::decode(query).ok()?.chars().any(char::is_control)
        || path.starts_with("//")
        || path.contains(['\\', ';', '|']) || path.split('/').any(|part| matches!(part, "." | ".."))
    {
        return None;
    }
    root_content_url(cfg, id)
}

fn root_content_url(cfg: &Cfg, path: &str) -> Option<String> {
    if !path.starts_with('/') || path.starts_with("//") || path.contains(['\\', ';', '#', '|'])
        || path.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return None;
    }
    let home = cfg.s("主页url")?;
    let (_, host) = home.split_once("://")?;
    if host.strip_suffix('/').unwrap_or(host).contains(['/', '\\', '@', '{', '}', '%', '?', '#'])
        || home.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return None;
    }
    let home = reqwest::Url::parse(home).ok()?;
    let category = CategoryTemplate::parse(cfg.s("分类url")?).ok()?.request;
    let (_, rest) = category.url.split_once("://")?;
    let authority = rest.split(['/', '?', '#']).next()?;
    if authority.is_empty() || authority.contains(['{', '}', '@', '%', '\\']) {
        return None;
    }
    let sample = category.render(ContentParams::Category("1", 1)).ok()?;
    if !crate::source_discovery::public_url(&home)
        || reqwest::Url::parse(&sample.url).ok()?.origin() != home.origin()
    {
        return None;
    }
    // URL joining before substitution would escape placeholders in the path.
    Some(format!("{}{path}", home.origin().ascii_serialization()))
}

fn html_search_open_boundaries(pre: &str, suffix: &str) -> bool {
    // The left delimiter can end inside a quoted attribute. The right one
    // must be a complete literal tag, not a fragment or a composite rule.
    static TAG: OnceLock<Regex> = OnceLock::new();
    let tag = TAG.get_or_init(|| Regex::new(concat!(
        r"\A<(?i-u:a|article|aside|b|br|dd|div|dl|dt|em|figure|figcaption|footer|header|h[1-6]|i|img|li|main|nav|ol|p|picture|section|small|span|strong|table|tbody|td|th|tr|ul)",
        r#"(?:[ \t]+(?i-u:class|id|role|title|alt|data-[a-z0-9_-]+|aria-[a-z0-9_-]+)[ \t]*=[ \t]*(?:"[^"<>+*]*"|'[^'<>+*]*'))*[ \t]*>\z"#,
    )).expect("XBPQ HTML search delimiter"));
    tag.is_match(suffix) && !suffix.contains("&&") && (tag.is_match(pre)
        || tag.is_match(&format!("{pre}>")) || tag.is_match(&format!("{pre}\">"))
        || tag.is_match(&format!("{pre}'>")))
}

struct SuggestSearch<'a> {
    template: String,
    detail_prefix: String,
    detail_suffix: &'a str,
}

impl<'a> SuggestSearch<'a> {
    fn from_config(cfg: &'a Cfg) -> Option<Self> {
        cfg.search_ua()?;
        if !cfg.context.supports_extraction()
            || (cfg.map.contains_key("搜索模式") && cfg.s("搜索模式") != Some("0"))
            || cfg.map.keys().any(|key| match key.as_str() {
                "搜索url" | "搜索模式" | "搜索后缀" | "搜索链接后缀" | "搜索请求头" => false,
                _ => key.starts_with("搜索") || unsupported_root_search_key(key),
            })
        {
            return None;
        }
        let home = root_content_url(cfg, "/")?;
        let raw = cfg.s("搜索url")?;
        let path = raw.strip_prefix(&home).or_else(|| raw.strip_prefix('/'))?;
        let (endpoint, query) = path.split_once('?')?;
        if !matches!(endpoint, "ajax/suggest" | "index.php/ajax/suggest")
            || !query.split('&').any(|part| part == "wd={wd}")
            || query.matches("{wd}").count() != 1 || query.contains([';', '#', '\\', '|'])
            || query.chars().any(|c| c.is_control() || c.is_whitespace())
        {
            return None;
        }
        let template = format!("{home}{path}");
        let sample = ContentRequest::parse(&template, ContentParams::Search("text", 1)).ok()?;
        let url = reqwest::Url::parse(&sample.url).ok()?;
        if url.query_pairs().filter(|(key, _)| key == "wd").count() != 1 { return None; }
        // The reference uses 搜索后缀 before the JSON id, 搜索链接后缀 after it.
        let prefix = cfg.s("搜索后缀")?;
        if !prefix.starts_with('/') || prefix.contains("//")
            || !prefix.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'/' | b'-' | b'_'))
        {
            return None;
        }
        let detail_suffix = match cfg.map.get("搜索链接后缀") {
            None => "",
            Some(Value::String(s)) if s.is_empty() || s.strip_prefix('.').is_some_and(|ext|
                !ext.is_empty() && ext.bytes().all(|b| b.is_ascii_alphanumeric())) => s.as_str(),
            _ => return None,
        };
        Some(Self { template, detail_prefix: root_content_url(cfg, prefix)?, detail_suffix })
    }

    fn parse(&self, base: &reqwest::Url, body: &str) -> Result<Vec<CspItem>, String> {
        let invalid = "XBPQ 搜索响应缺少有效的 JSON 列表";
        let value: Value = serde_json::from_str(body.trim_start_matches('\u{feff}')).map_err(|_| invalid)?;
        if let Some(code) = value.get("code") {
            if !matches!(code.as_u64(), Some(1 | 200)) && !matches!(code.as_str(), Some("1" | "200")) {
                return Err("XBPQ 搜索接口返回失败".into());
            }
        }
        let list = value.get("list").and_then(Value::as_array).ok_or(invalid)?;
        if list.is_empty() { return Ok(Vec::new()); }
        let parse_suggest = |v: &Value, id_fn: &dyn Fn(&str) -> Option<String>, pic_fn: &dyn Fn(&str) -> Option<String>| -> Vec<CspItem> {
            v.get("list").and_then(Value::as_array).map(|arr| {
                arr.iter().filter_map(|item| {
                    let raw_id = item.get("id").and_then(|x| x.as_str().map(str::to_string).or_else(|| x.as_i64().map(|n| n.to_string())))?;
                    let id = id_fn(&raw_id)?;
                    let title = item.get("name").and_then(Value::as_str).unwrap_or("").trim().to_string();
                    if title.is_empty() { return None; }
                    let cover = item.get("pic").and_then(Value::as_str).and_then(pic_fn);
                    Some(CspItem { id, title, cover, subtitle: None })
                }).collect()
            }).unwrap_or_default()
        };
        let items = parse_suggest(&value, &|raw| {
            let id = raw.trim();
            if id.is_empty() || !id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_')) {
                return None;
            }
            Some(format!("{}{id}{}", self.detail_prefix, self.detail_suffix))
        }, &|raw| {
            let pic = raw.trim();
            if pic.is_empty() { return None; }
            catalogue_url(base, pic, false)
        });
        if items.is_empty() { return Err(invalid.into()); }
        Ok(items)
    }
}

const SEARCH_KEYS: [&str; 5] = ["搜索数组", "搜索链接", "搜索标题", "搜索副标题", "搜索图片"];
const CATALOGUE_KEYS: [&str; 5] = ["数组", "链接", "标题", "副标题", "图片"];

fn search_template(cfg: &Cfg) -> Option<(Cow<'_, str>, [&'static str; 5])> {
    let raw = cfg.s("搜索url")?;
    let template = if raw.starts_with('/') {
        Cow::Owned(root_search_url(cfg, raw)?)
    } else {
        Cow::Borrowed(raw)
    };
    if cfg.s("搜索模式").is_some_and(|mode| mode != "1")
        || cfg.search_ua().is_none()
        || cfg.s("搜索二次截取").is_some()
        || cfg.s("搜索链接前缀").is_some()
    {
        return None;
    }
    let request = split_content_template(&template).ok()?;
    if cfg.s("搜索后缀").is_some() {
        // This field belongs to JSON IDs; explicit HTML rules do not consume it.
        let lower_url = request.url.to_ascii_lowercase();
        let html_array = cfg.s("搜索数组")
            .and_then(split_keyword_filter)
            .map(|(pattern, _)| pattern)
            .and_then(|spec| spec.split_once("&&"))
            .is_some_and(|(pre, suffix)| {
                (pre.rfind('<')
                    .and_then(|start| pre.as_bytes().get(start + 1))
                    .is_some_and(u8::is_ascii_alphabetic)
                    && suffix.contains("</")) || html_search_open_boundaries(pre, suffix)
            });
        if cfg.s("搜索模式") != Some("1")
            || lower_url.contains("suggest")
            || lower_url.contains("ajax")
            || cfg.s("搜索链接后缀").is_some()
            || !html_array
        {
            return None;
        }
    }
    let (_, template_path) = request.url.split_once("://")?;
    let authority = template_path.split(['/', '?', '#']).next()?;
    if authority.contains(['{', '}']) || !template.contains("{wd}") {
        return None;
    }
    request.render(ContentParams::Search("text", 1)).ok()?;
    if SEARCH_KEYS.iter().any(|key| cfg.map.contains_key(*key)) {
        return SEARCH_KEYS[..3].iter().all(|key| cfg.s(key).and_then(cut_pattern).is_some())
            .then_some((template, SEARCH_KEYS));
    }
    // A mode-1 rule can use the catalogue as a whole. Never fill gaps in a partial search rule.
    let url = request.url.to_ascii_lowercase();
    if cfg.s("搜索模式") != Some("1") || !cfg.context.options_raw.is_empty()
        || url.contains("suggest") || cfg.pairs("分类").is_empty()
        || cfg.s("分类url").is_none() || !cfg.html_rows("数组")
        || cfg.map.keys().any(|key| match key.as_str() {
            "搜索后缀" => cfg.map[key].as_str() != Some(""),
            "分类模式" | "cat_mode" | "json数组" | "json链接" | "json标题" => true,
            _ => unsupported_root_search_key(key) || key.starts_with("catjson") || key.starts_with("json分类"),
        })
        || CATALOGUE_KEYS.iter().any(|key| cfg.s(key).is_some_and(|s| s.contains("||")))
        || !["标题", "链接"].iter().all(|key| cfg.s(key).and_then(cut_pattern).is_some())
    {
        return None;
    }
    // AJAX can return an HTML fragment. Require a same-origin HTML GET,
    // not just a query parameter or a host containing the marker.
    if url.contains("ajax") {
        let home = root_content_url(cfg, "/")?;
        let (path, query) = url.strip_prefix(&home)?.split_once('?')?;
        if request.body.is_some() || !path.contains("ajax") || !path.ends_with(".html")
            || !query.contains("{wd}")
        {
            return None;
        }
    }
    Some((template, CATALOGUE_KEYS))
}

struct CategoryTemplate<'a> {
    request: ContentTemplate<'a>,
    first: Option<ContentTemplate<'a>>,
    options_raw: &'a str,
}

impl<'a> CategoryTemplate<'a> {
    fn parse(template: &'a str) -> Result<Self, String> {
        if template.contains(";;") && template.contains(";post;") {
            return Err("XBPQ 不支持分类选项与 POST 请求指令混排".into());
        }
        let (request, options_raw) = template.split_once(";;").unwrap_or((template, ""));
        let mut request = split_content_template(request)?;
        // Only a bracketed absolute URL introduces a first-page template.
        // IPv6 authorities, filters[] and brackets in a POST body are literal.
        static FIRST: OnceLock<Regex> = OnceLock::new();
        let marker = FIRST.get_or_init(|| Regex::new(r"(?i)\[\s*(?:firstPage\s*=|https?:|//|[a-z][a-z0-9+.\-]*://)").unwrap());
        let Some(start) = marker.find(request.url) else {
            return Ok(Self { request, first: None, options_raw });
        };
        let invalid = "XBPQ 分类首屏与分页模板必须是有效的同源公开 HTTP 地址";
        let (later, suffix) = request.url.split_at(start.start());
        let first = suffix[1..].strip_suffix(']').ok_or(invalid)?;
        let first = first.strip_prefix("firstPage=").unwrap_or(first);
        if request.body.is_some() || marker.is_match(first) { return Err(invalid.into()); }
        let endpoint = |raw: &str| -> Option<reqwest::Url> {
            let (_, rest) = raw.split_once("://")?;
            let authority = rest.split(['/', '?', '#']).next()?;
            let mut bracket = false;
            for byte in raw.bytes() {
                match byte {
                    b'[' if !bracket => bracket = true,
                    b']' if bracket => bracket = false,
                    b'[' | b']' => return None,
                    _ => (),
                }
            }
            if bracket || authority.is_empty() || authority.contains(['@', '%', '{', '}'])
                || raw.contains(['#', '\\', '|']) || raw.chars().any(|c| c.is_control() || c.is_whitespace())
                || raw.split('%').skip(1).any(|part| !part.get(..2).is_some_and(|s| s.bytes().all(|b| b.is_ascii_hexdigit())))
            { return None; }
            let sample = ContentTemplate { url: raw, body: None }.render(ContentParams::Category("1", 1)).ok()?;
            if sample.url.contains(['{', '}']) { return None; }
            let url = reqwest::Url::parse(&sample.url).ok()?;
            let mapped = url.host_str()?.trim_matches(['[', ']']).parse::<std::net::Ipv6Addr>()
                .is_ok_and(|ip| ip.to_ipv4_mapped().is_some());
            (!mapped && crate::source_discovery::public_url(&url)).then_some(url)
        };
        if endpoint(later).ok_or(invalid)?.origin() != endpoint(first).ok_or(invalid)?.origin() {
            return Err(invalid.into());
        }
        request.url = later;
        Ok(Self { request, first: Some(ContentTemplate { url: first, body: None }), options_raw })
    }
}

#[derive(Clone, Copy)]
struct ContentTemplate<'a> {
    url: &'a str,
    body: Option<&'a str>,
}

impl ContentTemplate<'_> {
    fn render(self, params: ContentParams<'_>) -> Result<ContentRequest, String> {
        ContentRequest::from_template(self, params)
    }
}

enum ContentBody {
    Get,
    Form(Vec<(String, String)>),
    Json(Value),
}

struct ContentRequest {
    url: String,
    body: ContentBody,
}

#[derive(Clone, Copy)]
enum ContentParams<'a> {
    Literal,
    Category(&'a str, u32),
    Search(&'a str, u32),
}

#[derive(Clone, Copy)]
enum ContentPart {
    Url,
    Form,
    Json,
}

impl ContentParams<'_> {
    fn render(self, template: &str, part: ContentPart) -> String {
        static PLACEHOLDERS: OnceLock<Regex> = OnceLock::new();
        let placeholders = PLACEHOLDERS.get_or_init(|| Regex::new(
            r"\{(?:wd|pg|cateId|catePg|area|by|class|lang|letter|year)\}"
        ).expect("xbpq request placeholders"));
        placeholders.replace_all(template, |capture: &regex::Captures<'_>| {
            let value = match (self, &capture[0]) {
                (Self::Category(id, _), "{cateId}") => Some(id.to_string()),
                (Self::Category(_, pg), "{catePg}" | "{pg}") => Some(pg.to_string()),
                (Self::Search(_, pg), "{pg}") => Some(pg.max(1).to_string()),
                (Self::Category(_, _), "{area}" | "{by}" | "{class}" | "{lang}" | "{letter}" | "{year}") => Some(String::new()),
                (Self::Search(keyword, _), "{wd}") => Some(match part {
                    ContentPart::Url => urlencoding::encode(keyword).into_owned(),
                    _ => keyword.to_string(),
                }),
                _ => None,
            };
            match (value, part) {
                (Some(value), ContentPart::Json) => {
                    let quoted = serde_json::to_string(&value).expect("JSON string encoding");
                    quoted[1..quoted.len() - 1].to_string()
                }
                (Some(value), _) => value,
                (None, _) => capture[0].to_string(),
            }
        }).into_owned()
    }
}

fn split_content_template(template: &str) -> Result<ContentTemplate<'_>, String> {
    let (url, body) = match template.split_once(";post;") {
        Some((url, body)) => (url.trim(), Some(body.trim())),
        None => (template.trim(), None),
    };
    if url.contains(";;") {
        return Err("XBPQ 不支持此请求方言".into());
    }
    Ok(ContentTemplate { url, body })
}

fn check_search_placeholders(template: &str) -> Result<(), String> {
    if template.replace("{wd}", "").replace("{pg}", "").contains(['{', '}']) {
        return Err("XBPQ 搜索包含不支持的占位符".into());
    }
    Ok(())
}

fn json_has_unfilled_placeholders(value: &Value) -> bool {
    match value {
        Value::String(value) => value.contains(['{', '}']),
        Value::Array(values) => values.iter().any(json_has_unfilled_placeholders),
        Value::Object(values) => values.iter().any(|(key, value)|
            key.contains(['{', '}']) || json_has_unfilled_placeholders(value)),
        _ => false,
    }
}

fn parse_request_json(body: &str) -> Result<Value, String> {
    serde_json::from_str::<Value>(body).ok().filter(Value::is_object)
        .ok_or_else(|| "XBPQ POST 请求体必须是合法 JSON 对象".into())
}

impl ContentRequest {
    fn parse(template: &str, params: ContentParams<'_>) -> Result<Self, String> {
        // Parse request boundaries before inserting parameters: a keyword must
        // never introduce a method delimiter or another form field.
        split_content_template(template)?.render(params)
    }

    fn from_template(template: ContentTemplate<'_>, params: ContentParams<'_>) -> Result<Self, String> {
        let ContentTemplate { url: url_template, body: body_template } = template;
        let search = matches!(params, ContentParams::Search(..));
        if search {
            check_search_placeholders(url_template)?;
        }
        let url = params.render(url_template, ContentPart::Url);
        let parsed = reqwest::Url::parse(&url).map_err(|_| "XBPQ 请求地址无效")?;
        if !matches!(parsed.scheme(), "http" | "https") || parsed.host_str().is_none()
            || !parsed.username().is_empty() || parsed.password().is_some()
            || (search && parsed.fragment().is_some())
        {
            return Err("XBPQ 请求地址必须是有效的 HTTP 地址".into());
        }
        let body = match body_template {
            None => ContentBody::Get,
            Some(body) if body.starts_with('{') => {
                if search {
                    let sample = parse_request_json(&ContentParams::Search("text", 1)
                        .render(body, ContentPart::Json))?;
                    if json_has_unfilled_placeholders(&sample) {
                        return Err("XBPQ 搜索包含不支持的占位符".into());
                    }
                }
                ContentBody::Json(parse_request_json(&params.render(body, ContentPart::Json))?)
            }
            Some(body) => {
                let mut fields: Vec<(String, String)> = Vec::new();
                for field in body.split('&').filter(|_| !body.is_empty()) {
                    let (key, value) = field.split_once('=')
                        .filter(|(key, _)| !key.is_empty())
                        .ok_or("XBPQ POST 表单字段必须是非空键与值的 key=value 形式")?;
                    if search {
                        check_search_placeholders(key)?;
                        check_search_placeholders(value)?;
                    }
                    let key = params.render(key, ContentPart::Form);
                    let value = params.render(value, ContentPart::Form);
                    if key.is_empty() {
                        return Err("XBPQ POST 表单字段的键不能为空".into());
                    }
                    if let Some((_, previous)) = fields.iter_mut().find(|(name, _)| *name == key) {
                        *previous = value;
                    } else {
                        fields.push((key, value));
                    }
                }
                ContentBody::Form(fields)
            }
        };
        Ok(Self { url, body })
    }
}

// ═══════════════════════════════════════════════════════════════════════
//  取值方言（纯函数，全部可离线测）
// ═══════════════════════════════════════════════════════════════════════

struct KeywordFilter<'a> {
    keywords: Cow<'a, str>,
    exclude: bool,
}

fn split_keyword_filter(spec: &str) -> Option<(&str, Option<KeywordFilter<'_>>)> {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| Regex::new(r"\[不?包含:").expect("xbpq keyword filter"));
    let Some(marker) = re.find(spec) else { return Some((spec, None)); };
    let pattern = &spec[..marker.start()];
    let keywords = spec[marker.end()..].strip_suffix(']')?;
    let keywords = if keywords.contains(r"\+") {
        Cow::Owned(keywords.replace(r"\+", "+"))
    } else {
        Cow::Borrowed(keywords)
    };
    let exclude = marker.as_str() == "[不包含:";
    // Only one terminal text filter. Numeric exclusions can be array positions or ranges.
    if pattern.ends_with('\\') || keywords.contains(['[', ']', '\\', '\n', '\r'])
        || keywords.split('#').any(|word| {
            let word = word.trim();
            word.is_empty() || (exclude && word.bytes().all(|b| b.is_ascii_digit() || b == b'-'))
        })
    {
        return None;
    }
    Some((pattern, Some(KeywordFilter { keywords, exclude })))
}

/// 找「前标记」的起始位置与结束位置（`*` 是通配）
fn find_pre(text: &str, pre: &str) -> Option<(usize, usize)> {
    if !pre.contains('*') {
        let i = text.find(pre)?;
        return Some((i, i + pre.len()));
    }
    let pat = regex::escape(pre).replace(r"\*", ".*?");
    let re = Regex::new(&pat).ok()?;
    let m = re.find(text)?;
    Some((m.start(), m.end()))
}

enum CutPart {
    Literal(String),
    Dynamic { pre: String, suf: String },
}

struct CutPattern<'a> {
    parts: Vec<CutPart>,
    filter: Option<KeywordFilter<'a>>,
    composite: bool,
}

impl CutPattern<'_> {
    fn accepts(&self, value: &str) -> bool {
        self.filter.as_ref().is_none_or(|filter| {
            filter.keywords.split('#').any(|word| value.contains(word)) != filter.exclude
        })
    }
}

fn split_cut_parts(spec: &str) -> (Vec<String>, bool) {
    let mut parts = Vec::new();
    let mut current = String::new();
    let mut chars = spec.chars().peekable();
    let mut composite = false;

    while let Some(ch) = chars.next() {
        if ch == '\\' {
            let mut count = 1;
            while chars.peek() == Some(&'\\') {
                chars.next();
                count += 1;
            }
            if chars.peek() == Some(&'+') {
                chars.next();
                // XBPQ consumes the final backslash as the escape; prior slashes remain literal.
                current.push_str(&"\\".repeat(count - 1));
                current.push('+');
            } else {
                current.push_str(&"\\".repeat(count));
            }
        } else if ch == '+' {
            parts.push(std::mem::take(&mut current));
            composite = true;
        } else {
            current.push(ch);
        }
    }
    parts.push(current);
    (parts, composite)
}

fn cut_pattern(spec: &str) -> Option<CutPattern<'_>> {
    let (spec, filter) = split_keyword_filter(spec)?;
    let (segments, composite) = split_cut_parts(spec);
    let mut parts = Vec::new();

    for segment in segments {
        if segment.is_empty() && composite {
            continue;
        }
        if let Some((pre, suf)) = segment.split_once("&&") {
            if pre.is_empty() || suf.is_empty() {
                return None;
            }
            parts.push(CutPart::Dynamic { pre: pre.to_string(), suf: suf.to_string() });
        } else {
            let literal = segment.trim();
            if !literal.is_empty() {
                parts.push(CutPart::Literal(literal.to_string()));
            }
        }
    }

    if !parts.iter().any(|part| matches!(part, CutPart::Dynamic { .. })) {
        return None;
    }
    Some(CutPattern { parts, filter, composite })
}

fn cut_capture<'a>(text: &'a str, pre: &str, suf: &str) -> Option<&'a str> {
    let (_, mend) = find_pre(text, pre)?;
    let rest = text.get(mend..)?;
    let end = rest.find(suf)?;
    Some(&rest[..end])
}

/// `A&&B` 取一段；支持未转义 `+` 组合、`*` 通配和结果关键词过滤。
pub fn cut(text: &str, spec: &str) -> Option<String> {
    let pattern = cut_pattern(spec)?;
    if !pattern.composite {
        let Some(CutPart::Dynamic { pre, suf }) = pattern.parts.first() else {
            return None;
        };
        let value = cut_capture(text, pre, suf)?;
        return pattern.accepts(value).then(|| value.to_owned());
    }

    let mut value = String::new();
    let mut has_dynamic_content = false;
    for part in &pattern.parts {
        match part {
            CutPart::Literal(literal) => value.push_str(literal),
            CutPart::Dynamic { pre, suf } => {
                let capture = cut_capture(text, pre, suf)?.trim();
                if !capture.is_empty() {
                    has_dynamic_content = true;
                    value.push_str(capture);
                }
            }
        }
    }
    if !has_dynamic_content || !pattern.accepts(&value) {
        return None;
    }
    Some(value)
}

/// 普通规则取出所有匹配；组合规则最多返回一个结果
pub fn cut_all(text: &str, spec: &str) -> Vec<String> {
    let Some(pattern) = cut_pattern(spec) else {
        return Vec::new();
    };
    if pattern.composite {
        return cut(text, spec).into_iter().collect();
    }
    let Some(CutPart::Dynamic { pre, suf }) = pattern.parts.first() else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let mut pos = 0usize;
    while pos < text.len() {
        let Some((_, mend)) = find_pre(&text[pos..], pre) else {
            break;
        };
        let abs_start = pos + mend;
        let Some(rel_end) = text[abs_start..].find(suf) else {
            break;
        };
        let abs_end = abs_start + rel_end;
        let val = &text[abs_start..abs_end];
        if pattern.accepts(val) {
            out.push(val.to_string());
        }
        pos = abs_end + suf.len();
    }
    out
}

/// 把 `分类url` 模板里的占位符换掉
///
/// ```text
/// {cateId} {catePg} —— 分类与页码占位符
/// {area} {by} {class} {lang} {letter} {year} —— 影视站配置里的筛选位（无筛选时留空）
/// {pg} —— 少数配置用它指页码
/// ```
pub fn fill_url(tpl: &str, cate_id: &str, pg: u32) -> String {
    let mut u = tpl
        .replace("{cateId}", cate_id)
        .replace("{catePg}", &pg.max(1).to_string())
        .replace("{pg}", &pg.max(1).to_string());
    for k in ["{area}", "{by}", "{class}", "{lang}", "{letter}", "{year}"] {
        u = u.replace(k, "");
    }
    u
}

// ═══════════════════════════════════════════════════════════════════════
//  解析（纯函数，测试使用脱敏回放）
// ═══════════════════════════════════════════════════════════════════════

/// 先还原 JSON 中转义的斜杠，否则 URL 无法匹配配置中未转义的标记。
fn json_unescape_slash(s: &str) -> String {
    s.replace(r"\/", "/")
}

fn catalogue_attr(attrs: &str, key: &str) -> Option<String> {
    static ATTR: OnceLock<Regex> = OnceLock::new();
    let re = ATTR.get_or_init(|| Regex::new(
        r#"[ \t\r\n]+([a-zA-Z0-9_:-]+)[ \t\r\n]*=[ \t\r\n]*(?:"([^"]*)"|'([^']*)'|([^ \t\r\n"'=<>`]+))"#
    ).unwrap());
    let mut matches = re.captures_iter(attrs).filter(|c| c[1].eq_ignore_ascii_case(key));
    let capture = matches.next()?;
    if matches.next().is_some() { return None; }
    let value = (2..=4).find_map(|i| capture.get(i))?.as_str().trim();
    (!value.is_empty()).then(|| crate::tvbox::decode_entities(value))
}

fn catalogue_url(base: &reqwest::Url, raw: &str, detail: bool) -> Option<String> {
    if raw.starts_with(['#', '?']) || raw.contains(['\\', ';']) || raw.chars().any(char::is_control) {
        return None;
    }
    let mut url = base.join(raw).ok()?;
    if !matches!(url.scheme(), "http" | "https") || !url.username().is_empty() || url.password().is_some() {
        return None;
    }
    if url.origin() != base.origin() && (detail || !crate::source_discovery::public_url(&url)) {
        return None;
    }
    if detail && (url.path() == "/" || url.path() == base.path()
        || ["script", "read", "/hot/", ".xml", ".js", "=http"].iter().any(|s| raw.contains(s)))
    {
        return None;
    }
    url.set_fragment(None);
    Some(url.into())
}

fn visible_html(html: &str) -> std::borrow::Cow<'_, str> {
    static INERT: OnceLock<Regex> = OnceLock::new();
    let inert = INERT.get_or_init(|| Regex::new(
        r"(?s)<!--.*?(?:-->|$)|<(?i-u:script|style|template|textarea)(?:[ \t\r\n][^>]*)?>.*?(?:</(?i-u:script|style|template|textarea)>|$)"
    ).unwrap());
    inert.replace_all(html, "")
}

fn html_links() -> &'static Regex {
    static LINK: OnceLock<Regex> = OnceLock::new();
    LINK.get_or_init(|| Regex::new(r#"(?s)<a([ \t\r\n](?:[^<>"']|"[^"]*"|'[^']*')*)>(.*?)</a>"#).unwrap())
}

// 400XBPQ.H defaults: a[href], title/alt/text, data-original/src. Unlike an
// explicit selector, a lone image link is not enough evidence of a video.
fn default_catalogue(base: &reqwest::Url, html: &str) -> Result<Vec<CspItem>, String> {
    static CARD: OnceLock<Regex> = OnceLock::new();
    static IMAGE: OnceLock<Regex> = OnceLock::new();
    let cards = CARD.get_or_init(|| Regex::new(r"(?s)<li(?:[ \t\r\n][^>]*)?>(.*?)</li>").unwrap());
    let links = html_links();
    let images = IMAGE.get_or_init(|| Regex::new(r#"<img([ \t\r\n](?:[^<>"']|"[^"]*"|'[^']*')*)>"#).unwrap());
    let html = visible_html(html);
    let mut items = Vec::new();
    let mut seen = std::collections::HashMap::new();
    for card in cards.captures_iter(&html) {
        let mut anchors = links.captures_iter(&card[1]);
        let (Some(poster), Some(label)) = (anchors.next(), anchors.next()) else { continue };
        if anchors.next().is_some() || ["首页", "剧集", "连续剧", "电视剧", "综艺", "动漫", "我想看",
            "追剧", "留言", "求片", "福利", "推荐"].iter().any(|s| poster[0].contains(s)) {
            continue;
        }
        let href = |attrs: &str| catalogue_attr(attrs, "href").and_then(|s| catalogue_url(base, &s, true));
        let Some(id) = href(&poster[1]) else { continue };
        if href(&label[1]).as_ref() != Some(&id) { continue; }
        let img = images.captures(&poster[2]);
        let image_attr = |key| img.as_ref().and_then(|i| catalogue_attr(&i[1], key));
        let cover = catalogue_attr(&poster[1], "data-original").or_else(|| image_attr("data-original"))
            .or_else(|| image_attr("src")).and_then(|s| catalogue_url(base, &s, false));
        if cover.is_none() { continue; }
        let title = catalogue_attr(&poster[1], "title").or_else(|| image_attr("alt"))
            .unwrap_or_else(|| crate::tvbox::strip_tags(&poster[2]));
        if title.is_empty() || title != crate::tvbox::strip_tags(&label[2]) { continue; }
        if let Some(previous) = seen.insert(id.clone(), title.clone()) {
            if previous != title { return Err("XBPQ 默认目录同一链接有多个标题".into()); }
            continue;
        }
        items.push(CspItem { id, title, cover, subtitle: None });
    }
    if items.is_empty() { return Err("XBPQ 默认目录未匹配到有效的图文列表，请检查分类页或补充提取规则".into()); }
    Ok(items)
}

fn episode_key(page: &reqwest::Url) -> Option<[&str; 3]> {
    let mut parts = page.path().rsplit('/').next()?.strip_suffix(".html")?.split('-');
    let key = [parts.next()?, parts.next()?, parts.next()?];
    (parts.next().is_none() && key.iter().all(|part| !part.is_empty()
        && part.bytes().all(|b| b.is_ascii_digit()))).then_some(key)
}

// Match a tab to its own flat episode list. A separate play button, a
// recommendation or another work's links are not a substitute for that list.
fn default_detail(base: &reqwest::Url, html: &str) -> Option<CspDetail> {
    static HEADING: OnceLock<Regex> = OnceLock::new();
    static PANEL: OnceLock<Regex> = OnceLock::new();
    let heading = HEADING.get_or_init(|| Regex::new(r"<h1(?:[ \t\r\n][^>]*)?>([^<]+)<").unwrap());
    let panel = PANEL.get_or_init(|| Regex::new(
        r"(?s)<div([ \t\r\n][^>]*)>[ \t\r\n]*(?:<p(?:[ \t\r\n][^>]*)?>[^<]*</p>[ \t\r\n]*)?<ul([ \t\r\n][^>]*)>(.*?)</ul>[ \t\r\n]*</div>"
    ).unwrap());
    let html = visible_html(html);
    let vid = base.path().rsplit('/').next()?.strip_suffix(".html")?;
    let title = crate::tvbox::decode_entities(heading.captures(&html)?[1].trim());
    if title.is_empty() { return None; }
    let mut tabs = std::collections::HashMap::new();
    for anchor in html_links().captures_iter(&html) {
        if catalogue_attr(&anchor[1], "data-toggle").as_deref() != Some("tab") { continue; }
        let Some(href) = catalogue_attr(&anchor[1], "href") else { continue };
        let Some(key) = href.strip_prefix('#') else { continue };
        let flag = crate::tvbox::strip_tags(&anchor[2]);
        if flag.is_empty() || tabs.insert(key.to_owned(), flag).is_some() { return None; }
    }
    let has_class = |attrs: &str, class: &str| catalogue_attr(attrs, "class")
        .is_some_and(|s| s.split_ascii_whitespace().any(|name| name == class));
    let mut episodes = Vec::new();
    let mut flags = std::collections::HashSet::new();
    let mut lines = std::collections::HashSet::new();
    for group in panel.captures_iter(&html) {
        if !has_class(&group[1], "tab-pane") || !has_class(&group[2], "sort-list") { continue; }
        let flag = tabs.get(&catalogue_attr(&group[1], "id")?)?;
        if !flags.insert(flag) { return None; }
        let mut line = None;
        let mut parts = std::collections::HashSet::new();
        for link in html_links().captures_iter(&group[3]) {
            let raw = catalogue_attr(&link[1], "href")?;
            let url = catalogue_url(base, &raw, true)?;
            let page = reqwest::Url::parse(&url).ok()?;
            let [work, source, part] = episode_key(&page)?;
            if work != vid || !parts.insert(part.to_owned()) || raw.contains('|') { return None; }
            if line.get_or_insert_with(|| source.to_owned()) != source { return None; }
            let title = crate::tvbox::strip_tags(&link[2]);
            if title.is_empty() || catalogue_attr(&link[1], "title").is_some_and(|t| t != title) { return None; }
            episodes.push(CspEpisode { id: format!("{EPISODE_PAGE}{url}"), title, flag: flag.clone() });
        }
        if !lines.insert(line?) { return None; }
    }
    (!episodes.is_empty()).then(|| CspDetail {
        id: base.to_string(), title, cover: None, description: None, episodes,
    })
}

fn checked_current_url(raw: &str) -> Option<String> {
    let url = reqwest::Url::parse(raw).ok()?;
    let path = url.path().to_ascii_lowercase();
    if !crate::source_discovery::public_url(&url) || raw.contains(['|', '#', '<', '>'])
        || raw.chars().any(|c| c.is_control() || c.is_whitespace())
        || !(path.ends_with(".m3u8") || path.ends_with(".mp4")) { return None; }
    Some(url.to_string())
}

// MacCMS mac_escape encodes every ASCII byte as %XX and UCS-2 as %uXXXX.
fn mac_player_url(raw: &str, encoding: u8) -> Option<String> {
    let decoded;
    let mut rest = match encoding {
        0 => return checked_current_url(raw),
        1 => raw,
        2 => {
            decoded = super::shared::b64_decode(raw).ok()?;
            if super::shared::b64_encode(&decoded) != raw { return None; }
            std::str::from_utf8(&decoded).ok()?
        }
        _ => return None,
    };
    let mut url = String::new();
    while !rest.is_empty() {
        rest = rest.strip_prefix('%')?;
        let wide = rest.starts_with('u');
        let len = if wide { 4 } else { 2 };
        if wide { rest = &rest[1..]; }
        let hex = rest.get(..len)?;
        if !hex.bytes().all(|b| b.is_ascii_hexdigit()) { return None; }
        let ch = char::from_u32(u32::from_str_radix(hex, 16).ok()?)?;
        if wide == ch.is_ascii() { return None; }
        url.push(ch);
        rest = &rest[len..];
    }
    checked_current_url(&url)
}

fn static_player_media(page: &reqwest::Url, script: &str, expected: [&str; 3], required: Option<u8>) -> Option<String> {
    // MacCMS label_vod_play emits the route identifiers and current URL at
    // the top level. Typed fields reject duplicate identity, gate and URL keys.
    #[derive(serde::Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Player {
        flag: String,
        id: Value,
        sid: Value,
        nid: Value,
        points: u64,
        trysee: u64,
        encrypt: u8,
        url: String,
        // Metadata emitted by label_vod_play. Unknown flags may impose
        // additional access requirements, so do not silently skip them.
        #[serde(rename = "url_next")]
        _url_next: Option<serde::de::IgnoredAny>,
        #[serde(rename = "link")]
        _link: Option<serde::de::IgnoredAny>,
        #[serde(rename = "link_next")]
        _link_next: Option<serde::de::IgnoredAny>,
        #[serde(rename = "link_pre")]
        _link_pre: Option<serde::de::IgnoredAny>,
        #[serde(rename = "vod_data")]
        _vod_data: Option<serde::de::IgnoredAny>,
        #[serde(rename = "from")]
        _from: Option<serde::de::IgnoredAny>,
        #[serde(rename = "server")]
        _server: Option<serde::de::IgnoredAny>,
        #[serde(rename = "note")]
        _note: Option<serde::de::IgnoredAny>,
        #[serde(rename = "link_current")]
        #[serde(default, deserialize_with = "deserialize_link_current")]
        link_current: Option<String>,
    }
    fn deserialize_link_current<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<Option<String>, D::Error> {
        <String as serde::Deserialize>::deserialize(deserializer).map(Some)
    }
    fn matches_id(value: &Value, expected: &str) -> bool {
        value.as_str() == Some(expected) || value.as_u64().is_some_and(|v| v.to_string() == expected)
    }
    static PREFIX: OnceLock<Regex> = OnceLock::new();
    let prefix = PREFIX.get_or_init(|| Regex::new(r"^var[ \t\r\n]+player_[a-zA-Z0-9_]+[ \t\r\n]*=[ \t\r\n]*").unwrap());
    let raw = &script[prefix.find(script)?.end()..];
    if !raw.starts_with('{') || expected.iter().any(|s| s.starts_with('0')) { return None; }
    let player: Player = serde_json::from_str(raw.strip_suffix(';').unwrap_or(raw)).ok()?;
    if player.flag != "play" || player.points != 0 || player.trysee != 0
        || required.is_some_and(|n| n != player.encrypt)
        || !matches_id(&player.id, expected[0]) || !matches_id(&player.sid, expected[1])
        || !matches_id(&player.nid, expected[2]) { return None; }
    if let Some(link) = player.link_current.as_deref() {
        // MacCMS emits this as same-episode route metadata, never as a media fallback.
        if !link.starts_with('/') || link.starts_with("//") || link.contains(['?', '#'])
            || link != page.path() || episode_key(&reqwest::Url::parse(&format!("https://xbpq.invalid{link}")).ok()?)? != expected {
            return None;
        }
    }
    mac_player_url(&player.url, player.encrypt)
}

fn current_media(page: &reqwest::Url, html: &str) -> Option<String> {
    current_media_with_encoding(page, html, None)
}

// A separate UI callback may declare its own `var vid`. Only ignore that
// declaration inside an identifiable function, never inside a plain JS block.
fn local_vid_declarations(script: &str, _assignments: &Regex) -> bool {
    fn ident(c: u8) -> bool { c.is_ascii_alphanumeric() || c == b'_' || c == b'$' }
    fn target(s: &[u8]) -> bool { matches!(s, b"vid" | b"vfrom" | b"vpart" | b"now") }
    let bytes = script.as_bytes();
    let mut scopes: Vec<bool> = Vec::new();
    let mut pending_function = false;
    let mut declaration = false;
    let mut locals = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i].is_ascii_whitespace() { i += 1; continue; }
        if bytes[i] == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'/' {
            i += 2; while i < bytes.len() && bytes[i] != b'\n' { i += 1; } continue;
        }
        if bytes[i] == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'*' {
            i += 2; while i + 1 < bytes.len() && !(bytes[i] == b'*' && bytes[i + 1] == b'/') { i += 1; }
            i = (i + 2).min(bytes.len()); continue;
        }
        if bytes[i] == b'/' {
            let previous = script[..i].trim_end().as_bytes().last().copied();
            if previous.is_none_or(|c| b"=([{,:;!&|?".contains(&c)) {
                i += 1;
                while i < bytes.len() {
                    if bytes[i] == b'\\' { i += 2; }
                    else if bytes[i] == b'/' { i += 1; while i < bytes.len() && bytes[i].is_ascii_alphabetic() { i += 1; } break; }
                    else if bytes[i] == b'\n' { return false; }
                    else { i += 1; }
                }
                continue;
            }
        }
        if bytes[i] == b'\'' || bytes[i] == b'"' {
            let quote = bytes[i]; i += 1;
            while i < bytes.len() { if bytes[i] == b'\\' { i += 2; } else if bytes[i] == quote { i += 1; break; } else { i += 1; } }
            continue;
        }
        if bytes[i] == b'`' { return false; }
        if bytes[i] == b'{' { scopes.push(pending_function); pending_function = false; declaration = false; i += 1; continue; }
        if bytes[i] == b'}' { if scopes.pop().is_none() { return false; } declaration = false; i += 1; continue; }
        if ident(bytes[i]) && !bytes[i].is_ascii_digit() {
            let start = i; while i < bytes.len() && ident(bytes[i]) { i += 1; }
            let word = &bytes[start..i];
            if word == b"function" { pending_function = true; declaration = false; continue; }
            if word == b"var" || word == b"let" || word == b"const" { declaration = true; continue; }
            if word.starts_with(b"player_") { return false; }
            if target(word) {
                let mut j = i; while j < bytes.len() && bytes[j].is_ascii_whitespace() { j += 1; }
                let is_assign = j < bytes.len() && bytes[j] == b'=' && (j + 1 == bytes.len() || bytes[j + 1] != b'=');
                if is_assign {
                    if scopes.last() != Some(&true) || !declaration { return false; }
                    locals += 1;
                }
            }
            continue;
        }
        if bytes[i] == b'=' && i + 1 < bytes.len() && bytes[i + 1] == b'>' { pending_function = true; i += 2; continue; }
        if bytes[i] == b';' { declaration = false; }
        if bytes[i] == b',' && declaration { }
        i += 1;
    }
    scopes.is_empty() && locals > 0
}

// Only a self-contained block of literal declarations is data. Do not
// evaluate scripts, follow external scripts, or use `next` as a fallback.
fn current_media_with_encoding(page: &reqwest::Url, html: &str, required: Option<u8>) -> Option<String> {
    static BLOCK: OnceLock<Regex> = OnceLock::new();
    static ASSIGN: OnceLock<Regex> = OnceLock::new();
    static DECL: OnceLock<Regex> = OnceLock::new();
    let blocks = BLOCK.get_or_init(|| Regex::new(concat!(
        r"(?s)<!--.*?(?:-->|$)|<(?i-u:template|textarea|style|noscript)(?:[ \t\r\n][^>]*)?>.*?(?:</(?i-u:template|textarea|style|noscript)>|$)|",
        r"<(?i-u:script)([ \t\r\n][^>]*)?>(.*?)</(?i-u:script)>"
    )).unwrap());
    let assign = ASSIGN.get_or_init(|| Regex::new(r"(?:^|[^a-zA-Z0-9_$])(?:(?:vid|vfrom|vpart|now)[ \t\r\n]*=|player_[a-zA-Z0-9_]+\b)").unwrap());
    let decl = DECL.get_or_init(|| Regex::new(
        r#"^var[ \t\r\n]+([a-zA-Z_][a-zA-Z_0-9]*)[ \t\r\n]*=[ \t\r\n]*(?:"([^"\\\r\n]*)"|'([^'\\\r\n]*)')[ \t\r\n]*;"#
    ).unwrap());
    let expected = episode_key(page)?;
    let mut current = None;
    let mut local_vid = false;
    let mut player = false;
    for block in blocks.captures_iter(html) {
        let Some(body) = block.get(2) else { continue };
        let mut rest = body.as_str().trim();
        if !assign.is_match(rest) { continue; }
        let attrs = block.get(1).map_or("", |m| m.as_str().trim());
        if !matches!(attrs, "" | "type=\"text/javascript\"" | "type='text/javascript'") {
            return None;
        }
        if rest.contains("vid") && local_vid_declarations(rest, assign) {
            local_vid = true;
            continue;
        }
        if current.is_some() { return None; }
        if rest.strip_prefix("var").is_some_and(|s| s.trim_start().starts_with("player_")) {
            current = Some(static_player_media(page, rest, expected, required)?);
            player = true;
            continue;
        }
        if required.is_some() { return None; }
        let mut fields = std::collections::HashMap::new();
        while !rest.is_empty() {
            let item = decl.captures(rest)?;
            let value = item.get(2).or_else(|| item.get(3))?.as_str();
            let key = item.get(1)?.as_str();
            if key.starts_with("player_") || fields.insert(key, value).is_some() { return None; }
            rest = rest[item[0].len()..].trim_start();
        }
        if [*fields.get("vid")?, *fields.get("vfrom")?, *fields.get("vpart")?] != expected { return None; }
        current = Some(checked_current_url(fields.get("now")?)?);
    }
    if local_vid && !player { return None; }
    current
}

/// 解析一页列表
pub fn parse_items(cfg: &Cfg, body: &str) -> Result<Vec<CspItem>, String> {
    parse_rows(cfg, body, CATALOGUE_KEYS)
}

fn parse_rows(cfg: &Cfg, body: &str, keys: [&str; 5]) -> Result<Vec<CspItem>, String> {
    let [array_key, link_key, title_key, subtitle_key, cover_key] = keys;
    let body = &json_unescape_slash(body);
    let Some(arr) = cfg.s(array_key) else {
        return Err(
            "配置缺「数组」：显式提取规则不完整，不做猜测解析。请补「数组/标题/链接」等键。"
                .to_string(),
        );
    };
    let blocks = cut_all(body, arr);
    if blocks.is_empty() {
        return Err(format!(
            "按配置的「数组」切出 0 条（模板可能改版/风控壳页）· 页面长度 {} 字节",
            body.len()
        ));
    }
    let mut out: Vec<CspItem> = Vec::new();
    for b in blocks {
        let Some(link) = cfg.s(link_key).and_then(|s| cut(&b, s)).filter(|s| !s.trim().is_empty()) else {
            continue;
        };
        let title = cfg
            .s(title_key)
            .and_then(|s| cut(&b, s))
            .or_else(|| cfg.s(subtitle_key).and_then(|s| cut(&b, s)));
        let Some(title) = title.filter(|t| !t.trim().is_empty()) else {
            continue;
        };
        let cover = cfg.s(cover_key).and_then(|s| cut(&b, s));
        let subtitle = cfg
            .s(subtitle_key)
            .and_then(|s| cut(&b, s))
            .filter(|s| s != &title);
        out.push(CspItem {
            id: link,
            title: title.trim().to_string(),
            cover: cover
                .map(|c| c.trim().to_string())
                .filter(|c| c.starts_with("http")),
            subtitle: subtitle.map(|s| s.trim().to_string()),
        });
    }
    if out.is_empty() {
        return Err(
            "切出了数组块，但「没有一条」同时具备「标题」与「链接」（选择器与响应可能不匹配）"
                .to_string(),
        );
    }
    Ok(out)
}

fn parse_list(cfg: &Cfg, body: &str, page: u32) -> Result<CspList, String> {
    cfg.context.check_html_response(body)?;
    let mut result = CspList { page, ..CspList::default() };
    let json = crate::tvbox::strip_jsonp(body.trim_start_matches('\u{feff}').trim());
    if json.trim_start().starts_with('{') {
        if let Ok(value) = serde_json::from_str::<Value>(json) {
            let data = &value["data"];
            if data.get("page_total").is_some() || data.get("page_curret").is_some() {
                if value["errno"].as_i64() != Some(0) {
                    return Err("上游分页接口未返回成功状态".into());
                }
                if data["page_curret"].as_u64() != Some(u64::from(cfg.category_number(page)?)) {
                    return Err("上游返回的页码与请求不符".into());
                }
                let (Some(items), Some(total), Some(page_count)) = (
                    data["list"].as_array(),
                    data["total"].as_u64(),
                    data["page_total"].as_u64().and_then(|n| u32::try_from(n).ok()),
                ) else {
                    return Err("上游返回的分页数据无效".into());
                };
                result.total = Some(total);
                result.page_count = Some(page_count);
                if items.is_empty() {
                    if !cfg.has_catalogue_selectors() {
                        return Err("配置需要有效的「数组」「链接」与标题规则".into());
                    }
                    return Ok(result);
                }
            }
        }
    }
    result.items = parse_items(cfg, body)?;
    Ok(result)
}

fn permanent_page_target(source: &reqwest::Url, status: reqwest::StatusCode, headers: &reqwest::header::HeaderMap) -> Option<reqwest::Url> {
    permanent_target(source, status, headers, false)
}

fn permanent_target(source: &reqwest::Url, status: reqwest::StatusCode, headers: &reqwest::header::HeaderMap, search: bool) -> Option<reqwest::Url> {
    if !matches!(status.as_u16(), 301 | 308) || source.scheme() != "https" || source.port().is_some()
        || source.query().is_some() != search || source.fragment().is_some() || !crate::source_discovery::public_url(source)
    { return None; }
    let mut locations = headers.get_all(reqwest::header::LOCATION).iter();
    let raw = locations.next()?.to_str().ok()?;
    let target = reqwest::Url::parse(raw).ok()?;
    if locations.next().is_some() || target.scheme() != "https" || target.port().is_some()
        || target.origin() == source.origin() || target.path() != source.path() || target.query() != source.query()
        || target.fragment().is_some() || target.as_str() != raw || !crate::source_discovery::public_url(&target)
        || !target.domain()?.contains('.')
    { return None; }
    Some(target)
}

fn confirmed_mirror(target: &reqwest::Url, category: &reqwest::Url, status: reqwest::StatusCode,
    headers: &reqwest::header::HeaderMap) -> Option<reqwest::Url> {
    let mirror = permanent_page_target(category, status, headers)?;
    (mirror.origin() == target.origin()).then_some(mirror)
}

// Recognize only the static MacCMS URL transformations. A rule is data,
// never an expression to execute or a reason to read a different player.
fn explicit_page_rule(cfg: &Cfg) -> Result<Option<u8>, &'static str> {
    let invalid = Xbpq::PLAY_OPTIONS_UNSUPPORTED;
    if !cfg.has_catalogue_selectors() || root_content_url(cfg, "/").is_none()
        || ["线路数组", "线路标题", "播放数组", "播放列表", "播放标题", "播放链接"]
            .iter().any(|key| cfg.s(key).and_then(cut_pattern).is_none())
        || ["播放链接前缀", "播放链接后缀", "线路二次截取", "播放二次截取", "列表二次截取",
            "多线数组", "多线链接", "播放请求头", "跳转播放请求头", "跳转播放链接前缀", "跳转播放链接后缀"]
            .iter().any(|key| cfg.map.get(*key).is_some_and(|v| v.as_str() != Some("")))
        || cfg.map.get("倒序").is_some_and(|v| !matches!(v.as_str(), Some("" | "0")) && v.as_u64() != Some(0))
    {
        return Err(invalid);
    }
    match cfg.map.get("跳转播放链接").map(Value::as_str) {
        None | Some(Some("")) => Ok(None),
        Some(Some(r#"var player_*url":"&&""#)) => Ok(Some(0)),
        Some(Some(r#"urlDecode(var player_*url":"&&")"#)) => Ok(Some(1)),
        Some(Some(r#"urlDecode(Base64(var player_*url":"&&"))"#)) => Ok(Some(2)),
        _ => Err(invalid),
    }
}

// Explicit tabs and playlist blocks are parallel arrays. Their order can
// differ from MacCMS sid order, so never derive a line number from its index.
fn explicit_episode_pages(cfg: &Cfg, page: &reqwest::Url, body: &str) -> Option<Vec<CspEpisode>> {
    explicit_page_rule(cfg).ok()?;
    cfg.context.check_play().ok()?;
    cfg.check_catalogue_options().ok()?;
    if page.query().is_some() || page.fragment().is_some() || root_detail_url(cfg, page.path())? != page.as_str() {
        return None;
    }
    let work = page.path().rsplit('/').next()?.strip_suffix(".html")?;
    let html = visible_html(body);
    let tabs = cut_all(&html, cfg.s("线路数组")?);
    let groups = cut_all(&html, cfg.s("播放数组")?);
    if tabs.len() != groups.len() || tabs.is_empty() { return None; }
    let mut flags = std::collections::HashSet::new();
    let mut lines = std::collections::HashSet::new();
    let mut result = Vec::new();
    for (tab, group) in tabs.iter().zip(groups) {
        let flag = crate::tvbox::strip_tags(&cut(tab, cfg.s("线路标题")?)?);
        if flag.is_empty() || !flags.insert(flag.clone()) { return None; }
        let mut line = None;
        let mut parts = std::collections::HashSet::new();
        for row in cut_all(&group, cfg.s("播放列表")?) {
            let title = crate::tvbox::strip_tags(&cut(&row, cfg.s("播放标题")?)?);
            let path = cut(&row, cfg.s("播放链接")?)?;
            let url = root_detail_url(cfg, &path)?;
            let target = reqwest::Url::parse(&url).ok()?;
            let [vid, sid, nid] = episode_key(&target)?;
            if title.is_empty() || target.query().is_some() || vid != work || !parts.insert(nid.to_owned())
                || line.get_or_insert_with(|| sid.to_owned()) != sid { return None; }
            result.push(CspEpisode { id: format!("{EPISODE_PAGE}{url}"), title, flag: flag.clone() });
        }
        if !lines.insert(line?) { return None; }
    }
    Some(result)
}

/// 解析详情页里的播放列表
pub fn parse_play(cfg: &Cfg, body: &str) -> Vec<CspEpisode> {
    let body = &json_unescape_slash(body);
    let block = match cfg.s("播放数组") {
        Some(spec) => {
            let blocks = cut_all(body, spec);
            if blocks.is_empty() {
                return Vec::new();
            }
            blocks.join("")
        }
        None => body.to_string(),
    };
    let lines = match cfg.s("播放列表") {
        Some(spec) => cut_all(&block, spec),
        None => vec![block],
    };
    if lines.is_empty() {
        return Vec::new();
    }
    let mut out = Vec::new();
    for (i, line) in lines.iter().enumerate() {
        let Some(url) = cfg.s("播放链接").and_then(|s| cut(line, s)) else {
            continue;
        };
        if !url.starts_with("http") {
            continue;
        }
        let title = cfg
            .s("播放标题")
            .and_then(|s| cut(line, s))
            .map(|t| t.trim().to_string())
            .filter(|t| !t.is_empty())
            .unwrap_or_else(|| format!("线路{}", i + 1));
        out.push(CspEpisode {
            id: url,
            title: title.clone(),
            flag: title,
        });
    }
    out
}

// ═══════════════════════════════════════════════════════════════════════
//  CspSite 实现
// ═══════════════════════════════════════════════════════════════════════

#[async_trait]
impl CspSite for Xbpq {
    fn class(&self) -> &'static str {
        Self::CLASS
    }

    fn set_http_context(&self, proxy: Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.page_http.set_proxy(proxy.clone(), provider);
        self.http.set_proxy(proxy, provider);
    }

    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy {
            self.page_http.set_discovery_proxy(proxy.clone());
            self.http.set_discovery_proxy(proxy);
        }
        true
    }

    fn validate_config(&self, ext: &str) -> Result<(), String> {
        let ext = ext.trim();
        if ext.starts_with("http://") || ext.starts_with("https://") {
            self.http.check_url(ext)
        } else {
            check_encoding(&Cfg::parse_inline(ext)?)
        }
    }

    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let cfg = self.load(ext).await?;
        let cats = cfg.pairs("分类");
        if cats.is_empty() {
            return Err("配置缺「分类」（形如 `名称$id#名称$id`）——首页没有分类可用".to_string());
        }
        let categories: Vec<CspCategory> = cats
            .iter()
            .map(|(n, id)| CspCategory {
                id: id.clone(),
                name: n.clone(),
            })
            .collect();
        let items = self.category_page(&cfg, &cats[0].1, 1).await?.items;
        Ok(CspHome { categories, items })
    }

    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let tid = tid.trim();
        if tid.is_empty() {
            return Err("分类 id 为空".to_string());
        }
        let cfg = self.load(ext).await?;
        let page = page.max(1);
        self.category_page(&cfg, tid, page).await
    }

    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let cfg = Cfg::parse(ext).map_err(|_| "XBPQ 搜索需要内联规则")?;
        check_encoding(&cfg)?;
        cfg.check_search_options()?;
        let suggest = SuggestSearch::from_config(&cfg);
        let (template, keys) = match &suggest {
            Some(search) => (Cow::Borrowed(search.template.as_str()), SEARCH_KEYS),
            None => search_template(&cfg).ok_or("XBPQ 缺少受支持的搜索规则")?,
        };
        let page = page.max(1);
        let one_page = !template.contains("{pg}");
        let mut result = CspList { page, page_count: one_page.then_some(1), ..Default::default() };
        if kw.trim().is_empty() || (one_page && page > 1) {
            return Ok(result);
        }
        let request = ContentRequest::parse(&template, ContentParams::Search(kw.trim(), page))?;
        let ua = cfg.search_ua().ok_or("XBPQ 不支持此搜索请求头")?;
        let (base, body) = if suggest.is_some() || cfg.s("搜索url").is_some_and(|url| url.starts_with('/')) {
            self.same_origin_page_with_ua(&cfg, &request.url, ua).await?
        } else if keys == CATALOGUE_KEYS && split_content_template(&template)?.url.to_ascii_lowercase().contains("ajax") {
            let url = reqwest::Url::parse(&request.url).map_err(|_| "XBPQ 搜索地址无效")?;
            self.checked_page(&cfg, url, ua, true).await?
        } else {
            self.fetch_request(request, ua, MAX_PAGE, Self::PAGE_HTTP_ERROR).await?
        };
        result.items = if let Some(search) = suggest {
            search.parse(&base, &body)?
        } else {
            cfg.context.check_html_response(&body)?;
            if keys == CATALOGUE_KEYS && !body.trim_start_matches('\u{feff}').trim_start().starts_with('<') {
                return Err("XBPQ 复用目录规则时需要 HTML 搜索结果".into());
            }
            parse_rows(&cfg, &body, keys)?
        };
        Ok(result)
    }

    fn supports_search(&self) -> bool {
        true
    }

    fn supports_configured_search(&self, ext: &str) -> bool {
        Cfg::parse(ext).is_ok_and(|cfg| check_encoding(&cfg).is_ok()
            && cfg.check_search_options().is_ok()
            && (SuggestSearch::from_config(&cfg).is_some() || search_template(&cfg).is_some()))
    }
    /// ★ 2026-10-28（Owner：「要逐类标注」）：本类**不填 ext 不能用**
    ///
    /// 依据：ext 就是那份配置 URL/JSON，类本身没有站点
    /// ⇒ 默认不自动暴露（用户导入带 ext 的站点时照常出现）。
    fn needs_ext(&self) -> bool {
        true
    }


    fn accepts_selected_episode_id(&self, id: &str) -> bool {
        id.starts_with(EPISODE_PAGE)
    }

    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        let raw_id = id;
        let id = id.trim();
        if id.is_empty() {
            return Err("详情 id 为空".to_string());
        }
        let cfg = self.load(ext).await?;
        check_encoding(&cfg)?;
        if cfg.uses_default_catalogue() {
            cfg.check_catalogue_options()?;
            let (page, html) = self.same_origin_page(&cfg, id).await?;
            return default_detail(&page, &html).ok_or_else(|| "XBPQ 详情页没有匹配到当前作品的分组剧集".into());
        }
        let (page, body) = if id.starts_with('/') && cfg.s("链接前缀").is_none() {
            let url = root_detail_url(&cfg, raw_id).ok_or("XBPQ 详情路径或同源主页配置无效")?;
            cfg.check_catalogue_options()?;
            let (_, body) = self.explicit_page(&cfg, &url).await?;
            (reqwest::Url::parse(&url).map_err(|_| "XBPQ 详情路径无效")?, body)
        } else {
            let url = if id.starts_with("http") {
                id.to_string()
            } else if let Some(pre) = cfg.s("链接前缀") {
                format!("{pre}{id}")
            } else {
                return Err(format!(
                    "详情 id 不是完整地址，且配置没有「链接前缀」——无法拼出详情地址：`{id}`"
                ));
            };
            let request = ContentRequest::parse(&url, ContentParams::Literal)?;
            self.fetch_request(request, cfg.ua(), MAX_PAGE, Self::PAGE_HTTP_ERROR).await?
        };

        let mut episodes = parse_play(&cfg, &body);
        if episodes.is_empty() {
            episodes = explicit_episode_pages(&cfg, &page, &body).unwrap_or_default();
        }
        if episodes.is_empty() {
            return Err(format!(
                "详情页里没有可播地址（按配置的「播放数组/播放列表/播放链接」切不出来）· \
                 页面长度 {} 字节",
                body.len()
            ));
        }
        let title = cfg
            .s("标题")
            .and_then(|s| cut(&body, s))
            .or_else(|| cfg.s("副标题").and_then(|s| cut(&body, s)))
            .map(|t| t.trim().to_string())
            .filter(|t| !t.is_empty())
            .unwrap_or_else(|| format!("视频 {id}"));
        let description = ["简介", "介绍", "剧情", "描述"]
            .iter()
            .find_map(|k| cfg.s(k).and_then(|s| cut(&body, s)))
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let cover = cfg
            .s("图片")
            .and_then(|s| cut(&body, s))
            .filter(|c| c.starts_with("http"));
        Ok(CspDetail {
            id: id.to_string(),
            title,
            cover,
            description,
            episodes,
        })
    }

    async fn play(&self, _flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        let cfg = self.load(ext).await?;
        cfg.context.check_play()?;
        let id = id.trim();
        if let Some(raw) = id.strip_prefix(EPISODE_PAGE) {
            let invalid = "XBPQ 当前配置或播放页标识无效";
            let target = reqwest::Url::parse(raw).map_err(|_| invalid)?;
            episode_key(&target).ok_or(invalid)?;
            let required = if cfg.uses_default_catalogue() { None } else {
                if root_detail_url(&cfg, target.path()).as_deref() != Some(raw) { return Err(invalid.into()); }
                explicit_page_rule(&cfg)?
            };
            cfg.check_catalogue_options()?;
            let (page, html) = if cfg.uses_default_catalogue() {
                self.same_origin_page(&cfg, raw).await?
            } else {
                self.explicit_page(&cfg, raw).await?
            };
            let url = match required {
                None => current_media(&page, &html),
                Some(_) => current_media_with_encoding(&page, &html, required),
            }.ok_or("XBPQ 播放页缺少唯一且匹配当前剧集的静态媒体地址")?;
            return Ok(vec![CspPlay {
                url,
                headers: vec![("User-Agent".into(), cfg.ua().into()), ("Referer".into(), page.to_string())],
                label: Some("直链".into()),
            }]);
        }
        if id.starts_with("http://") || id.starts_with("https://") {
            return Ok(vec![CspPlay {
                url: id.to_string(),
                headers: vec![
                    ("User-Agent".to_string(), cfg.ua().to_string()),
                    ("Referer".to_string(), referer_of(id)),
                ],
                label: Some("直链".to_string()),
            }]);
        }
        Err(format!(
            "播放 id 不是 http(s) 地址（`{id}`）——本类只把配置切出来的真实流地址当播放目标，不做假通"
        ))
    }
}

fn referer_of(u: &str) -> String {
    match u.split_once("://") {
        Some((scheme, rest)) => match rest.split_once('/') {
            Some((host, _)) => format!("{scheme}://{host}/"),
            None => format!("{scheme}://{rest}/"),
        },
        None => String::new(),
    }
}

fn check_encoding(cfg: &Cfg) -> Result<(), String> {
    let enc = cfg.encoding();
    if enc.eq_ignore_ascii_case("utf-8") || enc.eq_ignore_ascii_case("utf8") {
        return Ok(());
    }
    let label = if enc.eq_ignore_ascii_case("gbk") {
        "GBK 编码"
    } else if enc.eq_ignore_ascii_case("gb2312") {
        "gb2312 编码"
    } else {
        "此编码"
    };
    Err(format!("不支持{label}。为避免乱码，目前仅支持 UTF-8。"))
}

// ═══════════════════════════════════════════════════════════════════════
//  自注册：所有规则配置共用同一个类。
// ═══════════════════════════════════════════════════════════════════════
crate::csp::register_site!(Xbpq);

#[cfg(test)]
#[path = "xbpq_proxy_tests.rs"]
mod proxy_tests;

#[cfg(test)]
#[path = "xbpq_request_tests.rs"]
mod xbpq_request_tests;

#[cfg(test)]
#[path = "xbpq_default_catalogue_tests.rs"]
mod xbpq_default_catalogue_tests;

#[cfg(test)]
#[path = "xbpq_default_play_tests.rs"]
mod xbpq_default_play_tests;

// ═══════════════════════════════════════════════════════════════════════
//  测试
// ═══════════════════════════════════════════════════════════════════════

#[cfg(test)]
mod tests {
    use super::*;

    // 脱敏回放：选择器、分类、页面标识及媒体地址均为合成数据。
    // 保留整行注释、JSONP、转义斜杠及前缀拼接，避免把回放简化成普通 JSON。
    const FIX_CFG: &str = r#"{
    "首页": "0",
    // "播放链接前缀": "https://unused.invalid/",
    "数组": "data\":{\"tit&&s_log",
    "图片": "https://image.invalid/+image.invalid/&&\"",
    "副标题": "le\":\"&&\"",
    "标题": "text\":\"&&\"",
    "链接": "page.invalid/&&\"",
    "链接前缀": "https://catalogue.invalid/play?source=fixture&id=",
    "播放数组": "video_streams&&audio_streams",
    "播放列表": "stream&&duration",
    "播放标题": "stream_vbt\":\"&&\"",
    "播放链接": "url\":\"&&\"",
    "分类url": "https://catalogue.invalid/list?category={cateId}&page={catePg}",
    "分类": "组一$cat_01#组二$cat_02#组三$cat_03#组四$cat_04#组五$cat_05#组六$cat_06#组七$cat_07#组八$cat_08#组九$cat_09"
}"#;

    const FIX_BODY: &str = r#"fixture({"errno":0,"data":{"list":[
        {"data":{"title":"《样片甲》","text":"第1期","pic":"https:\/\/image.invalid\/first.jpg","open_url":"https:\/\/page.invalid\/item-a","s_log":""}},
        {"data":{"title":"《样片乙》","text":"第2期","pic":"https:\/\/image.invalid\/second.jpg","open_url":"https:\/\/page.invalid\/item-b","s_log":""}}
    ]}});"#;

    const FIX_PLAY: &str = r#"fixture({"errno":0,"data":{"video_streams":[
        {"stream_url":"https:\/\/media.invalid\/sample.mp4","stream_vbt":"线路甲","duration":10}
    ],"audio_streams":[]}});"#;

    fn cfg() -> Cfg {
        Cfg::parse(FIX_CFG).expect("合成规则应支持整行注释")
    }

    #[test]
    fn class_name_is_exact() {
        assert_eq!(Xbpq::CLASS, "XBPQ");
    }

    #[test]
    fn config_parses_with_line_comments() {
        let c = cfg();
        assert_eq!(c.s("首页"), Some("0"));
        assert_eq!(c.s("数组"), Some(r#"data":{"tit&&s_log"#));
        let cats = c.pairs("分类");
        assert_eq!(cats.len(), 9, "应保留全部分类：{cats:?}");
        assert_eq!(cats[0], ("组一".to_string(), "cat_01".to_string()));
        assert_eq!(cats[8], ("组九".to_string(), "cat_09".to_string()));
        assert!(c.s("链接前缀").unwrap().ends_with("&id="));
    }

    #[test]
    fn cut_dialect_matches_replayed_body() {
        let c = cfg();
        let blocks = cut_all(FIX_BODY, c.s("数组").unwrap());
        assert_eq!(blocks.len(), 2);
        // JSONP 斜杠反转义后，才能按未转义的图片及页面标记提取。
        let b = &json_unescape_slash(&blocks[0]);
        assert_eq!(cut(b, c.s("标题").unwrap()).as_deref(), Some("第1期"));
        assert_eq!(cut(b, c.s("副标题").unwrap()).as_deref(), Some("《样片甲》"));
        let img = cut(b, c.s("图片").unwrap()).expect("图片要能切出来");
        assert_eq!(img, "https://image.invalid/first.jpg", "图片前缀应被拼回");
        assert_eq!(cut(b, c.s("链接").unwrap()).as_deref(), Some("item-a"));
    }

    #[test]
    fn cut_supports_prefix_wildcard_and_contains_filter() {
        // P+A&&B
        assert_eq!(
            cut(
                "xxhttps://catalogue.invalid/s/abc\"yy",
                r#"https://media.invalid/s/+catalogue.invalid/s/&&""#
            )
            .as_deref(),
            Some("https://media.invalid/s/abc")
        );
        // A*B（通配）
        assert_eq!(
            cut(r#"<a class="x" href="https://page.invalid/b">t"#, r#"<a*href="&&""#).as_deref(),
            Some("https://page.invalid/b")
        );
        // [包含:http]
        assert_eq!(
            cut(r#"<a href="/rel">"#, r#"href="&&"[包含:http]"#),
            None,
            "不含 http 必须被过滤"
        );
        // 没有 && ⇒ None（坏配置不能 panic）
        assert_eq!(cut("abc", "abc"), None);
    }

    #[test]
    fn cut_rejects_empty_markers_without_splitting_unicode_characters() {
        for rule in ["&&尾", "头&&", "头&&[包含:x]", "前缀+&&尾"] {
            assert!(cut("头多字尾", rule).is_none());
            assert!(cut_all("头多字尾", rule).is_empty());
        }
        assert_eq!(cut_all("头甲尾头乙尾", "头&&尾"), ["甲", "乙"]);
    }

    #[test]
    fn fill_url_replaces_placeholders_and_blanks_filters() {
        let t = "https://catalogue.invalid/vodshow/{cateId}-{area}-{by}---{catePg}---{year}.html";
        assert_eq!(
            fill_url(t, "1", 2),
            "https://catalogue.invalid/vodshow/1-----2---.html",
            "筛选位留空、页码进页码占位"
        );
        assert_eq!(fill_url("x?p={pg}", "9", 3), "x?p=3");
    }

    #[test]
    fn parse_items_uses_replay_rules_and_body() {
        let c = cfg();
        let items = parse_items(&c, FIX_BODY).expect("脱敏回放应能解析");
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].title, "第1期");
        assert_eq!(items[0].id, "item-a");
        assert_eq!(items[0].cover.as_deref(), Some("https://image.invalid/first.jpg"));
        assert_eq!(items[0].subtitle.as_deref(), Some("《样片甲》"));
        assert_eq!(items[1].id, "item-b");
    }

    #[test]
    fn empty_or_unmatched_body_reports_reason() {
        let c = cfg();
        let e = parse_items(&c, "<html><body>nothing</body></html>").unwrap_err();
        assert!(e.contains("切出 0 条"), "{e}");
        assert!(e.contains("模板可能改版"), "要写明可能原因：{e}");
        // 显式规则提取器不自行回退到缺省目录。
        let c2 =
            Cfg::parse(r#"{"分类":"组一$1","分类url":"https://catalogue.invalid/vodshow/{cateId}.html"}"#).unwrap();
        let e2 = parse_items(&c2, "x").unwrap_err();
        assert!(e2.contains("缺「数组」"), "{e2}");
        assert!(e2.contains("不做猜测解析"), "{e2}");
    }

    #[test]
    fn structured_pagination_preserves_counts_and_accepts_a_successful_empty_page() {
        let config = cfg();
        let first = r#"{"errno":0,"data":{"list":[{"data":{"title":"样片甲","text":"第1期","open_url":"https:\/\/page.invalid\/item-a","s_log":""}}],"total":17,"page_total":1,"page_curret":1}}"#;
        let result = parse_list(&config, first, 1).unwrap();
        assert_eq!(result.items[0].id, "item-a");
        assert_eq!((result.page_count, result.total), (Some(1), Some(17)));

        let empty = r#"fixture({"errno":0,"msg":"操作成功","data":{"list":[],"total":17,"page_total":1,"page_curret":2}});"#;
        let result = parse_list(&config, empty, 2).unwrap();
        assert!(result.items.is_empty());
        assert_eq!((result.page, result.page_count, result.total), (2, Some(1), Some(17)));
        assert!(parse_list(&Cfg::default(), empty, 2).is_err());
    }

    #[test]
    fn structured_pagination_does_not_hide_upstream_or_selector_errors() {
        let config = cfg();
        for body in [
            r#"cb({"errno":1,"data":{"list":[],"total":0,"page_total":0,"page_curret":2}})"#,
            r#"cb({"errno":0,"data":{"list":[],"total":0,"page_total":0,"page_curret":1}})"#,
            r#"cb({"errno":0,"data":{"list":null,"total":0,"page_total":0,"page_curret":2}})"#,
            r#"cb({"errno":0,"data":{"list":[{}],"total":1,"page_total":2,"page_curret":2}})"#,
            r#"cb({"errno":0,"data":{"list":[],"total":0,"page_total":0,"page_curret":2}}) extra()"#,
            "<html>Blocked</html>",
        ] {
            assert!(parse_list(&config, body, 2).is_err(), "{body}");
        }
        let fallback = parse_list(&config, FIX_BODY, 1).unwrap();
        assert_eq!(fallback.items.len(), 2);
        assert_eq!((fallback.page_count, fallback.total), (None, None));
    }

    #[test]
    fn play_list_parses_replayed_response() {
        let c = cfg();
        let eps = parse_play(&c, FIX_PLAY);
        assert_eq!(eps.len(), 1, "夹具里只有一条 video_stream：{eps:?}");
        assert_eq!(eps[0].title, "线路甲");
        assert_eq!(eps[0].id, "https://media.invalid/sample.mp4");
        assert!(!eps[0].id.contains("\\/"), "★ `\\/` 必须还原成 `/`");
    }

    #[test]
    fn play_response_without_streams_yields_no_episodes() {
        let c = cfg();
        assert!(parse_play(&c, "{\"errno\":404}").is_empty());
    }

    #[tokio::test]
    async fn without_ext_every_segment_reports_what_is_missing() {
        let s = Xbpq::new();
        for e in [
            s.home("").await.err(),
            s.list("1", 1, "").await.err(),
            s.detail("1", "").await.err(),
        ] {
            let m = e.expect("无 ext 必须 Err");
            assert!(m.contains("配置"), "{m}");
            assert!(m.contains("ext"), "{m}");
        }
        assert!(!s.supports_configured_search(""));
        let se = s.search("x", 1, "").await.expect_err("搜索必须 Err");
        assert!(se.contains("内联规则"), "{se}");
    }

    #[test]
    fn non_utf8_encoding_is_refused_not_garbled() {
        let c = Cfg::parse(r#"{"编码":"GBK","分类":"a$1"}"#).unwrap();
        let e = check_encoding(&c).unwrap_err();
        assert!(e.contains("GBK"), "{e}");
        assert!(e.contains("乱码"), "{e}");
    }

    #[test]
    fn it_is_registered() {
        assert!(
            crate::csp::is_implemented("csp_XBPQ"),
            "csp_XBPQ 必须已注册"
        );
        assert_eq!(
            crate::csp::route("csp_XBPQ").expect("route").class(),
            "XBPQ"
        );
    }

    #[tokio::test]
    async fn replay_remote_rules_catalogue_detail_and_play() {
        use axum::{http::Uri, routing::get, Router};

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let rules = FIX_CFG.replace("https://catalogue.invalid", &base);
        let app = Router::new()
            .route("/rules.json", get(move || async move { rules }))
            .route("/list", get(|uri: Uri| async move {
                assert_eq!(uri.query(), Some("category=cat_01&page=1"));
                FIX_BODY
            }))
            .route("/play", get(|uri: Uri| async move {
                assert_eq!(uri.query(), Some("source=fixture&id=item-a"));
                FIX_PLAY
            }));
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let site = Xbpq::new();
        let missing = site.home(&format!("{base}/missing.json")).await.unwrap_err();
        assert!(missing.contains(Xbpq::RULE_HTTP_ERROR) && missing.contains("404"));
        let ext = format!("{base}/rules.json");
        let home = site.home(&ext).await.unwrap();
        assert_eq!(home.categories.len(), 9);
        assert_eq!(home.items.len(), 2);
        assert_eq!(home.items[0].id, "item-a");
        let detail = site.detail(&home.items[0].id, &ext).await.unwrap();
        assert_eq!(detail.episodes.len(), 1);
        let episode = &detail.episodes[0];
        let plays = site.play(&episode.flag, &episode.id, &ext).await.unwrap();
        assert_eq!(plays[0].url, "https://media.invalid/sample.mp4");
        server.abort();
    }
}

#[cfg(test)]
#[path = "xbpq_static_player_tests.rs"]
mod xbpq_static_player_tests;

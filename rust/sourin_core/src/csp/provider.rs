// ═══════════════════════════════════════════════════════════════════════
//  csp 源 → MediaProvider 的桥
// ═══════════════════════════════════════════════════════════════════════
//
// # 为什么需要这一层
//
// [`crate::csp::CspSite`] 是「TVBox spider 四个方法」的最小映射，
// 而宿主只认 [`crate::provider::MediaProvider`]。
// 两者字段形状不同（TVBox 用 tid/pg，宿主用 ListRequest；TVBox 的
// playerContent 返回一条 id，宿主返回候选流列表），所以必须有桥。
//
// # 这一层**不加任何数据**
//
// ```text
// 名字  ← 配置里的 sites[].name（导入时给的，不由 csp 实现编）
// 分类  ← 导入时真探测的 home()（拿不到就如实报错，不填假分类）
// 条目  ← list()/detail() 的真返回值
// 地址  ← play() 的真 URL（拿不到就报错，不给空字符串）
// ```
//
// ★ 尤其：**绝不**在没有分类时补一个「全部」分类糊过去 ——
//   那样用户点进去只会看到一个空列表，却不知道是源没给分类。

use std::sync::Arc;

use async_trait::async_trait;

use crate::model::{
    Category, Episode, ErrorKind, LiveChannel, MediaDetail, MediaId, MediaItem, MediaKind, Page, PlayRequest,
    PlaySource, ProviderError, ProviderManifest, Result, Section, SectionSource, StreamCandidate,
    StreamKind, TvboxCategoryEntry,
};
use crate::provider::{ListRequest, MediaProvider};

use super::{
    CspList,route, CspSite};

/// 首页最多给几个分类区块（与 `tvbox.rs` 的 HOME_SECTIONS 对齐）
const HOME_SECTIONS: usize = 8;

#[cfg(test)]
#[path = "provider_lines_tests.rs"]
mod lines_tests;

#[cfg(test)]
#[path = "provider_categories_tests.rs"]
mod categories_tests;

#[cfg(test)]
#[path = "provider_live_tests.rs"]
mod live_tests;

fn line_code(flag: &str) -> &str {
    if flag.is_empty() { "default" } else { flag }
}

fn episode_embedded_url(episode_id: &str) -> Option<&str> {
    let trimmed = episode_id.trim();
    if trimmed.starts_with("http://") || trimmed.starts_with("https://") {
        return Some(trimmed);
    }
    if let Some((_, rest)) = trimmed.split_once('|') {
        if let Some((idx, url)) = rest.split_once('|') {
            if idx.parse::<usize>().is_ok() && !url.is_empty() {
                return Some(url);
            }
        }
    }
    if let Some((_, tail)) = trimmed.rsplit_once('\u{1}') {
        if !tail.is_empty() {
            return Some(tail);
        }
    }
    None
}

fn skips_play_fallback_probe(class: &str) -> bool {
    matches!(class, "AList" | "WebDAV" | "LocalFile" | "Push" | "Config")
}

fn is_appget_parser_endpoint(class: &str, url: &str) -> bool {
    class == super::app_get::AppGet::CLASS && (url.contains("?url=") || url.contains("?key="))
}

fn is_unparsed_web_page_url(url: &str) -> bool {
    let trimmed = url.trim();
    (trimmed.starts_with("http://") || trimmed.starts_with("https://"))
        && !super::app_ys_v2::is_direct_media_url(trimmed)
        && super::app_get::needs_parse(trimmed)
}

fn episode_has_direct_media_url(episode_id: &str) -> bool {
    if super::app_ys_v2::is_direct_media_url(episode_id) {
        return true;
    }
    if let Some((_, _, url)) = super::app_ys_v2::split_nid(episode_id) {
        if super::app_ys_v2::is_direct_media_url(&url) {
            return true;
        }
    }
    if let Some((_, tail)) = episode_id.rsplit_once('\u{1}') {
        if super::app_ys_v2::is_direct_media_url(tail) {
            return true;
        }
    }
    false
}

fn prioritize_direct_detail_episodes(episodes: &mut Vec<super::CspEpisode>) {
    let mut line_order: Vec<(String, bool)> = Vec::new();
    let mut line_index: std::collections::HashMap<String, usize> = std::collections::HashMap::new();
    for ep in episodes.iter() {
        let code = line_code(&ep.flag).to_string();
        let direct = episode_has_direct_media_url(&ep.id);
        if let Some(&idx) = line_index.get(&code) {
            line_order[idx].1 |= direct;
        } else {
            line_index.insert(code.clone(), line_order.len());
            line_order.push((code, direct));
        }
    }
    if line_order.len() <= 1 {
        return;
    }
    let has_direct = line_order.iter().any(|(_, d)| *d);
    let has_indirect = line_order.iter().any(|(_, d)| !*d);
    if !has_direct || !has_indirect {
        return;
    }
    let mut buckets: Vec<Vec<super::CspEpisode>> = vec![Vec::new(); line_order.len()];
    for ep in episodes.drain(..) {
        let idx = line_index[line_code(&ep.flag)];
        buckets[idx].push(ep);
    }
    for (idx, (_, direct)) in line_order.iter().enumerate() {
        if *direct {
            episodes.append(&mut buckets[idx]);
        }
    }
    for (idx, (_, direct)) in line_order.iter().enumerate() {
        if !*direct {
            episodes.append(&mut buckets[idx]);
        }
    }
}

/// 一个 `csp_Xxx` 源
pub struct CspProvider {
    manifest: ProviderManifest,
    /// 配置里的原始 api（`csp_AppGet`），原样保留 —— 落盘与订阅比对要用
    api: String,
    /// ext **原样透传**文本（见 [`CspSite`]）
    ext: String,
    site: Arc<dyn CspSite>,
    http_routing: Option<(Arc<crate::proxy::ProxyStore>, String)>,
    /// 导入时的分类快照，仅保留来源信息，不替代当前源的 home() 响应。
    classes: Vec<TvboxCategoryEntry>,
    /// 订阅中声明的 `type: 0` 解析服务前缀，用于非直链媒体 URL 的兜底解析
    parsers: Vec<String>,
}

impl CspProvider {
    pub fn with_parsers(mut self, parsers: Vec<String>) -> Self {
        self.parsers = parsers;
        self
    }

    pub fn with_searchable(mut self, searchable: Option<i64>) -> Self {
        let remote_allowed = crate::tvbox::search_allowed(searchable);
        self.manifest.capabilities.search = self.site.supports_configured_search(&self.ext)
            && self.site.validate_config(&self.ext).is_ok()
            && remote_allowed;
        self
    }

    pub fn with_proxy(mut self, proxy: Arc<crate::proxy::ProxyStore>) -> Self {
        self.http_routing = Some((proxy.clone(), self.manifest.id.clone()));
        self.site.set_http_context(proxy, &self.manifest.id);
        self
    }

    /// 建一个 csp 源
    ///
    /// `api` 必须是注册表里有的类（否则 [`route`] 返回 None ⇒ 这里报错，
    /// 而不是建一个「什么都做不了」的 Provider）。
    /// 是否由配置导入由 from_import 显式传入；内置源和导入源都可能使用 csp- 前缀。
    pub fn new(
        id: impl Into<String>,
        name: impl Into<String>,
        api: &str,
        ext: &str,
        classes: Vec<TvboxCategoryEntry>,
        _from_import: bool,
        // `hidden`：是否**在源列表里隐藏**（只影响展示；搜索/收藏/进度不受影响）。
        // ★ 2026-10-28（Owner 图1）：内置 csp 源也要藏进聚合的**二级页** ——
        //   它们是"TVBox 的类"，不是"聚合的子站"，平铺在一级列表里会引起误会。
        //   与 `from_import` 分开传：来源（是否来自配置）与展示（藏不藏）是两件事。
        hidden: bool,
    ) -> std::result::Result<Self, String> {
        let id = id.into();
        let name = name.into();
        if id.is_empty() {
            return Err("源 id 为空".to_string());
        }
        let site = route(api).ok_or_else(|| super::unimplemented_reason(api))?;
        // Static implementation limits apply to both imports and restoration.
        // A failed network probe must not turn into a permanent disabled flag.
        let config_error = site.validate_config(ext).err();
        let unavailable_reason = config_error.as_deref().or_else(|| super::unimplemented_note(api));
        // 搜索能力取决于配置校验和站点声明，不能按协议类统一禁用。
        let capabilities = crate::model::Capabilities {
            vod: unavailable_reason.is_none() && !site.is_live() && !site.is_search_only(),
            live: unavailable_reason.is_none() && site.is_live(),
            search: config_error.is_none() && site.supports_configured_search(ext),
            multi_source: unavailable_reason.is_none(),
            catalog_only: unavailable_reason.is_none() && site.is_catalog_only(),
            danmaku: false,
            ..Default::default()
        };
        /*
         * ★ 是否"由 TVBox 配置导入的子站"—— 决定 manifest.hidden，判据是**调用点传入的
         *   `from_import`**，与 id 怎么命名**无关**（上一版用 `id.starts_with("csp-")`，
         *   会把将来命名成 `csp-appget` 的内置源静默藏起来 —— 交叉复核指出的真缺口）。
         *
         * 为什么要藏：A′ 的口径是"导入的 TVBox 源不单独出现在源列表里，只经由
         * `tvbox_agg` 聚合入口使用"。appleCMS 子站已经这么做了（`tvbox.rs:1200 hidden: true`），
         * 而 csp 子站走本文件，之前写死 `hidden: false` ⇒ 16 个 csp 子站全在列表里可见。
         */
        let manifest = ProviderManifest {
            id,
            name,
            version: "1.0.0".to_string(),
            kind: "tvbox".to_string(),
            source_type: None,
            description: Some(format!(
                "由 TVBox 配置导入（{} 的 Rust 重写实现，不依赖 Java/DEX）：{}",
                site.class(),
                api.trim()
            )),
            icon: None,
            id_prefixes: Vec::new(),
            capabilities,
            cover_headers: Vec::new(),
            config: Vec::new(),
            api_version: 1,
            theme_color: None,
            working: unavailable_reason.is_none(),
            broken_reason: unavailable_reason.map(str::to_owned),
            enabled: None,
            /*
             * ★★★ 2026-10-28（Owner 图1：「Tvbox聚合源…应该属于第二个的二级页面，
             *   而不是直接平铺 这样子会引起误会」）
             * ```text
             * 改前：导入来的子站 hidden（对），内置 csp 源**可见**（错）——
             *   于是设置页出现"TVBox 聚合（47 个源）"这一组，把 47 个内置源**平铺**在
             *   聚合卡片旁边，看起来像"聚合的子站"，其实它们是独立源。
             * ⇒ 两类都藏进聚合的**二级页**（聚合卡片的 ⚙ / 组头的「配置」）：
             *   一级列表只剩聚合那一条，二级页里才有这 47 条（带勾选、可停用）。
             * ⚠️ `hidden` 只影响**列表展示**：搜索仍经聚合扇出到它们，收藏/进度不受影响。
             * ```
             */
            hidden,
        };
        Ok(Self {
            manifest,
            api: api.trim().to_string(),
            ext: ext.to_string(),
            site,
            http_routing: None,
            classes,
            parsers: Vec::new(),
        })
    }

    /// 测试专用：直接注入一个 site（用于断言"search 真的转发到 site"）
    #[cfg(test)]
    pub(crate) fn for_test(id: &str, site: Arc<dyn CspSite>, ext: &str) -> Self {
        let capabilities = crate::model::Capabilities {
            vod: !site.is_live() && !site.is_search_only(),
            live: site.is_live(),
            search: site.supports_search(),
            multi_source: true,
            catalog_only: site.is_catalog_only(),
            ..Default::default()
        };
        Self {
            manifest: ProviderManifest {
                id: id.to_string(),
                name: id.to_string(),
                version: "0".into(),
                kind: "tvbox".into(),
                source_type: None,
                description: None,
                icon: None,
                id_prefixes: Vec::new(),
                capabilities,
                cover_headers: Vec::new(),
                config: Vec::new(),
                api_version: 1,
                theme_color: None,
                working: true,
                broken_reason: None,
                enabled: None,
                hidden: false,
            },
            api: "csp_Test".into(),
            ext: ext.to_string(),
            site,
            http_routing: None,
            classes: Vec::new(),
            parsers: Vec::new(),
        }
    }

    /// `CspList` → `Page<MediaItem>`（**list 与 search 共用**，避免两份映射漂移）
    fn page_of(&self, out: CspList) -> Page<MediaItem> {
        Page {
            items: out
                .items
                .into_iter()
                .map(|i| to_item(&self.manifest.id, i))
                .collect(),
            page: out.page,
            page_count: out.page_count,
            total: out.total,
        }
    }

    /// 配置里的原始 api（`csp_Xxx`）
    pub fn api(&self) -> &str {
        &self.api
    }

    /// Every refresh uses the current source directory, including an empty result.
    /// A request error remains an error; persisted classes cannot mask it as success.
    async fn categories_or_probe(&self) -> Result<Vec<Category>> {
        let categories = self
            .site
            .categories(&self.ext)
            .await
            .map_err(|e| classify_err(self.site.class(), e))?;
        log::debug!("CSP {} current categories: {}, imported snapshot: {}",
            self.manifest.id, categories.len(), self.classes.len());
        Ok(categories)
    }

    fn filter_unparsed_web_lines(&self, episodes: &mut Vec<super::CspEpisode>) {
        if !self.parsers.is_empty() || episodes.is_empty() {
            return;
        }
        // (line_code, raw_flag, has_direct, has_web_page)
        let mut lines: Vec<(String, String, bool, bool)> = Vec::new();
        let mut line_index: std::collections::HashMap<String, usize> = std::collections::HashMap::new();
        for ep in episodes.iter() {
            let code = line_code(&ep.flag).to_string();
            let direct = episode_has_direct_media_url(&ep.id);
            let web_page = episode_embedded_url(&ep.id).is_some_and(is_unparsed_web_page_url);
            if let Some(&idx) = line_index.get(&code) {
                lines[idx].2 |= direct;
                lines[idx].3 |= web_page;
            } else {
                line_index.insert(code.clone(), lines.len());
                lines.push((code, ep.flag.clone(), direct, web_page));
            }
        }
        if !lines.iter().any(|(_, _, has_direct, _)| *has_direct) {
            return;
        }
        let drop_codes: std::collections::HashSet<String> = lines
            .into_iter()
            .filter(|(_, flag, has_direct, has_web_page)| {
                !*has_direct && *has_web_page && !self.site.line_has_site_parser(flag)
            })
            .map(|(code, _, _, _)| code)
            .collect();
        if drop_codes.is_empty() {
            return;
        }
        let retained_count = episodes
            .iter()
            .filter(|ep| !drop_codes.contains(line_code(&ep.flag)))
            .count();
        if retained_count == 0 {
            return;
        }
        episodes.retain(|ep| !drop_codes.contains(line_code(&ep.flag)));
    }

    fn parser_http_client(&self) -> Option<reqwest::Client> {
        if let Some((proxy, provider_id)) = &self.http_routing {
            return proxy.client_for(provider_id, None).ok();
        }
        reqwest::Client::builder()
            .no_proxy()
            .timeout(std::time::Duration::from_secs(8))
            .user_agent("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36")
            .build()
            .ok()
    }

    async fn read_bounded_text(
        mut resp: reqwest::Response,
        deadline: tokio::time::Instant,
        max_bytes: usize,
    ) -> Option<String> {
        let mut buf = Vec::new();
        while buf.len() < max_bytes {
            let chunk = match tokio::time::timeout_at(deadline, resp.chunk()).await {
                Ok(Ok(Some(c))) => c,
                Ok(Ok(None)) => break,
                _ => return None,
            };
            let remain = max_bytes.saturating_sub(buf.len());
            if chunk.len() > remain {
                buf.extend_from_slice(&chunk[..remain]);
                break;
            }
            buf.extend_from_slice(&chunk);
        }
        if buf.is_empty() {
            return None;
        }
        Some(String::from_utf8_lossy(&buf).into_owned())
    }

    async fn try_parse_indirect_url(
        &self,
        page_url: &str,
    ) -> Option<(String, crate::model::StreamOrigin)> {
        const TOTAL_BUDGET: std::time::Duration = std::time::Duration::from_secs(12);
        const PER_REQUEST_CAP: std::time::Duration = std::time::Duration::from_secs(5);
        const MAX_BODY_BYTES: usize = 1024 * 1024;

        let client = self.parser_http_client()?;
        let total_deadline = tokio::time::Instant::now() + TOTAL_BUDGET;

        let step_deadline = (tokio::time::Instant::now() + PER_REQUEST_CAP).min(total_deadline);
        if let Ok(Ok(resp)) = tokio::time::timeout_at(step_deadline, client.get(page_url).send()).await {
            if resp.status().is_success() {
                if let Some(html) = Self::read_bounded_text(resp, step_deadline, MAX_BODY_BYTES).await {
                    if let Some(found) = crate::tvbox::extract_m3u8(&html, page_url) {
                        return Some((found, crate::model::StreamOrigin::Source));
                    }
                }
            }
        }
        for base in &self.parsers {
            let now = tokio::time::Instant::now();
            if now >= total_deadline {
                break;
            }
            let base = base.trim();
            if !base.starts_with("http://") && !base.starts_with("https://") {
                continue;
            }
            let req_deadline = (now + PER_REQUEST_CAP).min(total_deadline);
            let req_url = format!("{base}{}", urlencoding::encode(page_url));
            let resp = match tokio::time::timeout_at(req_deadline, client.get(&req_url).send()).await {
                Ok(Ok(r)) if r.status().is_success() => r,
                _ => continue,
            };
            let Some(text) = Self::read_bounded_text(resp, req_deadline, MAX_BODY_BYTES).await else {
                continue;
            };
            if let Some(found) = crate::tvbox::extract_parser_media_url(&text, base)
                .or_else(|| crate::tvbox::extract_m3u8(&text, &req_url))
            {
                return Some((found, crate::model::StreamOrigin::Parser));
            }
        }
        None
    }
}

fn classify_err(class: &str, e: String) -> ProviderError {
    // 将协议的显式登录要求转换为结构化错误，不从正文推断账号类型。
    if let Some(rest) = e.strip_prefix("NEED_LOGIN:") {
        let (kind, msg) = match rest.split_once('|') {
            Some((k, m)) => (k.to_string(), m.to_string()),
            None => ("unknown".to_string(), rest.to_string()),
        };
        let mut err = ProviderError::unauthorized(msg.chars().take(200).collect::<String>());
        err.login_kind = Some(kind);
        return err;
    }
    if matches!(class, super::webdav::WebDAV::CLASS
        | super::a_list::AList::CLASS) {
        for (prefix, kind) in [("unauthorized:", ErrorKind::Unauthorized), ("not_found:", ErrorKind::NotFound)] {
            if let Some(detail) = e.strip_prefix(prefix) {
                return ProviderError::new(kind, detail.trim().chars().take(200).collect::<String>());
            }
        }
    }
    for (prefix, kind) in [("network:", ErrorKind::Network), ("parse:", ErrorKind::Parse)] {
        if let Some(detail) = e.strip_prefix(prefix) {
            let message = match class {
                    super::app99::App99::CLASS | super::webdav::WebDAV::CLASS
                    | super::xpg_app::XpgApp::CLASS => detail.trim(),
                _ => &e,
            };
            return ProviderError::new(kind, message.chars().take(200).collect::<String>());
        }
    }
    let head = e.chars().take(200).collect::<String>();
    if e.starts_with("unsupported:") { return ProviderError::new(ErrorKind::Unsupported, head); }
    if e.starts_with("HTTP ") || e.contains("请求 ") || e.contains("读取 ") {
        ProviderError::network(head)
    } else if e.contains("code=") || e.contains("不是 JSON") {
        ProviderError::parse(head)
    } else if e.contains("不支持") || e.contains("尚未实现") {
        ProviderError::new(ErrorKind::Unsupported, head)
    } else {
        ProviderError::new(ErrorKind::Other, head)
    }
}

/// 剧集 id 是否可**直接交给 site.play()**（无需再走一次 detail 二跳）
pub fn episode_id_is_direct_play(episode: &str) -> bool {
    episode.contains('|')
        || episode.starts_with("http://")
        || episode.starts_with("https://")
        || super::app99::is_episode_id(episode)
}

fn xbpq_stream_kind(raw: &str) -> StreamKind {
    let Ok(url) = reqwest::Url::parse(raw) else { return StreamKind::Mp4 };
    if !matches!(url.scheme(), "http" | "https") { return StreamKind::Mp4; }
    // from_url matches substrings, so pass only the final manifest suffix.
    let file = url.path().rsplit('/').next().unwrap_or_default();
    let Some(dot) = file.rfind('.') else { return StreamKind::Mp4 };
    let suffix = &file[dot..];
    if suffix.eq_ignore_ascii_case(".m3u8") || suffix.eq_ignore_ascii_case(".mpd") {
        StreamKind::from_url(suffix)
    } else {
        StreamKind::Mp4
    }
}

fn to_item(provider_id: &str, it: super::CspItem) -> MediaItem {
    MediaItem {
        id: MediaId::new(provider_id, it.id),
        title: it.title,
        cover: it.cover,
        subtitle: it.subtitle,
        badges: Vec::new(),
        kind: MediaKind::Movie,
        description: None,
    }
}

#[async_trait]
impl MediaProvider for CspProvider {
    fn manifest(&self) -> &ProviderManifest {
        &self.manifest
    }

    fn csp_class(&self) -> Option<&'static str> {
        Some(self.site.class())
    }

    async fn home(&self) -> Result<Vec<Section>> {
        let classes = self.categories_or_probe().await?;
        Ok(classes
            .iter()
            .take(HOME_SECTIONS)
            .map(|c| Section {
                id: format!("{}-{}", self.manifest.id, c.id),
                title: c.name.clone(),
                source: SectionSource::Category {
                    category_id: c.id.clone(),
                },
                items: Vec::new(),
            })
            .collect())
    }

    async fn categories(&self) -> Result<Vec<Category>> {
        self.categories_or_probe().await
    }

    async fn list(&self, req: ListRequest) -> Result<Page<MediaItem>> {
        let page = if req.page == 0 { 1 } else { req.page };
        let out = self
            .site
            .list_filtered(&req.category_id, page, &req.filters, &self.ext)
            .await
            .map_err(|e| classify_err(self.site.class(), e))?;
        Ok(self.page_of(out))
    }

    /// ★ 搜索：**同一套映射**（`page_of`），同一套错误分类（`classify_err`）
    ///
    /// # 为什么这条曾经整条缺失（真事故）
    /// `CspProvider` 只覆写了 home/categories/list/detail/resolve，**没有 search**
    /// ⇒ 落到 `MediaProvider::search` 的默认实现 `Err(unsupported("该源不支持搜索"))`。
    /// 而各 site 类上的 `CspSite::search` 是另一层 —— 两层没接上，
    /// 所以 `tvbox_agg` 扇出去、16 个子站被调，全都返回"不支持搜索" ⇒ 聚合搜索恒空。
    async fn search(&self, keyword: &str, page: u32) -> Result<Page<MediaItem>> {
        if !self.site.supports_search() {
            return Err(ProviderError::unsupported(format!(
                "{} 不支持搜索（该类的能力声明是 false）",
                self.site.class()
            )));
        }
        if !self.manifest.capabilities.search {
            return Err(ProviderError::unsupported("订阅配置不允许此源参与搜索"));
        }
        let page = if page == 0 { 1 } else { page };
        let out = self.site.search(keyword, page, &self.ext).await
            .map_err(|e| classify_err(self.site.class(), e))?;

        // 空结果与 list 同口径：返回**空页**（让 registry 记成"命中但 0 条"），
        // 不报错 —— 搜索没有结果是正常结果，不是故障。
        Ok(self.page_of(out))
    }

    async fn live_channels(&self) -> Result<Vec<LiveChannel>> {
        if !self.site.is_live() {
            return Err(ProviderError::unsupported("该源不支持直播"));
        }
        let home = match self.site.fixed_live_categories() {
            Some(categories) => super::CspHome { categories, items: Vec::new() },
            None => self.site.home(&self.ext).await
                .map_err(|e| classify_err(self.site.class(), e))?,
        };
        let mut channels = Vec::new();
        let mut seen = std::collections::HashSet::new();
        for item in home.items {
            if seen.insert(item.id.clone()) {
                channels.push(LiveChannel {
                    id: item.id, name: item.title, logo: item.cover.clone(), cover: item.cover,
                    group: Some("推荐".into()), now_playing: item.subtitle,
                    platform: None, platform_id: None, category: None, category_id: None, category_path: Vec::new(),
                });
            }
        }
        let mut first_error = None;
        for category in home.categories {
            match self.site.list(&category.id, 1, &self.ext).await {
                Ok(page) => for item in page.items {
                    if seen.insert(item.id.clone()) {
                        channels.push(LiveChannel {
                            id: item.id, name: item.title, logo: item.cover.clone(), cover: item.cover,
                            group: Some(category.name.clone()), now_playing: item.subtitle,
                            platform: None, platform_id: None, category: None, category_id: None, category_path: Vec::new(),
                        });
                    }
                },
                Err(error) => { first_error.get_or_insert(error); }
            }
        }
        if channels.is_empty() {
            if let Some(error) = first_error {
                return Err(classify_err(self.site.class(), error));
            }
        }
        Ok(channels)
    }

    async fn live_stream(&self, channel_id: &str) -> Result<Vec<StreamCandidate>> {
        if !self.site.is_live() {
            return Err(ProviderError::unsupported("该源不支持直播"));
        }
        let detail = self.site.live_detail_for_stream(channel_id, &self.ext).await
            .map_err(|e| classify_err(self.site.class(), e))?;
        let mut streams = Vec::new();
        let mut first_error = None;
        for episode in detail.episodes {
            match self.site.play(&episode.flag, &episode.id, &self.ext).await {
                Ok(plays) => for play in plays {
                    let kind = StreamKind::from_url(&play.url);
                    let mut stream = StreamCandidate::new(play.url, kind).with_headers(play.headers);
                    let resolved_label = play.label.or_else(|| Some(episode.title.clone()));
                    stream.quality = resolved_label.clone();
                    stream.label = resolved_label;
                    stream.hls_query_policy = self.site.hls_query_policy(&stream.url, &self.ext);
                    streams.push(stream);
                },
                Err(error) => { first_error.get_or_insert(error); }
            }
        }
        if streams.is_empty() {
            return Err(classify_err(self.site.class(), first_error.unwrap_or_else(|| "当前直播没有可用线路".into())));
        }
        Ok(streams)
    }


    async fn detail(&self, id: &MediaId) -> Result<MediaDetail> {
        let mut d = self
            .site
            .detail(&id.native, &self.ext)
            .await
            .map_err(|e| classify_err(self.site.class(), e))?;
        prioritize_direct_detail_episodes(&mut d.episodes);
        self.filter_unparsed_web_lines(&mut d.episodes);
        let mut line_orders = std::collections::HashMap::<String, u32>::new();
        let episodes: Vec<Episode> = d
            .episodes
            .iter()
            .map(|e| {
                let line = line_code(&e.flag);
                let order = line_orders.entry(line.to_string()).or_default();
                *order += 1;
                Episode {
                // ★ 剧集 id 就是 `bvid|cid`，resolve() 直接用它取流
                id: e.id.clone(),
                title: if e.title.is_empty() {
                    format!("第{}集", *order)
                } else {
                    e.title.clone()
                },
                order: *order,
                player_id: None,
                // ★ 线路名透出到 wire（多线路源靠它分组；单线路源是"默认"/play_from 名）
                flag: e.flag.clone(),
            }})
            .collect();
        let mut sources: Vec<PlaySource> = Vec::new();
        let mut source_indices = std::collections::HashMap::<String, usize>::new();
        for episode in &episodes {
            let code = line_code(&episode.flag);
            if let Some(index) = source_indices.get(code).copied() {
                sources[index].count += 1;
            } else {
                source_indices.insert(code.to_string(), sources.len());
                sources.push(PlaySource {
                    code: code.to_string(),
                    title: if code == "default" { self.manifest.name.clone() } else { code.to_string() },
                    count: 1,
                    nested: Vec::new(),
                });
            }
        }
        let mut meta = serde_json::Map::new();
        if self.site.detail_owns_episode_catalogue() {
            meta.insert("episode_catalogue_in_detail".into(), true.into());
        }
        Ok(MediaDetail {
            id: MediaId::new(&self.manifest.id, d.id),
            title: d.title,
            cover: d.cover,
            description: d.description,
            badges: Vec::new(),
            kind: MediaKind::Movie,
            meta,
            sources,
            episodes,
        })
    }

    async fn episodes(&self, id: &MediaId, source_code: &str) -> Result<Vec<Episode>> {
        let detail = self.detail(id).await?;
        // Persisted pre-grouping "default" sessions still expose their old list.
        if source_code.is_empty() || (source_code == "default" && !detail.sources.iter().any(|s| s.code == "default")) {
            return Ok(detail.episodes);
        }
        if !detail.sources.iter().any(|source| source.code == source_code) {
            return Err(ProviderError::new(ErrorKind::NotFound, "所选线路不存在，请重新选择"));
        }
        Ok(detail.episodes.into_iter().filter(|episode| line_code(&episode.flag) == source_code).collect())
    }

    async fn probe_candidate(&self, id: &MediaId, episode: &Episode) -> Option<StreamCandidate> {
        match self.probe_candidate_outcome(id, episode).await {
            crate::provider::ProbeCandidateOutcome::Candidate(candidate) => Some(candidate),
            crate::provider::ProbeCandidateOutcome::Unsupported
            | crate::provider::ProbeCandidateOutcome::Failed => None,
        }
    }

    async fn probe_candidate_outcome(
        &self,
        id: &MediaId,
        episode: &Episode,
    ) -> crate::provider::ProbeCandidateOutcome {
        use crate::provider::ProbeCandidateOutcome;
        let class = self.site.class();
        let (url, headers) = match episode_embedded_url(&episode.id) {
            Some(url)
                if super::app_ys_v2::is_direct_media_url(url)
                    && !is_appget_parser_endpoint(class, url) =>
            {
                (url.to_owned(), vec![])
            }
            _ => match self
                .site
                .probe_play_result(&id.native, &episode.flag, &episode.id, &self.ext)
                .await
            {
                Some(Ok(play)) => (play.url, play.headers),
                Some(Err(_)) => return ProbeCandidateOutcome::Failed,
                None => {
                    if skips_play_fallback_probe(class) {
                        return ProbeCandidateOutcome::Unsupported;
                    }
                    match self.site.play(&episode.flag, &episode.id, &self.ext).await {
                        Ok(plays) => {
                            let has_web_page = plays.iter().any(|p| is_unparsed_web_page_url(p.url.trim()));
                            let Some(play) = plays.into_iter().find(|p| {
                                let trimmed = p.url.trim();
                                !trimmed.is_empty() && !is_unparsed_web_page_url(trimmed)
                            }) else {
                                return if has_web_page {
                                    ProbeCandidateOutcome::Unsupported
                                } else {
                                    ProbeCandidateOutcome::Failed
                                };
                            };
                            (play.url, play.headers)
                        }
                        Err(_) => return ProbeCandidateOutcome::Failed,
                    }
                }
            },
        };
        let trimmed = url.trim();
        if trimmed.is_empty() {
            return ProbeCandidateOutcome::Failed;
        }
        if is_unparsed_web_page_url(trimmed) {
            return ProbeCandidateOutcome::Unsupported;
        }
        let kind = if crate::hls_facts::looks_like_hls_url(trimmed) {
            StreamKind::Hls
        } else {
            StreamKind::Mp4
        };
        ProbeCandidateOutcome::Candidate(StreamCandidate::new(trimmed.to_owned(), kind).with_headers(headers))
    }

    async fn resolve(&self, id: &MediaId, req: &PlayRequest) -> Result<Vec<StreamCandidate>> {
        let source = req.source_code.as_deref().filter(|source| !source.is_empty());
        let explicit_flag = req.flag.as_deref().filter(|flag| !flag.is_empty());
        if let (Some(source), Some(flag)) = (source, explicit_flag) {
            if source != "default" && source != flag {
                return Err(ProviderError::new(ErrorKind::Other, "剧集与所选线路不一致，请重新选择"));
            }
        }
        let mut flag = explicit_flag.or(source.filter(|source| *source != "default")).unwrap_or("").to_string();
        // ★ 与 tvbox.rs 的 appleCMS 分支同一条规矩（那边踩过「第二集播出第一集」）：
        //   剧集 id（这里形如 `bvid|cid`）优先于条目 id。
        let episode = match req.episode_id.as_deref() {
            Some(e) if !e.trim().is_empty() => e.trim().to_string(),
            _ => id.native.clone(),
        };
        let context = super::app99::episode_context(&episode);
        let spec_title = req.episode_title.clone().or_else(|| context.as_ref().map(|c| c.0.clone())).unwrap_or_default();
        let spec_order = req.episode_order.or_else(|| context.as_ref().map(|c| c.1));
        // Bare item IDs need detail lookup; explicit selection still takes precedence.
        let xbpq = self.site.class() == super::xbpq::Xbpq::CLASS;
        let explicit_selected = req.episode_id.as_deref().is_some_and(|selected_id| {
            !selected_id.trim().is_empty() && (!xbpq || selected_id.trim() != id.native)
        });
        let episode_is_content_id = !explicit_selected;
        let episode = if !(xbpq && episode_is_content_id)
            && !self.site.requires_detail_for_play(&episode)
            && (episode_id_is_direct_play(&episode)
                || (explicit_selected && self.site.accepts_selected_episode_id(&episode))) {
            episode
        } else {
            let mut d = self
                .site
                .detail(&episode, &self.ext)
                .await
                .map_err(|e| classify_err(self.site.class(), e))?;
            prioritize_direct_detail_episodes(&mut d.episodes);
        self.filter_unparsed_web_lines(&mut d.episodes);
            let default_group = source == Some("default") && explicit_flag.is_none()
                && d.episodes.iter().any(|e| e.flag.is_empty() || e.flag == "default");
            if xbpq && !flag.is_empty() && !default_group && !d.episodes.is_empty()
                && !d.episodes.iter().any(|episode| episode.flag == flag)
            {
                return Err(ProviderError::new(ErrorKind::NotFound, "所选线路不存在，请重新选择"));
            }
            let episodes: Vec<_> = d.episodes.iter().enumerate()
                .filter(|(_, episode)| {
                    if !flag.is_empty() { episode.flag == flag }
                    else if default_group { episode.flag.is_empty() || episode.flag == "default" }
                    else { true }
                })
                .collect();
            if xbpq && !spec_title.trim().is_empty()
                && !episodes.iter().any(|(_, episode)| episode.title.trim() == spec_title.trim())
                && d.episodes.iter().any(|episode| {
                    episode.title.trim() == spec_title.trim()
                        && (!flag.is_empty() && episode.flag != flag
                            || default_group && !episode.flag.is_empty() && episode.flag != "default")
                })
            {
                return Err(ProviderError::new(ErrorKind::Other, "剧集与所选线路不一致，请重新选择"));
            }
            if episodes.is_empty() {
                return Err(ProviderError::new(ErrorKind::NotFound, "这个条目没有可播放的剧集"));
            }
            let mut fallback_orders = std::collections::HashMap::<&str, u32>::new();
            let names: Vec<_> = episodes.iter().map(|(_, episode)| {
                let order = fallback_orders.entry(line_code(&episode.flag)).or_default();
                *order += 1;
                if episode.title.is_empty() { format!("第{}集", *order) }
                else { episode.title.clone() }
            }).collect();
            let distinct_lines: std::collections::HashSet<_> = episodes.iter()
                .map(|(_, episode)| line_code(&episode.flag))
                .collect();
            let line_scoped = !flag.is_empty() || default_group || distinct_lines.len() <= 1;
            let selected_index = if spec_title.is_empty() && spec_order.is_none() {
                0
            } else if xbpq && line_scoped && spec_order.is_some_and(|order| order > 0) {
                let order = spec_order.expect("guarded positive order");
                let index = usize::try_from(order - 1)
                    .map_err(|_| ProviderError::new(ErrorKind::NotFound, "所选集序号无效，请刷新详情后选择"))?;
                let Some((_, selected)) = episodes.get(index) else {
                    return Err(ProviderError::new(ErrorKind::NotFound, format!("所选线路没有第{order}集，请刷新详情后选择")));
                };
                if !spec_title.trim().is_empty()
                    && !selected.title.trim().is_empty()
                    && selected.title.trim() != spec_title.trim()
                    && d.episodes.iter().any(|episode| episode.title.trim() == spec_title.trim())
                {
                    return Err(ProviderError::new(ErrorKind::Other, "剧集与所选线路不一致，请重新选择"));
                }
                index
            } else if !spec_title.trim().is_empty() {
                let mut matching = names.iter().enumerate()
                    .filter(|(_, name)| name.trim() == spec_title.trim());
                let Some((index, _)) = matching.next() else {
                    let missing = spec_order.filter(|n| *n > 0)
                        .map(|n| format!("第{n}集")).unwrap_or_else(|| "所选剧集".into());
                    return Err(ProviderError::new(ErrorKind::NotFound, format!("未找到{missing}，请重新选择")));
                };
                if matching.next().is_some() {
                    return Err(ProviderError::new(ErrorKind::Other, "多个剧集同名，请选择具体线路与剧集"));
                }
                index
            } else if !line_scoped {
                return Err(ProviderError::new(ErrorKind::Other, "请先选择播放线路，再按集序播放"));
            } else {
                spec_order.and_then(|n| n.checked_sub(1)).map(|n| n as usize)
                    .filter(|i| *i < names.len())
                    .ok_or_else(|| ProviderError::new(ErrorKind::NotFound, "所选线路没有此集，请重新选择"))?
            };
            let selected = episodes[selected_index].1;
            if flag.is_empty() { flag = selected.flag.clone(); }
            selected.id.clone()
        };
        // Explicit flag wins; otherwise use the selected source/episode's actual flag.
        let plays = self
            .site
            .play_resolved(&flag, &episode, &self.ext)
            .await
            .map_err(|e| classify_err(self.site.class(), e))?;
        if plays.is_empty() {
            return Err(ProviderError::new(
                ErrorKind::Other,
                "取流没有返回任何地址（上游没给 durl）",
            ));
        }
        let mut out: Vec<StreamCandidate> = Vec::new();
        for (p, origin) in plays {
            let mut resolved_url = p.url;
            let mut resolved_origin = origin;
            if !self.site.is_audio_only()
                && !self.parsers.is_empty()
                && (resolved_url.starts_with("http://") || resolved_url.starts_with("https://"))
                && !super::app_ys_v2::is_direct_media_url(&resolved_url)
            {
                if let Some((parsed_url, parsed_origin)) = self.try_parse_indirect_url(&resolved_url).await {
                    resolved_url = parsed_url;
                    resolved_origin = parsed_origin;
                }
            }
            let line_flag = if !flag.is_empty() {
                flag.as_str()
            } else {
                p.label.as_deref().unwrap_or("")
            };
            if !self.site.is_audio_only()
                && self.parsers.is_empty()
                && !self.site.line_has_site_parser(line_flag)
                && is_unparsed_web_page_url(&resolved_url)
            {
                return Err(ProviderError::new(
                    ErrorKind::Unsupported,
                    "该线路为第三方播放网页，当前未配置可用解析服务，请切换其他播放源",
                ));
            }
            let kind = if self.site.is_audio_only() {
                StreamKind::AudioOnly
            } else if let Some(detected) = self.site.detected_stream_kind(&resolved_url) {
                detected
            } else {
                xbpq_stream_kind(&resolved_url)
            };
            let mut c = StreamCandidate::new(resolved_url, kind).with_headers(p.headers).with_origin(resolved_origin);
            c.hls_query_policy = self.site.hls_query_policy(&c.url, &self.ext);
            if c.hls_query_policy.is_some() { c.kind = StreamKind::Hls; }
            if let Some(label) = p.label {
                c = c.with_quality(label.clone()).with_label(label);
            }
            out.push(c);
        }
        Ok(out)
    }
}

/// 导入/更新时用的**真探测**：问一次 home()，把分类翻出来
///
/// # 为什么要真探测，而不是「先注册、用到再说」
/// ```text
/// ① 导入报告里的「分类数」必须是真数字（0 和「没探测」是两件事）
/// ② 一类都没取到 ⇒ 这个源当下就是不可用的，必须进 skipped 并说明原因，
///    而不是让用户点进去才发现是空的
/// ```
/// ★ 探测失败**不伪造分类**：原样把上游错误交给调用方。
pub async fn probe_categories(
    api: &str,
    ext: &str,
    client: &reqwest::Client,
    proxy: Option<Arc<crate::proxy::ProxyStore>>,
) -> std::result::Result<Vec<TvboxCategoryEntry>, String> {
    let site: Arc<dyn CspSite> = if proxy.is_none() && super::class_of(api) == Some(super::xbpq::Xbpq::CLASS) {
        Arc::new(super::xbpq::Xbpq::with_client(client.clone()))
    } else {
        route(api).ok_or_else(|| super::unimplemented_reason(api))?
    };
    if let Some(proxy) = proxy {
        site.set_http_context(proxy, crate::proxy::GLOBAL_PROXY);
    }
    site.validate_config(ext)?;
    if site.is_search_only() {
        return Ok(Vec::new());
    }
    let home = site.home(ext).await?;
    if home.categories.is_empty() {
        return Err("上游没有返回任何分类（home 为空）".to_string());
    }
    Ok(home
        .categories
        .into_iter()
        .map(|c| TvboxCategoryEntry {
            id: c.id,
            name: c.name,
            pid: None,
        })
        .collect())
}


#[cfg(test)]
#[path = "app_drama_availability_tests.rs"]
mod app_drama_availability_tests;


#[cfg(test)]
#[path = "provider_app_drama_error_tests_v2.rs"]
mod app_drama_error_tests_v2;

#[cfg(test)]
mod tests {
    use super::*;

    // 脱敏回放：仅回环服务接收请求，页面与媒体样例使用保留域名。

    #[test]
    fn new_rejects_unimplemented_class() {
        let sample = crate::csp::unimplemented_sample();
        let err = CspProvider::new("id", "名", sample, "", Vec::new(), false, false)
            .err()
            .expect("没实现的类不能建 Provider");
        // ★ 文案的唯一来源是 `unimplemented_reason`（App99 这种"有具体原因"的类
        //   文案会是"暂不可用：…"，硬编码"尚未实现"就会随升级假红）
        assert_eq!(err, crate::csp::unimplemented_reason(sample));
    }
    #[test]
    fn only_supported_episode_shapes_skip_the_detail_lookup() {
        assert!(episode_id_is_direct_play("line|1|stream"));
        assert!(episode_id_is_direct_play("https://media.invalid/video.mp4"));
        assert!(!episode_id_is_direct_play("42"));
    }


    // ── 可见性：由**显式参数**决定（不是 id 前缀，也不是"是不是 csp"）──────────
    #[test]
    fn tvbox_imported_csp_subsites_are_hidden() {
        // tvbox.rs 的 csp_id_base() 产出 `csp-<class>-<crc32>` 这种 id
        let p = CspProvider::new(
            "csp-appget-00000001", "测试", "csp_AppGet", "", Vec::new(),
            true,  // from_import
            true,  // hidden
        )
        .expect("csp_AppGet 必须能建 Provider");
        assert!(
            p.manifest().hidden,
            "★ 由 TVBox 导入的 csp 子站必须 hidden（否则 A′ 里 16 个子站又全冒出来）"
        );
    }

    /*
     * ★★★ 2026-10-28 改判（Owner 图1 逐字）：
     * > Tvbox聚合源，是归属于 tvbox哪个源的…应该属于第二个的二级页面，
     * > 而不是直接平铺 这样子会引起误会
     *
     * 改前（A′ 2026-10-27）：内置 csp 源**必须可见** —— 那时确实需要让用户看见新源。
     * 改后：内置源与导入子站一样**藏进聚合二级页**，一级列表只剩聚合那一条。
     * ⇒ 判据跟着翻面，但保留"可见性由显式参数决定"这条更重要的不变量。
     */
    #[test]
    fn builtin_csp_provider_is_hidden_by_owner_decision() {
        let p = CspProvider::new(
            "csp-apprj", "内置测试", "csp_AppRJ", "", Vec::new(),
            false, // from_import = false（它是内置源，不是导入的）
            true,  // hidden —— Owner 2026-10-28：藏进聚合二级页
        )
        .expect("合法");
        assert!(
            p.manifest().hidden,
            "★ 内置 csp 源现在也要 hidden（Owner：平铺在一级列表会引起误会）"
        );
        // 但**能力位**必须还在：hidden 只影响展示，不影响搜索/路由
        assert!(
            p.manifest().capabilities.vod,
            "★ hidden 不许把能力位也藏掉（否则聚合扇出/搜索会少它）"
        );
    }

    #[test]
    fn visibility_comes_from_the_parameter_not_the_id_prefix() {
        // 同一个"像 csp"的 id：传 visible 就可见
        let visible = CspProvider::new(
            "csp-builtin-x", "内置（名字像导入）", "csp_AppGet", "", Vec::new(), false, false,
        )
        .expect("合法");
        assert!(
            !visible.manifest().hidden,
            "★ 判据是显式参数 —— 名字叫 `csp-builtin-x` 也不会被前缀判断藏掉"
        );
        // 同一个 id：传 hidden 就藏（证明这条不是"永远可见"的假绿）
        let hidden = CspProvider::new(
            "csp-builtin-x", "导入", "csp_AppGet", "", Vec::new(), true, true,
        )
        .expect("合法");
        assert!(hidden.manifest().hidden, "显式 hidden=true ⇒ 必须藏");
    }


    // ── ★ 搜索打通的三条门禁 ─────────────────────────────────────────────
    struct FakeSite {
        supports: bool,
        seen: std::sync::Mutex<Vec<(String, u32, String)>>,
    }

    struct EpisodeFixtureSite {
        class: &'static str,
        episodes: Vec<crate::csp::CspEpisode>,
        resolve_play: bool,
        details: std::sync::atomic::AtomicUsize,
        plays: std::sync::atomic::AtomicUsize,
        played_ids: std::sync::Mutex<Vec<String>>,
    }

    #[async_trait]
    impl CspSite for EpisodeFixtureSite {
        fn class(&self) -> &'static str { self.class }
        fn supports_search(&self) -> bool { false }
        async fn home(&self, _: &str) -> std::result::Result<crate::csp::CspHome, String> { Ok(Default::default()) }
        async fn list(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> { Ok(Default::default()) }
        async fn search(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> { Err("夹具不支持搜索".into()) }
        async fn detail(&self, id: &str, _: &str) -> std::result::Result<crate::csp::CspDetail, String> {
            self.details.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Ok(crate::csp::CspDetail { id:id.into(), title:"剧集".into(), episodes:self.episodes.clone(), ..Default::default() })
        }
        async fn play(&self, _: &str, id: &str, _: &str) -> std::result::Result<Vec<crate::csp::CspPlay>, String> {
            self.plays.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            self.played_ids.lock().unwrap().push(id.into());
            if self.resolve_play {
                Ok(vec![crate::csp::CspPlay { url:"https://cdn.invalid/video.mp4".into(), headers:Default::default(), label:None }])
            } else {
                Err("分享文件不应调用源的播放页解析".into())
            }
        }
    }

    fn episode_fixture(episodes: Vec<crate::csp::CspEpisode>) -> Arc<EpisodeFixtureSite> {
        episode_fixture_as("EpisodeFixture", episodes, false)
    }

    fn episode_fixture_as(class: &'static str, episodes: Vec<crate::csp::CspEpisode>, resolve_play: bool) -> Arc<EpisodeFixtureSite> {
        Arc::new(EpisodeFixtureSite {
            class, episodes, resolve_play, details: std::sync::atomic::AtomicUsize::new(0),
            plays: std::sync::atomic::AtomicUsize::new(0),
            played_ids: std::sync::Mutex::new(Vec::new()),
        })
    }

    struct DirectStreamSite {
        audio_only: bool,
        hls_policy: bool,
    }

    #[async_trait]
    impl CspSite for DirectStreamSite {
        fn class(&self) -> &'static str { super::super::xbpq::Xbpq::CLASS }
        fn supports_search(&self) -> bool { false }
        fn is_audio_only(&self) -> bool { self.audio_only }
        fn hls_query_policy(&self, url: &str, _: &str) -> Option<crate::hls_query_policy::ScopedHlsQueryPolicy> {
            if !self.hls_policy { return None; }
            crate::hls_query_policy::ScopedHlsQueryPolicy::new(url, &["start"])
        }
        async fn home(&self, _: &str) -> std::result::Result<crate::csp::CspHome, String> { unreachable!() }
        async fn list(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> { unreachable!() }
        async fn search(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> { unreachable!() }
        async fn detail(&self, _: &str, _: &str) -> std::result::Result<crate::csp::CspDetail, String> { unreachable!() }
        async fn play(&self, _: &str, _: &str, ext: &str) -> std::result::Result<Vec<crate::csp::CspPlay>, String> {
            Ok(vec![crate::csp::CspPlay {
                url: ext.to_owned(), label: Some("main".into()),
                headers: vec![("Referer".into(), "https://catalogue.invalid/".into())],
            }])
        }
    }

    #[tokio::test]
    async fn direct_stream_kind_uses_resolved_manifest_suffix_and_preserves_overrides() {
        for (url, audio_only, hls_policy, expected) in [
            ("https://cdn.invalid/video/index.m3u8?start=1#part", false, false, "hls"),
            ("http://cdn.invalid/index.M3U8", false, false, "hls"),
            ("https://cdn.invalid/archive.m3u8/video.MPD?source=.m3u8", false, false, "dash"),
            ("https://cdn.invalid/archive.m3u8/video.mp4", false, false, "mp4"),
            ("https://cdn.invalid/media?name=index.m3u8#file.mpd", false, false, "mp4"),
            ("https://cdn.invalid/video.m3u8.bak", false, false, "mp4"),
            ("https://cdn.invalid/video.m3u8x", false, false, "mp4"),
            ("https://cdn.invalid/video.m3u8.mpd", false, false, "dash"),
            ("https://cdn.invalid/video.m3u8/", false, false, "mp4"),
            ("file:///local/video.m3u8", false, false, "mp4"),
            ("relative.m3u8", false, false, "mp4"),
            ("https://cdn.invalid/radio.m3u8", true, false, "audio_only"),
            ("https://cdn.invalid/stream?start=1", false, true, "hls"),
        ] {
            let site = Arc::new(DirectStreamSite { audio_only, hls_policy });
            let provider = CspProvider::for_test("direct-stream", site, url);
            let streams = provider.resolve(&MediaId::new("direct-stream", "work"), &PlayRequest {
                episode_id: Some("https://catalogue.invalid/play/1.html".into()), ..Default::default()
            }).await.unwrap();
            let [stream] = streams.as_slice() else { panic!("expected one stream") };
            assert_eq!(serde_json::to_value(stream).unwrap()["kind"], expected, "{url}");
            assert_eq!(stream.url, url);
            assert_eq!(stream.label.as_deref(), Some("main"));
            assert_eq!(stream.headers, [("Referer".into(), "https://catalogue.invalid/".into())]);
            assert_eq!(stream.hls_query_policy.is_some(), hls_policy);
        }
    }

    #[tokio::test]
    async fn xbpq_content_url_fallback_reads_detail_and_selects_within_line() {
        let episodes = vec![
            crate::csp::CspEpisode { id:"https://cdn.invalid/a1.mp4".into(), title:"Line A".into(), flag:"Line A".into() },
            crate::csp::CspEpisode { id:"https://cdn.invalid/b1.mp4".into(), title:"Line B".into(), flag:"Line B".into() },
            crate::csp::CspEpisode { id:"https://cdn.invalid/b2.mp4".into(), title:"Line B".into(), flag:"Line B".into() },
        ];
        let work = "https://catalogue.invalid/detail/work";
        let site = episode_fixture_as(super::super::xbpq::Xbpq::CLASS, episodes, true);
        let provider = CspProvider::for_test("xbpq-autoplay", site.clone(), "{}");
        let media = provider.resolve(&MediaId::new("xbpq-autoplay", work), &PlayRequest {
            episode_id: Some(work.into()), source_code: Some("Line B".into()),
            episode_order: Some(2), ..Default::default()
        }).await.unwrap();

        assert_eq!(*site.played_ids.lock().unwrap(), ["https://cdn.invalid/b2.mp4"]);
        assert_eq!(site.details.load(std::sync::atomic::Ordering::SeqCst), 1);
        assert_eq!(media[0].url, "https://cdn.invalid/video.mp4");
    }

    #[tokio::test]
    async fn xbpq_without_a_unique_line_does_not_guess_from_flattened_order() {
        let site = episode_fixture_as(super::super::xbpq::Xbpq::CLASS, vec![
            crate::csp::CspEpisode { id:"https://cdn.invalid/a1.mp4".into(), title:"Line A".into(), flag:"Line A".into() },
            crate::csp::CspEpisode { id:"https://cdn.invalid/b1.mp4".into(), title:"Line B".into(), flag:"Line B".into() },
        ], true);
        let provider = CspProvider::for_test("xbpq-autoplay", site.clone(), "{}");
        let error = provider.resolve(&MediaId::new("xbpq-autoplay", "https://catalogue.invalid/detail/work"), &PlayRequest {
            episode_order: Some(2), ..Default::default()
        }).await.unwrap_err();

        assert!(error.message.contains("选择播放线路"));
        assert!(site.played_ids.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn xbpq_unknown_line_is_not_reported_as_an_empty_catalogue() {
        let site = episode_fixture_as(super::super::xbpq::Xbpq::CLASS, vec![
            crate::csp::CspEpisode { id:"https://cdn.invalid/a1.mp4".into(), title:"Line A".into(), flag:"Line A".into() },
        ], true);
        let provider = CspProvider::for_test("xbpq-autoplay", site.clone(), "{}");
        let error = provider.resolve(&MediaId::new("xbpq-autoplay", "https://catalogue.invalid/detail/work"), &PlayRequest {
            source_code: Some("Line Missing".into()), ..Default::default()
        }).await.unwrap_err();

        assert_eq!(error.kind, ErrorKind::NotFound);
        assert!(error.message.contains("所选线路不存在"));
        assert!(site.played_ids.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn xbpq_explicit_episode_url_bypasses_content_detail_lookup() {
        let site = episode_fixture_as(super::super::xbpq::Xbpq::CLASS, vec![], true);
        let provider = CspProvider::for_test("xbpq-autoplay", site.clone(), "{}");
        let episode = "https://cdn.invalid/episode-2.html";
        let media = provider.resolve(&MediaId::new("xbpq-autoplay", "https://catalogue.invalid/detail/work"), &PlayRequest {
            episode_id: Some(episode.into()), episode_title: Some("第二集".into()),
            ..Default::default()
        }).await.unwrap();

        assert_eq!(site.details.load(std::sync::atomic::Ordering::SeqCst), 0);
        assert_eq!(*site.played_ids.lock().unwrap(), [episode]);
        assert_eq!(media[0].url, "https://cdn.invalid/video.mp4");
    }

    #[tokio::test]
    async fn selected_episode_metadata_survives_item_fallback() {
        let site = episode_fixture((1..=7).map(|n| crate::csp::CspEpisode {
            id: format!("https://cdn.invalid/episode-{n}.mp4"),
            title: format!("Anime - {n:02} (1080p).mkv"),
            flag: "高清".into(),
        }).collect());
        let provider = CspProvider::for_test("selected-fixture", site.clone(), "");
        let request = PlayRequest {
            episode_id: Some("item".into()),
            episode_title: Some("Anime - 03 (1080p).mkv".into()),
            episode_order: Some(3),
            flag: Some("高清".into()),
            ..Default::default()
        };
        let _ = provider.resolve(&MediaId::new("selected-fixture", "item"), &request).await;
        assert_eq!(*site.played_ids.lock().unwrap(), ["https://cdn.invalid/episode-3.mp4"],
            "item fallback must preserve the selected episode, not choose the first file");
    }

    #[tokio::test]
    async fn selected_episode_fallback_does_not_guess_missing_file() {
        let site = episode_fixture((1..=7).map(|n| crate::csp::CspEpisode {
            id: format!("https://cdn.invalid/episode-{n}.mp4"),
            title: format!("Anime - {n:02} (1080p).mkv"),
            flag: "高清".into(),
        }).collect());
        let provider = CspProvider::for_test("selected-fixture", site.clone(), "");
        let request = PlayRequest {
            episode_id: Some("item".into()),
            episode_title: Some("Anime - 08 (1080p).mkv".into()),
            episode_order: Some(8),
            flag: Some("高清".into()),
            ..Default::default()
        };
        let error = provider.resolve(&MediaId::new("selected-fixture", "item"), &request).await.unwrap_err();
        assert!(site.played_ids.lock().unwrap().is_empty(),
            "a missing selected episode must fail before any source playback call");
        assert!(error.message.contains("第8集"), "the error must name the missing selection");
    }

    #[tokio::test]
    async fn selected_episode_fallback_respects_line_and_rejects_ambiguity() {
        for flag in [Some("B"), None] {
            let site = episode_fixture(["A", "B"].into_iter().map(|line| crate::csp::CspEpisode {
                id: format!("https://cdn.invalid/{line}/episode-3.mp4"),
                title: "Anime - 03 (1080p).mkv".into(),
                flag: line.into(),
            }).collect());
            let provider = CspProvider::for_test("selected-fixture", site.clone(), "");
            let request = PlayRequest {
                episode_id: Some("item".into()),
                episode_title: Some("Anime - 03 (1080p).mkv".into()),
                episode_order: Some(3),
                flag: flag.map(str::to_string),
                ..Default::default()
            };
            let _ = provider.resolve(&MediaId::new("selected-fixture", "item"), &request).await;
            let seen = site.played_ids.lock().unwrap();
            if flag.is_some() {
                assert_eq!(*seen, ["https://cdn.invalid/B/episode-3.mp4"],
                    "identical names on another line cannot override the selected line");
            } else {
                assert!(seen.is_empty(), "ambiguous selected files cannot fall back to the first line");
            }
        }
    }

    struct SlowPlaybackSite {
        entered: tokio::sync::Notify,
        release: tokio::sync::Notify,
        owners: std::sync::Mutex<Vec<Option<String>>>,
    }

    #[async_trait]
    impl CspSite for SlowPlaybackSite {
        fn class(&self) -> &'static str { "SlowPlaybackFixture" }
        fn supports_search(&self) -> bool { false }
        async fn home(&self, _: &str) -> std::result::Result<crate::csp::CspHome, String> { Ok(Default::default()) }
        async fn list(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> { Ok(Default::default()) }
        async fn search(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> { Err("不支持搜索".into()) }
        async fn detail(&self, _: &str, _: &str) -> std::result::Result<crate::csp::CspDetail, String> { Err("不应调用详情".into()) }
        async fn play(&self, _: &str, id: &str, _: &str) -> std::result::Result<Vec<crate::csp::CspPlay>, String> {
            self.owners.lock().unwrap().push(None);
            if id.contains("slow") {
                self.entered.notify_one();
                self.release.notified().await;
            }
            if id.contains("error") { return Err("上游迟到的错误".into()); }
            Ok(vec![crate::csp::CspPlay {
                url:"https://cdn.invalid/video.mp4".into(), headers:Vec::new(), label:None,
            }])
        }
    }

    #[async_trait]
    impl CspSite for FakeSite {
        fn class(&self) -> &'static str {
            "Fake"
        }
        fn supports_search(&self) -> bool {
            self.supports
        }
        async fn home(&self, _ext: &str) -> std::result::Result<crate::csp::CspHome, String> {
            Ok(Default::default())
        }
        async fn list(&self, _tid: &str, _p: u32, _ext: &str) -> std::result::Result<CspList, String> {
            Ok(CspList::default())
        }
        async fn search(&self, kw: &str, page: u32, ext: &str) -> std::result::Result<CspList, String> {
            self.seen
                .lock()
                .unwrap()
                .push((kw.to_string(), page, ext.to_string()));
            Ok(CspList {
                items: vec![crate::csp::CspItem {
                    id: "native-1".into(),
                    title: "命中".into(),
                    cover: None,
                    subtitle: None,
                }],
                page,
                page_count: None,
                total: None,
            })
        }
        async fn detail(&self, _id: &str, _ext: &str) -> std::result::Result<crate::csp::CspDetail, String> {
            Ok(Default::default())
        }
        async fn play(
            &self,
            _f: &str,
            _id: &str,
            _ext: &str,
        ) -> std::result::Result<Vec<crate::csp::CspPlay>, String> {
            Ok(Vec::new())
        }
    }

    #[tokio::test]
    async fn search_forwards_to_site_with_ext() {
        let site = Arc::new(FakeSite {
            supports: true,
            seen: std::sync::Mutex::new(Vec::new()),
        });
        let p = CspProvider::for_test("csp-fake-1", site.clone(), "{\"site\":[\"x\"]}");
        let page = p.search("回放关键词", 2).await.expect("应转发成功");
        assert_eq!(page.items.len(), 1, "映射必须复用 list 那一套");
        let idstr = format!("{:?}", page.items[0].id);
        assert!(idstr.contains("native-1"), "id 必须原样带上 native id：{idstr}");
        let seen = site.seen.lock().unwrap().clone();
        assert_eq!(seen.len(), 1, "★ 必须真的调到 site.search 一次");
        assert_eq!(seen[0].0, "回放关键词");
        assert_eq!(seen[0].1, 2);
        assert_eq!(seen[0].2, "{\"site\":[\"x\"]}", "ext 必须原样透传");
    }

    #[tokio::test]
    async fn search_refuses_when_class_declares_false() {
        let site = Arc::new(FakeSite {
            supports: false,
            seen: std::sync::Mutex::new(Vec::new()),
        });
        let p = CspProvider::for_test("csp-fake-2", site.clone(), "");
        assert!(p.manifest().capabilities.search == false, "能力位必须跟着 supports_search");
        let err = p.search("x", 1).await.expect_err("声明 false 时不许搜");
        assert!(format!("{err}").contains("不支持搜索"), "{err}");
        assert!(site.seen.lock().unwrap().is_empty(), "不许偷偷发请求");
    }

    #[test]
    fn new_rejects_empty_id() {
        let err = CspProvider::new("", "名", "csp_AppGet", "", Vec::new(), false, false)
            .err()
            .expect("空 id 必须报错");
        assert_eq!(err, "源 id 为空");
    }

    #[test]
    fn invalid_configuration_does_not_advertise_search() {
        let p = CspProvider::new("generic-catalogue", "测试", "csp_AppGet", "{\"n\":\"x\"}", Vec::new(), false, false)
            .expect("csp_AppGet 必须能建 Provider");
        assert_eq!(p.api(), "csp_AppGet");
        assert_eq!(p.ext, "{\"n\":\"x\"}", "ext 必须原样透传");
        let m = p.manifest();
        assert_eq!(m.kind, "tvbox");
        assert!(!m.capabilities.vod);
        assert!(!m.capabilities.search);
        assert!(!m.working);
    }

    #[test]
    fn classify_err_maps_network_and_upstream_codes() {
        assert_eq!(classify_err("AppGet", "请求 x 失败：timeout".into()).kind, ErrorKind::Network);
        let e = classify_err("AppGet", "NEED_LOGIN:site:fixture|请先登录".into());
        assert_eq!(e.kind, ErrorKind::Unauthorized);
        assert_eq!(e.login_kind.as_deref(), Some("site:fixture"));
        assert!(e.needs_login);
        assert!(!e.message.contains("NEED_LOGIN"));
        let other = classify_err("AppGet", "请重新登录".into());
        assert_ne!(other.kind, ErrorKind::Unauthorized);
        assert_eq!(classify_err("AppGet", "HTTP 502（x）：bad".into()).kind, ErrorKind::Network);
        assert_eq!(
            classify_err("AppGet", "上游返回 code=-404 message=样片不存在".into()).kind,
            ErrorKind::Parse
        );
        assert_eq!(
            classify_err("AppGet", "csp_X 尚未实现".into()).kind,
            ErrorKind::Unsupported
        );
    }

    #[tokio::test]
    async fn detail_prioritizes_direct_lines_over_indirect_lines_stably() {
        let episodes = vec![
            crate::csp::CspEpisode {
                id: "web_a|0|https://web.invalid/watch/1.html".into(),
                title: "第1集".into(),
                flag: "web_a".into(),
            },
            crate::csp::CspEpisode {
                id: "web_b|0|https://web.invalid/watch/2".into(),
                title: "第1集".into(),
                flag: "web_b".into(),
            },
            crate::csp::CspEpisode {
                id: "direct_1|0|https://cdn.invalid/1/index.m3u8".into(),
                title: "第1集".into(),
                flag: "direct_1".into(),
            },
            crate::csp::CspEpisode {
                id: "direct_1|1|https://cdn.invalid/2/index.m3u8".into(),
                title: "第2集".into(),
                flag: "direct_1".into(),
            },
            crate::csp::CspEpisode {
                id: "direct_2|0|https://cdn.invalid/video.mp4".into(),
                title: "正片".into(),
                flag: "direct_2".into(),
            },
        ];
        let site = episode_fixture(episodes);
        let provider = CspProvider::for_test("multi-line", site, "")
            .with_parsers(vec!["https://jx.invalid/?url=".into()]);
        let detail = provider.detail(&MediaId::new("multi-line", "1")).await.unwrap();
        let source_codes: Vec<&str> = detail.sources.iter().map(|s| s.code.as_str()).collect();
        assert_eq!(source_codes, vec!["direct_1", "direct_2", "web_a", "web_b"]);
        assert_eq!(detail.episodes[0].flag, "direct_1");
        assert_eq!(detail.episodes[1].flag, "direct_1");
        assert_eq!(detail.episodes[2].flag, "direct_2");
    }

    #[tokio::test]
    async fn detail_filters_unparsed_web_lines_when_direct_line_exists_without_parsers() {
        struct ParserAwareFixture {
            episodes: Vec<crate::csp::CspEpisode>,
            parsed_flags: Vec<String>,
        }
        #[async_trait]
        impl CspSite for ParserAwareFixture {
            fn class(&self) -> &'static str { "ParserAwareFixture" }
            fn supports_search(&self) -> bool { false }
            fn line_has_site_parser(&self, flag: &str) -> bool {
                self.parsed_flags.iter().any(|f| f == flag)
            }
            async fn home(&self, _: &str) -> std::result::Result<crate::csp::CspHome, String> { unreachable!() }
            async fn list(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> { unreachable!() }
            async fn search(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> { unreachable!() }
            async fn detail(&self, id: &str, _: &str) -> std::result::Result<crate::csp::CspDetail, String> {
                Ok(crate::csp::CspDetail {
                    id: id.into(),
                    title: "多线路过滤测试".into(),
                    cover: None,
                    description: None,
                    episodes: self.episodes.clone(),
                })
            }
            async fn play(&self, _: &str, id: &str, _: &str) -> std::result::Result<Vec<crate::csp::CspPlay>, String> {
                let url = episode_embedded_url(id).unwrap_or(id).to_string();
                Ok(vec![crate::csp::CspPlay {
                    url,
                    headers: vec![],
                    label: Some("line".into()),
                }])
            }
        }

        let episodes = vec![
            crate::csp::CspEpisode {
                id: "web_no_parser|0|https://web.invalid/watch/1.html".into(),
                title: "第1集".into(),
                flag: "web_no_parser".into(),
            },
            crate::csp::CspEpisode {
                id: "web_with_site_parser|0|https://web.invalid/watch/2.html".into(),
                title: "第1集".into(),
                flag: "web_with_site_parser".into(),
            },
            crate::csp::CspEpisode {
                id: "other_web|0|https://web.invalid/extra.html".into(),
                title: "预览".into(),
                flag: "other_web".into(),
            },
            crate::csp::CspEpisode {
                id: "direct_line|0|https://cdn.invalid/1/index.m3u8".into(),
                title: "第1集".into(),
                flag: "direct_line".into(),
            },
        ];
        let site = Arc::new(ParserAwareFixture {
            episodes,
            parsed_flags: vec!["web_with_site_parser".into()],
        });
        let provider = CspProvider::for_test("filter-web", site, "");
        let detail = provider.detail(&MediaId::new("filter-web", "1")).await.unwrap();
        let source_codes: Vec<&str> = detail.sources.iter().map(|s| s.code.as_str()).collect();
        assert_eq!(source_codes, vec!["direct_line", "web_with_site_parser"]);

        // All-web-page detail keeps all lines instead of returning empty detail,
        // and resolve reports Unsupported when no parser is configured.
        let web_only = Arc::new(ParserAwareFixture {
            episodes: vec![crate::csp::CspEpisode {
                id: "web_only|0|https://web.invalid/play/99.html".into(),
                title: "正片".into(),
                flag: "web_only".into(),
            }],
            parsed_flags: vec![],
        });
        let web_only_provider = CspProvider::for_test("web-only", web_only, "");
        let web_detail = web_only_provider.detail(&MediaId::new("web-only", "1")).await.unwrap();
        assert_eq!(web_detail.sources.len(), 1);
        assert_eq!(web_detail.sources[0].code, "web_only");
        let err = web_only_provider
            .resolve(
                &MediaId::new("web-only", "1"),
                &PlayRequest {
                    episode_id: Some("web_only|0|https://web.invalid/play/99.html".into()),
                    flag: Some("web_only".into()),
                    ..Default::default()
                },
            )
            .await
            .unwrap_err();
        assert_eq!(err.kind, ErrorKind::Unsupported);
        assert_eq!(
            err.message,
            "该线路为第三方播放网页，当前未配置可用解析服务，请切换其他播放源"
        );
    }

    #[tokio::test]
    async fn resolve_marks_m3u8_and_site_detected_dynamic_hls_as_hls() {
        struct StreamKindFixture {
            url: String,
            detected: Option<StreamKind>,
        }
        #[async_trait]
        impl CspSite for StreamKindFixture {
            fn class(&self) -> &'static str { "StreamKindFixture" }
            fn supports_search(&self) -> bool { false }
            fn detected_stream_kind(&self, url: &str) -> Option<StreamKind> {
                (url == self.url).then(|| self.detected.clone()).flatten()
            }
            async fn home(&self, _: &str) -> std::result::Result<crate::csp::CspHome, String> { unreachable!() }
            async fn list(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> { unreachable!() }
            async fn search(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> { unreachable!() }
            async fn detail(&self, _: &str, _: &str) -> std::result::Result<crate::csp::CspDetail, String> { unreachable!() }
            async fn play(&self, _: &str, _: &str, _: &str) -> std::result::Result<Vec<crate::csp::CspPlay>, String> {
                Ok(vec![crate::csp::CspPlay {
                    url: self.url.clone(),
                    headers: vec![],
                    label: Some("默认".into()),
                }])
            }
        }

        let req = PlayRequest {
            episode_id: Some("line|0|ep".into()),
            ..Default::default()
        };

        let m3u8_provider = CspProvider::for_test(
            "m3u8-src",
            Arc::new(StreamKindFixture {
                url: "https://cdn.invalid/video/index.m3u8?token=abc".into(),
                detected: None,
            }),
            "",
        );
        let m3u8_streams = m3u8_provider
            .resolve(&MediaId::new("m3u8-src", "1"), &req)
            .await
            .unwrap();
        assert_eq!(m3u8_streams[0].kind, StreamKind::Hls);

        let dynamic_hls_provider = CspProvider::for_test(
            "dynamic-hls-src",
            Arc::new(StreamKindFixture {
                url: "https://cdn.invalid/play/stream?id=42".into(),
                detected: Some(StreamKind::Hls),
            }),
            "",
        );
        let dynamic_streams = dynamic_hls_provider
            .resolve(&MediaId::new("dynamic-hls-src", "1"), &req)
            .await
            .unwrap();
        assert_eq!(dynamic_streams[0].kind, StreamKind::Hls);
    }

    #[tokio::test]
    async fn resolve_uses_page_extract_or_parsers_for_indirect_url_and_falls_back_on_failure() {
        use axum::{extract::RawQuery, routing::get, Router};

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let app = Router::new()
            .route(
                "/page-inline.html",
                get(|| async { r#"<script>var u = "https://cdn.invalid/inline/index.m3u8";</script>"# }),
            )
            .route(
                "/page-needs-parser.html",
                get(|| async { "<html><body>player shell</body></html>" }),
            )
            .route(
                "/page-unresolvable.html",
                get(|| async { "<html><body>nothing here</body></html>" }),
            )
            .route(
                "/jx",
                get(|RawQuery(q): RawQuery| async move {
                    let q = q.unwrap_or_default();
                    if q.contains("page-needs-parser.html") {
                        r#"{"code":200,"url":"https://cdn.invalid/parsed/stream.m3u8"}"#.to_string()
                    } else {
                        r#"{"code":404,"url":""}"#.to_string()
                    }
                }),
            );
        let server = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        struct IndirectPlaySite {
            play_url: String,
        }
        #[async_trait]
        impl CspSite for IndirectPlaySite {
            fn class(&self) -> &'static str { "IndirectFixture" }
            fn supports_search(&self) -> bool { false }
            async fn home(&self, _: &str) -> std::result::Result<crate::csp::CspHome, String> { unreachable!() }
            async fn list(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> { unreachable!() }
            async fn search(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> { unreachable!() }
            async fn detail(&self, _: &str, _: &str) -> std::result::Result<crate::csp::CspDetail, String> { unreachable!() }
            async fn play(&self, _: &str, _: &str, _: &str) -> std::result::Result<Vec<crate::csp::CspPlay>, String> {
                Ok(vec![crate::csp::CspPlay {
                    url: self.play_url.clone(),
                    headers: vec![],
                    label: Some("line".into()),
                }])
            }
        }

        let parser_base = format!("{base}/jx?url=");
        let req = PlayRequest {
            episode_id: Some("line|0|ep".into()),
            ..Default::default()
        };

        // 1) Page HTML embeds m3u8 directly
        let p_inline = CspProvider::for_test(
            "p-inline",
            Arc::new(IndirectPlaySite {
                play_url: format!("{base}/page-inline.html"),
            }),
            "",
        )
        .with_parsers(vec![parser_base.clone()]);
        let res1 = p_inline
            .resolve(&MediaId::new("p-inline", "1"), &req)
            .await
            .unwrap();
        assert_eq!(res1[0].url, "https://cdn.invalid/inline/index.m3u8");
        assert_eq!(res1[0].kind, StreamKind::Hls);

        // 2) Page has no m3u8 -> resolved by configured parser
        let p_parser = CspProvider::for_test(
            "p-parser",
            Arc::new(IndirectPlaySite {
                play_url: format!("{base}/page-needs-parser.html"),
            }),
            "",
        )
        .with_parsers(vec![parser_base.clone()]);
        let res2 = p_parser
            .resolve(&MediaId::new("p-parser", "1"), &req)
            .await
            .unwrap();
        assert_eq!(res2[0].url, "https://cdn.invalid/parsed/stream.m3u8");
        assert_eq!(res2[0].kind, StreamKind::Hls);
        assert_eq!(res2[0].stream_origin, crate::model::StreamOrigin::Parser);

        // 3) Neither page nor parser yields stream -> falls back to original URL
        let fallback_url = format!("{base}/page-unresolvable.html");
        let p_fallback = CspProvider::for_test(
            "p-fallback",
            Arc::new(IndirectPlaySite {
                play_url: fallback_url.clone(),
            }),
            "",
        )
        .with_parsers(vec![parser_base]);
        let res3 = p_fallback
            .resolve(&MediaId::new("p-fallback", "1"), &req)
            .await
            .unwrap();
        assert_eq!(res3[0].url, fallback_url);

        server.abort();
    }

    #[tokio::test]
    async fn probe_candidate_outcome_treats_unparsed_web_urls_as_unsupported_and_play_errors_as_failed() {
        use crate::provider::ProbeCandidateOutcome;

        enum PlayResponse {
            Plays(Vec<crate::csp::CspPlay>),
            Err(&'static str),
        }

        struct ProbeFixtureSite {
            play_resp: PlayResponse,
            probe_resp: Option<std::result::Result<crate::csp::CspPlay, &'static str>>,
        }

        #[async_trait]
        impl CspSite for ProbeFixtureSite {
            fn class(&self) -> &'static str { "ProbeFixture" }
            fn supports_search(&self) -> bool { false }
            async fn home(&self, _: &str) -> std::result::Result<crate::csp::CspHome, String> { unreachable!() }
            async fn list(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> { unreachable!() }
            async fn search(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> { unreachable!() }
            async fn detail(&self, _: &str, _: &str) -> std::result::Result<crate::csp::CspDetail, String> { unreachable!() }
            async fn play(&self, _: &str, _: &str, _: &str) -> std::result::Result<Vec<crate::csp::CspPlay>, String> {
                match &self.play_resp {
                    PlayResponse::Plays(plays) => Ok(plays.clone()),
                    PlayResponse::Err(msg) => Err((*msg).to_string()),
                }
            }
            async fn probe_play_result(
                &self,
                _: &str,
                _: &str,
                _: &str,
                _: &str,
            ) -> Option<std::result::Result<crate::csp::CspPlay, String>> {
                self.probe_resp.as_ref().map(|r| match r {
                    Ok(p) => Ok(p.clone()),
                    Err(msg) => Err((*msg).to_string()),
                })
            }
        }

        let id = MediaId::new("probe-fixture", "1");
        let ep = Episode {
            id: "line|0|https://web.invalid/watch/sample.html".into(),
            flag: "web_line".into(),
            title: "第1集".into(),
            player_id: None,
            order: 1,
        };

        // 1) play() returns only unparsed web page URL -> Unsupported (not Failed)
        let web_only_play = CspProvider::for_test(
            "probe-fixture",
            Arc::new(ProbeFixtureSite {
                play_resp: PlayResponse::Plays(vec![crate::csp::CspPlay {
                    url: "https://web.invalid/watch/sample.html".into(),
                    headers: vec![],
                    label: None,
                }]),
                probe_resp: None,
            }),
            "",
        );
        assert!(matches!(
            web_only_play.probe_candidate_outcome(&id, &ep).await,
            ProbeCandidateOutcome::Unsupported
        ));

        // 2) probe_play_result() returns unparsed web page URL -> Unsupported (not Failed)
        let web_only_probe = CspProvider::for_test(
            "probe-fixture",
            Arc::new(ProbeFixtureSite {
                play_resp: PlayResponse::Plays(vec![]),
                probe_resp: Some(Ok(crate::csp::CspPlay {
                    url: "https://web.invalid/watch/sample.html".into(),
                    headers: vec![],
                    label: None,
                })),
            }),
            "",
        );
        assert!(matches!(
            web_only_probe.probe_candidate_outcome(&id, &ep).await,
            ProbeCandidateOutcome::Unsupported
        ));

        // 3) site.play() returns Err -> Failed
        let play_err = CspProvider::for_test(
            "probe-fixture",
            Arc::new(ProbeFixtureSite {
                play_resp: PlayResponse::Err("PLATFORM_NOT_ALLOWED"),
                probe_resp: None,
            }),
            "",
        );
        assert!(matches!(
            play_err.probe_candidate_outcome(&id, &ep).await,
            ProbeCandidateOutcome::Failed
        ));

        // 4) site.play() returns empty list -> Failed
        let play_empty = CspProvider::for_test(
            "probe-fixture",
            Arc::new(ProbeFixtureSite {
                play_resp: PlayResponse::Plays(vec![]),
                probe_resp: None,
            }),
            "",
        );
        assert!(matches!(
            play_empty.probe_candidate_outcome(&id, &ep).await,
            ProbeCandidateOutcome::Failed
        ));
    }
}

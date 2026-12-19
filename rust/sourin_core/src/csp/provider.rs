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

fn is_pan_share_url(url: &str) -> bool {
    let share = crate::pan::parse_share(url);
    share.kind != crate::pan::PanKind::Unknown && !share.share_id.is_empty()
}

fn is_pan_episode_id(episode_id: &str) -> bool {
    let trimmed = episode_id.trim();
    if super::pan_episode_select::is_file_id(trimmed)
        || share_page_composite(trimmed)
        || is_pan_share_url(trimmed)
    {
        return true;
    }
    if trimmed.strip_prefix("pan|").is_some_and(is_pan_share_url) {
        return true;
    }
    let payload = super::pan_episode_select::share_page_payload(trimmed);
    if is_pan_share_url(&payload) {
        return true;
    }
    episode_embedded_url(trimmed).is_some_and(is_pan_share_url)
}

fn skips_play_fallback_probe(class: &str) -> bool {
    login_kind_of_class(class).is_some()
        || matches!(
            class,
            "PanBaidu"
                | "PanShare"
                | "PanWebShare"
                | "PanSou"
                | "Mipansou"
                | "QuPanSo"
                | "JuheSo"
                | "SeedHub"
                | "4KZhinan"
                | "Wogg"
                | "HJZhenCai"
                | "Yidong4K"
                | "Yinhai"
                | "Sou4K"
                | "XingGuang"
                | "Qiwei"
                | "HDMoli"
                | "Libvio"
                | "GuiGui"
                | "Pomo"
                | "GuanYing"
                | "AList"
                | "WebDAV"
                | "LocalFile"
                | "Push"
                | "Config"
                | "QingtingFM"
                | "TingBokan"
                | "TingShijie"
                | "TingJinxia"
        )
}

fn is_appget_parser_endpoint(class: &str, url: &str) -> bool {
    class == super::app_get::AppGet::CLASS && (url.contains("?url=") || url.contains("?key="))
}

fn is_unparsed_web_page_url(url: &str) -> bool {
    let trimmed = url.trim();
    (trimmed.starts_with("http://") || trimmed.starts_with("https://"))
        && !super::app_ys_v2::is_direct_media_url(trimmed)
        && !is_pan_share_url(trimmed)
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
    /// 配置里的原始 api（`csp_Bili`），原样保留 —— 落盘与订阅比对要用
    api: String,
    /// ext **原样透传**文本（见 [`CspSite`]）
    ext: String,
    site: Arc<dyn CspSite>,
    pan_routing: Option<super::pan_episode_select::PanRouting>,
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
        let remote_allowed = if crate::csp::is_personal_pan_class(self.site.class()) {
            // TVBox 订阅常将个人网盘写死为 searchable: 0；个人网盘启用后应允许搜索用户自己的网盘内容
            matches!(searchable, None | Some(0) | Some(1))
        } else {
            crate::tvbox::search_allowed(searchable)
        };
        self.manifest.capabilities.search = self.site.supports_configured_search(&self.ext)
            && self.site.validate_config(&self.ext).is_ok()
            && remote_allowed;
        self
    }

    pub fn with_proxy(mut self, proxy: Arc<crate::proxy::ProxyStore>) -> Self {
        self.pan_routing = Some((proxy.clone(), self.manifest.id.clone()));
        self.site.set_http_context(proxy, &self.manifest.id);
        self
    }

    /// 建一个 csp 源
    ///
    /// `api` 必须是注册表里有的类（否则 [`route`] 返回 None ⇒ 这里报错，
    /// 而不是建一个「什么都做不了」的 Provider）。
    /// # `from_import`：来源是"由 TVBox 配置导入"吗（**显式标记，与 id 命名无关**）
    ///
    /// 判据为什么必须是显式参数而不是 `id.starts_with("csp-")`：
    /// ```text
    /// 将来加"内置 csp 源"时，最自然的命名就是 `csp-bili`（本文件类名都叫 `csp_*`）——
    /// 用前缀判断会把**内置源静默藏起来**（用户永远看不到它）。
    /// 而且本仓已有 `builtin-bili` 反例，它恰好绕开了前缀，证明不了这个坑。
    /// ```
    pub fn new(
        id: impl Into<String>,
        name: impl Into<String>,
        api: &str,
        ext: &str,
        classes: Vec<TvboxCategoryEntry>,
        from_import: bool,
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
        /*
         * ★ search 能力按 **这个类自己的声明** 判定，不再写死 false。
         *
         * 历史（别退回去）：
         * ```text
         * 早先写死 `search: false`，注释理由是"上游搜索接口要 buvid/风控签名，本实现没做"。
         * 那句话已经过期 —— Bili 的 WBI 搜索真网络搜到 20 条、PanWebShare 搜到 2 条。
         * 而写死 false 的后果是：`registry.rs:287` 的 `h.enabled && capabilities.search`
         * 把**所有** csp 源直接排除在搜索之外，连"试着搜一下"的机会都没有。
         * ```
         */
        let capabilities = crate::model::Capabilities {
            vod: unavailable_reason.is_none() && !site.is_live() && !site.is_search_only(),
            live: unavailable_reason.is_none() && site.is_live(),
            search: config_error.is_none() && site.supports_configured_search(ext),
            multi_source: unavailable_reason.is_none(),
            catalog_only: unavailable_reason.is_none() && site.is_catalog_only(),
            danmaku: unavailable_reason.is_none() && site.class() == super::all_live::AllLive::CLASS,
            ..Default::default()
        };
        /*
         * ★ 是否"由 TVBox 配置导入的子站"—— 决定 manifest.hidden，判据是**调用点传入的
         *   `from_import`**，与 id 怎么命名**无关**（上一版用 `id.starts_with("csp-")`，
         *   会把将来命名成 `csp-bili` 的内置源静默藏起来 —— 交叉复核指出的真缺口）。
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
            pan_routing: None,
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
            pan_routing: None,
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
        if let Some((proxy, provider_id)) = &self.pan_routing {
            if let Ok(client) = proxy.client_for(provider_id, None) {
                return Some(client);
            }
        }
        reqwest::Client::builder()
            .no_proxy()
            .timeout(std::time::Duration::from_secs(8))
            .user_agent("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36")
            .build()
            .ok()
    }

    async fn try_parse_indirect_url(
        &self,
        page_url: &str,
    ) -> Option<(String, crate::model::StreamOrigin)> {
        let client = self.parser_http_client()?;
        let timeout = std::time::Duration::from_secs(8);
        if let Ok(Ok(resp)) = tokio::time::timeout(timeout, client.get(page_url).send()).await {
            if resp.status().is_success() {
                if let Ok(html) = resp.text().await {
                    if let Some(found) = crate::tvbox::extract_m3u8(&html, page_url) {
                        return Some((found, crate::model::StreamOrigin::Source));
                    }
                }
            }
        }
        for base in &self.parsers {
            let base = base.trim();
            if !base.starts_with("http://") && !base.starts_with("https://") {
                continue;
            }
            let req_url = format!("{base}{}", urlencoding::encode(page_url));
            let resp = match tokio::time::timeout(timeout, client.get(&req_url).send()).await {
                Ok(Ok(r)) if r.status().is_success() => r,
                _ => continue,
            };
            let text = match resp.text().await {
                Ok(t) if !t.is_empty() => t,
                _ => continue,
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

/// 把 csp 实现给出的错误字符串映射成宿主错误类型
///
/// 判据写死在这里，是为了**同一个失败在 UI 上总是同一种提示**：
/// ```text
/// 上游给了 HTTP 状态 / 连不上   → Network（可以重试）
/// 上游 code != 0 / JSON 不对    → Parse（源站改版或需要登录）
/// 我们的实现没有这项能力        → Unsupported
/// ```
/// 需登录的 CSP 类名 → 登录标识（网盘类对应 `PanKind::code()`，站点源类对应 `site:<kind>`）
fn login_kind_of_class(class: &str) -> Option<&'static str> {
    match class {
        "Pan115" => Some("115"),
        "Pan123" => Some("123"),
        "PanAli" => Some("aliyun"),
        "PanTianyi" => Some("tianyi"),
        "PanXunlei" => Some("xunlei"),
        "PanGuangya" => Some("guangya"),
        "PanUC" => Some("uc"),
        "PanQuark" => Some("quark"),
        "Pan139" | "PanCaiyun" => Some("caiyun"),
        "Juying" => Some("site:juying"),
        "Wn4k" => Some("site:wn4k"),
        "RenRen" => Some("site:renren"),
        "BiliYS" => Some("site:bili_ys"),
        _ => None,
    }
}

/// 这条错误文案是不是"要登录"（而不是"站点坏了"）
///
/// # 为什么用文案判定而不是让每个类改返回值
/// ```text
/// csp 实现层的 trait 返回 `String`（不是结构化的），8 个网盘类各有一堆返回点。
/// 与其在那 8 个文件里逐处改（风险高、容易漏），不如在**唯一的分类点**判定：
/// 这些文案全是我们自己写的、且都带上游原话，标记表放在一处、有门禁守着。
/// ```
/// 判据：只有已接入账号中心的网盘类与站点源类才走这条判定（`login_kind_of_class` 不为 None）；
/// 普通影视源出现同样的字眼不会变成"要登录"。
fn looks_like_login_required(msg: &str) -> bool {
    const MARKERS: &[&str] = &[
        "请重新登录",
        "未登录",
        "需要登录",
        "需要注册会员",
        "登录过期",
        "未授权",
        "InvalidSessionKey",
        "AccessTokenInvalid",
        "device_id is empty",
        "captcha_token",
        "无效token",
        "errno=99",
        "code=20101",
    ];
    MARKERS.iter().any(|m| msg.contains(m))
}

fn classify_err(class: &str, e: String) -> ProviderError {
    /*
     * ★★★ 2026-10-28（Owner：网盘要"提示登录 + 出二维码"，而不是空白）
     * ```text
     * csp 实现层的错误是 `String`（trait 决定），而宿主错误类型是有结构的
     * （`kind` + `needs_login`）。网盘族未登录时必须让 UI 能**认出**这是登录问题，
     * 否则用户只看到一句"取流失败"，点也没地方点。
     * ⇒ 约定一个前缀：`NEED_LOGIN:<盘种>|<人话>`。
     *   这里把它翻译成 `Unauthorized` + `login_kind`，并把 `NEED_LOGIN:...|` 剥掉，
     *   让消息本身仍是给用户看的原话。
     * ```
     * 约定只有这一个生产点（本函数），类那边只负责"打标记"。
     */
    if let Some(rest) = e.strip_prefix("NEED_LOGIN:") {
        let (kind, msg) = match rest.split_once('|') {
            Some((k, m)) => (k.to_string(), m.to_string()),
            None => ("unknown".to_string(), rest.to_string()),
        };
        let mut err = ProviderError::unauthorized(msg.chars().take(200).collect::<String>());
        err.login_kind = Some(kind);
        return err;
    }
    if matches!(class, super::webdav::WebDAV::CLASS | super::pan_baidu::PanBaidu::CLASS
        | super::a_list::AList::CLASS | super::xing_guang::XingGuang::CLASS | "TingHai" | "Kuwo") {
        for (prefix, kind) in [("unauthorized:", ErrorKind::Unauthorized), ("not_found:", ErrorKind::NotFound)] {
            if let Some(detail) = e.strip_prefix(prefix) {
                return ProviderError::new(kind, detail.trim().chars().take(200).collect::<String>());
            }
        }
    }
    for (prefix, kind) in [("network:", ErrorKind::Network), ("parse:", ErrorKind::Parse)] {
        if let Some(detail) = e.strip_prefix(prefix) {
            let message = match class {
                super::all_live::AllLive::CLASS | super::app99::App99::CLASS
                | super::kanya::Kanya::CLASS | super::webdav::WebDAV::CLASS
                | super::pan_baidu::PanBaidu::CLASS | super::yuetingba::Yuetingba::CLASS
                | super::xing_guang::XingGuang::CLASS | super::qiwei::Qiwei::CLASS
                | super::sao_huo::SaoHuo::CLASS | super::xpg_app::XpgApp::CLASS
                | super::guoguo::Guoguo::CLASS
                | super::short_qimao::ShortQimao::CLASS | super::short_hema::ShortHema::CLASS
                | super::short_xingya::ShortXingya::CLASS
                | "TingHai" | "Kuwo" => detail.trim(),
                _ => &e,
            };
            return ProviderError::new(kind, message.chars().take(200).collect::<String>());
        }
    }
    let head = e.chars().take(200).collect::<String>();
    if e.starts_with("unsupported:") { return ProviderError::new(ErrorKind::Unsupported, head); }
    /*
     * ★ 2026-10-28：网盘类 + "要登录"的字眼 ⇒ Unauthorized + login_kind。
     *   UI 靠 `login_kind` 决定弹哪个盘的二维码（Owner：点登录要出二维码，不是空白）。
     */
    if let Some(kind) = login_kind_of_class(class) {
        if looks_like_login_required(&e) {
            let mut err = ProviderError::unauthorized(e.chars().take(200).collect::<String>());
            err.login_kind = Some(kind.to_string());
            return err;
        }
    }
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
///
/// # 2026-10-30（23018 猎捕二轮·行号级诊断，lead 授权修复）
/// ```text
/// 原判据只认 `contains('|')`（bili 的 `bvid|cid` 形）。而 zhinan 这类源的剧集 id
/// 是**纯 URL**（`https://pan.quark.cn/s/xxx`，zhinan.rs:406-415）⇒ 被误判成
/// "只给了条目 id" ⇒ 拿 URL 再走一次 detail（resolve 的 detail 二跳）⇒
/// zhinan.rs:524 拼出 /book/https://pan.quark.cn/s/xxx.html ⇒ 实测 HTTP 404
/// ⇒ resolve 整体 Err，分享兜底（parse_share_page → resolve_share_play）根本
/// 到不了 —— 23018 猎捕二轮 4K网盘子站 9 条全灭、日志零痕迹的死点。
/// ⇒ 判据补：URL 形（http:// / https://）也是"可直接播"的 id 形态。
/// ```
/// # ★★ 2026-10-31（T4-C：hdmoli/libvio「夸克网盘 换分享 token 请求失败：builder error」）
/// ```text
/// 复合剧集 id（`{vid}\u{1}{分享页URL}`，HDMoli/Libvio 的 detail_of 产出形态）同样
/// 是"可直接交给 play()"的 id —— 它**已经**是剧集 id，再走 detail 二跳会把整个复合 id
/// 拼进 detail_url：hdmoli 路由宽松（污染 URL 实测返回 200 正常页）⇒ detail_of 用
/// 污染 id 再拼一层 `\u{1}` ⇒ 双重复合 ⇒ `split_ep_id` 按**第一个** `\u{1}` 切分后
/// URL 段内含 `\x01` ⇒ `parse_share_page` 在 `/` 截断 ⇒ share_id = `8efcd269e4b7\x01https:`
/// ⇒ `share_stoken` 把它拼进 Referer ⇒ http crate 的 HeaderValue 拒绝控制字符
/// （\x00-\x1F/\x7F）⇒ reqwest send 报 **Error::builder**（4kzhinan 纯 URL id 无二跳
/// ⇒ 同函数同 cookie 成功 —— 与 10-31 审计时间线完全吻合）。
/// 判据：`\u{1}` 之后的载荷能被 `parse_share_page` 认成夸克/UC 分享页 ⇒ 直通。
/// 只认分享页载荷 —— sao_huo/app_get 等其它复合 id 源的行为一字不动。
/// ```
/// 门禁：`tests/csp_episode_direct_play.rs` + 本文件 `mod tests`（注入删掉本分支 ⇒ 红）。
pub fn episode_id_is_direct_play(episode: &str) -> bool {
    episode.contains('|')
        || episode.starts_with("http://")
        || episode.starts_with("https://")
        || super::pan_episode_select::is_file_id(episode)
        || super::app99::is_episode_id(episode)
        || share_page_composite(episode)
}

/// 复合剧集 id 且 `\u{1}` 之后的载荷是夸克/UC 分享页（见 [`episode_id_is_direct_play`]）
fn share_page_composite(episode: &str) -> bool {
    match episode.split_once('\u{1}') {
        Some((_, tail)) => crate::csp::pan_share_play::parse_share_page(tail).is_some(),
        None => false,
    }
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
        let mut out = match self.site.search(keyword, page, &self.ext).await {
            Ok(out) => out,
            Err(e) => {
                let err = classify_err(self.site.class(), e);
                if crate::csp::is_personal_pan_class(self.site.class())
                    && err.kind == ErrorKind::Unauthorized
                {
                    return Ok(self.page_of(CspList {
                        items: Vec::new(),
                        page,
                        page_count: Some(1),
                        total: Some(0),
                    }));
                }
                return Err(err);
            }
        };
        let share_urls: Vec<String> = out
            .items
            .iter()
            .filter_map(|item| crate::pan_check::extract_share_url_from_item_id(&item.id))
            .collect();
        if !share_urls.is_empty() {
            let states = crate::pan_check::check_share_urls_fast(
                self.pan_routing.as_ref(),
                &share_urls,
                std::time::Duration::from_secs(3),
                std::time::Duration::from_millis(3500),
            )
            .await;
            if !states.is_empty() {
                out.items.retain(|item| {
                    let Some(url) = crate::pan_check::extract_share_url_from_item_id(&item.id)
                    else {
                        return true;
                    };
                    states.get(&url).copied() != Some(crate::pan_check::CheckState::Bad)
                });
            }
        }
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

    async fn danmaku_list(&self, req: crate::model::DanmakuRequest) -> Result<crate::model::DanmakuBundle> {
        if self.site.class() == super::all_live::AllLive::CLASS {
            let channel = if !req.episode_id.trim().is_empty() {
                req.episode_id.trim()
            } else {
                req.media_id.trim()
            };
            if let Some(target) = super::all_live::resolve_live_danmaku_target(channel) {
                return Ok(crate::model::DanmakuBundle {
                    items: Vec::new(),
                    source: Some(format!("{}:{}", target.platform, target.room_id)),
                    truncated: false,
                });
            }
        }
        Err(ProviderError::unsupported("该源不支持弹幕"))
    }

    async fn detail(&self, id: &MediaId) -> Result<MediaDetail> {
        let d = self
            .site
            .detail(&id.native, &self.ext)
            .await
            .map_err(|e| classify_err(self.site.class(), e))?;
        let expanded = super::pan_episode_select::expand_detail_with_options(
            d,
            self.pan_routing.as_ref(),
            self.site.share_expansion_budget(),
            true,
        )
        .await;
        if expanded.detail.episodes.is_empty() {
            if let Some(reason) = expanded.all_dead_reason {
                return Err(ProviderError::new(
                    ErrorKind::NotFound,
                    format!("该源的网盘分享链接均已失效（{reason}），请切换其他播放源"),
                ));
            }
        }
        let mut d = expanded.detail;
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
        if is_pan_episode_id(&episode.id) {
            return ProbeCandidateOutcome::Unsupported;
        }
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
                            if plays.iter().any(|p| is_pan_share_url(&p.url)) {
                                return ProbeCandidateOutcome::Unsupported;
                            }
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
        if is_unparsed_web_page_url(trimmed) || is_pan_share_url(trimmed) {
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
        let owner = super::pan_playback_guard::owner_from_payload(
            req.extra.as_ref().unwrap_or(&serde_json::Value::Null)
        ).and_then(super::pan_playback_guard::register)
            .map_err(|e| classify_err(self.site.class(), e))?;
        let checker = super::pan_episode_select::operation_checker(self.pan_routing.as_ref())
            .map_err(|e| classify_err(self.site.class(), e))?;
        super::pan_episode_select::with_operation(checker, super::pan_playback_guard::with_scope(owner, async {
        let result = async {
        // ★ 与 tvbox.rs 的 appleCMS 分支同一条规矩（那边踩过「第二集播出第一集」）：
        //   剧集 id（这里形如 `bvid|cid`）优先于条目 id。
        let episode = match req.episode_id.as_deref() {
            Some(e) if !e.trim().is_empty() => e.trim().to_string(),
            _ => id.native.clone(),
        };
        let context = super::app99::episode_context(&episode);
        let mut spec = super::pan_episode_select::EpisodeSpec {
            title: req.episode_title.clone().or_else(|| context.as_ref().map(|c| c.0.clone())).unwrap_or_default(),
            order: req.episode_order.or_else(|| context.as_ref().map(|c| c.1)),
        };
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
            let d = self
                .site
                .detail(&episode, &self.ext)
                .await
                .map_err(|e| classify_err(self.site.class(), e))?;
            super::pan_playback_guard::check_current()
                .map_err(|e| classify_err(self.site.class(), e))?;
            let mut d = super::pan_episode_select::expand_detail_with_budget(
                d, self.pan_routing.as_ref(), self.site.share_expansion_budget(),
            ).await;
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
            if xbpq && !spec.title.trim().is_empty()
                && !episodes.iter().any(|(_, episode)| episode.title.trim() == spec.title.trim())
                && d.episodes.iter().any(|episode| {
                    episode.title.trim() == spec.title.trim()
                        && (!flag.is_empty() && episode.flag != flag
                            || default_group && !episode.flag.is_empty() && episode.flag != "default")
                })
            {
                return Err(ProviderError::new(ErrorKind::Other, "剧集与所选线路不一致，请重新选择"));
            }
            let first = episodes.first()
                .ok_or_else(|| ProviderError::new(ErrorKind::NotFound, "这个条目没有可播放的剧集"))?;
            let mut fallback_orders = std::collections::HashMap::<&str, u32>::new();
            let names: Vec<_> = episodes.iter().map(|(_, episode)| {
                let order = fallback_orders.entry(line_code(&episode.flag)).or_default();
                *order += 1;
                if episode.title.is_empty() { format!("第{}集", *order) }
                else { episode.title.clone() }
            }).collect();
            let sole_share = episodes.len() == 1 && {
                let payload = super::pan_episode_select::share_page_payload(&first.1.id);
                let share = crate::pan::parse_share(&payload);
                matches!(share.kind, crate::pan::PanKind::Quark | crate::pan::PanKind::Uc
                    | crate::pan::PanKind::Baidu | crate::pan::PanKind::Xunlei
                    | crate::pan::PanKind::Caiyun)
                    && !share.share_id.is_empty()
            };
            // An unexpanded share is not a concrete file: keep the selection for fresh listing.
            let distinct_lines: std::collections::HashSet<_> = episodes.iter()
                .map(|(_, episode)| line_code(&episode.flag))
                .collect();
            let line_scoped = !flag.is_empty() || default_group || distinct_lines.len() <= 1;
            let selected_index = if sole_share || (spec.title.is_empty() && spec.order.is_none()) {
                0
            } else if xbpq && line_scoped && spec.order.is_some_and(|order| order > 0) {
                let order = spec.order.expect("guarded positive order");
                let index = usize::try_from(order - 1)
                    .map_err(|_| ProviderError::new(ErrorKind::NotFound, "所选集序号无效，请刷新详情后选择"))?;
                let Some((_, selected)) = episodes.get(index) else {
                    return Err(ProviderError::new(ErrorKind::NotFound, format!("所选线路没有第{order}集，请刷新详情后选择")));
                };
                if !spec.title.trim().is_empty()
                    && !selected.title.trim().is_empty()
                    && selected.title.trim() != spec.title.trim()
                    && d.episodes.iter().any(|episode| episode.title.trim() == spec.title.trim())
                {
                    return Err(ProviderError::new(ErrorKind::Other, "剧集与所选线路不一致，请重新选择"));
                }
                index
            } else if xbpq && !line_scoped && spec.order.is_some_and(|order| order > 0)
                && spec.title.trim().is_empty()
            {
                return Err(ProviderError::new(ErrorKind::Other, "请先选择播放线路，再按集序播放"));
            } else {
                super::pan_episode_select::pick_episode_index(&spec, &names)
                    .map_err(|e| classify_err(self.site.class(), e))?
            };
            let selected = episodes[selected_index].1;
            if flag.is_empty() { flag = selected.flag.clone(); }
            if spec.title.is_empty() { spec.title = names[selected_index].clone(); }
            if spec.order.is_none() { spec.order = Some(selected_index as u32 + 1); }
            selected.id.clone()
        };
        super::pan_playback_guard::check_current()
            .map_err(|e| classify_err(self.site.class(), e))?;
        if super::pan_episode_select::is_file_id(&episode) {
            let plays = super::pan_episode_select::resolve_file_id(&episode, &spec).await
                .map_err(|e| classify_err(self.site.class(), e))?;
            let mut candidates = Vec::with_capacity(plays.len());
            for play in plays {
                let kind = if crate::hls_facts::looks_like_hls_url(&play.url) {
                    StreamKind::Hls
                } else {
                    StreamKind::Mp4
                };
                let mut candidate = StreamCandidate::new(play.url, kind).with_headers(play.headers);
                if let Some(label) = play.label {
                    candidate = candidate.with_quality(label.clone()).with_label(label);
                }
                candidates.push(candidate);
            }
            return Ok(candidates);
        }
        // Explicit flag wins; otherwise use the selected source/episode's actual flag.
        let plays = self
            .site
            .play_resolved(&flag, &episode, &self.ext)
            .await
            .map_err(|e| classify_err(self.site.class(), e))?;
        super::pan_playback_guard::check_current()
            .map_err(|e| classify_err(self.site.class(), e))?;
        if plays.is_empty() {
            return Err(ProviderError::new(
                ErrorKind::Other,
                "取流没有返回任何地址（上游没给 durl）",
            ));
        }
        // 分享页必须检查并选出具体文件，不能把页面或最大文件当作所选集。
        let mut out: Vec<StreamCandidate> = Vec::new();
        for (p, origin) in plays {
            let ps = crate::pan::parse_share(&p.url);
            if ps.kind != crate::pan::PanKind::Unknown && !ps.share_id.is_empty() {
                let resolved_list = super::pan_episode_select::resolve_share(&p.url, None, &spec).await
                    .map_err(|e| classify_err(self.site.class(), e))?;
                for resolved in resolved_list {
                    let kind = if crate::hls_facts::looks_like_hls_url(&resolved.url) {
                        StreamKind::Hls
                    } else {
                        StreamKind::Mp4
                    };
                    let mut c = StreamCandidate::new(resolved.url, kind).with_headers(resolved.headers);
                    if let Some(label) = resolved.label {
                        c = c.with_quality(label.clone()).with_label(label);
                    }
                    out.push(c);
                }
                continue;
            }
            if ps.kind != crate::pan::PanKind::Unknown {
                let shell = reqwest::Url::parse(&p.url).ok().is_some_and(|url| {
                    matches!(url.path(), "/" | "/s" | "/s/" | "/pan") || url.path().starts_with("/share")
                });
                if shell {
                    return Err(ProviderError::new(ErrorKind::NotFound, "网盘分享地址缺少有效的分享标识，不能作为媒体播放"));
                }
            }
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
        }.await;
        super::pan_playback_guard::check_current()
            .map_err(|e| classify_err(self.site.class(), e))?;
        result
        })).await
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
        site.set_http_context(proxy, "tvbox");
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
#[path = "pan_host_dispatch_tests.rs"]
mod share_dispatch_tests;

#[cfg(test)]
#[path = "app_drama_availability_tests.rs"]
mod app_drama_availability_tests;

#[cfg(test)]
#[path = "bili_theme_ext_tests.rs"]
mod bili_theme_ext_tests;

#[cfg(test)]
#[path = "bili_bare_directory_tests.rs"]
mod bili_bare_directory_tests;

#[cfg(test)]
#[path = "provider_app_drama_error_tests_v2.rs"]
mod app_drama_error_tests_v2;

#[cfg(test)]
mod tests {
    use super::*;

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

    /// ★★★ T4-C 门禁（2026-10-31）：分享页复合剧集 id 必须直通 play（不再 detail 二跳）
    ///
    /// ```text
    /// 根因：复合 id 被旧判据当成"裸条目 id"⇒ detail 二跳 ⇒ hdmoli 宽松路由回 200
    /// ⇒ detail_of 用污染 id 再拼一层 `\u{1}` ⇒ split_ep_id 后 URL 段含 `\x01`
    /// ⇒ share_stoken 的 Referer 非法 ⇒ reqwest `Error::builder`（真机 C 类 ×6）。
    /// 注入证红：把 episode_id_is_direct_play 里的 `share_page_composite(episode)`
    ///   分支删掉 ⇒ 本条红。
    /// ```
    #[test]
    fn share_page_composite_episode_ids_are_direct_play() {
        // HDMoli / Libvio 的真实形态：`{详情id}\u{1}{分享页URL}`（真机审计 n=60/72）
        assert!(episode_id_is_direct_play(
            "2857\u{1}https://pan.quark.cn/s/8efcd269e4b7"
        ));
        assert!(episode_id_is_direct_play(
            "714891227\u{1}https://pan.quark.cn/s/3859962d7e13?pwd=ab12"
        ));
        // UC 同族同理
        assert!(episode_id_is_direct_play(
            "9\u{1}https://drive.uc.cn/s/ba2e2f0417114"
        ));
        // ★ 载荷不是分享页的复合 id 不受影响（sao_huo/app_get 等其它复合源照旧走二跳）
        assert!(!episode_id_is_direct_play("sao\u{1}flag\u{1}0"));
        assert!(!episode_id_is_direct_play("2857\u{1}https://cdn.example/x.m3u8"));
        // 既有判据不许回归（对照 tests/csp_episode_direct_play.rs）
        assert!(episode_id_is_direct_play("bvid|cid"));
        assert!(episode_id_is_direct_play("https://pan.quark.cn/s/abc"));
        assert!(!episode_id_is_direct_play("2857"));
    }


    // ── 可见性：由**显式参数**决定（不是 id 前缀，也不是"是不是 csp"）──────────
    #[test]
    fn tvbox_imported_csp_subsites_are_hidden() {
        // tvbox.rs 的 csp_id_base() 产出 `csp-<class>-<crc32>` 这种 id
        let p = CspProvider::new(
            "csp-bili-1a2b3c4d", "哔哩", "csp_Bili", "", Vec::new(),
            true,  // from_import
            true,  // hidden
        )
        .expect("csp_Bili 必须能建 Provider");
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
            "csp-bili", "内置哔哩", "csp_Bili", "", Vec::new(),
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
            "csp-builtin-x", "内置（名字像导入）", "csp_Bili", "", Vec::new(), false, false,
        )
        .expect("合法");
        assert!(
            !visible.manifest().hidden,
            "★ 判据是显式参数 —— 名字叫 `csp-builtin-x` 也不会被前缀判断藏掉"
        );
        // 同一个 id：传 hidden 就藏（证明这条不是"永远可见"的假绿）
        let hidden = CspProvider::new(
            "csp-builtin-x", "导入", "csp_Bili", "", Vec::new(), true, true,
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
                Ok(vec![crate::csp::CspPlay { url:"https://cdn.example/video.mp4".into(), headers:Default::default(), label:None }])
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
                headers: vec![("Referer".into(), "https://catalogue.example/".into())],
            }])
        }
    }

    #[tokio::test]
    async fn direct_stream_kind_uses_resolved_manifest_suffix_and_preserves_overrides() {
        for (url, audio_only, hls_policy, expected) in [
            ("https://cdn.example/video/index.m3u8?start=1#part", false, false, "hls"),
            ("http://cdn.example/index.M3U8", false, false, "hls"),
            ("https://cdn.example/archive.m3u8/video.MPD?source=.m3u8", false, false, "dash"),
            ("https://cdn.example/archive.m3u8/video.mp4", false, false, "mp4"),
            ("https://cdn.example/media?name=index.m3u8#file.mpd", false, false, "mp4"),
            ("https://cdn.example/video.m3u8.bak", false, false, "mp4"),
            ("https://cdn.example/video.m3u8x", false, false, "mp4"),
            ("https://cdn.example/video.m3u8.mpd", false, false, "dash"),
            ("https://cdn.example/video.m3u8/", false, false, "mp4"),
            ("file:///local/video.m3u8", false, false, "mp4"),
            ("relative.m3u8", false, false, "mp4"),
            ("https://cdn.example/radio.m3u8", true, false, "audio_only"),
            ("https://cdn.example/stream?start=1", false, true, "hls"),
        ] {
            let site = Arc::new(DirectStreamSite { audio_only, hls_policy });
            let provider = CspProvider::for_test("direct-stream", site, url);
            let streams = provider.resolve(&MediaId::new("direct-stream", "work"), &PlayRequest {
                episode_id: Some("https://catalogue.example/play/1.html".into()), ..Default::default()
            }).await.unwrap();
            let [stream] = streams.as_slice() else { panic!("expected one stream") };
            assert_eq!(serde_json::to_value(stream).unwrap()["kind"], expected, "{url}");
            assert_eq!(stream.url, url);
            assert_eq!(stream.label.as_deref(), Some("main"));
            assert_eq!(stream.headers, [("Referer".into(), "https://catalogue.example/".into())]);
            assert_eq!(stream.hls_query_policy.is_some(), hls_policy);
        }
    }

    #[tokio::test]
    async fn xbpq_content_url_fallback_reads_detail_and_selects_within_line() {
        let episodes = vec![
            crate::csp::CspEpisode { id:"https://cdn.example/a1.mp4".into(), title:"Line A".into(), flag:"Line A".into() },
            crate::csp::CspEpisode { id:"https://cdn.example/b1.mp4".into(), title:"Line B".into(), flag:"Line B".into() },
            crate::csp::CspEpisode { id:"https://cdn.example/b2.mp4".into(), title:"Line B".into(), flag:"Line B".into() },
        ];
        let work = "https://catalogue.example/detail/work";
        let site = episode_fixture_as(super::super::xbpq::Xbpq::CLASS, episodes, true);
        let provider = CspProvider::for_test("xbpq-autoplay", site.clone(), "{}");
        let media = provider.resolve(&MediaId::new("xbpq-autoplay", work), &PlayRequest {
            episode_id: Some(work.into()), source_code: Some("Line B".into()),
            episode_order: Some(2), ..Default::default()
        }).await.unwrap();

        assert_eq!(*site.played_ids.lock().unwrap(), ["https://cdn.example/b2.mp4"]);
        assert_eq!(site.details.load(std::sync::atomic::Ordering::SeqCst), 1);
        assert_eq!(media[0].url, "https://cdn.example/video.mp4");
    }

    #[tokio::test]
    async fn xbpq_without_a_unique_line_does_not_guess_from_flattened_order() {
        let site = episode_fixture_as(super::super::xbpq::Xbpq::CLASS, vec![
            crate::csp::CspEpisode { id:"https://cdn.example/a1.mp4".into(), title:"Line A".into(), flag:"Line A".into() },
            crate::csp::CspEpisode { id:"https://cdn.example/b1.mp4".into(), title:"Line B".into(), flag:"Line B".into() },
        ], true);
        let provider = CspProvider::for_test("xbpq-autoplay", site.clone(), "{}");
        let error = provider.resolve(&MediaId::new("xbpq-autoplay", "https://catalogue.example/detail/work"), &PlayRequest {
            episode_order: Some(2), ..Default::default()
        }).await.unwrap_err();

        assert!(error.message.contains("选择播放线路"));
        assert!(site.played_ids.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn xbpq_unknown_line_is_not_reported_as_an_empty_catalogue() {
        let site = episode_fixture_as(super::super::xbpq::Xbpq::CLASS, vec![
            crate::csp::CspEpisode { id:"https://cdn.example/a1.mp4".into(), title:"Line A".into(), flag:"Line A".into() },
        ], true);
        let provider = CspProvider::for_test("xbpq-autoplay", site.clone(), "{}");
        let error = provider.resolve(&MediaId::new("xbpq-autoplay", "https://catalogue.example/detail/work"), &PlayRequest {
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
        let episode = "https://cdn.example/episode-2.html";
        let media = provider.resolve(&MediaId::new("xbpq-autoplay", "https://catalogue.example/detail/work"), &PlayRequest {
            episode_id: Some(episode.into()), episode_title: Some("第二集".into()),
            ..Default::default()
        }).await.unwrap();

        assert_eq!(site.details.load(std::sync::atomic::Ordering::SeqCst), 0);
        assert_eq!(*site.played_ids.lock().unwrap(), [episode]);
        assert_eq!(media[0].url, "https://cdn.example/video.mp4");
    }

    #[tokio::test]
    async fn quark_selected_episode_metadata_survives_item_fallback() {
        let site = episode_fixture((1..=7).map(|n| crate::csp::CspEpisode {
            id: format!("https://cdn.example/episode-{n}.mp4"),
            title: format!("Anime - {n:02} (1080p).mkv"),
            flag: "夸克".into(),
        }).collect());
        let provider = CspProvider::for_test("selected-fixture", site.clone(), "");
        let request = PlayRequest {
            episode_id: Some("item".into()),
            episode_title: Some("Anime - 03 (1080p).mkv".into()),
            episode_order: Some(3),
            flag: Some("夸克".into()),
            ..Default::default()
        };
        let _ = provider.resolve(&MediaId::new("selected-fixture", "item"), &request).await;
        assert_eq!(*site.played_ids.lock().unwrap(), ["https://cdn.example/episode-3.mp4"],
            "item fallback must preserve the selected episode, not choose the first file");
    }

    #[tokio::test]
    async fn quark_selected_episode_fallback_does_not_guess_missing_file() {
        let site = episode_fixture((1..=7).map(|n| crate::csp::CspEpisode {
            id: format!("https://cdn.example/episode-{n}.mp4"),
            title: format!("Anime - {n:02} (1080p).mkv"),
            flag: "夸克".into(),
        }).collect());
        let provider = CspProvider::for_test("selected-fixture", site.clone(), "");
        let request = PlayRequest {
            episode_id: Some("item".into()),
            episode_title: Some("Anime - 08 (1080p).mkv".into()),
            episode_order: Some(8),
            flag: Some("夸克".into()),
            ..Default::default()
        };
        let error = provider.resolve(&MediaId::new("selected-fixture", "item"), &request).await.unwrap_err();
        assert!(site.played_ids.lock().unwrap().is_empty(),
            "a missing selected episode must fail before any source playback call");
        assert!(error.message.contains("第8集"), "the error must name the missing selection");
    }

    #[tokio::test]
    async fn quark_selected_episode_fallback_respects_line_and_rejects_ambiguity() {
        for flag in [Some("B"), None] {
            let site = episode_fixture(["A", "B"].into_iter().map(|line| crate::csp::CspEpisode {
                id: format!("https://cdn.example/{line}/episode-3.mp4"),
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
                assert_eq!(*seen, ["https://cdn.example/B/episode-3.mp4"],
                    "identical names on another line cannot override the selected line");
            } else {
                assert!(seen.is_empty(), "ambiguous selected files cannot fall back to the first line");
            }
        }
    }

    #[tokio::test]
    async fn quark_selected_episode_single_unexpanded_share_keeps_selection_for_listing() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let server = tokio::spawn(async move {
            let app = axum::Router::new().fallback(|| async {
                r#"{"status":41003,"message":"分享已过期"}"#
            });
            axum::serve(listener, app).await.unwrap();
        });
        let checker = Box::leak(Box::new(crate::pan_check::PanChecker::with_endpoints(
            crate::pan_check::PanEndpoints {
                quark_page: format!("{base}/page"),
                quark_token: format!("{base}/token"),
                quark_detail: format!("{base}/detail"),
                ..Default::default()
            }
        )));
        let _checker_scope = crate::pan_check::override_global_checker_for_tests(checker);
        let _credentials = crate::pan_auth::debug_override_credentials(Vec::new());
        let share = "https://pan.quark.cn/s/unexpanded-fixture";
        let site = episode_fixture(vec![crate::csp::CspEpisode {
            id: share.into(), title: "夸克分享页".into(), flag: "夸克".into(),
        }]);
        let provider = CspProvider::for_test("selected-fixture", site.clone(), "");
        let request = PlayRequest {
            episode_id: Some("item".into()),
            episode_title: Some("Anime - 03 (1080p).mkv".into()),
            episode_order: Some(3),
            flag: Some("夸克".into()),
            ..Default::default()
        };
        let _ = provider.resolve(&MediaId::new("selected-fixture", "item"), &request).await;
        server.abort();
        assert_eq!(*site.played_ids.lock().unwrap(), [share],
            "a sole unexpanded share must delegate the selection to a fresh file listing");
    }

    #[tokio::test]
    async fn quark_selected_episode_fallback_matches_display_titles_for_unnamed_entries() {
        let site = episode_fixture((1..=3).map(|n| crate::csp::CspEpisode {
            id: format!("https://cdn.example/episode-{n}.mp4"),
            title: String::new(),
            flag: "夸克".into(),
        }).collect());
        let provider = CspProvider::for_test("selected-fixture", site.clone(), "");
        let request = PlayRequest {
            episode_id: Some("item".into()),
            episode_title: Some("第3集".into()),
            episode_order: Some(3),
            flag: Some("夸克".into()),
            ..Default::default()
        };
        let _ = provider.resolve(&MediaId::new("selected-fixture", "item"), &request).await;
        assert_eq!(*site.played_ids.lock().unwrap(), ["https://cdn.example/episode-3.mp4"]);
    }

    #[tokio::test]
    async fn episode_detail_keeps_selected_file_ids_and_counts_order_per_line() {
        let ids: Vec<String> = (1..=4).map(|n| super::super::pan_episode_select::encode_file_id(
            crate::pan::PanKind::Quark, "fixture", "", &format!("fid-{n}")
        )).collect();
        let site = episode_fixture(ids.iter().enumerate().map(|(i, id)| crate::csp::CspEpisode {
            id:id.clone(), title:format!("第{}集", i % 2 + 1), flag:if i < 2 { "A".into() } else { "B".into() },
        }).collect());
        let provider = CspProvider::for_test("episode-fixture", site, "");
        let detail = provider.detail(&MediaId::new("episode-fixture", "item")).await.unwrap();
        assert_eq!(detail.episodes.iter().map(|e| e.order).collect::<Vec<_>>(), [1, 2, 1, 2]);
        assert_eq!(detail.episodes.iter().map(|e| e.id.clone()).collect::<Vec<_>>(), ids);
    }

    #[tokio::test]
    async fn episode_file_ids_bypass_site_play_in_direct_and_detail_fallback_paths() {
        let site = episode_fixture(vec![crate::csp::CspEpisode {
            id:"panfile:invalid".into(), title:"第3集".into(), flag:"A".into(),
        }]);
        let provider = CspProvider::for_test("episode-fixture", site.clone(), "");
        let id = MediaId::new("episode-fixture", "item");
        let request = PlayRequest { episode_id:Some("panfile:invalid".into()), ..Default::default() };
        let err = provider.resolve(&id, &request).await.unwrap_err();
        assert!(!err.message.contains("没有可播放"), "具体文件不能再当条目id调用detail");
        assert_eq!(site.details.load(std::sync::atomic::Ordering::SeqCst), 0);
        assert_eq!(site.plays.load(std::sync::atomic::Ordering::SeqCst), 0);
        assert!(provider.resolve(&id, &PlayRequest::default()).await.is_err());
        assert_eq!(site.details.load(std::sync::atomic::Ordering::SeqCst), 1);
        assert_eq!(site.plays.load(std::sync::atomic::Ordering::SeqCst), 0);
    }

    struct SlowPlaybackSite {
        entered: tokio::sync::Notify,
        release: tokio::sync::Notify,
        owners: std::sync::Mutex<Vec<Option<super::super::pan_playback_guard::PlaybackOwner>>>,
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
            self.owners.lock().unwrap().push(super::super::pan_playback_guard::current_owner());
            if id.contains("slow") {
                self.entered.notify_one();
                self.release.notified().await;
            }
            if id.contains("error") { return Err("上游迟到的错误".into()); }
            Ok(vec![crate::csp::CspPlay {
                url:"https://cdn.example/video.mp4".into(), headers:Vec::new(), label:None,
            }])
        }
    }

    #[tokio::test]
    async fn playback_provider_registers_before_parser_and_rejects_stale_success_and_error() {
        for (index, old_id) in ["slow-success", "slow-error"].into_iter().enumerate() {
            let site = Arc::new(SlowPlaybackSite {
                entered:tokio::sync::Notify::new(), release:tokio::sync::Notify::new(),
                owners:std::sync::Mutex::new(Vec::new()),
            });
            let provider = CspProvider::for_test("slow-fixture", site.clone(), "");
            let id = MediaId::new("slow-fixture", "item");
            let consumer = format!("provider-slow-parser-{index}");
            let request = |generation, episode: &str| PlayRequest {
                episode_id:Some(format!("https://cdn.example/{episode}")),
                extra:Some(serde_json::json!({"play_consumer":consumer,"play_generation":generation})),
                ..Default::default()
            };
            let old = request(1, old_id);
            let (old_result, ()) = tokio::join!(
                provider.resolve(&id, &old),
                async {
                    tokio::time::timeout(std::time::Duration::from_secs(2), site.entered.notified()).await.unwrap();
                    assert_eq!(provider.resolve(&id, &request(2, "new-success")).await.unwrap().len(), 1);
                    site.release.notify_one();
                }
            );
            assert!(old_result.unwrap_err().message.contains("已过期"), "迟到的成功及错误都不能覆盖新播放");
            let owners = site.owners.lock().unwrap();
            assert_eq!(owners.iter().map(|o| o.as_ref().unwrap().generation).collect::<Vec<_>>(), [1, 2],
                "真实源play future必须继承请求scope，不能在首await之后才登记");
        }
    }

    #[tokio::test]
    async fn playback_provider_rejects_incomplete_owner_before_source_call() {
        let site = Arc::new(SlowPlaybackSite {
            entered:tokio::sync::Notify::new(), release:tokio::sync::Notify::new(),
            owners:std::sync::Mutex::new(Vec::new()),
        });
        let provider = CspProvider::for_test("owner-fixture", site.clone(), "");
        let request = PlayRequest {
            episode_id:Some("https://cdn.example/ready".into()),
            extra:Some(serde_json::json!({"play_consumer":"partial-owner"})),
            ..Default::default()
        };
        assert!(provider.resolve(&MediaId::new("owner-fixture", "item"), &request).await.is_err());
        assert!(site.owners.lock().unwrap().is_empty());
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
        let page = p.search("兰香如故", 2).await.expect("应转发成功");
        assert_eq!(page.items.len(), 1, "映射必须复用 list 那一套");
        let idstr = format!("{:?}", page.items[0].id);
        assert!(idstr.contains("native-1"), "id 必须原样带上 native id：{idstr}");
        let seen = site.seen.lock().unwrap().clone();
        assert_eq!(seen.len(), 1, "★ 必须真的调到 site.search 一次");
        assert_eq!(seen[0].0, "兰香如故");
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
    fn capability_search_follows_supports_search_per_class() {
        // ★ 直接对真实类断言（这几条就是"是否纳入聚合搜索"的判据）
        assert!(crate::csp::bili::Bili::new().supports_search(), "Bili 已真网络验证");
        assert!(crate::csp::pan_web_share::PanWebShare::new().supports_search(), "PanWebShare 已真网络验证");
        assert!(crate::csp::zhinan::Zhinan::new().supports_search(), "4KZhinan 已实现（未真网络验证，注释写明）");
        assert!(crate::csp::app99::App99::new().supports_search(), "App99 已实现（未单独真网络验证，注释写明）");
        assert!(crate::csp::first_aid::FirstAid::new().supports_search(), "FirstAid 解析真实视频搜索结果");
        assert!(!crate::csp::ikanbot::Ikanbot::new().supports_search(), "Ikanbot 搜索入口未确认");
    }

    #[test]
    fn new_rejects_empty_id() {
        let err = CspProvider::new("", "名", "csp_Bili", "", Vec::new(), false, false)
            .err()
            .expect("空 id 必须报错");
        assert_eq!(err, "源 id 为空");
    }

    #[test]
    fn new_keeps_api_and_declares_no_fake_search() {
        let p = CspProvider::new("lib-bili", "哔哩", "csp_Bili", "{\"n\":\"x\"}", Vec::new(), false, false)
            .expect("csp_Bili 必须能建 Provider");
        assert_eq!(p.api(), "csp_Bili");
        assert_eq!(p.ext, "{\"n\":\"x\"}", "ext 必须原样透传");
        let m = p.manifest();
        assert_eq!(m.kind, "tvbox");
        assert!(m.capabilities.vod);
        // ★ 这条原先是"搜索没实现就不许声明 search"。现在 search 已实现，
        //   口径改成：**能力位必须等于该类自己的 `supports_search()`**。
        assert_eq!(
            m.capabilities.search,
            p.site.supports_search(),
            "capabilities.search 必须与 supports_search() 一致（Bili 现在是 true）"
        );
        assert!(m.capabilities.search, "Bili 的搜索已真网络验证 ⇒ 必须声明 true");
        assert!(m.description.as_deref().unwrap_or("").contains("Rust 重写"));
    }

    #[test]
    fn classify_err_maps_network_and_upstream_codes() {
        assert_eq!(classify_err("Bili", "请求 x 失败：timeout".into()).kind, ErrorKind::Network);
        /* ★ 2026-10-28：网盘类 + "要登录"的字眼 ⇒ Unauthorized + login_kind
         *   （UI 靠 login_kind 决定弹哪个盘的二维码） */
        let e = classify_err("Pan115", "上游返回：请重新登录（errno=99）".into());
        assert_eq!(e.kind, ErrorKind::Unauthorized, "网盘类要认出这是登录问题");
        assert_eq!(e.login_kind.as_deref(), Some("115"), "且要说清是哪个盘");
        assert!(e.needs_login, "needs_login 必须跟着 Unauthorized");
        assert!(!e.message.contains("NEED_LOGIN"), "标记要从消息里剥掉（用户读不懂）");

        // 反空真：普通影视源出现同样的字眼**不许**变成"要登录"
        let e2 = classify_err("Bili", "请重新登录".into());
        assert_ne!(e2.kind, ErrorKind::Unauthorized, "非网盘类不许被误判成登录问题");
        assert!(e2.login_kind.is_none());

        for (class, msg, expected_kind) in [
            ("Juying", "条目 7 的资源列表需要登录才能取", "site:juying"),
            ("Wn4k", "未登录：请到账号中心-其他-蜗牛登录", "site:wn4k"),
            ("RenRen", "需要注册会员才能看网盘链接", "site:renren"),
            ("BiliYS", "未登录，请先登录", "site:bili_ys"),
        ] {
            let site_err = classify_err(class, msg.into());
            assert_eq!(site_err.kind, ErrorKind::Unauthorized, "{class} 应归类为 Unauthorized");
            assert!(site_err.needs_login, "{class} 应设置 needs_login");
            assert_eq!(site_err.login_kind.as_deref(), Some(expected_kind));
        }

        assert_eq!(classify_err("Bili", "HTTP 502（x）：bad".into()).kind, ErrorKind::Network);
        assert_eq!(
            classify_err("Bili", "上游返回 code=-404 message=啥都木有".into()).kind,
            ErrorKind::Parse
        );
        assert_eq!(
            classify_err("Bili", "csp_X 尚未实现".into()).kind,
            ErrorKind::Unsupported
        );
    }

    #[tokio::test]
    async fn cloud_catalogue_detail_disconnect_is_a_network_error() {
        for (api, native_id, message) in [
            (
                "csp_XingGuang",
                "867fdd8b-356e-4637-ae92-80e354fc0a34",
                "星光页面请求未完成，请检查源连接或代理",
            ),
            (
                "csp_Qiwei",
                "/mv/469621.html",
                "Qiwei 页面请求未完成，请检查源连接或代理",
            ),
        ] {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let base = format!("http://{}", listener.local_addr().unwrap());
            let origin = tokio::spawn(async move {
                let (socket, _) = listener.accept().await.unwrap();
                drop(socket);
            });
            let provider = CspProvider::new("cloud-catalogue", "Fixture", api, &base, vec![], false, false).unwrap();
            let result = provider.detail(&MediaId::new("cloud-catalogue", native_id)).await;
            origin.await.unwrap();
            let error = result.err().expect("the local endpoint disconnected");
            assert_eq!(error.kind, ErrorKind::Network, "{api}");
            assert_eq!(error.message, message, "{api}");
        }
    }

    #[test]
    fn xing_guang_detail_not_found_has_a_readable_message() {
        let error = classify_err(
            "XingGuang",
            "not_found: 星光未找到这部影片，请从目录或搜索结果重新选择".into(),
        );
        assert_eq!(error.kind, ErrorKind::NotFound);
        assert_eq!(error.message, "星光未找到这部影片，请从目录或搜索结果重新选择");
    }

    #[tokio::test]
    async fn detail_prioritizes_direct_lines_over_indirect_lines_stably() {
        let episodes = vec![
            crate::csp::CspEpisode {
                id: "web_a|0|https://web.example/watch/1.html".into(),
                title: "第1集".into(),
                flag: "web_a".into(),
            },
            crate::csp::CspEpisode {
                id: "web_b|0|https://web.example/watch/2".into(),
                title: "第1集".into(),
                flag: "web_b".into(),
            },
            crate::csp::CspEpisode {
                id: "direct_1|0|https://cdn.example/1/index.m3u8".into(),
                title: "第1集".into(),
                flag: "direct_1".into(),
            },
            crate::csp::CspEpisode {
                id: "direct_1|1|https://cdn.example/2/index.m3u8".into(),
                title: "第2集".into(),
                flag: "direct_1".into(),
            },
            crate::csp::CspEpisode {
                id: "direct_2|0|https://cdn.example/video.mp4".into(),
                title: "正片".into(),
                flag: "direct_2".into(),
            },
        ];
        let site = episode_fixture(episodes);
        let provider = CspProvider::for_test("multi-line", site, "")
            .with_parsers(vec!["https://jx.example/?url=".into()]);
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
                id: "web_no_parser|0|https://web.example/watch/1.html".into(),
                title: "第1集".into(),
                flag: "web_no_parser".into(),
            },
            crate::csp::CspEpisode {
                id: "web_with_site_parser|0|https://web.example/watch/2.html".into(),
                title: "第1集".into(),
                flag: "web_with_site_parser".into(),
            },
            crate::csp::CspEpisode {
                id: "pan_line|0|https://www.123pan.com/s/abc123456789.html".into(),
                title: "网盘版".into(),
                flag: "pan_line".into(),
            },
            crate::csp::CspEpisode {
                id: "direct_line|0|https://cdn.example/1/index.m3u8".into(),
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
        assert_eq!(source_codes, vec!["direct_line", "web_with_site_parser", "pan_line"]);

        // All-web-page detail keeps all lines instead of returning empty detail,
        // and resolve reports Unsupported when no parser is configured.
        let web_only = Arc::new(ParserAwareFixture {
            episodes: vec![crate::csp::CspEpisode {
                id: "web_only|0|https://web.example/play/99.html".into(),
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
                    episode_id: Some("web_only|0|https://web.example/play/99.html".into()),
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
                url: "https://cdn.example/video/index.m3u8?token=abc".into(),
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
                url: "https://cdn.example/play/stream?id=42".into(),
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
                get(|| async { r#"<script>var u = "https://cdn.example/inline/index.m3u8";</script>"# }),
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
                        r#"{"code":200,"url":"https://cdn.example/parsed/stream.m3u8"}"#.to_string()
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
        assert_eq!(res1[0].url, "https://cdn.example/inline/index.m3u8");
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
        assert_eq!(res2[0].url, "https://cdn.example/parsed/stream.m3u8");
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
            id: "line|0|https://v.qq.com/x/cover/abc.html".into(),
            flag: "qq".into(),
            title: "第1集".into(),
            player_id: None,
            order: 1,
        };

        // 1) play() returns only unparsed web page URL -> Unsupported (not Failed)
        let web_only_play = CspProvider::for_test(
            "probe-fixture",
            Arc::new(ProbeFixtureSite {
                play_resp: PlayResponse::Plays(vec![crate::csp::CspPlay {
                    url: "https://v.qq.com/x/cover/abc.html".into(),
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
                    url: "https://v.qq.com/x/cover/abc.html".into(),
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

// ═══════════════════════════════════════════════════════════════════════
//  详情与播放链路 —— 从 Tauri lib.rs 搬过来的（2026-09-22）
// ═══════════════════════════════════════════════════════════════════════
//
// # 这条链路是什么
//
// ```text
// 点开一个片子
//   → get_detail      拿详情（简介、剧集、封面）
//   → get_sources     列可用播放源（多源换源的一级）
//   → get_episodes    按源拉剧集（多源换源的二级）
//   → resolve_stream  ★ 拿真实流地址（播放的最后一步）
//   → media_kit 播放
// ```
//
// # ★ 为什么 `resolve_stream` 特别重要
//
// 它是**唯一会改写流地址**的地方，而改写的原因是防盗链：
//
// ```text
// 外部视频站 CDN 实测：
//   无 UA            → 403
//   带 UA 无 Referer → 403
//   错误 Referer     → 403
//   正确 Referer+UA  → 206 ✓
// ```
// `<video>` 标签的请求头由浏览器决定，**JS 改不了** ——
// 所以必须把流地址换成**本地代理地址**，由代理带上正确的头转发。
//
// 这条逻辑放在这里而不是各个 provider 里，因为「取流」是所有源的
// 必经之路（与 `ensure_session` 同理）—— 放这里，新接入的源只要
// 按契约声明 `notWebReady` + `headers` 就自动获得此能力。

use std::collections::HashMap;
use std::future::Future;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use tokio::sync::watch;

use crate::model::{Episode, MediaDetail, MediaId, PlayRequest, PlaySource, ProviderError, StreamCandidate};
use crate::state::AppState;

mod share;

const DETAIL_CACHE_TTL: Duration = Duration::from_secs(600);
const DETAIL_CACHE_MAX_ENTRIES: usize = 256;
const RESOLVE_CACHE_TTL: Duration = Duration::from_secs(300);
const RESOLVE_CACHE_MAX_ENTRIES: usize = 64;

struct CacheEntry<T> {
    value: T,
    inserted_at: Instant,
    expires_at: Instant,
}

struct CacheState<T, E> {
    entries: HashMap<String, CacheEntry<T>>,
    inflight: HashMap<String, watch::Receiver<Option<Result<T, E>>>>,
}

struct PlaybackTtlCache<T, E> {
    ttl: Duration,
    max_entries: usize,
    state: Mutex<CacheState<T, E>>,
}

struct InflightGuard<'a, T: Clone, E: Clone> {
    cache: &'a PlaybackTtlCache<T, E>,
    key: String,
    tx: Option<watch::Sender<Option<Result<T, E>>>>,
}

impl<'a, T: Clone, E: Clone> InflightGuard<'a, T, E> {
    // A forced refresh supersedes previous work. Only the current leader may
    // publish to the cache or remove the in-flight slot, even on cancellation.
    fn release_slot(&self, state: &mut CacheState<T, E>) -> bool {
        let Some(tx) = self.tx.as_ref() else { return false; };
        if !state.inflight.get(&self.key).is_some_and(|rx| rx.same_channel(&tx.subscribe())) {
            return false;
        }
        state.inflight.remove(&self.key);
        true
    }

    fn finish<P>(mut self, result: Result<T, E>, should_cache: P) -> Result<T, E>
    where
        P: FnOnce(&T) -> bool,
    {
        let now = Instant::now();
        if let Ok(mut guard) = self.cache.state.lock() {
            if self.release_slot(&mut guard) {
                if let Some(value) = result.as_ref().ok().filter(|v| should_cache(v)) {
                    guard.entries.retain(|_, e| e.expires_at > now);
                    if !guard.entries.contains_key(&self.key)
                        && guard.entries.len() >= self.cache.max_entries
                    {
                        if let Some(evict_key) = guard
                            .entries
                            .iter()
                            .min_by_key(|(_, e)| (e.inserted_at, e.expires_at))
                            .map(|(k, _)| k.clone())
                        {
                            guard.entries.remove(&evict_key);
                        }
                    }
                    guard.entries.insert(
                        self.key.clone(),
                        CacheEntry {
                            value: value.clone(),
                            inserted_at: now,
                            expires_at: now + self.cache.ttl,
                        },
                    );
                }
            }
        }
        if let Some(tx) = self.tx.take() {
            let _ = tx.send(Some(result.clone()));
        }
        result
    }
}

impl<T: Clone, E: Clone> Drop for InflightGuard<'_, T, E> {
    fn drop(&mut self) {
        if self.tx.is_some() {
            if let Ok(mut guard) = self.cache.state.lock() {
                self.release_slot(&mut guard);
            }
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum CacheLookupKind {
    Hit,
    Coalesced,
    Miss,
}

impl<T: Clone + Send + Sync + 'static, E: Clone + Send + Sync + 'static> PlaybackTtlCache<T, E> {
    fn new(ttl: Duration, max_entries: usize) -> Self {
        Self {
            ttl,
            max_entries: max_entries.max(1),
            state: Mutex::new(CacheState {
                entries: HashMap::new(),
                inflight: HashMap::new(),
            }),
        }
    }

    async fn get_or_fetch<F, Fut, P>(
        &self,
        key: String,
        force_refresh: bool,
        should_cache: P,
        fetcher: F,
    ) -> Result<T, E>
    where
        F: FnOnce() -> Fut,
        Fut: Future<Output = Result<T, E>>,
        P: FnOnce(&T) -> bool,
    {
        self.get_or_fetch_with_kind(key, force_refresh, should_cache, fetcher)
            .await
            .map(|(val, _)| val)
    }

    async fn get_or_fetch_with_kind<F, Fut, P>(
        &self,
        key: String,
        force_refresh: bool,
        should_cache: P,
        fetcher: F,
    ) -> Result<(T, CacheLookupKind), E>
    where
        F: FnOnce() -> Fut,
        Fut: Future<Output = Result<T, E>>,
        P: FnOnce(&T) -> bool,
    {
        let mut want_refresh = force_refresh;
        loop {
            let mut existing_rx = None;
            let mut leader_tx = None;
            if let Ok(mut guard) = self.state.lock() {
                if !want_refresh {
                    if let Some(entry) = guard.entries.get(&key) {
                        if entry.expires_at > Instant::now() {
                            return Ok((entry.value.clone(), CacheLookupKind::Hit));
                        }
                    }
                    existing_rx = guard.inflight.get(&key).cloned();
                }
                if existing_rx.is_none() {
                    guard.entries.remove(&key);
                    let (tx, rx) = watch::channel(None);
                    guard.inflight.insert(key.clone(), rx);
                    leader_tx = Some(tx);
                }
            }

            if let Some(mut rx) = existing_rx {
                if let Ok(ready) = rx.wait_for(|v| v.is_some()).await {
                    if let Some(res) = ready.clone() {
                        return res.map(|val| (val, CacheLookupKind::Coalesced));
                    }
                }
                // Leader was cancelled before publishing: loop back so only one follower
                // elects itself as the new leader and populates the cache cleanly.
                want_refresh = false;
                continue;
            }

            let guard = InflightGuard {
                cache: self,
                key,
                tx: leader_tx,
            };
            let res = fetcher().await;
            return guard
                .finish(res, should_cache)
                .map(|val| (val, CacheLookupKind::Miss));
        }
    }
    fn remove(&self, key: &str) {
        if let Ok(mut guard) = self.state.lock() {
            guard.entries.remove(key);
        }
    }

    fn retain_entries<F>(&self, mut keep: F)
    where
        F: FnMut(&str, &CacheEntry<T>) -> bool,
    {
        if let Ok(mut guard) = self.state.lock() {
            guard.entries.retain(|k, v| keep(k, v));
        }
    }

    fn clear(&self) {
        if let Ok(mut guard) = self.state.lock() {
            guard.entries.clear();
        }
    }
}

#[derive(Clone)]
struct CachedResolveItem {
    provider: String,
    id: String,
    candidates: Vec<StreamCandidate>,
    last_proxied_urls: Arc<Mutex<Vec<String>>>,
}

impl CachedResolveItem {
    fn new(provider: &str, id: &str, candidates: Vec<StreamCandidate>) -> Self {
        Self {
            provider: provider.to_string(),
            id: id.to_string(),
            candidates,
            last_proxied_urls: Arc::new(Mutex::new(Vec::new())),
        }
    }

    fn has_upstream_failure(&self, proxy: &crate::streamproxy::StreamProxy) -> bool {
        let urls = self
            .last_proxied_urls
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        urls.iter().any(|u| proxy.last_failure_for_url(u).is_some())
    }

    fn set_proxied_urls(&self, urls: Vec<String>) {
        *self
            .last_proxied_urls
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = urls;
    }
}

fn resolve_cache() -> &'static PlaybackTtlCache<CachedResolveItem, ResolveError> {
    static CACHE: OnceLock<PlaybackTtlCache<CachedResolveItem, ResolveError>> = OnceLock::new();
    CACHE.get_or_init(|| PlaybackTtlCache::new(RESOLVE_CACHE_TTL, RESOLVE_CACHE_MAX_ENTRIES))
}

/// 使指定 `(provider, id)` 的 `resolve_stream` 短时缓存失效（播放失败、换源或刷新时调用）。
pub fn invalidate_resolve_stream_cache(provider: &str, id: &str) {
    resolve_cache().retain_entries(|_, entry| {
        !(entry.value.provider == provider && entry.value.id == id)
    });
}

/// 清空全部 `resolve_stream` 短时缓存。
pub fn clear_resolve_stream_cache() {
    resolve_cache().clear();
}

/// 清空全部播放/详情/剧集短时缓存（代理配置或鉴权变更时联动调用，避免旧出口直链死锁）。
pub fn clear_all_playback_caches() {
    resolve_cache().clear();
    detail_cache().clear();
    episodes_cache().clear();
}

fn extract_force_refresh_flag(req: &PlayRequest) -> bool {
    req.extra
        .as_ref()
        .and_then(|v| v.as_object())
        .is_some_and(|obj| {
            obj.get("force_refresh")
                .or_else(|| obj.get("forceRefresh"))
                .and_then(|v| v.as_bool())
                .unwrap_or(false)
        })
}

fn normalized_extra_for_cache_key(extra: Option<&serde_json::Value>) -> String {
    let Some(value) = extra else {
        return String::new();
    };
    let Some(obj) = value.as_object() else {
        return value.to_string();
    };
    let mut keys: Vec<&String> = obj
        .keys()
        .filter(|k| k.as_str() != "force_refresh" && k.as_str() != "forceRefresh")
        .collect();
    if keys.is_empty() {
        return String::new();
    }
    keys.sort();
    let mut map = serde_json::Map::new();
    for k in keys {
        if let Some(v) = obj.get(k) {
            map.insert(k.clone(), v.clone());
        }
    }
    serde_json::Value::Object(map).to_string()
}

fn share_resolvers_fingerprint(state: &AppState) -> String {
    let resolvers = state.registry.share_resolvers();
    if resolvers.is_empty() {
        return String::new();
    }
    let mut out = String::new();
    for (lease, gen, hosts) in resolvers {
        let pid = lease.provider.manifest().id.as_str();
        out.push_str(&format!("{}:{pid}:{gen}:{};", pid.len(), hosts.len()));
    }
    out
}

fn resolve_stream_cache_key(
    generation: u64,
    proxy_rev: u64,
    share_fp: &str,
    provider: &str,
    id: &str,
    req: &PlayRequest,
) -> String {
    let source_code = req.source_code.as_deref().unwrap_or("");
    let episode_id = req.episode_id.as_deref().unwrap_or("");
    let quality = req.quality.as_deref().unwrap_or("");
    let flag = req.flag.as_deref().unwrap_or("");
    let episode_title = req.episode_title.as_deref().unwrap_or("");
    let episode_order = req
        .episode_order
        .map(|n| n.to_string())
        .unwrap_or_default();
    let extra = normalized_extra_for_cache_key(req.extra.as_ref());
    let parts = [
        share_fp,
        provider,
        id,
        source_code,
        episode_id,
        quality,
        flag,
        episode_title,
        episode_order.as_str(),
        extra.as_str(),
    ];
    let mut out = format!("{generation}:{proxy_rev}");
    for part in parts {
        out.push(':');
        out.push_str(&part.len().to_string());
        out.push(':');
        out.push_str(part);
    }
    out
}

fn is_loopback_proxy_url(url: &str) -> bool {
    reqwest::Url::parse(url).ok().is_some_and(|parsed| {
        parsed.scheme() == "http"
            && parsed.host_str() == Some("127.0.0.1")
            && (parsed.path().starts_with("/s/")
                || parsed.path().starts_with("/p/")
                || parsed.path().starts_with("/b/"))
    })
}

fn should_cache_resolve_candidates(
    manifest: &crate::model::ProviderManifest,
    list: &[StreamCandidate],
) -> bool {
    if list.is_empty() {
        return false;
    }
    // 排除纯直播源（live=true && vod=false）
    if manifest.capabilities.live && !manifest.capabilities.vod {
        return false;
    }
    // 排除带直播标签、本地文件、需要宿主二次解析或全部 DRM 的结果
    if !list.iter().any(|c| !c.drm_protected) {
        return false;
    }
    if list.iter().any(|c| {
        c.tags.is_some()
            || c.needs_host_resolve
            || c.url.trim().is_empty()
            || c.url.starts_with("file://")
            || is_loopback_proxy_url(&c.url)
    }) {
        return false;
    }
    // 混合直播+点播源若返回无 ENDLIST（playlist_total_ms=None）的 HLS 流，保守视为可能直播不缓存
    if manifest.capabilities.live
        && list
            .iter()
            .any(|c| crate::hls_facts::should_probe_candidate(&c.kind, &c.url))
        && list.iter().all(|c| c.playlist_total_ms.is_none())
    {
        return false;
    }
    true
}

fn detail_cache() -> &'static PlaybackTtlCache<MediaDetail, ProviderError> {
    static CACHE: OnceLock<PlaybackTtlCache<MediaDetail, ProviderError>> = OnceLock::new();
    CACHE.get_or_init(|| PlaybackTtlCache::new(DETAIL_CACHE_TTL, DETAIL_CACHE_MAX_ENTRIES))
}

fn episodes_cache() -> &'static PlaybackTtlCache<Vec<Episode>, String> {
    static CACHE: OnceLock<PlaybackTtlCache<Vec<Episode>, String>> = OnceLock::new();
    CACHE.get_or_init(|| PlaybackTtlCache::new(DETAIL_CACHE_TTL, DETAIL_CACHE_MAX_ENTRIES))
}

fn playback_cache_key(generation: u64, proxy_rev: u64, provider: &str, id: &str, line: &str) -> String {
    // Both provider IDs and item IDs may contain separators.
    format!("{generation}:{proxy_rev}:{}:{provider}:{}:{id}:{line}", provider.len(), id.len())
}

pub(crate) fn cached_probe_episodes(state: &AppState, id: &MediaId, lines: &HashMap<String, String>) -> Vec<Episode> {
    let Some((_, generation)) = state.registry.playback_route(id) else { return vec![]; };
    let key = playback_cache_key(generation, state.proxy.policy_revision(), &id.provider, &id.native, "");
    let Ok(cache) = detail_cache().state.lock() else { return vec![]; };
    let Some(entry) = cache.entries.get(&key).filter(|e| e.expires_at > Instant::now()) else { return vec![]; };
    let mut seen = std::collections::HashSet::new();
    entry.value.episodes.iter().filter(|ep| {
        let flag = ep.flag.trim();
        lines.get(flag) == Some(&ep.id) && seen.insert(flag)
    }).cloned().collect()
}

/// 取媒体详情
///
/// 源：原版 `lib.rs` 的 `get_detail`
///
/// # ★ 封面也要走代理（原版注释记录的一个真 bug）
///
/// 「实测漏掉一处：只改了 `get_list` / `get_rank`，
///   详情页的封面还是裸 URL → 列表项能显示、点进去大图裂开。
///   这种『只修了一半』的 bug 很容易漏，因为列表页看起来已经好了。」
///
/// 所以这里必须调 `proxy_cover_one`。
pub async fn get_detail(
    state: &AppState,
    provider: &str,
    id: &str,
) -> Result<MediaDetail, String> {
    get_detail_with_health(state, provider, id).await.result.map_err(|error| error.message)
}

pub async fn get_detail_with_health(
    state: &AppState,
    provider: &str,
    id: &str,
) -> crate::health_config::HealthOutcome<MediaDetail, ProviderError> {
    get_detail_with_health_opts(state, provider, id, false).await
}

pub async fn get_detail_with_health_opts(
    state: &AppState,
    provider: &str,
    id: &str,
    force_refresh: bool,
) -> crate::health_config::HealthOutcome<MediaDetail, ProviderError> {
    if force_refresh {
        invalidate_resolve_stream_cache(provider, id);
    }
    let mid = MediaId::new(provider, id);
    let route = state.registry.playback_route(&mid);
    let health = route.as_ref().and_then(|(lease, _)| lease.health.clone());
    let result = async {
        let (lease, generation) = route.ok_or_else(|| ProviderError::new(crate::model::ErrorKind::Other,
            format!("无法路由: {provider}:{id}")))?;
        let p = lease.provider;
        let cache_key = playback_cache_key(generation, state.proxy.policy_revision(), provider, id, "");
        let mut detail = detail_cache()
            .get_or_fetch(
                cache_key,
                force_refresh,
                |d| !d.title.trim().is_empty() || !d.episodes.is_empty(),
                || async {
                    let mut d = p.detail(&mid).await.map_err(|e| {
                        /*
                         * ★★★ T4-C 附带（2026-10-31，lead addendum：csp-appget 静默失败必留痕）
                         * cleanenv 审计实锤（.probe/play-audit-cleanenv-2026-10-31.md n=10）：
                         * play_item cmd ok、日志零行、playing=false —— resolve 阶段的失败有
                         * 1214799 补的 write_file_log，而 **detail 阶段**的失败（上游偶发断连）
                         * 在 `map_err(|e| e.message)` 里无声消失 ⇒ 排障黑洞，与 resolve 同构。
                         * 落盘口径与 resolve 完全同款：tag=PLAY、scrub_err_msg 脱敏、id 截 24 字符。
                         */
                        log_detail_failure(provider, id, &e);
                        e
                    })?;
                    proxy_cover_one(state, provider, id, &mut d.cover).await;
                    Ok(d)
                },
            )
            .await?;
        detail.episodes = share::expand(state, &mid, detail.episodes, &mut detail.sources, force_refresh).await?;
        Ok(detail)
    }.await;
    crate::health_config::HealthOutcome { result, health }
}

/// detail 失败的落盘（与 [`resolve_stream`] 的 resolve 失败**同款口径**）
///
/// ```text
/// 抽成函数的原因：① get_detail 里内联会把成功路径的缩进搅乱；
/// ② 门禁可以直接喂 ProviderError 验证落盘行为（SOURIN_LOG_FILE 重定向），
///   不必为它起一个 AppState/registry（bootstrap 在测试进程会绑 8642）。
/// ```
fn log_detail_failure(provider: &str, id: &str, e: &crate::model::ProviderError) {
    let id_head: String = id.chars().take(24).collect();
    let msg = crate::applog::scrub_err_msg(&e.message);
    crate::applog::write_file_log(
        "PLAY",
        &format!(
            "detail 失败 provider={provider} id~={id_head} kind={:?} needs_login={} msg={msg}",
            e.kind, e.needs_login
        ),
    );
}

/// 列出可用播放源（多源换源的一级）
///
/// 源：原版 `lib.rs` 的 `get_sources`
pub async fn get_sources(
    state: &AppState,
    provider: &str,
    id: &str,
) -> Result<Vec<PlaySource>, String> {
    get_sources_with_health(state, provider, id).await.result
}

pub async fn get_sources_with_health(
    state: &AppState,
    provider: &str,
    id: &str,
) -> crate::health_config::HealthOutcome<Vec<PlaySource>> {
    let lease = state.registry.route_lease(&MediaId::new(provider, id));
    let health = lease.as_ref().and_then(|lease| lease.health.clone());
    let result = async {
        let mid = MediaId::new(provider, id);
        let p = lease.ok_or_else(|| format!("无法路由: {provider}:{id}"))?.provider;
        p.sources(&mid).await.map_err(|e| e.message)

    }.await;
    crate::health_config::HealthOutcome { result, health }
}

/// 按播放源拉取剧集（多源换源的二级）
///
/// 源：原版 `lib.rs` 的 `get_episodes`
///
/// # 参数名的坑
///
/// 原版前端传 `sourceCode`（camelCase），Rust 签名是 `source_code`。
/// `Args` 会自动兼容（见 `args.rs`）。
pub async fn get_episodes(
    state: &AppState,
    provider: &str,
    id: &str,
    source_code: &str,
) -> Result<Vec<Episode>, String> {
    get_episodes_with_health(state, provider, id, source_code).await.result
}

pub async fn get_episodes_with_health(
    state: &AppState,
    provider: &str,
    id: &str,
    source_code: &str,
) -> crate::health_config::HealthOutcome<Vec<Episode>> {
    get_episodes_with_health_opts(state, provider, id, source_code, false).await
}

pub(crate) fn filter_detail_episodes(detail: &MediaDetail, source_code: &str) -> Vec<Episode> {
    let code = source_code.trim();
    if code.is_empty() {
        return detail.episodes.clone();
    }
    if code == "default"
        && !detail.sources.iter().any(|s| s.code.trim() == "default")
        && !detail.episodes.iter().any(|e| e.flag.trim() == "default")
    {
        return detail.episodes.clone();
    }
    let matched: Vec<Episode> = detail
        .episodes
        .iter()
        .filter(|e| e.flag.trim() == code)
        .cloned()
        .collect();
    if !matched.is_empty() {
        return matched;
    }
    if detail.episodes.iter().all(|e| e.flag.trim().is_empty()) {
        return detail.episodes.clone();
    }
    Vec::new()
}

pub async fn get_episodes_with_health_opts(
    state: &AppState,
    provider: &str,
    id: &str,
    source_code: &str,
    force_refresh: bool,
) -> crate::health_config::HealthOutcome<Vec<Episode>> {
    if force_refresh {
        invalidate_resolve_stream_cache(provider, id);
    }
    let mid = MediaId::new(provider, id);
    let route = state.registry.playback_route(&mid);
    let health = route.as_ref().and_then(|(lease, _)| lease.health.clone());
    let result = async {
        let (lease, generation) = route.ok_or_else(|| format!("无法路由: {provider}:{id}"))?;
        let p = lease.provider;
        let proxy_rev = state.proxy.policy_revision();
        let cache_key = playback_cache_key(generation, proxy_rev, provider, id, source_code);
        let detail_key = playback_cache_key(generation, proxy_rev, provider, id, "");
        let episodes = if !force_refresh && p.episodes_from_detail() {
            let cached_from_detail = detail_cache()
                .state
                .lock()
                .ok()
                .and_then(|cache| {
                    cache
                        .entries
                        .get(&detail_key)
                        .filter(|e| e.expires_at > Instant::now())
                        .map(|e| filter_detail_episodes(&e.value, source_code))
                });
            match cached_from_detail {
                Some(eps) => eps,
                None => episodes_cache()
                    .get_or_fetch(
                        cache_key,
                        force_refresh,
                        |eps| !eps.is_empty(),
                        || async {
                            p.episodes(&mid, source_code)
                                .await
                                .map_err(|e| e.message)
                        },
                    )
                    .await?,
            }
        } else {
            episodes_cache()
                .get_or_fetch(
                    cache_key,
                    force_refresh,
                    |eps| !eps.is_empty(),
                    || async {
                        p.episodes(&mid, source_code)
                            .await
                            .map_err(|e| e.message)
                    },
                )
                .await?
        };
        share::expand(state, &mid, episodes, &mut [], force_refresh).await.map_err(|e| e.message)
    }.await;
    crate::health_config::HealthOutcome { result, health }
}

/// ★★★ 解析真实流地址 —— 播放链路的最后一步
///
/// 源：原版 `lib.rs` 的 `resolve_stream`
///
/// # 三件必须做的事（顺序都有讲究）
///
/// ```text
/// ① 取流前先确保会话可用（按需续期 → 必要时自动登录）
/// ② 拿到候选流后，把「需要自定义头」的流换成**本地代理地址**
/// ③ ★ 独立音轨（audio_url）也要走同一个代理
/// ```
///
/// ## ① 为什么会话检查放这里
///
/// 原版注释：「取流是所有源的必经之路 —— 在这里兜住，
/// 新接入的源只要覆盖 refresh_session/auto_login 就自动获得此能力。」
///
/// ## ② 为什么必须换代理（实测数据）
///
/// ```text
/// 无 UA            → 403
/// 带 UA 无 Referer → 403
/// 错误 Referer     → 403
/// 正确 Referer+UA  → 206 ✓
/// ```
/// CDN 只认 Referer，没有它一个字节都拿不到。
///
/// ## ③ ★ 音轨是最容易漏的（实测踩过）
///
/// DASH 分发时音视频分离，插件用 `audioUrl` 声明音频轨。
/// `<audio>` 和 `<video>` 一样改不了请求头 —— 音轨不注册代理的表现是：
///
/// ```text
/// 画面正常、但完全没有声音（而且不报错，只是静音）
/// ```
///
/// 这种「只坏一半」的问题最难查，所以在这里一并处理。
/// 音轨与视频轨来自同一个 CDN，防盗链要求完全一样，
/// 所以直接用同一个 headers 与 not_web_ready。
///
/// # 幂等性
///
/// `maybe_proxy` 内部会跳过已经是本地代理地址的 URL，
/// 所以重复调用不会把地址套娃（URL 越套越长）。
/// ProviderError → 命令层错误串（resolve 等 `map_err` 的统一出口）
///
/// 登录类型只作为可选错误字段传递，由 FFI 在展示前剥离内部标记。
pub(crate) fn provider_err_to_string(e: &crate::model::ProviderError) -> String {
    let mut out = e.message.clone();
    if let Some(k) = e.login_kind.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        out.push_str(&format!("\u{1f}login_kind={k}"));
    }
    if let Some(p) = e.login_provider.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        out.push_str(&format!("\u{1f}login_provider={p}"));
    }
    out
}

#[derive(Debug, Clone)]
pub(crate) enum ResolveError {
    Provider(ProviderError),
    Internal(String),
}

impl From<String> for ResolveError {
    fn from(message: String) -> Self {
        Self::Internal(message)
    }
}

pub async fn resolve_stream(
    state: &AppState,
    provider: &str,
    id: &str,
    req: Option<PlayRequest>,
) -> Result<Vec<StreamCandidate>, String> {
    resolve_stream_with_health(state, provider, id, req).await.result.map_err(|error| match error {
        ResolveError::Provider(error) => provider_err_to_string(&error),
        ResolveError::Internal(message) => message,
    })
}

pub(crate) async fn resolve_stream_with_health(
    state: &AppState,
    provider: &str,
    id: &str,
    req: Option<PlayRequest>,
) -> crate::health_config::HealthOutcome<Vec<StreamCandidate>, ResolveError> {
    let force_refresh = req.as_ref().is_some_and(extract_force_refresh_flag);
    resolve_stream_with_health_opts(state, provider, id, req, force_refresh).await
}

pub(crate) async fn resolve_stream_with_health_opts(
    state: &AppState,
    provider: &str,
    id: &str,
    req: Option<PlayRequest>,
    force_refresh: bool,
) -> crate::health_config::HealthOutcome<Vec<StreamCandidate>, ResolveError> {
    let mid = MediaId::new(provider, id);
    let route = state.registry.playback_route(&mid);
    let health = route.as_ref().and_then(|(lease, _)| lease.health.clone());
    let result = async {
        /*
         * ★★★ T9-P1（2026-10-31，lead 批复）：起播链路分段打点。
         * 真机基线（74 对）：起播→首帧 p50=4.0s / p90=20.4s —— 长尾没法归因，
         * 因为各段耗时只存在于内存里。本批在 [PLAY] 落五个时间戳：
         *   ① resolve 开始（本行）② 探测结束 ③ maybe_proxy 结束（本文件）
         *   ④ open 完成 / ⑤ 首帧已出（Dart player_page.dart）
         * 脱敏口径沿用 resolve 失败那两条：只记 provider / id 前缀（截 24 字符）。
         * ★ 零行为变化：只加 Instant 计时与日志，不动任何控制流。
         */
        let seg_t0 = std::time::Instant::now();
        let seg_id_head: String = id.chars().take(24).collect();
        crate::applog::write_file_log(
            "PLAY",
            &format!("起播分段 ① resolve 开始 provider={provider} id~={seg_id_head}"),
        );

        // ① 取流前先确保会话可用
        if let Some(false) = match route.as_ref() {
            Some((lease, _)) => state.registry.ensure_session_for_lease(lease).await,
            None => None,
        } {
            invalidate_resolve_stream_cache(provider, id);
            return Err(ResolveError::Internal(
                "登录已失效，请到「设置 → 账号登录」重新登录".to_owned(),
            ));
        }
        let session_ms = seg_t0.elapsed().as_millis();
        let resolve_t0 = std::time::Instant::now();

        let (lease, generation) = route.ok_or_else(|| format!("无法路由: {provider}:{id}"))?;
        let p = lease.provider;
        let play_req = req.unwrap_or_default();
        let share_fp = share_resolvers_fingerprint(state);
        let cache_key = resolve_stream_cache_key(
            generation,
            state.proxy.policy_revision(),
            &share_fp,
            provider,
            id,
            &play_req,
        );
        let mut effective_force = force_refresh || extract_force_refresh_flag(&play_req);
        if !effective_force {
            let stale_by_failure = resolve_cache()
                .state
                .lock()
                .ok()
                .and_then(|guard| {
                    guard
                        .entries
                        .get(&cache_key)
                        .filter(|entry| entry.expires_at > Instant::now())
                        .map(|entry| entry.value.has_upstream_failure(&state.stream_proxy))
                })
                .unwrap_or(false);
            if stale_by_failure {
                resolve_cache().remove(&cache_key);
                effective_force = true;
            }
        }
        let manifest = p.manifest().clone();
        let proxy_for_check = state.stream_proxy.clone();
        let (cached_item, lookup_kind) = resolve_cache()
            .get_or_fetch_with_kind(
                cache_key.clone(),
                effective_force,
                |item| {
                    should_cache_resolve_candidates(&manifest, &item.candidates)
                        && !item
                            .candidates
                            .iter()
                            .any(|c| proxy_for_check.owns_url(&c.url))
                },
                || async {
                    let mut list = share::resolve(state, &mid, &p, &play_req)
            .await
            /*
             * ★ 2026-10-30（23018 猎捕二轮·观测黑洞，lead 授权修复）：resolve 阶段的
             *   失败此前**一行日志都不落盘** —— Dart 侧 catch 只进 `_error`
             *   （player_page.dart:5702 无 AppLog），而 [PLAY] 只在拿到流之后才写
             *   （player_page.dart:6350）⇒ 现场"连失败日志都没有"无法归因。
             *   ★ 落盘走 applog::write_file_log（tag=PLAY，对齐 Dart [PLAY] 惯例）：
             *     `log` 门面在本 crate 无 sink（streamproxy.rs:2179），log::warn 会被
             *     整个丢弃 —— 2026-10-30 真机已实锤过一次。
             *   脱敏口径（lead 指定）：只记 provider / 错误类别 / id 前缀（截 24 字符），
             *   **不含完整 URL 参数与 token**。
             */
            .map_err(|e| {
                let id_head: String = id.chars().take(24).collect();
                /*
                 * ★★★ 2026-10-30（本批真机抽测暴露）：原来只记 `kind={:?}`（错误类别枚举），
                 * 结果 67 条失败全是 `kind=Other` —— **真实原因一个字都没有**，
                 * 等于白加了这条日志。排障必须看到 `e.message`。
                 *
                 * 脱敏口径（不变）：message 里可能带 URL/token，所以走 scrub_err_msg
                 * 去掉 query 部分与长串凭据，只保留"人能看懂哪里错了"的那截。
                 */
                let msg = crate::applog::scrub_err_msg(&e.message);
                crate::applog::write_file_log(
                    "PLAY",
                    &format!(
                        "resolve 失败 provider={provider} id~={id_head} kind={:?} needs_login={} msg={msg}",
                        e.kind, e.needs_login
                    ),
                );
                ResolveError::Provider(e)
            })?;

        /*
         * ★★★ task-8（2026-10-30）：resolve 出口先读一遍清单，把**真实整集时长**带进候选。
         * ```text
         * 真机取证：那条 dur=6 的清单实为 17 段 EXTINF 求和 82.72s + 2 个 DISCONTINUITY；
         * mpv 在不连续点重建时间轴 ⇒ stream.duration 报"当前分片时长"、pos 反复归零
         * ⇒ Owner 看到的「播放都是6秒」是时长读数错，不是内容短。
         * 硬约束（lead 定死）：①只有 ENDLIST（点播完结）才填 total，直播留 None；
         *   ②master 追一层子清单；③失败/超时留 None 不阻断起播；
         *   ④守卫 = kind==Hls 或 URL path 以 .m3u8 结尾（appyqk 把 master.m3u8
         *     错标成 Mp4 的实测教训：只认 kind 会漏）；⑤discontinuous 只作事实标记。
         *
         * ★ P9（2026-10-30 自查立案）：必须在循环**之前**一次批处理，不能按候选串行 await。
         *   实测串行代价（门禁 p9_batch_probe_wallclock_has_hard_cap，每条清单慢 1200ms）：
         *       8 条候选 = 9615ms / 32 条候选 = 38457ms  ⇒ 完全线性，且全堆在首帧之前，
         *   与 Owner 在 1.3 定的「不增加起播延迟」直接冲突。
         *   probe_candidates 内部并发（限流 8）+ 整批硬截止 2500ms；超截止的候选留 None。
         *
         * Ordinary candidates are probed before wrapping. A source-scoped HLS
         * policy registers first so fact probing uses the same origin guard and
         * declared nested-URI semantics as playback.
         * ```
         */
        let raw_scoped_urls: Vec<Option<String>> = list
            .iter()
            .map(|c| c.hls_query_policy.is_some().then(|| c.url.clone()))
            .collect();
        // Scoped playlist rewriting must also guard the fact probe's requests.
        // Other candidates retain the existing probe-before-wrapper order.
        prepare_scoped_hls_candidates_for_provider(&mut list, &state.stream_proxy, Some(provider)).await?;
        let probe_proxy_urls: Vec<String> = list
            .iter()
            .enumerate()
            .filter_map(|(idx, c)| {
                raw_scoped_urls
                    .get(idx)
                    .and_then(|o| o.as_ref())
                    .filter(|_| state.stream_proxy.owns_url(&c.url))
                    .map(|_| c.url.clone())
            })
            .collect();
        crate::hls_facts::probe_and_expand_candidates_with_proxy_for_provider(
            &mut list,
            state.stream_proxy.clone(),
            Some(provider),
        )
        .await;
        for (idx, raw_url) in raw_scoped_urls.into_iter().enumerate() {
            if let (Some(raw), Some(cand)) = (raw_url, list.get_mut(idx)) {
                cand.url = raw;
            }
        }
        // Unwrap any expanded child variant URLs that inherited a loopback `/p/` or `/s/` URL
        // during scoped HLS master expansion so the entire batch remains cacheable.
        for cand in &mut list {
            if let Some(upstream) = state.stream_proxy.unwrap_proxy_url(&cand.url) {
                cand.url = upstream;
            }
        }
        // Reclaim temporary probe stream tokens so they do not bloat the bounded stream table.
        for probe_url in probe_proxy_urls {
            state.stream_proxy.unregister_stream_url(&probe_url);
        }
        Ok(CachedResolveItem::new(provider, id, list))
                },
            )
            .await?;

        let cache_hit = lookup_kind == CacheLookupKind::Hit;
        let cache_kind = match lookup_kind {
            CacheLookupKind::Hit => "hit",
            CacheLookupKind::Coalesced => "coalesced",
            CacheLookupKind::Miss => "miss",
        };
        let resolve_ms = resolve_t0.elapsed().as_millis();
        let mut list = cached_item.candidates.clone();
        {
            let id_head: String = id.chars().take(24).collect();
            // ★ T9-P1 分段②：探测结束（含上游 resolve 全程；P9 的 2500ms 批截止在这段里）
            crate::applog::write_file_log(
                "PLAY",
                &format!(
                    "起播分段 ② 探测结束 provider={provider} id~={id_head} 候选={} cache_hit={cache_hit} cache_kind={cache_kind} session_ms={session_ms} resolve_ms={resolve_ms} 自resolve开始={}ms",
                    list.len(),
                    seg_t0.elapsed().as_millis()
                ),
            );
            if let Some(first) = list.first() {
                if let Some(label) = first.label.as_deref() {
                    if label.contains("自动换线") {
                        let req_flag = play_req.flag.as_deref().unwrap_or("-");
                        crate::applog::write_file_log(
                            "PLAY",
                            &format!(
                                "自动换线结果 provider={provider} id~={id_head} req_flag={req_flag} actual_label={label} candidates={}",
                                list.len()
                            ),
                        );
                    }
                }
            }
            for c in &list {
                if c.playlist_total_ms.is_some() || c.playlist_discontinuous {
                    // 拿到事实就落文件日志（排障用；什么都没读到就不写，避免刷屏）
                    crate::applog::write_file_log(
                        "PLAY",
                        &format!(
                            "清单事实 id~={id_head} total_ms={:?} discontinuous={}",
                            c.playlist_total_ms, c.playlist_discontinuous
                        ),
                    );
                }
            }
        }

        if let Err(err) = prepare_scoped_hls_candidates_for_provider(&mut list, &state.stream_proxy, Some(provider)).await {
            resolve_cache().remove(&cache_key);
            return Err(ResolveError::Internal(err));
        }

        // ②③ 逐个候选流处理：流地址 + 独立音轨
        let mut seg_proxied = 0usize;
        let mut proxied_urls = Vec::new();
        for c in &mut list {
            c.stream_flags.core_local_file =
                p.playback_csp_class(&mid) == Some(crate::csp::local_file::LocalFile::CLASS)
                && reqwest::Url::parse(&c.url).is_ok_and(|url| {
                    url.scheme() == "file" && url.host_str().is_none()
                        && url.query().is_none() && url.fragment().is_none()
                        && url.to_file_path().is_ok()
                });
            if state.stream_proxy.owns_url(&c.url) {
                proxied_urls.push(c.url.clone());
                seg_proxied += 1;
            } else {
                match crate::streamproxy::maybe_proxy_with_policy_and_origin_for_provider(
                    &state.stream_proxy,
                    Some(provider),
                    &c.url,
                    &c.headers,
                    c.not_web_ready,
                    None,
                    c.stream_origin,
                )
                .await
                {
                    Ok(Some(local)) => {
                        proxied_urls.push(local.clone());
                        c.url = local;
                        seg_proxied += 1;
                    }
                    Ok(None) => {}
                    Err(err) => {
                        resolve_cache().remove(&cache_key);
                        return Err(ResolveError::Internal(err));
                    }
                }
            }

            // ★ 独立音轨也要走同一个代理（漏了就是"有画面没声音"）
            if let Some(audio) = c.audio_url.clone() {
                match crate::streamproxy::maybe_proxy_with_policy_and_origin_for_provider(
                    &state.stream_proxy,
                    Some(provider),
                    &audio,
                    &c.headers,
                    c.not_web_ready,
                    None,
                    c.stream_origin,
                )
                .await
                {
                    Ok(Some(local)) => {
                        proxied_urls.push(local.clone());
                        c.audio_url = Some(local);
                    }
                    Ok(None) => {}
                    Err(err) => {
                        resolve_cache().remove(&cache_key);
                        return Err(ResolveError::Internal(err));
                    }
                }
            }
        }
        cached_item.set_proxied_urls(proxied_urls);
        // ★ T9-P1 分段③：maybe_proxy 结束（此后交回 Dart，open 由播放页发起）
        crate::applog::write_file_log(
            "PLAY",
            &format!(
                "起播分段 ③ maybe_proxy 结束 provider={provider} id~={seg_id_head} proxied={seg_proxied} 自resolve开始={}ms",
                seg_t0.elapsed().as_millis()
            ),
        );

        Ok(list)

    }.await;
    crate::health_config::HealthOutcome { result, health }
}

pub(crate) async fn prepare_scoped_hls_candidates(
    list: &mut [StreamCandidate], proxy: &Arc<crate::streamproxy::StreamProxy>,
) -> Result<(), String> {
    prepare_scoped_hls_candidates_for_provider(list, proxy, None).await
}

pub(crate) async fn prepare_scoped_hls_candidates_for_provider(
    list: &mut [StreamCandidate],
    proxy: &Arc<crate::streamproxy::StreamProxy>,
    provider: Option<&str>,
) -> Result<(), String> {
    for candidate in list {
        if let Some(policy) = candidate.hls_query_policy.as_ref() {
            if let Some(local) = crate::streamproxy::maybe_proxy_with_policy_and_origin_for_provider(
                proxy,
                provider,
                &candidate.url,
                &candidate.headers,
                candidate.not_web_ready,
                Some(policy),
                candidate.stream_origin,
            ).await? {
                candidate.url = local;
            }
        }
    }
    Ok(())
}

/// 给**单个**封面 URL 套代理（详情页用）
///
/// 源：原版 `lib.rs` 的 `proxy_cover_one`
///
/// # 与 `proxy_covers`（复数）的区别
///
/// ```text
/// proxy_covers   → 列表页，批量处理 items 里每个封面
/// proxy_cover_one→ 详情页，只有一个封面
/// ```
/// 两者的跳过条件与代理启动逻辑完全一致 ——
/// 这里抽成共用实现，避免「改了一个忘了另一个」。
pub async fn proxy_cover_one(state: &AppState, provider: &str, native_id: &str, cover: &mut Option<String>) {
    *cover = crate::library_covers::for_display(state, provider, native_id, cover.as_deref()).await;
}

/// 便利函数：解析并返回**第一个可播流**
///
/// # 为什么加这个（原版没有）
///
/// 原版前端要自己从 `Vec<StreamCandidate>` 里挑第一个能播的。
/// Flutter 侧同理会很啰嗦：
/// ```dart
/// final list = await SourinApi.resolveStream(...);
/// final playable = list.firstWhere((s) => !s.isDrm, orElse: () => ...);
/// ```
/// 但**这个挑选逻辑必须与原版一致**，否则可能选到 DRM 流导致黑屏。
///
/// ⚠️ 所以这里只做「跳过 DRM」这一条与源注释一致的过滤，
///    其余顺序完全保留（不排序、不按清晰度挑）——
///    排序是产品决策，不该由这一层偷偷决定。
pub async fn resolve_first_playable(
    state: &AppState,
    provider: &str,
    id: &str,
    req: Option<PlayRequest>,
) -> Result<Option<StreamCandidate>, String> {
    let list = resolve_stream(state, provider, id, req).await?;
    Ok(list.into_iter().find(|c| !c.drm_protected))
}

#[cfg(test)]
#[path = "playback_local_file_tests.rs"]
mod playback_local_file_tests;

#[cfg(test)]
mod detail_failure_log_tests {
    use super::*;

    /// ★★★ T4-C 门禁（2026-10-31，lead addendum：csp-appget 静默失败必留痕）
    ///
    /// ```text
    /// 行为断言：log_detail_failure 必须把失败写进文件日志（SOURIN_LOG_FILE 覆盖
    ///   优先于测试进程守卫 —— applog::log_file_path 的第一分支，与
    ///   tests/file_log_gate.rs 同一套重定向手法）。
    /// 注入证红：把 log_detail_failure 里的 write_file_log 删掉 ⇒ 本条红。
    /// ```
    #[test]
    fn detail_failure_lands_in_file_log() {
        let dir = std::env::temp_dir().join(format!(
            "sourin-detail-log-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).expect("建临时目录");
        let log = dir.join("sourin-test.log");
        std::env::set_var("SOURIN_LOG_FILE", &log);
        let e = crate::model::ProviderError::new(
            crate::model::ErrorKind::Network,
            "请求上游失败（https://up.example/api.php/getappapi.index/vodDetail）",
        );
        log_detail_failure("csp-appget-97d9adc9", "357566@轮播|0|https://x/y.m3u8", &e);
        std::env::remove_var("SOURIN_LOG_FILE");
        let body = std::fs::read_to_string(&log).expect("detail 失败必须落盘");
        let _ = std::fs::remove_dir_all(&dir);
        assert!(
            body.contains("detail 失败 provider=csp-appget-97d9adc9"),
            "必须点明是 detail 阶段失败：{body}"
        );
        assert!(
            body.contains("id~=357566@轮播|0|https://x/y"),
            "id 截 24 字符：{body}"
        );
        assert!(
            body.contains("msg=请求上游失败"),
            "脱敏后原因必须可见：{body}"
        );
    }

    /// 接线断言：get_detail 的 map_err 必须真的调 log_detail_failure
    ///
    /// ```text
    /// ★ 只看 `#[cfg(test)]` **之前**的代码段 —— 不然本测试自己的注释里的调用串
    ///   也算命中（T4-C 实测抓到的假绿：注入删掉调用后断言仍绿）。
    /// 注入证红：把 get_detail map_err 里的 `log_detail_failure(provider, id, &e);`
    /// 删掉 ⇒ 本条红（源码级守卫，先例：tests/csp_episode_direct_play.rs）。
    /// ```
    #[test]
    fn get_detail_wires_detail_failure_logging() {
        let src = include_str!("playback.rs");
        let prod = src.split("#[cfg(test)]").next().unwrap_or("");
        assert!(
            prod.contains("log_detail_failure(provider, id, &e);"),
            "get_detail 的 detail 失败必须调 log_detail_failure（不许无声 map_err）"
        );
    }
}

#[cfg(test)]
mod play_segment_seam_tests {
    /// ★★★ T9-P1 门禁（2026-10-31）：起播分段打点必须齐全且有序（离线断言）
    ///
    /// ```text
    /// 五段 = ① resolve 开始 / ② 探测结束 / ③ maybe_proxy 结束（本文件）
    ///      + ④ open 完成 / ⑤ 首帧已出（player_page.dart，由
    ///        test/ui/playback_segment_seam_test.dart 钉）。
    /// 长尾归因（真机 p90=20.4s）全靠这五段的时间戳 —— 删任何一段，长尾就没法分解。
    /// ```
    #[test]
    fn play_segment_logs_1_2_3_are_pinned_in_order() {
        let src = include_str!("playback.rs");
        let prod = src.split("#[cfg(test)]").next().unwrap_or("");
        let s1 = prod
            .find("起播分段 ① resolve 开始")
            .expect("分段① resolve 开始丢了 —— 起播链路打点被删");
        let s2 = prod
            .find("起播分段 ② 探测结束")
            .expect("分段② 探测结束丢了 —— 长尾里 hls 探测那段就没法量了");
        let s3 = prod
            .find("起播分段 ③ maybe_proxy 结束")
            .expect("分段③ maybe_proxy 结束丢了 —— 代理段就没法量了");
        assert!(
            s1 < s2 && s2 < s3,
            "分段必须按 ①→②→③ 出现（s1={s1} s2={s2} s3={s3}）"
        );
        // 脱敏纪律（与 resolve 失败行同一条）：只记 id 前缀（截 24 字符）
        assert!(
            prod.contains("seg_id_head: String = id.chars().take(24)"),
            "分段日志的脱敏口径丢了（id 必须截 24 字符）"
        );
    }
}

#[cfg(test)]
mod playback_ttl_cache_tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[test]
    fn cache_separates_instances_and_ambiguous_id_line_boundaries() {
        let key = playback_cache_key(1, 0, "a", "b::c", "d");
        assert_ne!(key, playback_cache_key(2, 0, "a", "b::c", "d"));
        assert_ne!(key, playback_cache_key(1, 1, "a", "b::c", "d"));
        assert_ne!(key, playback_cache_key(1, 0, "a::b", "c", "d"));
        assert_ne!(key, playback_cache_key(1, 0, "a", "b", "c::d"));
    }

    #[tokio::test]
    async fn cancelled_leader_elects_single_follower_and_caches_result() {
        let cache = PlaybackTtlCache::<u32, ()>::new(Duration::from_secs(60), 4);
        let calls = Arc::new(AtomicUsize::new(0));
        let mut leader = Box::pin(cache.get_or_fetch_with_kind(
            "k".into(),
            false,
            |_| true,
            std::future::pending,
        ));
        tokio::select! {
            biased;
            _ = &mut leader => panic!("leader must stay pending"),
            _ = std::future::ready(()) => {}
        }

        let c1 = calls.clone();
        let c2 = calls.clone();
        let (f1, f2) = tokio::join!(
            async {
                let res = cache
                    .get_or_fetch_with_kind("k".into(), false, |_| true, || async move {
                        c1.fetch_add(1, Ordering::SeqCst);
                        tokio::time::sleep(Duration::from_millis(30)).await;
                        Ok(42)
                    })
                    .await;
                res
            },
            async {
                tokio::task::yield_now().await;
                drop(leader);
                cache
                    .get_or_fetch_with_kind("k".into(), false, |_| true, || async move {
                        c2.fetch_add(1, Ordering::SeqCst);
                        tokio::time::sleep(Duration::from_millis(30)).await;
                        Ok(42)
                    })
                    .await
            }
        );
        let (v1, k1) = f1.unwrap();
        let (v2, k2) = f2.unwrap();
        assert_eq!((v1, v2), (42, 42));
        assert_eq!(
            calls.load(Ordering::SeqCst),
            1,
            "leader 取消后只应由单个 follower 接管回源，不得惊群穿透"
        );
        assert!(
            matches!(
                (k1, k2),
                (CacheLookupKind::Miss, CacheLookupKind::Coalesced)
                    | (CacheLookupKind::Coalesced, CacheLookupKind::Miss)
                    | (CacheLookupKind::Miss, CacheLookupKind::Hit)
                    | (CacheLookupKind::Hit, CacheLookupKind::Miss)
            ),
            "接管者应为 Miss，同行者应为 Coalesced/Hit，实际=({k1:?}, {k2:?})"
        );

        let (cached_val, cached_kind) = cache
            .get_or_fetch_with_kind("k".into(), false, |_| true, || async {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(99)
            })
            .await
            .unwrap();
        assert_eq!(cached_val, 42);
        assert_eq!(cached_kind, CacheLookupKind::Hit);
        assert_eq!(calls.load(Ordering::SeqCst), 1, "接管结果必须回写缓存");
    }

    #[tokio::test]
    async fn delayed_fetch_cannot_replace_newer_refreshed_value() {
        for first_forced in [false, true] {
            let cache = PlaybackTtlCache::<u32, ()>::new(Duration::from_secs(60), 2);
            let (tx, rx) = tokio::sync::oneshot::channel();
            let (old, fresh) = tokio::join!(biased;
                cache.get_or_fetch("same".into(), first_forced, |_| true, || async {
                    rx.await.unwrap();
                    Ok(1)
                }),
                async {
                    let fresh = cache.get_or_fetch("same".into(), true, |_| true, || async { Ok(2) }).await;
                    tx.send(()).unwrap();
                    fresh
                }
            );
            assert_eq!((old, fresh), (Ok(1), Ok(2)));
            assert_eq!(cache.get_or_fetch("same".into(), false, |_| true, || async { Ok(3) }).await, Ok(2));
        }
    }

    #[tokio::test]
    async fn cancelled_fetch_does_not_release_replacement_slot() {
        let cache = PlaybackTtlCache::<u32, ()>::new(Duration::from_secs(60), 2);
        let mut old = Box::pin(cache.get_or_fetch("same".into(), false, |_| true, std::future::pending));
        tokio::select! { biased; _ = &mut old => panic!("unexpected result"), _ = std::future::ready(()) => {} }
        let (fresh, joined) = tokio::join!(biased;
            cache.get_or_fetch("same".into(), true, |_| true, || async {
                drop(old);
                tokio::task::yield_now().await;
                Ok(2)
            }),
            cache.get_or_fetch("same".into(), false, |_| true, || async { Ok(3) })
        );
        assert_eq!((fresh, joined), (Ok(2), Ok(2)));
    }

    #[tokio::test]
    async fn ttl_cache_hits_dedups_concurrent_and_respects_force_refresh() {
        let cache: PlaybackTtlCache<String, String> =
            PlaybackTtlCache::new(Duration::from_secs(60), 2);
        let calls = Arc::new(AtomicUsize::new(0));

        let c1 = calls.clone();
        let c2 = calls.clone();
        let (a, b) = tokio::join!(
            cache.get_or_fetch("k1".into(), false, |v| !v.is_empty(), || async move {
                c1.fetch_add(1, Ordering::SeqCst);
                tokio::time::sleep(Duration::from_millis(40)).await;
                Ok("v1".to_string())
            }),
            cache.get_or_fetch("k1".into(), false, |v| !v.is_empty(), || async move {
                c2.fetch_add(1, Ordering::SeqCst);
                Ok("v1-dup".to_string())
            }),
        );
        assert_eq!(a.unwrap(), "v1");
        assert_eq!(b.unwrap(), "v1");
        assert_eq!(calls.load(Ordering::SeqCst), 1, "并发同 key 只应回源一次");

        let cached = cache
            .get_or_fetch("k1".into(), false, |v| !v.is_empty(), || async {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok("v2".to_string())
            })
            .await
            .unwrap();
        assert_eq!(cached, "v1");
        assert_eq!(calls.load(Ordering::SeqCst), 1, "TTL 内应命中缓存");

        let refreshed = cache
            .get_or_fetch("k1".into(), true, |v| !v.is_empty(), || async {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok("v2".to_string())
            })
            .await
            .unwrap();
        assert_eq!(refreshed, "v2");
        assert_eq!(calls.load(Ordering::SeqCst), 2, "force_refresh 应绕过缓存并更新");

        let _ = cache
            .get_or_fetch("err".into(), false, |v| !v.is_empty(), || async {
                Err::<String, String>("boom".into())
            })
            .await;
        let after_err = cache
            .get_or_fetch("err".into(), false, |v| !v.is_empty(), || async {
                Ok("recovered".to_string())
            })
            .await
            .unwrap();
        assert_eq!(after_err, "recovered", "错误结果不得被缓存");
    }
}

#[cfg(test)]
mod resolve_stream_cache_tests {
    use super::*;
    use crate::model::{Capabilities, ProviderManifest, StreamKind};
    use crate::provider::MediaProvider;
    use axum::http::StatusCode;
    use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, AtomicUsize, Ordering};
    use std::sync::RwLock;

    struct CountingProvider {
        manifest: ProviderManifest,
        resolve_calls: Arc<AtomicUsize>,
        stream_base: String,
        version: Arc<AtomicUsize>,
        fail_next: Arc<AtomicBool>,
    }

    #[async_trait::async_trait]
    impl MediaProvider for CountingProvider {
        fn manifest(&self) -> &ProviderManifest {
            &self.manifest
        }

        async fn resolve(
            &self,
            _id: &MediaId,
            _req: &PlayRequest,
        ) -> crate::model::Result<Vec<StreamCandidate>> {
            self.resolve_calls.fetch_add(1, Ordering::SeqCst);
            if self.fail_next.swap(false, Ordering::SeqCst) {
                return Err(ProviderError::new(
                    crate::model::ErrorKind::Network,
                    "upstream fixture failure",
                ));
            }
            let ver = self.version.load(Ordering::SeqCst);
            let mut c = StreamCandidate::new(
                format!("{}/m3u8/68073?ver={ver}", self.stream_base),
                StreamKind::Mp4,
            )
            .with_headers(vec![("Referer".into(), "https://fixture.invalid/play".into())]);
            c.not_web_ready = true;
            Ok(vec![c])
        }
    }

    fn make_test_state(root: std::path::PathBuf) -> AppState {
        let proxy = Arc::new(crate::proxy::ProxyStore::new());
        AppState {
            registry: Arc::new(crate::registry::Registry::new()),
            db: Arc::new(crate::store::Db::in_memory().unwrap()),
            proxy: proxy.clone(),
            sync: tokio::sync::RwLock::new(None),
            device_id: "resolve-cache-fixture".into(),
            data_dir: root,
            third_party: RwLock::new(Vec::new()),
            remote: Arc::new(crate::remote::RemoteHub::new()),
            stream_proxy: Arc::new(crate::streamproxy::StreamProxy::with_proxy_store(proxy)),
            cover_repair: tokio::sync::Mutex::new(Default::default()),
            providers_updated_at: AtomicI64::new(0),
            auto_loop_started: AtomicBool::new(false),
            js_mutation_epoch: AtomicU64::new(0),
            js_reload_sequence: AtomicU64::new(0),
        }
    }

    #[tokio::test]
    async fn resolve_stream_short_ttl_cache_hits_refreshes_and_invalidates_on_failure_and_expiry() {
        clear_resolve_stream_cache();
        let manifest_hits = Arc::new(AtomicUsize::new(0));
        let reject_ver1 = Arc::new(AtomicBool::new(false));
        let mh = manifest_hits.clone();
        let rv = reject_ver1.clone();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let app = axum::Router::new().route(
            "/m3u8/68073",
            axum::routing::get(move |req: axum::extract::Request| {
                let mh = mh.clone();
                let rv = rv.clone();
                async move {
                    mh.fetch_add(1, Ordering::SeqCst);
                    let query = req.uri().query().unwrap_or("");
                    if query.contains("ver=1") && rv.load(Ordering::SeqCst) {
                        return (StatusCode::FORBIDDEN, "expired").into_response();
                    }
                    use axum::response::IntoResponse;
                    (
                        StatusCode::OK,
                        [("content-type", "application/vnd.apple.mpegurl")],
                        "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nseg0.ts\n#EXT-X-ENDLIST\n",
                    )
                        .into_response()
                }
            }),
        );
        let server = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        let root = std::env::temp_dir().join(format!(
            "sourin-resolve-cache-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&root).unwrap();
        let state = make_test_state(root.clone());

        let resolve_calls = Arc::new(AtomicUsize::new(0));
        let version = Arc::new(AtomicUsize::new(1));
        let fail_next = Arc::new(AtomicBool::new(false));
        let vod_manifest = ProviderManifest {
            id: "fixture-vod".into(),
            name: "Fixture VOD".into(),
            version: "1.0.0".into(),
            kind: "builtin".into(),
            source_type: None,
            description: None,
            icon: None,
            id_prefixes: vec![],
            capabilities: Capabilities {
                vod: true,
                live: false,
                ..Default::default()
            },
            hidden: false,
            cover_headers: vec![],
            config: vec![],
            api_version: 1,
            theme_color: None,
            working: true,
            broken_reason: None,
            enabled: Some(true),
        };
        state.registry.register(Arc::new(CountingProvider {
            manifest: vod_manifest,
            resolve_calls: resolve_calls.clone(),
            stream_base: format!("http://{addr}"),
            version: version.clone(),
            fail_next: fail_next.clone(),
        }));

        let live_calls = Arc::new(AtomicUsize::new(0));
        let live_manifest = ProviderManifest {
            id: "fixture-live".into(),
            name: "Fixture Live".into(),
            version: "1.0.0".into(),
            kind: "builtin".into(),
            source_type: None,
            description: None,
            icon: None,
            id_prefixes: vec![],
            capabilities: Capabilities {
                vod: false,
                live: true,
                ..Default::default()
            },
            hidden: false,
            cover_headers: vec![],
            config: vec![],
            api_version: 1,
            theme_color: None,
            working: true,
            broken_reason: None,
            enabled: Some(true),
        };
        state.registry.register(Arc::new(CountingProvider {
            manifest: live_manifest,
            resolve_calls: live_calls.clone(),
            stream_base: format!("http://{addr}"),
            version: version.clone(),
            fail_next: Arc::new(AtomicBool::new(false)),
        }));

        let req = PlayRequest {
            source_code: Some("line-a".into()),
            episode_id: Some("ep-1".into()),
            flag: Some("line-a".into()),
            ..Default::default()
        };

        // 1. 首次解析：走插件 resolve 与 hls_facts 探测，返回本地代理地址
        let first = resolve_stream(&state, "fixture-vod", "item-1", Some(req.clone()))
            .await
            .unwrap();
        assert_eq!(first.len(), 1);
        assert_eq!(first[0].playlist_total_ms, Some(6000));
        assert!(state.stream_proxy.owns_url(&first[0].url));
        assert_eq!(resolve_calls.load(Ordering::SeqCst), 1);
        let hits_after_first = manifest_hits.load(Ordering::SeqCst);
        assert!(hits_after_first >= 1, "首次解析应执行清单探测");

        // 2. 同集返回重进：命中短时缓存，跳过插件 resolve 与 hls_facts 网络探测
        let second = resolve_stream(&state, "fixture-vod", "item-1", Some(req.clone()))
            .await
            .unwrap();
        assert_eq!(second.len(), 1);
        assert_eq!(second[0].playlist_total_ms, Some(6000));
        assert!(state.stream_proxy.owns_url(&second[0].url));
        assert_eq!(resolve_calls.load(Ordering::SeqCst), 1, "命中缓存不得重复 resolve");
        assert_eq!(
            manifest_hits.load(Ordering::SeqCst),
            hits_after_first,
            "命中缓存不得重复 hls_facts 探测"
        );

        // 3. 代理端口重启后命中缓存仍会重新注册到存活端口，绝不返回死代理地址
        let old_port = state.stream_proxy.port();
        state.stream_proxy.mark_dead(old_port);
        let third = resolve_stream(&state, "fixture-vod", "item-1", Some(req.clone()))
            .await
            .unwrap();
        let new_port = state.stream_proxy.port();
        assert_ne!(new_port, old_port);
        assert!(third[0].url.starts_with(&format!("http://127.0.0.1:{new_port}/s/")));
        assert_eq!(resolve_calls.load(Ordering::SeqCst), 1);
        let client = reqwest::Client::builder().no_proxy().build().unwrap();
        assert_eq!(client.get(&third[0].url).send().await.unwrap().status(), StatusCode::OK);

        // 4. 播放阶段上游返回 403 失败后，下一次 resolve_stream 自动失效旧缓存并重拉新版地址
        reject_ver1.store(true, Ordering::SeqCst);
        assert_eq!(
            client.get(&third[0].url).send().await.unwrap().status(),
            StatusCode::FORBIDDEN
        );
        version.store(2, Ordering::SeqCst);
        let after_play_fail = resolve_stream(&state, "fixture-vod", "item-1", Some(req.clone()))
            .await
            .unwrap();
        assert_eq!(resolve_calls.load(Ordering::SeqCst), 2, "上游失败后必须失效旧缓存重解");
        assert_eq!(
            client.get(&after_play_fail[0].url).send().await.unwrap().status(),
            StatusCode::OK
        );

        // 5. 显式 force_refresh（参数与 extra 均支持）与 invalidate 失效
        let forced = resolve_stream_with_health_opts(
            &state,
            "fixture-vod",
            "item-1",
            Some(req.clone()),
            true,
        )
        .await
        .result
        .unwrap();
        assert_eq!(forced.len(), 1);
        assert_eq!(resolve_calls.load(Ordering::SeqCst), 3);

        let mut req_extra_force = req.clone();
        req_extra_force.extra = Some(serde_json::json!({"force_refresh": true}));
        let _ = resolve_stream(&state, "fixture-vod", "item-1", Some(req_extra_force))
            .await
            .unwrap();
        assert_eq!(resolve_calls.load(Ordering::SeqCst), 4);
        // force_refresh 刷新后，普通请求可继续命中刷新后的新缓存
        let _ = resolve_stream(&state, "fixture-vod", "item-1", Some(req.clone()))
            .await
            .unwrap();
        assert_eq!(resolve_calls.load(Ordering::SeqCst), 4);

        invalidate_resolve_stream_cache("fixture-vod", "item-1");
        let _ = resolve_stream(&state, "fixture-vod", "item-1", Some(req.clone()))
            .await
            .unwrap();
        assert_eq!(resolve_calls.load(Ordering::SeqCst), 5);

        // 6. 缓存过期后重新回源
        {
            let mut guard = resolve_cache().state.lock().unwrap();
            let expired_at = Instant::now() - Duration::from_secs(1);
            for entry in guard.entries.values_mut() {
                if entry.value.provider == "fixture-vod" && entry.value.id == "item-1" {
                    entry.expires_at = expired_at;
                }
            }
        }
        let _ = resolve_stream(&state, "fixture-vod", "item-1", Some(req.clone()))
            .await
            .unwrap();
        assert_eq!(resolve_calls.load(Ordering::SeqCst), 6, "TTL 过期后必须重新回源");

        // 7. 失败结果不缓存、纯直播源不缓存
        invalidate_resolve_stream_cache("fixture-vod", "item-1");
        fail_next.store(true, Ordering::SeqCst);
        assert!(resolve_stream(&state, "fixture-vod", "item-1", Some(req.clone())).await.is_err());
        assert_eq!(resolve_calls.load(Ordering::SeqCst), 7);
        assert!(resolve_stream(&state, "fixture-vod", "item-1", Some(req.clone())).await.is_ok());
        assert_eq!(resolve_calls.load(Ordering::SeqCst), 8);

        let _ = resolve_stream(&state, "fixture-live", "ch-1", None).await.unwrap();
        let _ = resolve_stream(&state, "fixture-live", "ch-1", None).await.unwrap();
        assert_eq!(live_calls.load(Ordering::SeqCst), 2, "纯直播源不得缓存");

        clear_resolve_stream_cache();
        server.abort();
        let _ = std::fs::remove_dir_all(&root);
    }
}

use std::collections::HashSet;
use std::sync::Arc;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::model::{ErrorKind, ProviderError};
use crate::provider::{ListRequest, MediaProvider};
use crate::state::AppState;

pub const DEFAULT_CHECK_CONCURRENCY: usize = 6;
pub const DEFAULT_CHECK_TIMEOUT_MS: u64 = 8_000;
pub const CATALOG_ONLY_OK_REASON: &str = "仅视频信息来源（无播放能力），点击自动寻源播放";

#[derive(Debug, Clone, Default)]
pub struct SourceCheckOptions {
    pub ids: Option<Vec<String>>,
    pub include_hidden: bool,
    pub timeout_ms: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SourceAvailability {
    pub id: String,
    pub name: String,
    pub status: String,
    pub reachable: bool,
    pub latency_ms: u64,
    pub reason: Option<String>,
    pub enabled: bool,
    pub catalog_only: bool,
}

fn concise_reason(raw: &str, fallback: &str) -> String {
    let collapsed = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        return fallback.to_string();
    }
    collapsed.chars().take(120).collect()
}

fn looks_like_login_error(err: &ProviderError) -> bool {
    if err.kind == ErrorKind::Unauthorized || err.needs_login || err.login_kind.is_some() {
        return true;
    }
    const MARKERS: &[&str] = &[
        "未登录",
        "需要登录",
        "请先登录",
        "请重新登录",
        "登录已过期",
        "登录过期",
        "未授权",
    ];
    MARKERS.iter().any(|marker| err.message.contains(marker))
}

fn classify_probe_error(err: &ProviderError) -> (&'static str, String) {
    if looks_like_login_error(err) {
        ("login_required", concise_reason(&err.message, "需要登录"))
    } else {
        ("unavailable", concise_reason(&err.message, "连接失败"))
    }
}

async fn probe_catalog_only(provider: &Arc<dyn MediaProvider>, timeout: Duration) -> (bool, String) {
    let probe = tokio::time::timeout(timeout, async {
        match provider.categories().await {
            Ok(cats) if !cats.is_empty() => {
                // 仅目录/信息来源插件的分类可能是静态声明，尝试拉首分类列表做真实连通性校验；
                // 若未实现 list()（Unsupported）则回退按 categories() 非空判定可达。
                let req = ListRequest {
                    category_id: cats[0].id.clone(),
                    page: 1,
                    filters: Default::default(),
                };
                match provider.list(req).await {
                    Ok(page) if !page.items.is_empty() => Ok(()),
                    Ok(_) => Err("返回空数据".to_string()),
                    Err(ProviderError { kind: ErrorKind::Unsupported, .. }) => Ok(()),
                    Err(err) => Err(concise_reason(&err.message, "连接失败")),
                }
            }
            Ok(_) | Err(ProviderError { kind: ErrorKind::Unsupported, .. }) => {
                match provider.home().await {
                    Ok(sections) if !sections.is_empty() => Ok(()),
                    Ok(_) => Err("返回空数据".to_string()),
                    Err(err) => Err(concise_reason(&err.message, "连接失败")),
                }
            }
            Err(err) => Err(concise_reason(&err.message, "连接失败")),
        }
    })
    .await;

    match probe {
        Ok(Ok(())) => (true, CATALOG_ONLY_OK_REASON.to_string()),
        Ok(Err(reason)) => (false, reason),
        Err(_) => (false, "请求超时".to_string()),
    }
}

async fn probe_regular(
    provider: &Arc<dyn MediaProvider>,
    timeout: Duration,
) -> (&'static str, bool, Option<String>) {
    let caps = provider.manifest().capabilities.clone();
    let probe = tokio::time::timeout(timeout, async {
        if caps.live && !caps.vod {
            return match provider.live_channels().await {
                Ok(channels) if !channels.is_empty() => ("available", true, None),
                Ok(_) => ("unavailable", false, Some("返回空数据".to_string())),
                Err(err) => {
                    let (status, reason) = classify_probe_error(&err);
                    (status, false, Some(reason))
                }
            };
        }
        if !caps.vod && !caps.live && caps.search {
            return match provider.search("a", 1).await {
                Ok(_) => ("available", true, None),
                Err(err) => {
                    let (status, reason) = classify_probe_error(&err);
                    (status, false, Some(reason))
                }
            };
        }
        match provider.categories().await {
            Ok(cats) if !cats.is_empty() => {
                if caps.vod {
                    let req = ListRequest {
                        category_id: cats[0].id.clone(),
                        page: 1,
                        filters: Default::default(),
                    };
                    match provider.list(req).await {
                        Ok(page) if !page.items.is_empty() => ("available", true, None),
                        Ok(_) | Err(ProviderError { kind: ErrorKind::Unsupported, .. }) => {
                            match provider.home().await {
                                Ok(sections)
                                    if sections.iter().any(|s| !s.items.is_empty()) =>
                                {
                                    ("available", true, None)
                                }
                                Ok(_) => ("unavailable", false, Some("返回空数据".to_string())),
                                Err(err) => {
                                    let (status, reason) = classify_probe_error(&err);
                                    (status, false, Some(reason))
                                }
                            }
                        }
                        Err(err) => {
                            let (status, reason) = classify_probe_error(&err);
                            (status, false, Some(reason))
                        }
                    }
                } else {
                    ("available", true, None)
                }
            }
            Ok(_) | Err(ProviderError { kind: ErrorKind::Unsupported, .. }) => {
                match provider.home().await {
                    Ok(sections) if !sections.is_empty() => ("available", true, None),
                    Ok(_) => {
                        if caps.live {
                            match provider.live_channels().await {
                                Ok(channels) if !channels.is_empty() => ("available", true, None),
                                Ok(_) => ("unavailable", false, Some("返回空数据".to_string())),
                                Err(err) => {
                                    let (status, reason) = classify_probe_error(&err);
                                    (status, false, Some(reason))
                                }
                            }
                        } else {
                            ("unavailable", false, Some("返回空数据".to_string()))
                        }
                    }
                    Err(err) => {
                        let (status, reason) = classify_probe_error(&err);
                        (status, false, Some(reason))
                    }
                }
            }
            Err(err) => {
                let (status, reason) = classify_probe_error(&err);
                (status, false, Some(reason))
            }
        }
    })
    .await;

    match probe {
        Ok(result) => result,
        Err(_) => ("unavailable", false, Some("请求超时".to_string())),
    }
}

async fn probe_provider(
    provider: Arc<dyn MediaProvider>,
    enabled: bool,
    timeout: Duration,
) -> SourceAvailability {
    let manifest = provider.manifest();
    let id = manifest.id.clone();
    let name = manifest.name.clone();
    let catalog_only = manifest.capabilities.catalog_only;

    if id == crate::registry::DEMO_PROVIDER_ID {
        return SourceAvailability {
            id,
            name,
            status: "demo_readonly".to_string(),
            reachable: false,
            latency_ms: 0,
            reason: Some(crate::registry::DEMO_READONLY_ERR.to_string()),
            enabled: false,
            catalog_only,
        };
    }

    if !manifest.working {
        let reason = manifest
            .broken_reason
            .as_deref()
            .map(|r| concise_reason(r, "该内容源暂不可用"))
            .unwrap_or_else(|| "该内容源暂不可用".to_string());
        return SourceAvailability {
            id,
            name,
            status: if catalog_only {
                "catalog_only".to_string()
            } else {
                "unavailable".to_string()
            },
            reachable: false,
            latency_ms: 0,
            reason: Some(reason),
            enabled,
            catalog_only,
        };
    }

    let started = Instant::now();
    if catalog_only {
        let (reachable, reason) = probe_catalog_only(&provider, timeout).await;
        return SourceAvailability {
            id,
            name,
            status: "catalog_only".to_string(),
            reachable,
            latency_ms: started.elapsed().as_millis() as u64,
            reason: Some(reason),
            enabled,
            catalog_only: true,
        };
    }

    let (status, reachable, reason) = probe_regular(&provider, timeout).await;
    SourceAvailability {
        id,
        name,
        status: status.to_string(),
        reachable,
        latency_ms: started.elapsed().as_millis() as u64,
        reason,
        enabled,
        catalog_only: false,
    }
}

enum CheckTarget {
    Registered {
        provider: Arc<dyn MediaProvider>,
        enabled: bool,
    },
    Missing(String),
}

pub async fn check_sources_availability(
    state: &AppState,
    options: SourceCheckOptions,
) -> Result<Vec<SourceAvailability>, String> {
    let timeout_ms = options
        .timeout_ms
        .filter(|ms| *ms > 0)
        .unwrap_or(DEFAULT_CHECK_TIMEOUT_MS);
    let timeout = Duration::from_millis(timeout_ms);
    let disabled = crate::commands::load_disabled(&state.data_dir);
    let aggregate = crate::tvbox_aggregate::load(&state.data_dir);

    let targets: Vec<CheckTarget> = match options.ids {
        Some(ids) if !ids.is_empty() => {
            let mut seen = HashSet::new();
            ids.into_iter()
                .filter(|id| !id.trim().is_empty() && seen.insert(id.clone()))
                .map(|id| match state.registry.get(&id) {
                    Some(provider) => {
                        let enabled = crate::source_catalog::provider_enabled(
                            provider.manifest(),
                            &disabled,
                            &aggregate,
                        );
                        CheckTarget::Registered { provider, enabled }
                    }
                    None => CheckTarget::Missing(id),
                })
                .collect()
        }
        _ => state
            .registry
            .manifests()
            .into_iter()
            .filter(|m| m.id != crate::tvbox_aggregate::AGGREGATE_ID && m.kind != "declarative")
            .filter(|m| options.include_hidden || !(m.hidden && m.kind != "tvbox"))
            .filter_map(|m| {
                let provider = state.registry.get(&m.id)?;
                let enabled = crate::source_catalog::provider_enabled(&m, &disabled, &aggregate);
                Some(CheckTarget::Registered { provider, enabled })
            })
            .collect(),
    };

    let semaphore = Arc::new(tokio::sync::Semaphore::new(DEFAULT_CHECK_CONCURRENCY));
    let mut tasks = tokio::task::JoinSet::new();
    for (index, target) in targets.into_iter().enumerate() {
        let semaphore = semaphore.clone();
        tasks.spawn(async move {
            let result = match target {
                CheckTarget::Missing(id) => SourceAvailability {
                    id: id.clone(),
                    name: id,
                    status: "unavailable".to_string(),
                    reachable: false,
                    latency_ms: 0,
                    reason: Some("内容源不存在".to_string()),
                    enabled: false,
                    catalog_only: false,
                },
                CheckTarget::Registered { provider, enabled } => {
                    if provider.manifest().id == crate::registry::DEMO_PROVIDER_ID {
                        probe_provider(provider, enabled, timeout).await
                    } else {
                        let _permit = semaphore
                            .acquire_owned()
                            .await
                            .expect("source check semaphore closed");
                        probe_provider(provider, enabled, timeout).await
                    }
                }
            };
            (index, result)
        });
    }

    let mut ordered = Vec::new();
    while let Some(joined) = tasks.join_next().await {
        if let Ok(item) = joined {
            ordered.push(item);
        }
    }
    ordered.sort_by_key(|(index, _)| *index);
    Ok(ordered.into_iter().map(|(_, item)| item).collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{
        Capabilities, Category, LiveChannel, MediaDetail, MediaId, MediaItem, Page, PlayRequest,
        ProviderManifest, Section, StreamCandidate,
    };
    use std::sync::atomic::{AtomicUsize, Ordering};

    enum ProbeBehavior {
        OkCategories,
        OkLive,
        LoginRequired,
        NetworkFail,
        Slow(Duration),
    }

    struct ProbeTestProvider {
        manifest: ProviderManifest,
        behavior: ProbeBehavior,
        active: Option<Arc<AtomicUsize>>,
        peak: Option<Arc<AtomicUsize>>,
    }

    impl ProbeTestProvider {
        fn track_enter(&self) {
            if let (Some(active), Some(peak)) = (&self.active, &self.peak) {
                let now = active.fetch_add(1, Ordering::SeqCst) + 1;
                let mut prev = peak.load(Ordering::SeqCst);
                while now > prev {
                    match peak.compare_exchange(prev, now, Ordering::SeqCst, Ordering::SeqCst) {
                        Ok(_) => break,
                        Err(actual) => prev = actual,
                    }
                }
            }
        }

        fn track_exit(&self) {
            if let Some(active) = &self.active {
                active.fetch_sub(1, Ordering::SeqCst);
            }
        }
    }

    #[async_trait::async_trait]
    impl MediaProvider for ProbeTestProvider {
        fn manifest(&self) -> &ProviderManifest {
            &self.manifest
        }
        async fn home(&self) -> crate::model::Result<Vec<Section>> {
            Ok(Vec::new())
        }
        async fn categories(&self) -> crate::model::Result<Vec<Category>> {
            self.track_enter();
            let res = match self.behavior {
                ProbeBehavior::OkCategories => Ok(vec![Category {
                    id: "1".into(),
                    name: "Cat".into(),
                    children: Vec::new(),
                    filters: Vec::new(),
                }]),
                ProbeBehavior::LoginRequired => Err(ProviderError::unauthorized("请先登录账号")),
                ProbeBehavior::NetworkFail => Err(ProviderError::network("连接被拒绝")),
                ProbeBehavior::Slow(d) => {
                    tokio::time::sleep(d).await;
                    Ok(vec![Category {
                        id: "1".into(),
                        name: "Slow".into(),
                        children: Vec::new(),
                        filters: Vec::new(),
                    }])
                }
                ProbeBehavior::OkLive => Err(ProviderError::unsupported("live only")),
            };
            self.track_exit();
            res
        }
        async fn list(&self, _req: ListRequest) -> crate::model::Result<Page<MediaItem>> {
            match self.behavior {
                ProbeBehavior::OkCategories | ProbeBehavior::Slow(_) => Ok(Page {
                    items: vec![crate::model::MediaItem {
                        id: crate::model::MediaId::new(&self.manifest.id, "item-1"),
                        title: "Item 1".into(),
                        cover: None,
                        subtitle: None,
                        badges: Vec::new(),
                        kind: crate::model::MediaKind::Movie,
                        description: None,
                    }],
                    page: 1,
                    page_count: Some(1),
                    total: Some(1),
                }),
                ProbeBehavior::LoginRequired => Err(ProviderError::unauthorized("请先登录账号")),
                ProbeBehavior::NetworkFail => Err(ProviderError::network("连接被拒绝")),
                ProbeBehavior::OkLive => Err(ProviderError::unsupported("live only")),
            }
        }
        async fn detail(&self, _id: &MediaId) -> crate::model::Result<MediaDetail> {
            Err(ProviderError::unsupported("test"))
        }
        async fn resolve(
            &self,
            _id: &MediaId,
            _req: &PlayRequest,
        ) -> crate::model::Result<Vec<StreamCandidate>> {
            Err(ProviderError::unsupported("test"))
        }
        async fn live_channels(&self) -> crate::model::Result<Vec<LiveChannel>> {
            self.track_enter();
            let res = match self.behavior {
                ProbeBehavior::OkLive => Ok(vec![LiveChannel {
                    id: "ch1".into(),
                    name: "Live 1".into(),
                    logo: None,
                    cover: None,
                    group: None,
                    now_playing: None,
                    platform: None,
                    platform_id: None,
                    category: None,
                    category_id: None,
                    category_path: Vec::new(),
                }]),
                _ => Ok(Vec::new()),
            };
            self.track_exit();
            res
        }
    }

    fn test_manifest(id: &str, caps: Capabilities, hidden: bool) -> ProviderManifest {
        ProviderManifest {
            id: id.to_string(),
            name: format!("Name {id}"),
            version: "1.0".into(),
            kind: "js".into(),
            source_type: None,
            description: None,
            icon: None,
            id_prefixes: Vec::new(),
            capabilities: caps,
            cover_headers: Vec::new(),
            config: Vec::new(),
            api_version: 1,
            theme_color: None,
            working: true,
            broken_reason: None,
            enabled: None,
            hidden,
        }
    }

    #[tokio::test]
    async fn check_sources_availability_covers_statuses_timeout_and_concurrency_cap() {
        let dir = std::env::temp_dir().join(format!(
            "sourin-check-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        for (file, body) in [
            ("github-discovery.json", serde_json::json!({"automatic": false})),
            ("tvbox-update-schedule.json", serde_json::json!({"enabled": false, "intervalSecs": 86400})),
        ] {
            std::fs::write(dir.join(file), serde_json::to_vec(&body).unwrap()).unwrap();
        }
        let state = AppState::bootstrap(dir.clone()).await.unwrap();

        state.registry.register(Arc::new(ProbeTestProvider {
            manifest: test_manifest("demo", Capabilities { vod: true, ..Default::default() }, false),
            behavior: ProbeBehavior::OkCategories,
            active: None,
            peak: None,
        }));
        state.registry.register(Arc::new(ProbeTestProvider {
            manifest: test_manifest("vod-ok", Capabilities { vod: true, ..Default::default() }, false),
            behavior: ProbeBehavior::OkCategories,
            active: None,
            peak: None,
        }));
        state.registry.register(Arc::new(ProbeTestProvider {
            manifest: test_manifest("live-ok", Capabilities { live: true, ..Default::default() }, false),
            behavior: ProbeBehavior::OkLive,
            active: None,
            peak: None,
        }));
        state.registry.register(Arc::new(ProbeTestProvider {
            manifest: test_manifest("auth-need", Capabilities { vod: true, login_required: true, ..Default::default() }, false),
            behavior: ProbeBehavior::LoginRequired,
            active: None,
            peak: None,
        }));
        state.registry.register(Arc::new(ProbeTestProvider {
            manifest: test_manifest("net-bad", Capabilities { vod: true, ..Default::default() }, false),
            behavior: ProbeBehavior::NetworkFail,
            active: None,
            peak: None,
        }));
        state.registry.register(Arc::new(ProbeTestProvider {
            manifest: test_manifest("timeout-src", Capabilities { vod: true, ..Default::default() }, false),
            behavior: ProbeBehavior::Slow(Duration::from_millis(1500)),
            active: None,
            peak: None,
        }));
        state.registry.register(Arc::new(ProbeTestProvider {
            manifest: test_manifest("cat-ok", Capabilities { vod: true, catalog_only: true, ..Default::default() }, false),
            behavior: ProbeBehavior::OkCategories,
            active: None,
            peak: None,
        }));
        state.registry.register(Arc::new(ProbeTestProvider {
            manifest: test_manifest("cat-bad", Capabilities { vod: true, catalog_only: true, ..Default::default() }, false),
            behavior: ProbeBehavior::NetworkFail,
            active: None,
            peak: None,
        }));

        let started = Instant::now();
        let results = check_sources_availability(
            &state,
            SourceCheckOptions {
                ids: Some(vec![
                    "demo".into(),
                    "vod-ok".into(),
                    "live-ok".into(),
                    "auth-need".into(),
                    "net-bad".into(),
                    "timeout-src".into(),
                    "cat-ok".into(),
                    "cat-bad".into(),
                ]),
                include_hidden: false,
                timeout_ms: Some(150),
            },
        )
        .await
        .unwrap();
        assert!(
            started.elapsed() < Duration::from_millis(700),
            "单源超时不得阻塞整体检测"
        );
        assert_eq!(results.len(), 8);
        assert_eq!(results[0].id, "demo");
        assert_eq!(results[0].status, "demo_readonly");
        assert!(!results[0].reachable);
        assert!(!results[0].enabled);
        assert_eq!(results[0].latency_ms, 0);

        assert_eq!(results[1].status, "available");
        assert!(results[1].reachable);
        assert_eq!(results[2].status, "available");
        assert!(results[2].reachable);
        assert_eq!(results[3].status, "login_required");
        assert!(!results[3].reachable);
        assert_eq!(results[4].status, "unavailable");
        assert!(!results[4].reachable);
        assert_eq!(results[5].status, "unavailable");
        assert_eq!(results[5].reason.as_deref(), Some("请求超时"));
        assert_eq!(results[6].status, "catalog_only");
        assert!(results[6].reachable);
        assert!(results[6].catalog_only);
        assert_eq!(results[6].reason.as_deref(), Some(CATALOG_ONLY_OK_REASON));
        assert_eq!(results[7].status, "catalog_only");
        assert!(!results[7].reachable);
        assert!(results[7].catalog_only);

        // 验证并发度上限 <= 6 且真实并发 >= 2
        let active = Arc::new(AtomicUsize::new(0));
        let peak = Arc::new(AtomicUsize::new(0));
        let mut batch_ids = Vec::new();
        for i in 0..10 {
            let id = format!("pool-{i}");
            state.registry.register(Arc::new(ProbeTestProvider {
                manifest: test_manifest(&id, Capabilities { vod: true, ..Default::default() }, false),
                behavior: ProbeBehavior::Slow(Duration::from_millis(60)),
                active: Some(active.clone()),
                peak: Some(peak.clone()),
            }));
            batch_ids.push(id);
        }
        let pool_res = check_sources_availability(
            &state,
            SourceCheckOptions {
                ids: Some(batch_ids),
                include_hidden: false,
                timeout_ms: Some(1000),
            },
        )
        .await
        .unwrap();
        assert_eq!(pool_res.len(), 10);
        assert!(pool_res.iter().all(|r| r.status == "available" && r.reachable));
        let observed_peak = peak.load(Ordering::SeqCst);
        assert!(
            observed_peak >= 2 && observed_peak <= DEFAULT_CHECK_CONCURRENCY,
            "并发检测峰值应在 2..={DEFAULT_CHECK_CONCURRENCY}，实际 {observed_peak}"
        );

        drop(state);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn static_categories_with_dead_list_are_marked_unavailable() {
        struct StaticCatDeadList(ProviderManifest);
        #[async_trait::async_trait]
        impl MediaProvider for StaticCatDeadList {
            fn manifest(&self) -> &ProviderManifest { &self.0 }
            async fn home(&self) -> crate::model::Result<Vec<Section>> { Ok(Vec::new()) }
            async fn categories(&self) -> crate::model::Result<Vec<Category>> {
                Ok(vec![Category {
                    id: "1".into(),
                    name: "静态分类".into(),
                    children: Vec::new(),
                    filters: Vec::new(),
                }])
            }
            async fn list(&self, _req: ListRequest) -> crate::model::Result<Page<MediaItem>> {
                Err(ProviderError::network("上游域名已失效"))
            }
            async fn detail(&self, _id: &MediaId) -> crate::model::Result<MediaDetail> {
                Err(ProviderError::unsupported("test"))
            }
            async fn resolve(&self, _id: &MediaId, _req: &PlayRequest) -> crate::model::Result<Vec<StreamCandidate>> {
                Err(ProviderError::unsupported("test"))
            }
        }

        let dir = std::env::temp_dir().join(format!(
            "sourin-check-static-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        for (file, body) in [
            ("github-discovery.json", serde_json::json!({"automatic": false})),
            ("tvbox-update-schedule.json", serde_json::json!({"enabled": false, "intervalSecs": 86400})),
        ] {
            std::fs::write(dir.join(file), serde_json::to_vec(&body).unwrap()).unwrap();
        }
        let state = AppState::bootstrap(dir.clone()).await.unwrap();
        state.registry.register(Arc::new(StaticCatDeadList(test_manifest(
            "static-dead",
            Capabilities { vod: true, ..Default::default() },
            false,
        ))));
        let res = check_sources_availability(
            &state,
            SourceCheckOptions {
                ids: Some(vec!["static-dead".into()]),
                include_hidden: false,
                timeout_ms: Some(500),
            },
        )
        .await
        .unwrap();
        assert_eq!(res.len(), 1);
        assert_eq!(res[0].status, "unavailable");
        assert!(!res[0].reachable);
        drop(state);
        let _ = std::fs::remove_dir_all(dir);
    }
}

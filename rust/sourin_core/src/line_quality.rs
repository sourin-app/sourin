use crate::model::{Episode, MediaId};
use crate::registry::Registry;
use crate::state::AppState;
use crate::streamproxy::StreamProxy;
use std::{collections::HashMap, sync::Arc, time::Duration};
use tokio::task::JoinSet;
use tokio::time::{timeout_at, Instant};

pub(crate) const CONCURRENCY: usize = 12;
const BATCH_TIMEOUT: Duration = Duration::from_secs(12);
const ITEM_TIMEOUT: Duration = Duration::from_secs(8);

#[derive(serde::Serialize)]
pub(crate) struct Quality {
    height: u32,
    declared: bool,
    latency_ms: u64,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    failed: bool,
}

pub(crate) async fn probe(
    state: &AppState,
    id: MediaId,
    lines: HashMap<String, String>,
) -> HashMap<String, Quality> {
    let deadline = Instant::now() + BATCH_TIMEOUT;
    // Only probe episodes returned by this core. A cache miss must not trigger share expansion.
    let episodes = crate::playback::cached_probe_episodes(state, &id, &lines);
    run(state.registry.clone(), state.stream_proxy.clone(), id, episodes, deadline).await
}

async fn run(
    registry: Arc<Registry>,
    proxy: Arc<StreamProxy>,
    id: MediaId,
    episodes: Vec<Episode>,
    deadline: Instant,
) -> HashMap<String, Quality> {
    run_with_item_timeout(registry, proxy, id, episodes, ITEM_TIMEOUT, deadline).await
}

async fn run_with_item_timeout(
    registry: Arc<Registry>,
    proxy: Arc<StreamProxy>,
    id: MediaId,
    episodes: Vec<Episode>,
    item_timeout: Duration,
    deadline: Instant,
) -> HashMap<String, Quality> {
    let mut result = HashMap::new();
    let Some(provider) = registry.get_enabled(&id.provider) else { return result; };
    let mut queue = episodes.into_iter();
    let mut active = JoinSet::new();
    while Instant::now() < deadline {
        while active.len() < CONCURRENCY {
            let Some(episode) = queue.next() else { break; };
            let proxy = proxy.clone();
            let provider = provider.clone();
            let registry = registry.clone();
            let id = id.clone();
            active.spawn(async move {
                let _permit = proxy.resolution_slots.acquire().await.ok()?;
                let start = Instant::now();
                if start >= deadline || !Arc::ptr_eq(&provider, &registry.get_enabled(&id.provider)?) {
                    return None;
                }
                let flag = episode.flag.trim().to_owned();
                let probed = tokio::time::timeout(item_timeout, async {
                    match provider.probe_candidate_outcome(&id, &episode).await {
                        crate::provider::ProbeCandidateOutcome::Candidate(candidate) => {
                            Some(
                                crate::media_resolution::probe_outcome_for_provider(
                                    &proxy,
                                    Some(&id.provider),
                                    &candidate,
                                )
                                .await,
                            )
                        }
                        crate::provider::ProbeCandidateOutcome::Failed => {
                            Some(crate::media_resolution::ProbeOutcome::Failed)
                        }
                        crate::provider::ProbeCandidateOutcome::Unsupported => None,
                    }
                })
                .await;
                let latency_ms = start.elapsed().as_millis() as u64;
                match probed {
                    Ok(Some(crate::media_resolution::ProbeOutcome::Resolved { height, declared })) => Some((
                        flag,
                        Quality { height, declared, latency_ms, failed: false },
                    )),
                    Ok(Some(crate::media_resolution::ProbeOutcome::Failed)) => Some((
                        flag,
                        Quality { height: 0, declared: false, latency_ms, failed: true },
                    )),
                    Ok(Some(crate::media_resolution::ProbeOutcome::Unknown)) | Ok(None) | Err(_) => None,
                }
            });
        }
        match timeout_at(deadline, active.join_next()).await {
            Ok(Some(Ok(Some((flag, quality))))) => { result.insert(flag, quality); }
            Ok(Some(_)) => continue,
            _ => break,
        }
    }
    if !registry.get_enabled(&id.provider).is_some_and(|p| Arc::ptr_eq(&provider, &p)) {
        result.clear();
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::proxy::{ProxyConfig, ProxyMode, ProxyScope, ProxyStore, GLOBAL_PROXY};
    use crate::tvbox::TvboxAppleCmsProvider;
    use axum::{extract::Request, Router};
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[tokio::test]
    async fn bounded_batch_preserves_early_results_and_ignores_web_pages_and_disabled_sources() {
        let hits = Arc::new(AtomicUsize::new(0));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let requests = hits.clone();
        let router = Router::new().fallback(move |req: Request| {
            let requests = requests.clone();
            async move {
                requests.fetch_add(1, Ordering::Relaxed);
                if req.uri().path() != "/ok.m3u8" {
                    std::future::pending::<()>().await;
                }
                "#EXTM3U\n#EXT-X-STREAM-INF:RESOLUTION=1920x1080,BANDWIDTH=800\na.m3u8\n"
            }
        });
        tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        let store = Arc::new(ProxyStore::new());
        store.set(GLOBAL_PROXY, ProxyConfig {
            mode: ProxyMode::Custom, scope: ProxyScope::All,
            url: Some(format!("http://{address}")), ..Default::default()
        }).unwrap();
        let proxy = Arc::new(StreamProxy::with_proxy_store(store));
        let registry = Arc::new(Registry::new());
        registry.register(Arc::new(TvboxAppleCmsProvider::new("cms", "cms", "http://cms.invalid", vec![]).unwrap()));
        let id = MediaId::new("cms", "123");
        let mut names = vec!["page.html".to_string(), "ok.m3u8".to_string()];
        for i in 0..=CONCURRENCY {
            names.push(format!("slow-{i}.mp4"));
        }
        let episodes: Vec<_> = names
            .into_iter().map(|name| Episode {
                id: format!("http://media.invalid/{name}"), flag: name, title: "1".into(),
                player_id: None, order: 1,
            }).collect();
        let result = run(registry.clone(), proxy.clone(), id.clone(), episodes.clone(), Instant::now() + Duration::from_secs(1)).await;
        assert_eq!(result.len(), 1);
        assert_eq!(result["ok.m3u8"].height, 1080);
        assert!(result["ok.m3u8"].declared);
        assert!(!result["ok.m3u8"].failed);
        assert_eq!(hits.load(Ordering::Relaxed), CONCURRENCY + 1);
        registry.set_enabled("cms", false);
        let disabled = run(registry, proxy, id, episodes, Instant::now() + Duration::from_secs(1)).await;
        assert!(disabled.is_empty());
        assert_eq!(hits.load(Ordering::Relaxed), CONCURRENCY + 1);
    }

    #[tokio::test]
    async fn distinguishes_resolved_failed_and_unprobed_lines() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let router = Router::new().fallback(|req: Request| async move {
            match req.uri().path() {
                "/4k.m3u8" => axum::response::Response::builder()
                    .status(200)
                    .body(axum::body::Body::from(
                        "#EXTM3U\n#EXT-X-SESSION-KEY:METHOD=AES-128,URI=\"k\"\n#EXT-X-STREAM-INF:RESOLUTION=3840x1600,BANDWIDTH=8000000\nchild.m3u8\n",
                    ))
                    .unwrap(),
                "/dead.m3u8" => axum::response::Response::builder()
                    .status(404)
                    .body(axum::body::Body::empty())
                    .unwrap(),
                _ => {
                    std::future::pending::<()>().await;
                    unreachable!()
                }
            }
        });
        tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        let store = Arc::new(ProxyStore::new());
        store.set(GLOBAL_PROXY, ProxyConfig {
            mode: ProxyMode::Custom, scope: ProxyScope::All,
            url: Some(format!("http://{address}")), ..Default::default()
        }).unwrap();
        let proxy = Arc::new(StreamProxy::with_proxy_store(store));
        let registry = Arc::new(Registry::new());
        registry.register(Arc::new(TvboxAppleCmsProvider::new("cms", "cms", "http://cms.invalid", vec![]).unwrap()));
        let id = MediaId::new("cms", "456");
        let episodes: Vec<_> = ["4k.m3u8", "dead.m3u8", "slow.m3u8"]
            .into_iter().map(|name| Episode {
                id: format!("http://media.invalid/{name}"), flag: name.into(), title: "1".into(),
                player_id: None, order: 1,
            }).collect();
        let result = run(registry, proxy, id, episodes, Instant::now() + Duration::from_millis(500)).await;
        assert_eq!(result["4k.m3u8"].height, 2160);
        assert!(result["4k.m3u8"].declared);
        assert!(!result["4k.m3u8"].failed);
        assert_eq!(result["dead.m3u8"].height, 0);
        assert!(result["dead.m3u8"].failed);
        assert!(!result.contains_key("slow.m3u8"));
        // Verify JSON serialization omits `failed` when false and includes it when true.
        let ok_json = serde_json::to_value(&result["4k.m3u8"]).unwrap();
        assert!(ok_json.get("failed").is_none());
        let fail_json = serde_json::to_value(&result["dead.m3u8"]).unwrap();
        assert_eq!(fail_json["failed"], serde_json::json!(true));
        assert_eq!(fail_json["height"], serde_json::json!(0));
    }

    #[tokio::test]
    async fn item_timeout_is_treated_as_unknown_not_failed() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let router = Router::new().fallback(|req: Request| async move {
            match req.uri().path() {
                "/ok.m3u8" => axum::response::Response::builder()
                    .status(200)
                    .body(axum::body::Body::from(
                        "#EXTM3U\n#EXT-X-STREAM-INF:RESOLUTION=1920x1080,BANDWIDTH=1000\na.m3u8\n",
                    ))
                    .unwrap(),
                "/dead.m3u8" => axum::response::Response::builder()
                    .status(404)
                    .body(axum::body::Body::empty())
                    .unwrap(),
                _ => {
                    std::future::pending::<()>().await;
                    unreachable!()
                }
            }
        });
        tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        let store = Arc::new(ProxyStore::new());
        store.set(GLOBAL_PROXY, ProxyConfig {
            mode: ProxyMode::Custom, scope: ProxyScope::All,
            url: Some(format!("http://{address}")), ..Default::default()
        }).unwrap();
        let proxy = Arc::new(StreamProxy::with_proxy_store(store));
        let registry = Arc::new(Registry::new());
        registry.register(Arc::new(TvboxAppleCmsProvider::new("cms", "cms", "http://cms.invalid", vec![]).unwrap()));
        let id = MediaId::new("cms", "789");
        let episodes: Vec<_> = ["ok.m3u8", "dead.m3u8", "slow.m3u8"]
            .into_iter().map(|name| Episode {
                id: format!("http://media.invalid/{name}"), flag: name.into(), title: "1".into(),
                player_id: None, order: 1,
            }).collect();
        let result = run_with_item_timeout(
            registry,
            proxy,
            id,
            episodes,
            Duration::from_millis(120),
            Instant::now() + Duration::from_secs(2),
        ).await;
        assert_eq!(result["ok.m3u8"].height, 1080);
        assert!(!result["ok.m3u8"].failed);
        assert!(result["dead.m3u8"].failed);
        assert!(!result.contains_key("slow.m3u8"));
    }

    #[test]
    fn default_probe_timeouts_allow_slow_4k_handshakes() {
        assert_eq!(ITEM_TIMEOUT, Duration::from_secs(8));
        assert_eq!(BATCH_TIMEOUT, Duration::from_secs(12));
    }
}

//! Owning disk-cache tests. All bytes/data roots and HTTP requests are synthetic.
use super::playback_disk_cache::{CacheIdentity, DiskCache, BLOCK_BYTES};
use super::*;
use serde_json::json;
use std::path::PathBuf;

struct Sandbox(PathBuf);
impl Sandbox {
    fn new() -> Self {
        let parent = std::env::var_os("SOURIN_FEEDBACK_CACHE_TEST_ROOT")
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        let root = parent.join(format!(
            "feedback-cache-{}-{}",
            std::process::id(),
            new_token()
        ));
        std::fs::create_dir_all(&root).unwrap();
        Self(root)
    }
}
impl Drop for Sandbox {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}
fn identity() -> CacheIdentity {
    CacheIdentity {
        source_id: "fixture-source".into(),
        content_id: "content-1".into(),
        episode_id: "episode-1".into(),
        line_id: "line-a".into(),
        variant_id: "video-720".into(),
    }
}

fn all_blob_files(root: &Sandbox) -> Vec<PathBuf> {
    fn walk(dir: &std::path::Path, out: &mut Vec<PathBuf>) {
        if let Ok(entries) = std::fs::read_dir(dir) {
            for entry in entries.flatten() {
                let path = entry.path();
                if path.is_dir() {
                    walk(&path, out);
                } else if path.extension().is_some_and(|ext| ext == "blob") {
                    out.push(path);
                }
            }
        }
    }
    let mut out = Vec::new();
    walk(&root.0.join("playback-cache-v1/blocks"), &mut out);
    out.sort();
    out
}

#[tokio::test]
async fn webdav_transfer_progress_tracks_cache_and_passthrough_without_crossing_sessions() {
    let root = Sandbox::new();
    let proxy = Arc::new(StreamProxy::new());
    let registry = crate::registry::Registry::new();
    registry.register(Arc::new(crate::csp::provider::CspProvider::new(
        "webdav-progress", "Fixture", "csp_WebDAV", r#"{"server":"http://fixture.invalid"}"#,
        vec![], true, true,
    ).unwrap()));
    let release = Arc::new(tokio::sync::Notify::new());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let router = Router::new().route("/{mode}", get({
        let release = release.clone();
        move |axum::extract::Path(mode): axum::extract::Path<String>| {
            let release = release.clone();
            async move {
                if mode == "error" { return StatusCode::INTERNAL_SERVER_ERROR.into_response(); }
                let (tx, rx) = mpsc::channel(2);
                tokio::spawn(async move {
                    if tx.send(Ok(Bytes::from_static(b"mp4!"))).await.is_err() { return; }
                    release.notified().await;
                    let _ = tx.send(Ok(Bytes::from_static(b"data"))).await;
                });
                let mut response = Response::builder().status(StatusCode::PARTIAL_CONTENT)
                    .header(header::CONTENT_TYPE, "video/mp4")
                    .header(header::CONTENT_RANGE, "bytes 0-7/8")
                    .header(header::CONTENT_LENGTH, "8");
                if mode == "cached" { response = response.header(header::ETAG, "\"strong\""); }
                else { response = response.header(header::CACHE_CONTROL, "no-store"); }
                response.body(Body::from_stream(ChannelStream { rx })).unwrap()
            }
        }
    }));
    let origin = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    let client = reqwest::Client::builder().no_proxy().timeout(std::time::Duration::from_secs(5)).build().unwrap();
    let mut previous = None;
    for mode in ["cached", "passthrough", "error"] {
        let id = CacheIdentity { source_id: "webdav-progress".into(), episode_id: mode.into(), ..identity() };
        let registered = proxy.playback_cache_command(&root.0, &registry, "register", json!({
            "identity":id,"url":format!("{base}/{mode}"),"kind":"range_file","headers":{},
            "is_live":false,"drm":false,
        })).await.unwrap();
        let handle = registered["progress_handle"].as_str().unwrap();
        let args = json!({"handle":handle});
        let initial = proxy.playback_cache_command(&root.0, &registry, "progress", args.clone()).await.unwrap();
        assert_eq!(initial["bytes"], 0);
        assert!(initial["idle_ms"].is_null());
        let mut response = client.get(handle).header(header::RANGE, "bytes=0-7").send().await.unwrap();
        if mode == "error" {
            assert_eq!(response.status(), StatusCode::INTERNAL_SERVER_ERROR);
            response.bytes().await.unwrap();
            let unchanged = proxy.playback_cache_command(&root.0, &registry, "progress", args).await.unwrap();
            assert_eq!(unchanged["bytes"], 0);
            assert!(unchanged["idle_ms"].is_null());
            continue;
        }
        assert_eq!(response.chunk().await.unwrap().unwrap().as_ref(), b"mp4!");
        let partial = proxy.playback_cache_command(&root.0, &registry, "progress", args.clone()).await.unwrap();
        assert_eq!(partial["bytes"], 4);
        assert!(partial["idle_ms"].is_u64());
        let repeated = proxy.playback_cache_command(&root.0, &registry, "progress", args.clone()).await.unwrap();
        assert_eq!(repeated["bytes"], 4);
        if let Some(old) = &previous {
            let old = proxy.playback_cache_command(&root.0, &registry, "progress", json!({"handle":old})).await.unwrap();
            assert_eq!(old["bytes"], 8);
        }
        release.notify_one();
        assert_eq!(response.bytes().await.unwrap().as_ref(), b"data");
        assert_eq!(proxy.playback_cache_command(&root.0, &registry, "progress", args).await.unwrap()["bytes"], 8);
        previous = Some(handle.to_string());
    }
    let old = previous.unwrap();
    let ordinary = proxy.register(&format!("{base}/passthrough"), vec![]);
    for handle in [&ordinary, &old.replace("127.0.0.1", "localhost"),
        &format!("{old}?extra=1"), &format!("{base}/cached")] {
        assert_eq!(proxy.playback_cache_command(&root.0, &registry, "progress", json!({"handle":handle}))
            .await.unwrap(), json!({"available":false}));
    }
    let token = old.trim_end_matches('/').rsplit('/').next().unwrap();
    let entry = proxy.table.lock().unwrap().remove(token).unwrap();
    proxy.hdr_table.lock().unwrap().remove(&entry.hdr_token);
    assert_eq!(proxy.playback_cache_command(&root.0, &registry, "progress", json!({"handle":old}))
        .await.unwrap(), json!({"available":false}));
    stop(proxy).await;
    origin.abort();
    let _ = origin.await;
}
fn resource(
    cache: &Arc<DiskCache>,
    content: &str,
    url: &str,
    etag: &str,
    bytes: u64,
) -> playback_disk_cache::Resource {
    cache
        .prepare_resource(
            content,
            url,
            &[],
            "range",
            "video/mp4",
            bytes,
            etag,
            true,
            None,
            None,
        )
        .unwrap()
}

#[test]
fn feedback_cache_complete_blocks_survive_reopen_but_partial_files_do_not() {
    let root = Sandbox::new();
    let cache = DiskCache::open(&root.0).unwrap();
    let content = cache
        .register_content(&identity(), "Fixture title", "Episode 1")
        .unwrap();
    let media = resource(
        &cache,
        &content,
        "https://media.invalid/movie.mp4?sign=one",
        "\"v1\"",
        8,
    );
    assert!(cache.store_block(&media, 0, b"abcd").unwrap());
    assert!(cache.store_block(&media, 4, b"efgh").unwrap());
    cache.finish_resource(&media).unwrap();
    let part = root
        .0
        .join("playback-cache-v1/blocks")
        .join(format!("{}.part", "a".repeat(64)));
    std::fs::write(&part, b"not committed").unwrap();
    drop(cache);
    let again = DiskCache::open(&root.0).unwrap();
    let same = again
        .lookup(&content, "https://media.invalid/movie.mp4?sign=one", &[])
        .unwrap()
        .unwrap();
    assert_eq!(
        again.read_block(&same, 0).unwrap().unwrap().bytes.as_ref(),
        b"abcd"
    );
    assert_eq!(
        again.read_block(&same, 4).unwrap().unwrap().bytes.as_ref(),
        b"efgh"
    );
    assert!(
        !part.exists(),
        "interrupted part is never promoted to a hit"
    );
    assert_eq!(again.snapshot().unwrap()["used_bytes"], 8);
}

// Use real committed blocks and a released SQLite connection: only reopen/recover
// may invalidate completeness. Reading a corrupt block first tests another path.
fn assert_recovered_segment_revokes_time_range(wrong_size: bool) {
    let root = Sandbox::new();
    let cache = DiskCache::open(&root.0).unwrap();
    let content = cache
        .register_content(&identity(), "Damaged fixture", "1")
        .unwrap();
    let url = "https://media.invalid/recover-segment.ts";
    let media = cache
        .prepare_resource(
            &content,
            url,
            &[],
            "segment",
            "video/mp2t",
            8,
            "",
            false,
            Some(1000),
            Some(6000),
        )
        .unwrap();
    assert!(cache.store_block(&media, 0, b"abcd").unwrap());
    assert!(cache.store_block(&media, 4, b"efgh").unwrap());
    cache.finish_resource(&media).unwrap();

    let mut intact_identity = identity();
    intact_identity.episode_id = "intact-control".into();
    let intact_content = cache
        .register_content(&intact_identity, "Intact fixture", "2")
        .unwrap();
    let intact_url = "https://media.invalid/intact-segment.ts";
    let intact = cache
        .prepare_resource(
            &intact_content,
            intact_url,
            &[],
            "segment",
            "video/mp2t",
            4,
            "",
            false,
            Some(6000),
            Some(11000),
        )
        .unwrap();
    assert!(cache.store_block(&intact, 0, b"keep").unwrap());
    cache.finish_resource(&intact).unwrap();

    let before = cache.snapshot().unwrap();
    assert_eq!(before["used_bytes"], 12);
    let entries = before["entries"].as_array().unwrap();
    assert_eq!(entries.len(), 2);
    let damaged = entries
        .iter()
        .find(|e| e["content_key"].as_str() == Some(content.as_str()))
        .unwrap();
    assert_eq!(damaged["blocks"], 2);
    let ranges = damaged["ranges"].as_array().unwrap();
    assert_eq!(ranges.len(), 2);
    for range in ranges {
        assert_eq!(range["start_ms"], 1000);
        assert_eq!(range["end_ms"], 6000);
    }
    assert!(cache.lookup(&content, url, &[]).unwrap().unwrap().complete);
    assert!(
        cache
            .lookup(&intact_content, intact_url, &[])
            .unwrap()
            .unwrap()
            .complete
    );

    let blobs: Vec<_> = all_blob_files(&root)
        .into_iter()
        .filter(|path| std::fs::read(path).unwrap() == b"abcd")
        .collect();
    assert_eq!(
        blobs.len(),
        1,
        "the fault must target exactly one committed block"
    );
    let target = &blobs[0];
    drop(cache);
    if wrong_size {
        std::fs::write(target, b"x").unwrap();
        assert_eq!(std::fs::metadata(target).unwrap().len(), 1);
    } else {
        std::fs::remove_file(target).unwrap();
        assert!(!target.exists());
    }

    let again = DiskCache::open(&root.0).unwrap();
    // Observe stats before any read-triggered corruption repair can mask recovery.
    let after = again.snapshot().unwrap();
    assert_eq!(after["used_bytes"], 8);
    assert!(
        !target.exists(),
        "recovery discards the invalid committed blob"
    );
    let entries = after["entries"].as_array().unwrap();
    assert_eq!(
        entries.len(),
        2,
        "valid remaining bytes are not globally cleared"
    );
    let control = entries
        .iter()
        .find(|e| e["content_key"].as_str() == Some(intact_content.as_str()))
        .unwrap();
    assert_eq!(control["blocks"], 1);
    assert_eq!(control["bytes"], 4);
    assert_eq!(control["ranges"].as_array().unwrap().len(), 1);
    assert_eq!(control["ranges"][0]["start_ms"], 6000);
    assert_eq!(control["ranges"][0]["end_ms"], 11000);
    let intact_reopened = again
        .lookup(&intact_content, intact_url, &[])
        .unwrap()
        .unwrap();
    assert!(
        intact_reopened.complete,
        "unaffected complete segments remain complete"
    );
    assert_eq!(
        again
            .read_block(&intact_reopened, 0)
            .unwrap()
            .unwrap()
            .bytes
            .as_ref(),
        b"keep"
    );

    let damaged = entries
        .iter()
        .find(|e| e["content_key"].as_str() == Some(content.as_str()))
        .unwrap();
    assert_eq!(damaged["blocks"], 1);
    assert_eq!(damaged["bytes"], 4);
    let ranges = damaged["ranges"].as_array().unwrap();
    assert_eq!(ranges.len(), 1);
    let remaining = &ranges[0];
    assert_eq!(remaining["kind"], "segment");
    assert_eq!(remaining["start_bytes"], 4);
    assert_eq!(remaining["end_bytes_exclusive"], 8);
    assert_eq!(remaining["total_bytes"], 8);
    assert!(
        remaining.get("start_ms").unwrap().is_null(),
        "recovery must revoke a damaged segment's complete time span: {remaining}"
    );
    assert!(
        remaining.get("end_ms").unwrap().is_null(),
        "remaining bytes must not advertise the complete segment end: {remaining}"
    );
    assert!(
        again.lookup(&content, url, &[]).unwrap().is_none(),
        "a weak HLS segment missing bytes is not a complete offline lookup"
    );
    assert_eq!(
        again.read_block(&media, 4).unwrap().unwrap().bytes.as_ref(),
        b"efgh"
    );
    assert!(again.read_block(&media, 0).unwrap().is_none());
}

#[test]
fn feedback_cache_recover_missing_segment_block_revokes_complete_time_range() {
    assert_recovered_segment_revokes_time_range(false);
}

#[test]
fn feedback_cache_recover_wrong_size_segment_block_revokes_complete_time_range() {
    assert_recovered_segment_revokes_time_range(true);
}

#[test]
fn feedback_cache_fifo_is_admission_order_reads_do_not_refresh_and_pins_win() {
    let root = Sandbox::new();
    let cache = DiskCache::open(&root.0).unwrap();
    cache
        .configure(true, playback_disk_cache::METADATA_RESERVE_BYTES + 8)
        .unwrap();
    let key = cache.register_content(&identity(), "Fixture", "1").unwrap();
    let media = resource(&cache, &key, "https://media.invalid/file", "\"v\"", 16);
    assert!(cache.store_block(&media, 0, b"aaaa").unwrap());
    assert!(cache.store_block(&media, 4, b"bbbb").unwrap());
    let pin = cache.read_block(&media, 0).unwrap().unwrap();
    assert!(cache.store_block(&media, 8, b"cccc").unwrap());
    assert!(
        cache.read_block(&media, 4).unwrap().is_none(),
        "oldest unpinned block is evicted, not active read"
    );
    assert_eq!(pin.bytes.as_ref(), b"aaaa");
    drop(pin);
    assert!(cache.store_block(&media, 12, b"dddd").unwrap());
    assert!(
        cache.read_block(&media, 0).unwrap().is_none(),
        "a read did not move original admission sequence"
    );
    let pin_c = cache.read_block(&media, 8).unwrap().unwrap();
    let pin_d = cache.read_block(&media, 12).unwrap().unwrap();
    assert!(
        cache.reserve(1).unwrap().is_none(),
        "full pinned data stops admission rather than forcing a delete"
    );
    let state = cache.snapshot().unwrap();
    assert_eq!(state["used_bytes"], 8);
    assert_eq!(state["reserved_bytes"], 0);
    assert_eq!(state["prefetch_paused"], true);
    drop((pin_c, pin_d));
}

#[test]
fn feedback_cache_full_url_and_headers_are_not_merged_before_live_validator_admission() {
    let root = Sandbox::new();
    let cache = DiskCache::open(&root.0).unwrap();
    let key = cache.register_content(&identity(), "Fixture", "1").unwrap();
    let first = resource(
        &cache,
        &key,
        "https://media.invalid/movie?sig=one",
        "\"v1\"",
        4,
    );
    cache.store_block(&first, 0, b"aaaa").unwrap();
    cache.finish_resource(&first).unwrap();
    assert!(cache
        .lookup(&key, "https://media.invalid/movie?sig=two", &[])
        .unwrap()
        .is_none());
    let verified = resource(
        &cache,
        &key,
        "https://media.invalid/movie?sig=two",
        "\"v1\"",
        4,
    );
    assert_ne!(
        first.resource_key, verified.resource_key,
        "a changed signed URL is a separately verified representation"
    );
    assert!(
        cache
            .lookup(&key, "https://media.invalid/movie?sig=two", &[])
            .unwrap()
            .is_none(),
        "headers alone never publish a cache alias"
    );
    assert!(cache.store_block(&verified, 0, b"bbbb").unwrap());
    cache.finish_resource(&verified).unwrap();
    assert_eq!(
        cache
            .lookup(&key, "https://media.invalid/movie?sig=two", &[])
            .unwrap()
            .unwrap()
            .resource_key,
        verified.resource_key
    );
    let changed = resource(
        &cache,
        &key,
        "https://media.invalid/movie?sig=three",
        "\"v2\"",
        4,
    );
    assert_ne!(first.resource_key, changed.resource_key);
    assert!(cache.read_block(&changed, 0).unwrap().is_none());
    let other = resource(
        &cache,
        &key,
        "https://media.invalid/other?sig=one",
        "\"v1\"",
        4,
    );
    assert_ne!(other.resource_key, first.resource_key);
    assert!(cache
        .lookup(
            &key,
            "https://media.invalid/movie?sig=one",
            &[("Authorization".into(), "synthetic-only".into())]
        )
        .unwrap()
        .is_none());
    let mut different = identity();
    different.episode_id = "episode-2".into();
    assert_ne!(key, different.content_key().unwrap());
}

#[test]
fn feedback_cache_corruption_is_network_miss_not_a_successful_block() {
    let root = Sandbox::new();
    let cache = DiskCache::open(&root.0).unwrap();
    let key = cache.register_content(&identity(), "Fixture", "1").unwrap();
    let media = resource(&cache, &key, "https://media.invalid/movie", "\"v1\"", 4);
    cache.store_block(&media, 0, b"good").unwrap();
    let blob = all_blob_files(&root).into_iter().next().unwrap();
    std::fs::write(&blob, b"evil").unwrap();
    assert!(cache.read_block(&media, 0).unwrap().is_none());
    assert!(cache.snapshot().unwrap()["last_error"].is_string());
}

#[test]
fn feedback_cache_clear_keeps_active_reads_and_never_touches_downloads_or_history() {
    let root = Sandbox::new();
    let download = root.0.join("downloads");
    std::fs::create_dir(&download).unwrap();
    std::fs::write(download.join("keep.mp4"), b"user download fixture").unwrap();
    std::fs::write(root.0.join("history.fixture"), b"history fixture").unwrap();
    let cache = DiskCache::open(&root.0).unwrap();
    let key = cache.register_content(&identity(), "Fixture", "1").unwrap();
    let media = resource(&cache, &key, "https://media.invalid/file", "\"v\"", 4);
    cache.store_block(&media, 0, b"data").unwrap();
    let read = cache.read_block(&media, 0).unwrap().unwrap();
    assert_eq!(cache.clear(Some(&key)).unwrap()["skipped_pinned_blocks"], 1);
    assert_eq!(read.bytes.as_ref(), b"data");
    drop(read);
    cache.clear(None).unwrap();
    assert_eq!(cache.snapshot().unwrap()["used_bytes"], 0);
    assert_eq!(
        std::fs::read(download.join("keep.mp4")).unwrap(),
        b"user download fixture"
    );
    assert_eq!(
        std::fs::read(root.0.join("history.fixture")).unwrap(),
        b"history fixture"
    );
}

#[derive(Clone)]
struct Origin {
    hits: Arc<Mutex<Vec<String>>>,
    version: Arc<std::sync::atomic::AtomicUsize>,
}
async fn origin_reply(State(state): State<Origin>, request: axum::http::Request<Body>) -> Response {
    state.hits.lock().unwrap().push(request.uri().to_string());
    let path = request.uri().path();
    if path == "/muxed-master-two-leaves.m3u8" {
        return Response::builder()
            .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
            .body(Body::from("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900000,CODECS=\"avc1.42e01e,mp4a.40.2\"\nleaf.m3u8?selected=first\n#EXT-X-STREAM-INF:BANDWIDTH=1800000,CODECS=\"avc1.42e01e,mp4a.40.2\"\nleaf.m3u8?selected=second\n"))
            .unwrap();
    }
    if path == "/muxed-master.m3u8" {
        return Response::builder()
            .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
            .body(Body::from("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900000,CODECS=\"avc1.42e01e,mp4a.40.2\"\nleaf.m3u8?sig=selected\n"))
            .unwrap();
    }
    if path == "/leaf.m3u8" && state.version.load(std::sync::atomic::Ordering::SeqCst) == 2 {
        return Response::builder().header(header::CONTENT_TYPE,"application/vnd.apple.mpegurl").body(Body::from("#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5,\nsegment-next.ts?sign=changed\n#EXT-X-ENDLIST\n")).unwrap();
    }
    if path == "/leaf.m3u8" {
        return Response::builder().header(header::CONTENT_TYPE,"application/vnd.apple.mpegurl").body(Body::from("#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5,\nsegment.ts?sign=x%2fy+z\n#EXT-X-ENDLIST\n")).unwrap();
    }
    if path == "/live.m3u8" {
        return Response::builder()
            .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
            .body(Body::from("#EXTM3U\n#EXTINF:5,\nsegment.ts\n"))
            .unwrap();
    }
    if path == "/drm.m3u8" {
        return Response::builder()
            .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
            .body(Body::from(
                "#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"key.bin\"\n#EXTINF:5,\nsegment.ts\n#EXT-X-ENDLIST\n",
            ))
            .unwrap();
    }
    if path == "/drm-keyformat.m3u8" {
        return Response::builder()
            .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
            .body(Body::from(
                "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\",KEYFORMAT=\"com.apple.streamingkeydelivery\"\n#EXTINF:5,\nsegment.ts\n#EXT-X-ENDLIST\n",
            ))
            .unwrap();
    }
    if path == "/segment-next.ts" {
        return Response::builder()
            .header(header::CONTENT_TYPE, "video/mp2t")
            .header(header::CONTENT_LENGTH, "7")
            .body(Body::from("second!"))
            .unwrap();
    }
    if path == "/segment.ts" {
        return Response::builder()
            .header(header::CONTENT_TYPE, "video/mp2t")
            .header(header::CONTENT_LENGTH, "7")
            .body(Body::from("segment"))
            .unwrap();
    }
    let total = BLOCK_BYTES * 2;
    let version = state.version.load(std::sync::atomic::Ordering::SeqCst);
    let data = vec![if version == 1 { b'a' } else { b'b' }; total];
    let etag = if version == 1 { "\"v1\"" } else { "\"v2\"" };
    let (start, end) = request
        .headers()
        .get(header::RANGE)
        .and_then(|h| h.to_str().ok())
        .and_then(|s| s.strip_prefix("bytes="))
        .and_then(|s| s.split_once('-'))
        .map(|(a, b)| {
            (
                a.parse::<usize>().unwrap(),
                if b.is_empty() {
                    total - 1
                } else {
                    b.parse::<usize>().unwrap().min(total - 1)
                },
            )
        })
        .unwrap_or((0, total - 1));
    let declared_total = match path {
        "/unknown-total.mp4" => "*".to_string(),
        "/zero-total.mp4" => "0".to_string(),
        "/past-end.mp4" => end.to_string(),
        "/overflow-total.mp4" => "18446744073709551616".to_string(),
        "/signed-total.mp4" => format!("+{total}"),
        _ => total.to_string(),
    };
    Response::builder()
        .status(206)
        .header(
            header::CONTENT_TYPE,
            if path == "/bad.mp4" {
                "text/html"
            } else {
                "video/mp4"
            },
        )
        .header(header::ETAG, etag)
        .header(header::ACCEPT_RANGES, "bytes")
        .header(
            header::CONTENT_RANGE,
            format!("bytes {start}-{end}/{declared_total}"),
        )
        .header(header::CONTENT_LENGTH, (end - start + 1).to_string())
        .body(Body::from(data[start..=end].to_vec()))
        .unwrap()
}
async fn origin() -> (String, Origin, tokio::task::JoinHandle<()>) {
    let state = Origin {
        hits: Arc::new(Mutex::new(Vec::new())),
        version: Arc::new(std::sync::atomic::AtomicUsize::new(1)),
    };
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let app = Router::new()
        .fallback(origin_reply)
        .with_state(state.clone());
    let task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });
    (url, state, task)
}
fn http() -> reqwest::Client {
    reqwest::Client::builder()
        .no_proxy()
        .timeout(std::time::Duration::from_secs(3))
        .build()
        .unwrap()
}
async fn cached(proxy: &Arc<StreamProxy>, root: &Sandbox, url: &str, kind: &str) -> String {
    proxy.playback_cache_command(&root.0,&crate::registry::Registry::new(),"register",json!({"identity":identity(),"url":url,"kind":kind,"headers":{},"title":"Fixture","episode_title":"1","is_live":false,"drm":false})).await.unwrap()["url"].as_str().unwrap().into()
}
fn production_proxy() -> Arc<StreamProxy> {
    Arc::new(StreamProxy::with_proxy_store(Arc::new(
        crate::proxy::ProxyStore::new(),
    )))
}
async fn stop(proxy: Arc<StreamProxy>) {
    proxy.hdr_table.lock().unwrap().clear();
    proxy.playback_cache.lock().unwrap().take();
    let task = proxy.serve_task.lock().unwrap().take();
    if let Some(task) = task {
        task.abort();
        let _ = task.await;
    }
    drop(proxy);
    tokio::task::yield_now().await;
}

#[tokio::test]
async fn webdav_startup_checks_both_ranges_and_keeps_the_existing_cache_contract() {
    const SPLIT: usize = 6 * 1024 * 1024;
    const TOTAL: usize = 20 * 1024 * 1024;
    let root = Sandbox::new();
    let mut proxy = StreamProxy::with_proxy_store(Arc::new(crate::proxy::ProxyStore::new()));
    proxy.webdav_startup_enabled = true;
    let proxy = Arc::new(proxy);
    let registry = crate::registry::Registry::new();
    registry.register(Arc::new(crate::csp::provider::CspProvider::new(
        "startup-fixture", "Fixture", "csp_WebDAV", r#"{"server":"http://fixture.invalid"}"#,
        vec![], true, true,
    ).unwrap()));

    let requests = Arc::new(Mutex::new(Vec::new()));
    let release_primary = Arc::new(tokio::sync::Notify::new());
    let tail_read = Arc::new(tokio::sync::Notify::new());
    let closed = Arc::new(tokio::sync::Semaphore::new(0));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let router = Router::new().route("/{case}", get({
        let (requests, release_primary, tail_read, closed) =
            (requests.clone(), release_primary.clone(), tail_read.clone(), closed.clone());
        move |Path(case): Path<String>, headers: HeaderMap| {
            let (requests, release_primary, tail_read, closed) =
                (requests.clone(), release_primary.clone(), tail_read.clone(), closed.clone());
            async move {
                let range = headers[header::RANGE].to_str().unwrap();
                let secondary = range == format!("bytes={SPLIT}-");
                assert_eq!(headers[header::ACCEPT_ENCODING], "identity");
                assert_eq!(headers[header::AUTHORIZATION], "Basic fixture");
                if secondary { assert_eq!(headers[header::IF_RANGE], "\"original\""); }
                requests.lock().unwrap().push((case.clone(), secondary));
                if secondary && case == "limited" {
                    return (StatusCode::TOO_MANY_REQUESTS, [(header::RETRY_AFTER, "60")]).into_response();
                }
                let start = if secondary { SPLIT } else { 0 };
                let tag = if secondary && case == "changed" { "\"changed\"" } else { "\"original\"" };
                let reported_start = start + usize::from(secondary && case == "bad-range");
                let (tx, rx) = mpsc::channel(1);
                tokio::spawn(async move {
                    let sample = if case == "joined" && !secondary { 11 } else { 37 };
                    if tx.send(Ok(Bytes::from(vec![sample; 64 * 1024]))).await.is_err() { return; }
                    if case == "cancel" {
                        tx.closed().await;
                        closed.add_permits(1);
                        return;
                    }
                    if case == "joined" {
                        if secondary {
                            tail_read.notify_one();
                        } else {
                            release_primary.notified().await;
                        }
                    }
                    for offset in (start + 64 * 1024..TOTAL).step_by(64 * 1024) {
                        let sample = if case == "joined" && !secondary && offset < SPLIT { 11 } else { 37 };
                        if tx.send(Ok(Bytes::from(vec![sample; 64 * 1024]))).await.is_err() { return; }
                    }
                });
                Response::builder().status(StatusCode::PARTIAL_CONTENT)
                    .header(header::CONTENT_TYPE, "video/x-matroska")
                    .header(header::CONTENT_RANGE, format!("bytes {reported_start}-{}/{TOTAL}", TOTAL - 1))
                    .header(header::CONTENT_LENGTH, TOTAL - start)
                    .header(header::ETAG, tag)
                    .body(Body::from_stream(ChannelStream { rx })).unwrap()
            }
        }
    }));
    let origin = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    let client = reqwest::Client::builder().no_proxy()
        .timeout(std::time::Duration::from_secs(10)).build().unwrap();
    for case in ["joined", "changed", "bad-range", "limited", "cancel"] {
        let id = CacheIdentity {
            source_id: "startup-fixture".into(), episode_id: format!("0|/{case}.mkv"), ..identity()
        };
        let registered = proxy.playback_cache_command(&root.0, &registry, "register", json!({
            "identity":id,"url":format!("{base}/{case}"),"kind":"range_file",
            "headers":{"Authorization":"Basic fixture"},"is_live":false,"drm":false,
        })).await.unwrap();
        let url = registered["url"].as_str().unwrap();
        let request = || client.get(url).header(header::RANGE, "bytes=0-");
        let mut response = request().send().await.unwrap();
        if case == "limited" {
            assert_eq!(response.status(), StatusCode::TOO_MANY_REQUESTS);
            assert_eq!(response.headers()[header::RETRY_AFTER], "60");
            assert_eq!(proxy.playback_cache_command(&root.0, &registry, "progress", json!({"handle":url}))
                .await.unwrap()["bytes"], 0);
            continue;
        }
        assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
        if case == "cancel" {
            assert!(response.chunk().await.unwrap().is_some());
            drop(response);
            let permits = tokio::time::timeout(std::time::Duration::from_secs(3), closed.acquire_many(2))
                .await.expect("both upstream bodies must close").unwrap();
            permits.forget();
            continue;
        }
        let mut received = Vec::new();
        if case == "joined" {
            tokio::time::timeout(std::time::Duration::from_secs(2), tail_read.notified()).await.unwrap();
            let first = response.chunk().await.unwrap().unwrap();
            assert!(!first.is_empty() && first.iter().all(|&byte| byte == 11));
            received.extend_from_slice(&first);
            release_primary.notify_one();
        }
        received.extend_from_slice(&response.bytes().await.unwrap());
        assert_eq!(received.len(), TOTAL);
        let first = if case == "joined" { 11 } else { 37 };
        assert!(received[..SPLIT].iter().all(|&byte| byte == first));
        assert!(received[SPLIT..].iter().all(|&byte| byte == 37));
        if case == "joined" {
            let cached = request().send().await.unwrap();
            assert_eq!(cached.headers()["x-playback-cache"], "hit");
            assert_eq!(cached.bytes().await.unwrap().as_ref(), received);
        }
    }
    for case in ["joined", "changed", "bad-range", "limited", "cancel"] {
        let seen = requests.lock().unwrap().iter().filter(|(name, _)| name == case)
            .map(|(_, secondary)| *secondary).collect::<Vec<_>>();
        assert_eq!(seen, vec![false, true], "{case}");
    }
    stop(proxy).await;
    origin.abort();
    let _ = origin.await;
}

#[tokio::test]
async fn file_gateway_cache_waits_for_slow_range_headers_and_streams_body() {
    let root = crate::csp::http_context::test_support::scratch("file-gateway-slow-range");
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let upstream = Router::new().route("/{delay_ms}/movie.mkv", get(|Path(delay_ms): Path<u64>, headers: HeaderMap| async move {
        assert_eq!(headers[header::RANGE], "bytes=0-3");
        tokio::time::sleep(std::time::Duration::from_millis(delay_ms)).await;
        let (tx, rx) = tokio::sync::mpsc::channel(2);
        tx.send(Ok(bytes::Bytes::from_static(b"mk"))).await.unwrap();
        tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(1_500)).await;
            let _ = tx.send(Ok(bytes::Bytes::from_static(b"v!"))).await;
        });
        Response::builder()
            .status(StatusCode::PARTIAL_CONTENT)
            .header(header::CONTENT_TYPE, "video/x-matroska")
            .header(header::CONTENT_RANGE, "bytes 0-3/8")
            .header(header::CONTENT_LENGTH, "4")
            .body(Body::from_stream(ChannelStream { rx }))
            .unwrap()
    }));
    let origin_task = tokio::spawn(async move { axum::serve(listener, upstream).await.unwrap() });
    let proxy = production_proxy();
    let registry = crate::registry::Registry::new();
    // AList has a 4.5s header budget, not a deadline for the streamed body.
    let sources = [
        ("github-fixture", "csp_WebDAV", 6_500),
        ("csp-webdav-imported", "csp_WebDAV", 6_500),
        ("csp-alist-imported", "csp_AList", 3_500),
        ("csp-webdav-unrelated", "csp_AppRJ", 6_500),
        ("csp-alist-timeout", "csp_AList", 5_250),
    ];
    let mut addresses = Vec::new();
    for (source_id, api, delay_ms) in sources {
        let url = format!("{base}/{delay_ms}/movie.mkv");
        let ext = json!({"server": url}).to_string();
        let provider = crate::csp::provider::CspProvider::new(
            source_id, "Fixture", api, &ext, vec![], true, true,
        ).unwrap();
        registry.register(Arc::new(provider));
        let id = CacheIdentity { source_id: source_id.into(), ..identity() };
        let registration = proxy.playback_cache_command(&root, &registry, "register", json!({
            "identity": id, "url": url, "kind": "range_file", "headers": {},
            "title": "Fixture", "episode_title": "1", "is_live": false, "drm": false
        })).await.unwrap();
        assert_eq!(registration["stage"], "registered");
        assert_eq!(registration.get("network_timeout_seconds"),
            (api == "csp_WebDAV").then_some(&json!(50)));
        addresses.push(registration["url"].as_str().unwrap().to_string());
    }
    let client = reqwest::Client::builder().no_proxy()
        .timeout(std::time::Duration::from_secs(12)).build().unwrap();
    let fetch = |url: &str| client.get(url).header(header::RANGE, "bytes=0-3").send();
    let (discovered, webdav, alist, ordinary, alist_timeout) = tokio::join!(
        fetch(&addresses[0]), fetch(&addresses[1]), fetch(&addresses[2]), fetch(&addresses[3]),
        fetch(&addresses[4]),
    );
    for (source, response) in [("discovered WebDAV", discovered), ("WebDAV", webdav), ("AList", alist)] {
        let response = response.unwrap();
        assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT, "{source}");
        assert_eq!(response.headers()[header::CONTENT_RANGE], "bytes 0-3/8");
        assert_eq!(&response.bytes().await.unwrap()[..], b"mkv!", "{source}");
    }
    assert_eq!(ordinary.unwrap().status(), StatusCode::BAD_GATEWAY);
    assert_eq!(alist_timeout.unwrap().status(), StatusCode::BAD_GATEWAY);
    stop(proxy).await;
    origin_task.abort();
    let _ = origin_task.await;
}

#[tokio::test]
async fn webdav_header_budget_covers_slow_aggregate_but_bounds_silence_and_disconnects() {
    use tokio::io::AsyncReadExt;
    let root = Sandbox::new();
    let proxy = production_proxy();
    let registry = Arc::new(crate::registry::Registry::new());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let router = Router::new()
        .route("/slow.mp4", get(|| async {
            tokio::time::sleep(std::time::Duration::from_secs(13)).await;
            Response::builder().status(StatusCode::PARTIAL_CONTENT)
                .header(header::CONTENT_RANGE, "bytes 0-3/8")
                .header(header::CONTENT_TYPE, "video/mp4")
                .body(Body::from("mp4!")).unwrap()
        }))
        .route("/silent.mp4", get(|| async {
            std::future::pending::<StatusCode>().await
        }));
    let origin = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    let disconnected = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let disconnected_url = format!("http://{}/movie.mp4", disconnected.local_addr().unwrap());
    let disconnect_task = tokio::spawn(async move {
        let (mut socket, _) = disconnected.accept().await.unwrap();
        let mut request = [0; 4096];
        socket.read(&mut request).await.unwrap();
    });
    for (id, class) in [("webdav-child", "csp_WebDAV"), ("alist-child", "csp_AList"),
        ("webdav-impostor", "csp_AppRJ")] {
        registry.register(Arc::new(crate::csp::provider::CspProvider::new(
            id, "WebDAV", class, &json!({"server": base}).to_string(), vec![], true, true,
        ).unwrap()));
    }
    registry.register(Arc::new(crate::tvbox_aggregate::TvboxAggregate::new(
        registry.clone(), root.0.clone(),
    )));
    let mut requests = tokio::task::JoinSet::new();
    for (name, child, path, expected_status, min_seconds, max_seconds) in [
        ("slow", "webdav-child", "slow.mp4", 206, 13, 20),
        ("silent", "webdav-child", "silent.mp4", 504, 45, 49),
        ("alist", "alist-child", "silent.mp4", 502, 4, 8),
        ("ordinary", "webdav-impostor", "silent.mp4", 502, 3, 7),
        ("disconnected", "webdav-child", "disconnect", 502, 0, 3),
    ] {
        let id = CacheIdentity { source_id: crate::tvbox_aggregate::AGGREGATE_ID.into(),
            content_id: format!("{child}::{name}"), ..identity() };
        let url = if path == "disconnect" { disconnected_url.clone() } else { format!("{base}/{path}") };
        let registered = proxy.playback_cache_command(&root.0, &registry, "register", json!({
            "identity": id, "url": url, "kind": "range_file", "headers": {},
            "title": "Fixture", "episode_title": "1", "is_live": false, "drm": false
        })).await.unwrap();
        assert_eq!(registered.get("network_timeout_seconds"),
            (child == "webdav-child").then_some(&json!(50)), "{name}");
        let local = registered["url"].as_str().unwrap().to_string();
        requests.spawn(async move {
            let client = reqwest::Client::builder().no_proxy()
                .timeout(std::time::Duration::from_secs(52)).build().unwrap();
            let started = std::time::Instant::now();
            let response = client.get(local).header(header::RANGE, "bytes=0-3").send().await.unwrap();
            assert_eq!(response.status().as_u16(), expected_status, "{name}");
            let elapsed = started.elapsed().as_secs_f64();
            assert!(elapsed >= min_seconds as f64 && elapsed < max_seconds as f64, "{name}: {elapsed}s");
            if name == "slow" { assert_eq!(response.text().await.unwrap(), "mp4!"); }
        });
    }
    while let Some(result) = requests.join_next().await { result.unwrap(); }
    disconnect_task.await.unwrap();
    stop(proxy).await;
    origin.abort();
    let _ = origin.await;
}

#[tokio::test]
async fn webdav_open_range_with_cached_prefix_uses_one_upstream_request() {
    let root = Sandbox::new();
    let total = BLOCK_BYTES * 2;
    let seek = BLOCK_BYTES - 256;
    let warm_range = format!("bytes=0-{}", BLOCK_BYTES - 1);
    let open_range = format!("bytes={seek}-");
    let hits = Arc::new(Mutex::new(Vec::new()));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/movie.mp4", listener.local_addr().unwrap());
    let upstream = Router::new()
        .route("/movie.mp4", get({
            let warm_range = warm_range.clone();
            let open_range = open_range.clone();
            move |State(hits): State<Arc<Mutex<Vec<String>>>>, headers: HeaderMap| {
                let warm_range = warm_range.clone();
                let open_range = open_range.clone();
                async move {
                    let range = headers[header::RANGE].to_str().unwrap();
                    hits.lock().unwrap().push(range.to_owned());
                    let (start, end) = if range == warm_range {
                        (0, BLOCK_BYTES - 1)
                    } else if range == open_range {
                        (seek, total - 1)
                    } else {
                        return StatusCode::TOO_MANY_REQUESTS.into_response();
                    };
                    Response::builder()
                        .status(StatusCode::PARTIAL_CONTENT)
                        .header(header::CONTENT_TYPE, "video/mp4")
                        .header(header::CONTENT_RANGE, format!("bytes {start}-{end}/{total}"))
                        .header(header::ETAG, "\"stable\"")
                        .body(Body::from(vec![b'w'; end - start + 1]))
                        .unwrap()
                }
            }
        }))
        .with_state(hits.clone());
    let origin_task = tokio::spawn(async move { axum::serve(listener, upstream).await.unwrap() });
    let proxy = production_proxy();
    let registry = crate::registry::Registry::new();
    let id = identity();
    let provider = crate::csp::provider::CspProvider::new(
        &id.source_id, "Fixture", "csp_WebDAV", &json!({"server": url}).to_string(),
        vec![], true, true,
    ).unwrap();
    registry.register(Arc::new(provider));
    let registration = proxy.playback_cache_command(&root.0, &registry, "register", json!({
        "identity": id, "url": url, "kind": "range_file", "headers": {},
        "title": "Fixture", "episode_title": "1", "is_live": false, "drm": false
    })).await.unwrap();
    let local = registration["url"].as_str().unwrap();
    let client = http();
    let warm = client.get(local).header(header::RANGE, &warm_range).send().await.unwrap();
    assert_eq!(warm.status(), StatusCode::PARTIAL_CONTENT);
    assert_eq!(warm.bytes().await.unwrap().len(), BLOCK_BYTES);

    let bounded = client.get(local).header(header::RANGE, "bytes=0-255").send().await.unwrap();
    assert_eq!(bounded.headers()["x-playback-cache"], "hit");
    assert_eq!(bounded.bytes().await.unwrap().as_ref(), &[b'w'; 256]);

    let open = client.get(local).header(header::RANGE, &open_range).send().await.unwrap();
    assert_eq!(open.status(), StatusCode::PARTIAL_CONTENT);
    let returned_range = open.headers()[header::CONTENT_RANGE].to_str().unwrap().to_owned();
    let body = open.bytes().await.unwrap();
    let continuation_status = if body.len() == BLOCK_BYTES - seek {
        let continuation = client.get(local).header(header::RANGE, format!("bytes={BLOCK_BYTES}-"))
            .send().await.unwrap();
        Some(continuation.status())
    } else {
        None
    };
    let observed = hits.lock().unwrap().clone();
    stop(proxy).await;
    origin_task.abort();
    let _ = origin_task.await;
    assert_eq!(continuation_status, None, "cache forced an extra request: {observed:?}");
    assert_eq!(observed, [warm_range, open_range]);
    assert_eq!(returned_range, format!("bytes {seek}-{}/{total}", total - 1));
    assert_eq!(body.as_ref(), vec![b'w'; total - seek]);
}

#[tokio::test]
async fn feedback_cache_real_range_path_reopens_offline_and_uncached_range_is_not_success() {
    let root = Sandbox::new();
    let (url, seen, origin) = origin().await;
    let client = http();
    let proxy = production_proxy();
    let local = cached(
        &proxy,
        &root,
        &format!("{url}/movie.mp4?sign=one"),
        "range_file",
    )
    .await;
    let response = client
        .get(local)
        .header(header::RANGE, format!("bytes=0-{}", BLOCK_BYTES - 1))
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), 206);
    assert_eq!(
        response.bytes().await.unwrap().as_ref(),
        vec![b'a'; BLOCK_BYTES]
    );
    stop(proxy).await;
    origin.abort();
    let _ = origin.await;
    let next = production_proxy();
    let local = cached(
        &next,
        &root,
        &format!("{url}/movie.mp4?sign=one"),
        "range_file",
    )
    .await;
    let response = client
        .get(&local)
        .header(header::RANGE, "bytes=100-999")
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), 206);
    assert_eq!(
        response.headers()[header::CONTENT_RANGE],
        format!("bytes 100-999/{}", BLOCK_BYTES * 2)
    );
    assert_eq!(response.bytes().await.unwrap().as_ref(), vec![b'a'; 900]);
    let missing = client
        .get(local)
        .header(
            header::RANGE,
            format!("bytes={}-{}", BLOCK_BYTES, BLOCK_BYTES + 99),
        )
        .send()
        .await
        .unwrap();
    assert_eq!(
        missing.status(),
        502,
        "missing bytes may not be invented as a cache hit"
    );
    assert_eq!(seen.hits.lock().unwrap().len(), 1);
    stop(next).await;
}

#[tokio::test]
async fn feedback_cache_real_endlist_hls_leaf_and_segment_survive_reopen_without_origin() {
    let root = Sandbox::new();
    let (url, seen, origin) = origin().await;
    let client = http();
    let proxy = production_proxy();
    let local = cached(
        &proxy,
        &root,
        &format!("{url}/leaf.m3u8?sig=root"),
        "vod_hls",
    )
    .await;
    let manifest = client
        .get(local)
        .send()
        .await
        .unwrap()
        .text()
        .await
        .unwrap();
    let segment = manifest
        .lines()
        .find(|l| !l.is_empty() && !l.starts_with('#'))
        .unwrap();
    assert!(segment.contains("sign=x%2fy+z"));
    assert_eq!(
        client
            .get(segment)
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap(),
        "segment"
    );
    stop(proxy).await;
    origin.abort();
    let _ = origin.await;
    let next = production_proxy();
    let local = cached(
        &next,
        &root,
        &format!("{url}/leaf.m3u8?sig=root"),
        "vod_hls",
    )
    .await;
    let manifest = client
        .get(local)
        .send()
        .await
        .unwrap()
        .text()
        .await
        .unwrap();
    let segment = manifest
        .lines()
        .find(|l| !l.is_empty() && !l.starts_with('#'))
        .unwrap();
    assert_eq!(
        client
            .get(segment)
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap(),
        "segment"
    );
    assert_eq!(seen.hits.lock().unwrap().len(), 2);
    stop(next).await;
}

#[tokio::test]
async fn feedback_cache_real_changed_signed_url_validates_new_etag_and_live_drm_html_are_not_persisted(
) {
    let root = Sandbox::new();
    let (url, seen, origin) = origin().await;
    let client = http();
    let proxy = production_proxy();
    let first = cached(
        &proxy,
        &root,
        &format!("{url}/movie.mp4?sig=one"),
        "range_file",
    )
    .await;
    assert_eq!(
        client
            .get(first)
            .header(header::RANGE, "bytes=0-7")
            .send()
            .await
            .unwrap()
            .bytes()
            .await
            .unwrap()
            .as_ref(),
        b"aaaaaaaa"
    );
    seen.version.store(2, std::sync::atomic::Ordering::SeqCst);
    let next = cached(
        &proxy,
        &root,
        &format!("{url}/movie.mp4?sig=two"),
        "range_file",
    )
    .await;
    assert_eq!(
        client
            .get(next)
            .header(header::RANGE, "bytes=0-7")
            .send()
            .await
            .unwrap()
            .bytes()
            .await
            .unwrap()
            .as_ref(),
        b"bbbbbbbb"
    );
    assert_eq!(seen.hits.lock().unwrap().len(), 2);
    proxy
        .playback_cache_command(&root.0, &crate::registry::Registry::new(), "clear", json!({}))
        .await
        .unwrap();
    for path in ["/live.m3u8", "/drm.m3u8", "/drm-keyformat.m3u8"] {
        let local = cached(&proxy, &root, &format!("{url}{path}"), "vod_hls").await;
        let _ = client
            .get(local)
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap();
    }
    let local = cached(&proxy, &root, &format!("{url}/bad.mp4"), "range_file").await;
    let _ = client
        .get(local)
        .header(header::RANGE, "bytes=0-7")
        .send()
        .await
        .unwrap()
        .bytes()
        .await
        .unwrap();
    assert_eq!(
        proxy
            .playback_cache_command(&root.0, &crate::registry::Registry::new(), "stats", json!({}))
            .await
            .unwrap()["used_bytes"],
        0
    );
    stop(proxy).await;
    origin.abort();
    let _ = origin.await;
}

#[tokio::test]
async fn feedback_cache_response_completion_publishes_admitted_bytes_before_next_request() {
    let root = Sandbox::new();
    let (url, seen, origin) = origin().await;
    let client = http();
    let proxy = production_proxy();
    for length in [1, 7, 1024, BLOCK_BYTES, BLOCK_BYTES + 1024] {
        for attempt in 0..3 {
            let local = cached(
                &proxy,
                &root,
                &format!("{url}/movie.mp4?length={length}&attempt={attempt}"),
                "range_file",
            )
            .await;
            let range = format!("bytes=0-{}", length - 1);
            let first = client
                .get(&local)
                .header(header::RANGE, &range)
                .send()
                .await
                .unwrap();
            assert_eq!(first.status(), 206);
            assert_eq!(first.bytes().await.unwrap().as_ref(), vec![b'a'; length]);
            // No sleeps, cache polling or retries: consuming the successful
            // response is the completion boundary observed by the player.
            let before = seen.hits.lock().unwrap().len();
            let hit = client
                .get(&local)
                .header(header::RANGE, &range)
                .send()
                .await
                .unwrap();
            assert_eq!(hit.status(), 206);
            assert_eq!(hit.headers()["x-playback-cache"], "hit");
            assert_eq!(hit.bytes().await.unwrap().as_ref(), vec![b'a'; length]);
            assert_eq!(seen.hits.lock().unwrap().len(), before);
        }
    }
    stop(proxy).await;
    origin.abort();
    let _ = origin.await;
}

#[tokio::test]
async fn feedback_cache_truncated_response_is_not_success_or_admitted_tail() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let root = Sandbox::new();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/truncated.mp4", listener.local_addr().unwrap());
    let origin = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = [0; 4096];
        assert!(socket.read(&mut request).await.unwrap() > 0);
        socket.write_all(b"HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nContent-Length: 1024\r\nContent-Range: bytes 0-1023/2048\r\nETag: \"v1\"\r\nConnection: close\r\n\r\npartial").await.unwrap();
        socket.shutdown().await.unwrap();
    });
    let proxy = production_proxy();
    let local = cached(&proxy, &root, &url, "range_file").await;
    let response = http()
        .get(local)
        .header(header::RANGE, "bytes=0-1023")
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), 206);
    assert!(
        response.bytes().await.is_err(),
        "truncated upstream is not a successful response"
    );
    assert_eq!(
        proxy
            .playback_cache_command(&root.0, &crate::registry::Registry::new(), "stats", json!({}))
            .await
            .unwrap()["used_bytes"],
        0
    );
    stop(proxy).await;
    origin.await.unwrap();
}

#[tokio::test]
async fn feedback_cache_review_unknown_total_never_becomes_a_complete_cached_object() {
    let root = Sandbox::new();
    let (url, seen, origin) = origin().await;
    let client = http();
    let proxy = production_proxy();
    for path in [
        "unknown-total.mp4",
        "zero-total.mp4",
        "past-end.mp4",
        "overflow-total.mp4",
        "signed-total.mp4",
    ] {
        let local = cached(&proxy, &root, &format!("{url}/{path}"), "range_file").await;
        let response = client
            .get(local)
            .header(header::RANGE, "bytes=0-1023")
            .send()
            .await
            .unwrap();
        assert_eq!(
            response.status(),
            206,
            "unsupported caching must preserve the actual network response"
        );
        assert_eq!(response.bytes().await.unwrap().as_ref(), vec![b'a'; 1024]);
        assert_eq!(
            proxy
                .playback_cache_command(&root.0, &crate::registry::Registry::new(), "stats", json!({}))
                .await
                .unwrap()["used_bytes"],
            0,
            "a partial response with no valid known total must not publish completed cache bytes"
        );
    }
    // A decimal total through the same real forwarding path remains admissible.
    let good = cached(&proxy, &root, &format!("{url}/movie.mp4"), "range_file").await;
    assert_eq!(
        client
            .get(&good)
            .header(header::RANGE, "bytes=0-1023")
            .send()
            .await
            .unwrap()
            .bytes()
            .await
            .unwrap()
            .len(),
        1024
    );
    let before = seen.hits.lock().unwrap().len();
    let hit = client
        .get(good)
        .header(header::RANGE, "bytes=0-7")
        .send()
        .await
        .unwrap();
    assert_eq!(hit.headers()["x-playback-cache"], "hit");
    assert_eq!(hit.bytes().await.unwrap().as_ref(), b"aaaaaaaa");
    assert_eq!(seen.hits.lock().unwrap().len(), before);
    stop(proxy).await;
    origin.abort();
    let _ = origin.await;
    let reopened = production_proxy();
    let unknown = cached(
        &reopened,
        &root,
        &format!("{url}/unknown-total.mp4"),
        "range_file",
    )
    .await;
    let response = client.get(unknown).send().await.unwrap();
    assert_eq!(
        response.status(),
        502,
        "an unknown-total 206 prefix must not become a fabricated full 200/EOF after reopening"
    );
    stop(reopened).await;
}

// Reopen regressions call only the existing string command interface. The old
// implementation must compile and fail on behavior, not on a future Rust API.
async fn reopen_identity(
    proxy: &Arc<StreamProxy>,
    root: &Sandbox,
    id: serde_json::Value,
) -> serde_json::Value {
    proxy
        .playback_cache_command(&root.0, &crate::registry::Registry::new(), "reopen", json!({"identity": id}))
        .await
        .expect("identity-only reopen must be a supported cache operation")
}

fn assert_reopen_miss(reply: &serde_json::Value) {
    assert_eq!(reply["cache_hit"], false, "{reply}");
    assert_eq!(reply["stage"], "miss", "{reply}");
    assert!(
        reply.get("url").is_none(),
        "a miss must not issue a URL: {reply}"
    );
}

fn assert_reopen_hit(reply: &serde_json::Value, kind: &str) -> String {
    assert_eq!(reply["cache_hit"], true, "{reply}");
    assert_eq!(reply["stage"], "cache_only", "{reply}");
    assert_eq!(reply["kind"], kind, "{reply}");
    let url = reply["url"].as_str().expect("cache hit URL");
    let parsed = reqwest::Url::parse(url).unwrap();
    assert_eq!(parsed.scheme(), "http");
    assert_eq!(parsed.host_str(), Some("127.0.0.1"));
    assert!(parsed.query().is_none());
    assert!(parsed.fragment().is_none());
    assert!(parsed.path().starts_with("/b/"), "cache-only URL: {url}");
    url.to_owned()
}

async fn warm_reopen_leaf(proxy: &Arc<StreamProxy>, root: &Sandbox, origin: &str) {
    let local = cached(
        proxy,
        root,
        &format!("{origin}/leaf.m3u8?sig=reopen"),
        "vod_hls",
    )
    .await;
    let client = http();
    let response = client.get(local).send().await.unwrap();
    assert_eq!(response.status(), 200);
    let manifest = response.text().await.unwrap();
    assert!(manifest.contains("#EXT-X-ENDLIST"));
    let segments: Vec<_> = manifest
        .lines()
        .filter(|line| !line.is_empty() && !line.starts_with('#'))
        .collect();
    assert_eq!(segments.len(), 1);
    for segment in segments {
        let response = client.get(segment).send().await.unwrap();
        assert_eq!(response.status(), 200);
        assert_eq!(response.bytes().await.unwrap().as_ref(), b"segment");
    }
    // used_bytes includes the committed sanitized manifest, not just its segment.
    // Pin the independent fixture representation as well as every real segment byte.
    let template = json!({"lines":[{"Tag":"#EXTM3U"},{"Tag":"#EXT-X-TARGETDURATION:5"},
        {"Tag":"#EXTINF:5,"},{"Segment":"a".repeat(64)},{"Tag":"#EXT-X-ENDLIST"}]});
    let manifest_bytes = serde_json::to_vec(&template).unwrap().len() as u64;
    let stats = proxy
        .playback_cache_command(&root.0, &crate::registry::Registry::new(), "stats", json!({}))
        .await
        .unwrap();
    assert_eq!(stats["used_bytes"], manifest_bytes + 7);
    let entry = &stats["entries"].as_array().unwrap()[0];
    assert_eq!(stats["entries"].as_array().unwrap().len(), 1);
    assert_eq!(entry["blocks"], 2);
    assert_eq!(entry["bytes"], manifest_bytes + 7);
    let ranges = entry["ranges"].as_array().unwrap();
    assert_eq!(ranges.len(), 2);
    let segment = ranges
        .iter()
        .find(|range| range["kind"] == "segment")
        .unwrap();
    assert_eq!(segment["start_bytes"], 0);
    assert_eq!(segment["end_bytes_exclusive"], 7);
    assert_eq!(segment["start_ms"], 0);
    assert_eq!(segment["end_ms"], 5000);
    let saved = ranges
        .iter()
        .find(|range| range["kind"] == "manifest")
        .unwrap();
    assert_eq!(saved["start_bytes"], 0);
    assert_eq!(saved["end_bytes_exclusive"], manifest_bytes);
    assert!(saved["start_ms"].is_null() && saved["end_ms"].is_null());
}

#[tokio::test]
async fn feedback_cache_reopen_master_register_survives_closed_origin() {
    let root = Sandbox::new();
    let (url, seen, origin) = origin().await;
    let client = http();
    let proxy = production_proxy();
    let source = format!("{url}/muxed-master.m3u8?sig=root");
    let local = cached(&proxy, &root, &source, "vod_hls").await;
    let response = client.get(local).send().await.unwrap();
    assert_eq!(response.status(), 200);
    let master = response.text().await.unwrap();
    assert!(master.contains("#EXT-X-STREAM-INF:"));
    let response = client.get(first_media(&master)).send().await.unwrap();
    assert_eq!(response.status(), 200);
    let leaf = response.text().await.unwrap();
    assert!(leaf.contains("#EXT-X-ENDLIST"));
    let segments: Vec<_> = leaf
        .lines()
        .filter(|line| !line.is_empty() && !line.starts_with('#'))
        .collect();
    assert_eq!(segments.len(), 1);
    for segment in segments {
        let response = client.get(segment).send().await.unwrap();
        assert_eq!(response.status(), 200);
        assert_eq!(response.bytes().await.unwrap().as_ref(), b"segment");
    }
    assert_eq!(
        seen.hits.lock().unwrap().len(),
        3,
        "root, selected leaf, segment"
    );
    stop(proxy).await;
    origin.abort();
    let _ = origin.await;
    let next = production_proxy();
    let local = cached(&next, &root, &source, "vod_hls").await;
    let response = client.get(local).send().await.unwrap();
    let status = response.status();
    let mut restored = response.text().await.unwrap();
    if status == 200 && restored.contains("#EXT-X-STREAM-INF:") {
        let response = client.get(first_media(&restored)).send().await.unwrap();
        assert_eq!(response.status(), 200);
        restored = response.text().await.unwrap();
    }
    // Stop before asserting so a real baseline RED leaves no owned proxy task.
    if status != 200 {
        stop(next).await;
        assert_eq!(
            status, 200,
            "cached root must reach its actually selected leaf: {restored}"
        );
        return;
    }
    assert!(restored.contains("#EXT-X-ENDLIST"));
    let segment = first_media(&restored);
    assert!(reqwest::Url::parse(segment)
        .unwrap()
        .path()
        .starts_with("/b/"));
    let response = client.get(segment).send().await.unwrap();
    assert_eq!(response.status(), 200);
    assert_eq!(response.bytes().await.unwrap().as_ref(), b"segment");
    assert_eq!(seen.hits.lock().unwrap().len(), 3);
    stop(next).await;
}

#[tokio::test]
async fn feedback_cache_reopen_identity_hls_without_register_or_upstream() {
    let root = Sandbox::new();
    let (url, seen, origin) = origin().await;
    let proxy = production_proxy();
    warm_reopen_leaf(&proxy, &root, &url).await;
    assert_eq!(seen.hits.lock().unwrap().len(), 2);
    stop(proxy).await;
    origin.abort();
    let _ = origin.await;
    let next = production_proxy();
    let mut exact = json!(identity());
    exact.as_object_mut().unwrap().remove("variant_id");
    // No register, locator, query, headers or old process token is supplied.
    let reply = reopen_identity(&next, &root, exact.clone()).await;
    let cached_url = assert_reopen_hit(&reply, "vod_hls");
    let response = http().get(cached_url).send().await.unwrap();
    assert_eq!(response.status(), 200);
    let manifest = response.text().await.unwrap();
    assert!(manifest.contains("#EXT-X-ENDLIST"));
    let segment = first_media(&manifest);
    assert!(reqwest::Url::parse(segment)
        .unwrap()
        .path()
        .starts_with("/b/"));
    let response = http().get(segment).send().await.unwrap();
    assert_eq!(response.status(), 200);
    assert_eq!(response.bytes().await.unwrap().as_ref(), b"segment");
    for field in ["source_id", "content_id", "episode_id", "line_id"] {
        let mut wrong = exact.clone();
        wrong[field] = json!("not-the-recorded-identity");
        assert_reopen_miss(&reopen_identity(&next, &root, wrong).await);
    }
    let mut wrong_variant = json!(identity());
    wrong_variant["variant_id"] = json!("absent-variant");
    assert_reopen_miss(&reopen_identity(&next, &root, wrong_variant).await);
    assert_eq!(seen.hits.lock().unwrap().len(), 2);
    stop(next).await;
    // Delete a real committed segment after releasing all old tokens/DB owners.
    let blobs: Vec<_> = all_blob_files(&root)
        .into_iter()
        .filter(|path| std::fs::read(path).unwrap() == b"segment")
        .collect();
    assert_eq!(blobs.len(), 1);
    std::fs::remove_file(&blobs[0]).unwrap();
    let broken = production_proxy();
    assert_reopen_miss(&reopen_identity(&broken, &root, exact).await);
    assert_eq!(seen.hits.lock().unwrap().len(), 2);
    stop(broken).await;
}

#[tokio::test]
async fn feedback_cache_reopen_identity_strong_range_requires_all_bytes() {
    let root = Sandbox::new();
    let (url, seen, origin) = origin().await;
    let proxy = production_proxy();
    let local = cached(
        &proxy,
        &root,
        &format!("{url}/movie.mp4?sig=reopen"),
        "range_file",
    )
    .await;
    let response = http()
        .get(local)
        .header(header::RANGE, format!("bytes=0-{}", BLOCK_BYTES * 2 - 1))
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), 206);
    assert_eq!(response.headers()[header::ETAG], "\"v1\"");
    assert_eq!(
        response.bytes().await.unwrap().as_ref(),
        vec![b'a'; BLOCK_BYTES * 2]
    );
    assert_eq!(
        proxy
            .playback_cache_command(&root.0, &crate::registry::Registry::new(), "stats", json!({}))
            .await
            .unwrap()["used_bytes"],
        BLOCK_BYTES * 2
    );
    stop(proxy).await;
    origin.abort();
    let _ = origin.await;
    let next = production_proxy();
    let reply = reopen_identity(&next, &root, json!(identity())).await;
    let cached_url = assert_reopen_hit(&reply, "range_file");
    let response = http().get(&cached_url).send().await.unwrap();
    assert_eq!(response.status(), 200);
    assert_eq!(
        response.bytes().await.unwrap().as_ref(),
        vec![b'a'; BLOCK_BYTES * 2]
    );
    let response = http()
        .get(cached_url)
        .header(header::RANGE, "bytes=100-999")
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), 206);
    assert_eq!(
        response.headers()[header::CONTENT_RANGE],
        format!("bytes 100-999/{}", BLOCK_BYTES * 2)
    );
    assert_eq!(response.bytes().await.unwrap().as_ref(), vec![b'a'; 900]);
    assert_eq!(seen.hits.lock().unwrap().len(), 1);
    stop(next).await;
    let blobs = all_blob_files(&root);
    assert_eq!(blobs.len(), 2);
    std::fs::remove_file(&blobs[0]).unwrap();
    let broken = production_proxy();
    assert_reopen_miss(&reopen_identity(&broken, &root, json!(identity())).await);
    assert_eq!(seen.hits.lock().unwrap().len(), 1);
    stop(broken).await;
}

#[tokio::test]
async fn feedback_cache_reopen_identity_unknown_variant_is_ambiguous() {
    let root = Sandbox::new();
    let (url, seen, origin) = origin().await;
    let proxy = production_proxy();
    for variant in ["video-720", "video-1080"] {
        let mut id = identity();
        id.variant_id = variant.into();
        let reply = proxy
            .playback_cache_command(
                &root.0,
                &crate::registry::Registry::new(),
                "register",
                json!({
                    "identity":id,"url":format!("{url}/leaf.m3u8?variant={variant}"),
                    "kind":"vod_hls","headers":{},"title":"Fixture","episode_title":"1",
                    "is_live":false,"drm":false
                }),
            )
            .await
            .unwrap();
        let response = http()
            .get(reply["url"].as_str().unwrap())
            .send()
            .await
            .unwrap();
        assert_eq!(response.status(), 200);
        let manifest = response.text().await.unwrap();
        let response = http().get(first_media(&manifest)).send().await.unwrap();
        assert_eq!(response.status(), 200);
        assert_eq!(response.bytes().await.unwrap().as_ref(), b"segment");
    }
    assert_eq!(seen.hits.lock().unwrap().len(), 4);
    stop(proxy).await;
    origin.abort();
    let _ = origin.await;
    let next = production_proxy();
    let mut unknown_variant = json!(identity());
    unknown_variant
        .as_object_mut()
        .unwrap()
        .remove("variant_id");
    assert_reopen_miss(&reopen_identity(&next, &root, unknown_variant).await);
    for variant in ["video-720", "video-1080"] {
        let mut id = json!(identity());
        id["variant_id"] = json!(variant);
        let reply = reopen_identity(&next, &root, id).await;
        let local = assert_reopen_hit(&reply, "vod_hls");
        let response = http().get(local).send().await.unwrap();
        assert_eq!(response.status(), 200);
        let manifest = response.text().await.unwrap();
        let response = http().get(first_media(&manifest)).send().await.unwrap();
        assert_eq!(response.status(), 200);
        assert_eq!(response.bytes().await.unwrap().as_ref(), b"segment");
    }
    assert_eq!(seen.hits.lock().unwrap().len(), 4);
    stop(next).await;
}

#[tokio::test]
async fn feedback_cache_reopen_nested_leaf_ambiguity_does_not_select_other_binding() {
    let root = Sandbox::new();
    let (url, seen, origin) = origin().await;
    let proxy = production_proxy();
    let client = http();
    for (variant, path, expected_leaves) in [
        ("nested-master", "/muxed-master-two-leaves.m3u8", 2usize),
        ("single-leaf", "/leaf.m3u8?variant=single", 1usize),
    ] {
        let mut id = identity();
        id.variant_id = variant.into();
        let registered = proxy
            .playback_cache_command(
                &root.0,
                &crate::registry::Registry::new(),
                "register",
                json!({
                    "identity":id,"url":format!("{url}{path}"),
                    "kind":"vod_hls","headers":{},"title":"Nested ambiguity","episode_title":"1",
                    "is_live":false,"drm":false
                }),
            )
            .await
            .unwrap();
        let response = client.get(registered["url"].as_str().unwrap()).send().await.unwrap();
        assert_eq!(response.status(), 200);
        let root_text = response.text().await.unwrap();
        let leaves: Vec<String> = if expected_leaves == 2 {
            assert!(root_text.contains("#EXT-X-STREAM-INF:"));
            let children: Vec<_> = root_text
                .lines()
                .filter(|line| !line.is_empty() && !line.starts_with('#'))
                .collect();
            assert_eq!(children.len(), 2);
            assert_ne!(children[0], children[1], "both announced child aliases must be distinct");
            let mut leaves = Vec::new();
            for child in children {
                let response = client.get(child).send().await.unwrap();
                assert_eq!(response.status(), 200);
                leaves.push(response.text().await.unwrap());
            }
            leaves
        } else {
            vec![root_text]
        };
        assert_eq!(leaves.len(), expected_leaves);
        for leaf in leaves {
            assert!(leaf.contains("#EXT-X-ENDLIST"));
            let segments: Vec<_> = leaf
                .lines()
                .filter(|line| !line.is_empty() && !line.starts_with('#'))
                .collect();
            assert_eq!(segments.len(), 1);
            for segment in segments {
                let response = client.get(segment).send().await.unwrap();
                assert_eq!(response.status(), 200);
                assert_eq!(response.bytes().await.unwrap().as_ref(), b"segment");
            }
        }
    }
    assert_eq!(seen.hits.lock().unwrap().len(), 6, "master + two leaves + one origin segment (second leaf reuses cache) + single leaf + segment");
    stop(proxy).await;
    origin.abort();
    let _ = origin.await;

    let next = production_proxy();
    let mut explicit_master = json!(identity());
    explicit_master["variant_id"] = json!("nested-master");
    let master_reply = reopen_identity(&next, &root, explicit_master).await;
    let mut explicit_single = json!(identity());
    explicit_single["variant_id"] = json!("single-leaf");
    let single_reply = reopen_identity(&next, &root, explicit_single).await;
    let mut unknown_variant = json!(identity());
    unknown_variant.as_object_mut().unwrap().remove("variant_id");
    let combined_reply = reopen_identity(&next, &root, unknown_variant).await;
    let hits_after = seen.hits.lock().unwrap().len();
    // Stop all owned proxy work before the baseline business assertion can panic.
    stop(next).await;
    assert_reopen_miss(&master_reply);
    assert_reopen_hit(&single_reply, "vod_hls");
    assert_eq!(hits_after, 6, "all reopen calls must remain local after origin closes");
    assert_eq!(
        combined_reply["cache_hit"], false,
        "a master with two complete leaves is Ambiguous, not Missing; another unique binding must not become a hit: {combined_reply}"
    );
    assert_reopen_miss(&combined_reply);
}

#[tokio::test]
async fn feedback_cache_reopen_same_size_corruption_is_a_miss() {
    let root = Sandbox::new();
    let (url, seen, origin) = origin().await;
    let proxy = production_proxy();
    warm_reopen_leaf(&proxy, &root, &url).await;
    stop(proxy).await;
    origin.abort();
    let _ = origin.await;
    let blobs: Vec<_> = all_blob_files(&root)
        .into_iter()
        .filter(|path| std::fs::read(path).unwrap() == b"segment")
        .collect();
    assert_eq!(blobs.len(), 1);
    std::fs::write(&blobs[0], b"seGment").unwrap();
    assert_eq!(std::fs::metadata(&blobs[0]).unwrap().len(), 7);
    let next = production_proxy();
    assert_reopen_miss(&reopen_identity(&next, &root, json!(identity())).await);
    assert_eq!(seen.hits.lock().unwrap().len(), 2);
    let stats = next
        .playback_cache_command(&root.0, &crate::registry::Registry::new(), "stats", json!({}))
        .await
        .unwrap();
    for entry in stats["entries"].as_array().unwrap() {
        for range in entry["ranges"].as_array().unwrap() {
            if range["kind"] == "segment" {
                assert!(range["start_ms"].is_null());
            }
        }
    }
    stop(next).await;
}

#[tokio::test]
async fn feedback_cache_reopen_token_cannot_forward_and_clear_revokes_it() {
    let root = Sandbox::new();
    let (url, seen, origin) = origin().await;
    let proxy = production_proxy();
    warm_reopen_leaf(&proxy, &root, &url).await;
    let reply = reopen_identity(&proxy, &root, json!(identity())).await;
    let local = assert_reopen_hit(&reply, "vod_hls");
    let parsed = reqwest::Url::parse(&local).unwrap();
    let pieces: Vec<_> = parsed.path_segments().unwrap().collect();
    let token = pieces[1];
    assert_eq!(token.len(), 64);
    let base = parsed.origin().ascii_serialization();
    let original_hits = seen.hits.lock().unwrap().len();
    for path in [
        format!("/s/{token}/"),
        format!("/p/{token}/http/127.0.0.1:1/should-not-forward"),
        format!("/b/{token}/{}", "e".repeat(64)),
    ] {
        let response = http().get(format!("{base}{path}")).send().await.unwrap();
        assert_eq!(response.status(), 404);
        let _ = response.bytes().await.unwrap();
    }
    let response = http().get(&local).send().await.unwrap();
    assert_eq!(response.status(), 200);
    assert!(response.text().await.unwrap().contains("#EXT-X-ENDLIST"));
    proxy
        .playback_cache_command(&root.0, &crate::registry::Registry::new(), "clear", json!({}))
        .await
        .unwrap();
    assert_eq!(http().get(&local).send().await.unwrap().status(), 404);
    assert_reopen_miss(&reopen_identity(&proxy, &root, json!(identity())).await);
    assert_eq!(seen.hits.lock().unwrap().len(), original_hits);
    stop(proxy).await;
    origin.abort();
    let _ = origin.await;
}

fn stream_header_token(proxy: &Arc<StreamProxy>, local: &str) -> String {
    let token = local.trim_end_matches('/').rsplit('/').next().unwrap();
    proxy
        .table
        .lock()
        .unwrap()
        .get(token)
        .unwrap()
        .hdr_token
        .clone()
}
fn first_media(text: &str) -> &str {
    text.lines()
        .find(|line| !line.is_empty() && !line.starts_with('#'))
        .unwrap()
}
async fn cached_id(proxy: &Arc<StreamProxy>, root: &Sandbox, absolute: &str) -> String {
    let stats = proxy
        .playback_cache_command(&root.0, &crate::registry::Registry::new(), "stats", json!({}))
        .await
        .unwrap();
    let content = stats["entries"][0]["content_key"].as_str().unwrap();
    DiskCache::url_key(content, absolute, &[])
}

#[tokio::test]
async fn feedback_cache_review_opaque_route_is_bound_to_the_current_announced_leaf() {
    let root = Sandbox::new();
    let (url, seen, origin) = origin().await;
    let client = http();
    let proxy = production_proxy();
    let source = format!("{url}/leaf.m3u8?sig=shared");
    let local = cached(&proxy, &root, &source, "vod_hls").await;
    let token_a = stream_header_token(&proxy, &local);
    let text = client
        .get(local)
        .send()
        .await
        .unwrap()
        .text()
        .await
        .unwrap();
    assert_eq!(
        client
            .get(first_media(&text))
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap(),
        "segment"
    );
    let request_a = seen.hits.lock().unwrap().last().unwrap().clone();
    let id_a = cached_id(&proxy, &root, &format!("{url}{request_a}")).await;
    let own = format!("http://127.0.0.1:{}/b/{token_a}/{id_a}", proxy.port());
    assert_eq!(
        client.get(own).send().await.unwrap().text().await.unwrap(),
        "segment"
    );
    let local_b = cached(&proxy, &root, &source, "vod_hls").await;
    let token_b = stream_header_token(&proxy, &local_b);
    let forged = format!("http://127.0.0.1:{}/b/{token_b}/{id_a}", proxy.port());
    assert_eq!(
        client.get(&forged).send().await.unwrap().status(),
        404,
        "an unannounced session cannot borrow an old leaf's opaque ID"
    );
    seen.version.store(2, std::sync::atomic::Ordering::SeqCst);
    let next_text = client
        .get(local_b)
        .send()
        .await
        .unwrap()
        .text()
        .await
        .unwrap();
    assert_eq!(
        client
            .get(first_media(&next_text))
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap(),
        "second!"
    );
    let request_b = seen.hits.lock().unwrap().last().unwrap().clone();
    let id_b = cached_id(&proxy, &root, &format!("{url}{request_b}")).await;
    assert_ne!(id_a, id_b);
    assert_eq!(
        client.get(forged).send().await.unwrap().status(),
        404,
        "current leaf does not contain the former segment"
    );
    let current = format!("http://127.0.0.1:{}/b/{token_b}/{id_b}", proxy.port());
    assert_eq!(
        client
            .get(current)
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap(),
        "second!"
    );
    stop(proxy).await;
    origin.abort();
    let _ = origin.await;
    let reopened = production_proxy();
    let local = cached(&reopened, &root, &source, "vod_hls").await;
    let text = client
        .get(&local)
        .send()
        .await
        .unwrap()
        .text()
        .await
        .unwrap();
    assert_eq!(
        client
            .get(first_media(&text))
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap(),
        "second!"
    );
    let token = stream_header_token(&reopened, &local);
    assert_eq!(
        client
            .get(format!(
                "http://127.0.0.1:{}/b/{token}/{id_a}",
                reopened.port()
            ))
            .send()
            .await
            .unwrap()
            .status(),
        404
    );
    stop(reopened).await;
}

#[tokio::test]
async fn feedback_cache_review_invalid_arguments_have_no_cache_root_side_effect() {
    let root = Sandbox::new();
    let proxy = production_proxy();
    let path = root.0.join("playback-cache-v1");
    let invalid = [
        ("configure", json!({"enabled":"yes"})),
        ("configure", json!({"limit_bytes":-1})),
        ("configure", json!({"limit_bytes":1})),
        ("configure", json!({"limit_bytes":u64::MAX})),
        ("clear", json!({"content_key":17})),
        ("clear", json!({"content_key":"../../outside"})),
        ("stats", json!({"unexpected":true})),
        ("stats", json!([])),
        (
            "register",
            json!({"identity":identity(),"url":"https://media.invalid/v.mp4","kind":"range_file","is_live":false,"drm":false,"title":42}),
        ),
        (
            "register",
            json!({"identity":identity(),"url":"https://media.invalid/v.mp4","kind":"range_file","is_live":false,"drm":false,"headers":{"X-Fixture":42}}),
        ),
    ];
    for (action, args) in invalid {
        assert!(proxy
            .playback_cache_command(&root.0, &crate::registry::Registry::new(), action, args)
            .await
            .is_err());
        assert!(
            !path.exists(),
            "shape validation must run before opening the dedicated root"
        );
        assert!(proxy.playback_cache.lock().unwrap().is_none());
    }
    let configured = proxy
        .playback_cache_command(
            &root.0,
            &crate::registry::Registry::new(),
            "configure",
            json!({"enabled":false,"limit_bytes":1073741824u64}),
        )
        .await
        .unwrap();
    assert_eq!(configured["enabled"], false);
    assert!(path.is_dir());
    stop(proxy).await;
}

// Locate the production-admitted physical blob; never seed an index or digest row.
fn committed_blob_matching_bytes(root: &Sandbox, expected: &[u8]) -> PathBuf {
    let blobs: Vec<_> = all_blob_files(root)
        .into_iter()
        .filter(|path| std::fs::read(path).unwrap() == expected)
        .collect();
    assert_eq!(blobs.len(), 1, "target exactly one production-committed blob");
    blobs[0].clone()
}

#[test]
fn feedback_cache_store_same_digest_repairs_same_length_corruption_after_pin_release() {
    let root = Sandbox::new();
    let cache = DiskCache::open(&root.0).unwrap();
    let content = cache
        .register_content(&identity(), "Same-digest repair fixture", "1")
        .unwrap();
    let url = "https://media.invalid/same-digest-repair";
    let media = resource(&cache, &content, url, "\"repair-v1\"", BLOCK_BYTES as u64);
    let original = vec![b'g'; BLOCK_BYTES];
    let expected_digest = playback_disk_cache::hash(&original);
    assert!(cache.store_block(&media, 0, &original).unwrap());
    cache.finish_resource(&media).unwrap();
    let complete = cache.lookup(&content, url, &[]).unwrap().unwrap();
    assert!(complete.complete);

    // A real pub read produces immutable body bytes and a production read pin.
    let body = cache.read_block(&complete, 0).unwrap().unwrap();
    assert!(body.bytes.as_ref() == original.as_slice());
    assert_eq!(cache.snapshot().unwrap()["pinned_blocks"], 1);
    let blob = committed_blob_matching_bytes(&root, &original);
    let mut corrupted = original.clone();
    corrupted[4096] ^= 1;
    std::fs::write(&blob, &corrupted).unwrap();
    assert_eq!(std::fs::metadata(&blob).unwrap().len(), original.len() as u64);
    assert_ne!(playback_disk_cache::hash(&std::fs::read(&blob).unwrap()), expected_digest);

    // The second REAL production read detects SHA failure while the first body owns its pin.
    assert!(cache.read_block(&complete, 0).unwrap().is_none());
    assert!(cache.snapshot().unwrap()["last_error"].is_string());
    assert!(body.bytes.as_ref() == original.as_slice(), "prior body bytes remain immutable");
    assert_eq!(cache.snapshot().unwrap()["pinned_blocks"], 1);
    drop(body);
    assert_eq!(cache.snapshot().unwrap()["pinned_blocks"], 0);

    // Baseline returns true on its stored digest alone: this physical assertion is the RED.
    assert!(cache.store_block(&media, 0, &original).unwrap());
    let repaired = std::fs::read(&blob).expect("claimed successful admission must restore a physical blob");
    assert_eq!(
        playback_disk_cache::hash(&repaired),
        expected_digest,
        "same-digest store success must repair actual SHA after the prior pin is released"
    );
    assert!(repaired == original, "same-digest success must restore the actual original bytes");
    let verified = cache.read_block(&media, 0).unwrap().expect("repaired production read");
    assert!(verified.bytes.as_ref() == original.as_slice());
    drop(verified);
    cache.finish_resource(&media).unwrap();
    assert!(cache.lookup(&content, url, &[]).unwrap().unwrap().complete);
    drop(cache);

    let again = DiskCache::open(&root.0).unwrap();
    let reopened = again.lookup(&content, url, &[]).unwrap().unwrap();
    assert!(reopened.complete, "successful repair must survive release and real index recovery");
    let verified = again.read_block(&reopened, 0).unwrap().unwrap();
    assert!(verified.bytes.as_ref() == original.as_slice());
    assert_eq!(playback_disk_cache::hash(&std::fs::read(&blob).unwrap()), expected_digest);
}

#[test]
fn feedback_cache_store_same_digest_preserves_valid_pinned_body_and_admission() {
    let root = Sandbox::new();
    let cache = DiskCache::open(&root.0).unwrap();
    let content = cache.register_content(&identity(), "Pinned valid fixture", "1").unwrap();
    let url = "https://media.invalid/same-digest-valid";
    let media = resource(&cache, &content, url, "\"valid-v1\"", BLOCK_BYTES as u64);
    let original = vec![b'v'; BLOCK_BYTES];
    assert!(cache.store_block(&media, 0, &original).unwrap());
    cache.finish_resource(&media).unwrap();
    let body = cache.read_block(&media, 0).unwrap().unwrap();
    let blob = committed_blob_matching_bytes(&root, &original);
    let original_modified = std::fs::metadata(&blob).unwrap().modified().unwrap();
    let before = cache.snapshot().unwrap();
    assert_eq!(before["pinned_blocks"], 1);
    assert!(cache.store_block(&media, 0, &original).unwrap());
    let after = cache.snapshot().unwrap();
    assert_eq!(after["pinned_blocks"], 1, "valid in-flight body keeps its production pin");
    assert_eq!(after["used_bytes"], before["used_bytes"]);
    assert_eq!(after["entries"][0]["blocks"], before["entries"][0]["blocks"]);
    assert_eq!(after["entries"][0]["admission_sequence"], before["entries"][0]["admission_sequence"]);
    assert_eq!(std::fs::metadata(&blob).unwrap().modified().unwrap(), original_modified,
        "a matching valid pinned blob must not be rewritten");
    assert!(std::fs::read(&blob).unwrap() == original);
    assert!(body.bytes.as_ref() == original.as_slice());
    drop(body);
    assert_eq!(cache.snapshot().unwrap()["pinned_blocks"], 0);
    assert!(cache.read_block(&media, 0).unwrap().unwrap().bytes.as_ref() == original.as_slice());
}

#[test]
fn feedback_cache_store_same_digest_rejects_old_epoch_without_touching_valid_bytes() {
    let root = Sandbox::new();
    let cache = DiskCache::open(&root.0).unwrap();
    let content = cache.register_content(&identity(), "Stale epoch fixture", "1").unwrap();
    let url = "https://media.invalid/same-digest-epoch";
    let stale = resource(&cache, &content, url, "\"epoch-v1\"", BLOCK_BYTES as u64);
    let original = vec![b'e'; BLOCK_BYTES];
    assert!(cache.store_block(&stale, 0, &original).unwrap());
    cache.finish_resource(&stale).unwrap();
    let body = cache.read_block(&stale, 0).unwrap().unwrap();
    let blob = committed_blob_matching_bytes(&root, &original);
    cache.configure(true, playback_disk_cache::DEFAULT_LIMIT_BYTES).unwrap();
    assert!(!cache.store_block(&stale, 0, &original).unwrap(),
        "a same-digest row must never bypass actual configuration epoch cancellation");
    assert_eq!(cache.snapshot().unwrap()["pinned_blocks"], 1);
    assert!(std::fs::read(&blob).unwrap() == original);
    assert!(body.bytes.as_ref() == original.as_slice());
    drop(body);
    let fresh = cache.lookup(&content, url, &[]).unwrap().unwrap();
    assert!(cache.store_block(&fresh, 0, &original).unwrap());
    assert!(cache.read_block(&fresh, 0).unwrap().unwrap().bytes.as_ref() == original.as_slice());
}

#[test]
fn feedback_cache_corrupt_release_waits_for_last_reader_and_keeps_valid_neighbors() {
    let root = Sandbox::new();
    let cache = DiskCache::open(&root.0).unwrap();
    let content = cache.register_content(&identity(), "Deferred corrupt block", "1").unwrap();
    let media = resource(&cache, &content, "https://media.invalid/deferred", "\"v1\"", 8);
    assert!(cache.store_block(&media, 0, b"good").unwrap());
    assert!(cache.store_block(&media, 4, b"keep").unwrap());
    cache.finish_resource(&media).unwrap();
    let first = cache.read_block(&media, 0).unwrap().unwrap();
    let second = cache.read_block(&media, 0).unwrap().unwrap();
    let target = committed_blob_matching_bytes(&root, b"good");
    let neighbor = committed_blob_matching_bytes(&root, b"keep");
    std::fs::write(&target, b"evil").unwrap();
    assert!(cache.read_block(&media, 0).unwrap().is_none());
    assert_eq!(first.bytes.as_ref(), b"good");
    drop(first);
    assert!(target.exists(), "another original reader still owns the block");
    assert_eq!(second.bytes.as_ref(), b"good");
    drop(second);
    assert!(!target.exists(), "last reader release must remove the rejected disk block");
    assert_eq!(cache.snapshot().unwrap()["used_bytes"], 4);
    assert_eq!(std::fs::read(neighbor).unwrap(), b"keep");
    assert!(cache.store_block(&media, 0, b"good").unwrap());
    cache.finish_resource(&media).unwrap();
    assert!(cache.lookup(&content, "https://media.invalid/deferred", &[]).unwrap().unwrap().complete);
}

#[tokio::test]
async fn feedback_cache_corrupt_release_range_retry_fetches_network_after_body_failure() {
    let root = Sandbox::new();
    let (base, seen, origin_task) = origin().await;
    let client = http();
    let proxy = production_proxy();
    let local = cached(&proxy, &root, &format!("{base}/movie.mp4?sig=corrupt-release"), "range_file").await;
    let expected = vec![b'a'; BLOCK_BYTES * 2];
    let filled = client.get(&local).header(header::RANGE, "bytes=0-2097151").send().await.unwrap().bytes().await.unwrap();
    assert_eq!(filled.as_ref(), expected.as_slice());
    let mut files = all_blob_files(&root);
    files.sort();
    assert_eq!(files.len(), 2);
    let mut corrupt = std::fs::read(&files[0]).unwrap();
    corrupt[4096] ^= 1;
    std::fs::write(&files[0], corrupt).unwrap();
    let rejected = client.get(&local).header(header::RANGE, "bytes=0-2097151").send().await.unwrap().bytes().await;
    assert!(rejected.as_ref().map_or(true, |b| b.len() < expected.len()), "corrupt body cannot succeed");
    let cache = proxy.playback_cache.lock().unwrap().as_ref().unwrap().1.clone();
    let end = tokio::time::Instant::now() + std::time::Duration::from_secs(2);
    while cache.snapshot().unwrap()["pinned_blocks"] != 0 {
        assert!(tokio::time::Instant::now() < end);
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    assert_eq!(cache.snapshot().unwrap()["used_bytes"], BLOCK_BYTES as u64,
        "failed RangeLease must stop returning the same corrupt block on every retry");
    let requests_before = seen.hits.lock().unwrap().len();
    let repaired = client.get(&local).header(header::RANGE, "bytes=0-2097151").send().await.unwrap().bytes().await.unwrap();
    assert_eq!(repaired.as_ref(), expected.as_slice());
    assert!(seen.hits.lock().unwrap().len() > requests_before);
    assert_eq!(std::fs::read(&files[0]).unwrap(), vec![b'a'; BLOCK_BYTES]);
    drop(cache);
    stop(proxy).await;
    origin_task.abort();
    let _ = origin_task.await;
}

fn extract_key_uri(manifest: &str) -> Option<String> {
    manifest.lines().find_map(|line| {
        let trimmed = line.trim();
        if !trimmed.starts_with("#EXT-X-KEY:") {
            return None;
        }
        let after = trimmed.split_once("URI=\"")?.1;
        Some(after.split('"').next()?.to_string())
    })
}

#[tokio::test]
async fn feedback_cache_aes128_vod_hls_caches_ciphertext_and_key_for_offline_reopen() {
    let key_bytes = b"0123456789abcdef";
    let cipher_with_iv = b"SYNTH_CIPHER_WITH_IV_0123456789!";
    let cipher_no_iv = b"SYNTH_CIPHER_NO_IV___9876543210!";
    let iv_literal = format!("0x{:032x}", 0x1234_u128);
    let iv_for_origin = iv_literal.clone();
    let hits = Arc::new(Mutex::new(Vec::<String>::new()));
    let seen = hits.clone();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let app = Router::new().fallback(move |request: axum::http::Request<Body>| {
        let seen = seen.clone();
        let iv_for_origin = iv_for_origin.clone();
        async move {
            seen.lock().unwrap().push(request.uri().to_string());
            match request.uri().path() {
                "/aes-iv.m3u8" => Response::builder()
                    .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                    .body(Body::from(format!(
                        "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin?tk=k1\",IV={iv_for_origin},KEYFORMAT=\"identity\"\n#EXTINF:6,\nenc0.ts?tk=s1\n#EXT-X-ENDLIST\n"
                    )))
                    .unwrap(),
                "/aes-noiv.m3u8" => Response::builder()
                    .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                    .body(Body::from(
                        "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin?tk=k2\"\n#EXTINF:6,\nenc1.ts?tk=s2\n#EXT-X-ENDLIST\n",
                    ))
                    .unwrap(),
                "/key.bin" => Response::builder()
                    .header(header::CONTENT_TYPE, "application/octet-stream")
                    .header(header::CONTENT_LENGTH, key_bytes.len().to_string())
                    .body(Body::from(key_bytes.as_slice()))
                    .unwrap(),
                "/enc0.ts" => Response::builder()
                    .header(header::CONTENT_TYPE, "video/mp2t")
                    .header(header::CONTENT_LENGTH, cipher_with_iv.len().to_string())
                    .body(Body::from(cipher_with_iv.as_slice()))
                    .unwrap(),
                "/enc1.ts" => Response::builder()
                    .header(header::CONTENT_TYPE, "video/mp2t")
                    .header(header::CONTENT_LENGTH, cipher_no_iv.len().to_string())
                    .body(Body::from(cipher_no_iv.as_slice()))
                    .unwrap(),
                _ => Response::builder()
                    .status(404)
                    .body(Body::empty())
                    .unwrap(),
            }
        }
    });
    let origin_task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });

    let root = Sandbox::new();
    let client = http();
    let proxy = production_proxy();

    let cases = [
        ("ep-aes-iv", "/aes-iv.m3u8?sig=r1", Some(iv_literal.as_str()), cipher_with_iv.as_slice()),
        ("ep-aes-noiv", "/aes-noiv.m3u8?sig=r2", None, cipher_no_iv.as_slice()),
    ];
    for (episode_id, path, _, expected_cipher) in cases {
        let mut id = identity();
        id.episode_id = episode_id.into();
        let registered = proxy
            .playback_cache_command(
                &root.0,
                &crate::registry::Registry::new(),
                "register",
                json!({
                    "identity": id,
                    "url": format!("{base}{path}"),
                    "kind": "vod_hls",
                    "headers": {},
                    "title": "AES Fixture",
                    "episode_title": episode_id,
                    "is_live": false,
                    "drm": false
                }),
            )
            .await
            .unwrap();
        let manifest = client
            .get(registered["url"].as_str().unwrap())
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap();
        let key_url = extract_key_uri(&manifest).expect("rewritten AES-128 key URI");
        let seg_url = first_media(&manifest);
        let key_resp = client.get(&key_url).send().await.unwrap();
        assert_eq!(key_resp.status(), 200);
        assert_eq!(key_resp.bytes().await.unwrap().as_ref(), key_bytes);
        let seg_resp = client.get(seg_url).send().await.unwrap();
        assert_eq!(seg_resp.status(), 200);
        assert_eq!(seg_resp.bytes().await.unwrap().as_ref(), expected_cipher);
    }
    assert_eq!(hits.lock().unwrap().len(), 6, "2 manifests + 2 keys + 2 encrypted segments");

    stop(proxy).await;
    origin_task.abort();
    let _ = origin_task.await;

    let offline = production_proxy();
    for (episode_id, path, expected_iv, expected_cipher) in cases {
        let mut id = identity();
        id.episode_id = episode_id.into();
        let mut id_json = json!(id);
        id_json.as_object_mut().unwrap().remove("variant_id");
        let reply = reopen_identity(&offline, &root, id_json).await;
        let cached_url = assert_reopen_hit(&reply, "vod_hls");
        let parsed_root = reqwest::Url::parse(&cached_url).unwrap();
        let token = parsed_root.path_segments().unwrap().nth(1).unwrap().to_string();
        let manifest_resp = client.get(&cached_url).send().await.unwrap();
        assert_eq!(manifest_resp.status(), 200);
        assert_eq!(manifest_resp.headers()["x-playback-cache"], "offline-leaf");
        let manifest = manifest_resp.text().await.unwrap();
        let key_line = manifest
            .lines()
            .find(|line| line.starts_with("#EXT-X-KEY:"))
            .expect("offline manifest must include AES-128 key line");
        let expected_prefix = format!(
            "#EXT-X-KEY:METHOD=AES-128,URI=\"http://127.0.0.1:{}/b/{token}/",
            offline.port()
        );
        assert!(key_line.starts_with(&expected_prefix), "unexpected key line: {key_line}");
        assert!(!key_line.contains("KEYFORMAT="), "optional identity KEYFORMAT should not leak");
        if let Some(iv) = expected_iv {
            assert!(key_line.ends_with(&format!(",IV={iv}")), "missing IV: {key_line}");
        } else {
            assert!(!key_line.contains(",IV="), "unexpected IV: {key_line}");
        }
        let key_url = extract_key_uri(&manifest).unwrap();
        let key_resp = client.get(&key_url).send().await.unwrap();
        assert_eq!(key_resp.status(), 200);
        assert_eq!(key_resp.headers()["x-playback-cache"], "hit");
        assert_eq!(key_resp.bytes().await.unwrap().as_ref(), key_bytes);

        let seg_url = first_media(&manifest);
        assert!(reqwest::Url::parse(seg_url).unwrap().path().starts_with("/b/"));
        let seg_resp = client.get(seg_url).send().await.unwrap();
        assert_eq!(seg_resp.status(), 200);
        assert_eq!(seg_resp.headers()["x-playback-cache"], "hit");
        assert_eq!(seg_resp.bytes().await.unwrap().as_ref(), expected_cipher);

        // Also verify offline_playlist fallback via registered root URL when origin is closed.
        let registered = offline
            .playback_cache_command(
                &root.0,
                &crate::registry::Registry::new(),
                "register",
                json!({
                    "identity": id,
                    "url": format!("{base}{path}"),
                    "kind": "vod_hls",
                    "headers": {},
                    "title": "AES Fixture",
                    "episode_title": episode_id,
                    "is_live": false,
                    "drm": false
                }),
            )
            .await
            .unwrap();
        let fallback_manifest = client
            .get(registered["url"].as_str().unwrap())
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap();
        let fallback_key = extract_key_uri(&fallback_manifest).unwrap();
        assert_eq!(
            client.get(&fallback_key).send().await.unwrap().bytes().await.unwrap().as_ref(),
            key_bytes
        );
        assert_eq!(
            client.get(first_media(&fallback_manifest)).send().await.unwrap().bytes().await.unwrap().as_ref(),
            expected_cipher
        );
    }
    assert_eq!(hits.lock().unwrap().len(), 6, "offline replay must never touch origin");
    stop(offline).await;
}

#[tokio::test]
async fn feedback_cache_hls_segment_complete_206_without_etag_and_disguised_mime_are_cached() {
    let ts_body = b"FULL_TS_SEG_0123";
    let png_body = b"FAKE_PNG_TS!";
    let html_body = b"<html>err</html>";
    let hits = Arc::new(Mutex::new(Vec::<String>::new()));
    let seen = hits.clone();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let app = Router::new().fallback(move |request: axum::http::Request<Body>| {
        let seen = seen.clone();
        async move {
            seen.lock().unwrap().push(request.uri().to_string());
            let range = request
                .headers()
                .get(header::RANGE)
                .and_then(|v| v.to_str().ok())
                .unwrap_or("")
                .to_string();
            match request.uri().path() {
                "/range206.m3u8" => Response::builder()
                    .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                    .body(Body::from(
                        "#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5,\nseg-206.ts\n#EXTINF:5,\nseg-img.png\n#EXTINF:5,\nseg-err.ts\n#EXT-X-ENDLIST\n",
                    ))
                    .unwrap(),
                "/seg-206.ts" => {
                    let total = ts_body.len();
                    let (start, end) = if range == "bytes=0-7" {
                        (0usize, 7usize)
                    } else {
                        (0usize, total - 1)
                    };
                    Response::builder()
                        .status(206)
                        .header(header::CONTENT_TYPE, "video/mp2t")
                        .header(header::ACCEPT_RANGES, "bytes")
                        .header(header::CONTENT_RANGE, format!("bytes {start}-{end}/{total}"))
                        .header(header::CONTENT_LENGTH, (end - start + 1).to_string())
                        .body(Body::from(ts_body[start..=end].to_vec()))
                        .unwrap()
                }
                "/seg-img.png" => {
                    let total = png_body.len();
                    Response::builder()
                        .status(206)
                        .header(header::CONTENT_TYPE, "image/png")
                        .header(header::ACCEPT_RANGES, "bytes")
                        .header(header::CONTENT_RANGE, format!("bytes 0-{}/{total}", total - 1))
                        .header(header::CONTENT_LENGTH, total.to_string())
                        .body(Body::from(png_body.as_slice()))
                        .unwrap()
                }
                "/seg-err.ts" => Response::builder()
                    .status(200)
                    .header(header::CONTENT_TYPE, "text/html")
                    .header(header::CONTENT_LENGTH, html_body.len().to_string())
                    .body(Body::from(html_body.as_slice()))
                    .unwrap(),
                _ => Response::builder().status(404).body(Body::empty()).unwrap(),
            }
        }
    });
    let origin_task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });

    let root = Sandbox::new();
    let client = http();
    let proxy = production_proxy();
    let local = cached(&proxy, &root, &format!("{base}/range206.m3u8"), "vod_hls").await;
    let manifest = client.get(&local).send().await.unwrap().text().await.unwrap();
    let segments: Vec<&str> = manifest
        .lines()
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .collect();
    assert_eq!(segments.len(), 3);

    // Partial subrange 206 without ETag must NOT be cached.
    let sub1 = client
        .get(segments[0])
        .header(header::RANGE, "bytes=0-7")
        .send()
        .await
        .unwrap();
    assert_eq!(sub1.status(), 206);
    assert!(sub1.headers().get("x-playback-cache").is_none());
    assert_eq!(sub1.bytes().await.unwrap().as_ref(), &ts_body[..8]);

    let sub2 = client
        .get(segments[0])
        .header(header::RANGE, "bytes=0-7")
        .send()
        .await
        .unwrap();
    assert_eq!(sub2.status(), 206);
    assert!(sub2.headers().get("x-playback-cache").is_none());
    assert_eq!(sub2.bytes().await.unwrap().as_ref(), &ts_body[..8]);

    // Complete 206 (Range: bytes=0-) without ETag MUST be cached.
    let full1 = client
        .get(segments[0])
        .header(header::RANGE, "bytes=0-")
        .send()
        .await
        .unwrap();
    assert_eq!(full1.status(), 206);
    assert!(full1.headers().get("x-playback-cache").is_none());
    assert_eq!(full1.bytes().await.unwrap().as_ref(), ts_body);

    let hits_before_ts_hit = hits.lock().unwrap().len();
    let full2 = client
        .get(segments[0])
        .header(header::RANGE, "bytes=0-")
        .send()
        .await
        .unwrap();
    assert_eq!(full2.status(), 206);
    assert_eq!(full2.headers()["x-playback-cache"], "hit");
    assert_eq!(full2.bytes().await.unwrap().as_ref(), ts_body);
    assert_eq!(hits.lock().unwrap().len(), hits_before_ts_hit);

    // Disguised image/png MIME with complete 206 without ETag MUST be cached.
    let img1 = client
        .get(segments[1])
        .header(header::RANGE, "bytes=0-")
        .send()
        .await
        .unwrap();
    assert_eq!(img1.status(), 206);
    assert_eq!(img1.bytes().await.unwrap().as_ref(), png_body);

    let hits_before_img_hit = hits.lock().unwrap().len();
    let img2 = client
        .get(segments[1])
        .header(header::RANGE, "bytes=0-")
        .send()
        .await
        .unwrap();
    assert_eq!(img2.status(), 206);
    assert_eq!(img2.headers()["x-playback-cache"], "hit");
    assert_eq!(img2.bytes().await.unwrap().as_ref(), png_body);
    assert_eq!(hits.lock().unwrap().len(), hits_before_img_hit);

    // text/html error page must NEVER be cached even when whitelisted as a segment URL.
    let err1 = client.get(segments[2]).send().await.unwrap();
    assert_eq!(err1.status(), 200);
    assert_eq!(err1.bytes().await.unwrap().as_ref(), html_body);
    let hits_before_err2 = hits.lock().unwrap().len();
    let err2 = client.get(segments[2]).send().await.unwrap();
    assert!(err2.headers().get("x-playback-cache").is_none());
    assert_eq!(err2.bytes().await.unwrap().as_ref(), html_body);
    assert_eq!(hits.lock().unwrap().len(), hits_before_err2 + 1);

    stop(proxy).await;
    origin_task.abort();
    let _ = origin_task.await;
}

#[tokio::test]
async fn feedback_cache_online_vod_hls_hits_partial_episode_across_changed_signed_queries() {
    let key_bytes = b"fedcba9876543210";
    let part1_bytes = b"SEGMENT_ONE_PAYLOAD";
    let part2_bytes = b"SEGMENT_TWO_PAYLOAD";
    let hits = Arc::new(Mutex::new(Vec::<String>::new()));
    let seen = hits.clone();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let app = Router::new().fallback(move |request: axum::http::Request<Body>| {
        let seen = seen.clone();
        async move {
            let full = request.uri().to_string();
            seen.lock().unwrap().push(full.clone());
            match request.uri().path() {
                "/two-seg.m3u8" => {
                    let sign = if full.contains("sign=v2") { "v2" } else { "v1" };
                    Response::builder()
                        .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                        .body(Body::from(format!(
                            "#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXT-X-KEY:METHOD=AES-128,URI=\"shared-key.bin?sign=k-{sign}\"\n#EXTINF:5,\npart1.ts?sign=p1-{sign}\n#EXTINF:5,\npart2.ts?sign=p2-{sign}\n#EXT-X-ENDLIST\n"
                        )))
                        .unwrap()
                }
                "/shared-key.bin" => Response::builder()
                    .header(header::CONTENT_TYPE, "application/octet-stream")
                    .header(header::CONTENT_LENGTH, key_bytes.len().to_string())
                    .body(Body::from(key_bytes.as_slice()))
                    .unwrap(),
                "/part1.ts" => Response::builder()
                    .header(header::CONTENT_TYPE, "video/mp2t")
                    .header(header::CONTENT_LENGTH, part1_bytes.len().to_string())
                    .body(Body::from(part1_bytes.as_slice()))
                    .unwrap(),
                "/part2.ts" => Response::builder()
                    .header(header::CONTENT_TYPE, "video/mp2t")
                    .header(header::CONTENT_LENGTH, part2_bytes.len().to_string())
                    .body(Body::from(part2_bytes.as_slice()))
                    .unwrap(),
                _ => Response::builder().status(404).body(Body::empty()).unwrap(),
            }
        }
    });
    let origin_task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });

    let root = Sandbox::new();
    let client = http();

    // First session: fetch manifest, key, and only segment 1 (episode stays incomplete).
    let proxy1 = production_proxy();
    let local1 = cached(&proxy1, &root, &format!("{base}/two-seg.m3u8?sign=v1"), "vod_hls").await;
    let m1 = client.get(&local1).send().await.unwrap().text().await.unwrap();
    let k1 = extract_key_uri(&m1).unwrap();
    let segs1: Vec<&str> = m1.lines().filter(|l| !l.is_empty() && !l.starts_with('#')).collect();
    assert_eq!(segs1.len(), 2);
    assert_eq!(client.get(&k1).send().await.unwrap().bytes().await.unwrap().as_ref(), key_bytes);
    assert_eq!(client.get(segs1[0]).send().await.unwrap().bytes().await.unwrap().as_ref(), part1_bytes);
    assert_reopen_miss(&reopen_identity(&proxy1, &root, json!(identity())).await);
    stop(proxy1).await;

    // Second session: same episode identity with refreshed ?sign=v2 query params.
    let proxy2 = production_proxy();
    let local2 = cached(&proxy2, &root, &format!("{base}/two-seg.m3u8?sign=v2"), "vod_hls").await;
    let m2_resp = client.get(&local2).send().await.unwrap();
    assert!(m2_resp.headers().get("x-playback-cache").is_none(), "online manifest must still refresh from origin");
    let m2 = m2_resp.text().await.unwrap();
    let k2 = extract_key_uri(&m2).unwrap();
    let segs2: Vec<&str> = m2.lines().filter(|l| !l.is_empty() && !l.starts_with('#')).collect();
    assert_eq!(segs2.len(), 2);
    assert!(k2.contains("sign=k-v2") && segs2[0].contains("sign=p1-v2") && segs2[1].contains("sign=p2-v2"));

    let hits_before_reuse = hits.lock().unwrap().len();
    let key_hit = client.get(&k2).send().await.unwrap();
    assert_eq!(key_hit.status(), 200);
    assert_eq!(key_hit.headers()["x-playback-cache"], "hit");
    assert_eq!(key_hit.bytes().await.unwrap().as_ref(), key_bytes);

    let seg1_hit = client.get(segs2[0]).send().await.unwrap();
    assert_eq!(seg1_hit.status(), 200);
    assert_eq!(seg1_hit.headers()["x-playback-cache"], "hit");
    assert_eq!(seg1_hit.bytes().await.unwrap().as_ref(), part1_bytes);
    assert_eq!(
        hits.lock().unwrap().len(),
        hits_before_reuse,
        "cached key and segment 1 must hit local disk cache even after ?sign= changed"
    );

    // Segment 2 was never cached: must fetch from origin and then complete the episode.
    let seg2_miss = client.get(segs2[1]).send().await.unwrap();
    assert_eq!(seg2_miss.status(), 200);
    assert!(seg2_miss.headers().get("x-playback-cache").is_none());
    assert_eq!(seg2_miss.bytes().await.unwrap().as_ref(), part2_bytes);
    assert_eq!(hits.lock().unwrap().len(), hits_before_reuse + 1);

    // Now that segment 2 is also cached, full offline reopen succeeds without origin.
    stop(proxy2).await;
    origin_task.abort();
    let _ = origin_task.await;

    let offline = production_proxy();
    let reopened = reopen_identity(&offline, &root, json!(identity())).await;
    let offline_url = assert_reopen_hit(&reopened, "vod_hls");
    let offline_manifest = client.get(&offline_url).send().await.unwrap().text().await.unwrap();
    let offline_key = extract_key_uri(&offline_manifest).unwrap();
    let offline_segs: Vec<&str> = offline_manifest
        .lines()
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .collect();
    assert_eq!(offline_segs.len(), 2);
    assert_eq!(client.get(&offline_key).send().await.unwrap().bytes().await.unwrap().as_ref(), key_bytes);
    assert_eq!(client.get(offline_segs[0]).send().await.unwrap().bytes().await.unwrap().as_ref(), part1_bytes);
    assert_eq!(client.get(offline_segs[1]).send().await.unwrap().bytes().await.unwrap().as_ref(), part2_bytes);
    stop(offline).await;
}

#[tokio::test]
async fn feedback_cache_vod_hls_locator_isolation_key_limits_and_legacy_schema() {
    // 1. Legacy index.sqlite without auth_hash opens cleanly and migrates idempotently.
    let legacy_root = Sandbox::new();
    let cache_dir = legacy_root.0.join("playback-cache-v1");
    std::fs::create_dir_all(cache_dir.join("blocks")).unwrap();
    {
        let db = rusqlite::Connection::open(cache_dir.join("index.sqlite")).unwrap();
        db.execute_batch(
            "CREATE TABLE settings (key TEXT PRIMARY KEY, value INTEGER NOT NULL);
             INSERT INTO settings VALUES ('enabled',1);
             INSERT INTO settings VALUES ('limit_bytes',5368709120);
             CREATE TABLE content (key TEXT PRIMARY KEY, title TEXT NOT NULL, episode_title TEXT NOT NULL);
             CREATE TABLE resources (
                 key TEXT PRIMARY KEY, content_key TEXT NOT NULL, kind TEXT NOT NULL,
                 content_type TEXT NOT NULL, total_bytes INTEGER NOT NULL,
                 validator TEXT NOT NULL, effective_locator TEXT NOT NULL, strong INTEGER NOT NULL, complete INTEGER NOT NULL,
                 start_ms INTEGER, end_ms INTEGER);
             CREATE TABLE aliases (key TEXT PRIMARY KEY, resource_key TEXT NOT NULL);
             CREATE TABLE blocks (
                 id INTEGER PRIMARY KEY AUTOINCREMENT, resource_key TEXT NOT NULL,
                 start INTEGER NOT NULL, bytes INTEGER NOT NULL, digest TEXT NOT NULL,
                 name TEXT NOT NULL UNIQUE, UNIQUE(resource_key,start,bytes));
             CREATE TABLE reopen_bindings (
                 identity_key TEXT NOT NULL, variant_key TEXT NOT NULL, content_key TEXT NOT NULL,
                 root_key TEXT NOT NULL, kind TEXT NOT NULL,
                 PRIMARY KEY(identity_key,variant_key,content_key,root_key,kind));
             CREATE TABLE reopen_leaves (
                 content_key TEXT NOT NULL, root_key TEXT NOT NULL, leaf_key TEXT NOT NULL,
                 PRIMARY KEY(content_key,root_key,leaf_key));",
        )
        .unwrap();
    }
    let migrated = DiskCache::open(&legacy_root.0).unwrap();
    assert!(migrated.enabled());
    drop(migrated);

    // 2. Shared-path query segments must never cross-hit, different headers never share locator hits,
    //    and key responses accept complete 206/text/plain up to 64 bytes while rejecting >64 bytes.
    let key_bytes = b"0123456789abcdef";
    let oversize_key = vec![b'K'; 65];
    let hits = Arc::new(Mutex::new(Vec::<String>::new()));
    let seen = hits.clone();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let app = Router::new().fallback(move |request: axum::http::Request<Body>| {
        let seen = seen.clone();
        let oversize_key = oversize_key.clone();
        async move {
            let full = request.uri().to_string();
            seen.lock().unwrap().push(full.clone());
            match request.uri().path() {
                "/query-segs.m3u8" => Response::builder()
                    .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                    .body(Body::from(
                        "#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXT-X-KEY:METHOD=AES-128,URI=\"key206.txt\"\n#EXTINF:5,\nseg?idx=1\n#EXTINF:5,\nseg?idx=2\n#EXT-X-ENDLIST\n",
                    ))
                    .unwrap(),
                "/key206.txt" => Response::builder()
                    .status(206)
                    .header(header::CONTENT_TYPE, "text/plain")
                    .header(header::CONTENT_RANGE, format!("bytes 0-{}/{}", key_bytes.len() - 1, key_bytes.len()))
                    .header(header::CONTENT_LENGTH, key_bytes.len().to_string())
                    .body(Body::from(key_bytes.as_slice()))
                    .unwrap(),
                "/oversize-key.m3u8" => Response::builder()
                    .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                    .body(Body::from(
                        "#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXT-X-KEY:METHOD=AES-128,URI=\"bigkey.bin\"\n#EXTINF:5,\nseg-single.ts\n#EXT-X-ENDLIST\n",
                    ))
                    .unwrap(),
                "/bigkey.bin" => Response::builder()
                    .header(header::CONTENT_TYPE, "application/octet-stream")
                    .header(header::CONTENT_LENGTH, oversize_key.len().to_string())
                    .body(Body::from(oversize_key))
                    .unwrap(),
                "/seg-single.ts" => Response::builder()
                    .header(header::CONTENT_TYPE, "video/mp2t")
                    .header(header::CONTENT_LENGTH, "4")
                    .body(Body::from("BODY"))
                    .unwrap(),
                "/seg" => {
                    let body = if full.contains("idx=2") { "SEG2" } else { "SEG1" };
                    Response::builder()
                        .header(header::CONTENT_TYPE, "video/mp2t")
                        .header(header::CONTENT_LENGTH, body.len().to_string())
                        .body(Body::from(body))
                        .unwrap()
                }
                "/auth-seg.m3u8" => {
                    let sign = if full.contains("sign=2") { "2" } else { "1" };
                    Response::builder()
                        .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                        .body(Body::from(format!(
                            "#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5,\npriv.ts?sign={sign}\n#EXT-X-ENDLIST\n"
                        )))
                        .unwrap()
                }
                "/priv.ts" => {
                    let auth = request
                        .headers()
                        .get(header::AUTHORIZATION)
                        .and_then(|v| v.to_str().ok())
                        .unwrap_or("none");
                    let body = if auth == "Bearer A" { "AUTH_A" } else { "AUTH_B" };
                    Response::builder()
                        .header(header::CONTENT_TYPE, "video/mp2t")
                        .header(header::CONTENT_LENGTH, body.len().to_string())
                        .body(Body::from(body))
                        .unwrap()
                }
                _ => Response::builder().status(404).body(Body::empty()).unwrap(),
            }
        }
    });
    let origin_task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });

    let root = Sandbox::new();
    let client = http();
    let proxy = production_proxy();

    // Shared-path query segments & 206 text/plain key
    let local = cached(&proxy, &root, &format!("{base}/query-segs.m3u8"), "vod_hls").await;
    let manifest = client.get(&local).send().await.unwrap().text().await.unwrap();
    let key_url = extract_key_uri(&manifest).unwrap();
    let segs: Vec<&str> = manifest.lines().filter(|l| !l.is_empty() && !l.starts_with('#')).collect();
    assert_eq!(segs.len(), 2);
    let k1 = client.get(&key_url).header(header::RANGE, "bytes=0-").send().await.unwrap();
    assert_eq!(k1.status(), 206);
    assert_eq!(k1.bytes().await.unwrap().as_ref(), key_bytes);
    let before_k2 = hits.lock().unwrap().len();
    let k2 = client.get(&key_url).header(header::RANGE, "bytes=0-").send().await.unwrap();
    assert_eq!(k2.headers()["x-playback-cache"], "hit");
    assert_eq!(k2.bytes().await.unwrap().as_ref(), key_bytes);
    assert_eq!(hits.lock().unwrap().len(), before_k2);
    assert_eq!(client.get(segs[0]).send().await.unwrap().text().await.unwrap(), "SEG1");
    assert_eq!(client.get(segs[1]).send().await.unwrap().text().await.unwrap(), "SEG2");

    // Oversize (>64 bytes) key must not be cached
    let mut id_over = identity();
    id_over.episode_id = "ep-over".into();
    let over_local = proxy
        .playback_cache_command(
            &root.0,
            &crate::registry::Registry::new(),
            "register",
            json!({
                "identity": id_over,
                "url": format!("{base}/oversize-key.m3u8"),
                "kind": "vod_hls",
                "headers": {},
                "title": "Over",
                "episode_title": "1",
                "is_live": false,
                "drm": false
            }),
        )
        .await
        .unwrap()["url"]
        .as_str()
        .unwrap()
        .to_string();
    let over_m = client.get(&over_local).send().await.unwrap().text().await.unwrap();
    let over_key = extract_key_uri(&over_m).unwrap();
    assert_eq!(client.get(&over_key).send().await.unwrap().bytes().await.unwrap().len(), 65);
    let before_over2 = hits.lock().unwrap().len();
    let over_k2 = client.get(&over_key).send().await.unwrap();
    assert!(over_k2.headers().get("x-playback-cache").is_none());
    assert_eq!(over_k2.bytes().await.unwrap().len(), 65);
    assert_eq!(hits.lock().unwrap().len(), before_over2 + 1);

    // Different headers under the same content_key must not cross-hit locator cache
    let mut id_auth = identity();
    id_auth.episode_id = "ep-auth".into();
    let local_a = proxy
        .playback_cache_command(
            &root.0,
            &crate::registry::Registry::new(),
            "register",
            json!({
                "identity": id_auth,
                "url": format!("{base}/auth-seg.m3u8?sign=1"),
                "kind": "vod_hls",
                "headers": {"Authorization": "Bearer A"},
                "title": "Auth",
                "episode_title": "1",
                "is_live": false,
                "drm": false
            }),
        )
        .await
        .unwrap()["url"]
        .as_str()
        .unwrap()
        .to_string();
    let ma = client.get(&local_a).send().await.unwrap().text().await.unwrap();
    assert_eq!(client.get(first_media(&ma)).send().await.unwrap().text().await.unwrap(), "AUTH_A");

    let local_b = proxy
        .playback_cache_command(
            &root.0,
            &crate::registry::Registry::new(),
            "register",
            json!({
                "identity": id_auth,
                "url": format!("{base}/auth-seg.m3u8?sign=2"),
                "kind": "vod_hls",
                "headers": {"Authorization": "Bearer B"},
                "title": "Auth",
                "episode_title": "1",
                "is_live": false,
                "drm": false
            }),
        )
        .await
        .unwrap()["url"]
        .as_str()
        .unwrap()
        .to_string();
    let mb = client.get(&local_b).send().await.unwrap().text().await.unwrap();
    let resp_b = client.get(first_media(&mb)).send().await.unwrap();
    assert!(resp_b.headers().get("x-playback-cache").is_none());
    assert_eq!(resp_b.text().await.unwrap(), "AUTH_B");

    stop(proxy).await;
    origin_task.abort();
    let _ = origin_task.await;
}

#[tokio::test]
async fn feedback_cache_chunked_aes128_key_without_content_length_caches_and_reopens() {
    let key_bytes = b"0123456789abcdef";
    let seg_bytes = b"CIPHERTEXT_SEGMENT_CHUNKED_KEY";
    let hits = Arc::new(Mutex::new(Vec::<String>::new()));
    let seen = hits.clone();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let app = Router::new().fallback(move |request: axum::http::Request<Body>| {
        let seen = seen.clone();
        async move {
            let path = request.uri().path().to_string();
            let full = request.uri().to_string();
            seen.lock().unwrap().push(full);
            match path.as_str() {
                "/chunked.m3u8" => {
                    let body = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-KEY:METHOD=AES-128,URI=\"/chunked.key\"\n#EXTINF:5,\n/chunked.ts\n#EXT-X-ENDLIST\n";
                    Response::builder()
                        .status(200)
                        .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                        .body(Body::from(body))
                        .unwrap()
                }
                "/chunked.key" => {
                    let (tx, rx) = mpsc::channel::<Result<Bytes, std::io::Error>>(2);
                    tokio::spawn(async move {
                        let _ = tx.send(Ok(Bytes::from_static(&key_bytes[..8]))).await;
                        let _ = tx.send(Ok(Bytes::from_static(&key_bytes[8..]))).await;
                    });
                    Response::builder()
                        .status(200)
                        .header(header::CONTENT_TYPE, "application/octet-stream")
                        .body(Body::from_stream(ChannelStream { rx }))
                        .unwrap()
                }
                "/chunked.ts" => Response::builder()
                    .status(200)
                    .header(header::CONTENT_TYPE, "video/mp2t")
                    .header(header::CONTENT_LENGTH, seg_bytes.len().to_string())
                    .body(Body::from(seg_bytes.as_slice()))
                    .unwrap(),
                _ => Response::builder().status(404).body(Body::empty()).unwrap(),
            }
        }
    });
    let origin_task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });

    let root = Sandbox::new();
    let client = http();
    let proxy = production_proxy();
    let id = CacheIdentity {
        episode_id: "chunked-key-ep".into(),
        ..identity()
    };
    let local1 = proxy
        .playback_cache_command(
            &root.0,
            &crate::registry::Registry::new(),
            "register",
            json!({
                "identity": id,
                "url": format!("{base}/chunked.m3u8?sign=1"),
                "kind": "vod_hls",
                "headers": {},
                "title": "ChunkedKey",
                "episode_title": "1",
                "is_live": false,
                "drm": false
            }),
        )
        .await
        .unwrap()["url"]
        .as_str()
        .unwrap()
        .to_string();
    let m1 = client.get(&local1).send().await.unwrap().text().await.unwrap();
    let key_u1 = m1
        .lines()
        .find_map(|l| l.strip_prefix("#EXT-X-KEY:"))
        .and_then(|a| a.split("URI=\"").nth(1))
        .and_then(|s| s.split('"').next())
        .unwrap();
    let seg_u1 = first_media(&m1);
    assert_eq!(client.get(key_u1).send().await.unwrap().bytes().await.unwrap().as_ref(), key_bytes);
    assert_eq!(client.get(seg_u1).send().await.unwrap().bytes().await.unwrap().as_ref(), seg_bytes);

    let hits_after_first = hits.lock().unwrap().len();
    let local2 = proxy
        .playback_cache_command(
            &root.0,
            &crate::registry::Registry::new(),
            "register",
            json!({
                "identity": id,
                "url": format!("{base}/chunked.m3u8?sign=2"),
                "kind": "vod_hls",
                "headers": {},
                "title": "ChunkedKey",
                "episode_title": "1",
                "is_live": false,
                "drm": false
            }),
        )
        .await
        .unwrap()["url"]
        .as_str()
        .unwrap()
        .to_string();
    let m2 = client.get(&local2).send().await.unwrap().text().await.unwrap();
    let key_u2 = m2
        .lines()
        .find_map(|l| l.strip_prefix("#EXT-X-KEY:"))
        .and_then(|a| a.split("URI=\"").nth(1))
        .and_then(|s| s.split('"').next())
        .unwrap();
    let key_resp2 = client.get(key_u2).send().await.unwrap();
    assert_eq!(key_resp2.headers()["x-playback-cache"], "hit");
    assert_eq!(key_resp2.bytes().await.unwrap().as_ref(), key_bytes);
    assert_eq!(hits.lock().unwrap().len(), hits_after_first + 1);

    stop(proxy).await;
    origin_task.abort();
    let _ = origin_task.await;

    let offline = production_proxy();
    let reopen = reopen_identity(&offline, &root, json!(id)).await;
    let cached_m3u8 = assert_reopen_hit(&reopen, "vod_hls");
    let m_off = client.get(cached_m3u8).send().await.unwrap().text().await.unwrap();
    let key_off = m_off
        .lines()
        .find_map(|l| l.strip_prefix("#EXT-X-KEY:"))
        .and_then(|a| a.split("URI=\"").nth(1))
        .and_then(|s| s.split('"').next())
        .unwrap();
    assert_eq!(client.get(key_off).send().await.unwrap().bytes().await.unwrap().as_ref(), key_bytes);
    assert_eq!(client.get(first_media(&m_off)).send().await.unwrap().bytes().await.unwrap().as_ref(), seg_bytes);
    stop(offline).await;
}

#[tokio::test]
async fn feedback_cache_extensionless_m3u8_range_file_auto_upgrades_to_vod_hls_and_reuses_signed_cache() {
    let key_bytes = b"0123456789abcdef";
    let seg1_bytes = b"EXTLESS_HLS_SEG_ONE_PAYLOAD_DATA";
    let seg2_bytes = b"EXTLESS_HLS_SEG_TWO_PAYLOAD_DATA";
    let hits = Arc::new(Mutex::new(Vec::<String>::new()));
    let seen = hits.clone();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let app = Router::new().fallback(move |request: axum::http::Request<Body>| {
        let seen = seen.clone();
        async move {
            let full = request.uri().to_string();
            let path = request.uri().path().to_string();
            let has_range = request.headers().contains_key(header::RANGE);
            seen.lock().unwrap().push(full.clone());
            match path.as_str() {
                "/m3u8/68073" => {
                    let sign = if full.contains("sign=b") { "b" } else { "a" };
                    let body = format!(
                        "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n#EXT-X-KEY:METHOD=AES-128,URI=\"/keys/ep68073.key?sign={sign}\"\n#EXTINF:6.0,\n/segs/68073/0001.ts?sign={sign}\n#EXTINF:6.0,\n/segs/68073/0002.ts?sign={sign}\n#EXT-X-ENDLIST\n"
                    );
                    if has_range {
                        Response::builder()
                            .status(206)
                            .header(header::CONTENT_TYPE, "text/plain")
                            .header(
                                header::CONTENT_RANGE,
                                format!("bytes 0-{}/{}", body.len() - 1, body.len()),
                            )
                            .header(header::CONTENT_LENGTH, body.len().to_string())
                            .body(Body::from(body))
                            .unwrap()
                    } else {
                        Response::builder()
                            .status(200)
                            .header(header::CONTENT_TYPE, "text/plain")
                            .header(header::CONTENT_LENGTH, body.len().to_string())
                            .body(Body::from(body))
                            .unwrap()
                    }
                }
                "/keys/ep68073.key" => {
                    if has_range {
                        Response::builder()
                            .status(206)
                            .header(header::CONTENT_TYPE, "application/octet-stream")
                            .header(
                                header::CONTENT_RANGE,
                                format!("bytes 0-{}/{}", key_bytes.len() - 1, key_bytes.len()),
                            )
                            .header(header::CONTENT_LENGTH, key_bytes.len().to_string())
                            .body(Body::from(key_bytes.as_slice()))
                            .unwrap()
                    } else {
                        Response::builder()
                            .status(200)
                            .header(header::CONTENT_TYPE, "application/octet-stream")
                            .header(header::CONTENT_LENGTH, key_bytes.len().to_string())
                            .body(Body::from(key_bytes.as_slice()))
                            .unwrap()
                    }
                }
                "/segs/68073/0001.ts" => {
                    if has_range {
                        Response::builder()
                            .status(206)
                            .header(header::CONTENT_TYPE, "video/mp2t")
                            .header(
                                header::CONTENT_RANGE,
                                format!("bytes 0-{}/{}", seg1_bytes.len() - 1, seg1_bytes.len()),
                            )
                            .header(header::CONTENT_LENGTH, seg1_bytes.len().to_string())
                            .body(Body::from(seg1_bytes.as_slice()))
                            .unwrap()
                    } else {
                        Response::builder()
                            .status(200)
                            .header(header::CONTENT_TYPE, "video/mp2t")
                            .header(header::CONTENT_LENGTH, seg1_bytes.len().to_string())
                            .body(Body::from(seg1_bytes.as_slice()))
                            .unwrap()
                    }
                }
                "/segs/68073/0002.ts" => Response::builder()
                    .status(200)
                    .header(header::CONTENT_TYPE, "video/mp2t")
                    .header(header::CONTENT_LENGTH, seg2_bytes.len().to_string())
                    .body(Body::from(seg2_bytes.as_slice()))
                    .unwrap(),
                "/m3u8/live-no-endlist" => Response::builder()
                    .status(200)
                    .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                    .body(Body::from("#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\n/segs/68073/0001.ts\n"))
                    .unwrap(),
                "/m3u8/drm-sample" => Response::builder()
                    .status(200)
                    .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                    .body(Body::from(
                        "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"/keys/ep68073.key\"\n#EXTINF:6,\n/segs/68073/0001.ts\n#EXT-X-ENDLIST\n",
                    ))
                    .unwrap(),
                "/m3u8/byterange" => Response::builder()
                    .status(200)
                    .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                    .body(Body::from(
                        "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\n#EXT-X-BYTERANGE:16@0\n/segs/68073/0001.ts\n#EXT-X-ENDLIST\n",
                    ))
                    .unwrap(),
                _ => Response::builder().status(404).body(Body::empty()).unwrap(),
            }
        }
    });
    let origin_task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });

    let root = Sandbox::new();
    let client = http();
    let id = CacheIdentity {
        episode_id: "extless-hls-ep1".into(),
        ..identity()
    };

    // 1. 首次以 range_file 登记无 .m3u8 后缀点播 AES-128 HLS（/m3u8/68073?sign=a）
    let proxy1 = production_proxy();
    let local1 = proxy1
        .playback_cache_command(
            &root.0,
            &crate::registry::Registry::new(),
            "register",
            json!({
                "identity": id,
                "url": format!("{base}/m3u8/68073?sign=a"),
                "kind": "range_file",
                "headers": {},
                "title": "FixtureShow",
                "episode_title": "1",
                "is_live": false,
                "drm": false
            }),
        )
        .await
        .unwrap()["url"]
        .as_str()
        .unwrap()
        .to_string();

    // 模拟播放器带 Range: bytes=0- 打开无后缀 URL：须识别为清单、改写并自动升级 vod_hls
    let m1_resp = client
        .get(&local1)
        .header(header::RANGE, "bytes=0-")
        .send()
        .await
        .unwrap();
    assert_eq!(m1_resp.status(), 200);
    assert_eq!(m1_resp.headers()[header::CONTENT_TYPE], "application/vnd.apple.mpegurl");
    let m1 = m1_resp.text().await.unwrap();
    let k1 = extract_key_uri(&m1).unwrap();
    let segs1: Vec<&str> = m1.lines().filter(|l| !l.is_empty() && !l.starts_with('#')).collect();
    assert_eq!(segs1.len(), 2);

    // 仅拉取 key 和分片 1（均带 Range: bytes=0- 返回完整 206），分片 2 未拉取
    let k1_resp = client.get(&k1).header(header::RANGE, "bytes=0-").send().await.unwrap();
    assert_eq!(k1_resp.status(), 206);
    assert_eq!(k1_resp.bytes().await.unwrap().as_ref(), key_bytes);
    let s1_resp = client.get(segs1[0]).header(header::RANGE, "bytes=0-").send().await.unwrap();
    assert_eq!(s1_resp.status(), 206);
    assert_eq!(s1_resp.bytes().await.unwrap().as_ref(), seg1_bytes);

    // 未看完（缺分片 2）时 reopen 必须严格按离线完整度契约返回 miss
    assert_reopen_miss(&reopen_identity(&proxy1, &root, json!(id)).await);
    stop(proxy1).await;

    // 2. 第二次换 ?sign=b 仍以 range_file 登记：升级 vod_hls 后，已落盘 key 与分片 1 零回源命中
    let proxy2 = production_proxy();
    let local2 = proxy2
        .playback_cache_command(
            &root.0,
            &crate::registry::Registry::new(),
            "register",
            json!({
                "identity": id,
                "url": format!("{base}/m3u8/68073?sign=b"),
                "kind": "range_file",
                "headers": {},
                "title": "FixtureShow",
                "episode_title": "1",
                "is_live": false,
                "drm": false
            }),
        )
        .await
        .unwrap()["url"]
        .as_str()
        .unwrap()
        .to_string();

    let m2 = client.get(&local2).send().await.unwrap().text().await.unwrap();
    let k2 = extract_key_uri(&m2).unwrap();
    let segs2: Vec<&str> = m2.lines().filter(|l| !l.is_empty() && !l.starts_with('#')).collect();
    assert_eq!(segs2.len(), 2);
    assert!(k2.contains("sign=b") && segs2[0].contains("sign=b"));

    let hits_before_reuse = hits.lock().unwrap().len();
    // Range: bytes=0- 与无 Range 均零回源命中
    let k2_hit = client.get(&k2).header(header::RANGE, "bytes=0-").send().await.unwrap();
    assert_eq!(k2_hit.status(), 206);
    assert_eq!(k2_hit.headers()["x-playback-cache"], "hit");
    assert_eq!(k2_hit.bytes().await.unwrap().as_ref(), key_bytes);

    let s1_range_hit = client.get(segs2[0]).header(header::RANGE, "bytes=0-").send().await.unwrap();
    assert_eq!(s1_range_hit.status(), 206);
    assert_eq!(s1_range_hit.headers()["x-playback-cache"], "hit");
    assert_eq!(s1_range_hit.bytes().await.unwrap().as_ref(), seg1_bytes);

    let s1_full_hit = client.get(segs2[0]).send().await.unwrap();
    assert_eq!(s1_full_hit.status(), 200);
    assert_eq!(s1_full_hit.headers()["x-playback-cache"], "hit");
    assert_eq!(s1_full_hit.bytes().await.unwrap().as_ref(), seg1_bytes);

    assert_eq!(
        hits.lock().unwrap().len(),
        hits_before_reuse,
        "换 ?sign=b 后已缓存 key 和分片 1 必须零回源命中"
    );

    // 未缓存的分片 2 不得伪造命中：回源拉取并落盘补齐整集
    let s2_miss = client.get(segs2[1]).send().await.unwrap();
    assert_eq!(s2_miss.status(), 200);
    assert!(s2_miss.headers().get("x-playback-cache").is_none());
    assert_eq!(s2_miss.bytes().await.unwrap().as_ref(), seg2_bytes);
    assert_eq!(hits.lock().unwrap().len(), hits_before_reuse + 1);

    // 3. 直播/DRM/BYTERANGE 无后缀清单不得误升级或落盘
    for (suffix, ep) in [
        ("/m3u8/live-no-endlist", "extless-live"),
        ("/m3u8/drm-sample", "extless-drm"),
        ("/m3u8/byterange", "extless-br"),
    ] {
        let rej_id = CacheIdentity {
            episode_id: ep.into(),
            ..identity()
        };
        let rej_local = proxy2
            .playback_cache_command(
                &root.0,
                &crate::registry::Registry::new(),
                "register",
                json!({
                    "identity": rej_id,
                    "url": format!("{base}{suffix}"),
                    "kind": "range_file",
                    "headers": {},
                    "title": "FixtureReject",
                    "episode_title": ep,
                    "is_live": false,
                    "drm": false
                }),
            )
            .await
            .unwrap()["url"]
            .as_str()
            .unwrap()
            .to_string();
        let rm = client.get(&rej_local).send().await.unwrap().text().await.unwrap();
        let seg_url = first_media(&rm);
        assert_eq!(client.get(seg_url).send().await.unwrap().bytes().await.unwrap().as_ref(), seg1_bytes);
        let hits_before = hits.lock().unwrap().len();
        let second = client.get(seg_url).send().await.unwrap();
        assert!(second.headers().get("x-playback-cache").is_none(), "{ep} 不得被误升级缓存");
        assert_eq!(hits.lock().unwrap().len(), hits_before + 1);
        assert_reopen_miss(&reopen_identity(&proxy2, &root, json!(rej_id)).await);
    }

    // 4. 整集已齐后关闭上游，离线 reopen 完整命中 vod_hls
    stop(proxy2).await;
    origin_task.abort();
    let _ = origin_task.await;

    let offline = production_proxy();
    let reopened = reopen_identity(&offline, &root, json!(id)).await;
    let offline_url = assert_reopen_hit(&reopened, "vod_hls");
    let offline_m = client.get(offline_url).send().await.unwrap().text().await.unwrap();
    let offline_k = extract_key_uri(&offline_m).unwrap();
    let offline_segs: Vec<&str> = offline_m
        .lines()
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .collect();
    assert_eq!(offline_segs.len(), 2);
    assert_eq!(client.get(&offline_k).send().await.unwrap().bytes().await.unwrap().as_ref(), key_bytes);
    assert_eq!(client.get(offline_segs[0]).send().await.unwrap().bytes().await.unwrap().as_ref(), seg1_bytes);
    assert_eq!(client.get(offline_segs[1]).send().await.unwrap().bytes().await.unwrap().as_ref(), seg2_bytes);
    stop(offline).await;
}

#[tokio::test]
async fn same_session_vod_manifest_repeat_hits_memory_cache_while_new_session_refreshes() {
    let manifest_hits = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let manifest_hits_ref = manifest_hits.clone();
    let app = Router::new().route(
        "/m.php",
        get(move || {
            let hits = manifest_hits_ref.clone();
            async move {
                let n = hits.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1;
                (
                    [(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")],
                    format!("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\nseg1.ts?v={n}\n#EXT-X-ENDLIST\n"),
                )
            }
        }),
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let origin_task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });
    let root = Sandbox::new();
    let client = http();

    // First active /s/{token} session: mpv fetches manifest twice (plain + Range: bytes=0-).
    let proxy1 = production_proxy();
    let local1 = cached(&proxy1, &root, &format!("{base}/m.php?id=1"), "vod_hls").await;
    let first = client.get(&local1).send().await.unwrap();
    assert_eq!(first.status(), 200);
    assert!(first.headers().get("x-playback-cache").is_none());
    let body1 = first.text().await.unwrap();
    assert!(body1.contains("seg1.ts?v=1"));

    let repeat = client
        .get(&local1)
        .header(header::RANGE, "bytes=0-")
        .send()
        .await
        .unwrap();
    assert_eq!(repeat.status(), 200);
    assert_eq!(repeat.headers()["x-playback-cache"], "hit");
    assert_eq!(repeat.text().await.unwrap(), body1);
    assert_eq!(manifest_hits.load(std::sync::atomic::Ordering::SeqCst), 1);
    stop(proxy1).await;

    // Second session must still refresh from origin on its first manifest request.
    let proxy2 = production_proxy();
    let local2 = cached(&proxy2, &root, &format!("{base}/m.php?id=1"), "vod_hls").await;
    let refreshed = client.get(&local2).send().await.unwrap();
    assert_eq!(refreshed.status(), 200);
    assert!(refreshed.headers().get("x-playback-cache").is_none());
    let body2 = refreshed.text().await.unwrap();
    assert!(body2.contains("seg1.ts?v=2"));
    assert_eq!(manifest_hits.load(std::sync::atomic::Ordering::SeqCst), 2);
    stop(proxy2).await;

    origin_task.abort();
    let _ = origin_task.await;
}

#[tokio::test]
async fn vod_hls_lookahead_prefetches_bounded_window_and_hits_disk_cache() {
    let seg_hits = Arc::new(Mutex::new(Vec::<String>::new()));
    let seg_hits_ref = seg_hits.clone();
    let app = Router::new().fallback(move |request: axum::http::Request<Body>| {
        let seg_hits_ref = seg_hits_ref.clone();
        async move {
            let path = request.uri().path().to_string();
            if path == "/lookahead.m3u8" {
                let mut m = String::from("#EXTM3U\n#EXT-X-TARGETDURATION:5\n");
                for i in 0..20 {
                    m.push_str(&format!("#EXTINF:5.0,\nseg-{i}.ts\n"));
                }
                m.push_str("#EXT-X-ENDLIST\n");
                return Response::builder()
                    .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                    .body(Body::from(m))
                    .unwrap();
            }
            if path.starts_with("/seg-") && path.ends_with(".ts") {
                seg_hits_ref.lock().unwrap().push(path.clone());
                let payload = format!("PAYLOAD-{path}-{}", "x".repeat(512));
                return Response::builder()
                    .header(header::CONTENT_TYPE, "video/mp2t")
                    .header(header::CONTENT_LENGTH, payload.len().to_string())
                    .body(Body::from(payload))
                    .unwrap();
            }
            Response::builder().status(404).body(Body::empty()).unwrap()
        }
    });
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let origin_task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });

    let root = Sandbox::new();
    let client = http();
    let proxy = production_proxy();
    let local = cached(&proxy, &root, &format!("{base}/lookahead.m3u8"), "vod_hls").await;
    let manifest = client.get(&local).send().await.unwrap().text().await.unwrap();
    let segs: Vec<&str> = manifest
        .lines()
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .collect();
    assert_eq!(segs.len(), 20);

    // Fetch seg-0; chained bounded lookahead should fill seg-1..seg-12 (12 segments / 60s <= 75s).
    let r0 = client.get(segs[0]).send().await.unwrap();
    assert_eq!(r0.status(), 200);
    assert!(r0.headers().get("x-playback-cache").is_none());
    let _ = r0.bytes().await.unwrap();

    let mut ready = false;
    for _ in 0..80 {
        let count = {
            let h = seg_hits.lock().unwrap();
            (1..=12)
                .filter(|i| h.iter().any(|x| x == &format!("/seg-{i}.ts")))
                .count()
        };
        if count == 12 {
            tokio::time::sleep(std::time::Duration::from_millis(120)).await;
            ready = true;
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }
    assert!(
        ready,
        "expected chained lookahead to prefetch seg-1..seg-12, got {:?}",
        seg_hits.lock().unwrap()
    );

    // Bounded window check: seg-13..seg-19 are beyond pos 0 + 12 and must NOT be fetched yet.
    {
        let h = seg_hits.lock().unwrap();
        for i in 13..20 {
            let expected = format!("/seg-{i}.ts");
            assert!(
                !h.iter().any(|p| p == &expected),
                "lookahead must stay bounded and not fetch beyond 12-segment window: {h:?}"
            );
        }
    }

    // Requesting seg-1 and seg-12 should hit local disk cache directly.
    let r1 = client.get(segs[1]).send().await.unwrap();
    assert_eq!(r1.status(), 200);
    assert_eq!(r1.headers()["x-playback-cache"], "hit");
    let _ = r1.bytes().await.unwrap();

    // Advancing anchor to seg-1 slides window to 2..=13, so seg-13 should now be prefetched.
    let mut slid = false;
    for _ in 0..60 {
        if seg_hits.lock().unwrap().iter().any(|p| p == "/seg-13.ts") {
            slid = true;
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }
    assert!(slid, "advancing anchor to seg-1 should slide lookahead window to prefetch seg-13");

    let r12 = client.get(segs[12]).send().await.unwrap();
    assert_eq!(r12.status(), 200);
    assert_eq!(r12.headers()["x-playback-cache"], "hit");
    let _ = r12.bytes().await.unwrap();

    stop(proxy).await;
    origin_task.abort();
    let _ = origin_task.await;
}

#[tokio::test]
async fn vod_hls_foreground_shares_inflight_prefetch_without_duplicate_upstream() {
    let seg1_hits = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let seg1_started = Arc::new(tokio::sync::Notify::new());
    let seg1_release = Arc::new(tokio::sync::Notify::new());
    let part_a = vec![0xA5u8; 64 * 1024];
    let part_b = vec![0x5Au8; 64 * 1024];
    let expected_seg1: Vec<u8> = [part_a.as_slice(), part_b.as_slice()].concat();

    let seg1_hits_ref = seg1_hits.clone();
    let seg1_started_ref = seg1_started.clone();
    let seg1_release_ref = seg1_release.clone();
    let part_a_ref = part_a.clone();
    let part_b_ref = part_b.clone();
    let app = Router::new().fallback(move |request: axum::http::Request<Body>| {
        let seg1_hits_ref = seg1_hits_ref.clone();
        let seg1_started_ref = seg1_started_ref.clone();
        let seg1_release_ref = seg1_release_ref.clone();
        let part_a_ref = part_a_ref.clone();
        let part_b_ref = part_b_ref.clone();
        async move {
            let path = request.uri().path().to_string();
            if path == "/share.m3u8" {
                let mut m = String::from("#EXTM3U\n#EXT-X-TARGETDURATION:5\n");
                for i in 0..6 {
                    m.push_str(&format!("#EXTINF:5.0,\nseg-{i}.ts\n"));
                }
                m.push_str("#EXT-X-ENDLIST\n");
                return Response::builder()
                    .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                    .body(Body::from(m))
                    .unwrap();
            }
            if path == "/seg-1.ts" {
                seg1_hits_ref.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                let (tx, rx) = tokio::sync::mpsc::channel::<Result<Bytes, std::io::Error>>(4);
                let started = seg1_started_ref.clone();
                let release = seg1_release_ref.clone();
                let a = part_a_ref.clone();
                let b = part_b_ref.clone();
                tokio::spawn(async move {
                    if tx.send(Ok(Bytes::from(a))).await.is_err() {
                        return;
                    }
                    started.notify_waiters();
                    release.notified().await;
                    let _ = tx.send(Ok(Bytes::from(b))).await;
                });
                return Response::builder()
                    .header(header::CONTENT_TYPE, "video/mp2t")
                    .header(header::CONTENT_LENGTH, (part_a_ref.len() + part_b_ref.len()).to_string())
                    .body(Body::from_stream(ChannelStream { rx }))
                    .unwrap();
            }
            if path.starts_with("/seg-") && path.ends_with(".ts") {
                let payload = format!("SHARE-{path}-{}", "y".repeat(256));
                return Response::builder()
                    .header(header::CONTENT_TYPE, "video/mp2t")
                    .header(header::CONTENT_LENGTH, payload.len().to_string())
                    .body(Body::from(payload))
                    .unwrap();
            }
            Response::builder().status(404).body(Body::empty()).unwrap()
        }
    });
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let origin_task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });

    let root = Sandbox::new();
    let client = reqwest::Client::builder()
        .no_proxy()
        .timeout(std::time::Duration::from_secs(10))
        .build()
        .unwrap();
    let proxy = production_proxy();
    let local = cached(&proxy, &root, &format!("{base}/share.m3u8"), "vod_hls").await;
    let manifest = client.get(&local).send().await.unwrap().text().await.unwrap();
    let segs: Vec<&str> = manifest
        .lines()
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .collect();
    assert_eq!(segs.len(), 6);

    let started_wait = seg1_started.notified();
    let r0 = client.get(segs[0]).send().await.unwrap();
    assert_eq!(r0.status(), 200);
    let _ = r0.bytes().await.unwrap();

    // Wait until background prefetch of seg-1 is actively in flight and has delivered part_a.
    tokio::time::timeout(std::time::Duration::from_secs(5), started_wait)
        .await
        .expect("background lookahead must start fetching seg-1");

    // Foreground requests seg-1 while prefetch is in flight; should attach to same flight.
    let seg1_url = segs[1].to_string();
    let fg_client = client.clone();
    let fg_task = tokio::spawn(async move {
        let resp = fg_client.get(&seg1_url).send().await.unwrap();
        assert_eq!(resp.status(), 200);
        resp.bytes().await.unwrap()
    });
    tokio::time::sleep(std::time::Duration::from_millis(80)).await;
    seg1_release.notify_waiters();

    let fg_bytes = tokio::time::timeout(std::time::Duration::from_secs(5), fg_task)
        .await
        .expect("foreground shared read must complete promptly")
        .unwrap();
    assert_eq!(fg_bytes.as_ref(), expected_seg1.as_slice());
    assert_eq!(
        seg1_hits.load(std::sync::atomic::Ordering::SeqCst),
        1,
        "foreground read must share the in-flight prefetch without issuing a duplicate upstream GET"
    );

    // Subsequent request should hit disk cache directly with zero extra upstream requests.
    tokio::time::sleep(std::time::Duration::from_millis(80)).await;
    let r1_again = client.get(segs[1]).send().await.unwrap();
    assert_eq!(r1_again.status(), 200);
    assert_eq!(r1_again.headers()["x-playback-cache"], "hit");
    assert_eq!(r1_again.bytes().await.unwrap().as_ref(), expected_seg1.as_slice());
    assert_eq!(seg1_hits.load(std::sync::atomic::Ordering::SeqCst), 1);

    stop(proxy).await;
    origin_task.abort();
    let _ = origin_task.await;
}

#[tokio::test]
async fn vod_hls_slow_stream_triggers_range_takeover_and_preserves_exact_bytes() {
    let total_len = 1_536 * 1024usize; // 1.5 MiB -> remaining > 1 MiB triggers 2-way split takeover
    let payload: Arc<Vec<u8>> = Arc::new(
        (0..total_len)
            .map(|i| ((i.wrapping_mul(31).wrapping_add(17)) & 0xff) as u8)
            .collect(),
    );
    let range_headers = Arc::new(Mutex::new(Vec::<String>::new()));

    let payload_ref = payload.clone();
    let range_headers_ref = range_headers.clone();
    let app = Router::new().fallback(move |request: axum::http::Request<Body>| {
        let payload_ref = payload_ref.clone();
        let range_headers_ref = range_headers_ref.clone();
        async move {
            match request.uri().path() {
                "/slow.m3u8" => Response::builder()
                    .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                    .body(Body::from(
                        "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nslow.ts\n#EXT-X-ENDLIST\n",
                    ))
                    .unwrap(),
                "/slow.ts" => {
                    if let Some(range_val) = request
                        .headers()
                        .get(header::RANGE)
                        .and_then(|v| v.to_str().ok())
                        .map(str::to_string)
                    {
                        range_headers_ref.lock().unwrap().push(range_val.clone());
                        let spec = range_val.strip_prefix("bytes=").unwrap();
                        let (s_str, e_str) = spec.split_once('-').unwrap();
                        let start: usize = s_str.parse().unwrap();
                        let end: usize = if e_str.is_empty() {
                            payload_ref.len() - 1
                        } else {
                            e_str.parse::<usize>().unwrap().min(payload_ref.len() - 1)
                        };
                        let slice = payload_ref[start..=end].to_vec();
                        return Response::builder()
                            .status(StatusCode::PARTIAL_CONTENT)
                            .header(header::CONTENT_TYPE, "video/mp2t")
                            .header(header::ACCEPT_RANGES, "bytes")
                            .header(header::ETAG, "\"seg-slow-v1\"")
                            .header(
                                header::CONTENT_RANGE,
                                format!("bytes {start}-{end}/{}", payload_ref.len()),
                            )
                            .header(header::CONTENT_LENGTH, slice.len().to_string())
                            .body(Body::from(slice))
                            .unwrap();
                    }
                    // Initial stream throttled to ~32 KiB/s (8 KiB every 250ms), far below 160 KiB/s.
                    let (tx, rx) = tokio::sync::mpsc::channel::<Result<Bytes, std::io::Error>>(4);
                    let data = payload_ref.clone();
                    tokio::spawn(async move {
                        let mut offset = 0usize;
                        let step = 8 * 1024;
                        while offset < data.len() {
                            let end = (offset + step).min(data.len());
                            if tx
                                .send(Ok(Bytes::copy_from_slice(&data[offset..end])))
                                .await
                                .is_err()
                            {
                                return;
                            }
                            offset = end;
                            tokio::time::sleep(std::time::Duration::from_millis(250)).await;
                        }
                    });
                    Response::builder()
                        .header(header::CONTENT_TYPE, "video/mp2t")
                        .header(header::ACCEPT_RANGES, "bytes")
                        .header(header::ETAG, "\"seg-slow-v1\"")
                        .header(header::CONTENT_LENGTH, payload_ref.len().to_string())
                        .body(Body::from_stream(ChannelStream { rx }))
                        .unwrap()
                }
                _ => Response::builder().status(404).body(Body::empty()).unwrap(),
            }
        }
    });
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let origin_task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });

    let root = Sandbox::new();
    let client = reqwest::Client::builder()
        .no_proxy()
        .timeout(std::time::Duration::from_secs(15))
        .build()
        .unwrap();
    let proxy = production_proxy();
    let local = cached(&proxy, &root, &format!("{base}/slow.m3u8"), "vod_hls").await;
    let manifest = client.get(&local).send().await.unwrap().text().await.unwrap();
    let seg = first_media(&manifest);

    let started = std::time::Instant::now();
    let resp = client.get(seg).send().await.unwrap();
    assert_eq!(resp.status(), 200);
    let body = resp.bytes().await.unwrap();
    let elapsed = started.elapsed();

    assert_eq!(body.len(), payload.len());
    assert_eq!(body.as_ref(), payload.as_slice(), "takeover must preserve exact byte-for-byte content");
    assert!(
        elapsed < std::time::Duration::from_secs(8),
        "slow 32 KiB/s stream should be taken over via Range well within 8s, took {elapsed:?}"
    );
    let ranges = range_headers.lock().unwrap().clone();
    assert!(
        ranges.len() >= 2,
        "expected 2-way concurrent Range split takeover for >1 MiB remainder, got {ranges:?}"
    );

    // Verify committed disk cache is byte-for-byte identical.
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    let cached_resp = client.get(seg).send().await.unwrap();
    assert_eq!(cached_resp.status(), 200);
    assert_eq!(cached_resp.headers()["x-playback-cache"], "hit");
    assert_eq!(cached_resp.bytes().await.unwrap().as_ref(), payload.as_slice());

    stop(proxy).await;
    origin_task.abort();
    let _ = origin_task.await;
}

#[tokio::test]
async fn vod_hls_fast_connect_retry_recovers_from_hung_initial_headers() {
    let attempts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let retry_conn_header = Arc::new(Mutex::new(None::<String>));
    let payload = b"FAST-RETRY-OK-PAYLOAD-0123456789".to_vec();

    let attempts_ref = attempts.clone();
    let retry_conn_ref = retry_conn_header.clone();
    let payload_ref = payload.clone();
    let app = Router::new().fallback(move |request: axum::http::Request<Body>| {
        let attempts_ref = attempts_ref.clone();
        let retry_conn_ref = retry_conn_ref.clone();
        let payload_ref = payload_ref.clone();
        async move {
            match request.uri().path() {
                "/flaky.m3u8" => Response::builder()
                    .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                    .body(Body::from(
                        "#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5.0,\nflaky.ts\n#EXT-X-ENDLIST\n",
                    ))
                    .unwrap(),
                "/flaky.ts" => {
                    let n = attempts_ref.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1;
                    if n == 1 {
                        // Hang past the 3.5s first-attempt fast-connect header timeout.
                        tokio::time::sleep(std::time::Duration::from_secs(10)).await;
                    } else {
                        let conn = request
                            .headers()
                            .get(header::CONNECTION)
                            .and_then(|v| v.to_str().ok())
                            .map(|s| s.to_ascii_lowercase());
                        *retry_conn_ref.lock().unwrap() = conn;
                    }
                    Response::builder()
                        .header(header::CONTENT_TYPE, "video/mp2t")
                        .header(header::CONTENT_LENGTH, payload_ref.len().to_string())
                        .body(Body::from(payload_ref))
                        .unwrap()
                }
                _ => Response::builder().status(404).body(Body::empty()).unwrap(),
            }
        }
    });
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let origin_task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });

    let root = Sandbox::new();
    let client = reqwest::Client::builder()
        .no_proxy()
        .timeout(std::time::Duration::from_secs(12))
        .build()
        .unwrap();
    let proxy = production_proxy();
    let local = cached(&proxy, &root, &format!("{base}/flaky.m3u8"), "vod_hls").await;
    let manifest = client.get(&local).send().await.unwrap().text().await.unwrap();
    let seg = first_media(&manifest);

    let started = std::time::Instant::now();
    let resp = client.get(seg).send().await.unwrap();
    assert_eq!(resp.status(), 200);
    let body = resp.bytes().await.unwrap();
    let elapsed = started.elapsed();

    assert_eq!(body.as_ref(), payload.as_slice());
    assert_eq!(attempts.load(std::sync::atomic::Ordering::SeqCst), 2);
    assert!(
        elapsed < std::time::Duration::from_secs(7),
        "fast-connect retry must recover after 3.5s first budget, took {elapsed:?}"
    );
    assert_eq!(
        retry_conn_header.lock().unwrap().as_deref(),
        Some("close"),
        "retry attempt should send Connection: close to avoid reusing degraded pool sockets"
    );

    stop(proxy).await;
    origin_task.abort();
    let _ = origin_task.await;
}

#[tokio::test]
async fn vod_hls_release_command_cancels_background_lookahead_immediately() {
    struct DropCounter(Arc<std::sync::atomic::AtomicUsize>);
    impl Drop for DropCounter {
        fn drop(&mut self) {
            self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        }
    }

    let bg_started = Arc::new(tokio::sync::Notify::new());
    let bg_hits = Arc::new(Mutex::new(Vec::<String>::new()));
    let bg_dropped = Arc::new(std::sync::atomic::AtomicUsize::new(0));

    let bg_started_ref = bg_started.clone();
    let bg_hits_ref = bg_hits.clone();
    let bg_dropped_ref = bg_dropped.clone();
    let app = Router::new().fallback(move |request: axum::http::Request<Body>| {
        let bg_started_ref = bg_started_ref.clone();
        let bg_hits_ref = bg_hits_ref.clone();
        let bg_dropped_ref = bg_dropped_ref.clone();
        async move {
            let path = request.uri().path().to_string();
            if path == "/release.m3u8" {
                let mut m = String::from("#EXTM3U\n#EXT-X-TARGETDURATION:5\n");
                for i in 0..12 {
                    m.push_str(&format!("#EXTINF:5.0,\nrseg-{i}.ts\n"));
                }
                m.push_str("#EXT-X-ENDLIST\n");
                return Response::builder()
                    .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                    .body(Body::from(m))
                    .unwrap();
            }
            if path == "/rseg-0.ts" {
                let payload = b"RSEG-0-FAST-BODY".to_vec();
                return Response::builder()
                    .header(header::CONTENT_TYPE, "video/mp2t")
                    .header(header::CONTENT_LENGTH, payload.len().to_string())
                    .body(Body::from(payload))
                    .unwrap();
            }
            if path.starts_with("/rseg-") && path.ends_with(".ts") {
                bg_hits_ref.lock().unwrap().push(path.clone());
                let (tx, rx) = tokio::sync::mpsc::channel::<Result<Bytes, std::io::Error>>(2);
                let started = bg_started_ref.clone();
                let drop_counter = DropCounter(bg_dropped_ref.clone());
                tokio::spawn(async move {
                    let _guard = drop_counter;
                    if tx.send(Ok(Bytes::from(vec![b'B'; 1024]))).await.is_err() {
                        return;
                    }
                    started.notify_waiters();
                    for _ in 0..100 {
                        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                        if tx.send(Ok(Bytes::from(vec![b'B'; 1024]))).await.is_err() {
                            return;
                        }
                    }
                });
                return Response::builder()
                    .header(header::CONTENT_TYPE, "video/mp2t")
                    .header(header::CONTENT_LENGTH, (101 * 1024).to_string())
                    .body(Body::from_stream(ChannelStream { rx }))
                    .unwrap();
            }
            Response::builder().status(404).body(Body::empty()).unwrap()
        }
    });
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let origin_task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });

    let root = Sandbox::new();
    let client = reqwest::Client::builder()
        .no_proxy()
        .timeout(std::time::Duration::from_secs(5))
        .build()
        .unwrap();
    let proxy = production_proxy();
    let local = cached(&proxy, &root, &format!("{base}/release.m3u8"), "vod_hls").await;
    let manifest = client.get(&local).send().await.unwrap().text().await.unwrap();
    let segs: Vec<&str> = manifest
        .lines()
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .collect();
    assert_eq!(segs.len(), 12);

    let bg_wait = bg_started.notified();
    let r0 = client.get(segs[0]).send().await.unwrap();
    assert_eq!(r0.status(), 200);
    let _ = r0.bytes().await.unwrap();

    tokio::time::timeout(std::time::Duration::from_secs(5), bg_wait)
        .await
        .expect("background lookahead must start after seg-0");
    tokio::time::sleep(std::time::Duration::from_millis(60)).await;

    let released = proxy
        .playback_cache_command(
            &root.0,
            &crate::registry::Registry::new(),
            "release",
            json!({ "handle": local }),
        )
        .await
        .unwrap();
    assert_eq!(released, json!({ "released": true }));

    // In-flight background streams must abort quickly instead of running for 10 seconds.
    let mut aborted = false;
    for _ in 0..40 {
        if bg_dropped.load(std::sync::atomic::Ordering::SeqCst) >= 1 {
            aborted = true;
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }
    assert!(aborted, "release command must abort in-flight background prefetch streams promptly");

    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    {
        let h = bg_hits.lock().unwrap();
        for i in 8..12 {
            let later = format!("/rseg-{i}.ts");
            assert!(
                !h.iter().any(|p| p == &later),
                "cancelled session must not chain further background segments: {h:?}"
            );
        }
    }

    // Released handle must still serve existing cached segments cleanly without 404.
    let r0_after = client.get(segs[0]).send().await.unwrap();
    assert_eq!(r0_after.status(), 200);
    assert_eq!(r0_after.headers()["x-playback-cache"], "hit");
    assert_eq!(r0_after.bytes().await.unwrap().as_ref(), b"RSEG-0-FAST-BODY");

    stop(proxy).await;
    origin_task.abort();
    let _ = origin_task.await;
}

#[tokio::test]
async fn vod_hls_lookahead_respects_seek_yield_window() {
    let seg_hits = Arc::new(Mutex::new(Vec::<String>::new()));
    let seg_hits_ref = seg_hits.clone();
    let app = Router::new().fallback(move |request: axum::http::Request<Body>| {
        let seg_hits_ref = seg_hits_ref.clone();
        async move {
            let path = request.uri().path().to_string();
            if path == "/yield.m3u8" {
                let mut m = String::from("#EXTM3U\n#EXT-X-TARGETDURATION:5\n");
                for i in 0..6 {
                    m.push_str(&format!("#EXTINF:5.0,\nyseg-{i}.ts\n"));
                }
                m.push_str("#EXT-X-ENDLIST\n");
                return Response::builder()
                    .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                    .body(Body::from(m))
                    .unwrap();
            }
            if path.starts_with("/yseg-") && path.ends_with(".ts") {
                seg_hits_ref.lock().unwrap().push(path.clone());
                let payload = format!("YIELD-{path}");
                return Response::builder()
                    .header(header::CONTENT_TYPE, "video/mp2t")
                    .header(header::CONTENT_LENGTH, payload.len().to_string())
                    .body(Body::from(payload))
                    .unwrap();
            }
            Response::builder().status(404).body(Body::empty()).unwrap()
        }
    });
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let origin_task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });

    let root = Sandbox::new();
    let client = http();
    let proxy = production_proxy();
    let local = cached(&proxy, &root, &format!("{base}/yield.m3u8"), "vod_hls").await;
    let manifest = client.get(&local).send().await.unwrap().text().await.unwrap();
    let segs: Vec<&str> = manifest
        .lines()
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .collect();
    assert_eq!(segs.len(), 6);

    // During seek yield window, lookahead must not prefetch successor segments.
    proxy.begin_yield_for_seek();
    let r0 = client.get(segs[0]).send().await.unwrap();
    assert_eq!(r0.status(), 200);
    let _ = r0.bytes().await.unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(120)).await;
    assert_eq!(
        seg_hits.lock().unwrap().as_slice(),
        &["/yseg-0.ts"],
        "lookahead must stay silent during seek yield window"
    );

    // After yield window ends, subsequent hit on seg-0 triggers lookahead for seg-1.
    proxy.end_yield_for_seek();
    let r0_again = client.get(segs[0]).send().await.unwrap();
    assert_eq!(r0_again.headers()["x-playback-cache"], "hit");
    let _ = r0_again.bytes().await.unwrap();
    let mut prefetched = false;
    for _ in 0..40 {
        if seg_hits.lock().unwrap().iter().any(|p| p == "/yseg-1.ts") {
            prefetched = true;
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }
    assert!(prefetched, "lookahead should resume after seek yield ends");

    stop(proxy).await;
    origin_task.abort();
    let _ = origin_task.await;
}

#[tokio::test]
async fn vod_hls_tee_response_decouples_slow_downstream_and_finishes_disk_cache() {
    let chunk = vec![b'Z'; 64 * 1024];
    let chunk_count = 32usize; // 2 MiB: exceeds 2-slot mpsc channel + loopback socket buffers
    let total_len = chunk.len() * chunk_count;
    let origin_hits = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let origin_drained = Arc::new(tokio::sync::Notify::new());
    let origin_hits_ref = origin_hits.clone();
    let origin_drained_ref = origin_drained.clone();
    let chunk_ref = chunk.clone();
    let app = Router::new().fallback(move |request: axum::http::Request<Body>| {
        let origin_hits_ref = origin_hits_ref.clone();
        let origin_drained_ref = origin_drained_ref.clone();
        let chunk_ref = chunk_ref.clone();
        async move {
            match request.uri().path() {
                "/decouple.m3u8" => Response::builder()
                    .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                    .body(Body::from(
                        "#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5.0,\ndecouple.ts\n#EXT-X-ENDLIST\n",
                    ))
                    .unwrap(),
                "/decouple.ts" => {
                    origin_hits_ref.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                    let (tx, rx) = tokio::sync::mpsc::channel::<Result<Bytes, std::io::Error>>(2);
                    let drained = origin_drained_ref.clone();
                    tokio::spawn(async move {
                        for _ in 0..chunk_count {
                            if tx.send(Ok(Bytes::from(chunk_ref.clone()))).await.is_err() {
                                return;
                            }
                        }
                        drained.notify_waiters();
                    });
                    Response::builder()
                        .header(header::CONTENT_TYPE, "video/mp2t")
                        .header(header::CONTENT_LENGTH, total_len.to_string())
                        .body(Body::from_stream(ChannelStream { rx }))
                        .unwrap()
                }
                _ => Response::builder().status(404).body(Body::empty()).unwrap(),
            }
        }
    });
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let origin_task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });

    let root = Sandbox::new();
    let client = http();
    let proxy = production_proxy();
    let local = cached(&proxy, &root, &format!("{base}/decouple.m3u8"), "vod_hls").await;
    let manifest = client.get(&local).send().await.unwrap().text().await.unwrap();
    let seg = first_media(&manifest);

    // Slow reader opens the segment response but pauses before consuming the body
    // (mirroring FFmpeg opening next_seg while still reading cur_seg).
    let drained_wait = origin_drained.notified();
    let slow_resp = client.get(seg).send().await.unwrap();
    assert_eq!(slow_resp.status(), 200);

    // Origin must finish sending the full 2 MiB body even while slow_resp pauses reading.
    tokio::time::timeout(std::time::Duration::from_secs(5), drained_wait)
        .await
        .expect("decoupled vod_hls tee_response must drain upstream even while downstream pauses");
    // Give spawn_blocking finish_resource a brief moment to commit the final block.
    tokio::time::sleep(std::time::Duration::from_millis(120)).await;

    let probe = client.get(seg).send().await.unwrap();
    assert_eq!(probe.status(), 200);
    assert_eq!(
        probe.headers().get("x-playback-cache").and_then(|v| v.to_str().ok()),
        Some("hit"),
        "segment must already be committed in disk cache before slow reader resumes"
    );
    let probe_bytes = probe.bytes().await.unwrap();
    assert_eq!(probe_bytes.len(), total_len);

    // Slow reader still receives the full segment intact once it resumes reading.
    let slow_bytes = slow_resp.bytes().await.unwrap();
    assert_eq!(slow_bytes.len(), total_len);
    assert!(slow_bytes.iter().all(|&b| b == b'Z'));
    assert_eq!(
        origin_hits.load(std::sync::atomic::Ordering::SeqCst),
        1,
        "origin should only be fetched once when decoupled cache completes before second request"
    );

    stop(proxy).await;
    origin_task.abort();
    let _ = origin_task.await;
}

#[test]
fn feedback_cache_eviction_and_recover_prune_orphan_sqlite_metadata() {
    let root = Sandbox::new();
    let cache = DiskCache::open(&root.0).unwrap();
    // 22 MiB total budget = 20 MiB metadata reserve + 2 MiB block budget (2 blocks).
    cache
        .configure(true, playback_disk_cache::METADATA_RESERVE_BYTES + 2 * BLOCK_BYTES as u64)
        .unwrap();

    let id1 = CacheIdentity {
        source_id: "src-orphan".into(),
        content_id: "work-1".into(),
        episode_id: "ep-1".into(),
        line_id: "L1".into(),
        variant_id: String::new(),
    };
    let id2 = CacheIdentity {
        source_id: "src-orphan".into(),
        content_id: "work-1".into(),
        episode_id: "ep-2".into(),
        line_id: "L1".into(),
        variant_id: String::new(),
    };
    let c1 = cache.register_content(&id1, "Ep 1", "1").unwrap();
    let c2 = cache.register_content(&id2, "Ep 2", "2").unwrap();

    let r1 = resource(&cache, &c1, "https://media.invalid/ep1-a.bin", "\"e1\"", BLOCK_BYTES as u64);
    assert!(cache.store_block(&r1, 0, &vec![b'a'; BLOCK_BYTES]).unwrap());
    cache.finish_resource(&r1).unwrap();

    let r2 = resource(&cache, &c2, "https://media.invalid/ep2-a.bin", "\"e2\"", BLOCK_BYTES as u64);
    assert!(cache.store_block(&r2, 0, &vec![b'b'; BLOCK_BYTES]).unwrap());
    cache.finish_resource(&r2).unwrap();

    // Storing a 3rd block evicts r1's sole block; r1's resources/url_aliases rows must be pruned.
    let r3 = resource(&cache, &c2, "https://media.invalid/ep2-b.bin", "\"e3\"", BLOCK_BYTES as u64);
    assert!(cache.store_block(&r3, 0, &vec![b'c'; BLOCK_BYTES]).unwrap());
    cache.finish_resource(&r3).unwrap();
    drop(cache);

    let db = rusqlite::Connection::open(root.0.join("playback-cache-v1/index.sqlite")).unwrap();
    let auto_vacuum: i64 = db.query_row("PRAGMA auto_vacuum", [], |r| r.get(0)).unwrap();
    assert_eq!(auto_vacuum, 2, "index.sqlite must enable INCREMENTAL auto_vacuum");
    let orphan_resources: i64 = db
        .query_row(
            "SELECT COUNT(*) FROM resources r WHERE NOT EXISTS (SELECT 1 FROM blocks b WHERE b.resource_key=r.key)",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(orphan_resources, 0, "FIFO eviction must prune 0-block resource rows");
    let orphan_aliases: i64 = db
        .query_row(
            "SELECT COUNT(*) FROM aliases a WHERE NOT EXISTS (SELECT 1 FROM resources r WHERE r.key=a.resource_key)",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(orphan_aliases, 0, "FIFO eviction must prune orphan aliases rows");
    drop(db);

    // Reopening runs recover() which also cleans up empty content rows (c1).
    let reopened = DiskCache::open(&root.0).unwrap();
    drop(reopened);
    let db = rusqlite::Connection::open(root.0.join("playback-cache-v1/index.sqlite")).unwrap();
    let orphan_contents: i64 = db
        .query_row(
            "SELECT COUNT(*) FROM content c WHERE NOT EXISTS (SELECT 1 FROM resources r WHERE r.content_key=c.key)",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(orphan_contents, 0, "recover() must prune empty content rows");
}

#[tokio::test]
async fn feedback_cache_unsatisfiable_range_returns_416_with_content_range() {
    let payload = vec![b'R'; 16 * 1024];
    let payload_for_route = payload.clone();
    let app = Router::new().route(
        "/movie.mp4",
        get(move |headers: axum::http::HeaderMap| {
            let body = payload_for_route.clone();
            async move {
                let total = body.len();
                if let Some(range) = headers.get(header::RANGE).and_then(|v| v.to_str().ok()) {
                    if let Some(rest) = range.strip_prefix("bytes=") {
                        let mut parts = rest.splitn(2, '-');
                        let start: usize = parts.next().unwrap_or("0").parse().unwrap_or(0);
                        let end: usize = parts
                            .next()
                            .filter(|s| !s.is_empty())
                            .and_then(|s| s.parse().ok())
                            .unwrap_or(total - 1)
                            .min(total - 1);
                        if start >= total {
                            return Response::builder()
                                .status(StatusCode::RANGE_NOT_SATISFIABLE)
                                .header(header::CONTENT_RANGE, format!("bytes */{total}"))
                                .body(Body::empty())
                                .unwrap();
                        }
                        let slice = body[start..=end].to_vec();
                        return Response::builder()
                            .status(StatusCode::PARTIAL_CONTENT)
                            .header(header::CONTENT_TYPE, "video/mp4")
                            .header(header::ACCEPT_RANGES, "bytes")
                            .header(header::ETAG, "\"movie-v1\"")
                            .header(
                                header::CONTENT_RANGE,
                                format!("bytes {start}-{end}/{total}"),
                            )
                            .header(header::CONTENT_LENGTH, slice.len().to_string())
                            .body(Body::from(slice))
                            .unwrap();
                    }
                }
                Response::builder()
                    .status(StatusCode::OK)
                    .header(header::CONTENT_TYPE, "video/mp4")
                    .header(header::ACCEPT_RANGES, "bytes")
                    .header(header::ETAG, "\"movie-v1\"")
                    .header(header::CONTENT_LENGTH, total.to_string())
                    .body(Body::from(body))
                    .unwrap()
            }
        }),
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let origin_task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });

    let root = Sandbox::new();
    let client = http();
    let proxy = production_proxy();
    let local = cached(&proxy, &root, &format!("{base}/movie.mp4"), "range_file").await;

    let ok = client
        .get(&local)
        .header(header::RANGE, "bytes=0-")
        .send()
        .await
        .unwrap();
    assert_eq!(ok.status(), StatusCode::PARTIAL_CONTENT);
    assert_eq!(ok.bytes().await.unwrap().len(), payload.len());

    let oob = client
        .get(&local)
        .header(header::RANGE, format!("bytes={}-", payload.len() + 4096))
        .send()
        .await
        .unwrap();
    assert_eq!(oob.status(), StatusCode::RANGE_NOT_SATISFIABLE);
    assert_eq!(
        oob.headers()
            .get(header::CONTENT_RANGE)
            .and_then(|v| v.to_str().ok()),
        Some(format!("bytes */{}", payload.len()).as_str())
    );

    stop(proxy).await;
    origin_task.abort();
    let _ = origin_task.await;
}

#[tokio::test]
async fn vod_hls_lookahead_trips_rate_limit_cooldown_on_429_and_pauses_prefetch() {
    let seg_hits = Arc::new(Mutex::new(Vec::<String>::new()));
    let seg_hits_ref = seg_hits.clone();
    let app = Router::new().fallback(move |request: axum::http::Request<Body>| {
        let seg_hits_ref = seg_hits_ref.clone();
        async move {
            let path = request.uri().path().to_string();
            if path == "/rl.m3u8" {
                let mut m3u8 = String::from("#EXTM3U\n#EXT-X-TARGETDURATION:5\n");
                for i in 0..8 {
                    m3u8.push_str(&format!("#EXTINF:5.0,\nrlseg-{i}.ts\n"));
                }
                m3u8.push_str("#EXT-X-ENDLIST\n");
                return Response::builder()
                    .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                    .body(Body::from(m3u8))
                    .unwrap();
            }
            seg_hits_ref.lock().unwrap().push(path.clone());
            if path == "/rlseg-0.ts" {
                return Response::builder()
                    .header(header::CONTENT_TYPE, "video/mp2t")
                    .body(Body::from(vec![0x47u8; 4096]))
                    .unwrap();
            }
            Response::builder()
                .status(StatusCode::TOO_MANY_REQUESTS)
                .body(Body::from("rate limited"))
                .unwrap()
        }
    });
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let origin_task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });
    let root = Sandbox::new();
    let client = http();
    let proxy = production_proxy();
    let local = cached(&proxy, &root, &format!("{base}/rl.m3u8"), "vod_hls").await;

    let playlist = client.get(&local).send().await.unwrap().text().await.unwrap();
    let segs: Vec<&str> = playlist
        .lines()
        .filter(|l| l.starts_with("http://"))
        .collect();
    assert_eq!(segs.len(), 8);

    let r0 = client.get(segs[0]).send().await.unwrap();
    assert_eq!(r0.status(), StatusCode::OK);
    let _ = r0.bytes().await.unwrap();

    let mut tripped = false;
    for _ in 0..40 {
        if proxy.in_rate_limit_cooldown() && proxy.rate_limit_trips() >= 1 {
            tripped = true;
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }
    assert!(tripped, "429 during HLS lookahead must trip rate-limit cooldown");

    tokio::time::sleep(std::time::Duration::from_millis(80)).await;
    let count_after_trip = seg_hits.lock().unwrap().len();
    let r0_hit = client.get(segs[0]).send().await.unwrap();
    assert_eq!(r0_hit.headers()["x-playback-cache"], "hit");
    let _ = r0_hit.bytes().await.unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    assert_eq!(
        seg_hits.lock().unwrap().len(),
        count_after_trip,
        "lookahead must stay paused while rate-limit cooldown is active"
    );

    stop(proxy).await;
    origin_task.abort();
    let _ = origin_task.await;
}


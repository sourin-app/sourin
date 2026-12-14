use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use axum::Router;
use axum::http::{StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use serde_json::json;
use sourin_core::csp::CspSite;
use sourin_core::csp::app_rj::AppRJ;
use sourin_core::csp::yun_duo::YunDuo;
use sourin_core::model::StreamOrigin;
use sourin_core::registry::Registry;
use sourin_core::streamproxy::{StreamProxy, maybe_proxy_with_origin};
use tokio::net::TcpListener;

async fn spawn_router(router: Router) -> (u16, tokio::task::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind local test server");
    let port = listener.local_addr().expect("local addr").port();
    let handle = tokio::spawn(async move {
        let _ = axum::serve(listener, router).await;
    });
    (port, handle)
}

fn encode_pb_varint(out: &mut Vec<u8>, mut value: u64) {
    while value >= 128 {
        out.push((value as u8 & 127) | 128);
        value >>= 7;
    }
    out.push(value as u8);
}

fn encode_yunduo_decode_ok(url: &str) -> Vec<u8> {
    let mut out = Vec::new();
    encode_pb_varint(&mut out, 1 << 3);
    encode_pb_varint(&mut out, 1);
    encode_pb_varint(&mut out, (2 << 3) | 2);
    encode_pb_varint(&mut out, 2);
    out.extend_from_slice(b"ok");
    encode_pb_varint(&mut out, (3 << 3) | 2);
    encode_pb_varint(&mut out, url.len() as u64);
    out.extend_from_slice(url.as_bytes());
    out
}

fn first_rewritten_segment_url(playlist: &str) -> String {
    playlist
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty() && !line.starts_with('#'))
        .expect("rewritten playlist must contain a segment URI")
        .to_string()
}

#[tokio::test]
async fn parser_segment_cross_host_redirect_404_is_recorded_redacted_and_preserved_across_manifest_retry() {
    let serve_ok = Arc::new(AtomicBool::new(false));
    let serve_ok_cdn = serve_ok.clone();
    let (cdn_port, cdn_task) = spawn_router(Router::new().route(
        "/secret_token_path/seg0.ts",
        get(move || {
            let ok = serve_ok_cdn.load(Ordering::SeqCst);
            async move {
                if ok {
                    (
                        StatusCode::OK,
                        [(header::CONTENT_TYPE, "video/mp2t")],
                        vec![0x47u8; 188],
                    )
                        .into_response()
                } else {
                    (StatusCode::NOT_FOUND, "missing segment").into_response()
                }
            }
        }),
    ))
    .await;

    let redirect_target = format!("http://localhost:{cdn_port}/secret_token_path/seg0.ts?token=topsecret");
    let (parser_port, parser_task) = spawn_router(
        Router::new()
            .route(
                "/nby/m3u8/getM3u8",
                get(move || async move {
                    let body = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\n/nby/seg/0.ts\n#EXT-X-ENDLIST\n";
                    (
                        StatusCode::OK,
                        [(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")],
                        body,
                    )
                }),
            )
            .route(
                "/nby/seg/0.ts",
                get(move || {
                    let target = redirect_target.clone();
                    async move {
                        Response::builder()
                            .status(StatusCode::FOUND)
                            .header(header::LOCATION, target)
                            .body(axum::body::Body::empty())
                            .expect("redirect response")
                    }
                }),
            ),
    )
    .await;

    let proxy = Arc::new(StreamProxy::new());
    let upstream_m3u8 = format!("http://127.0.0.1:{parser_port}/nby/m3u8/getM3u8?auth=secret_sig");
    let headers = vec![("User-Agent".to_string(), "SourinTest/1.0".to_string())];
    let local_url = maybe_proxy_with_origin(
        &proxy,
        &upstream_m3u8,
        &headers,
        true,
        StreamOrigin::Parser,
    )
    .await
    .expect("register parser stream")
    .expect("must return local proxy URL");

    let client = reqwest::Client::builder().no_proxy().build().expect("http client");
    let playlist_resp = client.get(&local_url).send().await.expect("fetch manifest");
    assert_eq!(playlist_resp.status(), reqwest::StatusCode::OK);
    let rewritten = playlist_resp.text().await.expect("manifest text");
    let seg_url = first_rewritten_segment_url(&rewritten);
    assert!(seg_url.contains("/p/") || seg_url.contains("/s/"), "unexpected segment url: {seg_url}");

    let seg_resp = client.get(&seg_url).send().await.expect("fetch redirected segment");
    assert_eq!(seg_resp.status(), reqwest::StatusCode::NOT_FOUND);

    // Re-fetching a 200 manifest must not wipe the recorded segment 404 failure.
    let retry_manifest = client.get(&local_url).send().await.expect("retry manifest");
    assert_eq!(retry_manifest.status(), reqwest::StatusCode::OK);

    let failure = proxy
        .last_failure_for_url(&local_url)
        .expect("proxy must retain parser segment failure");
    assert_eq!(failure.status, Some(404));
    assert_eq!(failure.stage, "segment");
    assert_eq!(failure.origin, "parser");
    assert!(failure.redirected_cross_host, "127.0.0.1 -> localhost must be marked cross-host");
    assert_eq!(failure.transport, None);

    let by_segment_url = proxy
        .last_failure_for_url(&seg_url)
        .expect("segment /p/ or /s/ URL should resolve the same failure");
    assert_eq!(by_segment_url.status, Some(404));
    assert_eq!(by_segment_url.origin, "parser");

    let serialized = serde_json::to_string(&failure).expect("serialize UpstreamFailure");
    for forbidden in ["127.0.0.1", "localhost", "secret_token_path", "topsecret", "secret_sig", "getM3u8", "seg0.ts"] {
        assert!(!serialized.contains(forbidden), "CWE-532 leak `{forbidden}` in {serialized}");
    }

    // Once media bytes succeed with 200, the stale failure is cleared.
    serve_ok.store(true, Ordering::SeqCst);
    let ok_seg = client.get(&seg_url).send().await.expect("fetch recovered segment");
    assert_eq!(ok_seg.status(), reqwest::StatusCode::OK);
    assert!(proxy.last_failure_for_url(&local_url).is_none());

    parser_task.abort();
    cdn_task.abort();
}

#[tokio::test]
async fn playback_disk_cache_register_preserves_parser_and_source_origins_for_failure_lookup() {
    let (port, server_task) = spawn_router(
        Router::new()
            .route(
                "/parser.m3u8",
                get(|| async {
                    (
                        StatusCode::OK,
                        [(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")],
                        "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\n/seg_404.ts\n#EXT-X-ENDLIST\n",
                    )
                }),
            )
            .route(
                "/reregister.m3u8",
                get(|| async {
                    (
                        StatusCode::OK,
                        [(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")],
                        "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\n/seg_503.ts\n#EXT-X-ENDLIST\n",
                    )
                }),
            )
            .route(
                "/source.m3u8",
                get(|| async {
                    (
                        StatusCode::OK,
                        [(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")],
                        "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\n/seg_404.ts\n#EXT-X-ENDLIST\n",
                    )
                }),
            )
            .route("/seg_404.ts", get(|| async { (StatusCode::NOT_FOUND, "missing") }))
            .route("/seg_503.ts", get(|| async { (StatusCode::SERVICE_UNAVAILABLE, "unavailable") })),
    )
    .await;

    let tmp_dir = std::env::temp_dir().join(format!(
        "sourin-origin-cache-test-{}",
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .expect("clock")
            .as_nanos()
    ));
    std::fs::create_dir_all(&tmp_dir).expect("create temp dir");
    let proxy = Arc::new(StreamProxy::new());
    let registry = Registry::new();
    let client = reqwest::Client::builder().no_proxy().build().expect("http client");

    // Reject unknown stream_origin wire values.
    let bad = proxy
        .playback_cache_command(
            &tmp_dir,
            &registry,
            "register",
            json!({
                "identity": {
                    "source_id": "csp-yun-duo",
                    "content_id": "86421",
                    "episode_id": "ep1",
                    "line_id": "NBY",
                    "variant_id": "v1"
                },
                "url": format!("http://127.0.0.1:{port}/parser.m3u8"),
                "headers": {},
                "kind": "vod_hls",
                "is_live": false,
                "drm": false,
                "stream_origin": "bogus"
            }),
        )
        .await;
    assert!(bad.is_err(), "unknown stream_origin must be rejected");

    // Path A: direct external parser URL registered first by PlaybackDiskCache with explicit stream_origin=parser.
    let reg_a = proxy
        .playback_cache_command(
            &tmp_dir,
            &registry,
            "register",
            json!({
                "identity": {
                    "source_id": "csp-yun-duo",
                    "content_id": "86421",
                    "episode_id": "ep1",
                    "line_id": "NBY",
                    "variant_id": "v1"
                },
                "url": format!("http://127.0.0.1:{port}/parser.m3u8"),
                "headers": {},
                "kind": "vod_hls",
                "is_live": false,
                "drm": false,
                "title": "Test",
                "episode_title": "EP1",
                "stream_origin": "parser"
            }),
        )
        .await
        .expect("register path A");
    let local_a = reg_a["url"].as_str().expect("local url A").to_string();
    let m3u8_a = client.get(&local_a).send().await.expect("manifest A").text().await.expect("text A");
    let seg_a = first_rewritten_segment_url(&m3u8_a);
    assert_eq!(client.get(&seg_a).send().await.expect("seg A").status(), reqwest::StatusCode::NOT_FOUND);
    let fail_a = proxy.last_failure_for_url(&local_a).expect("failure A");
    assert_eq!(fail_a.origin, "parser");
    assert_eq!(fail_a.stage, "segment");
    assert_eq!(fail_a.status, Some(404));

    // Path B: already proxied /s/ URL with StreamOrigin::Parser re-registered without explicit stream_origin arg.
    let pre_proxied = maybe_proxy_with_origin(
        &proxy,
        &format!("http://127.0.0.1:{port}/reregister.m3u8"),
        &[("User-Agent".to_string(), "SourinTest/1.0".to_string())],
        true,
        StreamOrigin::Parser,
    )
    .await
    .expect("pre proxy")
    .expect("local pre proxy url");
    let reg_b = proxy
        .playback_cache_command(
            &tmp_dir,
            &registry,
            "register",
            json!({
                "identity": {
                    "source_id": "csp-yun-duo",
                    "content_id": "86421",
                    "episode_id": "ep2",
                    "line_id": "NBY",
                    "variant_id": "v2"
                },
                "url": pre_proxied,
                "headers": {},
                "kind": "vod_hls",
                "is_live": false,
                "drm": false
            }),
        )
        .await
        .expect("register path B");
    let local_b = reg_b["url"].as_str().expect("local url B").to_string();
    let m3u8_b = client.get(&local_b).send().await.expect("manifest B").text().await.expect("text B");
    let seg_b = first_rewritten_segment_url(&m3u8_b);
    assert_eq!(client.get(&seg_b).send().await.expect("seg B").status(), reqwest::StatusCode::SERVICE_UNAVAILABLE);
    let fail_b = proxy.last_failure_for_url(&local_b).expect("failure B");
    assert_eq!(fail_b.origin, "parser");
    assert_eq!(fail_b.stage, "segment");
    assert_eq!(fail_b.status, Some(503));

    // Path C: default source stream without stream_origin arg reports origin=source.
    let reg_c = proxy
        .playback_cache_command(
            &tmp_dir,
            &registry,
            "register",
            json!({
                "identity": {
                    "source_id": "cms-source",
                    "content_id": "99",
                    "episode_id": "ep1",
                    "line_id": "direct",
                    "variant_id": "v1"
                },
                "url": format!("http://127.0.0.1:{port}/source.m3u8"),
                "headers": {},
                "kind": "vod_hls",
                "is_live": false,
                "drm": false
            }),
        )
        .await
        .expect("register path C");
    let local_c = reg_c["url"].as_str().expect("local url C").to_string();
    let m3u8_c = client.get(&local_c).send().await.expect("manifest C").text().await.expect("text C");
    let seg_c = first_rewritten_segment_url(&m3u8_c);
    assert_eq!(client.get(&seg_c).send().await.expect("seg C").status(), reqwest::StatusCode::NOT_FOUND);
    let fail_c = proxy.last_failure_for_url(&local_c).expect("failure C");
    assert_eq!(fail_c.origin, "source");
    assert_eq!(fail_c.stage, "segment");
    assert_eq!(fail_c.status, Some(404));

    server_task.abort();
    let _ = std::fs::remove_dir_all(&tmp_dir);
}

#[tokio::test]
async fn csp_adapters_distinguish_parser_and_direct_source_origins() {
    let parsed_media_url = "https://parser.example.invalid/nby/m3u8/index.m3u8";
    let (yunduo_port, yunduo_task) = spawn_router(Router::new().route(
        "/api.php/web/decode/url",
        post(move || async move {
            (
                StatusCode::OK,
                [(header::CONTENT_TYPE, "application/x-protobuf")],
                encode_yunduo_decode_ok(parsed_media_url),
            )
        }),
    ))
    .await;

    let yunduo = YunDuo::new();
    let ext = json!({ "host": format!("http://127.0.0.1:{yunduo_port}") }).to_string();
    let yunduo_resolved = yunduo
        .play_resolved("NBY", "NBY|正片|enc_token", &ext)
        .await
        .expect("YunDuo play_resolved");
    assert_eq!(yunduo_resolved.len(), 1);
    assert_eq!(yunduo_resolved[0].0.url, parsed_media_url);
    assert_eq!(yunduo_resolved[0].1, StreamOrigin::Parser);

    let (rj_port, rj_task) = spawn_router(Router::new().route(
        "/parse",
        get(|| async {
            (
                StatusCode::OK,
                [(header::CONTENT_TYPE, "application/json")],
                r#"{"code":200,"url":"https://cdn.example.invalid/parsed.m3u8"}"#,
            )
        }),
    ))
    .await;

    let rj = AppRJ::new();
    let direct_recipe = json!({
        "content": "100",
        "line": "直连",
        "code": "direct",
        "index": 0,
        "nid": "1",
        "value": "https://origin.example.invalid/video.m3u8",
        "parsers": [],
        "ua": "SourinTest/1.0"
    });
    let direct_id = format!(
        "app-rj:v1|{}",
        sourin_core::csp::app99::b64_encode(&serde_json::to_vec(&direct_recipe).expect("encode direct"))
    );
    let direct_resolved = rj.play_resolved("直连", &direct_id, "").await.expect("AppRJ direct");
    assert_eq!(direct_resolved.len(), 1);
    assert_eq!(direct_resolved[0].1, StreamOrigin::Source);

    let parser_recipe = json!({
        "content": "100",
        "line": "解析线",
        "code": "parsed",
        "index": 0,
        "nid": "1",
        "value": "vid_raw_id",
        "parsers": [format!("http://127.0.0.1:{rj_port}/parse?url=")],
        "ua": "SourinTest/1.0"
    });
    let parser_id = format!(
        "app-rj:v1|{}",
        sourin_core::csp::app99::b64_encode(&serde_json::to_vec(&parser_recipe).expect("encode parser"))
    );
    let parser_resolved = rj.play_resolved("解析线", &parser_id, "").await.expect("AppRJ parser");
    assert_eq!(parser_resolved.len(), 1);
    assert_eq!(parser_resolved[0].0.url, "https://cdn.example.invalid/parsed.m3u8");
    assert_eq!(parser_resolved[0].1, StreamOrigin::Parser);

    yunduo_task.abort();
    rj_task.abort();
}

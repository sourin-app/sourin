use super::*;
use crate::csp::http_context::test_support::{custom, serve, Request};
use crate::csp::pan_playback_guard::{self, PlaybackOwner};
use crate::csp::provider::CspProvider;
use crate::provider::MediaProvider;
use axum::{http::{Method, StatusCode}, response::{IntoResponse, Response}};
use serde_json::json;
use std::sync::Arc;

const ROOM: &str = "6979222";
const METADATA: &str = "/api/RoomApi/room/6979222";
const CHALLENGE: &str = "/wgapi/livenc/liveweb/websec/getEncryption";
const PLAY: &str = "/lapi/live/getH5PlayV1/6979222";

fn room() -> Value {
    json!({"error":0,"data":{"room_id":ROOM,"room_name":"Fixture room",
        "owner_name":"Fixture host","room_status":"1","room_thumb":"https://media.invalid/cover.jpg"}})
}

fn challenge() -> Value {
    json!({"error":0,"data":{"key":"public-test-key","rand_str":"seed","enc_time":2,
        "is_special":0,"enc_data":"fixture+data/=="}})
}

fn play() -> Value {
    json!({"error":0,"data":{"room_id":6979222,"rtmp_url":"https://media.invalid/live",
        "rtmp_live":"original.flv?token=fixture&expire=300","rate":2,
        "multirates":[{"rate":0,"name":"Original"},{"rate":2,"name":"HD"}]}})
}

fn dated(value: Value) -> Response {
    ([("date", "Tue, 14 Nov 2023 22:13:20 GMT")], value.to_string()).into_response()
}

fn response(request: Request) -> Response {
    match request.uri.path() {
        METADATA => room().to_string().into_response(),
        CHALLENGE => dated(challenge()),
        PLAY => play().to_string().into_response(),
        _ => panic!("Unexpected request: {}", request.uri.path()),
    }
}

fn site(origin: &str) -> AllLive {
    let mut site = AllLive::new();
    site.platform_b_detail_base = origin.into();
    site.list_bases[1] = origin.into();
    site
}

fn provider(site: AllLive) -> CspProvider {
    CspProvider::for_test("douyu-fixture", Arc::new(site), "")
}

async fn stream(provider: &CspProvider) -> crate::model::Result<Vec<crate::model::StreamCandidate>> {
    tokio::time::timeout(Duration::from_secs(3), provider.live_stream("douyu@6979222"))
        .await.expect("loopback Douyu request exceeded fixture budget")
}

fn private_data_stays_private(message: &str) {
    for private in ["upstream-marker", "public-test-key", "fixture+data", "token=", "http://", "https://"] {
        assert!(!message.contains(private), "response details escaped into error: {message}");
    }
}

#[test]
fn douyu_auth_matches_independent_vectors_and_rejects_unbounded_work() {
    let mut key = challenge()["data"].clone();
    assert_eq!(douyu_auth(&key, ROOM, 1700000000).unwrap(), "c084ce69399fa5d87fbda97be8b7befa");
    key["is_special"] = json!(1);
    assert_eq!(douyu_auth(&key, ROOM, 1700000000).unwrap(), "73810131d86c959e9ba9c32e82577866");
    for (field, invalid) in [
        ("key", json!("")), ("rand_str", json!(null)), ("enc_data", json!("")),
        ("enc_time", json!(-1)), ("enc_time", json!(10001)), ("enc_time", json!("2")),
        ("is_special", json!(2)), ("is_special", json!(null)),
    ] {
        let mut key = challenge()["data"].clone(); key[field] = invalid;
        assert!(douyu_auth(&key, ROOM, 1700000000).is_err(), "accepted invalid {field}");
    }
}

#[test]
fn douyu_server_date_uses_one_timestamp_with_local_fallback() {
    assert_eq!(douyu_timestamp(Some("Tue, 14 Nov 2023 22:13:20 GMT")), 1700000000);
    let before = chrono::Utc::now().timestamp();
    for value in [None, Some("invalid"), Some("Thu, 01 Jan 1970 00:00:00 GMT")] {
        assert!(douyu_timestamp(value) >= before);
        assert!(douyu_timestamp(value) <= chrono::Utc::now().timestamp());
    }
}

#[tokio::test]
async fn douyu_provider_requests_metadata_challenge_and_play_once_without_media_or_credentials() {
    let fixture = serve(response).await;
    let provider = provider(site(&fixture.url));
    let lines = stream(&provider).await.unwrap();
    assert_eq!(lines.len(), 1);
    assert_eq!(lines[0].url, "https://media.invalid/live/original.flv?token=fixture&expire=300");
    assert_eq!(lines[0].label.as_deref(), Some("HD"));
    assert_eq!(lines[0].headers, vec![
        ("User-Agent".to_string(), "libmpv".to_string()),
        ("Icy-MetaData".to_string(), "1".to_string()),
        ("Referer".to_string(), "https://www.douyu.com/".to_string()),
    ]);
    let hits = fixture.hits.lock().unwrap();
    assert_eq!(hits.iter().map(|hit| hit.uri.path()).collect::<Vec<_>>(), [METADATA, CHALLENGE, PLAY]);
    for hit in hits.iter() {
        assert!(!hit.headers.contains_key("authorization"));
        assert!(!hit.headers.contains_key("cookie"));
    }
    assert_eq!(hits[0].headers["user-agent"], UA);
    assert_eq!(hits[1].headers["user-agent"], DOUYU_UA);
    assert_eq!(hits[2].headers["user-agent"], DOUYU_UA);
    assert_eq!(hits[1].method, Method::GET);
    assert_eq!(hits[1].uri.query(), Some(format!("did={DOUYU_DID}").as_str()));
    assert_eq!(hits[2].method, Method::POST);
    assert_eq!(hits[2].headers["content-type"], "application/x-www-form-urlencoded");
    assert_eq!(hits[2].headers["origin"], PLATFORM_B_WEB);
    let body_url = reqwest::Url::parse(&format!("http://fixture.invalid/?{}", String::from_utf8_lossy(&hits[2].body))).unwrap();
    let body = body_url.query_pairs().into_owned().collect::<std::collections::BTreeMap<_, _>>();
    assert_eq!(body.len(), 10);
    assert_eq!(body["auth"], "c084ce69399fa5d87fbda97be8b7befa");
    assert_eq!(body["tt"], "1700000000");
    assert_eq!(body["did"], DOUYU_DID);
    assert_eq!(body["enc_data"], "fixture+data/==");
    for field in ["rate", "hevc", "fa", "ive"] { assert_eq!(body[field], "0"); }
    assert_eq!(body["cdn"], "");
    assert_eq!(body["ver"], "Douyu_new");
}

#[tokio::test]
async fn douyu_failures_stop_at_the_failing_stage_without_retry_or_response_leak() {
    for (stage, expected_hits) in [(CHALLENGE, 2), (PLAY, 3)] {
        for status in [StatusCode::FORBIDDEN, StatusCode::TOO_MANY_REQUESTS, StatusCode::SERVICE_UNAVAILABLE] {
            let fixture = serve(move |request| {
                if request.uri.path() == stage { (status, "upstream-marker").into_response() }
                else { response(request) }
            }).await;
            let error = stream(&provider(site(&fixture.url))).await.unwrap_err();
            assert!(error.message.contains(&format!("HTTP {}", status.as_u16())));
            private_data_stays_private(&error.message);
            assert_eq!(fixture.hits.lock().unwrap().len(), expected_hits);
        }
        for invalid in [json!({"error":-9,"msg":"upstream-marker","data":""}),
            json!({"error":0,"data":null}), json!({"msg":"upstream-marker"})] {
            let fixture = serve(move |request| {
                if request.uri.path() == stage { invalid.to_string().into_response() }
                else { response(request) }
            }).await;
            private_data_stays_private(&stream(&provider(site(&fixture.url))).await.unwrap_err().message);
            assert_eq!(fixture.hits.lock().unwrap().len(), expected_hits);
        }
    }
}

#[tokio::test]
async fn douyu_redirects_never_forward_challenge_or_signed_form() {
    for (stage, expected_hits) in [(CHALLENGE, 2), (PLAY, 3)] {
        let landed = serve(|_| panic!("redirect must not be followed")).await;
        let destination = format!("{}/unexpected", landed.url);
        let fixture = serve(move |request| {
            if request.uri.path() == stage {
                (StatusCode::TEMPORARY_REDIRECT, [("location", destination.clone())]).into_response()
            } else { response(request) }
        }).await;
        assert!(stream(&provider(site(&fixture.url))).await.unwrap_err().message.contains("HTTP 307"));
        assert_eq!(fixture.hits.lock().unwrap().len(), expected_hits);
        assert!(landed.hits.lock().unwrap().is_empty());
    }
}

#[tokio::test]
async fn douyu_offline_and_invalid_room_stop_before_challenge() {
    let fixture = serve(|request| {
        assert_eq!(request.uri.path(), METADATA);
        let mut value = room(); value["data"]["room_status"] = json!("2");
        value.to_string().into_response()
    }).await;
    let provider = provider(site(&fixture.url));
    assert!(stream(&provider).await.unwrap_err().message.contains("未开播"));
    assert!(provider.live_stream("douyu@../6979222").await.is_err());
    assert_eq!(fixture.hits.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn douyu_malformed_or_oversized_responses_stop_at_the_current_stage() {
    for (stage, expected_hits) in [(CHALLENGE, 2), (PLAY, 3)] {
        for body in ["<html>upstream-marker</html>".to_string(), "x".repeat(DOUYU_MAX_RESPONSE + 1),
            json!({"error":0,"data":{"enc_time":10001}}).to_string()] {
            let fixture = serve(move |request| {
                if request.uri.path() == stage { body.clone().into_response() }
                else { response(request) }
            }).await;
            private_data_stays_private(&stream(&provider(site(&fixture.url))).await.unwrap_err().message);
            assert_eq!(fixture.hits.lock().unwrap().len(), expected_hits);
        }
    }
}

#[test]
fn douyu_media_uses_matching_room_and_preserves_exact_signed_url() {
    let mut data = play()["data"].clone();
    assert_eq!(parse_douyu_stream(&data, ROOM).unwrap().title, "HD");
    assert!(parse_douyu_stream(&data, "42").is_err());
    for invalid in ["javascript:upstream-marker", "https://user:pass@media.invalid/live", "https://media.invalid/live?token=fixture"] {
        data["rtmp_url"] = json!(invalid);
        assert!(parse_douyu_stream(&data, ROOM).is_err());
    }
    for invalid in ["//other.invalid/live", "https://other.invalid/live", "live.flv#fragment", "live\n.flv"] {
        let mut data = play()["data"].clone(); data["rtmp_live"] = json!(invalid);
        assert!(parse_douyu_stream(&data, ROOM).is_err());
    }
    let mut data = play()["data"].clone();
    data["is_mixed"] = json!(1); data["mixed_url"] = json!("https://media.invalid/mixed");
    data["mixed_live"] = json!("official.flv?keep=original");
    assert_eq!(parse_douyu_stream(&data, ROOM).unwrap().id,
        format!("{}@{}", "douyu", "https://media.invalid/mixed/official.flv?keep=original"));
}

#[tokio::test]
async fn douyu_existing_playback_scope_cancellation_stops_further_requests_and_late_result() {
    for (stage, expected_hits) in [(METADATA, 1), (CHALLENGE, 2), (PLAY, 3)] {
        let owner = PlaybackOwner { consumer: format!("douyu-cancel-{stage}"), generation: 1 };
        pan_playback_guard::register(Some(owner.clone())).unwrap();
        let invalidate = owner.clone();
        let fixture = serve(move |request| {
            if request.uri.path() == stage { pan_playback_guard::invalidate(&invalidate); }
            response(request)
        }).await;
        let provider = provider(site(&fixture.url));
        let result = pan_playback_guard::with_scope(Some(owner), stream(&provider)).await;
        assert!(result.unwrap_err().message.contains("过期"));
        assert_eq!(fixture.hits.lock().unwrap().len(), expected_hits);
    }
}

#[tokio::test]
async fn douyu_provider_rejects_private_and_malformed_original_media_fields() {
    for (field, invalid) in [
        ("rtmp_url", "http://127.0.0.1/live"),
        ("rtmp_url", "http://192.168.1.2/live"),
        ("rtmp_url", "http://10.0.0.1/live"),
        ("rtmp_url", "http://[::1]/live"),
        ("rtmp_url", "http://localhost/live"),
        ("rtmp_url", "http://server.local/live"),
        ("rtmp_url", " https://media.invalid/live"),
        ("rtmp_url", "https://media.invalid/live "),
        ("rtmp_url", "https://media.\ninvalid/live"),
        ("rtmp_url", "https://media.invalid\\live"),
        ("rtmp_url", "https://media.invalid/li ve"),
        ("rtmp_live", " original.flv?token=value"),
        ("rtmp_live", "original.flv?token=value "),
        ("rtmp_live", "original.flv?token=va lue"),
        ("rtmp_live", "folder\\original.flv"),
        ("rtmp_live", "original.flv?token=va\tlue"),
    ] {
        let fixture = serve(move |request| {
            if request.uri.path() == PLAY {
                let mut value = play(); value["data"][field] = json!(invalid);
                value.to_string().into_response()
            } else { response(request) }
        }).await;
        let error = stream(&provider(site(&fixture.url))).await.unwrap_err();
        assert_eq!(error.kind, crate::model::ErrorKind::Parse);
        private_data_stays_private(&error.message);
        assert_eq!(fixture.hits.lock().unwrap().len(), 3);
    }
    let mut mixed = play()["data"].clone();
    mixed["is_mixed"] = json!(1);
    mixed["mixed_url"] = json!("http://192.168.1.2/live");
    mixed["mixed_live"] = json!("original.flv");
    assert!(parse_douyu_stream(&mixed, ROOM).is_err());
}

#[tokio::test]
async fn douyu_provider_preserves_encoded_signature_bytes_without_decoding_or_reserializing() {
    const SIGNED_PATH: &str = "original.flv?signature=a%2Bb%2F%3D&raw=two+words&encoded=two%20words&slash=%2f&dup=1&dup=2";
    let fixture = serve(|request| {
        if request.uri.path() == PLAY {
            let mut value = play(); value["data"]["rtmp_live"] = json!(SIGNED_PATH);
            value.to_string().into_response()
        } else { response(request) }
    }).await;
    let lines = stream(&provider(site(&fixture.url))).await.unwrap();
    assert_eq!(lines[0].url, format!("https://media.invalid/live/{SIGNED_PATH}"));
    assert_eq!(fixture.hits.lock().unwrap().len(), 3);
}

#[tokio::test]
async fn douyu_current_proxy_applies_to_both_steps_and_failure_never_goes_direct() {
    let origin = serve(|_| panic!("direct fallback must not happen")).await;
    let store = Arc::new(crate::proxy::ProxyStore::new());
    let second = serve(move |request| {
        assert_eq!(request.uri.path(), PLAY);
        (StatusCode::FORBIDDEN, "upstream-marker").into_response()
    }).await;
    let next = second.url.clone(); let change = store.clone();
    let first = serve(move |request| {
        if request.uri.path() == CHALLENGE { custom(&change, &next); }
        response(request)
    }).await;
    custom(&store, &first.url);
    let site = site(&origin.url);
    site.set_http_context(store, "douyu-fixture");
    let error = stream(&provider(site)).await.unwrap_err();
    assert!(error.message.contains("HTTP 403"));
    private_data_stays_private(&error.message);
    assert_eq!(first.hits.lock().unwrap().len(), 2);
    assert_eq!(second.hits.lock().unwrap().len(), 1);
    assert!(origin.hits.lock().unwrap().is_empty());
}

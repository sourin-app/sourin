use super::*;
use crate::csp::http_context::test_support::{custom, scratch, serve, Request};
use crate::{provider::ListRequest, state::AppState};
use axum::{http::{Method, StatusCode}, response::IntoResponse};
use std::{io::Write, sync::Arc, time::Duration};

const KEY: &str = "0123456789abcdef";
const IV: &str = "fedcba9876543210";
const FIXTURE_UA: &str = "AppGet loopback fixture/1";
const VID: &str = "71 +&/";

#[derive(Clone, Copy)]
enum Entry { EncryptedGet, PlayPost }

fn cfg(base: &str, entry: Entry) -> Cfg {
    Cfg {
        site: base.to_string(), data_key: KEY.into(), data_iv: IV.into(),
        device_id: "fixture-device".into(), version: "fixture-version".into(),
        ua: FIXTURE_UA.into(),
        token: match entry { Entry::EncryptedGet => String::new(), Entry::PlayPost => "fixture-token".into() },
        compact: false,
    }
}

fn encrypted(value: Value) -> String {
    use aes::cipher::{block_padding::Pkcs7, BlockEncryptMut, KeyIvInit};
    let plain = value.to_string();
    let mut buffer = vec![0; plain.len() + 16];
    buffer[..plain.len()].copy_from_slice(plain.as_bytes());
    let cipher = cbc::Encryptor::<aes::Aes128>::new_from_slices(KEY.as_bytes(), IV.as_bytes()).unwrap()
        .encrypt_padded_mut::<Pkcs7>(&mut buffer, plain.len()).unwrap();
    serde_json::json!({"code":1,"data":b64_encode(cipher)}).to_string()
}

fn media(label: &str) -> String { format!("http://media.invalid/fixture-{label}.m3u8") }

fn payload(entry: Entry, label: &str) -> String {
    match entry {
        Entry::EncryptedGet => encrypted(serde_json::json!({"fixture":label})),
        Entry::PlayPost => serde_json::json!({"code":1,"data":{"url":media(label)}}).to_string(),
    }
}

fn assert_headers(request: &Request, entry: Entry) {
    assert_eq!(request.headers["user-agent"], FIXTURE_UA);
    assert_eq!(request.headers["accept"], "*/*");
    assert_eq!(request.headers["connection"], "Keep-Alive");
    assert_eq!(request.headers["content-type"], "application/x-www-form-urlencoded");
    assert_eq!(request.headers["app-version-code"], "fixture-version");
    assert_eq!(request.headers["app-ui-mode"], "light");
    assert_eq!(request.headers["app-user-device-id"], "fixture-device");
    assert_eq!(request.headers["app-api-verify-sign"], "");
    assert!(request.headers["app-api-verify-time"].to_str().unwrap().parse::<u64>().unwrap() > 0);
    assert!(!request.headers.contains_key("cookie"));
    assert!(!request.headers.contains_key("authorization"));
    match entry {
        Entry::EncryptedGet => assert!(!request.headers.contains_key("app-user-token")),
        Entry::PlayPost => assert_eq!(request.headers["app-user-token"], "fixture-token"),
    }
}

fn assert_request(request: &Request, entry: Entry) {
    assert_headers(request, entry);
    match entry {
        Entry::EncryptedGet => {
            assert_eq!(request.method, Method::GET);
            assert!(request.body.is_empty());
            assert_eq!(request.uri.query(), Some("first=alpha%2Bbeta&second=two"));
            assert!(matches!(request.uri.path(), "/probe" | "/landed"));
        }
        Entry::PlayPost => {
            assert_eq!(request.method, Method::POST);
            assert_eq!(request.body.as_ref(), br#"{"url":"71 +&/"}"#);
            assert!(request.uri.query().is_none());
            assert!(request.uri.path() == P_VOD_PARSE || request.uri.path() == "/landed");
        }
    }
    if request.uri.path() != "/landed" { assert!(!request.headers.contains_key("referer")); }
}

async fn fetch(site: &AppGet, base: &str, entry: Entry) -> Result<String, String> {
    tokio::time::timeout(Duration::from_secs(3), async {
        let cfg = cfg(base, entry);
        match entry {
            Entry::EncryptedGet => site.get_decoded(&cfg, "/probe?first=alpha%2Bbeta&second=two", "fixture")
                .await.map(|v| v["fixture"].as_str().unwrap().to_string()),
            Entry::PlayPost => site.vod_parse(&cfg, VID, "fixture-line").await.map(|plays| {
                assert_eq!(plays.len(), 1);
                assert_eq!(plays[0].label.as_deref(), Some("fixture-line"));
                assert_eq!(plays[0].headers, vec![("User-Agent".to_string(), FIXTURE_UA.to_string())]);
                plays[0].url.clone()
            }),
        }
    }).await.expect("loopback AppGet request exceeded fixture budget")
}

fn expected(entry: Entry, label: &str) -> String {
    match entry { Entry::EncryptedGet => label.into(), Entry::PlayPost => media(label) }
}

async fn exercise(entry: Entry) {
    let origin = serve(move |r| { assert_request(&r, entry); payload(entry, "origin").into_response() }).await;
    let first = serve(move |r| {
        assert_request(&r, entry); assert_eq!(r.uri.scheme_str(), Some("http"));
        payload(entry, "first").into_response()
    }).await;
    let redirect = format!("{}/landed{}", origin.url, match entry {
        Entry::EncryptedGet => "?first=alpha%2Bbeta&second=two", Entry::PlayPost => "",
    });
    let mut gzip = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    gzip.write_all(payload(entry, "second").as_bytes()).unwrap();
    let compressed = gzip.finish().unwrap();
    let second = serve(move |r| {
        assert_request(&r, entry); assert_eq!(r.uri.scheme_str(), Some("http"));
        if r.uri.path() != "/landed" {
            (StatusCode::TEMPORARY_REDIRECT, [("location", redirect.clone()),
                ("set-cookie", "fixture=must-not-persist; Path=/".into())]).into_response()
        } else { ([("content-encoding", "gzip")], compressed.clone()).into_response() }
    }).await;
    let site = AppGet::new();
    assert_eq!(fetch(&site, &origin.url, entry).await.unwrap(), expected(entry, "origin"));
    let store = Arc::new(crate::proxy::ProxyStore::new());
    custom(&store, &first.url);
    crate::csp::http_context::test_support::use_global(&store, "appget-loopback");
    site.set_http_context(store.clone(), "appget-loopback");
    assert_eq!(fetch(&site, &origin.url, entry).await.unwrap(), expected(entry, "first"));
    custom(&store, &second.url);
    assert_eq!(fetch(&site, &origin.url, entry).await.unwrap(), expected(entry, "second"));
    assert_eq!(first.hits.lock().unwrap().len(), 1);
    let second_hits = second.hits.lock().unwrap().clone();
    assert_eq!(second_hits.len(), 2);
    assert_eq!(second_hits[0].body, second_hits[1].body);
    assert_eq!(second_hits[0].headers["app-api-verify-time"], second_hits[1].headers["app-api-verify-time"]);
    let encoding = origin.hits.lock().unwrap()[0].headers["accept-encoding"].clone();
    assert!(encoding.to_str().unwrap().contains("gzip"));
    for r in first.hits.lock().unwrap().iter().chain(second_hits.iter()) { assert_eq!(r.headers["accept-encoding"], encoding); }
    let rejected = serve(move |r| { assert_request(&r, entry); (StatusCode::BAD_GATEWAY, "fixture rejected").into_response() }).await;
    custom(&store, &rejected.url);
    assert!(fetch(&site, &origin.url, entry).await.unwrap_err().contains("HTTP 502"));
    assert_eq!(rejected.hits.lock().unwrap().len(), 1);
    let invalid = serve(move |r| { assert_request(&r, entry); "fixture invalid JSON".into_response() }).await;
    custom(&store, &invalid.url);
    assert!(fetch(&site, &origin.url, entry).await.unwrap_err().contains("不是合法 JSON"));
    assert_eq!(invalid.hits.lock().unwrap().len(), 1);
    let unused = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    custom(&store, &format!("http://{}", unused.local_addr().unwrap())); drop(unused);
    assert!(fetch(&site, &origin.url, entry).await.is_err());
    assert_eq!(origin.hits.lock().unwrap().len(), 1, "failures cannot retry directly");
    store.set(crate::proxy::GLOBAL_PROXY, crate::proxy::ProxyConfig::default()).unwrap();
    assert_eq!(fetch(&site, &origin.url, entry).await.unwrap(), expected(entry, "origin"));
    assert_eq!(origin.hits.lock().unwrap().len(), 2);
}

#[tokio::test]
async fn catalog_proxy_appget_encrypted_get_keeps_headers_and_policy() { exercise(Entry::EncryptedGet).await; }

#[tokio::test]
async fn catalog_proxy_appget_play_post_keeps_exact_bytes_and_policy() { exercise(Entry::PlayPost).await; }

#[tokio::test]
async fn appget_catalog_to_playback_replays_on_loopback() {
    use serde_json::json;
    let origin = serve(|request| {
        assert_eq!(request.method, Method::GET);
        let data = match request.uri.path() {
            P_INIT => json!({
                "type_list": [
                    {"type_id": 7, "type_name": "分类甲"},
                    {"type_id": 8, "type_name": "分类乙"},
                    {"type_id": 9, "type_name": "分类丙"}
                ],
                "recommend_list": [{"vod_id": 70, "vod_name": "首页推荐"}]
            }),
            P_FILTER => {
                assert_eq!(request.uri.query(), Some("page=1&type_id=7"));
                json!({"recommend_list": [{"vod_id": 71, "vod_name": "示例条目"}]})
            }
            P_SEARCH => {
                assert_eq!(request.uri.query(), Some("keywords=example&page=1"));
                json!({"search_list": [{"vod_id": 71, "vod_name": "示例条目"}]})
            }
            P_DETAIL => {
                assert_eq!(request.uri.query(), Some("vod_id=71"));
                json!({"vod": {"vod_name": "示例条目"}, "vod_play_list": [{
                    "player_info": {"show": "线路甲"},
                    "urls": [
                        {"name": "正片", "url": "https://media.invalid/clip.m3u8?ref=page.html"},
                        {"name": "播放页", "url": "https://catalog.invalid/player.htm?part=2"}
                    ]
                }]})
            }
            _ => panic!("只允许请求目录和详情"),
        };
        encrypted(data).into_response()
    }).await;
    let ext = json!({"url": origin.url, "dataKey": KEY, "dataIv": IV}).to_string();
    let site = AppGet::new();
    let home = site.home(&ext).await.unwrap();
    assert_eq!(home.categories.len(), 3);
    assert_eq!(home.items[0].id, "70");
    let list = site.list(&home.categories[0].id, 1, &ext).await.unwrap();
    let search = site.search("example", 1, &ext).await.unwrap();
    assert_eq!(search.items[0].id, list.items[0].id);
    let detail = site.detail(&list.items[0].id, &ext).await.unwrap();
    assert_eq!(detail.title, "示例条目");
    assert_eq!(detail.episodes.len(), 2);
    for (episode, (url, label)) in detail.episodes.iter().zip([
        ("https://media.invalid/clip.m3u8?ref=page.html", "线路甲"),
        ("https://catalog.invalid/player.htm?part=2", "线路甲（需 parse）"),
    ]) {
        let plays = site.play(&episode.flag, &episode.id, &ext).await.unwrap();
        assert_eq!(plays[0].url, url);
        assert_eq!(plays[0].label.as_deref(), Some(label));
    }
    assert_eq!(origin.hits.lock().unwrap().len(), 4);
}

async fn assert_list(state: &AppState, id: &str, label: &str) {
    let provider = state.registry.get(id).unwrap();
    let page = tokio::time::timeout(Duration::from_secs(3), provider.list(ListRequest {
        category_id: "1".into(), page: 2, ..Default::default()
    })).await.expect("loopback AppGet factory list exceeded fixture budget").unwrap();
    assert_eq!(page.items.len(), 1); assert_eq!(page.items[0].title, label);
    assert_eq!(page.page, 2); assert_eq!(page.total, Some(21));
}

fn list_payload(label: &str) -> String {
    encrypted(serde_json::json!({"recommend_list":[{"vod_id":71,"vod_name":label}],"total":21}))
}

#[tokio::test]
async fn catalog_proxy_appget_import_runtime_hot_change_and_restore() {
    let origin = serve(|_| StatusCode::IM_A_TEAPOT.into_response()).await;
    let base = origin.url.clone();
    let subscription = serde_json::json!({"sites":[{"key":"appget-local","name":"AppGet local",
        "type":3,"api":"csp_AppGet","ext":{"url":base,"dataKey":KEY,"dataIv":IV,
        "deviceId":"fixture-device","version":"fixture-version","ua":FIXTURE_UA}}]});
    let first = serve(move |r| {
        assert_eq!(r.uri.scheme_str(), Some("http"));
        if r.uri.path() == "/subscription.json" { return axum::Json(subscription.clone()).into_response(); }
        assert_headers(&r, Entry::EncryptedGet); assert_eq!(r.method, Method::GET); assert!(r.body.is_empty());
        match r.uri.path() {
            P_INIT => encrypted(serde_json::json!({"type_list":[{"type_id":1,"type_name":"电影"}],
                "recommend_list":[{"vod_id":70,"vod_name":"home fixture"}]})).into_response(),
            P_FILTER => { assert_eq!(r.uri.query(), Some("page=2&type_id=1")); list_payload("first").into_response() },
            _ => StatusCode::NOT_FOUND.into_response(),
        }
    }).await;
    let second = serve(|r| {
        assert_headers(&r, Entry::EncryptedGet); assert_eq!(r.method, Method::GET); assert!(r.body.is_empty());
        assert_eq!(r.uri.scheme_str(), Some("http")); assert_eq!(r.uri.path(), P_FILTER);
        assert_eq!(r.uri.query(), Some("page=2&type_id=1")); list_payload("second").into_response()
    }).await;
    let root = scratch("appget-proxy-factories"); let dir = root.join("data");
    std::fs::create_dir(&dir).unwrap(); std::fs::write(dir.join("remote-pref.json"), r#"{"auto_start":false}"#).unwrap();
    let state = AppState::bootstrap(dir.clone()).await.unwrap(); custom(&state.proxy, &first.url);
    let report = tokio::time::timeout(Duration::from_secs(5), crate::tvbox::import_tvbox_config(
        &state, &format!("{}/subscription.json", origin.url)
    )).await.expect("loopback AppGet import exceeded fixture budget").unwrap();
    assert!(report["skipped"].as_array().unwrap().is_empty(), "{report}");
    let rows = report["imported"].as_array().unwrap(); assert_eq!(rows.len(), 1, "{report}");
    let row = &rows[0]; assert_eq!(row["api"], "csp_AppGet"); assert_eq!(row["categories"], 1);
    assert!(row["probeFailed"].is_null(), "{row}"); assert_eq!(row["persisted"], true);
    let id = row["id"].as_str().unwrap().to_string();
    crate::csp::http_context::test_support::use_global(&state.proxy, &id);
    assert_list(&state, &id, "first").await;
    assert_eq!(first.hits.lock().unwrap().len(), 3, "subscription, home, runtime list");
    custom(&state.proxy, &second.url); assert_list(&state, &id, "second").await;
    drop(state); let restored = AppState::bootstrap(dir).await.unwrap(); assert_list(&restored, &id, "second").await;
    assert_eq!(second.hits.lock().unwrap().len(), 2); assert!(origin.hits.lock().unwrap().is_empty());
    drop(restored); let _ = std::fs::remove_dir_all(root);
}

fn result_provider(base: &str) -> super::super::provider::CspProvider {
    super::super::provider::CspProvider::new(
        "appget-result", "AppGet result", "csp_AppGet",
        &serde_json::json!({"url":base,"dataKey":KEY,"dataIv":IV}).to_string(),
        vec![crate::model::TvboxCategoryEntry {
            id: "old".into(), name: "Imported snapshot".into(), pid: None,
        }], true, false,
    ).unwrap()
}

#[tokio::test]
async fn appget_successful_empty_categories_replace_current_and_imported_directory() {
    use crate::provider::MediaProvider;
    use std::sync::atomic::{AtomicUsize, Ordering};
    let count = Arc::new(AtomicUsize::new(0));
    let requests = count.clone();
    let origin = serve(move |r| {
        assert_eq!(r.method, Method::GET);
        assert_eq!(r.uri.path(), P_INIT);
        let categories = match requests.fetch_add(1, Ordering::SeqCst) {
            0 => serde_json::json!([{"type_id":17,"type_name":"Current"}]),
            _ => serde_json::json!([]),
        };
        encrypted(serde_json::json!({"type_list":categories,"recommend_list":[]})).into_response()
    }).await;
    let provider = result_provider(&origin.url);
    let first = provider.categories().await.unwrap();
    assert_eq!(first.len(), 1);
    assert_eq!((&*first[0].id, &*first[0].name), ("17", "Current"));
    assert!(provider.categories().await.expect("explicit empty directory is success").is_empty());
    assert!(provider.home().await.expect("empty directory also clears home sections").is_empty());
    assert_eq!(count.load(Ordering::SeqCst), 3);
}

#[tokio::test]
async fn appget_successful_empty_list_preserves_requested_page_and_total() {
    use crate::provider::MediaProvider;
    let origin = serve(|r| {
        assert_eq!(r.method, Method::GET);
        assert_eq!(r.uri.path(), P_FILTER);
        assert_eq!(r.uri.query(), Some("page=3&type_id=17"));
        encrypted(serde_json::json!({"recommend_list":[],"total":0})).into_response()
    }).await;
    let page = result_provider(&origin.url).list(ListRequest {
        category_id: "17".into(), page: 3, ..Default::default()
    }).await.expect("explicit empty content is success");
    assert!(page.items.is_empty());
    assert_eq!(page.page, 3);
    assert_eq!(page.total, Some(0));
    assert_eq!(origin.hits.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn appget_successful_empty_search_is_a_normal_zero_result() {
    use crate::provider::MediaProvider;
    let origin = serve(|r| {
        assert_eq!(r.method, Method::GET);
        assert_eq!(r.uri.path(), P_SEARCH);
        assert_eq!(r.uri.query(), Some("keywords=no%20match&page=1"));
        encrypted(serde_json::json!({"search_list":[]})).into_response()
    }).await;
    let page = result_provider(&origin.url).search("no match", 1).await
        .expect("explicit empty search must not mark the source failed");
    assert!(page.items.is_empty());
    assert_eq!(page.page, 1);
    assert_eq!(origin.hits.lock().unwrap().len(), 1);
}

async fn assert_appget_failure_kind(status: StatusCode, body: String, kind: crate::model::ErrorKind) {
    use crate::provider::MediaProvider;
    let origin = serve(move |_| (status, body.clone()).into_response()).await;
    let provider = result_provider(&origin.url);
    let errors = [
        provider.home().await.unwrap_err(),
        provider.categories().await.unwrap_err(),
        provider.list(ListRequest { category_id: "17".into(), page: 1, ..Default::default() }).await.unwrap_err(),
        provider.search("fixture", 1).await.unwrap_err(),
    ];
    assert_eq!(origin.hits.lock().unwrap().len(), 4);
    for error in errors { assert_eq!(error.kind, kind, "{}", error.message); }
}

#[tokio::test]
async fn appget_failure_kind_preserves_invalid_payload_as_parse() {
    for payload in [
        serde_json::json!({"banner_list":[]}),
        serde_json::json!({"type_list":{},"recommend_list":{},"search_list":{}}),
        serde_json::json!({"type_list":[{}],"recommend_list":[{}],"search_list":[{}]}),
    ] {
        assert_appget_failure_kind(StatusCode::OK, encrypted(payload), crate::model::ErrorKind::Parse).await;
    }
}

#[tokio::test]
async fn appget_failure_kind_preserves_json_and_decryption_failures_as_parse() {
    for body in ["not JSON".to_string(),
        serde_json::json!({"code":1,"data":"invalid cipher"}).to_string(),
        serde_json::json!({"code":1,"data":""}).to_string(),
        serde_json::json!({"code":0,"msg":"fixture rejection"}).to_string()] {
        assert_appget_failure_kind(StatusCode::OK, body, crate::model::ErrorKind::Parse).await;
    }
}

#[tokio::test]
async fn appget_failure_kind_preserves_http_status_as_network() {
    assert_appget_failure_kind(StatusCode::SERVICE_UNAVAILABLE, "fixture unavailable".into(), crate::model::ErrorKind::Network).await;
}

#[tokio::test]
async fn appget_failure_kind_preserves_connection_failure_as_network() {
    use crate::provider::MediaProvider;
    let socket = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = format!("http://{}", socket.local_addr().unwrap());
    let provider = result_provider(&address);
    drop(socket);
    let error = tokio::time::timeout(Duration::from_secs(3), provider.categories())
        .await.expect("closed loopback port must fail promptly").unwrap_err();
    assert_eq!(error.kind, crate::model::ErrorKind::Network, "{}", error.message);
    assert!(error.message.contains("连接上游失败"), "{}", error.message);
    assert!(!error.message.contains(&address), "{}", error.message);
}

#[tokio::test]
async fn appget_failure_preserves_http_status_without_exposing_request_or_response() {
    let origin = serve(|_| (StatusCode::FORBIDDEN, "fixture-response-private").into_response()).await;
    let site = AppGet::new();
    let config = cfg(&origin.url, Entry::EncryptedGet);
    let errors = [
        site.get_decoded(&config, "/fixture?key=fixture-query-private", "搜索").await.unwrap_err(),
        site.vod_parse(&config, VID, "fixture").await.err().expect("upstream response must fail"),
    ];
    for error in errors {
        assert!(error.contains("HTTP 403"), "{error}");
        for private in [&origin.url, "fixture-query-private", "fixture-response-private"] {
            assert!(!error.contains(private), "{error}");
        }
    }
}

async fn assert_appget_stream_kind(status: StatusCode, body: String, expected: Option<&str>) {
    let origin = serve(move |r| {
        assert_eq!(r.uri.path(), P_SEARCH);
        (status, body.clone()).into_response()
    }).await;
    let root = scratch("appget-stream-kind");
    let state = AppState::bootstrap(root.clone()).await.unwrap();
    for manifest in state.registry.manifests() { state.registry.set_enabled(&manifest.id, false); }
    let tag = format!("tvbox-vod-v1:{}", "a".repeat(64));
    state.registry.register_with_default_enabled_and_health(
        Arc::new(result_provider(&origin.url)), true, Some(tag.clone()),
    );
    let mut events = Vec::new();
    crate::commands::search_all_stream_with_health(&state, "fixture", 1, |event, lease| {
        events.push((serde_json::to_value(event).unwrap(), lease));
        true
    }).await.unwrap();
    assert_eq!(events.len(), 1);
    let (event, lease) = &events[0];
    assert_eq!(event["provider"], "appget-result");
    assert_eq!(event["kind"], "miss");
    assert_eq!(lease.as_ref().unwrap().config_tag, tag);
    assert_eq!(lease.as_ref().unwrap().provider_id, "appget-result");
    assert_eq!(event["error_kind"].as_str(), expected, "{event}");
    assert_eq!(event["reason"].as_str().unwrap().is_empty(), expected.is_none());
    assert_eq!(origin.hits.lock().unwrap().len(), 1);
    // Legacy callers retain the reason-only shape and normal empty semantics.
    let legacy = state.registry.search_all("fixture", 1).await;
    assert!(legacy.results.is_empty());
    assert_eq!(legacy.skipped, vec![("appget-result".into(), event["reason"].as_str().unwrap().into())]);
    drop(state);
    let _ = std::fs::remove_dir_all(root);
}

#[tokio::test]
async fn appget_stream_kind_preserves_parse_and_lease() {
    assert_appget_stream_kind(StatusCode::OK, encrypted(serde_json::json!({"search_list":{}})), Some("parse")).await;
}

#[tokio::test]
async fn appget_stream_kind_preserves_network_and_lease() {
    assert_appget_stream_kind(StatusCode::SERVICE_UNAVAILABLE, "fixture unavailable".into(), Some("network")).await;
}

#[tokio::test]
async fn appget_stream_kind_does_not_mark_empty_success_as_error() {
    assert_appget_stream_kind(StatusCode::OK, encrypted(serde_json::json!({"search_list":[]})), None).await;
}

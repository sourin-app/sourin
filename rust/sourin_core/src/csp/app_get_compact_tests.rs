use super::*;
use crate::csp::http_context::test_support::{custom, scratch, serve, Request};
use axum::{http::{Method, StatusCode}, response::{IntoResponse, Response}, Json};
use serde_json::json;

const KEY: &str = "0123456789abcdef";
const SECOND: &str = "opaque-second +&/集";

fn encrypted(value: Value) -> Response {
    use aes::cipher::{block_padding::Pkcs7, BlockEncryptMut, KeyIvInit};
    let text = value.to_string();
    let mut bytes = vec![0; text.len() + 16];
    bytes[..text.len()].copy_from_slice(text.as_bytes());
    let cipher = cbc::Encryptor::<aes::Aes128>::new_from_slices(KEY.as_bytes(), KEY.as_bytes()).unwrap()
        .encrypt_padded_mut::<Pkcs7>(&mut bytes, text.len()).unwrap();
    Json(json!({"code":1,"data":b64_encode(cipher)})).into_response()
}

fn respond(request: Request) -> Response {
    let path = request.uri.path();
    if path == "/address.txt" {
        assert_eq!(request.method, Method::GET);
        return "http://api.invalid\nhttp://unused.invalid".into_response();
    }
    if path == "/external" {
        assert_eq!(request.method, Method::GET);
        return Json(json!({"url":"http://media.invalid/third.m3u8"})).into_response();
    }
    if path == "/external.html" {
        assert_eq!(request.method, Method::GET);
        assert!(request.uri.query().unwrap().contains("url="));
        return Json(json!({"data":{"url":"http://media.invalid/fourth.m3u8"}})).into_response();
    }
    assert_eq!(request.method, Method::POST);
    assert_eq!(request.headers["app-version-code"], "120");
    let device_id = request.headers["app-user-device-id"].to_str().unwrap();
    assert!(!device_id.is_empty());
    assert!(device_id == Cfg::parse(&ext()).unwrap().device_id, "设备头应来自配置");
    assert_eq!(request.headers["content-type"], "application/x-www-form-urlencoded");
    assert!(!request.headers.contains_key("authorization"));
    let stamp = request.headers["app-api-verify-time"].to_str().unwrap();
    assert!(stamp.parse::<u64>().unwrap() < 10_000_000_000, "timestamp must use seconds");
    if path == P_VOD_PARSE {
        assert!(!request.headers.contains_key("app-user-token"));
        let signature = request.headers["app-api-verify-sign"].to_str().unwrap();
        assert_eq!(aes_cbc_decrypt(signature, KEY, KEY).unwrap(), stamp.as_bytes());
        let body = std::str::from_utf8(&request.body).unwrap();
        let pairs: std::collections::HashMap<String, String> = reqwest::Url::parse(&format!("http://fixture.invalid/?{body}"))
            .unwrap().query_pairs().into_owned().collect();
        assert_eq!(pairs["parse_api"], "native-parser");
        assert_eq!(pairs["token"], "episode-token+&");
        assert_eq!(aes_cbc_decrypt(&pairs["url"], KEY, KEY).unwrap(), SECOND.as_bytes());
        return encrypted(json!({"json":json!({"url":"http://media.invalid/second.m3u8"}).to_string()}));
    }
    assert!(!request.headers.contains_key("app-api-verify-sign"));
    assert_eq!(request.headers["app-user-token"], "fixture-account");
    let body: Value = serde_json::from_slice(&request.body).unwrap();
    match path {
        P_INIT => {
            assert_eq!(body, json!({}));
            encrypted(json!({"type_list":[{"type_id":7,"type_name":"Movies"}],
                "recommend_list":[{"vod_id":71,"vod_name":"Fixture"}]}))
        }
        P_FILTER => {
            assert_eq!(body["type_id"], "7");
            encrypted(json!({"recommend_list":[{"vod_id":71,"vod_name":"Fixture"}],"total":1}))
        }
        P_SEARCH => {
            assert_eq!(body, json!({"type_id":0,"keywords":"a & 中文","page":2}));
            encrypted(json!({"search_list":[{"vod_id":71,"vod_name":"Fixture"}]}))
        }
        P_DETAIL => {
            assert_eq!(body, json!({"vod_id":"71"}));
            encrypted(json!({"vod":{"vod_name":"Fixture"},"vod_play_list":[
                {"player_info":{"show":"Line","parse":"native-parser"},"urls":[
                    {"name":"First","url":"unused","parse_api_url":"http://media.invalid/first.m3u8"},
                    {"name":"Unavailable","url":" "},
                    {"name":"Second","url":SECOND,"token":"episode-token+&"},
                    {"name":"Third","url":"unused","parse_api_url":"http://parser.invalid/external?url=third"}]},
                {"player_info":{"show":"External","parse":"http://parser.invalid/external.html"},
                    "urls":[{"name":"Fourth","url":"http://media.invalid/original.m3u8"}]}]}))
        }
        other => panic!("Unexpected compact AppGet request: {other}"),
    }
}

fn ext() -> String { format!("http://config.invalid/address.txt|{KEY}|120|fixture-account") }

#[test]
fn compact_config_accepts_quoted_and_plain_preserves_optional_fields_and_rejects_bad_keys() {
    let cfg = Cfg::parse(&ext()).unwrap();
    assert_eq!(Cfg::parse(&json!(ext()).to_string()).unwrap(), cfg);
    assert!(cfg.compact);
    assert_eq!(cfg.version, "120");
    assert_eq!(cfg.token, "fixture-account");
    let minimal = Cfg::parse(&format!("https://api.invalid|{KEY}")).unwrap();
    assert!(minimal.version.is_empty() && minimal.token.is_empty());
    let other = Cfg::parse(&format!("https://other.invalid|{KEY}")).unwrap();
    assert!(cfg.device_id != other.device_id, "不同配置地址不应共享访客标识");
    for bad in ["http://api.invalid|short", "http://api.invalid", "http://user:pass@api.invalid|0123456789abcdef"] {
        let error = AppGet::new().validate_config(bad).unwrap_err();
        assert!(error.contains("待配置"));
        assert!(!error.contains("short") && !error.contains("pass"));
    }
}

#[tokio::test]
async fn compact_appget_full_http_chain_keeps_selected_episode_and_parse_variants() {
    let proxy = serve(respond).await;
    let site = AppGet::new();
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    assert_eq!(site.home(&ext()).await.unwrap().categories[0].id, "7");
    assert_eq!(site.categories(&ext()).await.unwrap()[0].name, "Movies");
    site.list_filtered("7", 2, &[("class".into(), "a & 中文".into())].into(), &ext()).await.unwrap();
    assert_eq!(site.search("a & 中文", 2, &ext()).await.unwrap().items[0].id, "71");
    let detail = site.detail("71", &ext()).await.unwrap();
    assert_eq!(detail.episodes.len(), 4);
    for (index, file) in ["first", "second", "third", "fourth"].into_iter().enumerate() {
        let episode = &detail.episodes[index];
        let plays = site.play(&episode.flag, &episode.id, &ext()).await.unwrap();
        assert_eq!(plays[0].url, format!("http://media.invalid/{file}.m3u8"));
    }
    let hits = proxy.hits.lock().unwrap();
    let filter = hits.iter().find(|r| r.uri.path() == P_FILTER).unwrap();
    assert_eq!(filter.uri.query(), Some("page=2"));
    assert_eq!(serde_json::from_slice::<Value>(&filter.body).unwrap()["class"], "a & 中文");
    assert_eq!(hits.iter().filter(|r| r.uri.path() == P_VOD_PARSE).count(), 1);
    assert!(!hits.iter().any(|r| r.uri.host() == Some("media.invalid")));
}

#[tokio::test]
async fn compact_appget_rejects_only_page_paths_without_requesting_the_media() {
    let proxy = serve(|_| StatusCode::BAD_GATEWAY.into_response()).await;
    let site = AppGet::new();
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    let ext = format!("https://api.invalid|{KEY}");
    let page = "1@Line|0|https://catalog.invalid/watch.html?file=clip.mp4";
    let error = site.play("Line", page, &ext).await.err().expect("网页不是媒体地址");
    assert!(error.contains("播放网页"));
    for url in ["https://media.invalid/live?next=page.html", "https://media.invalid/clip.mp4#page.htm"] {
        let plays = site.play("Line", &format!("1@Line|0|{url}"), &ext).await.unwrap();
        assert_eq!(plays[0].url, url);
    }
    assert!(proxy.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn compact_remote_config_blocks_private_targets_and_reports_http_failures() {
    for (body, status, expected) in [("http://127.0.0.1:9", StatusCode::OK, "非公开地址"),
        ("fixture-secret", StatusCode::BAD_GATEWAY, "network:"),
        ("file:///private", StatusCode::OK, "parse:")] {
        let proxy = serve(move |_| (status, body).into_response()).await;
        let site = AppGet::new();
        site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
        let error = site.home(&ext()).await.unwrap_err();
        assert!(error.contains(expected), "{error}");
        assert!(!error.contains("fixture-secret"));
        assert_eq!(proxy.hits.lock().unwrap().len(), 1);
    }
}

#[tokio::test]
async fn compact_appget_import_update_and_restart_keep_provider_identity() {
    use std::sync::{Arc, atomic::{AtomicBool, Ordering}};
    let changed = Arc::new(AtomicBool::new(false));
    let published = changed.clone();
    let proxy = serve(move |request| {
        if request.uri.path() == "/tvbox.json" {
            return Json(json!({"sites":[{"key":"compact","name":if published.load(Ordering::SeqCst) {"Updated"} else {"Original"},
                "type":3,"api":"csp_AppGet","ext":ext()}]})).into_response();
        }
        respond(request)
    }).await;
    let dir = scratch("appget-compact-update");
    let state = crate::state::AppState::bootstrap(dir.clone()).await.unwrap();
    custom(&state.proxy, &proxy.url);
    let report = crate::tvbox::import_tvbox_config(&state, "http://subscription.invalid/tvbox.json").await.unwrap();
    assert!(report["skipped"].as_array().unwrap().is_empty(), "{report}");
    let id = report["imported"][0]["id"].as_str().unwrap().to_string();
    assert_eq!(report["imported"][0]["persisted"], true);
    assert!(report["imported"][0]["probeFailed"].is_null());
    let origin = report["originId"].as_str().unwrap().to_string();
    changed.store(true, Ordering::SeqCst);
    let updated = crate::tvbox::update_tvbox_source(&state, &origin, true, false).await.unwrap();
    assert_eq!(updated["updated"], true, "{updated}");
    drop(state);
    let restored = crate::state::AppState::bootstrap(dir.clone()).await.unwrap();
    let provider = restored.registry.get(&id).unwrap();
    assert_eq!(provider.categories().await.unwrap()[0].id, "7");
    let detail = provider.detail(&crate::model::MediaId::new(&id, "71")).await.unwrap();
    assert_eq!(detail.title, "Fixture");
    drop(provider);
    drop(restored);
    std::fs::remove_dir_all(dir).unwrap();
}

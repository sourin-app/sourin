use super::*;
use crate::csp::http_context::test_support::{custom, serve};
use axum::{http::{Method, StatusCode}, response::IntoResponse};
use std::{sync::{Arc, atomic::{AtomicUsize, Ordering}}, time::Duration};

fn bootstrap() -> Value {
    serde_json::json!({
        "url": "opaque-episode-private-marker", "t": 1796792328_u64,
        "key": "a".repeat(64), "ts_key": "b".repeat(64), "failure_html": "private-marker"
    })
}

fn page(value: &Value) -> String {
    format!("<html><script>window.__HHJX_BOOTSTRAP__ = {value};</script></html>")
}

fn media_reply() -> String {
    serde_json::json!({"code":200,"url":"http://cdn.fixture.invalid/first.m3u8?token=private-marker"}).to_string()
}

async fn resolve(site: &SaoHuo, url: &str) -> Result<CspPlay, String> {
    tokio::time::timeout(Duration::from_secs(3), site.resolve_hhjx(&reqwest::Url::parse(url).unwrap()))
        .await.expect("loopback HHJX exceeded fixture budget")
}

fn redacted(error: &str, prefix: &str) {
    assert!(error.starts_with(prefix), "{error}");
    for private in ["private-marker", "fixture.invalid", "127.0.0.1", "https://", &"a".repeat(64)] {
        assert!(!error.contains(private), "private input escaped into error");
    }
}

#[test]
fn saohuo_hhjx_entry_is_exact_and_rejects_unsafe_known_entries() {
    assert!(hhjx_entry("https://hhjx.hhplayer.com/?url=opaque").unwrap().is_some());
    for other in [
        "https://other.invalid/?url=opaque", "https://hhjx.hhplayer.com.other.invalid/?url=opaque",
        "http://127.0.0.1/player", "https://media.invalid/first.m3u8",
    ] {
        assert!(hhjx_entry(other).unwrap().is_none());
    }
    for invalid in [
        "http://hhjx.hhplayer.com/?url=opaque", "https://hhjx.hhplayer.com:444/?url=opaque",
        "https://user:private-marker@hhjx.hhplayer.com/?url=opaque",
        "https://hhjx.hhplayer.com/other?url=opaque", "https://hhjx.hhplayer.com/?url=",
        "https://hhjx.hhplayer.com/?url=x&url=y", "https://hhjx.hhplayer.com/?url=x&key=y",
        "https://hhjx.hhplayer.com/?url=x#private-marker",
    ] {
        redacted(&hhjx_entry(invalid).unwrap_err(), "parse:");
    }
}

#[test]
fn saohuo_hhjx_bootstrap_is_json_only_and_posts_minimal_fields() {
    let mut value = bootstrap();
    let body = hhjx_parse_body(&page(&value)).unwrap();
    assert_eq!(body, serde_json::json!({"url":value["url"],"t":value["t"],"key":value["key"],"client_fallback":false}));
    value["act"] = Value::from(99);
    assert_eq!(hhjx_parse_body(&page(&value)).unwrap()["act"], 99);
    for field in ["url", "t", "key"] {
        let mut missing = bootstrap();
        missing.as_object_mut().unwrap().remove(field);
        redacted(&hhjx_parse_body(&page(&missing)).unwrap_err(), "parse:");
    }
    for (field, invalid) in [
        ("url", Value::from(" ")), ("t", Value::from("1796792328")), ("t", Value::from(0)),
        ("key", Value::from("")), ("key", Value::from("private-marker\n")), ("error", Value::from("private-marker")),
    ] {
        let mut broken = bootstrap(); broken[field] = invalid;
        redacted(&hhjx_parse_body(&page(&broken)).unwrap_err(), "parse:");
    }
    let valid = page(&bootstrap());
    for invalid in [
        "<script>window.__HHJX_BOOTSTRAP__ = fetch('private-marker');</script>".to_string(),
        format!("{valid}{valid}"),
        valid.replace("<script>", "<script src='/external.js'>"),
        valid.replace("__HHJX_BOOTSTRAP__", "__hhjx_bootstrap__"),
        valid.replace(";</script>", "; alert('private-marker');</script>"),
    ] {
        redacted(&hhjx_parse_body(&invalid).unwrap_err(), "parse:");
    }
}

#[test]
fn saohuo_hhjx_media_requires_supported_public_media_and_upgrades_https() {
    assert_eq!(hhjx_media_url(&media_reply()).unwrap(), "https://cdn.fixture.invalid/first.m3u8?token=private-marker");
    for ext in ["youku", "hls_rewrite", "private-marker"] {
        let value = serde_json::json!({"code":200,"url":"https://cdn.fixture.invalid/first.m3u8","ext":ext});
        redacted(&hhjx_media_url(&value.to_string()).unwrap_err(), "unsupported:");
    }
    for url in [
        "javascript:private-marker", "file:///private-marker.mp4", "//cdn.fixture.invalid/first.mp4",
        "https://user:private-marker@cdn.fixture.invalid/first.mp4", "https://127.0.0.1/first.mp4",
        "https://10.0.0.1/first.mp4", "https://[::1]/first.mp4", "https://localhost/first.mp4",
        "https://cdn.fixture.invalid/player.html?url=first.m3u8", "https://cdn.fixture.invalid/first.mp4#private-marker",
    ] {
        let value = serde_json::json!({"code":200,"url":url});
        redacted(&hhjx_media_url(&value.to_string()).unwrap_err(), "parse:");
    }
    for response in ["<html>private-marker</html>", r#"{"code":500,"msg":"private-marker"}"#,
        r#"{"code":"200","url":"private-marker"}"#, r#"{"code":200}"#] {
        redacted(&hhjx_media_url(response).unwrap_err(), "parse:");
    }
}

#[test]
fn saohuo_hhjx_media_headers_omit_page_parameters_for_all_targets() {
    let page = reqwest::Url::parse("https://hhjx.hhplayer.com/?url=private-marker").unwrap();
    let same = hhjx_play(&page, r#"{"code":200,"url":"http://hhjx.hhplayer.com/first.m3u8?key=media-marker"}"#).unwrap();
    assert_eq!(same.headers, vec![
        ("User-Agent".into(), UA.into()), ("accept-language".into(), ACCEPT_LANG.into()),
        ("Referer".into(), "https://hhjx.hhplayer.com/".into()), ("Origin".into(), "https://hhjx.hhplayer.com".into()),
    ]);
    let cross = hhjx_play(&page, &media_reply()).unwrap();
    assert_eq!(cross.headers[2], ("Referer".into(), "https://hhjx.hhplayer.com/".into()));
    assert!(!cross.headers.iter().any(|(_, v)| v.contains("private-marker")));
}

#[tokio::test]
async fn saohuo_hhjx_get_post_contract_keeps_cookie_and_bootstrap_out_of_media_headers() {
    let fixture = serve(|r| match (r.method.clone(), r.uri.path()) {
        (Method::GET, "/") => page(&bootstrap()).into_response(),
        (Method::POST, "/api/parse") => media_reply().into_response(),
        _ => StatusCode::NOT_FOUND.into_response(),
    }).await;
    let site = SaoHuo::new();
    *site.cookie.lock().unwrap() = "site-cookie=private-marker".into();
    let url = format!("{}/?url=page-private-marker", fixture.url);
    let play = resolve(&site, &url).await.unwrap();
    assert_eq!(play.url, "https://cdn.fixture.invalid/first.m3u8?token=private-marker");
    assert_eq!(play.headers, vec![
        ("User-Agent".into(), UA.into()), ("accept-language".into(), ACCEPT_LANG.into()),
        ("Referer".into(), format!("{}/", fixture.url)), ("Origin".into(), fixture.url.clone()),
    ]);
    let requests = fixture.hits.lock().unwrap();
    assert_eq!(requests.len(), 2);
    for request in requests.iter() {
        assert_eq!(request.headers["user-agent"], UA);
        assert_eq!(request.headers["accept-language"], ACCEPT_LANG);
        assert!(!request.headers.contains_key("cookie"));
        assert!(!request.headers.contains_key("authorization"));
    }
    assert!(requests[0].body.is_empty());
    assert_eq!(requests[1].headers["origin"], fixture.url);
    assert_eq!(requests[1].headers["referer"], url);
    assert_eq!(requests[1].headers["content-type"], "application/json");
    let body: Value = serde_json::from_slice(&requests[1].body).unwrap();
    assert_eq!(body, hhjx_parse_body(&page(&bootstrap())).unwrap());
}

#[tokio::test]
async fn saohuo_hhjx_proxy_policy_is_checked_again_between_page_and_post() {
    let origin = serve(|_| "origin must not be called".into_response()).await;
    let store = Arc::new(crate::proxy::ProxyStore::new());
    let second = serve(|r| {
        assert_eq!(r.method, Method::POST); assert_eq!(r.uri.path(), "/api/parse");
        media_reply().into_response()
    }).await;
    let next = second.url.clone(); let switch = store.clone();
    let first = serve(move |r| {
        assert_eq!(r.method, Method::GET); assert_eq!(r.uri.path(), "/");
        custom(&switch, &next);
        page(&bootstrap()).into_response()
    }).await;
    custom(&store, &first.url);
    let site = SaoHuo::new(); site.set_http_context(store, "saohuo-hhjx-hot");
    resolve(&site, &format!("{}/?url=private-marker", origin.url)).await.unwrap();
    assert_eq!(first.hits.lock().unwrap().len(), 1);
    assert_eq!(second.hits.lock().unwrap().len(), 1);
    assert!(origin.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn saohuo_hhjx_http_errors_and_redirects_do_not_retry_or_forward_body() {
    let redirected = serve(|_| "must not be called".into_response()).await;
    for at_post in [false, true] {
        for status in [StatusCode::FORBIDDEN, StatusCode::TOO_MANY_REQUESTS, StatusCode::TEMPORARY_REDIRECT] {
            let location = redirected.url.clone();
            let fixture = serve(move |r| {
                if at_post && r.method == Method::GET { return page(&bootstrap()).into_response(); }
                (status, [("location", location.clone())], "private-marker").into_response()
            }).await;
            let error = resolve(&SaoHuo::new(), &format!("{}/?url=private-marker", fixture.url)).await.unwrap_err();
            redacted(&error, "network:");
            assert!(error.contains(&format!("HTTP {}", status.as_u16())));
            assert_eq!(fixture.hits.lock().unwrap().len(), if at_post { 2 } else { 1 });
        }
    }
    assert!(redirected.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn saohuo_hhjx_invalid_or_oversized_page_never_posts() {
    for html in ["<html>private-marker</html>".into(), "x".repeat(65537), page(&serde_json::json!({"url":"private-marker"}))] {
        let fixture = serve(move |_| html.clone().into_response()).await;
        let error = resolve(&SaoHuo::new(), &format!("{}/?url=private-marker", fixture.url)).await.unwrap_err();
        redacted(&error, "parse:");
        assert_eq!(fixture.hits.lock().unwrap().len(), 1);
    }
}

#[tokio::test]
async fn saohuo_hhjx_invalid_or_unsupported_parse_response_never_returns_a_candidate() {
    for (body, prefix) in [
        ("<html>private-marker</html>".into(), "parse:"),
        ("x".repeat(65537), "parse:"),
        (serde_json::json!({"code":200,"url":"https://cdn.fixture.invalid/player.html"}).to_string(), "parse:"),
        (serde_json::json!({"code":200,"url":"https://cdn.fixture.invalid/first.m3u8","ext":"hls_rewrite"}).to_string(), "unsupported:"),
        (serde_json::json!({"code":200,"url":"private-marker","ext":"youku"}).to_string(), "unsupported:"),
    ] {
        let fixture = serve(move |r| {
            if r.method == Method::GET { page(&bootstrap()).into_response() }
            else { body.clone().into_response() }
        }).await;
        let error = resolve(&SaoHuo::new(), &format!("{}/?url=private-marker", fixture.url)).await.unwrap_err();
        redacted(&error, prefix);
        assert_eq!(fixture.hits.lock().unwrap().len(), 2);
    }
}

#[tokio::test]
async fn saohuo_hhjx_closed_proxy_does_not_retry_direct() {
    let origin = serve(|_| page(&bootstrap()).into_response()).await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let store = Arc::new(crate::proxy::ProxyStore::new());
    custom(&store, &format!("http://{}", listener.local_addr().unwrap())); drop(listener);
    let site = SaoHuo::new(); site.set_http_context(store, "saohuo-hhjx-closed");
    let error = resolve(&site, &format!("{}/?url=private-marker", origin.url)).await.unwrap_err();
    redacted(&error, "network:");
    assert!(origin.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn saohuo_hhjx_cancelled_page_does_not_start_parse() {
    use crate::csp::pan_playback_guard::{self as guard, PlaybackOwner};
    let owner = PlaybackOwner { consumer: "saohuo-hhjx-cancel-fixture".into(), generation: 1 };
    guard::register(Some(owner.clone())).unwrap();
    let cancel = owner.clone();
    let fixture = serve(move |_| {
        guard::invalidate(&cancel);
        page(&bootstrap()).into_response()
    }).await;
    let url = format!("{}/?url=private-marker", fixture.url);
    let result = guard::with_scope(Some(owner), resolve(&SaoHuo::new(), &url)).await;
    assert!(result.unwrap_err().contains("已过期"));
    assert_eq!(fixture.hits.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn saohuo_hhjx_public_entry_uses_bound_proxy_and_does_not_fall_back_to_html() {
    let connects = Arc::new(AtomicUsize::new(0)); let count = connects.clone();
    let proxy = serve(move |r| {
        if r.method == Method::CONNECT {
            count.fetch_add(1, Ordering::Relaxed);
            return StatusCode::FORBIDDEN.into_response();
        }
        r#"<iframe src="https://hhjx.hhplayer.com/?url=opaque"></iframe>"#.into_response()
    }).await;
    let store = Arc::new(crate::proxy::ProxyStore::new()); custom(&store, &proxy.url);
    let site = SaoHuo::new(); site.set_http_context(store, "saohuo-hhjx-entry");
    let id = "http://site.fixture.invalid/movie/1@line|0|http://site.fixture.invalid/play/1";
    let result = tokio::time::timeout(Duration::from_secs(3), site.play("line", id, "")).await.unwrap();
    redacted(&result.unwrap_err(), "network:");
    assert_eq!(connects.load(Ordering::Relaxed), 1);
    assert_eq!(proxy.hits.lock().unwrap().len(), 2);
}

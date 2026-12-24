use super::*;
use super::super::http_context::test_support::serve;
use axum::{response::IntoResponse, Json};
use serde_json::json;

const ROOT: &str = r#"<multistatus xmlns="DAV:">
<response><href>/dav/Season/</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>
<response><href>/dav/</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>
</multistatus>"#;
const SEASON: &str = r#"<multistatus xmlns="DAV:">
<response><href>/dav/Season/01%20A&amp;B.mp4</href><propstat><prop><resourcetype/><getcontentlength>2048</getcontentlength></prop><status>HTTP/1.1 200 OK</status></propstat></response>
<response><href>/dav/Season/</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>
<response><href>/dav/Season/missing.mp4</href><propstat><prop><resourcetype/></prop><status>HTTP/1.1 404 Not Found</status></propstat></response>
<response><href>http://foreign.invalid/dav/leak.mp4</href><propstat><prop><resourcetype/></prop><status>HTTP/1.1 200 OK</status></propstat></response>
</multistatus>"#;

#[tokio::test]
async fn remote_ext_root_prefix_nested_detail_filename_search_and_headers() {
    let proxy = serve(|request| {
        if request.uri.path() == "/webdav.json" {
            return Json(json!({"drives":[{"name":"Fixture", "server":"http://dav.invalid/dav",
                "user":"sample", "pass":"test-only"}]})).into_response();
        }
        if request.method.as_str() == "GET" {
            assert_eq!(request.uri.path(), "/dav/Season/01%20A&B.mp4");
            assert_eq!(request.headers["range"], "bytes=0-0");
            return (axum::http::StatusCode::PARTIAL_CONTENT, [("content-type", "video/mp4")], "x").into_response();
        }
        assert_eq!(request.method.as_str(), "PROPFIND");
        assert_eq!(request.headers["depth"], "1");
        assert_eq!(request.headers["authorization"], format!("Basic {}", b64_encode(b"sample:test-only")));
        let xml = match request.uri.path() {
            "/dav/" => ROOT,
            "/dav/Season/" => SEASON,
            _ => panic!("Request must preserve /dav/ prefix: {}", request.uri),
        };
        (axum::http::StatusCode::MULTI_STATUS, xml).into_response()
    }).await;
    let site = WebDAV::new();
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    let ext = "http://config.invalid/webdav.json";
    let home = site.home(ext).await.unwrap();
    assert_eq!(home.items[0].id, "0|/dav/Season/");
    let listing = site.list("0", 1, ext).await.unwrap();
    assert_eq!(listing.items, home.items);
    let detail = site.detail("0|/dav/", ext).await.unwrap();
    assert_eq!(detail.episodes.len(), 1);
    assert_eq!(detail.episodes[0].title, "01 A&B.mp4");
    let found = site.search("a&b", 1, ext).await.unwrap();
    assert_eq!(found.items.len(), 1);
    assert_eq!(found.items[0].id, detail.episodes[0].id);
    let stream = site.play("WebDAV", &detail.episodes[0].id, ext).await.unwrap();
    assert_eq!(stream[0].url, "http://dav.invalid/dav/Season/01%20A&B.mp4");
    assert!(stream[0].headers.iter().any(|(key, value)| key == "Authorization" && value.starts_with("Basic ")));
    assert!(site.play("WebDAV", "0|http://foreign.invalid/dav/leak.mp4", ext).await.is_err());
    assert!(site.play("WebDAV", "0|/outside.mp4", ext).await.is_err());
    let hits = proxy.hits.lock().unwrap();
    assert!(!hits.iter().any(|hit| hit.uri.host() == Some("foreign.invalid")));
    drop(hits);
    drop(proxy);
    assert!(site.home(ext).await.is_err());
}

#[test]
fn xml_namespaces_entities_self_order_and_failed_properties() {
    let (directory, files) = parse_multistatus_checked(SEASON, "/dav/Season/").unwrap();
    assert!(directory);
    assert!(files.iter().any(|item| item.title == "01 A&B.mp4"));
    assert!(!files.iter().any(|item| item.title == "missing.mp4"));
    assert!(parse_multistatus_checked("<html>Login</html>", "/dav/").is_err());
    assert!(parse_multistatus_checked("<multistatus xmlns='DAV:'/>", "/dav/").is_err());
}

#[tokio::test]
async fn loaded_discovery_config_cannot_send_credentials_to_private_hosts() {
    let proxy = serve(|_| Json(json!({"drives":[{"server":"http://127.0.0.1/dav",
        "user":"fixture-user", "pass":"fixture-secret"}]})).into_response()).await;
    let site = WebDAV::new();
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    assert!(site.home("http://config.invalid/webdav.json").await.unwrap_err().contains("非公开地址"));
    assert_eq!(proxy.hits.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn webdav_provider_opens_directory_before_resolving_default_or_explicit_item_id() {
    use crate::{model::{MediaId, PlayRequest}, provider::MediaProvider};
    let proxy = serve(|request| {
        assert_eq!(request.headers["authorization"], format!("Basic {}", b64_encode(b"sample:test-only")));
        if request.method.as_str() == "GET" {
            assert_eq!(request.uri.path(), "/dav/Season/01%20A&B.mp4");
            assert_eq!(request.headers["range"], "bytes=0-0");
            return (axum::http::StatusCode::PARTIAL_CONTENT, [("content-type", "video/mp4")], "x").into_response();
        }
        assert_eq!(request.method.as_str(), "PROPFIND");
        let xml = match request.uri.path() {
            "/dav/" => ROOT,
            "/dav/Season/" | "/dav/Season" => SEASON,
            _ => panic!("Unexpected directory lookup: {}", request.uri),
        };
        (axum::http::StatusCode::MULTI_STATUS, xml).into_response()
    }).await;
    let site = Arc::new(WebDAV::new());
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    let ext = json!({"drives":[{"server":"http://dav.invalid/dav", "user":"sample", "pass":"test-only"}]}).to_string();
    let provider = crate::csp::provider::CspProvider::for_test("webdav-provider", site, &ext);
    for native in ["0|/dav/", "0|/dav/Season/", "0|/dav/Season"] {
        let item = MediaId::new("webdav-provider", native);
        for request in [PlayRequest::default(), PlayRequest { episode_id:Some(native.into()), ..Default::default() }] {
            let before = proxy.hits.lock().unwrap().len();
            let streams = provider.resolve(&item, &request).await.unwrap();
            assert_eq!(streams.len(), 1);
            assert_eq!(streams[0].url, "http://dav.invalid/dav/Season/01%20A&B.mp4");
            assert!(streams[0].headers.iter().any(|(name, value)| name == "Authorization"
                && value == &format!("Basic {}", b64_encode(b"sample:test-only"))));
            assert!(proxy.hits.lock().unwrap()[before..].iter().any(|hit| hit.method.as_str() == "PROPFIND"),
                "directory requires detail lookup");
        }
    }
}

#[tokio::test]
async fn webdav_provider_selected_file_keeps_selection_without_directory_lookup() {
    use crate::{model::{MediaId, PlayRequest}, provider::MediaProvider};
    let proxy = serve(|request| {
        assert_eq!(request.method.as_str(), "GET", "A selected file must not re-open its directory");
        assert_eq!(request.uri.path(), "/dav/Season/02%20Selected.mp4");
        assert_eq!(request.headers["range"], "bytes=0-0");
        (axum::http::StatusCode::PARTIAL_CONTENT, [("content-type", "video/mp4")], "x").into_response()
    }).await;
    let site = Arc::new(WebDAV::new());
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    let ext = json!({"drives":[{"server":"http://dav.invalid/dav"}]}).to_string();
    let provider = crate::csp::provider::CspProvider::for_test("webdav-provider", site, &ext);
    let request = PlayRequest { episode_id:Some("0|/dav/Season/02%20Selected.mp4".into()),
        episode_order:Some(2), flag:Some("WebDAV".into()), ..Default::default() };
    let streams = provider.resolve(&MediaId::new("webdav-provider", "0|/dav/Season/"), &request).await.unwrap();
    assert_eq!(streams[0].url, "http://dav.invalid/dav/Season/02%20Selected.mp4");
    assert_eq!(proxy.hits.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn webdav_detail_catalogue_matches_its_line_count() {
    use crate::{model::MediaId, provider::MediaProvider};

    let proxy = serve(|request| {
        assert_eq!(request.method.as_str(), "PROPFIND");
        assert_eq!(request.uri.path(), "/dav/Season/");
        (axum::http::StatusCode::MULTI_STATUS, SEASON).into_response()
    }).await;
    let site = Arc::new(WebDAV::new());
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    let ext = json!({"drives":[{"server":"http://dav.invalid/dav"}]}).to_string();
    let provider = crate::csp::provider::CspProvider::for_test("webdav-provider", site, &ext);
    let detail = provider.detail(&MediaId::new("webdav-provider", "0|/dav/Season/")).await.unwrap();
    assert_eq!(detail.meta["episode_catalogue_in_detail"], json!(true));
    assert_eq!(detail.episodes.len(), 1);
    assert_eq!(detail.sources[0].count as usize, detail.episodes.len());
    assert_eq!(detail.episodes[0].flag, detail.sources[0].code);
    assert_eq!(proxy.hits.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn directory_errors_keep_the_origin_status_and_category() {
    use axum::http::StatusCode;
    use crate::{model::{ErrorKind, MediaId}, provider::{ListRequest, MediaProvider}};

    let proxy = serve(|request| {
        assert_eq!(request.method.as_str(), "PROPFIND");
        let status = match request.uri.path() {
            "/dav/private/" => StatusCode::UNAUTHORIZED,
            "/dav/forbidden/" => StatusCode::FORBIDDEN,
            "/dav/gone/" => StatusCode::NOT_FOUND,
            "/dav/rate-limit/" => StatusCode::TOO_MANY_REQUESTS,
            "/dav/failed/" => StatusCode::INTERNAL_SERVER_ERROR,
            "/dav/malformed/" => StatusCode::MULTI_STATUS,
            _ => unreachable!("Unexpected fixture path"),
        };
        (status, "<private response body").into_response()
    }).await;
    let site = Arc::new(WebDAV::new());
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    let provider = crate::csp::provider::CspProvider::for_test(
        "github-dav-test", site, r#"{"server":"http://dav.invalid/dav"}"#,
    );
    for (path, expected_kind, message) in [
        ("private", ErrorKind::Unauthorized, "HTTP 401"),
        ("forbidden", ErrorKind::Unauthorized, "HTTP 403"),
        ("gone", ErrorKind::NotFound, "HTTP 404"),
        ("rate-limit", ErrorKind::Network, "HTTP 429"),
        ("failed", ErrorKind::Network, "HTTP 500"),
        ("malformed", ErrorKind::Parse, "不是有效 XML"),
    ] {
        let native_id = format!("0|/dav/{path}/");
        let detail = provider.detail(&MediaId::new("github-dav-test", &native_id)).await.unwrap_err();
        let listing = provider.list(ListRequest { category_id: native_id, ..Default::default() }).await.unwrap_err();
        for error in [detail, listing] {
            assert_eq!(error.kind, expected_kind, "{}", error.message);
            assert!(error.message.contains(message), "{}", error.message);
            assert!(error.message.starts_with("WebDAV"), "{}", error.message);
            assert!(!error.message.contains("private response body"));
            assert!(error.login_kind.is_none());
        }
    }
    assert_eq!(proxy.hits.lock().unwrap().len(), 12);
}

#[tokio::test]
async fn disconnected_directory_is_a_network_failure() {
    use crate::{model::{ErrorKind, MediaId}, provider::MediaProvider};

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let proxy_url = format!("http://{}", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        let (connection, _) = listener.accept().await.unwrap();
        drop(connection);
    });
    let site = Arc::new(WebDAV::new());
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy_url).unwrap()));
    let provider = crate::csp::provider::CspProvider::for_test(
        "github-dav-test", site, r#"{"server":"http://dav.invalid/dav"}"#,
    );
    let error = provider.detail(&MediaId::new("github-dav-test", "0|/dav/")).await.unwrap_err();
    assert_eq!(error.kind, ErrorKind::Network, "{}", error.message);
    assert!(error.message.contains("目录请求未完成"), "{}", error.message);
    assert!(!error.message.contains("dav.invalid"));
    server.await.unwrap();
}

#[tokio::test]
async fn bounded_file_probe_resolves_redirects_without_leaking_dav_credentials() {
    let proxy = serve(|request| {
        assert_eq!(request.headers["range"], "bytes=0-0");
        match request.uri.host().unwrap() {
            "dav.invalid" => {
                assert!(request.headers.contains_key("authorization"));
                (axum::http::StatusCode::FOUND, [("location", "http://cdn.invalid/file.mkv?issued=sample")]).into_response()
            }
            "cdn.invalid" => {
                assert!(!request.headers.contains_key("authorization"), "DAV credentials must stay at the DAV server");
                (axum::http::StatusCode::PARTIAL_CONTENT, [("content-type", "application/octet-stream")], "x").into_response()
            }
            _ => panic!("Unexpected redirect target"),
        }
    }).await;
    let site = WebDAV::new();
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    let ext = r#"{"server":"http://dav.invalid/dav","user":"sample","pass":"test-only"}"#;
    let streams = site.play("WebDAV", "0|/dav/file.mkv", ext).await.unwrap();
    assert_eq!(streams[0].url, "http://cdn.invalid/file.mkv?issued=sample");
    assert!(streams[0].headers.iter().all(|(name, _)| name != "Authorization"));
    assert_eq!(proxy.hits.lock().unwrap().len(), 2);
}

#[tokio::test]
async fn file_probe_errors_and_html_are_not_playable_candidates() {
    let proxy = serve(|request| match request.uri.path() {
        "/dav/error.mp4" => (axum::http::StatusCode::INTERNAL_SERVER_ERROR, "upstream error").into_response(),
        _ => ([("content-type", "text/html")], "<html>Sign in</html>").into_response(),
    }).await;
    let site = WebDAV::new();
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    let ext = r#"{"server":"http://dav.invalid/dav"}"#;
    assert!(site.play("WebDAV", "0|/dav/error.mp4", ext).await.unwrap_err().contains("HTTP 500"));
    assert!(site.play("WebDAV", "0|/dav/login.mp4", ext).await.unwrap_err().contains("没有返回媒体数据"));
}

#[tokio::test]
async fn provider_reports_upstream_file_failure_and_can_retry() {
    use crate::{model::{ErrorKind, MediaId, PlayRequest}, provider::MediaProvider};
    use std::sync::atomic::{AtomicUsize, Ordering};

    let calls = Arc::new(AtomicUsize::new(0));
    let upstream_calls = Arc::clone(&calls);
    let proxy = serve(move |request| {
        assert_eq!(request.uri.path(), "/dav/selected.mkv");
        assert_eq!(request.headers["range"], "bytes=0-0");
        if upstream_calls.fetch_add(1, Ordering::Relaxed) < 2 {
            return (axum::http::StatusCode::INTERNAL_SERVER_ERROR, "private upstream body").into_response();
        }
        (axum::http::StatusCode::PARTIAL_CONTENT, [("content-type", "video/x-matroska")], "x").into_response()
    }).await;
    let site = Arc::new(WebDAV::new());
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    let ext = r#"{"server":"http://dav.invalid/dav"}"#;
    let provider = crate::csp::provider::CspProvider::for_test("webdav-provider", site, ext);
    let item = MediaId::new("webdav-provider", "0|/dav/selected.mkv");
    let request = PlayRequest { episode_id: Some("0|/dav/selected.mkv".into()), ..Default::default() };

    let failure = provider.resolve(&item, &request).await.unwrap_err();
    assert_eq!(failure.kind, ErrorKind::Network);
    assert!(failure.message.contains("HTTP 500"));
    assert!(!failure.message.contains("private upstream body"));
    assert_eq!(calls.load(Ordering::Relaxed), 2);

    let streams = provider.resolve(&item, &request).await.unwrap();
    assert_eq!(streams[0].url, "http://dav.invalid/dav/selected.mkv");
    assert_eq!(calls.load(Ordering::Relaxed), 3);
}

#[tokio::test]
async fn file_probe_retries_one_transient_server_failure_before_playback() {
    use axum::http::StatusCode;
    use std::sync::atomic::{AtomicUsize, Ordering};

    let calls = Arc::new(AtomicUsize::new(0));
    let upstream_calls = Arc::clone(&calls);
    let proxy = serve(move |request| {
        assert_eq!(request.uri.path(), "/dav/selected.mp4");
        assert_eq!(request.headers["range"], "bytes=0-0");
        assert_eq!(request.headers["authorization"], format!("Basic {}", b64_encode(b"u:p")));
        if upstream_calls.fetch_add(1, Ordering::Relaxed) == 0 {
            return (StatusCode::INTERNAL_SERVER_ERROR, "busy").into_response();
        }
        (StatusCode::PARTIAL_CONTENT, [("content-type", "video/mp4")], "x").into_response()
    }).await;
    let site = WebDAV::new();
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    let ext = r#"{"server":"http://dav.invalid/dav","user":"u","pass":"p"}"#;
    let streams = site.play("WebDAV", "0|/dav/selected.mp4", ext).await.unwrap();
    assert_eq!(streams[0].url, "http://dav.invalid/dav/selected.mp4");
    assert_eq!(calls.load(Ordering::Relaxed), 2);
}

#[tokio::test]
async fn file_probe_does_not_retry_authentication_throttling_or_retry_after() {
    use axum::http::StatusCode;

    let proxy = serve(|request| match request.uri.path() {
        "/dav/login.mp4" => StatusCode::UNAUTHORIZED.into_response(),
        "/dav/throttled.mp4" => StatusCode::TOO_MANY_REQUESTS.into_response(),
        "/dav/busy.mp4" => (StatusCode::SERVICE_UNAVAILABLE, [("retry-after", "30")]).into_response(),
        _ => panic!("Unexpected lookup: {}", request.uri),
    }).await;
    let site = WebDAV::new();
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    let ext = r#"{"server":"http://dav.invalid/dav"}"#;
    for (file, status) in [("login", 401), ("throttled", 429), ("busy", 503)] {
        let error = site.play("WebDAV", &format!("0|/dav/{file}.mp4"), ext).await.unwrap_err();
        assert!(error.contains(&format!("HTTP {status}")));
    }
    assert_eq!(proxy.hits.lock().unwrap().len(), 3);
}

#[tokio::test]
async fn search_skips_failing_subdirectories_and_scans_healthy_siblings() {
    use axum::http::StatusCode;

    let root_xml = r#"<multistatus xmlns="DAV:">
<response><href>/dav/</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>
<response><href>/dav/4k1/</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>
<response><href>/dav/4k2/</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>
<response><href>/dav/4k3/</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>
<response><href>/dav/mov/</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>
</multistatus>"#;
    let healthy_4k2 = r#"<multistatus xmlns="DAV:">
<response><href>/dav/4k2/</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>
<response><href>/dav/4k2/Interstellar.2014.4K.mkv</href><propstat><prop><resourcetype/><getcontentlength>4096</getcontentlength></prop><status>HTTP/1.1 200 OK</status></propstat></response>
</multistatus>"#;
    let healthy_mov = r#"<multistatus xmlns="DAV:">
<response><href>/dav/mov/</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>
<response><href>/dav/mov/Interstellar.Extras.mp4</href><propstat><prop><resourcetype/><getcontentlength>1024</getcontentlength></prop><status>HTTP/1.1 200 OK</status></propstat></response>
</multistatus>"#;

    let proxy = serve(move |request| {
        assert_eq!(request.method.as_str(), "PROPFIND");
        match request.uri.path() {
            "/dav/" => (StatusCode::MULTI_STATUS, root_xml).into_response(),
            "/dav/4k1/" | "/dav/4k3/" => (StatusCode::INTERNAL_SERVER_ERROR, "mount failed").into_response(),
            "/dav/4k2/" => (StatusCode::MULTI_STATUS, healthy_4k2).into_response(),
            "/dav/mov/" => (StatusCode::MULTI_STATUS, healthy_mov).into_response(),
            other => panic!("Unexpected path: {other}"),
        }
    }).await;

    let site = WebDAV::new();
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    let ext = r#"{"server":"http://dav.invalid/dav"}"#;

    let hit = site.search("interstellar", 1, ext).await.unwrap();
    assert_eq!(hit.items.len(), 2);
    assert!(hit.items.iter().all(|it| it.subtitle.as_deref() == Some("局部搜索结果")));

    // 至少有健康子目录扫描完成时，无关键词命中应正常返回空列表而非整源报错
    let miss = site.search("nonexistent-keyword", 1, ext).await.unwrap();
    assert!(miss.items.is_empty());
}

#[tokio::test]
async fn search_returns_error_when_all_subdirectories_fail() {
    use axum::http::StatusCode;

    let root_xml = r#"<multistatus xmlns="DAV:">
<response><href>/dav/</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>
<response><href>/dav/bad1/</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>
<response><href>/dav/bad2/</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>
</multistatus>"#;

    let proxy = serve(move |request| match request.uri.path() {
        "/dav/" => (StatusCode::MULTI_STATUS, root_xml).into_response(),
        "/dav/bad1/" | "/dav/bad2/" => (StatusCode::INTERNAL_SERVER_ERROR, "broken").into_response(),
        other => panic!("Unexpected path: {other}"),
    }).await;

    let site = WebDAV::new();
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    let ext = r#"{"server":"http://dav.invalid/dav"}"#;

    let err = site.search("anything", 1, ext).await.unwrap_err();
    assert!(err.contains("HTTP 500"), "全部子目录失败时应保留上游 500 报错，实际: {err}");
}

use super::*;
use super::super::http_context::test_support::serve;
use axum::{response::IntoResponse, Json};
use serde_json::{json, Value};

#[tokio::test]
async fn remote_configuration_nested_details_search_parent_and_playback() {
    let proxy = serve(|request| {
        let body: Value = serde_json::from_slice(&request.body).unwrap_or(Value::Null);
        let value = match request.uri.path() {
            "/alist.json" => json!({"drives":[{"name":"Fixture", "server":"http://alist.invalid",
                "token":"fixture-token", "pathPassword":"folder-pass"}]}),
            "/api/fs/list" => {
                assert_eq!(request.headers["authorization"], "fixture-token");
                assert_eq!(body["password"], "folder-pass");
                let content = match body["path"].as_str().unwrap() {
                    "/" => json!([{"name":"Films", "is_dir":true}]),
                    "/Films" => json!([{"name":"Season 1", "is_dir":true}, {"name":"poster.jpg"}]),
                    "/Films/Season 1" => json!([{"name":"02.mp4", "thumb":"http://cdn.invalid/Cover.JPG"}]),
                    _ => panic!("Unexpected path"),
                };
                json!({"code":200, "data":{"total":content.as_array().unwrap().len(), "content":content}})
            }
            "/api/fs/get" => match body["path"].as_str().unwrap() {
                "/Films" => json!({"code":200, "data":{"name":"Films", "is_dir":true}}),
                "/Films/Season 1/02.mp4" => json!({"code":200, "data":{"name":"02.mp4",
                    "raw_url":"http://cdn.invalid/02.mp4?key=CaseSensitive", "sign":"alist-sign"}}),
                _ => panic!("Incorrect search parent in get request"),
            },
            "/api/fs/search" => json!({"code":200, "data":{"content":[
                {"parent":"/Films/Season 1", "name":"02.mp4", "thumb":"http://cdn.invalid/Cover.JPG"}]}}),
            _ => panic!("Unexpected endpoint {}", request.uri),
        };
        Json(value).into_response()
    }).await;
    let site = AList::new();
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    let ext = "http://config.invalid/alist.json";
    assert_eq!(site.home(ext).await.unwrap().categories[0].id, "d0:/");
    let listed = site.list("d0:/", 1, ext).await.unwrap();
    assert_eq!(listed.items[0].id, "d0:/Films");
    assert_eq!(listed.total, Some(1));
    let detail = site.detail(&listed.items[0].id, ext).await.unwrap();
    assert_eq!(detail.episodes.len(), 1);
    assert_eq!(detail.episodes[0].flag, "Season 1");
    let found = site.search("02", 1, ext).await.unwrap();
    assert_eq!(found.items[0].id, detail.episodes[0].id);
    assert_eq!(found.items[0].cover.as_deref(), Some("http://cdn.invalid/Cover.JPG"));
    assert_eq!(site.detail(&found.items[0].id, ext).await.unwrap().episodes.len(), 1);
    let stream = site.play("Season 1", &found.items[0].id, ext).await.unwrap();
    assert_eq!(stream[0].url, "http://cdn.invalid/02.mp4?key=CaseSensitive");
    assert!(!stream[0].headers.iter().any(|(key, _)| key.eq_ignore_ascii_case("authorization")));
    drop(proxy);
    assert!(site.list("d0:/", 1, ext).await.unwrap_err()
        .starts_with("network: AList 配置请求未完成"));
}

#[tokio::test]
async fn remote_configuration_reports_its_own_failures() {
    use axum::http::StatusCode;
    let proxy = serve(|request| {
        let status = match request.uri.path() {
            "/restricted.json" => StatusCode::FORBIDDEN,
            "/missing.json" => StatusCode::NOT_FOUND,
            "/limited.json" => StatusCode::TOO_MANY_REQUESTS,
            "/unavailable.json" => StatusCode::SERVICE_UNAVAILABLE,
            "/invalid.json" => StatusCode::OK,
            _ => panic!("Unexpected endpoint {}", request.uri),
        };
        (status, "private fixture").into_response()
    }).await;
    let site = AList::new();
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    for (path, prefix, diagnostic) in [
        ("restricted", "unauthorized:", "配置地址的访问权限"),
        ("missing", "not_found:", "配置地址不存在（HTTP 404"),
        ("limited", "network:", "配置下载被限流（HTTP 429"),
        ("unavailable", "network:", "配置下载失败（HTTP 503"),
        ("invalid", "parse:", "远程配置格式无效"),
    ] {
        let error = site.home(&format!("http://config.invalid/{path}.json"))
            .await.unwrap_err();
        assert!(error.starts_with(prefix), "{error}");
        assert!(error.contains(diagnostic), "{error}");
        assert!(!error.contains("private fixture"));
    }
    assert_eq!(proxy.hits.lock().unwrap().len(), 5);
}

#[tokio::test]
async fn remote_discovery_configuration_cannot_introduce_private_address() {
    let proxy = serve(|_| Json(json!({"drives":[{"server":"http://127.0.0.1:9"}]})).into_response()).await;
    let site = AList::new();
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    assert!(site.home("http://config.invalid/alist.json").await.unwrap_err().contains("非公开地址"));
    assert_eq!(proxy.hits.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn login_uses_returned_token_and_directory_password() {
    let server = serve(|request| {
        let value: Value = serde_json::from_slice(&request.body).unwrap();
        if request.uri.path() == "/api/auth/login" {
            assert_eq!(value, json!({"username":"test-user", "password":"test-secret"}));
            assert!(!request.headers.contains_key("authorization"));
            Json(json!({"code":200, "data":{"token":"returned-token"}})).into_response()
        } else {
            assert_eq!(request.headers["authorization"], "returned-token");
            assert_eq!(value["password"], "path-secret");
            Json(json!({"code":200,"data":{"content":[],"total":0}})).into_response()
        }
    }).await;
    let ext = json!({"server":server.url, "username":"test-user", "password":"test-secret", "pathPassword":"path-secret"});
    assert!(AList::new().list("d0:/", 1, &ext.to_string()).await.unwrap().items.is_empty());
    assert_eq!(server.hits.lock().unwrap().len(), 2);
}

#[tokio::test]
async fn duplicate_server_configs_keep_their_drive_index_and_http_errors_fail() {
    let server = serve(|_| Json(json!({"code":200,"data":{"content":[{"name":"a.mp4"}],"total":1}})).into_response()).await;
    let ext = json!({"drives":[{"server":server.url,"root":"/A"},{"server":server.url,"root":"/B"}]}).to_string();
    assert_eq!(AList::new().list("d1:/B", 1, &ext).await.unwrap().items[0].id, "d1:/B/a.mp4");
    assert!(check(&json!({"code":200}), 503).is_err());
    assert!(check(&json!({}), 200).is_err());
}

#[tokio::test]
async fn resolves_selected_file_once_and_preserves_directory_lookup() {
    use crate::{model::{MediaId, PlayRequest}, provider::MediaProvider};

    let paths = Arc::new(std::sync::Mutex::new(Vec::new()));
    let requests = paths.clone();
    let server = serve(move |request| {
        let body: Value = serde_json::from_slice(&request.body).unwrap();
        let path = body["path"].as_str().unwrap();
        let endpoint = request.uri.path();
        requests.lock().unwrap().push((endpoint.to_owned(), path.to_owned()));
        let data = match (endpoint, path) {
            ("/api/fs/get", "/Series.mp4") => json!({"name":"Series.mp4", "is_dir":true}),
            ("/api/fs/list", "/Series.mp4") => json!({"total":2, "content":[{"name":"01.mp4"}, {"name":"02.MKV"}]}),
            ("/api/fs/get", "/Series.mp4/01.mp4") => json!({"name":"01.mp4", "raw_url":"http://cdn.invalid/01.mp4"}),
            ("/api/fs/get", "/Series.mp4/02.MKV") => json!({"name":"02.MKV", "raw_url":"http://cdn.invalid/02.mkv"}),
            _ => panic!("Unexpected endpoint or path"),
        };
        Json(json!({"code":200, "data":data})).into_response()
    }).await;
    let ext = json!({"server":server.url}).to_string();
    let site = Arc::new(AList::new());
    let provider = crate::csp::provider::CspProvider::for_test("alist-fixture", site.clone(), &ext);
    let directory = MediaId::new("alist-fixture", "d0:/Series.mp4");
    let detail = provider.detail(&directory).await.unwrap();
    assert_eq!(detail.meta["episode_catalogue_in_detail"], json!(true));
    assert_eq!(detail.episodes.len(), 2);
    assert_eq!(detail.sources.len(), 1);
    assert_eq!(detail.sources[0].count as usize, detail.episodes.len());
    assert!(detail.episodes.iter().all(|episode| episode.flag == detail.sources[0].code));
    let episode = &detail.episodes[1];
    paths.lock().unwrap().clear();
    let request = PlayRequest { episode_id: Some(episode.id.clone()), flag: Some(episode.flag.clone()), ..Default::default() };
    let selected = provider.resolve(&directory, &request).await.unwrap();
    assert_eq!(selected[0].url, "http://cdn.invalid/02.mkv");
    assert_eq!(std::mem::take(&mut *paths.lock().unwrap()), [
        ("/api/fs/get".to_owned(), "/Series.mp4/02.MKV".to_owned()),
    ]);

    let first = provider.resolve(&directory, &PlayRequest::default()).await.unwrap();
    assert_eq!(first[0].url, "http://cdn.invalid/01.mp4");
    assert_eq!(std::mem::take(&mut *paths.lock().unwrap()), [
        ("/api/fs/get".to_owned(), "/Series.mp4".to_owned()),
        ("/api/fs/list".to_owned(), "/Series.mp4".to_owned()),
        ("/api/fs/get".to_owned(), "/Series.mp4/01.mp4".to_owned()),
    ]);
    for id in ["d0:/", "d0:/Films", "d0:/poster.jpg", "d0:relative.mp4", "d:/file.mp4", "d0:/../file.mp4"] {
        assert!(!site.accepts_selected_episode_id(id), "{id}");
    }
}

#[tokio::test]
async fn playback_distinguishes_upstream_throttles_from_malformed_json() {
    use crate::{model::{ErrorKind, MediaId, PlayRequest}, provider::MediaProvider};
    use axum::http::StatusCode;

    let server = serve(|request| {
        assert_eq!(request.uri.path(), "/api/fs/get");
        let body: Value = serde_json::from_slice(&request.body).unwrap();
        match body["path"].as_str().unwrap() {
            "/limited.mp4" => Json(json!({"code":500,
                "message":"failed link: failed get link: The request has been throttled; private fixture"})).into_response(),
            "/limited-http.mp4" => (StatusCode::TOO_MANY_REQUESTS, "private fixture").into_response(),
            "/invalid.mp4" => (StatusCode::OK, "not a JSON document").into_response(),
            "/invalid-code.mp4" => Json(json!({"message":"missing code"})).into_response(),
            "/restricted.mp4" => (StatusCode::FORBIDDEN, "private fixture").into_response(),
            "/unauthorized.mp4" => Json(json!({"code":401,"message":"private fixture"})).into_response(),
            "/missing.mp4" => Json(json!({"code":404,"message":"private fixture"})).into_response(),
            "/failed.mp4" => Json(json!({"code":503,"message":"private fixture"})).into_response(),
            _ => panic!("Unexpected media ID"),
        }
    }).await;
    let ext = json!({"server":server.url}).to_string();
    let provider = crate::csp::provider::CspProvider::for_test("alist-fixture", Arc::new(AList::new()), &ext);
    for (id, kind, message) in [
        ("d0:/limited.mp4", ErrorKind::Network, "code=500"),
        ("d0:/limited-http.mp4", ErrorKind::Network, "HTTP 429"),
        ("d0:/invalid.mp4", ErrorKind::Parse, "有效 JSON"),
        ("d0:/invalid-code.mp4", ErrorKind::Parse, "缺少状态码"),
        ("d0:/restricted.mp4", ErrorKind::Unauthorized, "HTTP 403"),
        ("d0:/unauthorized.mp4", ErrorKind::Unauthorized, "code=401"),
        ("d0:/missing.mp4", ErrorKind::NotFound, "code=404"),
        ("d0:/failed.mp4", ErrorKind::Network, "code=503"),
    ] {
        let before = server.hits.lock().unwrap().len();
        let item = MediaId::new("alist-fixture", id);
        let request = PlayRequest { episode_id: Some(id.into()), ..Default::default() };
        let failure = provider.resolve(&item, &request).await.unwrap_err();
        assert_eq!(failure.kind, kind);
        assert!(failure.message.contains(message), "{}", failure.message);
        assert!(!failure.message.contains("private fixture"));
        assert_eq!(server.hits.lock().unwrap().len(), before + 1, "{id}");
    }
}

#[tokio::test]
async fn search_preserves_request_error_kind_and_keeps_hits_from_healthy_drives() {
    use crate::{model::ErrorKind, provider::MediaProvider};
    use axum::http::StatusCode;

    let server = serve(|request| {
        assert_eq!(request.uri.path(), "/api/fs/search");
        let body: Value = serde_json::from_slice(&request.body).unwrap();
        match body["parent"].as_str().unwrap() {
            "/limited" => (StatusCode::TOO_MANY_REQUESTS, "private fixture").into_response(),
            "/wrapped" => Json(json!({"code":500,"message":"The request has been throttled"})).into_response(),
            "/healthy" => Json(json!({"code":200,"data":{"content":[{"name":"Hit.mp4"}]}})).into_response(),
            _ => panic!("Unexpected search directory"),
        }
    }).await;
    let provider_for = |roots: &[&str]| {
        let drives = roots.iter().map(|root| json!({"server":server.url,"root":root})).collect::<Vec<_>>();
        let ext = json!({"drives":drives}).to_string();
        crate::csp::provider::CspProvider::for_test("alist-fixture", Arc::new(AList::new()), &ext)
    };

    let failed = provider_for(&["/limited", "/wrapped"]).search("Hit", 1).await.unwrap_err();
    assert_eq!(failed.kind, ErrorKind::Network);
    assert!(failed.message.contains("2 台"));
    assert!(!failed.message.contains("private fixture"));
    let recovered = provider_for(&["/limited", "/healthy"]).search("Hit", 1).await.unwrap();
    assert_eq!(recovered.items.len(), 1);
    assert_eq!(recovered.items[0].title, "Hit.mp4");
}

#[tokio::test]
async fn concurrent_open_shares_the_folder_scan_then_rechecks_on_reopen() {
    use crate::{model::{MediaId, PlayRequest}, provider::MediaProvider};

    let server = serve(|request| {
        let body: Value = serde_json::from_slice(&request.body).unwrap();
        let data = match (request.uri.path(), body["path"].as_str().unwrap()) {
            ("/api/fs/get", "/Series") => json!({"name":"Series", "is_dir":true}),
            ("/api/fs/list", "/Series") => json!({"total":1, "content":[{"name":"01.mp4"}]}),
            ("/api/fs/get", "/Series/01.mp4") => json!({"raw_url":"http://cdn.invalid/01.mp4"}),
            _ => panic!("Unexpected endpoint or path"),
        };
        Json(json!({"code":200, "data":data})).into_response()
    }).await;
    let ext = json!({"server":server.url}).to_string();
    let provider = crate::csp::provider::CspProvider::for_test("browsing-fixture", Arc::new(AList::new()), &ext);
    let folder = MediaId::new("browsing-fixture", "d0:/Series");
    let autoplay = PlayRequest::default();
    let (detail, streams) = tokio::join!(provider.detail(&folder), provider.resolve(&folder, &autoplay));
    assert_eq!(detail.unwrap().episodes[0].id, "d0:/Series/01.mp4");
    assert_eq!(streams.unwrap()[0].url, "http://cdn.invalid/01.mp4");

    let counts = || {
        server.hits.lock().unwrap().iter().map(|request| {
            let body: Value = serde_json::from_slice(&request.body).unwrap();
            (request.uri.path().to_owned(), body["path"].as_str().unwrap().to_owned())
        }).collect::<Vec<_>>()
    };
    let get = ("/api/fs/get".to_owned(), "/Series".to_owned());
    let list = ("/api/fs/list".to_owned(), "/Series".to_owned());
    let file = ("/api/fs/get".to_owned(), "/Series/01.mp4".to_owned());
    assert_eq!(counts(), [get.clone(), list.clone(), file.clone()]);

    provider.detail(&folder).await.unwrap();
    assert_eq!(counts(), [get.clone(), list.clone(), file, get, list]);
}

#[tokio::test]
async fn search_metadata_opens_file_detail_without_requesting_a_stream() {
    use crate::{model::{ErrorKind, MediaId, PlayRequest}, provider::MediaProvider};

    let server = serve(|request| {
        let body: Value = serde_json::from_slice(&request.body).unwrap();
        let value = match (request.uri.path(), body["path"].as_str()) {
            ("/api/fs/search", _) => json!({"code":200, "data":{"content":[
                {"parent":"/Films", "name":"One.mkv", "is_dir":false, "thumb":"http://cdn.invalid/poster.jpg"},
                {"parent":"/Films", "name":"Two.mkv", "is_dir":true},
                {"parent":"/Films", "name":"Unknown.mkv"}
            ]}}),
            ("/api/fs/get", Some("/Films/Two.mkv")) =>
                json!({"code":200, "data":{"name":"Two.mkv", "is_dir":true}}),
            ("/api/fs/list", Some("/Films/Two.mkv")) =>
                json!({"code":200, "data":{"content":[{"name":"01.mp4", "is_dir":false}]}}),
            ("/api/fs/get", Some("/Films/One.mkv" | "/Films/Unknown.mkv")) =>
                json!({"code":500, "message":"The request has been throttled"}),
            _ => panic!("Unexpected AList request"),
        };
        Json(value).into_response()
    }).await;
    let ext = json!({"server":server.url}).to_string();
    let site = Arc::new(AList::new());
    let provider = crate::csp::provider::CspProvider::for_test("alist-fixture", site.clone(), &ext);
    let found = site.search("Films", 1, &ext).await.unwrap();
    let file = MediaId::new("alist-fixture", &found.items[0].id);
    let detail = provider.detail(&file).await.unwrap();
    assert_eq!(detail.title, "One.mkv");
    assert_eq!(detail.cover.as_deref(), Some("http://cdn.invalid/poster.jpg"));
    assert_eq!(detail.episodes[0].id, found.items[0].id);
    assert_eq!(server.hits.lock().unwrap().len(), 1);

    let error = provider.resolve(&file, &PlayRequest::default()).await.unwrap_err();
    assert_eq!(error.kind, ErrorKind::Network);
    assert!(error.message.contains("限流"));
    assert_eq!(server.hits.lock().unwrap().len(), 2);
    assert!(provider.detail(&file).await.is_ok());
    assert_eq!(server.hits.lock().unwrap().len(), 2);

    let folder = site.detail(&found.items[1].id, &ext).await.unwrap();
    assert_eq!(folder.episodes[0].id, "d0:/Films/Two.mkv/01.mp4");
    assert!(site.detail(&found.items[2].id, &ext).await.is_err());
    assert_eq!(server.hits.lock().unwrap().len(), 5);

    let different_config = json!({"server":server.url, "root":"/Films"}).to_string();
    assert!(site.detail(&found.items[0].id, &different_config).await.is_err());
    assert_eq!(server.hits.lock().unwrap().len(), 6);
}

#[tokio::test]
async fn concurrent_detail_errors_are_shared_but_can_be_retried() {
    use std::sync::atomic::{AtomicUsize, Ordering};

    let calls = AtomicUsize::new(0);
    let server = serve(move |_| {
        let value = if calls.fetch_add(1, Ordering::Relaxed) == 0 {
            json!({"code":500, "message":"The request has been throttled"})
        } else {
            json!({"code":200, "data":{"name":"One.mp4", "is_dir":false}})
        };
        Json(value).into_response()
    }).await;
    let ext = json!({"server":server.url}).to_string();
    let site = AList::new();
    let item = "d0:/One.mp4";
    let (detail, parallel) = tokio::join!(site.detail(item, &ext), site.detail(item, &ext));
    let error = detail.unwrap_err();
    assert!(error.contains("code=500"), "{error}");
    assert_eq!(parallel.unwrap_err(), error);
    assert_eq!(server.hits.lock().unwrap().len(), 1);
    assert_eq!(site.detail(item, &ext).await.unwrap().episodes[0].id, item);
    assert_eq!(server.hits.lock().unwrap().len(), 2);
}

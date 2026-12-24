use super::{AppLY, CspList, CspSite, P_HOME, P_LIST, P_DETAIL, P_PLAY};
use crate::csp::http_context::test_support::{custom, scratch, serve, Request};
use crate::{provider::ListRequest, proxy::ProxyStore, state::AppState};
use axum::{http::{Method, StatusCode}, response::IntoResponse};
use serde_json::{json, Value};
use std::{io::Write, sync::Arc, time::Duration};

fn request_body() -> Value {
    json!({"cur":"2","pageSize":"20","sect":["枣梆"]})
}

fn response_body(label: &str) -> Value {
    json!({
        "code":10000000,
        "pb":{"totalPage":3,"totalCount":41,"dataList":[{
            "code":"fixture-album","name":label,"img":"fixture.jpg"
        }]}
    })
}

fn assert_post(request: &Request) {
    assert_eq!(request.method, Method::POST);
    assert_eq!(request.body.as_ref(), request_body().to_string().as_bytes());
    assert_eq!(request.headers["content-type"], "application/json;charset=utf-8");
    assert_eq!(request.headers["user-agent"], "okhttp/3.9.1");
    assert!(!request.headers.contains_key("md5"));
    assert_eq!(request.headers["accept"], "*/*");
    assert!(!request.headers.contains_key("cookie"));
    assert!(!request.headers.contains_key("authorization"));
}

async fn post(site: &AppLY, ext: &str) -> Result<CspList, String> {
    tokio::time::timeout(Duration::from_secs(3), site.list("枣梆", 2, ext))
        .await.expect("loopback POST exceeded its fixture budget")
}

/// Uses AppLY's production request helper with only loopback destinations. A
/// reachable origin detects proxy bypass and any silent direct retry on error.
#[tokio::test]
async fn app_ly_post_preserves_contract_across_proxy_changes_and_failures() {
    let origin = serve(|request| {
        assert_post(&request);
        axum::Json(response_body("origin")).into_response()
    }).await;
    let target = origin.url.clone();
    let site = AppLY::new();
    let direct = post(&site, &target).await.unwrap();
    assert_eq!(direct.items[0].title, "origin");
    assert_eq!(direct.items[0].cover, Some(format!("{target}/fixture.jpg")));
    assert_eq!(direct.page_count, Some(3));
    assert_eq!(direct.total, Some(41));
    assert_eq!(origin.hits.lock().unwrap().len(), 1);

    let first = serve(|request| {
        assert_post(&request);
        assert_eq!(request.uri.scheme_str(), Some("http"));
        assert_eq!(request.uri.path(), P_LIST);
        axum::Json(response_body("first proxy")).into_response()
    }).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &first.url);
    crate::csp::http_context::test_support::use_global(&store, "apply-loopback-fixture");
    site.set_http_context(store.clone(), "apply-loopback-fixture");
    assert_eq!(post(&site, &target).await.unwrap().items[0].title, "first proxy");
    assert_eq!(first.hits.lock().unwrap().len(), 1);
    assert_eq!(origin.hits.lock().unwrap().len(), 1);

    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    encoder.write_all(response_body("second proxy gzip").to_string().as_bytes()).unwrap();
    let compressed = encoder.finish().unwrap();
    assert_eq!(&compressed[..3], &[0x1f, 0x8b, 0x08]);
    let redirect = format!("{}/redirected-list", origin.url);
    let second = serve(move |request| {
        assert_post(&request);
        assert_eq!(request.uri.scheme_str(), Some("http"));
        if request.uri.path() == P_LIST {
            // 307 must preserve the POST body and the original redirect policy.
            (StatusCode::TEMPORARY_REDIRECT, [
                ("location", redirect.clone()),
                ("set-cookie", "fixture=must-not-persist; Path=/".to_string()),
            ]).into_response()
        } else {
            assert_eq!(request.uri.path(), "/redirected-list");
            ([
                ("content-type", "application/json;charset=utf-8"),
                ("content-encoding", "gzip"),
            ], compressed.clone()).into_response()
        }
    }).await;
    custom(&store, &second.url);
    let redirected = post(&site, &target).await.unwrap();
    assert_eq!(redirected.items[0].title, "second proxy gzip");
    assert_eq!(second.hits.lock().unwrap().len(), 2);
    assert_eq!(first.hits.lock().unwrap().len(), 1, "same site must stop using the old proxy");
    assert_eq!(origin.hits.lock().unwrap().len(), 1, "redirect must retain the proxy");

    let encoding = origin.hits.lock().unwrap()[0].headers["accept-encoding"].clone();
    assert!(encoding.to_str().unwrap().split(',').any(|part| part.trim() == "gzip"));
    for proxy in [&first, &second] {
        for request in proxy.hits.lock().unwrap().iter() {
            assert_eq!(request.headers["accept-encoding"], encoding);
        }
    }

    let rejected = serve(|request| {
        assert_post(&request);
        (StatusCode::BAD_GATEWAY, "fixture rejection").into_response()
    }).await;
    custom(&store, &rejected.url);
    let error = post(&site, &target).await.unwrap_err();
    assert!(error.contains("HTTP 502"), "{error}");
    assert!(error.contains("fixture rejection"), "{error}");
    assert_eq!(rejected.hits.lock().unwrap().len(), 1);
    assert_eq!(origin.hits.lock().unwrap().len(), 1, "HTTP error cannot retry directly");

    let invalid = serve(|request| {
        assert_post(&request);
        "fixture is not JSON".into_response()
    }).await;
    custom(&store, &invalid.url);
    let error = post(&site, &target).await.unwrap_err();
    assert!(error.contains("上游响应不是合法 JSON"), "{error}");
    assert!(error.contains("fixture is not JSON"), "{error}");
    assert_eq!(invalid.hits.lock().unwrap().len(), 1);
    assert_eq!(origin.hits.lock().unwrap().len(), 1, "parse error cannot retry directly");

    let unused = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let unavailable = format!("http://{}", unused.local_addr().unwrap());
    drop(unused);
    custom(&store, &unavailable);
    let error = post(&site, &target).await.unwrap_err();
    assert!(error.contains("请求上游失败"), "{error}");
    assert_eq!(origin.hits.lock().unwrap().len(), 1, "transport error cannot retry directly");

    store.set(crate::proxy::GLOBAL_PROXY, crate::proxy::ProxyConfig::default()).unwrap();
    assert_eq!(post(&site, &target).await.unwrap().items[0].title, "origin");
    assert_eq!(origin.hits.lock().unwrap().len(), 2, "explicit direct policy takes effect");
}

#[tokio::test]
async fn invalid_config_never_reaches_the_proxy() {
    let proxy = serve(|_| StatusCode::BAD_REQUEST.into_response()).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = AppLY::new();
    site.set_http_context(store, "apply-invalid");
    assert!(site.needs_ext());
    for ext in ["", "  ", "{}", "{", "sect=a", r#"{"q":"sect=a"}"#, "//127.0.0.1",
        "file:///tmp", "https:///path", "https://", "http://a b", "http://user@127.0.0.1",
        "http://127.0.0.1?a=b", "https://127.0.0.1/#part", "http://127.0.0.1:65536",
        r#"{"coverBase":"http://127.0.0.1"}"#, r#"{"host":"http://127.0.0.1","coverBase":"relative"}"#] {
        let expected = site.validate_config(ext).unwrap_err();
        assert_eq!(site.home(ext).await.unwrap_err(), expected);
        assert_eq!(site.list("a", 1, ext).await.unwrap_err(), expected);
        assert_eq!(site.search("a", 1, ext).await.unwrap_err(), expected);
        assert_eq!(site.detail("album", ext).await.unwrap_err(), expected);
        assert_eq!(site.play("", "episode", ext).await.unwrap_err(), expected);
    }
    assert!(proxy.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn configured_album_endpoints_and_covers_use_only_the_supplied_bases() {
    let origin = serve(|_| StatusCode::BAD_GATEWAY.into_response()).await;
    let proxy = serve(|r| {
        assert_eq!(r.method, Method::POST);
        assert_eq!(r.uri.scheme_str(), Some("http"));
        assert!(!r.headers.contains_key("md5"));
        assert!(!r.headers.contains_key("authorization"));
        let body: Value = serde_json::from_slice(&r.body).unwrap();
        let value = match r.uri.path().strip_prefix("/catalog").unwrap() {
            P_HOME => {
                assert_eq!(body, json!({"leastNum":"0"}));
                json!({"code":10000000,"sects":[{"code":"a","name":"测试分类"}]})
            }
            P_LIST => {
                assert_eq!(body, json!({"cur":"1","pageSize":"20","sect":["override"]}));
                response_body("测试专辑")
            }
            P_DETAIL => {
                assert_eq!(body, json!({"albumCode":"fixture-album","cur":"1","pageSize":"2147483647","selectFlag":"0"}));
                json!({"code":10000000,"album":{"name":"测试专辑","img":"detail.jpg","des":"简介"},
                    "pb":{"dataList":[{"code":"ep","name":"第一集"}]}})
            }
            P_PLAY => {
                assert_eq!(body, json!({"resCode":"ep"}));
                json!({"code":10000000,"playres":{"playurl":"media/episode.m3u8"}})
            }
            _ => panic!("意外路径"),
        };
        axum::Json(value).into_response()
    }).await;
    let site = AppLY::new();
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    crate::csp::http_context::test_support::use_global(&store, "apply-configured");
    site.set_http_context(store, "apply-configured");
    let ext = json!({"url":format!("{}/catalog/", origin.url),"coverBase":format!("{}/images", proxy.url),"q":"sect=override"}).to_string();
    site.validate_config(&ext).unwrap();
    let home = site.home(&ext).await.unwrap();
    assert_eq!(home.categories[0].name, "测试分类");
    let list = site.list(&home.categories[0].id, 1, &ext).await.unwrap();
    assert_eq!(list.items[0].cover, Some(format!("{}/images/fixture.jpg", proxy.url)));
    let detail = site.detail(&list.items[0].id, &ext).await.unwrap();
    assert_eq!(detail.title, "测试专辑");
    assert_eq!(detail.description.as_deref(), Some("简介"));
    assert_eq!(detail.cover, Some(format!("{}/images/detail.jpg", proxy.url)));
    assert_eq!(detail.episodes[0].flag, "在线播放");
    let plays = site.play("", &detail.episodes[0].id, &ext).await.unwrap();
    assert_eq!(plays[0].url, format!("{}/catalog/media/episode.m3u8", origin.url));
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.len(), 4);
    assert!(hits.iter().all(|r| r.uri.authority().unwrap().as_str() == origin.url.trim_start_matches("http://")));
    assert!(origin.hits.lock().unwrap().is_empty());
}

async fn rejected_list(state: &AppState, id: &str) {
    let request = ListRequest { category_id:"yuju".into(), page:1, ..Default::default() };
    let provider = state.registry.get(id).expect("AppLY provider must be registered");
    assert!(tokio::time::timeout(Duration::from_secs(3), provider.list(request))
        .await.expect("local CONNECT rejection exceeded its fixture budget").is_err());
}

fn assert_apply_connect(request: &Request, authority: &str) {
    assert_eq!(request.method, Method::CONNECT);
    assert_eq!(request.uri.authority().map(|a| a.as_str()), Some(authority));
    assert!(request.body.is_empty());
}

#[tokio::test]
async fn app_ly_startup_import_runtime_and_restore_receive_global_proxy_context() {
    let origin = serve(|_| StatusCode::BAD_GATEWAY.into_response()).await;
    let authority = origin.url.trim_start_matches("http://").to_string();
    let target = authority.clone();
    let proxy = serve(move |request| {
        if request.method == Method::CONNECT {
            assert_apply_connect(&request, &target);
            return StatusCode::BAD_GATEWAY.into_response();
        }
        assert_eq!(request.method, Method::GET);
        assert_eq!(request.uri.authority().unwrap().as_str(), target);
        assert_eq!(request.uri.path(), "/subscription.json");
        axum::Json(json!({"sites":[
            {"key":"apply-default","name":"AppLY default fixture","type":3,"api":"csp_AppLY"},
            {"key":"apply-sect","name":"AppLY sect fixture","type":3,"api":"csp_AppLY",
             "ext":{"url":format!("https://{target}"),"q":"sect=yuju"}}
        ]})).into_response()
    }).await;
    let dir = scratch("apply-factories");
    let state = AppState::bootstrap(dir.clone()).await.unwrap();
    custom(&state.proxy, &proxy.url);
    assert!(state.registry.get("csp-app-ly").is_none(), "未导入前不注册内容源");
    assert!(proxy.hits.lock().unwrap().is_empty());

    let report = tokio::time::timeout(Duration::from_secs(5), crate::tvbox::import_tvbox_config(
        &state, &format!("{}/subscription.json", origin.url),
    )).await.expect("loopback import exceeded its fixture budget").unwrap();
    let skipped = report["skipped"].as_array().unwrap();
    assert_eq!(skipped.len(), 1, "missing ext must be skipped locally: {report}");
    assert_eq!(skipped[0]["name"], "AppLY default fixture");
    assert_eq!(skipped[0]["stage"], "config");
    let imported = report["imported"].as_array().unwrap();
    assert_eq!(imported.len(), 1, "ext-bearing AppLY remains available after probe failure: {report}");
    assert_eq!(imported[0]["name"], "AppLY sect fixture");
    assert_eq!(imported[0]["api"], "csp_AppLY");
    assert_eq!(imported[0]["persisted"], true);
    assert_eq!(imported[0]["categories"], 0);
    assert!(imported[0]["probeFailed"].is_string());
    let id = imported[0]["id"].as_str().unwrap().to_string();
    crate::csp::http_context::test_support::use_global(&state.proxy, &id);
    assert_eq!(proxy.hits.lock().unwrap().len(), 2, "only config and the configured home probe use the proxy");
    assert_eq!(proxy.hits.lock().unwrap().iter().filter(|r| r.method == Method::CONNECT).count(), 1);

    rejected_list(&state, &id).await;
    assert_eq!(proxy.hits.lock().unwrap().len(), 3, "imported runtime must retain policy");
    let switched = serve(move |request| {
        assert_apply_connect(&request, &authority);
        StatusCode::BAD_GATEWAY.into_response()
    }).await;
    custom(&state.proxy, &switched.url);
    rejected_list(&state, &id).await;
    assert_eq!(switched.hits.lock().unwrap().len(), 1, "existing imported provider follows policy changes");
    assert_eq!(proxy.hits.lock().unwrap().len(), 3);
    drop(state);

    let restored = AppState::bootstrap(dir.clone()).await.unwrap();
    rejected_list(&restored, &id).await;
    assert_eq!(switched.hits.lock().unwrap().len(), 2, "saved factory must restore the latest policy");
    assert_eq!(proxy.hits.lock().unwrap().len(), 3);
    drop(restored);
    std::fs::remove_dir_all(dir).unwrap();
    assert!(origin.hits.lock().unwrap().is_empty());
}

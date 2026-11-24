use super::*;
use crate::csp::http_context::test_support::{custom, serve};
use crate::provider::MediaProvider;
use axum::{http::StatusCode, response::IntoResponse};
use std::sync::Arc;

const REFERENCE_UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/151.0.0.0 Safari/537.36";

#[tokio::test]
async fn feedback55_category_first_page_is_explicit_and_keeps_later_pages() {
    let proxy = serve(|_| super::tests::LIST_HTML.to_string().into_response()).await;
    let store = Arc::new(crate::proxy::ProxyStore::new());
    custom(&store, &proxy.url);
    let site = PanWebShare::new();
    site.set_http_context(store, "feedback55-category");
    let ext = r#"{"site":["http://reference-category.invalid/catalog"]}"#;
    for requested in [0, 1, 2] {
        let result = site.list("7", requested, ext).await.unwrap();
        assert_eq!(result.page, requested.max(1));
        assert_eq!(result.items.len(), 2);
        assert_eq!(result.items[0].title, "示例片 甲");
    }
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.len(), 3);
    let paths: Vec<_> = hits.iter().map(|r| r.uri.path()).collect();
    assert_eq!(paths, [
        "/catalog/index.php/vod/show/id/7/page/1.html",
        "/catalog/index.php/vod/show/id/7/page/1.html",
        "/catalog/index.php/vod/show/id/7/page/2.html",
    ]);
    assert!(hits.iter().all(|r| r.uri.query().is_none()));
}

#[tokio::test]
async fn feedback55_referer_follows_declared_mirror_and_sticky_detail() {
    let proxy = serve(|request| {
        if request.uri.host() == Some("reference-primary.invalid") {
            StatusCode::BAD_GATEWAY.into_response()
        } else if request.uri.path().contains("/vod/detail/") {
            super::tests::DETAIL_HTML.to_string().into_response()
        } else {
            super::tests::LIST_HTML.to_string().into_response()
        }
    }).await;
    let store = Arc::new(crate::proxy::ProxyStore::new());
    custom(&store, &proxy.url);
    let site = PanWebShare::new();
    site.set_http_context(store, "feedback55-headers");
    let ext = r#"{"site":["http://reference-primary.invalid/catalog","http://reference-backup.invalid/catalog"]}"#;
    assert_eq!(site.list("2", 1, ext).await.unwrap().items.len(), 2);
    assert_eq!(site.detail("1234", ext).await.unwrap().title, "示例片 甲");
    assert_eq!(site.sticky.lock().unwrap().as_deref(), Some("http://reference-backup.invalid/catalog"));
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.len(), 3, "the successful configured mirror stays first");
    let expected = [
        "http://reference-primary.invalid/catalog/",
        "http://reference-backup.invalid/catalog/",
        "http://reference-backup.invalid/catalog/",
    ];
    for (request, referer) in hits.iter().zip(expected) {
        assert_eq!(request.method, axum::http::Method::GET);
        assert_eq!(request.headers.get("user-agent").unwrap(), REFERENCE_UA);
        assert_eq!(request.headers.get("referer").and_then(|v| v.to_str().ok()), Some(referer));
        assert_eq!(request.headers.get("accept").unwrap(), "text/html,application/xhtml+xml");
        assert!(!request.headers.contains_key("cookie"));
        assert!(!request.headers.contains_key("authorization"));
        assert!(request.body.is_empty());
    }
}

#[tokio::test]
async fn feedback55_real_provider_search_uses_reference_form_encoding_and_html_suffix() {
    let proxy = serve(|_| super::tests::LIST_HTML.replace("module-item", "module-search-item").into_response()).await;
    let store = Arc::new(crate::proxy::ProxyStore::new());
    custom(&store, &proxy.url);
    let provider = crate::csp::provider::CspProvider::new(
        "feedback55-search", "Reference request fixture", "csp_PanWebShare",
        r#"{"site":["http://reference-search.invalid/catalog"]}"#, Vec::new(), true, true,
    ).unwrap().with_proxy(store);
    let result = provider.search("示例 +/*~", 0).await.unwrap();
    assert_eq!(result.page, 1);
    assert_eq!(result.items.len(), 2);
    assert_eq!(result.items[0].title, "示例片 甲");
    assert_eq!(result.page_count, None);
    assert_eq!(result.total, None);
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].uri.path(), "/catalog/index.php/vod/search/wd/%E7%A4%BA%E4%BE%8B+%2B%2F*%7E.html");
    assert!(hits[0].uri.query().is_none());
    assert_eq!(hits[0].headers["referer"], "http://reference-search.invalid/catalog/");
}

#[tokio::test]
async fn feedback55_real_provider_search_later_page_terminates_without_repeating_or_requests() {
    let proxy = serve(|_| super::tests::LIST_HTML.replace("module-item", "module-search-item").into_response()).await;
    let store = Arc::new(crate::proxy::ProxyStore::new());
    custom(&store, &proxy.url);
    let provider = crate::csp::provider::CspProvider::new(
        "feedback55-search-end", "Reference one-page fixture", "csp_PanWebShare",
        r#"{"site":["http://reference-once.invalid"]}"#, Vec::new(), true, true,
    ).unwrap().with_proxy(store);
    assert_eq!(provider.search("fixture", 1).await.unwrap().items.len(), 2);
    let requests = proxy.hits.lock().unwrap().len();
    assert_eq!(requests, 1);
    for page in [2, 3, u32::MAX] {
        let result = provider.search("fixture", page).await.unwrap();
        assert_eq!(result.page, page);
        assert!(result.items.is_empty(), "the first page must not become later-page duplicates");
        assert_eq!(result.page_count, None, "do not invent upstream pagination metadata");
        assert_eq!(result.total, None);
        assert_eq!(proxy.hits.lock().unwrap().len(), requests, "unsupported paging must not hit mirrors");
    }
}

#[tokio::test]
async fn feedback55_reference_request_keeps_444_and_invalid_200_as_failures() {
    let rejected = serve(|_| (StatusCode::from_u16(444).unwrap(), "rejected").into_response()).await;
    let invalid = serve(|_| "<html><div class=\"mac_msg_jump\">permission denied</div></html>".into_response()).await;
    let store = Arc::new(crate::proxy::ProxyStore::new());
    custom(&store, &rejected.url);
    let site = PanWebShare::new();
    site.set_http_context(store.clone(), "feedback55-failures");
    let ext = r#"{"site":["http://reference-rejected.invalid"]}"#;
    let error = site.list("2", 1, ext).await.unwrap_err();
    assert!(error.contains("HTTP 444"), "{error}");
    assert!(site.sticky.lock().unwrap().is_none());
    custom(&store, &invalid.url);
    let error = site.list("2", 1, ext).await.unwrap_err();
    assert!(error.contains("没解析出任何条目"), "HTTP 200 permission shell is not catalog success: {error}");
    assert!(site.sticky.lock().unwrap().is_none());
    assert_eq!(rejected.hits.lock().unwrap().len(), 1);
    assert_eq!(invalid.hits.lock().unwrap().len(), 1);
}

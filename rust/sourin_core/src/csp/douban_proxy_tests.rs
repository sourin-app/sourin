use super::*;
use crate::csp::http_context::test_support::{custom, serve};
use axum::response::IntoResponse;

#[tokio::test]
async fn discovery_caps_declared_and_streamed_json_without_limiting_normal_browsing() {
    use axum::body::Body;

    const LIMIT: usize = 2 * 1024 * 1024;
    let proxy = serve(|request| {
        let path = request.uri.path();
        let mut json = b"{}".to_vec();
        json.resize(if path == "/exact" { LIMIT } else { LIMIT + 1 }, b' ');
        if path == "/streamed" {
            // Wrapping a byte stream removes the known size from the response body.
            Body::from_stream(Body::from(json).into_data_stream()).into_response()
        } else {
            json.into_response()
        }
    }).await;
    let store = std::sync::Arc::new(crate::proxy::ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Douban::new();
    site.set_http_context(store, "douban-limit-fixture");
    let large = "http://douban.invalid/large";
    assert!(site.discovery_proxy(None));
    assert_eq!(site.get_json(large).await.unwrap(), serde_json::json!({}));

    assert!(site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap())));
    assert_eq!(site.get_json("http://douban.invalid/exact").await.unwrap(), serde_json::json!({}));
    for url in [large, "http://douban.invalid/streamed"] {
        assert!(site.get_json(url).await.unwrap_err().contains("响应超过大小上限"));
    }
    assert_eq!(proxy.hits.lock().unwrap().len(), 4);
}

#[tokio::test]
async fn discovery_routes_home_and_every_category_through_the_proxy_only() {
    let proxy = serve(|_| axum::http::StatusCode::BAD_GATEWAY.into_response()).await;
    let site = crate::csp::route("csp_Douban").unwrap();
    assert!(site.discovery_proxy(None));
    assert!(site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap())));

    // Reject every HTTPS tunnel locally, without contacting the fixed endpoint.
    let home = site.home("").await.unwrap();
    assert_eq!(home.categories.len(), CATS.len());
    assert!(home.items.is_empty());
    assert_eq!(proxy.hits.lock().unwrap().len(), 1);
    for (index, category) in home.categories.iter().enumerate() {
        assert!(site.list(&category.id, 1, "").await.is_err());
        assert_eq!(proxy.hits.lock().unwrap().len(), index + 2);
    }

    assert!(!site.supports_search());
    assert!(site.search("fixture", 1, "").await.unwrap_err().contains("不支持搜索"));
    assert!(site.detail("fixture", "").await.unwrap_err().contains("不提供详情"));
    assert!(site.play("", "fixture", "").await.unwrap_err().contains("不提供播放"));
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.len(), 1 + CATS.len());
    for hit in hits.iter() {
        assert_eq!(hit.method, axum::http::Method::CONNECT);
        assert_eq!(hit.uri.host(), Some(MSG_HOST));
        assert_eq!(hit.uri.port_u16(), Some(443));
    }
}

#[tokio::test]
async fn discovery_overrides_cached_client_and_never_retries_directly() {
    let origin = serve(|_| axum::Json(serde_json::json!({"via":"origin"})).into_response()).await;
    let proxy = serve(|_| axum::Json(serde_json::json!({"via":"proxy"})).into_response()).await;
    let rejected = serve(|_| axum::http::StatusCode::BAD_GATEWAY.into_response()).await;
    let site = Douban::new();
    let url = format!("{}/items", origin.url);
    // Prime the ordinary no-proxy client without issuing a direct request.
    site.client.client().unwrap();
    assert!(site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap())));
    assert_eq!(site.get_json(&url).await.unwrap()["via"], "proxy");
    assert_eq!(proxy.hits.lock().unwrap().len(), 1);

    assert!(site.discovery_proxy(Some(reqwest::Proxy::all(&rejected.url).unwrap())));
    assert!(site.discovery_proxy(None));
    assert!(site.get_json(&url).await.unwrap_err().contains("502"));
    assert_eq!(rejected.hits.lock().unwrap().len(), 1);

    // Reserve a port without listening so a connection fails before any HTTP response.
    let unavailable = tokio::net::TcpSocket::new_v4().unwrap();
    unavailable.bind("127.0.0.1:0".parse().unwrap()).unwrap();
    let address = format!("http://{}", unavailable.local_addr().unwrap());
    assert!(site.discovery_proxy(Some(reqwest::Proxy::all(&address).unwrap())));
    assert!(site.get_json(&url).await.is_err());
    assert!(origin.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn douban_keeps_content_headers_across_proxy_changes_and_never_falls_back() {
    let make = |label: &'static str| move |_| axum::Json(serde_json::json!({
        "items":[{"id":"fixture","title":label,"pic":{"normal":"http://douban-fixture.invalid/cover.jpg"}}]
    })).into_response();
    let first = serve(make("first")).await;
    let second = serve(make("second")).await;
    let store = std::sync::Arc::new(crate::proxy::ProxyStore::new());
    let site = Douban::new();
    site.set_http_context(store.clone(), "douban-fixture");
    for (proxy, label) in [(&first, "first"), (&second, "second")] {
        custom(&store, &proxy.url);
        let value = site.get_json("http://douban-fixture.invalid/items?start=20&count=20").await.unwrap();
        assert_eq!(items_of(&value, "items", "fixture").unwrap()[0].title, label);
        let hits = proxy.hits.lock().unwrap();
        assert_eq!(hits.len(), 1);
        let hit = &hits[0];
        assert_eq!(hit.method, axum::http::Method::GET);
        assert_eq!(hit.uri.host(), Some("douban-fixture.invalid"));
        assert_eq!(hit.uri.query(), Some("start=20&count=20"));
        assert_eq!(hit.headers["host"], MSG_HOST);
        assert_eq!(hit.headers["connection"], "Keep-Alive");
        assert_eq!(hit.headers["referer"], MSG_REFERER);
        assert_eq!(hit.headers["user-agent"], MSG_UA);
        assert_eq!(hit.headers["accept"], "application/json");
        assert!(hit.body.is_empty());
    }

    let direct = serve(make("direct")).await;
    let rejected = serve(|_| axum::http::StatusCode::BAD_GATEWAY.into_response()).await;
    custom(&store, &rejected.url);
    assert!(site.get_json(&format!("{}/items", direct.url)).await.unwrap_err().contains("502"));
    // The real fixed HTTPS home endpoint is refused by the local proxy. Its
    // optional prefetch must still leave the static categories intact.
    let home = site.home("").await.unwrap();
    assert_eq!(home.categories.len(), CATS.len());
    assert!(home.items.is_empty());
    assert!(direct.hits.lock().unwrap().is_empty());
    assert_eq!(rejected.hits.lock().unwrap().len(), 2);

    store.set(crate::proxy::GLOBAL_PROXY, crate::proxy::ProxyConfig::default()).unwrap();
    assert_eq!(site.get_json(&format!("{}/items", direct.url)).await.unwrap()["items"][0]["title"], "direct");
    assert_eq!(direct.hits.lock().unwrap().len(), 1);
}

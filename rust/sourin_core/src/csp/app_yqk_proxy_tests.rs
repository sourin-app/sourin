use super::*;
use crate::csp::http_context::test_support::{custom, serve, Request};
use axum::{http::{Method, StatusCode}, response::IntoResponse};
use std::{io::Write, sync::{Arc, Mutex}};

const PATH: &str = "/v2/api/vodInfo/playUrl?first=alpha%2Bbeta&second=two";
const KEYWORD: &str = "quoted\"\\line\n+&";

fn request_body() -> Value {
    json!({"vodId":"71 +&/", "epId":"3", "vodResolution":"2", "keyword":KEYWORD})
}

fn assert_request(r: &Request) {
    assert_eq!(r.method, Method::POST);
    assert_eq!(r.uri.query(), Some("first=alpha%2Bbeta&second=two"));
    assert_eq!(r.headers["user-agent"], UA);
    assert_eq!(r.headers["accept"], "*/*");
    assert_eq!(r.headers["content-type"], "application/json");
    let origin = format!("http://{}", r.headers["host"].to_str().unwrap());
    assert_eq!(r.headers["origin"], origin);
    if r.uri.path() != "/landed" { assert_eq!(r.headers["referer"], format!("{origin}/")); }
    assert!(!r.headers.contains_key("cookie"));
    assert!(!r.headers.contains_key("authorization"));
    assert!(!r.headers.contains_key("sign"));
    assert_eq!(r.body.as_ref(), request_body().to_string().as_bytes());
}

fn payload(label: &str) -> String { serde_json::json!({"result":true,"fixture":label}).to_string() }

async fn fetch(site: &AppYQK, base: &str) -> Result<Value, String> {
    let cfg = AppEndpoints::parse(base)?;
    tokio::time::timeout(Duration::from_secs(3), site.post(&cfg.api, PATH, &request_body()))
        .await.expect("loopback AppYQK request exceeded fixture budget")
}

#[tokio::test]
async fn catalog_proxy_appyqk_json_post_preserves_bytes_and_hot_policy() {
    assert_eq!(TIMEOUT, Duration::from_secs(20)); assert_eq!(RETRIES, 3);
    let origin = serve(|r| { assert_request(&r); payload("origin").into_response() }).await;
    let first = serve(|r| { assert_request(&r); assert_eq!(r.uri.scheme_str(), Some("http")); payload("first").into_response() }).await;
    let redirect = format!("{}/landed?first=alpha%2Bbeta&second=two", origin.url);
    let mut gzip = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    gzip.write_all(payload("second").as_bytes()).unwrap(); let compressed = gzip.finish().unwrap();
    let second = serve(move |r| {
        assert_request(&r); assert_eq!(r.uri.scheme_str(), Some("http"));
        if r.uri.path() != "/landed" {
            (StatusCode::TEMPORARY_REDIRECT, [("location", redirect.clone()),
                ("set-cookie", "fixture=must-not-persist; Path=/".to_string())]).into_response()
        } else { ([("content-encoding", "gzip")], compressed.clone()).into_response() }
    }).await;
    let site = AppYQK::new(); assert_eq!(fetch(&site, &origin.url).await.unwrap()["fixture"], "origin");
    let store = Arc::new(crate::proxy::ProxyStore::new()); custom(&store, &first.url);
    crate::csp::http_context::test_support::use_global(&store, "appyqk-loopback");
    site.set_http_context(store.clone(), "appyqk-loopback");
    assert_eq!(fetch(&site, &origin.url).await.unwrap()["fixture"], "first");
    custom(&store, &second.url); assert_eq!(fetch(&site, &origin.url).await.unwrap()["fixture"], "second");
    let direct = origin.hits.lock().unwrap().clone(); let first_hits = first.hits.lock().unwrap().clone();
    let second_hits = second.hits.lock().unwrap().clone();
    assert_eq!((direct.len(), first_hits.len(), second_hits.len()), (1, 1, 2));
    assert_eq!(direct[0].body, first_hits[0].body);
    assert_eq!(first_hits[0].body, second_hits[0].body);
    assert_eq!(second_hits[0].body, second_hits[1].body, "redirect reuses the request body");
    let encoding = &direct[0].headers["accept-encoding"]; assert!(encoding.to_str().unwrap().contains("gzip"));
    for r in first_hits.iter().chain(second_hits.iter()) { assert_eq!(&r.headers["accept-encoding"], encoding); }
    let rejected = serve(|r| { assert_request(&r); (StatusCode::BAD_GATEWAY, "fixture rejected").into_response() }).await;
    custom(&store, &rejected.url); let error = fetch(&site, &origin.url).await.unwrap_err();
    assert!(error.contains("HTTP 502") && error.contains("fixture rejected"), "{error}");
    assert_eq!(rejected.hits.lock().unwrap().len(), 1, "HTTP errors are never transport retries");
    let invalid = serve(|r| { assert_request(&r); "fixture invalid JSON".into_response() }).await;
    custom(&store, &invalid.url); assert!(fetch(&site, &origin.url).await.unwrap_err().contains("不是 JSON"));
    assert_eq!(invalid.hits.lock().unwrap().len(), 1);
    let business = serve(|r| { assert_request(&r); r#"{"result":false,"msg":"fixture rejection"}"#.into_response() }).await;
    custom(&store, &business.url); let value = fetch(&site, &origin.url).await.unwrap();
    assert!(AppYQK::ensure_ok("fixture", &value).unwrap_err().contains("fixture rejection"));
    assert_eq!(business.hits.lock().unwrap().len(), 1, "business failures cannot be retried");
    assert_eq!(origin.hits.lock().unwrap().len(), 1, "failed proxy requests cannot retry directly");
    store.set(crate::proxy::GLOBAL_PROXY, crate::proxy::ProxyConfig::default()).unwrap();
    assert_eq!(fetch(&site, &origin.url).await.unwrap()["fixture"], "origin");
    assert_eq!(origin.hits.lock().unwrap().len(), 2);
}

struct DisconnectProxy {
    url: String,
    requests: Arc<Mutex<Vec<Request>>>,
    task: tokio::task::JoinHandle<()>,
}
impl Drop for DisconnectProxy { fn drop(&mut self) { self.task.abort(); } }

async fn disconnect_proxy() -> DisconnectProxy {
    use tokio::io::AsyncReadExt;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let requests = Arc::new(Mutex::new(Vec::new())); let captured = requests.clone();
    let task = tokio::spawn(async move {
        loop {
            let (mut socket, _) = listener.accept().await.unwrap(); let mut raw = Vec::new();
            let header_end = loop {
                let mut chunk = [0; 4096]; let n = socket.read(&mut chunk).await.unwrap(); assert!(n > 0);
                raw.extend_from_slice(&chunk[..n]);
                if let Some(p) = raw.windows(4).position(|v| v == b"\r\n\r\n") { break p + 4; }
                assert!(raw.len() < 32768);
            };
            let header_text = std::str::from_utf8(&raw[..header_end]).unwrap();
            let mut lines = header_text.split("\r\n"); let first = lines.next().unwrap();
            let mut parts = first.split_whitespace(); let method = parts.next().unwrap().parse().unwrap();
            let uri = parts.next().unwrap().parse().unwrap(); let mut headers = axum::http::HeaderMap::new();
            for line in lines.filter(|line| !line.is_empty()) {
                let (key, value) = line.split_once(':').unwrap();
                headers.insert(axum::http::HeaderName::from_bytes(key.as_bytes()).unwrap(), value.trim().parse().unwrap());
            }
            let length = headers["content-length"].to_str().unwrap().parse::<usize>().unwrap();
            while raw.len() < header_end + length {
                let mut chunk = [0; 4096]; let n = socket.read(&mut chunk).await.unwrap(); assert!(n > 0);
                raw.extend_from_slice(&chunk[..n]);
            }
            captured.lock().unwrap().push(Request { method, uri, headers,
                body: bytes::Bytes::copy_from_slice(&raw[header_end..header_end + length]) });
            // Close after reading the POST, before sending any response headers.
        }
    });
    DisconnectProxy { url, requests, task }
}

#[tokio::test]
async fn catalog_proxy_appyqk_transport_retries_keep_json_body_without_direct_retry() {
    let origin = serve(|_| payload("unexpected direct").into_response()).await;
    let broken = disconnect_proxy().await; let site = AppYQK::new();
    let store = Arc::new(crate::proxy::ProxyStore::new()); custom(&store, &broken.url);
    crate::csp::http_context::test_support::use_global(&store, "appyqk-retry-loopback");
    site.set_http_context(store.clone(), "appyqk-retry-loopback");
    let error = fetch(&site, &origin.url).await.unwrap_err(); assert!(error.contains("第 3/3 次"), "{error}");
    let requests = broken.requests.lock().unwrap().clone(); assert_eq!(requests.len(), 3);
    for r in &requests { assert_request(r); assert_eq!(r.uri.scheme_str(), Some("http")); assert_eq!(r.body, requests[0].body); }
    assert!(origin.hits.lock().unwrap().is_empty());
    let second = serve(|r| { assert_request(&r); payload("second").into_response() }).await;
    custom(&store, &second.url); assert_eq!(fetch(&site, &origin.url).await.unwrap()["fixture"], "second");
    assert_eq!(requests[0].body, second.hits.lock().unwrap()[0].body);
    assert_eq!(second.hits.lock().unwrap().len(), 1); assert!(origin.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn invalid_config_is_rejected_before_requests_and_empty_page_shortcuts() {
    let proxy = serve(|_| StatusCode::BAD_GATEWAY.into_response()).await;
    let site = AppYQK::new();
    let store = Arc::new(crate::proxy::ProxyStore::new());
    custom(&store, &proxy.url);
    site.set_http_context(store, "appyqk-invalid");
    assert!(site.needs_ext());
    for ext in ["", "  ", "null", "{}", "{", "http://", "http:/127.0.0.1", "https:///path",
        "file:///tmp", "http://user@127.0.0.1", "http://127.0.0.1/#fragment", "https://127.0.0.1/?query",
        r#"{"url":""}"#, r#"{"api":false}"#, r#"{"coverBase":"https://127.0.0.1"}"#,
        r#"{"base":"http://127.0.0.1","coverBase":"//127.0.0.1"}"#] {
        let expected = site.validate_config(ext).unwrap_err();
        assert!(!site.supports_configured_search(ext));
        assert_eq!(site.home(ext).await.unwrap_err(), expected);
        for page in [1, 2] {
            assert_eq!(site.list("8", page, ext).await.unwrap_err(), expected);
            assert_eq!(site.search("test", page, ext).await.unwrap_err(), expected);
        }
        assert_eq!(site.detail("71", ext).await.unwrap_err(), expected);
        assert_eq!(site.play("", "71|3|2", ext).await.unwrap_err(), expected);
    }
    assert!(proxy.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn channel_template_uses_configured_endpoints_for_all_requests_and_playback() {
    let origin = serve(|_| StatusCode::BAD_GATEWAY.into_response()).await;
    let target = origin.url.clone();
    let proxy = serve(move |r| {
        assert_eq!(r.method, Method::POST);
        assert_eq!(r.uri.scheme_str(), Some("http"));
        assert_eq!(r.uri.authority().unwrap().as_str(), target.trim_start_matches("http://"));
        assert_eq!(r.headers["origin"], target);
        assert_eq!(r.headers["referer"], format!("{target}/"));
        assert!(!r.headers.contains_key("authorization"));
        assert!(!r.headers.contains_key("sign"));
        let body: Value = serde_json::from_slice(&r.body).unwrap();
        let item = json!({"vodId":71,"vodName":"测试条目","coverImg":"list.jpeg"});
        let data = match r.uri.path() {
            "/catalog/v2/api/home/header" => {
                assert_eq!(body, json!({}));
                json!({"channeList":[{"channelId":8,"channelName":"测试频道"}]})
            }
            "/catalog/v2/api/channel/topicListView" => {
                assert_eq!(body, json!({"channelId":"8"}));
                json!({"topicList":[{"vodList":[item]}]})
            }
            "/catalog/v1/api/search/search" => {
                assert_eq!(body, json!({"keyword":"测试","nextCount":"15"}));
                json!({"items":[item]})
            }
            "/catalog/v2/api/vodInfo/index" => {
                assert_eq!(body, json!({"vodId":"71"}));
                json!({"vodName":"测试条目","coverImg":"detail.jpeg","intro":"简介","updateRemark":"完结",
                    "playerList":[{"playerName":"线路甲","epList":[{"epId":3,"epName":"第一集"}]},
                        {"playerName":"线路乙","epList":[{"epId":4}]}]})
            }
            "/catalog/v2/api/vodInfo/epDetail" => {
                if body == json!({"vodEpId":"4"}) { json!([{"vodResolution":2,"canPlay":false}]) }
                else {
                    assert_eq!(body, json!({"vodEpId":"3"}));
                    json!([{"vodResolution":3,"canPlay":false},{"vodResolution":1,"canPlay":true}])
                }
            }
            "/catalog/v2/api/vodInfo/playUrl" => {
                assert_eq!(body, json!({"vodId":"71","epId":"3","vodResolution":"1"}));
                json!({"playUrl":"media/episode.m3u8"})
            }
            _ => panic!("意外路径"),
        };
        axum::Json(json!({"result":true, "data":data})).into_response()
    }).await;
    let site = AppYQK::new();
    let store = Arc::new(crate::proxy::ProxyStore::new());
    custom(&store, &proxy.url);
    crate::csp::http_context::test_support::use_global(&store, "appyqk-configured");
    site.set_http_context(store, "appyqk-configured");
    let base = format!("{}/catalog", origin.url);
    let ext = json!({"base":base,"coverBase":format!("{}/covers/",proxy.url)}).to_string();
    site.validate_config(&ext).unwrap();
    assert!(site.supports_configured_search(&ext));
    let home = site.home(&ext).await.unwrap();
    assert_eq!(home.categories[0].name, "测试频道");
    assert_eq!(home.items[0].cover, Some(format!("{}/covers/list.jpeg",proxy.url)));
    let list = site.list(&home.categories[0].id, 1, &base).await.unwrap();
    assert_eq!(list.items[0].cover, Some(format!("{base}/list.jpeg")));
    assert!(site.list("8", 2, &base).await.unwrap().items.is_empty());
    assert!(site.search("测试", 2, &ext).await.unwrap().items.is_empty());
    let search = site.search("测试", 1, &ext).await.unwrap();
    assert_eq!(search.items[0].cover, home.items[0].cover);
    let detail = site.detail(&search.items[0].id, &ext).await.unwrap();
    assert_eq!(detail.title, "测试条目");
    assert_eq!(detail.description.as_deref(), Some("简介\n完结"));
    assert_eq!(detail.cover, Some(format!("{}/covers/detail.jpeg",proxy.url)));
    assert_eq!(detail.episodes.len(), 2);
    let ep = &detail.episodes[0];
    let plays = site.play(&ep.flag, &ep.id, &ext).await.unwrap();
    assert_eq!(plays[0].label.as_deref(), Some("线路甲"));
    assert_eq!(plays[0].url, format!("{base}/media/episode.m3u8"));
    assert!(plays[0].headers.contains(&("Referer".into(),format!("{}/", origin.url))));
    assert!(site.play("", &detail.episodes[1].id, &ext).await.is_err());
    assert_eq!(proxy.hits.lock().unwrap().len(), 8);
    assert!(origin.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn failed_or_empty_home_never_invents_channels() {
    let empty = serve(|_| axum::Json(json!({"result":true,"data":{"channeList":[]}})).into_response()).await;
    let rejected = serve(|_| StatusCode::BAD_GATEWAY.into_response()).await;
    let site = AppYQK::new();
    assert!(site.home(&empty.url).await.is_err());
    assert!(site.home(&rejected.url).await.unwrap_err().contains("HTTP 502"));
    assert_eq!(empty.hits.lock().unwrap().len(), 1);
    assert_eq!(rejected.hits.lock().unwrap().len(), 1);
}

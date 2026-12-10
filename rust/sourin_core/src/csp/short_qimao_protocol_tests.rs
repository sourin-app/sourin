use super::*;
use super::super::http_context::test_support::{serve, Request};
use axum::{response::IntoResponse, Json};
use serde_json::json;
use std::collections::BTreeMap;

fn check_request(request: &Request) -> BTreeMap<String, String> {
    let url = reqwest::Url::parse(&format!("http://fixture.invalid{}", request.uri.path_and_query().unwrap())).unwrap();
    let mut params: BTreeMap<String, String> = url.query_pairs().into_owned().collect();
    let sign = params.remove("sign").unwrap();
    let joined = params.iter().map(|(key, value)| format!("{key}={value}")).collect::<String>();
    assert_eq!(sign, md5_hex(&(joined + "d3dGiJc651gSQ8w1")));
    assert_eq!(request.headers["authorization"], "");
    assert_eq!(request.headers["application-id"], "com.duoduo.read");
    assert_eq!(request.headers["app-version"], "10001");
    let qm = request.headers["qm-params"].to_str().unwrap();
    let alphabet = b"+/0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
    let mapped = b"PXMUlErYWbdJ9saI0oy_HGitgNA8Fk3hfRqC4pmBOuc6Kx5T-2zSZ1VvjQ7DwnLe";
    let decoded = qm.bytes().map(|byte| mapped.iter().position(|other| *other == byte)
        .map(|index| alphabet[index] as char).unwrap_or(byte as char)).collect::<String>();
    let device: Value = serde_json::from_slice(&super::super::shared::b64_decode(&decoded).unwrap()).unwrap();
    assert_eq!(device.as_object().unwrap().len(), 18);
    assert_eq!(device["wlb-uid"], device["AUTHORIZATION"]);
    assert!(device["session-id"].as_str().unwrap().parse::<u128>().unwrap() > 0);
    let header = format!("AUTHORIZATION=app-version=10001application-id=com.duoduo.readchannel=va-vivo_lfis-white=net-env=1platform=androidqm-params={qm}reg=d3dGiJc651gSQ8w1");
    assert_eq!(request.headers["sign"].to_str().unwrap(), md5_hex(&header));
    params
}

#[test]
fn reference_header_signature_and_invalid_addresses() {
    assert_eq!(header_sign("fixture=="), "43011769425ed751e93c1f6f6c794896");
    for raw in ["https://user:secret@media.invalid", "file:///movie", "https://", "http://host/?secret=1"] {
        assert!(base_url(raw).is_err());
    }
    assert!(media_url("rtmp://host/live").is_none());
    let error = require_no_errors(&json!({"errors":{"code":"44010120",
        "title":"https://private.invalid/secret", "details":"private-token"}})).unwrap_err();
    assert!(error.contains("44010120"));
    assert!(!error.contains("secret") && !error.contains("private"));
}

#[test]
fn malformed_items_and_wrong_detail_do_not_become_playable() {
    assert!(categories_of(&json!({"data":{"tag_items":[{"tag_id":"../other","tag_name":"Bad"}]}})).is_empty());
    assert!(items_of(&json!({"data":{"list":[{"id":"../other","title":"Bad"}]}})).is_empty());
    assert!(detail_of(&json!({"data":{"playlet_id":"other","title":"Wrong",
        "play_list":[{"sort":"1","video_url":"https://media.invalid/one.mp4"}]}}), "3806").is_err());
    assert!(detail_of(&json!({"data":{"title":"Invalid stream",
        "play_list":[{"sort":"1","video_url":"file:///local/movie"}]}}), "3806").is_err());
}

#[tokio::test]
async fn malformed_success_and_redirects_are_not_accepted() {
    let server = serve(|request| match request.uri.path() {
        "/missing" => Json(json!({"data":[]})).into_response(),
        "/business" => Json(json!({"errors":{"code":44010120},"data":{}})).into_response(),
        "/redirect" => (axum::http::StatusCode::FOUND,
            [("location", "http://127.0.0.1:9/private")]).into_response(),
        _ => Json(json!({"data":{}})).into_response(),
    }).await;
    let site = ShortQimao::new();
    for (path, expected) in [("missing", "业务数据"), ("business", "44010120"), ("redirect", "HTTP 302")] {
        assert!(site.get(&format!("{}/{path}", server.url), &[]).await.unwrap_err().contains(expected));
    }
    assert_eq!(server.hits.lock().unwrap().len(), 3);
}

#[tokio::test]
async fn native_protocol_uses_both_signatures_read_host_pages_and_selected_episode() {
    let reader = serve(|request| {
        let params = check_request(&request);
        assert_eq!(request.uri.path(), API_INFO);
        assert_eq!(params["playlet_id"], "3806");
        Json(json!({"data":{"playlet_id":"3806", "title":"Sample", "intro":"<p>Intro</p>",
            "play_list":[{"sort":"2", "video_url":"https://media.invalid/second.mp4"},
                         {"sort":"1", "video_url":"https://media.invalid/first.mp4"}]}})).into_response()
    }).await;
    let store = serve(|request| {
        let params = check_request(&request);
        let data = match request.uri.path() {
            API_INDEX if params.contains_key("operation") => {
                assert_eq!(params["tag_id"], "0");
                assert_eq!(params["playlet_privacy"], "1");
                assert!(!params.contains_key("next_id"));
                json!({"tag_items":[{"tag_id":"0", "tag_name":"All"}], "list":[]})
            }
            API_INDEX => {
                assert_eq!(params["playlet_privacy"], "0");
                let page = params["next_id"].parse::<u32>().unwrap();
                assert!(page == 1 || page == 2);
                json!({"list":[{"playlet_id":page.to_string(), "title":"Entry"}], "next_id":(page + 1).to_string()})
            }
            API_SEARCH => {
                assert_eq!(params["extend"], "");
                assert_eq!(params["read_preference"], "0");
                assert!(params["0"].starts_with(AUTH));
                json!({"list":[{"id":"3806", "title":"<font>Sample</font>"},
                    {"id":"999", "title":"Recommendation"}], "meta":{"total_pages":"2"}, "is_list_have_results":"1"})
            }
            _ => panic!("unexpected fixture route"),
        };
        Json(json!({"data":data})).into_response()
    }).await;
    let store_url = store.url.clone();
    let reader_url = reader.url.clone();
    let domain = serve(move |_| Json(json!({"data":{"bc":store_url, "ks":reader_url}})).into_response()).await;
    let mut site = ShortQimao::new();
    site.domain_table = domain.url.clone();
    assert_eq!(site.home("").await.unwrap().categories.len(), 1);
    let first = site.list("0", 1, "").await.unwrap();
    let second = site.list("0", 2, "").await.unwrap();
    assert_eq!(first.items[0].id, "1");
    assert_eq!(second.items[0].id, "2");
    assert_eq!(second.page_count, Some(3));
    let found = site.search("Sample", 1, "").await.unwrap();
    assert_eq!(found.items.len(), 1);
    assert_eq!(found.items[0].id, "3806");
    assert!(site.search("absent", 1, "").await.unwrap().items.is_empty());
    let detail = site.detail("3806", "").await.unwrap();
    assert_eq!(detail.episodes.len(), 2);
    let selected = &detail.episodes[1];
    let play = site.play(&selected.flag, &selected.id, "").await.unwrap();
    assert_eq!(play[0].url, "https://media.invalid/second.mp4");
    assert_eq!(domain.hits.lock().unwrap().len(), 1);
    assert_eq!(reader.hits.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn discovery_respects_proxy_and_rejects_private_domain_targets() {
    let proxy = serve(|request| {
        assert_eq!(request.uri.host(), Some("domain.invalid"));
        Json(json!({"data":{"bc":"http://127.0.0.1:1", "ks":"https://read.invalid"}})).into_response()
    }).await;
    let mut site = ShortQimao::new();
    site.domain_table = "http://domain.invalid/domain".into();
    site.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    assert!(site.home("").await.unwrap_err().contains("非公开"));
    assert_eq!(proxy.hits.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn policy_changes_apply_to_cached_domain_and_errors_do_not_expose_responses() {
    let proxy = serve(|request| {
        if request.uri.path() == "/domain" {
            Json(json!({"data":{"bc":"http://store.invalid", "ks":"http://read.invalid"}})).into_response()
        } else {
            check_request(&request);
            Json(json!({"data":{"tag_items":[{"tag_id":"0", "tag_name":"All"}]}})).into_response()
        }
    }).await;
    let rejected = serve(|_| (axum::http::StatusCode::TOO_MANY_REQUESTS, "https://private.invalid/secret").into_response()).await;
    let store = Arc::new(crate::proxy::ProxyStore::new());
    super::super::http_context::test_support::custom(&store, &proxy.url);
    let mut site = ShortQimao::new();
    site.domain_table = "http://domain.invalid/domain".into();
    site.set_http_context(store.clone(), "qimao");
    assert_eq!(site.home("").await.unwrap().categories.len(), 1);
    super::super::http_context::test_support::custom(&store, &rejected.url);
    let error = site.home("").await.unwrap_err();
    assert!(error.contains("HTTP 429"));
    assert!(!error.contains("private") && !error.contains("secret"));
    assert_eq!(rejected.hits.lock().unwrap().len(), 1);
    assert_eq!(proxy.hits.lock().unwrap().len(), 2);
}

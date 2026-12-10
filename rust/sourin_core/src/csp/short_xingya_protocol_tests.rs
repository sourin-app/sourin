use super::*;
use super::super::http_context::test_support::{serve, custom, Request};
use aes::cipher::BlockDecrypt;
use axum::{response::IntoResponse, Json};
use std::collections::BTreeMap;
use std::sync::atomic::{AtomicUsize, Ordering};

fn session(request: &Request, token: &str) -> axum::response::Response {
    assert_eq!(request.method, axum::http::Method::POST);
    assert_eq!(request.headers["platform"], "1");
    assert_eq!(request.headers["user_agent"], UA);
    let mut bytes = super::super::shared::b64_decode(std::str::from_utf8(&request.body).unwrap()).unwrap();
    let cipher = aes::Aes128::new_from_slice(b"B@ecf920Od8A4df7").unwrap();
    for chunk in bytes.chunks_mut(16) {
        cipher.decrypt_block(aes::cipher::generic_array::GenericArray::from_mut_slice(chunk));
    }
    let padding = *bytes.last().unwrap() as usize;
    assert!((1..=16).contains(&padding));
    assert!(bytes[bytes.len()-padding..].iter().all(|byte| *byte == padding as u8));
    let value: Value = serde_json::from_slice(&bytes[..bytes.len()-padding]).unwrap();
    assert_eq!(value.as_object().unwrap().len(), 9);
    assert_eq!(value["authorization"], "");
    assert_eq!(value["device"], "2a50580e69d38388c94c93605241fb306");
    assert_eq!(value["android_id"], "ec1280db12795506");
    assert_eq!(value["package_name"], "com.jz.xydj");
    assert_eq!(value["first_install_time"], 0x000001980973d6d1_i64);
    assert_eq!(value["last_update_time"], value["first_install_time"]);
    assert!(value["timestamp"].as_i64().unwrap() > 0);
    Json(json!({"code":"ok","data":{"token":token}})).into_response()
}

fn content_headers(request: &Request) {
    assert_eq!(request.headers["authorization"], "fixture-session");
    assert_eq!(request.headers["platform"], "1");
    assert_eq!(request.headers["version_name"], VERSION_NAME);
}

fn response(data: Value) -> axum::response::Response {
    Json(json!({"code":"ok","data":data})).into_response()
}

fn listing(id: u32, end: bool) -> Value {
    json!({"list":[{"theater":{"id":id,"title":"Sample","cover_url":"https://media.invalid/cover.jpg"}}],
        "total":1,"is_end":end})
}

#[tokio::test]
async fn protocol_uses_reference_device_real_home_pages_search_and_second_episode() {
    let server = serve(|request| {
        if request.uri.path() == "/login" { return session(&request, "fixture-session"); }
        content_headers(&request);
        let url = reqwest::Url::parse(&format!("http://fixture.invalid{}",request.uri)).unwrap();
        let params = url.query_pairs().into_owned().collect::<BTreeMap<_,_>>();
        response(match request.uri.path() {
            PATH_LIST => {
                assert_eq!(params["theater_class_id"], "1");
                assert_eq!(params["page_size"], "24");
                if let Some(value) = params.get("class2_id") { assert_eq!(value,"4"); }
                let page = params["page_num"].parse::<u32>().unwrap();
                listing(page,page==2)
            }
            PATH_DETAIL => {
                assert_eq!(params["theater_parent_id"],"100");
                json!({"id":100,"title":"Sample","theaters":[
                    {"id":202,"num":2,"parent_id":100,"son_video_url":"https://media.invalid/second.mp4?a=1&b=2"},
                    {"id":201,"num":1,"parent_id":100,"son_video_url":"https://media.invalid/first.mp4"}]})
            }
            PATH_SEARCH => {
                assert_eq!(request.method,axum::http::Method::POST);
                let body: Value = serde_json::from_slice(&request.body).unwrap();
                assert_eq!(body.as_object().unwrap().len(),1);
                assert!(body["text"].is_string());
                json!({"theater":{"search_data":[{"id":100,"title":"Sample"},{"id":200,"title":"Unrelated"}],
                    "recommend_data":[{"id":201,"title":"Sample recommended"}]}})
            }
            _ => panic!("unexpected route"),
        })
    }).await;
    let mut site = ShortXingya::new();
    site.base = server.url.clone();
    site.login_url = format!("{}/login",server.url);
    let (home,first) = tokio::join!(site.home(""),site.list("1",1,""));
    let home = home.unwrap();
    assert_eq!(home.categories.len(),5);
    assert!(!home.items.is_empty());
    assert_eq!(first.unwrap().page_count,Some(2));
    let second = site.list("1",2,"").await.unwrap();
    assert_eq!(second.items[0].id,"2");
    assert_eq!(second.page_count,Some(2));
    let found = site.search(" Sample ",1,"").await.unwrap();
    assert_eq!(found.items.len(),1);
    assert_eq!(found.items[0].id,"100");
    assert_eq!(found.page_count,Some(1));
    assert!(site.search("absent",1,"").await.unwrap().items.is_empty());
    assert!(site.search("Sample",2,"").await.unwrap().items.is_empty());
    let detail = site.detail("100","").await.unwrap();
    assert_eq!(detail.episodes[1].title,"第2集");
    assert_eq!(detail.episodes[1].id,"100@202");
    assert!(site.accepts_selected_episode_id(&detail.episodes[1].id));
    let play = site.play("星芽",&detail.episodes[1].id,"").await.unwrap();
    assert_eq!(play[0].url,"https://media.invalid/second.mp4?a=1&b=2");
    assert_eq!(play[0].headers[0].1,PLAY_UA);
    let token = site.token.lock().await;
    assert!(token.as_ref().unwrap().is_sensitive());
    let hits = server.hits.lock().unwrap();
    assert_eq!(hits.len(),8);
    assert_eq!(hits.iter().filter(|hit| hit.uri.path()=="/login").count(),1);
    assert_eq!(hits.iter().filter(|hit| hit.uri.query().is_some_and(|query| query.contains("class2_id"))).count(),1);
}

#[test]
fn pages_respect_is_end_instead_of_ambiguous_total() {
    assert_eq!(catalogue(&listing(1,false),1).unwrap().page_count,Some(2));
    assert_eq!(catalogue(&listing(1,true),1).unwrap().page_count,Some(1));
    assert_eq!(catalogue(&json!({"list":[],"is_end":false}),2).unwrap().page_count,Some(2));
    assert!(catalogue(&json!({"list":[],"is_end":"unknown"}),1).is_err());
    assert!(catalogue(&json!({"list":[{"ad":1}],"is_end":true}),1).is_err());
}

#[test]
fn searches_preserve_empty_results_without_recommendations() {
    let data = json!({"theater":{"search_data":[],"recommend_data":[{"id":1,"title":"Sample"}]}});
    assert!(search_result(&data,"Sample").unwrap().items.is_empty());
    assert!(search_result(&json!({"theater":null}),"Sample").is_err());
    let data = json!({"theater":{"search_data":[{"id":1,"title":"Sample"},{"id":1,"title":"Sample"},{"id":2,"title":"Unrelated"}]}});
    assert_eq!(search_result(&data,"Sample").unwrap().items.len(),1);
}

#[test]
fn details_reject_cross_book_invalid_or_duplicate_episodes() {
    let mut data = json!({"id":100,"title":"Sample","theaters":[{"id":201,"num":1,"parent_id":100,"son_video_url":"https://media.invalid/one.mp4"}]});
    assert!(detail_of(&data,"101").is_err());
    data["theaters"][0]["parent_id"] = json!(999);
    assert!(detail_of(&data,"100").is_err());
    data["theaters"][0]["parent_id"] = json!(100);
    data["theaters"][0]["son_video_url"] = json!("file:///local");
    data["video_url"] = json!("https://media.invalid/other.mp4");
    assert!(detail_of(&data,"100").is_err());
    data["theaters"] = json!([]);
    assert_eq!(detail_of(&data,"100").unwrap().episodes[0].id,"100@root");
    data["theaters"] = json!([{"id":201,"num":1,"son_video_url":"https://media.invalid/one.mp4"},
        {"id":202,"num":1,"son_video_url":"https://media.invalid/two.mp4"}]);
    assert!(detail_of(&data,"100").is_err());
    data["theaters"][1]["num"] = json!(2);
    data["theaters"][1]["id"] = json!(201);
    assert!(detail_of(&data,"100").is_err());
}

#[tokio::test]
async fn changing_signed_urls_keep_episode_identity_and_play_refreshes_exact_selection() {
    let calls = Arc::new(AtomicUsize::new(0));
    let counter = calls.clone();
    let server = serve(move |request| {
        if request.uri.path()=="/login" { return session(&request,"fixture-session"); }
        assert_eq!(request.uri.path(),PATH_DETAIL);
        assert_eq!(request.uri.query(),Some("theater_parent_id=100"));
        let revision = counter.fetch_add(1,Ordering::SeqCst);
        response(json!({"id":100,"title":"Sample","theaters":[
            {"id":201,"num":1,"parent_id":100,"son_video_url":format!("https://media.invalid/first.mp4?t={revision}")},
            {"id":202,"num":2,"parent_id":100,"son_video_url":format!("https://media.invalid/second.mp4?t={revision}")}]}))
    }).await;
    let mut site = ShortXingya::new();
    site.base = server.url.clone();
    site.login_url = format!("{}/login",server.url);
    let before = site.detail("100","").await.unwrap();
    let after = site.detail("100","").await.unwrap();
    assert_eq!(before.episodes[1].id,after.episodes[1].id);
    assert_eq!(site.play("星芽",&before.episodes[1].id,"").await.unwrap()[0].url,
        "https://media.invalid/second.mp4?t=2");
    assert!(site.play("星芽","100@999","").await.unwrap_err().contains("所选分集"));
    assert_eq!(calls.load(Ordering::SeqCst),4);
}

#[tokio::test]
async fn missing_session_stops_before_content_and_masks_business_details() {
    let server = serve(|_| Json(json!({"code":"ok","data":null,"msg":"private-token"})).into_response()).await;
    let mut site = ShortXingya::new();
    site.login_url = server.url.clone();
    site.base = "http://127.0.0.1:9".into();
    let error = site.home("").await.unwrap_err();
    assert!(error.contains("匿名会话") && !error.contains("private"));
    assert_eq!(server.hits.lock().unwrap().len(),1);
    for value in [json!({"code":1040401,"msg":"private-token"}), json!({"code":"private-token"})] {
        let error = require_ok(&value).unwrap_err();
        assert!(!error.contains("private"));
    }
}

#[tokio::test]
async fn expired_session_is_not_replayed_and_later_request_can_obtain_new_session() {
    let calls = Arc::new(AtomicUsize::new(0));
    let counter = calls.clone();
    let server = serve(move |request| {
        if request.uri.path()=="/login" { return session(&request,"fixture-session"); }
        content_headers(&request);
        if counter.fetch_add(1,Ordering::SeqCst)==0 {
            return (axum::http::StatusCode::UNAUTHORIZED,"private-token").into_response();
        }
        response(listing(1,false))
    }).await;
    let mut site = ShortXingya::new();
    site.login_url = format!("{}/login",server.url);
    site.base = server.url.clone();
    assert!(site.home("").await.unwrap_err().contains("HTTP 401"));
    assert_eq!(calls.load(Ordering::SeqCst),1);
    assert!(site.token.lock().await.is_none());
    assert_eq!(site.home("").await.unwrap().categories.len(),5);
    assert_eq!(server.hits.lock().unwrap().len(),4);
}

#[tokio::test]
async fn proxy_changes_apply_to_content_and_discovery_rejects_private_hosts() {
    let proxy = serve(|request| {
        assert_eq!(request.uri.host(),Some("xingya.invalid"));
        if request.uri.path()=="/login" { return session(&request,"fixture-session"); }
        content_headers(&request);
        response(listing(1,false))
    }).await;
    let rejected = serve(|_| (axum::http::StatusCode::TOO_MANY_REQUESTS,"private-token").into_response()).await;
    let store = Arc::new(crate::proxy::ProxyStore::new());
    custom(&store,&proxy.url);
    let mut site = ShortXingya::new();
    site.base = "http://xingya.invalid".into();
    site.login_url = "http://xingya.invalid/login".into();
    site.set_http_context(store.clone(),"xingya");
    assert_eq!(site.home("").await.unwrap().categories.len(),5);
    custom(&store,&rejected.url);
    let error = site.home("").await.unwrap_err();
    assert!(error.contains("HTTP 429") && !error.contains("private"));
    assert_eq!(proxy.hits.lock().unwrap().len(),2);
    assert_eq!(rejected.hits.lock().unwrap().len(),1);
    let mut discovery = ShortXingya::new();
    discovery.base = "http://xingya.invalid".into();
    discovery.login_url = "http://xingya.invalid/login".into();
    discovery.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    assert_eq!(discovery.home("").await.unwrap().categories.len(),5);
    discovery.base = "http://127.0.0.1:9".into();
    assert!(discovery.home("").await.unwrap_err().contains("非公开"));
    assert_eq!(proxy.hits.lock().unwrap().len(),4);
}

#[tokio::test]
async fn malformed_responses_oversize_and_redirects_are_not_accepted() {
    let server = serve(|request| match request.uri.path() {
        "/redirect" => (axum::http::StatusCode::FOUND,[("location","http://127.0.0.1:9/private")]).into_response(),
        "/large" => "x".repeat(2*1024*1024+1).into_response(),
        "/invalid" => "private-token".into_response(),
        _ => Json(json!({"code":"ok","data":{"token":"invalid\r\nheader"}})).into_response(),
    }).await;
    for path in ["/redirect","/large","/invalid","/token"] {
        let mut site = ShortXingya::new();
        site.login_url = format!("{}{path}",server.url);
        let error = site.home("").await.unwrap_err();
        assert!(!error.contains("private") && !error.contains("invalid"));
    }
    assert_eq!(server.hits.lock().unwrap().len(),4);
}

#[tokio::test]
async fn registered_capabilities_and_invalid_inputs_are_local() {
    let site = ShortXingya::new();
    assert!(crate::csp::is_implemented("csp_ShortXingya"));
    assert!(site.supports_search());
    assert!(site.detail("../1","").await.is_err());
    assert!(site.list("1&secret=x",1,"").await.is_err());
    assert!(site.search(" ",1,"").await.is_err());
    assert!(site.search("Sample",2,"").await.unwrap().items.is_empty());
    assert!(site.play("","file:///local","").await.is_err());
    assert!(site.play("","https://user:secret@media.invalid","").await.is_err());
    assert!(site.token.lock().await.is_none());
}

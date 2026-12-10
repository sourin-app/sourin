use super::*;
use super::super::http_context::test_support::{serve, custom, Request};
use axum::{response::IntoResponse, Json};

fn check_request(request: &Request) -> Value {
    assert_eq!(request.method, axum::http::Method::POST);
    assert_eq!(request.headers["user-agent"], "okhttp/4.10.0");
    assert_eq!(request.headers["alg"], "HG45LKBS");
    let device = decode_payload(request.headers["datas"].to_str().unwrap()).unwrap();
    assert_eq!(device["pname"], "com.dz.hmjc");
    assert_eq!(device["session1"], device["session2"]);
    assert_eq!(device["token"], "");
    assert_eq!(device["mchid"], "HMJC1000001");
    assert_eq!(device["startScene"], "shortcut");
    let timestamp = device["utdidTmp"].as_str().unwrap();
    assert_eq!(timestamp.len(), 19);
    assert!(timestamp.starts_with('A') && timestamp.ends_with("TVBX"));
    assert!(timestamp[1..15].bytes().all(|byte| byte.is_ascii_digit()));
    assert_eq!(request.headers["x-request-id"].len(), 36);
    decode_payload(std::str::from_utf8(&request.body).unwrap()).unwrap()
}

fn response(value: Value) -> axum::response::Response {
    Json(json!({"code":0,"data":encode_payload(&value).unwrap()})).into_response()
}

fn catalogue() -> Value {
    json!({"channelGroupData":[
        {"channelGroupId":156,"channelGroupName":"Popular","channelData":[{"channelId":945,"channelName":"Selected"}]},
        {"channelGroupId":14,"channelGroupName":"Ranking","channelData":[{"channelId":68,"channelName":"Top"}]},
        {"channelGroupId":180,"channelGroupName":"New"}],
        "columnData":[{"videoData":[{"bookId":"41000490475","bookName":"Sample"}]}]})
}

#[test]
fn descriptor_and_envelope_match_reference_without_leaking_response_text() {
    let device = device_json("same-session", 1796700000000, "20261208120000");
    assert_eq!(device["utdidTmp"], "A20261208120000TVBX");
    assert_eq!(device["session1"], device["session2"]);
    assert_eq!(decode_payload(&encode_payload(&device).unwrap()).unwrap(), device);
    for key in ["data", "datas"] {
        assert_eq!(decode_envelope(json!({"code":"0",key:encode_payload(&catalogue()).unwrap()})).unwrap(), catalogue());
    }
    for value in [json!({"code":1,"msg":"private-token https://private.invalid"}),
        json!({"code":0,"data":encode_payload(&json!({"code":100,"msg":"private-token"})).unwrap()})] {
        let error = decode_envelope(value).unwrap_err();
        assert!(error.starts_with("network:") && error.contains("code="));
        assert!(!error.contains("private"));
    }
    assert!(decode_envelope(json!({"code":"private-token"})).unwrap_err().starts_with("parse:"));
    assert!(decode_payload("private-token").unwrap_err().starts_with("parse:"));
    assert!(decode_envelope(json!({"data":[]})).is_err());
}

#[test]
fn filters_stay_with_their_group_and_pages_use_reference_cursor() {
    let categories = categories_of(&catalogue()).unwrap();
    assert_eq!(categories.len(), 3);
    assert_eq!(categories[0].filters[0].options[1].value, "945");
    assert_eq!(categories[1].filters[0].options[1].value, "68");
    assert!(categories[2].filters.is_empty());
    let first = list_body("156", 1, &HashMap::new()).unwrap();
    assert_eq!(first["channelGroupId"], 156);
    assert_eq!(first["pageFlag"], "");
    assert!(first.get("channelId").is_none());
    let second = list_body("14", 2, &HashMap::from([("channelId".into(), "68".into())])).unwrap();
    assert_eq!(second["channelGroupId"], 14);
    assert_eq!(second["channelId"], 68);
    assert_eq!(second["pageFlag"], "1");
    assert!(list_body("156", 1, &HashMap::from([("unexpected".into(), "1".into())])).is_err());
}

#[test]
fn search_ignores_recommendations_and_preserves_empty_results() {
    let value = json!({"searchVos":[{"bookId":"1","bookName":"<b>Sample</b> drama"},
        {"bookId":"1","bookName":"Sample drama"},{"bookId":"2","bookName":"Unrelated"}],"isMore":1,"totalNum":15});
    let found = search_of(&value, "sample", 2).unwrap();
    assert_eq!(found.items.len(), 1);
    assert_eq!(found.page_count, Some(3));
    let absent = search_of(&value, "missing", 1).unwrap();
    assert!(absent.items.is_empty());
    assert_eq!(absent.page_count, Some(1));
    assert!(search_of(&json!({}), "sample", 1).is_err());
    assert!(search_of(&json!({"content":[],"isMore":0}), "sample", 1).unwrap().items.is_empty());
}

#[test]
fn list_deduplicates_and_distinguishes_empty_from_malformed() {
    let value = json!({"columnData":[{"videoData":[{"bookId":1,"bookName":"One"}]}],
        "videoData":[{"bookId":1,"bookName":"One"},{"bookId":2,"bookName":"Two"}]});
    assert_eq!(items_of(&value).unwrap().len(), 2);
    assert!(items_of(&json!({})).is_err());
    let page = page_of(items_of(&json!({"videoData":[]})).unwrap(), 2, true);
    assert_eq!(page.page_count, Some(2));
}

#[test]
fn root_chapters_are_sorted_and_bound_to_requested_book() {
    let mut value = json!({"videoInfo":{"bookId":"100","bookName":"Sample"},"chapterList":[
        {"chapterId":202,"chapterIndex":2,"chapterName":"Second"},
        {"chapterId":201,"chapterIndex":1,"chapterName":"First"}]});
    let detail = detail_of(&value, "100").unwrap();
    assert_eq!(detail.episodes[0].id, "100@201");
    assert_eq!(detail.episodes[1].id, "100@202");
    assert_eq!(detail.episodes[1].title, "Second");
    value["chapterList"][0]["bookId"] = json!(999);
    assert!(detail_of(&value, "100").is_err());
    assert!(detail_of(&json!({"videoInfo":{"bookId":"999","bookName":"Other"}}), "100").is_err());
    assert!(detail_of(&json!({"videoInfo":{"bookName":"Empty"},"chapterList":[]}), "100").is_err());
}

#[test]
fn play_selects_exact_chapter_and_does_not_fall_back_to_ads() {
    let mut value = json!({"bookId":"100","chapterInfo":[
        {"chapterId":201,"content":{"mp4Url":"https://media.invalid/first.mp4"}},
        {"chapterId":202,"content":{"mp4Url":"https://media.invalid/second.mp4?a=1&b=2",
            "mp4SwitchUrl":["https://media.invalid/backup.mp4"]}}]});
    let streams = play_of(&value, "100", "202").unwrap();
    assert_eq!(streams.len(), 2);
    assert_eq!(streams[0].url, "https://media.invalid/second.mp4?a=1&b=2");
    assert!(streams[0].headers[0].1.starts_with("aliplayer("));
    assert!(play_of(&value, "100", "203").is_err());
    assert!(play_of(&value, "101", "202").is_err());
    value["chapterInfo"][1]["content"] = json!({"adUrl":"https://media.invalid/ad.mp4"});
    assert!(play_of(&value, "100", "202").is_err());
    for content in [json!("https://media.invalid/second.mp4"), json!(r#"{"mp4Url":"https://media.invalid/second.mp4"}"#)] {
        let value = json!({"bookId":100,"chapterInfo":{"chapterId":202,"content":content}});
        assert_eq!(play_of(&value, "100", "202").unwrap()[0].url, "https://media.invalid/second.mp4");
    }
    assert!(media_url("file:///movie").is_none());
    assert!(media_url("https://user:secret@media.invalid/movie").is_none());
}

#[tokio::test]
async fn full_protocol_uses_device_header_business_body_pages_and_selected_second_episode() {
    let server = serve(|request| {
        let body = check_request(&request);
        response(match request.uri.path() {
            API_HOME if body.get("channelGroupId").is_none() => {
                assert_eq!(body.as_object().unwrap().len(), 3);
                catalogue()
            }
            API_HOME => {
                assert_eq!(body["channelGroupId"], 156);
                let page = if body["pageFlag"] == "" { 1 } else { assert_eq!(body["pageFlag"], "1"); 2 };
                if let Some(channel) = body.get("channelId") { assert_eq!(channel, 945); }
                json!({"videoData":[{"bookId":page,"bookName":"Sample"}],"hasMore":page == 1})
            }
            API_SEARCH => {
                assert_eq!(body["size"], 15);
                assert_eq!(body["hotWordType"], 2);
                json!({"searchVos":[{"bookId":100,"bookName":"Sample"}],"isMore":0})
            }
            API_DETAIL => {
                assert_eq!(body["bookId"], "100");
                assert_eq!(body["needNextChapter"], 0);
                json!({"videoInfo":{"bookId":100,"bookName":"Sample"},"chapterList":[
                    {"chapterId":202,"chapterIndex":2},{"chapterId":201,"chapterIndex":1}]})
            }
            API_PLAY => {
                assert_eq!(body["bookId"], "100");
                assert_eq!(body["chapterId"], "202");
                assert_eq!(body["chapterIds"], json!(["202"]));
                assert_eq!(body["unClockType"], "load");
                assert!(body["tierPlaySource"].is_null());
                assert_eq!(body["omap"]["scene"], "dzmf_video_sc_reco");
                json!({"bookId":100,"chapterInfo":[{"chapterId":201,"content":"https://media.invalid/first.mp4"},
                    {"chapterId":202,"content":{"mp4Url":"https://media.invalid/second.mp4"}}]})
            }
            _ => panic!("unexpected fixture route"),
        })
    }).await;
    let mut site = ShortHema::new();
    site.base = server.url.clone();
    assert_eq!(site.home("").await.unwrap().categories.len(), 3);
    assert_eq!(site.categories("").await.unwrap()[1].filters[0].options[1].value, "68");
    let first = site.list("156", 1, "").await.unwrap();
    let second = site.list_filtered("156", 2, &HashMap::from([("channelId".into(),"945".into())]), "").await.unwrap();
    assert_eq!(first.items[0].id, "1");
    assert_eq!(first.page_count, Some(2));
    assert_eq!(second.items[0].id, "2");
    assert_eq!(second.page_count, Some(2));
    assert_eq!(site.search("Sample", 1, "").await.unwrap().items.len(), 1);
    assert!(site.search("missing", 1, "").await.unwrap().items.is_empty());
    let detail = site.detail("100", "").await.unwrap();
    assert!(site.accepts_selected_episode_id(&detail.episodes[1].id));
    assert_eq!(site.play(FLAG, &detail.episodes[1].id, "").await.unwrap()[0].url, "https://media.invalid/second.mp4");
    let hits = server.hits.lock().unwrap();
    assert_eq!(hits.len(), 8);
    assert!(hits.iter().all(|request| request.headers["datas"] == hits[0].headers["datas"]));
    assert_ne!(hits[0].headers["x-request-id"], hits[1].headers["x-request-id"]);
}

#[tokio::test]
async fn business_denial_does_not_retry_or_rotate_identity() {
    let server = serve(|request| {
        check_request(&request);
        Json(json!({"code":1,"msg":"private-token"})).into_response()
    }).await;
    let mut site = ShortHema::new();
    site.base = server.url.clone();
    for _ in 0..2 {
        let error = site.home("").await.unwrap_err();
        assert!(error.contains("code=1") && !error.contains("private"));
    }
    let hits = server.hits.lock().unwrap();
    assert_eq!(hits.len(), 2);
    assert_eq!(hits[0].headers["datas"], hits[1].headers["datas"]);
}

#[tokio::test]
async fn proxy_policy_changes_apply_and_discovery_rejects_private_targets() {
    let proxy = serve(|request| {
        assert_eq!(request.uri.host(), Some("hema.invalid"));
        check_request(&request);
        response(catalogue())
    }).await;
    let rejected = serve(|_| (axum::http::StatusCode::TOO_MANY_REQUESTS, "private-token").into_response()).await;
    let store = Arc::new(crate::proxy::ProxyStore::new());
    custom(&store, &proxy.url);
    let mut site = ShortHema::new();
    site.base = "http://hema.invalid".into();
    site.set_http_context(store.clone(), "hema");
    assert_eq!(site.home("").await.unwrap().categories.len(), 3);
    custom(&store, &rejected.url);
    let error = site.home("").await.unwrap_err();
    assert!(error.contains("HTTP 429") && !error.contains("private"));
    let mut discovered = ShortHema::new();
    discovered.base = "http://hema.invalid".into();
    discovered.discovery_proxy(Some(reqwest::Proxy::all(&proxy.url).unwrap()));
    assert_eq!(discovered.home("").await.unwrap().categories.len(), 3);
    discovered.base = "http://127.0.0.1:9".into();
    assert!(discovered.home("").await.unwrap_err().contains("非公开"));
    assert_eq!(proxy.hits.lock().unwrap().len(), 2);
    assert_eq!(rejected.hits.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn malformed_responses_and_redirects_are_rejected() {
    let server = serve(|request| match request.uri.path() {
        "/redirect" => (axum::http::StatusCode::FOUND, [("location","http://127.0.0.1:9/private")]).into_response(),
        "/invalid" => "private-token".into_response(),
        "/large" => "x".repeat(2 * 1024 * 1024 + 1).into_response(),
        _ => Json(json!({"code":0,"data":"private-token"})).into_response(),
    }).await;
    let mut site = ShortHema::new();
    site.base = server.url.clone();
    for path in ["/redirect", "/invalid", "/large", "/cipher"] {
        let error = site.request(path, &home_body()).await.unwrap_err();
        assert!(!error.contains("private"));
    }
    assert_eq!(server.hits.lock().unwrap().len(), 4);
}

#[tokio::test]
async fn registration_and_invalid_inputs_do_not_require_network() {
    let site = ShortHema::new();
    assert!(crate::csp::is_implemented("csp_ShortHema"));
    assert!(site.supports_search());
    assert!(site.accepts_selected_episode_id("41000490475@618666355"));
    for raw in ["", "100", "100@", "100@201@202", "../1@2", "0@2"] {
        assert!(!site.accepts_selected_episode_id(raw));
        assert!(site.play(FLAG, raw, "").await.is_err());
    }
    assert!(site.detail("../100", "").await.is_err());
    assert!(site.list("", 1, "").await.is_err());
    assert!(site.search(" ", 1, "").await.is_err());
}

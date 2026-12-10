use super::*;
use crate::csp::http_context::test_support;
use axum::{http::StatusCode, response::IntoResponse};
use serde_json::json;

const SERIES: &str = "7713902133153631257";
const OTHER: &str = "7697516930667646014";
const VID: &str = "v1_y4tLLIEIQ85Ur4XntKWhABcdwyU";
const SECOND: &str = "v1_123456789012345678901234567";

fn html(route: &str, page: Value, tags: &str) -> String {
    let payload = json!({ "loaderData": { (route): page } });
    format!(r#"<script data-script-src="modern-inline">_ROUTER_DATA = {payload};function boot(){{}}</script>{tags}"#)
}

fn catalogue_page(page: u32, id: &str) -> String {
    html("category_$", json!({
        "isSuccess":true, "categoryRoute":{"contentType":"real-drama"},
        "pagination":{"total":800,"pageNum":page,"pageSize":24,"totalPages":34},
        "recommendList":[{"series_id":id,"series_name":"短剧样本","series_cover":"/cover.jpg"}]
    }), "")
}

fn player_page(series: &str, vid: &str, tags: &str) -> String {
    html("player_(series_id)/page", json!({
        "isSuccess":true, "series_id":series, "vid":vid, "protectedPlayback":true,
        "publicVideoSeo":{"available":true,"seriesId":series,"itemId":vid,"durationSeconds":190.08}
    }), tags)
}

fn video(vid: &str) -> String {
    format!(r#"<video src="/video/public/{vid}/360p.mp4" aria-label="第1集"></video>"#)
}

fn suggestion_row(series: &str, title: &str) -> Value {
    json!({ "word_type":"short_play_name", "name":title, "keyword":series,
        "video_data":{"series_id":series,"series_cover":"/cover.jpg"} })
}

#[test]
fn configuration_requires_only_a_root_http_origin() {
    for ext in ["", "null", "{}", SITE, r#"{"site":"https://example.test"}"#] {
        assert!(site(ext).is_ok(), "{ext}");
    }
    for ext in ["https://user@example.test", "https://example.test/path", "https://example.test/?foo=x",
        "https://example.test/#fragment", r#"{"url":123}"#, r#"{"site":"https://example.test","url":"https://example.test"}"#] {
        assert!(site(ext).is_err(), "{ext}");
    }
}

#[test]
fn catalogue_checks_route_response_page_and_demo_flag() {
    let base = site("").unwrap();
    let first = catalogue_page(1, SERIES);
    let second = catalogue_page(2, OTHER);
    assert_eq!(catalogue(&first, &base, 1).unwrap().page_count, Some(34));
    assert_eq!(catalogue(&second, &base, 2).unwrap().items[0].id, OTHER);
    assert!(catalogue(&first, &base, 2).is_err());
    assert!(catalogue(&first.replace("real-drama", "comic"), &base, 1).is_err());
    assert!(catalogue(&first.replace("\"isSuccess\":true", "\"isSuccess\":true,\"isMsiteDemoMode\":true"), &base, 1).is_err());
    assert!(route("<script>_ROUTER_DATA = {\"loaderData\":[]};</script>", "category_$").is_err());
}

#[test]
fn suggestions_match_title_and_series_without_accepting_demo_or_unrelated_rows() {
    let base = site("").unwrap();
    let valid = suggestion_row(SERIES, "伪人降临！我是全场唯一预言家第七季");
    let mut wrong = suggestion_row(OTHER, "伪人降临");
    wrong["keyword"] = json!(SERIES);
    let mut actor = suggestion_row(OTHER, "伪人降临");
    actor["word_type"] = json!("actor");
    let mut mock = suggestion_row(OTHER, "伪人降临");
    mock["previewMock"] = json!(true);
    let body = json!({ "suggestionList": [valid, valid, wrong, actor, mock, suggestion_row(OTHER, "完全无关")] }).to_string();
    let items = suggestions(&body, &base, "伪人降临").unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!(items[0].id, SERIES);
    assert!(suggestions(&body, &base, "没有命中").unwrap().is_empty());
    assert!(suggestions(r#"{"previewMock":true,"suggestionList":[]}"#, &base, "短剧").is_err());
    assert!(suggestions("<html>", &base, "短剧").is_err());
}

#[test]
fn preview_requires_the_same_episode_and_an_actual_public_video_tag() {
    let base = site("").unwrap();
    let tag = video(VID);
    let page = player_page(SERIES, VID, &tag);
    assert_eq!(public_preview(&page, &base, SERIES, VID).unwrap().unwrap().path(),
        format!("/video/public/{VID}/360p.mp4"));
    assert!(public_preview(&page, &base, SERIES, SECOND).is_err());
    assert!(public_preview(&page, &base, OTHER, VID).is_err());
    for invalid in [tag.replace("/video/", "https://other.invalid/video/"), video(SECOND),
        format!("{tag}{}", video(SECOND)), tag.replace(".mp4", ".mp4?token=x"),
        tag.replace("src=\"/video", "src=\"javascript:/video")] {
        assert!(public_preview(&player_page(SERIES, VID, &invalid), &base, SERIES, VID).is_err());
    }
    for absent in [format!("<!--{tag}-->"), format!("<script>const html = '{tag}';</script>"),
        format!("<template>{tag}</template>"), format!("<div title='{tag}'></div>"),
        tag.replace("src=", "data-src=")] {
        assert!(public_preview(&player_page(SERIES, VID, &absent), &base, SERIES, VID).unwrap().is_none());
    }
    assert!(public_preview(&page.replace("\"available\":true", "\"available\":false"),
        &base, SERIES, VID).unwrap().is_none());
}

#[tokio::test]
async fn requests_are_bounded_and_an_explicit_selection_is_fetched_fresh() {
    let fixture = test_support::serve(|request| match (request.uri.path(), request.uri.query()) {
        (CATEGORY_PATH, None) => catalogue_page(1, SERIES).into_response(),
        (CATEGORY_PATH, Some("page=1")) => (StatusCode::MOVED_PERMANENTLY, [("Location", CATEGORY_PATH)]).into_response(),
        (CATEGORY_PATH, Some("page=2")) => catalogue_page(2, OTHER).into_response(),
        (CATEGORY_PATH, Some("page=3")) => "x".repeat(MAX_HTML + 1).into_response(),
        ("/api/search/suggestion", Some("query=denied")) => StatusCode::FORBIDDEN.into_response(),
        ("/api/search/suggestion", Some("query=limited")) => StatusCode::TOO_MANY_REQUESTS.into_response(),
        ("/api/search/suggestion", Some("query=Show+%26+Tell")) => json!({
            "suggestionList":[suggestion_row(SERIES, "Show & Tell")]
        }).to_string().into_response(),
        ("/detail", Some(query)) if query == format!("series_id={SERIES}") => {
            html("detail_page", json!({"isSuccess":true,"seriesDetail":{
                "series_id":SERIES,"series_name":"短剧样本","series_cover":"/cover.jpg",
                "series_intro":"官网简介","episode_cnt":180,"vid_list":[VID,SECOND]
            }}), "").into_response()
        }
        (path, None) if path == format!("/player/{SERIES}") => player_page(SERIES, VID, &video(VID)).into_response(),
        _ => StatusCode::NOT_FOUND.into_response(),
    }).await;
    let engine = Guoguo::new();
    let ext = fixture.url.as_str();
    assert_eq!(engine.home(ext).await.unwrap().items[0].id, SERIES);
    assert_eq!(engine.list(CATEGORY, 2, ext).await.unwrap().items[0].id, OTHER);
    assert!(engine.list(CATEGORY, 3, ext).await.unwrap_err().contains("大小上限"));
    for (term, code) in [("denied", "403"), ("limited", "429")] {
        assert!(engine.search(term, 1, ext).await.unwrap_err().contains(code));
    }
    assert_eq!(engine.search(" Show & Tell ", 1, ext).await.unwrap().items[0].id, SERIES);
    assert!(engine.search("Show & Tell", 2, ext).await.unwrap().items.is_empty());
    assert!(engine.search("   ", 1, ext).await.unwrap().items.is_empty());
    let detail = engine.detail(SERIES, ext).await.unwrap();
    assert!(detail.description.unwrap().contains("180"));
    assert_eq!(detail.episodes.len(), 1);
    let episode = &detail.episodes[0];
    assert!(episode.title.contains(FLAG));
    assert!(engine.accepts_selected_episode_id(&episode.id));
    let play = engine.play(&episode.flag, &episode.id, ext).await.unwrap();
    assert_eq!(play[0].url, format!("{ext}/video/public/{VID}/360p.mp4"));
    assert_eq!(play[0].label.as_deref(), Some(FLAG));
    assert!(engine.play(FLAG, &format!("guoguo-preview:{SERIES}:{SECOND}"), ext).await.is_err());
    let hits = fixture.hits.lock().unwrap();
    assert_eq!(hits.iter().filter(|r| r.uri.path() == "/api/search/suggestion").count(), 3);
    assert_eq!(hits.iter().filter(|r| r.uri.path().starts_with("/player/")).count(), 3);
    assert!(!hits.iter().any(|r| r.uri.path().starts_with("/video/")));
}

#[tokio::test]
async fn proxy_changes_apply_on_the_next_request_and_do_not_follow_redirects() {
    let first = test_support::serve(|_| catalogue_page(1, SERIES).into_response()).await;
    let second = test_support::serve(|_| (StatusCode::FOUND, [("Location", "http://localhost:1/")]).into_response()).await;
    let store = Arc::new(crate::proxy::ProxyStore::new());
    let engine = Guoguo::new();
    engine.set_http_context(store.clone(), "candidate");
    test_support::custom(&store, &first.url);
    assert!(engine.home("http://guoguo.invalid").await.is_ok());
    test_support::custom(&store, &second.url);
    assert!(engine.home("http://guoguo.invalid").await.unwrap_err().contains("HTTP 302"));
    assert_eq!(first.hits.lock().unwrap().len(), 1);
    assert_eq!(second.hits.lock().unwrap().len(), 1);
}

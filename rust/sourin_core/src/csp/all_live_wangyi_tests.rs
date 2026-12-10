use super::*;
use crate::csp::http_context::test_support::serve;
use axum::{http::StatusCode, response::IntoResponse};
use serde_json::json;
use std::sync::{Arc, atomic::{AtomicUsize, Ordering}};

fn page(live: Value) -> String {
    format!("<script>ignored()</script><script type='application/json' id='__NEXT_DATA__'>{}</script>",
        json!({"props":{"pageProps":{"roomInfoInitData":{"forbidden":false,"live":live}}}}))
}

fn live() -> Value {
    json!({"cuteid":5200,"title":"Live fixture","nickname":"Host","status":1,
        "cover":"https://media.invalid/cover.jpg",
        "sharefile":"https://media.invalid/live.m3u8?token=AbC%2B1&expires=23",
        "m3u8":"https://backup.invalid/5200.m3u8?key=CdE"})
}

#[test]
fn current_room_data_keeps_room_identity_metadata_and_signed_lines() {
    let result = parse_wangyi_detail(&page(live()), "5200").unwrap();
    assert_eq!(result.id, "wangyi@5200");
    assert_eq!(result.title, "Live fixture");
    assert_eq!(result.description.as_deref(), Some("Host"));
    assert_eq!(result.cover.as_deref(), Some("https://media.invalid/cover.jpg"));
    assert_eq!(result.episodes.len(), 2);
    assert_eq!(result.episodes[0].id, format!("wangyi@{}", live()["sharefile"].as_str().unwrap()));
}

#[test]
fn unavailable_and_mismatched_rooms_cannot_return_another_live_stream() {
    assert!(parse_wangyi_detail(&page(live()), "9999").unwrap_err().contains("不符"));
    let mut offline = live();
    offline["status"] = json!(0);
    assert!(parse_wangyi_detail(&page(offline), "5200").unwrap_err().contains("未开播"));
    assert!(parse_wangyi_detail(&page(Value::Null), "5200").unwrap_err().contains("未开播"));
    let forbidden = page(live()).replace("\"forbidden\":false", "\"forbidden\":true");
    assert!(parse_wangyi_detail(&forbidden, "5200").unwrap_err().contains("不可观看"));
    assert!(parse_wangyi_detail("<html>upstream challenge</html>", "5200").is_err());
    assert!(parse_wangyi_detail("<script id='__NEXT_DATA__'>{broken</script>", "5200").is_err());
}

#[test]
fn signed_urls_are_deduplicated_and_non_http_values_are_rejected() {
    let mut duplicate = live();
    duplicate["m3u8"] = duplicate["sharefile"].clone();
    assert_eq!(parse_wangyi_detail(&page(duplicate), "5200").unwrap().episodes.len(), 1);
    let mut invalid = live();
    invalid["sharefile"] = json!("javascript:example()");
    invalid["m3u8"] = json!("file:///private/sample");
    assert!(parse_wangyi_detail(&page(invalid), "5200").unwrap_err().contains("没有返回可播线路"));
}

#[tokio::test]
async fn selected_room_uses_official_embed_query_and_refreshes_on_retry() {
    let count = Arc::new(AtomicUsize::new(0));
    let observed = count.clone();
    let fixture = serve(move |request| {
        assert_eq!(request.uri.path(), "/5200/");
        assert_eq!(request.uri.query(), Some(WANGYI_EMBED_QUERY));
        assert_eq!(request.headers["referer"], format!("{WANGYI}/"));
        let mut data = live();
        let attempt = observed.fetch_add(1, Ordering::SeqCst);
        data["sharefile"] = json!(format!("https://media.invalid/live.m3u8?attempt={attempt}"));
        page(data).into_response()
    }).await;
    let mut site = AllLive::new();
    site.list_bases[2] = fixture.url.clone();
    let provider = super::super::provider::CspProvider::for_test("cc-fixture", Arc::new(site), "");
    use crate::provider::MediaProvider;
    let first = provider.live_stream("wangyi@5200").await.unwrap();
    let retry = provider.live_stream("wangyi@5200").await.unwrap();
    assert_eq!(first.len(), 2);
    assert_eq!(first[0].url, "https://media.invalid/live.m3u8?attempt=0");
    assert_eq!(retry[0].url, "https://media.invalid/live.m3u8?attempt=1");
    assert_eq!(first[0].label.as_deref(), Some("默认线路"));
    assert_eq!(first[1].label.as_deref(), Some("备用线路"));
    assert_eq!(count.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn catalogue_errors_keep_the_stage_without_addresses_or_upstream_body() {
    use crate::{csp::provider::CspProvider, model::ErrorKind, provider::{ListRequest, MediaProvider}};

    let fixture = serve(|request| {
        assert_eq!(request.uri.path(), "/cache.php");
        let echo = format!("echoed-response: {}", request.uri);
        match request.uri.query().unwrap_or_default().rsplit('=').next() {
            Some("1") => (StatusCode::SERVICE_UNAVAILABLE, echo).into_response(),
            Some("3") => json!({"echo": echo}).to_string().into_response(),
            _ => echo.into_response(),
        }
    }).await;
    let mut site = AllLive::new();
    site.list_bases[0] = fixture.url.clone();
    let provider = CspProvider::for_test("live-error-fixture", Arc::new(site), "");
    let list = |page| ListRequest { category_id: "hu\u{79}a".into(), page, filters: Default::default() };
    let unavailable = provider.list(list(1)).await.unwrap_err();
    assert_eq!(unavailable.kind, ErrorKind::Network);
    assert_eq!(unavailable.message, "HTTP 503：直播平台请求失败");
    let invalid = provider.list(list(2)).await.unwrap_err();
    assert_eq!(invalid.kind, ErrorKind::Parse);
    assert_eq!(invalid.message, "直播平台返回的内容不是 JSON");
    let invalid = provider.list(list(3)).await.unwrap_err();
    assert_eq!(invalid.kind, ErrorKind::Parse);
    assert_eq!(invalid.message, "虎牙列表响应里没有 data.datas");
}

#[tokio::test]
async fn failed_room_requests_keep_http_failure_and_invalid_ids_make_no_request() {
    let fixture = serve(|_| (StatusCode::SERVICE_UNAVAILABLE, "offline").into_response()).await;
    let mut site = AllLive::new();
    site.list_bases[2] = fixture.url.clone();
    assert!(site.detail("wangyi@5200", "").await.unwrap_err().contains("HTTP 503"));
    assert!(site.detail("wangyi@../other", "").await.unwrap_err().contains("房间号无效"));
    assert_eq!(fixture.hits.lock().unwrap().len(), 1);
}

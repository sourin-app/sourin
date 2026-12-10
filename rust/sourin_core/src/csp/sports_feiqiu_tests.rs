use super::*;
use crate::csp::http_context::test_support::{serve, Request};
use axum::{http::StatusCode, response::IntoResponse};

fn payload(request: &Request) -> Value {
    let encoded = request
        .uri
        .query()
        .map(str::as_bytes)
        .unwrap_or(&request.body);
    let query = Url::parse(&format!(
        "http://fixture.invalid/?{}",
        std::str::from_utf8(encoded).unwrap()
    ))
    .unwrap();
    let (_, cipher) = query.query_pairs().find(|entry| entry.0 == "data").unwrap();
    serde_json::from_str(&decrypt(&cipher).unwrap()).unwrap()
}

fn success(value: Value) -> String {
    json!({"code": 200, "data": value}).to_string()
}

#[tokio::test]
async fn catalog_rooms_and_post_bind_the_same_event() {
    let media = serve(|request| {
        assert_eq!(request.uri.path(), "/v230/play/url");
        assert_eq!(request.method.as_str(), "POST");
        assert!(request.uri.query().is_none());
        assert_eq!(
            request.headers["content-type"],
            "application/x-www-form-urlencoded"
        );
        assert_eq!(
            payload(&request),
            json!({
                "room_id": "42", "sport_id": "3", "match_id": "125", "code_id": "gqzm",
            })
        );
        success(json!({"play_url": "rtmp://media.invalid/live/fixture?key=fixture"}))
            .into_response()
    })
    .await;
    let playback_host = media.url.clone();
    let api = serve(move |request| {
        let device = request.headers["imei"].to_str().unwrap();
        let base: Value =
            serde_json::from_str(&decrypt(request.headers["base"].to_str().unwrap()).unwrap())
                .unwrap();
        assert_eq!(device.len(), 36);
        assert_eq!(base["imei"], device);
        assert_eq!(base["api-version"], "11");
        assert_eq!(request.headers["device"], "1");
        assert_eq!(request.headers["platform"], "fqzb");
        assert_eq!(request.method.as_str(), "GET");
        match request.uri.path() {
            "/v191/domain" => {
                assert!(request.uri.query().is_none());
                encrypt(&success(json!({"openim_zb_api_list": [playback_host]})))
                    .unwrap()
                    .into_response()
            }
            "/v220/schedule" => {
                let query = payload(&request);
                assert_eq!(query["tab"], "0");
                assert_eq!(query["hot"], "0");
                let mut groups = json!([]);
                if query["sport_id"] == "3" {
                    groups = json!([{"tab": "matching", "list": [{
                        "home_name": "Home", "away_name": "Away", "sport_id": 3, "match_id": 125,
                    }]}]);
                }
                success(json!({"list": groups})).into_response()
            }
            "/v171/matchs_live" => {
                assert_eq!(
                    payload(&request),
                    json!({
                        "match_id": "125", "sport_id": "3", "page": "0", "page_size": "18",
                    })
                );
                success(json!([{"chatroom_id": 42, "room_title": "Home vs Away"}])).into_response()
            }
            "/v131/room" => {
                let query = payload(&request);
                assert_eq!(query["sport_id"], "3");
                assert_eq!(query["match_id"], "125");
                success(json!({"chatroom_id": 42, "sport_id": 3, "match_id": 125})).into_response()
            }
            _ => StatusCode::NOT_FOUND.into_response(),
        }
    })
    .await;
    let source = super::super::route("csp_SportsFeiqiu").unwrap();
    assert!(source.is_live() && !source.supports_search() && source.discovery_proxy(None));
    assert_eq!(source.home(&api.url).await.unwrap().categories.len(), 4);
    assert!(source
        .list("2", 1, &api.url)
        .await
        .unwrap()
        .items
        .is_empty());
    let games = source.list("3", 1, &api.url).await.unwrap().items;
    assert_eq!(games[0].id, "125|||3");
    assert_eq!(games[0].subtitle.as_deref(), Some("直播中"));
    let detail = source.detail(&games[0].id, &api.url).await.unwrap();
    assert_eq!(detail.episodes[0].id, "42|||125|||3");
    assert_eq!(
        source
            .play("飞球", &detail.episodes[0].id, &api.url)
            .await
            .unwrap()
            .len(),
        1
    );
    assert!(source
        .play("飞球", "43|||125|||3", &api.url)
        .await
        .unwrap_err()
        .contains("其他房间"));
    assert!(source
        .play("飞球", "42|||125|||101|||1", &api.url)
        .await
        .is_err());
    assert_eq!(media.hits.lock().unwrap().len(), 1);
}

#[test]
fn responses_and_addresses_fail_closed_without_logging_input() {
    for raw in [
        "<html>SYNTHETIC_PRIVATE</html>",
        r#"{"code":401,"message":"SYNTHETIC_PRIVATE"}"#,
    ] {
        let failure = data(raw, "测试").unwrap_err();
        assert!(!failure.contains("SYNTHETIC_PRIVATE"));
    }
    assert!(schedule(&json!({"list": []})).unwrap().is_empty());
    assert!(schedule(&json!({"list": [{"list": [{}]}]})).is_err());
    assert!(ext_origin("null").unwrap().is_none());
    assert!(ext_origin(r#"{"host":"http://fixture.invalid"}"#)
        .unwrap()
        .is_some());
    assert!(ext_origin("http://fixture.invalid/private").is_err());
    assert!(is_media_url("rtmp://media.invalid:1935/live/fixture?x=1"));
    for raw in [
        "rtmps://media.invalid/live/key",
        "rtmp://media.invalid:0/live/key",
        "rtmp://user@media.invalid/live/key",
        "rtmp://media.invalid/",
        "rtmp://media.invalid/live%0afoo",
        "rtmp://media.invalid/live/key#fragment",
        "rtmp://media.invalid:65536/live/key",
    ] {
        assert!(!is_media_url(raw));
    }
}

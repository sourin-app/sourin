use super::super::http_context::test_support::serve;
use super::*;
use crate::provider::MediaProvider;
use axum::{http::StatusCode, response::IntoResponse, Json};
use serde_json::json;

fn config(url: &str) -> String {
    json!({"api":url,"search":url,"play":url}).to_string()
}

#[tokio::test]
async fn music_catalogue_search_pagination_and_selected_playback() {
    let fixture = serve(|request| {
        assert_eq!(request.headers["referer"], REFERER);
        let url = Url::parse(&format!("http://fixture.invalid{}", request.uri)).unwrap();
        let q: HashMap<_, _> = url.query_pairs().collect();
        let track = |rid: u64| json!({"rid":rid,"name":format!("Song {rid}"),"artist":"Artist",
            "pic":"https://images.invalid/cover.jpg", "duration":180,"online":1});
        let data = match request.uri.path() {
            "/api/pc/classify/playlist/getRcmPlayList" | "/api/pc/classify/playlist/getTagPlayList" => {
                if request.uri.path().ends_with("getTagPlayList") { assert_eq!(q["id"], "1848"); assert_eq!(q["pn"], "2"); }
                json!({"data":[{"id":42,"name":"Playlist","img":"https://images.invalid/list.jpg"}],"total":61})
            }
            "/api/www/playlist/playListInfo" => {
                assert_eq!(q["pid"], "42");
                let songs = if q["pn"] == "1" { vec![track(11),track(12)] } else { vec![track(13)] };
                json!({"name":"Playlist", "total":101, "musicList":songs, "img":"https://images.invalid/list.jpg"})
            }
            "/r.s" => {
                assert_eq!(q["all"], "Song & +");
                assert_eq!(q["pn"], "1");
                return Json(json!({"TOTAL":"31","abslist":[{"MUSICRID":"MUSIC_13","SONGNAME":"Song 13",
                    "ARTIST":"Artist","web_albumpic_short":"120/a.jpg"}]})).into_response();
            }
            "/api/www/music/musicInfo" => {
                assert_eq!(q["mid"], "13"); track(13)
            }
            "/mobi.s" => {
                assert_eq!(q["rid"], "13"); assert_eq!(q["bitrate"], "128");
                json!({"rid":13,"duration":30,"url":"https://media.invalid/song.mp3?sig=a%2Bb&part=2"})
            }
            _ => panic!("unexpected request: {}", request.uri),
        };
        Json(json!({"code":200,"data":data})).into_response()
    }).await;
    let site = KuwoMusic::new(false);
    let ext = config(&fixture.url);
    let home = site.home(&ext).await.unwrap();
    assert_eq!(home.categories.len(), 7);
    assert_eq!(home.items[0].id, "42");
    let categories = site.categories(&ext).await.unwrap();
    assert!(categories[1].filters[0]
        .options
        .iter()
        .any(|v| v.value == "1848"));
    let filters = HashMap::from([("type".into(), "1848".into())]);
    let listed = site.list_filtered("2189", 2, &filters, &ext).await.unwrap();
    assert_eq!(listed.page_count, Some(3));
    let detail = site.detail("42", &ext).await.unwrap();
    assert_eq!(
        detail
            .episodes
            .iter()
            .map(|e| e.id.as_str())
            .collect::<Vec<_>>(),
        ["kwmusic|11", "kwmusic|12", "kwmusic|13"]
    );
    let found = site.search("Song & +", 2, &ext).await.unwrap();
    assert_eq!(found.items[0].id, "song:13");
    assert_eq!(found.page_count, Some(2));
    assert!(found.items[0]
        .cover
        .as_ref()
        .unwrap()
        .ends_with("/120/a.jpg"));
    let song = site.detail(&found.items[0].id, &ext).await.unwrap();
    assert_eq!(song.episodes[0].id, "kwmusic|13");
    let provider = super::super::provider::CspProvider::new(
        "music",
        "Music",
        "csp_TingHai",
        &ext,
        vec![],
        true,
        true,
    )
    .unwrap();
    let before = fixture.hits.lock().unwrap().len();
    let plays = provider
        .resolve(
            &crate::model::MediaId::new("music", "42"),
            &crate::model::PlayRequest {
                episode_id: Some(detail.episodes[2].id.clone()),
                flag: Some("酷我音乐".into()),
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(
        plays[0].url,
        "https://media.invalid/song.mp3?sig=a%2Bb&part=2"
    );
    assert_eq!(plays[0].label.as_deref(), Some("酷我试听"));
    assert_eq!(plays[0].kind, crate::model::StreamKind::AudioOnly);
    assert_eq!(
        fixture.hits.lock().unwrap().len() - before,
        2,
        "selected song must not reopen the playlist"
    );
    let before = fixture.hits.lock().unwrap().len();
    assert!(site.list_filtered("37", 1, &filters, &ext).await.is_err());
    assert!(site.detail("42&pn=2", &ext).await.is_err());
    assert!(site
        .play("", "http://unrelated.invalid/a.mp3", &ext)
        .await
        .is_err());
    assert_eq!(fixture.hits.lock().unwrap().len(), before);
}

#[tokio::test]
async fn both_music_entries_preserve_audio_kind_and_signed_url() {
    let fixture = serve(|request| {
        let data = match request.uri.path() {
            "/api/www/music/musicInfo" => json!({"rid":13,"name":"Song","online":1}),
            "/mobi.s" => json!({"rid":13,"url":"https://media.invalid/song.mp3?sig=a%2Bb&part=2"}),
            _ => panic!("selected playback must not reload the catalogue"),
        };
        Json(json!({"code":200,"data":data})).into_response()
    }).await;
    for api in ["csp_TingHai", "csp_Kuwo"] {
        let provider = super::super::provider::CspProvider::new(
            "music", "Music", api, &config(&fixture.url), vec![], true, true,
        ).unwrap();
        let plays = provider.resolve(
            &crate::model::MediaId::new("music", "42"),
            &crate::model::PlayRequest {
                episode_id: Some("kwmusic|13".into()),
                ..Default::default()
            },
        ).await.unwrap();
        assert_eq!(plays[0].kind, crate::model::StreamKind::AudioOnly, "{api}");
        assert_eq!(plays[0].url, "https://media.invalid/song.mp3?sig=a%2Bb&part=2");
        assert!(plays[0].headers.iter().any(|(key, value)| key == "Referer" && value == REFERER));
    }
    assert!(!crate::csp::route("csp_App99").unwrap().is_audio_only(),
            "ordinary video adapters must retain their disguised-MP4 behavior");
}

#[tokio::test]
async fn music_artist_entry_and_search_keep_artist_identity() {
    let fixture = serve(|request| {
        let url = Url::parse(&format!("http://fixture.invalid{}", request.uri)).unwrap();
        let q: HashMap<_, _> = url.query_pairs().collect();
        let data = match request.uri.path() {
            "/api/www/artist/artistInfo" => {
                assert_eq!(q["category"], "1");
                json!({"total":"31","artistList":[{"id":99,"name":"Artist","pic300":"https://image.invalid/artist.jpg"}]})
            }
            "/api/www/artist/artist" => {
                assert_eq!(q["artistid"], "99"); json!({"name":"Artist","info":"<p>Bio</p>"})
            }
            "/api/www/artist/artistMusic" => {
                assert_eq!(q["artistid"], "99");
                json!({"total":31,"list":[{"rid":if q["pn"] == "1" {11} else {12},"name":"Song"}]})
            }
            "/r.s" => {
                assert_eq!(q["ft"], "artist"); assert_eq!(q["pn"], "0");
                return Json(json!({"TOTAL":"1","BASEPICPATH":"https://image.invalid/heads/",
                    "abslist":[{"ARTISTID":"99","ARTIST":"Artist","PICPATH":"120/artist.jpg"}]})).into_response();
            }
            _ => panic!("unexpected request"),
        };
        Json(json!({"code":200,"data":data})).into_response()
    }).await;
    let site = KuwoMusic::new(true);
    let ext = config(&fixture.url);
    let home = site.home(&ext).await.unwrap();
    assert_eq!(home.categories.len(), 10);
    let found = site.search("Artist", 1, &ext).await.unwrap();
    assert_eq!(found.items[0].id, home.items[0].id);
    assert_eq!(
        found.items[0].cover.as_deref(),
        Some("https://image.invalid/heads/120/artist.jpg")
    );
    let detail = site.detail(&found.items[0].id, &ext).await.unwrap();
    assert_eq!(detail.title, "Artist");
    assert_eq!(
        detail.description.as_deref(),
        Some("Bio\n已加载前 2 首曲目")
    );
    assert_eq!(detail.episodes.len(), 2);
}

#[tokio::test]
async fn music_failures_keep_stage_and_never_echo_response_body() {
    let fixture = serve(|request| {
        let query = request.uri.query().unwrap_or("");
        if request.uri.path() == "/mobi.s" { panic!("blocked song must not request a stream"); }
        if request.uri.path() == "/api/www/music/musicInfo" {
            return Json(json!({"code":200,"data":{"rid":1,"online":1,"name":"Locked","payInfo":{"cannotOnlinePlay":"1"}}})).into_response();
        }
        if query.contains("pn=2") { return (StatusCode::TOO_MANY_REQUESTS, "private-signed-data").into_response(); }
        "<html>private-signed-data</html>".into_response()
    }).await;
    let ext = config(&fixture.url);
    let site = KuwoMusic::new(true);
    let malformed = site.list("1", 1, &ext).await.unwrap_err();
    assert_eq!(malformed, "parse: 酷我响应不是有效 JSON");
    assert_eq!(
        site.list("1", 2, &ext).await.unwrap_err(),
        "network: 酷我返回 HTTP 429"
    );
    let provider = super::super::provider::CspProvider::new(
        "music",
        "Music",
        "csp_Kuwo",
        &ext,
        vec![],
        true,
        true,
    )
    .unwrap();
    let error = provider
        .resolve(
            &crate::model::MediaId::new("music", "99"),
            &crate::model::PlayRequest {
                episode_id: Some("kwmusic|1".into()),
                ..Default::default()
            },
        )
        .await
        .unwrap_err();
    assert_eq!(error.kind, crate::model::ErrorKind::Unauthorized);
    assert_eq!(error.message, "酷我当前不允许播放这首曲目");
    let count = fixture.hits.lock().unwrap().len();
    site.discovery_proxy(Some(reqwest::Proxy::all(&fixture.url).unwrap()));
    assert!(site.home(&ext).await.unwrap_err().contains("非公开地址"));
    assert_eq!(count, fixture.hits.lock().unwrap().len());
}

#[tokio::test]
async fn music_detail_rejects_repeated_pages_and_reports_later_page_failure() {
    for repeat in [true, false] {
        let fixture = serve(move |request| {
            if request.uri.query().unwrap_or("").contains("pn=2") && !repeat {
                return (StatusCode::SERVICE_UNAVAILABLE, "private-upstream-body").into_response();
            }
            Json(json!({"code":200,"data":{"name":"Playlist","total":101,
                "musicList":[{"rid":11,"name":"Song"}]}}))
            .into_response()
        })
        .await;
        let error = KuwoMusic::new(false)
            .detail("42", &config(&fixture.url))
            .await
            .unwrap_err();
        assert_eq!(
            error,
            if repeat {
                "parse: 酷我分页没有返回新曲目"
            } else {
                "network: 酷我返回 HTTP 503"
            }
        );
        assert_eq!(fixture.hits.lock().unwrap().len(), 2);
    }
}

#[tokio::test]
async fn music_play_rejects_other_track_nonmedia_and_encrypted_urls() {
    for data in [
        json!({"rid":2,"url":"https://media.invalid/a.mp3"}),
        json!({"url":"https://media.invalid/player.html"}),
        json!({"url":"https://media.invalid/a.mgg"}),
        json!({"url":"file:///a.mp3"}),
        json!({"url":""}),
    ] {
        let fixture = serve(move |r| {
            Json(json!({"code":200,"data":if r.uri.path() == "/mobi.s" {
            data.clone()
        } else {json!({"rid":1,"online":1,"name":"Song"})}}))
            .into_response()
        })
        .await;
        assert!(KuwoMusic::new(false)
            .play("", "kwmusic|1", &config(&fixture.url))
            .await
            .is_err());
    }
}

#[test]
fn music_reference_aliases_are_exact_and_preserve_subscription_fields() {
    let configs = [
        (
            "https://wget.la/raw.githubusercontent.com/tushen6/Tomorrow/master/py/kuwo.py",
            "csp_Kuwo",
        ),
        (
            "https://wget.la/raw.githubusercontent.com/tushen6/Tomorrow/master/JS/tinghai.js",
            "csp_TingHai",
        ),
        (
            "https://raw.githubusercontent.com/tushen6/Tomorrow/refs/heads/master/JS/tinghai.js",
            "csp_TingHai",
        ),
    ];
    for (api, native) in configs {
        let config = json!({"sites":[{"key":"music-key","name":"Reference music", "type":3,"api":api,"searchable":0,"ext":{}}]});
        let (jobs, skipped, _) =
            crate::tvbox::collect_sites(&config, "https://config.invalid/tv.json");
        assert!(skipped.is_empty());
        assert_eq!(jobs.len(), 1);
        assert_eq!(jobs[0].api, native);
        assert_eq!(jobs[0].key, "music-key");
        assert_eq!(jobs[0].name, "Reference music");
        assert_eq!(jobs[0].searchable, Some(0));
        assert_eq!(jobs[0].ext, "{}");
        assert!(crate::csp::route(native).is_some());
    }
    for api in [
        "https://other.invalid/tinghai.js",
        "https://wget.la/raw.githubusercontent.com/other/repo/master/JS/tinghai.js",
        "https://raw.githubusercontent.com/tushen6/Tomorrow/master/JS/tinghai.js?x=1",
        "https://wget.la/raw.githubusercontent.com/tushen6/Tomorrow/master/JS/tinghai.js/extra",
    ] {
        assert!(super::super::reference_script::native_api(api).is_none());
    }
    assert!(Config::parse(r#"{"api":"https://user:secret@music.invalid"}"#).is_err());
    assert!(Config::parse(r#"{"api":"https://music.invalid/path"}"#).is_err());
}

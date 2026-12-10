use super::super::http_context::test_support::serve;
use super::*;
use crate::provider::MediaProvider;
use aes::cipher::BlockEncryptMut;
use axum::{http::StatusCode, response::IntoResponse, Json};
use serde_json::json;

const BOOK: &str = "00000000-0000-0000-0000-000000000001";
const FIRST: &str = "11111111-1111-1111-1111-111111111111";
const SECOND: &str = "22222222-2222-2222-2222-222222222222";
const CREATED: &str = "2026-10-28T01:02:03.123";

pub(crate) fn catalogue() -> String {
    format!(
        r#"<div class="col-md-6 col-xs-12 section-box-list-item"><a href="/book/detail/{BOOK}/0"><img src="/cover.jpg"></a>
        <div class="box-list-item-text-title"><a href="/book/detail/{BOOK}/0">Book &amp; One</a></div></div>共 21 条"#
    )
}

#[test]
fn yuetingba_current_episode_links_skip_icon_only_duplicates() {
    let html = format!(
        r#"<div id="item_{SECOND}" class="ting-list-content-item">
        <a href="/book/ting/{SECOND}"><i class="bi-play-circle"></i></a>
        <a title="第一卷-01" href="/book/ting/{SECOND}">第一卷-01</a></div>"#
    );
    let parsed = episodes(&html);
    assert_eq!(parsed.len(), 1);
    assert_eq!(parsed[0].id, SECOND);
    assert_eq!(parsed[0].title, "第一卷-01");
}

#[test]
fn yuetingba_catalogue_uses_complete_card_class() {
    let html = format!(
        r#"<div class="section-box-list-item-shadow">
            <a href="/book/detail/{FIRST}/0">Not a book card</a></div>{}"#,
        catalogue()
    );
    let items = cards(&html, &Url::parse(BASE).unwrap());
    assert_eq!(items.len(), 1);
    assert_eq!(items[0].id, BOOK);
}

fn episode(id: &str, title: &str) -> String {
    format!(r#"<a title="{title}" onclick="testFn('{id}')">{title}</a>"#)
}

fn encrypt(plain: &str, key: &[u8], iv: &[u8]) -> String {
    let mut buf = vec![0; (plain.len() / 16 + 1) * 16];
    buf[..plain.len()].copy_from_slice(plain.as_bytes());
    let encrypted = match key.len() {
        16 => cbc::Encryptor::<aes::Aes128>::new_from_slices(key, iv)
            .unwrap()
            .encrypt_padded_mut::<Pkcs7>(&mut buf, plain.len())
            .unwrap(),
        32 => cbc::Encryptor::<aes::Aes256>::new_from_slices(key, iv)
            .unwrap()
            .encrypt_padded_mut::<Pkcs7>(&mut buf, plain.len())
            .unwrap(),
        _ => panic!("unexpected key length"),
    };
    super::super::shared::b64_encode(encrypted)
}

fn player_fixture(servers: Value) -> (Value, String) {
    let (key, iv) = episode_keys(SECOND, CREATED).unwrap();
    let efi = encrypt("/old/第 2 集%2B.mp3", &key, &iv);
    let assl = encrypt(
        &servers.to_string(),
        &b64_decode(SERVER_KEY).unwrap(),
        &b64_decode(SERVER_IV).unwrap(),
    );
    (
        json!({"id":SECOND,"bookId":BOOK,"tingNo":201,"creationTime":CREATED,"efi":efi}),
        format!("var sk = 'test-salt'; var py = 'book'; var assl = 'test-salt{assl}';"),
    )
}

fn server(name: &str, books: Value) -> Value {
    json!({"AsType":"1","Type":"A","Ratio":1,"Name":name,"BookIds":books,
        "Scheme":"https","Value":"audio.invalid","Port":443})
}

#[tokio::test]
async fn yuetingba_catalogue_search_detail_and_selected_audio() {
    let (data, runtime) = player_fixture(json!([server("primary_p", json!(""))]));
    let fixture = serve(move |request| {
        let path = request.uri.path();
        if path == "/" || path.starts_with("/book/1/") {
            return catalogue().into_response();
        }
        if path == "/search" {
            let url = Url::parse(&format!("http://fixture.invalid{}", request.uri)).unwrap();
            let query: std::collections::HashMap<_, _> = url.query_pairs().collect();
            assert_eq!(query["name"], "Book & +");
            assert_eq!(query["pageIndex"], "2");
            return catalogue().into_response();
        }
        if path == format!("/book/detail/{BOOK}/0") {
            return format!(
                r#"<h1>Book &amp; One</h1><div class="books-detail-img"><img src="/cover.jpg"></div>
                <a href="/book/detail/{BOOK}/200">201-400</a>{}"#,
                episode(FIRST, "First")
            )
            .into_response();
        }
        if path == format!("/book/detail/{BOOK}/200") {
            return format!(
                "{}{}{}",
                episode(FIRST, "Duplicate"),
                episode(SECOND, "Second"),
                runtime
            )
            .into_response();
        }
        if path == format!("/api/app/docs-listen/{SECOND}/ting-with-efi") {
            return Json(data.clone()).into_response();
        }
        if path == format!("/api/app/docs-listen/{SECOND}/audio-url") {
            return StatusCode::NOT_FOUND.into_response();
        }
        panic!("unexpected route: {path}");
    })
    .await;
    let site = Yuetingba::new();
    let ext = json!({"url":fixture.url}).to_string();
    let home = site.home(&ext).await.unwrap();
    assert_eq!(home.categories.len(), 10);
    assert_eq!(home.items[0].title, "Book & One");
    assert!(home.items[0]
        .cover
        .as_ref()
        .unwrap()
        .ends_with("/cover.jpg"));
    assert_eq!(site.list("1", 2, &ext).await.unwrap().page_count, Some(3));
    assert_eq!(
        site.search("Book & +", 2, &ext).await.unwrap().items[0].id,
        BOOK
    );
    let detail = site.detail(BOOK, &ext).await.unwrap();
    assert_eq!(
        detail
            .episodes
            .iter()
            .map(|e| e.id.as_str())
            .collect::<Vec<_>>(),
        [FIRST, SECOND]
    );
    let provider = super::super::provider::CspProvider::new(
        "books",
        "Books",
        "csp_Yuetingba",
        &ext,
        vec![],
        true,
        true,
    )
    .unwrap();
    let before = fixture.hits.lock().unwrap().len();
    let streams = provider
        .resolve(
            &crate::model::MediaId::new("books", BOOK),
            &crate::model::PlayRequest {
                episode_id: Some(detail.episodes[1].id.clone()),
                flag: Some(FLAG.into()),
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(
        fixture.hits.lock().unwrap().len() - before,
        3,
        "when the current endpoint is absent, selected play requests only the legacy API and its runtime page"
    );
    assert_eq!(streams[0].kind, crate::model::StreamKind::AudioOnly);
    assert!(streams[0].url.contains("%2B.mp3?token="));
    let hit = fixture.hits.lock().unwrap().last().unwrap().clone();
    assert_eq!(
        hit.headers["referer"],
        format!("{}/", fixture.url.trim_end_matches('/'))
    );
}

#[tokio::test]
async fn yuetingba_current_audio_api_keeps_the_selected_id_and_query() {
    let fixture = serve(|request| {
        assert_eq!(
            request.uri.path(),
            format!("/api/app/docs-listen/{SECOND}/audio-url")
        );
        "https://audio.invalid/Second.mp3?sig=a%2Bb%2F%3D&expires=123\r\n".into_response()
    })
    .await;
    let provider = super::super::provider::CspProvider::new(
        "books",
        "Books",
        "csp_Yuetingba",
        &fixture.url,
        vec![],
        true,
        true,
    )
    .unwrap();
    let streams = provider
        .resolve(
            &crate::model::MediaId::new("books", BOOK),
            &crate::model::PlayRequest {
                episode_id: Some(SECOND.into()),
                flag: Some(FLAG.into()),
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(fixture.hits.lock().unwrap().len(), 1);
    assert_eq!(streams[0].kind, crate::model::StreamKind::AudioOnly);
    assert_eq!(
        streams[0].url,
        "https://audio.invalid/Second.mp3?sig=a%2Bb%2F%3D&expires=123"
    );
    assert!(streams[0].headers.iter().any(|(name, value)| {
        name == "Referer" && value == &format!("{}/", fixture.url.trim_end_matches('/'))
    }));
}

#[tokio::test]
async fn yuetingba_current_audio_errors_dont_use_the_legacy_api() {
    for (status, body, expected) in [
        (
            StatusCode::TOO_MANY_REQUESTS,
            "secret",
            "network: 悦听吧返回 HTTP 429",
        ),
        (
            StatusCode::SERVICE_UNAVAILABLE,
            "secret",
            "network: 悦听吧返回 HTTP 503",
        ),
        (
            StatusCode::OK,
            "https://opaque@audio.invalid/episode.mp3",
            "parse: 悦听吧音频地址无效",
        ),
        (
            StatusCode::OK,
            "<html>secret</html>",
            "parse: 悦听吧音频地址无效",
        ),
    ] {
        let fixture = serve(move |_| (status, body).into_response()).await;
        let error = Yuetingba::new()
            .play(FLAG, SECOND, &fixture.url)
            .await
            .unwrap_err();
        assert_eq!(error, expected);
        assert_eq!(fixture.hits.lock().unwrap().len(), 1);
    }
}

#[test]
fn yuetingba_keys_follow_reference_time_and_id_order() {
    let (key, iv) = episode_keys(SECOND, CREATED).unwrap();
    assert_eq!(key, b"4248324:2324253452224248324:2324");
    assert_eq!(iv, b"222543524232:423");
    for (id, time) in [
        ("bad", CREATED),
        (SECOND, ""),
        (SECOND, "2026-invalid"),
        (SECOND, "2026-01-01Z"),
    ] {
        assert!(episode_keys(id, time).is_err());
    }
}

#[test]
fn yuetingba_server_assignment_preserves_unicode_and_signature() {
    let (data, html) = player_fixture(json!([
        server("general_p", json!("")),
        server("dedicated_b", json!(["000000000001"])),
        server("other_p", json!(["999999999999"]))
    ]));
    let plays = media_urls(&data, &html, SECOND, 1000).unwrap();
    assert_eq!(plays.len(), 1);
    let url = Url::parse(&plays[0].url).unwrap();
    assert_eq!(
        urlencoding::decode(url.path()).unwrap(),
        format!("/myfiles/host/listen/booksdir/book_{BOOK}/第 2 集+.mp3")
    );
    let query: std::collections::HashMap<_, _> = url.query_pairs().collect();
    assert_eq!(query["token"], md5_hex("第 2 集+.mp3|1000|test-salt"));
    assert_eq!(query["expire"], "1000");
    assert!(media_urls(&data, &html, FIRST, 1000)
        .unwrap_err()
        .contains("其他选集"));
    let (data, html) = player_fixture(json!([server("other_p", json!(["999999999999"]))]));
    assert!(media_urls(&data, &html, SECOND, 1000)
        .unwrap_err()
        .contains("没有可用"));
}

#[tokio::test]
async fn yuetingba_failure_never_becomes_empty_success() {
    let fixture =
        serve(|_| (StatusCode::SERVICE_UNAVAILABLE, "secret response body").into_response()).await;
    let error = Yuetingba::new().home(&fixture.url).await.unwrap_err();
    assert_eq!(error, "network: 悦听吧返回 HTTP 503");
    let base = Url::parse(BASE).unwrap();
    assert!(page_result("verification page", &base, 1).is_err());
    assert!(page_result("共 0 条", &base, 1).unwrap().items.is_empty());
    assert!(decrypt("AAAA", &[0; 16], &[0; 16]).is_err());
}

#[tokio::test]
async fn yuetingba_missing_later_page_is_not_partial_detail_success() {
    let fixture = serve(|request| {
        if request.uri.path().ends_with("/0") {
            format!(
                r#"<h1>Book</h1>{}<a href="/book/detail/{BOOK}/200">Next</a>"#,
                episode(FIRST, "First")
            )
            .into_response()
        } else {
            "verification".into_response()
        }
    })
    .await;
    assert!(Yuetingba::new()
        .detail(BOOK, &fixture.url)
        .await
        .unwrap_err()
        .contains("分页未返回内容"));
}

#[tokio::test]
async fn yuetingba_declared_episode_count_loads_pages_without_navigation_links() {
    let fixture = serve(|request| {
        if request.uri.path().ends_with("/0") {
            format!(
                r#"<h1>Book</h1><span>集 数：</span><span class="text-desc-content">201</span>{}"#,
                episode(FIRST, "First")
            )
            .into_response()
        } else {
            format!(r#"<div id="item_{SECOND}"><a>Second</a></div>"#).into_response()
        }
    })
    .await;
    let detail = Yuetingba::new().detail(BOOK, &fixture.url).await.unwrap();
    assert_eq!(detail.episodes.len(), 2);
    assert_eq!(detail.episodes[1].id, SECOND);
    assert!(fixture.hits.lock().unwrap()[1].uri.path().ends_with("/200"));
}

#[tokio::test]
async fn yuetingba_import_failure_keeps_source_and_recovers_after_restart() {
    use std::sync::atomic::{AtomicBool, Ordering};
    let down = Arc::new(AtomicBool::new(true));
    let status = down.clone();
    let fixture = serve(move |_| {
        if status.load(Ordering::SeqCst) {
            StatusCode::SERVICE_UNAVAILABLE.into_response()
        } else {
            catalogue().into_response()
        }
    })
    .await;
    let dir = super::super::http_context::test_support::scratch("yuetingba-import");
    let state = crate::state::AppState::bootstrap(dir.clone())
        .await
        .unwrap();
    let cfg = json!({"sites":[{"key":"yuetingba","name":"Original","type":3,
        "api":"https://gh-proxy.com/https://raw.githubusercontent.com/tushen6/James/main/py/悦听吧.py",
        "ext":{"url":fixture.url}}]}).to_string();
    let report = crate::tvbox::import_tvbox_config(&state, &cfg)
        .await
        .unwrap();
    assert_eq!(report["imported"].as_array().unwrap().len(), 1, "{report}");
    assert!(report["skipped"].as_array().unwrap().is_empty(), "{report}");
    assert!(report["imported"][0]["probeFailed"]
        .as_str()
        .unwrap()
        .contains("503"));
    let id = report["imported"][0]["id"].as_str().unwrap();
    down.store(false, Ordering::SeqCst);
    drop(state);
    let restored = crate::state::AppState::bootstrap(dir).await.unwrap();
    let provider = restored
        .registry
        .get(id)
        .expect("failed probe must remain retryable after restart");
    assert_eq!(provider.categories().await.unwrap().len(), 10);
}

#[test]
fn yuetingba_reference_alias_and_config_keep_original_fields() {
    for prefix in [
        "https://gh-proxy.com/https://raw.githubusercontent.com",
        "https://raw.githubusercontent.com",
    ] {
        for branch in ["main", "refs/heads/main"] {
            let api = format!("{prefix}/tushen6/James/{branch}/py/悦听吧.py");
            let config = json!({"sites":[{"key":"yuetingba","name":"Original","type":3,"api":api,
                "searchable":1,"ext":{"url":"http://books.invalid"}}]});
            let (jobs, skipped, _) =
                crate::tvbox::collect_sites(&config, "https://config.invalid/tv.json");
            assert!(skipped.is_empty());
            assert_eq!(jobs.len(), 1);
            assert_eq!(jobs[0].api, "csp_Yuetingba");
            assert_eq!(jobs[0].key, "yuetingba");
            assert_eq!(jobs[0].searchable, Some(1));
            assert_eq!(jobs[0].ext, r#"{"url":"http://books.invalid"}"#);
        }
    }
    for api in [
        "https://other.invalid/悦听吧.py",
        "https://raw.githubusercontent.com/tushen6/James/main/py/悦听吧.py?x=1",
        "https://gh-proxy.com/https://raw.githubusercontent.com/other/James/main/py/悦听吧.py",
    ] {
        assert!(super::super::reference_script::native_api(api).is_none());
    }
    for ext in ["", "{}", "null"] {
        assert_eq!(site(ext).unwrap().as_str(), BASE);
    }
    let config = json!({"sites":[{"key":"yuetingba","name":"Original","type":3,
        "api":"https://gh-proxy.com/https://raw.githubusercontent.com/tushen6/James/main/py/悦听吧.py"}]});
    let (jobs, skipped, _) = crate::tvbox::collect_sites(&config, "https://config.invalid/tv.json");
    assert!(skipped.is_empty());
    assert_eq!(jobs.len(), 1);
    assert!(jobs[0].ext.is_empty());
    assert!(crate::tvbox::keep_ext_on_probe_failure(&jobs[0]));
    for ext in [
        r#"{"url":""}"#,
        "https://user:pass@books.invalid",
        "http://books.invalid/path",
        r#"{"url":3}"#,
    ] {
        assert!(site(ext).is_err());
    }
}

#[test]
fn yuetingba_reference_relative_script_uses_the_subscription_location() {
    let config = json!({"sites":[{"key":"yuetingba","name":"Original","type":3,
        "api":"./py/悦听吧.py","searchable":1,"ext":{"url":"https://books.invalid"}}]});
    for base in [
        "https://raw.githubusercontent.com/tushen6/James/main/tvbox.json",
        "https://gh-proxy.com/https://raw.githubusercontent.com/tushen6/James/main/tvbox.json",
    ] {
        let (jobs, skipped, _) = crate::tvbox::collect_sites(&config, base);
        assert!(skipped.is_empty(), "{skipped:?}");
        assert_eq!(jobs.len(), 1);
        assert_eq!(jobs[0].api, "csp_Yuetingba");
        assert_eq!(jobs[0].key, "yuetingba");
        assert_eq!(jobs[0].searchable, Some(1));
        assert_eq!(jobs[0].ext, r#"{"url":"https://books.invalid"}"#);
    }
    for base in [
        "",
        "https://raw.githubusercontent.com/other/James/main/tvbox.json",
        "https://config.invalid/tvbox.json",
    ] {
        let (jobs, skipped, _) = crate::tvbox::collect_sites(&config, base);
        assert!(jobs.is_empty(), "{base}");
        assert_eq!(skipped.len(), 1, "{base}");
    }
}

use super::*;
use super::super::http_context::test_support::serve;
use aes::cipher::{block_padding::Pkcs7, BlockDecryptMut, KeyIvInit};
use axum::{response::IntoResponse, Json};
use rsa::{pkcs8::EncodePublicKey, rand_core::OsRng, Pkcs1v15Encrypt, RsaPrivateKey};
use std::sync::atomic::AtomicBool;

const TEST_HEADER: &[u8; 16] = &[1; 16];
const TEST_DATA: &[u8; 32] = &[2; 32];
const TEST_TAG: &[u8; 32] = &[3; 32];

pub(crate) fn fixture_config(host: &str) -> Value {
    let private = RsaPrivateKey::new(&mut OsRng, 1024).unwrap();
    let key = wire::b64(private.to_public_key().to_public_key_der().unwrap().as_bytes());
    json!({"host":host,"pkg":"test.fixture","appName":"Fixture","version":"37","versionName":"1.2",
        "tenantId":"fixture-tenant","channelId":"fixture-channel","publicKey":key,
        "headerKey":TEST_HEADER,"dataKey":TEST_DATA,"tagKey":TEST_TAG})
}

fn blob(fields: &[(u64, &[u8])], ints: &[(u64, u64)]) -> Vec<u8> {
    let mut out = Vec::new();
    for &(n, value) in fields { wire::bytes(&mut out, n, value); }
    for &(n, value) in ints { wire::number(&mut out, n, value); }
    out
}
fn envelope(data: &[u8]) -> Vec<u8> { blob(&[(3, data)], &[(1, 200)]) }
fn item() -> Vec<u8> {
    blob(&[(5, b"Example"), (2, &blob(&[(1, b"https://media.invalid/cover.jpg")], &[]))], &[(3, 77)])
}
fn detail() -> Vec<u8> {
    let first = blob(&[(2, b"1"), (3, b"Episode 1"), (4, b"first-path"), (9, b"line-a"), (10, b"Line A")], &[(13, 1)]);
    let second = blob(&[(2, b"2"), (3, b"Episode 2"), (4, b"second?x=1&y=2"), (9, b"line-b"), (10, b"Line B")], &[(13, 2)]);
    blob(&[(9, b"Example"), (29, &first), (29, &second)], &[(4, 77)])
}
fn tag_value() -> Value {
    let tags = json!([
        {"id":1,"name":"Recommended","mode":2,"state":1,"sections":[{"vodList":[{"id":77,"name":"Example"}]}]},
        {"id":2,"name":"Series","mode":1,"typeId":2,"state":1,"showCategory":1},
        {"id":3,"name":"Special","mode":2,"state":1,"sections":[{"vodList":[{"id":77,"name":"Example"}]}]}
    ]);
    let first = wire::b64(&wire::ecb(TEST_TAG, tags.to_string().as_bytes()).unwrap());
    json!({"code":200,"data":wire::b64(&wire::ecb(TEST_DATA, first.as_bytes()).unwrap())})
}
fn public_params(request: &super::super::http_context::test_support::Request) -> Value {
    let json: Value = serde_json::from_str(request.headers["publicparams"].to_str().unwrap()).unwrap();
    let hex = json["paramsData"].as_str().unwrap();
    let mut cipher = (0..hex.len()).step_by(2).map(|i| u8::from_str_radix(&hex[i..i+2], 16).unwrap()).collect::<Vec<_>>();
    let plain = cbc::Decryptor::<aes::Aes128>::new_from_slices(TEST_HEADER, TEST_HEADER)
        .unwrap().decrypt_padded_mut::<Pkcs7>(&mut cipher).unwrap();
    serde_json::from_slice(plain).unwrap()
}
fn query(body: &[u8]) -> String {
    let request = Message::parse(body).unwrap();
    let joined = format!("{}{}", request.string(1).unwrap().unwrap(), request.string(2).unwrap().unwrap());
    assert_eq!(&joined[..8], request.string(5).unwrap().unwrap());
    let plain = super::super::app_drama::aes256_ecb_decrypt(TEST_DATA,
        &wire::unb64(&joined[8..]).unwrap()).unwrap();
    let plain = String::from_utf8(plain).unwrap();
    let stamp = request.integer(4).unwrap().unwrap().to_string();
    plain.strip_suffix(&stamp).unwrap().to_string()
}

#[tokio::test]
async fn xpg_configured_protocol_browses_filters_searches_and_binds_selected_episode() {
    let private = RsaPrivateKey::new(&mut OsRng, 1024).unwrap();
    let key = wire::b64(private.to_public_key().to_public_key_der().unwrap().as_bytes());
    let reject = Arc::new(AtomicBool::new(false));
    let upstream_reject = reject.clone();
    let fixture = serve(move |request| {
        let params = public_params(&request);
        assert_eq!(params["vApp"], "37");
        assert_eq!(params["tenantId"], "fixture-tenant");
        assert_eq!(params["chid"], "fixture-channel");
        assert_eq!(params["pkg"], "test.fixture");
        assert_eq!(params["uuid"].as_str().unwrap().len(), 32);
        if request.uri.path() == "/api/v5/find/app/zone" {
            assert!(params.get("sig").is_none());
            let request = Message::parse(&request.body).unwrap();
            assert!(request.integer(1).unwrap().unwrap() > 0);
            assert_eq!(request.string(4).unwrap().unwrap().len(), 16);
            let parts = blob(&[(1, &key.as_bytes()[..50]), (2, b"decoy must be excluded"),
                (3, &key.as_bytes()[50..100]), (4, &key.as_bytes()[100..150]), (5, &key.as_bytes()[150..])], &[]);
            return envelope(&parts).into_response();
        }
        let sign = wire::unb64(params["sig"].as_str().unwrap()).unwrap();
        let signed = private.decrypt(Pkcs1v15Encrypt, &sign).unwrap();
        assert_eq!(String::from_utf8(signed).unwrap(), format!("{}{}{}", params["timestamp"],
            params["random_str"].as_str().unwrap(), "37"));
        match request.uri.path() {
            "/api/ex/v3/security/tag/list" => Json(tag_value()).into_response(),
            "/api/ex/v3/drama/typeExtend" => {
                assert_eq!(request.uri.query(), Some("cate=2"));
                Json(json!({"code":200,"data":{"movieClass":"Drama,Comedy"}})).into_response()
            }
            "/api/proto/v5/drama/category" => {
                assert_eq!(query(&request.body), "typeId1=2&page=2&pagesize=5&vodClass=Comedy");
                envelope(&blob(&[(1, &item())], &[(16, 11)])).into_response()
            }
            "/api/proto/v5/drama/search" => {
                let query = query(&request.body);
                if query.starts_with("searchKeys=missing&") {
                    envelope(&blob(&[], &[(16, 0)])).into_response()
                } else {
                    assert_eq!(query, "searchKeys=Example  test&page=1&pagesize=5");
                    envelope(&blob(&[(1, &item())], &[(16, 1)])).into_response()
                }
            }
            "/api/proto/v5/drama/getDetail" => {
                assert_eq!(query(&request.body), "id=77");
                envelope(&detail()).into_response()
            }
            "/api/proto/v5/videoUsableUrl" => {
                assert_eq!(query(&request.body), "vodPlayFrom=line-b&playUrl=second%3Fx%3D1%26y%3D2");
                if upstream_reject.load(Ordering::SeqCst) {
                    return blob(&[(2, b"private URL https://secret.invalid/?token=secret")], &[(1, 1008)]).into_response();
                }
                let header = blob(&[(1, b"Referer"), (2, b"https://media.invalid/")], &[]);
                envelope(&blob(&[(1, b"https://media.invalid/second.m3u8"), (6, &header)], &[])).into_response()
            }
            _ => panic!("unexpected source endpoint"),
        }
    }).await;
    let mut config = fixture_config(&fixture.url);
    config["page_size"] = json!(5);
    let ext = config.to_string();
    let site = XpgApp::new();
    let home = site.home(&ext).await.unwrap();
    assert_eq!(home.categories.len(), 3);
    let categories = site.categories(&ext).await.unwrap();
    assert_eq!(categories.iter().find(|c| c.id == "2").unwrap().filters[0].options[2].value, "Comedy");
    let page = site.list_filtered("2", 2, &HashMap::from([("vodClass".into(), "Comedy".into())]), &ext).await.unwrap();
    assert_eq!((page.page, page.page_count, page.total), (2, Some(3), Some(11)));
    assert_eq!(page.items[0].title, "Example");
    assert_eq!(site.search("Example&=test", 1, &ext).await.unwrap().items.len(), 1);
    assert!(site.search("missing", 1, &ext).await.unwrap().items.is_empty());
    assert!(site.list("tag:3", 2, &ext).await.unwrap().items.is_empty());
    let detail = site.detail("77", &ext).await.unwrap();
    assert_eq!(detail.episodes[1].title, "Episode 2");
    assert!(site.accepts_selected_episode_id(&detail.episodes[1].id));
    assert!(site.play("Line A", &detail.episodes[1].id, &ext).await.is_err());
    let play = site.play("Line B", &detail.episodes[1].id, &ext).await.unwrap();
    assert_eq!(play[0].url, "https://media.invalid/second.m3u8");
    assert!(play[0].headers.iter().any(|(k,v)| k == "referer" && v == "https://media.invalid/"));
    let mut forged = Recipe::parse(&detail.episodes[1].id).unwrap();
    forged.path = "another-episode".into();
    assert!(site.play("Line B", &forged.id().unwrap(), &ext).await.unwrap_err().contains("分集已变化"));
    assert_eq!(fixture.hits.lock().unwrap().iter().filter(|hit| hit.uri.path().ends_with("videoUsableUrl")).count(), 1);
    reject.store(true, Ordering::SeqCst);
    let error = site.play("Line B", &detail.episodes[1].id, &ext).await.unwrap_err();
    assert!(error.contains("1008") && !error.contains("secret") && !error.contains("http"));
    assert_eq!(fixture.hits.lock().unwrap().iter().filter(|hit| hit.uri.path().ends_with("find/app/zone")).count(), 1);
    assert!(site.session.lock().await.is_none());
    reject.store(false, Ordering::SeqCst);
    site.home(&ext).await.unwrap();
    assert_eq!(fixture.hits.lock().unwrap().iter().filter(|hit| hit.uri.path().ends_with("find/app/zone")).count(), 2);
}

#[tokio::test]
async fn xpg_missing_or_incomplete_configuration_never_requests_a_host() {
    let fixture = serve(|_| axum::http::StatusCode::BAD_GATEWAY.into_response()).await;
    let site = XpgApp::new();
    assert!(site.needs_ext());
    assert!(site.discovery_proxy(Some(reqwest::Proxy::all(&fixture.url).unwrap())));
    for ext in ["", "  ", "null", "{}", "[]", "http://catalog.invalid", r#"{"host":"http://catalog.invalid"}"#] {
        assert!(site.validate_config(ext).is_err());
        assert!(!site.supports_configured_search(ext));
        assert!(site.home(ext).await.is_err());
        assert!(site.categories(ext).await.is_err());
        assert!(site.list("2", 1, ext).await.is_err());
        assert!(site.search("Example", 1, ext).await.is_err());
        assert!(site.detail("77", ext).await.is_err());
        let recipe = Recipe { content: "77".into(), source: "line".into(), path: "first".into(),
            flag: "Line".into(), config: fingerprint(ext) }.id().unwrap();
        assert!(site.play("Line", &recipe, ext).await.is_err());
        assert!(site.probe_play_result("77", "Line", &recipe, ext).await.unwrap().is_err());
    }
    let valid = fixture_config("http://catalog.invalid");
    assert!(site.supports_configured_search(&valid.to_string()));
    for field in valid.as_object().unwrap().keys() {
        let mut partial = valid.clone();
        partial.as_object_mut().unwrap().remove(field);
        assert!(site.home(&partial.to_string()).await.is_err(), "{field}");
    }
    assert!(fixture.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn xpg_failed_configured_host_does_not_fall_back_to_other_origins() {
    let fixture = serve(|_| axum::http::StatusCode::BAD_GATEWAY.into_response()).await;
    let site = XpgApp::new();
    assert!(site.discovery_proxy(Some(reqwest::Proxy::all(&fixture.url).unwrap())));
    let ext = fixture_config("http://catalog.invalid/subpath").to_string();
    assert!(site.home(&ext).await.unwrap_err().contains("502"));
    let hits = fixture.hits.lock().unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].uri.host(), Some("catalog.invalid"));
    assert_eq!(hits[0].uri.path(), "/subpath/api/v5/find/app/zone");
}

#[test]
fn xpg_invalid_inputs_fail_without_upstream_requests() {
    let valid = fixture_config("https://catalog.invalid");
    for (field, bad) in [("page_size", json!(0)), ("host", json!("file:///private")),
        ("host", json!("https://user@catalog.invalid")), ("host", json!("   ")), ("pkg", json!("  ")),
        ("publicKey", json!("invalid")), ("tagKey", json!([]))] {
        let mut config = valid.clone();
        config[field] = bad;
        assert!(Config::parse(&config.to_string()).is_err());
    }
    for raw in [&[0u8][..], &[10, 255], &[8, 128], &[15, 1]] { assert!(Message::parse(raw).is_err()); }
    assert!(business(&blob(&[(3, &detail())], &[(1, 403)])).is_err());
    assert!(detail_from_pb(&detail(), "78", "").is_err());
    let cfg = Config::parse(&valid.to_string()).unwrap();
    assert!(decode_tags(json!({"code":200,"data":"invalid"}), &cfg.app).is_err());
}

#[tokio::test]
async fn xpg_play_follows_single_redirect_when_direct_flag_or_php_endpoint() {
    let mut config = fixture_config("http://catalog.invalid");
    let key = config["publicKey"].as_str().unwrap().to_owned();
    let fixture = serve(move |request| {
        if request.uri.path() == "/api/v5/find/app/zone" {
            let parts = blob(&[(1, &key.as_bytes()[..50]), (3, &key.as_bytes()[50..100]),
                (4, &key.as_bytes()[100..150]), (5, &key.as_bytes()[150..])], &[]);
            return envelope(&parts).into_response();
        }
        match request.uri.path() {
            "/api/proto/v5/drama/getDetail" => envelope(&detail()).into_response(),
            "/api/proto/v5/videoUsableUrl" => {
                let q = query(&request.body);
                if q.contains("vodPlayFrom=line-a") {
                    let target = format!("http://{}/jump", request.headers["host"].to_str().unwrap());
                    envelope(&blob(&[(1, target.as_bytes())], &[(5, 1)])).into_response()
                } else {
                    let target = format!("http://{}/play.php?id=2", request.headers["host"].to_str().unwrap());
                    envelope(&blob(&[(1, target.as_bytes())], &[])).into_response()
                }
            }
            "/jump" => (axum::http::StatusCode::FOUND, [(axum::http::header::LOCATION, "/real-direct.m3u8")]).into_response(),
            "/play.php" => (axum::http::StatusCode::FOUND, [(axum::http::header::LOCATION, "/real-php.mp4")]).into_response(),
            _ => panic!("unexpected path {}", request.uri.path()),
        }
    }).await;
    config["host"] = json!(fixture.url);
    let ext = config.to_string();
    let site = XpgApp::new();
    let d = site.detail("77", &ext).await.unwrap();
    let play_direct = site.play("Line A", &d.episodes[0].id, &ext).await.unwrap();
    assert_eq!(play_direct[0].url, format!("{}/real-direct.m3u8", fixture.url));
    let play_php = site.play("Line B", &d.episodes[1].id, &ext).await.unwrap();
    assert_eq!(play_php[0].url, format!("{}/real-php.mp4", fixture.url));
}

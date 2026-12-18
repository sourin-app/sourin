use super::*;
use crate::csp::http_context::test_support::serve;
use axum::{http::StatusCode, response::IntoResponse, Json};
use serde_json::json;

struct TokenOverride;

impl TokenOverride {
    fn new(token: Option<&str>) -> Self {
        TEST_TOKEN.with(|slot| *slot.borrow_mut() = Some(token.map(str::to_owned)));
        Self
    }
}

impl Drop for TokenOverride {
    fn drop(&mut self) {
        TEST_TOKEN.with(|slot| *slot.borrow_mut() = None);
    }
}

#[tokio::test]
async fn private_directory_pagination_details_and_selected_download() {
    let _token = TokenOverride::new(Some("fixture-token"));
    let upstream = serve(|request| {
        assert_eq!(request.headers["user-agent"], UA);
        let url = Url::parse(&format!("http://fixture.invalid{}", request.uri)).unwrap();
        let params: std::collections::HashMap<_, _> = url.query_pairs().collect();
        assert_eq!(params.get("access_token").unwrap(), "fixture-token");
        let entry = |id, name| json!({"fs_id": id, "path": format!("/授权目录/第 1 季 + &/{name}"),
            "filename": name, "server_filename": name, "isdir": 0});
        let list = match (request.uri.path(), params.get("dir").map(|s| s.as_ref()),
            params.get("start").map(|s| s.as_ref())) {
            ("/file", Some("/授权目录"), Some("0")) => {
                assert_eq!(params["method"], "list");
                assert_eq!(params["limit"], "100");
                let mut entries = vec![json!({"path":"/授权目录/第 1 季 + &", "isdir":1})];
                entries.extend((1..PAGE_SIZE).map(|i| json!({"path":format!("/授权目录/{i}.txt")})));
                entries
            }
            ("/file", Some("/授权目录"), Some("100")) => vec![json!({"fs_id":42,"path":"/授权目录/样本.mkv"})],
            ("/file", Some("/授权目录/第 1 季 + &"), Some("0")) => vec![entry(31,"01.mp4"), entry(32,"02.mp4")],
            ("/file", Some("/授权目录"), None) if params.get("method").map(|s| s.as_ref()) == Some("search") => {
                assert_eq!(params["key"], "02");
                assert_eq!(params["recursion"], "1");
                vec![
                    entry(32, "02.mp4"),
                    json!({"fs_id": 999, "path": "/外部目录/02.mp4", "filename": "02.mp4", "isdir": 0}),
                ]
            }
            ("/multimedia", None, None) => {
                assert_eq!(params["fsids"], "[32]");
                assert_eq!(params["method"], "filemetas");
                let mut selected = entry(32, "02.mp4");
                if params["dlink"] == "1" {
                    selected["dlink"] = json!("https://d.pcs.baidu.com/file?sign=abc%2B123&part=2");
                } else {
                    assert_eq!(params["thumb"], "1");
                    selected["thumbs"] = json!({"url3":"https://img.baidu.com/cover.jpg"});
                }
                vec![entry(31,"01.mp4"), selected]
            }
            _ => panic!("unexpected fixture route"),
        };
        Json(json!({"errno":0,"list":list})).into_response()
    }).await;
    let site = PanBaidu { api: Url::parse(&format!("{}/", upstream.url)).unwrap(), ..PanBaidu::new() };
    let ext = r#"{"root":"/授权目录/"}"#;
    let home = site.home(ext).await.unwrap();
    assert_eq!(home.categories[0].id, "/授权目录");
    assert_eq!(home.items.len(), 1);
    let first = site.list(&home.categories[0].id, 1, ext).await.unwrap();
    assert_eq!(first.page_count, Some(2));
    let second = site.list(&home.categories[0].id, 2, ext).await.unwrap();
    assert_eq!(second.page_count, Some(2));
    assert_eq!(second.items[0].id, "bd-file:42");
    let searched = site.search("02", 1, ext).await.unwrap();
    assert_eq!(searched.items.len(), 1, "搜索应仅保留授权根目录内的命中项");
    assert_eq!(searched.items[0].id, "bd-file:32");
    let folder = site.detail(&first.items[0].id, ext).await.unwrap();
    assert_eq!(folder.episodes.iter().map(|e| e.id.as_str()).collect::<Vec<_>>(), ["bd-file:31", "bd-file:32"]);
    let file = site.detail(&folder.episodes[1].id, ext).await.unwrap();
    assert_eq!(file.title, "02.mp4");
    assert_eq!(file.cover.as_deref(), Some("https://img.baidu.com/cover.jpg"));
    let address = site.authorized_download(&folder.episodes[1].id, ext).await.unwrap();
    assert_eq!(address.query(), Some("sign=abc%2B123&part=2&access_token=fixture-token"));
    let proxy = std::sync::Arc::new(crate::streamproxy::StreamProxy::new());
    let plays = PanBaidu::proxy_download(&address, &proxy).await.unwrap();
    assert!(proxy.owns_url(&plays[0].url));
    assert!(!plays[0].url.contains("fixture-token"));
    assert!(plays[0].headers.is_empty());
    let before = upstream.hits.lock().unwrap().len();
    assert!(site.list("/授权目录隔壁", 1, ext).await.is_err());
    assert!(site.authorized_download(&first.items[0].id, ext).await.is_err());
    assert_eq!(upstream.hits.lock().unwrap().len(), before);
}

#[tokio::test]
async fn upstream_errors_and_redirects_do_not_echo_tokens_or_follow_redirects() {
    let _token = TokenOverride::new(Some("fixture-token"));
    let upstream = serve(|request| {
        if request.uri.path() != "/file" { panic!("unexpected redirect"); }
        if request.uri.query().unwrap().contains("start=100") {
            (StatusCode::FOUND, [("Location", "/redirected?access_token=fixture-token")]).into_response()
        } else {
            Json(json!({"errno":31045,"errmsg":"fixture-token"})).into_response()
        }
    }).await;
    let site = PanBaidu { api: Url::parse(&format!("{}/", upstream.url)).unwrap(), ..PanBaidu::new() };
    let expired = site.list("/", 1, "").await.unwrap_err();
    assert!(expired.starts_with("unauthorized:") && expired.contains("31045"));
    let redirect = site.list("/", 2, "").await.unwrap_err();
    assert!(redirect.contains("HTTP 302"));
    assert!(!expired.contains("fixture-token") && !redirect.contains("fixture-token"));
    assert_eq!(upstream.hits.lock().unwrap().len(), 2);
    assert!(baidu_resource("https://d.pcs.baidu.com.example.org/file").is_none());
    assert!(baidu_resource("http://d.pcs.baidu.com/file").is_none());
}

#[test]
fn reference_import_is_configured_locally_and_keeps_subscription_identity() {
    let config = json!({"sites":[{"key":"bd","name":"百度个人网盘","api":"csp_PanBaidu","type":3,"searchable":0}]});
    let _missing = TokenOverride::new(None);
    let (jobs, skipped, _) = crate::tvbox::collect_sites(&config, "https://fixture.invalid/tv.json");
    assert!(jobs.is_empty());
    assert_eq!(skipped[0]["stage"], "config");
    assert_eq!(skipped[0]["key"], "bd");
    assert_eq!(skipped[0]["api"], "csp_PanBaidu");
    drop(_missing);
    let _configured = TokenOverride::new(Some("fixture-token"));
    let (jobs, skipped, _) = crate::tvbox::collect_sites(&config, "https://fixture.invalid/tv.json");
    assert!(skipped.is_empty());
    assert_eq!(jobs[0].key, "bd");
    assert!(jobs[0].ext.is_empty());
    assert!(crate::csp::route("csp_PanBaidu").unwrap().supports_search());
    assert!(configured_root(r#"{"access_token":"not-a-config-field"}"#).is_err());
}

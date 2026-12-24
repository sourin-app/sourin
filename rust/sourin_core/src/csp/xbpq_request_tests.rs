use super::*;
use super::super::http_context::test_support::{custom, serve, Request};
use crate::proxy::{ProxyConfig, ProxyStore, GLOBAL_PROXY};
use axum::{http::{Method, StatusCode}, response::IntoResponse};

const ITEMS: &str = "<entry><title>Match</title><url>https://example.test/detail</url></entry>";
const DETAIL: &str = "<title>Match</title><play>https://example.test/video.mp4</play>";

fn rules(base: &str) -> Value {
    serde_json::json!({
        "分类": "Movies$1", "分类url": format!("{base}/items/{{cateId}}/{{catePg}}"),
        "数组": "<entry>&&</entry>", "标题": "<title>&&</title>",
        "链接": "<url>&&</url>", "播放链接": "<play>&&</play>",
        "搜索模式": "1", "搜索url": format!("{base}/search?q={{wd}}&page={{pg}}"),
        "搜索数组": "<entry>&&</entry>", "搜索标题": "<title>&&</title>",
        "搜索链接": "<url>&&</url>"
    })
}

fn form_fields(request: &Request) -> Vec<(String, String)> {
    reqwest::Url::parse(&format!("http://example.test/?{}", std::str::from_utf8(&request.body).unwrap()))
        .unwrap().query_pairs().into_owned().collect()
}

#[tokio::test]
async fn unsupported_encoding_rejects_content_before_requests_without_echoing_unknown_values() {
    let proxy = serve(|request| match request.uri.path() {
        "/detail" => DETAIL.into_response(),
        _ => ITEMS.into_response(),
    }).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "encoding".into());
    let mut config = rules("http://catalogue.invalid");
    let detail = "http://catalogue.invalid/detail";
    for encoding in ["GBK", "gb2312", "GBK\nprivate-marker"] {
        config["编码"] = Value::from(encoding);
        let ext = config.to_string();
        let error = site.validate_config(&ext).unwrap_err();
        assert_eq!(site.home(&ext).await.unwrap_err(), error);
        assert_eq!(site.list("1", 2, &ext).await.unwrap_err(), error);
        assert_eq!(site.detail(detail, &ext).await.unwrap_err(), error);
        assert_eq!(site.search("word", 1, &ext).await.unwrap_err(), error);
        assert_eq!(proxy.hits.lock().unwrap().len(), 0);
        assert!(error.contains("UTF-8") && error.contains("乱码"));
        if encoding == "GBK" || encoding == "gb2312" {
            assert!(error.contains(encoding));
        } else {
            assert!(!error.contains("private-marker") && !error.contains('\n'));
        }
    }
    config["编码"] = Value::from("Utf8");
    let ext = config.to_string();
    assert_eq!(site.home(&ext).await.unwrap().items.len(), 1);
    assert_eq!(site.detail(detail, &ext).await.unwrap().episodes.len(), 1);
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.iter().map(|r| r.uri.path()).collect::<Vec<_>>(), ["/items/1/1", "/detail"]);
}

#[tokio::test]
async fn category_paging_selects_first_template_then_offsets_only_category_requests() {
    let proxy = serve(|_| ITEMS.into_response()).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "first-template".into());
    let mut config = rules("http://catalogue.invalid");
    config["起始页"] = Value::from(2);
    config["分类url"] = Value::from(concat!(
        "http://catalogue.invalid/list/{cateId}/{catePg}?p={pg}&literal=%2F+A",
        "[http://catalogue.invalid:80/landing/{cateId}?literal=%252F+%2B];;a"));
    let ext = config.to_string();
    assert!(matches_inline_config(&ext));
    assert!(Cfg::validate_discovery_catalogue(&ext).is_ok());
    assert_eq!(site.home(&ext).await.unwrap().items.len(), 1);
    assert_eq!(site.list("a%2Fb+c", 0, &ext).await.unwrap().page, 1);
    assert_eq!(site.list("a%2Fb+c", 2, &ext).await.unwrap().page, 2);
    assert_eq!(site.search("word", 2, &ext).await.unwrap().page, 2);
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.iter().map(|r| r.uri.path_and_query().unwrap().as_str()).collect::<Vec<_>>(), [
        "/landing/1?literal=%252F+%2B", "/landing/a%2Fb+c?literal=%252F+%2B",
        "/list/a%2Fb+c/3?p=3&literal=%2F+A", "/search?q=word&page=2",
    ]);
    assert!(hits.iter().all(|r| r.headers["user-agent"] == MOBILE_UA));
}

#[tokio::test]
async fn category_paging_checks_physical_response_page_and_returns_logical_page() {
    let proxy = serve(|request| {
        let current = match request.uri.path() {
            "/zero/0" => 0,
            "/list/1" => 1,
            "/list/3" => 3,
            _ => 2,
        };
        axum::Json(serde_json::json!({"errno":0,"data":{"page_curret":current,"page_total":5,"total":10,"list":[]}})).into_response()
    }).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "physical-pages".into());
    for (key, start) in [("起始页", Value::from(0)), ("qishiye", Value::from("0")), ("firstpage", Value::from("2"))] {
        let mut config = rules("http://catalogue.invalid");
        config[key] = start;
        config["分类url"] = Value::from("http://catalogue.invalid/list/{pg}[firstPage=http://catalogue.invalid/zero/{catePg}]");
        let ext = config.to_string();
        for pg in [1, 2] {
            let result = site.list("1", pg, &ext).await.unwrap();
            assert_eq!((result.page, result.page_count, result.total), (pg, Some(5), Some(10)));
        }
    }
    let mut config = rules("http://catalogue.invalid");
    config["起始页"] = Value::from(2);
    assert!(site.list("1", 2, &config.to_string()).await.unwrap_err().contains("页码与请求不符"));
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.iter().map(|r| r.uri.path()).collect::<Vec<_>>(), [
        "/zero/0", "/list/1", "/zero/0", "/list/1", "/zero/2", "/list/3", "/items/1/3",
    ]);
}

#[tokio::test]
async fn category_paging_rejects_unsafe_or_ambiguous_pairs_before_either_request() {
    let proxy = serve(|_| ITEMS.into_response()).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "unsafe-pair".into());
    for pair in [
        "http://a.invalid/list/{pg}[http://b.invalid/home]",
        "https://a.invalid/list/{pg}[http://a.invalid/home]",
        "http://a.invalid/list/{pg}[http://a.invalid:8080/home]",
        "http://a.invalid/list/{pg}[http://user@a.invalid/home]",
        "http://a.invalid/list/{pg}[http://a.invalid/home#fragment]",
        "http://a.invalid/list/{pg}[http://a.invalid/home",
        "http://a.invalid/list/{pg}[http://a.invalid/home]tail",
        "http://a.invalid/list/{pg}[http://a.invalid/home]]",
        "http://a.invalid/list/{pg}[[http://a.invalid/home]",
        "http://a.invalid/list/{pg}[firstpage=http://a.invalid/home]",
        "http://a.invalid/list/{pg}[FIRSTPAGE=http://a.invalid/home]",
        "http://a.invalid/list/{pg}[ firstPage=http://a.invalid/home]",
        "http://a.invalid/list/{pg}[//a.invalid/home]",
        "http://a.invalid/list/{pg}[http:////a.invalid/home]",
        "http://a.invalid/list/{pg}[https:/a.invalid/home]",
        "http://a.invalid/list/{pg}[http://a.invalid/one][http://a.invalid/two]",
        "http://a.invalid/list/{pg}[firstPage=/home]",
        "http://a.invalid/list/{pg}[http://a.invalid/home;post;x=y]",
        "http://a.invalid/list/{unknown}[http://a.invalid/home]",
        "http://a.invalid/list/%ZX[http://a.invalid/home]",
        "http://{area}a.invalid/list/{pg}[http://a.invalid/home]",
        "http://127.0.0.1/list/{pg}[http://127.0.0.1/home]",
        "http://[::1]/list/{pg}[http://[::1]/home]",
        "http://[::ffff:127.0.0.1]/list/{pg}[http://[::ffff:127.0.0.1]/home]",
    ] {
        let mut config = rules("http://a.invalid");
        config["分类url"] = Value::from(pair);
        let ext = config.to_string();
        assert!(site.validate_config(&ext).is_err(), "{pair}");
        assert!(!matches_inline_config(&ext));
        for pg in [1, 2] { assert!(site.list("1", pg, &ext).await.is_err()); }
    }
    assert!(proxy.hits.lock().unwrap().is_empty());
}

#[test]
fn category_paging_inline_catalogue_validates_both_templates_during_discovery() {
    let prefix = "分类url:http://a.invalid/list/{cateId}/{pg}";
    let valid = format!("{prefix}[http://a.invalid/first/{{cateId}}],分类:A$1");
    assert!(Cfg::validate_discovery_catalogue(&valid).is_ok());
    assert!(!matches_inline_config(&valid));
    for first in ["http://b.invalid/first", "http://a.invalid:8080/first", "//a.invalid/first"] {
        let ext = format!("{prefix}[{first}],分类:A$1");
        assert!(Cfg::validate_discovery_catalogue(&ext).is_err());
        assert!(Xbpq::new().validate_config(&ext).is_err());
    }
}

#[test]
fn category_paging_does_not_supply_missing_selectors_or_decode_other_charsets() {
    let mut config = rules("http://catalogue.invalid");
    config["起始页"] = Value::from(2);
    config["分类url"] = Value::from("http://catalogue.invalid/list/{catePg}[http://catalogue.invalid/first]");
    config["编码"] = Value::from("gb2312");
    assert!(Xbpq::new().validate_config(&config.to_string()).is_err());
    assert!(!matches_inline_config(&config.to_string()));
    config.as_object_mut().unwrap().remove("编码");
    config.as_object_mut().unwrap().remove("数组");
    assert!(Cfg::validate_discovery_catalogue(&config.to_string()).is_err());
    assert!(!matches_inline_config(&config.to_string()));
}

#[tokio::test]
async fn category_paging_checks_signed_boundaries_and_preserves_ordinary_templates() {
    let proxy = serve(|_| ITEMS.into_response()).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "offset-bounds".into());
    let mut config = rules("http://a.invalid");
    for invalid in [Value::from(-1), Value::from(1.25), Value::from(true), Value::from("2.0"),
        Value::from(2147483648_u64), Value::from("4294967296"), Value::Null] {
        config["起始页"] = invalid;
        assert!(site.list("1", 1, &config.to_string()).await.is_err());
    }
    config["起始页"] = Value::from(i32::MAX);
    for pg in [2, u32::MAX] { assert!(site.list("1", pg, &config.to_string()).await.is_err()); }
    for duplicate in [Value::from(1), Value::from(i32::MAX), Value::Null] {
        let mut ambiguous = config.clone();
        ambiguous["firstpage"] = duplicate;
        assert!(site.home(&ambiguous.to_string()).await.is_err());
    }
    assert!(proxy.hits.lock().unwrap().is_empty());
    site.home(&config.to_string()).await.unwrap();
    config["起始页"] = Value::from(0);
    config["分类url"] = Value::from("http://a.invalid/form;post;id={cateId}&p={pg}");
    site.home(&config.to_string()).await.unwrap();
    config.as_object_mut().unwrap().remove("起始页");
    config["分类url"] = Value::from("http://a.invalid/list/{pg}?filters[]=x&idx[1]=%5B1%5D");
    site.list("1", 2, &config.to_string()).await.unwrap();
    config["分类url"] = Value::from("http://[2001:db8::1]/list/{pg}");
    assert!(matches_inline_config(&config.to_string()));
    config["分类url"] = Value::from("http://[2001:db8::1]/list/{pg}[http://[2001:db8::1]/first]");
    assert!(matches_inline_config(&config.to_string()));
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.len(), 3);
    assert_eq!(hits[0].uri.path(), "/items/1/2147483647");
    assert_eq!(form_fields(&hits[1])[1].1, "0");
    assert_eq!(hits[2].uri.path_and_query().unwrap().as_str(), "/list/2?filters[]=x&idx[1]=%5B1%5D");
}

#[tokio::test]
async fn category_paging_default_catalogue_only_accepts_absent_selectors() {
    let proxy = serve(|_| r#"<li><a title="Fixture" data-original="/poster.jpg" href="/movie/1"></a>
        <a href="/movie/1">Fixture</a></li>"#.into_response()).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "default-first".into());
    let cfg = serde_json::json!({
        "分类":"Movie$09", "起始页":2,
        "分类url":"http://catalogue.invalid/list/{cateId}/{catePg}[http://catalogue.invalid/first/{cateId}]"
    });
    let ext = cfg.to_string();
    assert!(Cfg::validate_discovery_catalogue(&ext).is_ok());
    assert!(!matches_inline_config(&ext));
    assert!(!site.supports_configured_search(&ext));
    assert_eq!(site.home(&ext).await.unwrap().items[0].title, "Fixture");
    let second = site.list("09", 2, &ext).await.unwrap();
    assert_eq!((second.page, second.items[0].id.as_str()), (2, "http://catalogue.invalid/movie/1"));
    for key in ["数组", "标题", "链接", "搜索url", "播放链接"] {
        let mut partial = cfg.clone();
        partial[key] = Value::from("");
        assert!(Cfg::validate_discovery_catalogue(&partial.to_string()).is_err());
    }
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.iter().map(|r| r.uri.path()).collect::<Vec<_>>(), ["/first/09", "/list/09/3"]);
}

fn suggest_rules() -> Value {
    serde_json::json!({
        "主页url": "http://catalogue.invalid", "分类": "Movies$1",
        "分类url": "http://catalogue.invalid/items/{cateId}/{catePg}",
        "数组": "<entry>&&</entry>", "标题": "<title>&&</title>",
        "链接": "<url>&&</url>", "播放链接": "<play>&&</play>",
        "搜索url": "/ajax/suggest?wd={wd}", "搜索后缀": "/voddetail/"
    })
}

#[tokio::test]
async fn suggest_search_resolves_ids_and_opens_the_same_origin_detail() {
    let proxy = serve(|request| match request.uri.path() {
        "/ajax/suggest" => axum::Json(serde_json::json!({"code":1,"list":[
            {"id":42,"name":"Match","pic":"http://catalogue.invalid/cover.jpg"},
            {"id":"film_2-a","name":"Second","pic":"/second.jpg"}
        ]})).into_response(),
        "/voddetail/42.html" => DETAIL.into_response(),
        _ => StatusCode::NOT_FOUND.into_response(),
    }).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "suggest-detail".into());
    let mut config = suggest_rules();
    config["搜索链接后缀"] = Value::from(".html");
    let ext = config.to_string();
    assert!(site.supports_configured_search(&ext));
    let result = site.search("海 &+{pg}", 1, &ext).await.unwrap();
    assert_eq!(result.page_count, Some(1));
    assert_eq!(result.items.len(), 2);
    assert_eq!(result.items[0].title, "Match");
    assert_eq!(result.items[0].id, "http://catalogue.invalid/voddetail/42.html");
    assert_eq!(result.items[0].cover.as_deref(), Some("http://catalogue.invalid/cover.jpg"));
    assert_eq!(result.items[1].id, "http://catalogue.invalid/voddetail/film_2-a.html");
    assert_eq!(result.items[1].cover.as_deref(), Some("http://catalogue.invalid/second.jpg"));
    assert!(site.search("Match", 2, &ext).await.unwrap().items.is_empty());
    assert!(site.search("  ", 1, &ext).await.unwrap().items.is_empty());
    let detail = site.detail(&result.items[0].id, &ext).await.unwrap();
    assert_eq!(detail.id, result.items[0].id);
    assert_eq!(detail.episodes.len(), 1);
    assert_eq!(detail.episodes[0].id, "https://example.test/video.mp4");
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.len(), 2);
    assert!(hits.iter().all(|r| r.method == Method::GET && r.body.is_empty()));
    assert_eq!(hits[0].uri.to_string(), "http://catalogue.invalid/ajax/suggest?wd=%E6%B5%B7%20%26%2B%7Bpg%7D");
    assert_eq!(hits[1].uri.to_string(), result.items[0].id);
}

#[tokio::test]
async fn suggest_search_suffix_keeps_relative_catalogue_and_absolute_search_details_usable() {
    let proxy = serve(|request| match request.uri.path() {
        "/items/1/1" => "<entry><title>Match</title><url>/voddetail/42.html</url></entry>".into_response(),
        "/ajax/suggest" => axum::Json(serde_json::json!({"list":[{"id":42,"name":"Match"}]})).into_response(),
        "/voddetail/42.html" => DETAIL.into_response(),
        _ => StatusCode::NOT_FOUND.into_response(),
    }).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "suggest-catalogue".into());
    let mut config = suggest_rules();
    config["搜索链接后缀"] = Value::from(".html");
    let ext = config.to_string();
    let catalogue = site.list("1", 1, &ext).await.unwrap();
    let search = site.search("Match", 1, &ext).await.unwrap();
    assert_eq!(catalogue.items[0].id, "/voddetail/42.html");
    assert_eq!(search.items[0].id, "http://catalogue.invalid/voddetail/42.html");
    for item in [&catalogue.items[0], &search.items[0]] {
        let detail = site.detail(&item.id, &ext).await.unwrap();
        assert_eq!(detail.id, item.id);
        assert_eq!(detail.title, "Match");
        assert_eq!(detail.episodes[0].id, "https://example.test/video.mp4");
    }
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.len(), 4);
    for hit in &hits[2..] {
        assert_eq!(hit.method, Method::GET);
        assert_eq!(hit.uri.to_string(), search.items[0].id);
    }
}

#[tokio::test]
async fn suggest_search_preserves_explicit_pages_and_accepts_an_empty_list() {
    let proxy = serve(|request| match request.uri.query() {
        Some("wd=Match&page=1") => axum::Json(serde_json::json!({
            "list":[{"id":"0012","name":"Match","pic":"http://catalogue.invalid/12.jpg"}]
        })).into_response(),
        Some("wd=Match&page=2") => axum::Json(serde_json::json!({"code":1,"list":[]})).into_response(),
        _ => StatusCode::BAD_REQUEST.into_response(),
    }).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "suggest-pages".into());
    let mut config = suggest_rules();
    config["搜索模式"] = Value::from("0");
    config["搜索url"] = Value::from("http://catalogue.invalid/index.php/ajax/suggest?wd={wd}&page={pg}");
    let ext = config.to_string();
    assert!(site.supports_configured_search(&ext));
    let first = site.search("Match", 1, &ext).await.unwrap();
    assert_eq!(first.items[0].id, "http://catalogue.invalid/voddetail/0012");
    let empty = site.search("Match", 2, &ext).await.unwrap();
    assert_eq!(empty.page, 2);
    assert!(empty.items.is_empty());
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.len(), 2);
    assert!(hits.iter().all(|r| r.method == Method::GET && r.uri.path() == "/index.php/ajax/suggest"));
}

#[tokio::test]
async fn suggest_search_does_not_treat_invalid_responses_as_empty_pages() {
    let bodies = [
        "not json", r#"{}"#, r#"{"list":{}}"#, r#"{"code":500,"list":[]}"#,
        r#"{"code":500,"list":[{"name":"Match","id":1}]}"#,
        r#"{"list":[null]}"#, r#"{"list":[{"id":1,"name":" "}]}"#,
        r#"{"list":[{"name":"Match"}]}"#, r#"{"list":[{"name":"Match","id":true}]}"#,
        r#"{"list":[{"name":"Match","id":"../other"}]}"#,
        r#"{"list":[{"name":"Match","id":"http://other.invalid/detail"}]}"#,
    ];
    let proxy = serve(move |request| {
        let index: usize = request.uri.query().unwrap().strip_prefix("wd=").unwrap().parse().unwrap();
        bodies[index].into_response()
    }).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "suggest-invalid".into());
    let ext = suggest_rules().to_string();
    assert!(site.supports_configured_search(&ext));
    for index in 0..bodies.len() {
        assert!(site.search(&index.to_string(), 1, &ext).await.is_err(), "response {index}");
    }
    assert_eq!(proxy.hits.lock().unwrap().len(), bodies.len());
}

#[tokio::test]
async fn suggest_search_applies_the_item_limit_after_rejecting_invalid_ids() {
    let proxy = serve(|_| {
        let mut rows: Vec<_> = (0..121).map(|i| {
            serde_json::json!({"name":"Match","id":format!("../other/{i}")})
        }).collect();
        rows.push(serde_json::json!({"name":"Match","id":"valid-122","pic":"/last.jpg"}));
        axum::Json(serde_json::json!({"list":rows})).into_response()
    }).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "suggest-limit".into());
    let result = site.search("Match", 1, &suggest_rules().to_string()).await.unwrap();
    assert_eq!(result.items.len(), 1);
    assert_eq!(result.items[0].id, "http://catalogue.invalid/voddetail/valid-122");
    assert_eq!(result.items[0].cover.as_deref(), Some("http://catalogue.invalid/last.jpg"));
    assert_eq!(proxy.hits.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn suggest_search_rejects_mixed_and_cross_origin_rules_before_http() {
    let proxy = serve(|_| StatusCode::BAD_REQUEST.into_response()).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "suggest-reject".into());
    for (key, value) in [
        ("主页url", ""), ("主页url", "http://other.invalid"),
        ("分类url", "http://other.invalid/list/{cateId}"),
        ("分类url", "http://catalogue.invalid/list/{cateId};;ak"),
        ("搜索url", "http://other.invalid/ajax/suggest?wd={wd}"),
        ("搜索url", "https://catalogue.invalid/ajax/suggest?wd={wd}"),
        ("搜索url", "http://catalogue.invalid:90/ajax/suggest?wd={wd}"),
        ("搜索url", "/ajax/suggest?q={wd}"), ("搜索url", "/ajax/suggest;post;wd={wd}"),
        ("搜索url", "/ajax/suggest?wd={wd}&wd=fixed"), ("搜索url", "/ajax/suggest?wd=old&wd={wd}"),
        ("搜索url", "/ajax/suggest?wd={wd}&%77d=fixed"), ("搜索url", "/ajax/suggest?w%64=old&wd={wd}"),
        ("搜索url", "/ajax/suggest?wd={wd}&flag=a|b"),
        ("搜索模式", "1"), ("搜索后缀", ""), ("搜索后缀", "//other.invalid/"),
        ("搜索链接前缀", "http://other.invalid/"), ("搜索链接后缀", "?redirect=other"),
        ("搜索请求头", "Custom/1.0"), ("search_header", "Custom/1.0"),
        ("ssmoshi", "0"), ("sousuohouzhui", "/json/"), ("jsid", "id"),
        ("搜索数组", "rows"), ("搜索链接", "href=&&>"), ("搜索标题", "<title>&&</title>"),
    ] {
        let mut config = suggest_rules();
        config[key] = Value::from(value);
        let ext = config.to_string();
        assert!(!site.supports_configured_search(&ext), "{key}={value}");
        assert!(site.search("Match", 1, &ext).await.is_err(), "{key}={value}");
    }
    let mut config = suggest_rules();
    config["搜索模式"] = Value::from(0);
    assert!(!site.supports_configured_search(&config.to_string()));
    assert!(site.search("Match", 1, &config.to_string()).await.is_err());
    assert!(proxy.hits.lock().unwrap().is_empty());
}

fn catalogue_search_rules() -> Value {
    serde_json::json!({
        "主页url": "http://catalogue.invalid", "分类": "Movies$1",
        "分类url": "http://catalogue.invalid/list/{cateId}/{catePg}",
        "数组": "/movie&&</a>", "链接": "/movie/+/&&\"", "标题": "title=\"&&\"",
        "图片": "src=\"&&\"", "副标题": "Part +<b>&&</b>", "播放链接": "<play>&&</play>",
        "搜索模式": "1", "搜索url": "http://catalogue.invalid/find?wd={wd}&page={pg}",
        "搜索后缀": "", "搜索请求头": "User-Agent$MOBILE_UA", "请求头": "User-Agent$MOBILE_UA"
    })
}

#[tokio::test]
async fn html_search_reuses_complete_catalogue_rules_and_scopes_ua_to_search() {
    let proxy = serve(|request| match request.uri.path() {
        "/movie/42" => DETAIL.into_response(),
        _ => r#"<a href="/movie/42" title="Match"><img src="http://catalogue.invalid/a.jpg"><b>2</b></a>"#.into_response(),
    }).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "catalogue-search".into());
    let mut config = catalogue_search_rules();
    assert!(site.supports_configured_search(&config.to_string()));
    config["请求头"] = Value::from("User-Agent$Catalogue/1.0");
    let ext = config.to_string();
    let list = site.list("1", 1, &ext).await.unwrap();
    let found = site.search("A &+", 2, &ext).await.unwrap();
    assert_eq!(found.items.len(), 1);
    let item = &found.items[0];
    assert_eq!(item.id, list.items[0].id);
    assert_eq!(item.id, "/movie/42");
    assert_eq!(item.title, "Match");
    assert_eq!(item.cover.as_deref(), Some("http://catalogue.invalid/a.jpg"));
    assert_eq!(item.subtitle.as_deref(), Some("Part2"));
    let detail = site.detail(&item.id, &ext).await.unwrap();
    let play = site.play("", &detail.episodes[0].id, &ext).await.unwrap();
    assert!(play[0].headers.iter().any(|(k, v)| k == "User-Agent" && v == "Catalogue/1.0"));
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.iter().map(|r| r.uri.path_and_query().unwrap().as_str()).collect::<Vec<_>>(), [
        "/list/1/1", "/find?wd=A%20%26%2B&page=2", "/movie/42",
    ]);
    assert_eq!(hits.iter().map(|r| r.headers["user-agent"].to_str().unwrap()).collect::<Vec<_>>(),
        ["Catalogue/1.0", MOBILE_UA, "Catalogue/1.0"]);
}

#[tokio::test]
async fn catalogue_search_accepts_same_origin_ajax_html_fragments_but_not_json_wrappers() {
    use crate::{csp::provider::CspProvider, provider::MediaProvider};
    let proxy = serve(|request| {
        let html = r#"<div><a href="/movie/42" title="Match"><b>2</b></a></div>"#;
        match request.uri.path() {
            "/ajax/results.html" => format!("\u{feff}\n  {html}").into_response(),
            "/findAjax.html" => format!("{{\"data\":{html:?}}}").into_response(),
            _ => format!("cb({{\"data\":{html:?}}});").into_response(),
        }
    }).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "ajax-html".into());
    let mut config = catalogue_search_rules();
    for path in ["ajax/results.html", "findAjax.html", "ajax-list.html"] {
        config["搜索url"] = Value::from(format!("http://catalogue.invalid/{path}?wd={{wd}}&page={{pg}}"));
        let ext = config.to_string();
        assert!(site.supports_configured_search(&ext));
        let page = site.search("A &+", 2, &ext).await;
        if path == "ajax/results.html" {
            let items = page.unwrap().items;
            assert_eq!(items.len(), 1);
            assert_eq!(items[0].id, "/movie/42");
            assert_eq!(items[0].title, "Match");
            let api = format!("csp_{}", Xbpq::CLASS);
            let provider = CspProvider::new("search", "Example", &api, &ext, vec![], true, true).unwrap();
            assert!(provider.manifest().capabilities.search);
            assert!(!provider.with_searchable(Some(0)).manifest().capabilities.search);
        } else {
            assert!(page.unwrap_err().contains("HTML 搜索结果"));
        }
    }
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.len(), 3);
    assert!(hits.iter().all(|r| r.method == Method::GET && r.headers["user-agent"] == MOBILE_UA
        && r.uri.query() == Some("wd=A%20%26%2B&page=2")));
}

#[tokio::test]
async fn catalogue_search_ajax_refuses_unverified_redirects() {
    let proxy = serve(|_| axum::response::Redirect::permanent("https://other.invalid/ajax/results.html?wd=x").into_response()).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "ajax-redirect".into());
    let mut config = catalogue_search_rules();
    config["搜索url"] = Value::from("http://catalogue.invalid/ajax/results.html?wd={wd}");
    assert!(site.search("x", 1, &config.to_string()).await.unwrap_err().contains("308"));
    assert_eq!(proxy.hits.lock().unwrap().len(), 1);
}

#[test]
fn search_migration_preserves_exact_path_and_query_and_requires_public_https() {
    use reqwest::{header::{HeaderMap, HeaderValue, LOCATION}, StatusCode, Url};
    let src = Url::parse("https://catalogue.invalid/ajax/items.html?wd=A%20%2B&page=1").unwrap();
    let mut headers = HeaderMap::new();
    let status = StatusCode::MOVED_PERMANENTLY;
    let valid = "https://mirror.invalid/ajax/items.html?wd=A%20%2B&page=1";
    headers.insert(LOCATION, HeaderValue::from_static(valid));
    let target = permanent_target(&src, status, &headers, true).unwrap();
    assert_eq!(target.as_str(), valid);
    assert!(permanent_page_target(&src, status, &headers).is_none());
    assert!(permanent_target(&src, StatusCode::FOUND, &headers, true).is_none());
    for target in [valid.replace("items", "other"), valid.replace("page=1", "page=2"),
        valid.replace("%20", "+"), valid.replace("https://", "http://"), valid.replace("mirror.invalid", "localhost"),
        valid.replace("mirror.invalid", "127.0.0.1"), format!("{valid}#other"), format!("{valid}&extra=1")] {
        headers.insert(LOCATION, HeaderValue::from_str(&target).unwrap());
        assert!(permanent_target(&src, status, &headers, true).is_none());
    }

    let category = Url::parse("https://catalogue.invalid/list/1/1").unwrap();
    let mut category_headers = HeaderMap::new();
    category_headers.insert(LOCATION, HeaderValue::from_static("https://mirror.invalid/list/1/1"));
    assert!(confirmed_mirror(&target, &category, status, &category_headers).is_some());
    category_headers.insert(LOCATION, HeaderValue::from_static("https://another.invalid/list/1/1"));
    assert!(confirmed_mirror(&target, &category, status, &category_headers).is_none());
}

#[tokio::test]
async fn catalogue_search_rejects_ambiguous_ajax_templates_before_http() {
    let proxy = serve(|_| ITEMS.into_response()).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "ajax-reject".into());
    for url in [
        "http://other.invalid/ajax/list.html?wd={wd}", "http://catalogue.invalid/ajax?wd={wd}",
        "http://catalogue.invalid/ajax/list.json?wd={wd}", "http://catalogue.invalid/ajax/suggest.html?wd={wd}",
        "http://catalogue.invalid/find.html?wd={wd}&ajax=1", "http://catalogue.invalid/ajax.html?wd={wd};post;key=1",
    ] {
        let mut config = catalogue_search_rules();
        config["搜索url"] = Value::from(url);
        let ext = config.to_string();
        assert!(!site.supports_configured_search(&ext));
        assert!(site.search("Match", 1, &ext).await.is_err());
    }
    assert!(proxy.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn html_search_reuse_rejects_partial_or_ambiguous_rules_without_requests() {
    let proxy = serve(|_| ITEMS.into_response()).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "catalogue-search-reject".into());
    for (key, value) in [
        ("搜索模式", ""), ("搜索模式", "0"), ("搜索数组", ""), ("搜索标题", "<b>&&</b>"),
        ("搜索图片", "img=&&>"), ("搜索副标题", ""), ("搜索链接", "href=&&>"),
        ("搜索二次截取", "<main>&&</main>"), ("搜索后缀", "/json/"), ("jsid", "id"),
        ("分类模式", "0"), ("分类", ""), ("分类url", "http://catalogue.invalid/list/{cateId};;ak"),
        ("数组", "[&&]"), ("标题", ""), ("链接", "missing"), ("标题", "title=&&>||搜索--a&&b"),
        ("搜索url", "http://catalogue.invalid/ajax/suggest?wd={wd}"),
    ] {
        let mut config = catalogue_search_rules();
        config[key] = Value::from(value);
        let ext = config.to_string();
        assert!(!site.supports_configured_search(&ext), "{key}");
        assert!(site.search("Match", 1, &ext).await.is_err(), "{key}");
    }
    assert!(proxy.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn search_ua_applies_to_same_origin_html_and_suggest_only() {
    let proxy = serve(|r| match r.uri.path() {
        "/ajax/suggest" => axum::Json(serde_json::json!({"list":[]})).into_response(),
        _ => ITEMS.into_response(),
    }).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "search-ua".into());
    for mut config in [root_search_rules(), suggest_rules()] {
        config["搜索请求头"] = Value::from("user-agent$Search/1.0");
        let ext = config.to_string();
        assert!(site.supports_configured_search(&ext));
        site.search("Match", 1, &ext).await.unwrap();
    }
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.len(), 2);
    assert!(hits.iter().all(|r| r.headers["user-agent"] == "Search/1.0"));
}

#[tokio::test]
async fn search_ua_refuses_invalid_headers_before_http() {
    let proxy = serve(|_| ITEMS.into_response()).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "search-ua-reject".into());
    for mut config in [rules("http://catalogue.invalid"), root_search_rules(), suggest_rules(), catalogue_search_rules()] {
        for header in ["Custom/1.0", "User-Agent$", "Other$Value", "User-Agent$A#Other$B",
            "User-Agent$A$B", "User-Agent$A\n", "User-Agent$A\r\nOther: B", "User-Agent$A&&Other@B"] {
            config["搜索请求头"] = Value::from(header);
            let ext = config.to_string();
            assert!(!site.supports_configured_search(&ext));
            assert!(site.search("Match", 1, &ext).await.is_err());
        }
        config["搜索请求头"] = Value::Null;
        assert!(!site.supports_configured_search(&config.to_string()));
    }
    assert!(proxy.hits.lock().unwrap().is_empty());
}

fn root_search_rules() -> Value {
    let mut config = rules("http://catalogue.invalid");
    config.as_object_mut().unwrap().remove("搜索模式");
    config["主页url"] = Value::from("http://catalogue.invalid/");
    config["搜索url"] = Value::from("/find?wd={wd}");
    config
}

#[tokio::test]
async fn root_relative_search_uses_the_current_proxy_and_preserves_get_boundaries() {
    let proxy = serve(|_| ITEMS.into_response()).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    crate::csp::http_context::test_support::use_global(&store, "xbpq-root");
    let site = Xbpq::new().with_proxy(store.clone(), "xbpq-root".into());
    let mut config = root_search_rules();
    let mut secure = config.clone();
    secure["主页url"] = Value::from("https://catalogue.invalid/");
    secure["分类url"] = Value::from("https://catalogue.invalid/items/{cateId}/{catePg}");
    secure["搜索url"] = Value::from("/find/{wd}?pg={pg}");
    assert!(site.supports_configured_search(&secure.to_string()));
    let ext = config.to_string();
    assert!(site.supports_configured_search(&ext));
    let page = site.search("A & B+/{pg};post;", 1, &ext).await.unwrap();
    assert_eq!(page.items[0].id, "https://example.test/detail");
    assert_eq!(page.page_count, Some(1));
    assert!(site.search("A", 2, &ext).await.unwrap().items.is_empty());
    assert!(site.search(" ", 1, &ext).await.unwrap().items.is_empty());
    {
        let hits = proxy.hits.lock().unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].method, Method::GET);
        assert_eq!(hits[0].uri.to_string(), "http://catalogue.invalid/find?wd=A%20%26%20B%2B%2F%7Bpg%7D%3Bpost%3B");
        assert!(hits[0].body.is_empty());
    }
    let second = serve(|_| StatusCode::BAD_GATEWAY.into_response()).await;
    custom(&store, &second.url);
    config["主页url"] = Value::from("http://catalogue.invalid");
    config["搜索模式"] = Value::from("1");
    config["搜索url"] = Value::from("/find?wd={wd}&pg={pg}");
    let error = site.search("word", 2, &config.to_string()).await.unwrap_err();
    assert_eq!(error, format!("{}502", Xbpq::PAGE_HTTP_ERROR));
    assert_eq!(second.hits.lock().unwrap()[0].uri.to_string(), "http://catalogue.invalid/find?wd=word&pg=2");
    let redirect = serve(|_| axum::response::Redirect::temporary("http://other.invalid/page").into_response()).await;
    custom(&store, &redirect.url);
    assert_eq!(site.search("test", 1, &ext).await.unwrap_err(), format!("{}307", Xbpq::PAGE_HTTP_ERROR));
    assert_eq!(redirect.hits.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn root_relative_search_rejects_ambiguous_templates_before_http() {
    let proxy = serve(|_| ITEMS.into_response()).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "xbpq-reject".into());
    for (key, value) in [
        ("主页url", ""), ("主页url", "http://user@catalogue.invalid/"), ("主页url", "http://catalogue.invalid/base"),
        ("主页url", "http://catalogue.invalid/?redirect"), ("主页url", "http://catalogue.invalid/#part"),
        ("主页url", "http://other.invalid"), ("主页url", "https://catalogue.invalid"),
        ("主页url", "http://catalogue.invalid\\"), ("主页url", "http://catalogue.invalid/../"),
        ("分类url", "http://catalogue.invalid:90/list/{cateId}"), ("分类url", ""),
        ("分类url", "http://{area}catalogue.invalid/list/{cateId}"),
        ("分类url", "http://catalogue.invalid/list/{cateId};;akm0"), ("编码", "gb2312"),
        ("搜索url", "//other.invalid/?q={wd}"), ("搜索url", "/\\other.invalid/?q={wd}"),
        ("搜索url", "/search;post;q={wd}"), ("搜索url", "/search?q={wd}#part"),
        ("搜索url", "/search?q={unknown}"), ("搜索url", "find?q={wd}"),
        ("搜索url", "/ajax/suggest?wd={wd}"), ("搜索模式", "0"), ("搜索后缀", "/json/"),
        ("搜索url", "/find?wd={wd};;a"), ("搜索请求头", "Custom/1.0"), ("搜索链接前缀", "/"),
        ("ssmoshi", "0"), ("ssjiequqian", "<main>"), ("sea_twice_pre", "<main>"),
        ("search_suffix", ".html"), ("json搜索数组", "list"), ("jsid", "id"),
        ("搜索数组", ""), ("搜索标题", "invalid"), ("搜索链接", ""),
        ("搜索二次截取", "<main>&&</main>"), ("搜索链接后缀", ".html"),
    ] {
        let mut config = root_search_rules();
        config[key] = Value::from(value);
        let ext = config.to_string();
        assert!(!site.supports_configured_search(&ext), "{key}={value}");
        assert!(site.search("A", 1, &ext).await.is_err(), "{key}={value}");
    }
    let mut invalid = root_search_rules();
    invalid["搜索模式"] = Value::from(0);
    assert!(!site.supports_configured_search(&invalid.to_string()));
    let mut local = root_search_rules();
    local["主页url"] = Value::from("http://127.0.0.1");
    local["分类url"] = Value::from("http://127.0.0.1/list/{cateId}");
    assert!(!site.supports_configured_search(&local.to_string()));
    assert!(site.search("A", 1, &local.to_string()).await.is_err());
    assert!(proxy.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn root_relative_detail_preserves_catalogue_and_search_ids_and_get_encoding() {
    const ID: &str = "/detail/A%20B+1.html?label=A%26B%2B%2F&n=2";
    let proxy = serve(|request| match request.uri.path() {
        "/items/1/1" | "/find" => format!(
            "<entry><title>Match</title><url>{ID}</url></entry>"
        ).into_response(),
        _ => StatusCode::NOT_FOUND.into_response(),
    }).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store.clone(), "xbpq-detail".into());
    let ext = root_search_rules().to_string();
    let list = site.list("1", 1, &ext).await.unwrap();
    let found = site.search("Match", 1, &ext).await.unwrap();
    assert_eq!(list.items[0].id, ID);
    assert_eq!(found.items[0].id, ID);

    let details = serve(|_| DETAIL.into_response()).await;
    custom(&store, &details.url);
    let detail = site.detail(&found.items[0].id, &ext).await.unwrap();
    assert_eq!(detail.id, ID);
    assert_eq!(detail.title, "Match");
    assert_eq!(detail.episodes.len(), 1);
    assert_eq!(detail.episodes[0].id, "https://example.test/video.mp4");
    assert_eq!(proxy.hits.lock().unwrap().len(), 2);
    let hits = details.hits.lock().unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].method, Method::GET);
    assert!(hits[0].body.is_empty());
    assert_eq!(hits[0].uri.to_string(), format!("http://catalogue.invalid{ID}"));
}

#[tokio::test]
async fn root_relative_detail_rejects_ambiguous_ids_and_origins_before_http() {
    let proxy = serve(|_| DETAIL.into_response()).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "xbpq-detail-reject".into());
    let ext = root_search_rules().to_string();
    for id in [
        "detail/1", "//other.invalid/detail", "/\\other.invalid/detail", "/detail;post;a=b",
        "/detail;;a", "/detail|header", "/detail#part", "/detail/{wd}", "/de tail",
        "/de\rtail", "/detail\n", "/detail/../other", "/a%3Fb/../other", "/%2e%2E/other", "/%2fother.invalid",
        "/detail%0d%0aHeader", "/detail?q=%0a", "/detail/%xx", "/detail/%", "/detail%3Bpost%3Bq=x",
    ] {
        assert!(site.detail(id, &ext).await.is_err(), "{id:?}");
    }
    for (key, value) in [
        ("主页url", ""), ("主页url", "http://other.invalid"), ("主页url", "https://catalogue.invalid"),
        ("主页url", "http://catalogue.invalid/base"), ("主页url", "http://user@catalogue.invalid"),
        ("分类url", "http://catalogue.invalid:90/items/{cateId}"), ("分类url", "http://{area}catalogue.invalid/"),
        ("分类url", "http://catalogue.invalid/items/{cateId};;kx"), ("编码", "gb2312"), ("链接", ""),
        ("链接后缀", ".html"), ("列表链接前缀", "/site/"), ("cat_suffix", ".html"),
        ("搜索链接前缀", "/other/"), ("search_suffix", ".php"),
    ] {
        let mut config = root_search_rules();
        config[key] = Value::from(value);
        assert!(site.detail("/detail", &config.to_string()).await.is_err(), "{key}={value}");
    }
    let mut local = rules("http://127.0.0.1");
    local["主页url"] = Value::from("http://127.0.0.1/");
    assert!(site.detail("/detail", &local.to_string()).await.is_err());
    let mut malformed = root_search_rules();
    malformed["链接前缀"] = Value::from(0);
    assert!(site.detail("/detail", &malformed.to_string()).await.is_err());
    assert!(proxy.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn root_relative_detail_does_not_follow_redirects_or_override_legacy_addresses() {
    let proxy = serve(|request| match request.uri.path() {
        "/redirect" => axum::response::Redirect::temporary("http://other.invalid/detail").into_response(),
        "/error" => StatusCode::BAD_GATEWAY.into_response(),
        _ => DETAIL.into_response(),
    }).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "xbpq-detail-legacy".into());
    let mut config = root_search_rules();
    config.as_object_mut().unwrap().remove("搜索url");
    config["链接前缀"] = Value::from("");
    config["链接后缀"] = Value::from("");
    for (id, code) in [("/redirect", 307), ("/error", 502)] {
        assert_eq!(site.detail(id, &config.to_string()).await.unwrap_err(), format!("{}{code}", Xbpq::PAGE_HTTP_ERROR));
    }
    let mut no_play = config.clone();
    no_play.as_object_mut().unwrap().remove("播放链接");
    assert!(site.detail("/detail", &no_play.to_string()).await.unwrap_err().contains("没有可播地址"));
    config["链接前缀"] = Value::from("http://prefix.invalid/base");
    for id in ["/detail", "http://legacy.invalid/detail"] {
        assert_eq!(site.detail(id, &config.to_string()).await.unwrap().id, id);
    }
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.len(), 5);
    assert_eq!(hits[2].uri.to_string(), "http://catalogue.invalid/detail");
    assert_eq!(hits[3].uri.to_string(), "http://prefix.invalid/base/detail");
    assert_eq!(hits[4].uri.to_string(), "http://legacy.invalid/detail");
}

fn html_search_rules(base: &str) -> Value {
    let mut config = rules(base);
    config["搜索url"] = Value::from(format!("{base}/search;post;word={{wd}}"));
    config["搜索后缀"] = Value::from("/json-only/");
    config["搜索数组"] = Value::from("<a &&</a>");
    config["搜索标题"] = Value::from(r#"title="&&""#);
    config["搜索链接"] = Value::from(r#"href="&&""#);
    config
}

#[tokio::test]
async fn html_search_suffix_leaves_post_and_detail_ids_unchanged() {
    let server = serve(|request| match request.uri.path() {
        "/search" => format!(
            r#"<a href="http://{}/detail" title="Match"></a><a href="/relative" title="Other"></a>"#,
            request.headers["host"].to_str().unwrap()
        ).into_response(),
        "/detail" => DETAIL.into_response(),
        _ => StatusCode::NOT_FOUND.into_response(),
    }).await;
    let mut config = html_search_rules(&server.url);
    config["搜索url"] = Value::from(format!("{}/search;post;word={{wd}}&label=suggest-ajax", server.url));
    let ext = config.to_string();
    let site = Xbpq::new();
    assert!(site.supports_configured_search(&ext));
    let page = site.search("A & B", 1, &ext).await.unwrap();
    assert_eq!(page.page_count, Some(1));
    assert_eq!(page.items.len(), 2);
    assert_eq!(page.items[0].title, "Match");
    assert_eq!(page.items[0].id, format!("{}/detail", server.url));
    assert_eq!(page.items[1].id, "/relative");
    let detail = site.detail(&page.items[0].id, &ext).await.unwrap();
    assert_eq!(detail.id, page.items[0].id);
    assert!(site.search("A & B", 2, &ext).await.unwrap().items.is_empty());
    assert!(site.search(" ", 1, &ext).await.unwrap().items.is_empty());
    let hits = server.hits.lock().unwrap();
    assert_eq!(hits.len(), 2);
    assert_eq!(hits[0].method, Method::POST);
    assert_eq!(hits[0].uri.to_string(), "/search");
    assert_eq!(hits[0].headers["content-type"], "application/x-www-form-urlencoded");
    assert_eq!(form_fields(&hits[0]), vec![
        ("word".into(), "A & B".into()), ("label".into(), "suggest-ajax".into()),
    ]);
    assert_eq!(hits[1].method, Method::GET);
    assert_eq!(hits[1].uri.to_string(), "/detail");
}

#[tokio::test]
async fn html_search_suffix_accepts_opening_tag_boundaries_without_changing_ids() {
    let server = serve(|_| concat!(
        r#"<section class="tile primary"><a href="/work/9" title="One"></a><h4>One</h4></section>"#,
        r#"<section class="tile other"><a href="/work/10" title="Two"></a><h4>Two</h4></section>"#,
        r#"<article><a href="/work/11" title="Three"></a><span class='作品'>Three</span></article>"#,
    ).into_response()).await;
    let site = Xbpq::new();
    for (array, expected) in [
        (r#"<section class="tile&&<h4>"#, vec![("/work/9", "One"), ("/work/10", "Two")]),
        ("<article>&&<span class='作品'>", vec![("/work/11", "Three")]),
        ("<a &&</a>[包含:Three]", vec![("/work/11", "Three")]),
    ] {
        let mut cfg = html_search_rules(&server.url);
        cfg["搜索数组"] = Value::from(array);
        let ext = cfg.to_string();
        assert!(site.supports_configured_search(&ext), "{array}");
        let page = site.search("A & B", 1, &ext).await.unwrap();
        assert_eq!(page.items.iter().map(|r| (r.id.as_str(), r.title.as_str())).collect::<Vec<_>>(), expected);
    }
    let hits = server.hits.lock().unwrap();
    assert_eq!(hits.len(), 3);
    for request in hits.iter() {
        assert_eq!(request.uri.path(), "/search");
        assert_eq!(form_fields(request), [("word".into(), "A & B".into())]);
    }
}

#[tokio::test]
async fn html_search_suffix_rejects_ambiguous_opening_tag_boundaries_before_requests() {
    let server = serve(|_| ITEMS.into_response()).await;
    let site = Xbpq::new();
    for array in ["[&&<span>", "field&&<section>", "&&<section>", "<&&<span>", "<2&&<span>",
        r#"{"v":"<a &&<span>"#, "<!-- <a &&<span>", "<script &&<span>", "<a &&<ScRiPt>",
        "<a &&<style>", "<a &&<iframe>", "<a &&<!--comment-->", "<a &&<!doctype html>",
        "<a &&<span", "<a &&<span class='broken>", "<a &&<span onclick='f()'>", "<a &&<span/>",
        "<a &&<span>tail", "<a &&prefix<span>", "<a &&<span><div>", "<a &&<span>+tail",
        "<a &&<span>+<p>&&<div>", "<a &&<span>extra&&<div>", "<a &&<span>[包含:</x>]tail"] {
        let mut cfg = html_search_rules(&server.url);
        cfg["搜索数组"] = Value::from(array);
        let ext = cfg.to_string();
        assert!(!site.supports_configured_search(&ext), "{array}");
        assert!(site.search("A", 1, &ext).await.is_err(), "{array}");
    }
    assert!(server.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn html_search_suffix_does_not_invent_a_json_retry() {
    let server = serve(|_| "<html></html>".into_response()).await;
    let ext = html_search_rules(&server.url).to_string();
    let error = Xbpq::new().search("word", 1, &ext).await.unwrap_err();
    assert!(error.contains("切出 0 条"), "{error}");
    let hits = server.hits.lock().unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].method, Method::POST);
    assert_eq!(hits[0].uri.to_string(), "/search");
}

#[tokio::test]
async fn html_search_suffix_requires_explicit_html_rules_before_sending() {
    let server = serve(|_| ITEMS.into_response()).await;
    let site = Xbpq::new();
    for (key, value) in [
        ("搜索模式", ""), ("搜索模式", "0"), ("搜索模式", "2"),
        ("搜索数组", ""), ("搜索数组", "[&&]"), ("搜索标题", "invalid"), ("搜索链接", ""),
        ("搜索链接前缀", "/prefix/"), ("搜索链接后缀", ".html"),
        ("搜索二次截取", "<main>&&</main>"), ("搜索请求头", "Custom/1.0"),
        ("搜索url", "/Suggest?q={wd}"), ("搜索url", "/AJAX;post;word={wd}"),
        ("搜索url", "/search;post;word=fixed"),
    ] {
        let mut config = html_search_rules(&server.url);
        config[key] = if key == "搜索url" {
            Value::from(format!("{}{value}", server.url))
        } else {
            Value::from(value)
        };
        let ext = config.to_string();
        assert!(!site.supports_configured_search(&ext), "{key}={value}");
        assert!(site.search("word", 1, &ext).await.is_err(), "{key}={value}");
    }
    let mut original = rules(&server.url);
    original.as_object_mut().unwrap().remove("搜索模式");
    assert!(site.supports_configured_search(&original.to_string()));
    let mut missing_mode = html_search_rules(&server.url);
    for mode in [Value::Null, Value::from(1)] {
        missing_mode["搜索模式"] = mode;
        assert!(!site.supports_configured_search(&missing_mode.to_string()));
        assert!(site.search("word", 1, &missing_mode.to_string()).await.is_err());
    }
    missing_mode.as_object_mut().unwrap().remove("搜索模式");
    assert!(!site.supports_configured_search(&missing_mode.to_string()));
    assert!(site.search("word", 1, &missing_mode.to_string()).await.is_err());
    assert!(server.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn search_form_posts_encode_once_and_cannot_change_request_boundaries() {
    let fixture = serve(|_| ITEMS.into_response()).await;
    let mut config = rules(&fixture.url);
    config["搜索url"] = Value::from(format!(
        "{}/search;mode=full?fixed=1;post;searchword={{wd}}&page={{pg}}&token=a=b=c&dup=first&dup=last",
        fixture.url));
    let keyword = "中文 A&B+C=值;post;{pg}";
    let site = Xbpq::new();
    assert!(site.supports_configured_search(&config.to_string()));
    let page = site.search(keyword, 2, &config.to_string()).await.unwrap();
    assert_eq!(page.items[0].title, "Match");
    let hits = fixture.hits.lock().unwrap();
    assert_eq!(hits.len(), 1);
    let request = &hits[0];
    assert_eq!(request.method, Method::POST);
    assert_eq!(request.uri.path_and_query().unwrap().as_str(), "/search;mode=full?fixed=1");
    assert_eq!(request.headers["content-type"], "application/x-www-form-urlencoded");
    assert_eq!(request.headers["accept"], "*/*");
    assert_eq!(request.headers["user-agent"], DESKTOP_UA);
    assert_eq!(form_fields(request), vec![
        ("searchword".into(), keyword.into()), ("page".into(), "2".into()),
        ("token".into(), "a=b=c".into()), ("dup".into(), "last".into()),
    ]);
    assert_eq!(std::str::from_utf8(&request.body).unwrap(),
        "searchword=%E4%B8%AD%E6%96%87+A%26B%2BC%3D%E5%80%BC%3Bpost%3B%7Bpg%7D&page=2&token=a%3Db%3Dc&dup=last");
}

#[tokio::test]
async fn search_json_posts_escape_strings_and_keep_numeric_page_values() {
    let fixture = serve(|_| ITEMS.into_response()).await;
    let mut config = rules(&fixture.url);
    config["搜索url"] = Value::from(format!(
        r#"{}/search;post;{{"query":"{{wd}}","page":{{pg}},"nested":["prefix {{wd}}",true]}}"#,
        fixture.url));
    let keyword = "中文 \"A\" \\ B\n&=;post;{pg}";
    let site = Xbpq::new();
    assert!(site.supports_configured_search(&config.to_string()));
    assert_eq!(site.search(keyword, 3, &config.to_string()).await.unwrap().items.len(), 1);
    let hits = fixture.hits.lock().unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].method, Method::POST);
    assert_eq!(hits[0].uri.path(), "/search");
    assert_eq!(hits[0].headers["content-type"], "application/json");
    assert_eq!(serde_json::from_slice::<Value>(&hits[0].body).unwrap(), serde_json::json!({
        "query": keyword, "page": 3, "nested": [format!("prefix {keyword}"), true]
    }));
}

#[tokio::test]
async fn get_search_preserves_percent_encoding_and_literal_semicolon_paths() {
    let fixture = serve(|_| ITEMS.into_response()).await;
    let mut config = rules(&fixture.url);
    config["搜索url"] = Value::from(format!("{}/search;mode=full?q={{wd}}&page={{pg}}", fixture.url));
    let site = Xbpq::new();
    assert!(site.supports_configured_search(&config.to_string()));
    site.search(" A & B ", 2, &config.to_string()).await.unwrap();
    let hits = fixture.hits.lock().unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].method, Method::GET);
    assert_eq!(hits[0].uri.path_and_query().unwrap().as_str(), "/search;mode=full?q=A%20%26%20B&page=2");
    assert!(hits[0].body.is_empty());
    assert!(!hits[0].headers.contains_key("content-type"));
}

#[tokio::test]
async fn category_form_and_detail_json_use_the_same_http_path() {
    let fixture = serve(|request| match request.uri.path() {
        "/category" => ITEMS.into_response(),
        "/detail" => DETAIL.into_response(),
        _ => StatusCode::NOT_FOUND.into_response(),
    }).await;
    let mut config = rules(&fixture.url);
    config["分类url"] = Value::from(format!(
        "{}/category;post;type={{cateId}}&page={{catePg}}&pg={{pg}}&area={{area}}", fixture.url));
    assert!(matches_inline_config(&config.to_string()));
    let site = Xbpq::new();
    site.list("中文 &+={pg}", 4, &config.to_string()).await.unwrap();
    let detail = format!(r#"{}/detail;post;{{"id":"literal &={{pg}}","page":1}}"#, fixture.url);
    assert_eq!(site.detail(&detail, &config.to_string()).await.unwrap().episodes[0].id,
        "https://example.test/video.mp4");
    let hits = fixture.hits.lock().unwrap();
    assert_eq!(hits.len(), 2);
    assert_eq!(hits[0].method, Method::POST);
    assert_eq!(form_fields(&hits[0]), vec![
        ("type".into(), "中文 &+={pg}".into()), ("page".into(), "4".into()),
        ("pg".into(), "4".into()), ("area".into(), "".into()),
    ]);
    assert_eq!(hits[1].method, Method::POST);
    assert_eq!(hits[1].headers["content-type"], "application/json");
    assert_eq!(serde_json::from_slice::<Value>(&hits[1].body).unwrap(),
        serde_json::json!({"id": "literal &={pg}", "page": 1}));
}

#[tokio::test]
async fn category_json_escapes_identifiers_and_empty_filters() {
    let fixture = serve(|_| ITEMS.into_response()).await;
    let mut config = rules(&fixture.url);
    config["分类url"] = Value::from(format!(
        r#"{}/category;post;{{"type":"{{cateId}}","page":{{catePg}},"year":"{{year}}"}}"#,
        fixture.url));
    let id = "中文 \"id\" \\ \n{pg}";
    Xbpq::new().list(id, 0, &config.to_string()).await.unwrap();
    let hits = fixture.hits.lock().unwrap();
    assert_eq!(hits[0].method, Method::POST);
    assert_eq!(serde_json::from_slice::<Value>(&hits[0].body).unwrap(),
        serde_json::json!({"type": id, "page": 1, "year": ""}));
}

#[tokio::test]
async fn empty_post_and_whitespace_are_not_changed_to_get() {
    let fixture = serve(|_| ITEMS.into_response()).await;
    let mut config = rules(&fixture.url);
    config["分类url"] = Value::from(format!("  {}/category;post;   ", fixture.url));
    Xbpq::new().list("1", 1, &config.to_string()).await.unwrap();
    let hits = fixture.hits.lock().unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].method, Method::POST);
    assert_eq!(hits[0].uri.path(), "/category");
    assert!(hits[0].body.is_empty());
}

#[tokio::test]
async fn malformed_search_templates_are_rejected_before_any_http_request() {
    let fixture = serve(|_| ITEMS.into_response()).await;
    let base = &fixture.url;
    let templates = vec![
        format!("{base}/search;post;word={{wd}}&missing_equals"),
        format!("{base}/search;post;={{wd}}"),
        format!("{base}/search;post;word={{wd}}&"),
        format!(r#"{base}/search;post;{{"query":"{{wd}}",}}"#),
        format!(r#"{base}/search;post;["{{wd}}"]"#),
        format!(r#"{base}/search;post;{{"query":"{{wd}}","x":"{{unknown}}"}}"#),
        format!("{base}/search;post;word={{wd}}&x={{unknown}}"),
        format!("{base}/search?word={{wd}}&x={{unknown}}"),
        format!("{base}/search?word={{wd}}#fragment"),
        format!("{base}/search?word={{wd}};;akm0"),
        "http://user@example.test/search?word={wd}".into(),
        "ftp://example.test/search?word={wd}".into(),
        "http://{wd}.example.test/search".into(),
    ];
    let site = Xbpq::new();
    for template in templates {
        let mut config = rules(base);
        config["搜索url"] = Value::from(template.clone());
        assert!(!site.supports_configured_search(&config.to_string()), "{template}");
        assert!(site.search("word", 1, &config.to_string()).await.is_err(), "{template}");
    }
    assert!(fixture.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn malformed_category_and_detail_requests_fail_without_sending() {
    let fixture = serve(|_| ITEMS.into_response()).await;
    let site = Xbpq::new();
    for template in [
        format!("{}/category;;a;post;type=1", fixture.url),
        format!("{}/category;post;broken", fixture.url),
        format!(r#"{}/category;post;{{"id":}}"#, fixture.url),
    ] {
        let mut config = rules(&fixture.url);
        config["分类url"] = Value::from(template);
        assert!(!matches_inline_config(&config.to_string()));
        assert!(site.list("1", 1, &config.to_string()).await.is_err());
    }
    for detail in [
        format!("{}/detail;post;broken", fixture.url),
        format!("{}/detail;;akm0", fixture.url),
    ] {
        assert!(site.detail(&detail, &rules(&fixture.url).to_string()).await.is_err());
    }
    assert!(fixture.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn post_errors_keep_http_status_and_bounded_utf8_handling() {
    let fixture = serve(|request| match request.uri.path() {
        "/unavailable" => StatusCode::BAD_GATEWAY.into_response(),
        "/large" => "12345".into_response(),
        "/invalid" => vec![0xff, 0xfe].into_response(),
        _ => StatusCode::NOT_FOUND.into_response(),
    }).await;
    let site = Xbpq::new();
    let mut config = rules(&fixture.url);
    config["搜索url"] = Value::from(format!("{}/unavailable;post;word={{wd}}", fixture.url));
    assert_eq!(site.search("word", 1, &config.to_string()).await.unwrap_err(),
        format!("{}502", Xbpq::PAGE_HTTP_ERROR));
    for (path, message) in [("large", "超过大小上限"), ("invalid", "不是有效 UTF-8")] {
        let request = ContentRequest::parse(&format!("{}/{path};post;", fixture.url), ContentParams::Literal).unwrap();
        let error = site.fetch_request(request, MOBILE_UA, 4, Xbpq::PAGE_HTTP_ERROR).await.unwrap_err();
        assert!(error.contains(message), "{error}");
    }
    let hits = fixture.hits.lock().unwrap();
    assert_eq!(hits.len(), 3);
    assert!(hits.iter().all(|request| request.method == Method::POST));
}

#[tokio::test]
async fn post_requests_keep_current_proxy_policy_and_do_not_fallback() {
    let origin = serve(|_| ITEMS.into_response()).await;
    let first = serve(|_| ITEMS.into_response()).await;
    let second = serve(|_| ITEMS.into_response()).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &first.url);
    crate::csp::http_context::test_support::use_global(&store, "xbpq-post-policy");
    let site = Xbpq::new().with_proxy(store.clone(), "xbpq-post-policy".into());
    let mut config = rules(&origin.url);
    config["搜索url"] = Value::from(format!("{}/search;post;word={{wd}}", origin.url));
    let ext = config.to_string();
    site.search("A & B", 1, &ext).await.unwrap();
    custom(&store, &second.url);
    site.search("A & B", 1, &ext).await.unwrap();
    for proxy in [&first, &second] {
        let hits = proxy.hits.lock().unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].method, Method::POST);
        assert_eq!(hits[0].uri.to_string(), format!("{}/search", origin.url));
        assert_eq!(hits[0].headers["content-type"], "application/x-www-form-urlencoded");
        assert_eq!(form_fields(&hits[0]), vec![("word".into(), "A & B".into())]);
    }
    assert!(origin.hits.lock().unwrap().is_empty());
    let unused = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let unavailable = format!("http://{}", unused.local_addr().unwrap());
    drop(unused);
    custom(&store, &unavailable);
    assert!(tokio::time::timeout(Duration::from_secs(3), site.search("word", 1, &ext)).await.unwrap().is_err());
    assert!(origin.hits.lock().unwrap().is_empty(), "failed proxy must not retry directly");
    store.set(GLOBAL_PROXY, ProxyConfig::default()).unwrap();
    site.search("A & B", 1, &ext).await.unwrap();
    let hits = origin.hits.lock().unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].method, Method::POST);
    assert_eq!(form_fields(&hits[0]), vec![("word".into(), "A & B".into())]);
}

#[tokio::test]
async fn remote_rule_files_remain_get_while_content_uses_post() {
    let fixture = serve(|request| {
        if request.uri.path() == "/rules;post;literal.json" {
            let base = format!("http://{}", request.headers["host"].to_str().unwrap());
            let mut config = rules(&base);
            config["分类url"] = Value::from(format!("{base}/category;post;type={{cateId}}"));
            config.to_string().into_response()
        } else {
            ITEMS.into_response()
        }
    }).await;
    let ext = format!("{}/rules;post;literal.json", fixture.url);
    Xbpq::new().list("1", 1, &ext).await.unwrap();
    let hits = fixture.hits.lock().unwrap();
    assert_eq!(hits.len(), 2);
    assert_eq!(hits[0].method, Method::GET);
    assert_eq!(hits[0].uri.path(), "/rules;post;literal.json");
    assert!(hits[0].body.is_empty());
    assert_eq!(hits[1].method, Method::POST);
    assert_eq!(hits[1].uri.path(), "/category");
    assert_eq!(form_fields(&hits[1]), vec![("type".into(), "1".into())]);
}

#[test]
fn composite_cut_rules_use_first_matches_and_fail_closed() {
    assert_eq!(
        cut("/vod/73.html /vod/81.html", "/play/+/vod/&&.html+-1-1.html").as_deref(),
        Some("/play/73-1-1.html")
    );
    assert_eq!(
        cut_all("/vod/73.html /vod/81.html", "/play/+/vod/&&.html+-1-1.html"),
        ["/play/73-1-1.html"]
    );
    assert_eq!(
        cut("AfirstB CsecondD AotherB CnextD", "A&&B+C&&D").as_deref(),
        Some("firstsecond")
    );
    assert_eq!(
        cut("AB CsecondD", "pre+A&&B+C&&D+post").as_deref(),
        Some("presecondpost")
    );
    assert_eq!(cut("AB CD", "/play/+A&&B+C&&D+-1.html"), None);
    assert_eq!(cut("nothing", "/play/+/vod/&&.html+-1-1.html"), None);
    assert_eq!(cut("AhelloB+C", r"A&&B\+C").as_deref(), Some("hello"));
    assert_eq!(cut("L+RpayloadB", r"L\+R&&B").as_deref(), Some("payload"));

    for backslashes in 1..=4 {
        let rule = format!("A&&B{}+C", "\\".repeat(backslashes));
        let text = format!("AvalueB{}+C", "\\".repeat(backslashes - 1));
        assert_eq!(cut(&text, &rule).as_deref(), Some("value"), "{backslashes}");
    }
}

#[test]
fn cut_keyword_exclusion_filters_each_match_without_skipping_the_first_in_cut() {
    let body = "<a>推荐</a><a>第一集</a><a>网盘链接</a><a>第二集</a>";
    let exclude = "<a>&&</a>[不包含:推荐#网盘]";
    assert_eq!(cut_all(body, exclude), ["第一集", "第二集"]);
    assert_eq!(cut(body, exclude), None);
    assert_eq!(cut("<a>第一集</a>", exclude).as_deref(), Some("第一集"));
    assert_eq!(cut_all(body, "<a>&&</a>[包含:推荐#网盘]"), ["推荐", "网盘链接"]);
    assert_eq!(cut_all("{预告}{正片}{花絮}", "{&&}[不包含:预告#花絮]"), ["正片"]);
}

#[test]
fn cut_keyword_exclusion_keeps_literal_plus_and_checks_the_final_composite() {
    let body = "<a>A+B</a><a>AB</a>";
    assert_eq!(cut_all(body, "<a>&&</a>[不包含:A+B]"), ["AB"]);
    assert_eq!(cut_all(body, "<a>&&</a>[包含:A+B]"), ["A+B"]);
    assert_eq!(cut_all(body, r"<a>&&</a>[不包含:A\+B]"), ["AB"]);
    assert_eq!(cut_all(body, r"<a>&&</a>[包含:A\+B]"), ["A+B"]);
    assert_eq!(cut("AfirstB+C", r"A&&B\+C[不包含:second]").as_deref(), Some("first"));
    assert_eq!(cut_all("AfirstB AotherB", "pre+A&&B+post[不包含:other]"), ["prefirstpost"]);
    assert_eq!(cut("AfirstB", "pre+A&&B+post[不包含:firstpost]"), None);
    assert!(cut_all("AfirstB", "pre+A&&B+post[不包含:pre]").is_empty());
}

#[test]
fn cut_keyword_exclusion_rejects_ambiguous_syntax_before_advertising_selectors() {
    for spec in [
        "A&&B[不包含:]", "A&&B[不包含: ]", "A&&B[不包含:x#]", "A&&B[不包含:x##y]",
        "A&&B[不包含:x", "A&&B[不包含:x]tail", "A&&B[不包含:x][包含:y]",
        "A&&B[包含:x][不包含:y]", "A&&B[不包含:[包含:x]]", "A&&B[不包含:x[y]]",
        "A&&B[不包含:1#9-11]", "A&&B[不包含:1]", "A&&B[不包含:9-11]",
        r"A&&B[不包含:x\#y]", "A&&[不包含:x]", "A&&B[不包含:x]+other",
    ] {
        assert!(cut_pattern(spec).is_none(), "{spec}");
        assert_eq!(cut("AokB", spec), None);
        assert!(cut_all("AokB", spec).is_empty());
        let mut config = rules("http://example.test");
        config["数组"] = Value::from(spec);
        assert!(Cfg::validate_discovery_catalogue(&config.to_string()).is_err());
    }
}

#[test]
fn cut_keyword_exclusion_filters_catalogue_and_play_blocks_without_fallback() {
    let mut config = rules("http://example.test");
    config["数组"] = Value::from(r#"stui-vodlist__thumb lazyload"&&</h4>[不包含:推荐]"#);
    config["播放数组"] = Value::from("entry-content u-text-format u-clearfix&&content-template[不包含:网盘]");
    config["播放列表"] = Value::from("<ep>&&</ep>[包含:https]");
    let cfg = Cfg::parse(&config.to_string()).unwrap();
    let body = concat!(
        r#"stui-vodlist__thumb lazyload"推荐<title>Ignore</title><url>ad</url></h4>"#,
        r#"stui-vodlist__thumb lazyload"<title>Movie</title><url>film</url></h4>"#,
    );
    let rows = parse_items(&cfg, body).unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].id, "film");
    let group = |content: &str| format!("entry-content u-text-format u-clearfix{content}content-template");
    let blocked = group("网盘<ep><play>https://example.test/blocked</play></ep>");
    assert!(parse_play(&cfg, &blocked).is_empty());
    let allowed = group("<ep><play>https://example.test/ok</play></ep>");
    let episodes = parse_play(&cfg, &format!("{blocked}{allowed}"));
    assert_eq!(episodes.len(), 1);
    assert_eq!(episodes[0].id, "https://example.test/ok");
}

#[test]
fn explicit_play_array_or_list_miss_does_not_fall_back_to_a_larger_body() {
    let with_array = Cfg::parse(
        r#"{"播放数组":"<array>&&</array>","播放链接":"<link>&&</link>"}"#,
    )
    .unwrap();
    assert!(parse_play(
        &with_array,
        "<page><link>https://media.test/episode.mp4</link></page>"
    )
    .is_empty());

    let with_list = Cfg::parse(
        r#"{"播放列表":"<line>&&</line>","播放链接":"<link>&&</link>"}"#,
    )
    .unwrap();
    assert!(parse_play(
        &with_list,
        "<page><link>https://media.test/episode.mp4</link></page>"
    )
    .is_empty());

    let without_boundaries = Cfg::parse(r#"{"播放链接":"<link>&&</link>"}"#).unwrap();
    assert_eq!(
        parse_play(
            &without_boundaries,
            "<page><link>https://media.test/episode.mp4</link></page>"
        )
        .len(),
        1
    );
}

#[tokio::test]
async fn category_options_stay_in_the_rule_context_and_preserve_explicit_user_agents() {
    let server = serve(|_| ITEMS.into_response()).await;
    let site = Xbpq::new();
    let explicit = "Mozilla/5.0 Custom Desktop";
    for (options, header, expected) in [
        ("a", None, MOBILE_UA),
        ("", None, DESKTOP_UA),
        ("am0", None, MOBILE_UA),
        ("a", Some("User-Agent$Mozilla/5.0 Custom Desktop"), explicit),
        ("a", Some("User-Agent$CustomAgent/1.0"), "CustomAgent/1.0"),
        ("", Some("User-Agent$MOBILE_UA"), MOBILE_UA),
        ("", Some("手机"), MOBILE_UA),
        ("a", Some("电脑"), DESKTOP_UA),
        ("a", Some("Explicit/1.0"), "Explicit/1.0"),
    ] {
        let mut config = rules(&server.url);
        config["分类url"] = Value::from(format!(
            "{}/items/{{cateId}}/{{catePg}};;{options}", server.url));
        if let Some(header) = header {
            config["请求头"] = Value::from(header);
        }
        let ext = config.to_string();
        assert!(matches_inline_config(&ext));
        assert!(site.validate_config(&ext).is_ok());
        assert!(site.supports_configured_search(&ext));
        assert_eq!(site.home(&ext).await.unwrap().items.len(), 1);
        assert_eq!(site.search("Match", 2, &ext).await.unwrap().items.len(), 1);
        let hits = server.hits.lock().unwrap();
        let requests = &hits[hits.len() - 2..];
        assert_eq!(requests[0].uri.path(), "/items/1/1");
        assert_eq!(requests[1].uri.path_and_query().unwrap().as_str(), "/search?q=Match&page=2");
        for request in requests {
            assert_eq!(request.method, Method::GET);
            assert_eq!(request.headers["user-agent"], expected);
            assert!(!request.uri.to_string().contains(";;"));
        }
    }
    assert_eq!(server.hits.lock().unwrap().len(), 18);
}

#[tokio::test]
async fn category_options_bare_m_keeps_catalogue_and_search_requests_unchanged() {
    let server = serve(|_| ITEMS.into_response()).await;
    let site = Xbpq::new();
    for (options, header, expected) in [
        ("m", None, DESKTOP_UA),
        ("ma", None, MOBILE_UA),
        ("am", None, MOBILE_UA),
        ("ma", Some("User-Agent$CustomAgent/1.0"), "CustomAgent/1.0"),
    ] {
        let mut config = rules(&server.url);
        config["分类url"] = Value::from(format!("{}/items/{{cateId}}/{{catePg}};;{options}", server.url));
        if let Some(header) = header { config["请求头"] = Value::from(header); }
        let ext = config.to_string();
        assert_eq!(site.home(&ext).await.unwrap().items.len(), 1);
        assert_eq!(site.list("2", 3, &ext).await.unwrap().page, 3);
        assert!(site.supports_configured_search(&ext));
        assert_eq!(site.search("Match", 2, &ext).await.unwrap().items.len(), 1);
        assert!(site.play("", "/not-a-stream", &ext).await.is_err());
        let hits = server.hits.lock().unwrap();
        let requests = &hits[hits.len() - 3..];
        assert_eq!(requests.iter().map(|r| r.uri.path_and_query().unwrap().as_str()).collect::<Vec<_>>(),
            ["/items/1/1", "/items/2/3", "/search?q=Match&page=2"]);
        assert!(requests.iter().all(|r| r.method == Method::GET && r.headers["user-agent"] == expected));
    }
    assert_eq!(server.hits.lock().unwrap().len(), 12);
}

const K_ARTICLES: &str = concat!(
    r#"<article><a class="card" title="First" href="/detail/1">First</a></article>"#,
    "<h2>热门电影</h2><p>没有找到</p>",
    r#"<article><a class="card" title="Second" href="/detail/2">Second</a></article>"#,
);

fn k_rules(base: &str, options: &str) -> Value {
    let mut config = rules(base);
    config["分类url"] = Value::from(format!("{base}/items/{{cateId}}/{{catePg}};;{options}"));
    for prefix in ["", "搜索"] {
        config[format!("{prefix}数组")] = Value::from("<article>&&</article>");
        config[format!("{prefix}标题")] = Value::from(r#"title="&&""#);
        config[format!("{prefix}链接")] = Value::from(r#"href="&&""#);
    }
    config
}

#[tokio::test]
async fn category_options_k_preserve_explicit_html_rows_and_ordinary_search_titles() {
    let server = serve(|_| K_ARTICLES.into_response()).await;
    let site = Xbpq::new();
    for (options, header, expected) in [
        ("k", None, DESKTOP_UA), ("ak", None, MOBILE_UA), ("ka", None, MOBILE_UA),
        ("ka", Some("User-Agent$CustomAgent/1.0"), "CustomAgent/1.0"),
    ] {
        let mut config = k_rules(&server.url, options);
        if options == "ak" {
            config["数组"] = Value::from(r#"class="card"&&</a>"#);
            config["搜索数组"] = config["数组"].clone();
        }
        if let Some(header) = header { config["请求头"] = Value::from(header); }
        let ext = config.to_string();
        let home = site.home(&ext).await.unwrap();
        let list = site.list("2", 3, &ext).await.unwrap();
        assert!(site.supports_configured_search(&ext));
        let search = site.search("Unrelated", 2, &ext).await.unwrap();
        for items in [home.items, list.items, search.items] {
            assert_eq!(items.iter().map(|i| (i.title.as_str(), i.id.as_str())).collect::<Vec<_>>(),
                [("First", "/detail/1"), ("Second", "/detail/2")]);
        }
        let hits = server.hits.lock().unwrap();
        let requests = &hits[hits.len() - 3..];
        assert_eq!(requests.iter().map(|r| r.uri.path_and_query().unwrap().as_str()).collect::<Vec<_>>(),
            ["/items/1/1", "/items/2/3", "/search?q=Unrelated&page=2"]);
        assert!(requests.iter().all(|r| r.method == Method::GET && r.headers["user-agent"] == expected));
    }
    assert_eq!(server.hits.lock().unwrap().len(), 12);
}

#[tokio::test]
async fn category_options_k_reject_default_incomplete_and_json_rules_before_http() {
    let server = serve(|_| K_ARTICLES.into_response()).await;
    let site = Xbpq::new();
    let config = k_rules(&server.url, "k");
    let default = serde_json::json!({"分类": "Movies$1", "分类url": config["分类url"]}).to_string();
    assert!(site.home(&default).await.is_err());
    assert!(!site.supports_configured_search(&default));
    for (key, value) in [
        ("数组", r#""items":[&&]"#), ("标题", r#""title":"&&""#), ("链接", r#""url":"&&""#),
        ("数组", "<entry>&&</entry>"),
    ] {
        let mut invalid = config.clone();
        invalid[key] = Value::from(value);
        assert!(site.home(&invalid.to_string()).await.is_err(), "{key}={value}");
    }
    for key in ["数组", "标题", "链接"] {
        let mut missing = config.clone();
        missing.as_object_mut().unwrap().remove(key);
        missing["副标题"] = Value::from(r#"title="&&""#);
        let ext = missing.to_string();
        assert!(site.list("1", 1, &ext).await.is_err(), "{key}");
        assert!(site.supports_configured_search(&ext), "{key}");
    }
    for (key, value) in [
        ("搜索数组", ""), ("搜索标题", ""), ("搜索链接", ""), ("搜索模式", "0"),
        ("json搜索数组", "list"), ("搜索数组", r#""items":[&&]"#),
        ("搜索标题", r#""title":"&&""#), ("搜索链接", r#""url":"&&""#),
    ] {
        let mut invalid = config.clone();
        invalid[key] = Value::from(value);
        let ext = invalid.to_string();
        assert!(!site.supports_configured_search(&ext), "{key}={value}");
        assert!(site.search("Match", 1, &ext).await.is_err(), "{key}={value}");
    }
    for path in ["ajax", "suggest"] {
        let mut invalid = config.clone();
        invalid["搜索url"] = Value::from(format!("{}/{path}?wd={{wd}}", server.url));
        assert!(site.search("Match", 1, &invalid.to_string()).await.is_err());
    }
    assert!(server.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn category_options_k_keep_root_relative_search_and_detail_same_origin() {
    let proxy = serve(|request| match request.uri.path() {
        "/find" => K_ARTICLES.into_response(),
        "/detail/2" => DETAIL.into_response(),
        _ => axum::response::Redirect::temporary("http://other.invalid/detail").into_response(),
    }).await;
    let store = Arc::new(ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "xbpq-k".into());
    let mut config = k_rules("http://catalogue.invalid", "k");
    config.as_object_mut().unwrap().remove("搜索模式");
    config["主页url"] = Value::from("http://catalogue.invalid/");
    config["搜索url"] = Value::from("/find?wd={wd}");
    let ext = config.to_string();
    let search = site.search("A+B", 1, &ext).await.unwrap();
    assert_eq!(search.items.len(), 2);
    let detail = site.detail(&search.items[1].id, &ext).await.unwrap();
    assert_eq!(detail.id, "/detail/2");
    assert_eq!(site.detail("/redirect", &ext).await.unwrap_err(), format!("{}307", Xbpq::PAGE_HTTP_ERROR));
    assert!(site.detail("//other.invalid/detail", &ext).await.is_err());
    let mut search_only = config.clone();
    search_only.as_object_mut().unwrap().remove("数组");
    let ext = search_only.to_string();
    assert_eq!(site.search("Find", 1, &ext).await.unwrap().items.len(), 2);
    assert!(site.detail("/detail/2", &ext).await.is_err());
    config["主页url"] = Value::from("http://other.invalid/");
    assert!(site.search("Match", 1, &config.to_string()).await.is_err());
    assert!(site.detail("/detail/2", &config.to_string()).await.is_err());
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.iter().map(|r| r.uri.to_string()).collect::<Vec<_>>(), [
        "http://catalogue.invalid/find?wd=A%2BB", "http://catalogue.invalid/detail/2",
        "http://catalogue.invalid/redirect", "http://catalogue.invalid/find?wd=Find",
    ]);
}

#[tokio::test]
async fn unimplemented_rule_options_fail_at_the_catalogue_and_search_stages_without_requests() {
    let server = serve(|_| ITEMS.into_response()).await;
    let site = Xbpq::new();
    for options in ["kk", "kx", "aka", "akm0", "ax", "m1", "mm", "m00", "mm0", "m0m", "mam", "amx", "a;;k", "private-option"] {
        let config = k_rules(&server.url, options);
        let ext = config.to_string();
        assert!(site.validate_config(&ext).is_ok(), "structural validation: {options}");
        assert!(matches_inline_config(&ext), "rule structure: {options}");
        assert_eq!(site.home(&ext).await.unwrap_err(), Xbpq::CATALOGUE_OPTIONS_UNSUPPORTED);
        assert_eq!(site.list("1", 2, &ext).await.unwrap_err(), Xbpq::CATALOGUE_OPTIONS_UNSUPPORTED);
        assert!(!site.supports_configured_search(&ext));
        assert_eq!(site.search("Match", 1, &ext).await.unwrap_err(), Xbpq::SEARCH_OPTIONS_UNSUPPORTED);
    }
    assert!(server.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn category_options_and_post_instructions_cannot_be_mixed_in_either_order() {
    let server = serve(|_| ITEMS.into_response()).await;
    let site = Xbpq::new();
    for suffix in [";;a;post;type=1", ";post;type=1;;a", ";;m0;post;{}"] {
        let mut config = rules(&server.url);
        config["分类url"] = Value::from(format!("{}/category{suffix}", server.url));
        let ext = config.to_string();
        assert!(site.validate_config(&ext).is_err());
        assert!(!matches_inline_config(&ext));
        assert!(!site.supports_configured_search(&ext));
        assert_eq!(site.home(&ext).await.unwrap_err(), "XBPQ 不支持分类选项与 POST 请求指令混排");
    }
    assert!(server.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn m0_remains_a_playback_capability_limit_without_blocking_catalogue_search_or_detail() {
    let server = serve(|request| {
        if request.uri.path() == "/detail" { DETAIL.into_response() } else { ITEMS.into_response() }
    }).await;
    let site = Xbpq::new();
    for options in ["m0", "am0", "m0a"] {
        let mut config = rules(&server.url);
        config["分类url"] = Value::from(format!(
            "{}/items/{{cateId}}/{{catePg}};;{options}", server.url));
        let ext = config.to_string();
        assert!(site.validate_config(&ext).is_ok());
        assert_eq!(site.list("1", 1, &ext).await.unwrap().items.len(), 1);
        assert_eq!(site.search("Match", 1, &ext).await.unwrap().items.len(), 1);
        let detail = site.detail(&format!("{}/detail", server.url), &ext).await.unwrap();
        assert_eq!(detail.episodes[0].id, "https://example.test/video.mp4");
        assert_eq!(site.play(&detail.episodes[0].flag, &detail.episodes[0].id, &ext).await.unwrap_err(),
            Xbpq::PLAY_OPTIONS_UNSUPPORTED);
    }
    assert_eq!(server.hits.lock().unwrap().len(), 9, "play must not invent a network probe");
}

#[tokio::test]
async fn play_propagates_rule_load_errors_and_preserves_the_existing_no_m0_contract() {
    let server = serve(|_| StatusCode::BAD_GATEWAY.into_response()).await;
    let site = Xbpq::new();
    let target = "https://media.invalid/opaque?signature=a%2Fb";
    assert_eq!(site.play("", target, "not-json").await.unwrap_err(), "XBPQ 配置不是合法 JSON");
    assert_eq!(site.play("", target, &format!("{}/rules.json", server.url)).await.unwrap_err(),
        format!("{}502", Xbpq::RULE_HTTP_ERROR));
    for (options, ua) in [("", DESKTOP_UA), ("k", DESKTOP_UA), ("ak", MOBILE_UA), ("x", DESKTOP_UA)] {
        let mut config = rules(&server.url);
        config["分类url"] = Value::from(format!("{}/items;;{options}", server.url));
        let plays = site.play("", target, &config.to_string()).await.unwrap();
        assert_eq!(plays[0].url, target);
        assert_eq!(plays[0].headers[0], ("User-Agent".into(), ua.into()));
    }
    let mut config = rules(&server.url);
    config["分类url"] = Value::from(format!("{}/items;;akm0", server.url));
    assert_eq!(site.play("", target, &config.to_string()).await.unwrap_err(), Xbpq::PLAY_OPTIONS_UNSUPPORTED);
    assert_eq!(server.hits.lock().unwrap().len(), 1, "inline play retains its existing no-probe contract");
}

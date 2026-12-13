use super::*;
use super::super::http_context::test_support::serve;
use axum::response::{IntoResponse, Redirect};
use serde_json::json;

fn config(base: &str) -> Value {
    json!({"分类":"电影$1#剧集$2", "分类url":format!("{base}/list/{{cateId}}/{{catePg}}")})
}

fn card(path: &str, title: &str) -> String {
    format!(r#"<li><div><a href="{path}" title="{title}" data-original="../cover.jpg"><span>HD</span></a>
        <h3><a href="{path}">{title}</a></h3></div></li>"#)
}

#[tokio::test]
async fn paired_categories_keep_ids_and_page_requests_on_each_origin() {
    let proxy = serve(|_| (card("/movie/42", "Default")
        + "<row>ID:123;Title:Explicit;</row>").into_response()).await;
    let store = Arc::new(crate::proxy::ProxyStore::new());
    super::super::http_context::test_support::custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "paired-categories".into());
    let sparse = json!({
        "分类":"电影&剧集", "分类值":"09&A+B", "起始页":2,
        "分类url":"http://first.invalid/list/{cateId}/{catePg}[http://first.invalid/landing/{cateId}/{catePg}]"
    });
    let explicit = json!({
        "class_name":"电影&剧集", "class_value":"09&A+B",
        "分类url":"http://second.invalid/list/{cateId}/{catePg}",
        "数组":"<row>&&</row>", "标题":"Title:&&;", "链接":"ID:&&;", "播放链接":"stream=&&;"
    });
    for (cfg, title, identified) in [(sparse, "Default", false), (explicit, "Explicit", true)] {
        let ext = cfg.to_string();
        assert!(Cfg::validate_discovery_catalogue(&ext).is_ok());
        assert_eq!(matches_inline_config(&ext), identified);
        assert!(!site.supports_configured_search(&ext));
        let home = site.home(&ext).await.unwrap();
        assert_eq!(home.categories.iter().map(|c| (c.name.as_str(), c.id.as_str())).collect::<Vec<_>>(),
            [("电影", "09"), ("剧集", "A+B")]);
        assert_eq!(home.items[0].title, title);
        let list = site.list(&home.categories[1].id, 3, &ext).await.unwrap();
        assert_eq!((list.page, list.items[0].title.as_str()), (3, title));
    }
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.iter().map(|r| (r.uri.host().unwrap(), r.uri.path())).collect::<Vec<_>>(), [
        ("first.invalid", "/landing/09/2"), ("first.invalid", "/list/A+B/4"),
        ("second.invalid", "/list/09/1"), ("second.invalid", "/list/A+B/3"),
    ]);
}

#[test]
fn paired_categories_keep_legacy_pairs_and_only_expand_complete_columns() {
    for mut cfg in [json!({"分类":"A&B"}), json!({"分类":"A&B","分类值":""}),
        json!({"分类":"A&B","分类值":"*"}), json!({"class_name":"A&B","class_value":"A&B"})] {
        cfg["分类url"] = json!("https://example.test/{cateId}");
        let cfg = Cfg::parse(&cfg.to_string()).unwrap();
        assert_eq!(cfg.pairs("分类"), [("A".into(), "A".into()), ("B".into(), "B".into())]);
        assert!(cfg.uses_default_catalogue());
    }
    let single = Cfg::parse(r#"{"class_name":"A","class_value":"1"}"#).unwrap();
    assert_eq!(single.pairs("分类"), [("A".into(), "1".into())]);
    let legacy = Cfg::parse(r#"{"分类":"A$1?a=b&c=d#B$2","分类值":"3&4","类型":"A&B","分类url":"https://example.test/{cateId}"}"#).unwrap();
    assert_eq!(legacy.pairs("分类"), [("A".into(), "1?a=b&c=d".into()), ("B".into(), "2".into())]);
    assert!(legacy.pairs("类型").is_empty());
    assert!(!legacy.uses_default_catalogue());
    for key in ["数组", "未知规则", "搜索url", "跳转播放链接"] {
        let mut cfg = json!({"分类":"A&B", "分类值":"1&2", "分类url":"https://example.test/{cateId}"});
        cfg[key] = Value::Null;
        assert!(Cfg::validate_discovery_catalogue(&cfg.to_string()).is_err());
    }
}

#[tokio::test]
async fn paired_categories_keep_placeholders_out_of_authorities_but_allow_request_fields() {
    let proxy = serve(|_| card("/movie/42", "Default").into_response()).await;
    let store = Arc::new(crate::proxy::ProxyStore::new());
    super::super::http_context::test_support::custom(&store, &proxy.url);
    let site = Xbpq::new().with_proxy(store, "paired-fields".into());
    let rules = |tpl: &str| json!({"分类":"A&B", "分类值":"09&10", "分类url":tpl}).to_string();
    for tpl in ["http://{cateId}.invalid/list", "http://example.invalid:{catePg}/list",
        "http://{area}example.invalid/list", "http://%7BcateId%7D.invalid/list",
        "http:///{cateId}.invalid/list", "http://example.invalid@{cateId}.invalid/list"] {
        assert!(Cfg::validate_discovery_catalogue(&rules(tpl)).is_err());
        assert!(site.home(&rules(tpl)).await.is_err());
    }
    assert!(proxy.hits.lock().unwrap().is_empty());
    for tpl in ["http://example.invalid?q={cateId}", "http://example.invalid/list;post;id={cateId}",
        r#"http://example.invalid/list;post;{"id":"{cateId}"}"#] {
        assert!(Cfg::validate_discovery_catalogue(&rules(tpl)).is_ok());
        assert_eq!(site.home(&rules(tpl)).await.unwrap().items[0].title, "Default");
    }
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.len(), 3);
    assert_eq!(hits[0].uri.query(), Some("q=09"));
    assert_eq!(hits[1].body.as_ref(), b"id=09");
    assert_eq!(serde_json::from_slice::<Value>(&hits[2].body).unwrap(), json!({"id":"09"}));
}

#[tokio::test]
async fn paired_categories_reject_misaligned_or_unsafe_columns_before_home_requests() {
    let server = serve(|_| card("/movie/42", "Default").into_response()).await;
    let site = Xbpq::new();
    for mut cfg in [
        json!({"分类":"A","分类值":"1"}), json!({"分类":"A&B","分类值":"1"}),
        json!({"分类":"A&B","分类值":"1&2&3"}), json!({"分类":"A&&B","分类值":"1&2&3"}),
        json!({"分类":"A&B&C","分类值":"1&&3"}), json!({"分类":"A&B&","分类值":"1&2&"}),
        json!({"分类":"&B","分类值":"1&2"}), json!({"分类":"A&B","分类值":"1& "}),
        json!({"分类":"A&B","分类值":null}), json!({"分类":"A&B","分类值":[1,2]}),
        json!({"分类":"A&B","class_value":"1&2"}), json!({"class_name":"A&B","分类值":"1&2"}),
        json!({"分类":"A&B","分类值":"1&2","class_name":"C&D","class_value":"3&4"}),
        json!({"分类":"A&B","分类值":"1&2","列表分类":"C$3"}),
        json!({"class_name":"A&B","class_value":"1&2","fenlei":"C$3"}),
        json!({"class_name":false,"class_value":"1"}), json!({"class_name":"A&B","class_value":11}),
        json!({"分类":"A&B","分类值":"1&{pg}"}), json!({"分类":"A&B","分类值":"1&../2"}),
        json!({"分类":"A&B","分类值":"1&2;post;x=2"}), json!({"分类":"A&B","分类值":"1&%2F"}),
        json!({"分类":"A&B","分类值":"1&2#X$3"}), json!({"分类":"A&B","分类值":"1&*"}),
    ] {
        cfg["分类url"] = json!(format!("{}/list/{{cateId}}", server.url));
        let ext = cfg.to_string();
        assert!(Cfg::validate_discovery_catalogue(&ext).is_err(), "{ext}");
        assert!(site.home(&ext).await.is_err(), "{ext}");
    }
    assert!(server.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn default_catalogue_uses_final_page_url_and_preserves_order() {
    let server = serve(|request| match request.uri.path() {
        "/list/1/1" => Redirect::temporary("/redirect/first").into_response(),
        _ => (card("movie/42", "First &amp; Last") + &card("movie/42#top", "First &amp; Last")
            + &card("/watch/31", "Second")).into_response(),
    }).await;
    let ext = config(&server.url).to_string();
    let site = Xbpq::new();
    assert!(!matches_inline_config(&ext));
    assert!(!site.supports_configured_search(&ext));
    let home = site.home(&ext).await.unwrap();
    assert_eq!(home.items.len(), 2);
    assert_eq!(home.items[0].title, "First & Last");
    assert_eq!(home.items[0].id, format!("{}/redirect/movie/42", server.url));
    assert_eq!(home.items[0].cover, Some(format!("{}/cover.jpg", server.url)));
    assert_eq!(home.items[1].id, format!("{}/watch/31", server.url));
    let page = site.list("2", 3, &ext).await.unwrap();
    assert_eq!(page.page, 3);
    assert_eq!(page.page_count, None);
    assert_eq!(page.items[0].id, format!("{}/list/2/movie/42", server.url));
    assert_eq!(server.hits.lock().unwrap().len(), 3);
}

#[tokio::test]
async fn explicit_or_partial_selectors_never_use_defaults() {
    let server = serve(|_| (card("/movie/42", "Default")
        + "<row>ID:123;Title:Explicit;</row>").into_response()).await;
    let site = Xbpq::new();
    for key in ["数组", "标题", "链接", "图片", "二次截取", "副标题", "未知规则"] {
        let mut cfg = config(&server.url);
        cfg[key] = Value::Null;
        assert!(site.home(&cfg.to_string()).await.is_err(), "{key}");
    }
    let mut cfg = config(&server.url);
    cfg["数组"] = json!("<row>&&</row>");
    cfg["标题"] = json!("Title:&&;");
    cfg["链接"] = json!("ID:&&;");
    let home = site.home(&cfg.to_string()).await.unwrap();
    assert_eq!(home.items.len(), 1);
    assert_eq!(home.items[0].id, "123");
    assert_eq!(home.items[0].title, "Explicit");
}

#[tokio::test]
async fn default_catalogue_rejects_promotions_fake_attributes_and_inert_markup() {
    let server = serve(|_| {
        let valid = card("/movie/42", "Valid");
        let fake = card("/movie/43", "Fake").replace("title=", "data-title=");
        let promo = r#"<li><a href="/promotion/subscribe" title="Offer" data-original="/ad.jpg">Offer</a></li>"#;
        format!("<ul>{promo}{fake}<script>{valid}</script><!--{valid}--></ul>").into_response()
    }).await;
    let ext = config(&server.url).to_string();
    assert!(Xbpq::new().home(&ext).await.is_err());
}

#[test]
fn default_catalogue_accepts_html_img_and_rejects_conflicts_or_unsafe_links() {
    let base = reqwest::Url::parse("https://example.test/list/2").unwrap();
    let html = r#"<li><a href='../show/1'><img src='//images.example.test/cop.jpg' alt='Example'></a>
        <a href='/show/1'><b>Example</b></a></li>"#;
    let items = default_catalogue(&base, html).unwrap();
    assert_eq!(items[0].title, "Example");
    assert_eq!(items[0].cover.as_deref(), Some("https://images.example.test/cop.jpg"));
    for path in ["/", "/list/2", "#top", "?page=3", "//other.test/movie/1", "javascript:void(0)",
        "data:text/html,a", "/item;post;x", "/hot/show", "/read/page", "/app.js"] {
        assert!(default_catalogue(&base, &card(path, "Title")).is_err(), "{path}");
    }
    let valid = card("/show/1", "Title");
    for invalid in [String::new(), card("/show/1", "首页"), valid.replace("../cover.jpg", "http://127.0.0.1/img"),
        valid.replace("href=", "href='/other' href="), valid.replace("href=", "data-href="),
        valid.replacen("/show/1", "/show/2", 1), valid.clone() + &card("/show/1", "Other")] {
        assert!(default_catalogue(&base, &invalid).is_err());
    }
}

#[test]
fn inline_catalogue_decodes_only_the_keys_and_category_fields_once() {
    let site = Xbpq::new();
    let tpl = "https://media.example.test/movie/{cateId}/{area}/{catePg}?first=A+B&second=%2F%252B";
    for value in [format!("分类url:{tpl},分类:电影$A+B#电视剧$电视剧"),
        format!("%E5%88%86%E7%B1%BBurl:{tpl},%E5%88%86%E7%B1%BB:%E7%94%B5%E5%BD%B1$A+B#电视剧$%E7%94%B5%E8%A7%86%E5%89%A7")] {
        assert!(site.validate_config(&value).is_ok());
        let cfg = Cfg::parse_inline(&value).unwrap();
        assert_eq!(cfg.s("分类url"), Some(tpl));
        assert_eq!(cfg.s("分类"), Some("电影$A+B#电视剧$电视剧"));
        assert!(Cfg::parse(&value).is_err());
        assert!(!matches_inline_config(&value));
        for api in [concat!("csp_", "XBPQ"), "csp_UnknownAdapter"] {
            let row = json!({"api":api,"type":3,"ext":value});
            assert_eq!(crate::tvbox::remote_xbpq_rule_url(&row, "https://config.example.test/site.json"), None);
        }
    }
    let json = json!({"分类url":tpl,"分类":"A$%252F"}).to_string();
    assert_eq!(Cfg::parse_inline(&json).unwrap().s("分类"), Some("A$%252F"));
    assert!(!is_inline_catalogue("https://example.test/rules%2Fsite?value=+%25"));
}

#[test]
fn invalid_inline_catalogue_is_not_a_remote_rule_or_a_fallback_adapter() {
    let tpl = "https://example.test/{cateId}";
    for value in [format!("分类url:{tpl},分类:A$1,分类:B$2"), format!("分类url:{tpl},分类:A$1,数组:ignored"),
        format!("分类url:{tpl},分类:A$%252F"), format!("分类url:{tpl},分类:A$1%23B$2"),
        format!("分类url:{tpl},分类:A$%E7"), format!("分类url:{tpl},分类:A$../x"),
        format!("分类url:{tpl},分类:A$1#"), format!("分类:A$1,分类url:{tpl}"),
        format!("分类url:{tpl},分类:A${}", "b".repeat(MAX_CONFIG)),
        format!("分类url:{tpl}/{{unknown}},分类:A$1"), format!("分类url:{tpl}/%XZ,分类:A$1"),
        format!("分类url:{tpl};post;foo=bar,分类:A$1"), format!("分类url:{tpl}#frag,分类:A$1"),
        "分类url:https://{cateId}.example.test/a,分类:A$1".into(),
        "分类url:http://127.0.0.1/{cateId},分类:A$1".into(),
        "分类url:https://localhost/{cateId},分类:A$1".into(),
        "分类url:https://user@example.test/{cateId},分类:A$1".into(),
        "分类url:file:///tmp/{cateId},分类:A$1".into()] {
        assert!(Xbpq::new().validate_config(&value).is_err());
        assert!(!matches_inline_config(&value));
        let row = json!({"api":concat!("csp_", "XBPQ"),"type":3,"ext":value});
        assert_eq!(crate::tvbox::remote_xbpq_rule_url(&row, "https://config.example.test/site.json"), None);
    }
}

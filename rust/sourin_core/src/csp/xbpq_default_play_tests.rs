use super::*;
use super::super::http_context::test_support::serve;
use crate::csp::provider::CspProvider;
use crate::model::{MediaId, PlayRequest};
use crate::provider::MediaProvider;
use axum::response::{IntoResponse, Redirect};
use serde_json::json;

const DETAIL: &str = r##"<h1 class="title">A &amp; B <small>HD</small></h1>
    <a href="/watch/12-1-2.html">立即播放</a>
    <a data-toggle="tab" href="#group">线路一</a>
    <div id="group" class="tab-pane fade"><p>提示</p><ul class="content sort-list">
    <li><a href="/watch/12-1-0.html" title="第一集">第一集</a></li>
    <li><a href="/watch/12-1-1.html">第二集</a></li>
    </ul></div>"##;

fn script(part: u32) -> String {
    format!(r#"<script type="text/javascript">var vid='12';var vfrom="1";var vpart='{part}';
    var now="https://cdn.example.test/{part}.m3u8?a=A+B&b=%2F";var pn='player';
    var next='https://cdn.example.test/other.mp4';var nextPage='/other';</script>"#)
}

fn config(base: &str) -> Value {
    json!({"分类":"电影$1", "分类url":format!("{base}/list/{{cateId}}/{{catePg}}")})
}

#[tokio::test]
async fn provider_autoplay_and_selected_episode_only_read_the_requested_page() {
    let server = serve(|request| match request.uri.path() {
        "/work/12.html" => DETAIL.into_response(),
        "/watch/12-1-0.html" => script(0).into_response(),
        "/watch/12-1-1.html" => script(1).into_response(),
        _ => panic!("unexpected request"),
    }).await;
    let ext = config(&server.url).to_string();
    let provider = CspProvider::new("xbpq-ep", "Test", concat!("csp_", "XBPQ"), &ext, vec![], true, false).unwrap();
    let id = MediaId::new("xbpq-ep", format!("{}/work/12.html", server.url));
    let detail = provider.detail(&id).await.unwrap();
    assert_eq!(detail.title, "A & B");
    assert_eq!(detail.episodes.len(), 2);
    let second = &detail.episodes[1];
    assert_eq!(second.title, "第二集");
    assert_eq!(second.flag, "线路一");
    let first = provider.resolve(&id, &PlayRequest::default()).await.unwrap();
    assert_eq!(first[0].url, "https://cdn.example.test/0.m3u8?a=A+B&b=%2F");
    let selected = provider.resolve(&id, &PlayRequest {
        episode_id: Some(second.id.clone()), source_code: Some(second.flag.clone()),
        ..Default::default()
    }).await.unwrap();
    assert_eq!(selected[0].url, "https://cdn.example.test/1.m3u8?a=A+B&b=%2F");
    let hits = server.hits.lock().unwrap();
    assert_eq!(hits.iter().map(|r| r.uri.path()).collect::<Vec<_>>(),
        ["/work/12.html", "/work/12.html", "/watch/12-1-0.html", "/watch/12-1-1.html"]);
}

#[test]
fn grouped_episodes_reject_conflicting_work_line_and_part() {
    let base = reqwest::Url::parse("https://catalogue.example.test/work/12.html").unwrap();
    for html in [DETAIL.replace("#group", "#another"), DETAIL.replace("12-1-1", "12-2-1"),
        DETAIL.replace("12-1-1", "13-1-1"), DETAIL.replace("12-1-1", "12-1-0"),
        DETAIL.replace("/watch/", "//other.example.test/"), DETAIL.replace("sort-list", "recommend"),
        DETAIL.replace("title=\"第一集\"", "title=\"第二集\""), format!("<!-- {DETAIL} -->"),
        format!("<script>{DETAIL}</script>"), format!("{DETAIL}{DETAIL}")] {
        assert!(default_detail(&base, &html).is_none());
    }
}

#[test]
fn current_media_never_uses_next_or_ambiguous_static_fields() {
    let page = reqwest::Url::parse("https://catalogue.example.test/watch/12-1-1.html").unwrap();
    let original = script(1);
    let html = format!("<!--{}--><template>{}</template>{original}<script>var pn=run();</script>", script(0), script(0));
    assert_eq!(current_media(&page, &html).as_deref(), Some("https://cdn.example.test/1.m3u8?a=A+B&b=%2F"));
    for invalid in [script(0), original.replace("vid='12'", "vid='13'"), original.replace("vfrom=\"1\"", "vfrom=\"2\""),
        original.replace("var now=", "var previous="), original.replace("var now=", "var now='';var now="),
        original.replace("var now=", "var now=prefix+"), original.replace("var now=", "var vid='12';var now="),
        original.replace(".m3u8?", ".html?file=movie.mp4&"), original.replace("cdn.example.test", "localhost"),
        original.replace("cdn.example.test", "user@cdn.example.test"), original.replace("<script ", "<script src='other.js' "),
        format!("{original}{original}"), format!("{original}<script>now=getUrl();</script>"),
        format!("<textarea>{original}</textarea>"), "<video src='https://cdn.example.test/other.mp4'>".into()] {
        assert!(current_media(&page, &invalid).is_none());
    }
}

#[tokio::test]
async fn default_pages_preserve_explicit_rules_legacy_ids_and_option_limits() {
    let server = serve(|_| format!("{DETAIL} stream=https://cdn.example.test/explicit.mp4;").into_response()).await;
    let mut cfg = config(&server.url);
    let work = format!("{}/work/12.html", server.url);
    let site = Xbpq::new();
    let page = format!("{EPISODE_PAGE}{}/watch/12-1-0.html", server.url);
    let direct = "https://cdn.example.test/existing";
    assert_eq!(site.play("", direct, &cfg.to_string()).await.unwrap()[0].url, direct);
    let m0 = cfg.to_string().replace("{catePg}", "{catePg};;m0");
    assert_eq!(site.play("", &page, &m0).await.unwrap_err(), Xbpq::PLAY_OPTIONS_UNSUPPORTED);
    cfg["播放链接"] = json!("stream=&&;");
    assert!(site.play("", &page, &cfg.to_string()).await.is_err());
    let detail = site.detail(&work, &cfg.to_string()).await.unwrap();
    assert_eq!(detail.episodes[0].id, "https://cdn.example.test/explicit.mp4");
    assert_eq!(server.hits.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn default_pages_do_not_follow_redirects_or_request_other_origins() {
    let other = serve(|_| DETAIL.into_response()).await;
    let location = format!("{}/work/12.html", other.url);
    let server = serve(move |_| Redirect::temporary(&location).into_response()).await;
    let site = Xbpq::new();
    let ext = config(&server.url).to_string();
    for base in [&server.url, &other.url] {
        assert!(site.detail(&format!("{base}/work/12.html"), &ext).await.is_err());
        assert!(site.play("", &format!("{EPISODE_PAGE}{base}/watch/12-1-1.html"), &ext).await.is_err());
    }
    assert!(site.play("", &format!("{EPISODE_PAGE}{}/watch/12-1-1.html;post;", server.url), &ext).await.is_err());
    assert_eq!(server.hits.lock().unwrap().len(), 2);
    assert!(other.hits.lock().unwrap().is_empty());
}

fn explicit_rules() -> Value {
    json!({
        "分类":"电影$1", "主页url":"http://catalogue.invalid/",
        "分类url":"http://catalogue.invalid/list/{cateId}/{catePg}",
        "数组":"<item>&&</item>", "标题":"<h1>&&</h1>", "链接":"href=\"&&\"",
        "线路数组":"<tab>&&</tab>", "线路标题":"<name>&&</name>+【+<count>&&</count>+集】",
        "播放数组":"<group>&&</group>", "播放列表":"<a &&</a>",
        "播放链接":"href=\"&&\"", "播放标题":"<span>&&</span>", "倒序":"0"
    })
}

const EXPLICIT: &str = r#"<h1>Example</h1>
    <tab><name>A</name><count>2</count></tab><tab><name>B</name><count>1</count></tab>
    <group><a href="/watch/12-1-1.html"><span>第一集</span></a>
           <a href="/watch/12-1-2.html"><span>第二集</span></a></group>
    <group><a href="/watch/12-3-1.html"><span>第一集</span></a></group>"#;

#[tokio::test]
async fn explicit_episode_pages_preserve_lines_and_resolve_only_selected_page() {
    use super::super::http_context::test_support::custom;
    let server = serve(|request| match request.uri.path() {
        "/work/12.html" => EXPLICIT.into_response(),
        "/watch/12-1-2.html" => script(2).into_response(),
        _ => panic!("unexpected request"),
    }).await;
    let store = Arc::new(crate::proxy::ProxyStore::new());
    custom(&store, &server.url);
    let site = Xbpq::new().with_proxy(store, "xbpq-relative".into());
    let ext = explicit_rules().to_string();
    let detail = site.detail("/work/12.html", &ext).await.unwrap();
    assert_eq!(detail.id, "/work/12.html");
    assert_eq!(detail.episodes.len(), 3);
    let ep = &detail.episodes[1];
    assert_eq!(detail.episodes[0].flag, "A【2集】");
    assert_eq!(ep.flag, detail.episodes[0].flag);
    assert_eq!(ep.title, "第二集");
    assert_eq!(detail.episodes[2].flag, "B【1集】");
    let play = site.play(&ep.flag, &ep.id, &ext).await.unwrap();
    assert_eq!(play[0].url, "https://cdn.example.test/2.m3u8?a=A+B&b=%2F");
    assert_eq!(server.hits.lock().unwrap().len(), 2);
}

#[test]
fn explicit_episode_pages_reject_ambiguous_lines_and_work_ids() {
    let page = reqwest::Url::parse("http://catalogue.invalid/work/12.html").unwrap();
    let cfg = Cfg::parse(&explicit_rules().to_string()).unwrap();
    for html in [
        EXPLICIT.replace("12-1-2", "12-1-1"), EXPLICIT.replace("12-1-2", "12-2-2"),
        EXPLICIT.replace("12-3-1", "12-1-3"), EXPLICIT.replace("12-3-1", "13-3-1"),
        EXPLICIT.replace("/watch/", "//other.invalid/"), EXPLICIT.replace("12-1-2.html", "12-1-2.html?q=1"),
        EXPLICIT.replace("<tab><name>B", "<name>B"), EXPLICIT.replace("<span>第二集</span>", ""),
        format!("<script>{EXPLICIT}</script>"), format!("{EXPLICIT}{EXPLICIT}"),
    ] {
        assert!(explicit_episode_pages(&cfg, &page, &html).is_none());
    }
    let mut rule = explicit_rules();
    rule["跳转播放链接"] = json!(r#"urlDecode(Base64(var player_*url":"&&"))"#);
    let cfg = Cfg::parse(&rule.to_string()).unwrap();
    assert_eq!(explicit_page_rule(&cfg), Ok(Some(2)));
    let reordered = EXPLICIT.replace("12-1-", "12-4-");
    let eps = explicit_episode_pages(&cfg, &page, &reordered).unwrap();
    assert!(eps[0].id.ends_with("/12-4-1.html"));
    assert!(eps[2].id.ends_with("/12-3-1.html"));
    for (key, value) in [("倒序", "1"), ("播放链接前缀", "https://other.invalid"),
        ("线路数组", ""), ("跳转播放链接", "invoke(x)"), ("列表二次截取", "foo&&bar")] {
        let mut invalid = rule.clone();
        invalid[key] = json!(value);
        assert!(explicit_episode_pages(&Cfg::parse(&invalid.to_string()).unwrap(), &page, EXPLICIT).is_none());
    }
}

#[test]
fn permanent_page_targets_preserve_public_https_path_without_query() {
    use reqwest::{header::{HeaderMap, HeaderValue, LOCATION}, StatusCode, Url};
    let source = Url::parse("https://catalogue.invalid/work/12.html").unwrap();
    let valid = "https://mirror.example.test/work/12.html";
    let mut headers = HeaderMap::new();
    headers.insert(LOCATION, HeaderValue::from_static(valid));
    for code in [301, 308] {
        assert_eq!(permanent_page_target(&source, StatusCode::from_u16(code).unwrap(), &headers).unwrap().as_str(), valid);
    }
    for code in [200, 302, 303, 307, 502] {
        assert!(permanent_page_target(&source, StatusCode::from_u16(code).unwrap(), &headers).is_none());
    }
    headers.append(LOCATION, HeaderValue::from_static(valid));
    assert!(permanent_page_target(&source, StatusCode::MOVED_PERMANENTLY, &headers).is_none());
    for location in ["http://mirror.example.test/work/12.html", "https://localhost/work/12.html",
        "https://127.0.0.1/work/12.html", "https://catalogue.invalid/work/12.html", "/work/12.html",
        "https://mirror.example.test/work/13.html", "https://mirror.example.test/work/12.html?q=1",
        "https://mirror.example.test/work/12.html#x", "https://mirror.example.test:8443/work/12.html"] {
        headers.insert(LOCATION, HeaderValue::from_static(location));
        assert!(permanent_page_target(&source, StatusCode::MOVED_PERMANENTLY, &headers).is_none());
    }
}

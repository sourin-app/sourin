use super::*;
use crate::csp::http_context::test_support::{custom, serve, Request};
use axum::{http::StatusCode, response::IntoResponse};
use std::sync::Arc;

#[path = "catalog_proxy_test_support.rs"]
mod contract;

#[async_trait::async_trait]
impl contract::FixtureSite for Czsapp {
    async fn fetch(&self, url: &str) -> Result<String, String> {
        self.get(url).await
    }

    fn assert_headers(request: &Request) {
        assert_eq!(request.headers["user-agent"], UA);
        assert_eq!(request.headers["accept"], "text/html,application/xhtml+xml");
        assert_eq!(request.headers["accept-language"], "zh-CN,zh;q=0.9");
    }
}

#[tokio::test]
async fn catalog_proxy_czsapp_real_helper_preserves_policy_and_headers() {
    contract::exercise(Czsapp::new()).await;
}

#[tokio::test]
async fn catalog_proxy_czsapp_keeps_waf_error_before_generic_status_error() {
    let origin = serve(|_| "ordinary origin page".into_response()).await;
    let proxy = serve(|_| {
        (StatusCode::FORBIDDEN, "<link href=\"/.safeline/static/favicon.png\">").into_response()
    }).await;
    let store = Arc::new(crate::proxy::ProxyStore::new());
    custom(&store, &proxy.url);
    let site = Czsapp::new();
    site.set_http_context(store, "czsapp-waf");
    let error = site.get(&origin.url).await.unwrap_err();
    assert!(error.contains("上游被 WAF 拦截"));
    assert!(error.contains("HTTP 403"));
    assert!(error.contains("/.safeline/static/favicon.png"));
    assert_eq!(proxy.hits.lock().unwrap().len(), 1);
    assert!(origin.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn current_catalog_search_and_selected_episode_use_the_expected_paths() {
    use crate::{model::{MediaId, PlayRequest}, provider::MediaProvider};

    let server = serve(|request| {
        match request.uri.path() {
            "/" => r#"<ul class="navlist"><li><a href="/">首页</a></li><li><a href='/hanjutv'>韩剧</a></li>
                <li><a href="https://other.invalid/ad">广告</a></li></ul>"#.into_response(),
            "/hanjutv" | "/hanjutv/page/2" => fixture_listing().into_response(),
            "/nimasile" => {
                let url = reqwest::Url::parse(&format!("http://fixture.invalid{}", request.uri)).unwrap();
                let query: Vec<_> = url.query_pairs().collect();
                assert!(query.iter().any(|(key, value)| key == "p" && value == "2"));
                if query.iter().any(|(key, value)| key == "q" && value == "缺失") {
                    "搜索结果： <span>0</span> 条".into_response()
                } else {
                    assert!(query.iter().any(|(key, value)| key == "q" && value == "片名 & 第二集"));
                    fixture_listing().into_response()
                }
            }
            "/movie/7.html" => r#"<meta content="片名" property="og:title"><meta property="og:image" content="/detail.jpg">
                <div class="paly_list_btn"><a href="/v_play/ep1=.html">第1集</a><a href='/v_play/ep2=.html'>第2集</a>
                <a href="https://other.invalid/v_play/other.html">广告</a></div>"#.into_response(),
            "/v_play/ep2=.html" => r#"<iframe class="viframe" src="/player/py.php?x=1&amp;y=2"></iframe>"#.into_response(),
            "/v_play/ep1=.html" => r#"<iframe class="viframe" src="http://127.0.0.1:9/blocked"></iframe>"#.into_response(),
            "/player/py.php" => {
                assert_eq!(request.uri.query(), Some("x=1&y=2"));
                assert!(request.headers.contains_key("referer"));
                r#"<script>const mysvg = 'https://cdn.invalid/ep2.mp4?from=fixture&amp;case=ABC'; art.url = mysvg;</script>"#.into_response()
            }
            _ => StatusCode::NOT_FOUND.into_response(),
        }
    }).await;
    let site = Arc::new(Czsapp::new());
    let home = site.home(&server.url).await.unwrap();
    assert_eq!(home.categories.len(), 1);
    assert_eq!(home.categories[0].id, "hanjutv");
    for page in [1, 2] {
        let listed = site.list("hanjutv", page, &server.url).await.unwrap();
        assert_eq!(listed.items[0].cover.as_deref(), Some("https://cdn.invalid/list.jpg?x=1&y=2"));
    }
    assert!(site.supports_search());
    assert_eq!(site.search("片名 & 第二集", 2, &server.url).await.unwrap().items[0].id, "7");
    assert!(site.search("缺失", 2, &server.url).await.unwrap().items.is_empty());
    let detail = site.detail("7", &server.url).await.unwrap();
    assert_eq!(detail.cover.as_deref(), Some(format!("{}/detail.jpg", server.url).as_str()));
    assert_eq!(detail.episodes.len(), 2);
    assert_eq!(detail.episodes[1].title, "第2集");
    let site_provider = super::super::provider::CspProvider::for_test("test-czsapp", site.clone(), &server.url);
    let id = MediaId::new("test-czsapp", "7");
    let request = PlayRequest { episode_id: Some(detail.episodes[1].id.clone()), ..Default::default() };
    let seen = server.hits.lock().unwrap().len();
    let play = site_provider.resolve(&id, &request).await.unwrap();
    assert_eq!(play[0].url, "https://cdn.invalid/ep2.mp4?from=fixture&case=ABC");
    assert_eq!(server.hits.lock().unwrap().len(), seen + 2);
    assert!(site.play("", &detail.episodes[0].id, &server.url).await.unwrap_err().contains("未支持的嵌入地址"));
}

fn fixture_listing() -> &'static str {
    r#"<li><a href="/movie/7.html"><img src="https://cdn.invalid/list.jpg?x=1&amp;y=2" alt="片名"></a>
        <h3 class="dytit"><a href="/movie/7.html">片名</a></h3></li>"#
}

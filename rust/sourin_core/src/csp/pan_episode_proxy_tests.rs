use super::*;
use crate::csp::http_context::test_support::{custom, scratch, serve, Request};
use crate::model::{MediaId, MediaDetail};
use crate::provider::ListRequest;
use crate::state::AppState;
use axum::response::{IntoResponse, Response};
use serde_json::{json, Value};

fn video(fid: &str, name: &str) -> Value {
    json!({"fid":fid,"file_name":name,"size":1024,"dir":false,"file_type":1,
        "share_fid_token":"fixture-file-token"})
}

fn reply(request: Request, marker: &str, origin: &str, kind: PanKind, pan_share: bool, remote_library: bool) -> Response {
    let path = request.uri.path();
    let query: std::collections::HashMap<String,String> = reqwest::Url::parse(&format!("http://fixture.invalid{}", request.uri.path_and_query().unwrap())).unwrap().query_pairs().into_owned().collect();
    if path == "/subscription.json" {
        let ext = if remote_library { json!(format!("{origin}/library.json")) } else if pan_share {
            json!({"shares":{kind.code():["episodeFixture 分享夹具"]}})
        } else { json!({"site":[origin]}) };
        return axum::Json(json!({"sites":[{"key":"episode-proxy-fixture","name":"Episode fixture",
            "type":3,"api":if pan_share {"csp_PanShare"} else {"csp_PanWebShare"},"ext":ext}]})).into_response();
    }
    if path == "/library.json" {
        return axum::Json(json!({"shares":{kind.code():["episodeFixture 分享夹具"]}})).into_response();
    }
    if path.contains("/index.php/vod/show/") {
        return r#"<nav><a href="/index.php/vod/show/id/1.html">分类</a></nav><div class="module-item"><a href="/index.php/vod/detail/id/1234.html" title="片名"><img data-src="http://cover.invalid/a.jpg"></a></div>"#.into_response();
    }
    if path.contains("/index.php/vod/detail/") {
        let share = share_url(kind, "episodeFixture", "").unwrap();
        return format!(r#"<h1 class="video-info-header"><span class="page-title">片名</span></h1><div data-clipboard-text="{share}"></div>"#).into_response();
    }
    if path.contains("/page/") { return "fixture share page".into_response(); }
    if path.ends_with("/token") {
        return axum::Json(json!({"status":200,"code":0,"data":{"stoken":"fixture-stoken"}})).into_response();
    }
    if path.ends_with("/detail") {
        let folder = query.get("pdir_fid").map(String::as_str).unwrap_or("0");
        let page = query.get("_page").map(String::as_str).unwrap_or("1");
        let entries = if folder == "nested" {
            vec![video("selected-first", &format!("{marker} 第01集.mkv"))]
        } else if page == "2" {
            vec![video("selected-second", &format!("{marker} 第02集.mkv"))]
        } else {
            let mut entries: Vec<_> = (0..49).map(|i| json!({"fid":format!("txt-{i}"),
                "file_name":format!("readme-{i}.txt"),"size":1,"dir":false,"file_type":1})).collect();
            entries.push(json!({"fid":"nested","file_name":"剧集目录","dir":true,"file_type":0,"size":0}));
            entries
        };
        return axum::Json(json!({"status":200,"code":0,"data":{"list":entries}})).into_response();
    }
    panic!("unexpected fixture request: {} {}", request.method, request.uri);
}

fn check_detail(detail: &MediaDetail, marker: &str, kind: PanKind) {
    assert_eq!(detail.episodes.len(), 2, "all pages and nested folders must expand into videos");
    for (episode, fid, title) in [
        (&detail.episodes[0], "selected-first", format!("剧集目录/{marker} 第01集.mkv")),
        (&detail.episodes[1], "selected-second", format!("{marker} 第02集.mkv")),
    ] {
        let reference = decode_file_id(&episode.id).expect("real stable selected-file id");
        assert_eq!(reference.fid, fid);
        assert_eq!(reference.kind, kind.code());
        assert_eq!(reference.share_id, "episodeFixture");
        assert_eq!(episode.title, title);
    }
}

async fn imported_detail(kind: PanKind, pan_share: bool, remote_library: bool, switch_midway: bool) {
    let _serial = crate::csp::pan_drive::FIXTURE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let origin = serve(move |request| reply(request, "origin", "", kind, pan_share, remote_library)).await;
    let base = origin.url.clone();
    let second = serve(move |request| reply(request, "second", &base, kind, pan_share, remote_library)).await;
    let switch = std::sync::Arc::new(std::sync::Mutex::new(None::<std::sync::Arc<crate::proxy::ProxyStore>>));
    let changing = switch.clone();
    let next_proxy = second.url.clone();
    let base = origin.url.clone();
    let first = serve(move |request| {
        if request.uri.path().contains("/checker/") && request.uri.path().ends_with("/token") {
            if let Some(store) = changing.lock().unwrap().take() { custom(&store, &next_proxy); }
        }
        reply(request, "first", &base, kind, pan_share, remote_library)
    }).await;
    let mut endpoints = crate::pan_check::PanEndpoints::default();
    endpoints.quark_page = format!("{}/checker/quark/page", origin.url);
    endpoints.quark_token = format!("{}/checker/quark/token", origin.url);
    endpoints.quark_detail = format!("{}/checker/quark/detail", origin.url);
    endpoints.uc_page = format!("{}/checker/uc/page", origin.url);
    endpoints.uc_token = format!("{}/checker/uc/token", origin.url);
    endpoints.uc_detail = format!("{}/checker/uc/detail", origin.url);
    let checker = Box::leak(Box::new(PanChecker::with_endpoints(endpoints)));
    let _checker = crate::pan_check::override_global_checker_for_tests(checker);
    let _bases = crate::csp::pan_drive::debug_override_api_bases(vec![
        ("drive-pc.quark.cn".into(), origin.url.clone()), ("pc-api.uc.cn".into(), origin.url.clone())]);
    let dir = scratch("episode-proxy");
    let state = AppState::bootstrap(dir.clone()).await.unwrap();
    custom(&state.proxy, &first.url);
    let imported = crate::tvbox::import_tvbox_config(&state,"http://episode-fixture.invalid/subscription.json").await.unwrap();
    let row = &imported["imported"][0];
    assert!(row["probeFailed"].is_null(), "{imported}");
    let id = row["id"].as_str().unwrap().to_string();
    let provider = state.registry.get(&id).unwrap();
    let native = if pan_share {
        provider.list(ListRequest {category_id:kind.code().into(),page:1,..Default::default()})
            .await.unwrap().items[0].id.native.clone()
    } else { "1234".into() };
    let media = MediaId {provider:id.clone(),native};
    if switch_midway { *switch.lock().unwrap() = Some(state.proxy.clone()); }
    check_detail(&provider.detail(&media).await.unwrap(), "first", kind);
    if switch_midway {
        assert!(switch.lock().unwrap().is_none(), "policy switch must run inside the precheck");
        assert!(second.hits.lock().unwrap().is_empty(), "in-flight listing keeps original route");
    }
    let before = first.hits.lock().unwrap().len();
    custom(&state.proxy, &second.url);
    check_detail(&provider.detail(&media).await.unwrap(), "second", kind);
    assert_eq!(first.hits.lock().unwrap().len(), before);
    drop(provider);
    drop(state);
    let restored = AppState::bootstrap(dir.clone()).await.unwrap();
    check_detail(&restored.registry.get(&id).unwrap().detail(&media).await.unwrap(), "second", kind);
    assert!(origin.hits.lock().unwrap().is_empty(), "no direct precheck/listing requests");
    // Broken policy must not retry a reachable origin. PanShare reports the
    // failure; the catalog retains its original unresolved share candidate.
    let unavailable = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let dead_url = format!("http://{}", unavailable.local_addr().unwrap());
    drop(unavailable);
    custom(&restored.proxy, &dead_url);
    let result = restored.registry.get(&id).unwrap().detail(&media).await;
    assert!(result.is_err(), "broken catalog or internal share request must fail");
    assert!(origin.hits.lock().unwrap().is_empty(), "failed proxy must not be bypassed");
    for fixture in [&first, &second] {
        let hits = fixture.hits.lock().unwrap();
        assert!(hits.iter().any(|r| r.uri.path().contains("/checker/")));
        assert!(hits.iter().any(|r| r.uri.query().unwrap_or("").contains("_page=2")));
        assert!(hits.iter().any(|r| r.uri.query().unwrap_or("").contains("pdir_fid=nested")));
        assert!(hits.iter().all(|r| !r.uri.path().ends_with("/save") && !r.uri.path().ends_with("/delete")));
    }
}

#[tokio::test(flavor="current_thread")]
async fn imported_quark_catalog_detail_routes_all_pages_and_restore() { imported_detail(PanKind::Quark,false,false,false).await; }
#[tokio::test(flavor="current_thread")]
async fn imported_uc_catalog_detail_routes_all_pages_and_restore() { imported_detail(PanKind::Uc,false,false,false).await; }
#[tokio::test(flavor="current_thread")]
async fn imported_quark_share_detail_routes_internal_helpers() { imported_detail(PanKind::Quark,true,false,false).await; }
#[tokio::test(flavor="current_thread")]
async fn imported_uc_share_detail_routes_internal_helpers() { imported_detail(PanKind::Uc,true,false,false).await; }

#[tokio::test(flavor="current_thread")]
async fn imported_share_remote_library_keeps_global_policy() { imported_detail(PanKind::Quark,true,true,false).await; }
#[tokio::test(flavor="current_thread")]
async fn imported_quark_listing_keeps_one_revision_across_precheck_and_pages() { imported_detail(PanKind::Quark,true,false,true).await; }
#[tokio::test(flavor="current_thread")]
async fn imported_uc_listing_keeps_one_revision_across_precheck_and_pages() { imported_detail(PanKind::Uc,false,false,true).await; }


fn playback_reply(request: Request, marker: &str, video_fallback: bool) -> Response {
    playback_reply_with_download(request, marker, video_fallback, None)
}

fn playback_reply_with_download(
    request: Request,
    marker: &str,
    video_fallback: bool,
    download_url: Option<&str>,
) -> Response {
    let path = request.uri.path();
    let body: Value = serde_json::from_slice(&request.body).unwrap_or(Value::Null);
    let value = if path.contains("/page/") { return "fixture page".into_response(); }
    else if path.ends_with("/token") { json!({"status":200,"code":0,"data":{"stoken":"fixture-token"}}) }
    else if path.ends_with("/detail") { json!({"status":200,"code":0,"data":{"list":[
        video("selected-first", "第01集.mkv"), video("selected-second", "第02集.mkv")
    ]}}) }
    else if path.ends_with("/file/sort") { json!({"code":0,"data":{"list":[]}}) }
    else if path.ends_with("/file") { json!({"code":0,"data":{"fid":body["file_name"]}}) }
    else if path.ends_with("/save") {
        assert_eq!(body["fid_list"][0], "selected-second", "selected identity reaches the transfer");
        json!({"status":200,"code":0,"data":{"task_id":"transfer"}})
    }
    else if path.ends_with("/task") { json!({"status":200,"code":0,"data":{"status":2,"save_as":{"save_as_top_fids":["COPIED-SECOND"]}}}) }
    else if path.ends_with("/acquire_dl_token") {
        if download_url.is_none() {
            return axum::http::StatusCode::SERVICE_UNAVAILABLE.into_response();
        }
        return (
            [("set-cookie", "__puus=fixture-media-access; Path=/")],
            axum::Json(json!({"status":200,"code":0,"data":{"token":"fixture-download-token"}})),
        ).into_response();
    }
    else if path.ends_with("/download") {
        assert_eq!(body["fids"], json!(["COPIED-SECOND"]));
        if download_url.is_some() {
            assert_eq!(body["token"], "fixture-download-token");
            assert!(request.headers["cookie"].to_str().unwrap().contains("__puus=fixture-media-access"));
        }
        if video_fallback { json!({"code":23018,"message":"download file size limit"}) }
        else {
            let url = download_url.map(str::to_owned)
                .unwrap_or_else(|| format!("https://{marker}.invalid/selected.mp4"));
            json!({"code":0,"data":[{"download_url":url}]})
        }
    }
    else if path.ends_with("/file/v2/play") {
        assert_eq!(body["fid"], "COPIED-SECOND");
        json!({"code":0,"data":{"default_resolution":"normal","video_list":[{
            "resolution":"normal","accessable":true,"trans_status":"success",
            "video_info":{"url":format!("https://{marker}.invalid/selected.m3u8")}
        }]}})
    }
    else if path.ends_with("/delete") { json!({"code":0}) }
    else { panic!("unexpected playback route {} {}",request.method,request.uri); };
    axum::Json(value).into_response()
}

async fn selected_playback_routes(kind: PanKind, video_fallback: bool, switch_midway: bool) {
    use crate::provider::MediaProvider;
    use crate::csp::pan_playback_guard as guard;
    use crate::csp::pan_drive;
    let _serial = pan_drive::FIXTURE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let _credentials = crate::pan_auth::debug_override_credentials(vec![crate::pan_auth::PanCredential {
        kind, account:"fixture".into(),cookie:"fixture=selected-playback".into(),saved_at:0,expires_at:None
    }]);
    let origin = serve(move |request| playback_reply(request,"origin",video_fallback)).await;
    let second = serve(move |request| playback_reply(request,"second",video_fallback)).await;
    let switch = std::sync::Arc::new(std::sync::Mutex::new(None::<std::sync::Arc<crate::proxy::ProxyStore>>));
    let changing = switch.clone();
    let next = second.url.clone();
    let first = serve(move |request| {
        if request.uri.path().contains("/checker/") && request.uri.path().ends_with("/token") {
            if let Some(store) = changing.lock().unwrap().take() { custom(&store,&next); }
        }
        playback_reply(request,"first",video_fallback)
    }).await;
    let mut endpoints = crate::pan_check::PanEndpoints::default();
    endpoints.quark_page = format!("{}/checker/quark/page", origin.url);
    endpoints.quark_token = format!("{}/checker/quark/token", origin.url);
    endpoints.quark_detail = format!("{}/checker/quark/detail", origin.url);
    endpoints.uc_page = format!("{}/checker/uc/page", origin.url);
    endpoints.uc_token = format!("{}/checker/uc/token", origin.url);
    endpoints.uc_detail = format!("{}/checker/uc/detail", origin.url);
    let checker = Box::leak(Box::new(PanChecker::with_endpoints(endpoints)));
    let _checker = crate::pan_check::override_global_checker_for_tests(checker);
    let _bases = pan_drive::debug_override_api_bases(vec![
        ("drive-pc.quark.cn".into(),origin.url.clone()),("pc-api.uc.cn".into(),origin.url.clone())]);
    let store = std::sync::Arc::new(crate::proxy::ProxyStore::new());
    custom(&store,&first.url);
    let provider = crate::csp::provider::CspProvider::new("fixture-playback", "fixture", "csp_PanShare", "{}", vec![], true,false).unwrap().with_proxy(store.clone());
    let consumer = format!("route-{}-{video_fallback}-{switch_midway}",kind.code());
    let owner = guard::PlaybackOwner {consumer:consumer.clone(),generation:1};
    let mut req = crate::model::PlayRequest::default();
    req.episode_id = Some(encode_file_id(kind,"episodeFixture","","selected-second"));
    req.episode_title = Some("第02集".into());
    req.extra = Some(json!({"play_consumer":consumer,"play_generation":1}));
    let media = MediaId::new("fixture-playback","fixture");
    if switch_midway { *switch.lock().unwrap() = Some(store.clone()); }
    let plays = provider.resolve(&media,&req).await.unwrap();
    let expected_streams = if video_fallback { 1 } else { 2 };
    assert_eq!(plays.len(), expected_streams);
    assert!(plays[0].url.starts_with("https://first.invalid/"),"full selected playback must use configured proxy: {}",plays[0].url);
    assert!(origin.hits.lock().unwrap().is_empty(),"no direct precheck/list/transfer/download");
    assert!(second.hits.lock().unwrap().is_empty(),"in-flight policy snapshot must survive a settings change");
    if switch_midway { assert!(switch.lock().unwrap().is_none()); }
    let requests = first.hits.lock().unwrap().clone();
    for suffix in ["/token","/detail","/save","/task","/download"] {
        assert!(requests.iter().any(|r| r.uri.path().ends_with(suffix)),"missing {suffix}");
    }
    assert!(requests.iter().any(|r| r.uri.path().ends_with("/file/v2/play")));
    // A subsequent operation takes the new policy; do not re-use the old one.
    custom(&store,&second.url);
    req.extra = Some(json!({"play_consumer":owner.consumer,"play_generation":2}));
    let before = first.hits.lock().unwrap().len();
    assert!(provider.resolve(&media,&req).await.unwrap()[0].url.starts_with("https://second.invalid/"));
    assert_eq!(first.hits.lock().unwrap().len(),before);
    assert!(second.hits.lock().unwrap().iter().any(|r|r.uri.path().ends_with("/delete")),"prior generation cleanup uses next operation route");
    let dead = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let unavailable = format!("http://{}",dead.local_addr().unwrap()); drop(dead);
    custom(&store,&unavailable);
    req.extra = Some(json!({"play_consumer":owner.consumer,"play_generation":3}));
    assert!(provider.resolve(&media,&req).await.is_err());
    assert!(origin.hits.lock().unwrap().is_empty(),"failed proxy must not fall back to origin");
}

#[tokio::test]
async fn pansou_import_search_detail_and_play_second_episode() {
    pan_search_import_detail_and_play_second_episode("csp_PanSou", "pansouUrl").await;
}

#[tokio::test]
async fn mipansou_import_search_detail_and_play_second_episode() {
    pan_search_import_detail_and_play_second_episode("csp_Mipansou", "site").await;
}

#[tokio::test]
async fn juheso_import_search_detail_and_play_second_episode() {
    pan_search_import_detail_and_play_second_episode("csp_JuheSo", "site").await;
}

#[tokio::test]
async fn seed_hub_import_recover_mirror_and_play_selected_share_file() {
    use crate::csp::pan_drive;
    use axum::http::StatusCode;
    let _serial = pan_drive::FIXTURE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let _credentials = crate::pan_auth::debug_override_credentials(vec![crate::pan_auth::PanCredential {
        kind: PanKind::Quark, account: "fixture".into(), cookie: "fixture=seedhub".into(),
        saved_at: 0, expires_at: None,
    }]);
    let observed_media = std::env::var("SOURIN_SEEDHUB_FIXTURE_MEDIA_URL").ok();
    if let Some(value) = &observed_media {
        let address = reqwest::Url::parse(value).unwrap();
        assert_eq!(address.scheme(), "http");
        assert_eq!(address.host_str(), Some("127.0.0.1"));
        assert_eq!(address.path(), "/selected-second.mp4");
        assert_eq!(address.query(), None);
    }
    let download_url = observed_media.clone();
    let catalog = r#"<li><a href="/categories/1/movies/">电影</a></li>
        <li class="sidebar-sub-header"><a href="/categories/1/types/7/movies/">剧情</a></li>
        <div class="cover-container"><div class="cover"><a href="/movies/42/" title="夹具">
        <img alt="夹具" src="/cover.png"></a></div></div><div class="page-nav"><a href="?page=3">3</a></div>"#;
    let proxy = serve(move |request| {
        let path = request.uri.path();
        let mirror = request.uri.host().unwrap_or_default();
        if mirror == "bad-seed.invalid" { return "<html>maintenance</html>".into_response(); }
        if mirror == "good-seed.invalid" {
            return match path {
                "/" | "/categories/1/types/7/movies/" | "/s/%E5%A4%B9%E5%85%B7/" => catalog.into_response(),
                "/movies/42/" => r#"<h1 id="cover">夹具</h1><div class="cover-container"><img src="../../cover.png"></div>
                    <ul class="pan-links"><li><a data-link="pan.quark.cn" href="/link_start/?redirect_to=pan_id_1">第01集</a></li>
                    <li><a data-link="pan.quark.cn" href="/link_start/?redirect_to=pan_id_2&amp;movie_title=x">第02集</a></li></ul>"#.into_response(),
                "/link_start/" if request.uri.query() == Some("redirect_to=pan_id_22") =>
                    r#"<a href="https://pan.quark.cn/s/episodeFixture" class="direct-pan">网盘</a>"#.into_response(),
                "/link_start/" => {
                    assert_eq!(request.uri.query(), Some("redirect_to=pan_id_2&movie_title=x"));
                    assert_eq!(request.headers["referer"], "http://good-seed.invalid/");
                    (StatusCode::FOUND, [("location", "/link_start/?redirect_to=pan_id_22")]).into_response()
                }
                _ => StatusCode::NOT_FOUND.into_response(),
            };
        }
        playback_reply_with_download(request, "seedhub-media", false, download_url.as_deref())
    }).await;
    let endpoints = crate::pan_check::PanEndpoints {
        quark_page: "http://quark-check.invalid/checker/page".into(),
        quark_token: "http://quark-check.invalid/checker/token".into(),
        quark_detail: "http://quark-check.invalid/checker/detail".into(),
        ..Default::default()
    };
    let checker = Box::leak(Box::new(PanChecker::with_endpoints(endpoints)));
    let _checker = crate::pan_check::override_global_checker_for_tests(checker);
    let _bases = pan_drive::debug_override_api_bases(vec![
        ("drive-pc.quark.cn".into(), "http://quark-drive.invalid".into()),
    ]);
    let data = scratch("seedhub-import");
    let state = AppState::bootstrap(data.clone()).await.unwrap();
    custom(&state.proxy, &proxy.url);
    let config = json!({"sites":[
        {"key":"seedhub-fixture","name":"SeedHub fixture","type":3,"api":"csp_SeedHub","searchable":1,
         "ext":{"site":["http://bad-seed.invalid", "http://good-seed.invalid"]}},
        {"key":"seedhub-pending","name":"SeedHub pending","type":3,"api":"csp_SeedHub"}
    ]});
    let imported = crate::tvbox::import_tvbox_config(&state, &config.to_string()).await.unwrap();
    assert_eq!(imported["imported"][0]["categories"], 2, "{imported}");
    assert_eq!(imported["skipped"][0]["stage"], "config", "{imported}");
    let id = imported["imported"][0]["id"].as_str().unwrap();
    drop(state);
    let state = AppState::bootstrap(data).await.unwrap();
    custom(&state.proxy, &proxy.url);
    let provider = state.registry.get(id).unwrap();
    let listing = provider.list(ListRequest { category_id: "1/types/7".into(), page: 2, ..Default::default() }).await.unwrap();
    assert_eq!(listing.page_count, Some(3));
    let found = provider.search("夹具", 2).await.unwrap();
    let media = &found.items[0].id;
    let detail = provider.detail(media).await.unwrap();
    assert_eq!(detail.title, "夹具");
    assert_eq!(detail.cover, found.items[0].cover);
    let episode = &detail.episodes[1];
    assert_eq!(episode.title, "第02集");
    assert!(episode.id.starts_with("http://good-seed.invalid/"));
    let request = crate::model::PlayRequest {
        episode_id: Some(episode.id.clone()), episode_title: Some(episode.title.clone()),
        episode_order: Some(2), source_code: Some(episode.flag.clone()), ..Default::default()
    };
    let streams = provider.resolve(media, &request).await.unwrap();
    assert_eq!(streams.len(), 2);
    let stream = &streams[0];
    assert_eq!(stream.url, observed_media.as_deref().unwrap_or("https://seedhub-media.invalid/selected.mp4"));
    let hits = proxy.hits.lock().unwrap();
    assert!(hits.iter().any(|r| r.uri.host() == Some("bad-seed.invalid")));
    assert!(hits.iter().any(|r| r.uri.path().ends_with("/download")));
    if observed_media.is_some() {
        let receipt = json!({"episode":episode.title, "shareFileId":"selected-second",
            "copiedFileId":"COPIED-SECOND", "url":stream.url, "headers":stream.headers});
        println!("SEEDHUB_FIXTURE_RESOLVED {receipt}");
    }
}

async fn pan_search_import_detail_and_play_second_episode(api: &'static str, ext_key: &'static str) {
    use crate::csp::pan_drive;
    let mipan = api == "csp_Mipansou";
    let search_path = if api == "csp_JuheSo" { "/prefix/api/search.php" } else { "/prefix/api/search" };
    let keyword = if mipan { "验收\"第二集" } else { "验收" };
    let _serial = pan_drive::FIXTURE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let _credentials = crate::pan_auth::debug_override_credentials(vec![crate::pan_auth::PanCredential {
        kind: PanKind::Quark, account: "fixture".into(), cookie: "fixture=pansou".into(),
        saved_at: 0, expires_at: None,
    }]);
    let proxy = serve(move |request| match request.uri.path() {
        "/subscription.json" => axum::Json(json!({"sites":[
            {"key":"pansou-configured", "name":"网盘搜索夹具", "type":3, "api":api,
             "searchable":1, "ext":{(ext_key):"http://pansou-fixture.invalid/prefix"}},
            {"key":"pansou-missing", "name":"网盘搜索缺配置", "type":3, "api":api, "searchable":1}
        ]})).into_response(),
        "/prefix/api/token" => {
            assert!(mipan && request.method.as_str() == "GET");
            assert!(!request.headers.contains_key("x-mipan-token"));
            axum::Json(json!({"token":"fixture-mipan", "ttl":60})).into_response()
        }
        path if path == search_path => {
            if mipan {
                assert_eq!(request.method.as_str(), "POST");
                assert_eq!(serde_json::from_slice::<Value>(&request.body).unwrap()["kw"], keyword);
                match request.headers.get("x-mipan-token") {
                    None => return (axum::http::StatusCode::UNAUTHORIZED,
                        axum::Json(json!({"error":"token_required"}))).into_response(),
                    Some(token) => assert_eq!(token, "fixture-mipan"),
                }
            } else {
                assert_eq!(request.method.as_str(), "GET");
                assert!(request.uri.query().unwrap().contains("kw=%E9%AA%8C%E6%94%B6"));
                if api == "csp_JuheSo" {
                    assert!(request.uri.query().unwrap().ends_with("&format=merged&page_size=50&page=1"));
                }
            }
            axum::Json(json!({"code":200,"data":{"merged_by_type":{"quark":[
                {"url":"https://pan.quark.cn/s/episodeFixture", "note":"盘搜验收"}
            ]}}})).into_response()
        }
        _ => playback_reply(request, "pansou-media", false),
    }).await;
    let endpoints = crate::pan_check::PanEndpoints {
        quark_page: "http://quark-check.invalid/checker/page".into(),
        quark_token: "http://quark-check.invalid/checker/token".into(),
        quark_detail: "http://quark-check.invalid/checker/detail".into(),
        ..Default::default()
    };
    let checker = Box::leak(Box::new(PanChecker::with_endpoints(endpoints)));
    let _checker = crate::pan_check::override_global_checker_for_tests(checker);
    let _bases = pan_drive::debug_override_api_bases(vec![
        ("drive-pc.quark.cn".into(), "http://quark-drive.invalid".into()),
    ]);
    let data = scratch("pansou-import");
    let state = AppState::bootstrap(data.clone()).await.unwrap();
    custom(&state.proxy, &proxy.url);
    let report = crate::tvbox::import_tvbox_config(&state, "http://pansou-fixture.invalid/subscription.json")
        .await.unwrap();
    assert_eq!(report["imported"].as_array().unwrap().len(), 1, "{report}");
    assert!(report["skipped"].as_array().unwrap().iter().any(|row|
        row["name"] == "网盘搜索缺配置" && row["reason"].as_str().unwrap().contains(ext_key)), "{report}");
    let id = report["imported"][0]["id"].as_str().unwrap();
    let restored = AppState::bootstrap(data).await.unwrap();
    custom(&restored.proxy, &proxy.url);
    let provider = restored.registry.get(id).unwrap();
    assert!(provider.manifest().capabilities.search);
    assert!(!provider.manifest().capabilities.vod);
    let result = provider.search(keyword, 1).await.unwrap();
    let media = &result.items[0].id;
    let detail = provider.detail(media).await.unwrap();
    assert_eq!(detail.title, "盘搜验收");
    assert_eq!(detail.cover, result.items[0].cover);
    assert_eq!(detail.episodes.len(), 2);
    let selected = &detail.episodes[1];
    assert_eq!(selected.title, "第02集.mkv");
    let request = crate::model::PlayRequest {
        episode_id: Some(selected.id.clone()), episode_title: Some(selected.title.clone()),
        source_code: Some(selected.flag.clone()), ..Default::default()
    };
    let streams = provider.resolve(media, &request).await.unwrap();
    assert_eq!(streams[0].url, "https://pansou-media.invalid/selected.mp4");
    let hits = proxy.hits.lock().unwrap();
    assert!(hits.iter().any(|r| r.uri.path().ends_with("/download")));
    let search_requests: Vec<_> = hits.iter().filter(|r| r.uri.path().starts_with("/prefix/api/")
        ).map(|r| (r.uri.path(), r.headers.contains_key("x-mipan-token"))).collect();
    if mipan {
        assert_eq!(search_requests, [("/prefix/api/search", false), ("/prefix/api/token", false),
            ("/prefix/api/search", true)]);
    } else {
        assert_eq!(search_requests, [(search_path, false)]);
    }
}

#[tokio::test(flavor="current_thread")]
async fn selected_quark_playback_routes_transfer_download_and_next_operation_cleanup() { selected_playback_routes(PanKind::Quark,false,false).await; }
#[tokio::test(flavor="current_thread")]
async fn selected_uc_playback_keeps_proxy_snapshot_until_download() { selected_playback_routes(PanKind::Uc,false,true).await; }
#[tokio::test(flavor="current_thread")]
async fn selected_quark_playback_video_fallback_keeps_selected_fid_and_proxy_snapshot() { selected_playback_routes(PanKind::Quark,true,true).await; }


fn foreign_playback_reply(request: Request, kind: PanKind, marker: &str) -> Response {
    let path = request.uri.path();
    let value = if kind == PanKind::Xunlei {
        match (request.method.as_str(),path) {
            ("GET","/drive/v1/share") => json!({"share_status_text":"OK","pass_code_token":"pctok","files":[{"id":"selected","name":"EP02.mkv","size":123,"kind":"drive#file"}]}),
            ("POST","/drive/v1/files") => json!({"file":{"id":"owned-proxy-directory","kind":"drive#folder"}}),
            ("POST","/drive/v1/share/restore") => {
                let body: Value = serde_json::from_slice(&request.body).unwrap();
                assert_eq!(body["file_ids"],json!(["selected"]));
                assert_eq!(body["parent_id"],"owned-proxy-directory");
                json!({"restore_status":"RESTORE_COMPLETE"})
            }
            ("GET","/drive/v1/files") => json!({"files":[{"id":"copy","name":"EP02.mkv","size":123,"kind":"drive#file"}]}),
            ("GET","/drive/v1/files/copy") => json!({"id":"copy","web_content_link":format!("https://{marker}.invalid/selected.mp4")}),
            ("DELETE","/drive/v1/files/owned-proxy-directory") => json!({}),
            _ => panic!("unexpected xunlei path {} {path}",request.method),
        }
    } else {
        match path {
            "/s/fixtureShare" => return r#"<html><script>locals.mset({"shareid":123,"share_uk":456,"bdstoken":"PAGE_TOKEN"});</script></html>"#.into_response(),
            "/share/list" => json!({"errno":0,"list":[{"fs_id":21,"server_filename":"EP02.mkv","isdir":0,"size":123}]}),
            "/api/loginStatus" => json!({"errno":0,"login_info":{"uk":56,"bdstoken":"viewer","vip_identity":0}}),
            "/share/tplconfig" => json!({"errno":0,"data":{"sign":"fixture","timestamp":123}}),
            "/api/sharedownload" => {
                let fields: std::collections::HashMap<_,_> = reqwest::Url::parse(&format!("http://fixture.invalid/?{}",std::str::from_utf8(&request.body).unwrap())).unwrap().query_pairs().into_owned().collect();
                assert_eq!(fields.get("fid_list").unwrap(),"[21]");
                json!({"errno":0,"list":[{"fs_id":21,"dlink":format!("https://{marker}.invalid/selected.mp4")}]})
            }
            _ => panic!("unexpected baidu path {path}"),
        }
    };
    axum::Json(value).into_response()
}

async fn foreign_playback_routes(kind: PanKind) {
    use crate::csp::{pan_baidu_play as baidu,pan_xunlei_play as xunlei,pan_playback_guard as guard};
    let origin = serve(move |request| foreign_playback_reply(request,kind,"origin")).await;
    let second = serve(move |request| foreign_playback_reply(request,kind,"second")).await;
    let store = std::sync::Arc::new(crate::proxy::ProxyStore::new());
    let changing = store.clone();
    let next = second.url.clone();
    let first = serve(move |request| {
        // Flip routing before transfer/download, while the operation is active.
        if request.uri.path() == "/drive/v1/share" || request.uri.path().starts_with("/s/") { custom(&changing,&next); }
        foreign_playback_reply(request,kind,"first")
    }).await;
    let checker = PanChecker::with_endpoints(crate::pan_check::PanEndpoints::default());
    let owner = guard::PlaybackOwner {consumer:format!("proxy-foreign-{}",kind.code()),generation:1};
    guard::register(Some(owner.clone())).unwrap();
    let _credentials = crate::pan_auth::debug_override_credentials(vec![crate::pan_auth::PanCredential {
        kind,account:"fixture".into(),cookie:"access_token=TESTTOK".into(),saved_at:0,expires_at:None
    }]);
    let _xunlei = xunlei::debug_override_endpoint(format!("{}/drive/v1",origin.url));
    let spec = EpisodeSpec {title:"EP02.mkv".into(),order:Some(2)};
    for marker in ["first","second"] {
        custom(&store, if marker == "first" {&first.url} else {&second.url});
        let operation = checker.for_share_operation(store.clone(),"fixture-foreign").unwrap();
        let play = with_operation(operation,guard::with_scope(Some(owner.clone()),async {
            if kind == PanKind::Xunlei {
                xunlei::resolve_selected_with(&xunlei::XunleiEndpoints {base:format!("{}/drive/v1",origin.url)},Some("access_token=TESTTOK"),"fixtureShare","",Some("selected"),&spec).await
            } else {
                baidu::resolve_selected_with(&baidu::BaiduEndpoints {page:format!("{}/s",origin.url),verify:format!("{}/share/verify",origin.url),list:format!("{}/share/list",origin.url)},Some("BDUSS=FIXTURE"),"fixtureShare","",Some("21"),&spec).await
            }
        })).await.unwrap();
        assert_eq!(play.url,format!("https://{marker}.invalid/selected.mp4"));
        if marker == "first" { assert!(second.hits.lock().unwrap().is_empty(),"whole playback retains its routing snapshot"); }
    }
    assert!(origin.hits.lock().unwrap().is_empty());
    if kind == PanKind::Xunlei {
        let before = second.hits.lock().unwrap().len();
        let operation = checker.for_share_operation(store.clone(),"fixture-foreign").unwrap();
        with_operation(operation,xunlei::purge_for_owner(Some(owner))).await;
        assert!(second.hits.lock().unwrap()[before..].iter().any(|r|r.method == "DELETE"));
    }
    let dead = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let unavailable = format!("http://{}",dead.local_addr().unwrap());drop(dead);
    custom(&store,&unavailable);
    let operation = checker.for_share_operation(store,"fixture-foreign").unwrap();
    let result = with_operation(operation,async {
        if kind == PanKind::Xunlei {
            xunlei::resolve_selected_with(&xunlei::XunleiEndpoints {base:format!("{}/drive/v1",origin.url)},Some("access_token=TESTTOK"),"fixtureShare","",Some("selected"),&spec).await
        } else {
            baidu::resolve_selected_with(&baidu::BaiduEndpoints {page:format!("{}/s",origin.url),verify:format!("{}/share/verify",origin.url),list:format!("{}/share/list",origin.url)},Some("BDUSS=FIXTURE"),"fixtureShare","",Some("21"),&spec).await
        }
    }).await;
    assert!(result.is_err());
    assert!(origin.hits.lock().unwrap().is_empty(),"unavailable proxy never retries direct");
}

#[tokio::test(flavor="current_thread")]
async fn selected_xunlei_playback_routes_restore_download_and_cleanup() { foreign_playback_routes(PanKind::Xunlei).await; }
#[tokio::test(flavor="current_thread")]
async fn selected_baidu_playback_routes_authenticated_download() { foreign_playback_routes(PanKind::Baidu).await; }

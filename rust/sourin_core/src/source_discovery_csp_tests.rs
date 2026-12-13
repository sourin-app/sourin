use super::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

fn xbpq_rules(origin: &str) -> Value {
    json!({
        "分类":"栏目$1", "分类url":format!("{origin}/items/{{cateId}}/{{catePg}}"),
        "数组":"<entry>&&</entry>", "标题":"<title>&&</title>", "链接":"<id>&&</id>",
        "链接前缀":format!("{origin}/detail/"), "播放链接":"<media>&&</media>"
    })
}

#[tokio::test]
async fn xbpq_legacy_installed_identity_survives_duplicate_key_rescans() {
    use axum::{http::StatusCode, response::IntoResponse, Json};
    use std::sync::atomic::{AtomicBool, Ordering};

    let reverse = Arc::new(AtomicBool::new(false));
    let order = reverse.clone();
    let proxy = crate::csp::http_context::test_support::serve(move |request| {
        match request.uri.path() {
            "/search/repositories" => Json(json!({"items":[{"full_name":"fixture/rules","default_branch":"main"}]})).into_response(),
            path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":1200}]})).into_response(),
            path if path.ends_with("/tvbox.json") => {
                let mut sites = vec![
                    json!({"key":"same","name":"Rule A","type":3,"api":"csp_XBPQ","ext":"./rule-a"}),
                    json!({"key":"same","name":"Rule B","type":3,"api":"csp_XBPQ","ext":"./rule-b"}),
                ];
                if order.load(Ordering::Relaxed) { sites.reverse(); }
                Json(json!({"sites":sites})).into_response()
            }
            path if path.ends_with("/rule-a") => Json(xbpq_rules("http://a.invalid")).into_response(),
            path if path.ends_with("/rule-b") => Json(xbpq_rules("http://b.invalid")).into_response(),
            "/items/1/1" => "<entry><title>First</title><id>entry-one</id></entry>".into_response(),
            _ => StatusCode::NOT_FOUND.into_response(),
        }
    }).await;

    for reversed in [false, true] {
        reverse.store(reversed, Ordering::Relaxed);
        let state = tests::fixture().await;
        configure(&state, &proxy.url, false).unwrap();
        scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
        let mut old = read(&state.data_dir).unwrap().candidates.into_iter()
            .find(|candidate| candidate.name == "Rule A").unwrap();
        let rule_a = old.rule_url.take().unwrap();
        old.id = legacy_candidate_id(&old);
        let provider_id = format!("github-{}", old.id);
        edit(&state.data_dir, |stored| stored.candidates = vec![old.clone()]).unwrap();
        enable(&state, &old.id).await.unwrap();
        crate::commands_provider::set_enabled_persisted(&state, &provider_id, false).unwrap();

        for _ in 0..2 {
            scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
            let candidates = read(&state.data_dir).unwrap().candidates;
            assert_eq!(candidates.len(), 2);
            let installed = candidates.iter().find(|candidate| candidate.id == old.id).unwrap();
            assert_eq!(installed.provider_id.as_deref(), Some(provider_id.as_str()));
            assert_eq!(installed.rule_url.as_deref(), Some(rule_a.as_str()));
            assert_eq!(installed.ext, old.ext);
            let other = candidates.iter().find(|candidate| candidate.name == "Rule B").unwrap();
            assert!(other.provider_id.is_none());
            assert!(other.rule_url.as_deref().unwrap().ends_with("/rule-b"));
            reverse.fetch_xor(true, Ordering::Relaxed);
        }

        let dir = state.data_dir.clone();
        drop(state);
        let reopened = AppState::bootstrap(dir).await.unwrap();
        assert!(reopened.registry.get(&provider_id).is_some());
        assert!(!reopened.registry.enabled_manifests().iter().any(|row| row.id == provider_id));
    }
}

#[test]
fn xbpq_legacy_rule_migration_refuses_two_addresses_with_the_same_saved_body() {
    let mut old = Candidate {
        config_url: "https://config.invalid/tvbox.json".into(),
        key: "same".into(),
        api: "csp_XBPQ".into(),
        ext: xbpq_rules("https://catalogue.invalid").to_string(),
        provider_id: Some("github-installed".into()),
        ..Default::default()
    };
    old.id = legacy_candidate_id(&old);
    let incoming = |name: &str| Candidate {
        id: name.into(), rule_url: Some(format!("https://config.invalid/{name}")),
        provider_id: None, ..old.clone()
    };
    let a = incoming("rule-a");
    let b = incoming("rule-b");
    for candidates in [[a.clone(), b.clone()], [b.clone(), a.clone()]] {
        assert!(legacy_rule_candidates(&[old.clone()], &candidates).is_empty());
    }
    old.ext = "https://config.invalid/rule-a#legacy".into();
    assert_eq!(legacy_rule_candidates(&[old.clone()], &[b, a]).get(&old.id).map(String::as_str), Some("rule-a"));
}

#[test]
fn xbpq_config_shape_is_shared_by_import_and_discovery() {
    let url = "https://raw.githubusercontent.com/fixture/rules/main/tvbox.json";
    let rules = xbpq_rules("http://catalogue.invalid");
    for api in [Value::Null, json!("csp_UnseenName"), json!("./unseen.js")] {
        let config = json!({"sites":[{"key":"series","name":"栏目","api":api,"type":3,"ext":rules,"searchable":0}]});
        let (jobs, skipped, _) = tvbox::collect_sites(&config, url);
        let candidates = config_candidates(&config, "fixture/rules", url);
        assert!(skipped.is_empty());
        assert_eq!(jobs.len(), 1);
        assert_eq!(candidates.len(), 1);
        assert_eq!(jobs[0].api, "csp_XBPQ");
        assert_eq!(jobs[0].api, candidates[0].api);
        assert_eq!(jobs[0].ext, candidates[0].ext);
        assert_eq!(jobs[0].key, candidates[0].key);
        assert_eq!(jobs[0].searchable, Some(0));
    }

    let mut incomplete = rules.clone();
    incomplete.as_object_mut().unwrap().remove("播放链接");
    let config = json!({"sites":[
        {"key":"explicit","api":"csp_Bili","type":3,"ext":rules},
        {"key":"incomplete","api":"csp_UnseenName","type":3,"ext":incomplete},
        {"key":"remote-only","api":"./unseen.js","type":3,"ext":"./rules.json"},
        {"key":"different","api":"http://cms.invalid/api","type":1,"ext":rules}
    ]});
    let (jobs, skipped, _) = tvbox::collect_sites(&config, url);
    assert_eq!(jobs.len(), 2);
    assert_eq!(jobs[0].api, "csp_Bili");
    assert_eq!(jobs[1].api, "http://cms.invalid/api");
    assert_eq!(skipped.len(), 2);
}

#[tokio::test]
async fn xbpq_structure_import_and_update_keep_the_existing_child() {
    use axum::{response::IntoResponse, Json};
    use std::sync::atomic::{AtomicBool, Ordering};
    let updated = Arc::new(AtomicBool::new(false));
    let remote = updated.clone();
    let proxy = crate::csp::http_context::test_support::serve(move |request| {
        match request.uri.path() {
            "/subscription.json" => {
                let (api, name) = if remote.load(Ordering::Relaxed) {
                    ("csp_AnotherUnknown", "新栏目名")
                } else {
                    ("csp_XBPQ", "原栏目名")
                };
                Json(json!({"sites":[{"key":"same-key","name":name,"type":3,"api":api,
                    "ext":xbpq_rules("http://catalogue.invalid") }]})).into_response()
            }
            "/items/1/1" => "<entry><title>栏目内容</title><id>entry-one</id></entry>".into_response(),
            _ => axum::http::StatusCode::NOT_FOUND.into_response(),
        }
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy.url, false).unwrap();
    let imported = tvbox::import_tvbox_config(&state, "http://catalogue.invalid/subscription.json").await.unwrap();
    assert!(imported["skipped"].as_array().unwrap().is_empty());
    let id = imported["imported"][0]["id"].as_str().unwrap();
    crate::commands_provider::set_enabled_persisted(&state, id, false).unwrap();
    updated.store(true, Ordering::Relaxed);
    let applied = tvbox::update_tvbox_source(&state, id, true, false).await.unwrap();
    assert_eq!(applied["updated"], true, "{applied}");
    assert!(applied["added"].as_array().unwrap().is_empty());
    let restored = AppState::bootstrap(state.data_dir.clone()).await.unwrap();
    assert_eq!(restored.registry.get(id).unwrap().manifest().name, "新栏目名");
    assert!(!restored.registry.enabled_manifests().iter().any(|m| m.id == id));
}

#[tokio::test]
async fn xbpq_structure_discovery_validates_real_rows_and_reopens() {
    use axum::{response::IntoResponse, Json};
    use crate::model::{MediaId, PlayRequest};
    use crate::provider::ListRequest;
    let proxy = crate::csp::http_context::test_support::serve(|request| {
        match (request.uri.host(), request.uri.path()) {
            (_, "/search/repositories") => Json(json!({"items":[{"full_name":"fixture/rules","default_branch":"main"}]})).into_response(),
            (_, path) if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":1200}]})).into_response(),
            (_, path) if path.ends_with("/tvbox.json") => Json(json!({"sites":[
                {"key":"good","name":"栏目","type":3,"api":"./unseen.js","ext":xbpq_rules("http://catalogue.invalid")},
                {"key":"duplicate","type":3,"api":"csp_OtherName","ext":xbpq_rules("http://catalogue.invalid")},
                {"key":"bad","type":3,"ext":xbpq_rules("http://empty.invalid")},
                {"key":"private","type":3,"ext":xbpq_rules("http://127.0.0.1:9")}
            ]})).into_response(),
            (Some("catalogue.invalid"), "/items/1/1") => "<entry><title>第一页</title><id>entry-one</id></entry>".into_response(),
            (Some("catalogue.invalid"), "/items/1/2") => "<entry><title>第二页</title><id>entry-two</id></entry>".into_response(),
            (Some("catalogue.invalid"), "/detail/entry-two") => "<title>第二页</title><media>http://catalogue.invalid/episode-two.mp4</media>".into_response(),
            (Some("empty.invalid"), "/items/1/1") => "<html>没有内容</html>".into_response(),
            _ => axum::http::StatusCode::NOT_FOUND.into_response(),
        }
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy.url, false).unwrap();
    let scan = scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
    let rows = scan["candidates"].as_array().unwrap();
    assert_eq!(rows.len(), 3, "{scan}");
    let ready = rows.iter().find(|row| row["status"] == "ready").unwrap();
    assert_eq!(ready["api"], "csp_XBPQ");
    assert_eq!(ready["key"], "good");
    assert_eq!(rows.iter().filter(|row| row["status"] == "failed").count(), 2);
    let id = ready["id"].as_str().unwrap();
    enable(&state, id).await.unwrap();
    let restored = AppState::bootstrap(state.data_dir.clone()).await.unwrap();
    let provider_id = format!("github-{id}");
    let provider = restored.registry.get(&provider_id).unwrap();
    assert!(!provider.manifest().capabilities.search);
    let listed = provider.list(ListRequest { category_id: "1".into(), page: 2, ..Default::default() }).await.unwrap();
    assert_eq!(listed.items[0].id.native, "entry-two");
    let media = MediaId::new(&provider_id, "entry-two");
    let detail = provider.detail(&media).await.unwrap();
    let result = provider.resolve(&media, &PlayRequest {
        episode_id: Some(detail.episodes[0].id.clone()), ..Default::default()
    }).await.unwrap();
    assert_eq!(result[0].url, "http://catalogue.invalid/episode-two.mp4");
    assert!(proxy.hits.lock().unwrap().iter().all(|request| {
        request.uri.host() != Some("127.0.0.1") && !request.uri.path().ends_with(".js")
    }));
}

#[test]
fn feiqiu_original_entry_is_a_discoverable_live_source_without_search() {
    let config = json!({"sites":[{"key":"飞球体育","type":3,"api":"csp_SportsFeiqiu",
        "ext":null,"searchable":0}]});
    let url = "https://raw.githubusercontent.com/fixture/catalogue/main/tvbox.json";
    let candidates = config_candidates(&config, "fixture/catalogue", url);
    assert_eq!(candidates.len(), 1);
    let candidate = &candidates[0];
    assert!(discoverable_csp(candidate));
    assert_eq!(candidate.searchable, Some(0));
    let site = crate::csp::route(&candidate.api).unwrap();
    assert!(site.is_live() && !site.supports_search());
    assert!(validate_csp_configuration(site.as_ref(), &candidate.ext).is_ok());
    let (jobs, skipped, _) = crate::tvbox::collect_sites(&config, url);
    assert!(skipped.is_empty());
    assert_eq!(jobs.len(), 1);
    assert_eq!(jobs[0].api, candidate.api);
}

#[test]
fn hema_discovery_retains_only_the_adapter_status_codes() {
    let class = crate::csp::short_hema::ShortHema::CLASS;
    assert_eq!(csp_catalogue_error(class, "network: 河马上游拒绝请求（code=-1000），请稍后重试"),
        "CSP 分类请求被上游拒绝（业务码 -1000）");
    assert_eq!(csp_catalogue_error(class, "network: 河马返回 HTTP 403"),
        "CSP 分类请求失败（HTTP 403）");
    assert_eq!(csp_catalogue_error(class, "network: https://private.invalid HTTP 502"),
        "CSP 分类请求失败，请检查代理或源配置");
    assert_eq!(csp_catalogue_error(class, "network: 河马返回 HTTP 403 private-message"),
        "CSP 分类请求失败，请检查代理或源配置");
}

#[tokio::test]
async fn feiqiu_discovery_retains_http_status_without_response_body() {
    use axum::response::IntoResponse;
    let fixture = crate::csp::http_context::test_support::serve(|request| {
        assert_eq!(request.uri.path(), "/v220/schedule");
        (axum::http::StatusCode::BAD_GATEWAY, "private response body").into_response()
    }).await;
    let config = json!({"sites":[{"key":"sports", "type":3,
        "api":"csp_SportsFeiqiu", "ext":"http://sports.invalid"}]});
    let [candidate]: [Candidate; 1] = config_candidates(
        &config, "fixture/sports", "http://config.invalid/tv.json",
    ).try_into().unwrap();
    let error = validate_candidate(&strict_client(&fixture.url).unwrap(),
        Some(reqwest::Proxy::all(&fixture.url).unwrap()), &candidate).await.err().unwrap();
    assert_eq!(error, "CSP 分类请求失败（HTTP 502）");
    assert_eq!(fixture.hits.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn xbpq_discovery_distinguishes_rule_and_catalogue_http_failures() {
    use axum::{http::StatusCode, response::IntoResponse, Json};
    let fixture = crate::csp::http_context::test_support::serve(|request| {
        match request.uri.path() {
            "/missing.json" => (StatusCode::NOT_FOUND, "private rule response").into_response(),
            "/rules.json" => Json(xbpq_rules("http://catalogue.invalid")).into_response(),
            "/items/1/1" => (StatusCode::SERVICE_UNAVAILABLE, "private list response").into_response(),
            _ => StatusCode::BAD_REQUEST.into_response(),
        }
    }).await;
    let client = strict_client(&fixture.url).unwrap();
    for (file, expected) in [
        ("missing.json", "CSP 规则文件请求失败（HTTP 404）"),
        ("rules.json", "CSP 分类请求失败（HTTP 503）"),
    ] {
        let config = json!({"sites":[{"key":"xbpq", "type":3, "api":"csp_XBPQ",
            "ext":format!("http://catalogue.invalid/{file}?private=query") }]});
        let [candidate]: [Candidate; 1] = config_candidates(
            &config, "fixture/rules", "http://config.invalid/tv.json",
        ).try_into().unwrap();
        let error = validate_candidate(&client, Some(reqwest::Proxy::all(&fixture.url).unwrap()),
            &candidate).await.err().unwrap();
        assert_eq!(error, expected);
    }
    assert_eq!(fixture.hits.lock().unwrap().len(), 3);
    let class = crate::csp::xbpq::Xbpq::CLASS;
    let malformed = format!("{}404 private-message", crate::csp::xbpq::Xbpq::RULE_HTTP_ERROR);
    assert_eq!(csp_catalogue_error(class, &malformed), "CSP 分类请求失败，请检查代理或源配置");
}

#[tokio::test]
async fn xbpq_discovery_reports_malformed_remote_rule_in_the_rule_stage() {
    use axum::{http::StatusCode, response::IntoResponse, Json};

    let proxy = crate::csp::http_context::test_support::serve(|request| {
        match request.uri.path() {
            "/search/repositories" => Json(json!({"items":[
                {"full_name":"fixture/rules","default_branch":"main"}
            ]})).into_response(),
            "/repos/fixture/rules/git/trees/main" => Json(json!({"tree":[
                {"path":"tvbox.json","type":"blob","size":1200}
            ]})).into_response(),
            "/fixture/rules/main/tvbox.json" => Json(json!({"sites":[{
                "key":"broken", "type":3, "api":format!("csp_{}", Xbpq::CLASS),
                "ext":"./broken?fixture=query-marker"
            }]})).into_response(),
            "/fixture/rules/main/broken" => (StatusCode::OK, "invalid rule body-marker").into_response(),
            _ => StatusCode::BAD_REQUEST.into_response(),
        }
    }).await;
    let client = strict_client(&proxy.url).unwrap();
    let probe_proxy = reqwest::Proxy::all(&proxy.url).unwrap();
    let collected = collect_with_proxy(&client, Some(probe_proxy), "http://github.invalid", "http://raw.invalid")
        .await.expect("GitHub collection should retain the failed candidate");
    let [candidate] = collected.candidates.as_slice() else { panic!("expected one candidate") };
    assert_eq!(candidate.status, "failed");
    assert_eq!(candidate.ext, "http://raw.invalid/fixture/rules/main/broken?fixture=query-marker");
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.iter().filter(|hit| hit.uri.path() == "/fixture/rules/main/broken").count(), 1);
    assert!(hits.iter().all(|hit| matches!(hit.uri.path(),
        "/search/repositories" | "/repos/fixture/rules/git/trees/main"
        | "/fixture/rules/main/tvbox.json" | "/fixture/rules/main/broken"
    )));
    assert!(!candidate.message.contains("body-marker") && !candidate.message.contains("query-marker"));
    assert_eq!(candidate.message, "CSP 规则文件不是有效 JSON");
}

#[tokio::test]
async fn xbpq_rule_failures_identify_the_stage_without_echoing_response_data() {
    for (response, expected) in [
        (b"".as_slice(), "CSP 规则文件请求未完成"),
        (b"HTTP/1.1 200 OK\r\nContent-Length: 99\r\n\r\nbody-marker", "CSP 规则文件响应读取失败"),
        (b"HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n\xff", "CSP 规则文件不是有效 UTF-8"),
        (b"HTTP/1.1 200 OK\r\nContent-Length: 999999\r\n\r\n", "CSP 规则文件超过大小上限"),
        (b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n[]", "CSP 规则文件需要非空 JSON 对象"),
        (b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}", "CSP 规则文件需要非空 JSON 对象"),
    ] {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let client = strict_client(&format!("http://{}", listener.local_addr().unwrap())).unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut headers = Vec::new();
            while !headers.ends_with(b"\r\n\r\n") {
                headers.push(socket.read_u8().await.unwrap());
            }
            socket.write_all(response).await.unwrap();
        });
        let error = read_public_xbpq_rule(&client, "http://rules.invalid/rule?fixture=query-marker")
            .await.unwrap_err();
        server.await.unwrap();
        assert_eq!(error, expected);
    }
}

#[tokio::test]
async fn xbpq_rule_rotation_preserves_http_failure_and_identity_for_bare_relative_urls() {
    use axum::{http::StatusCode, response::IntoResponse, Json};
    let dotted = Arc::new(AtomicBool::new(false));
    let mode = dotted.clone();
    let proxy = crate::csp::http_context::test_support::serve(move |request| {
        match request.uri.path() {
            "/search/repositories" => Json(json!({"items":[{"full_name":"fixture/relative","default_branch":"main"}]})).into_response(),
            path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":1200}]})).into_response(),
            path if path.ends_with("/tvbox.json") => {
                let prefix = if mode.load(Ordering::Relaxed) { "./" } else { "" };
                Json(json!({"sites":[{"key":"rule","type":3,"api":format!("csp_{}", Xbpq::CLASS),
                    "ext":format!("{prefix}a.json?fixture=query-marker")}]})).into_response()
            }
            "/fixture/relative/main/a.json" => (StatusCode::NOT_FOUND, "body-marker").into_response(),
            _ => StatusCode::BAD_REQUEST.into_response(),
        }
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy.url, false).unwrap();
    let mut id = Value::Null;
    for use_dot in [false, true] {
        dotted.store(use_dot, Ordering::Relaxed);
        let scan = scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
        let [row] = scan["candidates"].as_array().unwrap().as_slice() else { panic!("one identity expected") };
        assert_eq!(row["status"], "failed");
        assert_eq!(row["message"], "CSP 规则文件请求失败（HTTP 404）");
        assert_eq!(row["ext"], row["ruleUrl"]);
        if use_dot { assert_eq!(row["id"], id); } else { id = row["id"].clone(); }
    }
    assert_eq!(proxy.hits.lock().unwrap().iter().filter(|hit| hit.uri.path().ends_with("/a.json")).count(), 2);
}

#[test]
fn xbpq_rule_diagnostics_require_known_errors_and_do_not_guess_the_catalogue_stage() {
    for error in [
        "network: XBPQ 请求未完成",
        "network: 读取XBPQ响应失败：https://rules.invalid/?fixture=query-marker",
    ] {
        assert_eq!(csp_catalogue_error(Xbpq::CLASS, error), "CSP 分类请求失败，请检查代理或源配置");
    }
    for error in [
        "network: XBPQ 请求未完成 private-message", "XBPQ 配置不是合法 JSON body-marker",
        "network: XBPQ 内容返回 HTTP 503", "network: unknown",
        "network: XBPQ 规则文件返回 HTTP 502 private-message", "network: XBPQ 规则文件返回 HTTP +502",
        "network: XBPQ 规则文件返回 HTTP 0999", "network: XBPQ 规则文件返回 HTTP 200",
    ] {
        assert_eq!(xbpq_rule_error(error), "CSP 规则文件读取或解析失败");
    }
    assert_eq!(xbpq_rule_error("network: 读取XBPQ响应失败：https://rules.invalid/?fixture=query-marker"),
        "CSP 规则文件响应读取失败");
}

#[tokio::test]
async fn xbpq_rule_budget_rotates_between_repositories_in_the_same_round() {
    use axum::{response::IntoResponse, Json};
    let proxy = crate::csp::http_context::test_support::serve(|_| {
        Json(xbpq_rules("http://catalogue.invalid")).into_response()
    }).await;
    let client = strict_client(&proxy.url).unwrap();
    let base = "http://rules.invalid";
    let site = |ext: &str| json!({"type":3,"api":format!("csp_{}", Xbpq::CLASS),"ext":ext});
    let first_sites: Vec<_> = (0..MAX_XBPQ_RULES)
        .map(|index| site(&format!("./first-{index}")))
        .collect();
    let last_rule = format!("{base}/a/first-{}", MAX_XBPQ_RULES - 1);
    let shared_rule = format!("{base}/a/first-0");
    let configs = vec![
        ("fixture/first".into(), format!("{base}/a/config"), json!({"sites": first_sites})),
        ("fixture/first".into(), format!("{base}/extra/config"), json!({"sites": [site("./extra")]})),
        ("fixture/second".into(), format!("{base}/b/config"), json!({"sites": [
            site("http://127.0.0.1:9/private"), site(&shared_rule), site("./second"),
        ]})),
    ];
    let mut rules = DiscoveryRules::new();
    let urls = ordered_xbpq_rule_urls(&configs, &rules);
    fetch_xbpq_rules(&client, &urls, tokio::time::Instant::now() + Duration::from_secs(10),
        MAX_XBPQ_RULES, &mut rules).await;
    assert_eq!(rules.len(), MAX_XBPQ_RULES);
    assert!(rules.values().all(Result::is_ok));
    assert!(rules.contains_key(&format!("{base}/b/second")));
    assert!(!rules.contains_key(&last_rule));
    assert_eq!(proxy.hits.lock().unwrap().len(), MAX_XBPQ_RULES);
}

#[test]
fn xbpq_inferred_rotation_covers_all_twenty_five_rules() {
    let sites: Vec<_> = (0..25).map(|i| json!({
        "type":3, "api":"csp_Unknown", "ext":format!("./rule-{i}"),
    })).collect();
    let configs = [("fixture/index".into(), "http://rules.invalid/index".into(), json!({"sites":sites}))];
    let url = |i| format!("http://rules.invalid/rule-{i}");
    for round in (0..=14u64).chain([u64::MAX]) {
        let batch = xbpq_rule_batch(&configs, &DiscoveryRules::new(), MAX_XBPQ_RULES, round);
        let expected: Vec<_> = (0..11).chain([11 + round % 14]).map(url).collect();
        assert_eq!(batch, expected, "inferred round {round}");
    }
}

#[test]
fn xbpq_inferred_rotation_reaches_aliases_behind_twelve_explicit_rules() {
    let mut sites: Vec<_> = (0..25).map(|i| json!({
        "type":3, "api":"csp_xBPQ", "ext":format!("./alias-{i}"),
    })).collect();
    sites.extend((0..12).map(|i| json!({
        "type":3, "api":format!("csp_{}", Xbpq::CLASS), "ext":format!("./rule-{i}"),
    })));
    let configs = [("fixture/index".into(), "http://rules.invalid/index".into(), json!({"sites":sites}))];
    let prefix: Vec<_> = (0..12).map(|i| format!("http://rules.invalid/rule-{i}")).collect();
    for round in 0..=26 {
        let batch = xbpq_rule_batch(&configs, &DiscoveryRules::new(), MAX_XBPQ_RULES, round);
        assert_eq!(batch.len(), MAX_XBPQ_RULES);
        assert_eq!(batch[..11], prefix[..11]);
        if round == 0 || round == 26 {
            assert_eq!(batch, prefix);
        } else {
            assert_eq!(batch[11], format!("http://rules.invalid/alias-{}", round - 1));
        }
    }
}

#[test]
fn xbpq_inferred_rotation_deduplicates_across_classes_and_parent_requests() {
    let url = |n| format!("http://rules.invalid/rule-{n}");
    let mut sites = vec![
        json!({"type":3, "api":"csp_Unknown", "ext":"./rule-0#same"}),
        json!({"type":3, "api":"csp_Unknown", "ext":"http://127.0.0.1/private"}),
        json!({"type":3, "api":"csp_Config", "ext":"./tool"}),
        json!({"type":3, "api":format!("csp_{}", Xbpq::CLASS), "ext":url(0)}),
    ];
    for i in 1..16 {
        let site = json!({"type":3, "api":"csp_Unknown", "ext":url(i)});
        sites.extend([site.clone(), site]);
    }
    let configs = [("fixture/index".into(), "http://rules.invalid/index".into(), json!({"sites":sites}))];
    let mut covered = HashSet::new();
    for round in 0..13 {
        let parents: DiscoveryRules = [0, 2, 17, 18, 19, 20, 21, 6 + round % 2]
            .into_iter().map(|i| (url(i), Err(XBPQ_RULE_TIMEOUT.into()))).collect();
        let batch = xbpq_rule_batch(&configs, &parents, XBPQ_RULE_CONCURRENCY, round);
        assert_eq!(batch.len(), MAX_XBPQ_RULES);
        assert_eq!(batch.iter().collect::<HashSet<_>>().len(), batch.len());
        assert!(batch.iter().all(|u| !parents.contains_key(u) && u.starts_with("http://rules.invalid/rule-")));
        let mut scheduled: HashSet<_> = parents.into_keys().collect();
        scheduled.extend(batch.into_iter().take(XBPQ_RULE_CONCURRENCY));
        assert_eq!(scheduled.len(), MAX_XBPQ_RULES);
        assert!(scheduled.contains(&url(3 + round)), "child cursor moved at round {round}");
        covered.extend(scheduled);
    }
    assert!((0..16).all(|i| covered.contains(&url(i))));
}

#[test]
fn xbpq_rule_rotation_keeps_parent_child_order_and_covers_the_tail() {
    let configs = |range: std::ops::Range<usize>| {
        let mut sites = vec![
            json!({"type":3,"api":"csp_Config","ext":"./tool"}),
            json!({"type":3,"api":"csp_Unknown","ext":"./inferred"}),
            json!({"type":3,"api":format!("csp_{}", Xbpq::CLASS),"ext":"http://127.0.0.1/private"}),
        ];
        for i in range {
            let site = json!({"type":3,"api":format!("csp_{}", Xbpq::CLASS),"ext":format!("./rule-{i}")});
            sites.extend([site.clone(), site]);
        }
        vec![("fixture/index".into(), "http://rules.invalid/tv.json".into(), json!({"sites":sites}))]
    };
    let url = |n| format!("http://rules.invalid/rule-{n}");
    for (parents, children, shared) in [(13, None, 0), (25, None, 0), (17, Some(0), 0),
        (18, Some(11), 0), (40, Some(31), 14), (6, Some(32), 2)] {
        let parent = configs(0..parents);
        let first_child = parents - shared;
        let end = first_child + children.unwrap_or(0);
        let mut child = configs(first_child..end);
        if children == Some(0) { child.clear(); }
        let quota = if children.is_some() { 8 } else { 12 };
        let rounds = parents.saturating_sub(quota - 1).max(children.unwrap_or(0).saturating_sub(3));
        let mut covered = HashSet::new();
        for round in 0..rounds {
            let mut rules = DiscoveryRules::new();
            let p = xbpq_rule_batch(&parent, &rules, quota, round as u64);
            assert!(p.len() <= MAX_XBPQ_RULES);
            for key in p.iter().take(quota) {
                assert!(rules.insert(key.clone(), Err(XBPQ_RULE_TIMEOUT.into())).is_none());
            }
            let c = xbpq_rule_batch(&child, &rules, XBPQ_RULE_CONCURRENCY, round as u64);
            assert!(c.iter().all(|key| !rules.contains_key(key)));
            for key in c.iter().chain(&p) {
                if rules.len() == MAX_XBPQ_RULES { break; }
                rules.entry(key.clone()).or_insert(Err(XBPQ_RULE_TIMEOUT.into()));
            }
            assert_eq!(rules.len(), MAX_XBPQ_RULES);
            if round == 0 && parents >= quota {
                let expected: HashSet<_> = (0..quota).chain(first_child..end).chain(quota..parents)
                    .map(url).take(MAX_XBPQ_RULES).collect();
                assert_eq!(rules.keys().cloned().collect::<HashSet<_>>(), expected);
            }
            covered.extend(rules.into_keys());
        }
        for i in 0..parents.max(end) { assert!(covered.contains(&url(i)), "{parents} {children:?} missed {i}"); }
        assert!(!covered.iter().any(|key| key.ends_with("/tool") || key.ends_with("/private")));
    }
}

#[tokio::test]
async fn xbpq_inferred_rotation_probes_and_admits_the_last_matching_rule() {
    use axum::{http::StatusCode, response::IntoResponse, Json};
    for explicit in [0, 12] {
        let proxy = crate::csp::http_context::test_support::serve(move |request| {
            match request.uri.path() {
                "/search/repositories" => Json(json!({"items":[{"full_name":"fixture/rotate","default_branch":"main"}]})).into_response(),
                path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":1200}]})).into_response(),
                path if path.ends_with("/tvbox.json") => {
                    let mut sites: Vec<_> = (0..explicit).map(|i| json!({"key":format!("explicit{i}"),"type":3,
                        "api":format!("csp_{}", Xbpq::CLASS),"ext":format!("./rules/explicit{i}")})).collect();
                    let api = if explicit == 0 { "csp_Unknown" } else { "csp_xBPQ" };
                    sites.extend((0..25).map(|i| json!({"key":format!("alias{i}"),"type":3,
                        "api":api,"ext":format!("./rules/alias{i}")})));
                    Json(json!({"sites":sites})).into_response()
                }
                path if path.ends_with("/rules/alias24") => Json(xbpq_rules("http://catalogue.invalid")).into_response(),
                "/items/1/1" => "<entry><title>First</title><id>entry-one</id></entry>".into_response(),
                _ => StatusCode::NOT_FOUND.into_response(),
            }
        }).await;
        let state = tests::fixture().await;
        configure(&state, &proxy.url, false).unwrap();
        edit(&state.data_dir, |s| s.xbpq_rule_round = if explicit == 0 { 13 } else { 25 }).unwrap();
        let scan = scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
        let hits = proxy.hits.lock().unwrap();
        let paths: Vec<_> = hits.iter().map(|hit| hit.uri.path()).filter(|path| path.contains("/rules/")).collect();
        assert_eq!(paths.len(), MAX_XBPQ_RULES);
        assert_eq!(paths.iter().collect::<HashSet<_>>().len(), MAX_XBPQ_RULES);
        assert!(paths.iter().any(|path| path.ends_with("/rules/alias24")), "explicit: {explicit}");
        assert!(hits.iter().any(|hit| hit.uri.path() == "/items/1/1"));
        let tail = scan["candidates"].as_array().unwrap().iter().find(|row| row["key"] == "alias24").unwrap();
        assert_eq!(tail["api"], format!("csp_{}", Xbpq::CLASS));
        assert_eq!(tail["status"], "ready");
    }
}

#[tokio::test]
async fn xbpq_downloaded_rules_reach_catalogues_under_local_and_global_pressure() {
    use axum::{http::StatusCode, response::IntoResponse, Json};
    let mut missing = Vec::new();
    for inline in [0, MAX_NATIVE_CANDIDATES] {
        let proxy = crate::csp::http_context::test_support::serve(move |request| {
            match request.uri.path() {
                "/search/repositories" => Json(json!({"items":[{"full_name":"fixture/mixed","default_branch":"main"}]})).into_response(),
                path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":1200}]})).into_response(),
                path if path.ends_with("/tvbox.json") => {
                    let mut sites: Vec<_> = (0..MAX_NATIVE_CANDIDATES).map(|i| json!({
                        "key":format!("cms{i}"),"type":1,"api":format!("http://cms.invalid/{i}")
                    })).collect();
                    sites.extend((0..inline).map(|i| json!({"key":format!("inline{i}"),"type":3,
                        "api":format!("csp_{}", Xbpq::CLASS),"ext":xbpq_rules(&format!("http://inline{i}.invalid"))})));
                    sites.extend((0..25).map(|i| json!({"key":format!("r{i}"),"type":3,
                        "api":"csp_Unknown","ext":format!("./rules/r{i}")})));
                    Json(json!({"sites":sites})).into_response()
                }
                path if path.contains("/rules/") => Json(xbpq_rules(&format!("http://{}.invalid", path.rsplit('/').next().unwrap()))).into_response(),
                "/items/1/1" => "<entry><title>First</title><id>entry-one</id></entry>".into_response(),
                _ => StatusCode::NOT_FOUND.into_response(),
            }
        }).await;
        let state = tests::fixture().await;
        configure(&state, &proxy.url, false).unwrap();
        edit(&state.data_dir, |s| s.xbpq_rule_round = 13).unwrap();
        let scan = scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
        let rows = scan["candidates"].as_array().unwrap();
        assert_eq!(scan["coverage"]["nativeCandidates"], MAX_NATIVE_CANDIDATES);
        assert!(rows.iter().filter(|c| c["kind"] == 1).count() >= RESERVED_CMS_CANDIDATES);
        let hits = proxy.hits.lock().unwrap();
        let requests: Vec<_> = hits.iter().filter(|h| h.uri.path().contains("/rules/")).collect();
        assert_eq!(requests.len(), MAX_XBPQ_RULES);
        assert!(requests.iter().any(|h| h.uri.path().ends_with("/rules/r24")));
        for hit in requests {
            let key = hit.uri.path().rsplit('/').next().unwrap();
            let host = format!("{key}.invalid");
            // Both the home sample and the first category use this fixture's list URL.
            let probes = hits.iter().filter(|h| h.uri.host() == Some(&host) && h.uri.path() == "/items/1/1").count();
            if probes == 0 {
                missing.push((inline, key.to_owned()));
                continue;
            }
            assert_eq!(probes, 2);
            assert!(rows.iter().any(|c| c["key"] == key && c["status"] == "ready" && c["installed"] == false));
        }
    }
    assert!(missing.is_empty(), "downloaded but not probed (inline count, key): {missing:?}");
}

#[test]
fn xbpq_rule_admission_replaces_only_redundant_valid_variants_with_duplicate_keys() {
    let api = format!("csp_{}", Xbpq::CLASS);
    let mut sites = vec![json!({"key":"first","type":3,"api":"csp_SeedHub","ext":{"site":"http://seed.invalid"}})];
    sites.extend((0..MAX_NATIVE_CANDIDATES - 1).map(|i| json!({"key":"same","type":3,"api":api,
        "ext":xbpq_rules(&format!("http://inline{i}.invalid"))})));
    sites.push(json!({"key":"same","type":3,"api":api,"ext":{"标题":"missing"}}));
    sites.push(json!({"key":"remote","type":3,"api":api,"ext":"./rule"}));
    let rules = DiscoveryRules::from([("http://raw.invalid/rule".into(), Ok(xbpq_rules("http://last.invalid")))]);
    let rows = candidates_with_rules(&json!({"sites":sites}), "fixture/mixed", "http://raw.invalid/config.json",
        Some(&rules), XBPQ_RULE_BUDGET);
    assert_eq!(rows.len(), MAX_NATIVE_CANDIDATES + 1);
    assert_eq!(rows[0].key, "first");
    assert!(rows[1].ext.contains("inline0.invalid"));
    assert!(rows.iter().any(|c| c.status == "needsConfiguration"));
    assert!(!rows.iter().any(|c| c.ext.contains("inline34.invalid")));
    assert_eq!(rows.last().unwrap().key, "remote");
}

#[tokio::test]
async fn xbpq_rule_rotation_preserves_verified_identity_on_reopen_but_not_after_a_real_failure() {
    use axum::{http::StatusCode, response::IntoResponse, Json};
    use std::sync::atomic::AtomicUsize;

    let mode = Arc::new(AtomicUsize::new(0));
    let response = mode.clone();
    let proxy = crate::csp::http_context::test_support::serve(move |request| {
        let stage = response.load(Ordering::Relaxed);
        match request.uri.path() {
            "/search/repositories" if stage == 3 => StatusCode::BAD_GATEWAY.into_response(),
            "/search/repositories" => Json(json!({"items":[{"full_name":"fixture/round","default_branch":"main"}]})).into_response(),
            path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":1200}]})).into_response(),
            path if path.ends_with("/tvbox.json") => {
                let count = if stage == 2 { 0 } else { 13 };
                let sites: Vec<_> = (0..count).map(|i| json!({"key":format!("r{i}"),"type":3,
                    "api":format!("csp_{}", Xbpq::CLASS),"ext":format!("./rules/r{i}")})).collect();
                Json(json!({"sites":sites})).into_response()
            }
            path if path.ends_with("/rules/r11") && stage == 1 => StatusCode::NOT_FOUND.into_response(),
            path if path.ends_with("/rules/r12") => Json(json!({"编码":"gb2312","分类":"栏目$1",
                "分类url":"http://r12.invalid/items/{cateId}/{catePg}","标题":"<title>&&</title>"})).into_response(),
            path if path.contains("/rules/") => Json(xbpq_rules(&format!("http://{}.invalid", path.rsplit('/').next().unwrap()))).into_response(),
            "/items/1/1" => "<entry><title>One</title><id>one</id></entry>".into_response(),
            _ => StatusCode::BAD_REQUEST.into_response(),
        }
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy.url, false).unwrap();
    let dir = state.data_dir.clone();
    std::fs::write(dir.join(FILE), b"{\"candidates\":[]}").unwrap();
    let scan = |state: Arc<AppState>| async move {
        scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap()
    };
    let rule_hits = || std::mem::take(&mut *proxy.hits.lock().unwrap()).into_iter()
        .filter(|hit| hit.uri.path().contains("/rules/"))
        .map(|hit| hit.uri.path().rsplit('/').next().unwrap().to_owned()).collect::<Vec<_>>();
    let row = |value: &Value, key: &str| value["candidates"].as_array().unwrap().iter()
        .find(|entry| entry["key"] == key).unwrap().clone();
    let first = scan(state.clone()).await;
    assert_eq!(first["xbpqRuleRound"], 1);
    let hits = rule_hits();
    assert_eq!(hits.len(), 12);
    assert_eq!(hits.into_iter().collect::<HashSet<_>>(), (0..12).map(|i| format!("r{i}")).collect());
    let pending = row(&first, "r12");
    assert_eq!(pending["status"], "deferred");
    assert_eq!(pending["checkedAt"], 0);
    assert!(enable(&state, pending["id"].as_str().unwrap()).await.is_err());
    let ready = row(&first, "r11");
    assert_eq!(ready["status"], "ready");
    enable(&state, ready["id"].as_str().unwrap()).await.unwrap();
    edit(&dir, |s| s.candidates.iter_mut().find(|c| c.key == "r11").unwrap().checked_at = 17).unwrap();
    drop(state);
    let reopened = AppState::bootstrap(dir.clone()).await.unwrap();
    let restored = status(&reopened).unwrap();
    assert_eq!(restored["xbpqRuleRound"], 1);
    assert!(rule_hits().is_empty());
    let installed = row(&restored, "r11");
    assert_eq!(installed["installed"], true);
    let second = scan(reopened.clone()).await;
    assert_eq!(second["xbpqRuleRound"], 2);
    let hits = rule_hits();
    assert_eq!(hits.len(), 12);
    assert!(hits.contains(&"r12".into()) && !hits.contains(&"r11".into()));
    assert_eq!(row(&second, "r11"), installed);
    assert_eq!(row(&second, "r12")["id"], pending["id"]);
    assert_eq!(row(&second, "r12")["status"], "needsConfiguration");
    assert!(second["notices"][0]["text"].as_str().unwrap().contains("11 个通过"));
    mode.store(1, Ordering::Relaxed);
    let third = scan(reopened.clone()).await;
    let failure = row(&third, "r11");
    assert_eq!(failure["id"], ready["id"]);
    assert_eq!(failure["status"], "failed");
    assert_eq!(failure["message"], "CSP 规则文件请求失败（HTTP 404）");
    assert_eq!(failure["installed"], true);
    assert_eq!(row(&third, "r12"), row(&second, "r12"));
    assert_eq!(rule_hits().iter().filter(|key| *key == "r11").count(), 1);
    for stage in [2, 3] {
        mode.store(stage, Ordering::Relaxed);
        assert_eq!(scan(reopened.clone()).await["xbpqRuleRound"], 3);
        assert!(rule_hits().is_empty());
    }
}

#[test]
fn xbpq_child_rotation_numbers_multi_repo_duplicates_before_parent_filtering() {
    let url = |i| format!("http://rules.invalid/{i}");
    let configs = [vec![0, 1, 4, 6, 8, 10, 12], vec![1, 2, 5, 7, 9, 11, 13], vec![0, 2, 3, 8, 14, 15]]
        .into_iter().enumerate().map(|(i, entries)| {
            let sites: Vec<_> = entries.into_iter().map(|n| json!({"type":3, "api":format!("csp_{}", Xbpq::CLASS), "ext":url(n)})).collect();
            (format!("fixture/repo-{i}"), url(i as i32), json!({"sites":sites}))
        }).collect::<Vec<_>>();
    let mut covered = HashSet::new();
    for round in 0..=13 {
        let parents: DiscoveryRules = [0, 2, 4, 5, 17, 18, 19, 6 + 2 * (round % 13 % 3) as i32]
            .into_iter().map(|n| (url(n), Err(XBPQ_RULE_TIMEOUT.into()))).collect();
        let batch = xbpq_rule_batch(&configs, &parents, 4, round);
        if round == 0 || round == 13 {
            assert_eq!(batch[..4], [1, 7, 3, 8].map(url));
        }
        let mut scheduled: HashSet<_> = parents.into_keys().collect();
        for key in batch.into_iter().take(4) { assert!(scheduled.insert(key)); }
        assert_eq!(scheduled.len(), 12);
        covered.extend(scheduled);
    }
    assert!((0..16).all(|i| covered.contains(&url(i))));
}

#[tokio::test]
async fn xbpq_legacy_budget_only_changes_the_read_view_and_not_real_timeouts() {
    let state = tests::fixture().await;
    edit(&state.data_dir, |s| {
        for message in [XBPQ_RULE_BUDGET, XBPQ_RULE_TIMEOUT] {
            s.candidates.push(Candidate { kind: Some(3), api: format!("csp_{}", Xbpq::CLASS),
                ext: "http://rules.invalid/example".into(), message: message.into(),
                status: "failed".into(), checked_at: 123, ..Default::default() });
        }
    }).unwrap();
    let before = std::fs::read(state.data_dir.join(FILE)).unwrap();
    let view = status(&state).unwrap();
    assert_eq!(view["candidates"][0]["status"], "deferred");
    assert_eq!(view["candidates"][0]["checkedAt"], 0);
    assert_eq!(view["candidates"][1]["status"], "failed");
    assert_eq!(view["candidates"][1]["checkedAt"], 123);
    assert_eq!(std::fs::read(state.data_dir.join(FILE)).unwrap(), before);
}

#[tokio::test]
async fn xbpq_rule_rotation_does_not_let_deferred_pools_hide_a_measured_tail_failure() {
    use axum::{http::StatusCode, response::IntoResponse, Json};
    use std::sync::atomic::AtomicUsize;
    let mode = Arc::new(AtomicUsize::new(0));
    let response = mode.clone();
    let proxy = crate::csp::http_context::test_support::serve(move |request| {
        match request.uri.path() {
            "/search/repositories" => Json(json!({"items":[{"full_name":"fixture/rotate","default_branch":"main"}]})).into_response(),
            path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":1200}]})).into_response(),
            path if path.ends_with("/tvbox.json") => {
                let mut sites: Vec<_> = (0..21).map(|i| json!({"key":format!("r{i}"),"type":3,
                    "api":format!("csp_{}", Xbpq::CLASS),"ext":format!("./rules/r{i}")})).collect();
                sites.push(json!({"key":"existing","type":3,"api":format!("csp_{}", Xbpq::CLASS),"ext":{}}));
                Json(json!({"sites":sites, "urls":["./child.txt"]})).into_response()
            }
            path if path.ends_with("/child.txt") => {
                let sites: Vec<_> = (0..18).map(|i| json!({"key":format!("child{i}"),"type":3,
                    "api":format!("csp_{}", Xbpq::CLASS),"ext":format!("./rules/child{i}")})).collect();
                Json(json!({"sites":sites})).into_response()
            }
            path if path.ends_with("/rules/r20") && response.load(Ordering::Relaxed) == 1 => StatusCode::NOT_FOUND.into_response(),
            path if path.ends_with("/rules/r20") && response.load(Ordering::Relaxed) == 2 => Json(json!({"编码":"gb2312"})).into_response(),
            path if path.contains("/rules/") => Json(xbpq_rules("http://catalogue.invalid")).into_response(),
            "/items/1/1" => "<entry><title>One</title><id>one</id></entry>".into_response(),
            _ => StatusCode::BAD_REQUEST.into_response(),
        }
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy.url, false).unwrap();
    let mut identity = Value::Null;
    for (stage, expected) in ["ready", "failed", "needsConfiguration"].into_iter().enumerate() {
        // Parents 0..6 plus 20 are scheduled; 7..19 remain deferred ahead of the last rule.
        edit(&state.data_dir, |s| s.xbpq_rule_round = 13).unwrap();
        mode.store(stage, Ordering::Relaxed);
        let scan = scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
        let candidates = scan["candidates"].as_array().unwrap();
        let tail = candidates.iter().find(|row| row["key"] == "r20").unwrap();
        assert_eq!(tail["status"], expected);
        if stage == 0 {
            identity = tail["id"].clone();
            enable(&state, identity.as_str().unwrap()).await.unwrap();
        } else {
            assert_eq!(tail["id"], identity);
            assert_eq!(tail["installed"], true);
        }
        if stage == 1 { assert_eq!(tail["message"], "CSP 规则文件请求失败（HTTP 404）"); }
        assert_eq!(proxy.hits.lock().unwrap().iter().filter(|hit| hit.uri.path().ends_with("/rules/r20")).count(), stage + 1);
        if stage > 0 {
            assert!(candidates.iter().any(|row| row["key"] == "existing" && row["status"] == "needsConfiguration"));
        }
        assert!(scan["coverage"]["nativeCandidates"].as_u64().unwrap() <= (12 + MAX_CONFIGURATION_CANDIDATES) as u64);
    }
}

#[tokio::test]
async fn xbpq_rule_backfill_keeps_repository_order_and_obeys_deadline() {
    use axum::{response::IntoResponse, Json};

    let proxy = crate::csp::http_context::test_support::serve(|_| {
        Json(xbpq_rules("http://catalogue.invalid")).into_response()
    }).await;
    let client = strict_client(&proxy.url).unwrap();
    let configs: Vec<_> = (0..MAX_REPOSITORIES).map(|index| {
        let site = |ext: &str| json!({"type":3,"api":format!("csp_{}", Xbpq::CLASS),"ext":ext});
        (format!("fixture/repo-{index}"), format!("http://rules.invalid/{index}/tvbox.json"),
            json!({"sites":[site("./first"), site("./second")]}))
    }).collect();
    let mut rules = DiscoveryRules::new();
    let urls = ordered_xbpq_rule_urls(&configs, &rules);
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    let parent_limit = MAX_XBPQ_RULES - XBPQ_RULE_CONCURRENCY;
    fetch_xbpq_rules(&client, &urls, deadline, parent_limit, &mut rules).await;
    assert_eq!(rules.len(), parent_limit);
    fetch_xbpq_rules(&client, &urls, tokio::time::Instant::now(), MAX_XBPQ_RULES, &mut rules).await;
    assert_eq!(rules.len(), parent_limit);
    assert_eq!(proxy.hits.lock().unwrap().len(), parent_limit);
    fetch_xbpq_rules(&client, &urls, deadline, MAX_XBPQ_RULES, &mut rules).await;
    assert_eq!(proxy.hits.lock().unwrap().len(), MAX_XBPQ_RULES);
    assert!(rules.values().all(Result::is_ok));
    for index in 0..MAX_REPOSITORIES {
        assert!(rules.contains_key(&format!("http://rules.invalid/{index}/first")));
    }
}

#[tokio::test]
async fn xbpq_rule_budget_leaves_room_for_index_children_and_reuses_spare_slots() {
    use axum::{http::StatusCode, response::IntoResponse, Json};

    for child_has_rule in [true, false] {
        let proxy = crate::csp::http_context::test_support::serve(move |request| {
            let path = request.uri.path();
            let explicit_site = |key: &str, ext: &str| {
                json!({"key":key,"type":3,"api":format!("csp_{}", Xbpq::CLASS),"ext":ext})
            };
            match path {
                "/search/repositories" => Json(json!({"items":[
                    {"full_name":"fixture/index","default_branch":"main"}
                ]})).into_response(),
                path if path.ends_with("/git/trees/main") => Json(json!({"tree":[
                    {"path":"tvbox.json","type":"blob","size":1200}
                ]})).into_response(),
                path if path.ends_with("/tvbox.json") => {
                    let sites: Vec<_> = (0..MAX_XBPQ_RULES).map(|index| {
                        explicit_site(&format!("parent-{index}"), &format!("./rules/parent-{index}"))
                    }).collect();
                    Json(json!({"sites":sites,"urls":["./child.txt"]})).into_response()
                }
                path if path.ends_with("/child.txt") => {
                    let sites = if child_has_rule {
                        vec![explicit_site("child", "./rules/child")]
                    } else {
                        Vec::new()
                    };
                    Json(json!({"sites":sites})).into_response()
                }
                path if path.contains("/rules/") => {
                    let key = path.rsplit('/').next().unwrap();
                    Json(xbpq_rules(&format!("http://{key}.invalid"))).into_response()
                }
                "/items/1/1" => "<entry><title>First</title><id>entry-one</id></entry>".into_response(),
                _ => StatusCode::NOT_FOUND.into_response(),
            }
        }).await;
        let state = tests::fixture().await;
        configure(&state, &proxy.url, false).unwrap();
        let scan = scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
        let hits = proxy.hits.lock().unwrap();
        let child_config_index = hits.iter().position(|hit| hit.uri.path().ends_with("/child.txt")).unwrap();
        assert_eq!(hits[..child_config_index].iter().filter(|hit| hit.uri.path().contains("/rules/")).count(),
            MAX_XBPQ_RULES - XBPQ_RULE_CONCURRENCY);
        let rules: Vec<_> = hits.iter().filter(|hit| hit.uri.path().contains("/rules/")).collect();
        assert_eq!(rules.len(), MAX_XBPQ_RULES);
        assert_eq!(rules.iter().map(|hit| hit.uri.path()).collect::<HashSet<_>>().len(), MAX_XBPQ_RULES);
        assert_eq!(rules.iter().filter(|hit| hit.uri.path().ends_with("/rules/child")).count(),
            usize::from(child_has_rule), "an indexed child must get a rule request");
        if child_has_rule {
            let after_child = hits[child_config_index + 1..].iter().find(|hit| hit.uri.path().contains("/rules/"));
            assert!(after_child.is_some_and(|hit| hit.uri.path().ends_with("/rules/child")));
        }
        let key = if child_has_rule { "child" } else { "parent-11" };
        assert!(scan["candidates"].as_array().unwrap().iter().any(|row| {
            row["key"] == key && row["status"] == "ready"
        }), "missing ready candidate for {key}");
    }
}

#[tokio::test]
async fn xbpq_remote_discovery_deduplicates_rules_and_reopens_without_refetch() {
    use axum::{http::{header, StatusCode}, response::IntoResponse, Json};
    use crate::{model::{MediaId, PlayRequest}, provider::ListRequest};

    const SEARCH: &str = "/search?q=A%20%26%20B&page=2";
    const SECOND_STREAM: &str = "http://catalogue.invalid/episode-two.mp4";

    let proxy = crate::csp::http_context::test_support::serve(|request| {
        match request.uri.path() {
            "/search/repositories" => Json(json!({"items":[{"full_name":"fixture/rules","default_branch":"main"}]})).into_response(),
            path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":1200}]})).into_response(),
            path if path.ends_with("/tvbox.json") => Json(json!({"sites":[
                {"key":"remote","type":3,"api":"csp_UnknownRemote","ext":"./rule?format=object#one","searchable":1},
                {"key":"mirror","type":3,"api":"csp_OtherRemote","ext":"./rule?format=object#two","searchable":1},
                {"key":"missing","type":3,"api":"csp_XBPQ","ext":"./missing?private=query"},
                {"key":"unsafe-rule","type":3,"api":"csp_XBPQ","ext":"http://127.0.0.1:9/private"},
                {"key":"unsafe-content","type":3,"api":"csp_XBPQ","ext":"./unsafe-content"},
                {"key":"unsafe-redirect","type":3,"api":"csp_XBPQ","ext":"./redirect"}
            ]})).into_response(),
            path if path.ends_with("/rule") => {
                let mut rule = xbpq_rules("http://catalogue.invalid");
                rule["搜索url"] = json!("http://catalogue.invalid/search?q={wd}&page={pg}");
                rule["搜索数组"] = json!("<entry>&&</entry>");
                rule["搜索标题"] = json!("<title>&&</title>");
                rule["搜索链接"] = json!("<id>&&</id>");
                rule["播放列表"] = json!("<episode>&&</episode>");
                rule["播放标题"] = json!("<name>&&</name>");
                Json(rule).into_response()
            }
            path if path.ends_with("/missing") => (StatusCode::NOT_FOUND, "private rule body").into_response(),
            path if path.ends_with("/unsafe-content") => Json(xbpq_rules("http://127.0.0.1:9")).into_response(),
            path if path.ends_with("/redirect") => (StatusCode::FOUND, [(header::LOCATION, "http://127.0.0.1:9/private")]).into_response(),
            "/items/1/1" => "<entry><title>第一页</title><id>entry-one</id></entry>".into_response(),
            "/items/1/2" => "<entry><title>第二页</title><id>entry-two</id></entry>".into_response(),
            "/search" if request.uri.path_and_query().is_some_and(|query| query.as_str() == SEARCH) => {
                "<entry><title>第二页</title><id>entry-two</id></entry>".into_response()
            }
            "/detail/entry-two" => concat!(
                "<title>第二页</title>",
                "<episode><name>第1集</name><media>http://catalogue.invalid/episode-one.mp4</media></episode>",
                "<episode><name>第2集</name><media>http://catalogue.invalid/episode-two.mp4</media></episode>",
            ).into_response(),
            "/episode-two.mp4" => "selected episode fixture".into_response(),
            _ => StatusCode::BAD_REQUEST.into_response(),
        }
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy.url, false).unwrap();
    let scan = scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
    let rows = scan["candidates"].as_array().unwrap();
    assert_eq!(rows.len(), 5, "{scan}");
    let ready = rows.iter().find(|row| row["status"] == "ready").unwrap();
    assert_eq!(ready["key"], "remote");
    assert_eq!(ready["api"], "csp_XBPQ");
    assert_eq!(ready["searchable"], 1);
    let cases = [
        ("missing", "CSP 规则文件请求失败（HTTP 404）"),
        ("unsafe-rule", PRIVATE_CSP_CONFIG),
        ("unsafe-content", PRIVATE_CSP_CONFIG),
        ("unsafe-redirect", "CSP 规则文件请求失败（HTTP 302）"),
    ];
    for (key, message) in cases {
        let row = rows.iter().find(|row| row["key"] == key).unwrap();
        assert_eq!(row["status"], "failed");
        assert_eq!(row["message"], message);
        assert!(enable(&state, row["id"].as_str().unwrap()).await.is_err());
    }
    let id = ready["id"].as_str().unwrap();
    enable(&state, id).await.unwrap();
    let data_dir = state.data_dir.clone();
    drop(state);
    let restored = AppState::bootstrap(data_dir).await.unwrap();
    let provider_id = format!("github-{id}");
    let stored = status(&restored).unwrap();
    let reopened = stored["candidates"].as_array().unwrap().iter().find(|row| row["id"] == id).unwrap();
    assert_eq!(reopened["installed"], true);
    assert_eq!(reopened["providerId"], provider_id.as_str());
    for key in ["repository", "configUrl", "key"] {
        assert_eq!(reopened[key], ready[key]);
    }
    let provider = restored.registry.get(&provider_id).unwrap();
    assert!(provider.manifest().capabilities.search);
    let media_id = MediaId::new(&provider_id, "entry-two");
    let listed = provider.list(ListRequest { category_id: "1".into(), page: 2, ..Default::default() }).await.unwrap();
    assert_eq!(listed.items[0].id, media_id);
    let found = provider.search("A & B", 2).await.unwrap();
    assert_eq!(found.page, 2);
    let [item] = found.items.as_slice() else { panic!("expected one search result") };
    assert_eq!(item.id, media_id);
    let detail = provider.detail(&item.id).await.unwrap();
    assert_eq!(detail.id, media_id);
    assert_eq!(detail.title, "第二页");
    assert_eq!(detail.episodes.len(), 2);
    let episode = &detail.episodes[1];
    assert_eq!(episode.title, "第2集");
    let streams = provider.resolve(&detail.id, &PlayRequest {
        episode_id: Some(episode.id.clone()), flag: Some(episode.flag.clone()), ..Default::default()
    }).await.unwrap();
    let [stream] = streams.as_slice() else { panic!("expected one selected episode stream") };
    assert_eq!(stream.url, SECOND_STREAM);
    let body = strict_client(&proxy.url).unwrap().get(&stream.url).send().await.unwrap()
        .error_for_status().unwrap().text().await.unwrap();
    assert_eq!(body, "selected episode fixture");

    let hits = proxy.hits.lock().unwrap();
    for path in ["/rule", "/missing", "/unsafe-content", "/redirect"] {
        assert_eq!(hits.iter().filter(|hit| hit.uri.path().ends_with(path)).count(), 1, "{path}");
    }
    let content_paths: Vec<_> = hits.iter().filter(|hit| hit.uri.host() == Some("catalogue.invalid"))
        .filter_map(|hit| hit.uri.path_and_query().map(|path| path.as_str())).collect();
    assert!(content_paths.ends_with(&["/items/1/2", SEARCH, "/detail/entry-two", "/episode-two.mp4"]));
    assert!(!content_paths.contains(&"/episode-one.mp4"));
    assert!(hits.iter().all(|hit| hit.uri.host() != Some("127.0.0.1")
        && !hit.headers.contains_key(header::AUTHORIZATION)));
}

#[tokio::test]
async fn legacy_ready_xbpq_enables_with_a_strict_rule_read_and_saves_inline() {
    use axum::{http::StatusCode, response::IntoResponse, Json};
    let proxy = crate::csp::http_context::test_support::serve(|request| {
        match request.uri.path() {
            "/rule" => Json(xbpq_rules("http://catalogue.invalid")).into_response(),
            "/items/1/1" => "<entry><title>第一页</title><id>entry-one</id></entry>".into_response(),
            _ => StatusCode::BAD_REQUEST.into_response(),
        }
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy.url, false).unwrap();
    edit(&state.data_dir, |stored| {
        for (id, ext) in [("old-ready", "http://rules.invalid/rule"), ("unsafe", "http://127.0.0.1:9/rule")] {
            stored.candidates.push(Candidate {
                id: id.into(), api: "csp_XBPQ".into(), ext: ext.into(),
                kind: Some(3), status: "ready".into(), ..Default::default()
            });
        }
    }).unwrap();
    assert_eq!(enable(&state, "unsafe").await.unwrap_err(), PRIVATE_CSP_CONFIG);
    enable(&state, "old-ready").await.unwrap();
    enable(&state, "old-ready").await.unwrap();
    let stored = read(&state.data_dir).unwrap();
    assert_eq!(serde_json::from_str::<Value>(&stored.candidates[0].ext).unwrap(),
        xbpq_rules("http://catalogue.invalid"));
    let restored = AppState::bootstrap(state.data_dir.clone()).await.unwrap();
    let providers = crate::persist::load_persisted(&restored.data_dir);
    assert!(providers.iter().any(|source| matches!(source, PersistedProvider::Tvbox {id, ext: Some(ext), ..}
        if id == "github-old-ready" && ext == &stored.candidates[0].ext)));
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.iter().filter(|hit| hit.uri.path() == "/rule").count(), 1);
    assert!(hits.iter().all(|hit| hit.uri.host() != Some("127.0.0.1")));
}

#[test]
fn haitun_xingya_script_uses_reviewed_native_mapping_in_import_and_discovery() {
    for url in [
        "https://raw.githubusercontent.com/DodgeZhang/tvbox/main/haitun/config.json",
        "https://raw.githubusercontent.com/DodgeZhang/tvbox/refs/heads/main/haitun/config.json",
    ] {
        let config = json!({"sites":[{"key":"星芽短剧","type":3,
            "api":"./ext/星芽短剧.py","searchable":1} ]});
        let candidates = config_candidates(&config, "DodgeZhang/tvbox", url);
        assert_eq!(candidates.len(), 1);
        assert_eq!(candidates[0].api, "csp_ShortXingya");
        assert_eq!(candidates[0].searchable, Some(1));
        assert!(discoverable_csp(&candidates[0]));
        let (jobs, skipped, _) = crate::tvbox::collect_sites(&config, url);
        assert!(skipped.is_empty(), "{skipped:?}");
        assert_eq!(jobs.len(), 1);
        assert_eq!(jobs[0].api, candidates[0].api);
    }
    assert_eq!(crate::csp::reference_script::native_api(
        "https://raw.githubusercontent.com/DodgeZhang/tvbox/main/haitun/ext/%E6%98%9F%E8%8A%BD%E7%9F%AD%E5%89%A7.py"),
        Some("csp_ShortXingya"));
}

#[test]
fn haitun_xingya_mapping_rejects_unreviewed_scripts_and_url_variants() {
    for url in [
        "https://raw.githubusercontent.com/other/tvbox/main/haitun/ext/星芽短剧.py",
        "https://raw.githubusercontent.com/DodgeZhang/tvbox/main/other/星芽短剧.py",
        "https://raw.githubusercontent.com/DodgeZhang/tvbox/main/haitun/ext/星芽短剧.py?alternate=1",
        "https://raw.githubusercontent.com/DodgeZhang/tvbox/main/haitun/ext/星芽短剧.py#alternate",
        "http://raw.githubusercontent.com/DodgeZhang/tvbox/main/haitun/ext/星芽短剧.py",
        "https://raw.githubusercontent.com/DodgeZhang/tvbox/main/haitun/ext/星芽短剧.py.bak",
        "https://raw.githubusercontent.com/DodgeZhang/tvbox/main/haitun/ext/河马剧场.py",
        "https://raw.githubusercontent.com/DodgeZhang/tvbox/main/haitun/ext/七猫影视.py",
    ] {
        assert!(crate::csp::reference_script::native_api(url).is_none(), "{url}");
    }
}

#[test]
fn xingya_original_entry_is_shared_by_import_and_github_discovery() {
    let config = json!({"sites":[{"key":"星芽短剧","type":3,"api":"csp_ShortXingya","ext":null}]});
    let url = "https://raw.githubusercontent.com/fixture/catalogue/main/tvbox.json";
    let candidates = config_candidates(&config, "fixture/catalogue", url);
    assert_eq!(candidates.len(), 1);
    assert_eq!(candidates[0].api, "csp_ShortXingya");
    assert!(discoverable_csp(&candidates[0]));
    let site = crate::csp::route(&candidates[0].api).unwrap();
    assert!(site.supports_search());
    assert!(validate_csp_configuration(site.as_ref(), &candidates[0].ext).is_ok());
    let (jobs, skipped, _) = crate::tvbox::collect_sites(&config, url);
    assert!(skipped.is_empty());
    assert_eq!(jobs.len(), 1);
    assert_eq!(jobs[0].api, candidates[0].api);
}

#[test]
fn hema_original_entry_is_shared_by_import_and_github_discovery() {
    let config = json!({"sites":[{"key":"河马短剧","type":3,"api":"csp_ShortHema","ext":null}]});
    let url = "https://raw.githubusercontent.com/fixture/catalogue/main/tvbox.json";
    let candidates = config_candidates(&config, "fixture/catalogue", url);
    assert_eq!(candidates.len(), 1);
    assert_eq!(candidates[0].api, "csp_ShortHema");
    assert!(discoverable_csp(&candidates[0]));
    let site = crate::csp::route(&candidates[0].api).unwrap();
    assert!(site.supports_search());
    assert!(validate_csp_configuration(site.as_ref(), &candidates[0].ext).is_ok());
    let (jobs, skipped, _) = crate::tvbox::collect_sites(&config, url);
    assert!(skipped.is_empty());
    assert_eq!(jobs.len(), 1);
    assert_eq!(jobs[0].api, candidates[0].api);
}

#[test]
fn qimao_original_entry_is_shared_by_import_and_github_discovery() {
    let config = json!({"sites":[{"key":"七猫短剧","type":3,"api":"csp_ShortQimao","ext":null}]});
    let url = "https://raw.githubusercontent.com/fixture/catalogue/main/tvbox.json";
    let candidates = config_candidates(&config, "fixture/catalogue", url);
    assert_eq!(candidates.len(), 1);
    assert_eq!(candidates[0].api, "csp_ShortQimao");
    assert!(discoverable_csp(&candidates[0]));
    let site = crate::csp::route(&candidates[0].api).unwrap();
    assert!(validate_csp_configuration(site.as_ref(), &candidates[0].ext).is_ok());
    let (jobs, skipped, _) = crate::tvbox::collect_sites(&config, url);
    assert!(skipped.is_empty());
    assert_eq!(jobs.len(), 1);
    assert_eq!(jobs[0].api, candidates[0].api);
}

#[test]
fn xpg_original_entry_is_shared_by_import_and_github_discovery() {
    let config = json!({"sites":[{"key":"小小苹果","type":3,"api":"./py/小苹果APP.py",
        "searchable":1,"ext":null}]});
    let url = "https://raw.githubusercontent.com/tushen6/James/main/config.json";
    let candidates = config_candidates(&config, "tushen6/James", url);
    assert_eq!(candidates.len(), 1);
    assert_eq!(candidates[0].api, "csp_XpgApp");
    assert_eq!(candidates[0].searchable, Some(1));
    let (jobs, skipped, _) = crate::tvbox::collect_sites(&config, url);
    assert!(skipped.is_empty(), "{skipped:?}");
    assert_eq!(jobs.len(), 1);
    assert_eq!(jobs[0].api, candidates[0].api);
}

#[test]
fn guoguo_reference_entry_is_shared_by_import_and_github_discovery() {
    let config_url = "https://raw.githubusercontent.com/tushen6/James/refs/heads/main/tvbox.json";
    for api in ["https://gh-proxy.com/https://raw.githubusercontent.com/tushen6/James/refs/heads/main/py/hgtv.py", "./py/hgtv.py"] {
        let config = json!({"sites":[{"key":"果果短剧","name":"果果短剧","type":3,"api":api,"ext":null}]});
        let candidates = config_candidates(&config, "tushen6/James", config_url);
        let (jobs, skipped, _) = crate::tvbox::collect_sites(&config, config_url);
        assert!(skipped.is_empty());
        assert_eq!(jobs.len(), 1);
        assert_eq!(candidates.len(), 1);
        let candidate = &candidates[0];
        assert_eq!(candidate.key, "果果短剧");
        assert_eq!(candidate.name, "果果短剧");
        assert_eq!(candidate.api, "csp_Guoguo");
        assert_eq!(candidate.searchable, None);
        assert!(candidate.ext.is_empty());
        assert_eq!(jobs[0].api, candidate.api);
        assert_eq!(jobs[0].searchable, candidate.searchable);
    }
    for unreviewed in [
        "https://raw.githubusercontent.com/another/James/main/py/hgtv.py",
        "https://raw.githubusercontent.com/tushen6/James/main/other/hgtv.py",
        "https://raw.githubusercontent.com/tushen6/James/main/py/hgtv.py?x=1",
        "https://guest@raw.githubusercontent.com/tushen6/James/main/py/hgtv.py",
        "https://example.invalid/tushen6/James/main/py/hgtv.py",
    ] {
        assert!(crate::csp::reference_script::native_api(unreviewed).is_none());
    }
}

#[tokio::test]
async fn guoguo_discovery_validates_and_reopens_public_preview_provider() {
    use axum::{response::IntoResponse, Json};
    use crate::model::{MediaId, PlayRequest};
    const SERIES: &str = "7713902133153631257";
    const VID: &str = "v1_y4tLLIEIQ85Ur4XntKWhABcdwyU";
    let proxy = crate::csp::http_context::test_support::serve(|request| {
        let fixture = |route: &str, page: Value, extra: &str| {
            let payload = json!({"loaderData":{(route):page}});
            format!("<script>_ROUTER_DATA = {payload};</script>{extra}").into_response()
        };
        match request.uri.path() {
            "/search/repositories" => Json(json!({"items":[{"full_name":"fixture/drama","default_branch":"main"}]})).into_response(),
            path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":500}]})).into_response(),
            path if path.ends_with("/tvbox.json") => Json(json!({"sites":[{"key":"果果短剧","type":3,
                "api":"https://gh-proxy.com/https://raw.githubusercontent.com/tushen6/James/refs/heads/main/py/hgtv.py",
                "ext":{"url":"http://drama.invalid"}}]})).into_response(),
            "/category/real-drama" => fixture("category_$", json!({"isSuccess":true,
                "categoryRoute":{"contentType":"real-drama"},
                "pagination":{"total":1,"pageNum":1,"pageSize":24,"totalPages":1},
                "recommendList":[{"series_id":SERIES,"series_name":"伪人降临"}]}), ""),
            "/api/search/suggestion" => Json(json!({"suggestionList":[{"keyword":SERIES,
                "name":"伪人降临","word_type":"short_play_name","video_data":{"series_id":SERIES}}]})).into_response(),
            "/detail" => fixture("detail_page", json!({"isSuccess":true,"seriesDetail":{
                "series_id":SERIES,"series_name":"伪人降临","episode_cnt":180,"vid_list":[VID]}}), ""),
            path if path == format!("/player/{SERIES}") => fixture("player_(series_id)/page", json!({
                "isSuccess":true,"series_id":SERIES,"vid":VID,
                "publicVideoSeo":{"available":true,"seriesId":SERIES,"itemId":VID}
            }), &format!(r#"<video src="/video/public/{VID}/360p.mp4"></video>"#)),
            other => panic!("unexpected fixture request {other}"),
        }
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy.url, false).unwrap();
    let scan = scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
    let rows = scan["candidates"].as_array().unwrap();
    assert_eq!(rows.len(), 1, "{scan}");
    assert_eq!(rows[0]["status"], "ready", "{scan}");
    let id = rows[0]["id"].as_str().unwrap();
    enable(&state, id).await.unwrap();
    let restored = AppState::bootstrap(state.data_dir.clone()).await.unwrap();
    let provider_id = format!("github-{id}");
    let provider = restored.registry.get(&provider_id).unwrap();
    assert_eq!(provider.categories().await.unwrap()[0].id, "real-drama");
    assert_eq!(provider.search("伪人降临", 1).await.unwrap().items[0].id.native, SERIES);
    let media_id = MediaId::new(&provider_id, SERIES);
    let detail = provider.detail(&media_id).await.unwrap();
    assert_eq!(detail.episodes.len(), 1);
    let episode = &detail.episodes[0];
    let streams = provider.resolve(&media_id, &PlayRequest {
        flag: Some(episode.flag.clone()), episode_id: Some(episode.id.clone()), ..Default::default()
    }).await.unwrap();
    assert_eq!(streams[0].url, format!("http://drama.invalid/video/public/{VID}/360p.mp4"));
    assert_eq!(proxy.hits.lock().unwrap().iter().filter(|r| r.uri.path() == "/detail").count(), 1);
}

#[test]
fn yuetingba_relative_script_is_classified_for_github_discovery() {
    let config = json!({"sites":[{"key":"books","type":3,"api":"./py/悦听吧.py",
        "searchable":1,"ext":{"url":"https://books.invalid"}}]});
    let candidates = config_candidates(&config, "tushen6/James",
        "https://raw.githubusercontent.com/tushen6/James/main/tvbox.json");
    assert_eq!(candidates.len(), 1);
    let candidate = &candidates[0];
    assert_eq!(candidate.api, "csp_Yuetingba");
    assert_eq!(candidate.searchable, Some(1));
    assert_eq!(candidate.ext, r#"{"url":"https://books.invalid"}"#);
}

#[test]
fn haitun_book_entry_uses_native_yuetingba_in_import_and_discovery() {
    let config = json!({"sites":[{"key":"ytb","name":"悦听吧","type":3,"api":"./ext/悦听吧.py"}]});
    let url = "https://raw.githubusercontent.com/DodgeZhang/tvbox/main/haitun/ht.json";
    let candidates = config_candidates(&config, "DodgeZhang/tvbox", url);
    assert_eq!(candidates.len(), 1);
    assert_eq!(candidates[0].api, "csp_Yuetingba");
    assert_eq!(candidates[0].key, "ytb");
    let (jobs, skipped, _) = crate::tvbox::collect_sites(&config, url);
    assert!(skipped.is_empty(), "{skipped:?}");
    assert_eq!(jobs.len(), 1);
    assert_eq!(jobs[0].api, "csp_Yuetingba");
    for unreviewed in [
        "https://raw.githubusercontent.com/other/tvbox/main/haitun/ext/悦听吧.py",
        "https://raw.githubusercontent.com/DodgeZhang/tvbox/main/other/悦听吧.py",
        "https://raw.githubusercontent.com/DodgeZhang/tvbox/main/haitun/ext/悦听吧.py?x=1",
    ] {
        assert!(crate::csp::reference_script::native_api(unreviewed).is_none());
    }
}

#[tokio::test]
async fn yuetingba_reference_discovery_checks_content_and_restores_enabled_source() {
    use axum::{response::IntoResponse, Json};
    let proxy = crate::csp::http_context::test_support::serve(|request| {
        match request.uri.path() {
            "/search/repositories" => Json(json!({"items":[{"full_name":"fixture/books","default_branch":"main"}]})).into_response(),
            path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":500}]})).into_response(),
            path if path.ends_with("/tvbox.json") => Json(json!({"sites":[
                {"key":"books","type":3,"api":"https://gh-proxy.com/https://raw.githubusercontent.com/tushen6/James/main/py/悦听吧.py"},
                {"key":"local","type":3,"api":"csp_Yuetingba","ext":{"url":"http://127.0.0.1:9"}}
            ]})).into_response(),
            "/" | "/book/1/1" => r#"<div class="section-box-list-item"><div class="box-list-item-text-title">
                <a href="/book/detail/00000000-0000-0000-0000-000000000001/0">Book</a></div></div>共 1 条"#.into_response(),
            other => panic!("unexpected discovery request {other}"),
        }
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy.url, false).unwrap();
    let scan = scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
    let rows = scan["candidates"].as_array().unwrap();
    assert_eq!(rows.len(), 2, "{scan}");
    let ready = rows.iter().find(|row| row["status"] == "ready").expect("book source should be ready");
    assert_eq!(ready["api"], "csp_Yuetingba");
    assert!(rows.iter().any(|row| row["status"] == "failed" && row["message"].as_str().unwrap().contains("非公开地址")));
    let id = ready["id"].as_str().unwrap();
    enable(&state, id).await.unwrap();
    let restored = AppState::bootstrap(state.data_dir.clone()).await.unwrap();
    assert_eq!(restored.registry.get(&format!("github-{id}")).unwrap().categories().await.unwrap().len(), 10);
    assert!(proxy.hits.lock().unwrap().iter().all(|r| r.uri.host() != Some("127.0.0.1")));
}

#[tokio::test]
async fn compact_appget_discovery_checks_actual_address_and_keeps_config_after_restart() {
    use axum::{response::IntoResponse, Json};
    let proxy = crate::csp::http_context::test_support::serve(|request| {
        let body = match request.uri.path() {
            "/search/repositories" => json!({"items":[{"full_name":"fixture/appget","default_branch":"main"}]}),
            path if path.ends_with("/git/trees/main") => json!({"tree":[{"path":"tvbox.json","type":"blob","size":500}]}),
            path if path.ends_with("/tvbox.json") => json!({"sites":[
                {"key":"compact","type":3,"api":"csp_AppGet","ext":"http://content.invalid|0123456789abcdef|120"},
                {"key":"badkey","type":3,"api":"csp_AppGet","ext":"http://content.invalid|short"},
                {"key":"local","type":3,"api":"csp_AppGet","ext":"http://127.0.0.1:9|0123456789abcdef"}
            ]}),
            "/api.php/getappapi.index/initV119" => {
                assert_eq!(request.method, "POST");
                json!({"code":1,"data":{"type_list":[{"type_id":7,"type_name":"Movies"}],"recommend_list":[]}})
            }
            "/api.php/getappapi.index/typeFilterVodList" => {
                assert_eq!(request.method, "POST");
                assert_eq!(serde_json::from_slice::<Value>(&request.body).unwrap(), json!({"type_id":"7"}));
                json!({"code":1,"data":{"recommend_list":[{"vod_id":71,"vod_name":"Fixture"}],"total":1}})
            }
            path => panic!("unexpected AppGet discovery route {path}"),
        };
        Json(body).into_response()
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy.url, false).unwrap();
    let scan = scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
    let rows = scan["candidates"].as_array().unwrap();
    let ready = rows.iter().find(|row| row["status"] == "ready").expect("compact configuration must be tested");
    assert_eq!(rows.iter().filter(|row| row["status"] == "ready").count(), 1, "{scan}");
    let pending = rows.iter().find(|row| row["status"] == "needsConfiguration").unwrap();
    assert!(pending["message"].as_str().unwrap().contains("16 字节"));
    let failed = rows.iter().find(|row| row["status"] == "failed").unwrap();
    assert!(failed["message"].as_str().unwrap().contains("非公开地址"));
    let id = ready["id"].as_str().unwrap();
    enable(&state, id).await.unwrap();
    let restored = AppState::bootstrap(state.data_dir.clone()).await.unwrap();
    let provider = restored.registry.get(&format!("github-{id}")).unwrap();
    assert_eq!(provider.categories().await.unwrap()[0].id, "7");
    assert_eq!(status(&restored).unwrap()["candidates"].as_array().unwrap().iter()
        .find(|row| row["id"] == id).unwrap()["installed"], true);
    assert!(proxy.hits.lock().unwrap().iter().all(|r| r.uri.host() != Some("127.0.0.1")));
}

#[tokio::test]
async fn missing_csp_configuration_can_be_corrected_and_enabled_on_rescan() {
    use axum::{response::IntoResponse, Json};
    let configured = Arc::new(AtomicBool::new(false));
    let publish = configured.clone();
    let proxy = crate::csp::http_context::test_support::serve(move |request| {
        let body = match request.uri.path() {
            "/search/repositories" => json!({"items":[{"full_name":"fixture/csp","default_branch":"main"}]}),
            path if path.ends_with("/git/trees/main") => json!({"tree":[{"path":"tvbox.json","type":"blob","size":300}]}),
            path if path.ends_with("/tvbox.json") => json!({"sites":[
                {"key":"pan", "type":3, "api":"csp_PanSou", "ext":
                    if publish.load(Ordering::SeqCst) { json!({"pansouUrl":"http://content.invalid/pansou"}) } else { json!({"pansouUrl":""}) }}
            ]}),
            "/pansou/api/search" => json!({"code":200,"data":{"merged_by_type":{"quark":[
                {"url":"https://pan.quark.cn/s/fixture", "note":"Example"}
            ]}}}),
            path => panic!("unexpected fixture request {path}"),
        };
        Json(body).into_response()
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy.url, false).unwrap();
    let scan = || scan_at(&state, "http://github.invalid", "http://raw.invalid");
    let pending = scan().await.unwrap();
    let candidate = &pending["candidates"][0];
    assert_eq!(candidate["status"], "needsConfiguration", "{pending}");
    assert!(candidate["message"].as_str().unwrap().contains("待配置"));
    assert_eq!(candidate["ext"], r#"{"pansouUrl":""}"#);
    let id = candidate["id"].as_str().unwrap();
    assert!(enable(&state, id).await.is_err());
    assert!(!proxy.hits.lock().unwrap().iter().any(|r| r.uri.host() == Some("content.invalid")));

    configured.store(true, Ordering::SeqCst);
    let ready = scan().await.unwrap();
    assert_eq!(ready["candidates"].as_array().unwrap().len(), 1);
    assert_eq!(ready["candidates"][0]["id"], id);
    assert_eq!(ready["candidates"][0]["status"], "ready", "{ready}");
    enable(&state, id).await.unwrap();
    let restored = AppState::bootstrap(state.data_dir.clone()).await.unwrap();
    assert!(restored.registry.get(&format!("github-{id}")).is_some());
    assert_eq!(status(&restored).unwrap()["candidates"][0]["installed"], true);
}

const CATALOG: &str = r#"<article class="posts-item book-item post-7"><h3><a href="http://catalog.invalid/book/7.html">Example</a></h3><img data-src="http://catalog.invalid/cover.png"></article>"#;

#[test]
fn personal_baidu_discovery_preserves_the_root_and_requires_manual_authorization() {
    let config = json!({"sites":[
        {"key":"bd","api":"csp_PanBaidu","type":3,"ext":{"folder":"/视频"}},
        {"key":"invalid","api":"csp_PanBaidu","type":3,"ext":{"host":"https://fixture.invalid"}}
    ]});
    let mut candidates = config_candidates(&config, "fixture/baidu", "https://fixture.invalid/tv.json");
    assert_eq!(candidates.len(), 1);
    let candidate = &mut candidates[0];
    assert_eq!(candidate.ext, r#"{"folder":"/视频"}"#);
    assert!(native_identity(candidate).is_some());
    assert!(!discoverable_csp(candidate));
    mark_personal_baidu(candidate);
    assert_eq!(candidate.status, "manualAuthorization");
    assert!(candidate.provider_id.is_none());
}

#[tokio::test]
async fn seed_hub_discovery_uses_working_mirror_and_checks_category_entries() {
    use axum::{http::StatusCode, response::IntoResponse};
    let proxy = crate::csp::http_context::test_support::serve(|request| {
        match (request.uri.host(), request.uri.path()) {
            (Some("first.invalid"), _) => (StatusCode::FOUND,
                [("location", "http://127.0.0.1:9/config")]).into_response(),
            (Some("second.invalid"), "/" | "/categories/1/movies/") => {
                r#"<a href="/categories/1/movies/">电影</a><div class="cover-container">
                    <div class="cover"><a title="Fixture" href="/movies/42/">Fixture</a></div></div>"#.into_response()
            }
            other => panic!("unexpected fixture request {other:?}"),
        }
    }).await;
    let config = json!({"sites":[
        {"key":"seed", "type":3, "api":"csp_SeedHub", "ext":{"site":["http://first.invalid", "http://second.invalid"]}},
        {"key":"seed-missing", "type":3, "api":"csp_SeedHub"}
    ]});
    let candidates = config_candidates(&config, "fixture/seedhub", "http://config.invalid/tv.json");
    let client = strict_client(&proxy.url).unwrap();
    let discovery_proxy = || Some(reqwest::Proxy::all(&proxy.url).unwrap());
    let error = validate_candidate(&client, discovery_proxy(), &candidates[1]).await.err().unwrap();
    assert!(error.contains("ext.site"), "{error}");
    assert!(proxy.hits.lock().unwrap().is_empty());
    let result = validate_candidate(&client, discovery_proxy(), &candidates[0]).await.unwrap();
    assert_eq!(result.classes[0].id, "1");
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.len(), 4);
    assert!(hits.iter().any(|r| r.uri.path() == "/categories/1/movies/"));
    assert!(hits.iter().all(|r| r.uri.host() != Some("127.0.0.1")));
}

#[tokio::test]
async fn czsapp_discovery_reads_real_category_shape_through_proxy() {
    use axum::response::IntoResponse;
    let proxy = crate::csp::http_context::test_support::serve(|request| {
        assert_eq!(request.uri.host(), Some("catalog.invalid"));
        match request.uri.path() {
            "/" => r#"<ul class="navlist"><li><a href="/hanjutv">韩剧</a></li></ul>"#.into_response(),
            "/hanjutv" => r#"<a href="/movie/7.html"><img src="http://catalog.invalid/cover.png" alt="Example"></a>"#.into_response(),
            _ => panic!("unexpected fixture route"),
        }
    }).await;
    let config = json!({"sites":[{"key":"czsapp","name":"Czsapp","type":3,"api":"csp_Czsapp","ext":"http://catalog.invalid"}]});
    let candidates = config_candidates(&config, "fixture/czsapp", "http://config.invalid/tv.json");
    let result = validate_candidate(&strict_client(&proxy.url).unwrap(),
        Some(reqwest::Proxy::all(&proxy.url).unwrap()), &candidates[0]).await.unwrap();
    assert_eq!(result.classes.len(), 1);
    assert_eq!(result.classes[0].id, "hanjutv");
    assert_eq!(proxy.hits.lock().unwrap().len(), 2);
}

#[tokio::test]
async fn mipansou_discovery_checks_config_and_searches_through_proxy() {
    use axum::{http::StatusCode, response::IntoResponse, Json};
    let proxy = crate::csp::http_context::test_support::serve(|request| {
        match (request.uri.path(), request.headers.get("x-mipan-token")) {
            ("/mipan/api/search", None) => (StatusCode::UNAUTHORIZED, Json(json!({"error":"token_required"}))).into_response(),
            ("/mipan/api/token", None) => Json(json!({"token":"fixture-mipan"})).into_response(),
            ("/mipan/api/search", Some(token)) => {
                assert_eq!(token, "fixture-mipan");
                assert_eq!(serde_json::from_slice::<Value>(&request.body).unwrap()["kw"], "电影");
                Json(json!({"data":{"merged_by_type":{"quark":[
                    {"url":"https://pan.quark.cn/s/fixture", "note":"Example"}
                ]}}})).into_response()
            }
            _ => panic!("unexpected search request"),
        }
    }).await;
    let config = json!({"sites":[
        {"key":"configured", "type":3, "api":"csp_Mipansou", "ext":{"site":"http://fixture.invalid/mipan"}},
        {"key":"missing", "type":3, "api":"csp_Mipansou"},
        {"key":"local", "type":3, "api":"csp_Mipansou", "ext":{"site":"http://127.0.0.1:9"}}
    ]});
    let candidates = config_candidates(&config, "fixture/mipan", "http://config.invalid/tv.json");
    let client = strict_client(&proxy.url).unwrap();
    let discovery_proxy = || Some(reqwest::Proxy::all(&proxy.url).unwrap());
    for (index, expected) in [(1, "待配置"), (2, "非公开地址")] {
        assert!(native_identity(&candidates[index]).is_some());
        let err = validate_candidate(&client, discovery_proxy(), &candidates[index]).await.err().unwrap();
        assert!(err.contains(expected), "{err}");
    }
    assert!(proxy.hits.lock().unwrap().is_empty());
    let result = validate_candidate(&client, discovery_proxy(), &candidates[0]).await.unwrap();
    assert_eq!(result.total, 1);
    assert!(result.classes.is_empty());
    assert_eq!(proxy.hits.lock().unwrap().len(), 3);
}

#[tokio::test]
async fn pansou_discovery_checks_configuration_before_search() {
    configured_pan_search_discovery("csp_PanSou", "pansouUrl", "/pansou/api/search").await;
}

#[tokio::test]
async fn juheso_discovery_checks_configuration_before_search() {
    configured_pan_search_discovery("csp_JuheSo", "site", "/pansou/api/search.php").await;
}

async fn configured_pan_search_discovery(api: &str, key: &str, path: &'static str) {
    use axum::response::IntoResponse;
    let proxy = crate::csp::http_context::test_support::serve(move |request| {
        assert_eq!(request.uri.path(), path);
        axum::Json(json!({"code":200,"data":{"merged_by_type":{"quark":[
            {"url":"https://pan.quark.cn/s/fixture", "note":"Example"}
        ]}}})).into_response()
    }).await;
    let config = json!({"sites":[
        {"key":"configured", "type":3, "api":api, "ext":{(key):"http://fixture.invalid/pansou"}},
        {"key":"missing", "type":3, "api":api},
        {"key":"local", "type":3, "api":api, "ext":{(key):"http://127.0.0.1:9"}}
    ]});
    let candidates = config_candidates(&config, "fixture/pansou", "http://config.invalid/tv.json");
    let client = strict_client(&proxy.url).unwrap();
    let discovery_proxy = || Some(reqwest::Proxy::all(&proxy.url).unwrap());
    assert!(candidates.iter().all(|candidate| native_identity(candidate).is_some()));
    for (index, expected) in [(1, "待配置"), (2, "非公开地址")] {
        let err = validate_candidate(&client, discovery_proxy(), &candidates[index]).await.err().unwrap();
        assert!(err.contains(expected), "{err}");
    }
    assert!(proxy.hits.lock().unwrap().is_empty());
    let result = validate_candidate(&client, discovery_proxy(), &candidates[0]).await.unwrap();
    assert_eq!(result.total, 1);
    assert!(result.classes.is_empty());
    assert_eq!(proxy.hits.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn ixcyy_discovery_and_subscription_preserve_site_and_mandatory_proxy() {
    use axum::response::IntoResponse;
    let proxy = crate::csp::http_context::test_support::serve(|request| {
        assert!(matches!(request.uri.path(), "/" | "/vs/1--------1---.html"));
        r#"<a href="/d-7.html" title="Example"><img data-src="/Cover.webp" alt="Example"></a>"#.into_response()
    }).await;
    let config = json!({"sites":[{"key":"ixcyy","name":"Ixcyy","type":3,
        "api":"csp_Ixcyy","ext":"http://catalog.invalid"}]});
    let candidates = config_candidates(&config, "fixture/ixcyy", "http://config.invalid/tv.json");
    let (jobs, skipped, _) = tvbox::collect_sites(&config, "http://config.invalid/tv.json");
    assert!(skipped.is_empty());
    assert_eq!(jobs.len(), 1);
    assert_eq!(candidates.len(), 1);
    assert_eq!(jobs[0].ext, candidates[0].ext);
    let result = validate_candidate(&strict_client(&proxy.url).unwrap(),
        Some(reqwest::Proxy::all(&proxy.url).unwrap()), &candidates[0]).await.unwrap();
    assert_eq!(result.classes.len(), 5);
    let url = proxy.url.clone();
    drop(proxy);
    assert!(validate_candidate(&strict_client(&url).unwrap(),
        Some(reqwest::Proxy::all(&url).unwrap()), &candidates[0]).await.is_err());
}

#[tokio::test]
async fn ixcyy_discovery_checks_another_category_after_an_empty_listing() {
    use axum::response::IntoResponse;
    for has_items in [true, false] {
        let visited = Arc::new(std::sync::Mutex::new(Vec::new()));
        let captured = visited.clone();
        let proxy = crate::csp::http_context::test_support::serve(move |request| {
            let path = request.uri.path();
            if path.starts_with("/vs/") {
                captured.lock().unwrap().push(path.to_string());
            }
            if path == "/" || (has_items && path == "/vs/2--------1---.html") {
                r#"<a href="/d-7.html" title="Example"><img data-src="/Cover.webp" alt="Example"></a>"#.into_response()
            } else {
                assert!(matches!(request.uri.path(), "/vs/1--------1---.html" | "/vs/2--------1---.html" | "/vs/3--------1---.html"));
                "<html><body><div class='module-items'></div></body></html>".into_response()
            }
        }).await;
        let config = json!({"sites":[{"key":"ixcyy","name":"Ixcyy","type":3,
            "api":"csp_Ixcyy","ext":"http://catalog.invalid"}]});
        let candidates = config_candidates(&config, "fixture/ixcyy", "http://config.invalid/tv.json");
        let result = validate_candidate(&strict_client(&proxy.url).unwrap(),
            Some(reqwest::Proxy::all(&proxy.url).unwrap()), &candidates[0]).await;
        if has_items {
            assert_eq!(result.unwrap().classes.len(), 5);
            assert_eq!(*visited.lock().unwrap(), ["/vs/1--------1---.html", "/vs/2--------1---.html"]);
        } else {
            assert!(result.is_err());
            assert_eq!(*visited.lock().unwrap(), ["/vs/1--------1---.html", "/vs/2--------1---.html", "/vs/3--------1---.html"]);
        }
    }
}

#[tokio::test]
async fn sports88_discovery_and_subscription_keep_live_source_and_proxy() {
    use axum::response::IntoResponse;
    let proxy = crate::csp::http_context::test_support::serve(|request| {
        assert_eq!(request.uri.path(), "/");
        r#"<li class="list-group-item group-game-item"><span class="team-name" title="Team A"></span><a class="btn btn-primary" href='/live/42/play'>Live</a></li>"#.into_response()
    }).await;
    let config = json!({"sites":[{"key":"88","name":"Sports","type":3,
        "api":"csp_Sports88","ext":"http://sports.invalid"}]});
    let candidates = config_candidates(&config, "fixture/sports88", "http://config.invalid/tv.json");
    let (jobs, skipped, _) = tvbox::collect_sites(&config, "http://config.invalid/tv.json");
    assert!(skipped.is_empty());
    assert_eq!(jobs.len(),1);
    assert_eq!(candidates.len(),1);
    let result = validate_candidate(&strict_client(&proxy.url).unwrap(),
        Some(reqwest::Proxy::all(&proxy.url).unwrap()), &candidates[0]).await.unwrap();
    assert_eq!(result.total,1);
    assert!(!proxy.hits.lock().unwrap().is_empty());
    let url = proxy.url.clone();
    drop(proxy);
    assert!(validate_candidate(&strict_client(&url).unwrap(),
        Some(reqwest::Proxy::all(&url).unwrap()), &candidates[0]).await.is_err());
}

#[tokio::test]
async fn webdav_discovery_preserves_remote_ext_and_dav_root() {
    use axum::{response::IntoResponse, Json};
    let proxy = crate::csp::http_context::test_support::serve(|request| {
        if request.uri.path() == "/sub/dav.json" {
            return Json(json!({"drives":[{"server":"http://dav.invalid/dav"}]})).into_response();
        }
        assert_eq!(request.uri.path(), "/dav/");
        assert_eq!(request.method.as_str(), "PROPFIND");
        let body = r#"<multistatus xmlns="DAV:">
          <response><href>/dav/</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>
          <response><href>/dav/a.mp4</href><propstat><prop><resourcetype/></prop><status>HTTP/1.1 200 OK</status></propstat></response>
        </multistatus>"#;
        (axum::http::StatusCode::MULTI_STATUS, body).into_response()
    }).await;
    let config = json!({"sites":[{"key":"dav","name":"DAV","type":3,
        "api":"csp_WebDAV","searchable":1,"ext":"./dav.json"}]});
    let candidates = config_candidates(&config, "fixture/dav", "http://config.invalid/sub/tv.json");
    let (jobs, skipped, _) = tvbox::collect_sites(&config, "http://config.invalid/sub/tv.json");
    assert!(skipped.is_empty());
    assert_eq!(jobs.len(), 1);
    assert_eq!(candidates.len(), 1);
    assert_eq!(jobs[0].ext, "http://config.invalid/sub/dav.json");
    let result = validate_candidate(&strict_client(&proxy.url).unwrap(),
        Some(reqwest::Proxy::all(&proxy.url).unwrap()), &candidates[0]).await.unwrap();
    assert_eq!(result.total, 1);
}

#[tokio::test]
async fn alist_discovery_and_import_keep_relative_configuration() {
    use axum::{response::IntoResponse, Json};
    let proxy = crate::csp::http_context::test_support::serve(|request| {
        let body = if request.uri.path() == "/sub/alist.json" {
            json!({"drives":[{"server":"http://alist.invalid"}]})
        } else {
            assert_eq!(request.uri.path(), "/api/fs/list");
            json!({"code":200,"data":{"content":[{"name":"Example.mp4"}],"total":1}})
        };
        Json(body).into_response()
    }).await;
    let config = json!({"sites":[{"key":"AList","name":"Resources","type":3,
        "api":"csp_AList","searchable":1,"ext":"./alist.json"}]});
    let candidates = config_candidates(&config, "fixture/alist", "http://config.invalid/sub/tv.json");
    let (jobs, skipped, _) = tvbox::collect_sites(&config, "http://config.invalid/sub/tv.json");
    assert!(skipped.is_empty());
    assert_eq!(jobs.len(), 1);
    assert_eq!(candidates.len(), 1);
    assert_eq!(jobs[0].ext, candidates[0].ext);
    assert_eq!(candidates[0].ext, "http://config.invalid/sub/alist.json");
    let result = validate_candidate(&strict_client(&proxy.url).unwrap(),
        Some(reqwest::Proxy::all(&proxy.url).unwrap()), &candidates[0]).await.unwrap();
    assert_eq!(result.classes.len(), 1);
    assert_eq!(result.total, 1);
}

#[test]
fn cms_text_type_uses_the_same_protocol_for_discovery_and_subscription() {
    let config = json!({"sites":[
        {"key":"cms","type":"cms","api":"https://catalog.invalid/api.php/provide/vod"},
        {"key":"number","type":"1","api":"https://other.invalid/api.php/provide/vod"},
        {"key":"script","type":"script","api":"https://script.invalid/plugin.js"}
    ]});
    let candidates = config_candidates(&config, "fixture/cms", "https://config.invalid/tv.json");
    assert_eq!(candidates.len(), 3);
    assert_eq!(candidates[0].kind, Some(1));
    assert!(native_identity(&candidates[0]).is_some());
    assert!(native_identity(&candidates[2]).is_none());
    let (jobs, skipped, _) = tvbox::collect_sites(&config, "https://config.invalid/tv.json");
    assert_eq!(jobs.len(), 2);
    assert!(jobs.iter().all(|job| job.kind == Some(1) && job.csp.is_none()));
    assert_eq!(skipped.len(), 1);
}

async fn proxy() -> (String, Arc<Mutex<Vec<String>>>, tokio::task::JoinHandle<()>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let hits = Arc::new(Mutex::new(Vec::new()));
    let captured = hits.clone();
    let handle = tokio::spawn(async move {
        while let Ok((mut socket, _)) = listener.accept().await {
            let captured = captured.clone();
            tokio::spawn(async move {
                let mut bytes = vec![0; 16384];
                let n = socket.read(&mut bytes).await.unwrap();
                let request = String::from_utf8_lossy(&bytes[..n]);
                let target = request.lines().next().unwrap().split_whitespace().nth(1).unwrap();
                captured.lock().unwrap().push(target.to_string());
                let body = if target.contains("/search/repositories") {
                    json!({"items":[{"full_name":"fixture/csp","default_branch":"main"}]}).to_string()
                } else if target.contains("/git/trees/") {
                    json!({"tree":[{"path":"tvbox.json","type":"blob","size":300}]}).to_string()
                } else if target.ends_with("tvbox.json") {
                    json!({"sites":[{"key":"csp","name":"CSP example","type":3,"api":"csp_4KZhinan",
                        "searchable":0,"ext":{"site":["http://catalog.invalid"]}}]}).to_string()
                } else { CATALOG.into() };
                let response = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                let _ = socket.write_all(response.as_bytes()).await;
            });
        }
    });
    (url, hits, handle)
}

#[tokio::test]
async fn csp_scan_enable_and_restart_preserve_configuration_and_provenance() {
    let state = tests::fixture().await;
    let (proxy, hits, server) = proxy().await;
    configure(&state, &proxy, false).unwrap();
    let result = scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
    let candidate = &result["candidates"][0];
    assert_eq!(candidate["api"], "csp_4KZhinan");
    assert_eq!(candidate["status"], "ready", "{result}");
    assert!(state.registry.get(&format!("github-{}", candidate["id"].as_str().unwrap())).is_none());
    enable(&state, candidate["id"].as_str().unwrap()).await.unwrap();
    let saved = read(&state.data_dir).unwrap().candidates[0].clone();
    let id = saved.provider_id.unwrap();
    let source = crate::persist::load_persisted(&state.data_dir).into_iter().find(|p| p.id() == id).unwrap();
    let PersistedProvider::Tvbox { api, ext, searchable, .. } = source else { panic!("CSP not persisted") };
    assert_eq!(api, "csp_4KZhinan");
    assert_eq!(searchable, Some(0));
    assert_eq!(serde_json::from_str::<Value>(&ext.unwrap()).unwrap()["site"][0], "http://catalog.invalid");
    assert_eq!(saved.repository, "fixture/csp");
    let restored = AppState::bootstrap(state.data_dir.clone()).await.unwrap();
    assert!(restored.registry.enabled_manifests().iter().any(|m| m.id == id && !m.capabilities.search));
    assert!(hits.lock().unwrap().iter().any(|url| url == "http://catalog.invalid/books/zuixin/"));
    server.abort();
}

#[test]
fn csp_candidates_keep_distinct_configs_and_resolve_resource_ext() {
    let rows = config_candidates(&json!({"sites":[
        {"key":"a","type":3,"api":"csp_AppGet","ext":{"site":["https://a.invalid"]}},
        {"key":"b","type":3,"api":"csp_AppGet","ext":{"site":["https://b.invalid"]}},
        {"key":"c","type":3,"api":"csp_AppGet","ext":{"site":["https://a.invalid"]}},
        {"key":"d","type":3,"api":"csp_AppGet","ext":"./data.json"}
    ]}), "fixture/csp", "https://config.invalid/sub/tvbox.json");
    assert_eq!(rows.len(), 3);
    assert!(rows.iter().all(|row| row.api == "csp_AppGet"));
    assert_eq!(rows[2].ext, "https://config.invalid/sub/data.json");
    assert_ne!(native_identity(&rows[0]), native_identity(&rows[1]));
}

#[tokio::test]
async fn csp_probe_does_not_fall_back_to_direct_or_accept_private_ext() {
    let (proxy, hits, server) = proxy().await;
    let client = strict_client(&proxy).unwrap();
    let mut candidate = Candidate { api:"csp_4KZhinan".into(), kind:Some(3),
        ext:json!({"site":["http://127.0.0.1:9"]}).to_string(), ..Default::default() };
    assert!(validate_candidate(&client, Some(reqwest::Proxy::all(&proxy).unwrap()), &candidate).await.is_err());
    assert!(hits.lock().unwrap().is_empty());
    candidate.ext = json!({"site":["http://catalog.invalid"]}).to_string();
    assert!(validate_candidate(&client, None, &candidate).await.is_err());
    server.abort();
    assert!(validate_candidate(&client, Some(reqwest::Proxy::all(&proxy).unwrap()), &candidate).await.is_err());
}

#[tokio::test]
async fn firstaid_discovery_uses_configured_proxy_and_recognizes_real_categories() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let proxy_url = format!("http://{}", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        for _ in 0..2 {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = vec![0; 4096];
            let size = socket.read(&mut request).await.unwrap();
            assert!(String::from_utf8_lossy(&request[..size]).starts_with("GET http://firstaid.invalid/jijiu "));
            let body = r#"<div id='b-1'></div><li class='list-br3'><a href='/jijiu/article/AbC.html'><div class='line-clamp1'>Example</div></a></li><div id='b-2'></div>"#;
            socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
        }
    });
    let client = strict_client(&proxy_url).unwrap();
    let candidate = Candidate { api: "csp_FirstAid".into(), kind: Some(3),
        ext: json!({"site":["http://firstaid.invalid"]}).to_string(), ..Default::default() };
    assert!(native_identity(&candidate).is_some());
    validate_candidate(&client, Some(reqwest::Proxy::all(&proxy_url).unwrap()), &candidate).await.unwrap();
    server.await.unwrap();
    assert!(validate_candidate(&client, Some(reqwest::Proxy::all(&proxy_url).unwrap()), &candidate).await.is_err());
}

#[tokio::test]
async fn qiwei_discovery_preserves_configuration_and_obeys_proxy_failure() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let proxy_url = format!("http://{}", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        for path in ["/", "/vt/1.html"] {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = vec![0; 4096];
            let size = socket.read(&mut request).await.unwrap();
            assert!(String::from_utf8_lossy(&request[..size]).starts_with(&format!("GET http://qiwei.invalid{path} ")));
            let body = r#"<a href='/mv/1.html' title='Film'><img src='/Poster.jpg'></a>"#;
            socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
        }
    });
    let client = strict_client(&proxy_url).unwrap();
    let config = json!({"sites":[{"key":"qiwei", "name":"Qiwei", "type":3, "api":"csp_Qiwei",
        "searchable":1, "ext":{"site":["http://qiwei.invalid"]}}]});
    let candidates = config_candidates(&config, "fixture/qiwei", "http://config.invalid/tv.json");
    let (jobs, skipped, _) = tvbox::collect_sites(&config, "http://config.invalid/tv.json");
    assert_eq!(jobs.len(), 1);
    assert!(skipped.is_empty());
    assert_eq!(candidates.len(), 1);
    assert_eq!(serde_json::from_str::<Value>(&candidates[0].ext).unwrap()["site"][0], "http://qiwei.invalid");
    validate_candidate(&client, Some(reqwest::Proxy::all(&proxy_url).unwrap()), &candidates[0]).await.unwrap();
    server.await.unwrap();
    assert!(validate_candidate(&client, Some(reqwest::Proxy::all(&proxy_url).unwrap()), &candidates[0]).await.is_err());
}

#[tokio::test]
async fn kanya_discovery_distinguishes_catalogue_from_verification_page() {
    let fixture = crate::csp::http_context::test_support::serve(|request| {
        let uri = request.uri.to_string();
        let body = if uri.starts_with("http://verification.invalid/") {
            "<title>人机验证</title>"
        } else {
            assert!(uri == "http://kanya.invalid/" || uri == "http://kanya.invalid/show/1--------1---.html", "{uri}");
            "<a href='/detail/1.html' title='Film'><img data-original='/poster.png'></a>"
        };
        axum::response::IntoResponse::into_response(body)
    }).await;
    let config = json!({"sites":[
        {"key":"kanya", "type":3, "api":"csp_Kanya", "searchable":1, "ext":"http://kanya.invalid"},
        {"key":"verify", "type":3, "api":"csp_Kanya", "searchable":1, "ext":"http://verification.invalid"}
    ]});
    let config_url = "http://config.invalid/tv.json";
    let candidates = config_candidates(&config, "fixture/kanya", config_url);
    let (jobs, skipped, _) = tvbox::collect_sites(&config, config_url);
    assert!(skipped.is_empty());
    assert_eq!(jobs.len(), 2);
    assert_eq!(candidates.len(), 2);
    assert_eq!(jobs[0].ext, candidates[0].ext);
    assert!(native_identity(&candidates[0]).is_some());
    let client = strict_client(&fixture.url).unwrap();
    let proxy = || Some(reqwest::Proxy::all(&fixture.url).unwrap());
    validate_candidate(&client, proxy(), &candidates[0]).await.unwrap();
    let error = validate_candidate(&client, proxy(), &candidates[1]).await.err().unwrap();
    assert!(error.contains("人机验证"), "{error}");
}

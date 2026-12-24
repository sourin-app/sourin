use super::*;
use axum::{http::StatusCode, response::IntoResponse, Json};

fn alias_rule() -> Value {
    json!({"分类":"电影$1", "分类url":"http://catalogue.invalid/items/{cateId}/{catePg}",
        "数组":"<article>&&</article>", "标题":"<b>&&</b>", "链接":"<id>&&</id>",
        "播放链接":"<media>&&</media>"})
}

#[tokio::test]
async fn xbpq_alias_distinguishes_http_failure_from_incomplete_rule_structure() {
    let proxy = crate::csp::http_context::test_support::serve(|request| match request.uri.path() {
        "/search/repositories" => Json(json!({"items":[{"full_name":"fixture/alias","default_branch":"main"}]})).into_response(),
        path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":100}]})).into_response(),
        path if path.ends_with("/tvbox.json") => {
            let sites = ["missing", "play", "link", "array", "other"].map(|key| json!({
                "key":key,"type":3,"api":"csp_xBPQ","ext":format!("./{key}.rule")
            }));
            Json(json!({"sites":sites})).into_response()
        }
        path if path.ends_with("/other.rule") => Json(json!({"version":1,"items":[]})).into_response(),
        path if path.ends_with(".rule") => {
            let field = match path.rsplit('/').next() {
                Some("play.rule") => "播放链接",
                Some("link.rule") => "链接",
                Some("array.rule") => "数组",
                _ => return StatusCode::NOT_FOUND.into_response(),
            };
            let mut rule = alias_rule();
            rule.as_object_mut().unwrap().remove(field).unwrap();
            Json(rule).into_response()
        }
        _ => StatusCode::NOT_FOUND.into_response(),
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy.url, false).unwrap();
    let scan = scan_at_with_token(&state, "http://github.invalid", "http://raw.invalid", || Ok(None)).await.unwrap();
    let rows = scan["candidates"].as_array().unwrap();
    assert_eq!(rows.len(), 5);
    for (key, expected) in [("missing", "failed"), ("other", "failed"), ("play", "needsConfiguration"),
        ("link", "needsConfiguration"), ("array", "needsConfiguration")] {
        let row = rows.iter().find(|r| r["key"] == key).unwrap();
        assert_eq!(row["status"], expected, "{key}");
        if key == "missing" { assert!(row["message"].as_str().unwrap().contains("404")); }
        if key == "other" { assert_eq!(row["message"], "CSP 规则文件未返回可用配置"); }
    }
    let hits = proxy.hits.lock().unwrap();
    assert_eq!(hits.iter().filter(|h| h.uri.path().ends_with(".rule")).count(), 5);
    assert!(!hits.iter().any(|h| h.uri.path().starts_with("/items/")));
}

fn alias_after_explicit_rules(api: &str) -> Value {
    let mut sites: Vec<_> = (0..MAX_XBPQ_RULES).map(|i| json!({"key":format!("first{i}"),
        "type":3,"api":format!("csp_{}", Xbpq::CLASS),"ext":format!("./first{i}.rule")})).collect();
    sites.push(json!({"key":"target","type":3,"api":api,"ext":"./target.rule"}));
    json!({"sites":sites})
}

#[tokio::test]
async fn xbpq_alias_rotates_from_deferred_to_one_verified_row_and_keeps_it_on_reopen() {
    check_alias_rotation("csp_xBPQ").await;
    check_alias_rotation("csp_xBPQ?v=1").await;
}

async fn check_alias_rotation(api: &'static str) {
    let served_target = AtomicBool::new(false);
    let proxy = crate::csp::http_context::test_support::serve(move |request| match request.uri.path() {
        "/search/repositories" => Json(json!({"items":[{"full_name":"fixture/alias","default_branch":"main"}]})).into_response(),
        path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":100}]})).into_response(),
        path if path.ends_with("/tvbox.json") => Json(alias_after_explicit_rules(api)).into_response(),
        path if path.ends_with("/target.rule") && served_target.swap(true, Ordering::Relaxed) => StatusCode::NOT_FOUND.into_response(),
        path if path.ends_with(".rule") => Json(alias_rule()).into_response(),
        "/items/1/1" => "<article><b>Example</b><id>item</id></article>".into_response(),
        _ => StatusCode::NOT_FOUND.into_response(),
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy.url, false).unwrap();
    let dir = state.data_dir.clone();
    let scan = |state: Arc<AppState>| async move {
        scan_at_with_token(&state, "http://github.invalid", "http://raw.invalid", || Ok(None)).await.unwrap()
    };
    let target = |view: Value| {
        let rows: Vec<_> = view["candidates"].as_array().unwrap().iter().filter(|r| r["key"] == "target").collect();
        assert_eq!(rows.len(), 1);
        rows[0].clone()
    };
    let check_requests = |scheduled: bool| {
        let hits = std::mem::take(&mut *proxy.hits.lock().unwrap());
        assert_eq!(hits.iter().filter(|h| h.uri.path().ends_with(".rule")).count(), MAX_XBPQ_RULES);
        assert_eq!(hits.iter().filter(|h| h.uri.path().ends_with("/target.rule")).count(), usize::from(scheduled));
    };
    let pending = target(scan(state.clone()).await);
    check_requests(false);
    assert_eq!(pending["status"], "deferred");
    assert_eq!(pending["checkedAt"], 0);
    assert!(enable(&state, pending["id"].as_str().unwrap()).await.is_err());
    let ready = target(scan(state).await);
    check_requests(true);
    assert_eq!(ready["status"], "ready");
    assert_eq!(ready["api"], format!("csp_{}", Xbpq::CLASS));
    assert_eq!(ready["ruleUrl"], "http://raw.invalid/fixture/alias/main/target.rule");
    let base = "http://raw.invalid/fixture/alias/main";
    let canonical = format!("{base}/tvbox.json|target|csp_{}|{base}/target.rule", Xbpq::CLASS);
    assert_eq!(ready["id"], format!("{:x}", Md5::digest(canonical)));
    assert_eq!(serde_json::from_str::<Value>(ready["ext"].as_str().unwrap()).unwrap(), alias_rule());
    let restored = AppState::bootstrap(dir.clone()).await.unwrap();
    assert_eq!(target(status(&restored).unwrap()), ready);
    assert_eq!(target(scan(restored.clone()).await), ready);
    check_requests(false);
    let failed = target(scan(restored).await);
    check_requests(true);
    assert_eq!(failed["status"], "failed");
    assert!(failed["message"].as_str().unwrap().contains("404"));
    for field in ["id", "api", "ruleUrl", "ext"] {
        assert_eq!(failed[field], ready[field], "{field}");
    }
    let reopened = AppState::bootstrap(dir).await.unwrap();
    assert_eq!(target(status(&reopened).unwrap()), failed);
}

#[tokio::test]
async fn xbpq_alias_updates_old_unsupported_even_when_measured_failures_fill_the_pool() {
    let proxy = crate::csp::http_context::test_support::serve(|request| match request.uri.path() {
        "/search/repositories" => Json(json!({"items":[{"full_name":"fixture/alias","default_branch":"main"}]})).into_response(),
        path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":100}]})).into_response(),
        path if path.ends_with("/tvbox.json") => Json(alias_after_explicit_rules("csp_xBPQ")).into_response(),
        _ => StatusCode::NOT_FOUND.into_response(),
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy.url, false).unwrap();
    let dir = state.data_dir.clone();
    let config = "http://raw.invalid/fixture/alias/main/tvbox.json";
    let rule = "http://raw.invalid/fixture/alias/main/target.rule";
    let id = format!("{:x}", Md5::digest(format!("{config}|target|csp_xBPQ|{rule}")));
    edit(&dir, |s| s.candidates.push(Candidate {
        id: id.clone(), key: "target".into(), kind: Some(3), api: "csp_xBPQ".into(),
        repository: "fixture/alias".into(), config_url: config.into(), rule_url: Some(rule.into()),
        status: "unsupported".into(), checked_at: 17, ..Default::default()
    })).unwrap();
    let view = scan_at_with_token(&state, "http://github.invalid", "http://raw.invalid", || Ok(None)).await.unwrap();
    let hits = std::mem::take(&mut *proxy.hits.lock().unwrap());
    assert_eq!(hits.iter().filter(|h| h.uri.path().ends_with(".rule")).count(), MAX_XBPQ_RULES);
    assert!(!hits.iter().any(|h| h.uri.path().ends_with("/target.rule")));
    let rows = view["candidates"].as_array().unwrap();
    assert_eq!(rows.len(), MAX_XBPQ_RULES + 1);
    assert_eq!(rows.iter().filter(|r| r["status"] == "failed" && r["message"].as_str().unwrap().contains("404")).count(), MAX_XBPQ_RULES);
    let target = rows.iter().find(|r| r["key"] == "target").unwrap();
    assert_eq!(target["id"], id);
    assert_eq!(target["ruleUrl"], rule);
    assert_eq!(target["status"], "deferred");
    assert_eq!(target["checkedAt"], 0);
    drop(state);
    let reopened = AppState::bootstrap(dir).await.unwrap();
    assert_eq!(status(&reopened).unwrap()["candidates"], view["candidates"]);
}

#[test]
fn opaque_ext_old_address_cleanup_requires_exact_uninstalled_identity() {
    let base = "https://config.invalid/feeds/source.json?version=2";
    let legacy = |api: &str, path: &str| {
        let url = format!("https://config.invalid/feeds/{path}");
        Candidate {
            id: format!("{:x}", Md5::digest(format!("{base}|key|{api}|{url}"))),
            config_url: base.into(), key: "key".into(), api: api.into(), rule_url: Some(url),
            status: "unsupported".into(), kind: Some(3), ..Default::default()
        }
    };
    let param = "Az2_xf-f".repeat(18);
    let old = legacy("csp_UnknownBoundary", &param);
    assert!(legacy_opaque_rule(&old));
    for other in [
        Candidate { id: "old-unmatched-id".into(), ..old.clone() },
        Candidate { key: "other".into(), ..old.clone() },
        Candidate { config_url: "https://other.invalid/feeds/source.json".into(), ..old.clone() },
        Candidate { status: "ready".into(), ..old.clone() },
        Candidate { provider_id: Some("installed".into()), ..old.clone() },
        Candidate { install_pending: true, ..old.clone() },
        Candidate { ext: "preserve".into(), ..old.clone() },
        legacy(&format!("csp_{}", Xbpq::CLASS), &param),
        legacy("csp_UnknownBoundary", &format!("{param}.json")),
    ] {
        assert!(!legacy_opaque_rule(&other));
    }
}

#[tokio::test]
async fn opaque_ext_is_not_requested_or_saved_and_keeps_exact_old_ids() {
    let base = "http://raw.invalid/fixture/opaque/main/tvbox.json";
    let items = [format!("{}=", "aB9+/cD//".repeat(27)), "Qr_72-xA".repeat(20)];
    let mut sites = Vec::new();
    let mut old = Vec::new();
    for ext in &items {
        let url = format!("http://raw.invalid/fixture/opaque/main/{ext}");
        let api = "csp_UnseenBoundary";
        old.push(Candidate {
            id: format!("{:x}", Md5::digest(format!("{base}|same|{api}|{url}"))),
            config_url: base.into(), key: "same".into(), api: api.into(), rule_url: Some(url),
            status: "unsupported".into(), kind: Some(3), checked_at: 1, ..Default::default()
        });
        sites.push(json!({"type":3,"key":"same","api":api,"ext":ext,"name":"renamed"}));
    }
    let config = json!({"sites":sites});
    let proxy = crate::csp::http_context::test_support::serve(move |request| match request.uri.path() {
        "/search/repositories" => Json(json!({"items":[{"full_name":"fixture/opaque","default_branch":"main"}]})).into_response(),
        path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":100}]})).into_response(),
        path if path.ends_with("/tvbox.json") => Json(config.clone()).into_response(),
        _ => StatusCode::NOT_FOUND.into_response(),
    }).await;
    for legacy in [false, true] {
        let state = tests::fixture().await;
        configure(&state, &proxy.url, false).unwrap();
        let dir = state.data_dir.clone();
        if legacy {
            edit(&dir, |s| s.candidates = old.clone()).unwrap();
            let before = std::fs::read(dir.join(FILE)).unwrap();
            let view = status(&state).unwrap();
            assert!(view["candidates"].as_array().unwrap().iter().all(|row| row.get("ruleUrl").is_none()));
            assert_eq!(before, std::fs::read(dir.join(FILE)).unwrap());
        }
        for _ in 0..2 {
            let view = scan_at_with_token(&state, "http://github.invalid", "http://raw.invalid", || Ok(None)).await.unwrap();
            assert_eq!(view["xbpqRuleRound"], 0);
            assert_eq!(view["coverage"]["unsupportedCandidates"], 2);
            assert!(items.iter().all(|ext| !view.to_string().contains(ext)));
        }
        drop(state);
        let restored = AppState::bootstrap(dir.clone()).await.unwrap();
        let saved = std::fs::read_to_string(dir.join(FILE)).unwrap();
        assert!(items.iter().all(|ext| !saved.contains(ext)));
        let view = status(&restored).unwrap();
        let rows = view["candidates"].as_array().unwrap();
        assert_eq!(rows.len(), 2);
        for row in &old {
            let hit = rows.iter().find(|r| r["id"] == row.id).unwrap();
            assert_eq!(hit["status"], "unsupported");
            assert_eq!(hit["ext"], "");
            assert!(hit.get("ruleUrl").is_none());
        }
    }
    assert!(proxy.hits.lock().unwrap().iter().all(|hit| {
        let path = hit.uri.path();
        path == "/search/repositories" || path.ends_with("/git/trees/main") || path.ends_with("/tvbox.json")
    }));
}

#[test]
fn opaque_ext_does_not_consume_a_rule_slot_or_hydrate_from_cache() {
    let base = "https://config.invalid/feeds/file.json";
    let opaque = "Ab8_x-77".repeat(20);
    let mut sites = vec![json!({"type":3,"key":"opaque","api":"csp_Unknown","ext":opaque})];
    for i in 0..MAX_XBPQ_RULES {
        sites.push(json!({"type":3,"key":format!("key-{i}"),"api":"csp_Unknown","ext":format!("rules/{i}.json")}));
    }
    let config = json!({"sites":sites});
    let inputs = vec![("fixture/repo".into(),base.into(),config.clone())];
    let urls = ordered_xbpq_rule_urls(&inputs, &DiscoveryRules::new());
    assert_eq!(urls.len(), MAX_XBPQ_RULES);
    assert!(urls.iter().all(|url| url.ends_with(".json")));
    let mut cache = DiscoveryRules::new();
    cache.insert(format!("https://config.invalid/feeds/{opaque}"), Ok(json!({
        "分类":"A$1", "分类url":"https://catalogue.invalid/items/{cateId}/{catePg}",
        "数组":"<e>&&</e>", "标题":"<t>&&</t>", "链接":"<id>&&</id>", "播放链接":"<url>&&</url>"
    })));
    let rows = candidates_with_rules(&config, "fixture/repo", base, Some(&cache), XBPQ_RULE_BUDGET);
    let row = rows.iter().find(|r| r.key == "opaque").unwrap();
    assert_eq!(row.api, "csp_Unknown");
    assert!(row.ext.is_empty() && row.rule_url.is_none());
}

#[tokio::test]
async fn xbpq_mirror_keeps_origin_and_does_not_assign_another_configs_404() {
    use std::sync::atomic::AtomicUsize;
    for install in [false, true] {
        for inline in [false, true] {
            let phase = Arc::new(AtomicUsize::new(0));
            let current = phase.clone();
            let proxy = crate::csp::http_context::test_support::serve(move |request| {
                let step = current.load(Ordering::Relaxed);
                let repo = if step == 0 { "original" } else { "mirror" };
                let body = json!({"分类":"A$1","分类url":"http://catalogue.invalid/items/{cateId}/{catePg}",
                    "数组":"<e>&&</e>","标题":"<t>&&</t>","链接":"<id>&&</id>"});
                match request.uri.path() {
                    "/search/repositories" => Json(json!({"items":[{"full_name":format!("fixture/{repo}"),"default_branch":"main"}]})).into_response(),
                    path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":100}]})).into_response(),
                    path if path.ends_with("/tvbox.json") => {
                        let ext = if inline { body } else { json!("http://rules.invalid/shared.rule") };
                        Json(json!({"sites":[{"type":3,"api":format!("csp_{}", Xbpq::CLASS),"key":repo,"name":repo,"ext":ext}]})).into_response()
                    }
                    "/shared.rule" if step < 2 => Json(body).into_response(),
                    "/items/1/1" => "<e><t>Title</t><id>id1</id></e>".into_response(),
                    _ => StatusCode::NOT_FOUND.into_response(),
                }
            }).await;
            let state = tests::fixture().await;
            configure(&state, &proxy.url, false).unwrap();
            let dir = state.data_dir.clone();
            let scan = |state: Arc<AppState>| async move {
                scan_at_with_token(&state, "http://github.invalid", "http://raw.invalid", || Ok(None)).await.unwrap()
            };
            let first = scan(state.clone()).await;
            let id = first["candidates"][0]["id"].as_str().unwrap();
            if install {
                let installed = enable(&state, id).await.unwrap();
                let provider = installed["candidates"][0]["providerId"].as_str().unwrap();
                crate::commands_provider::set_enabled_persisted(&state, provider, false).unwrap();
            }
            edit(&dir, |s| s.candidates[0].checked_at = 17).unwrap();
            let mut expected = read(&dir).unwrap().candidates.remove(0);
            phase.store(1, Ordering::Relaxed);
            scan(state.clone()).await;
            let middle = read(&dir).unwrap().candidates;
            assert_eq!(middle.len(), 1);
            assert!(middle[0].checked_at > 17);
            expected.checked_at = middle[0].checked_at;
            assert_eq!(serde_json::to_value(&middle[0]).unwrap(), serde_json::to_value(&expected).unwrap());
            if !inline {
                phase.store(2, Ordering::Relaxed);
                scan(state.clone()).await;
            }
            drop(state);
            let restored = AppState::bootstrap(dir.clone()).await.unwrap();
            let rows = read(&dir).unwrap().candidates;
            let original = rows.iter().find(|c| c.id == id).unwrap();
            assert_eq!(serde_json::to_value(original).unwrap(), serde_json::to_value(&expected).unwrap());
            if !inline {
                assert_eq!(rows.len(), 2);
                let mirror = rows.iter().find(|c| c.repository == "fixture/mirror").unwrap();
                assert_eq!(mirror.status, "failed");
                assert!(mirror.message.contains("404"));
            }
            if let Some(provider) = &expected.provider_id {
                assert!(restored.registry.get(provider).is_some());
                assert!(crate::commands::load_disabled(&dir).contains(provider));
            }
        }
    }
}

#[tokio::test]
async fn xbpq_mirror_old_mixed_id_requires_unique_exact_address_even_beyond_admission() {
    for blockers in [0, MAX_CONFIGURATION_CANDIDATES] {
        for case in ["exact", "other-key", "other-rule", "other-config", "ambiguous", "installed", "id-collision"] {
            let proxy = crate::csp::http_context::test_support::serve(move |request| {
                match request.uri.path() {
                    "/search/repositories" => Json(json!({"items":[{"full_name":"fixture/current","default_branch":"main"}]})).into_response(),
                    path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":100}]})).into_response(),
                    path if path.ends_with("/tvbox.json") => {
                        let mut sites: Vec<_> = (0..blockers).map(|i| json!({"key":format!("b{i}"),"type":3,
                            "api":format!("csp_{}", Xbpq::CLASS),"ext":{"标题":format!("missing-{i}")}})).collect();
                        sites.push(json!({"type":3,"api":format!("csp_{}", Xbpq::CLASS),"key":"current","ext":"http://rules.invalid/shared.rule"}));
                        Json(json!({"sites":sites})).into_response()
                    }
                    _ => StatusCode::NOT_FOUND.into_response(),
                }
            }).await;
            let state = tests::fixture().await;
            configure(&state, &proxy.url, false).unwrap();
            let dir = state.data_dir.clone();
            let mut old = Candidate {
                id: "previous-mirror-id".into(), config_url: "http://raw.invalid/fixture/current/main/tvbox.json".into(),
                repository: "fixture/current".into(), key: "current".into(), api: format!("csp_{}", Xbpq::CLASS),
                kind: Some(3), rule_url: Some("http://rules.invalid/shared.rule".into()),
                ext: json!({"分类":"A$1","分类url":"http://catalogue.invalid/{cateId}"}).to_string(),
                checked_at: 17, status: "ready".into(), ..Default::default()
            };
            match case {
                "other-key" => old.key = "different".into(),
                "other-rule" => old.rule_url = Some("http://rules.invalid/different.rule".into()),
                "other-config" => old.config_url = "http://raw.invalid/fixture/other/main/tvbox.json".into(),
                "installed" => old.provider_id = Some("github-original".into()),
                "id-collision" => {
                    old.id = format!("{:x}", Md5::digest(format!("{}|{}|{}|{}", old.config_url, old.key, old.api, old.rule_url.as_ref().unwrap())));
                    old.config_url = "http://raw.invalid/fixture/other/main/tvbox.json".into();
                }
                _ => (),
            }
            edit(&dir, |s| {
                s.candidates.push(old.clone());
                if case == "ambiguous" {
                    s.candidates.push(Candidate { id: "another-id".into(), ext: "different body".into(), ..old.clone() });
                }
            }).unwrap();
            scan_at_with_token(&state, "http://github.invalid", "http://raw.invalid", || Ok(None)).await.unwrap();
            drop(state);
            let restored = AppState::bootstrap(dir).await.unwrap();
            let rows = read(&restored.data_dir).unwrap().candidates;
            assert_eq!(proxy.hits.lock().unwrap().iter().filter(|h| h.uri.path() == "/shared.rule").count(), 1);
            let stored = rows.iter().find(|c| c.id == old.id).unwrap();
            if case == "exact" {
                assert_eq!(stored.status, "failed", "{blockers}");
                assert!(stored.message.contains("404"));
                assert!(stored.checked_at > 17);
                assert_eq!(rows.iter().filter(|c| c.rule_url == old.rule_url).count(), 1);
            } else {
                assert_eq!(serde_json::to_value(stored).unwrap(), serde_json::to_value(&old).unwrap(), "{case}");
                if case == "ambiguous" {
                    assert_eq!(rows.iter().find(|c|c.id == "another-id").unwrap().checked_at, 17);
                }
            }
        }
    }
}

#[tokio::test]
async fn legacy_rule_migration_requires_unique_evidence_before_admission() {
    fn rule(host: &str) -> Value {
        json!({"分类":"A$1", "分类url":format!("http://{host}.invalid/items/{{cateId}}/{{catePg}}"),
            "数组":"<entry>&&</entry>", "标题":"<title>&&</title>", "链接":"<id>&&</id>", "播放链接":"<media>&&</media>"})
    }
    assert!(crate::csp::xbpq::matches_inline_config(&rule("legacy").to_string()));
    for case in ["mirror", "deferred", "unavailable", "inferred", "distinct", "fragment", "known",
        "no-api-deferred", "no-api-404", "no-api-resolved", "inline-ambiguous", "inline-known", "inline-only"] {
        let proxy = crate::csp::http_context::test_support::serve(move |request| {
            match request.uri.path() {
                "/search/repositories" => Json(json!({"items":[{"full_name":"fixture/legacy","default_branch":"main"}]})).into_response(),
                path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":1200}]})).into_response(),
                path if path.ends_with("/tvbox.json") => {
                    let site = |key: &str, ext: &str| json!({"type":3,"key":key,"api":format!("csp_{}", Xbpq::CLASS),"ext":ext});
                    let mut sites = vec![site("same", "./a.rule")];
                    if case == "mirror" {
                        // The first B is kept, but its duplicate with the legacy key is discarded.
                        sites.push(site("other", "./b.rule"));
                    }
                    if matches!(case, "deferred" | "inferred" | "known" | "no-api-deferred") {
                        sites.extend((1..MAX_XBPQ_RULES).map(|i| site("filler", &format!("./{i}.rule"))));
                    }
                    let mut b = site("same", if case == "fragment" { "./a.rule#copy" } else { "./b.rule" });
                    if case == "inferred" { b["api"] = json!("csp_UnknownRemote"); }
                    if case.starts_with("no-api-") { b.as_object_mut().unwrap().remove("api"); }
                    if case != "inline-known" { sites.push(b); }
                    if case == "inline-only" { sites.clear(); }
                    if case.starts_with("inline-") {
                        let mut inline = site("same", "");
                        inline["ext"] = rule("unrelated");
                        sites.push(inline);
                    }
                    Json(json!({"sites":sites})).into_response()
                }
                path if path.ends_with("/a.rule") || (path.ends_with("/b.rule") && !matches!(case, "unavailable" | "no-api-404")) => {
                    let host = if case == "distinct" && path.ends_with("/b.rule") { "other" } else { "legacy" };
                    Json(rule(host)).into_response()
                }
                "/items/1/1" if request.uri.host() == Some("unrelated.invalid") => StatusCode::BAD_GATEWAY.into_response(),
                "/items/1/1" => "<entry><title>Title</title><id>one</id></entry>".into_response(),
                _ => StatusCode::NOT_FOUND.into_response(),
            }
        }).await;
        let state = tests::fixture().await;
        configure(&state, &proxy.url, false).unwrap();
        let url = "http://raw.invalid/fixture/legacy/main/tvbox.json";
        let mut old = Candidate {
            api: format!("csp_{}", Xbpq::CLASS), key: "same".into(), config_url: url.into(), kind: Some(3),
            ext: rule("legacy").to_string(),
            status: "ready".into(), checked_at: 17, ..Default::default()
        };
        old.id = legacy_candidate_id(&old);
        let expected = "http://raw.invalid/fixture/legacy/main/a.rule";
        if matches!(case, "known" | "inline-known") { old.rule_url = Some(expected.into()); }
        edit(&state.data_dir, |s| s.candidates.push(old.clone())).unwrap();
        enable(&state, &old.id).await.unwrap();
        let dir = state.data_dir.clone();
        let installed = read(&dir).unwrap().candidates.remove(0);
        let provider = installed.provider_id.as_ref().unwrap();
        crate::commands_provider::set_enabled_persisted(&state, provider, false).unwrap();
        scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
        drop(state);
        let restored = AppState::bootstrap(dir).await.unwrap();
        let rows = read(&restored.data_dir).unwrap().candidates;
        let saved = rows.iter().find(|c| c.id == old.id).unwrap();
        assert_eq!(rows.iter().filter(|c| c.id == old.id).count(), 1, "{case}");
        assert_eq!(saved.provider_id, installed.provider_id, "{case}");
        assert!(!restored.registry.enabled_manifests().iter().any(|row| &row.id == provider));
        if case.starts_with("no-api-") {
            let hits = proxy.hits.lock().unwrap();
            assert_eq!(hits.iter().filter(|h| h.uri.path().ends_with("/b.rule")).count(), usize::from(case != "no-api-deferred"));
            assert_eq!(rows.iter().any(|c| c.rule_url.as_deref().is_some_and(|url| url.ends_with("/b.rule"))), case == "no-api-resolved");
        }
        if case == "inline-only" {
            assert_eq!(saved.status, "failed", "a normal inline refresh must still report a measured failure");
            assert!(saved.checked_at > 17 && saved.rule_url.is_none());
        } else if matches!(case, "distinct" | "fragment" | "known" | "inline-known") {
            assert_eq!(saved.rule_url.as_deref(), Some(expected), "{case}");
            assert_eq!(saved.status, "ready", "{case}");
            assert!(saved.checked_at > 17, "{case}");
        } else {
            assert!(saved.rule_url.is_none(), "ambiguous legacy pairing: {case}");
            assert_eq!(serde_json::to_value(saved).unwrap(), serde_json::to_value(&installed).unwrap(), "{case}");
            assert!(rows.iter().any(|c| c.rule_url.as_deref() == Some(expected) && c.provider_id.is_none() && c.status == "ready"), "{case}");
        }
    }
}

#[tokio::test]
async fn measured_rule_failure_survives_local_and_global_configuration_caps_on_reopen() {
    for split in [false, true] {
        for private in [false, true] {
            for (n, change, install) in [
                (11, "404", true), (12, "404", true), (12, "404", false),
                (12, "invalid", true), (12, "other-url", true), (12, "other-key", false),
                (12, "old-invalid", false),
            ] {
                let changed = Arc::new(AtomicBool::new(false));
                let stage = changed.clone();
                let proxy = crate::csp::http_context::test_support::serve(move |request| {
                    let second = stage.load(Ordering::Relaxed);
                    let blocker = |i| {
                        let ext = if private {
                            json!(format!("http://127.0.0.1/private-{i}"))
                        } else {
                            json!({"标题":format!("missing-{i}")})
                        };
                        json!({"key":format!("b{i}"),"type":3,"api":format!("csp_{}",Xbpq::CLASS),"ext":ext})
                    };
                    match request.uri.path() {
                        "/search/repositories" => Json(json!({"items":[{"full_name":"fixture/admit","default_branch":"main"}]})).into_response(),
                        path if path.ends_with("/git/trees/main") => Json(json!({"tree":[{"path":"tvbox.json","type":"blob","size":1200}]})).into_response(),
                        path if path.ends_with("/tvbox.json") => {
                            // In split mode the first pass over the children fills the global pool.
                            let count = if !second { 0 } else if split { 1 } else { n };
                            let mut sites: Vec<_> = (0..count).map(blocker).collect();
                            let key = if second && change == "other-key" { "different" } else { "target" };
                            let ext = if second && change == "other-url" { "./other.rule" } else { "./same.rule" };
                            sites.push(json!({"name":"same name","key":key,"type":3,"api":format!("csp_{}",Xbpq::CLASS),"ext":ext}));
                            let children: Vec<_> = if split && second {
                                (1..n).map(|i| format!("./child-{i}.txt")).collect()
                            } else { Vec::new() };
                            Json(json!({"sites":sites,"urls":children})).into_response()
                        }
                        path if path.contains("/child-") => {
                            let i = path.rsplit_once('-').unwrap().1.trim_end_matches(".txt").parse::<i32>().unwrap();
                            Json(json!({"sites":[blocker(i)]})).into_response()
                        }
                        path if path.ends_with(".rule") => {
                            if !second && change == "old-invalid" {
                                Json(json!({"编码":"gb2312"})).into_response()
                            } else if !second {
                                Json(json!({"分类":"A$1","分类url":"http://catalogue.invalid/items/{cateId}/{catePg}",
                                    "数组":"<e>&&</e>","标题":"<t>&&</t>","链接":"<id>&&</id>"})).into_response()
                            } else if change == "invalid" {
                                Json(json!({"编码":"gb2312"})).into_response()
                            } else {
                                (StatusCode::NOT_FOUND, "private body marker").into_response()
                            }
                        }
                        "/items/1/1" => "<e><t>Title</t><id>id1</id></e>".into_response(),
                        _ => StatusCode::BAD_REQUEST.into_response(),
                    }
                }).await;
                let state = tests::fixture().await;
                configure(&state, &proxy.url, false).unwrap();
                let scan = |state: Arc<AppState>| async move {
                    scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap()
                };
                let first = scan(state.clone()).await;
                let first_row = &first["candidates"][0];
                assert_eq!(first_row["status"], if change == "old-invalid" { "needsConfiguration" } else { "ready" });
                let id = first_row["id"].as_str().unwrap();
                if install { enable(&state, id).await.unwrap(); }
                let dir = state.data_dir.clone();
                edit(&dir, |stored| stored.candidates[0].checked_at = 17).unwrap();
                let original = status(&state).unwrap()["candidates"][0].clone();
                proxy.hits.lock().unwrap().clear();
                changed.store(true, Ordering::Relaxed);
                let result = scan(state.clone()).await;
                let get = |value: &Value| value["candidates"].as_array().unwrap().iter()
                    .find(|r| r["id"] == id).unwrap().clone();
                let measured = get(&result);
                assert_eq!(result["coverage"]["nativeCandidates"], 12);
                let blockers = result["candidates"].as_array().unwrap().iter()
                    .filter(|r| r["key"].as_str().unwrap().starts_with('b')).count();
                assert_eq!(blockers, n as usize);
                let disk = read(&dir).unwrap().candidates.into_iter().find(|c| c.id == id).unwrap();
                assert_eq!(disk.status, measured["status"].as_str().unwrap());
                drop(state);
                let restored = AppState::bootstrap(dir).await.unwrap();
                let reopened = get(&status(&restored).unwrap());
                assert_eq!(reopened, measured);
                assert_eq!(reopened["installed"], install);
                if n == 12 {
                    let mut identity = reopened.clone();
                    for field in ["status", "message", "checkedAt"] { identity[field] = original[field].clone(); }
                    assert_eq!(identity, original);
                }
                let hits = proxy.hits.lock().unwrap();
                assert_eq!(hits.iter().filter(|h| h.uri.path().ends_with(".rule")).count(), 1);
                assert!(!hits.iter().any(|h| h.uri.host() == Some("127.0.0.1")));
                if matches!(change, "other-key" | "other-url" | "old-invalid") {
                    assert_eq!(original, reopened);
                } else {
                    assert_ne!(disk.checked_at, 17);
                    assert_eq!(disk.status, if change == "404" { "failed" } else { "needsConfiguration" });
                    if change == "404" {
                        assert_eq!(reopened["message"], "CSP 规则文件请求失败（HTTP 404）");
                    }
                }
            }
        }
    }
}

#[test]
fn ambiguous_unmatched_or_unmeasured_rules_cannot_update_saved_state() {
    let old = Candidate {
        id: "old".into(), config_url: "http://config.invalid/tv.json".into(), key: "same".into(),
        kind: Some(3), api: format!("csp_{}", Xbpq::CLASS), rule_url: Some("http://config.invalid/a.rule".into()),
        status: "ready".into(), ..Default::default()
    };
    let mut failed = old.clone();
    failed.status = "failed".into();
    failed.message = "HTTP 404".into();
    let rules = DiscoveryRules::from([(old.rule_url.clone().unwrap(), Err("HTTP 404".into()))]);
    for case in ["duplicate", "unmeasured", "wrong-key", "wrong-rule", "old-failed", "old-deferred", "pending"] {
        let mut row = old.clone();
        let mut next = failed.clone();
        match case {
            "old-failed" => row.status = "failed".into(),
            "old-deferred" => row.status = "deferred".into(),
            "pending" => row.status = "needsConfiguration".into(),
            "wrong-key" => next.key = "next".into(),
            "wrong-rule" => next.rule_url = Some("http://config.invalid/b.rule".into()),
            _ => (),
        }
        let mut saved = vec![row.clone()];
        if case == "duplicate" { saved.push(row.clone()); }
        let mut checks = RuleChecks::watch(&saved);
        let empty = DiscoveryRules::new();
        checks.observe(&next, Some(if case == "unmeasured" { &empty } else { &rules }));
        checks.apply(&mut row);
        assert_eq!(serde_json::to_value(row).unwrap(), serde_json::to_value(&saved[0]).unwrap());
    }
}

#[tokio::test]
async fn deadline_only_fails_started_requests_and_leaves_the_queue_deferred() {
    use tokio::io::AsyncReadExt;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let client = strict_client(&format!("http://{}", listener.local_addr().unwrap())).unwrap();
    let urls: Vec<_> = (0..5).map(|i| format!("http://rules.invalid/{i}")).collect();
    let sites: Vec<_> = urls.iter().map(|url| json!({
        "type":3,"api":format!("csp_{}", Xbpq::CLASS),"ext":url,"key":url
    })).collect();
    let config = json!({"sites":sites});
    let mut previous = config_candidates(&config, "fixture/repo", "http://config.invalid/tv.json");
    for row in &mut previous { row.status = "ready".into(); }
    let mut checks = RuleChecks::watch(&previous);
    let deadline = tokio::time::Instant::now() + Duration::from_secs(4);
    let mut rules = DiscoveryRules::new();
    let hold = async {
        let mut sockets = Vec::new();
        for _ in 0..XBPQ_RULE_CONCURRENCY {
            let (mut socket, _) = tokio::time::timeout_at(deadline, listener.accept()).await.unwrap().unwrap();
            let mut bytes = [0; 128];
            assert!(socket.read(&mut bytes).await.unwrap() > 0);
            sockets.push(socket);
        }
        tokio::time::pause();
        tokio::time::advance(Duration::from_secs(5)).await;
        sockets
    };
    let (_held, ()) = tokio::join!(hold, fetch_xbpq_rules(&client, &urls, deadline, MAX_XBPQ_RULES, &mut rules));
    assert_eq!(rules.len(), XBPQ_RULE_CONCURRENCY);
    assert!(!rules.contains_key(&urls[4]));
    assert!(rules.values().all(|result| result.as_ref().unwrap_err() == XBPQ_RULE_TIMEOUT));
    let rows = candidates_with_checks(&config, "fixture/repo", "http://config.invalid/tv.json",
        Some(&rules), XBPQ_RULE_TIMEOUT, &mut checks);
    for (i, old) in previous.iter_mut().enumerate() {
        let current = rows.iter().find(|c| c.id == old.id).unwrap();
        checks.apply(old);
        if i < XBPQ_RULE_CONCURRENCY {
            assert_eq!(current.status, "failed");
            assert_eq!(old.status, "failed");
        } else {
            assert_eq!(current.status, "deferred");
            assert_eq!(old.status, "ready");
        }
    }
}

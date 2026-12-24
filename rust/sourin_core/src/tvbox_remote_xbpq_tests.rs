use super::{check_tvbox_updates, import_tvbox_config, update_tvbox_source};
use crate::commands_provider::get_provider_config;
use crate::csp::http_context::test_support::{scratch, serve};
use crate::csp::xbpq::Xbpq;
use crate::model::PersistedProvider;
use crate::provider::ListRequest;
use crate::source_catalog::{catalog, command_select};
use crate::state::AppState;
use axum::{http::StatusCode, response::IntoResponse, Json};
use serde_json::{json, Value};
use std::sync::{
    atomic::{AtomicUsize, Ordering},
    Arc,
};

pub(super) fn rules(origin: &str, path: &str) -> Value {
    json!({
        "分类": "Catalogue$1",
        "分类url": format!("{origin}/{path}/{{cateId}}/{{catePg}}"),
        "数组": "<entry>&&</entry>",
        "标题": "<title>&&</title>",
        "链接": "<id>&&</id>",
        "播放链接": "<media>&&</media>"
    })
}

fn assert_rule_failure(outcome: &Value, fixture_url: &str) {
    assert_eq!(outcome["failed"].as_array().unwrap().len(), 1);
    let reason = outcome["failed"][0]["reason"].as_str().unwrap();
    assert!(reason.contains("404"));
    for private_value in [fixture_url, "fixture-query-value", "fixture-response-body"] {
        assert!(!reason.contains(private_value));
    }
}

#[test]
fn opaque_ext_only_blocks_long_bare_unknown_csp_parameters() {
    let base = "https://config.invalid/list/sub.json";
    let url = |api: &str, ext: &str| super::remote_xbpq_rule_url(&json!({"type":3,"api":api,"ext":ext}), base);
    let unknown = "csp_UnknownBoundary";
    for raw in ["A9b+XY/a".repeat(16), "Az8_Y-h2".repeat(24), format!("{}==", "Aa5".repeat(56))] {
        assert!(url(unknown, &raw).is_none());
        assert!(url(&format!("csp_{}", Xbpq::CLASS), &raw).is_some());
        for path in [format!("./{raw}"),format!("../{raw}"),format!("/{raw}"), format!("{raw}.json"),
            format!("https://config.invalid/{raw}"), format!("{raw}?rev=1")] {
            assert!(url(unknown, &path).is_some());
        }
    }
    for path in ["rules.json", "rules/season", "sitemap", "rules/中文.json", "a$$$b"] {
        assert!(url(unknown, path).is_some());
    }
    assert!(url(unknown, &"a".repeat(127)).is_some());
}

#[tokio::test]
async fn opaque_ext_never_requested_during_import_preview_or_update() {
    let opaque = "Az9+bc/De".repeat(24);
    let value = opaque.clone();
    let fixture = serve(move |request| {
        let origin = format!("http://{}", request.headers["host"].to_str().unwrap());
        match request.uri.path() {
            "/sub.json" => Json(json!({"sites":[
                {"key":"hidden","type":3,"api":"csp_Unknown","ext":value},
                {"key":"config","type":3,"api":"csp_Config","ext":"./settings.json"},
                {"key":"push","type":3,"api":"csp_Push","ext":"./push.json"},
                {"key":"working","name":"Working","type":3,"api":"csp_Unknown","ext":"rules.json"}
            ]})).into_response(),
            "/rules.json" => Json(rules(&origin, "items")).into_response(),
            "/items/1/1" => "<entry><title>Example</title><id>1</id></entry>".into_response(),
            _ => StatusCode::NOT_FOUND.into_response(),
        }
    }).await;
    let state = AppState::bootstrap(scratch("opaque-ext")).await.unwrap();
    let imported = import_tvbox_config(&state, &format!("{}/sub.json", fixture.url)).await.unwrap();
    assert_eq!(imported["imported"].as_array().unwrap().len(), 1);
    let id = imported["imported"][0]["id"].as_str().unwrap();
    let preview = check_tvbox_updates(&state, Some(id)).await.unwrap();
    let updated = update_tvbox_source(&state, id, true, true).await.unwrap();
    assert_eq!(preview["items"][0]["remoteUnsupported"], 2);
    assert_eq!(preview["items"][0]["tools"], imported["tools"]);
    assert_eq!(updated["tools"], json!([{"name":"push", "stage":"tool", "action":"pushLink"}]));
    assert_eq!(updated["unsupported"], imported["skipped"]);
    assert_eq!(updated["failed"], json!([]));
    assert_eq!(updated["deleted"], json!([]));
    for result in [&imported, &preview, &updated] {
        assert!(!result.to_string().contains(&opaque));
    }
    let hits = fixture.hits.lock().unwrap();
    assert_eq!(hits.iter().filter(|hit| hit.uri.path() == "/rules.json").count(), 3);
    assert!(hits.iter().all(|hit| matches!(hit.uri.path(), "/rules.json" | "/sub.json" | "/items/1/1")));
}

#[test]
fn subscription_tool_priority_keeps_inline_and_remote_inputs_out_of_xbpq() {
    let base = "https://config.invalid/feed.json";
    for api in ["csp_Config", "csp_Push"] {
        for ext in [rules("https://catalogue.invalid", "items"), json!("./rules.json")] {
            let site = json!({"key":"tool", "type":3, "api":api, "ext":ext});
            assert_eq!(super::site_api(&site, base), api);
            assert_eq!(super::remote_xbpq_rule_url(&site, base), None);
        }
    }
    let registered = json!({"type":3, "api":"csp_AppYsV2", "ext":"https://config.invalid/a$$$b"});
    assert_eq!(super::remote_xbpq_rule_url(&registered, base), None);
}

#[test]
fn subscription_tool_priority_preserves_unknown_rule_controls() {
    let base = "https://config.invalid/feeds/source.json";
    let inline = json!({"type":3, "api":"csp_UnseenBoundary", "ext":rules("https://catalogue.invalid", "items")});
    assert_eq!(crate::csp::class_of(&super::site_api(&inline, base)), Some(Xbpq::CLASS));
    let incomplete = json!({"分类":"Catalogue$1", "分类url":"https://catalogue.invalid/{cateId}"});
    for ext in [Value::Null, json!(""), json!({"site":["https://catalogue.invalid"]}), incomplete.clone()] {
        let mut site = json!({"type":3, "api":"csp_UnseenBoundary", "ext":ext});
        assert_eq!(super::site_api(&site, base), "csp_UnseenBoundary");
        assert_eq!(super::remote_xbpq_rule_url(&site, base), None);
        assert!(!super::apply_remote_xbpq_rule(&mut site, &incomplete));
        let (jobs, skipped, _) = super::collect_sites(&json!({"sites":[site]}), base);
        assert!(jobs.is_empty());
        assert_eq!(skipped[0]["stage"], "type");
    }
    for (ext, expected) in [
        ("../rules.json", "https://config.invalid/rules.json"),
        ("https://config.invalid/price$$$tag.json", "https://config.invalid/price$$$tag.json"),
        ("https://config.invalid/price%24%24%24tag.json", "https://config.invalid/price%24%24%24tag.json"),
    ] {
        let site = json!({"type":3, "api":"csp_UnseenBoundary", "ext":ext});
        assert_eq!(super::remote_xbpq_rule_url(&site, base).as_deref(), Some(expected));
    }
}

#[tokio::test]
async fn subscription_tool_priority_import_never_requests_tool_rules() {
    let fixture = serve(|request| {
        if request.uri.path() == "/valid.json" {
            Json(rules("http://catalogue.invalid", "items")).into_response()
        } else {
            StatusCode::NOT_FOUND.into_response()
        }
    }).await;
    let state = AppState::bootstrap(scratch("tool-priority")).await.unwrap();
    let before = state.registry.manifests().len();
    for api in ["csp_Config", "csp_Push"] {
        for ext in [rules(&fixture.url, "items"),
            json!(format!("{}/valid.json", fixture.url)),
            json!(format!("{}/missing.json", fixture.url)),
        ] {
            let input = json!({"sites":[{"key":"tool", "type":3, "api":api, "ext":ext}]}).to_string();
            let result = import_tvbox_config(&state, &input).await.unwrap();
            assert_eq!(result["imported"], json!([]));
            if api == "csp_Config" {
                assert_eq!(result["tools"], json!([]));
                assert_eq!(result["skipped"], json!([{
                    "name":"tool", "type":3, "stage":"type", "reason":"csp_Config 尚未实现"
                }]));
            } else {
                assert_eq!(result["skipped"], json!([]));
                assert_eq!(result["tools"], json!([{"name":"tool", "stage":"tool", "action":"pushLink"}]));
            }
        }
    }
    assert_eq!(state.registry.manifests().len(), before);
    assert!(fixture.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn subscription_tool_priority_shared_rule_is_fetched_only_for_content() {
    let fixture = serve(|request| {
        let origin = format!("http://{}", request.headers["host"].to_str().unwrap());
        match request.uri.path() {
            "/rule.json" => Json(rules(&origin, "items")).into_response(),
            "/items/1/1" => "<entry><title>Only content</title><id>one</id></entry>".into_response(),
            _ => StatusCode::NOT_FOUND.into_response(),
        }
    }).await;
    let state = AppState::bootstrap(scratch("tool-shared-rule")).await.unwrap();
    let ext = format!("{}/rule.json", fixture.url);
    let input = json!({"sites":[
        {"key":"config", "type":3, "api":"csp_Config", "ext":ext},
        {"key":"push", "type":3, "api":"csp_Push", "ext":ext},
        {"key":"content", "type":3, "api":"csp_UnseenBoundary", "ext":ext},
    ]}).to_string();
    let result = import_tvbox_config(&state, &input).await.unwrap();
    assert_eq!(result["imported"].as_array().unwrap().len(), 1);
    assert_eq!(result["imported"][0]["name"], "content");
    assert_eq!(result["imported"][0]["api"], "csp_XBPQ");
    assert_eq!(result["tools"], json!([{"name":"push", "stage":"tool", "action":"pushLink"}]));
    assert_eq!(result["skipped"], json!([{
        "name":"config", "type":3, "stage":"type", "reason":"csp_Config 尚未实现"
    }]));
    let hits = fixture.hits.lock().unwrap();
    assert_eq!(hits.iter().filter(|hit| hit.uri.path() == "/rule.json").count(), 1);
    assert_eq!(hits.iter().filter(|hit| hit.uri.path() == "/items/1/1").count(), 1);
}

#[tokio::test]
async fn remote_xbpq_update_keeps_unavailable_member_and_refreshes_original_id() {
    let phase = Arc::new(AtomicUsize::new(0));
    let remote = phase.clone();
    let fixture = serve(move |request| {
        let phase = remote.load(Ordering::Relaxed);
        let origin = format!("http://{}", request.headers["host"].to_str().unwrap());
        match request.uri.path() {
            "/feeds/subscription.json" => {
                let added = if phase == 0 {
                    json!({"key":"b", "name":"Removed site", "type":3,
                        "api":"csp_UnseenB", "ext":rules(&origin, "before")})
                } else {
                    json!({"key":"c", "name":"Same name", "type":3,
                        "api":"csp_UnseenC", "ext":rules(&origin, "new")})
                };
                Json(json!({"sites":[
                    {"key":"a", "name":"Same name", "type":3, "api":"csp_UnseenA",
                    "ext":"./rules-a?fixture=fixture-query-value"},
                    added
                ]})).into_response()
            }
            "/feeds/rules-a" if phase == 1 => {
                (StatusCode::NOT_FOUND, "fixture-response-body").into_response()
            }
            "/feeds/rules-a" => {
                let path = if phase == 0 { "before" } else { "after" };
                Json(rules(&origin, path)).into_response()
            }
            "/before/1/1" => "<entry><title>Before</title><id>before</id></entry>".into_response(),
            "/new/1/1" => "<entry><title>New</title><id>new</id></entry>".into_response(),
            "/after/1/1" => "<entry><title>After</title><id>after</id></entry>".into_response(),
            _ => StatusCode::NOT_FOUND.into_response(),
        }
    }).await;
    let dir = scratch("remote-xbpq-update");
    let state = AppState::bootstrap(dir.clone()).await.unwrap();
    let imported = import_tvbox_config(&state, &format!("{}/feeds/subscription.json", fixture.url))
        .await.unwrap();
    let imported_rows = imported["imported"].as_array().unwrap();
    assert_eq!(imported_rows.len(), 2);
    let id_for = |name: &str| {
        imported_rows.iter().find(|row| row["name"] == name).unwrap()["id"]
            .as_str().unwrap().to_owned()
    };
    let a = id_for("Same name");
    let b = id_for("Removed site");
    let config = get_provider_config(&state, &a).unwrap().unwrap();
    let PersistedProvider::Tvbox { api, ext: Some(ext), .. } = &config else {
        panic!("remote rule should be persisted as TVBox configuration");
    };
    assert_eq!(crate::csp::class_of(api), Some(Xbpq::CLASS));
    assert_eq!(serde_json::from_str::<Value>(ext).unwrap(), rules(&fixture.url, "before"));
    let saved = serde_json::to_value(config).unwrap();

    let snapshot = catalog(&state).unwrap();
    let group = snapshot.groups.iter().find(|group| group.provider_ids.contains(&a)).unwrap();
    command_select(&state, &group.id, &[]).unwrap();
    let assert_a_preserved = |state: &AppState| {
        assert_eq!(serde_json::to_value(get_provider_config(state, &a).unwrap().unwrap()).unwrap(), saved);
        assert!(!state.registry.enabled_manifests().iter().any(|manifest| manifest.id == a));
        let snapshot = catalog(state).unwrap();
        let preserved = snapshot.groups.iter().find(|row| row.id == group.id).unwrap();
        assert_eq!(preserved.provider_ids, vec![a.clone()]);
        assert!(preserved.selected_provider_ids.is_empty());
    };

    phase.store(1, Ordering::Relaxed);
    let checked = check_tvbox_updates(&state, Some(&a)).await.unwrap();
    let diff = &checked["items"][0];
    assert_eq!(diff["added"].as_array().unwrap().len(), 1);
    assert_eq!(diff["added"][0]["key"], "c");
    assert_eq!(diff["removed"].as_array().unwrap().len(), 1);
    assert_eq!(diff["removed"][0]["id"], b);
    assert_eq!(diff["changed"], json!([]));

    let updated = update_tvbox_source(&state, &a, true, true).await.unwrap();
    assert_rule_failure(&updated, &fixture.url);
    assert_eq!(updated["added"].as_array().unwrap().len(), 1);
    assert_eq!(updated["deleted"].as_array().unwrap().len(), 1);
    assert_eq!(updated["deleted"][0]["id"], b);
    assert_eq!(updated["changed"], json!([]));
    let c = updated["added"][0]["id"].as_str().unwrap();
    assert_ne!(c, a);
    assert_ne!(c, b);
    assert_a_preserved(&state);
    assert!(state.registry.get(&b).is_none());

    drop(state);
    let restored = AppState::bootstrap(dir).await.unwrap();
    assert_a_preserved(&restored);
    assert!(restored.registry.get(c).is_some());
    assert!(restored.registry.get(&b).is_none());
    let request = ListRequest { category_id: "1".into(), page: 1, ..Default::default() };
    let provider = restored.registry.get(&a).unwrap();
    let listed = provider.list(request.clone()).await.unwrap();
    assert_eq!(listed.items[0].id.native, "before");

    let retry = update_tvbox_source(&restored, &a, true, true).await.unwrap();
    assert_rule_failure(&retry, &fixture.url);
    assert_eq!(retry["updated"], false);
    assert_a_preserved(&restored);

    phase.store(2, Ordering::Relaxed);
    let recovered = update_tvbox_source(&restored, &a, true, true).await.unwrap();
    assert_eq!(recovered["failed"], json!([]));
    assert_eq!(recovered["added"], json!([]));
    assert_eq!(recovered["deleted"], json!([]));
    assert_eq!(recovered["changed"].as_array().unwrap().len(), 1);
    assert_eq!(recovered["changed"][0]["id"], a);
    assert!(!restored.registry.enabled_manifests().iter().any(|manifest| manifest.id == a));
    let provider = restored.registry.get(&a).unwrap();
    let listed = provider.list(request).await.unwrap();
    assert_eq!(listed.items[0].id.native, "after");
}

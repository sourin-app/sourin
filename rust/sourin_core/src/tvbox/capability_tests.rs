use super::import_tvbox_config;
use crate::commands_provider::{reload_plugins, set_enabled_persisted};
use crate::csp::http_context::test_support::{scratch, serve};
use crate::model::{MediaId, PlayRequest};
use crate::state::{plugins_dir, AppState};
use axum::{http::StatusCode, response::IntoResponse, Json};
use serde_json::json;
use std::{fs, path::PathBuf};

const PLUGIN: &str = r#"
/** @id fixture-owner @name Fixture @version 1.0.0 @csp FixtureDelegate */
globalThis.plugin = {
  capabilities: { vod: true, search: true },
  async home() {
    return [{ id: 'section', title: 'v1', source: { type: 'category', categoryId: '1' },
              items: [{ id: 'shared', title: host.runtime.ext }] }];
  },
  async search(keyword, page) {
    return { page, items: [{ id: 'shared', title: keyword + ':' + host.runtime.ext }] };
  },
  async detail(id) {
    return { id, title: host.runtime.ext, episodes: [{ id: 'part', title: 'Part' }] };
  },
  async resolve(id, req) {
    return [{ kind: 'mp4', label: 'Part', url: host.runtime.ext + '/' + id + '/' + req.episodeId + '.mp4' }];
  }
};
"#;

struct TestDir(PathBuf);

impl TestDir {
    fn new() -> Self {
        let dir = scratch("capability");
        for (file, config) in [
            ("github-discovery.json", r#"{"automatic":false}"#),
            ("tvbox-update-schedule.json", r#"{"enabled":false,"intervalSecs":86400}"#),
            ("global-proxy.json", r#"{"mode":"direct","scope":"all"}"#),
        ] {
            fs::write(dir.join(file), config).unwrap();
        }
        Self(dir)
    }
}

impl Drop for TestDir {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.0).unwrap();
    }
}

async fn assert_source(state: &AppState, id: &str, ext: &str, version: &str) {
    let source = state.registry.get(id).unwrap();
    assert_eq!(source.manifest().kind, "tvbox");
    let expected = MediaId::new(id, "shared");
    let home = source.home().await.unwrap();
    assert_eq!(home[0].title, version);
    assert_eq!(home[0].items[0].title, ext);
    assert_eq!(home[0].items[0].id, expected);
    let page = source.search("query", 2).await.unwrap();
    assert_eq!(page.page, 2);
    assert_eq!(page.items[0].title, format!("query:{ext}"));
    assert_eq!(page.items[0].id, expected);
    let detail = source.detail(&page.items[0].id).await.unwrap();
    assert_eq!(detail.id, expected);
    assert_eq!(detail.title, ext);
    let request = PlayRequest {
        episode_id: Some(detail.episodes[0].id.clone()),
        ..Default::default()
    };
    let streams = source.resolve(&detail.id, &request).await.unwrap();
    assert_eq!(streams[0].url, format!("{ext}/shared/part.mp4"));
}

#[tokio::test]
async fn delegated_sites_keep_ext_and_identity_across_disable_reload_and_restart() {
    let fixture = serve(|_| StatusCode::NOT_FOUND.into_response()).await;
    let dir = TestDir::new();
    let plugins = plugins_dir(&dir.0);
    fs::create_dir_all(&plugins).unwrap();
    let script = plugins.join("fixture-owner.js");
    fs::write(&script, PLUGIN).unwrap();
    let state = AppState::bootstrap(dir.0.clone()).await.unwrap();
    let a = format!("{}/first", fixture.url);
    let b = format!("{}/second", fixture.url);
    let input = json!({"sites":[
        {"key":"a", "name":"First", "type":3, "api":"csp_FixtureDelegate", "ext":a},
        {"key":"b", "name":"Second", "type":3, "api":"csp_FixtureDelegate", "ext":b}
    ]}).to_string();
    let result = import_tvbox_config(&state, &input).await.unwrap();
    assert_eq!(result["skipped"], json!([]));
    let rows = result["imported"].as_array().unwrap();
    assert_eq!(rows.len(), 2);
    let first = rows[0]["id"].as_str().unwrap();
    let second = rows[1]["id"].as_str().unwrap();
    assert_ne!(first, second);
    assert_source(&state, first, &a, "v1").await;
    assert_source(&state, second, &b, "v1").await;

    let stale = state.registry.get(first).unwrap();
    assert!(set_enabled_persisted(&state, "fixture-owner", false).unwrap());
    assert!(stale.home().await.is_err());
    assert!(state.registry.get(first).is_none());
    assert!(state.registry.get(second).is_none());
    let disabled = import_tvbox_config(&state, &input).await.unwrap();
    assert_eq!(disabled["imported"], json!([]));
    assert_eq!(disabled["skipped"].as_array().unwrap().len(), 2);
    assert!(set_enabled_persisted(&state, "fixture-owner", true).unwrap());
    assert_source(&state, first, &a, "v1").await;

    let old = state.registry.get(second).unwrap();
    fs::write(&script, PLUGIN.replace("v1", "v2").replace("1.0.0", "2.0.0")).unwrap();
    reload_plugins(&state).await.unwrap();
    assert!(old.home().await.is_err());
    assert_source(&state, first, &a, "v2").await;
    assert_source(&state, second, &b, "v2").await;
    drop(state);
    let restored = AppState::bootstrap(dir.0.clone()).await.unwrap();
    assert_source(&restored, first, &a, "v2").await;
    assert_source(&restored, second, &b, "v2").await;
    assert!(fixture.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn missing_class_skips_mixed_ext_without_requesting_embedded_url() {
    let fixture = serve(|_| StatusCode::NOT_FOUND.into_response()).await;
    let dir = TestDir::new();
    let state = AppState::bootstrap(dir.0.clone()).await.unwrap();
    let input = json!({"sites":[{
        "key":"missing", "type":3, "api":"csp_MissingFixture",
        "ext":{"url":fixture.url, "option":"private-fixture"}
    }]}).to_string();
    let result = import_tvbox_config(&state, &input).await.unwrap();
    assert_eq!(result["imported"], json!([]));
    assert_eq!(result["skipped"].as_array().unwrap().len(), 1);
    assert_eq!(result["skipped"][0]["stage"], "type");
    assert!(result["skipped"][0]["reason"].as_str().unwrap().contains("csp_MissingFixture"));
    assert!(!result.to_string().contains("private-fixture"));
    assert!(fixture.hits.lock().unwrap().is_empty());
}

#[tokio::test]
async fn unknown_class_with_single_endpoint_is_detected_as_cms() {
    let fixture = serve(|request| match request.uri.query() {
        Some("ac=list") => Json(json!({"code":1, "class":[{"type_id":7,"type_name":"Category"}]})).into_response(),
        Some(query) if query.contains("ac=videolist") => Json(json!({
            "code":1, "page":1, "pagecount":1, "total":1,
            "list":[{"vod_id":"42", "vod_name":"Result"}]
        })).into_response(),
        _ => StatusCode::NOT_FOUND.into_response(),
    }).await;
    let dir = TestDir::new();
    let state = AppState::bootstrap(dir.0.clone()).await.unwrap();
    let api = format!("{}/endpoint", fixture.url);
    let input = json!({"sites":[{
        "key":"auto", "type":3, "api":"csp_MissingFixture", "ext":{"url":api}
    }]}).to_string();
    let result = import_tvbox_config(&state, &input).await.unwrap();
    assert_eq!(result["skipped"], json!([]));
    let row = &result["imported"][0];
    assert_eq!(row["kindTag"], "appleCms");
    assert_eq!(row["api"], api);
    assert_eq!(row["categories"], 1);
    let id = row["id"].as_str().unwrap();
    let source = state.registry.get(id).unwrap();
    assert_eq!(source.categories().await.unwrap()[0].id, "7");
    let page = source.search("Result", 1).await.unwrap();
    assert_eq!(page.items[0].id, MediaId::new(id, "42"));
    let hits = fixture.hits.lock().unwrap();
    assert!(hits.iter().all(|hit| hit.uri.path() == "/endpoint"));
    assert!(hits.iter().any(|hit| hit.uri.query() == Some("ac=list")));
}

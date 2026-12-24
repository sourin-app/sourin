use super::test_support::{custom, scratch, serve};
use crate::{provider::ListRequest, state::AppState};
use axum::response::IntoResponse;

#[tokio::test]
async fn app_rj_import_probes_and_saved_runtime_receive_proxy_context() {
    let proxy = serve(|request| {
        match (request.uri.host(), request.uri.path()) {
            (Some("csp-batch.invalid"), "/subscription.json") => axum::Json(serde_json::json!({"sites":[
                {"key":"apprj","name":"AppRJ fixture","type":3,"api":"csp_AppRJ","ext":{"url":"http://apprj-batch.invalid"}},
            ]})).into_response(),
            (Some("apprj-batch.invalid"), _) => axum::Json(serde_json::json!({
                "code":1,"data":{"list":[{"vod_id":1,"vod_name":"AppRJ fixture"}]}
            })).into_response(),
            _ => axum::http::StatusCode::BAD_GATEWAY.into_response(),
        }
    }).await;
    let dir = scratch("selected-batch");
    let state = AppState::bootstrap(dir.clone()).await.unwrap();
    custom(&state.proxy, &proxy.url);
    let report = crate::tvbox::import_tvbox_config(&state, "http://csp-batch.invalid/subscription.json").await.unwrap();
    assert!(report["skipped"].as_array().unwrap().is_empty());
    let row = report["imported"].as_array().unwrap().iter().find(|row| row["api"] == "csp_AppRJ").unwrap();
    assert!(row["probeFailed"].is_null());
    assert!(row["categories"].as_u64().unwrap() > 0);
    let id = row["id"].as_str().unwrap().to_string();
    assert_eq!(proxy.hits.lock().unwrap().len(), 2, "config and home probe must use the proxy");
    super::test_support::use_global(&state.proxy, &id);
    let request = ListRequest { category_id: "1".into(), page: 1, ..Default::default() };
    let result = state.registry.get(&id).unwrap().list(request).await;
    assert_eq!(result.unwrap().items[0].title, "AppRJ fixture");
    assert_eq!(proxy.hits.lock().unwrap().len(), 3);
    drop(state);
    let restored = AppState::bootstrap(dir.clone()).await.unwrap();
    let request = ListRequest { category_id: "1".into(), page: 1, ..Default::default() };
    let result = restored.registry.get(&id).unwrap().list(request).await;
    assert_eq!(result.unwrap().items[0].title, "AppRJ fixture");
    assert_eq!(proxy.hits.lock().unwrap().len(), 4, "restoration retains policy for migrated class");
    drop(restored);
    let _ = std::fs::remove_dir_all(dir);
}

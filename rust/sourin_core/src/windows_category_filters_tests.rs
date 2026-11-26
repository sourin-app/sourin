use super::*;
use serde_json::json;

const SCRIPT: &str = r#"
/** @id filter-fixture @name 动态筛选验收 */
globalThis.plugin = {
  categories() { return [{id:'odd-category',name:'接口分类',filters:[
    {key:'custom/key',name:'源定义维度',options:[{label:'不限',value:''},{label:'接口选项',value:'带 空格&符号'}]}
  ]}]; },
  list(req) { return {page:req.page,items:[{id:'echo',title:JSON.stringify(req)}]}; }
};
"#;

#[tokio::test]
async fn category_filters_survive_real_js_result() {
    use crate::provider::MediaProvider;
    let plugin = crate::plugins::JsPluginProvider::from_source(SCRIPT).unwrap();
    let result = serde_json::to_value(plugin.categories().await.unwrap()).unwrap();
    assert_eq!(result[0]["filters"][0]["options"][1]["value"], "带 空格&符号");
    assert_eq!(result[0]["filters"][0]["key"], "custom/key");
}

#[tokio::test]
async fn category_filters_http_roundtrip_preserves_order_and_escaped_values() {
    use crate::provider::MediaProvider;
    use axum::{routing::get, Json, Router, http::Uri};
    let router = Router::new()
        .route("/manifest", get(|| async { Json(json!({"id":"filter-http","name":"HTTP筛选","capabilities":{"vod":true}})) }))
        .route("/categories", get(|| async { Json(json!([
            {"id":"b","name":"接口乙","filters":[{"key":"dimension","name":"源维度","default":"","options":[{"label":"源不限","value":""},{"label":"源选项","value":"a & 空格"}]}]},
            {"id":"a","name":"接口甲"}
        ])) }))
        .route("/list", get(|uri: Uri| async move {
            let query:std::collections::HashMap<String,String> = reqwest::Url::parse(&format!("http://fixture{}",uri)).unwrap().query_pairs().into_owned().collect();
            Json(json!({"page":2,"items":[{"id":"filter-http:echo","title":serde_json::to_string(&query).unwrap()}]}))
        }));
    let listener=tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base=format!("http://{}",listener.local_addr().unwrap());
    let server=tokio::spawn(async move { axum::serve(listener,router).await.unwrap(); });
    let provider=crate::providers::http::HttpProvider::connect(crate::providers::http::HttpProviderSpec {base,headers:Default::default()}).await.unwrap();
    let categories=serde_json::to_value(provider.categories().await.unwrap()).unwrap();
    assert_eq!(categories[0]["id"],"b");assert_eq!(categories[1]["id"],"a");
    assert_eq!(categories[0]["filters"][0]["options"][1]["value"],"a & 空格");
    assert!(categories[1].get("filters").is_none());
    for value in ["a & 空格",""] {
        let page=provider.list(crate::provider::ListRequest {category_id:"b".into(),page:2,filters:[("dimension".into(),value.into())].into()}).await.unwrap();
        let echoed:serde_json::Value=serde_json::from_str(&page.items[0].title).unwrap();
        assert_eq!(echoed,json!({"category":"b","page":"2","dimension":value}));
    }
    let page=provider.list(crate::provider::ListRequest {category_id:String::new(),page:2,filters:Default::default()}).await.unwrap();
    let echoed:serde_json::Value=serde_json::from_str(&page.items[0].title).unwrap();
    assert_eq!(echoed,json!({"page":"2"}),"legacy empty category remains omitted");
    server.abort();let _=server.await;
}

#[test]
fn category_filters_reach_plugin_through_actual_ffi_and_keep_lease() {
    const CHILD: &str = "SOURIN_CATEGORY_FILTER_FFI_CHILD";
    if std::env::var_os(CHILD).is_none() {
        let mut command = std::process::Command::new(std::env::current_exe().unwrap());
        command.args(["--exact", "ffi::windows_category_filters_tests::category_filters_reach_plugin_through_actual_ffi_and_keep_lease", "--nocapture"]).env(CHILD, "1");
        #[cfg(windows)] {
            use std::os::windows::process::CommandExt;
            command.creation_flags(0x08000000);
        }
        let output = command.output().unwrap();
        assert!(output.status.success(), "{}\n{}", String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
        return;
    }
    use std::sync::{Arc, RwLock, atomic::{AtomicBool, AtomicI64, AtomicU64}};
    assert!(STATE.get().is_none());
    assert!(std::env::var("SOURIN_KEYRING_SERVICE").unwrap().starts_with("sourin-w24-core-test-"));
    runtime().block_on(async {
        let proxy = Arc::new(crate::proxy::ProxyStore::new());
        let state = Arc::new(crate::state::AppState {
            registry: Arc::new(crate::registry::Registry::new()), db: Arc::new(crate::store::Db::in_memory().unwrap()),
            proxy: proxy.clone(), sync: tokio::sync::RwLock::new(None), device_id: "filter-fixture".into(),
            data_dir: std::path::PathBuf::from("unused-filter-fixture"), third_party: RwLock::new(Vec::new()),
            remote: Arc::new(crate::remote::RemoteHub::new()),
            stream_proxy: Arc::new(crate::streamproxy::StreamProxy::with_proxy_store(proxy)),
            cover_repair: tokio::sync::Mutex::new(Default::default()), providers_updated_at: AtomicI64::new(0),
            auto_loop_started: AtomicBool::new(false), js_mutation_epoch: AtomicU64::new(0), js_reload_sequence: AtomicU64::new(0),
        });
        state.registry.register_with_default_enabled_and_health(
            Arc::new(crate::plugins::JsPluginProvider::from_source(SCRIPT).unwrap()), true, Some("filter-fixture-revision".into()),
        );
        assert!(STATE.set(state).is_ok());
        for filters in [json!({"custom/key":"带 空格&符号"}), json!({"custom/key":""}), json!({})] {
            let request = json!({"cmd":"get_list","args":{"provider":"filter-fixture","category_id":"odd-category","page":3,"filters":filters,"with_health_lease":true}});
            let response: serde_json::Value = serde_json::from_str(&dispatch_inner(&request.to_string()).await).unwrap();
            let result = &response["data"];
            assert_eq!(result["page"],3,"{response}");
            let echoed: serde_json::Value = serde_json::from_str(result["items"][0]["title"].as_str().unwrap()).unwrap();
            assert_eq!(echoed["filters"],filters,"{response}");
            assert_eq!(echoed["categoryId"],"odd-category");
            assert_eq!(response["health_lease"]["config_tag"],"filter-fixture-revision");
        }
        for filters in [json!([]),json!({"a":23}),json!("invalid")] {
            let response: serde_json::Value = serde_json::from_str(&dispatch_inner(&json!({"cmd":"get_list","args":{"provider":"filter-fixture","category_id":"odd-category","filters":filters}}).to_string()).await).unwrap();
            assert!(response.get("error").is_some(),"invalid filters must not silently become unfiltered: {response}");
        }
    });
}

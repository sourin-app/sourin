//! 空配置只注册元数据目录与聚合入口；内容源必须来自显式配置。

use serde_json::json;
use sourin_core::commands_provider::{set_enabled_persisted, set_provider_order};
use sourin_core::model::PersistedProvider;
use sourin_core::state::AppState;
use sourin_core::tvbox_aggregate::AGGREGATE_ID;
use sourin_core::{csp, persist, tvbox};
use std::fs;
use std::path::PathBuf;

const CATALOG: &str = "catalog-fixture";
// 内联配置不含登录信息，AList 直接从配置生成分类，不请求文件列表。
const EXT: &str = r#"{"name":"合成分类","server":"http://127.0.0.1:1","root":"/fixture"}"#;

struct Fixture(PathBuf);

impl Fixture {
    fn new(case: &str) -> Self {
        let root = std::env::temp_dir().join(format!("sourin-csp-{case}-{}", std::process::id()));
        fs::create_dir(&root).expect("创建独立测试目录");
        Self(root)
    }

    fn data_dir(&self) -> PathBuf {
        // 启动迁移会检查数据目录的同级目录，也应隔离在本夹具内。
        self.0.join("data")
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.0).expect("清理临时测试目录");
    }
}

fn ids(state: &AppState) -> Vec<String> {
    state.registry.manifests().into_iter().map(|m| m.id).collect()
}

fn assert_clean_aggregate_only(state: &AppState) {
    assert_eq!(ids(state), [AGGREGATE_ID]);
    assert!(persist::load_persisted(&state.data_dir).is_empty());
}

#[tokio::test]
async fn clean_bootstrap_and_dev_flag_only_expose_the_aggregate() {
    let tmp = Fixture::new("clean");
    let classes = csp::implemented_classes();
    assert!(!classes.contains(&"Douban"), "内置 Douban CSP 必须已彻底移除");
    for class in ["AList", "WebDAV", "XBPQ", "AppGet", "LocalFile"] {
        assert!(classes.contains(&class), "缺少已支持的协议：{class}");
    }
    for class in classes {
        assert!(csp::class_needs_ext(class), "{class}");
    }

    let state = AppState::bootstrap(tmp.data_dir()).await.expect("干净启动");
    assert_clean_aggregate_only(&state);
    drop(state);
    fs::write(tmp.data_dir().join(".dev-enable-builtin-sources"), b"1").unwrap();
    let dev = AppState::bootstrap(tmp.data_dir()).await.expect("开发标志启动");
    assert_clean_aggregate_only(&dev);
}

#[tokio::test]
async fn disabled_catalog_and_custom_order_survive_repeated_bootstraps() {
    let tmp = Fixture::new("disabled");
    let plugins_dir = tmp.data_dir().join("plugins");
    fs::create_dir_all(&plugins_dir).unwrap();
    fs::write(
        plugins_dir.join("catalog-fixture.js"),
        r#"/** @id catalog-fixture @name Catalog Fixture @type catalog */
globalThis.plugin = {
  capabilities: { catalogOnly: true },
  async categories() { return [{ id: 'hot', name: 'Hot' }]; },
};
"#,
    )
    .unwrap();
    let state = AppState::bootstrap(tmp.data_dir()).await.unwrap();
    assert_eq!(ids(&state), [CATALOG, AGGREGATE_ID]);
    let catalog = state.registry.get(CATALOG).expect("只读信息源插件");
    assert!(catalog.manifest().capabilities.catalog_only);
    assert!(state.registry.enabled_manifests().iter().any(|m| m.id == CATALOG));
    assert!(set_enabled_persisted(&state, CATALOG, false).unwrap());
    let order = [AGGREGATE_ID.to_owned(), CATALOG.to_owned()];
    assert_eq!(set_provider_order(&state, &order).unwrap(), order);
    drop(state);

    for _ in 0..2 {
        let restored = AppState::bootstrap(tmp.data_dir()).await.unwrap();
        assert_eq!(ids(&restored), order);
        let enabled = restored.registry.enabled_manifests();
        assert_eq!(enabled.len(), 1);
        assert_eq!(enabled[0].id, AGGREGATE_ID);
    }
}

#[tokio::test]
async fn configured_csp_is_imported_once_and_restored_with_its_ext() {
    let tmp = Fixture::new("explicit");
    let state = AppState::bootstrap(tmp.data_dir()).await.unwrap();
    let config = json!({"sites": [{
        "key": "configured", "name": "合成源", "type": 3,
        "api": "csp_AList", "ext": EXT, "searchable": 0
    }]}).to_string();
    let report = tvbox::import_tvbox_config(&state, &config).await.unwrap();
    assert_eq!(report["skipped"], json!([]));
    assert_eq!(report["notPersisted"], json!([]));
    let imported = report["imported"].as_array().unwrap();
    assert_eq!(imported.len(), 1);
    let row = &imported[0];
    assert_eq!(row["api"], "csp_AList");
    assert_eq!(row["persisted"], true);
    assert_eq!(row["categories"], 1);
    assert!(row["probeFailed"].is_null());
    let id = row["id"].as_str().unwrap();
    assert!(state.registry.get(id).is_some());
    let repeated = tvbox::import_tvbox_config(&state, &config).await.unwrap();
    assert_eq!(repeated["imported"].as_array().unwrap().len(), 1);
    assert_eq!(repeated["imported"][0]["id"], id);
    let order = [id.to_owned(), AGGREGATE_ID.to_owned()];
    assert_eq!(set_provider_order(&state, &order).unwrap(), order);
    assert!(set_enabled_persisted(&state, id, false).unwrap());
    drop(state);

    let saved = persist::load_persisted(&tmp.data_dir());
    let [PersistedProvider::Tvbox { id: saved_id, api, ext, categories, searchable, .. }] = saved.as_slice() else {
        panic!("清单中应只有一个已导入的 TVBox 源");
    };
    assert_eq!(saved_id, id);
    assert_eq!(api, "csp_AList");
    assert_eq!(ext.as_deref(), Some(EXT));
    assert_eq!(*searchable, Some(0));
    assert_eq!(categories.len(), 1);
    assert_eq!(categories[0].name, "合成分类");

    fs::write(tmp.data_dir().join(".dev-enable-builtin-sources"), b"1").unwrap();
    let restored = AppState::bootstrap(tmp.data_dir()).await.unwrap();
    assert_eq!(ids(&restored), order, "不得额外注册同协议的内置源");
    assert!(!restored.registry.enabled_manifests().iter().any(|m| m.id == id));
    assert!(persist::load_restore_failures(&tmp.data_dir()).is_empty());
    let provider = restored.registry.get(id).expect("停用不应删除配置");
    assert_eq!(provider.csp_class(), Some("AList"));
    assert!(!provider.manifest().capabilities.search);
    let current = provider.categories().await.expect("按恢复的 ext 读取分类");
    assert_eq!(current.len(), 1);
    assert_eq!(current[0].id, "d0:/fixture");
    assert_eq!(current[0].name, "合成分类");
}

#[tokio::test]
async fn unsupported_and_unconfigured_sources_are_not_content_providers() {
    const LEGACY: &str = "csp_Wogg";
    assert!(!csp::is_implemented(LEGACY));
    let tmp = Fixture::new("legacy");
    let state = AppState::bootstrap(tmp.data_dir()).await.unwrap();
    let config = json!({"sites": [
        {"name":"旧类型", "type":3, "api":LEGACY, "ext":EXT},
        {"name":"未配置", "type":3, "api":"csp_AList"},
        {"name":"合成源", "type":3, "api":"csp_AList", "ext":EXT}
    ]});
    let report = tvbox::import_tvbox_config(&state, &config.to_string()).await.unwrap();
    let skipped = report["skipped"].as_array().unwrap();
    assert_eq!(skipped.len(), 2);
    assert!(skipped.iter().any(|r| r["name"] == "旧类型" && r["stage"] == "type"
        && r["reason"] == csp::unimplemented_reason(LEGACY)));
    assert!(skipped.iter().any(|r| r["name"] == "未配置" && r["stage"] == "config"));
    assert_eq!(report["imported"].as_array().unwrap().len(), 1);
    let id = report["imported"][0]["id"].as_str().unwrap();
    assert_eq!(state.registry.get(id).unwrap().csp_class(), Some("AList"));
    let before = ids(&state);
    assert_eq!(before.len(), 2);
    drop(state);

    let mut saved = persist::load_persisted(&tmp.data_dir());
    assert_eq!(saved.len(), 1);
    assert_eq!(saved[0].id(), id);
    saved.insert(0, PersistedProvider::Tvbox {
        id: "legacy".into(), name: "旧类型".into(), api: LEGACY.into(),
        ext: Some(EXT.to_owned()), categories: vec![], parsers: vec![], searchable: None,
    });
    persist::save_persisted(&tmp.data_dir(), &saved).unwrap();
    let restored = AppState::bootstrap(tmp.data_dir()).await.unwrap();
    assert!(restored.registry.get("legacy").is_none());
    assert_eq!(restored.registry.get(id).unwrap().csp_class(), Some("AList"));
    assert_eq!(ids(&restored).len(), before.len());
    let failures = persist::load_restore_failures(&tmp.data_dir());
    assert_eq!(failures.len(), 1);
    assert_eq!(failures[0].id, "legacy");
    assert_eq!(failures[0].api, LEGACY);
    assert_eq!(failures[0].reason, csp::unimplemented_reason(LEGACY));
}

use super::*;
use crate::proxy::{ProxyConfig, ProxyMode, GLOBAL_PROXY};
use axum::http::{HeaderMap, StatusCode, Uri};
use std::fs;

#[tokio::test]
async fn new_only_validates_before_writing_and_never_replaces_an_installed_id() {
    let root = std::env::temp_dir().join(format!("sourin-github-install-{}-{}", std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()));
    fs::create_dir(&root).unwrap();
    fs::write(root.join("github-discovery.json"), r#"{"automatic":false}"#).unwrap();
    fs::write(root.join("tvbox-update-schedule.json"), r#"{"enabled":false}"#).unwrap();
    let state = AppState::bootstrap(root.clone()).await.unwrap();
    let dir = plugins_dir(&root);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    state.proxy.set(GLOBAL_PROXY, ProxyConfig {
        mode: ProxyMode::Custom,
        url: Some(format!("http://{}", listener.local_addr().unwrap())),
        ..Default::default()
    }).unwrap();
    let publish = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let published = publish.clone();
    let app = axum::Router::new().fallback(axum::routing::get(move |uri: Uri, headers: HeaderMap| {
        let newer = published.load(std::sync::atomic::Ordering::SeqCst);
        async move {
        assert!(!headers.contains_key("authorization") && !headers.contains_key("cookie"));
        assert_eq!(headers["user-agent"], "Sourin-App/1.4");
        let script = match uri.path() {
            "/ok.js" if newer => "/** @id package-a @name First @version 2 */ globalThis.plugin = {};",
            "/ok.js" => "/** @id package-a @name First @version 1 */ globalThis.plugin = {};",
            "/new.js" => "/** @id package-a @name Other @version 2 */ globalThis.plugin = {};",
            "/syntax.js" => "/** @id package-a @name Broken */ globalThis.plugin = {",
            "/missing.js" => "/** @id package-a */ globalThis.plugin = {};",
            "/renamed.js" => "/** @id local-b @name Changed */ globalThis.plugin = {};",
            "/collision.js" => "/** @id local-c @name Changed */ globalThis.plugin = {};",
            _ => return (StatusCode::NOT_FOUND, ""),
        };
        (StatusCode::OK, script)
        }
    }));
    let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let mode = || PluginInstall::NewOnly {
        version: None,
        manifest_id: Some("package-a"),
        sha256: None,
        registry_id: None,
    };
    let url = |path: &str| format!("http://plugins.invalid/{path}.js");
    // The public command requires HTTPS. Loopback HTTP is injected only after URL validation.
    assert!(install_plugin_with_options(&state, &url("ok"), None, mode()).await.is_err());
    let mismatch = PluginInstall::NewOnly {
        version: None,
        manifest_id: Some("different"),
        sha256: None,
        registry_id: None,
    };
    let error = install_resolved_plugin(&state, url("ok"), None, mismatch).await.unwrap_err();
    assert!(error.contains("清单不一致"));
    for path in ["syntax", "missing"] {
        assert!(install_resolved_plugin(&state, url(path), None, mode()).await.is_err());
    }
    assert!(!dir.join("package-a.js").exists());
    assert!(!dir.join(".meta/package-a.json").exists());
    assert!(state.registry.get("package-a").is_none());

    let stale = PluginInstall::NewOnly {
        manifest_id: Some("package-a"),
        version: Some("3"),
        sha256: None,
        registry_id: None,
    };
    assert!(install_resolved_plugin(&state, url("ok"), None, stale).await.unwrap_err().contains("版本"));
    assert!(!dir.join("package-a.js").exists());
    let result = install_resolved_plugin(&state, url("ok"), None, mode()).await.unwrap();
    assert_eq!(result["id"], "package-a");
    assert_eq!(result["file"], "package-a.js");
    assert_eq!(result["resolvedUrl"], url("ok"));
    assert!(state.registry.get("package-a").is_some());
    let script = fs::read(dir.join("package-a.js")).unwrap();
    let meta = fs::read(dir.join(".meta/package-a.json")).unwrap();
    let origin = crate::source_catalog::plugin_origin_locked(&state, "package-a").unwrap();
    let no_id = || PluginInstall::NewOnly {
        version: None,
        manifest_id: None,
        sha256: None,
        registry_id: None,
    };
    let error = install_resolved_plugin(&state, url("new"), None, no_id()).await.unwrap_err();
    assert!(error.contains("已安装"));
    assert_eq!(fs::read(dir.join("package-a.js")).unwrap(), script);
    assert_eq!(fs::read(dir.join(".meta/package-a.json")).unwrap(), meta);
    assert_eq!(crate::source_catalog::plugin_origin_locked(&state, "package-a").unwrap(), origin);

    use crate::commands_provider::update_checked_plugin;
    assert!(update_checked_plugin(&state, "package-a", Some((&url("new"),"2"))).await.is_err());
    assert!(update_checked_plugin(&state, "package-a", Some((&url("ok"),"2"))).await.is_err());
    assert_eq!(fs::read(dir.join("package-a.js")).unwrap(), script);
    publish.store(true, std::sync::atomic::Ordering::SeqCst);
    let data = dir.join(".data");
    fs::create_dir_all(&data).unwrap();
    let fixture = br#"{"cfg:choice":"retain","marker":"fixture"}"#;
    fs::write(data.join("package-a.json"), fixture).unwrap();
    let updated = update_checked_plugin(&state, "package-a", Some((&url("ok"), "2"))).await.unwrap();
    assert_eq!(updated["updated"], true);
    assert_eq!(state.registry.get("package-a").unwrap().manifest().version, "2");
    assert_eq!(fs::read(data.join("package-a.json")).unwrap(), fixture);
    let local = "/** @id local-b @name Local */ globalThis.plugin = {};";
    fs::write(dir.join("manual.js"), local).unwrap();
    fs::write(dir.join("local-c.js"), local).unwrap();
    for path in ["renamed", "collision"] {
        assert!(install_resolved_plugin(&state, url(path), None, no_id()).await.is_err());
    }
    assert!(!dir.join("local-b.js").exists());
    assert_eq!(fs::read_to_string(dir.join("manual.js")).unwrap(), local);
    assert_eq!(fs::read_to_string(dir.join("local-c.js")).unwrap(), local);
    server.abort();
    drop(state);
    fs::remove_dir_all(root).unwrap();
}

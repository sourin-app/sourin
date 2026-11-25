use crate::{plugin_editor::{self, EditorConfig, InputKind}, state::{AppState, plugins_dir}, commands_provider, plugins};
use std::sync::{Arc, atomic::{AtomicUsize, Ordering}};

fn script(version: usize) -> String {
    format!("/**\n * @id separate-fields\n * @name Separate fields\n * @version {version}.0.0\n */\nglobalThis.plugin = {{ capabilities: {{vod: true}}, async home() {{ return []; }} }};\n")
}

async fn fixture() -> Arc<AppState> {
    assert_eq!(std::env::var("SOURIN_NO_REMOTE_AUTOSTART").ok().as_deref(), Some("1"));
    keyring::set_default_credential_builder(keyring::mock::default_credential_builder());
    let parent = std::env::temp_dir().join(format!("plugin-editor-{}-{}", std::process::id(), std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()));
    let dir = parent.join("data");
    std::fs::create_dir_all(&dir).unwrap();
    for (name, body) in [
        ("github-discovery.json", r#"{"automatic":false}"#),
        ("tvbox-update-schedule.json", r#"{"enabled":false,"intervalSecs":86400}"#),
        ("global-proxy.json", r#"{"mode":"direct","scope":"all"}"#),
    ] { std::fs::write(dir.join(name), body).unwrap(); }
    AppState::bootstrap(dir).await.unwrap()
}

async fn server() -> (String, Arc<AtomicUsize>, tokio::task::JoinHandle<()>) {
    let count = Arc::new(AtomicUsize::new(0));
    let observed = count.clone();
    let app = axum::Router::new().route("/plugin.js", axum::routing::get(move || {
        observed.fetch_add(1, Ordering::SeqCst);
        async { script(2) }
    }));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/plugin.js", listener.local_addr().unwrap());
    let handle = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (url, count, handle)
}

#[tokio::test]
async fn plugin_editor_separate_fields_switch_restart_and_update_gating() {
    let state = fixture().await;
    let (url, hits, server) = server().await;
    let mut config = EditorConfig { kind: InputKind::Source, link: url, source: script(1) };
    let installed = plugin_editor::save(&state, config.clone(), None, None).await.unwrap();
    let file = installed["file"].as_str().unwrap();
    assert_eq!(hits.load(Ordering::SeqCst), 0, "inactive link must not be requested");
    assert_eq!(plugin_editor::read(&state, file, "separate-fields").unwrap(), config);
    assert_eq!(std::fs::read_to_string(plugins_dir(&state.data_dir).join(file)).unwrap(), script(1));

    config.kind = InputKind::Link;
    plugin_editor::save(&state, config.clone(), Some("separate-fields"), Some(file)).await.unwrap();
    assert_eq!(hits.load(Ordering::SeqCst), 1);
    assert_eq!(std::fs::read_to_string(plugins_dir(&state.data_dir).join(file)).unwrap(), script(2));
    assert_eq!(plugin_editor::read(&state, file, "separate-fields").unwrap(), config, "download must not overwrite local JS");
    let dir = state.data_dir.clone();
    let file = file.to_owned();
    drop(state);
    let state = AppState::bootstrap(dir).await.unwrap();
    assert_eq!(plugin_editor::read(&state, &file, "separate-fields").unwrap(), config);
    config.kind = InputKind::Source;
    plugin_editor::save(&state, config.clone(), Some("separate-fields"), Some(&file)).await.unwrap();
    assert_eq!(std::fs::read_to_string(plugins_dir(&state.data_dir).join(&file)).unwrap(), script(1));
    assert!(commands_provider::check_plugin_update(&state, "separate-fields").await.unwrap().needs_source);
    assert!(commands_provider::update_plugin_from_source(&state, "separate-fields").await.is_err());
    assert_eq!(hits.load(Ordering::SeqCst), 1);
    assert!(commands_provider::list_plugin_sources(&state).unwrap()["sources"].get("separate-fields").is_none());
    commands_provider::remove_plugin(&state, &file).unwrap();
    assert!(plugins::read_plugin_meta(&plugins_dir(&state.data_dir), "separate-fields").is_none());
    server.abort();
}

#[tokio::test]
async fn plugin_editor_inactive_invalid_draft_and_failed_save_leave_active_unchanged() {
    let state = fixture().await;
    let config = EditorConfig { kind: InputKind::Source, link: "unfinished URL".into(), source: script(1) };
    let result = plugin_editor::save(&state, config.clone(), None, None).await.unwrap();
    let file = result["file"].as_str().unwrap();
    let path = plugins_dir(&state.data_dir).join(file);
    let before = std::fs::read(&path).unwrap();
    let mut invalid = config.clone();
    invalid.kind = InputKind::Link;
    assert!(plugin_editor::save(&state, invalid, Some("separate-fields"), Some(file)).await.is_err());
    assert_eq!(std::fs::read(&path).unwrap(), before);
    assert_eq!(plugin_editor::read(&state, file, "separate-fields").unwrap(), config);
    let (url, _, server) = server().await;
    let draft = EditorConfig { kind: InputKind::Link, link: url, source: "unfinished JS {{{".into() };
    plugin_editor::save(&state, draft.clone(), Some("separate-fields"), Some(file)).await.unwrap();
    assert_eq!(plugin_editor::read(&state, file, "separate-fields").unwrap(), draft);
    let mut invalid = draft.clone(); invalid.kind = InputKind::Source;
    assert!(plugin_editor::save(&state, invalid, Some("separate-fields"), Some(file)).await.is_err());
    assert_eq!(std::fs::read_to_string(&path).unwrap(), script(2));
    assert_eq!(plugin_editor::read(&state, file, "separate-fields").unwrap(), draft);
    server.abort();
}

#[tokio::test]
async fn plugin_editor_legacy_migration_and_caught_commit_failure_restore_bytes() {
    let state = fixture().await;
    let result = crate::commands_remote::install_plugin_source(&state, &script(1), None).await.unwrap();
    let file = result["file"].as_str().unwrap();
    let legacy = plugin_editor::read(&state, file, "separate-fields").unwrap();
    assert_eq!(legacy.kind, InputKind::Source);
    commands_provider::set_plugin_source(&state, "separate-fields", "https://fixture.invalid/plugin.js").unwrap();
    let legacy = plugin_editor::read(&state, file, "separate-fields").unwrap();
    assert_eq!(legacy.kind, InputKind::Link);
    assert_eq!(legacy.source, script(1));
    let dir = plugins_dir(&state.data_dir);
    let paths = [dir.join(file), dir.join(".meta/separate-fields.json"), state.data_dir.join("source-catalog.json")];
    let before: Vec<_> = paths.iter().map(|p| std::fs::read(p).unwrap()).collect();
    let _guard = crate::source_catalog::write_lock().unwrap();
    let mut meta = plugins::read_plugin_meta(&dir, "separate-fields").unwrap();
    meta.editor = Some(legacy);
    assert!(plugin_editor::commit(&dir, file, &script(2), &meta, "separate-fields", 123, || {
        std::fs::write(&paths[2], "partial catalog").unwrap();
        Err("synthetic catalog write failure".into())
    }).is_err());
    for (path, bytes) in paths.iter().zip(before) { assert_eq!(std::fs::read(path).unwrap(), bytes); }
}

#[tokio::test]
async fn plugin_editor_delayed_link_cannot_replace_newer_local_selection() {
    let state = fixture().await;
    let local = EditorConfig { kind: InputKind::Source, link: String::new(), source: script(1) };
    let installed = plugin_editor::save(&state, local, None, None).await.unwrap();
    let dir = plugins_dir(&state.data_dir);
    let file = "manual-selected.js";
    std::fs::rename(dir.join(installed["file"].as_str().unwrap()), dir.join(file)).unwrap();
    let entered = Arc::new(tokio::sync::Notify::new());
    let release = Arc::new(tokio::sync::Notify::new());
    let e = entered.clone(); let r = release.clone();
    let app = axum::Router::new().fallback(axum::routing::get(move || {
        let e = e.clone(); let r = r.clone();
        async move { e.notify_one(); r.notified().await; script(2) }
    }));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/plugin.js", listener.local_addr().unwrap());
    let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let remote = EditorConfig { kind: InputKind::Link, link: url.clone(), source: script(1) };
    let worker = state.clone();
    let pending = tokio::spawn(async move { plugin_editor::save(&worker, remote, Some("separate-fields"), Some(file)).await });
    tokio::time::timeout(std::time::Duration::from_secs(5), entered.notified()).await.unwrap();
    let latest = EditorConfig { kind: InputKind::Source, link: url, source: script(3) };
    plugin_editor::save(&state, latest.clone(), Some("separate-fields"), Some(file)).await.unwrap();
    release.notify_one();
    assert!(pending.await.unwrap().unwrap_err().contains("过期"));
    assert_eq!(std::fs::read_to_string(dir.join(file)).unwrap(), script(3));
    assert_eq!(plugin_editor::read(&state, file, "separate-fields").unwrap(), latest);
    assert!(!dir.join("separate-fields.js").exists());
    server.abort();
}

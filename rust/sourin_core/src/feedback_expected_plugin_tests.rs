//! Isolated URL-edit identity regressions. The lead attaches this test module.
//! No real profile, platform keyring, external host, or GUI is used.
use crate::state::{plugins_dir, AppState};
use crate::{commands_provider, commands_remote, plugins, source_catalog};
use axum::{
    http::{header, StatusCode, Uri},
    response::IntoResponse,
    routing::get,
};
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::path::{Component, Path, PathBuf};
use std::sync::{
    atomic::{AtomicU64, AtomicUsize, Ordering},
    Arc, Once,
};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::sync::oneshot;
use tokio::time::timeout;

const ID: &str = "feedback-js";
const OTHER_ID: &str = "feedback-other";
const CUSTOM_FILE: &str = "manual-selected.js";
static KEYRING: Once = Once::new();
static NEXT_FIXTURE: AtomicU64 = AtomicU64::new(0);

#[derive(Clone, Copy, Debug)]
enum Case {
    WrongId,
    InvalidId,
    CustomFile,
    PreserveSettings,
    OptionalBackups,
    Ambiguous,
    ExactDuplicateFile,
    NonRegular,
    Symlink,
}

impl Case {
    fn tag(self) -> &'static str {
        match self {
            Self::WrongId => "wrong-id",
            Self::InvalidId => "invalid-id",
            Self::CustomFile => "custom-file",
            Self::PreserveSettings => "same-primary-settings",
            Self::OptionalBackups => "omitted-vs-explicit-empty-backups",
            Self::Ambiguous => "ambiguous-id",
            Self::ExactDuplicateFile => "selected-duplicate-file",
            Self::NonRegular => "non-regular-file",
            Self::Symlink => "symlink",
        }
    }

    fn expected_id(self) -> &'static str {
        if matches!(self, Self::InvalidId) {
            "feedback.bad"
        } else {
            ID
        }
    }

    fn expected_file(self) -> Option<&'static str> {
        match self {
            Self::Ambiguous => None,
            Self::ExactDuplicateFile => Some("a.js"),
            Self::NonRegular => Some("directory.js"),
            Self::Symlink => Some("alias.js"),
            _ => Some(CUSTOM_FILE),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
enum FileState {
    Missing,
    Directory,
    Bytes(Vec<u8>),
    Symlink { target: PathBuf, bytes: Vec<u8> },
    Other,
}

type DiskSnapshot = BTreeMap<String, FileState>;

#[derive(Debug, Serialize)]
struct Observation {
    fixture_root: PathBuf,
    result: Result<Value, String>,
    before: DiskSnapshot,
    after: DiskSnapshot,
    original_js_files: Vec<String>,
    final_js_files: Vec<String>,
    registry_before: Vec<String>,
    registry_after: Vec<String>,
    enabled_before: Vec<String>,
    enabled_after: Vec<String>,
    version_before: Option<String>,
    version_after: Option<String>,
    other_id_registered_after: bool,
    source_requests: usize,
    response_source: String,
    origin_before: Option<Value>,
    origin_after: Option<Value>,
    optional_none_result: Option<Result<Value, String>>,
    optional_none_origin: Option<Value>,
    meta_after: Option<Value>,
}

fn fixture_error(error: impl std::fmt::Display) -> String {
    format!("FIXTURE_SETUP_OR_IO: {error}")
}

fn preconditions() -> Result<PathBuf, String> {
    if std::env::var("SOURIN_NO_REMOTE_AUTOSTART").ok().as_deref() != Some("1") {
        return Err("FIXTURE_ENV: SOURIN_NO_REMOTE_AUTOSTART=1 is required before launch".into());
    }
    KEYRING.call_once(|| {
        let builder = keyring::mock::default_credential_builder();
        assert!(matches!(
            builder.persistence(),
            keyring::credential::CredentialPersistence::EntryOnly
        ));
        keyring::set_default_credential_builder(builder);
    });
    let root = PathBuf::from(
        std::env::var_os("SOURIN_FEEDBACK_ARTIFACT_ROOT")
            .ok_or("FIXTURE_ENV: explicit SOURIN_FEEDBACK_ARTIFACT_ROOT is required")?,
    );
    if !root.is_absolute() || root.components().any(|p| matches!(p, Component::ParentDir)) {
        return Err(
            "FIXTURE_ENV: artifact root must be an absolute, traversal-free task directory".into(),
        );
    }
    let metadata = std::fs::symlink_metadata(&root).map_err(fixture_error)?;
    if !metadata.is_dir() || metadata.file_type().is_symlink() {
        return Err("FIXTURE_ENV: artifact root must already be a regular task directory".into());
    }
    root.canonicalize().map_err(fixture_error)
}

fn script(id: &str, version: usize) -> String {
    format!(
        r#"/**
 * @id {id}
 * @name Feedback fixture
 * @version {version}.0.0
 */
 globalThis.plugin = {{
   capabilities: {{ vod: true, search: true }},
   async home() {{ return []; }},
   async search(keyword, page) {{ return {{ items: [], page: page }}; }}
 }};"#
    )
}

fn new_fixture(parent: &Path, tag: &str) -> Result<PathBuf, String> {
    let unique = format!(
        "expected-plugin-{tag}-{}-{}-{}",
        std::process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(fixture_error)?
            .as_nanos(),
        NEXT_FIXTURE.fetch_add(1, Ordering::SeqCst)
    );
    let root = parent.join(unique);
    std::fs::create_dir(&root).map_err(fixture_error)?;
    Ok(root)
}

fn read_state(path: &Path, fixture_root: &Path) -> Result<FileState, String> {
    let metadata = match std::fs::symlink_metadata(path) {
        Ok(value) => value,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Ok(FileState::Missing)
        }
        Err(error) => return Err(fixture_error(error)),
    };
    if metadata.file_type().is_symlink() {
        let canonical = path.canonicalize().map_err(fixture_error)?;
        if !canonical.starts_with(fixture_root) {
            return Err("FIXTURE_SNAPSHOT: link target escaped the newly owned parent".into());
        }
        return Ok(FileState::Symlink {
            target: std::fs::read_link(path).map_err(fixture_error)?,
            bytes: std::fs::read(path).map_err(fixture_error)?,
        });
    }
    if metadata.is_dir() {
        return Ok(FileState::Directory);
    }
    if metadata.is_file() {
        return std::fs::read(path)
            .map(FileState::Bytes)
            .map_err(fixture_error);
    }
    Ok(FileState::Other)
}

fn snapshot(data: &Path, fixture_root: &Path, id: &str) -> Result<DiskSnapshot, String> {
    let dir = plugins_dir(data);
    let mut paths = vec![
        ("selected".into(), dir.join(CUSTOM_FILE)),
        ("a.js".into(), dir.join("a.js")),
        ("z.js".into(), dir.join("z.js")),
        ("alias.js".into(), dir.join("alias.js")),
        ("directory.js".into(), dir.join("directory.js")),
        ("outside.js".into(), fixture_root.join("outside.js")),
        ("id.js".into(), dir.join(format!("{id}.js"))),
        ("other-id.js".into(), dir.join(format!("{OTHER_ID}.js"))),
        (
            "meta".into(),
            plugins::plugin_meta_dir(&dir).join(format!("{id}.json")),
        ),
    ];
    for name in [
        "source-catalog.json",
        "disabled-providers.json",
        "provider-order.json",
    ] {
        paths.push((name.to_string(), data.join(name)));
    }
    paths
        .into_iter()
        .map(|(key, path)| Ok((key, read_state(&path, fixture_root)?)))
        .collect()
}

fn js_files(dir: &Path) -> Result<Vec<String>, String> {
    let mut files = Vec::new();
    for entry in std::fs::read_dir(dir).map_err(fixture_error)? {
        let entry = entry.map_err(fixture_error)?;
        if entry.path().extension().and_then(|s| s.to_str()) == Some("js") {
            files.push(entry.file_name().to_string_lossy().into_owned());
        }
    }
    files.sort();
    Ok(files)
}

fn origin(data: &Path, id: &str) -> Result<Option<Value>, String> {
    let catalog = source_catalog::load(data);
    catalog
        .origins
        .into_iter()
        .find(|o| o.kind == "js" && o.provider_ids.iter().any(|p| p == id))
        .map(serde_json::to_value)
        .transpose()
        .map_err(fixture_error)
}

#[cfg(unix)]
fn make_symlink(target: &Path, link: &Path) -> std::io::Result<()> {
    std::os::unix::fs::symlink(target, link)
}
#[cfg(windows)]
fn make_symlink(target: &Path, link: &Path) -> std::io::Result<()> {
    std::os::windows::fs::symlink_file(target, link)
}
#[cfg(not(any(unix, windows)))]
fn make_symlink(_: &Path, _: &Path) -> std::io::Result<()> {
    Err(std::io::Error::new(
        std::io::ErrorKind::Unsupported,
        "fixture platform cannot create a symlink",
    ))
}

async fn run_case(case: Case) -> Result<Observation, String> {
    let artifact_parent = preconditions()?;
    let fixture_root = new_fixture(&artifact_parent, case.tag())?;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .map_err(fixture_error)?;
    let base = format!("http://{}", listener.local_addr().map_err(fixture_error)?);
    let primary = format!("{base}/plugin.js");
    let download_id = if matches!(case, Case::WrongId) {
        OTHER_ID
    } else {
        case.expected_id()
    };
    let response_source = script(download_id, 2);
    let hits = Arc::new(AtomicUsize::new(0));
    let handler_hits = hits.clone();
    let handler_body = response_source.clone();
    let app = axum::Router::new().fallback(get(move |uri: Uri| {
        let hits = handler_hits.clone();
        let body = handler_body.clone();
        async move {
            if uri.path() != "/plugin.js" {
                return StatusCode::NOT_FOUND.into_response();
            }
            hits.fetch_add(1, Ordering::SeqCst);
            (
                StatusCode::OK,
                [(
                    header::CONTENT_TYPE,
                    "application/javascript; charset=utf-8",
                )],
                body,
            )
                .into_response()
        }
    }));
    let (shutdown_tx, shutdown_rx) = oneshot::channel::<()>();
    let server = tokio::spawn(async move {
        axum::serve(listener, app)
            .with_graceful_shutdown(async {
                let _ = shutdown_rx.await;
            })
            .await
    });
    // Keep every assertion after graceful join. Setup failures remain distinct
    // from a wrong-ID or no-write business failure, and never become a skip.
    let observed: Result<Observation, String> = async {
        let data = fixture_root.join("data");
        std::fs::create_dir(&data).map_err(fixture_error)?;
        for (name, value) in [
            ("github-discovery.json", json!({"automatic":false})),
            (
                "tvbox-update-schedule.json",
                json!({"enabled":false,"intervalSecs":86400}),
            ),
            (
                "global-proxy.json",
                json!({"mode":"custom","url":base.clone(),"scope":"all","bypass":[]}),
            ),
        ] {
            std::fs::write(
                data.join(name),
                serde_json::to_vec(&value).map_err(fixture_error)?,
            )
            .map_err(fixture_error)?;
        }
        let state = AppState::bootstrap(data.clone())
            .await
            .map_err(fixture_error)?;
        let proxy = state.proxy.get(crate::proxy::GLOBAL_PROXY);
        if proxy.mode != crate::proxy::ProxyMode::Custom
            || proxy.url.as_deref() != Some(base.as_str())
        {
            return Err("FIXTURE_PROXY: loopback-only policy was not restored".into());
        }
        let dir = plugins_dir(&data);
        std::fs::create_dir_all(&dir).map_err(fixture_error)?;
        match case {
            Case::Ambiguous | Case::ExactDuplicateFile => {
                std::fs::write(dir.join("a.js"), script(ID, 1)).map_err(fixture_error)?;
                std::fs::write(dir.join("z.js"), script(ID, 3)).map_err(fixture_error)?;
            }
            Case::NonRegular => {
                std::fs::create_dir(dir.join("directory.js")).map_err(fixture_error)?;
            }
            Case::Symlink => {
                let outside = fixture_root.join("outside.js");
                std::fs::write(&outside, script(ID, 1)).map_err(fixture_error)?;
                make_symlink(&outside, &dir.join("alias.js")).map_err(|e| {
                    format!("FIXTURE_SYMLINK_CREATION_FAILED (not behavior RED, no skip): {e}")
                })?;
            }
            _ => {
                std::fs::write(dir.join(CUSTOM_FILE), script(case.expected_id(), 1))
                    .map_err(fixture_error)?;
            }
        }
        if !matches!(case, Case::InvalidId | Case::NonRegular | Case::Symlink) {
            commands_provider::reload_plugins(&state)
                .await
                .map_err(fixture_error)?;
            if state.registry.get(ID).is_none() {
                return Err("FIXTURE_PRECONDITION: valid source was not registered".into());
            }
            commands_provider::set_plugin_source(&state, ID, &primary).map_err(fixture_error)?;
            let current = source_catalog::load(&data)
                .origins
                .into_iter()
                .find(|o| o.kind == "js" && o.provider_ids.iter().any(|p| p == ID))
                .ok_or("FIXTURE_PRECONDITION: original source catalog binding missing")?;
            source_catalog::command_set_origin(
                &state,
                &json!({
                    "id":current.id,"name":"My retained origin name","primaryUrl":primary.clone(),
                    "backupUrls":[format!("{base}/mirror-a.js"),format!("{base}/mirror-b.js")]
                }),
            )
            .map_err(fixture_error)?;
            if !commands_provider::set_enabled_persisted(&state, ID, false)
                .map_err(fixture_error)?
            {
                return Err(
                    "FIXTURE_PRECONDITION: source did not accept its disabled preference".into(),
                );
            }
            let mut order = state
                .registry
                .manifests()
                .into_iter()
                .map(|m| m.id)
                .collect::<Vec<_>>();
            order.reverse();
            commands_provider::set_provider_order(&state, &order).map_err(fixture_error)?;
        }
        let before = snapshot(&data, &fixture_root, case.expected_id())?;
        let original_js_files = js_files(&dir)?;
        let registry_before = state
            .registry
            .manifests()
            .into_iter()
            .map(|m| m.id)
            .collect();
        let enabled_before = state
            .registry
            .enabled_manifests()
            .into_iter()
            .map(|m| m.id)
            .collect();
        let version_before = state
            .registry
            .get(case.expected_id())
            .map(|p| p.manifest().version.clone());
        let origin_before = origin(&data, case.expected_id())?;
        let mut optional_none_result = None;
        let mut optional_none_origin = None;
        let result = if matches!(case, Case::OptionalBackups) {
            let first = timeout(
                Duration::from_secs(20),
                commands_remote::install_plugin_with_optional_backups(
                    &state,
                    &primary,
                    None,
                    Some(ID),
                    Some(CUSTOM_FILE),
                ),
            )
            .await
            .map_err(|_| "FIXTURE_EDIT_TIMEOUT: optional(None) did not finish".to_string())?;
            optional_none_origin = origin(&data, ID)?;
            optional_none_result = Some(first.clone());
            if first.is_ok() {
                timeout(
                    Duration::from_secs(20),
                    commands_remote::install_plugin_with_optional_backups(
                        &state,
                        &primary,
                        Some(&[]),
                        Some(ID),
                        Some(CUSTOM_FILE),
                    ),
                )
                .await
                .map_err(|_| {
                    "FIXTURE_EDIT_TIMEOUT: optional(Some([])) did not finish".to_string()
                })?
            } else {
                first
            }
        } else {
            timeout(
                Duration::from_secs(20),
                commands_remote::install_plugin_with_expected_id(
                    &state,
                    &primary,
                    &[],
                    Some(case.expected_id()),
                    case.expected_file(),
                ),
            )
            .await
            .map_err(|_| {
                "FIXTURE_EDIT_TIMEOUT: exclude this outcome from behavior RED".to_string()
            })?
        };
        let after = snapshot(&data, &fixture_root, case.expected_id())?;
        let final_js_files = js_files(&dir)?;
        let registry_after = state
            .registry
            .manifests()
            .into_iter()
            .map(|m| m.id)
            .collect();
        let enabled_after = state
            .registry
            .enabled_manifests()
            .into_iter()
            .map(|m| m.id)
            .collect();
        let version_after = state
            .registry
            .get(case.expected_id())
            .map(|p| p.manifest().version.clone());
        let other_id_registered_after = state.registry.get(OTHER_ID).is_some();
        let origin_after = origin(&data, case.expected_id())?;
        let meta_after = plugins::read_plugin_meta(&dir, case.expected_id())
            .map(serde_json::to_value)
            .transpose()
            .map_err(fixture_error)?;
        drop(state);
        Ok(Observation {
            fixture_root: fixture_root.clone(),
            result,
            before,
            after,
            original_js_files,
            final_js_files,
            registry_before,
            registry_after,
            enabled_before,
            enabled_after,
            version_before,
            version_after,
            other_id_registered_after,
            source_requests: hits.load(Ordering::SeqCst),
            response_source,
            origin_before,
            origin_after,
            optional_none_result,
            optional_none_origin,
            meta_after,
        })
    }
    .await;
    let _ = shutdown_tx.send(());
    match timeout(Duration::from_secs(10), server).await {
        Ok(Ok(Ok(()))) => {}
        Ok(Ok(Err(error))) => return Err(format!("FIXTURE_SERVER_FAILED: {error}")),
        Ok(Err(error)) => return Err(format!("FIXTURE_SERVER_JOIN_FAILED: {error}")),
        Err(_) => return Err("FIXTURE_SERVER_GRACEFUL_DRAIN_TIMEOUT".into()),
    }
    match &observed {
        Ok(value) => std::fs::write(
            fixture_root.join("observation.json"),
            serde_json::to_vec_pretty(value).map_err(fixture_error)?,
        )
        .map_err(fixture_error)?,
        Err(error) => {
            std::fs::write(fixture_root.join("fixture-error.txt"), error).map_err(fixture_error)?
        }
    }
    observed
}

fn no_mutation(observed: &Observation) {
    assert!(
        observed.result.is_err(),
        "expected a rejected edit: {:?}",
        observed.result
    );
    assert_eq!(
        observed.before, observed.after,
        "a rejected edit changed owned source/meta/catalog/preferences"
    );
    assert_eq!(observed.original_js_files, observed.final_js_files);
    assert_eq!(observed.registry_before, observed.registry_after);
    assert_eq!(observed.enabled_before, observed.enabled_after);
    assert_eq!(observed.version_before, observed.version_after);
    assert!(!observed.other_id_registered_after);
}

fn preferences_unchanged(observed: &Observation) {
    for name in ["disabled-providers.json", "provider-order.json"] {
        assert_eq!(
            observed.before.get(name),
            observed.after.get(name),
            "lost preference {name}"
        );
    }
    assert_eq!(
        observed.registry_before, observed.registry_after,
        "registry IDs/order changed"
    );
    assert_eq!(
        observed.enabled_before, observed.enabled_after,
        "effective enabled state changed"
    );
}

#[tokio::test]
async fn expected_plugin_wrong_id_has_no_writes() {
    let observed = run_case(Case::WrongId)
        .await
        .expect("fixture must qualify and gracefully join before behavior assertions");
    assert!(
        observed.source_requests > 0,
        "wrong-ID body never reached the real validator"
    );
    assert!(
        observed.result.as_ref().unwrap_err().contains("标识"),
        "unexpected failure: {:?}",
        observed.result
    );
    no_mutation(&observed);
}

#[tokio::test]
async fn expected_plugin_invalid_id_is_rejected_before_file_write() {
    let observed = run_case(Case::InvalidId)
        .await
        .expect("fixture must qualify and gracefully join");
    assert_eq!(
        observed.source_requests, 0,
        "invalid identity must fail before fetch"
    );
    assert!(observed.result.as_ref().unwrap_err().contains("标识"));
    no_mutation(&observed);
}

#[tokio::test]
async fn expected_plugin_keeps_selected_custom_filename_and_registry_identity() {
    let observed = run_case(Case::CustomFile)
        .await
        .expect("fixture must qualify and gracefully join");
    let result = observed
        .result
        .as_ref()
        .expect("valid same-ID edit must succeed");
    assert!(observed.source_requests > 0);
    assert_eq!(result["file"], CUSTOM_FILE);
    assert_eq!(result["id"], ID);
    assert_eq!(
        observed.after.get("selected"),
        Some(&FileState::Bytes(
            observed.response_source.as_bytes().to_vec()
        ))
    );
    assert_eq!(observed.after.get("id.js"), Some(&FileState::Missing));
    assert_eq!(
        observed.original_js_files, observed.final_js_files,
        "the edit added a duplicate filename"
    );
    assert_eq!(observed.meta_after.as_ref().unwrap()["file"], CUSTOM_FILE);
    assert_eq!(observed.version_after.as_deref(), Some("2.0.0"));
    preferences_unchanged(&observed);
}

#[tokio::test]
async fn expected_plugin_same_primary_preserves_origin_name_and_ordered_backups() {
    let observed = run_case(Case::PreserveSettings)
        .await
        .expect("fixture must qualify and gracefully join");
    observed
        .result
        .as_ref()
        .expect("same-primary content update must succeed");
    let before = observed
        .origin_before
        .as_ref()
        .expect("original origin missing");
    let after = observed
        .origin_after
        .as_ref()
        .expect("updated origin missing");
    assert_eq!(before["name"], "My retained origin name");
    assert_eq!(before["backupUrls"].as_array().unwrap().len(), 2);
    for field in [
        "id",
        "name",
        "primaryUrl",
        "backupUrls",
        "providerIds",
        "relatedProviderIds",
    ] {
        assert_eq!(
            before[field], after[field],
            "same-primary edit reset origin {field}"
        );
    }
    assert_eq!(observed.version_after.as_deref(), Some("2.0.0"));
    preferences_unchanged(&observed);
}

#[tokio::test]
async fn expected_plugin_duplicate_id_without_file_is_ambiguous() {
    let observed = run_case(Case::Ambiguous)
        .await
        .expect("fixture must qualify and gracefully join");
    assert_eq!(observed.source_requests, 0);
    assert!(observed.result.as_ref().unwrap_err().contains("多个文件"));
    no_mutation(&observed);
}

#[tokio::test]
async fn expected_plugin_duplicate_id_edits_only_explicit_selected_file() {
    let observed = run_case(Case::ExactDuplicateFile)
        .await
        .expect("fixture must qualify and gracefully join");
    assert_eq!(
        observed
            .result
            .as_ref()
            .expect("explicit a.js must resolve ambiguity")["file"],
        "a.js"
    );
    assert_eq!(
        observed.after.get("a.js"),
        Some(&FileState::Bytes(
            observed.response_source.as_bytes().to_vec()
        ))
    );
    assert_eq!(observed.before.get("z.js"), observed.after.get("z.js"));
    assert_eq!(observed.after.get("id.js"), Some(&FileState::Missing));
    assert_eq!(observed.original_js_files, observed.final_js_files);
    preferences_unchanged(&observed);
    // Existing duplicate-provider publication priority is not inferred here.
}

#[tokio::test]
async fn expected_plugin_non_regular_target_is_not_written() {
    let observed = run_case(Case::NonRegular)
        .await
        .expect("fixture must qualify and gracefully join");
    assert_eq!(observed.source_requests, 0);
    assert_eq!(
        observed.before.get("directory.js"),
        Some(&FileState::Directory)
    );
    no_mutation(&observed);
}

#[tokio::test]
async fn expected_plugin_symlink_never_writes_outside_plugins() {
    let observed = run_case(Case::Symlink).await.expect(
        "FIXTURE_SYMLINK_CREATION_FAILED is an environment failure, not a skip or behavior pass",
    );
    assert_eq!(observed.source_requests, 0);
    assert!(
        matches!(
            observed.before.get("alias.js"),
            Some(FileState::Symlink { .. })
        ),
        "fixture did not create a genuine symlink"
    );
    assert!(
        matches!(
            observed.after.get("alias.js"),
            Some(FileState::Symlink { .. })
        ),
        "rejection replaced or removed the original symlink"
    );
    assert_eq!(
        observed.before.get("outside.js"),
        observed.after.get("outside.js")
    );
    no_mutation(&observed);
}

#[tokio::test]
async fn expected_plugin_optional_backups_preserve_none_and_clear_explicit_empty() {
    let observed = run_case(Case::OptionalBackups)
        .await
        .expect("fixture must qualify and gracefully join before either backup assertion");
    observed
        .optional_none_result
        .as_ref()
        .expect("optional(None) was not executed")
        .as_ref()
        .expect("omitted backup pool must succeed");
    observed
        .result
        .as_ref()
        .expect("explicit empty backup pool must succeed");
    assert_eq!(
        observed.source_requests, 2,
        "both actual loopback edits must reach the server"
    );
    let before = observed
        .origin_before
        .as_ref()
        .expect("original origin missing");
    let retained = observed
        .optional_none_origin
        .as_ref()
        .expect("None intermediate origin missing");
    let cleared = observed
        .origin_after
        .as_ref()
        .expect("explicit [] final origin missing");
    assert_eq!(before["backupUrls"].as_array().unwrap().len(), 2);
    assert_eq!(
        before["backupUrls"], retained["backupUrls"],
        "None erased ordered configured mirrors"
    );
    assert_eq!(
        cleared["backupUrls"],
        json!([]),
        "Some(&[]) did not apply explicit clear"
    );
    for field in [
        "id",
        "name",
        "primaryUrl",
        "providerIds",
        "relatedProviderIds",
    ] {
        assert_eq!(
            before[field], retained[field],
            "None altered unrelated origin {field}"
        );
        assert_eq!(
            before[field], cleared[field],
            "explicit [] altered unrelated origin {field}"
        );
    }
    assert_eq!(observed.meta_after.as_ref().unwrap()["file"], CUSTOM_FILE);
    assert_eq!(observed.after.get("id.js"), Some(&FileState::Missing));
    assert_eq!(observed.original_js_files, observed.final_js_files);
    assert_eq!(observed.version_after.as_deref(), Some("2.0.0"));
    preferences_unchanged(&observed);
}

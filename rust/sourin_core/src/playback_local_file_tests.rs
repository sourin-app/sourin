use super::*;
use crate::model::{ProviderManifest, StreamKind};
use crate::provider::MediaProvider;
use std::sync::{
    atomic::{AtomicBool, AtomicI64, AtomicU64},
    RwLock,
};

struct RemoteFileCandidate {
    manifest: ProviderManifest,
    url: String,
}

#[async_trait::async_trait]
impl MediaProvider for RemoteFileCandidate {
    fn manifest(&self) -> &ProviderManifest {
        &self.manifest
    }

    async fn resolve(
        &self,
        _: &MediaId,
        _: &PlayRequest,
    ) -> crate::model::Result<Vec<StreamCandidate>> {
        let mut candidate = StreamCandidate::new(&self.url, StreamKind::Mp4);
        candidate.stream_flags.core_local_file = true;
        Ok(vec![candidate])
    }
}

#[test]
fn plugin_json_cannot_grant_local_file_access() {
    let candidate: StreamCandidate = serde_json::from_value(serde_json::json!({
        "url": "file:///C:/private.mp4", "kind": "mp4",
        "stream_flags": {"core_local_file": true}
    }))
    .unwrap();
    assert!(!candidate.stream_flags.core_local_file);
    assert!(serde_json::to_value(candidate)
        .unwrap()
        .get("stream_flags")
        .is_none());
}

#[tokio::test]
async fn resolve_marks_only_registered_local_directory_files() {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../.test-output/windows-feedback-1204/local-resolve-tests")
        .join(format!(
            "{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
    std::fs::create_dir_all(&root).unwrap();
    let filename = "02 \u{4e2d}\u{6587} #%.mp4";
    std::fs::write(root.join(filename), b"local-fixture").unwrap();
    // Use a path without '..', as selected_directory does for a real import.
    let canonical = reqwest::Url::from_file_path(std::fs::canonicalize(&root).unwrap())
        .unwrap()
        .to_file_path()
        .unwrap();
    let ext = {
        #[cfg(windows)]
        let path = canonical
            .to_str()
            .unwrap()
            .strip_prefix(r"\\?\")
            .unwrap_or_else(|| canonical.to_str().unwrap());
        #[cfg(not(windows))]
        let path = canonical.to_str().unwrap();
        serde_json::json!({"path": path}).to_string()
    };
    let local = crate::csp::provider::CspProvider::new(
        "arbitrary-directory-id",
        "Local fixture",
        "csp_LocalFile",
        &ext,
        vec![],
        true,
        true,
    )
    .unwrap();
    let mut remote_manifest = local.manifest().clone();
    remote_manifest.id = "csp-localfile-impostor".into();
    let file_url = reqwest::Url::from_file_path(canonical.join(filename))
        .unwrap()
        .to_string();
    let proxy = Arc::new(crate::proxy::ProxyStore::new());
    let state = AppState {
        registry: Arc::new(crate::registry::Registry::new()),
        db: Arc::new(crate::store::Db::in_memory().unwrap()),
        proxy: proxy.clone(),
        sync: tokio::sync::RwLock::new(None),
        device_id: "local-resolve-fixture".into(),
        data_dir: root,
        third_party: RwLock::new(Vec::new()),
        remote: Arc::new(crate::remote::RemoteHub::new()),
        stream_proxy: Arc::new(crate::streamproxy::StreamProxy::with_proxy_store(proxy)),
        cover_repair: tokio::sync::Mutex::new(Default::default()),
        providers_updated_at: AtomicI64::new(0),
        auto_loop_started: AtomicBool::new(false),
        js_mutation_epoch: AtomicU64::new(0),
        js_reload_sequence: AtomicU64::new(0),
    };
    state.registry.register(Arc::new(local));
    state.registry.register(Arc::new(RemoteFileCandidate {
        manifest: remote_manifest,
        url: file_url.clone(),
    }));
    state
        .registry
        .register(Arc::new(crate::tvbox_aggregate::TvboxAggregate::new(
            state.registry.clone(),
            state.data_dir.clone(),
        )));
    let native = format!("local/{filename}");
    let local = resolve_stream(&state, "arbitrary-directory-id", &native, None)
        .await
        .unwrap();
    assert_eq!(local.len(), 1);
    assert_eq!(local[0].url, file_url);
    assert!(local[0].stream_flags.core_local_file);
    assert_eq!(
        serde_json::to_value(&local).unwrap()[0]["stream_flags"]["core_local_file"],
        true
    );
    let remote = resolve_stream(&state, "csp-localfile-impostor", &native, None)
        .await
        .unwrap();
    assert!(!remote[0].stream_flags.core_local_file);
    for (child, expected) in [
        ("arbitrary-directory-id", true),
        ("csp-localfile-impostor", false),
    ] {
        let aggregate = resolve_stream(
            &state,
            crate::tvbox_aggregate::AGGREGATE_ID,
            &format!("{child}::{native}"),
            None,
        )
        .await
        .unwrap();
        assert_eq!(aggregate[0].stream_flags.core_local_file, expected);
    }
    for invalid in ["local/../outside.mp4", "local/"] {
        assert!(
            resolve_stream(&state, "arbitrary-directory-id", invalid, None)
                .await
                .is_err()
        );
    }
}

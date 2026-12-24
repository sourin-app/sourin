use super::*;
use serde_json::json;
use std::sync::{Arc, RwLock, atomic::{AtomicBool, AtomicI64, AtomicU64}};

#[test]
fn windows_skip_snapshot_clears_null_edges_through_actual_ffi() {
    const CHILD: &str = "SOURIN_WINDOWS_SKIP_SNAPSHOT_CHILD";
    if std::env::var_os(CHILD).is_none() {
        let mut command = std::process::Command::new(std::env::current_exe().unwrap());
        command.args(["--exact", "ffi::windows_skip_snapshot_ffi_tests::windows_skip_snapshot_clears_null_edges_through_actual_ffi", "--nocapture"])
            .env(CHILD, "1");
        #[cfg(windows)] {
            use std::os::windows::process::CommandExt;
            command.creation_flags(0x08000000);
        }
        let output = command.output().unwrap();
        assert!(output.status.success(), "isolated FFI child failed:\n{}\n{}", String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
        println!("{}", String::from_utf8_lossy(&output.stdout));
        return;
    }
    assert!(STATE.get().is_none());
    assert!(std::env::var("SOURIN_KEYRING_SERVICE").unwrap().starts_with("sourin-w24-core-test-"));
    let proxy = Arc::new(crate::proxy::ProxyStore::new());
    let state = Arc::new(crate::state::AppState {
        registry: Arc::new(crate::registry::Registry::new()),
        db: Arc::new(crate::store::Db::in_memory().unwrap()),
        proxy: proxy.clone(), sync: tokio::sync::RwLock::new(None),
        device_id: "windows-skip-snapshot-fixture".into(),
        data_dir: std::path::PathBuf::from("unused-windows-skip-snapshot-fixture"),
        third_party: RwLock::new(Vec::new()),
        remote: Arc::new(crate::remote::RemoteHub::new()),
        stream_proxy: Arc::new(crate::streamproxy::StreamProxy::with_proxy_store(proxy)),
        cover_repair: tokio::sync::Mutex::new(Default::default()),
        providers_updated_at: AtomicI64::new(0), auto_loop_started: AtomicBool::new(false),
        js_mutation_epoch: AtomicU64::new(0), js_reload_sequence: AtomicU64::new(0),
    });
    assert!(STATE.set(state).is_ok());
    fn call(cmd: &str, args: serde_json::Value) -> serde_json::Value {
        let request = CString::new(json!({"cmd":cmd,"args":args}).to_string()).unwrap();
        let result = unsafe { sourin_call(request.as_ptr()) };
        assert!(!result.is_null());
        let raw = unsafe { CStr::from_ptr(result) }.to_string_lossy().into_owned();
        unsafe { sourin_free(result) };
        serde_json::from_str(&raw).unwrap()
    }
    let identity = json!({"provider":"windows-skip-snapshot","id":"target"});
    let seed = json!({"provider":"windows-skip-snapshot","id":"target","intro_start":10,"intro_end":50,"outro_start":500,"outro_end":550,"auto_skip":true});
    assert!(call("set_skip_memory", json!({"provider":"windows-skip-snapshot","id":"target","intro_end":45})).get("error").is_none());
    assert!(call("set_skip_marker", seed.clone()).get("error").is_none());
    let snapshot = json!({"provider":"windows-skip-snapshot","id":"target","replace":true,"intro_end":50,"outro_start":500,"outro_end":550,"auto_skip":false});
    assert!(call("set_skip_marker", snapshot).get("error").is_none());
    let got = call("get_skip_marker", identity.clone());
    assert!(got["intro_start"].is_null(), "Confirm's full snapshot must clear a removed edge: {got}");
    assert_eq!(got["intro_end"], 50); assert_eq!(got["outro_start"], 500); assert_eq!(got["outro_end"], 550); assert_eq!(got["auto_skip"], false);
    // The existing partial command must still preserve unspecified fields.
    assert!(call("set_skip_marker", json!({"provider":"windows-skip-snapshot","id":"target","intro_start":12})).get("error").is_none());
    assert_eq!(call("get_skip_marker", identity.clone())["outro_end"], 550);
    let before = call("get_skip_marker", identity.clone());
    let invalid = call("set_skip_marker", json!({"provider":"windows-skip-snapshot","id":"target","replace":true,"intro_start":60,"intro_end":30}));
    assert!(invalid.get("error").is_some());
    assert_eq!(call("get_skip_marker", identity.clone()), before, "invalid snapshots must not delete or partly replace saved settings");
    for invalid in [json!({"replace":"true"}), json!({"replace":true,"intro_start":-1}), json!({"replace":true,"auto_skip":"false"})] {
        let mut request=identity.clone(); request.as_object_mut().unwrap().extend(invalid.as_object().unwrap().clone());
        assert!(call("set_skip_marker",request).get("error").is_some());
        assert_eq!(call("get_skip_marker", identity.clone()),before);
    }
    assert!(call("set_skip_marker", json!({"provider":"windows-skip-snapshot","id":"target","replace":true,"outro_start":500,"outro_end":550})).get("error").is_none());
    assert!(call("get_effective_skip_marker",identity.clone())["intro_end"].is_null(), "removed points must not be restored from old skip memory");
    assert!(call("set_skip_marker", json!({"provider":"windows-skip-snapshot","id":"target","replace":true,"auto_skip":true})).get("error").is_none());
    assert!(call("get_skip_marker", identity).is_null(), "Confirm after Reset must remove all saved points");
}

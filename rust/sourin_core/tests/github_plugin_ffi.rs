//! A separate test process keeps the FFI singleton away from real profiles and other tests.
use serde_json::{json, Value};
use sourin_core::ffi::{sourin_call, sourin_free, sourin_start};
use std::ffi::{c_char, CStr, CString};
use std::fs;

fn invoke(f: unsafe extern "C" fn(*const c_char) -> *mut c_char, args: Value) -> Value {
    let req = CString::new(args.to_string()).unwrap();
    unsafe {
        let ptr = f(req.as_ptr());
        assert!(!ptr.is_null());
        let result = serde_json::from_slice(CStr::from_ptr(ptr).to_bytes());
        sourin_free(ptr);
        result.unwrap()
    }
}

#[test]
fn github_plugin_ffi_returns_an_array_and_rejects_unsafe_install_modes() {
    let root = std::env::temp_dir().join(format!("sourin-ffi-github-{}-{}", std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()));
    fs::create_dir(&root).unwrap();
    fs::write(root.join("github-discovery.json"), r#"{"automatic":false}"#).unwrap();
    fs::write(root.join("tvbox-update-schedule.json"), r#"{"enabled":false}"#).unwrap();
    keyring::set_default_credential_builder(keyring::mock::default_credential_builder());
    assert_eq!(invoke(sourin_start, json!({"dataDir":root}))["ok"], true);
    let list = |args: Value| invoke(sourin_call, json!({"cmd":"list_github_repo_plugins", "args":args}));
    assert_eq!(list(json!({"repo":"https://github.com/acme/kit/blob/beta/lib/a.js"})), json!([{
        "name":"a.js", "path":"lib/a.js", "url":"https://raw.githubusercontent.com/acme/kit/beta/lib/a.js"
    }]));
    assert!(list(json!({"repo":"acme/kit", "branch":false}))["error"].is_string());
    let url = "http://127.0.0.1/a.js";
    for (args, reason) in [
        (json!({"url":url,"newOnly":true,"manifestId":"a"}), "HTTPS"),
        (json!({"url":url,"new_only":true,"manifest_id":"a"}), "HTTPS"),
        (json!({"url":url,"newOnly":true,"expectedId":"a"}), "编辑"),
        (json!({"url":url,"manifestId":"a"}), "仅新增"),
        (json!({"url":url,"newOnly":"true"}), "安装模式"),
        (json!({"url":url,"newOnly":true,"manifestId":""}), "标识"),
    ] {
        let result = invoke(sourin_call, json!({"cmd":"install_plugin", "args":args}));
        assert!(result["error"].as_str().unwrap().contains(reason), "{result}");
    }
    assert!(!root.join("plugins/a.js").exists());
    fs::remove_dir_all(root).unwrap();
}

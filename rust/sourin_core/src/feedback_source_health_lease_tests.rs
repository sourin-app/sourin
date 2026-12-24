//! FFI regression through the bootstrapped TVBox scheduler and real loopback CMS.
use super::*;
use crate::{model::*, provider::MediaProvider, state::AppState};
use axum::{http::Uri, routing::get};
use serde_json::{json, Value};
use std::{
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc,
    },
};
use tokio::{
    sync::Semaphore,
    time::{self, Duration},
};

const BASE: &str = "http://health-lease.invalid";
const LOGIN_ID: &str = "fixture-lease-login";
const LOGIN_ERROR: &str = "该来源需要登录，请先完成账号授权";
const WAIT: Duration = Duration::from_secs(10);

struct LoginFixture(ProviderManifest);

#[async_trait::async_trait]
impl MediaProvider for LoginFixture {
    fn manifest(&self) -> &ProviderManifest {
        &self.0
    }

    async fn resolve(&self, _: &MediaId, _: &PlayRequest) -> Result<Vec<StreamCandidate>> {
        Err(ProviderError {
            kind: ErrorKind::Unauthorized,
            message: LOGIN_ERROR.into(),
            needs_login: true,
            login_kind: Some("fixture-login".into()),
            login_provider: None,
        })
    }
}

fn create_fixture_dir() -> PathBuf {
    let root = PathBuf::from(
        std::env::var_os("SOURIN_HEALTH_LEASE_BATCH")
            .expect("set SOURIN_HEALTH_LEASE_BATCH to the external batch directory"),
    );
    assert!(
        root.is_absolute() && root.is_dir(),
        "SOURIN_HEALTH_LEASE_BATCH must name the existing external batch directory: {}",
        root.display()
    );
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = root.join(format!(
        "native-lease-fixture-{}-{stamp}",
        std::process::id()
    ));
    std::fs::create_dir(&dir).unwrap();
    let mut schedule = crate::tvbox::load_tvbox_update_schedule(&dir);
    schedule.enabled = true;
    crate::tvbox::save_tvbox_update_schedule(&dir, &schedule).unwrap();
    dir
}

fn catalog_path(dir: &Path) -> PathBuf {
    dir.join("source-catalog.json")
}

fn parent_index(catalog: &Value, id: &str) -> usize {
    catalog["origins"]
        .as_array()
        .unwrap()
        .iter()
        .position(|row| row["id"] == id)
        .unwrap()
}

fn read_catalog(dir: &Path) -> Value {
    serde_json::from_slice(&std::fs::read(catalog_path(dir)).unwrap()).unwrap()
}

fn mark_due(dir: &Path, parent: &str) {
    let mut catalog = read_catalog(dir);
    let index = parent_index(&catalog, parent);
    catalog["origins"][index]["lastUpdateAt"] = json!(0);
    catalog["origins"][index]["lastUpdateOk"] = json!(false);
    std::fs::write(catalog_path(dir), serde_json::to_vec(&catalog).unwrap()).unwrap();
}

async fn scheduled_refresh(dir: &Path, parent: &str) -> i64 {
    mark_due(dir, parent);
    // Only advance the scheduler's Tokio wake-up timer, not the wall-clock due
    // decision. Restore real time before doing HTTP or waiting for its deadline.
    time::pause();
    time::advance(Duration::from_secs(61)).await;
    time::resume();
    time::timeout(WAIT, async {
        loop {
            let catalog = read_catalog(dir);
            let row = &catalog["origins"][parent_index(&catalog, parent)];
            if let Some(at) = row["lastUpdateAt"].as_i64().filter(|at| *at > 0) {
                assert_eq!(
                    row["lastUpdateOk"], true,
                    "scheduled refresh fixture: {row}"
                );
                break at;
            }
            time::sleep(Duration::from_millis(15)).await;
        }
    })
    .await
    .expect("AppState scheduler must refresh and stamp the actually due parent")
}

fn phase_runtime() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
}

async fn ffi_raw(cmd: &str, args: Value) -> String {
    let req = json!({"cmd": cmd, "args": args}).to_string();
    // The scheduler phase advances its local Tokio clock by 61 seconds.
    // Run both dispatch and its deadline on the unpaused FFI runtime.
    super::runtime()
        .spawn(async move { time::timeout(WAIT, dispatch_inner(&req)).await })
        .await
        .expect("FFI dispatch task must finish")
        .expect("FFI command deadline")
}

async fn ffi(cmd: &str, args: Value) -> Value {
    serde_json::from_str(&ffi_raw(cmd, args).await).expect("FFI must return valid JSON")
}

async fn check_no_lease_error(
    cmd: &str,
    mut args: Value,
    kind: &str,
    legacy_msg: &str,
    opted_msg: &str,
) {
    // Pin the original err_json wire order independently of the live helper.
    let legacy = format!(
        r#"{{"error":{},"kind":{}}}"#,
        serde_json::to_string(legacy_msg).unwrap(),
        serde_json::to_string(kind).unwrap()
    );
    assert_eq!(
        ffi_raw(cmd, args.clone()).await,
        legacy,
        "{cmd}: legacy error bytes"
    );
    args["with_health_lease"] = json!(true);
    assert_eq!(
        ffi(cmd, args).await,
        json!({
            "_sourin_health": 1, "health_lease": null, "error": opted_msg, "kind": kind,
        }),
        "{cmd}: pre-route error should carry an explicit null lease"
    );
}

fn tracked_args(provider: &str) -> [(&'static str, Value, &'static str, &'static str); 8] {
    [
        (
            "get_provider_home",
            json!({"provider": provider}),
            "provider",
            "provider",
        ),
        (
            "get_categories",
            json!({"provider": provider}),
            "provider",
            "provider",
        ),
        (
            "get_rank",
            json!({"provider": provider, "rankId": "fixture"}),
            "rankId",
            "rank_id",
        ),
        (
            "get_list",
            json!({"provider": provider, "categoryId": "1"}),
            "categoryId",
            "category_id",
        ),
        (
            "get_detail",
            json!({"provider": provider, "id": "normal"}),
            "id",
            "id",
        ),
        (
            "get_sources",
            json!({"provider": provider, "id": "normal"}),
            "id",
            "id",
        ),
        (
            "get_episodes",
            json!({"provider": provider, "id": "normal", "sourceCode": "default"}),
            "sourceCode",
            "source_code",
        ),
        (
            "resolve_stream",
            json!({"provider": provider, "id": "normal"}),
            "id",
            "id",
        ),
    ]
}

async fn check_prestart(provider: &str) {
    assert!(
        STATE.get().is_none(),
        "pre-start cases require a fresh worker"
    );
    let message = "核心尚未启动 —— 请先调用 sourin_start({dataDir})";
    for (cmd, args, _, _) in tracked_args(provider) {
        check_no_lease_error(cmd, args, "unsupported", message, message).await;
    }
}

async fn check_bad_args(provider: &str) {
    for (cmd, mut args, input_key, error_key) in tracked_args(provider) {
        let obj = args.as_object_mut().unwrap();
        obj.remove(input_key)
            .expect("fixture must remove a required argument");
        let mut keys: Vec<_> = obj.keys().map(String::as_str).collect();
        keys.sort_unstable();
        let legacy_keys = keys.join(", ");
        keys.push("with_health_lease");
        keys.sort_unstable();
        let message = |keys: &str| {
            format!("命令 `{cmd}` 缺少参数 `{error_key}`（期望字符串；实际收到的参数: [{keys}]）")
        };
        let opted_keys = keys.join(", ");
        check_no_lease_error(
            cmd,
            args,
            "other",
            &message(&legacy_keys),
            &message(&opted_keys),
        )
        .await;
    }
    let message = "resolve_stream req must be a valid PlayRequest";
    for req in [json!([]), json!({"episode_id": 1})] {
        check_no_lease_error(
            "resolve_stream",
            json!({"provider": provider, "id": "normal", "req": req}),
            "other",
            message,
            message,
        )
        .await;
    }
}

async fn detail(provider: &str, id: &str, health: bool) -> Value {
    let mut args = json!({"provider": provider, "id": id});
    if health {
        args["with_health_lease"] = json!(true);
    }
    ffi("get_detail", args).await
}

// Compare the complete legacy payload, not a selected subset of fields.
async fn check_command_pair(cmd: &str, mut args: Value, provider: &str, tag: &str, error: bool) {
    let legacy = ffi(cmd, args.clone()).await;
    assert!(
        legacy.get("_sourin_health").is_none() && legacy.get("health_lease").is_none(),
        "{cmd}: legacy shape"
    );
    assert_eq!(
        legacy.get("error").is_some(),
        error,
        "{cmd}: expected business outcome: {legacy}"
    );
    args["with_health_lease"] = json!(true);
    let response = ffi(cmd, args).await;
    let lease = json!({"provider_id": provider, "config_tag": tag});
    if error {
        let mut expected = legacy.clone();
        expected["_sourin_health"] = json!(1);
        expected["health_lease"] = lease;
        assert_eq!(
            response, expected,
            "{cmd}: error metadata must not alter error/kind/login_kind"
        );
    } else if cmd == "resolve_stream" {
        // Each real resolve registers a fresh proxy capability. Only this
        // opaque address may differ; compare every other business field.
        let mut current = business(&response).clone();
        let old = legacy.as_array().expect("resolve legacy array");
        let now = current
            .as_array_mut()
            .expect("resolve opt-in business array");
        assert_eq!(old.len(), 1);
        assert_eq!(now.len(), 1);
        for candidate in [old[0].clone(), now[0].clone()] {
            assert!(
                candidate["url"]
                    .as_str()
                    .unwrap()
                    .starts_with("http://127.0.0.1:"),
                "real resolve must retain proxy rewriting"
            );
        }
        now[0]["url"] = old[0]["url"].clone();
        assert_eq!(
            current, legacy,
            "resolve: all non-capability business fields"
        );
        assert_eq!(
            response,
            json!({"_sourin_health": 1, "health_lease": lease, "data": business(&response)})
        );
    } else {
        assert_eq!(
            response,
            json!({"_sourin_health": 1, "health_lease": lease, "data": legacy}),
            "{cmd}: unmodified business data"
        );
    }
}

static STREAM_SENDERS: std::sync::OnceLock<
    std::sync::Mutex<std::collections::HashMap<usize, std::sync::mpsc::Sender<String>>>,
> = std::sync::OnceLock::new();
static STREAM_TOKEN: AtomicUsize = AtomicUsize::new(8000);

extern "C" fn lease_stream_callback(ptr: *mut c_char, token: usize) {
    // Never panic across the C ABI. Copy and release exactly once, even when
    // the receiver has timed out; JSON assertions belong on the Rust side.
    let text = unsafe {
        let text = from_c(ptr);
        sourin_free(ptr);
        text
    };
    if let Some(senders) = STREAM_SENDERS.get() {
        if let Ok(senders) = senders.lock() {
            if let Some(sender) = senders.get(&token) {
                let _ = sender.send(text);
            }
        }
    }
}

async fn search_frames(health: bool) -> Vec<(String, Value)> {
    let token = STREAM_TOKEN.fetch_add(1, Ordering::SeqCst);
    let (sender, receiver) = std::sync::mpsc::channel();
    STREAM_SENDERS
        .get_or_init(Default::default)
        .lock()
        .unwrap()
        .insert(token, sender);
    let mut args = json!({"keyword": "lease-fixture", "page": 1});
    if health {
        args["with_health_lease"] = json!(true);
    }
    let request =
        CString::new(json!({"cmd": "search_all_stream", "args": args}).to_string()).unwrap();
    unsafe {
        sourin_call_stream(
            request.as_ptr(),
            lease_stream_callback as *const () as usize,
            token,
        );
    }
    let frames = tokio::task::spawn_blocking(move || {
        let mut frames = Vec::new();
        loop {
            let text = receiver
                .recv_timeout(WAIT)
                .expect("real stream callback deadline");
            let frame: Value = serde_json::from_str(&text).expect("stream JSON");
            let done = frame["kind"] == "done";
            frames.push((text, frame));
            if done {
                break;
            }
            assert!(frames.len() < 4, "only the fixture provider may stream");
        }
        frames
    })
    .await
    .expect("stream collector");
    STREAM_SENDERS.get().unwrap().lock().unwrap().remove(&token);
    frames
}

async fn check_search_pair(provider: &str, tag: &str, kind: &str) {
    let mut typed = Vec::new();
    time::timeout(
        WAIT,
        crate::commands::search_all_stream(STATE.get().unwrap(), "lease-fixture", 1, |event| {
            typed.push(serde_json::to_string(&event).expect("typed search event"));
            true
        }),
    )
    .await
    .expect("typed stream deadline")
    .expect("typed stream business result");
    let legacy_raw = search_frames(false).await;
    let current_raw = search_frames(true).await;
    assert_eq!(
        typed.len(),
        1,
        "typed oracle must observe the real CMS fixture"
    );
    assert_eq!(
        legacy_raw.len(),
        2,
        "legacy callback must emit one source plus done"
    );
    assert_eq!(
        current_raw.len(),
        2,
        "opt-in callback must emit one source plus done"
    );
    assert_eq!(
        legacy_raw[0].0, typed[0],
        "legacy {kind} must preserve typed wire bytes"
    );
    assert!(
        legacy_raw[0]
            .0
            .starts_with(&format!(r#"{{"kind":"{kind}","#)),
        "legacy {kind} must begin with kind"
    );
    assert_eq!(legacy_raw[1].0, r#"{"kind":"done"}"#);
    assert_eq!(
        current_raw[1].0, legacy_raw[1].0,
        "done bytes must remain unchanged"
    );
    let legacy: Vec<_> = legacy_raw.into_iter().map(|(_, parsed)| parsed).collect();
    let current: Vec<_> = current_raw.into_iter().map(|(_, parsed)| parsed).collect();
    assert_eq!(legacy.len(), 2, "one source plus done");
    assert_eq!(current.len(), 2, "one source plus done");
    assert_eq!(legacy[1], json!({"kind": "done"}));
    assert_eq!(current[1], legacy[1], "done must remain unchanged");
    assert_eq!(legacy[0]["kind"], kind);
    assert_eq!(legacy[0]["provider"], provider);
    assert!(legacy[0].get("_sourin_health").is_none() && legacy[0].get("health_lease").is_none());
    let mut expected = legacy[0].clone();
    expected["_sourin_health"] = json!(1);
    expected["health_lease"] = json!({"provider_id": provider, "config_tag": tag});
    assert_eq!(
        current[0], expected,
        "hit/miss keep all business fields and actual lease only"
    );
}

fn row<'a>(rows: &'a Value, id: &str) -> &'a Value {
    rows.as_array()
        .expect("list_providers still returns an array")
        .iter()
        .find(|item| item["id"] == id)
        .expect("provider listed")
}

fn check_list_tag<'a>(row: &'a Value, legacy: &Value, phase: &str) -> &'a str {
    assert_eq!(
        row["health_config_managed"], true,
        "{phase}: TVBox VOD must be managed after real scheduled refresh"
    );
    let tag = row["health_config_tag"]
        .as_str()
        .expect("managed row must have config tag");
    let hash = tag
        .strip_prefix("tvbox-vod-v1:")
        .expect("versioned tag prefix");
    assert_eq!(hash.len(), 64);
    assert!(hash
        .bytes()
        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)));
    let mut business = row.clone();
    let fields = business.as_object_mut().unwrap();
    fields.remove("health_config_managed");
    fields.remove("health_config_tag");
    assert_eq!(
        &business, legacy,
        "opt-in list may only add contracted metadata"
    );
    tag
}

fn business(value: &Value) -> &Value {
    // Check fixture execution even on the legacy baseline; assert the actual
    // contract only after all scheduler/HTTP/legacy observations have run.
    value.get("data").unwrap_or(value)
}

#[test]
fn scheduled_tvbox_health_lease_ffi_regression() {
    let dir = create_fixture_dir();
    let test_name = concat!(
        "ffi::feedback_source_health_lease_tests::",
        "scheduled_tvbox_health_lease_ffi_regression__worker"
    );
    let exe = std::env::current_exe().expect("resolve the current unit-test executable");
    // Wait for the seed process to exit completely before reopening its files.
    for phase in ["seed", "recover"] {
        let output = std::process::Command::new(&exe)
            .args([
                "--ignored",
                "--exact",
                test_name,
                "--nocapture",
                "--test-threads=1",
                "--color=never",
            ])
            .env("SOURIN_NO_REMOTE_AUTOSTART", "1")
            .env("SOURIN_HEALTH_LEASE_WORKER_DIR", &dir)
            .env("SOURIN_HEALTH_LEASE_WORKER_PHASE", phase)
            .output()
            .expect("execute isolated lease test worker");
        let stdout = String::from_utf8_lossy(&output.stdout);
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(
            output.status.success()
                && stdout.lines().any(|line| line.trim() == "running 1 test")
                && stdout.lines().any(|line| line.starts_with("test result: ok. 1 passed; 0 failed; 0 ignored;")),
            "lease worker {phase} in {}: {}\n--- stdout ---\n{stdout}\n--- stderr ---\n{stderr}",
            dir.display(), output.status,
        );
    }
}

#[test]
#[allow(non_snake_case)]
#[ignore = "spawned by scheduled_tvbox_health_lease_ffi_regression in an isolated process"]
fn scheduled_tvbox_health_lease_ffi_regression__worker() {
    assert_eq!(
        std::env::var("SOURIN_NO_REMOTE_AUTOSTART").ok().as_deref(),
        Some("1")
    );
    assert!(
        STATE.get().is_none(),
        "run this exact test in a fresh process"
    );
    let builder = keyring::mock::default_credential_builder();
    assert!(matches!(
        builder.persistence(),
        keyring::credential::CredentialPersistence::EntryOnly
    ));
    keyring::set_default_credential_builder(builder);
    let dir = PathBuf::from(
        std::env::var_os("SOURIN_HEALTH_LEASE_WORKER_DIR").expect("run the parent test"),
    );
    let phase = std::env::var("SOURIN_HEALTH_LEASE_WORKER_PHASE").expect("run the parent test");
    let seed = match phase.as_str() {
        "seed" => true,
        "recover" => false,
        _ => panic!("unknown lease worker phase: {phase}"),
    };
    let revision = Arc::new(AtomicUsize::new(if seed { 0 } else { 1 }));
    let configs_fetched = Arc::new(AtomicUsize::new(0));
    let cms_failed = Arc::new(AtomicUsize::new(0));
    let b_requests = Arc::new(AtomicUsize::new(0));
    let entered = Arc::new(Semaphore::new(0));
    let release = Arc::new(Semaphore::new(0));
    let http = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .enable_all()
        .build()
        .unwrap();
    let proxy = http.block_on(async {
        let (cms_failed, b_requests) = (cms_failed.clone(), b_requests.clone());
        let (revision, configs_fetched, entered, release) = (revision.clone(), configs_fetched.clone(), entered.clone(), release.clone());
        let app = axum::Router::new().fallback(get(move |uri: Uri| {
            let (cms_failed, b_requests) = (cms_failed.clone(), b_requests.clone());
            let (revision, configs_fetched, entered, release) = (revision.clone(), configs_fetched.clone(), entered.clone(), release.clone());
            async move {
                if uri.path() == "/parent.json" {
                    configs_fetched.fetch_add(1, Ordering::SeqCst);
                    let endpoint = ["seed", "a", "b"][revision.load(Ordering::SeqCst)];
                    return json!({"sites": [{"key": "same-site", "name": "Lease CMS", "type": 1, "api": format!("{BASE}/cms-{endpoint}")}]}).to_string();
                }
                let id = uri.query().unwrap_or_default().split('&').find_map(|q| q.strip_prefix("ids=")).unwrap_or("probe");
                let title = match uri.path() {
                    "/cms-seed" => "Seed content",
                    "/cms-a" => "A content",
                    "/cms-b" => "B content",
                    _ => return "{}".to_owned(),
                };
                if uri.path() == "/cms-b" { b_requests.fetch_add(1, Ordering::SeqCst); }
                if cms_failed.load(Ordering::SeqCst) != 0 { return "fixture CMS malformed JSON".to_owned(); }
                if uri.path() == "/cms-a" && id == "held" {
                    entered.add_permits(1);
                    time::timeout(WAIT, release.acquire()).await.expect("held A release deadline").unwrap().forget();
                }
                if id == "missing" {
                    return json!({"list": []}).to_string();
                }
                json!({"class": [{"type_id": "1", "type_name": "Movies"}], "list": [{"vod_id": id, "vod_name": title, "type_id": "1", "vod_play_from": "fixture-mp4", "vod_play_url": format!("Episode 1${BASE}/fixture.mp4")}], "pagecount": 1, "total": 1}).to_string()
            }
        }));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy = format!("http://{}", listener.local_addr().unwrap());
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        proxy
    });

    // Each process owns a fresh listener. Only the test transport's proxy
    // port changes; subscription URL, API identity, and provider files stay put.
    crate::proxy::ProxyStore::open(&dir)
        .unwrap()
        .set(
            crate::proxy::GLOBAL_PROXY,
            crate::proxy::ProxyConfig {
                mode: crate::proxy::ProxyMode::Custom,
                url: Some(proxy),
                // The resolve fixture has no special headers. Exercise the
                // existing media-wrapper path via the full proxy scope.
                scope: crate::proxy::ProxyScope::All,
                ..Default::default()
            },
        )
        .unwrap();

    // This transcript contains only fixture IDs, never lease data. Keep it
    // separate from the application's own persisted TVBox configuration.
    let fixture_ids = dir.join("lease-fixture-ids.json");
    if seed {
        // Scheduler changes Seed -> A. This worker never calls FFI/list/UI.
        phase_runtime().block_on(async {
            let state = AppState::bootstrap(dir.clone()).await.unwrap();
            let imported = crate::tvbox::import_tvbox_config_with_options(
                &state,
                &format!("{BASE}/parent.json"),
                &[],
                Some("Health lease parent"),
            )
            .await
            .unwrap();
            let parent = imported["originId"]
                .as_str()
                .expect("import must establish the fixture parent")
                .to_owned();
            let provider = imported["imported"][0]["id"]
                .as_str()
                .expect("import must establish a real TVBox VOD")
                .to_owned();
            revision.store(1, Ordering::SeqCst);
            scheduled_refresh(&dir, &parent).await;
            assert_eq!(
                configs_fetched.load(Ordering::SeqCst),
                2,
                "import plus cold scheduled update"
            );
            std::fs::write(
                &fixture_ids,
                serde_json::to_vec(&(parent, provider)).unwrap(),
            )
            .unwrap();
        });
        return;
    }

    let (parent, provider): (String, String) =
        serde_json::from_slice(&std::fs::read(fixture_ids).unwrap()).unwrap();
    phase_runtime().block_on(async {
        check_prestart(&provider).await;
        let state = AppState::bootstrap(dir.clone()).await.unwrap();
        let mut login_manifest = state.registry.get(&provider).expect("cold bootstrap must restore VOD").manifest().clone();
        login_manifest.id = LOGIN_ID.into();
        state.registry.register(Arc::new(LoginFixture(login_manifest)));
        assert!(STATE.set(state).is_ok(), "initialize FFI STATE once");

        // The first request after cold bootstrap is detail, not list.
        let cold = detail(&provider, "normal", true).await;
        let legacy_a_raw = ffi_raw("get_detail", json!({"provider": provider, "id": "normal"})).await;
        let typed_detail = crate::playback::get_detail(STATE.get().unwrap(), &provider, "normal")
            .await.expect("typed detail from restored CMS");
        assert_eq!(legacy_a_raw, serde_json::to_string(&typed_detail).unwrap(), "legacy detail typed wire bytes");
        let legacy_a: Value = serde_json::from_str(&legacy_a_raw).unwrap();
        assert_eq!(legacy_a["title"], "A content", "cold bootstrap must have restored scheduler-persisted A");
        assert_eq!(business(&cold), &legacy_a);
        let legacy_list_a = ffi("list_providers", json!({})).await;
        let list_a = ffi("list_providers", json!({"with_health_config": true})).await;

        let held_a = tokio::spawn({
            let provider = provider.clone();
            async move { detail(&provider, "held", true).await }
        });
        time::timeout(WAIT, entered.acquire()).await.expect("old A request must reach the real delayed CMS handler").unwrap().forget();
        revision.store(2, Ordering::SeqCst);
        let b_stamp = scheduled_refresh(&dir, &parent).await;
        assert_eq!(configs_fetched.load(Ordering::SeqCst), 1, "second scheduled update, no manual refresh");
        let fast_b = detail(&provider, "held", true).await;
        assert_eq!(business(&fast_b)["title"], "B content", "replacement B must complete while old A is still held");
        assert!(!held_a.is_finished(), "A must still be waiting when B has completed");
        release.add_permits(1);
        let slow_a = held_a.await.unwrap();
        assert_eq!(business(&slow_a)["title"], "A content", "old request must finish on the actual A provider");

        let legacy_b = detail(&provider, "held", false).await;
        let legacy_list_b = ffi("list_providers", json!({})).await;
        let list_b = ffi("list_providers", json!({"with_health_config": true})).await;
        assert_eq!(business(&fast_b), &legacy_b);
        for value in [&legacy_a, &legacy_b] {
            assert!(value.get("_sourin_health").is_none() && value.get("health_lease").is_none());
        }
        for value in [&legacy_list_a, &legacy_list_b] {
            for item in value.as_array().expect("legacy list stays an array") {
                assert!(item.get("health_config_managed").is_none() && item.get("health_config_tag").is_none());
            }
        }

        // Same subscription/effective API: a real due refresh must not create
        // a different identity even after the parent clock was reset/stamped.
        time::timeout(WAIT, async {
            while std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() as i64 <= b_stamp {
                time::sleep(Duration::from_millis(20)).await;
            }
        }).await.expect("a distinct real clock stamp is required to catch timestamp-based identity");
        let same_stamp = scheduled_refresh(&dir, &parent).await;
        assert!(same_stamp > b_stamp);
        assert_eq!(configs_fetched.load(Ordering::SeqCst), 2, "identical config fetched again by scheduler");
        let list_same = ffi("list_providers", json!({"with_health_config": true})).await;
        let same_b = detail(&provider, "held", true).await;
        let legacy_missing = detail(&provider, "missing", false).await;
        let missing = detail(&provider, "missing", true).await;
        assert!(legacy_missing["error"].is_string() && legacy_missing["kind"].is_string());
        let login_raw = ffi_raw("resolve_stream", json!({"provider": LOGIN_ID, "id": "need-login"})).await;
        assert_eq!(login_raw, format!(r#"{{"error":{},"kind":"unauthorized","login_kind":"fixture-login"}}"#, serde_json::to_string(LOGIN_ERROR).unwrap()), "legacy login_kind error bytes");
        let login_legacy: Value = serde_json::from_str(&login_raw).unwrap();
        assert_eq!(login_legacy, json!({"kind": "unauthorized", "login_kind": "fixture-login", "error": LOGIN_ERROR}));
        let login = ffi("resolve_stream", json!({"provider": LOGIN_ID, "id": "need-login", "with_health_lease": true})).await;

        // RED on the current baseline's missing opt-in metadata, after proving
        // cold recovery, real HTTP completion order and legacy compatibility.
        let a = check_list_tag(row(&list_a, &provider), row(&legacy_list_a, &provider), "cold A");
        let b = check_list_tag(row(&list_b, &provider), row(&legacy_list_b, &provider), "replacement B");
        let same = check_list_tag(row(&list_same, &provider), row(&legacy_list_b, &provider), "unchanged B");
        assert_ne!(a, b, "actual API changed while provider id stayed the same");
        assert_eq!(b, same, "an identical scheduled config keeps its identity");
        for (response, tag) in [(&cold, a), (&slow_a, a), (&fast_b, b), (&same_b, b)] {
            assert_eq!(*response, json!({"_sourin_health": 1, "health_lease": {"provider_id": provider, "config_tag": tag}, "data": business(response)}));
        }
        assert_eq!(missing, json!({"_sourin_health": 1, "health_lease": {"provider_id": provider, "config_tag": b}, "error": legacy_missing["error"], "kind": legacy_missing["kind"]}));
        assert_eq!(login, json!({"_sourin_health": 1, "health_lease": null, "kind": "unauthorized", "login_kind": "fixture-login", "error": LOGIN_ERROR}));
        assert_eq!(row(&list_same, LOGIN_ID)["health_config_managed"], false);
        assert!(row(&list_same, LOGIN_ID).get("health_config_tag").is_none());

        check_bad_args(&provider).await;

        // These calls still traverse dispatch_inner and the restored TVBox provider.
        for (cmd, args) in [
            ("get_provider_home", json!({"provider": provider})),
            ("get_categories", json!({"provider": provider})),
            ("get_list", json!({"provider": provider, "categoryId": "1", "page": 1})),
            ("get_detail", json!({"provider": provider, "id": "normal"})),
            ("get_sources", json!({"provider": provider, "id": "normal"})),
            ("get_episodes", json!({"provider": provider, "id": "normal", "sourceCode": "default"})),
            ("resolve_stream", json!({"provider": provider, "id": "normal"})),
        ] {
            check_command_pair(cmd, args, &provider, b, false).await;
        }
        // AppleCMS does not implement rank: preserve its actual failure.
        check_command_pair("get_rank", json!({"provider": provider, "rank_id": "fixture", "page": 1}), &provider, b, true).await;

        let absent = "fixture-provider-not-registered";
        for cmd in ["get_provider_home", "get_categories", "get_rank", "get_list", "get_detail", "get_sources", "get_episodes", "resolve_stream"] {
            let args = json!({"provider": absent, "id": "normal", "categoryId": "1", "rank_id": "fixture", "sourceCode": "default"});
            let legacy = ffi(cmd, args.clone()).await;
            assert!(legacy["error"].is_string() && legacy["kind"].is_string(), "{cmd}: actual missing-provider failure");
            assert!(legacy.get("_sourin_health").is_none() && legacy.get("health_lease").is_none());
            let mut opted_args = args;
            opted_args["with_health_lease"] = json!(true);
            let response = ffi(cmd, opted_args).await;
            let mut expected = legacy;
            expected["_sourin_health"] = json!(1);
            expected["health_lease"] = Value::Null;
            assert_eq!(response, expected, "{cmd}: absent provider must not borrow an unrelated lease");
        }

        // Stream frames should come only from the real fixture HTTP worker.
        let st = STATE.get().unwrap();
        for manifest in st.registry.manifests() {
            st.registry.set_enabled(&manifest.id, manifest.id == provider);
        }
        let before = b_requests.load(Ordering::SeqCst);
        check_search_pair(&provider, b, "hit").await;
        assert!(b_requests.load(Ordering::SeqCst) >= before + 2, "both stream requests reached real B CMS");

        cms_failed.store(1, Ordering::SeqCst);
        // Keep the failure probes off the successful detail and episode TTL entries.
        for (cmd, args) in [
            ("get_list", json!({"provider": provider, "categoryId": "1"})),
            ("get_detail", json!({"provider": provider, "id": "malformed"})),
            ("get_sources", json!({"provider": provider, "id": "malformed"})),
            ("get_episodes", json!({"provider": provider, "id": "malformed", "sourceCode": "default"})),
            ("resolve_stream", json!({"provider": provider, "id": "malformed"})),
        ] {
            let before = b_requests.load(Ordering::SeqCst);
            check_command_pair(cmd, args, &provider, b, true).await;
            assert!(b_requests.load(Ordering::SeqCst) >= before + 2, "{cmd}: both failures came from real CMS requests");
        }
        check_search_pair(&provider, b, "miss").await;
        cms_failed.store(0, Ordering::SeqCst);
    });
}

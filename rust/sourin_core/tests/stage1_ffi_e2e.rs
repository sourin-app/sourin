use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

use axum::extract::State as AxumState;
use axum::http::StatusCode;
use axum::response::IntoResponse;
use axum::routing::get;
use axum::Router;
use sourin_core::commands;
use sourin_core::commands_provider;
use sourin_core::state::AppState;

#[derive(Clone)]
struct FixtureServerState {
    fail_mode: Arc<AtomicBool>,
}

fn write_offline_guards(dir: &Path) {
    std::fs::create_dir_all(dir).expect("create temp data dir");
    for (file, body) in [
        ("github-discovery.json", serde_json::json!({ "automatic": false })),
        (
            "tvbox-update-schedule.json",
            serde_json::json!({ "enabled": false, "intervalSecs": 86400 }),
        ),
    ] {
        std::fs::write(dir.join(file), serde_json::to_vec(&body).unwrap())
            .expect("write offline guard config");
    }
}

fn fresh_temp_dir(tag: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "sourin-stage1-{tag}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    write_offline_guards(&dir);
    dir
}

fn start_fixture_http_server(fail_mode: Arc<AtomicBool>) -> String {
    let (tx, rx) = std::sync::mpsc::channel::<String>();
    std::thread::spawn(move || {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("build fixture http runtime");
        rt.block_on(async move {
            let state = FixtureServerState { fail_mode };
            let app = Router::new()
                .route(
                    "/packs/cinema_pack_alpha.json",
                    get(|| async {
                        r#"{"sites":[
                            {"key":"ok_site","name":"Ok Site","type":1,"api":"/applecms/ok"},
                            {"key":"fail_site","name":"Fail Site","type":1,"api":"/applecms/fail"}
                        ]}"#
                    }),
                )
                .route(
                    "/packs/sub_bundle/tvbox.json",
                    get(|| async {
                        r#"{"sites":[
                            {"key":"bundle_ok","name":"Bundle Site","type":1,"api":"/applecms/ok"}
                        ]}"#
                    }),
                )
                .route(
                    "/applecms/ok",
                    get(|| async {
                        r#"{"class":[{"type_id":"1","type_name":"Movies"}],"list":[{"vod_id":"101","vod_name":"Sample"}],"total":1}"#
                    }),
                )
                .route(
                    "/applecms/fail",
                    get(|AxumState(st): AxumState<FixtureServerState>| async move {
                        if st.fail_mode.load(Ordering::SeqCst) {
                            (StatusCode::INTERNAL_SERVER_ERROR, "upstream error").into_response()
                        } else {
                            r#"{"class":[{"type_id":"1","type_name":"Movies"}],"list":[{"vod_id":"102","vod_name":"Initial"}],"total":1}"#
                                .into_response()
                        }
                    }),
                )
                .route(
                    "/live/fast.m3u",
                    get(|| async {
                        "#EXTM3U\n#EXTINF:-1 group-title=\"News\",Fast One\nhttp://127.0.0.1/stream/fast1.m3u8\n#EXTINF:-1 group-title=\"News\",Fast Two\nhttp://127.0.0.1/stream/fast2.m3u8\n"
                    }),
                )
                .route(
                    "/live/broken.m3u",
                    get(|AxumState(st): AxumState<FixtureServerState>| async move {
                        if st.fail_mode.load(Ordering::SeqCst) {
                            (StatusCode::BAD_GATEWAY, "broken live upstream").into_response()
                        } else {
                            "#EXTM3U\n#EXTINF:-1,Broken Seed\nhttp://127.0.0.1/stream/broken.m3u8\n"
                                .into_response()
                        }
                    }),
                )
                .route(
                    "/live/hang.m3u",
                    get(|AxumState(st): AxumState<FixtureServerState>| async move {
                        if st.fail_mode.load(Ordering::SeqCst) {
                            tokio::time::sleep(Duration::from_secs(6)).await;
                        }
                        "#EXTM3U\n#EXTINF:-1,Hang Seed\nhttp://127.0.0.1/stream/hang.m3u8\n"
                    }),
                )
                .with_state(state);

            let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                .await
                .expect("bind local fixture listener");
            let addr = listener.local_addr().expect("listener local addr");
            tx.send(format!("http://{addr}")).expect("send base url");
            let _ = axum::serve(listener, app).await;
        });
    });
    rx.recv_timeout(Duration::from_secs(5))
        .expect("fixture server started")
}

fn ffi_call(cmd: &str, args: serde_json::Value) -> serde_json::Value {
    let req = serde_json::json!({ "cmd": cmd, "args": args }).to_string();
    let c_req = CString::new(req).expect("req json CString");
    let ptr = unsafe { sourin_core::ffi::sourin_call(c_req.as_ptr()) };
    assert!(!ptr.is_null(), "sourin_call returned null for {cmd}");
    let out = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
    unsafe { sourin_core::ffi::sourin_free(ptr) };
    serde_json::from_str(&out)
        .unwrap_or_else(|e| panic!("invalid JSON from {cmd}: {e}; raw={out}"))
}

struct StreamCollector {
    events: Vec<(Instant, serde_json::Value)>,
    done_count: usize,
    cancel_on_first_group: bool,
}

fn stream_registry() -> &'static Mutex<std::collections::HashMap<usize, Arc<(Mutex<StreamCollector>, Condvar)>>> {
    static REG: OnceLock<Mutex<std::collections::HashMap<usize, Arc<(Mutex<StreamCollector>, Condvar)>>>> =
        OnceLock::new();
    REG.get_or_init(|| Mutex::new(std::collections::HashMap::new()))
}

extern "C" fn test_stream_callback(ptr: *mut c_char, token: usize) {
    let text = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
    unsafe { sourin_core::ffi::sourin_free(ptr) };
    let value: serde_json::Value = serde_json::from_str(&text)
        .unwrap_or_else(|e| panic!("invalid stream frame JSON: {e}; raw={text}"));
    let maybe_slot = stream_registry().lock().unwrap().get(&token).cloned();
    if let Some(slot) = maybe_slot {
        let mut should_cancel = false;
        {
            let mut guard = slot.0.lock().unwrap();
            let kind = value.get("kind").and_then(|v| v.as_str()).unwrap_or("");
            if kind == "done" {
                guard.done_count += 1;
            }
            if guard.cancel_on_first_group && kind == "group" {
                guard.cancel_on_first_group = false;
                should_cancel = true;
            }
            guard.events.push((Instant::now(), value));
            slot.1.notify_all();
        }
        if should_cancel {
            sourin_core::ffi::sourin_cancel_stream(token);
        }
    }
}

fn run_live_stream(
    token: usize,
    timeout_ms: u64,
    cancel_on_first_group: bool,
    wait_limit: Duration,
) -> (Vec<(Instant, serde_json::Value)>, usize, Duration) {
    let slot = Arc::new((
        Mutex::new(StreamCollector {
            events: Vec::new(),
            done_count: 0,
            cancel_on_first_group,
        }),
        Condvar::new(),
    ));
    stream_registry().lock().unwrap().insert(token, slot.clone());

    let req = serde_json::json!({
        "cmd": "live_channels_stream",
        "args": { "timeout_ms": timeout_ms }
    })
    .to_string();
    let c_req = CString::new(req).unwrap();
    let started = Instant::now();
    unsafe {
        sourin_core::ffi::sourin_call_stream(
            c_req.as_ptr(),
            test_stream_callback as *const () as usize,
            token,
        );
    }

    let mut guard = slot.0.lock().unwrap();
    while guard.done_count == 0 {
        let elapsed = started.elapsed();
        assert!(
            elapsed < wait_limit,
            "live_channels_stream token={token} did not finish within {wait_limit:?}; events={:?}",
            guard.events
        );
        let (next, _) = slot.1.wait_timeout(guard, wait_limit - elapsed).unwrap();
        guard = next;
    }
    let finished_in = started.elapsed();
    drop(guard);
    // Short settle window to confirm no duplicate done frame is emitted.
    std::thread::sleep(Duration::from_millis(60));
    let guard = slot.0.lock().unwrap();
    let out = (guard.events.clone(), guard.done_count, finished_in);
    drop(guard);
    stream_registry().lock().unwrap().remove(&token);
    out
}

#[test]
fn stage1_ffi_end_to_end_flow() {
    let dir = fresh_temp_dir("ffi-e2e");
    let plugins_dir = dir.join("plugins");
    std::fs::create_dir_all(&plugins_dir).unwrap();

    // Seed two real local JS plugins for deterministic auth-required and empty-live probes.
    std::fs::write(
        plugins_dir.join("auth-fixture.js"),
        r#"/** @id auth-fixture @name Auth Fixture */
globalThis.plugin = {
  id: 'auth-fixture',
  name: 'Auth Fixture',
  capabilities: { vod: true, loginRequired: true },
  async categories() { throw new Error('unauthorized: 请先登录账号'); },
  async home() { throw new Error('unauthorized: 请先登录账号'); },
};
"#,
    )
    .unwrap();
    std::fs::write(
        plugins_dir.join("live-empty-fixture.js"),
        r#"/** @id live-empty-fixture @name Empty Live Fixture */
globalThis.plugin = {
  id: 'live-empty-fixture',
  name: 'Empty Live Fixture',
  capabilities: { vod: false, live: true },
  async liveChannels() { return []; },
  async liveStream() { return []; },
};
"#,
    )
    .unwrap();
    std::fs::write(
        plugins_dir.join("catalog-fixture.js"),
        r#"/** @id catalog-fixture @name Catalog Fixture @type catalog */
globalThis.plugin = {
  id: 'catalog-fixture',
  name: 'Catalog Fixture',
  capabilities: { vod: false, live: false, search: false, catalogOnly: true },
  async categories() { return [{ id: 'hot', name: 'Hot' }]; },
  async list(cat, page) {
    return {
      items: [{ id: 'c1', title: 'Catalog Title', cover: 'https://img.fixture.invalid/c1.jpg' }],
      page: page || 1,
      hasMore: false,
    };
  },
};
"#,
    )
    .unwrap();

    let cfg = serde_json::json!({ "dataDir": dir.to_string_lossy() }).to_string();
    let c_cfg = CString::new(cfg).unwrap();
    let start_ptr = unsafe { sourin_core::ffi::sourin_start(c_cfg.as_ptr()) };
    let start_out = unsafe { CStr::from_ptr(start_ptr) }
        .to_string_lossy()
        .into_owned();
    unsafe { sourin_core::ffi::sourin_free(start_ptr) };
    let start_json: serde_json::Value = serde_json::from_str(&start_out).unwrap();
    assert_eq!(start_json["ok"], true, "sourin_start failed: {start_out}");

    // ── Task 1: fresh bootstrap exposes zero builtin csp-* sources, no demo.js ──
    let providers = ffi_call("list_providers", serde_json::json!({}));
    let list = providers.as_array().expect("list_providers array");
    assert!(
        !list.iter().any(|p| p["id"] == "demo"),
        "demo must not be exposed on fresh bootstrap: {list:?}"
    );
    let builtin_csps: Vec<&str> = list
        .iter()
        .filter_map(|p| p["id"].as_str())
        .filter(|id| id.starts_with("csp-"))
        .collect();
    assert!(builtin_csps.is_empty(), "expected zero builtin csp-* sources: {builtin_csps:?}");

    // ── Task 2: @type catalog plugin exposes catalog_only=true and defaults to first position ──
    assert_eq!(
        list[0]["id"], "catalog-fixture",
        "catalog_only plugin must appear first in list_providers without saved order"
    );
    assert_eq!(
        list[0]["capabilities"]["catalog_only"], true,
        "catalog-fixture must declare capabilities.catalog_only = true"
    );
    assert_eq!(
        list[0]["capabilities"]["vod"], false,
        "catalog-fixture must not declare playback vod capability"
    );
    let order_before = ffi_call("get_provider_order", serde_json::json!({}));
    assert_eq!(
        order_before.as_array().unwrap()[0],
        "catalog-fixture",
        "catalog-fixture must appear first in get_provider_order without saved order"
    );

    // ── Task 4: TVBox aggregate origin default naming + custom rename preservation ──
    let fail_mode = Arc::new(AtomicBool::new(false));
    let base = start_fixture_http_server(fail_mode.clone());

    let url_alpha = format!("{base}/packs/cinema_pack_alpha.json");
    let imp_alpha = ffi_call(
        "import_tvbox_config",
        serde_json::json!({ "config": url_alpha }),
    );
    assert!(
        imp_alpha.get("error").is_none(),
        "import_tvbox_config alpha failed: {imp_alpha}"
    );
    let alpha_origin_id = imp_alpha["originId"].as_str().unwrap().to_string();
    let imported_alpha = imp_alpha["imported"].as_array().unwrap();
    let vod_ok_id = imported_alpha
        .iter()
        .find(|row| row["name"] == "Ok Site")
        .unwrap()["id"]
        .as_str()
        .unwrap()
        .to_string();
    let vod_fail_id = imported_alpha
        .iter()
        .find(|row| row["name"] == "Fail Site")
        .unwrap()["id"]
        .as_str()
        .unwrap()
        .to_string();

    let url_bundle = format!("{base}/packs/sub_bundle/tvbox.json");
    let imp_bundle = ffi_call(
        "import_tvbox_config",
        serde_json::json!({ "config": url_bundle }),
    );
    assert!(
        imp_bundle.get("error").is_none(),
        "import_tvbox_config bundle failed: {imp_bundle}"
    );
    let bundle_origin_id = imp_bundle["originId"].as_str().unwrap().to_string();

    let cat = ffi_call("source_catalog_get", serde_json::json!({}));
    let origins = cat["origins"].as_array().unwrap();
    let origin_alpha = origins.iter().find(|o| o["id"] == alpha_origin_id).unwrap();
    let origin_bundle = origins.iter().find(|o| o["id"] == bundle_origin_id).unwrap();
    assert_eq!(origin_alpha["name"], "cinema_pack_alpha");
    assert_eq!(origin_bundle["name"], "sub_bundle/tvbox");

    let renamed = ffi_call(
        "source_catalog_set_origin",
        serde_json::json!({ "id": alpha_origin_id, "name": "我的自定义订阅" }),
    );
    let renamed_alpha = renamed["origins"]
        .as_array()
        .unwrap()
        .iter()
        .find(|o| o["id"] == alpha_origin_id)
        .unwrap();
    assert_eq!(renamed_alpha["name"], "我的自定义订阅");
    let reset_name = ffi_call(
        "source_catalog_set_origin",
        serde_json::json!({ "id": alpha_origin_id, "name": "" }),
    );
    let reset_alpha = reset_name["origins"]
        .as_array()
        .unwrap()
        .iter()
        .find(|o| o["id"] == alpha_origin_id)
        .unwrap();
    assert_eq!(reset_alpha["name"], "cinema_pack_alpha");

    // Custom provider order via FFI overrides default catalog_only placement.
    let custom_order = ffi_call(
        "set_provider_order",
        serde_json::json!({ "ids": [vod_ok_id, "catalog-fixture"] }),
    );
    let custom_arr = custom_order.as_array().unwrap();
    assert_eq!(custom_arr[0], vod_ok_id);
    assert_eq!(custom_arr[1], "catalog-fixture");

    // ── Task 3: check_sources_availability over FFI ──
    // Import controlled live sources before switching fixture server to failure/hang mode.
    let fast_live_res = ffi_call(
        "import_live_source",
        serde_json::json!({ "url": format!("{base}/live/fast.m3u"), "name": "Fast Live" }),
    );
    assert!(fast_live_res.get("error").is_none(), "import fast live failed: {fast_live_res}");
    let fast_live_id = fast_live_res["id"].as_str().unwrap().to_string();

    let broken_live_res = ffi_call(
        "import_live_source",
        serde_json::json!({ "url": format!("{base}/live/broken.m3u"), "name": "Broken Live" }),
    );
    assert!(broken_live_res.get("error").is_none(), "import broken live failed: {broken_live_res}");
    let broken_live_id = broken_live_res["id"].as_str().unwrap().to_string();

    let hang_live_res = ffi_call(
        "import_live_source",
        serde_json::json!({ "url": format!("{base}/live/hang.m3u"), "name": "Hang Live" }),
    );
    assert!(hang_live_res.get("error").is_none(), "import hang live failed: {hang_live_res}");
    let hang_live_id = hang_live_res["id"].as_str().unwrap().to_string();

    fail_mode.store(true, Ordering::SeqCst);

    let check_res = ffi_call(
        "check_sources_availability",
        serde_json::json!({
            "ids": [
                "demo",
                vod_ok_id,
                vod_fail_id,
                "auth-fixture",
                "catalog-fixture",
                "missing-source-id"
            ],
            "timeout_ms": 1200
        }),
    );
    let rows = check_res
        .as_array()
        .unwrap_or_else(|| panic!("expected array from check_sources_availability: {check_res}"));
    assert_eq!(rows.len(), 6);
    assert_eq!(rows[0]["id"], "demo");
    assert_eq!(rows[0]["status"], "unavailable");
    assert_eq!(rows[0]["reachable"], false);
    assert_eq!(rows[0]["enabled"], false);
    assert_eq!(rows[0]["latencyMs"], 0);

    assert_eq!(rows[1]["id"], vod_ok_id);
    assert_eq!(rows[1]["status"], "available");
    assert_eq!(rows[1]["reachable"], true);
    assert_eq!(rows[1]["catalogOnly"], false);

    assert_eq!(rows[2]["id"], vod_fail_id);
    assert_eq!(rows[2]["status"], "unavailable");
    assert_eq!(rows[2]["reachable"], false);

    assert_eq!(rows[3]["id"], "auth-fixture");
    assert_eq!(rows[3]["status"], "login_required");
    assert_eq!(rows[3]["reachable"], false);

    assert_eq!(rows[4]["id"], "catalog-fixture");
    assert_eq!(rows[4]["status"], "catalog_only");
    assert_eq!(rows[4]["catalogOnly"], true);
    assert!(
        rows[4]["reason"].as_str().map(|s| !s.is_empty()).unwrap_or(false),
        "catalog_only entry must carry a non-empty reason: {}",
        rows[4]
    );

    assert_eq!(rows[5]["id"], "missing-source-id");
    assert_eq!(rows[5]["status"], "unavailable");
    assert_eq!(rows[5]["reachable"], false);

    // ── Task 5: live_channels_stream concurrency, timeout isolation, and cancellation ──
    // Disable all other live providers (builtin CSP live sources) so stream targets are deterministic.
    let all_now = ffi_call("list_providers", serde_json::json!({}));
    let keep_live = [
        fast_live_id.as_str(),
        broken_live_id.as_str(),
        hang_live_id.as_str(),
        "live-empty-fixture",
    ];
    for p in all_now.as_array().unwrap() {
        let id = p["id"].as_str().unwrap();
        let is_live = p["capabilities"]["live"].as_bool().unwrap_or(false);
        if is_live && !keep_live.contains(&id) {
            let _ = ffi_call(
                "set_provider_enabled",
                serde_json::json!({ "id": id, "enabled": false }),
            );
        }
    }

    let stream_start = Instant::now();
    let (events, done_count, elapsed) = run_live_stream(1001, 250, false, Duration::from_secs(3));
    assert_eq!(done_count, 1, "live_channels_stream must emit exactly one done frame");
    assert!(
        elapsed < Duration::from_millis(1200),
        "250ms per-provider timeout must isolate 6s hanging source, took {elapsed:?}"
    );
    assert_eq!(events[0].1["kind"], "init");
    assert_eq!(events[0].1["total"], 4);

    let fast_ev = events
        .iter()
        .find(|(_, ev)| ev["kind"] == "group" && ev["provider"] == fast_live_id)
        .expect("fast live group event missing");
    assert_eq!(fast_ev.1["providerName"], "Fast Live");
    assert_eq!(fast_ev.1["probeLiveOnly"], false);
    assert_eq!(fast_ev.1["channels"].as_array().unwrap().len(), 2);

    let hang_ev = events
        .iter()
        .find(|(_, ev)| ev["kind"] == "provider_error" && ev["provider"] == hang_live_id)
        .expect("hanging live provider_error missing");
    assert_eq!(hang_ev.1["error"], "请求超时");
    assert!(
        fast_ev.0 < hang_ev.0,
        "fast group must arrive before hanging provider times out"
    );
    assert!(
        fast_ev.0.duration_since(stream_start) < Duration::from_millis(200),
        "fast group should stream immediately without waiting for timeout"
    );

    assert!(
        events
            .iter()
            .any(|(_, ev)| ev["kind"] == "provider_empty" && ev["provider"] == "live-empty-fixture"),
        "empty live provider must emit provider_empty: {events:?}"
    );
    assert!(
        events
            .iter()
            .any(|(_, ev)| ev["kind"] == "provider_error" && ev["provider"] == broken_live_id),
        "broken live provider must emit provider_error: {events:?}"
    );
    let last = &events.last().unwrap().1;
    assert_eq!(last["kind"], "done");
    assert_eq!(last["done"], 4);
    assert_eq!(last["total"], 4);

    // Cancellation must abort the 6s hanging source immediately and emit a single done frame.
    let (cancel_events, cancel_done_count, cancel_elapsed) =
        run_live_stream(1002, 5000, true, Duration::from_secs(2));
    assert_eq!(
        cancel_done_count, 1,
        "cancelled live_channels_stream must emit exactly one done frame"
    );
    assert!(
        cancel_elapsed < Duration::from_millis(600),
        "sourin_cancel_stream must abort hanging live provider promptly, took {cancel_elapsed:?}"
    );
    let cancel_last = &cancel_events.last().unwrap().1;
    assert_eq!(cancel_last["kind"], "done");
    assert!(
        cancel_last["done"].as_u64().unwrap() < 4,
        "cancelled stream should stop before hanging provider finishes: {cancel_last}"
    );

    // Verify get_live_channels isolates broken live provider when fast + broken are enabled.
    let _ = ffi_call(
        "set_provider_enabled",
        serde_json::json!({ "id": hang_live_id, "enabled": false }),
    );
    let live_groups = ffi_call("get_live_channels", serde_json::json!({}));
    let live_arr = live_groups.as_array().unwrap();
    assert_eq!(live_arr.len(), 1);
    assert_eq!(live_arr[0]["provider"], fast_live_id);

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn stage1_bootstrap_restart_invariants() {
    let dir = fresh_temp_dir("restart-invariants");
    let plugins_dir = dir.join("plugins");
    std::fs::create_dir_all(&plugins_dir).unwrap();
    std::fs::write(
        plugins_dir.join("custom_peer.js"),
        r#"// @id custom_peer
// @name Custom Peer
const plugin = {
  capabilities: { vod: true, search: false },
  home: async () => ({ categories: [], items: [] }),
};
"#,
    )
    .unwrap();
    std::fs::write(
        plugins_dir.join("catalog-fixture.js"),
        r#"/** @id catalog-fixture @name Catalog Fixture @type catalog */
globalThis.plugin = {
  capabilities: { catalogOnly: true },
  async categories() { return [{ id: 'hot', name: 'Hot' }]; },
};
"#,
    )
    .unwrap();
    let state1 = AppState::bootstrap(dir.clone()).await.unwrap();

    // Task 1: demo is not seeded or registered on first boot.
    assert!(!plugins_dir.join("demo.js").exists());

    // Task 2: catalog_only plugin defaults to index 0 without provider-order.json.
    let default_order = commands::get_provider_order(&state1).unwrap();
    assert_eq!(default_order[0], "catalog-fixture");
    let manifests1 = commands::list_providers(&state1).unwrap();
    assert_eq!(manifests1[0].id, "catalog-fixture");
    assert!(manifests1[0].capabilities.catalog_only);
    assert!(!manifests1.iter().any(|m| m.id == "demo"));

    // Pick another visible provider and move it ahead of catalog-fixture.
    let other_id = manifests1
        .iter()
        .find(|m| m.id != "catalog-fixture" && m.id != "demo")
        .expect("at least one other provider")
        .id
        .clone();
    let saved_order = commands_provider::set_provider_order(
        &state1,
        &[other_id.clone(), "catalog-fixture".to_string()],
    )
    .unwrap();
    assert_eq!(saved_order[0], other_id);
    assert_eq!(saved_order[1], "catalog-fixture");

    drop(state1);

    // Plant a legacy demo.js in the existing data directory before restart.
    std::fs::write(
        plugins_dir.join("demo.js"),
        include_str!("../plugins/demo.js"),
    )
    .unwrap();

    let state2 = AppState::bootstrap(dir.clone()).await.unwrap();

    // Task 1 restart invariant: legacy demo.js is ignored and never exposed.
    let manifests2 = commands::list_providers(&state2).unwrap();
    assert!(
        !manifests2.iter().any(|m| m.id == "demo"),
        "legacy demo.js must stay ignored after restart: {manifests2:?}"
    );

    // Task 2 restart invariant: saved custom order survives restart without being overwritten by default.
    let order2 = commands::get_provider_order(&state2).unwrap();
    assert_eq!(order2[0], other_id);
    assert_eq!(order2[1], "catalog-fixture");
    assert_eq!(manifests2[0].id, other_id);
    assert_eq!(manifests2[1].id, "catalog-fixture");

    drop(state2);
    let _ = std::fs::remove_dir_all(&dir);
}

//! 遥控 HTTP 服务（axum）
//!
//! 路由很少，全部在局域网内使用：
//!
//! | 方法 | 路径 | 用途 |
//! |---|---|---|
//! | GET | `/` | 遥控页面（内置单文件 HTML，公开） |
//! | GET | `/api/info` | 当前设备身份与监听信息（只读公开，不含配对码） |
//! | GET | `/api/peers` | 同局域网在线 Sourin 设备列表（**需配对码**） |
//! | GET | `/api/state` | 播放器当前状态（含设备身份，**需配对码**） |
//! | POST | `/api/cmd` | 下发命令（**需配对码**） |
//! | POST | `/api/search` | 搜索（**需配对码**，转发给前端执行） |
//! | GET | `/api/search` | 取搜索结果（**需配对码**） |
//! | POST | `/api/home` | 刷新首页（**需配对码**） |
//! | GET | `/api/home` | 取首页分区（**需配对码**） |
//! | POST | `/api/import_source` | 推送 TVBox / 直播源导入（**需配对码**） |
//! | GET | `/api/import_status` | 取推送源导入状态（**需配对码**） |
//! | POST | `/api/pin` | 校验配对码（按客户端 IP 限流防爆破） |
//!
//! # 为什么状态用「前端上报 + 手机轮询」而不是服务端推送
//!
//! 播放器状态在 Vue 里，Rust 拿不到。前端每 800ms 上报一次，
//! 手机每 800ms 拉一次 —— 遥控场景下这个延迟完全够用，
//! 而且**没有长连接**（断线/重连/僵尸连接这些麻烦都不存在）。

use axum::{
    extract::{ConnectInfo, RawQuery, State},
    http::{HeaderMap, StatusCode},
    response::{Html, IntoResponse, Json},
    routing::{get, post},
    Extension, Router,
};
use serde::Deserialize;
use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use super::{
    HomePayload, ImportStatusPayload, ImportStatusState, RemoteCommand, RemoteHub, SearchPayload,
};

/// 遥控页面（编译进二进制，不依赖外部文件）
const PAGE: &str = include_str!("page.html");

/// 配对凭据请求头名
const PIN_HEADER: &str = "x-sourin-pin";
/// 连续失败上限：达到后锁定该客户端 IP
const MAX_PIN_FAILURES: u32 = 5;
/// 锁定时长：5 分钟
const PIN_LOCK_DURATION: Duration = Duration::from_secs(5 * 60);
/// 客户端记录容量上限（防止伪造连接耗尽内存）
const MAX_TRACKED_CLIENTS: usize = 512;

#[derive(Default)]
struct ClientAuthRecord {
    failures: u32,
    locked_until: Option<Instant>,
    last_seen: Option<Instant>,
}

/// 按客户端 IP 跟踪 PIN 校验失败次数与锁定状态。
#[derive(Default)]
struct PinRateLimiter {
    entries: Mutex<HashMap<String, ClientAuthRecord>>,
}

impl PinRateLimiter {
    fn check_locked(&self, client_key: &str, now: Instant) -> Option<u64> {
        let mut map = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(rec) = map.get_mut(client_key) {
            rec.last_seen = Some(now);
            if let Some(until) = rec.locked_until {
                if until > now {
                    let secs = until.saturating_duration_since(now).as_secs().max(1);
                    return Some(secs);
                }
                rec.locked_until = None;
                rec.failures = 0;
            }
        }
        None
    }

    fn record_failure(&self, client_key: &str, now: Instant) {
        let mut map = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        if map.len() >= MAX_TRACKED_CLIENTS && !map.contains_key(client_key) {
            map.retain(|_, rec| {
                rec.locked_until.is_some_and(|until| until > now)
                    || rec
                        .last_seen
                        .is_some_and(|seen| now.saturating_duration_since(seen) < PIN_LOCK_DURATION)
            });
            if map.len() >= MAX_TRACKED_CLIENTS {
                if let Some(oldest) = map
                    .iter()
                    .min_by_key(|(_, rec)| rec.last_seen.unwrap_or(now))
                    .map(|(k, _)| k.clone())
                {
                    map.remove(&oldest);
                }
            }
        }
        let rec = map.entry(client_key.to_string()).or_default();
        rec.last_seen = Some(now);
        if rec.locked_until.is_some_and(|until| until <= now) {
            rec.locked_until = None;
            rec.failures = 0;
        }
        rec.failures = rec.failures.saturating_add(1);
        if rec.failures >= MAX_PIN_FAILURES {
            rec.locked_until = Some(now + PIN_LOCK_DURATION);
        }
    }

    fn record_success(&self, client_key: &str) {
        let mut map = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        map.remove(client_key);
    }
}

#[derive(Clone)]
struct ServerState {
    hub: Arc<RemoteHub>,
    limiter: Arc<PinRateLimiter>,
}

/// 启动 HTTP 服务
///
/// 返回实际监听的端口。**调用方负责把 `hub.set_running(true)`**——
/// 这里只管起服务，不改进程外的可观测状态。
///
/// # ★★ 优雅关闭（这是"关掉后能再开"的关键）
///
/// 以前这里直接 `axum::serve(listener, app).await`，
/// **没有停止途径** —— 于是 `remote_stop` 只能翻个标志位，
/// 监听套接字一直绑着，用户「关闭 → 再开启」必然撞
/// `os error 10048`（地址被自己占用），只能重启应用。
///
/// 现在用 `axum::serve(...).with_graceful_shutdown(...)` 订阅
/// `hub` 的关闭信号，收到后 axum 会**停止接受新连接并 drop listener**，
/// 端口随即释放。
///
/// ⚠️ `with_graceful_shutdown` 会等**已建立的连接**结束才返回。
///    手机端如果保持着长连接（遥控页面会轮询），可能拖一会儿。
///    所以调用方（`request_shutdown`）是**轮询端口是否可绑**，
///    而不是死等这个 future —— 只要 listener 释放了就算成功。
pub async fn serve(hub: Arc<RemoteHub>, port: u16) -> Result<(), String> {
    let addr = super::bind_addr(port);
    let listener = tokio::net::TcpListener::bind(addr)
        .await
        .map_err(|e| format!("无法监听 {addr}：{e}"))?;
    serve_with_listener(hub, listener, port).await
}

pub async fn serve_with_listener(
    hub: Arc<RemoteHub>,
    listener: tokio::net::TcpListener,
    port: u16,
) -> Result<(), String> {
    let shutdown_rx = hub.resubscribe_shutdown();
    let app = build_router(hub.clone());
    let addr = listener
        .local_addr()
        .unwrap_or_else(|_| super::bind_addr(port));

    log::info!("遥控服务已启动: http://{addr}/");

    // 伴随 HTTP 服务启动局域网 UDP 发现应答（随同一 shutdown 信号退出，绑定失败不影响主服务）
    let disc_hub = hub.clone();
    let disc_rx = shutdown_rx.clone();
    let disc_task = tokio::spawn(async move {
        super::discovery::serve_responder(disc_hub, disc_rx).await;
    });

    let serve_res = axum::serve(
        listener,
        app.into_make_service_with_connect_info::<SocketAddr>(),
    )
    .with_graceful_shutdown(wait_for_shutdown(shutdown_rx))
    .await
    .map_err(|e| format!("遥控服务异常退出: {e}"));

    disc_task.abort();
    serve_res?;

    log::info!("遥控服务已停止，端口 {port} 已释放");
    Ok(())
}

/// 等 `hub` 发出关闭信号
///
/// `watch::Receiver::changed()` 在**值变化**时返回。
/// 已启动的服务拿到的是 `resubscribe_shutdown()` 给的新接收端
/// （信号被复位为 `false`），所以第一次 `changed()` 就是真正的关闭请求。
///
/// ⚠️ 若 sender 被 drop（理论上进程退出时），`changed()` 返回 `Err`，
///    这里也当作"该退出了"处理 —— 不能让服务变成收不到信号的孤儿。
async fn wait_for_shutdown(mut rx: tokio::sync::watch::Receiver<bool>) {
    loop {
        if *rx.borrow() {
            return;
        }
        if rx.changed().await.is_err() {
            return;
        }
    }
}

/// 组装路由（抽出来是为了能在测试里直接打请求）
fn build_router(hub: Arc<RemoteHub>) -> Router {
    let state = ServerState {
        hub: hub.clone(),
        limiter: Arc::new(PinRateLimiter::default()),
    };
    let guard_hub = hub;

    Router::new()
        .route("/", get(page))
        .route("/api/info", get(get_info))
        .route("/api/peers", get(get_peers))
        .route("/api/state", get(get_state))
        .route("/api/cmd", post(post_cmd))
        .route("/api/search", get(get_search).post(post_search))
        .route("/api/home", get(get_home).post(post_home))
        .route("/api/import_source", post(post_import_source))
        .route("/api/import_status", get(get_import_status))
        .route("/api/pin", post(check_pin))
        /*
         * ★★ 必须先过「是否已关闭」这道闸
         *
         * 实测踩到的**安全问题**：用户点「关闭遥控」后，
         * 监听套接字并没有释放（axum 的 serve 没有停止句柄，
         * 这是刻意的取舍，见 lib.rs 的说明），而路由**完全不检查**
         * `is_running` —— 于是「关掉」之后端口照样能访问，
         * 任何拿到配对码的人仍能控制播放。
         *
         * 用户以为关了、实际还开着，这比不能关更糟。
         *
         * `from_fn_with_state` 会在所有路由**之前**执行，
         * 关掉后一律 503。
         */
        .layer(axum::middleware::from_fn_with_state(
            guard_hub,
            require_running,
        ))
        .with_state(state)
}

#[derive(Clone, Debug)]
struct ClientIp(String);

/// 中间件：遥控已关闭时拒绝一切请求，并从 `ConnectInfo<SocketAddr>` 注入客户端 IP 键。
async fn require_running(
    State(hub): State<Arc<RemoteHub>>,
    mut req: axum::extract::Request,
    next: axum::middleware::Next,
) -> axum::response::Response {
    if !hub.is_running() {
        if req.uri().path().starts_with("/api/") {
            return api_err(
                StatusCode::SERVICE_UNAVAILABLE,
                "遥控已关闭（请在客户端重新开启）",
            )
            .into_response();
        }
        return (
            StatusCode::SERVICE_UNAVAILABLE,
            "遥控已关闭（请在客户端重新开启）",
        )
            .into_response();
    }
    let client_key = req
        .extensions()
        .get::<ConnectInfo<SocketAddr>>()
        .map(|ci| ci.0.ip().to_string())
        .unwrap_or_else(|| "oneshot-local".to_string());
    req.extensions_mut().insert(ClientIp(client_key));
    next.run(req).await
}

type ApiError = (StatusCode, Json<serde_json::Value>);

fn api_err(status: StatusCode, msg: &str) -> ApiError {
    (status, Json(serde_json::json!({ "ok": false, "error": msg })))
}

fn api_rate_limited(retry_after_secs: u64) -> ApiError {
    (
        StatusCode::TOO_MANY_REQUESTS,
        Json(serde_json::json!({
            "ok": false,
            "error": format!("配对码错误次数过多，请 {retry_after_secs} 秒后重试"),
            "retry_after_secs": retry_after_secs,
        })),
    )
}

/// 从 `X-Sourin-Pin` 请求头、URL 查询参数 `?pin=...` 或 POST body 中按序提取配对码。
fn extract_pin(headers: &HeaderMap, raw_query: Option<&str>, body_pin: Option<&str>) -> Option<String> {
    if let Some(h) = headers
        .get(PIN_HEADER)
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return Some(h.to_string());
    }
    if let Some(q) = raw_query {
        for pair in q.split('&') {
            if let Some((k, v)) = pair.split_once('=') {
                if k == "pin" {
                    let trimmed = v.trim();
                    if !trimmed.is_empty() {
                        return Some(trimmed.to_string());
                    }
                }
            }
        }
    }
    body_pin
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

/// 统一配对码鉴权与防爆破限流入口：
/// - 若该客户端 IP 正处于锁定期，直接返回 429（即使携带正确 PIN 也拒绝）
/// - 若校验通过，清零失败计数
/// - 若缺失或错误，累计失败次数（连续 5 次触发 5 分钟锁定）并返回 401
fn verify_pin_or_err(
    state: &ServerState,
    client_key: &str,
    headers: &HeaderMap,
    raw_query: Option<&str>,
    body_pin: Option<&str>,
) -> Result<(), ApiError> {
    let now = Instant::now();
    if let Some(retry_after) = state.limiter.check_locked(client_key, now) {
        return Err(api_rate_limited(retry_after));
    }
    let candidate = extract_pin(headers, raw_query, body_pin);
    if candidate
        .as_deref()
        .is_some_and(|pin| state.hub.check_pin(pin))
    {
        state.limiter.record_success(client_key);
        Ok(())
    } else {
        state.limiter.record_failure(client_key, now);
        // 不区分「码错」与「没带码」—— 少给爆破者一点信息
        Err(api_err(StatusCode::UNAUTHORIZED, "配对码不正确"))
    }
}

async fn page() -> impl IntoResponse {
    Html(PAGE)
}

async fn get_info(State(state): State<ServerState>) -> Json<serde_json::Value> {
    let info = state.hub.device_info();
    let ip = super::lan_ip().to_string();
    let port = state.hub.port();
    Json(serde_json::json!({
        "device_id": info.device_id,
        "device_name": info.device_name,
        "device_type": info.device_type,
        "lan_ip": ip,
        "port": port,
    }))
}

async fn get_peers(
    State(state): State<ServerState>,
    Extension(ClientIp(client_key)): Extension<ClientIp>,
    headers: HeaderMap,
    RawQuery(query): RawQuery,
) -> Result<Json<serde_json::Value>, ApiError> {
    verify_pin_or_err(&state, &client_key, &headers, query.as_deref(), None)?;
    let peers = super::discovery::discover_lan_peers_for_hub(&state.hub, 600).await;
    Ok(Json(serde_json::json!({
        "ok": true,
        "peers": peers,
    })))
}

async fn get_state(
    State(state): State<ServerState>,
    Extension(ClientIp(client_key)): Extension<ClientIp>,
    headers: HeaderMap,
    RawQuery(query): RawQuery,
) -> Result<Json<serde_json::Value>, ApiError> {
    verify_pin_or_err(&state, &client_key, &headers, query.as_deref(), None)?;
    let st = state.hub.state();
    let info = state.hub.device_info();
    let mut val = serde_json::to_value(&st).unwrap_or_else(|_| serde_json::json!({}));
    if let Some(obj) = val.as_object_mut() {
        obj.insert("device_id".into(), serde_json::json!(info.device_id));
        obj.insert("device_name".into(), serde_json::json!(info.device_name));
        obj.insert("device_type".into(), serde_json::json!(info.device_type));
        obj.insert("lan_ip".into(), serde_json::json!(super::lan_ip().to_string()));
        obj.insert("port".into(), serde_json::json!(state.hub.port()));
    }
    Ok(Json(val))
}

#[derive(Deserialize)]
struct CmdBody {
    #[serde(default)]
    pin: String,
    #[serde(flatten)]
    command: RemoteCommand,
}

/// 下发命令 —— **必须带正确配对码**
async fn post_cmd(
    State(state): State<ServerState>,
    Extension(ClientIp(client_key)): Extension<ClientIp>,
    headers: HeaderMap,
    RawQuery(query): RawQuery,
    Json(body): Json<CmdBody>,
) -> Result<Json<serde_json::Value>, ApiError> {
    verify_pin_or_err(
        &state,
        &client_key,
        &headers,
        query.as_deref(),
        Some(&body.pin),
    )?;
    state.hub.push_command(body.command);
    Ok(Json(serde_json::json!({ "ok": true })))
}

#[derive(Deserialize)]
struct PinBody {
    #[serde(default)]
    pin: String,
}

/// 校验配对码（手机端首次进入时调，成功后就把它存本地）
async fn check_pin(
    State(state): State<ServerState>,
    Extension(ClientIp(client_key)): Extension<ClientIp>,
    headers: HeaderMap,
    RawQuery(query): RawQuery,
    Json(body): Json<PinBody>,
) -> Result<Json<serde_json::Value>, ApiError> {
    verify_pin_or_err(
        &state,
        &client_key,
        &headers,
        query.as_deref(),
        Some(&body.pin),
    )?;
    Ok(Json(serde_json::json!({ "ok": true })))
}

async fn get_search(
    State(state): State<ServerState>,
    Extension(ClientIp(client_key)): Extension<ClientIp>,
    headers: HeaderMap,
    RawQuery(query): RawQuery,
) -> Result<Json<Option<SearchPayload>>, ApiError> {
    verify_pin_or_err(&state, &client_key, &headers, query.as_deref(), None)?;
    Ok(Json(state.hub.search()))
}

#[derive(Deserialize)]
struct SearchBody {
    #[serde(default)]
    pin: String,
    keyword: String,
}

/// 搜索：把关键词交给前端执行（前端有完整的搜索能力），
/// 手机端稍后再 `GET /api/search` 取结果。
async fn post_search(
    State(state): State<ServerState>,
    Extension(ClientIp(client_key)): Extension<ClientIp>,
    headers: HeaderMap,
    RawQuery(query): RawQuery,
    Json(body): Json<SearchBody>,
) -> Result<Json<serde_json::Value>, ApiError> {
    verify_pin_or_err(
        &state,
        &client_key,
        &headers,
        query.as_deref(),
        Some(&body.pin),
    )?;
    let kw = body.keyword.trim().to_string();
    if kw.is_empty() {
        return Err(api_err(StatusCode::BAD_REQUEST, "请输入搜索关键词"));
    }
    // 清掉上一次结果，避免手机端把旧结果当新的
    state.hub.set_search(SearchPayload {
        keyword: kw.clone(),
        items: Vec::new(),
        done: false,
        error: None,
    });
    // 走命令通道交给前端执行（它才有 Provider 与缓存）
    state.hub.push_command(RemoteCommand::QuerySearch {
        keyword: kw,
    });
    Ok(Json(serde_json::json!({ "ok": true })))
}

async fn get_home(
    State(state): State<ServerState>,
    Extension(ClientIp(client_key)): Extension<ClientIp>,
    headers: HeaderMap,
    RawQuery(query): RawQuery,
) -> Result<Json<Option<HomePayload>>, ApiError> {
    verify_pin_or_err(&state, &client_key, &headers, query.as_deref(), None)?;
    Ok(Json(state.hub.home()))
}

#[derive(Deserialize)]
struct HomeBody {
    #[serde(default)]
    pin: String,
}

/// 请求前端刷新首页（手机端「发现」页进入时调）
async fn post_home(
    State(state): State<ServerState>,
    Extension(ClientIp(client_key)): Extension<ClientIp>,
    headers: HeaderMap,
    RawQuery(query): RawQuery,
    Json(body): Json<HomeBody>,
) -> Result<Json<serde_json::Value>, ApiError> {
    verify_pin_or_err(
        &state,
        &client_key,
        &headers,
        query.as_deref(),
        Some(&body.pin),
    )?;
    state.hub.set_home(HomePayload {
        sections: Vec::new(),
        done: false,
        error: None,
    });
    state.hub.push_command(RemoteCommand::QueryHome);
    Ok(Json(serde_json::json!({ "ok": true })))
}

async fn get_import_status(
    State(state): State<ServerState>,
    Extension(ClientIp(client_key)): Extension<ClientIp>,
    headers: HeaderMap,
    RawQuery(query): RawQuery,
) -> Result<Json<ImportStatusPayload>, ApiError> {
    verify_pin_or_err(&state, &client_key, &headers, query.as_deref(), None)?;
    Ok(Json(state.hub.import_status()))
}

#[derive(Deserialize)]
struct ImportSourceBody {
    #[serde(default)]
    pin: String,
    #[serde(default)]
    kind: String,
    #[serde(default)]
    url: String,
    #[serde(default)]
    name: String,
}

fn is_valid_http_url(url: &str) -> bool {
    let lower = url.to_ascii_lowercase();
    (lower.starts_with("http://") && url.len() > "http://".len())
        || (lower.starts_with("https://") && url.len() > "https://".len())
}

/// 手机推送聚合源或直播源链接给 TV 端导入（需校验配对码）
async fn post_import_source(
    State(state): State<ServerState>,
    Extension(ClientIp(client_key)): Extension<ClientIp>,
    headers: HeaderMap,
    RawQuery(query): RawQuery,
    Json(body): Json<ImportSourceBody>,
) -> Result<Json<serde_json::Value>, ApiError> {
    verify_pin_or_err(
        &state,
        &client_key,
        &headers,
        query.as_deref(),
        Some(&body.pin),
    )?;

    let url = body.url.trim().to_string();
    if url.is_empty() || !is_valid_http_url(&url) {
        return Err(api_err(
            StatusCode::BAD_REQUEST,
            "请输入有效的 http:// 或 https:// 链接",
        ));
    }

    let kind = body.kind.trim().to_ascii_lowercase();
    let name = body.name.trim().to_string();
    let cmd = match kind.as_str() {
        "tvbox" => RemoteCommand::ImportTvbox {
            url: url.clone(),
            name: name.clone(),
        },
        "live" => RemoteCommand::ImportLive {
            url: url.clone(),
            name: name.clone(),
        },
        _ => {
            return Err(api_err(
                StatusCode::BAD_REQUEST,
                "源类型仅支持 tvbox 或 live",
            ));
        }
    };

    let status = ImportStatusPayload {
        status: ImportStatusState::Queued,
        kind: Some(kind),
        url: Some(url),
        name: if name.is_empty() { None } else { Some(name) },
        message: Some("已推送至电视端，正在等待导入".into()),
    };
    state.hub.set_import_status(status.clone());
    state.hub.push_command(cmd);

    Ok(Json(serde_json::json!({
        "ok": true,
        "import_status": status,
    })))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::to_bytes;
    use axum::body::Body;
    use axum::http::Request;
    use std::net::{IpAddr, Ipv4Addr};
    use tower::ServiceExt;

    /// 打一个请求，返回状态码
    async fn hit(app: Router, path: &str) -> StatusCode {
        let res = app
            .oneshot(
                Request::builder()
                    .uri(path)
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        res.status()
    }

    async fn get_with_pin(
        app: Router,
        path: &str,
        pin: Option<&str>,
        peer_ip: Option<Ipv4Addr>,
    ) -> (StatusCode, serde_json::Value) {
        let mut builder = Request::builder().uri(path);
        if let Some(p) = pin {
            builder = builder.header(PIN_HEADER, p);
        }
        let mut req = builder.body(Body::empty()).unwrap();
        if let Some(ip) = peer_ip {
            req.extensions_mut()
                .insert(ConnectInfo(SocketAddr::new(IpAddr::V4(ip), 45000)));
        }
        let res = app.oneshot(req).await.unwrap();
        let status = res.status();
        let bytes = to_bytes(res.into_body(), 1024 * 1024).await.unwrap();
        let val: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        (status, val)
    }

    async fn post_json(
        app: Router,
        path: &str,
        body: serde_json::Value,
    ) -> (StatusCode, serde_json::Value) {
        post_json_from(app, path, body, None, None).await
    }

    async fn post_json_from(
        app: Router,
        path: &str,
        body: serde_json::Value,
        pin_header: Option<&str>,
        peer_ip: Option<Ipv4Addr>,
    ) -> (StatusCode, serde_json::Value) {
        let mut builder = Request::builder()
            .method("POST")
            .uri(path)
            .header("content-type", "application/json");
        if let Some(p) = pin_header {
            builder = builder.header(PIN_HEADER, p);
        }
        let mut req = builder.body(Body::from(body.to_string())).unwrap();
        if let Some(ip) = peer_ip {
            req.extensions_mut()
                .insert(ConnectInfo(SocketAddr::new(IpAddr::V4(ip), 45001)));
        }
        let res = app.oneshot(req).await.unwrap();
        let status = res.status();
        let bytes = to_bytes(res.into_body(), 1024 * 1024).await.unwrap();
        let val: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        (status, val)
    }

    /// ★★ 「关闭遥控」后**必须真的访问不了**（实测踩到的安全问题）
    ///
    /// 背景：axum 的 `serve` 没有停止句柄，关闭时只是把状态置为未运行，
    /// **监听套接字仍在**（端口要等进程退出才释放，这是刻意的取舍）。
    ///
    /// 而路由原先**完全不检查** `is_running` —— 于是用户点了「关闭遥控」，
    /// 端口照样能访问，任何拿到配对码的人仍能控制播放。
    /// 用户以为关了、实际还开着，**这比不能关更糟**。
    ///
    /// 这条测试锁死：关闭后所有端点一律 503。
    #[tokio::test]
    async fn stopped_hub_rejects_everything() {
        let hub = Arc::new(RemoteHub::new());
        let app = build_router(hub.clone());

        // 1) 开启状态：首页正常（200）
        hub.set_running(true);
        assert_eq!(
            hit(app.clone(), "/").await,
            StatusCode::OK,
            "开启时首页应可访问"
        );

        // 2) 关闭后：**所有**端点都必须拒绝
        hub.set_running(false);
        for path in [
            "/",
            "/api/info",
            "/api/peers",
            "/api/state",
            "/api/search",
            "/api/home",
            "/api/import_status",
        ] {
            assert_eq!(
                hit(app.clone(), path).await,
                StatusCode::SERVICE_UNAVAILABLE,
                "关闭遥控后 {path} 必须拒绝访问（否则「关了还开着」）"
            );
        }
    }

    #[tokio::test]
    async fn api_errors_return_structured_json_and_search_home_enqueue() {
        let hub = Arc::new(RemoteHub::new());
        let pin = hub.pin();
        let app = build_router(hub.clone());

        // 关闭时 /api/state 返回 JSON 503
        hub.set_running(false);
        let res = app
            .clone()
            .oneshot(Request::builder().uri("/api/state").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::SERVICE_UNAVAILABLE);
        let bytes = to_bytes(res.into_body(), 64 * 1024).await.unwrap();
        let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(v["ok"], false);
        assert!(v["error"].as_str().unwrap_or("").contains("已关闭"));

        hub.set_running(true);

        // 错误 PIN 返回 401 JSON
        let wrong_pin = if pin == "000000" { "999999" } else { "000000" };
        let (st, v) = post_json(app.clone(), "/api/pin", serde_json::json!({ "pin": wrong_pin })).await;
        assert_eq!(st, StatusCode::UNAUTHORIZED);
        assert_eq!(v["ok"], false);

        // 正确 PIN 返回 200
        let (st, v) = post_json(app.clone(), "/api/pin", serde_json::json!({ "pin": pin })).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["ok"], true);

        // 空搜索词返回 400 JSON
        let (st, v) = post_json(
            app.clone(),
            "/api/search",
            serde_json::json!({ "pin": pin, "keyword": "   " }),
        )
        .await;
        assert_eq!(st, StatusCode::BAD_REQUEST);
        assert_eq!(v["ok"], false);

        // 正常搜索重置 payload(done=false) 并入队 QuerySearch
        let (st, v) = post_json(
            app.clone(),
            "/api/search",
            serde_json::json!({ "pin": pin, "keyword": " 庆余年 " }),
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["ok"], true);
        let payload = hub.search().expect("search payload should be initialized");
        assert_eq!(payload.keyword, "庆余年");
        assert!(!payload.done);
        assert!(payload.items.is_empty());

        // 正常首页刷新重置 payload(done=false) 并入队 QueryHome
        let (st, v) = post_json(
            app.clone(),
            "/api/home",
            serde_json::json!({ "pin": pin }),
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["ok"], true);
        let home = hub.home().expect("home payload should be initialized");
        assert!(!home.done);

        let cmds = hub.take_commands();
        assert!(cmds.contains(&RemoteCommand::QuerySearch { keyword: "庆余年".into() }));
        assert!(cmds.contains(&RemoteCommand::QueryHome));
    }

    #[tokio::test]
    async fn import_source_auth_validation_enqueue_and_stopped_reject() {
        let hub = Arc::new(RemoteHub::new());
        let pin = hub.pin();
        let app = build_router(hub.clone());

        // 1) 关停时 POST /api/import_source 与 GET /api/import_status 均返回 503
        hub.set_running(false);
        let (st, v) = post_json(
            app.clone(),
            "/api/import_source",
            serde_json::json!({
                "pin": pin,
                "kind": "tvbox",
                "url": "https://example.com/tvbox.json"
            }),
        )
        .await;
        assert_eq!(st, StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(v["ok"], false);
        assert_eq!(
            hit(app.clone(), "/api/import_status").await,
            StatusCode::SERVICE_UNAVAILABLE
        );

        hub.set_running(true);

        // 2) 无 PIN / 错误 PIN 均返回 401 且不入队
        let (st, v) = post_json(
            app.clone(),
            "/api/import_source",
            serde_json::json!({
                "kind": "tvbox",
                "url": "https://example.com/tvbox.json"
            }),
        )
        .await;
        assert_eq!(st, StatusCode::UNAUTHORIZED);
        assert_eq!(v["ok"], false);

        let wrong_pin = if pin == "000000" { "999999" } else { "000000" };
        let (st, v) = post_json(
            app.clone(),
            "/api/import_source",
            serde_json::json!({
                "pin": wrong_pin,
                "kind": "tvbox",
                "url": "https://example.com/tvbox.json"
            }),
        )
        .await;
        assert_eq!(st, StatusCode::UNAUTHORIZED);
        assert_eq!(v["ok"], false);
        assert!(hub.take_commands().is_empty());

        // 3) 非法链接返回 400
        let (st, v) = post_json(
            app.clone(),
            "/api/import_source",
            serde_json::json!({
                "pin": pin,
                "kind": "tvbox",
                "url": "ftp://example.com/tvbox.json"
            }),
        )
        .await;
        assert_eq!(st, StatusCode::BAD_REQUEST);
        assert_eq!(v["ok"], false);
        assert!(hub.take_commands().is_empty());

        // 4) 非法类型返回 400
        let (st, v) = post_json(
            app.clone(),
            "/api/import_source",
            serde_json::json!({
                "pin": pin,
                "kind": "unknown_kind",
                "url": "https://example.com/tvbox.json"
            }),
        )
        .await;
        assert_eq!(st, StatusCode::BAD_REQUEST);
        assert_eq!(v["ok"], false);
        assert!(hub.take_commands().is_empty());

        // 5) 合法 tvbox 与 live 导入成功入队并更新 import_status
        let (st, v) = post_json(
            app.clone(),
            "/api/import_source",
            serde_json::json!({
                "pin": pin,
                "kind": "tvbox",
                "url": " https://example.com/tvbox.json ",
                "name": " 家庭点播 "
            }),
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["ok"], true);
        assert_eq!(v["import_status"]["status"], "queued");
        assert_eq!(v["import_status"]["kind"], "tvbox");

        let (st, v) = post_json(
            app.clone(),
            "/api/import_source",
            serde_json::json!({
                "pin": pin,
                "kind": "live",
                "url": "http://example.com/iptv.m3u"
            }),
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["ok"], true);
        assert_eq!(v["import_status"]["status"], "queued");
        assert_eq!(v["import_status"]["kind"], "live");

        // 通过 GET /api/import_status（携带配对凭据）可读到最近一次导入状态
        let (status, st_json) = get_with_pin(app.clone(), "/api/import_status", Some(&pin), None).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(st_json["status"], "queued");
        assert_eq!(st_json["kind"], "live");
        assert_eq!(st_json["url"], "http://example.com/iptv.m3u");

        // 通过 /api/cmd 也能派发 push_search（受 PIN 保护）
        let (st, v) = post_json(
            app.clone(),
            "/api/cmd",
            serde_json::json!({
                "pin": pin,
                "kind": "push_search",
                "keyword": "流浪地球"
            }),
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["ok"], true);

        let cmds = hub.take_commands();
        assert_eq!(
            cmds,
            vec![
                RemoteCommand::ImportTvbox {
                    url: "https://example.com/tvbox.json".into(),
                    name: "家庭点播".into(),
                },
                RemoteCommand::ImportLive {
                    url: "http://example.com/iptv.m3u".into(),
                    name: String::new(),
                },
                RemoteCommand::PushSearch {
                    keyword: "流浪地球".into(),
                },
            ]
        );
    }

    #[tokio::test]
    async fn api_info_and_state_expose_device_identity_without_pin() {
        let hub = Arc::new(RemoteHub::new());
        let pin = hub.pin();
        hub.set_fixed_pin(Some("135790".into()));
        hub.set_device_info(Some("卧室盒子".into()), Some("tv".into()));
        hub.set_port(8644);
        hub.set_running(true);
        let app = build_router(hub.clone());

        // 1) GET /api/info 返回公开设备信息且绝不含 PIN（无需认证）
        let res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/info")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::OK);
        let bytes = to_bytes(res.into_body(), 64 * 1024).await.unwrap();
        let raw_info = String::from_utf8(bytes.to_vec()).unwrap();
        assert!(!raw_info.contains(&pin), "/api/info 绝不能包含随机 PIN");
        assert!(!raw_info.contains("135790"), "/api/info 绝不能包含固定 PIN");
        let info: serde_json::Value = serde_json::from_str(&raw_info).unwrap();
        assert_eq!(info["device_id"], hub.device_id());
        assert_eq!(info["device_name"], "卧室盒子");
        assert_eq!(info["device_type"], "tv");
        assert_eq!(info["port"], 8644);
        assert!(info["lan_ip"].as_str().map(|s| !s.is_empty()).unwrap_or(false));
        assert!(info.get("pin").is_none());

        // 2) GET /api/state 携带有效 PIN 后返回设备身份字段与监听端口且绝不含 PIN
        let res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/state")
                    .header(PIN_HEADER, "135790")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::OK);
        let bytes = to_bytes(res.into_body(), 64 * 1024).await.unwrap();
        let raw_state = String::from_utf8(bytes.to_vec()).unwrap();
        assert!(!raw_state.contains(&pin), "/api/state 绝不能包含随机 PIN");
        assert!(!raw_state.contains("135790"), "/api/state 绝不能包含固定 PIN");
        let st: serde_json::Value = serde_json::from_str(&raw_state).unwrap();
        assert_eq!(st["device_id"], hub.device_id());
        assert_eq!(st["device_name"], "卧室盒子");
        assert_eq!(st["device_type"], "tv");
        assert_eq!(st["port"], 8644);
        assert!(st.get("pin").is_none());
    }

    #[tokio::test]
    async fn protected_read_endpoints_require_pin_and_accept_header_or_query() {
        let hub = Arc::new(RemoteHub::new());
        hub.set_fixed_pin(Some("246810".into()));
        hub.set_running(true);
        let app = build_router(hub.clone());

        // 未携带 PIN 时全部受保护读端点返回 401 JSON
        for (idx, path) in [
            "/api/state",
            "/api/peers",
            "/api/search",
            "/api/home",
            "/api/import_status",
        ]
        .iter()
        .enumerate()
        {
            let ip = Ipv4Addr::new(192, 168, 10, (idx + 1) as u8);
            let (st, v) = get_with_pin(app.clone(), path, None, Some(ip)).await;
            assert_eq!(st, StatusCode::UNAUTHORIZED, "{path} 必须要求 PIN");
            assert_eq!(v["ok"], false);
        }

        // 携带 X-Sourin-Pin 头可访问受保护读端点与 POST（body 可省 pin）
        let ok_ip = Ipv4Addr::new(192, 168, 10, 50);
        let (st, _) = get_with_pin(app.clone(), "/api/state", Some("246810"), Some(ok_ip)).await;
        assert_eq!(st, StatusCode::OK);
        let (st, _) = get_with_pin(app.clone(), "/api/search", Some("246810"), Some(ok_ip)).await;
        assert_eq!(st, StatusCode::OK);
        let (st, _) = get_with_pin(app.clone(), "/api/home", Some("246810"), Some(ok_ip)).await;
        assert_eq!(st, StatusCode::OK);
        let (st, _) =
            get_with_pin(app.clone(), "/api/import_status", Some("246810"), Some(ok_ip)).await;
        assert_eq!(st, StatusCode::OK);
        let (st, v) = post_json_from(
            app.clone(),
            "/api/cmd",
            serde_json::json!({ "kind": "toggle_play" }),
            Some("246810"),
            Some(ok_ip),
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["ok"], true);

        // 也支持 query ?pin=...
        let (st, _) =
            get_with_pin(app.clone(), "/api/state?pin=246810", None, Some(ok_ip)).await;
        assert_eq!(st, StatusCode::OK);
    }

    #[tokio::test]
    async fn pin_rate_limiter_locks_client_ip_after_five_failures_and_isolates_other_ips() {
        let hub = Arc::new(RemoteHub::new());
        hub.set_fixed_pin(Some("654321".into()));
        hub.set_running(true);
        let app = build_router(hub.clone());

        let attacker_ip = Ipv4Addr::new(10, 0, 0, 2);
        let other_ip = Ipv4Addr::new(10, 0, 0, 3);

        // 连续 5 次错误 PIN 均返回 401，并在第 5 次后锁定该 IP
        for attempt in 1..=MAX_PIN_FAILURES {
            let (st, v) = post_json_from(
                app.clone(),
                "/api/pin",
                serde_json::json!({ "pin": "111111" }),
                None,
                Some(attacker_ip),
            )
            .await;
            assert_eq!(
                st,
                StatusCode::UNAUTHORIZED,
                "第 {attempt} 次错误应返回 401"
            );
            assert_eq!(v["ok"], false);
        }

        // 第 6 次即便提交正确 PIN，仍因该 IP 处于 5 分钟锁定期而返回 429
        let (st, v) = post_json_from(
            app.clone(),
            "/api/pin",
            serde_json::json!({ "pin": "654321" }),
            None,
            Some(attacker_ip),
        )
        .await;
        assert_eq!(st, StatusCode::TOO_MANY_REQUESTS);
        assert_eq!(v["ok"], false);
        assert!(v["retry_after_secs"].as_u64().unwrap_or(0) > 0);

        // 同一锁定 IP 访问受保护 GET 也返回 429
        let (st, _) =
            get_with_pin(app.clone(), "/api/state", Some("654321"), Some(attacker_ip)).await;
        assert_eq!(st, StatusCode::TOO_MANY_REQUESTS);

        // 其他客户端 IP 不受影响，且成功校验后清零失败计数
        for _ in 0..3 {
            let (st, _) = post_json_from(
                app.clone(),
                "/api/pin",
                serde_json::json!({ "pin": "111111" }),
                None,
                Some(other_ip),
            )
            .await;
            assert_eq!(st, StatusCode::UNAUTHORIZED);
        }
        let (st, v) = post_json_from(
            app.clone(),
            "/api/pin",
            serde_json::json!({ "pin": "654321" }),
            None,
            Some(other_ip),
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["ok"], true);

        // 成功清零后再次容忍 3 次错误不触发锁定
        for _ in 0..3 {
            let (st, _) = post_json_from(
                app.clone(),
                "/api/pin",
                serde_json::json!({ "pin": "111111" }),
                None,
                Some(other_ip),
            )
            .await;
            assert_eq!(st, StatusCode::UNAUTHORIZED);
        }
    }

    #[test]
    fn page_html_contains_device_scoped_pin_and_peer_switcher_and_tv_actions() {
        // 按设备隔离 PIN（优先 sourin_remote_pin:<deviceId>，兼容旧键迁移）
        assert!(
            PAGE.contains("sourin_remote_pin:${deviceInfo.device_id}"),
            "page.html 必须按 deviceId 隔离 localStorage PIN 键"
        );
        assert!(
            PAGE.contains("const LEGACY_PIN_KEY = 'sourin_remote_pin'"),
            "page.html 应保留旧键兼容迁移逻辑"
        );
        // 设备身份展示与 /api/peers 切换弹窗
        assert!(PAGE.contains("/api/info"));
        assert!(PAGE.contains("/api/peers"));
        assert!(PAGE.contains("btnSwitchDevice"));
        assert!(PAGE.contains("peersModal"));
        assert!(PAGE.contains("X-Sourin-Pin"));
        // M3.1 推送源与投送到电视搜索入口
        assert!(PAGE.contains("/api/import_source"));
        assert!(PAGE.contains("/api/import_status"));
        assert!(PAGE.contains("push_search"));
        assert!(PAGE.contains("btnPushTvSearch"));
    }
}

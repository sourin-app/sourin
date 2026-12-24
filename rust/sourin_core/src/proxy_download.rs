//! Local streaming bridge for Flutter downloads using the shared proxy policy.
use crate::proxy::ProxyStore;
use axum::{
    body::Body,
    extract::{Path, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::get,
    Router,
};
use ring::rand::{SecureRandom, SystemRandom};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    fmt::Write as _,
    sync::{Arc, Mutex, Weak},
    time::{Duration, Instant},
};

fn generate_download_ticket() -> Result<String, String> {
    let mut bytes = [0u8; 16];
    SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| "无法生成下载票据".to_string())?;
    let mut token = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        let _ = write!(&mut token, "{b:02x}");
    }
    Ok(token)
}

struct Ticket {
    url: reqwest::Url,
    headers: HeaderMap,
    created: Instant,
}
pub struct DownloadBridge {
    port: u16,
    tickets: Mutex<HashMap<String, Ticket>>,
    store: Weak<ProxyStore>,
}

pub async fn register(store: Arc<ProxyStore>, args: Value) -> Result<Value, String> {
    // Validate before allocating a local endpoint; no request falls back to direct.
    store.download_client().map_err(|e| {
        crate::applog::write_file_log("UPDATE", "注册下载请求失败：全局代理配置不可用");
        e.message
    })?;
    let url = reqwest::Url::parse(args["url"].as_str().ok_or("缺少下载地址")?)
        .map_err(|_| "下载地址无效")?;
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err("下载地址仅支持 HTTP/HTTPS".into());
    }
    let mut headers = HeaderMap::new();
    if let Some(values) = args["headers"].as_object() {
        for (name, value) in values {
            let name = reqwest::header::HeaderName::from_bytes(name.as_bytes())
                .map_err(|_| "请求头无效")?;
            let value = reqwest::header::HeaderValue::from_str(value.as_str().ok_or("请求头无效")?)
                .map_err(|_| "请求头无效")?;
            headers.insert(name, value);
        }
    }
    let bridge = store
        .download_bridge
        .get_or_try_init(|| async {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                .await
                .map_err(|_| "无法建立本机下载连接")?;
            let bridge = Arc::new(DownloadBridge {
                port: listener
                    .local_addr()
                    .map_err(|_| "本机下载连接无效")?
                    .port(),
                tickets: Mutex::new(HashMap::new()),
                store: Arc::downgrade(&store),
            });
            let app = Router::new()
                .route("/download/{token}", get(fetch))
                .with_state(bridge.clone());
            let weak = Arc::downgrade(&store);
            tokio::spawn(async move {
                let _ = axum::serve(listener, app)
                    .with_graceful_shutdown(async move {
                        loop {
                            tokio::time::sleep(Duration::from_secs(30)).await;
                            if weak.upgrade().is_none() {
                                break;
                            }
                        }
                    })
                    .await;
            });
            Ok::<_, String>(bridge)
        })
        .await?;
    let token = generate_download_ticket()?;
    let mut tickets = bridge.tickets.lock().map_err(|_| "下载队列忙")?;
    tickets.retain(|_, ticket| ticket.created.elapsed() < Duration::from_secs(30));
    if tickets.len() >= 32 {
        return Err("下载请求过多，请稍后重试".into());
    }
    tickets.insert(
        token.clone(),
        Ticket {
            url,
            headers,
            created: Instant::now(),
        },
    );
    Ok(json!({"url":format!("http://127.0.0.1:{}/download/{token}",bridge.port)}))
}

async fn fetch(State(bridge): State<Arc<DownloadBridge>>, Path(token): Path<String>) -> Response {
    let ticket = bridge
        .tickets
        .lock()
        .ok()
        .and_then(|mut t| t.remove(&token));
    let Some(ticket) = ticket.filter(|t| t.created.elapsed() < Duration::from_secs(30)) else {
        return (StatusCode::NOT_FOUND, "下载请求已过期").into_response();
    };
    let Some(store) = bridge.store.upgrade() else {
        return (StatusCode::SERVICE_UNAVAILABLE, "应用正在退出").into_response();
    };
    let client = match store.download_client() {
        Ok(c) => c,
        Err(_) => {
            crate::applog::write_file_log("UPDATE", "建立连接失败：全局代理配置不可用");
            return (StatusCode::BAD_GATEWAY, "全局代理不可用").into_response();
        }
    };
    let upstream = match tokio::time::timeout(
        Duration::from_secs(20),
        client
            .get(ticket.url)
            .headers(ticket.headers)
            .header(reqwest::header::ACCEPT_ENCODING, "identity")
            .send(),
    )
    .await
    {
        Ok(Ok(r)) => r,
        Err(_) => {
            crate::applog::write_file_log("UPDATE", "等待上游响应超时");
            return (StatusCode::GATEWAY_TIMEOUT, "更新服务响应超时").into_response();
        }
        Ok(Err(error)) => {
            // 只记录类别，原始错误可能带有代理地址或带签名的下载链接。
            let (status, reason) = if error.is_timeout() {
                (StatusCode::GATEWAY_TIMEOUT, "上游连接超时")
            } else if error.is_connect() {
                (StatusCode::BAD_GATEWAY, "上游连接失败")
            } else if error.is_redirect() {
                (StatusCode::BAD_GATEWAY, "上游重定向失败")
            } else {
                (StatusCode::BAD_GATEWAY, "上游请求失败")
            };
            crate::applog::write_file_log("UPDATE", reason);
            return (status, reason).into_response();
        }
    };
    if upstream.status() != StatusCode::OK {
        crate::applog::write_file_log(
            "UPDATE",
            &format!("上游响应 HTTP {}", upstream.status().as_u16()),
        );
    }
    let mut response = Response::builder().status(upstream.status());
    for key in [
        "content-type",
        "content-length",
        "content-encoding",
        "content-range",
        "accept-ranges",
    ] {
        if let Some(value) = upstream.headers().get(key) {
            response = response.header(key, value);
        }
    }
    response
        .body(Body::from_stream(upstream.bytes_stream()))
        .unwrap()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::proxy::{ProxyConfig, ProxyMode, GLOBAL_PROXY};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    #[tokio::test]
    async fn update_bridge_preserves_upstream_status_and_keeps_media_headers_separate() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let app = Router::new().route(
            "/latest",
            get(|headers: HeaderMap| async move {
                match headers.get("user-agent") {
                    Some(value) if value == "Sourin-App/1.4" => StatusCode::TOO_MANY_REQUESTS,
                    Some(_) => StatusCode::BAD_REQUEST,
                    None => StatusCode::FORBIDDEN,
                }
            }),
        );
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let store = Arc::new(ProxyStore::new());
        let url = format!("http://{addr}/latest");
        let endpoint = register(store.clone(), json!({"url": url})).await.unwrap();
        let media = store.stream_client().unwrap();
        let response = media.get(endpoint["url"].as_str().unwrap()).send().await.unwrap();
        assert_eq!(response.status(), StatusCode::TOO_MANY_REQUESTS);
        assert_eq!(media.get(url).send().await.unwrap().status(), StatusCode::FORBIDDEN);
        server.abort();
    }

    #[tokio::test]
    async fn downloads_use_global_proxy_with_single_use_tickets_and_no_direct_fallback() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let store = Arc::new(ProxyStore::new());
        store
            .set(
                GLOBAL_PROXY,
                ProxyConfig {
                    mode: ProxyMode::Custom,
                    url: Some(format!("http://{}", listener.local_addr().unwrap())),
                    bypass: vec!["*".into()],
                    ..Default::default()
                },
            )
            .unwrap();
        let serve = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut bytes = vec![0; 2048];
            let n = socket.read(&mut bytes).await.unwrap();
            let request = String::from_utf8_lossy(&bytes[..n]);
            assert!(request.starts_with("GET http://updates.invalid/package.zip "));
            assert!(request.lines().any(|line| line.eq_ignore_ascii_case("user-agent: Sourin-App/1.4")));
            socket
                .write_all(
                    b"HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\npayload",
                )
                .await
                .unwrap();
        });
        let endpoint = register(
            store.clone(),
            json!({"url":"http://updates.invalid/package.zip"}),
        )
        .await
        .unwrap();
        let client = reqwest::Client::builder().no_proxy().build().unwrap();
        let url = endpoint["url"].as_str().unwrap();
        assert_eq!(
            client.get(url).send().await.unwrap().bytes().await.unwrap(),
            "payload"
        );
        assert_eq!(client.get(url).send().await.unwrap().status(), 404);
        serve.await.unwrap();
        store
            .set(
                GLOBAL_PROXY,
                ProxyConfig {
                    mode: ProxyMode::Custom,
                    url: Some("http://127.0.0.1:1".into()),
                    ..Default::default()
                },
            )
            .unwrap();
        let endpoint = register(
            store.clone(),
            json!({"url":"http://updates.invalid/package.zip"}),
        )
        .await
        .unwrap();
        assert_eq!(
            client
                .get(endpoint["url"].as_str().unwrap())
                .send()
                .await
                .unwrap()
                .status(),
            502
        );
    }

    #[test]
    fn download_tickets_use_128bit_hex_random_values() {
        let mut seen = std::collections::HashSet::new();
        for _ in 0..32 {
            let ticket = generate_download_ticket().expect("generate ticket");
            assert_eq!(ticket.len(), 32, "票据长度应至少 128-bit (32 hex)");
            assert!(
                ticket
                    .bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)),
                "票据必须为小写十六进制: {ticket}"
            );
            assert!(seen.insert(ticket), "连续生成的随机票据不应碰撞");
        }
    }
}

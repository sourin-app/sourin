use axum::{
    extract::{Request, State},
    http::StatusCode,
    response::{IntoResponse, Response},
    routing::get,
    Json, Router,
};
use sourin_core::{
    provider::MediaProvider,
    providers::http::{HttpProvider, HttpProviderSpec},
};
use std::sync::{Arc, Mutex};

#[derive(Clone)]
struct Fixture {
    required: bool,
    received: Arc<Mutex<Vec<(String, Option<String>)>>>,
}

async fn reply(State(fixture): State<Fixture>, request: Request) -> Response {
    let path = request.uri().path().to_owned();
    let header = request
        .headers()
        .get("x-owned-config")
        .map(|value| value.to_str().unwrap().to_owned());
    fixture
        .received
        .lock()
        .unwrap()
        .push((path.clone(), header.clone()));
    let expected = if path.starts_with("/b/") {
        "edited"
    } else {
        "initial"
    };
    if fixture.required && header.as_deref() != Some(expected) {
        return (StatusCode::UNAUTHORIZED, "header required").into_response();
    }
    if path.ends_with("/manifest") {
        Json(serde_json::json!({
            "id": "header-fixture", "name": "HTTP header fixture", "apiVersion": 1,
            "capabilities": {"vod": true}
        }))
        .into_response()
    } else {
        Json(serde_json::json!([])).into_response()
    }
}

async fn fixture(required: bool) -> (String, Fixture, tokio::task::JoinHandle<()>) {
    let state = Fixture {
        required,
        received: Arc::new(Mutex::new(Vec::new())),
    };
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let app = Router::new().fallback(get(reply)).with_state(state.clone());
    let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (base, state, task)
}

fn spec(base: String, value: Option<&str>) -> HttpProviderSpec {
    HttpProviderSpec {
        base,
        headers: value
            .map(|value| [("X-Owned-Config".into(), value.into())].into())
            .unwrap_or_default(),
    }
}

#[tokio::test]
async fn configured_headers_reach_handshake_home_and_health() {
    let (base, state, task) = fixture(true).await;
    let result = HttpProvider::connect(spec(format!("{base}/a"), Some("initial"))).await;
    let provider = match result {
        Ok(provider) => provider,
        Err(error) => {
            task.abort();
            panic!(
                "configured header must authorize the handshake: {}",
                error.message
            );
        }
    };
    assert!(provider.home().await.unwrap().is_empty());
    assert!(provider.health_check().await);
    task.abort();
    assert_eq!(
        *state.received.lock().unwrap(),
        vec![
            ("/a/manifest".into(), Some("initial".into())),
            ("/a/home".into(), Some("initial".into())),
            ("/a/manifest".into(), Some("initial".into())),
        ]
    );
}

#[tokio::test]
async fn reconnect_uses_the_new_address_and_header() {
    let (base, state, task) = fixture(true).await;
    let first = HttpProvider::connect(spec(format!("{base}/a"), Some("initial"))).await;
    let second = HttpProvider::connect(spec(format!("{base}/b"), Some("edited"))).await;
    task.abort();
    assert!(first.is_ok(), "first handshake must use initial header");
    assert!(
        second.is_ok(),
        "replacement handshake must use edited header"
    );
    assert_eq!(
        *state.received.lock().unwrap(),
        vec![
            ("/a/manifest".into(), Some("initial".into())),
            ("/b/manifest".into(), Some("edited".into())),
        ]
    );
}

#[tokio::test]
async fn public_provider_does_not_require_custom_headers() {
    let (base, state, task) = fixture(false).await;
    let result = HttpProvider::connect(spec(format!("{base}/a"), None)).await;
    task.abort();
    assert!(result.is_ok());
    assert_eq!(
        *state.received.lock().unwrap(),
        vec![("/a/manifest".into(), None)]
    );
}

#[tokio::test]
async fn missing_required_header_keeps_the_server_rejection() {
    let (base, state, task) = fixture(true).await;
    let result = HttpProvider::connect(spec(format!("{base}/a"), None)).await;
    task.abort();
    match result {
        Ok(_) => panic!("protected service must reject the unauthenticated handshake"),
        Err(error) => assert!(error.message.contains("401"), "{}", error.message),
    }
    assert_eq!(
        *state.received.lock().unwrap(),
        vec![("/a/manifest".into(), None)]
    );
}

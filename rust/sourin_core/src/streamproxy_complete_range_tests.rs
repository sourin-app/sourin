use super::*;
use axum::{routing::get, Router};

#[test]
fn only_explicit_complete_bounded_ranges_are_eligible() {
    for (range, length, expected) in [
        ("bytes 0-64/65", Some("65"), Some(65)),
        ("bytes 0-64/*", Some("65"), None),
        ("bytes 0-15/65", Some("16"), None),
        ("bytes 8-64/65", Some("57"), None),
        ("bytes 0-64/65", Some("64"), None),
        ("bytes 0-64/65", None, None),
        ("bytes 0-524288/524289", Some("524289"), None),
        ("bytes 0-18446744073709551615/1", Some("1"), None),
        ("bytes 0-0/0", Some("0"), None),
    ] {
        let mut headers = reqwest::header::HeaderMap::new();
        headers.insert(header::CONTENT_RANGE, range.parse().unwrap());
        if let Some(length) = length {
            headers.insert(header::CONTENT_LENGTH, length.parse().unwrap());
        }
        assert_eq!(
            playlist_sniff::complete_range_length(&headers),
            expected,
            "{range}"
        );
    }
}

#[tokio::test]
async fn opaque_complete_range_rewrites_but_partial_and_binary_bytes_survive() {
    let playlist = "#EXTM3U\n#EXTINF:3,\nclip.ts\n#EXT-X-ENDLIST\n";
    for (name, body, range, encoded, rewrite) in [
        (
            "full",
            playlist,
            format!("bytes 0-{}/{}", playlist.len() - 1, playlist.len()),
            false,
            true,
        ),
        (
            "unknown",
            playlist,
            format!("bytes 0-{}/*", playlist.len() - 1),
            false,
            false,
        ),
        (
            "partial",
            playlist,
            format!("bytes 0-{}/999", playlist.len() - 1),
            false,
            false,
        ),
        (
            "binary",
            "#EXTM3UX\0binary",
            "bytes 0-14/15".into(),
            false,
            false,
        ),
        (
            "encoded",
            playlist,
            format!("bytes 0-{}/{}", playlist.len() - 1, playlist.len()),
            true,
            false,
        ),
    ] {
        let body = if encoded {
            use std::io::Write;
            let mut gzip =
                flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
            gzip.write_all(body.as_bytes()).unwrap();
            gzip.finish().unwrap()
        } else {
            body.as_bytes().to_vec()
        };
        let range = if encoded {
            format!("bytes 0-{}/{}", body.len() - 1, body.len())
        } else {
            range
        };
        let response_range = range.clone();
        let response_body = body.clone();
        let router = Router::new().route(
            "/opaque",
            get(move || {
                let range = response_range.clone();
                let body = response_body.clone();
                async move {
                    let mut response = Response::builder()
                        .status(StatusCode::PARTIAL_CONTENT)
                        .header(header::CONTENT_TYPE, "application/octet-stream")
                        .header(header::CONTENT_LENGTH, body.len())
                        .header(header::CONTENT_RANGE, range);
                    if encoded {
                        response = response.header(header::CONTENT_ENCODING, "gzip");
                    }
                    response.body(Body::from(body)).unwrap()
                }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let upstream = format!("http://{}/opaque", listener.local_addr().unwrap());
        let server = tokio::spawn(async move {
            axum::serve(listener, router).await.unwrap();
        });
        let proxy = Arc::new(StreamProxy::with_proxy_store(Arc::new(
            crate::proxy::ProxyStore::new(),
        )));
        proxy.ensure_started().await.unwrap();
        let local = proxy.register(&upstream, vec![]);
        let response = reqwest::Client::builder()
            .no_proxy()
            .no_gzip()
            .no_deflate()
            .build()
            .unwrap()
            .get(&local)
            .header(header::RANGE, "bytes=0-")
            .send()
            .await
            .unwrap();
        let status = response.status();
        let headers = response.headers().clone();
        let received = response.bytes().await.unwrap();
        server.abort();
        if rewrite {
            let received = std::str::from_utf8(&received).unwrap();
            assert_eq!(status, StatusCode::OK, "{name}");
            assert!(headers.get(header::CONTENT_RANGE).is_none());
            assert!(
                received.contains(&format!("http://127.0.0.1:{}/p/", proxy.port())),
                "{received}"
            );
        } else {
            assert_eq!(status, StatusCode::PARTIAL_CONTENT, "{name}");
            assert_eq!(headers[header::CONTENT_RANGE], range, "{name}");
            assert_eq!(received.as_ref(), body.as_slice(), "{name}");
        }
    }
}

#[tokio::test]
async fn truncated_complete_range_is_not_published_as_a_playlist() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let upstream = format!("http://{}/opaque", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = [0; 4096];
        socket.read(&mut request).await.unwrap();
        socket.write_all(b"HTTP/1.1 206 Partial Content\r\nContent-Type: application/octet-stream\r\nContent-Length: 100\r\nContent-Range: bytes 0-99/100\r\nConnection: close\r\n\r\n#EXTM3U\n#EXTINF:3,\n").await.unwrap();
    });
    let proxy = Arc::new(StreamProxy::with_proxy_store(Arc::new(
        crate::proxy::ProxyStore::new(),
    )));
    proxy.ensure_started().await.unwrap();
    let local = proxy.register(&upstream, vec![]);
    let response = reqwest::Client::builder()
        .no_proxy()
        .build()
        .unwrap()
        .get(local)
        .header(header::RANGE, "bytes=0-")
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), StatusCode::BAD_GATEWAY);
    server.await.unwrap();
}

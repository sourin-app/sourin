//! Experimental second Range for the first open-ended WebDAV MKV request.
use super::{header, playback_disk_cache, send_headers, Body, ChannelStream, HeaderMap, IntoResponse, Response, StatusCode};
use bytes::Bytes;
use std::{collections::VecDeque, io, time::Duration};
use tokio::sync::mpsc;

const SPLIT: u64 = 6 * 1024 * 1024;
const MIN_LENGTH: u64 = 20 * 1024 * 1024;
const MAX_AHEAD: usize = 8 * 1024 * 1024;
const SECOND_HEADER_TIMEOUT: Duration = Duration::from_millis(1500);

pub(super) struct Secondary {
    response: reqwest::Response,
    total: u64,
}

fn length(headers: &HeaderMap) -> Option<u64> {
    headers.get(header::CONTENT_LENGTH)?.to_str().ok()?.parse().ok()
}

fn range(headers: &HeaderMap) -> Option<(u64, u64, u64)> {
    playback_disk_cache::strict_content_range(headers.get(header::CONTENT_RANGE)?.to_str().ok()?)
}

fn identity_encoding(headers: &HeaderMap) -> bool {
    headers.get(header::CONTENT_ENCODING).is_none_or(|encoding| {
        encoding.as_bytes().eq_ignore_ascii_case(b"identity")
    })
}

pub(super) async fn prepare(
    client: &reqwest::Client,
    session: &playback_disk_cache::CacheSession,
    url: &str,
    headers: &[(String, String)],
    primary: &reqwest::Response,
) -> Result<Option<Secondary>, Response> {
    let primary_headers = primary.headers();
    let Some((0, end, total)) = range(primary_headers) else { return Ok(None) };
    let Some(tag) = playback_disk_cache::strong_etag(primary_headers) else { return Ok(None) };
    if total < MIN_LENGTH || end != total - 1 || length(primary_headers) != Some(total)
        || primary.status() != StatusCode::PARTIAL_CONTENT || !identity_encoding(primary_headers)
        || tag[1..tag.len() - 1].bytes().any(|byte| !(0x21..=0x7e).contains(&byte) || byte == b'"')
        || headers.iter().any(|(name, _)| matches!(name.to_ascii_lowercase().as_str(),
            "range" | "if-range" | "if-match" | "if-none-match" | "if-modified-since" | "if-unmodified-since"))
        || !session.claim_webdav_startup(url, primary)
    {
        return Ok(None);
    }

    // Use the registered URL so reqwest applies the same credential and redirect policy.
    let mut request = client.get(url);
    for (name, value) in headers {
        if !name.eq_ignore_ascii_case("accept-encoding") {
            request = request.header(name.as_str(), value.as_str());
        }
    }
    let request = request.header(header::ACCEPT_ENCODING, "identity")
        .header(header::RANGE, format!("bytes={SPLIT}-"))
        .header(header::IF_RANGE, &tag);
    let Ok(response) = send_headers(request, SECOND_HEADER_TIMEOUT).await else { return Ok(None) };
    if response.status() == StatusCode::TOO_MANY_REQUESTS {
        let mut limited = (StatusCode::TOO_MANY_REQUESTS, "媒体服务限流，请稍后重试").into_response();
        if let Some(value) = response.headers().get(header::RETRY_AFTER) {
            limited.headers_mut().insert(header::RETRY_AFTER, value.clone());
        }
        return Err(limited);
    }
    let secondary_headers = response.headers();
    if response.status() != StatusCode::PARTIAL_CONTENT || primary.url() != response.url()
        || range(secondary_headers) != Some((SPLIT, end, total))
        || length(secondary_headers) != Some(total - SPLIT) || !identity_encoding(secondary_headers)
        || playback_disk_cache::strong_etag(secondary_headers).as_deref() != Some(tag.as_str())
    {
        return Ok(None);
    }
    Ok(Some(Secondary { response, total }))
}

pub(super) fn join(primary: reqwest::Response, secondary: Secondary) -> Body {
    let (tx, rx) = mpsc::channel(2);
    tokio::spawn(async move {
        if relay(primary, secondary, &tx).await.is_err() {
            let _ = tx.send(Err(io::Error::other("读取 WebDAV 媒体范围失败"))).await;
        }
    });
    Body::from_stream(ChannelStream { rx })
}

async fn relay(
    mut primary: reqwest::Response,
    secondary: Secondary,
    tx: &mpsc::Sender<Result<Bytes, io::Error>>,
) -> Result<(), ()> {
    let (mut tail, total) = (secondary.response, secondary.total);
    let mut received = 0;
    let mut ahead = VecDeque::new();
    let mut ahead_bytes = 0;
    let mut tail_ready = true;
    while received < SPLIT {
        tokio::select! {
            _ = tx.closed() => return Ok(()),
            chunk = tail.chunk(), if tail_ready && ahead_bytes < MAX_AHEAD => {
                match chunk {
                    Ok(Some(bytes)) => {
                        ahead_bytes += bytes.len();
                        ahead.push_back(bytes);
                    }
                    // Keep the original connection if the tail fails before the handoff.
                    Ok(None) => tail_ready = false,
                    Err(_) => {
                        drop(ahead);
                        drop(tail);
                        return relay_remaining(primary, total - received, tx).await;
                    }
                }
            }
            chunk = primary.chunk() => {
                let bytes = chunk.map_err(|_| ())?.ok_or(())?;
                let take = bytes.len().min((SPLIT - received) as usize);
                if received + take as u64 == SPLIT && ahead.is_empty() {
                    received += bytes.len() as u64;
                    if received > total { return Err(()); }
                    if tx.send(Ok(bytes)).await.is_err() { return Ok(()); }
                    drop(tail);
                    return relay_remaining(primary, total - received, tx).await;
                }
                received += take as u64;
                if tx.send(Ok(bytes.slice(..take))).await.is_err() { return Ok(()); }
            }
        }
    }
    drop(primary);
    let mut remaining = total - SPLIT;
    for bytes in ahead {
        remaining = remaining.checked_sub(bytes.len() as u64).ok_or(())?;
        if tx.send(Ok(bytes)).await.is_err() { return Ok(()); }
    }
    relay_remaining(tail, remaining, tx).await
}

async fn relay_remaining(
    mut response: reqwest::Response,
    mut remaining: u64,
    tx: &mpsc::Sender<Result<Bytes, io::Error>>,
) -> Result<(), ()> {
    while remaining > 0 {
        let chunk = tokio::select! { _ = tx.closed() => return Ok(()), chunk = response.chunk() => chunk };
        let bytes = chunk.map_err(|_| ())?.ok_or(())?;
        remaining = remaining.checked_sub(bytes.len() as u64).ok_or(())?;
        if tx.send(Ok(bytes)).await.is_err() { return Ok(()); }
    }
    Ok(())
}

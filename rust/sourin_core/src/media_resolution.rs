use crate::hls_facts::{parse_master_variants, parse_stream_inf_attr};
use crate::hls_query_policy::ScopedHlsQueryPolicy;
use crate::model::{StreamCandidate, StreamKind};
use crate::streamproxy::{parse_content_range, StreamProxy};
use reqwest::{header, StatusCode, Url};

const BUDGET: usize = 64 * 1024;
const PREFIX: usize = 16 * 1024;
const REQUEST_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(3);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ProbeOutcome {
    Resolved { height: u32, declared: bool },
    Failed,
    Unknown,
}

pub(crate) fn effective_height(width: u32, height: u32) -> u32 {
    if width >= 3840 || height >= 2160 {
        height.max(2160)
    } else if width >= 2560 || height >= 1440 {
        height.max(1440)
    } else if width >= 1920 || height >= 1080 {
        height.max(1080)
    } else if width >= 1280 || height >= 720 {
        height.max(720)
    } else {
        height
    }
}

struct Sample {
    url: Url,
    bytes: Vec<u8>,
    complete: bool,
    range_total: Option<u64>,
}

enum ReadResult {
    Ok(Sample),
    Failed,
    Ignored,
}

async fn read_range_with_client(
    client: &reqwest::Client,
    url: &Url,
    headers: &[(String, String)],
    start: u64,
    limit: usize,
    policy: Option<&ScopedHlsQueryPolicy>,
) -> ReadResult {
    let Some(end) = limit.checked_sub(1).and_then(|n| start.checked_add(n as u64)) else {
        return ReadResult::Ignored;
    };
    let mut request = client.get(url.clone());
    for (key, value) in headers {
        let Ok(name) = header::HeaderName::from_bytes(key.as_bytes()) else {
            return ReadResult::Ignored;
        };
        match name.as_str() {
            "host" | "connection" | "content-length" | "transfer-encoding" | "proxy-authorization"
            | "range" | "if-range" | "accept-encoding" => continue,
            _ => request = request.header(name, value),
        }
    }
    let mut response = match request
        .header(header::RANGE, format!("bytes={start}-{end}"))
        .header(header::ACCEPT_ENCODING, "identity")
        .timeout(REQUEST_TIMEOUT)
        .send()
        .await
    {
        Ok(resp) => resp,
        Err(err) if err.is_timeout() => return ReadResult::Ignored,
        Err(err) if err.is_connect() => return ReadResult::Failed,
        Err(_) => return ReadResult::Ignored,
    };
    let url = response.url().clone();
    let response_headers = response.headers();
    if policy.is_some_and(|p| !p.allows(&url)) {
        return ReadResult::Ignored;
    }
    let status = response.status();
    if matches!(
        status,
        StatusCode::NOT_FOUND
            | StatusCode::GONE
            | StatusCode::BAD_GATEWAY
            | StatusCode::SERVICE_UNAVAILABLE
            | StatusCode::GATEWAY_TIMEOUT
    ) {
        return ReadResult::Failed;
    }
    if status.is_client_error() || status.is_server_error() {
        return ReadResult::Ignored;
    }
    if response_headers
        .get(header::CONTENT_ENCODING)
        .is_some_and(|v| !v.as_bytes().eq_ignore_ascii_case(b"identity"))
    {
        return ReadResult::Ignored;
    }
    let mime = response_headers
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .to_ascii_lowercase();
    if mime.contains("html") || mime.contains("json") || mime.contains("xml") {
        return ReadResult::Ignored;
    }
    let length = response.content_length();
    let (range_total, expected) = match status {
        StatusCode::OK if start == 0 => (None, length),
        StatusCode::PARTIAL_CONTENT => {
            let Some(range) = response_headers
                .get(header::CONTENT_RANGE)
                .and_then(|v| v.to_str().ok())
            else {
                return ReadResult::Ignored;
            };
            let Some((first, last, total)) = parse_content_range(range) else {
                return ReadResult::Ignored;
            };
            if first != start || last > end || last >= total {
                return ReadResult::Ignored;
            }
            let count = last - first + 1;
            if length.is_some_and(|n| n != count) {
                return ReadResult::Ignored;
            }
            ((!range.trim_end().ends_with('*')).then_some(total), Some(count))
        }
        _ => return ReadResult::Ignored,
    };
    let mut bytes = Vec::new();
    while bytes.len() < limit {
        match response.chunk().await {
            Ok(Some(chunk)) => bytes.extend_from_slice(&chunk[..chunk.len().min(limit - bytes.len())]),
            Ok(None) => break,
            Err(_) => return ReadResult::Ignored,
        }
    }
    if bytes.is_empty() || expected.is_some_and(|n| bytes.len() as u64 != n.min(limit as u64)) {
        return ReadResult::Ignored;
    }
    let complete = match status {
        StatusCode::PARTIAL_CONTENT => range_total == Some(start + bytes.len() as u64),
        _ => length.map_or(bytes.len() < limit, |n| bytes.len() as u64 == n),
    };
    ReadResult::Ok(Sample { url, bytes, complete, range_total })
}

async fn read(
    proxy: &StreamProxy,
    url: &Url,
    headers: &[(String, String)],
    start: u64,
    limit: usize,
) -> ReadResult {
    if !crate::source_discovery::public_url(url) {
        return ReadResult::Ignored;
    }
    let Some(policy) = ScopedHlsQueryPolicy::new(url.as_str(), &[]) else {
        return ReadResult::Ignored;
    };
    let Ok(client) = proxy.resolution_client(&policy) else {
        return ReadResult::Failed;
    };
    read_range_with_client(&client, url, headers, start, limit, Some(&policy)).await
}

pub(crate) async fn probe(proxy: &StreamProxy, candidate: &StreamCandidate) -> Option<(u32, bool)> {
    match probe_outcome(proxy, candidate).await {
        ProbeOutcome::Resolved { height, declared } => Some((height, declared)),
        ProbeOutcome::Failed | ProbeOutcome::Unknown => None,
    }
}

pub(crate) async fn probe_outcome(proxy: &StreamProxy, candidate: &StreamCandidate) -> ProbeOutcome {
    if candidate.drm_protected
        || candidate.needs_host_resolve
        || !matches!(candidate.kind, StreamKind::Hls | StreamKind::Mp4)
    {
        return ProbeOutcome::Unknown;
    }
    let Ok(url) = Url::parse(&candidate.url) else {
        return ProbeOutcome::Unknown;
    };
    if candidate.hls_query_policy.as_ref().is_some_and(|policy| !policy.allows(&url)) {
        return ProbeOutcome::Unknown;
    }
    let mut head = match read(proxy, &url, &candidate.headers, 0, PREFIX).await {
        ReadResult::Ok(sample) => sample,
        ReadResult::Failed => return ProbeOutcome::Failed,
        ReadResult::Ignored => return ProbeOutcome::Unknown,
    };
    let remaining = BUDGET - head.bytes.len();
    let prefix = head.bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&head.bytes);
    if prefix.starts_with(b"#EXTM3U") {
        let lines = if head.complete {
            prefix
        } else {
            let Some(pos) = prefix.iter().rposition(|&b| b == b'\n') else {
                return ProbeOutcome::Unknown;
            };
            &prefix[..pos]
        };
        let Ok(text) = std::str::from_utf8(lines) else {
            return ProbeOutcome::Unknown;
        };
        if text.lines().next().map(str::trim) != Some("#EXTM3U") {
            return ProbeOutcome::Unknown;
        }
        if text.lines().any(|l| l.trim().starts_with("#EXT-X-STREAM-INF:")) {
            if !head.complete {
                return ProbeOutcome::Unknown;
            }
            return match master_height(&head.url, text) {
                Some(height) => ProbeOutcome::Resolved { height, declared: true },
                None => ProbeOutcome::Unknown,
            };
        }
        let Some((uri, is_map, range)) = media_resource(text) else {
            return ProbeOutcome::Unknown;
        };
        let child = match &candidate.hls_query_policy {
            Some(policy) => match policy.resolve(head.url.as_str(), uri, !is_map).ok().and_then(|u| Url::parse(&u).ok()) {
                Some(u) => u,
                None => return ProbeOutcome::Unknown,
            },
            None => match head.url.join(uri) {
                Ok(u) => u,
                Err(_) => return ProbeOutcome::Unknown,
            },
        };
        let headers = if child.origin() == url.origin() { candidate.headers.as_slice() } else { &[] };
        let (start, limit) = match range {
            Some(range) => {
                let Some((length, offset)) = range.split_once('@') else {
                    return ProbeOutcome::Unknown;
                };
                let (Ok(offset), Ok(length)) = (offset.parse(), length.parse::<usize>()) else {
                    return ProbeOutcome::Unknown;
                };
                (offset, length.min(remaining))
            }
            None => (0, remaining),
        };
        let sample = match read(proxy, &child, headers, start, limit).await {
            ReadResult::Ok(sample) => sample,
            ReadResult::Failed => return ProbeOutcome::Failed,
            ReadResult::Ignored => return ProbeOutcome::Unknown,
        };
        return match height(&sample.bytes) {
            Some(height) => ProbeOutcome::Resolved { height, declared: false },
            None => ProbeOutcome::Unknown,
        };
    }
    if let Some(h) = height(&head.bytes) {
        return ProbeOutcome::Resolved { height: h, declared: false };
    }
    let Some(total) = head.range_total else {
        return ProbeOutcome::Unknown;
    };
    let Some(offset) = continuation(&head.bytes) else {
        return ProbeOutcome::Unknown;
    };
    let Some(size) = total.checked_sub(offset).map(|n| n.min(remaining as u64) as usize) else {
        return ProbeOutcome::Unknown;
    };
    let extra = match read(proxy, &head.url, &candidate.headers, offset, size).await {
        ReadResult::Ok(sample) => sample,
        ReadResult::Failed => return ProbeOutcome::Failed,
        ReadResult::Ignored => return ProbeOutcome::Unknown,
    };
    if extra.range_total != Some(total) {
        return ProbeOutcome::Unknown;
    }
    let h = if offset == head.bytes.len() as u64 {
        head.bytes.extend(extra.bytes);
        mp4_height(&head.bytes)
    } else {
        mp4_height(&extra.bytes)
    };
    match h {
        Some(height) => ProbeOutcome::Resolved { height, declared: false },
        None => ProbeOutcome::Unknown,
    }
}

pub(crate) async fn probe_mp4_duration_with_client(
    client: &reqwest::Client,
    url: &Url,
    headers: &[(String, String)],
) -> Option<u64> {
    let mut head = match read_range_with_client(client, url, headers, 0, PREFIX, None).await {
        ReadResult::Ok(sample) => sample,
        ReadResult::Failed | ReadResult::Ignored => return None,
    };
    let prefix = head.bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&head.bytes);
    if prefix.starts_with(b"#EXTM3U") {
        return None;
    }
    if let Some(ms) = mp4_duration_ms(&head.bytes) {
        return Some(ms);
    }
    let remaining = BUDGET.saturating_sub(head.bytes.len());
    if remaining == 0 {
        return None;
    }
    let total = head.range_total?;
    let offset = continuation(&head.bytes)?;
    let size = total.checked_sub(offset)?.min(remaining as u64) as usize;
    let extra = match read_range_with_client(client, &head.url, headers, offset, size, None).await {
        ReadResult::Ok(sample) => sample,
        ReadResult::Failed | ReadResult::Ignored => return None,
    };
    if extra.range_total != Some(total) {
        return None;
    }
    if offset == head.bytes.len() as u64 {
        head.bytes.extend(extra.bytes);
        mp4_duration_ms(&head.bytes)
    } else {
        mp4_duration_ms(&extra.bytes)
    }
}

fn master_height(url: &Url, text: &str) -> Option<u32> {
    for attrs in text.lines().filter_map(|line| line.trim().strip_prefix("#EXT-X-STREAM-INF:")) {
        if let Some(value) = parse_stream_inf_attr(attrs, "RESOLUTION") {
            let (width, height) = value.split_once(['x', 'X'])?;
            if width.parse::<u16>().ok()? == 0 || height.parse::<u16>().ok()? == 0 { return None; }
        }
    }
    parse_master_variants(url.as_str(), text).into_iter().filter_map(|v| v.height).max()
}

fn media_resource(text: &str) -> Option<(&str, bool, Option<&str>)> {
    let mut encrypted = false;
    let mut segment = false;
    let mut range = None;
    for line in text.lines().map(str::trim) {
        if let Some(attrs) = line.strip_prefix("#EXT-X-KEY:") {
            encrypted = parse_stream_inf_attr(attrs, "METHOD") != Some("NONE");
        } else if let Some(attrs) = line.strip_prefix("#EXT-X-MAP:") {
            if !encrypted {
                let uri = parse_stream_inf_attr(attrs, "URI").filter(|s| !s.is_empty())?;
                return Some((uri, true, parse_stream_inf_attr(attrs, "BYTERANGE")));
            }
        } else if let Some(value) = line.strip_prefix("#EXT-X-BYTERANGE:") {
            range = Some(value);
        } else if line.starts_with("#EXTINF:") {
            segment = true;
        } else if line == "#EXT-X-GAP" {
            segment = false;
        } else if !line.is_empty() && !line.starts_with('#') {
            if segment && !encrypted { return Some((line, false, range)); }
            segment = false;
            range = None;
        }
    }
    None
}

fn height(bytes: &[u8]) -> Option<u32> {
    mp4_height(bytes).or_else(|| crate::ts_resolution::height(bytes))
}

// A large moov may contain megabytes of sample tables after the track header.
// Expose only the received prefix of each box, keeping its declared extent for seeks.
fn boxes(mut input: &[u8]) -> impl Iterator<Item = (&[u8; 4], u64, &[u8])> {
    std::iter::from_fn(move || {
        let kind = input.get(4..8)?.try_into().ok()?;
        let (size, header) = match u32::from_be_bytes(input[..4].try_into().ok()?) {
            0 => (input.len() as u64, 8),
            1 => (u64::from_be_bytes(input.get(8..16)?.try_into().ok()?), 16),
            n => (n as u64, 8),
        };
        let end = size.min(input.len() as u64) as usize;
        let body = input.get(header..end)?;
        input = &input[end..];
        Some((kind, size, body))
    })
}

fn child<'a>(bytes: &'a [u8], name: &[u8; 4]) -> Option<&'a [u8]> {
    boxes(bytes).find(|(kind, _, _)| *kind == name).map(|(_, _, body)| body)
}

fn mp4_dimensions(bytes: &[u8]) -> Option<(u32, u32)> {
    let movie = child(bytes, b"moov")?;
    boxes(movie).filter(|(kind, _, _)| *kind == b"trak").find_map(|(_, _, track)| {
        let handler = child(child(track, b"mdia")?, b"hdlr")?;
        if handler.get(8..12)? != b"vide" { return None; }
        let header = child(track, b"tkhd")?;
        let offset = match header.first()? { 0 => 76, 1 => 88, _ => return None };
        let dimensions = header.get(offset..offset + 8)?;
        let width = u16::from_be_bytes([dimensions[0], dimensions[1]]) as u32;
        let height = u16::from_be_bytes([dimensions[4], dimensions[5]]) as u32;
        (width != 0 && height != 0).then_some((width, height))
    })
}

fn mp4_height(bytes: &[u8]) -> Option<u32> {
    mp4_dimensions(bytes).map(|(w, h)| effective_height(w, h))
}

pub(crate) fn mp4_duration_ms(bytes: &[u8]) -> Option<u64> {
    let movie = child(bytes, b"moov")?;
    let header = child(movie, b"mvhd")?;
    let (timescale, duration): (u32, u64) = match *header.first()? {
        0 => {
            let timescale = u32::from_be_bytes(header.get(12..16)?.try_into().ok()?);
            let duration = u32::from_be_bytes(header.get(16..20)?.try_into().ok()?);
            if duration == u32::MAX {
                return None;
            }
            (timescale, duration as u64)
        }
        1 => {
            let timescale = u32::from_be_bytes(header.get(20..24)?.try_into().ok()?);
            let duration = u64::from_be_bytes(header.get(24..32)?.try_into().ok()?);
            if duration == u64::MAX {
                return None;
            }
            (timescale, duration)
        }
        _ => return None,
    };
    if timescale == 0 || duration == 0 {
        return None;
    }
    let scale = timescale as u128;
    let ms = ((duration as u128).saturating_mul(1000) + scale / 2) / scale;
    if ms == 0 || ms > u64::MAX as u128 {
        return None;
    }
    Some(ms as u64)
}

fn continuation(bytes: &[u8]) -> Option<u64> {
    let mut offset = 0u64;
    for (kind, size, _) in boxes(bytes) {
        offset = offset.checked_add(size)?;
        match kind {
            b"moov" => return (offset > bytes.len() as u64).then_some(bytes.len() as u64),
            b"mdat" | b"free" | b"skip" if offset >= bytes.len() as u64 => return Some(offset),
            b"ftyp" | b"wide" | b"mdat" | b"free" | b"skip" => (),
            _ => return None,
        }
    }
    None
}

#[cfg(test)]
mod tests;

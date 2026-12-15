use crate::hls_facts::{parse_master_variants, parse_stream_inf_attr};
use crate::hls_query_policy::ScopedHlsQueryPolicy;
use crate::model::{StreamCandidate, StreamKind};
use crate::streamproxy::{parse_content_range, StreamProxy};
use reqwest::{header, StatusCode, Url};

const BUDGET: usize = 64 * 1024;
const PREFIX: usize = 16 * 1024;

struct Sample {
    url: Url,
    bytes: Vec<u8>,
    complete: bool,
    range_total: Option<u64>,
}

async fn read(
    proxy: &StreamProxy,
    url: &Url,
    headers: &[(String, String)],
    start: u64,
    limit: usize,
) -> Option<Sample> {
    if !crate::source_discovery::public_url(url) {
        return None;
    }
    let policy = ScopedHlsQueryPolicy::new(url.as_str(), &[])?;
    let client = proxy.resolution_client(&policy).ok()?;
    let end = start.checked_add(limit.checked_sub(1)? as u64)?;
    let mut request = client.get(url.clone());
    for (key, value) in headers {
        let name = header::HeaderName::from_bytes(key.as_bytes()).ok()?;
        match name.as_str() {
            "host" | "connection" | "content-length" | "transfer-encoding" | "proxy-authorization"
            | "range" | "if-range" | "accept-encoding" => continue,
            _ => request = request.header(name, value),
        }
    }
    let mut response = request
        .header(header::RANGE, format!("bytes={start}-{end}"))
        .header(header::ACCEPT_ENCODING, "identity")
        .send().await.ok()?;
    let url = response.url().clone();
    let response_headers = response.headers();
    if !policy.allows(&url) || response_headers.get(header::CONTENT_ENCODING)
        .is_some_and(|v| !v.as_bytes().eq_ignore_ascii_case(b"identity")) {
        return None;
    }
    let mime = response_headers.get(header::CONTENT_TYPE).and_then(|v| v.to_str().ok())
        .unwrap_or("").to_ascii_lowercase();
    if mime.contains("html") || mime.contains("json") || mime.contains("xml") {
        return None;
    }
    let length = response.content_length();
    let (range_total, expected) = match response.status() {
        StatusCode::OK if start == 0 => (None, length),
        StatusCode::PARTIAL_CONTENT => {
            let range = response_headers.get(header::CONTENT_RANGE)?.to_str().ok()?;
            let (first, last, total) = parse_content_range(range)?;
            if first != start || last > end || last >= total {
                return None;
            }
            let count = last - first + 1;
            if length.is_some_and(|n| n != count) { return None; }
            ((!range.trim_end().ends_with('*')).then_some(total), Some(count))
        }
        _ => return None,
    };
    let mut bytes = Vec::new();
    while bytes.len() < limit {
        let Some(chunk) = response.chunk().await.ok()? else { break; };
        bytes.extend_from_slice(&chunk[..chunk.len().min(limit - bytes.len())]);
    }
    if bytes.is_empty() || expected.is_some_and(|n| bytes.len() as u64 != n.min(limit as u64)) {
        return None;
    }
    let complete = match response.status() {
        StatusCode::PARTIAL_CONTENT => range_total == Some(start + bytes.len() as u64),
        _ => length.map_or(bytes.len() < limit, |n| bytes.len() as u64 == n),
    };
    Some(Sample { url, bytes, complete, range_total })
}

pub(crate) async fn probe(proxy: &StreamProxy, candidate: &StreamCandidate) -> Option<(u32, bool)> {
    if candidate.drm_protected || candidate.needs_host_resolve
        || !matches!(candidate.kind, StreamKind::Hls | StreamKind::Mp4) {
        return None;
    }
    let url = Url::parse(&candidate.url).ok()?;
    if candidate.hls_query_policy.as_ref().is_some_and(|policy| !policy.allows(&url)) {
        return None;
    }
    let mut head = read(proxy, &url, &candidate.headers, 0, PREFIX).await?;
    let remaining = BUDGET - head.bytes.len();
    let prefix = head.bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&head.bytes);
    if prefix.starts_with(b"#EXTM3U") {
        let lines = if head.complete { prefix } else { &prefix[..prefix.iter().rposition(|&b| b == b'\n')?] };
        let text = std::str::from_utf8(lines).ok()?;
        if text.lines().next()?.trim() != "#EXTM3U" { return None; }
        if text.lines().any(|l| l.trim().starts_with("#EXT-X-STREAM-INF:")) {
            if !head.complete { return None; }
            return master_height(&head.url, text).map(|h| (h, true));
        }
        let (uri, is_map, range) = media_resource(text)?;
        let child = match &candidate.hls_query_policy {
            Some(policy) => Url::parse(&policy.resolve(head.url.as_str(), uri, !is_map).ok()?).ok()?,
            None => head.url.join(uri).ok()?,
        };
        let headers = if child.origin() == url.origin() { candidate.headers.as_slice() } else { &[] };
        let (start, limit) = match range {
            Some(range) => {
                let (length, offset) = range.split_once('@')?;
                (offset.parse().ok()?, length.parse::<usize>().ok()?.min(remaining))
            }
            None => (0, remaining),
        };
        let sample = read(proxy, &child, headers, start, limit).await?;
        return height(&sample.bytes).map(|h| (h, false));
    }
    if let Some(h) = height(&head.bytes) { return Some((h, false)); }
    let total = head.range_total?;
    let offset = continuation(&head.bytes)?;
    let size = total.checked_sub(offset)?.min(remaining as u64) as usize;
    let extra = read(proxy, &head.url, &candidate.headers, offset, size).await?;
    if extra.range_total != Some(total) { return None; }
    if offset == head.bytes.len() as u64 {
        head.bytes.extend(extra.bytes);
        mp4_height(&head.bytes)
    } else {
        mp4_height(&extra.bytes)
    }.map(|h| (h, false))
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

fn mp4_height(bytes: &[u8]) -> Option<u32> {
    let movie = child(bytes, b"moov")?;
    boxes(movie).filter(|(kind, _, _)| *kind == b"trak").find_map(|(_, _, track)| {
        let handler = child(child(track, b"mdia")?, b"hdlr")?;
        if handler.get(8..12)? != b"vide" { return None; }
        let header = child(track, b"tkhd")?;
        let offset = match header.first()? { 0 => 76, 1 => 88, _ => return None };
        let dimensions = header.get(offset..offset + 8)?;
        let width = u16::from_be_bytes([dimensions[0], dimensions[1]]);
        let height = u16::from_be_bytes([dimensions[4], dimensions[5]]);
        (width != 0 && height != 0).then_some(height as u32)
    })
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

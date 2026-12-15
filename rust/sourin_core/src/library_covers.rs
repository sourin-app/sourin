//! Library covers have durable origin URLs and per-session display URLs.
use crate::{model::MediaId, provider::MediaProvider, state::AppState};
use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

/// Frontend snapshot projection. Cover conversion must retain every native
/// identity and its position, including aggregate child::native IDs and nulls.
/// The FFI commands own no separate unwrapping or provider-header policy.
#[derive(serde::Serialize)]
pub(crate) struct CoverBatch {
    items: Vec<CoverItem>,
}

#[derive(serde::Serialize)]
struct CoverItem {
    provider: String,
    id: String,
    cover: Option<String>,
}

impl CoverBatch {
    pub(crate) fn from_args(args: &serde_json::Value) -> Result<Self, String> {
        const MAX_ITEMS: usize = 4096;
        let rows = args.get("items").and_then(serde_json::Value::as_array)
            .ok_or("items 必须是数组")?;
        if rows.len() > MAX_ITEMS {
            return Err(format!("items 每批最多 {MAX_ITEMS} 项"));
        }
        let mut items = Vec::with_capacity(rows.len());
        for (index, row) in rows.iter().enumerate() {
            if !row.is_object() {
                return Err(format!("items[{index}] 必须是对象"));
            }
            let provider = row.get("provider").and_then(serde_json::Value::as_str)
                .ok_or_else(|| format!("items[{index}].provider 必须是字符串"))?;
            let id = row.get("id").and_then(serde_json::Value::as_str)
                .ok_or_else(|| format!("items[{index}].id 必须是字符串"))?;
            let cover = match row.get("cover") {
                None | Some(serde_json::Value::Null) => None,
                Some(serde_json::Value::String(cover)) => Some(cover.clone()),
                _ => return Err(format!("items[{index}].cover 必须是字符串或 null")),
            };
            items.push(CoverItem { provider: provider.into(), id: id.into(), cover });
        }
        Ok(Self { items })
    }

    pub(crate) fn into_durable(mut self, state: &AppState) -> Self {
        for item in &mut self.items {
            item.cover = durable(state, item.cover.as_deref());
        }
        self
    }

    pub(crate) async fn into_display(mut self, state: &AppState) -> Self {
        for item in &mut self.items {
            item.cover = for_display(state, &item.provider, &item.id, item.cover.as_deref()).await;
        }
        self
    }
}

type CheckKey = (String, String, String);

#[derive(Default)]
pub(crate) struct CoverRepairState {
    cursor: usize,
    checked: HashMap<CheckKey, Instant>,
}

impl CoverRepairState {
    fn remember(&mut self, key: CheckKey, ttl: Duration) {
        let now = Instant::now();
        self.checked.retain(|_, expires| *expires > now);
        if self.checked.len() >= 512 {
            if let Some(oldest) = self.checked.iter().min_by_key(|(_, expires)| **expires)
                .map(|(key, _)| key.clone()) {
                self.checked.remove(&oldest);
            }
        }
        self.checked.insert(key, now + ttl);
    }
}

#[derive(Clone)]
struct Candidate {
    provider: String,
    id: String,
    title: String,
    invalid: Vec<Option<String>>,
    variants: Vec<(String, Vec<Option<String>>)>,
}

impl Candidate {
    fn single_cover_key(&self) -> Option<CheckKey> {
        if self.invalid.is_empty() && self.variants.len() == 1 {
            Some((self.provider.clone(), self.id.clone(), self.variants[0].0.clone()))
        } else {
            None
        }
    }

    fn add_cover(&mut self, state: &AppState, cover: Option<String>) {
        let raw = durable(state, cover.as_deref());
        if (raw.is_none() || raw != cover) && !self.invalid.contains(&cover) {
            self.invalid.push(cover.clone());
        }
        if let Some(raw) = raw {
            if let Some(variant) = self.variants.iter_mut().find(|v| v.0 == raw) {
                if !variant.1.contains(&cover) { variant.1.push(cover); }
            } else {
                self.variants.push((raw, vec![cover]));
            }
        }
    }
}

/// Read intrinsic dimensions, not the URL suffix or a server's MIME claim.
/// This is a bounded header probe, not an image decoder. Unknown formats and
/// incomplete headers remain unknown and never justify replacing a cover.
fn image_dimensions(bytes: &[u8]) -> Option<(u32, u32)> {
    let le16 = |p: usize| bytes.get(p..p + 2).map(|s| u16::from_le_bytes([s[0], s[1]]) as u32);
    let be16 = |p: usize| bytes.get(p..p + 2).map(|s| u16::from_be_bytes([s[0], s[1]]) as u32);
    let le24 = |p: usize| bytes.get(p..p + 3).map(|s| s[0] as u32 | (s[1] as u32) << 8 | (s[2] as u32) << 16);
    if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        return Some((le16(6)?, le16(8)?));
    }
    if bytes.starts_with(b"\x89PNG\r\n\x1a\n") && bytes.get(12..16) == Some(b"IHDR") {
        return Some((
            u32::from_be_bytes(bytes.get(16..20)?.try_into().ok()?),
            u32::from_be_bytes(bytes.get(20..24)?.try_into().ok()?),
        ));
    }
    if bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WEBP") {
        match bytes.get(12..16)? {
            b"VP8X" => return Some((le24(24)? + 1, le24(27)? + 1)),
            b"VP8 " if bytes.get(23..26) == Some(b"\x9d\x01\x2a") => {
                return Some((le16(26)? & 0x3fff, le16(28)? & 0x3fff));
            }
            b"VP8L" if bytes.get(20) == Some(&0x2f) => {
                let packed = u32::from_le_bytes(bytes.get(21..25)?.try_into().ok()?);
                return Some(((packed & 0x3fff) + 1, ((packed >> 14) & 0x3fff) + 1));
            }
            _ => return None,
        }
    }
    if bytes.starts_with(b"\xff\xd8") {
        let mut offset = 2;
        while bytes.get(offset) == Some(&0xff) {
            while bytes.get(offset) == Some(&0xff) {
                offset += 1;
            }
            let marker = *bytes.get(offset)?;
            offset += 1;
            if matches!(marker, 0xda | 0xd9) {
                return None;
            }
            let size = be16(offset)? as usize;
            if size < 2 { return None; }
            if size >= 7 && matches!(marker, 0xc0..=0xc3 | 0xc5..=0xc7 | 0xc9..=0xcb | 0xcd..=0xcf) {
                return Some((be16(offset + 5)?, be16(offset + 3)?));
            }
            offset += size;
        }
    }
    None
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum CoverProbe {
    Dimensions(u32, u32),
    Missing,
    Broken,
    NonImage,
    Unknown,
}

impl CoverProbe {
    fn invalid(self) -> bool {
        matches!(self, Self::Missing | Self::Broken | Self::NonImage)
            || matches!(self, Self::Dimensions(w, h) if w <= 8 && h <= 8)
    }

    fn poster(self) -> bool {
        matches!(self, Self::Dimensions(w, h) if w >= 32 && h >= 32)
    }
}

// A completed HTML response is definite non-image evidence. MIME values and
// URL shapes alone are not; incomplete/oversized/unknown bodies stay uncertain.
fn complete_html_body(bytes: &[u8]) -> bool {
    let bytes = bytes.strip_prefix(&[0xef, 0xbb, 0xbf]).unwrap_or(bytes);
    let start = bytes.iter().position(|b| !b.is_ascii_whitespace()).unwrap_or(bytes.len());
    let prefix: Vec<u8> = bytes[start..].iter().take(32).map(|b| b.to_ascii_lowercase()).collect();
    [b"<html".as_slice(), b"<!doctype html".as_slice()].iter().any(|tag| {
        prefix.starts_with(tag)
            && prefix.get(tag.len()).is_some_and(|b| b.is_ascii_whitespace() || *b == b'>')
    })
}

async fn probe_cover(client: &reqwest::Client, url: &str) -> CoverProbe {
    const LIMIT: usize = 64 * 1024;
    let mut response = match client.get(url).send().await {
        Ok(resp) => resp,
        Err(err) => {
            if err.is_connect() || err.is_timeout() || err.is_request() {
                return CoverProbe::Broken;
            }
            return CoverProbe::Unknown;
        }
    };
    let code = response.status().as_u16();
    if matches!(code, 404 | 410) {
        return CoverProbe::Missing;
    }
    if code == 403 || (500..=599).contains(&code) {
        return CoverProbe::Broken;
    }
    if !response.status().is_success() {
        return CoverProbe::Unknown;
    }
    let mut bytes = Vec::new();
    let complete = loop {
        match response.chunk().await {
            Ok(Some(chunk)) => {
                bytes.extend_from_slice(&chunk[..chunk.len().min(LIMIT - bytes.len())]);
                if let Some((w, h)) = image_dimensions(&bytes) { return CoverProbe::Dimensions(w, h); }
                if bytes.len() == LIMIT { break false; }
            }
            Ok(None) => break true,
            Err(_) => break false,
        }
    };
    if complete && complete_html_body(&bytes) { CoverProbe::NonImage } else { CoverProbe::Unknown }
}

async fn existing_replacement(
    client: &reqwest::Client,
    variants: &[(String, String, Vec<Option<String>>)],
    mut invalid: Vec<Option<String>>,
    budget: std::time::Duration,
) -> Option<(Vec<Option<String>>, String)> {
    let deadline = tokio::time::Instant::now() + budget;
    let mut probes = tokio::task::JoinSet::new();
    for (raw, display, originals) in variants.iter().take(3).cloned() {
        let client = client.clone();
        probes.spawn(async move {
            let dimensions = probe_cover(&client, &display).await;
            (raw, originals, dimensions)
        });
    }
    let mut donor: Option<String> = None;
    // These are library posters, not favicons or channel logos. A missing URL
    // or intrinsically tiny image is unsuitable; outages remain uncertain.
    while !probes.is_empty() {
        let result = tokio::select! {
            // Drain ready results before enforcing the deadline. Keep completed
            // evidence even when another URL never returns.
            biased;
            result = probes.join_next() => result,
            _ = tokio::time::sleep_until(deadline) => break,
        };
        let Some(Ok((raw, originals, dimensions))) = result else {
            continue;
        };
        match dimensions {
            probe if probe.invalid() => {
                invalid.extend(originals);
            }
            probe if probe.poster() => {
                // Do not return until the other probes have supplied invalid
                // originals. Choose consistently regardless of completion order.
                if donor.as_ref().is_none_or(|current| raw.as_str() < current.as_str()) {
                    donor = Some(raw);
                }
            }
            _ => {}
        }
    }
    probes.abort_all();
    invalid.sort();
    invalid.dedup();
    if invalid.is_empty() {
        None
    } else {
        donor.map(|raw| (invalid, raw))
    }
}

/// Recognize the internal cover route, without treating every local image server
/// as our proxy. Unknown old tokens must never be saved as durable cover URLs.
fn internal_cover(url: &str) -> bool {
    let Ok(url) = reqwest::Url::parse(url) else {
        return false;
    };
    url.scheme() == "http"
        && url.host_str() == Some("127.0.0.1")
        && url.port().is_some()
        && url
            .path()
            .strip_prefix("/s/")
            .is_some_and(|token| !token.is_empty() && !token.contains('/'))
}

pub fn durable(state: &AppState, cover: Option<&str>) -> Option<String> {
    let cover = cover.map(str::trim).filter(|s| !s.is_empty())?;
    if internal_cover(cover) {
        state.stream_proxy.unproxy_cover(cover)
    } else {
        Some(cover.to_string())
    }
}

fn origin_provider<'a>(provider: &'a str, native_id: &'a str) -> &'a str {
    if provider == crate::tvbox_aggregate::AGGREGATE_ID {
        native_id
            .split_once("::")
            .map(|(id, _)| id)
            .unwrap_or(provider)
    } else {
        provider
    }
}

fn normalize_cover_url(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.starts_with("//") && trimmed.len() > 2 {
        format!("https:{trimmed}")
    } else {
        trimmed.to_string()
    }
}

fn is_douban_host(host: &str) -> bool {
    let host = host.trim_end_matches('.').to_ascii_lowercase();
    host == "doubanio.com"
        || host.ends_with(".doubanio.com")
        || host == "douban.com"
        || host.ends_with(".douban.com")
}

// Local wrappers hide the upstream host from Flutter's image header policy.
// Keep the same exact-host defaults here; explicit source headers take priority.
fn display_headers(raw: &str, mut headers: Vec<(String, String)>) -> Vec<(String, String)> {
    let is_cdn = reqwest::Url::parse(raw).ok().is_some_and(|url| {
        matches!(url.scheme(), "http" | "https") && url.host_str().is_some_and(is_douban_host)
    });
    if is_cdn {
        for (name, value) in [
            ("Referer", "https://movie.douban.com/"),
            ("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36"),
        ] {
            if !headers.iter().any(|(existing, _)| existing.eq_ignore_ascii_case(name)) {
                headers.push((name.into(), value.into()));
            }
        }
    }
    headers
}

pub async fn for_display(
    state: &AppState,
    provider: &str,
    native_id: &str,
    cover: Option<&str>,
) -> Option<String> {
    let raw = normalize_cover_url(&durable(state, cover)?);
    let origin = state.registry.get(origin_provider(provider, native_id));
    let headers = origin
        .as_ref()
        .map(|p| p.manifest().cover_headers.clone())
        .unwrap_or_default();
    display_url(&state.stream_proxy, &raw, headers).await
}

async fn display_url(
    proxy: &Arc<crate::streamproxy::StreamProxy>,
    raw: &str,
    headers: Vec<(String, String)>,
) -> Option<String> {
    let raw = normalize_cover_url(raw);
    // Every remote cover follows the global API policy, including sources with
    // no custom headers. Keep local/data images intact and never bypass a chosen
    // proxy just because the loopback service could not start.
    if !reqwest::Url::parse(&raw).ok().is_some_and(|url| matches!(url.scheme(), "http" | "https")) {
        return Some(raw);
    }
    proxy.ensure_started().await.ok()?;
    let headers = display_headers(&raw, headers);
    Some(proxy.register_cover(&raw, headers))
}

fn strip_trailing_bracket(s: &str, open: char, close: char) -> Option<&str> {
    if !s.ends_with(close) {
        return None;
    }
    let idx = s.rfind(open)?;
    let head = s[..idx].trim_end();
    (!head.is_empty()).then_some(head)
}

pub(crate) fn normalize_title_for_cover_search(title: &str) -> String {
    const SUFFIXES: &[&str] = &[
        "hd国语", "hd中字", "hd中英双字", "bd国语", "bd中字", "4k", "1080p", "720p", "hd", "bd",
        "tc", "ts", "dvd", "cam", "蓝光", "国语", "粤语", "中字", "双语", "中英双字", "未删减",
        "抢先版", "修复版", "高清", "超清", "正片",
    ];
    let mut s = title.trim().to_string();
    loop {
        let trimmed = s.trim_end();
        if let Some(head) = strip_trailing_bracket(trimmed, '(', ')')
            .or_else(|| strip_trailing_bracket(trimmed, '（', '）'))
            .or_else(|| strip_trailing_bracket(trimmed, '[', ']'))
            .or_else(|| strip_trailing_bracket(trimmed, '【', '】'))
        {
            s = head.to_string();
            continue;
        }
        let lower = trimmed.to_ascii_lowercase();
        let mut cut = false;
        for suf in SUFFIXES {
            if lower.ends_with(suf) && trimmed.len() > suf.len() {
                let split_at = trimmed.len() - suf.len();
                let prev_char = trimmed[..split_at].chars().last();
                if prev_char.is_some_and(|c| c.is_whitespace() || matches!(c, '-' | '_' | '/' | '·' | '|' | ' '))
                    || !suf.is_ascii()
                {
                    let candidate = trimmed[..split_at]
                        .trim_end_matches(|c: char| c.is_whitespace() || matches!(c, '-' | '_' | '/' | '|'));
                    if !candidate.is_empty() {
                        s = candidate.to_string();
                        cut = true;
                        break;
                    }
                }
            }
        }
        if !cut {
            break;
        }
    }
    let collapsed: String = s.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        title.trim().to_string()
    } else {
        collapsed
    }
}

fn titles_match_for_cover(query_norm: &str, candidate_title: &str) -> bool {
    let cand_norm = normalize_title_for_cover_search(candidate_title);
    if query_norm.is_empty() || cand_norm.is_empty() {
        return false;
    }
    let q = query_norm.to_ascii_lowercase();
    let c = cand_norm.to_ascii_lowercase();
    q == c
}

fn douban_search_cache() -> &'static Mutex<HashMap<String, (Instant, Option<String>)>> {
    static CACHE: OnceLock<Mutex<HashMap<String, (Instant, Option<String>)>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

async fn search_douban_cover_with_base(
    api_client: &reqwest::Client,
    base_url: &str,
    normalized_title: &str,
) -> Option<String> {
    let url = format!("{base_url}?q={}", urlencoding::encode(normalized_title));
    let resp = tokio::time::timeout(
        Duration::from_millis(1500),
        api_client
            .get(&url)
            .header(reqwest::header::REFERER, crate::csp::douban::MSG_REFERER)
            .header(reqwest::header::USER_AGENT, crate::csp::douban::MSG_UA)
            .header(reqwest::header::ACCEPT, "application/json")
            .send(),
    )
    .await
    .ok()?
    .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let body = tokio::time::timeout(Duration::from_millis(1500), resp.text())
        .await
        .ok()?
        .ok()?;
    let json: serde_json::Value = serde_json::from_str(&body).ok()?;
    let items = json
        .get("subjects")
        .and_then(|s| s.get("items"))
        .and_then(|i| i.as_array())
        .or_else(|| json.get("items").and_then(|i| i.as_array()))
        .or_else(|| json.as_array())?;
    for entry in items {
        let target = entry.get("target").unwrap_or(entry);
        let item_title = target
            .get("title")
            .and_then(|v| v.as_str())
            .or_else(|| entry.get("title").and_then(|v| v.as_str()))
            .unwrap_or("");
        if !titles_match_for_cover(normalized_title, item_title) {
            continue;
        }
        let pic = target
            .get("cover_url")
            .and_then(|v| v.as_str())
            .or_else(|| target.get("pic").and_then(|p| p.get("large")).and_then(|v| v.as_str()))
            .or_else(|| target.get("pic").and_then(|p| p.get("normal")).and_then(|v| v.as_str()))
            .or_else(|| entry.get("img").and_then(|v| v.as_str()));
        if let Some(raw_pic) = pic.map(str::trim).filter(|s| !s.is_empty()) {
            let normalized = normalize_cover_url(raw_pic);
            return Some(crate::csp::douban::normalize_douban_poster_url(&normalized));
        }
    }
    None
}

async fn search_douban_cover_cached(
    api_client: &reqwest::Client,
    normalized_title: &str,
) -> Option<String> {
    let now = Instant::now();
    if let Ok(mut guard) = douban_search_cache().lock() {
        guard.retain(|_, (exp, _)| *exp > now);
        if let Some((_, cached)) = guard.get(normalized_title) {
            return cached.clone();
        }
    }
    let found = search_douban_cover_with_base(
        api_client,
        "https://m.douban.com/rexxar/api/v2/search/weixin",
        normalized_title,
    )
    .await;
    if let Ok(mut guard) = douban_search_cache().lock() {
        if guard.len() >= 256 {
            guard.clear();
        }
        guard.insert(
            normalized_title.to_string(),
            (now + Duration::from_secs(600), found.clone()),
        );
    }
    found
}

async fn fallback_cover_by_title(
    title: &str,
    rejected_raw: Option<&str>,
    fallback_providers: &[Arc<dyn MediaProvider>],
    douban_client: Option<&reqwest::Client>,
    proxy: &Arc<crate::streamproxy::StreamProxy>,
    probe_client: &reqwest::Client,
) -> Option<String> {
    let normalized_title = normalize_title_for_cover_search(title);
    if normalized_title.is_empty() {
        return None;
    }
    for source in fallback_providers.iter().take(3) {
        let Ok(Ok(page)) = tokio::time::timeout(
            Duration::from_millis(2500),
            source.search(&normalized_title, 1),
        )
        .await
        else {
            continue;
        };
        let source_headers = source.manifest().cover_headers.clone();
        for item in page.items {
            if !titles_match_for_cover(&normalized_title, &item.title) {
                continue;
            }
            let Some(cover) = item.cover.as_deref() else {
                continue;
            };
            let fresh = if internal_cover(cover) {
                let Some(u) = proxy.unproxy_cover(cover) else {
                    continue;
                };
                normalize_cover_url(&u)
            } else {
                normalize_cover_url(cover)
            };
            if fresh.is_empty() || rejected_raw == Some(fresh.as_str()) {
                continue;
            }
            let Some(display) = display_url(proxy, &fresh, source_headers.clone()).await else {
                continue;
            };
            if probe_cover(probe_client, &display).await.poster() {
                return Some(fresh);
            }
        }
    }
    if let Some(api_client) = douban_client {
        if let Some(fresh) = search_douban_cover_cached(api_client, &normalized_title).await {
            if !fresh.is_empty() && rejected_raw != Some(fresh.as_str()) {
                if let Some(display) = display_url(proxy, &fresh, Vec::new()).await {
                    if probe_cover(probe_client, &display).await.poster() {
                        return Some(fresh);
                    }
                }
            }
        }
    }
    None
}

/// Repair metadata after the library has rendered. Only cover fields are changed;
/// playback positions, ordering timestamps, favorite and follow flags are retained.
pub async fn repair(state: &AppState) -> Result<usize, String> {
    let Ok(mut checks) = state.cover_repair.try_lock() else {
        return Ok(0);
    };
    let mut grouped: HashMap<(String, String), Candidate> = HashMap::new();
    let mut add = |provider: String, id: String, title: String, cover: Option<String>| {
        let entry = grouped
            .entry((provider.clone(), id.clone()))
            .or_insert_with(|| Candidate {
                provider,
                id,
                title: String::new(),
                invalid: vec![],
                variants: vec![],
            });
        if entry.title.trim().is_empty() && !title.trim().is_empty() {
            entry.title = title;
        }
        entry.add_cover(state, cover);
    };
    for item in state
        .db
        .list_favorites(false)?
        .into_iter()
        .chain(state.db.list_following_for_ui()?)
    {
        add(item.provider, item.native_id, item.title, item.cover);
    }
    for item in state.db.continue_watching(100)? {
        add(item.provider, item.native_id, item.title, item.cover);
    }
    for item in state.db.list_history(100)? {
        add(item.provider, item.native_id, item.title, item.cover);
    }
    // UI queries only identify the library items being repaired. They omit
    // finished/brief/older episodes and history outside the latest 100 rows,
    // all of which may hold the only working cover for an exact identity.
    for candidate in grouped.values_mut() {
        for cover in state.db.library_cover_variants(&candidate.provider, &candidate.id)? {
            candidate.add_cover(state, cover);
        }
    }
    let enabled: HashSet<_> = state
        .registry
        .enabled_manifests()
        .into_iter()
        .map(|m| m.id)
        .collect();
    let now = Instant::now();
    checks.checked.retain(|_, expires| *expires > now);
    let mut candidates: Vec<_> = grouped.into_values().filter(|c| {
        if !c.invalid.is_empty() || c.variants.len() > 1 { return true; }
        c.single_cover_key().is_some_and(|key| !checks.checked.contains_key(&key))
            && enabled.contains(&c.provider)
            && enabled.contains(origin_provider(&c.provider, &c.id))
    }).collect();
    candidates.sort_by(|a, b| (&a.provider, &a.id).cmp(&(&b.provider, &b.id)));
    let mut changed = 0;
    let mut pending = Vec::new();
    for candidate in candidates {
        if candidate.single_cover_key().is_some() {
            pending.push(candidate);
        } else if candidate.variants.len() > 1 {
            // Conflicting persisted covers can be checked even for disabled
            // sources: no source detail/list/resolve request is made here.
            pending.push(candidate);
        } else if let Some((raw, _)) = candidate.variants.first() {
            changed +=
                state
                    .db
                    .repair_library_cover(&candidate.provider, &candidate.id, &candidate.invalid, raw)?;
            // Filling a missing row from an existing URL must not hide an
            // expired singleton until the next visit/cooldown. Check it in this
            // pass too; the conditional write still protects newer metadata.
            if enabled.contains(&candidate.provider)
                && enabled.contains(origin_provider(&candidate.provider, &candidate.id)) {
                let mut check = candidate;
                check.invalid.clear();
                if check.single_cover_key().is_some_and(|key| !checks.checked.contains_key(&key)) {
                    pending.push(check);
                }
            }
        } else if enabled.contains(&candidate.provider)
            && enabled.contains(origin_provider(&candidate.provider, &candidate.id))
        {
            pending.push(candidate);
        }
    }
    // Bounded background work, with a per-group deadline. No full-library
    // refresh waits for a slow provider, and a failed fetch leaves metadata intact.
    if !pending.is_empty() {
        let start = checks.cursor % pending.len();
        let count = pending.len().min(24);
        checks.cursor = (start + count) % pending.len();
        pending.rotate_left(start);
        pending.truncate(count);
    } else {
        return Ok(changed);
    }
    let client = reqwest::Client::builder()
        .connect_timeout(std::time::Duration::from_secs(2))
        .timeout(std::time::Duration::from_secs(4))
        .user_agent("Mozilla/5.0")
        .no_proxy()
        .build().map_err(|e| e.to_string())?;
    let mut search_sources: Vec<(String, Arc<dyn MediaProvider>)> = state
        .registry
        .enabled_manifests()
        .into_iter()
        .filter(|m| m.capabilities.search && m.id != crate::tvbox_aggregate::AGGREGATE_ID)
        .filter_map(|m| state.registry.get(&m.id).map(|p| (m.id, p)))
        .collect();
    search_sources.sort_by(|a, b| a.0.cmp(&b.0));
    let douban_enabled = enabled.contains("csp-douban")
        || state
            .registry
            .enabled_manifests()
            .iter()
            .any(|m| state.registry.get(&m.id).and_then(|p| p.csp_class()) == Some(crate::csp::douban::Douban::CLASS));
    let douban_client = if douban_enabled {
        state.proxy.client_for("csp-douban", None).ok()
    } else {
        None
    };
    for chunk in pending.chunks(4) {
        let mut tasks = tokio::task::JoinSet::new();
        for candidate in chunk {
            if candidate.variants.len() > 1 {
                let mut variants = Vec::new();
                for (raw, originals) in candidate.variants.iter().take(3) {
                    if let Some(display) = for_display(state, &candidate.provider, &candidate.id, Some(raw)).await {
                        variants.push((raw.clone(), display, originals.clone()));
                    }
                }
                let candidate = candidate.clone();
                let client = client.clone();
                tasks.spawn(async move {
                    let replacement = existing_replacement(
                        &client,
                        &variants,
                        candidate.invalid.clone(),
                        std::time::Duration::from_secs(4),
                    ).await;
                    (candidate, replacement, None)
                });
                continue;
            }
            let Some(provider) = state.registry.get(&candidate.provider) else {
                continue;
            };
            let candidate = candidate.clone();
            let single_key = candidate.single_cover_key();
            let proxy = state.stream_proxy.clone();
            let client = client.clone();
            let origin_id = origin_provider(&candidate.provider, &candidate.id).to_string();
            let headers = state.registry.get(&origin_id)
                .map(|p| p.manifest().cover_headers.clone()).unwrap_or_default();
            let fallback_providers: Vec<Arc<dyn MediaProvider>> = search_sources
                .iter()
                .filter(|(pid, _)| pid != &candidate.provider && pid != &origin_id)
                .map(|(_, p)| p.clone())
                .collect();
            let douban_client = douban_client.clone();
            tasks.spawn(async move {
                if let Some(key) = single_key {
                    let result = tokio::time::timeout(Duration::from_secs(6), async {
                        let (raw, originals) = &candidate.variants[0];
                        let display = display_url(&proxy, raw, headers.clone()).await?;
                        let status = probe_cover(&client, &display).await;
                        if status.poster() {
                            return Some((None, Duration::from_secs(600)));
                        }
                        if !status.invalid() { return None; }
                        let id = MediaId::new(&candidate.provider, &candidate.id);
                        let mut wrong_identity = false;
                        if let Ok(detail) = provider.detail(&id).await {
                            if detail.id != id {
                                wrong_identity = true;
                            } else if let Some(fresh) = detail.cover {
                                let fresh = if internal_cover(&fresh) {
                                    proxy.unproxy_cover(&fresh)
                                } else {
                                    Some(normalize_cover_url(&fresh))
                                };
                                if let Some(fresh) = fresh.filter(|s| !s.is_empty() && s != raw) {
                                    if let Some(display) = display_url(&proxy, &fresh, headers.clone()).await {
                                        if probe_cover(&client, &display).await.poster() {
                                            return Some((Some((originals.clone(), fresh)), Duration::from_secs(600)));
                                        }
                                    }
                                }
                            }
                        }
                        if wrong_identity {
                            return None;
                        }
                        if let Some(fresh) = fallback_cover_by_title(
                            &candidate.title,
                            Some(raw.as_str()),
                            &fallback_providers,
                            douban_client.as_ref(),
                            &proxy,
                            &client,
                        )
                        .await
                        {
                            return Some((Some((originals.clone(), fresh)), Duration::from_secs(600)));
                        }
                        None
                    }).await.ok().flatten();
                    let (replacement, ttl) = result.unwrap_or((None, Duration::from_secs(60)));
                    return (candidate, replacement, Some((key, ttl)));
                }
                let id = MediaId {
                    provider: candidate.provider.clone(),
                    native: candidate.id.clone(),
                };
                let detail =
                    tokio::time::timeout(std::time::Duration::from_secs(4), provider.detail(&id))
                        .await;
                let mut wrong_identity = false;
                let mut replacement = None;
                if let Ok(Ok(d)) = detail {
                    if d.id != id {
                        wrong_identity = true;
                    } else if let Some(cover) = d.cover {
                        replacement = Some((candidate.invalid.clone(), cover));
                    }
                }
                if replacement.is_none() && !wrong_identity {
                    if let Some(fresh) = fallback_cover_by_title(
                        &candidate.title,
                        None,
                        &fallback_providers,
                        douban_client.as_ref(),
                        &proxy,
                        &client,
                    )
                    .await
                    {
                        replacement = Some((candidate.invalid.clone(), fresh));
                    }
                }
                (candidate, replacement, None)
            });
        }
        while let Some(result) = tasks.join_next().await {
            let Ok((candidate, replacement, checked)) = result else { continue; };
            if let Some((invalid, cover)) = replacement {
                if let Some(raw) = durable(state, Some(&cover)) {
                    changed += state.db.repair_library_cover(
                        &candidate.provider,
                        &candidate.id,
                        &invalid,
                        &raw,
                    )?;
                }
            }
            if let Some((key, ttl)) = checked { checks.remember(key, ttl); }
        }
    }
    Ok(changed)
}

#[cfg(test)]
mod tests {
    use super::existing_replacement;
    use std::{
        sync::{Arc, Mutex},
        time::Duration,
    };

    struct ProbeFixture {
        base: String,
        hits: Arc<Mutex<Vec<String>>>,
        server: tokio::task::JoinHandle<()>,
    }

    impl ProbeFixture {
        async fn new() -> Self {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let base = format!("http://{}", listener.local_addr().unwrap());
            let hits = Arc::new(Mutex::new(Vec::new()));
            let observed = hits.clone();
            let app = axum::Router::new().route("/{kind}", axum::routing::get(
                move |axum::extract::Path(kind): axum::extract::Path<String>| {
                    let observed = observed.clone();
                    async move {
                        observed.lock().unwrap().push(kind.clone());
                        // Only headers are needed by the bounded dimension probe.
                        match kind.as_str() {
                            "tiny" => b"GIF89a\x04\x00\x08\x00".as_slice(),
                            "poster-a" | "poster-z" | "fourth" =>
                                b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR\0\0\0\x20\0\0\0\x30".as_slice(),
                            "slow" => std::future::pending::<&'static [u8]>().await,
                            _ => b"unknown image".as_slice(),
                        }
                    }
                },
            ));
            let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap(); });
            Self { base, hits, server }
        }

        fn variant(&self, kind: &str) -> (String, String, Vec<Option<String>>) {
            let raw = format!("{}/{kind}", self.base);
            (raw.clone(), raw.clone(), vec![Some(raw)])
        }

        async fn replacement(&self, kinds: &[&str]) -> Option<(Vec<Option<String>>, String)> {
            let client = reqwest::Client::builder().no_proxy().build().unwrap();
            let variants: Vec<_> = kinds.iter().map(|kind| self.variant(kind)).collect();
            tokio::time::timeout(
                Duration::from_secs(3),
                existing_replacement(&client, &variants, vec![], Duration::from_secs(1)),
            ).await.expect("one stalled URL must not outlive the group deadline")
        }

        fn expected(&self) -> Option<(Vec<Option<String>>, String)> {
            Some((vec![Some(self.variant("tiny").0)], self.variant("poster-a").0))
        }
    }

    impl Drop for ProbeFixture {
        fn drop(&mut self) {
            self.server.abort();
        }
    }

    #[tokio::test]
    async fn replacement_is_independent_of_valid_first_order() {
        let fixture = ProbeFixture::new().await;
        // A valid cover before the tiny one must not return None early. With
        // multiple donors the result must also be stable across permutations.
        for kinds in [
            ["poster-a", "tiny", "poster-z"],
            ["poster-a", "poster-z", "tiny"],
            ["poster-z", "tiny", "poster-a"],
            ["poster-z", "poster-a", "tiny"],
            ["tiny", "poster-a", "poster-z"],
            ["tiny", "poster-z", "poster-a"],
        ] {
            assert_eq!(fixture.replacement(&kinds).await, fixture.expected(), "{kinds:?}");
        }
    }

    #[tokio::test]
    async fn slow_first_variant_does_not_starve_other_probes_or_exceed_three_urls() {
        let fixture = ProbeFixture::new().await;
        assert_eq!(
            fixture.replacement(&["slow", "tiny", "poster-a", "fourth"]).await,
            fixture.expected(),
        );
        let mut hits = fixture.hits.lock().unwrap().clone();
        hits.sort();
        assert_eq!(hits, vec!["poster-a", "slow", "tiny"]);
    }

    #[tokio::test]
    async fn deadline_preserves_completed_evidence_before_slow_trailing_variant() {
        let fixture = ProbeFixture::new().await;
        assert_eq!(
            fixture.replacement(&["tiny", "poster-a", "slow"]).await,
            fixture.expected(),
        );
        assert!(fixture.hits.lock().unwrap().iter().any(|kind| kind == "slow"));
    }

    #[tokio::test]
    async fn timed_out_and_unknown_originals_do_not_become_invalid() {
        let fixture = ProbeFixture::new().await;
        assert_eq!(fixture.replacement(&["slow", "unknown", "poster-a"]).await, None);
    }

    #[test]
    fn normalize_cover_url_and_douban_subdomains() {
        assert_eq!(
            super::normalize_cover_url("//img.example.com/poster.jpg"),
            "https://img.example.com/poster.jpg"
        );
        assert_eq!(
            super::normalize_cover_url("https://img.example.com/poster.jpg"),
            "https://img.example.com/poster.jpg"
        );
        for host in [
            "https://img1.doubanio.com/a.jpg",
            "https://qnmob3.doubanio.com/a.jpg",
            "https://doubanio.com/a.jpg",
            "https://movie.douban.com/a.jpg",
            "https://douban.com/a.jpg",
        ] {
            let hdrs = super::display_headers(host, vec![]);
            assert!(
                hdrs.iter().any(|(k, v)| k == "Referer" && v == "https://movie.douban.com/"),
                "{host}"
            );
            assert!(
                hdrs.iter().any(|(k, v)| k == "User-Agent" && v.contains("Chrome/")),
                "{host}"
            );
        }
        assert!(super::display_headers("https://img1.doubanio.com.evil.invalid/a.jpg", vec![]).is_empty());
    }

    #[tokio::test]
    async fn probe_cover_marks_403_5xx_and_connect_errors_as_broken() {
        use axum::{http::StatusCode, routing::get, Router};

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let app = Router::new()
            .route("/403", get(|| async { StatusCode::FORBIDDEN }))
            .route("/502", get(|| async { StatusCode::BAD_GATEWAY }))
            .route("/503", get(|| async { StatusCode::SERVICE_UNAVAILABLE }))
            .route("/404", get(|| async { StatusCode::NOT_FOUND }))
            .route(
                "/ok.png",
                get(|| async { b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR\0\0\0\x20\0\0\0\x30".as_slice() }),
            );
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let client = reqwest::Client::builder()
            .no_proxy()
            .timeout(Duration::from_secs(2))
            .build()
            .unwrap();

        assert_eq!(super::probe_cover(&client, &format!("{base}/403")).await, super::CoverProbe::Broken);
        assert_eq!(super::probe_cover(&client, &format!("{base}/502")).await, super::CoverProbe::Broken);
        assert_eq!(super::probe_cover(&client, &format!("{base}/503")).await, super::CoverProbe::Broken);
        assert_eq!(super::probe_cover(&client, &format!("{base}/404")).await, super::CoverProbe::Missing);
        assert!(super::probe_cover(&client, &format!("{base}/ok.png")).await.poster());
        assert_eq!(super::probe_cover(&client, "http://127.0.0.1:1/dead.jpg").await, super::CoverProbe::Broken);

        server.abort();
    }

    #[tokio::test]
    async fn repair_falls_back_to_title_search_when_origin_fails_and_keeps_healthy_covers() {
        use async_trait::async_trait;
        use axum::{http::StatusCode, routing::get, Router};
        use crate::{
            model::*,
            provider::MediaProvider,
            proxy::ProxyStore,
            registry::Registry,
            remote::RemoteHub,
            state::AppState,
            store::{Db, Favorite},
            streamproxy::StreamProxy,
        };
        use std::sync::{
            atomic::{AtomicBool, AtomicI64, AtomicUsize, Ordering},
            RwLock,
        };

        assert_eq!(super::normalize_title_for_cover_search("机器人总动员 (2008) HD国语"), "机器人总动员");
        assert_eq!(super::normalize_title_for_cover_search("流浪地球 [4K] 蓝光"), "流浪地球");

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let app = Router::new()
            .route("/dead-403.jpg", get(|| async { StatusCode::FORBIDDEN }))
            .route(
                "/good.png",
                get(|| async { b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR\0\0\0\x20\0\0\0\x30".as_slice() }),
            )
            .route(
                "/healthy.png",
                get(|| async { b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR\0\0\0\x40\0\0\0\x40".as_slice() }),
            );
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });

        struct FailingOrigin {
            manifest: ProviderManifest,
            detail_calls: Arc<AtomicUsize>,
        }
        #[async_trait]
        impl MediaProvider for FailingOrigin {
            fn manifest(&self) -> &ProviderManifest { &self.manifest }
            async fn detail(&self, _: &MediaId) -> Result<MediaDetail> {
                self.detail_calls.fetch_add(1, Ordering::SeqCst);
                Err(ProviderError::network("origin down"))
            }
            async fn resolve(&self, _: &MediaId, _: &PlayRequest) -> Result<Vec<StreamCandidate>> {
                Ok(vec![])
            }
        }

        struct SearchFallbackSource {
            manifest: ProviderManifest,
            poster_url: String,
        }
        #[async_trait]
        impl MediaProvider for SearchFallbackSource {
            fn manifest(&self) -> &ProviderManifest { &self.manifest }
            async fn search(&self, keyword: &str, _: u32) -> Result<Page<MediaItem>> {
                let items = if keyword == "机器人总动员" {
                    vec![MediaItem {
                        id: MediaId::new("search-donor", "m1"),
                        title: "机器人总动员".into(),
                        cover: Some(self.poster_url.clone()),
                        subtitle: None,
                        badges: vec![],
                        kind: MediaKind::Movie,
                        description: None,
                    }]
                } else {
                    vec![]
                };
                Ok(Page { items, page: 1, page_count: Some(1), total: Some(1) })
            }
            async fn detail(&self, _: &MediaId) -> Result<MediaDetail> {
                Err(ProviderError::unsupported("unused"))
            }
            async fn resolve(&self, _: &MediaId, _: &PlayRequest) -> Result<Vec<StreamCandidate>> {
                Ok(vec![])
            }
        }

        let proxy = Arc::new(ProxyStore::new());
        let state = AppState {
            registry: Arc::new(Registry::new()),
            db: Arc::new(Db::in_memory().unwrap()),
            proxy: proxy.clone(),
            sync: tokio::sync::RwLock::new(None),
            device_id: "fallback-fixture".into(),
            data_dir: std::path::PathBuf::from("unused-fallback-fixture"),
            third_party: RwLock::new(Vec::new()),
            remote: Arc::new(RemoteHub::new()),
            stream_proxy: Arc::new(StreamProxy::with_proxy_store(proxy)),
            cover_repair: tokio::sync::Mutex::new(Default::default()),
            providers_updated_at: AtomicI64::new(0),
            auto_loop_started: AtomicBool::new(false),
            js_mutation_epoch: std::sync::atomic::AtomicU64::new(0),
            js_reload_sequence: std::sync::atomic::AtomicU64::new(0),
        };

        let detail_calls = Arc::new(AtomicUsize::new(0));
        state.registry.register(Arc::new(FailingOrigin {
            manifest: ProviderManifest {
                id: "dead-origin".into(),
                name: "Dead Origin".into(),
                version: "1".into(),
                kind: "fixture".into(),
                description: None,
                icon: None,
                id_prefixes: vec![],
                capabilities: Default::default(),
                hidden: false,
                cover_headers: vec![],
                config: vec![],
                api_version: 1,
                theme_color: None,
                working: true,
                broken_reason: None,
                enabled: None,
            },
            detail_calls: detail_calls.clone(),
        }));
        let mut search_caps = Capabilities::default();
        search_caps.search = true;
        state.registry.register(Arc::new(SearchFallbackSource {
            manifest: ProviderManifest {
                id: "search-donor".into(),
                name: "Search Donor".into(),
                version: "1".into(),
                kind: "fixture".into(),
                description: None,
                icon: None,
                id_prefixes: vec![],
                capabilities: search_caps,
                hidden: false,
                cover_headers: vec![],
                config: vec![],
                api_version: 1,
                theme_color: None,
                working: true,
                broken_reason: None,
                enabled: None,
            },
            poster_url: format!("{base}/good.png"),
        }));

        let dead_cover = format!("{base}/dead-403.jpg");
        let healthy_cover = format!("{base}/healthy.png");
        let mk_fav = |id: &str, title: &str, cover: &str| -> Favorite {
            serde_json::from_value(serde_json::json!({
                "key": format!("dead-origin:{id}"),
                "provider": "dead-origin",
                "native_id": id,
                "title": title,
                "cover": cover,
                "kind": "movie",
                "favorited": true,
                "following": false,
                "last_episode_count": 1,
                "unread_count": 0,
                "last_checked_at": 0,
                "last_update_at": 0,
                "created_at": 100,
                "updated_at": 100,
                "deleted": false
            }))
            .unwrap()
        };
        state.db.upsert_favorite(&mk_fav("bad", "机器人总动员 (2008) HD国语", &dead_cover)).unwrap();
        state.db.upsert_favorite(&mk_fav("ok", "机器人总动员", &healthy_cover)).unwrap();

        let repaired = super::repair(&state).await.unwrap();
        assert_eq!(repaired, 1);
        assert_eq!(detail_calls.load(Ordering::SeqCst), 1, "healthy cover must not call detail");
        assert_eq!(
            state.db.get_favorite("dead-origin:bad").unwrap().unwrap().cover.as_deref(),
            Some(format!("{base}/good.png").as_str()),
        );
        assert_eq!(
            state.db.get_favorite("dead-origin:ok").unwrap().unwrap().cover.as_deref(),
            Some(healthy_cover.as_str()),
        );
        server.abort();
    }
}

#[cfg(test)]
#[path = "library_covers_html_recovery_tests.rs"]
mod html_recovery_tests;

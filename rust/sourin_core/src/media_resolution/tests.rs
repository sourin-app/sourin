use super::*;
use crate::proxy::{ProxyConfig, ProxyMode, ProxyScope, ProxyStore, GLOBAL_PROXY};
use axum::{body::Body, extract::State, http::{HeaderMap, Request}, response::Response, Router};
use std::sync::{Arc, Mutex};

type Hits = Arc<Mutex<Vec<(String, HeaderMap)>>>;

fn atom(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
    let size = (body.len() as u32 + 8).to_be_bytes();
    [size.as_slice(), kind, body].concat()
}

fn track_with_size(handler: &[u8; 4], width: u16, height: u16, version: u8) -> Vec<u8> {
    let mut header = vec![0; if version == 0 { 76 } else { 88 }];
    header[0] = version;
    header.extend(((width as u32) << 16).to_be_bytes());
    header.extend(((height as u32) << 16).to_be_bytes());
    let mut hdlr = vec![0; 8];
    hdlr.extend(handler);
    let mdia = atom(b"mdia", &atom(b"hdlr", &hdlr));
    atom(b"trak", &[atom(b"tkhd", &header), mdia].concat())
}

fn track(handler: &[u8; 4], height: u16, version: u8) -> Vec<u8> {
    let width = ((height as u32) * 16 / 9).max(1).min(u16::MAX as u32) as u16;
    track_with_size(handler, width, height, version)
}

fn movie(height: u16) -> Vec<u8> {
    atom(b"moov", &[track(b"soun", 4320, 0), track(b"vide", height, 1)].concat())
}

fn movie_with_size(width: u16, height: u16) -> Vec<u8> {
    atom(b"moov", &[track(b"soun", 4320, 0), track_with_size(b"vide", width, height, 1)].concat())
}

fn mvhd_v0(timescale: u32, duration: u32) -> Vec<u8> {
    let mut body = vec![0u8; 100];
    body[0] = 0;
    body[12..16].copy_from_slice(&timescale.to_be_bytes());
    body[16..20].copy_from_slice(&duration.to_be_bytes());
    atom(b"mvhd", &body)
}

fn mvhd_v1(timescale: u32, duration: u64) -> Vec<u8> {
    let mut body = vec![0u8; 112];
    body[0] = 1;
    body[20..24].copy_from_slice(&timescale.to_be_bytes());
    body[24..32].copy_from_slice(&duration.to_be_bytes());
    atom(b"mvhd", &body)
}

const REMOTE: &str = "#EXTM3U\n#EXTINF:9,\nhttp://cdn.invalid/init.mp4\n";
const SINGLE: &str = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000,RESOLUTION=1920x1080\nchild.m3u8\n";

async fn respond(State(hits): State<Hits>, req: Request<Body>) -> Response {
    let path = req.uri().path();
    hits.lock().unwrap().push((req.uri().to_string(), req.headers().clone()));
    let mut response = Response::builder();
    let body = match path {
        "/front.mp4" => [atom(b"ftyp", b"isom"), movie(1080), atom(b"mdat", &vec![1; BUDGET])].concat(),
        "/tail.mp4" | "/bad-range.mp4" => [atom(b"ftyp", b"isom"), atom(b"mdat", &vec![2; BUDGET]), movie(720)].concat(),
        "/init.mp4" => movie(576),
        "/init-range.mp4" => [vec![0; 32], movie(480)].concat(),
        "/single" => SINGLE.as_bytes().to_vec(),
        "/master" => format!("{SINGLE}#EXT-X-STREAM-INF:BANDWIDTH=900,RESOLUTION=3840x2160\nhi.m3u8\n").into_bytes(),
        "/widescreen-master" => b"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900,RESOLUTION=3840x1600\nhi.m3u8\n".to_vec(),
        "/encrypted-master" => b"#EXTM3U\n#EXT-X-SESSION-KEY:METHOD=AES-128,URI=\"key\"\n#EXT-X-STREAM-INF:BANDWIDTH=900,RESOLUTION=3840x1608\n#EXT-X-KEY:METHOD=AES-128,URI=\"key\"\nencrypted_child.m3u8\n".to_vec(),
        "/widescreen.mp4" => [atom(b"ftyp", b"isom"), movie_with_size(3840, 1600), atom(b"mdat", &vec![1; 64])].concat(),
        "/err400" => return response.status(400).body(Body::empty()).unwrap(),
        "/err403" => return response.status(403).body(Body::empty()).unwrap(),
        "/err405" => return response.status(405).body(Body::empty()).unwrap(),
        "/err410" => return response.status(410).body(Body::empty()).unwrap(),
        "/err416" => return response.status(416).body(Body::empty()).unwrap(),
        "/err429" => return response.status(429).body(Body::empty()).unwrap(),
        "/err500" => return response.status(500).body(Body::empty()).unwrap(),
        "/err502" => return response.status(502).body(Body::empty()).unwrap(),
        "/err503" => return response.status(503).body(Body::empty()).unwrap(),
        "/err504" => return response.status(504).body(Body::empty()).unwrap(),
        "/missing" => b"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=8000000,NAME=4K\n2160p.m3u8\n".to_vec(),
        "/invalid" => b"#EXTM3U\n#EXT-X-STREAM-INF:RESOLUTION=badx1080\nx\n".to_vec(),
        "/remote" => REMOTE.as_bytes().to_vec(),
        "/single-rate" => b"#EXTM3U\n#EXTINF:9,\nvideo.ts\n#EXT-X-ENDLIST\n".to_vec(),
        "/video.ts" => crate::ts_resolution::sample_ts(),
        "/local" => b"#EXTM3U\n#EXTINF:8,\nhttp://127.0.0.1/part\n".to_vec(),
        "/map" => b"#EXTM3U\n#EXT-X-MAP:URI=\"init-range.mp4\",BYTERANGE=\"1024@32\"\n#EXTINF:2,\nx\n".to_vec(),
        "/encrypted" => b"#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"key\"\n#EXTINF:2,\nprivate.ts\n".to_vec(),
        "/aes128-key" => b"0123456789abcdef".to_vec(),
        "/aes128-short-key" => b"short".to_vec(),
        "/aes128-video.ts" => {
            use aes::cipher::{block_padding::Pkcs7, BlockEncryptMut, KeyIvInit};
            let plain = crate::ts_resolution::sample_ts();
            let iv = [0x11u8; 16];
            let mut buf = plain.clone();
            buf.resize(plain.len() + 16, 0);
            cbc::Encryptor::<aes::Aes128>::new_from_slices(b"0123456789abcdef", &iv)
                .unwrap()
                .encrypt_padded_mut::<Pkcs7>(&mut buf, plain.len())
                .unwrap()
                .to_vec()
        }
        "/aes128-seq.ts" => {
            use aes::cipher::{block_padding::Pkcs7, BlockEncryptMut, KeyIvInit};
            let plain = crate::ts_resolution::sample_ts();
            let iv = 7u128.to_be_bytes();
            let mut buf = plain.clone();
            buf.resize(plain.len() + 16, 0);
            cbc::Encryptor::<aes::Aes128>::new_from_slices(b"0123456789abcdef", &iv)
                .unwrap()
                .encrypt_padded_mut::<Pkcs7>(&mut buf, plain.len())
                .unwrap()
                .to_vec()
        }
        "/aes128-single" => b"#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"aes128-key\",IV=0x11111111111111111111111111111111\n#EXTINF:9,\naes128-video.ts\n#EXT-X-ENDLIST\n".to_vec(),
        "/aes128-seq" => b"#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:7\n#EXT-X-KEY:METHOD=AES-128,URI=\"aes128-key\"\n#EXTINF:9,\naes128-seq.ts\n#EXT-X-ENDLIST\n".to_vec(),
        "/aes128-bad-key" => b"#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"aes128-short-key\"\n#EXTINF:9,\naes128-video.ts\n#EXT-X-ENDLIST\n".to_vec(),
        "/aes128-dead-key" => b"#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"missing-key\"\n#EXTINF:9,\naes128-video.ts\n#EXT-X-ENDLIST\n".to_vec(),
        "/redirect-seg-m3u8" => b"#EXTM3U\n#EXTINF:9,\n/seg-302\n#EXT-X-ENDLIST\n".to_vec(),
        "/seg-302" => return response.status(302).header(header::LOCATION, "http://cdn.invalid/video.ts").body(Body::empty()).unwrap(),
        "/clear" => b"#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"key\"\n#EXTINF:2,\nprivate.ts\n#EXT-X-KEY:METHOD=NONE\n#EXTINF:3,\ninit.mp4\n".to_vec(),
        "/redirect" => return response.status(302).header(header::LOCATION, "http://cdn.invalid/init.mp4")
            .body(Body::empty()).unwrap(),
        "/html" => return response.header(header::CONTENT_TYPE, "text/html").body(Body::from(SINGLE)).unwrap(),
        "/ignore" => return response.body(Body::from([movie(720), vec![0; 2 * BUDGET]].concat())).unwrap(),
        "/over" => return response.body(Body::from([atom(b"free", &vec![0; BUDGET]), movie(4320)].concat())).unwrap(),
        _ => return response.status(404).body(Body::empty()).unwrap(),
    };
    let range = req.headers()[header::RANGE].to_str().unwrap().strip_prefix("bytes=").unwrap();
    let (start, end) = range.split_once('-').unwrap();
    let start: usize = start.parse().unwrap();
    let end = end.parse::<usize>().unwrap().min(body.len() - 1);
    let first = if path == "/bad-range.mp4" && start > 0 { 0 } else { start };
    response = response.status(206).header(header::CONTENT_RANGE, format!("bytes {first}-{end}/{}", body.len()));
    response.body(Body::from(body[start..=end].to_vec())).unwrap()
}

async fn fixture() -> (StreamProxy, Hits) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let hits = Hits::default();
    let app = Router::new().fallback(respond).with_state(hits.clone());
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let store = Arc::new(ProxyStore::new());
    store.set(GLOBAL_PROXY, ProxyConfig {
        mode: ProxyMode::Custom,
        url: Some(format!("http://{address}")),
        scope: ProxyScope::All,
        ..ProxyConfig::default()
    }).unwrap();
    (StreamProxy::with_proxy_store(store), hits)
}

fn candidate(path: &str) -> StreamCandidate {
    let kind = if path.ends_with(".mp4") { StreamKind::Mp4 } else { StreamKind::Hls };
    StreamCandidate::new(format!("http://media.invalid/{path}"), kind)
        .with_headers(vec![("X-Source".into(), "fixture".into()), ("Range".into(), "bytes=0-".into())])
}

#[tokio::test]
async fn reads_only_video_track_and_seeks_to_tail_moov() {
    let (proxy, hits) = fixture().await;
    assert_eq!(probe(&proxy, &candidate("front.mp4")).await, Some((1080, false)));
    assert_eq!(hits.lock().unwrap().len(), 1);
    assert_eq!(probe(&proxy, &candidate("tail.mp4")).await, Some((720, false)));
    assert_eq!(probe(&proxy, &candidate("bad-range.mp4")).await, None);
    let hits = hits.lock().unwrap();
    assert_eq!(hits.len(), 5);
    assert_eq!(hits[0].1[header::RANGE], "bytes=0-16383");
    assert_eq!(hits[2].1[header::RANGE].to_str().unwrap(), format!("bytes=65556-{}", 65555 + movie(720).len()));
}

#[tokio::test]
async fn declares_only_master_heights_without_requesting_variants() {
    let (proxy, hits) = fixture().await;
    assert_eq!(probe(&proxy, &candidate("single")).await, Some((1080, true)));
    assert_eq!(probe(&proxy, &candidate("master")).await, Some((2160, true)));
    for path in ["missing", "invalid", "html", "encrypted", "local", "redirect"] {
        assert_eq!(probe(&proxy, &candidate(path)).await, None, "{path}");
    }
    assert_eq!(hits.lock().unwrap().len(), 8);
}

#[tokio::test]
async fn uses_init_range_and_only_clear_segments_with_scoped_query() {
    let (proxy, hits) = fixture().await;
    assert_eq!(probe(&proxy, &candidate("map")).await, Some((480, false)));
    let mut clear = candidate("clear?pid=b%2Fc&ignore=1");
    clear.hls_query_policy = ScopedHlsQueryPolicy::new(&clear.url, &["pid"]);
    assert_eq!(probe(&proxy, &clear).await, Some((576, false)));
    let hits = hits.lock().unwrap();
    assert_eq!(hits.len(), 4);
    assert_eq!(hits[1].1[header::RANGE], "bytes=32-1055");
    assert!(hits[3].0.ends_with("/init.mp4?pid=b%2Fc"));
    assert_eq!(hits[3].1["x-source"], "fixture");
}

#[tokio::test]
async fn reads_single_rate_ts_without_fetching_other_segments() {
    let (proxy, hits) = fixture().await;
    assert_eq!(probe(&proxy, &candidate("single-rate")).await, Some((1080, false)));
    let hits = hits.lock().unwrap();
    assert_eq!(hits.len(), 2);
    assert!(hits[1].0.ends_with("/video.ts"));
}

#[tokio::test]
async fn strips_foreign_headers_and_respects_scoped_origin_and_budget() {
    let (proxy, hits) = fixture().await;
    let mut remote = candidate("remote");
    assert_eq!(probe(&proxy, &remote).await, Some((576, false)));
    remote.hls_query_policy = ScopedHlsQueryPolicy::new(&remote.url, &[]);
    assert_eq!(probe(&proxy, &remote).await, None);
    let hits = hits.lock().unwrap();
    assert_eq!(hits.len(), 3);
    assert_eq!(hits[0].1["x-source"], "fixture");
    assert!(!hits[1].1.contains_key("x-source"));
    assert_eq!(hits[1].1[header::RANGE].to_str().unwrap(), format!("bytes=0-{}", BUDGET - REMOTE.len() - 1));
}

#[tokio::test]
async fn ignored_range_is_cut_off_even_with_late_metadata() {
    let (proxy, hits) = fixture().await;
    assert_eq!(probe(&proxy, &candidate("ignore")).await, Some((720, false)));
    let ReadResult::Ok(sample) = read(&proxy, &Url::parse(&candidate("over").url).unwrap(), &[], 0, PREFIX).await else {
        panic!("expected Ok sample for /over");
    };
    assert_eq!(sample.bytes.len(), PREFIX);
    assert!(!sample.complete);
    assert_eq!(probe(&proxy, &candidate("over")).await, None);
    assert_eq!(hits.lock().unwrap().len(), 3);
}

#[test]
fn rejects_truncation_and_non_video_tracks() {
    let header = atom(b"moov", &track(b"vide", 720, 0));
    assert_eq!(mp4_height(&header), Some(720));
    for n in 0..header.len() { assert_eq!(mp4_height(&header[..n]), None); }
    assert_eq!(mp4_height(&atom(b"moov", &track(b"soun", 720, 0))), None);
    assert_eq!(mp4_height(&atom(b"mdat", &header)), None);
    assert_eq!(mp4_height(&movie(0)), None);
    assert_eq!(mp4_height(&[0, 0, 0, 1, b'm', b'o', b'o', b'v']), None);
}

#[test]
fn effective_height_normalizes_widescreen_tiers() {
    assert_eq!(effective_height(3840, 1600), 2160);
    assert_eq!(effective_height(3840, 1608), 2160);
    assert_eq!(effective_height(3840, 2160), 2160);
    assert_eq!(effective_height(7680, 4320), 4320);
    assert_eq!(effective_height(2560, 1080), 1440);
    assert_eq!(effective_height(2560, 1440), 1440);
    assert_eq!(effective_height(1920, 800), 1080);
    assert_eq!(effective_height(1920, 1080), 1080);
    assert_eq!(effective_height(1280, 534), 720);
    assert_eq!(effective_height(1280, 720), 720);
    assert_eq!(effective_height(854, 480), 480);
    assert_eq!(effective_height(416, 234), 234);
}

#[test]
fn mp4_mvhd_duration_parses_v0_and_v1_and_rejects_invalid() {
    let v0 = atom(b"moov", &mvhd_v0(1000, 90_500));
    assert_eq!(mp4_duration_ms(&v0), Some(90_500));
    let v0_90k = atom(b"moov", &mvhd_v0(90_000, 90_000 * 125));
    assert_eq!(mp4_duration_ms(&v0_90k), Some(125_000));
    let v1 = atom(b"moov", &mvhd_v1(10_000_000, 36_000_000_000));
    assert_eq!(mp4_duration_ms(&v1), Some(3_600_000));
    // Unknown / zero / invalid timescale or duration sentinel values
    assert_eq!(mp4_duration_ms(&atom(b"moov", &mvhd_v0(0, 1000))), None);
    assert_eq!(mp4_duration_ms(&atom(b"moov", &mvhd_v0(1000, 0))), None);
    assert_eq!(mp4_duration_ms(&atom(b"moov", &mvhd_v0(1000, u32::MAX))), None);
    assert_eq!(mp4_duration_ms(&atom(b"moov", &mvhd_v1(1000, u64::MAX))), None);
    // Truncated mvhd
    let short_v0 = atom(b"moov", &atom(b"mvhd", &[0; 19]));
    assert_eq!(mp4_duration_ms(&short_v0), None);
    let short_v1 = atom(b"moov", &atom(b"mvhd", &[1; 31]));
    assert_eq!(mp4_duration_ms(&short_v1), None);
}

#[tokio::test]
async fn widescreen_and_encrypted_master_and_failure_semantics() {
    let (proxy, hits) = fixture().await;
    assert_eq!(probe(&proxy, &candidate("widescreen-master")).await, Some((2160, true)));
    assert_eq!(probe(&proxy, &candidate("encrypted-master")).await, Some((2160, true)));
    assert_eq!(probe(&proxy, &candidate("widescreen.mp4")).await, Some((2160, false)));
    // Definite dead statuses mark Failed; ambiguous/anti-leech/HTML responses remain Unknown.
    for dead in ["not-found", "err410", "err502", "err503", "err504"] {
        assert_eq!(probe_outcome(&proxy, &candidate(dead)).await, ProbeOutcome::Failed, "{dead}");
    }
    for unknown in ["err400", "err403", "err405", "err416", "err429", "err500", "html", "encrypted"] {
        assert_eq!(probe_outcome(&proxy, &candidate(unknown)).await, ProbeOutcome::Unknown, "{unknown}");
    }
    // encrypted-master must not fetch encrypted_child.m3u8
    let seen = hits.lock().unwrap();
    assert!(!seen.iter().any(|(u, _)| u.contains("encrypted_child.m3u8")));

    // Connection refused must be marked Failed.
    let closed = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let closed_addr = closed.local_addr().unwrap();
    drop(closed);
    let dead_store = Arc::new(ProxyStore::new());
    dead_store.set(GLOBAL_PROXY, ProxyConfig {
        mode: ProxyMode::Custom,
        url: Some(format!("http://{closed_addr}")),
        scope: ProxyScope::All,
        ..ProxyConfig::default()
    }).unwrap();
    let dead_proxy = StreamProxy::with_proxy_store(dead_store);
    assert_eq!(probe_outcome(&dead_proxy, &candidate("front.mp4")).await, ProbeOutcome::Failed);
}

#[tokio::test]
async fn probes_standard_aes128_single_rate_ts_in_memory_and_classifies_bad_or_dead_key() {
    let (proxy, hits) = fixture().await;
    assert_eq!(probe(&proxy, &candidate("aes128-single")).await, Some((1080, false)));
    assert_eq!(probe(&proxy, &candidate("aes128-seq")).await, Some((1080, false)));
    assert_eq!(
        probe_outcome(&proxy, &candidate("aes128-bad-key")).await,
        ProbeOutcome::Unknown
    );
    assert_eq!(
        probe_outcome(&proxy, &candidate("aes128-dead-key")).await,
        ProbeOutcome::Failed
    );
    let seen = hits.lock().unwrap();
    assert!(seen.iter().any(|(u, _)| u.ends_with("/aes128-key")));
    assert!(seen.iter().any(|(u, _)| u.ends_with("/aes128-video.ts")));
    assert!(seen.iter().any(|(u, _)| u.ends_with("/aes128-seq.ts")));
    drop(seen);

    // Unscoped HLS segment 302 to another public host follows once without forwarding source headers.
    assert_eq!(probe(&proxy, &candidate("redirect-seg-m3u8")).await, Some((1080, false)));
    let seen = hits.lock().unwrap();
    let cdn_hit = seen.iter().find(|(u, _)| u.contains("cdn.invalid/video.ts")).unwrap();
    assert!(!cdn_hit.1.contains_key("x-source"));
}

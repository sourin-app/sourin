use super::*;
use crate::proxy::{ProxyConfig, ProxyMode};
use axum::http::{HeaderMap, Uri};
use serde_json::json;
use std::sync::{Arc, Mutex};

#[tokio::test]
async fn accepts_repository_and_public_files_without_fetching_scripts() {
    for input in ["acme/tool-kit", "https://github.com/acme/tool-kit.git/", "acme/tool-kit/"] {
        assert!(matches!(target(input).unwrap(), Target::Repository(repo) if repo == "acme/tool-kit"));
    }
    let proxy = ProxyStore::new();
    for input in [
        "https://github.com/acme/kit/blob/beta/lib/a%20b.js?raw=1#L10",
        "https://github.com/acme/kit/raw/refs/heads/beta/lib/a%20b.js",
        "https://raw.githubusercontent.com/acme/kit/beta/lib/a%20b.js",
    ] {
        let files = list(&proxy, input, None).await.unwrap();
        assert_eq!(serde_json::to_value(files).unwrap(), json!([{
            "name": "a b.js", "path": "lib/a b.js",
            "url": "https://raw.githubusercontent.com/acme/kit/beta/lib/a%20b.js"
        }]));
    }
    let url = "https://plugins.example.org/source.js?v=4";
    assert_eq!(list(&proxy, url, None).await.unwrap()[0].url, url);
}

#[test]
fn rejects_unsafe_inputs_and_manifest_paths() {
    for input in [
        "", "acme/../kit", "acme/..", "https://github.com/acme/kit/tree/main",
        "http://plugins.example.org/a.js", "https://localhost/a.js", "https://127.0.0.1/a.js",
        "https://[::1]/a.js", "https://[::ffff:127.0.0.1]/a.js", "https://user@plugins.example.org/a.js",
        "https://plugins.example.org/a.js?token=invalid", "https://github.com/org/kit/blob/dev/a.txt",
        "https://github.com/acme/kit/blob/main/%2e%2e/a.js", "https://plugins.example.org/index.html",
    ] {
        assert!(target(input).is_err(), "{input}");
    }
    for path in ["../a.js", "/a.js", "a\\b.js", "%2e%2e/a.js", "https://other.invalid/a.js", "a.txt"] {
        let body = json!({"plugins": [{"id":"one", "name":"One", "path":path}]});
        assert!(manifest(&body.to_string(), "acme/kit", "dev").is_err());
    }
    for body in [
        json!({"error": "denied", "plugins": []}),
        json!({"errors": ["unavailable"], "plugins": []}),
        json!({"plugins": [{"id":"../bad", "name":"One", "path":"a.js"}]}),
        json!({"plugins": [{"id":"one", "name":"", "path":"a.js"}]}),
        json!({"plugins": [{"id":"one","name":"One","path":"a.js","version":42}]}),
        json!({"plugins": [{"id":"one","name":"One","path":"a.js","csp":"Class"}]}),
        json!({"plugins": [{"id":"one","name":"One","path":"a.js"},{"id":"two","name":"Two","path":"a.js"}]}),
        json!({"plugins": [{"id":"one", "name":"One", "path":"a.js"}, {"id":"one", "name":"Two", "path":"b.js"}]}),
    ] {
        assert!(manifest(&body.to_string(), "acme/kit", "dev").is_err());
    }
}

const TEST_API: &str = "http://api.invalid";
const TEST_RAW: &str = "http://raw.invalid";
const MANIFEST: &str = r#"{"plugins":[{"id":"one","name":"One","path":"lib/one.js","url":"https://other.invalid/a.js"}]}"#;
const ERROR_BODY: &str = r#"{"message":"unavailable","plugins":[{"id":"one","name":"One","path":"lib/one.js"}]}"#;

#[test]
fn public_manifests_keep_old_and_new_entries_on_the_validated_origin() {
    let input = "https://plugins.example.org/stable/plugins.json?v=4";
    let Target::Manifest(url) = target(input).unwrap() else { panic!("expected manifest") };
    assert!(file_url(input).is_err());
    let body = json!({"plugins":[
        {"id":"one", "name":"One", "path":"a.js"},
        {"id":"two", "name":"Two", "path":"lib/b c.js", "version":"2.3.1", "description":"示例说明",
         "type":"pan", "csp":["csp_Foo","Bar_2","bad-class"], "loginRequired":true,
         "url":"https://other.invalid/redirect.js"}
    ]});
    let files = manifest_at(&body.to_string(), &url).unwrap();
    assert_eq!(json!(files), json!([
        {"id":"one", "name":"One", "path":"a.js", "url":"https://plugins.example.org/stable/a.js"},
        {"id":"two", "name":"Two", "path":"lib/b c.js", "version":"2.3.1", "description":"示例说明",
         "type":"pan", "csp":["Foo","Bar_2"], "login_required":true,
         "url":"https://plugins.example.org/stable/lib/b%20c.js"}
    ]));
    for path in ["../a.js", "//other.invalid/a.js", "https://other.invalid/a.js", "a.js?file=b.js"] {
        let mut invalid = body.clone();
        invalid["plugins"][1]["path"] = json!(path);
        assert_eq!(manifest_at(&invalid.to_string(), &url).unwrap_err(), BAD_MANIFEST);
    }
}

// Keep endpoint substitution in the test module, not the production registry API.
impl Plugin {
    pub(in crate::plugins) async fn replay_repo(client: Client, repo: String) -> Result<Vec<Self>, String> {
        list_repo_with_raw(&client, TEST_API, TEST_RAW, &repo, None).await
    }
}

type Reply = (&'static str, StatusCode, &'static str);
type Probe = (&'static str, bool, StatusCode, String);

// Only the configured proxy is listening. Record actual request URIs and headers
// so a wrong ref, a skipped request or an unexpected fallback fails the test.
async fn replay<F: std::future::Future<Output = ()>>(
    replies: &'static [Reply], run: impl FnOnce(Client, Arc<ProxyStore>) -> F,
) {
    replay_with_probes(replies, Vec::new(), run).await;
}

// The manifest and directory walk are ordered. Concurrent header reads and their
// optional retries must match exact (URI, Range) pairs, not arrival positions.
async fn replay_with_probes<F: std::future::Future<Output = ()>>(
    replies: &'static [Reply], probes: Vec<Probe>, run: impl FnOnce(Client, Arc<ProxyStore>) -> F,
) {
    let expected: Vec<_> = probes.iter().map(|(url, range, _, _)| (*url, *range)).collect();
    let seen = Arc::new(Mutex::new(Vec::new()));
    let requests = seen.clone();
    let app = axum::Router::new().fallback(axum::routing::get(move |uri: Uri, headers: HeaderMap| {
        let requests = requests.clone();
        let probes = probes.clone();
        async move {
            let mut requests = requests.lock().unwrap();
            let reply = match replies.get(requests.len()) {
                Some(&(_, status, body)) => (status, body.to_owned()),
                None => probes.iter().find(|(url, range, _, _)| {
                    uri == *url && headers.contains_key("range") == *range
                }).map(|(_, _, status, body)| (*status, body.clone()))
                  .unwrap_or((StatusCode::BAD_REQUEST, String::new())),
            };
            requests.push((uri, headers));
            reply
        }
    }));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let proxy = Arc::new(ProxyStore::new());
    proxy.set(GLOBAL_PROXY, ProxyConfig {
        mode: ProxyMode::Custom,
        url: Some(format!("http://{}", listener.local_addr().unwrap())),
        ..Default::default()
    }).unwrap();
    let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    run(client(&proxy).unwrap(), proxy).await;
    server.abort();
    let seen = seen.lock().unwrap();
    let (ordered, reads) = seen.split_at(replies.len());
    assert_eq!(ordered.iter().map(|(uri, _)| uri.to_string()).collect::<Vec<_>>(),
        replies.iter().map(|reply| reply.0).collect::<Vec<_>>());
    assert_eq!(reads.len(), expected.len());
    for (url, range) in expected {
        let matches: Vec<_> = reads.iter().filter(|(uri, headers)| {
            uri == url && headers.contains_key("range") == range
        }).collect();
        assert_eq!(matches.len(), 1, "{url}, range={range}");
        if range { assert_eq!(matches[0].1["range"], "bytes=0-2047"); }
    }
    for (uri, headers) in seen.iter() {
        if !uri.path().ends_with(".js") { assert_eq!(headers["user-agent"], UA); }
        assert!(!headers.contains_key("authorization") && !headers.contains_key("cookie"));
        if uri.path().ends_with("/contents/plugins.json") {
            assert_eq!(headers["accept"], "application/vnd.github.raw+json");
        }
    }
}

fn assert_source(file: &Plugin, expected: &str) {
    assert_eq!(file.url, expected);
    let resolved = file_url(&file.url).unwrap();
    assert_eq!(resolved, expected);
    assert_eq!(crate::source_catalog::validated_urls(&resolved, &[]).unwrap(), [expected]);
}

#[tokio::test]
async fn raw_head_previews_and_fetches_the_same_script_without_api() {
    replay(&[
        ("http://raw.invalid/acme/kit/HEAD/plugins.json", StatusCode::OK, MANIFEST),
        ("http://raw.invalid/acme/kit/HEAD/lib/one.js", StatusCode::OK, "/** @id one @name One @version 1.0.0 */"),
        ("http://raw.invalid/acme/kit/HEAD/lib/one.js", StatusCode::OK, "/** @id one @name One @version 2.0.0 */"),
    ], |client, proxy| async move {
        let files = list_repo_with_raw(&client, TEST_API, TEST_RAW, "acme/kit", None).await.unwrap();
        assert_eq!(files.len(), 1);
        assert_source(&files[0], "https://raw.githubusercontent.com/acme/kit/HEAD/lib/one.js");
        // Substitute only the origin after the real HTTPS input checks, never in production.
        let url = file_url(&files[0].url).unwrap().replacen(RAW, TEST_RAW, 1);
        let (source, actual, endpoint) = download(&proxy, std::slice::from_ref(&url), |text| {
            crate::plugins::validate_source_syntax(text).map_err(crate::source_catalog::Validation::Invalid)?;
            Ok(text.to_owned())
        }).await.unwrap();
        assert_eq!(actual, url);
        assert_eq!(endpoint, url);
        let installed = crate::plugins::parse_meta(&source);
        assert_eq!(files[0].id.as_deref(), Some(installed.id.as_str()));
        assert_eq!(installed.version, "1.0.0");
        let (updated, actual) = crate::plugins::fetch_plugin_source(Some(&proxy), &endpoint).await.unwrap();
        assert_eq!(actual, url);
        let updated = crate::plugins::parse_meta(&updated);
        assert_eq!(updated.id, installed.id);
        assert_eq!(updated.version, "2.0.0");
    }).await;
}

#[tokio::test]
async fn explicit_refs_are_preserved_by_preview_and_install() {
    replay(&[
        ("http://raw.invalid/acme/kit/beta/plugins.json", StatusCode::OK, MANIFEST),
        ("http://raw.invalid/acme/kit/release/next/plugins.json", StatusCode::OK, MANIFEST),
        ("http://raw.invalid/acme/kit/refs/heads/release/next/plugins.json", StatusCode::OK, MANIFEST),
    ], |client, _| async move {
        for branch in ["beta", "release/next", "refs/heads/release/next"] {
            let files = list_repo_with_raw(&client, TEST_API, TEST_RAW, "acme/kit", Some(branch)).await.unwrap();
            assert_eq!(files[0].path, "lib/one.js");
            assert_source(&files[0], &format!("https://raw.githubusercontent.com/acme/kit/{branch}/lib/one.js"));
        }
    }).await;
}

#[tokio::test]
async fn failed_raw_uses_api_default_branch_without_guessing() {
    replay(&[
        ("http://raw.invalid/acme/kit/HEAD/plugins.json", StatusCode::BAD_GATEWAY, MANIFEST),
        ("http://api.invalid/repos/acme/kit", StatusCode::OK, r#"{"default_branch":"release/next"}"#),
        ("http://api.invalid/repos/acme/kit/contents/plugins.json?ref=release%2Fnext", StatusCode::OK, MANIFEST),
    ], |client, _| async move {
        let files = list_repo_with_raw(&client, TEST_API, TEST_RAW, "acme/kit", None).await.unwrap();
        assert_source(&files[0], "https://raw.githubusercontent.com/acme/kit/release/next/lib/one.js");
        assert_eq!(serde_json::to_value(files).unwrap(), json!([{
            "name":"One", "id":"one", "path":"lib/one.js",
            "url":"https://raw.githubusercontent.com/acme/kit/release/next/lib/one.js"
        }]));
    }).await;
}

#[tokio::test]
async fn only_missing_manifest_allows_contents_walk_on_the_explicit_branch() {
    const SECOND: &str = "http://raw.invalid/acme/kit/beta/lib/a%20b.js";
    replay_with_probes(&[
        ("http://raw.invalid/acme/kit/beta/plugins.json", StatusCode::NOT_FOUND, ""),
        ("http://api.invalid/repos/acme/kit/contents/plugins.json?ref=beta", StatusCode::NOT_FOUND, ""),
        ("http://api.invalid/repos/acme/kit/contents?ref=beta", StatusCode::OK,
            r#"[{"type":"file","path":"a.js","download_url":"https://other.invalid/a.js"},{"type":"file","path":"readme.md"},{"type":"dir","path":"lib"},{"type":"symlink","path":"link.js"}]"#),
        ("http://api.invalid/repos/acme/kit/contents/lib?ref=beta", StatusCode::OK,
            r#"[{"type":"file","path":"lib/a b.js"},{"type":"file","path":"lib/utils.js"},{"type":"file","path":"lib/late.js"},{"type":"file","path":"lib/partial.js"}]"#),
    ], vec![
        ("http://raw.invalid/acme/kit/beta/a.js", true, StatusCode::PARTIAL_CONTENT,
            "/** @id first @name First @version 1.2.3 @type pan @csp csp_Alpha, Beta_1 @description 读取示例 */".into()),
        (SECOND, true, StatusCode::RANGE_NOT_SATISFIABLE, String::new()),
        (SECOND, false, StatusCode::OK, "/** @id second @name Second */".into()),
        ("http://raw.invalid/acme/kit/beta/lib/utils.js", true, StatusCode::OK, "function util() {}".into()),
        // Within 2048 characters but outside the first 2048 bytes when Range is ignored.
        ("http://raw.invalid/acme/kit/beta/lib/late.js", true, StatusCode::OK,
            format!("/*{}*/ /** @id late @name Late */", "字".repeat(700))),
        ("http://raw.invalid/acme/kit/beta/lib/partial.js", true, StatusCode::OK, "/** @id missingName */".into()),
    ], |client, _| async move {
        let files = list_repo_with_raw(&client, TEST_API, TEST_RAW, "acme/kit", Some("beta")).await.unwrap();
        assert_eq!(files.len(), 2);
        assert_source(&files[0], "https://raw.githubusercontent.com/acme/kit/beta/a.js");
        assert_source(&files[1], "https://raw.githubusercontent.com/acme/kit/beta/lib/a%20b.js");
        assert_eq!(files[0].id.as_deref(), Some("first"));
        assert_eq!(files[0].name, "First");
        assert_eq!(files[0].version.as_deref(), Some("1.2.3"));
        assert_eq!(files[0].source_type.as_deref(), Some("pan"));
        assert_eq!(files[0].csp, ["Alpha", "Beta_1"]);
        assert_eq!(files[0].description.as_deref(), Some("读取示例"));
        assert_eq!(files[1].id.as_deref(), Some("second"));
        assert_eq!(files[1].name, "Second");
        assert_eq!(files[1].version, None);
    }).await;
}

#[tokio::test]
async fn invalid_or_limited_responses_never_become_a_directory_listing() {
    replay(&[
        ("http://raw.invalid/acme/kit/invalid/plugins.json", StatusCode::NOT_FOUND, ""),
        ("http://api.invalid/repos/acme/kit/contents/plugins.json?ref=invalid", StatusCode::OK, "{}"),
        ("http://raw.invalid/acme/kit/limited/plugins.json", StatusCode::TOO_MANY_REQUESTS, MANIFEST),
        ("http://api.invalid/repos/acme/kit/contents/plugins.json?ref=limited", StatusCode::FORBIDDEN, MANIFEST),
        ("http://raw.invalid/acme/kit/HEAD/plugins.json", StatusCode::NOT_FOUND, ""),
        ("http://api.invalid/repos/acme/kit", StatusCode::OK, r#"{"default_branch":"../wrong"}"#),
        ("http://raw.invalid/acme/kit/HEAD/plugins.json", StatusCode::NOT_FOUND, ""),
        ("http://api.invalid/repos/acme/kit", StatusCode::TOO_MANY_REQUESTS, r#"{"default_branch":"main"}"#),
    ], |client, _| async move {
        for branch in [Some("invalid"), Some("limited"), None, Some(" "), Some("../main"), Some("bad ref")] {
            assert!(list_repo_with_raw(&client, TEST_API, TEST_RAW, "acme/kit", branch).await.is_err());
        }
    }).await;
}

#[tokio::test]
async fn untrusted_raw_body_requires_a_valid_api_manifest() {
    replay(&[
        ("http://raw.invalid/acme/kit/release/next/plugins.json", StatusCode::OK, "<html>unavailable</html>"),
        ("http://api.invalid/repos/acme/kit/contents/plugins.json?ref=release%2Fnext", StatusCode::OK, MANIFEST),
        ("http://raw.invalid/acme/kit/blocked/plugins.json", StatusCode::OK, ERROR_BODY),
        ("http://api.invalid/repos/acme/kit/contents/plugins.json?ref=blocked", StatusCode::NOT_FOUND, ""),
        ("http://raw.invalid/acme/kit/unsafe/plugins.json", StatusCode::OK,
            r#"{"plugins":[{"id":"one","name":"One","path":"../one.js"}]}"#),
        ("http://api.invalid/repos/acme/kit/contents/plugins.json?ref=unsafe", StatusCode::OK, ERROR_BODY),
    ], |client, _| async move {
        let files = list_repo_with_raw(&client, TEST_API, TEST_RAW, "acme/kit", Some("release/next")).await.unwrap();
        assert_source(&files[0], "https://raw.githubusercontent.com/acme/kit/release/next/lib/one.js");
        for branch in ["blocked", "unsafe"] {
            let error = list_repo_with_raw(&client, TEST_API, TEST_RAW, "acme/kit", Some(branch)).await.unwrap_err();
            assert_eq!(error, BAD_MANIFEST);
        }
    }).await;
}

#[test]
fn raw_to_api_contents_url_maps_only_valid_raw_github_urls() {
    assert_eq!(
        raw_to_api_contents_url("https://raw.githubusercontent.com/acme/kit/main/pan-a.js", TEST_API).as_deref(),
        Some("http://api.invalid/repos/acme/kit/contents/pan-a.js?ref=main")
    );
    assert_eq!(
        raw_to_api_contents_url("https://raw.githubusercontent.com/acme/kit/refs/heads/main/lib/a%20b.js", TEST_API).as_deref(),
        Some("http://api.invalid/repos/acme/kit/contents/lib/a%20b.js?ref=main")
    );
    assert!(raw_to_api_contents_url("https://example.invalid/acme/kit/main/a.js", TEST_API).is_none());
    assert!(raw_to_api_contents_url("https://raw.githubusercontent.com:8443/acme/kit/main/a.js", TEST_API).is_none());
    assert!(raw_to_api_contents_url("https://raw.githubusercontent.com/acme/kit/main/../a.js", TEST_API).is_none());
}

#[tokio::test]
async fn download_and_header_fall_back_to_github_contents_api_when_raw_fails() {
    replay(&[
        ("http://raw.invalid/acme/kit/main/one.js", StatusCode::BAD_GATEWAY, ""),
        ("http://api.invalid/repos/acme/kit/contents/one.js?ref=main", StatusCode::OK, "/** @id one @name One */"),
        ("http://raw.invalid/acme/kit/main/one.js", StatusCode::BAD_GATEWAY, ""),
        ("http://api.invalid/repos/acme/kit/contents/one.js?ref=main", StatusCode::OK, "/** @id one @name One */"),
    ], |client, _| async move {
        let raw_url = "http://raw.invalid/acme/kit/main/one.js".to_owned();
        let (body, actual, endpoint) = download_with_api(&client, TEST_RAW, TEST_API, &[raw_url.clone()], |s| Ok(s.to_owned())).await.unwrap();
        assert_eq!(body, "/** @id one @name One */");
        assert_eq!(actual, raw_url);
        assert_eq!(endpoint, raw_url);

        let file = Plugin::file(raw_url.clone(), "one.js".into());
        let parsed = read_header_with_api(&client, TEST_RAW, TEST_API, &raw_url, file).await.unwrap().unwrap();
        assert_eq!(parsed.id.as_deref(), Some("one"));
        assert_eq!(parsed.name, "One");
    }).await;
}

#[test]
fn unified_index_bundle_tolerates_bad_entries_and_parses_all_sections() {
    let base = Url::parse("https://raw.githubusercontent.com/acme/hub/main/sourin-index.json").unwrap();
    let hash = crate::plugins::util_sha256_bytes(b"hello");
    let doc = json!({
        "schemaVersion": 2,
        "plugins": [
            {"id": "good-p", "name": "Good Plugin", "path": "plugins/good.js", "version": "1.0.0", "sha256": hash, "csp": ["csp_Demo"]},
            {"id": "../bad", "name": "Bad", "path": "plugins/bad.js"},
            {"id": "bad-path", "name": "BadPath", "path": "../escape.js"}
        ],
        "sources": [
            {"id": "vod-main", "name": "Main VOD", "kind": "tvbox", "path": "sources/vod.json", "requiresPlugins": ["good-p"], "requiresCsp": ["csp_Demo"], "sha256": hash},
            {"id": "bad-src", "name": "BadSrc", "path": "https://evil.invalid/a.json"}
        ],
        "lives": [
            {"id": "live-1", "name": "Main Live", "kind": "m3u", "path": "lives/main.m3u", "sha256": hash}
        ],
        "registries": [
            "partner/other-hub",
            {"name": "Third Hub", "input": "https://example.org/sourin-index.json"},
            {"name": "Local Reject", "input": "https://127.0.0.1/sourin-index.json"}
        ]
    });
    let bundle = parse_index_bundle_at(&doc.to_string(), &base).unwrap();
    assert_eq!(bundle.plugins.len(), 1);
    assert_eq!(bundle.plugins[0].id.as_deref(), Some("good-p"));
    assert_eq!(bundle.plugins[0].url, "https://raw.githubusercontent.com/acme/hub/main/plugins/good.js");
    assert_eq!(bundle.plugins[0].sha256.as_deref(), Some(hash.as_str()));
    assert_eq!(bundle.sources.len(), 1);
    assert_eq!(bundle.sources[0].requires_plugins, vec!["good-p"]);
    assert_eq!(bundle.sources[0].requires_csp, vec!["Demo"]);
    assert_eq!(bundle.sources[0].url, "https://raw.githubusercontent.com/acme/hub/main/sources/vod.json");
    assert_eq!(bundle.lives.len(), 1);
    assert_eq!(bundle.lives[0].url, "https://raw.githubusercontent.com/acme/hub/main/lives/main.m3u");
    assert_eq!(bundle.registries.len(), 2);
    assert!(bundle.warnings.len() >= 4);
}

#[test]
fn jsdelivr_and_mirror_helpers_enforce_boundaries() {
    assert_eq!(
        raw_to_jsdelivr_url("https://raw.githubusercontent.com/acme/hub/main/plugins/a.js").as_deref(),
        Some("https://cdn.jsdelivr.net/gh/acme/hub@main/plugins/a.js")
    );
    assert!(raw_to_jsdelivr_url("https://raw.githubusercontent.com/acme/hub/HEAD/plugins/a.js").is_none());
    assert_eq!(
        normalize_mirror_prefix(Some("https://mirror.example.org/")).unwrap().as_deref(),
        Some("https://mirror.example.org")
    );
    assert!(normalize_mirror_prefix(Some("http://127.0.0.1:8080")).is_err());
    assert!(normalize_mirror_prefix(Some("https://mirror.example.org/?token=1")).is_err());
    assert_eq!(
        mirror_url("https://mirror.example.org", "https://raw.githubusercontent.com/a/b/main/x.js").as_deref(),
        Some("https://mirror.example.org/https://raw.githubusercontent.com/a/b/main/x.js")
    );
}

#[tokio::test]
async fn sha256_mismatch_rejects_tampered_mirror_and_falls_back_to_api() {
    let valid_script = "/** @id one @name One @version 1.0.0 */ globalThis.plugin = {};";
    let expected_hash = crate::plugins::util_sha256_bytes(valid_script.as_bytes());
    let tampered = "/** @id one @name One @version 1.0.0 */ evil();";

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let seen = Arc::new(Mutex::new(Vec::<String>::new()));
    let seen_req = seen.clone();
    let app = axum::Router::new().fallback(axum::routing::get(move |uri: Uri| {
        let seen_req = seen_req.clone();
        async move {
            let s = uri.to_string();
            seen_req.lock().unwrap().push(s.clone());
            if s.contains("raw.invalid") {
                (StatusCode::OK, tampered)
            } else {
                (StatusCode::OK, valid_script)
            }
        }
    }));
    let proxy = Arc::new(ProxyStore::new());
    proxy
        .set(
            GLOBAL_PROXY,
            ProxyConfig {
                mode: ProxyMode::Custom,
                url: Some(format!("http://{}", listener.local_addr().unwrap())),
                ..Default::default()
            },
        )
        .unwrap();
    let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let c = client(&proxy).unwrap();
    let raw = "http://raw.invalid/acme/kit/main/one.js".to_owned();
    let opts = FetchOptions::default();
    let (body, _, _) = download_with_options_at(
        &c,
        TEST_RAW,
        TEST_API,
        &[raw],
        Some(&expected_hash),
        &opts,
        |s| Ok(s.to_owned()),
    )
    .await
    .unwrap();
    assert_eq!(body, valid_script);
    assert_eq!(seen.lock().unwrap().len(), 2);
    server.abort();
}

#[tokio::test]
async fn private_github_repo_uses_only_api_with_pat_and_supports_etag_304() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let hits = Arc::new(Mutex::new(Vec::<(String, Option<String>, Option<String>)>::new()));
    let hits_clone = hits.clone();
    let app = axum::Router::new().fallback(axum::routing::get(move |uri: Uri, headers: HeaderMap| {
        let hits_clone = hits_clone.clone();
        async move {
            let auth = headers
                .get("authorization")
                .and_then(|v| v.to_str().ok())
                .map(str::to_owned);
            let inm = headers
                .get("if-none-match")
                .and_then(|v| v.to_str().ok())
                .map(str::to_owned);
            hits_clone.lock().unwrap().push((uri.to_string(), auth.clone(), inm.clone()));
            assert_eq!(auth.as_deref(), Some("Bearer fixture_pat_value_123"));
            if uri.path().ends_with("/repos/me/secret") {
                return (
                    StatusCode::OK,
                    HeaderMap::new(),
                    r#"{"default_branch":"main"}"#.to_owned(),
                );
            }
            if inm.as_deref() == Some("\"etag-v1\"") {
                return (StatusCode::NOT_MODIFIED, HeaderMap::new(), String::new());
            }
            let mut h = HeaderMap::new();
            h.insert(ETAG, HeaderValue::from_static("\"etag-v1\""));
            (
                StatusCode::OK,
                h,
                r#"{"schemaVersion":2,"plugins":[{"id":"sec","name":"Secret","path":"sec.js"}]}"#.to_owned(),
            )
        }
    }));
    let proxy = Arc::new(ProxyStore::new());
    proxy
        .set(
            GLOBAL_PROXY,
            ProxyConfig {
                mode: ProxyMode::Custom,
                url: Some(format!("http://{}", listener.local_addr().unwrap())),
                ..Default::default()
            },
        )
        .unwrap();
    let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let c = client(&proxy).unwrap();
    let (auth, _) = registry_auth::build_auth(AuthKind::GithubPat, Some("fixture_pat_value_123"), None).unwrap();
    let opts = FetchOptions {
        auth: Some(auth.clone()),
        mirror_prefix: Some("https://mirror.example.org".into()),
        ..Default::default()
    };
    let BundleFetchOutcome::Updated(bundle) =
        fetch_bundle_at(&c, TEST_API, TEST_RAW, "me/secret", None, &opts)
            .await
            .unwrap()
    else {
        panic!("expected updated bundle");
    };
    assert_eq!(bundle.plugins.len(), 1);
    assert_eq!(bundle.etag.as_deref(), Some("\"etag-v1\""));

    let opts_304 = FetchOptions {
        auth: Some(auth),
        default_branch: Some("main".into()),
        if_none_match: Some("\"etag-v1\"".into()),
        ..Default::default()
    };
    let outcome = fetch_bundle_at(&c, TEST_API, TEST_RAW, "me/secret", None, &opts_304)
        .await
        .unwrap();
    assert!(matches!(outcome, BundleFetchOutcome::NotModified));

    // Confirm zero requests touched raw.invalid or mirror.example.org.
    for (u, _, _) in hits.lock().unwrap().iter() {
        assert!(u.starts_with(TEST_API), "unexpected host: {u}");
    }
    server.abort();
}

#[tokio::test]
async fn webdav_and_bearer_directory_registries_authenticate_and_verify_sha256() {
    let script_body = "/** @id dav-plug @name WebDAV Plug @version 1.0.0 */ globalThis.plugin = {};";
    let script_hash = crate::plugins::util_sha256_bytes(script_body.as_bytes());
    let index_body = json!({
        "schemaVersion": 2,
        "plugins": [{
            "id": "dav-plug",
            "name": "WebDAV Plug",
            "path": "plugins/dav.js",
            "version": "1.0.0",
            "sha256": script_hash
        }],
        "lives": [{
            "id": "dav-live",
            "name": "Private Live",
            "kind": "m3u",
            "path": "lives/private.m3u"
        }]
    })
    .to_string();

    let expected_basic = format!("Basic {}", crate::csp::shared::b64_encode(b"alice:pass123"));
    let expected_basic_srv = expected_basic.clone();
    let idx_srv = index_body.clone();
    let script_srv = script_body.to_owned();

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let app = axum::Router::new().fallback(axum::routing::get(move |uri: Uri, headers: HeaderMap| {
        let expected_basic_srv = expected_basic_srv.clone();
        let idx_srv = idx_srv.clone();
        let script_srv = script_srv.clone();
        async move {
            let auth = headers.get("authorization").and_then(|v| v.to_str().ok());
            if auth != Some(expected_basic_srv.as_str()) {
                return (StatusCode::UNAUTHORIZED, String::new());
            }
            match uri.path() {
                "/private/sourin-index.json" => (StatusCode::OK, idx_srv),
                "/private/plugins/dav.js" => (StatusCode::OK, script_srv),
                _ => (StatusCode::NOT_FOUND, String::new()),
            }
        }
    }));
    let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });

    let proxy = ProxyStore::new();
    let c = client(&proxy).unwrap();
    let (auth, _) =
        registry_auth::build_auth(AuthKind::WebdavBasic, Some("pass123"), Some("alice")).unwrap();
    let opts = FetchOptions {
        auth: Some(auth.clone()),
        mirror_prefix: Some("https://mirror.example.org".into()),
        ..Default::default()
    };

    let dir_url = format!("http://{addr}/private");
    let BundleFetchOutcome::Updated(bundle) =
        fetch_bundle_at(&c, TEST_API, TEST_RAW, &dir_url, None, &opts)
            .await
            .unwrap()
    else {
        panic!("expected updated bundle");
    };
    assert_eq!(bundle.plugins.len(), 1);
    assert_eq!(bundle.lives.len(), 1);
    assert_eq!(bundle.plugins[0].url, format!("http://{addr}/private/plugins/dav.js"));

    let (downloaded, _, _) = download_with_options_at(
        &c,
        TEST_RAW,
        TEST_API,
        std::slice::from_ref(&bundle.plugins[0].url),
        Some(&script_hash),
        &opts,
        |s| Ok(s.to_owned()),
    )
    .await
    .unwrap();
    assert_eq!(downloaded, script_body);

    // Wrong sha256 must be rejected.
    let bad_hash = "0".repeat(64);
    assert!(download_with_options_at(
        &c,
        TEST_RAW,
        TEST_API,
        std::slice::from_ref(&bundle.plugins[0].url),
        Some(&bad_hash),
        &opts,
        |s| Ok(s.to_owned()),
    )
    .await
    .is_err());

    // BearerHeader auth validates HTTPS directory target cleanly.
    let (bearer_auth, _) =
        registry_auth::build_auth(AuthKind::BearerHeader, Some("secret_bearer_1"), None).unwrap();
    assert!(file_url_for_auth("https://private.example.org/pack/a.js", &bearer_auth).is_ok());
    assert!(file_url_for_auth("https://private.example.org/pack/a.js?token=1", &bearer_auth).is_err());

    server.abort();
}

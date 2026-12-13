//! These tests observe proxy HTTP requests and persisted results, not selection helpers.
use super::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

async fn proxy(
    route: impl Fn(&str) -> Value + Send + Sync + 'static,
) -> (String, Arc<Mutex<Vec<String>>>, tokio::task::JoinHandle<()>) {
    proxy_with_status(move |url| (200, route(url).to_string())).await
}

async fn proxy_with_status(
    route: impl Fn(&str) -> (u16, String) + Send + Sync + 'static,
) -> (String, Arc<Mutex<Vec<String>>>, tokio::task::JoinHandle<()>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let requests = Arc::new(Mutex::new(Vec::new()));
    let hits = requests.clone();
    let route = Arc::new(route);
    let server = tokio::spawn(async move {
        while let Ok((mut socket, _)) = listener.accept().await {
            let route = route.clone();
            let hits = hits.clone();
            tokio::spawn(async move {
                let mut bytes = vec![0; 16384];
                let count = socket.read(&mut bytes).await.unwrap();
                let request = String::from_utf8_lossy(&bytes[..count]);
                let target = request
                    .lines()
                    .next()
                    .unwrap()
                    .split_whitespace()
                    .nth(1)
                    .unwrap();
                hits.lock().unwrap().push(target.to_owned());
                let (status, body) = route(target);
                let response = format!(
                    "HTTP/1.1 {status} Fixture\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                socket.write_all(response.as_bytes()).await.unwrap();
            });
        }
    });
    (url, requests, server)
}

async fn proxy_recording_authorization(
    route: impl Fn(&str) -> Value + Send + Sync + 'static,
) -> (String, Arc<Mutex<Vec<(String, bool)>>>, tokio::task::JoinHandle<()>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let requests = Arc::new(Mutex::new(Vec::new()));
    let observed = requests.clone();
    let route = Arc::new(route);
    let server = tokio::spawn(async move {
        while let Ok((mut socket, _)) = listener.accept().await {
            let observed = observed.clone();
            let route = route.clone();
            tokio::spawn(async move {
                let mut bytes = Vec::new();
                let mut chunk = [0; 4096];
                while !bytes.windows(4).any(|window| window == b"\r\n\r\n") {
                    let count = socket.read(&mut chunk).await.unwrap();
                    if count == 0 || bytes.len() + count > 16384 {
                        return;
                    }
                    bytes.extend_from_slice(&chunk[..count]);
                }
                let request = String::from_utf8_lossy(&bytes);
                let target = request.lines().next().unwrap().split_whitespace().nth(1).unwrap();
                let has_authorization = request.lines().any(|line| {
                    line.split_once(':').is_some_and(|(name, _)| name.eq_ignore_ascii_case("authorization"))
                });
                observed.lock().unwrap().push((target.to_owned(), has_authorization));
                let body = route(target).to_string();
                let response = format!(
                    "HTTP/1.1 200 Fixture\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                socket.write_all(response.as_bytes()).await.unwrap();
            });
        }
    });
    (url, requests, server)
}

fn repositories(names: &[&str]) -> Value {
    json!({"items": names.iter().map(|name| json!({"full_name":name,"default_branch":"main"})).collect::<Vec<_>>()})
}

#[tokio::test]
async fn discovery_keeps_tree_http_failure_instead_of_blaming_proxy() {
    let (proxy, _, server) = proxy_with_status(|url| {
        if url.contains("/search/repositories") {
            (200, repositories(&["fixture/public-config"]).to_string())
        } else {
            (403, r#"{"message":"not exposed"}"#.into())
        }
    }).await;
    let result = collect(&strict_client(&proxy).unwrap(), "http://github.invalid", "http://raw.invalid").await;
    assert_eq!(result.err().unwrap(), "HTTP 403");
    server.abort();
}

#[tokio::test]
async fn authenticated_discovery_still_limits_search_and_tree_fetches_to_public_repositories() {
    let (proxy, hits, server) = proxy(|url| {
        if url.contains("/search/repositories") {
            json!({"items":[
                {"full_name":"fixture/private-config","default_branch":"main","private":true},
                {"full_name":"fixture/public-config","default_branch":"main","private":false}
            ]})
        } else if url.contains("/git/trees/") {
            tree(1)
        } else if url.ends_with("config0.json") {
            catalog("http://content.invalid/api")
        } else {
            valid_catalog()
        }
    }).await;
    let token = token::authorization("fixture_token").unwrap();
    let result = collect_authenticated(&strict_client(&proxy).unwrap(), None,
        "http://github.invalid", "http://raw.invalid", Some(&token)).await.unwrap();
    assert_eq!(result.coverage.repositories, 1);
    let requests = hits.lock().unwrap();
    assert!(!requests.iter().any(|url| url.contains("private-config")));
    for url in requests.iter().filter(|url| url.contains("/search/repositories")) {
        let parsed = reqwest::Url::parse(url).unwrap();
        assert!(parsed.query_pairs().any(|(key, value)| key == "q" && value.contains("is:public")));
    }
    server.abort();
}

fn tree(count: usize) -> Value {
    json!({"tree": (0..count).map(|i| json!({"type":"blob","path":format!("config{i}.json"),"size":500})).collect::<Vec<_>>()})
}

fn catalog(api: &str) -> Value {
    json!({"sites":[{"key":"native","name":"Synthetic native","type":1,"api":api}]})
}

fn valid_catalog() -> Value {
    json!({"class":[{"type_id":"1","type_name":"Examples"}],"list":[{"vod_id":"1","vod_name":"Example"}],"total":1})
}

#[tokio::test]
async fn scan_falls_back_to_anonymous_requests_when_keyring_read_fails() {
    let state = tests::fixture().await;
    let (proxy, requests, server) = proxy_recording_authorization(|url| {
        if url.contains("/search/repositories") {
            repositories(&["fixture/anonymous-config"])
        } else if url.contains("/git/trees/") {
            tree(1)
        } else if url.contains("raw.invalid") {
            catalog("http://content.invalid/api")
        } else if url.contains("ac=list") {
            json!({"class":[{"type_id":"1","type_name":"Examples"}]})
        } else if url.contains("ac=videolist") {
            json!({"list":[{"vod_id":"1","vod_name":"Example"}],"total":1})
        } else {
            panic!("unexpected discovery request: {url}");
        }
    }).await;
    configure(&state, &proxy, false).unwrap();

    let result = scan_at_with_token(
        &state,
        "http://github.invalid",
        "http://raw.invalid",
        || Err("无法读取 GitHub Token，请检查系统凭据库".into()),
    )
    .await
    .unwrap();

    assert_eq!(result["coverage"]["repositories"], 1);
    assert_eq!(result["coverage"]["configurations"], 1);
    assert_eq!(result["candidates"][0]["status"], "ready");
    assert_eq!(result["candidates"][0]["repository"], "fixture/anonymous-config");
    let requests = requests.lock().unwrap();
    assert_eq!(requests.len(), 7, "search, tree, raw config, and both catalog probes must run");
    assert_eq!(requests.iter().filter(|(target, _)| target.contains("/search/repositories")).count(), 3);
    assert_eq!(requests.iter().filter(|(target, _)| target.contains("/git/trees/")).count(), 1);
    assert_eq!(requests.iter().filter(|(target, _)| target.contains("raw.invalid")).count(), 1);
    assert_eq!(requests.iter().filter(|(target, _)| target.contains("ac=list")).count(), 1);
    assert_eq!(requests.iter().filter(|(target, _)| target.contains("ac=videolist")).count(), 1);
    assert!(requests.iter().all(|(_, present)| !present), "anonymous scan sent Authorization");
    server.abort();
}

#[tokio::test]
async fn pasted_catalogue_must_not_reuse_an_installed_discovery_id() {
    let state = tests::fixture().await;
    let original = "http://original.invalid/api";
    let pasted = "http://pasted.invalid/api";
    let (proxy, _, server) = proxy(move |url| {
        if url.contains("/search/repositories") {
            repositories(&["fixture/original"])
        } else if url.contains("/git/trees/") {
            tree(1)
        } else if url.contains("raw.invalid") {
            catalog(original)
        } else {
            valid_catalog()
        }
    }).await;
    configure(&state, &proxy, false).unwrap();
    let scan = scan_at(&state, "http://github.invalid", "http://raw.invalid").await.unwrap();
    let candidate = scan["candidates"][0]["id"].as_str().unwrap();
    let installed = enable(&state, candidate).await.unwrap();
    let github_id = installed["candidates"][0]["providerId"].as_str().unwrap();
    crate::commands_provider::set_enabled_persisted(&state, github_id, false).unwrap();

    // Same site key and protocol, different installation channel and endpoint.
    let mut config = catalog(pasted);
    let imported = tvbox::import_tvbox_config(&state, &config.to_string()).await.unwrap();
    let local_id = imported["imported"][0]["id"].as_str().unwrap();
    assert_ne!(local_id, github_id, "paste overwrote the GitHub installation");
    crate::commands_provider::set_enabled_persisted(&state, local_id, true).unwrap();
    config["sites"][0]["name"] = json!("Enabled pasted source");
    let enabled_reimport = tvbox::import_tvbox_config(&state, &config.to_string()).await.unwrap();
    assert_eq!(enabled_reimport["imported"][0]["id"], local_id);
    let disabled = crate::commands::load_disabled(&state.data_dir);
    assert!(disabled.iter().any(|p| p == github_id));
    assert!(!disabled.iter().any(|p| p == local_id));

    crate::commands_provider::set_enabled_persisted(&state, local_id, false).unwrap();
    config["sites"][0]["name"] = json!("Renamed pasted source");
    let renamed = tvbox::import_tvbox_config(&state, &config.to_string()).await.unwrap();
    assert_eq!(renamed["imported"][0]["id"], local_id);
    assert!(crate::commands::load_disabled(&state.data_dir).iter().any(|p| p == local_id));
    crate::commands_provider::set_enabled_persisted(&state, github_id, true).unwrap();

    let dir = state.data_dir.clone();
    drop(state);
    server.abort();
    let reopened = AppState::bootstrap(dir).await.unwrap();
    let disabled = crate::commands::load_disabled(&reopened.data_dir);
    for (id, api, expected_disabled) in [(github_id, original, false), (local_id, pasted, true)] {
        let meta = tvbox::read_tvbox_meta(&reopened.data_dir, id).unwrap();
        assert_eq!(meta.api, tvbox::normalize_api_url(api));
        assert_eq!(disabled.iter().any(|p| p == id), expected_disabled, "{id}");
    }
    let status = status(&reopened).unwrap();
    assert_eq!(status["candidates"][0]["providerId"], github_id);
    assert_eq!(status["candidates"][0]["repository"], "fixture/original");
}

#[tokio::test]
async fn recorded_repository_and_directory_sampling_reaches_later_configuration() {
    let snapshot: Value = serde_json::from_str(include_str!(
        "../tests/fixtures/discovery-sampling-20261208.json")).unwrap();
    let expected_heads: Vec<_> = snapshot["queries"].as_array().unwrap().iter().take(2)
        .map(|q| q["items"][0]["full_name"].as_str().unwrap().to_string()).collect();
    let (proxy, hits, server) = proxy(move |url| {
        if url.contains("/search/repositories") {
            let parsed = reqwest::Url::parse(url).unwrap();
            let query = parsed.query_pairs().find(|(key, _)| key == "q").unwrap().1;
            if query.starts_with("topic:") {
                snapshot["queries"][0].clone()
            } else if query.contains("xbpq") {
                repositories(&[
                    "fixture/xbpq-0", "fixture/xbpq-1", "fixture/xbpq-2", "fixture/xbpq-3",
                    "fixture/xbpq-4", "fixture/xbpq-5", "fixture/xbpq-6", "fixture/xbpq-7",
                ])
            } else {
                snapshot["queries"][1].clone()
            }
        } else if url.contains("/git/trees/") {
            tree(6)
        } else if url.contains("raw.invalid") {
            let parsed = reqwest::Url::parse(url).unwrap();
            let repository = parsed.path_segments().unwrap().take(2).collect::<Vec<_>>().join("/");
            catalog(&format!("http://content.invalid/{repository}/api"))
        } else { valid_catalog() }
    }).await;
    let result = collect(&strict_client(&proxy).unwrap(), "http://github.invalid", "http://raw.invalid")
        .await.unwrap();
    for repository in expected_heads {
        assert!(result.candidates.iter().any(|c| c.repository == repository && c.status == "ready"),
            "Leading retained cohort candidate lost: {repository}");
    }
    let requests = hits.lock().unwrap();
    assert_eq!(requests.iter().filter(|url| url.contains("/search/repositories")).count(), 3);
    assert_eq!(requests.iter().filter(|url| url.contains("/git/trees/")).count(), 12);
    assert_eq!(requests.iter().filter(|url| url.contains("raw.invalid")).count(), 48);
    server.abort();
}

#[tokio::test]
async fn xbpq_search_replaces_python_cohort_without_changing_request_or_repository_caps() {
    let (proxy, hits, server) = proxy(|url| {
        if url.contains("/search/repositories") {
            let parsed = reqwest::Url::parse(url).unwrap();
            let query = parsed.query_pairs().find(|(key, _)| key == "q").unwrap().1;
            let prefix = if query.starts_with("topic:") {
                "topic"
            } else if query.contains("xbpq") {
                "xbpq"
            } else if query.contains("language:Python") {
                "python"
            } else {
                "broad"
            };
            json!({"items": (0..8).map(|index| {
                let name = if prefix == "xbpq" && index == 0 {
                    "fixture/topic-0".to_owned()
                } else {
                    format!("fixture/{prefix}-{index}")
                };
                json!({"full_name": name, "default_branch": "main"})
            }).collect::<Vec<_>>()})
        } else if url.contains("/git/trees/") {
            tree(6)
        } else if url.contains("raw.invalid") {
            let parsed = reqwest::Url::parse(url).unwrap();
            let repository = parsed.path_segments().unwrap().take(2).collect::<Vec<_>>().join("/");
            json!({"sites": (0..4).map(|index| json!({
                "key": format!("rule-{index}"),
                "name": "Synthetic XBPQ rule",
                "type": 3,
                "api": "csp_UnseenBoundary",
                "ext": format!("https://rules.invalid/{repository}/{index}.json")
            })).collect::<Vec<_>>()})
        } else if url.contains("rules.invalid") {
            json!({})
        } else {
            valid_catalog()
        }
    }).await;
    let result = collect(&strict_client(&proxy).unwrap(), "http://github.invalid", "http://raw.invalid")
        .await.unwrap();
    assert_eq!(result.coverage.repositories, MAX_REPOSITORIES);
    assert_eq!(result.coverage.configurations, MAX_CONFIGS);
    let requests = hits.lock().unwrap();
    let searches: Vec<_> = requests.iter().filter(|url| url.contains("/search/repositories")).collect();
    assert_eq!(searches.len(), 3);
    let expected_queries = [
        "topic:tvbox archived:false is:public",
        "tvbox in:name,description archived:false is:public",
        "xbpq in:name,description archived:false is:public",
    ];
    for request in &searches {
        let parsed = reqwest::Url::parse(request)
            .or_else(|_| reqwest::Url::parse(&format!("http://github.invalid{request}")))
            .unwrap();
        let pairs: HashMap<_, _> = parsed.query_pairs().into_owned().collect();
        assert!(expected_queries.contains(&pairs.get("q").unwrap().as_str()));
        assert_eq!(pairs.get("per_page").map(String::as_str), Some("8"));
    }
    for query in expected_queries {
        assert!(searches.iter().any(|request| {
            reqwest::Url::parse(request)
                .or_else(|_| reqwest::Url::parse(&format!("http://github.invalid{request}")))
                .unwrap()
                .query_pairs().any(|(key, value)| key == "q" && value == query)
        }), "missing query cohort: {query}");
    }
    let trees: Vec<_> = requests.iter().filter(|url| url.contains("/git/trees/")).collect();
    assert_eq!(trees.len(), MAX_REPOSITORIES);
    assert_eq!(trees.iter().copied().collect::<HashSet<_>>().len(), MAX_REPOSITORIES,
        "overlapping cohorts must not fetch a repository twice");
    for (prefix, expected) in [("topic", 5), ("broad", 4), ("xbpq", 3)] {
        let count = trees.iter().filter(|url| url.contains(&format!("/fixture/{prefix}-"))).count();
        assert_eq!(count, expected, "unexpected interleaving for {prefix}");
    }
    assert_eq!(requests.iter().filter(|url| url.contains("raw.invalid")).count(), MAX_CONFIGS);
    assert_eq!(requests.iter().filter(|url| url.contains("rules.invalid")).count(), MAX_XBPQ_RULES);
    assert_eq!(result.coverage.configurations, MAX_CONFIGS);
    server.abort();
}

#[test]
fn recorded_index_sampling_reaches_later_links_without_duplicates() {
    let snapshot: Value = serde_json::from_str(include_str!(
        "../tests/fixtures/discovery-sampling-20261208.json")).unwrap();
    let root = reqwest::Url::parse("https://raw.githubusercontent.com/DodgeZhang/tvbox/main/").unwrap();
    let children = index_children(&snapshot["index"], &format!("{root}tvboxdx.json"), &root);
    assert_eq!(children.len(), 18);
    let selected: Vec<_> = edge_order(children).into_iter().take(MAX_INDEX_CHILDREN).collect();
    assert_eq!(selected.len(), 12);
    assert!(selected.iter().any(|url| url.ends_with("/haitun/ht.json")));
    assert!(selected.iter().any(|url| url.ends_with("/fantaiying/fty.json")));
}

#[tokio::test]
async fn repository_rotation_reopens_after_empty_rules_and_retries_failed_selection() {
    let failed = Arc::new(AtomicBool::new(false));
    let fail = failed.clone();
    let (proxy, hits, server) = proxy_with_status(move |url| {
        let parsed = reqwest::Url::parse(url).unwrap();
        if parsed.path() == "/search/repositories" {
            if fail.load(Ordering::Relaxed) { return (502, String::new()); }
            let params: HashMap<_, _> = parsed.query_pairs().into_owned().collect();
            let group = params["q"].split_whitespace().next().unwrap().replace(':', "-");
            let count = params["per_page"].parse::<usize>().unwrap();
            let body = json!({"items": (1..=count).map(|i| json!({
                "full_name":format!("fixture/{group}-{i}"), "default_branch":"main",
                "description":"x".repeat(6144)
            })).collect::<Vec<_>>()}).to_string();
            assert!(body.len() < MAX_BYTES);
            (200, body)
        } else if url.contains("/git/trees/") {
            (200, tree(6).to_string())
        } else {
            assert_eq!(parsed.host_str(), Some("raw.invalid"));
            (200, json!({"sites":[]}).to_string())
        }
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy, false).unwrap();
    let dir = state.data_dir.clone();
    let old = std::fs::read(dir.join(FILE)).unwrap();
    assert!(serde_json::from_slice::<Value>(&old).unwrap().get("repositoryRound").is_none());
    assert!(status(&state).unwrap().get("repositoryRound").is_none());
    assert_eq!(std::fs::read(dir.join(FILE)).unwrap(), old);
    let scan = |state: Arc<AppState>| async move {
        scan_at_with_token(&state, "http://github.invalid", "http://raw.invalid", || Ok(None)).await.unwrap()
    };
    let verify = |page_size: usize, selected: usize| {
        let requests = std::mem::take(&mut *hits.lock().unwrap());
        let searches = requests.iter().filter(|url| url.contains("/search/repositories")).collect::<Vec<_>>();
        assert_eq!(searches.len(), 3);
        assert!(searches.iter().all(|url| url.ends_with(&format!("per_page={page_size}"))));
        let trees = requests.iter().filter(|url| url.contains("/git/trees/")).collect::<HashSet<_>>();
        assert_eq!(trees.len(), 12);
        for (group, middle) in [("topic-tvbox", 2), ("tvbox", 4), ("xbpq", 2)] {
            for rank in [1, 8, middle, selected] {
                let path = format!("/repos/fixture/{group}-{rank}/git/trees/main?");
                assert!(trees.iter().any(|url| url.contains(&path)), "missing {path}");
            }
        }
        assert_eq!(requests.iter().filter(|url| url.contains("raw.invalid")).count(), 48);
        assert_eq!(requests.len(), 3 + 12 + 48);
    };
    let first = scan(state).await;
    assert_eq!(first["repositoryRound"], 1);
    assert_eq!(first["xbpqRuleRound"], 0);
    verify(8, 7);
    let restored = AppState::bootstrap(dir).await.unwrap();
    assert_eq!(status(&restored).unwrap()["repositoryRound"], 1);
    failed.store(true, Ordering::Relaxed);
    let error = scan(restored.clone()).await;
    assert_eq!(error["repositoryRound"], 1);
    assert_eq!(error["xbpqRuleRound"], 0);
    assert!(error["lastError"].as_str().unwrap().contains("502"));
    assert_eq!(std::mem::take(&mut *hits.lock().unwrap()).len(), 3);
    failed.store(false, Ordering::Relaxed);
    for (round, rank) in [(2, 9), (3, 17), (4, 25)] {
        let result = scan(restored.clone()).await;
        assert_eq!(result["repositoryRound"], round);
        assert_eq!(result["xbpqRuleRound"], 0);
        verify(32, rank);
    }
    server.abort();
}

#[tokio::test]
async fn root_config_rotation_reaches_the_sixth_file_and_validates_its_remote_rule() {
    const LAST: &str = "http://raw.invalid/fixture/xbpq-3/main/config5.json";
    const RULE: &str = "http://rules.invalid/catalogue.json";
    const PAGE: &str = "http://catalogue.invalid/items/1";
    let (proxy, hits, server) = proxy_with_status(|url| {
        let body = if url.contains("/search/repositories") {
            let group = if url.contains("topic%3A") { "topic" } else if url.contains("xbpq") { "xbpq" } else { "broad" };
            json!({"items": (0..4).map(|i| json!({
                "full_name":format!("fixture/{group}-{i}"), "default_branch":"main"
            })).collect::<Vec<_>>()})
        } else if url.contains("/git/trees/") {
            tree(6)
        } else if url == LAST {
            json!({"sites":[{"key":"sixth", "type":3, "api":format!("csp_{}", Xbpq::CLASS), "ext":RULE}]})
        } else if url.starts_with("http://raw.invalid/") {
            json!({"sites":[]})
        } else if url == RULE {
            json!({"分类":"Examples$1", "分类url":"http://catalogue.invalid/items/{cateId}",
                "数组":"<row>&&</row>", "链接":"ID:&&;", "标题":"Title:&&;"})
        } else if url == PAGE {
            return (200, "<row>ID:123;Title:Example;</row>".into());
        } else {
            return (404, "unexpected request".into());
        };
        (200, body.to_string())
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy, false).unwrap();
    for round in 0..3 {
        let result = scan_at_with_token(&state, "http://github.invalid", "http://raw.invalid", || Ok(None)).await.unwrap();
        assert_eq!(result["repositoryRound"], round + 1);
        assert_eq!(result["coverage"]["repositories"], 12);
        assert_eq!(result["coverage"]["configurations"], 48);
        let requests = std::mem::take(&mut *hits.lock().unwrap());
        assert_eq!(requests.iter().filter(|url| url.contains("/search/repositories")).count(), 3);
        assert_eq!(requests.iter().filter(|url| url.contains("/git/trees/")).count(), 12);
        assert_eq!(requests.iter().filter(|url| url.starts_with("http://raw.invalid/")).count(), 48);
        for group in ["topic", "broad", "xbpq"] {
            for i in 0..4 {
                let root = format!("http://raw.invalid/fixture/{group}-{i}/main/");
                let mut fetched: Vec<_> = requests.iter().filter_map(|url| url.strip_prefix(&root)).collect();
                fetched.sort_unstable();
                let tail = format!("config{}.json", 3 + round);
                assert_eq!(fetched, ["config0.json", "config1.json", "config2.json", &tail], "{root} round {round}");
            }
        }
        let rows = result["candidates"].as_array().unwrap();
        if round < 2 {
            assert!(rows.is_empty());
            assert_eq!(result["xbpqRuleRound"], 0);
            assert_eq!(requests.len(), 3 + 12 + 48);
        } else {
            assert_eq!(result["xbpqRuleRound"], 1);
            assert_eq!(rows.len(), 1);
            assert_eq!(rows[0]["configUrl"], LAST);
            assert_eq!(rows[0]["ruleUrl"], RULE);
            assert_eq!(rows[0]["status"], "ready");
            assert_eq!(requests.iter().filter(|url| *url == RULE).count(), 1);
            assert_eq!(requests.iter().filter(|url| *url == PAGE).count(), 2);
            assert_eq!(requests.len(), 3 + 12 + 48 + 1 + 2);
        }
    }
    server.abort();
}

#[tokio::test]
async fn root_config_rotation_keeps_unsaturated_repository_in_rank_order() {
    let (proxy, hits, server) = proxy(|url| {
        if url.contains("/search/repositories") {
            repositories(&["fixture/single"])
        } else if url.contains("/git/trees/") {
            tree(6)
        } else if let Some(path) = url.strip_prefix("http://raw.invalid/fixture/single/main/") {
            catalog(&format!("http://content.invalid/{path}/api"))
        } else {
            valid_catalog()
        }
    }).await;
    let client = strict_client(&proxy).unwrap();
    let expected: Vec<_> = (0..6).map(|i| format!("http://raw.invalid/fixture/single/main/config{i}.json")).collect();
    for round in [0, 1, 2] {
        let result = collect_round(&client, None, "http://github.invalid", "http://raw.invalid",
            round, None, 0, &mut RuleChecks::default()).await.unwrap();
        let requests = std::mem::take(&mut *hits.lock().unwrap());
        let mut roots: Vec<_> = requests.iter().filter(|url| url.starts_with("http://raw.invalid/")).collect();
        roots.sort_unstable();
        assert_eq!(roots, expected.iter().collect::<Vec<_>>());
        // Downloads run concurrently; candidate order reflects configuration priority, not arrival order.
        assert_eq!(result.candidates.iter().map(|c| &c.config_url).collect::<Vec<_>>(), expected.iter().collect::<Vec<_>>());
    }
    server.abort();
}

#[tokio::test]
async fn repository_rotation_backfills_short_duplicate_and_invalid_cohorts() {
    let (proxy, hits, server) = proxy(|url| {
        if url.contains("/search/repositories") {
            if url.contains("topic%3A") { return repositories(&["fixture/shared"]); }
            if url.contains("xbpq") { return repositories(&[]); }
            let mut rows = vec![
                json!({"full_name":"fixture/SHARED","default_branch":"main"}),
                json!({"full_name":"fixture/private","default_branch":"main","private":true}),
                json!({"full_name":"fixture/missing"}),
                json!({"full_name":"fixture/blank","default_branch":" "}),
                json!({"full_name":"fixture/..","default_branch":"main"}),
                json!({"full_name":"a/b/c","default_branch":"main"}),
            ];
            rows.extend((0..15).map(|i|json!({"full_name":format!("fixture/valid{i}"),"default_branch":"main"})));
            json!({"items":rows})
        } else {
            tree(0)
        }
    }).await;
    let state = tests::fixture().await;
    configure(&state, &proxy, false).unwrap();
    edit(&state.data_dir, |s| s.repository_round = 1).unwrap();
    let result = scan_at_with_token(&state, "http://github.invalid", "http://raw.invalid", || Ok(None)).await.unwrap();
    assert_eq!(result["coverage"]["repositories"], 12);
    let requests = hits.lock().unwrap();
    assert_eq!(requests.len(), 15);
    let trees = requests.iter().filter(|url| url.contains("/git/trees/")).map(|url|url.to_ascii_lowercase()).collect::<HashSet<_>>();
    assert_eq!(trees.len(), 12);
    assert_eq!(trees.iter().filter(|url|url.contains("/fixture/shared/")).count(), 1);
    assert_eq!(trees.iter().filter(|url|url.contains("/fixture/valid")).count(), 11);
    server.abort();
}

#[tokio::test]
async fn coverage_samples_midrank_repository_and_later_root_json() {
    let (proxy, hits, server) = proxy(|url| {
        if url.contains("/search/repositories") {
            let parsed = reqwest::Url::parse(url).unwrap();
            let query = parsed.query_pairs().find(|(key, _)| key == "q").unwrap().1;
            if query.starts_with("topic:") {
                repositories(&["fixture/r1", "fixture/r2", "fixture/r3", "fixture/r4"])
            } else if query.contains("language:Python") {
                repositories(&["fixture/p1", "fixture/p2", "fixture/p3", "fixture/p4"])
            } else {
                repositories(&["fixture/s1", "fixture/s2", "fixture/s3", "fixture/midpoint",
                    "fixture/s5", "fixture/s6", "fixture/s7", "fixture/s8"])
            }
        } else if url.contains("/fixture/midpoint/git/trees/") {
            // A plain filename at position six falls between the evenly spaced picks.
            let paths = ["a.txt", "b.txt", "c.txt", "d.txt", "ee.txt", "zz.json", "longer-list.txt"];
            let files: Vec<_> = paths.into_iter()
                .map(|path| json!({"type":"blob", "path":path, "size":500})).collect();
            json!({"tree": files})
        } else if url.contains("/git/trees/") {
            tree(6)
        } else if url.ends_with("/fixture/midpoint/main/zz.json") {
            catalog("http://content.invalid/midpoint/api")
        } else if url.contains("raw.invalid") {
            json!({"assets": []})
        } else {
            valid_catalog()
        }
    }).await;
    let result = collect(&strict_client(&proxy).unwrap(), "http://github.invalid", "http://raw.invalid")
        .await.unwrap();
    assert!(result.candidates.iter().any(|candidate| candidate.repository == "fixture/midpoint"
        && candidate.config_url.ends_with("/zz.json") && candidate.status == "ready"));
    let requests = hits.lock().unwrap();
    assert_eq!(requests.iter().filter(|url| url.contains("/git/trees/")).count(), 12);
    assert_eq!(requests.iter().filter(|url| url.contains("raw.invalid")).count(), 48);
    assert_eq!(requests.iter().filter(|url| url.contains("raw.invalid/fixture/midpoint/")).count(), 4);
    assert!(requests.iter().any(|url| url.ends_with("/fixture/midpoint/main/a.txt")));
    server.abort();
}

#[tokio::test]
async fn recorded_index_tail_is_fetched_by_the_bounded_collection_pipeline() {
    let snapshot: Value = serde_json::from_str(include_str!(
        "../tests/fixtures/discovery-sampling-20261208.json")).unwrap();
    let root = reqwest::Url::parse("https://raw.githubusercontent.com/DodgeZhang/tvbox/main/").unwrap();
    let urls: Vec<_> = index_children(&snapshot["index"], &format!("{root}tvboxdx.json"), &root)
        .into_iter().map(|url| url.replace("https://raw.githubusercontent.com", "http://raw.invalid"))
        .collect();
    let (proxy, hits, server) = proxy(move |url| {
        if url.contains("/search/repositories") {
            repositories(&["DodgeZhang/tvbox"])
        } else if url.contains("/git/trees/") {
            json!({"tree":[{"type":"blob", "path":"tvboxdx.json", "size":3364}]})
        } else if url.ends_with("/tvboxdx.json") {
            json!({"urls": urls})
        } else if url.ends_with("/haitun/ht.json") {
            catalog("http://content.invalid/api")
        } else if url.contains("raw.invalid") {
            json!({"sites": []})
        } else { valid_catalog() }
    }).await;
    let result = collect(&strict_client(&proxy).unwrap(), "http://github.invalid", "http://raw.invalid")
        .await.unwrap();
    assert!(result.candidates.iter().any(|c| c.status == "ready"
        && c.config_url.ends_with("/haitun/ht.json")));
    assert_eq!(hits.lock().unwrap().iter().filter(|url| url.contains("raw.invalid")).count(), 13);
    server.abort();
}

#[tokio::test]
async fn coverage_root_subscription_survives_nested_keyword_assets() {
    let (proxy, hits, server) = proxy(|url| {
        if url.contains("/search/repositories") {
            repositories(&["fixture/root-config"])
        } else if url.contains("/git/trees/") {
            let mut files: Vec<_> = (0..8).map(|i| {
                json!({"type":"blob", "path":format!("tvbox/assets/catalog{i}.json"), "size":500})
            }).collect();
            files.push(json!({"type":"blob", "path":"Main.JSON", "size":500}));
            json!({"tree":files})
        } else if url.ends_with("/Main.JSON") {
            catalog("http://content.invalid/api")
        } else if url.contains("raw.invalid") {
            json!({"assets":[]})
        } else {
            valid_catalog()
        }
    }).await;
    let result = collect(&strict_client(&proxy).unwrap(), "http://github.invalid", "http://raw.invalid")
        .await.unwrap();
    assert_eq!(result.coverage.configurations, 1);
    assert!(result.candidates.iter().any(|c| c.status == "ready" && c.config_url.ends_with("/Main.JSON")));
    assert_eq!(hits.lock().unwrap().iter().filter(|url| url.contains("raw.invalid")).count(), 6);
    server.abort();
}

#[tokio::test]
async fn coverage_nested_subscription_survives_root_development_files() {
    let (proxy, hits, server) = proxy(|url| {
        if url.contains("/search/repositories") {
            repositories(&["fixture/nested-config"])
        } else if url.contains("/git/trees/") {
            let files: Vec<_> = ["package.json", "package-lock.json", "CMakeLists.txt",
                "tsconfig.json", "tsconfig.app.json", "jsconfig.json", "ci-config.json",
                ".github/catalog.json", "node_modules/catalog.json", "entries/97.json"]
                .into_iter().map(|path| json!({"type":"blob", "path":path, "size":500})).collect();
            json!({"tree":files})
        } else if url.ends_with("/entries/97.json") {
            catalog("http://content.invalid/api")
        } else if url.contains("raw.invalid") {
            json!({"compilerOptions":{}})
        } else {
            valid_catalog()
        }
    }).await;
    let result = collect(&strict_client(&proxy).unwrap(), "http://github.invalid", "http://raw.invalid")
        .await.unwrap();
    assert_eq!(result.coverage.configurations, 1);
    assert!(result.candidates.iter().any(|c| c.status == "ready" && c.config_url.ends_with("/entries/97.json")));
    assert_eq!(hits.lock().unwrap().iter().filter(|url| url.contains("raw.invalid")).count(), 6);
    server.abort();
}

#[tokio::test]
async fn coverage_development_named_subscription_remains_a_fallback() {
    let (proxy, _, server) = proxy(|url| {
        if url.contains("/search/repositories") {
            repositories(&["fixture/unusual-config"])
        } else if url.contains("/git/trees/") {
            json!({"tree":[{"type":"blob", "path":"ci-config.json", "size":500}]})
        } else if url.ends_with("/ci-config.json") {
            catalog("http://content.invalid/api")
        } else {
            valid_catalog()
        }
    }).await;
    let result = collect(&strict_client(&proxy).unwrap(), "http://github.invalid", "http://raw.invalid")
        .await.unwrap();
    assert_eq!(result.candidates.len(), 1);
    assert_eq!(result.candidates[0].status, "ready");
    server.abort();
}

fn scripts() -> Value {
    json!({"sites": (0..100).map(|i| json!({"key":format!("script{i}"),"name":"Synthetic script","type":3,"api":format!("http://scripts.invalid/{i}.js")})).collect::<Vec<_>>()})
}

const CHART_ENGINE: &str = "https://raw.githubusercontent.com/qist/tvbox/94e797a1daf727c51a8a61c91388dd52a29f0057/lib/drpy2.min.js";
const CHART_RULE: &str = "https://raw.githubusercontent.com/qist/tvbox/94e797a1daf727c51a8a61c91388dd52a29f0057/js/drpy.js";

#[test]
fn pinned_chart_pair_retains_discovery_id_without_loading_scripts_or_enabling_search() {
    use crate::provider::MediaProvider;

    let repo = "P-bit-display/chiguo-tv";
    let url = "https://raw.githubusercontent.com/P-bit-display/chiguo-tv/main/tvbox/config-family.json";
    let config = json!({"sites":[{"type":3,"key":"drpy_js_豆瓣","name":"Renamed","searchable":1,
        "api":CHART_ENGINE,"ext":CHART_RULE}]});
    let (jobs, skipped, _) = tvbox::collect_sites(&config, url);
    assert!(skipped.is_empty(), "{skipped:?}");
    let [job] = jobs.as_slice() else { panic!("expected one native chart source") };
    assert_eq!(job.api, "csp_Douban");
    assert!(job.ext.is_empty() && job.rule_url.is_none());
    let configs = [(repo.to_owned(), url.to_owned(), config.clone())];
    assert!(ordered_xbpq_rule_urls(&configs, &DiscoveryRules::new()).is_empty());
    let rows = candidates_with_rules(&config, repo, url, Some(&DiscoveryRules::new()), XBPQ_RULE_BUDGET);
    let [row] = rows.as_slice() else { panic!("expected one chart candidate") };
    assert_eq!(row.id, "4d1f5edfd8c89e252afd76b4ee34b129");
    assert_eq!((&row.api, &row.ext, row.searchable), (&job.api, &job.ext, job.searchable));
    assert!(row.rule_url.is_none() && discoverable_csp(row));
    assert!(validated_message(row).contains("仅支持浏览"));
    let provider = crate::csp::provider::CspProvider::new("chart", "Chart", &row.api, &row.ext, vec![], true, false)
        .unwrap().with_searchable(row.searchable);
    assert!(!provider.manifest().capabilities.search);
    let mut duplicated = config;
    duplicated["sites"].as_array_mut().unwrap().push(json!({"type":3,"key":"other","api":"csp_Douban"}));
    assert_eq!(config_candidates(&duplicated, repo, url).len(), 1);
}

#[test]
fn pinned_chart_pair_requires_both_original_absolute_addresses() {
    let base = CHART_ENGINE.replace("lib/drpy2.min.js", "config.json");
    let original = json!({"type":3,"name":"豆瓣","api":CHART_ENGINE,"ext":CHART_RULE});
    for (field, address, relative) in [("api", CHART_ENGINE, "./lib/drpy2.min.js"), ("ext", CHART_RULE, "./js/drpy.js")] {
        for other in [
            address.replace("https://", "http://"), address.replace("/qist/", "/someone/"),
            address.replace("94e797a1", "04e797a1"), address.replace(".com/", ".com:443/"),
            format!("{address}?rev=1"), format!("{address}#fragment"), format!(" {address}"),
            relative.to_owned(),
        ] {
            let mut site = original.clone();
            site[field] = json!(other);
            assert_ne!(tvbox::site_api(&site, &base), "csp_Douban", "{site}");
        }
    }
    for kind in [json!(1), Value::Null, json!("pan_html")] {
        let mut site = original.clone();
        site["type"] = kind;
        assert_ne!(tvbox::site_api(&site, &base), "csp_Douban");
    }
    assert!(crate::csp::reference_script::native_api(CHART_ENGINE).is_none());
    assert!(crate::csp::reference_script::native_api(CHART_RULE).is_none());
}

#[tokio::test]
async fn coverage_reference_music_scripts_use_native_catalogues_and_filters() {
    let (proxy_url, hits, server) = proxy(|url| {
        if url.contains("/search/repositories") { repositories(&["fixture/music"]) }
        else if url.contains("/git/trees/") { tree(1) }
        else if url.ends_with("config0.json") {
            json!({"sites":[
                {"key":"music","type":3,"api":"https://wget.la/raw.githubusercontent.com/tushen6/Tomorrow/master/JS/tinghai.js","ext":{"api":"http://music.invalid"}},
                {"key":"artists","type":3,"api":"https://raw.githubusercontent.com/tushen6/Tomorrow/master/py/kuwo.py","ext":{"api":"http://music.invalid"}}
            ]})
        } else if url.contains("/api/pc/classify/playlist/") {
            json!({"code":200,"data":{"data":[{"id":42,"name":"Playlist"}],"total":1}})
        } else if url.contains("/api/www/artist/artistInfo") {
            json!({"code":200,"data":{"artistList":[{"id":99,"name":"Artist"}],"total":1}})
        } else { panic!("unexpected music discovery request: {url}") }
    }).await;
    let result = collect_with_proxy(&strict_client(&proxy_url).unwrap(),
        Some(reqwest::Proxy::all(&proxy_url).unwrap()), "http://github.invalid", "http://raw.invalid").await.unwrap();
    assert_eq!(result.candidates.len(), 2);
    assert!(result.candidates.iter().all(|candidate| candidate.status == "ready"));
    assert!(result.candidates.iter().any(|c| c.api == "csp_TingHai"));
    assert!(result.candidates.iter().any(|c| c.api == "csp_Kuwo"));
    assert!(hits.lock().unwrap().iter().all(|url| !url.ends_with("tinghai.js") && !url.ends_with("kuwo.py")));
    server.abort();
}

#[tokio::test]
async fn coverage_later_repository_survives_early_script_catalogs() {
    let (proxy, hits, server) = proxy(|url| {
        if url.contains("/search/repositories") {
            repositories(&["fixture/scripts", "fixture/native"])
        } else if url.contains("/git/trees/") {
            tree(3)
        } else if url.contains("/fixture/scripts/") {
            scripts()
        } else if url.contains("/fixture/native/") {
            catalog("http://content.invalid/api")
        } else {
            valid_catalog()
        }
    })
    .await;
    let result = collect(
        &strict_client(&proxy).unwrap(),
        "http://github.invalid",
        "http://raw.invalid",
    )
    .await
    .unwrap();
    assert_eq!(
        result
            .candidates
            .iter()
            .filter(|c| c.status == "ready")
            .count(),
        1
    );
    assert!(result
        .candidates
        .iter()
        .any(|c| c.repository == "fixture/native" && c.status == "ready"));
    let requests = hits.lock().unwrap();
    assert_eq!(
        requests
            .iter()
            .filter(|u| u.contains("content.invalid"))
            .count(),
        2
    );
    assert!(requests.iter().all(|u| !u.contains("scripts.invalid")));
    server.abort();
}

#[tokio::test]
async fn coverage_probes_csp_after_a_full_cms_catalogue() {
    let (proxy_url, hits, server) = proxy_with_status(|url| {
        let body = if url.contains("/search/repositories") {
            repositories(&["fixture/mixed"])
        } else if url.contains("/git/trees/") {
            tree(1)
        } else if url.ends_with("config0.json") {
            let mut sites: Vec<_> = (0..MAX_NATIVE_CANDIDATES + 5)
                .map(|i| json!({"key":format!("cms{i}"), "type":1, "api":format!("http://content.invalid/{i}")}))
                .collect();
            sites.push(json!({"key":"czsapp", "type":3, "api":"csp_Czsapp", "ext":"http://catalog.invalid"}));
            json!({"sites": sites})
        } else if url == "http://catalog.invalid/" {
            return (200, r#"<ul class="navlist"><li><a href="/hanjutv">韩剧</a></li></ul>"#.into());
        } else if url == "http://catalog.invalid/hanjutv" {
            return (200, r#"<a href="/movie/7.html"><img src="http://catalog.invalid/cover.png" alt="Example"></a>"#.into());
        } else {
            assert!(url.starts_with("http://content.invalid/"), "{url}");
            valid_catalog()
        };
        (200, body.to_string())
    }).await;
    let result = collect_with_proxy(
        &strict_client(&proxy_url).unwrap(),
        Some(reqwest::Proxy::all(&proxy_url).unwrap()),
        "http://github.invalid",
        "http://raw.invalid",
    ).await.unwrap();
    assert_eq!(result.coverage.native_candidates, MAX_NATIVE_CANDIDATES);
    assert_eq!(result.candidates.len(), MAX_NATIVE_CANDIDATES);
    assert!(result.candidates.iter().any(|c| c.api == "csp_Czsapp" && c.status == "ready"));
    assert_eq!(hits.lock().unwrap().iter().filter(|url| url.starts_with("http://catalog.invalid/")).count(), 2);
    server.abort();
}

#[tokio::test]
async fn xbpq_incomplete_selectors_do_not_crowd_out_supported_catalogues() {
    let (proxy_url, hits, server) = proxy_with_status(|url| {
        let body = if url.contains("/search/repositories") {
            repositories(&["fixture/mixed"])
        } else if url.contains("/git/trees/") {
            tree(1)
        } else if url.ends_with("config0.json") {
            let mut sites: Vec<_> = (0..MAX_NATIVE_CANDIDATES)
                .map(|i| json!({"key":format!("cms{i}"), "type":1, "api":format!("http://content.invalid/{i}")}))
                .collect();
            let api = format!("csp_{}", Xbpq::CLASS);
            sites.extend((0..RESERVED_CSP_CANDIDATES).map(|i| json!({
                "key":format!("partial{i}"), "type":3, "api":api,
                "ext":{"分类":"电影$1", "分类url":format!("http://partial.invalid/{i}/{{cateId}}"), "数组":"<row>&&</row>"}
            })));
            sites.push(json!({"key":"default", "type":3, "api":api,
                "ext":{"分类":"电影$1", "分类url":"http://default.invalid/items/{cateId}"}}));
            sites.push(json!({"key":"explicit", "type":3, "api":api,
                "ext":{"分类":"电影$1", "分类url":"http://explicit.invalid/items/{cateId}",
                    "数组":"<row>&&</row>", "链接":"ID:&&;", "副标题":"Title:&&;"}}));
            json!({"sites":sites})
        } else if url == "http://default.invalid/items/1" {
            return (200, r#"<li><a href="/movie/42" title="Example" data-original="/cover.jpg"></a><h3><a href="/movie/42">Example</a></h3></li>"#.into());
        } else if url.starts_with("http://partial.invalid/") || url == "http://explicit.invalid/items/1" {
            return (200, "<row>ID:123;Title:Explicit;</row>".into());
        } else {
            assert!(url.starts_with("http://content.invalid/"), "{url}");
            valid_catalog()
        };
        (200, body.to_string())
    }).await;
    let result = collect_with_proxy(
        &strict_client(&proxy_url).unwrap(),
        Some(reqwest::Proxy::all(&proxy_url).unwrap()),
        "http://github.invalid",
        "http://raw.invalid",
    ).await.unwrap();
    for key in ["default", "explicit"] {
        assert!(result.candidates.iter().any(|c| c.key == key && c.status == "ready"), "{key}");
    }
    let pending: Vec<_> = result.candidates.iter().filter(|c| c.key.starts_with("partial")).collect();
    assert_eq!(pending.len(), RESERVED_CSP_CANDIDATES);
    assert!(pending.iter().all(|c| c.status == "needsConfiguration" && c.message.contains("链接") && c.message.contains("标题")));
    assert_eq!(result.candidates.iter().filter(|c| c.status == "ready").count(), MAX_NATIVE_CANDIDATES);
    let requests = hits.lock().unwrap();
    assert!(!requests.iter().any(|url| url.starts_with("http://partial.invalid/")));
    assert_eq!(requests.iter().filter(|url| url.starts_with("http://content.invalid/")).count(), (MAX_NATIVE_CANDIDATES - 2) * 2);
    server.abort();
}

#[test]
fn xbpq_catalogue_preflight_keeps_shorthand_and_rejects_unusable_rules() {
    let api = format!("csp_{}", Xbpq::CLASS);
    let config = json!({"sites":[
        {"key":"shorthand", "type":3, "api":api, "ext":"分类url:https://media.invalid/{cateId},分类:电影$1"},
        {"key":"missing", "type":3, "api":api, "ext":{"分类":"电影$1"}},
        {"key":"broken", "type":3, "api":api, "ext":{"分类":"电影$1", "分类url":"https://media.invalid/{cateId}",
            "数组":"<row>&&</row>", "链接":"ID:&&;", "标题":"invalid"}}
    ]});
    let rows = config_candidates(&config, "fixture/mixed", "https://raw.invalid/config.json");
    assert_eq!(rows.len(), 3);
    assert_ne!(rows[0].status, "needsConfiguration");
    assert_eq!(rows[1].status, "needsConfiguration");
    assert!(rows[1].message.contains("分类url"));
    assert_eq!(rows[2].status, "needsConfiguration");
    assert!(rows[2].message.contains("标题"));
}

#[tokio::test]
async fn coverage_probes_distinct_csp_classes_when_cms_fills_the_budget() {
    let (proxy_url, hits, server) = proxy_with_status(|url| {
        let body = if url.contains("/search/repositories") {
            repositories(&["fixture/mixed"])
        } else if url.contains("/git/trees/") {
            tree(1)
        } else if url.ends_with("config0.json") {
            let mut sites: Vec<_> = (0..MAX_NATIVE_CANDIDATES)
                .map(|i| json!({"key":format!("cms{i}"), "type":1, "api":format!("http://content.invalid/{i}")}))
                .collect();
            sites.extend((0..8).map(|i| json!({"key":format!("czs{i}"), "type":3,
                "api":"csp_Czsapp", "ext":format!("http://catalog{i}.invalid")})));
            sites.push(json!({"key":"seed", "type":3, "api":"csp_SeedHub", "ext":{"site":"http://seed.invalid"}}));
            json!({"sites": sites})
        } else if url == "http://seed.invalid/" {
            return (200, r#"<a href="/categories/1/movies/">电影</a><div class="cover-container"><div class="cover"><a title="Fixture" href="/movies/42/">Fixture</a></div></div>"#.into());
        } else if url == "http://seed.invalid/categories/1/movies/?page=1" {
            return (200, r#"<div class="cover-container"><div class="cover"><a title="Fixture" href="/movies/42/">Fixture</a></div></div>"#.into());
        } else if url.ends_with(".invalid/hanjutv") {
            return (200, r#"<a href="/movie/7.html"><img src="http://catalog0.invalid/cover.png" alt="Example"></a>"#.into());
        } else if url.starts_with("http://catalog") {
            return (200, r#"<ul class="navlist"><li><a href="/hanjutv">韩剧</a></li></ul>"#.into());
        } else {
            assert!(url.starts_with("http://content.invalid/"), "{url}");
            valid_catalog()
        };
        (200, body.to_string())
    }).await;
    let result = collect_with_proxy(
        &strict_client(&proxy_url).unwrap(),
        Some(reqwest::Proxy::all(&proxy_url).unwrap()),
        "http://github.invalid",
        "http://raw.invalid",
    ).await.unwrap();
    assert_eq!(result.coverage.native_candidates, MAX_NATIVE_CANDIDATES);
    assert!(result.candidates.iter().any(|c| c.key == "seed" && c.status == "ready"));
    assert!(result.candidates.iter().any(|c| c.key == "czs0" && c.status == "ready"));
    assert!(result.candidates.iter().any(|c| c.key == "cms0" && c.status == "ready"));
    let requests = hits.lock().unwrap();
    let content_requests = requests.iter().filter(|url| {
        url.starts_with("http://content.invalid/") || url.starts_with("http://catalog")
            || url.starts_with("http://seed.invalid/")
    }).count();
    assert_eq!(content_requests, MAX_NATIVE_CANDIDATES * 2);
    server.abort();
}

#[tokio::test]
async fn coverage_probes_csp_classes_beyond_half_the_native_budget() {
    let sites = [
        ("Czsapp", json!("http://czs.invalid")),
        ("SeedHub", json!({"site":"http://seed.invalid"})),
        ("App99", json!("http://app99.invalid")),
        ("Qiwei", json!("http://qiwei.invalid")),
        ("GuiGui", json!("http://guigui.invalid")),
        ("QuPanSo", json!("http://qupan.invalid")),
        ("FirstAid", json!(null)),
        ("AppGet", json!({"site":"http://appget.invalid","dataKey":"0123456789abcdef","dataIv":"fedcba9876543210"})),
        ("AppRJ", json!("http://apprj.invalid")),
        ("ShortXingya", json!(null)),
        ("AList", json!({"server":"http://alist.invalid"})),
        ("Yuetingba", json!("http://audio.invalid")),
        ("WebDAV", json!({"server":"http://dav.invalid"})),
        ("4KZhinan", json!(null)),
        ("ShortQimao", json!(null)),
        ("ShortHema", json!(null)),
        ("PanBaidu", json!({"folder":"/Videos"})),
        ("Sports88", json!(null)),
        ("SportsFeiqiu", json!("http://sports.invalid")),
    ];
    let mut entries: Vec<_> = sites.iter().map(|(class, ext)| {
        json!({"key":class,"type":3,"api":format!("csp_{class}"),"ext":ext})
    }).collect();
    entries.extend((0..MAX_NATIVE_CANDIDATES).map(|i| {
        json!({"key":format!("cms{i}"),"type":1,"api":format!("http://content.invalid/{i}")})
    }));
    let config = json!({"sites":entries});
    let parsed = config_candidates(&config, "fixture/mixed", "http://raw.invalid/config0.json");
    let selectable: Vec<_> = parsed.iter().filter(|c| c.kind == Some(3)
        && native_identity(c).is_some() && c.status != "needsConfiguration")
        .map(|c| c.key.as_str()).collect();
    assert_eq!(selectable, sites.iter().map(|(class, _)| *class).collect::<Vec<_>>());

    let (proxy_url, hits, server) = proxy_with_status(move |url| {
        if url.contains("/search/repositories") {
            (200, repositories(&["fixture/mixed"]).to_string())
        } else if url.contains("/git/trees/") {
            (200, tree(1).to_string())
        } else if url.ends_with("config0.json") {
            (200, config.to_string())
        } else if url.starts_with("http://content.invalid/") {
            (200, valid_catalog().to_string())
        } else {
            (502, String::new())
        }
    }).await;
    let result = collect_with_proxy(
        &strict_client(&proxy_url).unwrap(),
        Some(reqwest::Proxy::all(&proxy_url).unwrap()),
        "http://github.invalid",
        "http://raw.invalid",
    ).await.unwrap();
    assert_eq!(result.coverage.native_candidates, MAX_NATIVE_CANDIDATES);
    assert_eq!(hits.lock().unwrap().iter().filter(|url| url.starts_with("http://sports.invalid/v220/schedule")).count(),
        1, "the nineteenth CSP class should reach catalogue validation");
    assert!(result.candidates.iter().any(|c| c.api == "csp_SportsFeiqiu"
        && c.status == "failed" && c.message.contains("HTTP 502")));
    assert_eq!(result.candidates.iter().filter(|c| c.kind == Some(1) && c.status == "ready").count(),
        MAX_NATIVE_CANDIDATES - sites.len());
    server.abort();
}

#[tokio::test]
async fn coverage_keeps_configured_csp_after_many_missing_configs() {
    let (proxy_url, hits, server) = proxy_with_status(|url| {
        let body = if url.contains("/search/repositories") {
            repositories(&["fixture/mixed"])
        } else if url.contains("/git/trees/") {
            tree(1)
        } else if url.ends_with("config0.json") {
            let mut sites: Vec<_> = (0..MAX_NATIVE_CANDIDATES + 5)
                .map(|i| json!({"key":format!("pending{i}"), "type":3, "api":"csp_PanSou", "ext":{"name":format!("distinct{i}")}}))
                .collect();
            sites.extend((0..MAX_NATIVE_CANDIDATES).map(|i| {
                json!({"key":format!("cms{i}"), "type":1, "api":format!("http://content.invalid/{i}")})
            }));
            sites.push(json!({"key":"seed", "type":3, "api":"csp_SeedHub", "ext":{"site":"http://seed.invalid"}}));
            json!({"sites": sites})
        } else if url == "http://seed.invalid/" {
            return (200, r#"<a href="/categories/1/movies/">电影</a><div class="cover-container"><div class="cover"><a title="Fixture" href="/movies/42/">Fixture</a></div></div>"#.into());
        } else if url == "http://seed.invalid/categories/1/movies/?page=1" {
            return (200, r#"<div class="cover-container"><div class="cover"><a title="Fixture" href="/movies/42/">Fixture</a></div></div>"#.into());
        } else {
            assert!(url.starts_with("http://content.invalid/"), "{url}");
            valid_catalog()
        };
        (200, body.to_string())
    }).await;
    let result = collect_with_proxy(
        &strict_client(&proxy_url).unwrap(),
        Some(reqwest::Proxy::all(&proxy_url).unwrap()),
        "http://github.invalid",
        "http://raw.invalid",
    ).await.unwrap();
    assert!(result.candidates.iter().any(|c| c.key == "seed" && c.status == "ready"));
    assert_eq!(result.candidates.iter().filter(|c| c.status == "ready").count(), MAX_NATIVE_CANDIDATES);
    let pending = result.candidates.iter().filter(|c| c.status == "needsConfiguration").count();
    assert_eq!(pending, MAX_CONFIGURATION_CANDIDATES);
    assert_eq!(result.coverage.unsupported_candidates, 0);
    let requests = hits.lock().unwrap();
    assert_eq!(requests.iter().filter(|url| url.starts_with("http://seed.invalid/")).count(), 2);
    assert_eq!(requests.iter().filter(|url| url.starts_with("http://content.invalid/")).count(), (MAX_NATIVE_CANDIDATES - 1) * 2);
    server.abort();
}

#[tokio::test]
async fn coverage_repository_without_topic_is_discovered() {
    let (proxy, hits, server) = proxy(|url| {
        if url.contains("/search/repositories") {
            if url.contains("sort=stars") {
                repositories(&["fixture/untagged"])
            } else {
                repositories(&["fixture/scripts"])
            }
        } else if url.contains("/git/trees/") {
            tree(1)
        } else if url.contains("/fixture/scripts/") {
            scripts()
        } else if url.contains("/fixture/untagged/") {
            catalog("http://content.invalid/api")
        } else {
            valid_catalog()
        }
    })
    .await;
    let result = collect(
        &strict_client(&proxy).unwrap(),
        "http://github.invalid",
        "http://raw.invalid",
    )
    .await
    .unwrap();
    assert!(result
        .candidates
        .iter()
        .any(|c| c.repository == "fixture/untagged" && c.status == "ready"));
    let requests = hits.lock().unwrap();
    assert_eq!(
        requests
            .iter()
            .filter(|u| u.contains("/search/repositories"))
            .count(),
        3
    );
    assert_eq!(
        requests
            .iter()
            .filter(|u| u.contains("/fixture/untagged/git/trees/"))
            .count(),
        1
    );
    server.abort();
}

#[tokio::test]
async fn coverage_configuration_beyond_first_three_is_read() {
    let (proxy, hits, server) = proxy(|url| {
        if url.contains("/search/repositories") {
            repositories(&["fixture/many-configs"])
        } else if url.contains("/git/trees/") {
            tree(6)
        } else if url.contains("config4.json") {
            catalog("http://content.invalid/api")
        } else if url.contains("raw.invalid") {
            scripts()
        } else {
            valid_catalog()
        }
    })
    .await;
    let result = collect(
        &strict_client(&proxy).unwrap(),
        "http://github.invalid",
        "http://raw.invalid",
    )
    .await
    .unwrap();
    assert!(result
        .candidates
        .iter()
        .any(|c| c.status == "ready" && c.config_url.ends_with("config4.json")));
    assert_eq!(
        hits.lock()
            .unwrap()
            .iter()
            .filter(|u| u.contains("raw.invalid"))
            .count(),
        6
    );
    server.abort();
}

#[tokio::test]
async fn coverage_follows_local_multi_repository_entries_to_csp() {
    let (proxy_url, hits, server) = proxy_with_status(|url| {
        let body = if url.contains("/search/repositories") {
            repositories(&["fixture/index"])
        } else if url.contains("/git/trees/") {
            json!({"tree":[{"type":"blob", "path":"入口/config.json", "size":1000}]})
        } else if url.ends_with("/config.json") {
            json!({"urls":[
                {"name":"CSP catalogue", "url":"../entries/csp.txt#one"},
                "../entries/csp.txt#two",
                "../entries/more.txt",
                "http://raw.invalid/fixture/other/main/configs/excluded.txt",
                "http://outside.invalid/configs/excluded.txt"
            ]})
        } else if url.ends_with("/entries/csp.txt") {
            json!({"sites":[{"key":"nested", "type":3, "api":"csp_Czsapp", "ext":"http://catalog.invalid"}]})
        } else if url.ends_with("/entries/more.txt") {
            json!({"urls":["./excluded.txt"]})
        } else if url == "http://catalog.invalid/" {
            return (200, r#"<ul class="navlist"><li><a href="/hanjutv">韩剧</a></li></ul>"#.into());
        } else if url == "http://catalog.invalid/hanjutv" {
            return (200, r#"<a href="/movie/7.html"><img src="http://catalog.invalid/cover.png" alt="Example"></a>"#.into());
        } else {
            return (404, String::new());
        };
        (200, body.to_string())
    }).await;
    let result = collect_with_proxy(
        &strict_client(&proxy_url).unwrap(),
        Some(reqwest::Proxy::all(&proxy_url).unwrap()),
        "http://github.invalid",
        "http://raw.invalid",
    ).await.unwrap();
    assert_eq!(result.coverage.configurations, 1);
    assert_eq!(result.coverage.skipped_configurations, 1);
    assert_eq!(result.candidates.len(), 1);
    let row = &result.candidates[0];
    assert_eq!(row.api, "csp_Czsapp");
    assert_eq!(row.status, "ready");
    assert_eq!(row.config_url, "http://raw.invalid/fixture/index/main/entries/csp.txt");
    let requests = hits.lock().unwrap();
    assert_eq!(requests.iter().filter(|url| url.ends_with("/entries/csp.txt")).count(), 1);
    assert!(requests.iter().all(|url| !url.contains("excluded.txt")));
    server.abort();
}

#[test]
fn coverage_resolves_github_mirror_indexes_to_same_branch() {
    let root = reqwest::Url::parse("https://raw.githubusercontent.com/DodgeZhang/tvbox/main/").unwrap();
    let links = json!({"urls":[
        "https://gh-proxy.org/https://raw.githubusercontent.com/DodgeZhang/tvbox/refs/heads/main/haitun/ht.json",
        "https://raw.githubusercontent.com/DodgeZhang/tvbox/refs/heads/main/dir/%E4%B9%A6.json#view",
        "https://gh-proxy.org/https://raw.githubusercontent.com/DodgeZhang/tvbox/refs/heads/other/haitun/ht.json",
        "https://gh-proxy.org/https://raw.githubusercontent.com/Other/tvbox/refs/heads/main/haitun/ht.json",
        "https://gh-proxy.org.invalid/https://raw.githubusercontent.com/DodgeZhang/tvbox/refs/heads/main/haitun/ht.json",
        "https://gh-proxy.org/https://raw.githubusercontent.com/DodgeZhang/tvbox/refs/heads/main/haitun/ht.json?token=example",
        "https://gh-proxy.org/https://raw.githubusercontent.com.invalid/DodgeZhang/tvbox/main/haitun/ht.json"
    ]});
    assert_eq!(index_children(&links, &format!("{root}tvboxdx.json"), &root), [
        "https://raw.githubusercontent.com/DodgeZhang/tvbox/main/haitun/ht.json",
        "https://raw.githubusercontent.com/DodgeZhang/tvbox/main/dir/%E4%B9%A6.json",
    ]);
}

#[tokio::test]
async fn coverage_separates_skipped_files_from_failed_requests() {
    let (proxy, _, server) = proxy_with_status(|url| {
        let body = if url.contains("/search/repositories") {
            repositories(&["fixture/mixed-files"])
        } else if url.contains("/git/trees/") {
            tree(4)
        } else if url.ends_with("config0.json") {
            return (200, "ordinary text instead of a subscription".into());
        } else if url.ends_with("config1.json") {
            json!({"settings": {"version": 2}})
        } else if url.ends_with("config2.json") {
            return (503, String::new());
        } else if url.ends_with("config3.json") {
            catalog("http://content.invalid/api")
        } else {
            valid_catalog()
        };
        (200, body.to_string())
    })
    .await;
    let result = collect(
        &strict_client(&proxy).unwrap(),
        "http://github.invalid",
        "http://raw.invalid",
    )
    .await
    .unwrap();
    assert_eq!(result.coverage.configurations, 1);
    assert_eq!(result.coverage.skipped_configurations, 2);
    assert!(result.warning.contains("1 个请求未完成"));
    assert!(result.warning.contains("已跳过 2 份"));
    assert_eq!(result.candidates.len(), 1);
    assert_eq!(result.candidates[0].status, "ready");
    server.abort();
}

#[tokio::test]
async fn coverage_mirrored_normalized_api_is_validated_once() {
    let (proxy, hits, server) = proxy(|url| {
        if url.contains("/search/repositories") {
            repositories(&["fixture/mirror-a", "fixture/mirror-b"])
        } else if url.contains("/git/trees/") {
            tree(2)
        } else if url.contains("/fixture/mirror-a/") {
            catalog("http://content.invalid/api/?ac=list#one")
        } else if url.contains("/fixture/mirror-b/") {
            catalog("http://content.invalid/api?unused=value")
        } else {
            valid_catalog()
        }
    })
    .await;
    let result = collect(
        &strict_client(&proxy).unwrap(),
        "http://github.invalid",
        "http://raw.invalid",
    )
    .await
    .unwrap();
    assert_eq!(result.candidates.len(), 1);
    assert_eq!(result.candidates[0].status, "ready");
    assert_eq!(
        hits.lock()
            .unwrap()
            .iter()
            .filter(|u| u.contains("content.invalid"))
            .count(),
        2
    );
    server.abort();
}

#[tokio::test]
async fn coverage_mirror_scan_preserves_installed_identity_and_origin() {
    let mirror = Arc::new(AtomicBool::new(false));
    let dir = std::env::temp_dir().join(format!(
        "sourin-coverage-{}-{}",
        std::process::id(),
        chrono::Utc::now().timestamp_nanos_opt().unwrap()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("remote-pref.json"), r#"{"auto_start":false}"#).unwrap();
    let state = AppState::bootstrap(dir).await.unwrap();
    let source = mirror.clone();
    let (proxy, _, server) = proxy(move |url| {
        if url.contains("/search/repositories") {
            repositories(&[if source.load(Ordering::SeqCst) {
                "fixture/mirror"
            } else {
                "fixture/original"
            }])
        } else if url.contains("/git/trees/") {
            tree(1)
        } else if url.contains("raw.invalid") {
            catalog("http://content.invalid/api")
        } else {
            valid_catalog()
        }
    })
    .await;
    configure(&state, &proxy, false).unwrap();
    scan_at(&state, "http://github.invalid", "http://raw.invalid")
        .await
        .unwrap();
    let original = read(&state.data_dir).unwrap().candidates[0].clone();
    enable(&state, &original.id).await.unwrap();
    mirror.store(true, Ordering::SeqCst);
    scan_at(&state, "http://github.invalid", "http://raw.invalid")
        .await
        .unwrap();
    let candidates = status(&state).unwrap()["candidates"]
        .as_array()
        .unwrap()
        .clone();
    assert_eq!(candidates.len(), 1);
    assert_eq!(candidates[0]["id"], original.id);
    assert_eq!(candidates[0]["repository"], "fixture/original");
    assert_eq!(candidates[0]["installed"], true);
    server.abort();
}

#[tokio::test]
async fn coverage_scan_omission_keeps_disabled_install_and_original_origin() {
    let dir = std::env::temp_dir().join(format!(
        "sourin-omission-coverage-{}-{}",
        std::process::id(),
        chrono::Utc::now().timestamp_nanos_opt().unwrap()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("remote-pref.json"), r#"{"auto_start":false}"#).unwrap();
    let state = AppState::bootstrap(dir.clone()).await.unwrap();
    let omitted = Arc::new(AtomicBool::new(false));
    let next_scan = omitted.clone();
    let (proxy, _, server) = proxy(move |url| {
        let next = next_scan.load(Ordering::SeqCst);
        if url.contains("/search/repositories") {
            repositories(&[if next { "fixture/new" } else { "fixture/original" }])
        } else if url.contains("/git/trees/") {
            tree(1)
        } else if url.contains("raw.invalid") {
            catalog(if next { "http://new.invalid/api" } else { "http://original.invalid/api" })
        } else {
            valid_catalog()
        }
    }).await;
    configure(&state, &proxy, false).unwrap();
    let scan = |state| scan_at(state, "http://github.invalid", "http://raw.invalid");
    let first = scan(&state).await.unwrap();
    let id = first["candidates"][0]["id"].as_str().unwrap();
    let installed = enable(&state, id).await.unwrap()["candidates"][0].clone();
    assert_eq!(installed["installed"], true);
    let provider = installed["providerId"].as_str().unwrap();
    crate::commands_provider::set_enabled_persisted(&state, provider, false).unwrap();

    omitted.store(true, Ordering::SeqCst);
    let after = scan(&state).await.unwrap();
    let candidates = after["candidates"].as_array().unwrap();
    assert_eq!(candidates.len(), 2);
    assert!(candidates.iter().any(|c| c["repository"] == "fixture/new" && c["status"] == "ready"));
    assert_eq!(candidates.iter().find(|c| c["id"] == id), Some(&installed));

    server.abort();
    drop(state);
    let restored = AppState::bootstrap(dir).await.unwrap();
    let snapshot = status(&restored).unwrap();
    assert_eq!(snapshot["candidates"].as_array().unwrap().iter().find(|c| c["id"] == id), Some(&installed));
    assert!(crate::commands::load_disabled(&restored.data_dir).iter().any(|id| id == provider));
}

#[tokio::test]
async fn coverage_legacy_uninstalled_mirror_does_not_hide_installed_refresh() {
    let dir = std::env::temp_dir().join(format!(
        "sourin-legacy-coverage-{}-{}",
        std::process::id(),
        chrono::Utc::now().timestamp_nanos_opt().unwrap()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("remote-pref.json"), r#"{"auto_start":false}"#).unwrap();
    let state = AppState::bootstrap(dir).await.unwrap();
    let (proxy, _, server) = proxy(|url| {
        if url.contains("/search/repositories") {
            repositories(&["fixture/original"])
        } else if url.contains("/git/trees/") {
            tree(1)
        } else if url.contains("raw.invalid") {
            catalog("http://content.invalid/api")
        } else {
            valid_catalog()
        }
    })
    .await;
    configure(&state, &proxy, false).unwrap();
    scan_at(&state, "http://github.invalid", "http://raw.invalid")
        .await
        .unwrap();
    let original = read(&state.data_dir).unwrap().candidates[0].clone();
    enable(&state, &original.id).await.unwrap();
    edit(&state.data_dir, |saved| {
        let installed = &mut saved.candidates[0];
        installed.status = "failed".into();
        installed.message = "Previous request failed".into();
        let mut mirror = installed.clone();
        mirror.id = "legacy-mirror".into();
        mirror.provider_id = None;
        mirror.repository = "fixture/mirror".into();
        saved.candidates.insert(0, mirror);
    })
    .unwrap();
    scan_at(&state, "http://github.invalid", "http://raw.invalid")
        .await
        .unwrap();
    let candidates = status(&state).unwrap()["candidates"]
        .as_array()
        .unwrap()
        .clone();
    assert_eq!(candidates.len(), 1);
    assert_eq!(candidates[0]["id"], original.id);
    assert_eq!(candidates[0]["repository"], "fixture/original");
    assert_eq!(candidates[0]["installed"], true);
    assert_eq!(candidates[0]["status"], "ready");
    server.abort();
}

#[tokio::test]
async fn coverage_duplicate_native_entries_do_not_hide_distinct_tail_api() {
    let (proxy, hits, server) = proxy(|url| {
        if url.contains("/search/repositories") {
            repositories(&["fixture/large-config"])
        } else if url.contains("/git/trees/") {
            tree(1)
        } else if url.contains("raw.invalid") {
            let mut sites = scripts()["sites"].as_array().unwrap().clone();
            sites.extend((0..100).map(|i| {
                json!({"key":format!("copy{i}"),"name":"Repeated native","type":1,"api":"http://content.invalid/repeated"})
            }));
            sites.push(json!({"key":"tail","name":"Distinct tail","type":1,"api":"http://content.invalid/tail"}));
            json!({"sites":sites})
        } else {
            valid_catalog()
        }
    })
    .await;
    let result = collect(
        &strict_client(&proxy).unwrap(),
        "http://github.invalid",
        "http://raw.invalid",
    )
    .await
    .unwrap();
    assert_eq!(
        result
            .candidates
            .iter()
            .filter(|c| c.status == "ready")
            .count(),
        2
    );
    assert!(result
        .candidates
        .iter()
        .any(|c| c.api.ends_with("/tail") && c.status == "ready"));
    assert_eq!(
        hits.lock()
            .unwrap()
            .iter()
            .filter(|url| url.contains("content.invalid"))
            .count(),
        4
    );
    server.abort();
}

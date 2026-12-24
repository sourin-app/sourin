use super::*;

#[test]
fn token_is_only_attached_to_the_official_https_api_and_is_sensitive() {
    let client = Client::new();
    let token = authorization("fixture_token").unwrap();
    for raw in ["https://api.github.com/user", "https://api.github.com:443/search/repositories"] {
        let request = request(&client, Url::parse(raw).unwrap(), Some(&token)).build().unwrap();
        assert_eq!(request.headers()[AUTHORIZATION], "Bearer fixture_token");
        assert!(request.headers()[AUTHORIZATION].is_sensitive());
    }
    for raw in ["http://api.github.com/user", "https://api.github.com:8443/user",
        "https://api.github.com.evil.invalid/user", "https://raw.githubusercontent.com/a/b/main/config.json",
        "https://content.invalid/api"] {
        let request = request(&client, Url::parse(raw).unwrap(), Some(&token)).build().unwrap();
        assert!(!request.headers().contains_key(AUTHORIZATION), "{raw}");
    }
    let credential_url = Url::parse("https://api.github.com@evil.invalid/user").unwrap();
    assert!(!super::super::public_url(&credential_url));
    // reqwest derives Basic auth from URL userinfo; it must never become our Bearer token.
    let rejected = request(&client, credential_url, Some(&token)).build().unwrap();
    assert_ne!(rejected.headers().get(AUTHORIZATION), Some(&token));
    assert!(!client.get("https://api.github.com/user").build().unwrap().headers().contains_key(AUTHORIZATION));
}

#[test]
fn authenticated_redirects_cannot_change_origin_or_downgrade() {
    let history = vec![Url::parse("https://api.github.com/repos/a/b/git/trees/main").unwrap()];
    assert!(redirect_allowed(&history, &Url::parse("https://api.github.com/repositories/123/git/trees/main").unwrap()));
    for raw in ["https://raw.githubusercontent.com/config", "https://elsewhere.invalid/",
        "http://api.github.com/user", "https://api.github.com:444/user"] {
        assert!(!redirect_allowed(&history, &Url::parse(raw).unwrap()));
    }
    assert!(redirect_allowed(&[Url::parse("https://content.invalid/a").unwrap()], &Url::parse("https://cdn.invalid/b").unwrap()));
}

#[test]
fn malformed_tokens_never_reach_headers_or_error_messages() {
    for raw in ["", "fixture\r\nInjected: value", "Bearer fixture", "fixture?secret=true"] {
        assert_eq!(authorization(raw).unwrap_err(), "请输入有效的 GitHub Token");
    }
    assert!(authorization(&"a".repeat(1025)).is_err());
}

#[test]
fn credential_read_distinguishes_missing_from_unavailable_without_exposing_values() {
    let credential = keyring::mock::default_credential_builder().build(None, "fixture", "token").unwrap();
    let entry = keyring::Entry::new_with_credential(credential);
    assert!(load_entry(&entry).unwrap().is_none());
    entry.set_password("fixture_token").unwrap();
    assert_eq!(load_entry(&entry).unwrap().as_deref(), Some("fixture_token"));
    let mock = entry.get_credential().downcast_ref::<keyring::mock::MockCredential>().unwrap();
    mock.set_error(keyring::Error::Invalid("fixture_token".into(), "internal detail".into()));
    assert_eq!(load_entry(&entry).unwrap_err(), "无法读取 GitHub Token，请检查系统凭据库");
    entry.delete_credential().unwrap();
    assert!(load_entry(&entry).unwrap().is_none());
}

#[test]
fn github_errors_distinguish_rate_limit_expired_token_and_permission() {
    let url = Url::parse("https://api.github.com/user").unwrap();
    let mut headers = HeaderMap::new();
    assert!(http_error(&url, StatusCode::UNAUTHORIZED, &headers).contains("Token 无效或已过期"));
    assert!(http_error(&url, StatusCode::FORBIDDEN, &headers).contains("权限"));
    headers.insert("x-ratelimit-remaining", HeaderValue::from_static("0"));
    headers.insert("x-ratelimit-reset", HeaderValue::from_str(&(super::super::now() + 120).to_string()).unwrap());
    let message = http_error(&url, StatusCode::FORBIDDEN, &headers);
    assert!(message.contains("限流") && message.contains("2 分钟"));
    assert!(!message.contains("代理"));
    headers.insert("retry-after", HeaderValue::from_static("180"));
    assert!(http_error(&url, StatusCode::TOO_MANY_REQUESTS, &headers).contains("3 分钟"));
    assert_eq!(http_error(&Url::parse("https://content.invalid/").unwrap(), StatusCode::FORBIDDEN, &headers), "HTTP 403");
}

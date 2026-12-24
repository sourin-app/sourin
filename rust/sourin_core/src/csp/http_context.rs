use crate::proxy::ProxyStore;
use std::sync::{Arc, Mutex, RwLock};

pub(crate) async fn bounded_response_text(
    mut response: reqwest::Response,
    limit: usize,
    source: &str,
) -> Result<String, String> {
    let too_long = || format!("parse: {source}响应超过大小上限");
    if response.content_length().is_some_and(|length| length > limit as u64) {
        return Err(too_long());
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await
        .map_err(|e| format!("network: 读取{source}响应失败：{}", e.without_url()))? {
        if bytes.len().saturating_add(chunk.len()) > limit {
            return Err(too_long());
        }
        bytes.extend_from_slice(&chunk);
    }
    String::from_utf8(bytes).map_err(|_| format!("parse: {source}响应不是有效 UTF-8"))
}

type Policy = (Arc<ProxyStore>, String);

struct CachedClient {
    key: (usize, u64, String),
    client: reqwest::Client,
}

/// An engine keeps its builder recipe and state while routing follows the
/// current application policy. Never substitute a standalone client on error.
pub(crate) struct CspHttpContext {
    builder: Box<dyn Fn() -> reqwest::ClientBuilder + Send + Sync>,
    policy: RwLock<Option<Policy>>,
    cached: Mutex<Option<CachedClient>>,
    discovery_proxy: RwLock<Option<reqwest::Proxy>>,
    redirects_disabled: bool,
}

impl CspHttpContext {
    pub(crate) fn new(builder: impl Fn() -> reqwest::ClientBuilder + Send + Sync + 'static) -> Self {
        Self {
            builder: Box::new(builder),
            policy: RwLock::new(None),
            cached: Mutex::new(None),
            discovery_proxy: RwLock::new(None),
            redirects_disabled: false,
        }
    }

    pub(crate) fn without_redirects(mut self) -> Self {
        self.redirects_disabled = true;
        self
    }

    pub(crate) fn set_proxy(&self, proxy: Arc<ProxyStore>, provider: &str) {
        *self.policy.write().unwrap() = Some((proxy, provider.to_string()));
        *self.cached.lock().unwrap() = None;
    }

    pub(crate) fn set_discovery_proxy(&self, proxy: reqwest::Proxy) {
        *self.discovery_proxy.write().unwrap() = Some(proxy);
        *self.cached.lock().unwrap() = None;
    }

    pub(super) fn is_discovery(&self) -> Result<bool, String> {
        Ok(self.discovery_proxy.read().map_err(|_| "HTTP 请求策略忙")?.is_some())
    }

    /// Remote configuration can introduce another target after discovery has
    /// checked the outer URL. Check that target before its first request too.
    pub(crate) fn check_url(&self, url: &str) -> Result<(), String> {
        let url = reqwest::Url::parse(url).map_err(|_| "源地址无效")?;
        if !matches!(url.scheme(), "http" | "https") || url.host_str().is_none()
            || !url.username().is_empty() || url.password().is_some() {
            return Err("源地址必须是有效的 HTTP 地址".into());
        }
        if self.is_discovery()? && !crate::source_discovery::public_url(&url) {
            return Err("源发现的配置包含非公开地址，未自动请求".into());
        }
        Ok(())
    }

    pub(crate) fn client(&self) -> Result<reqwest::Client, String> {
        let policy = self.policy.read().map_err(|_| "HTTP 请求策略忙")?.clone();
        let key = policy.as_ref().map(|(store, provider)|
            (Arc::as_ptr(store) as usize, store.policy_revision(), provider.clone())
        ).unwrap_or_default();
        let mut cached = self.cached.lock().map_err(|_| "HTTP 客户端忙")?;
        if let Some(cached) = cached.as_ref().filter(|cached| cached.key == key) {
            return Ok(cached.client.clone());
        }
        let builder = (self.builder)();
        let discovery = self.discovery_proxy.read().map_err(|_| "HTTP 请求策略忙")?.clone();
        let builder = if let Some(proxy) = discovery {
            builder.no_proxy().proxy(proxy.no_proxy(None))
                .connect_timeout(std::time::Duration::from_secs(5))
                .timeout(std::time::Duration::from_secs(12))
                .redirect(reqwest::redirect::Policy::custom(|attempt| {
                    if attempt.previous().len() >= 3 || !crate::source_discovery::public_url(attempt.url()) {
                        attempt.error("源发现跳转超出公开地址范围")
                    } else {
                        attempt.follow()
                    }
                }))
        } else { match policy {
            Some((store, provider)) => store.client_builder_for(&provider, builder).map_err(|e| e.message)?,
            None => builder.no_proxy(),
        }};
        let builder = if self.redirects_disabled {
            builder.redirect(reqwest::redirect::Policy::none())
        } else {
            builder
        };
        let client = builder.build().map_err(|_| "无法建立源请求客户端")?;
        *cached = Some(CachedClient { key, client: client.clone() });
        Ok(client)
    }
}

#[cfg(test)]
#[path = "http_test_support.rs"]
pub(crate) mod test_support;

#[cfg(test)]
#[path = "http_context_proxy_tests.rs"]
mod proxy_tests;

#[cfg(test)]
#[path = "http_context_factory_tests.rs"]
mod factory_tests;

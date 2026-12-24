//! 分享链接只交给命中的解析器；能力探测不读取或复制内容源的请求头。

use super::{parse_meta, rust_value_to_js, JsPluginProvider};
use crate::model::{PlayRequest, ProviderError, Result, StreamCandidate};
use crate::provider::{ShareExpansion, ShareResolver};
use serde_json::json;

#[async_trait::async_trait]
impl ShareResolver for JsPluginProvider {
    fn share_hosts(&self) -> Option<Vec<String>> {
        let hosts = parse_meta(&self.source).share_hosts;
        // 老插件没有头部声明。排除普通脚本，避免每次取流都启动所有 JS 源。
        if hosts.is_empty() && (!self.source.contains("canHandleUrl")
            || !self.source.contains("resolveShare") || self.source.contains("@shareHosts")) {
            return None;
        }
        Some(hosts)
    }

    async fn can_handle_url(&self, url: &str) -> Result<bool> {
        let expr = format!(
            "(typeof plugin.canHandleUrl === 'function' && typeof plugin.resolveShare === 'function' && plugin.canHandleUrl({}))",
            json!(url),
        );
        Ok(self.call_js(&expr).await? == "true")
    }

    async fn expand_share(&self, url: &str) -> Result<Option<ShareExpansion>> {
        // 先补默认 order，避免常规媒体 ID 规范化改变插件返回的原始单集 ID。
        let expr = format!(
            r#"(async () => {{
                if (typeof plugin.expandShare !== 'function') return null;
                const d = await plugin.expandShare({});
                return {{ episodes: d.episodes.map((ep, i) => ({{ order: i + 1, ...ep }})), sources: d.sources }};
            }})()"#,
            json!(url),
        );
        let json = self.call_js(&expr).await?;
        let expansion: Option<ShareExpansion> = serde_json::from_str(&json)
            .map_err(|_| ProviderError::parse("分享剧集格式不正确"))?;
        if expansion.as_ref().is_some_and(|d| d.episodes.is_empty()
            || d.episodes.iter().any(|e| e.id.trim().is_empty())) {
            return Err(ProviderError::parse("分享中没有可用剧集"));
        }
        Ok(expansion)
    }

    async fn resolve_share(&self, url: &str, req: &PlayRequest) -> Result<Vec<StreamCandidate>> {
        let expr = format!("plugin.resolveShare({}, {})", json!(url), rust_value_to_js(json!(req)));
        let json = self.call_js(&expr).await?;
        let streams: Vec<StreamCandidate> = serde_json::from_str(&json)
            .map_err(|_| ProviderError::parse("分享播放地址格式不正确"))?;
        if streams.is_empty() || streams.iter().any(|s| !valid_stream(&s.url, url)
            || s.audio_url.as_deref().is_some_and(|audio| !valid_stream(audio, url))) {
            return Err(ProviderError::parse("分享中没有可用播放地址"));
        }
        Ok(streams)
    }
}

fn valid_stream(raw: &str, share: &str) -> bool {
    crate::tvbox::starts_http(raw) && reqwest::Url::parse(raw).is_ok_and(|parsed| {
        parsed.username().is_empty() && parsed.password().is_none()
            && reqwest::Url::parse(share).is_ok_and(|page| page != parsed)
    })
}

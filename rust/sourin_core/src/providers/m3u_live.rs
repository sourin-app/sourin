//! m3u / txt 直播播放列表 Provider
//!
//! # 它解决什么
//!
//! TVBox 配置里的 `lives[]` 是一组 `{name, url}`，`url` 指向 `.m3u` / `.txt`
//! 播放列表。既有 `tvbox.rs` 只把这份清单回报给 UI **不导入**，因为没有解析器。
//! `src/m3u.rs` 补了解析器，本模块补**最后一跳**：把它变成一个真正能被
//! `registry.live_all()` 看见的 provider。
//!
//! # 为什么必须做成 provider，而不是直接塞频道列表
//!
//! 直播页面取数是 `get_live_channels → registry.live_all() → 每个 provider 的
//! live_channels()`。如果绕开 registry 直接塞数据，就需要改直播页的取数链路，
//! 而且"刷新""取流"都无处安放。
//! 做成 provider ⇒ 零改动接入现有直播页，且 `live_stream` 有地方实现。
//!
//! # 一个 provider 对一个播放列表 URL
//!
//! TVBox 的每个 `lives[i]` 就是一个独立列表（各自有名字），
//! 所以这里一个列表 = 一个 provider，manifest.id 由 URL 派生（稳定）。
//! 这样 UI 上能看到"列表 A / 列表 B"两个直播源，而不是混成一坨。

use std::sync::Mutex;

use crate::model::*;
use crate::provider::*;
use async_trait::async_trait;

/// 一个 m3u/txt 播放列表直播源
pub struct M3uLiveProvider {
    manifest: ProviderManifest,
    /// 播放列表地址
    url: String,
    context: Option<(std::sync::Arc<crate::proxy::ProxyStore>, std::path::PathBuf)>,
    /// 上次解析出来的频道（`live_stream` 按 id 反查 URL 用）
    ///
    /// 用 `Mutex<Vec<_>>` 而不是每次重拉：`live_stream` 是**高频**调用
    /// （每次切台），每次重拉整个列表会明显卡顿。
    /// 解析成功后填一次，`live_channels` 可以强制刷新。
    cache: Mutex<Vec<LiveChannel>>,
    /// 频道 id → 播放地址。与 `cache` 同步填充。
    urls: Mutex<std::collections::HashMap<String, String>>,
}

impl M3uLiveProvider {
    /// 由列表名与地址构造
    ///
    /// `id` 由 URL 派生 ⇒ 同一地址重复导入不会产生两个源（稳定）。
    pub fn new(name: &str, url: &str) -> Self {
        let id = format!("m3ulive-{}", crate::m3u::stable_key(url));
        Self::new_with_id(&id, name, url)
    }

    pub fn new_with_id(id: &str, name: &str, url: &str) -> Self {
        Self {
            manifest: ProviderManifest {
                id: id.to_string(),
                name: if name.trim().is_empty() {
                    "直播列表".to_string()
                } else {
                    name.trim().to_string()
                },
                version: "1".into(),
                kind: "m3u_live".into(),
                source_type: None,
                description: Some("m3u / txt 播放列表直播源".into()),
                icon: None,
                id_prefixes: vec![],
                capabilities: Capabilities {
                    live: true,
                    ..Default::default()
                },
                cover_headers: vec![],
                config: vec![],
                api_version: 1,
                theme_color: None,
                working: true,
                broken_reason: None,
                enabled: Some(true),
                hidden: false,
            },
            url: url.trim().to_string(),
            context: None,
            cache: Mutex::new(Vec::new()),
            urls: Mutex::new(std::collections::HashMap::new()),
        }
    }

    pub fn with_context(mut self, proxy: std::sync::Arc<crate::proxy::ProxyStore>, dir: std::path::PathBuf) -> Self {
        self.context = Some((proxy, dir));
        self
    }

    pub fn source_url(&self) -> &str {
        &self.url
    }

    /// 拉取并解析播放列表
    async fn load(&self) -> Result<Vec<LiveChannel>> {
        if self.url.is_empty() {
            return Err(ProviderError::unsupported("直播列表地址为空"));
        }
        let Some((proxy, dir)) = &self.context else {
            return Err(ProviderError::network("直播源缺少全局代理配置"));
        };
        let (text, actual) = if let Some(private_id) = self.url.strip_prefix("sourin-private-live://") {
            let path = dir.join("private-lives").join(format!("{private_id}.m3u"));
            let cached = std::fs::read_to_string(&path)
                .map_err(|_| ProviderError::network("私有直播缓存不存在，请在市场源重新导入"))?;
            (cached, String::new())
        } else {
            let urls = crate::source_catalog::urls_for(dir, "live", Some(&self.manifest.id), &self.url);
            let (text, actual, endpoint) = crate::source_catalog::fetch_validated(proxy, &self.manifest.id, &urls, None, |text| {
                if !valid_playlist(text, &self.manifest.id) {
                    return Err(crate::source_catalog::Validation::Invalid("直播配置没有可用频道".into()));
                }
                Ok(text.to_owned())
            }).await.map_err(ProviderError::network)?;
            crate::source_catalog::record_live_success(dir, &self.manifest.id, &self.url, &actual, &endpoint);
            (absolutize_playlist(&text, &actual), actual)
        };
        let mut channels = crate::m3u::parse_playlist(&text, &self.manifest.id);
        if !actual.is_empty() {
            if let Ok(base) = reqwest::Url::parse(&actual) {
                for channel in &mut channels {
                    if let Some(logo) = &channel.logo {
                        if let Ok(url) = base.join(logo) { channel.logo = Some(url.to_string()); }
                    }
                }
            }
        }
        // 填缓存（id → url 供 live_stream 反查）
        // ★ 重新解析一遍文本拿 url 映射：`parse_playlist` 只回 LiveChannel，
        //   而 LiveChannel 模型里**没有**存播放地址的字段（那是设计如此，
        //   频道列表不该把地址泄露到 UI 层）。所以这里单独建映射。
        let map = crate::m3u::parse_playlist_with_urls(&text, &self.manifest.id);
        let url_map: std::collections::HashMap<String, String> = map
            .into_iter()
            .map(|(ch, u)| (ch.id.clone(), u))
            .collect();
        if let Ok(mut g) = self.urls.lock() {
            *g = url_map;
        }
        if let Ok(mut g) = self.cache.lock() {
            *g = channels.clone();
        }
        Ok(channels)
    }
}

/// Resolve stream paths against the endpoint that actually supplied the playlist.
pub(crate) fn absolutize_playlist(text: &str, base: &str) -> String {
    let Ok(base) = reqwest::Url::parse(base) else { return text.to_owned(); };
    text.lines().map(|line| {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') { return line.to_owned(); }
        if let Some((name, address)) = trimmed.split_once(',') {
            if address.trim() == "#genre#" { return line.to_owned(); }
            return base.join(address.trim()).map(|u| format!("{name},{u}")).unwrap_or_else(|_| line.to_owned());
        }
        base.join(trimmed).map(|u| u.to_string()).unwrap_or_else(|_| line.to_owned())
    }).collect::<Vec<_>>().join("\n")
}

pub(crate) fn valid_playlist(text: &str, id: &str) -> bool {
    let body = text.trim_start_matches('\u{feff}').trim_start();
    if body.starts_with('<') || body.starts_with('{') || body.starts_with('[') { return false; }
    let resolved = absolutize_playlist(body, "https://playlist.invalid/base/");
    !crate::m3u::parse_playlist(&resolved, id).is_empty()
}

#[async_trait]
impl MediaProvider for M3uLiveProvider {
    fn manifest(&self) -> &ProviderManifest {
        &self.manifest
        }

    /// 播放列表不提供点播
    async fn categories(&self) -> Result<Vec<Category>> {
        Ok(vec![])
    }

    async fn home(&self) -> Result<Vec<Section>> {
        Ok(vec![])
    }

    async fn list(&self, _req: ListRequest) -> Result<Page<MediaItem>> {
        Err(ProviderError::unsupported("直播列表源不支持点播分类"))
    }

    async fn detail(&self, _id: &MediaId) -> Result<MediaDetail> {
        Err(ProviderError::unsupported("直播列表源不支持点播详情"))
    }

    /// 必需方法（trait 无默认实现）：直播源没有点播可解析
    async fn resolve(&self, _id: &MediaId, _req: &PlayRequest) -> Result<Vec<StreamCandidate>> {
        Err(ProviderError::unsupported("直播列表源不支持点播取流"))
    }

    // ── 直播 ───────────────────────────────────────────────

    async fn live_channels(&self) -> Result<Vec<LiveChannel>> {
        // 每次都重拉：直播列表会变（增删台），缓存只用于 live_stream 反查
        self.load().await
    }

    async fn live_stream(&self, channel_id: &str) -> Result<Vec<StreamCandidate>> {
        // 优先用缓存；缓存空说明还没拉过，先拉一次
        let cached = if let Ok(g) = self.urls.lock() {
            g.get(channel_id).cloned()
        } else {
            None
        };
        let url = match cached {
            Some(u) => u,
            None => {
                self.load().await?;
                let g = self
                    .urls
                    .lock()
                    .map_err(|_| ProviderError::parse("内部状态不可用"))?;
                g.get(channel_id)
                    .cloned()
                    .ok_or_else(|| ProviderError::new(ErrorKind::NotFound, "该频道不在播放列表里（列表可能已更新）"))?
            }
        };
        Ok(vec![StreamCandidate {
            url,
            kind: StreamKind::Hls,
            hls_query_policy: None,
            quality: None,
            quality_id: None,
            label: None,
            line: None,
            line_id: None,
            headers: vec![],
            not_web_ready: false,
            drm_protected: false,
            audio_url: None,
            tags: None,
            needs_host_resolve: false,
            site_id: None,
            // 直播流是 HLS：不涉及 DRM、不需要 host 二级解析
            stream_flags: Default::default(),
            stream_origin: Default::default(),
            // ★ task-8：直播清单无 ENDLIST ⇒ 永远不该填整集时长（硬约束①）；
            //   起播后由 resolve 链路的 probe_playlist 按事实补 discontinuous。
            playlist_total_ms: None,
            playlist_discontinuous: false,
        }])
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn private_live_cached_file_loads_channels_without_network() {
        let dir = std::env::temp_dir().join(format!(
            "sourin-priv-live-{}-{}",
            std::process::id(),
            chrono::Utc::now().timestamp_micros()
        ));
        let priv_dir = dir.join("private-lives");
        std::fs::create_dir_all(&priv_dir).unwrap();
        let id = "m3ulive-privdemo";
        std::fs::write(
            priv_dir.join(format!("{id}.m3u")),
            "#EXTM3U\n#EXTINF:-1 group-title=\"私密\",测试频道\nhttps://media.invalid/live/1.m3u8\n",
        )
        .unwrap();
        let proxy = std::sync::Arc::new(crate::proxy::ProxyStore::new());
        let provider = M3uLiveProvider::new_with_id(id, "私密直播", &format!("sourin-private-live://{id}"))
            .with_context(proxy, dir.clone());
        let channels = provider.live_channels().await.unwrap();
        assert_eq!(channels.len(), 1);
        assert_eq!(channels[0].name, "测试频道");
        let streams = provider.live_stream(&channels[0].id).await.unwrap();
        assert_eq!(streams[0].url, "https://media.invalid/live/1.m3u8");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn relative_playlist_uses_successful_endpoint_directory() {
        let text = "#EXTM3U\n#EXTINF:-1,Channel\n../stream/main.m3u8\n";
        let normalized = absolutize_playlist(text, "https://backup.test/catalog/list.m3u");
        let parsed = crate::m3u::parse_playlist_with_urls(&normalized, "source");
        assert_eq!(parsed[0].1, "https://backup.test/stream/main.m3u8");
        assert!(!valid_playlist("<html>error,a</html>", "source"));
        assert!(!valid_playlist("{\"error\":123,\"code\":500}", "source"));
    }

    #[test]
    fn id_is_derived_from_url_so_reimport_is_stable() {
        let a = M3uLiveProvider::new("列表A", "http://host/a.m3u");
        let b = M3uLiveProvider::new("列表B", "http://host/a.m3u");
        assert_eq!(
            a.manifest().id,
            b.manifest().id,
            "同一地址必须派生同一 id，否则重复导入会产生两个源"
        );
        let c = M3uLiveProvider::new("列表A", "http://host/b.m3u");
        assert_ne!(a.manifest().id, c.manifest().id, "不同地址 id 必须不同");
    }

    #[test]
    fn manifest_declares_live_capability_only() {
        let p = M3uLiveProvider::new("x", "http://host/a.m3u");
        let caps = &p.manifest().capabilities;
        assert!(caps.live, "直播列表必须声明 live 能力");
        assert!(!caps.vod, "不该声称支持点播");
    }

    #[test]
    fn empty_name_falls_back_but_is_not_blank() {
        let p = M3uLiveProvider::new("   ", "http://host/a.m3u");
        assert_eq!(p.manifest().name, "直播列表");
        assert!(!p.manifest().name.trim().is_empty());
    }

    #[tokio::test]
    async fn empty_url_fails_loudly() {
        let p = M3uLiveProvider::new("x", "");
        let e = p.live_channels().await.unwrap_err();
        assert!(
            e.message.contains("为空"),
            "空地址要明确报错，不能静默返回空列表：{:?}",
            e.message
        );
    }

    #[tokio::test]
    async fn vod_methods_are_unsupported_not_silent_empty() {
        let p = M3uLiveProvider::new("x", "http://host/a.m3u");
        assert!(p.categories().await.unwrap().is_empty(), "分类可以空");
        assert!(
            p.list(ListRequest::default()).await.is_err(),
            "点播列表必须明确报不支持，不能返回空页让 UI 显示'暂无内容'"
        );
    }
}

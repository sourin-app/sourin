//! 外部 CSP 仅借用已安装插件的实现和账户；媒体路由始终使用订阅子源 ID。
use super::{parse_meta, JsPluginProvider};
use crate::model::*;
use crate::provider::{
    Credentials, ListRequest, MediaProvider, QrLoginPoll, QrLoginStart, Session,
};
use crate::registry::Registry;
use async_trait::async_trait;
use std::sync::{Arc, Weak};

impl JsPluginProvider {
    pub(crate) fn declared_csp_classes(&self) -> Vec<String> {
        parse_meta(&self.source).csp_classes
    }

    fn with_csp_ext(&self, ext: &str) -> std::result::Result<Self, String> {
        let mut instance = Self::from_source(&self.source)?;
        instance.manifest = self.manifest.clone();
        instance.proxy = self.proxy.clone();
        instance.data_dir = self.data_dir.clone();
        instance.pool = self.pool.clone();
        instance.pool_dir = self.pool_dir.clone();
        instance.has_custom_episodes = self.has_custom_episodes;
        instance.runtime_ext = Some(ext.to_owned());
        Ok(instance)
    }
}

pub(crate) struct JsCspAdapter {
    registry: Weak<Registry>,
    owner: Weak<dyn MediaProvider>,
    instance: JsPluginProvider,
    manifest: ProviderManifest,
    parsers: Vec<String>,
}

impl JsCspAdapter {
    pub(crate) fn new(
        registry: &Arc<Registry>,
        owner: &Arc<dyn MediaProvider>,
        id: &str,
        name: &str,
        ext: &str,
        searchable: Option<i64>,
        parsers: &[String],
    ) -> std::result::Result<Self, String> {
        let instance = owner
            .as_js_plugin()
            .ok_or("未找到对应插件")?
            .with_csp_ext(ext)?
            .with_proxy_provider_id(id);
        let mut manifest = instance.manifest.clone();
        manifest.id = id.to_owned();
        manifest.name = name.to_owned();
        manifest.kind = "tvbox".into();
        manifest.hidden = true;
        manifest.id_prefixes = vec![format!("{id}:")];
        // 账号和配置由插件本身管理，不提供一个实际不会读取的子源配置入口。
        manifest.config.clear();
        manifest.capabilities.search &= crate::tvbox::search_allowed(searchable);
        Ok(Self {
            registry: Arc::downgrade(registry),
            owner: Arc::downgrade(owner),
            instance,
            manifest,
            parsers: parsers.to_vec(),
        })
    }

    // 旧调用方可能持有重载前的子源。停用、卸载或替换后不再运行旧脚本。
    fn active_owner(&self) -> Result<Arc<dyn MediaProvider>> {
        let current = self
            .registry
            .upgrade()
            .and_then(|r| r.get_enabled(&self.instance.manifest.id));
        match current {
            Some(provider) if self.owner.ptr_eq(&Arc::downgrade(&provider)) => Ok(provider),
            _ => Err(ProviderError::unsupported("对应插件已停用或更新")),
        }
    }

    fn plugin(&self) -> Result<&JsPluginProvider> {
        let _ = self.active_owner()?;
        Ok(&self.instance)
    }

    fn strip_adapter_prefix(&self, raw: &str) -> String {
        let prefix = format!("{}:", self.manifest.id);
        raw.strip_prefix(&prefix).unwrap_or(raw).to_owned()
    }

    fn items(&self, items: &mut [MediaItem]) {
        for item in items {
            item.id.provider.clone_from(&self.manifest.id);
        }
    }
}

#[async_trait]
impl MediaProvider for JsCspAdapter {
    fn manifest(&self) -> &ProviderManifest {
        &self.manifest
    }

    async fn home(&self) -> Result<Vec<Section>> {
        let mut sections = self.plugin()?.home().await?;
        for section in &mut sections {
            self.items(&mut section.items);
        }
        Ok(sections)
    }

    async fn categories(&self) -> Result<Vec<Category>> {
        self.plugin()?.categories().await
    }

    async fn list(&self, req: ListRequest) -> Result<Page<MediaItem>> {
        let mut page = self.plugin()?.list(req).await?;
        self.items(&mut page.items);
        Ok(page)
    }

    async fn rank(&self, rank: &str, page: u32) -> Result<Page<MediaItem>> {
        let mut result = self.plugin()?.rank(rank, page).await?;
        self.items(&mut result.items);
        Ok(result)
    }

    async fn search(&self, keyword: &str, page: u32) -> Result<Page<MediaItem>> {
        if !self.manifest.capabilities.search {
            return Err(ProviderError::unsupported("订阅配置不允许此源参与搜索"));
        }
        let mut result = self.plugin()?.search(keyword, page).await?;
        self.items(&mut result.items);
        Ok(result)
    }

    async fn detail(&self, id: &MediaId) -> Result<MediaDetail> {
        let mut detail = self.plugin()?.detail(id).await?;
        detail.id.provider.clone_from(&self.manifest.id);
        Ok(detail)
    }

    async fn sources(&self, id: &MediaId) -> Result<Vec<PlaySource>> {
        self.plugin()?.sources(id).await
    }

    async fn episodes(&self, id: &MediaId, code: &str) -> Result<Vec<Episode>> {
        self.plugin()?.episodes(id, code).await
    }

    fn episodes_from_detail(&self) -> bool {
        self.plugin()
            .map(|plugin| plugin.episodes_from_detail())
            .unwrap_or(false)
    }

    async fn resolve(&self, id: &MediaId, req: &PlayRequest) -> Result<Vec<StreamCandidate>> {
        let mut req = req.clone();
        // 仅把订阅解析器交给脚本，由其决定是否使用，绝不主动转发私有播放地址。
        if !self.parsers.is_empty() {
            if let Some(extra) = req
                .extra
                .get_or_insert_with(|| serde_json::json!({}))
                .as_object_mut()
            {
                extra.insert("parsers".into(), serde_json::json!(self.parsers));
            }
        }
        self.plugin()?.resolve(id, &req).await
    }

    async fn probe_candidate(
        &self,
        id: &MediaId,
        episode: &Episode,
    ) -> Option<StreamCandidate> {
        match self.probe_candidate_outcome(id, episode).await {
            crate::provider::ProbeCandidateOutcome::Candidate(candidate) => Some(candidate),
            crate::provider::ProbeCandidateOutcome::Unsupported
            | crate::provider::ProbeCandidateOutcome::Failed => None,
        }
    }

    async fn probe_candidate_outcome(
        &self,
        id: &MediaId,
        episode: &Episode,
    ) -> crate::provider::ProbeCandidateOutcome {
        let Ok(plugin) = self.plugin() else {
            return crate::provider::ProbeCandidateOutcome::Unsupported;
        };
        plugin
            .probe_candidate_outcome_with_parsers(id, episode, &self.parsers)
            .await
    }

    fn has_live_catalog(&self) -> bool {
        self.plugin().is_ok_and(|p| p.has_live_catalog())
    }

    async fn live_catalog(&self, parent_id: Option<&str>) -> Result<Vec<LiveCatalogNode>> {
        self.plugin()?.live_catalog(parent_id).await
    }

    async fn live_category_channels(&self, node_id: &str, page: u32) -> Result<Page<LiveChannel>> {
        self.plugin()?.live_category_channels(node_id, page).await
    }

    async fn live_channels(&self) -> Result<Vec<LiveChannel>> {
        self.plugin()?.live_channels().await
    }

    async fn live_stream(&self, channel_id: &str) -> Result<Vec<StreamCandidate>> {
        self.plugin()?.live_stream(channel_id).await
    }

    async fn live_stream_with_options(
        &self,
        channel_id: &str,
        options: &LiveStreamRequest,
    ) -> Result<Vec<StreamCandidate>> {
        self.plugin()?
            .live_stream_with_options(channel_id, options)
            .await
    }

    async fn epg(&self, channel_id: &str, day: Option<&str>) -> Result<Vec<EpgEntry>> {
        self.plugin()?.epg(channel_id, day).await
    }

    async fn timeshift(
        &self,
        channel_id: &str,
        start: i64,
        end: i64,
    ) -> Result<StreamCandidate> {
        self.plugin()?.timeshift(channel_id, start, end).await
    }

    async fn danmaku_list(&self, mut req: DanmakuRequest) -> Result<DanmakuBundle> {
        req.media_id = self.strip_adapter_prefix(&req.media_id);
        req.episode_id = self.strip_adapter_prefix(&req.episode_id);
        if let Some(work_id) = req.work_id.as_mut() {
            *work_id = self.strip_adapter_prefix(work_id);
        }
        self.plugin()?.danmaku_list(req).await
    }

    async fn danmaku_send(&self, mut req: DanmakuSendRequest) -> Result<DanmakuSendResult> {
        req.episode_id = self.strip_adapter_prefix(&req.episode_id);
        self.plugin()?.danmaku_send(req).await
    }

    async fn danmaku_search(&self, req: DanmakuSearchRequest) -> Result<DanmakuSearchResult> {
        self.plugin()?.danmaku_search(req).await
    }

    async fn danmaku_match(&self, req: DanmakuMatchRequest) -> Result<DanmakuSearchResult> {
        self.plugin()?.danmaku_match(req).await
    }

    // 账号/会话/扫码操作直接委托给活跃的底层插件实例，确保内存态（如扫码会话表）
    // 与顶层插件、同源派生子源即时共享，无需各自维护独立状态。
    async fn login(&self, cred: Credentials) -> Result<Session> {
        self.active_owner()?.login(cred).await
    }

    async fn logout(&self) -> Result<()> {
        self.active_owner()?.logout().await
    }

    async fn forget_credentials(&self) -> Result<()> {
        self.active_owner()?.forget_credentials().await
    }

    async fn qr_login_start(&self) -> Result<QrLoginStart> {
        self.active_owner()?.qr_login_start().await
    }

    async fn qr_login_poll(&self, key: &str) -> Result<QrLoginPoll> {
        self.active_owner()?.qr_login_poll(key).await
    }

    async fn has_method(&self, name: &str) -> bool {
        match self.active_owner() {
            Ok(owner) => owner.has_method(name).await,
            Err(_) => false,
        }
    }

    async fn session(&self) -> Result<Option<Session>> {
        self.active_owner()?.session().await
    }

    async fn refresh_session(&self) -> Result<Option<Session>> {
        self.active_owner()?.refresh_session().await
    }

    async fn can_auto_login(&self) -> bool {
        match self.active_owner() {
            Ok(owner) => owner.can_auto_login().await,
            Err(_) => false,
        }
    }

    async fn auto_login(&self) -> Result<Option<Session>> {
        self.active_owner()?.auto_login().await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::provider::QrLoginStatus;

    const AUTH_AND_MEDIA_PLUGIN: &str = r#"// @id demo-auth-csp
// @name Demo Auth CSP
// @version 1.0.0
// @csp csp_DemoAuth
// @capabilities {"vod":true,"live":true,"epg":true,"timeshift":true,"danmaku":true,"login_required":true,"login_supported":true,"login_qr_supported":true}
globalThis.plugin = {
  login(user, pass) {
    if (!user || !pass) throw new Error("unauthorized: missing credentials");
    const s = { token: "tok-" + user, displayName: "用户:" + user };
    host.store.set("sess", JSON.stringify(s));
    host.store.set("rem", "1");
    return s;
  },
  logout() {
    host.store.remove("sess");
  },
  forgetCredentials() {
    host.store.remove("sess");
    host.store.remove("rem");
  },
  session() {
    const raw = host.store.get("sess");
    return raw ? JSON.parse(raw) : null;
  },
  canAutoLogin() {
    return host.store.get("rem") === "1";
  },
  qrLoginStart() {
    host.store.set("qr:k-1", "1");
    return { key: "k-1", url: "https://example.invalid/qr/k-1", hint: "scan" };
  },
  qrLoginPoll(key) {
    if (host.store.get("qr:" + key) !== "1") return { status: "expired", message: "已失效" };
    const s = { token: "qr-" + key, displayName: "扫码用户" };
    host.store.set("sess", JSON.stringify(s));
    return { status: "confirmed", message: "ok", session: s };
  },
  liveChannels() {
    return [{ id: "ch1", name: "Channel 1" }];
  },
  liveStream(id) {
    return [{ url: "https://example.invalid/live/" + id + ".m3u8", kind: "hls" }];
  },
  epg(id) {
    return [{ title: "EPG-" + id, start: 100, end: 200 }];
  },
  timeshift(id, start, end) {
    return { url: "https://example.invalid/ts/" + id + "/" + start + "-" + end, kind: "hls" };
  },
  danmakuList(req) {
    return { items: [{ cid: 1, p: "1.5,1,16777215", m: req.mediaId + ":" + req.episodeId }] };
  },
  danmakuSend(req) {
    return { ok: req.episodeId === "ep9" && req.text === "hi" };
  },
  resolve() { return []; }
};
"#;

    #[tokio::test]
    async fn adapter_forwards_auth_qr_live_danmaku_and_shares_owner_state() {
        let registry = Arc::new(Registry::new());
        let mut plugin = JsPluginProvider::from_source(AUTH_AND_MEDIA_PLUGIN).unwrap();
        plugin.hydrate_capabilities().await;
        let owner: Arc<dyn MediaProvider> = Arc::new(plugin);
        registry.register(Arc::clone(&owner));

        let adapter = JsCspAdapter::new(
            &registry,
            &owner,
            "tvbox_demo_auth",
            "派生测试源",
            "",
            Some(1),
            &[],
        )
        .unwrap();

        assert!(adapter.has_method("qrLoginStart").await);
        assert!(adapter.has_method("forgetCredentials").await);
        assert!(!adapter.has_method("nonExistentMethod").await);

        // 通过派生子源执行密码登录，顶层 owner 立即共享会话态
        let sess = adapter
            .login(Credentials {
                username: "alice".into(),
                password: "secret".into(),
                ..Default::default()
            })
            .await
            .unwrap();
        assert_eq!(sess.display_name.as_deref(), Some("用户:alice"));
        assert_eq!(
            owner.session().await.unwrap().and_then(|s| s.display_name),
            Some("用户:alice".into())
        );
        assert!(adapter.can_auto_login().await);

        // 登出 & 忘记凭据均同步到 owner
        adapter.logout().await.unwrap();
        assert!(owner.session().await.unwrap().is_none());
        assert!(owner.can_auto_login().await);
        adapter.forget_credentials().await.unwrap();
        assert!(!owner.can_auto_login().await);

        // 通过派生子源扫码开始并轮询，共享同一份内存 _qrKeys 与会话
        let start = adapter.qr_login_start().await.unwrap();
        assert_eq!(start.key, "k-1");
        let poll = adapter.qr_login_poll(&start.key).await.unwrap();
        assert_eq!(poll.status, QrLoginStatus::Confirmed);
        assert_eq!(
            owner.session().await.unwrap().and_then(|s| s.display_name),
            Some("扫码用户".into())
        );

        // 直播、节目单、时移与弹幕转发（且正确剥离 adapter 前缀）
        assert_eq!(adapter.live_channels().await.unwrap().len(), 1);
        assert_eq!(adapter.live_stream("ch1").await.unwrap().len(), 1);
        assert_eq!(adapter.epg("ch1", None).await.unwrap()[0].title, "EPG-ch1");
        assert!(adapter.timeshift("ch1", 10, 20).await.unwrap().url.ends_with("10-20"));

        let dm = adapter
            .danmaku_list(DanmakuRequest {
                provider: "tvbox_demo_auth".into(),
                media_id: "tvbox_demo_auth:vid7".into(),
                episode_id: "tvbox_demo_auth:ep9".into(),
                ..Default::default()
            })
            .await
            .unwrap();
        assert_eq!(dm.items[0].m, "vid7:ep9");

        let sent = adapter
            .danmaku_send(DanmakuSendRequest {
                provider: "tvbox_demo_auth".into(),
                episode_id: "tvbox_demo_auth:ep9".into(),
                text: "hi".into(),
                ..Default::default()
            })
            .await
            .unwrap();
        assert!(sent.ok);

        // 停用底层插件后，登录/扫码/直播/弹幕应立即拒绝并返回 unsupported
        registry.set_enabled("demo-auth-csp", false);
        assert!(!adapter.has_method("qrLoginStart").await);
        assert!(adapter
            .login(Credentials {
                username: "bob".into(),
                password: "pwd".into(),
                ..Default::default()
            })
            .await
            .is_err());
        assert!(adapter.qr_login_start().await.is_err());
        assert!(adapter.live_channels().await.is_err());
    }

    #[tokio::test]
    async fn p1_12_csp_adapter_uses_sub_provider_proxy_when_configured_and_falls_back_to_owner() {
        use std::io::{Read, Write};
        use std::net::TcpListener;
        use std::sync::atomic::{AtomicUsize, Ordering};

        const PROXY_PLUGIN: &str = r#"// @id host_proxy_csp
// @name 代理宿主插件
// @csp csp_ProxyDemo
globalThis.plugin = {
  capabilities: { home: true },
  async home() {
    const text = await host.http.get("http://csp-proxy-route.invalid/ping");
    return [{ id: "sec1", title: text.trim(), source: { type: "static" }, items: [] }];
  }
};"#;

        fn spawn_mock_http_proxy(reply: &'static str) -> (String, Arc<AtomicUsize>) {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let addr = listener.local_addr().unwrap();
            let hits = Arc::new(AtomicUsize::new(0));
            let hits_c = hits.clone();
            std::thread::spawn(move || {
                for stream in listener.incoming().flatten() {
                    let mut s = stream;
                    let mut buf = Vec::new();
                    let mut tmp = [0u8; 1024];
                    while let Ok(n) = s.read(&mut tmp) {
                        if n == 0 {
                            break;
                        }
                        buf.extend_from_slice(&tmp[..n]);
                        if buf.windows(4).any(|w| w == b"\r\n\r\n") {
                            break;
                        }
                    }
                    hits_c.fetch_add(1, Ordering::SeqCst);
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        reply.len(),
                        reply
                    );
                    let _ = s.write_all(resp.as_bytes());
                    let _ = s.flush();
                }
            });
            (format!("http://{addr}"), hits)
        }

        let (owner_proxy_url, owner_hits) = spawn_mock_http_proxy("via-owner-proxy");
        let (sub_proxy_url, sub_hits) = spawn_mock_http_proxy("via-sub-proxy");

        let proxy_store = Arc::new(crate::proxy::ProxyStore::new());
        proxy_store
            .set(
                "host_proxy_csp",
                crate::proxy::ProxyConfig {
                    mode: crate::proxy::ProxyMode::Custom,
                    url: Some(owner_proxy_url),
                    ..Default::default()
                },
            )
            .unwrap();

        let mut provider = JsPluginProvider::from_source(PROXY_PLUGIN)
            .unwrap()
            .with_proxy(proxy_store.clone());
        provider.hydrate_capabilities().await;
        let owner: Arc<dyn MediaProvider> = Arc::new(provider);
        let registry = Arc::new(Registry::new());
        registry.register(owner.clone());

        let adapter = JsCspAdapter::new(
            &registry,
            &owner,
            "tvbox_sub_proxy",
            "独立代理子源",
            "{}",
            Some(1),
            &[],
        )
        .unwrap();

        // 1. 子源未配置独立代理时，自动回退宿主插件代理
        let sections_fallback = adapter.home().await.unwrap();
        assert_eq!(sections_fallback[0].title, "via-owner-proxy");
        assert_eq!(owner_hits.load(Ordering::SeqCst), 1);
        assert_eq!(sub_hits.load(Ordering::SeqCst), 0);

        // 2. 子源配置独立代理后，子源走独立代理，宿主仍走宿主代理
        proxy_store
            .set(
                "tvbox_sub_proxy",
                crate::proxy::ProxyConfig {
                    mode: crate::proxy::ProxyMode::Custom,
                    url: Some(sub_proxy_url),
                    ..Default::default()
                },
            )
            .unwrap();
        let sections_sub = adapter.home().await.unwrap();
        assert_eq!(sections_sub[0].title, "via-sub-proxy");
        assert_eq!(sub_hits.load(Ordering::SeqCst), 1);

        let sections_owner = owner.home().await.unwrap();
        assert_eq!(sections_owner[0].title, "via-owner-proxy");
        assert_eq!(owner_hits.load(Ordering::SeqCst), 2);
    }
}

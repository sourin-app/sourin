//! Keep opaque episode selectors stable, without persisting signed URLs or request headers.
use super::*;
use crate::provider::{MediaProvider, ShareExpansion};
use crate::model::Result as ProviderResult;

const PREFIX: &str = "share-v1:";

type Owner = Arc<dyn MediaProvider>;

fn active(state: &AppState, p: &Owner) -> ProviderResult<()> {
    if state.registry.get_enabled(&p.manifest().id).is_some_and(|current| Arc::ptr_eq(&current, p)) {
        Ok(())
    } else {
        Err(ProviderError::parse("分享插件已变更，请刷新详情"))
    }
}

async fn claim(state: &AppState, mid: &MediaId, raw: &str) -> ProviderResult<Option<(Owner, u64)>> {
    if !crate::tvbox::starts_http(raw) { return Ok(None); }
    let Ok(url) = reqwest::Url::parse(raw) else { return Ok(None) };
    let Some(host) = url.domain() else { return Ok(None) };
    if !url.username().is_empty() || url.password().is_some() || host == "localhost"
        || matches!(url.path().rsplit('.').next().unwrap_or("").to_ascii_lowercase().as_str(),
            "m3u8" | "mpd" | "mp4" | "mkv" | "ts" | "flv" | "webm" | "mov" | "mp3" | "aac") {
        return Ok(None);
    }
    for (lease, generation, hosts) in state.registry.share_resolvers() {
        let owner = lease.provider;
        if owner.manifest().id == mid.provider { continue; }
        let Some(resolver) = owner.share_resolver() else { continue };
        let probe = if hosts.iter().any(|h| h == host) {
            raw.to_owned()
        } else if hosts.is_empty() && url.query().is_none() && url.fragment().is_none()
            && (url.path().starts_with("/s/") || url.path().starts_with("/share/")) {
            url.origin().ascii_serialization()
        } else { continue };
        if resolver.can_handle_url(&probe).await? {
            active(state, &owner)?;
            return Ok(Some((owner, generation)));
        }
    }
    Ok(None)
}

fn digest(parts: &[&str]) -> String {
    let mut ctx = ring::digest::Context::new(&ring::digest::SHA256);
    for part in parts {
        ctx.update(&(part.len() as u64).to_be_bytes());
        ctx.update(part.as_bytes());
    }
    ctx.finish().as_ref().iter().map(|b| format!("{b:02x}")).collect()
}

fn selector(mid: &MediaId, parent: &Episode, owner: &str, child: &Episode) -> String {
    let key = digest(&[&mid.provider, &mid.native, &parent.flag, &parent.id, owner, &child.flag, &child.id]);
    format!("{PREFIX}{key}")
}

async fn expanded(state: &AppState, mid: &MediaId, parent: &Episode, refresh: bool)
    -> ProviderResult<Option<(Owner, ShareExpansion)>> {
    let Some((owner, generation)) = claim(state, mid, &parent.id).await? else { return Ok(None) };
    let resolver = owner.share_resolver().ok_or_else(stale)?;
    static CACHE: OnceLock<PlaybackTtlCache<Option<ShareExpansion>, ProviderError>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| PlaybackTtlCache::new(Duration::from_secs(60), 128));
    let (_, source_generation) = state.registry.playback_route(mid).ok_or_else(stale)?;
    let key = format!("{generation}:{source_generation}:{}", digest(&[&mid.native,&parent.id,&parent.flag]));
    let expansion = cache.get_or_fetch(key, refresh, Option::is_some, || resolver.expand_share(&parent.id)).await?;
    active(state, &owner)?;
    Ok(expansion.map(|d| (owner, d)))
}

pub(super) async fn expand(state: &AppState, mid: &MediaId, episodes: Vec<Episode>, sources: &mut [PlaySource], refresh: bool)
    -> ProviderResult<Vec<Episode>> {
    if !episodes.iter().any(|e| crate::tvbox::starts_http(&e.id)) || state.registry.share_resolvers().is_empty() {
        return Ok(episodes);
    }
    let mut out = Vec::new();
    let mut changed = std::collections::HashSet::new();
    let mut ids = std::collections::HashSet::new();
    for parent in episodes {
        let maybe = match expanded(state, mid, &parent, refresh).await {
            Ok(value) => value,
            Err(error) => {
                // 单个分享失效、风控或解析失败不应让整条详情不可用；
                // 保留原始分享链接作为兜底，其余分享继续展开。
                log::warn!(
                    "分享展开失败，保留原始链接 provider={} kind={:?} err={}",
                    mid.provider, error.kind, error.message
                );
                None
            }
        };
        let Some((owner, expansion)) = maybe else {
            out.push(parent);
            continue;
        };
        changed.insert(parent.flag.clone());
        for mut child in expansion.episodes {
            child.id = selector(mid, &parent, &owner.manifest().id, &child);
            if !ids.insert(child.id.clone()) { return Err(stale()); }
            child.flag.clone_from(&parent.flag);
            child.player_id.clone_from(&parent.player_id);
            out.push(child);
        }
    }
    for line in sources {
        if changed.contains(&line.code) || (changed.contains("") && changed.len()==1 && out.iter().all(|e| e.flag.is_empty()) && line.count==1) {
            line.count = out.iter().filter(|ep| ep.flag == line.code || ep.flag.is_empty()).count() as u32;
        }
    }
    Ok(out)
}

fn stale() -> ProviderError { ProviderError::parse("分享剧集已变更，请刷新后重新选择") }

fn tag_share_owner_error(mut err: ProviderError, owner: &Owner) -> ProviderError {
    let manifest = owner.manifest();
    let caps = &manifest.capabilities;
    if (err.kind == crate::model::ErrorKind::Unauthorized || err.needs_login || err.login_kind.is_some())
        && (caps.login_required || caps.login_supported)
    {
        if err.login_provider.is_none() {
            err.login_provider = Some(manifest.id.clone());
        }
        if err.login_kind.is_none() {
            err.login_kind = Some(format!("site:{}", manifest.id));
        }
    }
    err
}

async fn selected(state: &AppState, mid: &MediaId, provider: &Owner, req: &PlayRequest, wanted: &str) -> ProviderResult<Vec<StreamCandidate>> {
    let (_, generation) = state.registry.playback_route(mid).ok_or_else(stale)?;
    let proxy_rev = state.proxy.policy_revision();
    let line = req.source_code.as_deref().or(req.flag.as_deref()).unwrap_or_default();
    let key = playback_cache_key(generation, proxy_rev, &mid.provider, &mid.native, "");
    let raw = detail_cache().get_or_fetch(key, false, |_| false, || provider.detail(mid)).await;
    let mut parents = raw.map(|d| d.episodes).unwrap_or_default();
    let mut seen = std::collections::HashSet::new();
    for pass in 0..2 {
        if pass == 1 {
            let key = playback_cache_key(generation, proxy_rev, &mid.provider, &mid.native, line);
            parents = episodes_cache().get_or_fetch(key, false, |_| false, || async {
                provider.episodes(mid, line).await.map_err(|e| e.message)
            }).await.map_err(|_| stale())?;
        }
        for parent in parents.drain(..) {
            if req.flag.as_ref().is_some_and(|f| !f.is_empty() && !parent.flag.is_empty() && f != &parent.flag)
                || !seen.insert((parent.flag.clone(),parent.id.clone())) { continue; }
            let Some((owner, expansion)) = expanded(state, mid, &parent, false).await? else { continue };
            let mut matches = expansion.episodes.iter().filter(|child| selector(mid,&parent,&owner.manifest().id,child) == wanted);
            let Some(child) = matches.next() else { continue };
            if matches.next().is_some() { return Err(stale()); }
            let child_req = PlayRequest {
                episode_id: Some(child.id.clone()), episode_title: Some(child.title.clone()),
                episode_order: Some(child.order), quality: req.quality.clone(),
                flag: Some(child.flag.clone()), source_code: child.player_id.clone(), extra: None,
            };
            let result = owner
                .share_resolver()
                .ok_or_else(stale)?
                .resolve_share(&parent.id, &child_req)
                .await
                .map_err(|e| tag_share_owner_error(e, &owner))?;
            active(state, &owner)?;
            return Ok(result);
        }
    }
    Err(stale())
}

pub(super) async fn resolve(state: &AppState, mid: &MediaId, provider: &Owner, req: &PlayRequest) -> ProviderResult<Vec<StreamCandidate>> {
    if let Some(wanted) = req.episode_id.as_deref().filter(|s| s.starts_with(PREFIX)) {
        return selected(state, mid, provider, req, wanted).await;
    }
    let candidates = provider.resolve(mid, req).await?;
    if state.registry.share_resolvers().is_empty() { return Ok(candidates); }
    let mut out = Vec::new();
    for candidate in candidates {
        if let Some((owner, _)) = claim(state, mid, &candidate.url).await? {
            let mapped = PlayRequest { quality: req.quality.clone(), episode_title: req.episode_title.clone(),
                episode_order: req.episode_order, ..Default::default() };
            let streams = owner
                .share_resolver()
                .ok_or_else(stale)?
                .resolve_share(&candidate.url, &mapped)
                .await
                .map_err(|e| tag_share_owner_error(e, &owner))?;
            active(state, &owner)?;
            out.extend(streams);
        } else { out.push(candidate); }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::plugins::JsPluginProvider;
    use axum::{Router, routing::get, http::HeaderMap};

    #[tokio::test]
    async fn share_selection_proxy_order_and_login_are_enforced() {
        let dir = std::env::temp_dir().join(format!("share-route-{}-{}", std::process::id(),
            std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()));
        std::fs::create_dir(&dir).unwrap();
        std::fs::write(dir.join("github-discovery.json"), r#"{"automatic":false}"#).unwrap();
        std::fs::write(dir.join("tvbox-update-schedule.json"), r#"{"enabled":false}"#).unwrap();
        let state = AppState::bootstrap(dir.clone()).await.unwrap();
        let socket = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = socket.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let app = Router::new().route("/two.mp4", get(|headers: HeaderMap| async move {
                assert_eq!(headers["x-fixture"], "two");
                ([("Content-Type", "video/mp4")], "selected-second")
            }));
            axum::serve(socket, app).await.unwrap();
        });
        let register = |src: &str| {
            let plugin = JsPluginProvider::from_source(src).unwrap().with_data_dir(dir.clone());
            state.registry.register_with_default_enabled(Arc::new(plugin), true);
        };
        register(r#"/** @id origin-a @name Origin */
            const url='https://share.example.invalid/s/demo';
            globalThis.plugin={async detail(){return {id:'movie', title:'Item', sources:[{code:'x',title:'X',count:1}],
                episodes:[{id:url,title:'Share',order:1,flag:'x'}]};},resolve(){return [{url,kind:'web_embed'}]}};"#);
        register(&r#"/** @id handler-b @name Handler @shareHosts share.example.invalid */
            globalThis.plugin={canHandleUrl:u=>u.endsWith('/s/demo'),
                expandShare(){return {episodes:[{id:'one',title:'One'},{id:'two',title:'Two'}]};},
                resolveShare(u,r){if(r.episodeId!=='two')throw Error('parse: wrong episode');
                    return [{url:'http://ADDR/two.mp4',kind:'mp4',headers:[['X-Fixture','two']],notWebReady:true}];}};"#.replace("ADDR", &addr.to_string()));
        register(r#"/** @id handler-c @name Other @shareHosts share.example.invalid */
            globalThis.plugin={canHandleUrl(){return true},resolveShare(){throw Error('unauthorized: login')}};"#);
        state.registry.reorder(&["handler-b".into(), "handler-c".into()]);
        let detail = get_detail(&state, "origin-a", "movie").await.unwrap();
        assert_eq!(detail.sources[0].count, 2);
        let episodes = get_episodes(&state, "origin-a", "movie", "x").await.unwrap();
        assert_eq!(episodes.len(), 2);
        assert_eq!(episodes[1].id, detail.episodes[1].id);
        assert!(!episodes[1].id.contains("demo"));
        let req = PlayRequest { episode_id: Some(episodes[1].id.clone()), flag: Some("x".into()), ..Default::default() };
        let streams = resolve_stream(&state, "origin-a", "movie", Some(req.clone())).await.unwrap();
        assert_ne!(streams[0].url, format!("http://{addr}/two.mp4"));
        let client = reqwest::Client::builder().no_proxy().build().unwrap();
        let body = client.get(&streams[0].url).send().await.unwrap().text().await.unwrap();
        assert_eq!(body, "selected-second");
        state.registry.reorder(&["handler-c".into(), "handler-b".into()]);
        let result = resolve_stream_with_health(&state, "origin-a", "movie", None).await.result;
        assert!(matches!(result, Err(ResolveError::Provider(e)) if matches!(e.kind, crate::model::ErrorKind::Unauthorized)));
        state.registry.set_enabled("handler-c", false);
        state.registry.set_enabled("handler-b", false);
        assert!(resolve_stream(&state, "origin-a", "movie", Some(req)).await.is_err());
        assert_eq!(get_detail(&state, "origin-a", "movie").await.unwrap().episodes.len(), 1);
        server.abort();
        drop(state);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn failed_share_expansion_keeps_raw_link_and_other_episodes() {
        let dir = std::env::temp_dir().join(format!(
            "share-expand-fail-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir(&dir).unwrap();
        std::fs::write(dir.join("github-discovery.json"), r#"{"automatic":false}"#).unwrap();
        std::fs::write(dir.join("tvbox-update-schedule.json"), r#"{"enabled":false}"#).unwrap();
        let state = AppState::bootstrap(dir.clone()).await.unwrap();
        let register = |src: &str| {
            let plugin = JsPluginProvider::from_source(src).unwrap().with_data_dir(dir.clone());
            state.registry.register_with_default_enabled(Arc::new(plugin), true);
        };
        register(r#"/** @id origin-fail @name Origin */
            const good='https://share.example.invalid/s/good';
            const bad='https://share.example.invalid/s/bad';
            globalThis.plugin={async detail(){return {id:'movie', title:'Item',
                sources:[{code:'x',title:'X',count:2}],
                episodes:[{id:good,title:'Good',order:1,flag:'x'},{id:bad,title:'Bad',order:2,flag:'x'}]};
            },resolve(id){return [{url:id,kind:'web_embed'}]}};"#);
        register(r#"/** @id handler-good @name Good @shareHosts share.example.invalid */
            globalThis.plugin={canHandleUrl:u=>u.endsWith('/good'),
                expandShare(){return {episodes:[{id:'one',title:'One'}]};},
                resolveShare(){return [{url:'http://127.0.0.1:9/good.mp4',kind:'mp4'}]}};"#);
        register(r#"/** @id handler-dead @name Dead @shareHosts share.example.invalid */
            globalThis.plugin={canHandleUrl(){return true},
                expandShare(){throw Error('not_found: 分享已失效')},
                resolveShare(){throw Error('not_found: 分享已失效')}};"#);
        state.registry.reorder(&["handler-good".into(), "handler-dead".into()]);
        let detail = get_detail(&state, "origin-fail", "movie").await.unwrap();
        assert_eq!(detail.episodes.len(), 2);
        assert!(detail.episodes[0].id.starts_with("share-v1:"));
        assert_eq!(detail.episodes[1].id, "https://share.example.invalid/s/bad");
        assert_eq!(detail.sources[0].count, 2);
        drop(state);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn share_unauthorized_carries_share_owner_login_provider_and_kind() {
        let dir = std::env::temp_dir().join(format!(
            "share-login-owner-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir(&dir).unwrap();
        std::fs::write(dir.join("github-discovery.json"), r#"{"automatic":false}"#).unwrap();
        std::fs::write(dir.join("tvbox-update-schedule.json"), r#"{"enabled":false}"#).unwrap();
        let state = AppState::bootstrap(dir.clone()).await.unwrap();
        let origin_src = r#"/** @id origin-no-login @name OriginNoLogin */
            const url='https://share.example.invalid/s/auth-demo';
            globalThis.plugin={
                async detail(){
                    return {
                        id:'movie', title:'Item',
                        sources:[{code:'s',title:'Share',count:1}],
                        episodes:[{id:url,title:'Share',order:1,flag:'s'}]
                    };
                },
                resolve(){return [{url,kind:'web_embed'}]}
            };"#;
        let handler_src = r#"/** @id handler-login @name LoginShare @shareHosts share.example.invalid */
            globalThis.plugin={
                capabilities:{loginSupported:true},
                canHandleUrl:u=>u.endsWith('/s/auth-demo'),
                expandShare(){return {episodes:[{id:'ep1',title:'Ep 1'}]};},
                resolveShare(){throw Error('unauthorized: 请先登录网盘插件')}
            };"#;
        for src in [origin_src, handler_src] {
            let mut plugin = JsPluginProvider::from_source(src).unwrap().with_data_dir(dir.clone());
            plugin.hydrate_capabilities().await;
            state.registry.register_with_default_enabled(Arc::new(plugin), true);
        }
        state.registry.reorder(&["handler-login".into()]);
        let detail = get_detail(&state, "origin-no-login", "movie").await.unwrap();
        let ep_id = detail.episodes[0].id.clone();
        assert!(ep_id.starts_with("share-v1:"));
        let req = PlayRequest {
            episode_id: Some(ep_id),
            flag: Some("s".into()),
            ..Default::default()
        };
        let err = resolve_stream_with_health(&state, "origin-no-login", "movie", Some(req))
            .await
            .result
            .unwrap_err();
        match err {
            ResolveError::Provider(e) => {
                assert_eq!(e.kind, crate::model::ErrorKind::Unauthorized);
                assert_eq!(e.login_provider.as_deref(), Some("handler-login"));
                assert_eq!(e.login_kind.as_deref(), Some("site:handler-login"));
            }
            other => panic!("expected Provider error, got {other:?}"),
        }
        drop(state);
        std::fs::remove_dir_all(dir).unwrap();
    }
}

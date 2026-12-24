use super::*;
use crate::model::PersistedProvider;
use crate::plugins::csp_adapter::JsCspAdapter;
use crate::registry::Registry;
use crate::state::AppState;

pub(super) fn external_api(api: &str) -> bool {
    crate::csp::is_csp(api)
        && !crate::csp::is_implemented(api)
        && !crate::csp::config::is_settings_placeholder(api)
        && crate::csp::SubscriptionTool::from_site(Some(3), api).is_none()
}

// 已停用或暂时缺失的声明也保留边界，不能把插件私有参数解释为下载地址。
#[derive(Default)]
pub(crate) struct Claims {
    reserved: HashSet<String>,
    active: HashMap<String, Arc<dyn MediaProvider>>,
}

impl Claims {
    pub(crate) fn installed(registry: &Registry) -> Self {
        let mut claims = Self::default();
        for manifest in registry.manifests().into_iter().filter(|m| m.kind == "js") {
            let Some(provider) = registry.get(&manifest.id) else { continue };
            let Some(js) = provider.as_js_plugin() else { continue };
            let enabled = manifest.working && registry.get_enabled(&manifest.id)
                .is_some_and(|p| Arc::ptr_eq(&p, &provider));
            for class in js.declared_csp_classes() {
                let api = format!("csp_{class}");
                if !external_api(&api) { continue; }
                claims.reserved.insert(class.clone());
                if enabled {
                    claims.active.entry(class).or_insert_with(|| provider.clone());
                }
            }
        }
        claims
    }

    pub(super) fn snapshot(state: &AppState) -> std::result::Result<Self, String> {
        let mut claims = Self::installed(&state.registry);
        let sources = state.third_party.read().map_err(|_| "第三方源列表不可用")?;
        for config in sources.iter() {
            if let PersistedProvider::Tvbox { api, .. } = config {
                if let Some(class) = crate::csp::class_of(api).filter(|_| external_api(api)) {
                    claims.reserved.insert(class.to_owned());
                }
            }
        }
        Ok(claims)
    }

    pub(super) fn reserved(&self, api: &str) -> bool {
        crate::csp::class_of(api).is_some_and(|class| self.reserved.contains(class))
    }

    pub(crate) fn active(&self, api: &str) -> bool {
        crate::csp::class_of(api).is_some_and(|class| self.active.contains_key(class))
    }

    fn build(&self, config: &PersistedProvider, registry: &Arc<Registry>)
        -> std::result::Result<(Arc<dyn MediaProvider>, String), String> {
        let PersistedProvider::Tvbox { id, name, api, ext, categories, searchable, parsers } = config else {
            return Err("需要持久化 TVBox 点播源配置".into());
        };
        let owner = crate::csp::class_of(api).and_then(|class| self.active.get(class))
            .ok_or_else(|| crate::csp::unimplemented_reason(api))?;
        if registry.get(id).is_some_and(|p| p.manifest().kind != "tvbox") {
            return Err("订阅子源与已注册来源标识冲突".into());
        }
        let adapter = JsCspAdapter::new(registry, owner, id, name, ext.as_deref().unwrap_or_default(), *searchable, parsers)?;
        let manifest = owner.manifest();
        let identity = format!("{api}:{}:{}", manifest.id, manifest.version);
        let tag = crate::health_config::tvbox_vod_tag(id, &identity, categories, ext.as_deref(), parsers, adapter.manifest().capabilities.search)?;
        Ok((Arc::new(adapter), tag))
    }
}

pub(crate) fn build_registered_site_provider(
    config: &PersistedProvider,
    proxy: Arc<crate::proxy::ProxyStore>,
    registry: &Arc<Registry>,
) -> std::result::Result<(Arc<dyn MediaProvider>, String), String> {
    if matches!(config, PersistedProvider::Tvbox { api, .. } if external_api(api)) {
        return Claims::installed(registry).build(config, registry);
    }
    build_persisted_site_provider(config, proxy)
}

pub(crate) fn refresh_csp_adapters(state: &AppState) -> std::result::Result<(), String> {
    let registry = &state.registry;
    let claims = Claims::installed(registry);
    let sources = state.third_party.read().map_err(|_| "第三方源列表不可用")?;
    let disabled = crate::commands::load_disabled(&state.data_dir);
    let selection = crate::tvbox_aggregate::load(&state.data_dir);
    let mut failures = crate::persist::load_restore_failures(&state.data_dir);
    let mut changed = false;
    for config in sources.iter() {
        let PersistedProvider::Tvbox { id, api, .. } = config else { continue };
        if !external_api(api) { continue; }
        changed = true;
        failures.retain(|row| row.id != *id);
        match claims.build(config, registry) {
            Ok((provider, tag)) => {
                let enabled = crate::source_catalog::provider_enabled(provider.manifest(), &disabled, &selection);
                registry.register_with_default_enabled_and_health(provider, enabled, Some(tag));
            }
            Err(reason) => {
                if registry.get(id).is_some_and(|p| p.manifest().kind == "tvbox") {
                    registry.unregister(id);
                }
                failures.push(crate::persist::RestoreFailure { id: id.clone(), api: api.clone(), reason });
            }
        }
    }
    if changed {
        registry.apply_saved_or_default_order(&crate::commands::load_order(&state.data_dir));
        crate::persist::write_restore_failures(&state.data_dir, &failures)?;
    }
    Ok(())
}

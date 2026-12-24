//! Identity metadata for the exact provider instance executing a request.
use std::fmt::Write;
use std::sync::Arc;

use crate::model::TvboxCategoryEntry;
use crate::provider::MediaProvider;

#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub struct HealthLease {
    pub provider_id: String,
    pub config_tag: String,
}

#[derive(Clone)]
pub struct ProviderLease {
    pub provider: Arc<dyn MediaProvider>,
    pub health: Option<HealthLease>,
}

pub struct HealthOutcome<T, E = String> {
    pub result: Result<T, E>,
    pub health: Option<HealthLease>,
}

pub(crate) fn tvbox_vod_tag(
    id: &str,
    api: &str,
    categories: &[TvboxCategoryEntry],
    ext: Option<&str>,
    parsers: &[String],
    search_allowed: bool,
) -> Result<String, String> {
    // Only values actually consumed on the chosen construction branch. Category
    // names are presentation; keep order, ids and parent ids used for routing.
    let categories: Vec<_> = categories.iter().map(|c| (&c.id, &c.pid)).collect();
    // Preserve legacy identities for the default permitted policy. A restriction
    // changes request eligibility and must not inherit the old request health.
    let bytes = if search_allowed {
        serde_json::to_vec(&("tvbox-vod-v1", id, api, categories, ext, parsers))
    } else {
        serde_json::to_vec(&("tvbox-vod-v1", id, api, categories, ext, parsers, false))
    }
        .map_err(|_| "无法编码 TVBox 源配置身份".to_string())?;
    let digest = ring::digest::digest(&ring::digest::SHA256, &bytes);
    let mut tag = String::from("tvbox-vod-v1:");
    for byte in digest.as_ref() {
        write!(&mut tag, "{byte:02x}").expect("writing to String is infallible");
    }
    Ok(tag)
}

/// 计算指定源当前生效代理策略摘要（含 `policy_revision`、生效代理配置与密码存在态），
/// 供 `configTag` 叠加使用，使全局或源级代理策略变更后旧健康记录自动失效。
pub(crate) fn proxy_policy_digest(proxy: &crate::proxy::ProxyStore, provider: &str) -> String {
    let (effective, cred_key) = proxy.resolve_effective(provider);
    let policy_revision = proxy.policy_revision();
    let has_password = crate::proxy::get_proxy_password(&cred_key).is_some();
    let bytes = serde_json::to_vec(&(
        "proxy-policy-v1",
        policy_revision,
        effective.mode,
        effective.url.as_deref(),
        &effective.bypass,
        effective.scope,
        effective.username.as_deref(),
        has_password,
    ))
    .unwrap_or_else(|_| format!("proxy-policy-v1:{policy_revision}").into_bytes());
    let digest = ring::digest::digest(&ring::digest::SHA256, &bytes);
    let mut out = String::with_capacity(64);
    for byte in digest.as_ref() {
        write!(&mut out, "{byte:02x}").expect("writing to String is infallible");
    }
    out
}

/// 将源当前生效的代理策略摘要与 `policy_revision` 混入基础 `config_tag`，
/// 保持 `tvbox-vod-v1:<64-hex>` 版本化格式契约不变。
pub(crate) fn apply_proxy_to_config_tag(
    base_tag: &str,
    proxy: &crate::proxy::ProxyStore,
    provider: &str,
) -> String {
    let proxy_digest = proxy_policy_digest(proxy, provider);
    let bytes = serde_json::to_vec(&("tvbox-vod-proxy-v1", base_tag, proxy_digest.as_str()))
        .unwrap_or_else(|_| format!("{base_tag}:{proxy_digest}").into_bytes());
    let digest = ring::digest::digest(&ring::digest::SHA256, &bytes);
    let mut tag = String::from("tvbox-vod-v1:");
    for byte in digest.as_ref() {
        write!(&mut tag, "{byte:02x}").expect("writing to String is infallible");
    }
    tag
}

/// 对外吐出 `HealthLease` 前叠加当前生效代理策略摘要，确保代理切换后旧健康记录自动失效。
pub(crate) fn apply_proxy_to_health_lease(
    lease: HealthLease,
    proxy: &crate::proxy::ProxyStore,
) -> HealthLease {
    let config_tag = apply_proxy_to_config_tag(&lease.config_tag, proxy, &lease.provider_id);
    HealthLease {
        provider_id: lease.provider_id,
        config_tag,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn categories() -> Vec<TvboxCategoryEntry> {
        vec![
            TvboxCategoryEntry { id: "1".into(), name: "Movies".into(), pid: None },
            TvboxCategoryEntry { id: "2".into(), name: "Series".into(), pid: Some("1".into()) },
        ]
    }

    #[test]
    fn tags_are_stable_sha256_and_exclude_category_display_names() {
        let mut rows = categories();
        let tag = tvbox_vod_tag("source", "https://example.test/api", &rows, None, &[], true).unwrap();
        assert_eq!(tag, tvbox_vod_tag("source", "https://example.test/api", &rows, None, &[], true).unwrap());
        assert_eq!(tag.len(), "tvbox-vod-v1:".len() + 64);
        assert!(tag.strip_prefix("tvbox-vod-v1:").unwrap().bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)));
        rows[0].name = "Renamed display only".into();
        assert_eq!(tag, tvbox_vod_tag("source", "https://example.test/api", &rows, None, &[], true).unwrap());
    }

    #[test]
    fn tags_change_for_each_semantic_construction_input() {
        let rows = categories();
        let parsers = vec!["https://parser.test/?url=".into()];
        let tag = tvbox_vod_tag("source", "https://example.test/api", &rows, Some("ext-a"), &parsers, true).unwrap();
        let mut id_changed = rows.clone();
        id_changed[0].id = "3".into();
        let mut pid_changed = rows.clone();
        pid_changed[1].pid = None;
        let mut reversed = rows.clone();
        reversed.reverse();
        let variants = [
            tvbox_vod_tag("other", "https://example.test/api", &rows, Some("ext-a"), &parsers, true),
            tvbox_vod_tag("source", "https://other.test/api", &rows, Some("ext-a"), &parsers, true),
            tvbox_vod_tag("source", "https://example.test/api", &id_changed, Some("ext-a"), &parsers, true),
            tvbox_vod_tag("source", "https://example.test/api", &pid_changed, Some("ext-a"), &parsers, true),
            tvbox_vod_tag("source", "https://example.test/api", &reversed, Some("ext-a"), &parsers, true),
            tvbox_vod_tag("source", "https://example.test/api", &rows, Some("ext-b"), &parsers, true),
            tvbox_vod_tag("source", "https://example.test/api", &rows, Some("ext-a"), &[], true),
        ];
        for variant in variants { assert_ne!(tag, variant.unwrap()); }
    }

    #[test]
    fn persisted_rebuild_and_provider_rename_keep_the_same_tag() {
        let config = crate::model::PersistedProvider::Tvbox {
            searchable: None,
            id: "source".into(), name: "Display A".into(),
            api: "https://example.test/api.php/provide/vod/".into(),
            categories: categories(), parsers: vec![], ext: None,
        };
        let proxy = Arc::new(crate::proxy::ProxyStore::new());
        let (first, tag) = crate::tvbox::build_persisted_site_provider(&config, proxy.clone()).unwrap();
        let encoded = serde_json::to_vec(&config).unwrap();
        let mut restored: crate::model::PersistedProvider = serde_json::from_slice(&encoded).unwrap();
        let (_, restored_tag) = crate::tvbox::build_persisted_site_provider(&restored, proxy.clone()).unwrap();
        assert_eq!(tag, restored_tag);
        if let crate::model::PersistedProvider::Tvbox { name, categories, .. } = &mut restored {
            *name = "Display B".into();
            categories[0].name = "Category B".into();
        }
        let (renamed, renamed_tag) = crate::tvbox::build_persisted_site_provider(&restored, proxy).unwrap();
        assert_ne!(first.manifest().name, renamed.manifest().name);
        assert_eq!(tag, renamed_tag);
    }

    #[test]
    fn config_tag_changes_when_global_or_provider_proxy_changes() {
        use crate::proxy::{ProxyConfig, ProxyMode, ProxyScope, ProxyStore, GLOBAL_PROXY};

        let base = tvbox_vod_tag("src-1", "https://example.test/api", &categories(), None, &[], true).unwrap();
        let store = ProxyStore::new();

        // 同一代理策略下稳定且满足 tvbox-vod-v1:<64-hex> 契约
        let initial = apply_proxy_to_config_tag(&base, &store, "src-1");
        assert_eq!(initial, apply_proxy_to_config_tag(&base, &store, "src-1"));
        assert_eq!(initial.len(), "tvbox-vod-v1:".len() + 64);
        assert!(initial
            .strip_prefix("tvbox-vod-v1:")
            .unwrap()
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)));

        // 全局代理变更 -> configTag 必变
        store
            .set(
                GLOBAL_PROXY,
                ProxyConfig {
                    mode: ProxyMode::Custom,
                    url: Some("http://127.0.0.1:7890".into()),
                    ..Default::default()
                },
            )
            .unwrap();
        let after_global = apply_proxy_to_config_tag(&base, &store, "src-1");
        assert_ne!(initial, after_global);

        // 源级代理改为 Global / Custom -> configTag 必变
        store
            .set(
                "src-1",
                ProxyConfig {
                    mode: ProxyMode::Global,
                    scope: ProxyScope::All,
                    ..Default::default()
                },
            )
            .unwrap();
        let after_provider_global = apply_proxy_to_config_tag(&base, &store, "src-1");
        assert_ne!(after_global, after_provider_global);

        // 仅 invalidate_clients（如改代理密码触发 policy_revision 递增）-> configTag 必变
        store.invalidate_clients();
        let after_invalidate = apply_proxy_to_config_tag(&base, &store, "src-1");
        assert_ne!(after_provider_global, after_invalidate);

        // apply_proxy_to_health_lease 与 apply_proxy_to_config_tag 完全同源
        let lease = apply_proxy_to_health_lease(
            HealthLease {
                provider_id: "src-1".into(),
                config_tag: base.clone(),
            },
            &store,
        );
        assert_eq!(lease.provider_id, "src-1");
        assert_eq!(lease.config_tag, after_invalidate);
    }
}

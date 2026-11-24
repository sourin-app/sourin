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
}

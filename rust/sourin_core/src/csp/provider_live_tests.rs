use super::*;
use crate::csp::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspPlay};

struct LiveFixture(&'static str);

fn item(id: &str) -> CspItem {
    CspItem { id: id.into(), title: format!("Channel {id}"), cover: None, subtitle: None }
}

#[async_trait]
impl CspSite for LiveFixture {
    fn class(&self) -> &'static str { self.0 }
    fn is_live(&self) -> bool { true }
    fn supports_search(&self) -> bool { false }
    async fn home(&self, _: &str) -> std::result::Result<CspHome, String> {
        Ok(CspHome {
            categories: vec![
                CspCategory { id: "available".into(), name: "Sports".into() },
                CspCategory { id: "offline".into(), name: "Offline".into() },
            ],
            items: vec![item("one")],
        })
    }
    async fn list(&self, category: &str, _: u32, _: &str) -> std::result::Result<CspList, String> {
        if category == "offline" { return Err("HTTP 503".into()); }
        Ok(CspList { items: vec![item("one"), item("two")], ..Default::default() })
    }
    async fn search(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> {
        Err("unsupported".into())
    }
    async fn detail(&self, id: &str, _: &str) -> std::result::Result<CspDetail, String> {
        assert_eq!(id, "two");
        Ok(CspDetail { episodes: vec![
            CspEpisode { id: "bad".into(), title: "Offline".into(), flag: "a".into() },
            CspEpisode { id: "good".into(), title: "HD".into(), flag: "b".into() },
        ], ..Default::default() })
    }
    async fn play(&self, flag: &str, id: &str, _: &str) -> std::result::Result<Vec<CspPlay>, String> {
        if id == "bad" { return Err("HTTP 503".into()); }
        assert_eq!((flag, id), ("b", "good"));
        Ok(vec![CspPlay {
            url: "https://fixture.invalid/live.m3u8".into(),
            headers: vec![("Referer".into(), "https://fixture.invalid/".into())], label: None,
        }])
    }
}

#[test]
fn live_csp_manifests_are_not_vod_sources() {
    let provider = CspProvider::for_test("live", Arc::new(LiveFixture("LiveFixture")), "");
    assert!(provider.manifest().capabilities.live);
    assert!(!provider.manifest().capabilities.vod);
    let vod = CspProvider::new("vod", "VOD", "csp_AppGet", "", vec![], false, false).unwrap();
    assert!(!vod.manifest().capabilities.live);
}

#[tokio::test]
async fn live_bridge_preserves_channels_and_headers_when_one_upstream_fails() {
    let provider = CspProvider::for_test("live-fixture", Arc::new(LiveFixture("LiveFixture")), "");
    let channels = provider.live_channels().await.unwrap();
    assert_eq!(channels.iter().map(|channel| channel.id.as_str()).collect::<Vec<_>>(), ["one", "two"]);
    assert_eq!(channels[1].group.as_deref(), Some("Sports"));
    let streams = provider.live_stream("two").await.unwrap();
    assert_eq!(streams.len(), 1);
    assert_eq!(streams[0].kind, StreamKind::Hls);
    assert_eq!(streams[0].label.as_deref(), Some("HD"));
    assert_eq!(streams[0].headers, [("Referer".into(), "https://fixture.invalid/".into())]);
}

#[tokio::test]
async fn live_group_probe_rule_uses_registered_class_not_provider_id() {
    let root = crate::csp::http_context::test_support::scratch("live-probe-class");
    let state = crate::state::AppState::bootstrap(root).await.unwrap();
    for manifest in state.registry.manifests() {
        state.registry.set_enabled(&manifest.id, false);
    }
    for (id, class) in [("fixture-a", "LiveFixture"), ("fixture-b", "SecondFixture")] {
        state.registry.register(Arc::new(CspProvider::for_test(id, Arc::new(LiveFixture(class)), "")));
        state.registry.set_enabled(id, true);
    }
    let groups = crate::commands::get_live_channels(&state).await.unwrap();
    assert_eq!(groups.len(), 2);
    for group in groups {
        assert_eq!(group["probeLiveOnly"], false);
        assert_eq!(group["channels"].as_array().unwrap().len(), 2);
    }
}

use super::*;
use std::collections::VecDeque;
use std::sync::Mutex;

struct ChangingDirectory {
    replies: Mutex<VecDeque<std::result::Result<super::super::CspHome, String>>>,
}

#[async_trait]
impl CspSite for ChangingDirectory {
    fn class(&self) -> &'static str {
        "ChangingDirectory"
    }
    fn supports_search(&self) -> bool {
        false
    }
    async fn home(&self, ext: &str) -> std::result::Result<super::super::CspHome, String> {
        assert_eq!(ext, "current-source-config");
        self.replies
            .lock()
            .unwrap()
            .pop_front()
            .expect("a real refresh must fetch home")
    }
    async fn list(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> {
        Ok(Default::default())
    }
    async fn search(&self, _: &str, _: u32, _: &str) -> std::result::Result<CspList, String> {
        Err("unsupported".into())
    }
    async fn detail(
        &self,
        _: &str,
        _: &str,
    ) -> std::result::Result<super::super::CspDetail, String> {
        Err("unsupported".into())
    }
    async fn play(
        &self,
        _: &str,
        _: &str,
        _: &str,
    ) -> std::result::Result<Vec<super::super::CspPlay>, String> {
        Err("unsupported".into())
    }
}

fn reply(classes: &[(&str, &str)]) -> std::result::Result<super::super::CspHome, String> {
    Ok(super::super::CspHome {
        categories: classes
            .iter()
            .map(|(id, name)| super::super::CspCategory {
                id: (*id).into(),
                name: (*name).into(),
            })
            .collect(),
        ..Default::default()
    })
}

fn restored(replies: Vec<std::result::Result<super::super::CspHome, String>>) -> CspProvider {
    let site = Arc::new(ChangingDirectory {
        replies: Mutex::new(replies.into()),
    });
    let mut provider = CspProvider::for_test("dynamic-directory", site, "current-source-config");
    provider.classes = (0..6)
        .map(|n| TvboxCategoryEntry {
            id: format!("stale-{n}"),
            name: format!("old-{n}"),
            pid: None,
        })
        .collect();
    provider
}

#[tokio::test]
async fn current_categories_replace_six_restored_classes_and_follow_id_name_order_changes() {
    let provider = restored(vec![
        reply(&[("new-c", "Third"), ("new-a", "First"), ("new-b", "Second")]),
        reply(&[("renamed-b", "Renamed"), ("new-c", "Third")]),
        reply(&[]),
    ]);
    let first = provider.categories().await.unwrap();
    assert_eq!(
        first
            .iter()
            .map(|c| (c.id.as_str(), c.name.as_str()))
            .collect::<Vec<_>>(),
        [("new-c", "Third"), ("new-a", "First"), ("new-b", "Second")]
    );
    let second = provider.categories().await.unwrap();
    assert_eq!(
        second
            .iter()
            .map(|c| (c.id.as_str(), c.name.as_str()))
            .collect::<Vec<_>>(),
        [("renamed-b", "Renamed"), ("new-c", "Third")]
    );
    assert!(
        provider.categories().await.unwrap().is_empty(),
        "successful empty directory must remove old categories"
    );
}

#[tokio::test]
async fn home_sections_use_current_directory_instead_of_persisted_ids() {
    let provider = restored(vec![reply(&[("today", "Current category")])]);
    let sections = provider.home().await.unwrap();
    assert_eq!(sections.len(), 1);
    assert_eq!(sections[0].title, "Current category");
    assert!(
        matches!(&sections[0].source,SectionSource::Category { category_id } if category_id=="today")
    );
}

#[tokio::test]
async fn failed_refresh_is_an_error_even_with_restored_categories_then_can_recover() {
    let provider = restored(vec![
        Err("HTTP 503 directory unavailable".into()),
        reply(&[("recovered", "Recovered")]),
    ]);
    let failure = provider
        .categories()
        .await
        .expect_err("saved categories must not pretend a failed request succeeded");
    assert_eq!(failure.kind, ErrorKind::Network);
    assert!(failure.message.contains("503"));
    let recovered = provider.categories().await.unwrap();
    assert_eq!(recovered[0].id, "recovered");
}

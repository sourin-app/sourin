//! 追更引擎 —— 定期检测收藏内容的更新
//!
//! # 工作方式
//!
//! ```text
//! 1. 取出所有 following=1 的收藏（按 last_checked_at 升序，优先查最久没查的）
//! 2. 逐条调用对应 Provider 的 detail() 取当前剧集数
//! 3. 与新集数比较：
//!    新增 = 当前集数 - 上次记录集数
//!    若有新增 → 累加 unread_count，更新 last_episode_count / last_episode_title
//! 4. 结果汇总返回，UI 显示"有 N 部更新"
//! ```
//!
//! # 关键工程约束
//!
//! - **错误隔离**：单个站点失败不能中断整轮巡检（yt-dlp 的 `except: continue` 做法）
//! - **限速**：站点访问要串行 + 间隔，避免被风控（实测某电视台连打 15 次无限流，
//!   但坚果云等有速率限制，故统一加间隔）
//! - **超时保护**：单个 provider 超时不影响其他

use crate::model::{Episode, MediaId};
use crate::registry::Registry;
use crate::store::{Db, Favorite, UpdateInfo};
use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;

/// 本模块统一用 `String` 作为错误类型（追更巡检不应因类型转换而复杂化）
type Res<T> = std::result::Result<T, String>;

fn fold_fullwidth_ascii(input: &str) -> String {
    input
        .chars()
        .map(|c| match c {
            '\u{3000}' => ' ',
            '\u{FF01}'..='\u{FF5E}' => char::from_u32(c as u32 - 0xFEE0).unwrap_or(c),
            other => other,
        })
        .collect()
}

fn contains_ascii_word(haystack_lower: &str, word: &str) -> bool {
    let bytes = haystack_lower.as_bytes();
    let w = word.as_bytes();
    if w.is_empty() || bytes.len() < w.len() {
        return false;
    }
    let mut start = 0;
    while let Some(pos) = haystack_lower[start..].find(word) {
        let idx = start + pos;
        let prev_alpha = idx > 0 && bytes[idx - 1].is_ascii_alphabetic();
        let end = idx + w.len();
        let next_alpha = end < bytes.len() && bytes[end].is_ascii_alphabetic();
        if !prev_alpha && !next_alpha {
            return true;
        }
        start = idx + 1;
    }
    false
}

/// 判定是否为明显非正片附加条目（预告、花絮、彩蛋、特辑、片花、先导、纯享、陪看、采访、PV/CM/MV 等）。
fn is_extra_episode_title(raw_title: &str) -> bool {
    let folded = fold_fullwidth_ascii(raw_title);
    let trimmed = folded.trim();
    if trimmed.is_empty() {
        return false;
    }
    let lower = trimmed.to_lowercase();
    const EXTRA_KEYWORDS: &[&str] = &[
        "预告", "花絮", "彩蛋", "特辑", "片花", "先导", "纯享", "陪看", "采访", "trailer", "teaser",
    ];
    if EXTRA_KEYWORDS.iter().any(|kw| lower.contains(kw)) {
        return true;
    }
    ["pv", "cm", "mv"]
        .iter()
        .any(|word| contains_ascii_word(&lower, word))
}

/// 提取明确纯正片集号（如 `第205集` / `第05话` / `205集` / `EP205` / `205`）；
/// 若带 `上`/`中`/`下`/`part` 等分集后缀则返回 `None`，退回标题去重以免误合并上下集。
fn parse_canonical_episode_number(compact_lower: &str) -> Option<u32> {
    if compact_lower.is_empty() {
        return None;
    }
    let stripped = compact_lower
        .strip_prefix('第')
        .or_else(|| compact_lower.strip_prefix("episode"))
        .or_else(|| compact_lower.strip_prefix("ep"))
        .unwrap_or(compact_lower);
    let digit_len = stripped.bytes().take_while(|b| b.is_ascii_digit()).count();
    if digit_len == 0 {
        return None;
    }
    let num: u32 = stripped[..digit_len].parse().ok()?;
    if num == 0 {
        return None;
    }
    let rest = &stripped[digit_len..];
    let rest = rest
        .strip_prefix('集')
        .or_else(|| rest.strip_prefix('话'))
        .or_else(|| rest.strip_prefix('話'))
        .or_else(|| rest.strip_prefix('期'))
        .or_else(|| rest.strip_prefix('回'))
        .unwrap_or(rest);
    if rest.is_empty() {
        return Some(num);
    }
    // 允许纯画质/版本括号尾缀（如 `第205集(4k)` / `第205集[超清]`）归为同一正片集号
    let inner = rest
        .strip_prefix('(')
        .and_then(|s| s.strip_suffix(')'))
        .or_else(|| rest.strip_prefix('[').and_then(|s| s.strip_suffix(']')));
    if let Some(tag) = inner {
        if matches!(tag, "4k" | "1080p" | "720p" | "hd" | "bd" | "超清" | "高清" | "蓝光" | "国语" | "原声" | "中字") {
            return Some(num);
        }
    }
    None
}

fn canonical_episode_dedup_key(episode: &Episode, fallback_idx: usize) -> String {
    let folded = fold_fullwidth_ascii(&episode.title);
    let compact: String = folded
        .chars()
        .filter(|c| !c.is_whitespace())
        .flat_map(|c| c.to_lowercase())
        .collect();
    if compact.is_empty() {
        let id = episode.id.trim();
        return if id.is_empty() {
            format!("idx:{fallback_idx}")
        } else {
            format!("id:{id}")
        };
    }
    if let Some(num) = parse_canonical_episode_number(&compact) {
        return format!("ep:{num}");
    }
    format!("title:{compact}")
}

fn raw_longest_line_count(episodes: &[Episode]) -> u32 {
    let mut counts: HashMap<&str, u32> = HashMap::new();
    let mut longest = 0u32;
    for episode in episodes {
        let line = match episode.flag.trim() {
            "" => "default",
            flag => flag,
        };
        let count = counts.entry(line).or_insert(0);
        *count += 1;
        if *count > longest {
            longest = *count;
        }
    }
    longest
}

fn summarize_slice<'a>(episodes: &[&'a Episode]) -> (u32, Option<&'a str>) {
    let mut seen_by_line: HashMap<&'a str, HashSet<String>> = HashMap::new();
    let mut counts: HashMap<&'a str, u32> = HashMap::new();
    let mut longest = 0u32;
    let mut latest = None;
    for (idx, episode) in episodes.iter().copied().enumerate() {
        let line = match episode.flag.trim() {
            "" => "default",
            flag => flag,
        };
        let key = canonical_episode_dedup_key(episode, idx);
        if !seen_by_line.entry(line).or_default().insert(key) {
            continue;
        }
        let count = counts.entry(line).or_insert(0);
        *count += 1;
        if *count > longest {
            longest = *count;
            latest = Some(episode.title.as_str());
        }
    }
    (longest.max(1), latest)
}

fn episode_summary(episodes: &[Episode]) -> (u32, Option<&str>) {
    if episodes.is_empty() {
        return (1, None);
    }
    let main_only: Vec<&Episode> = episodes
        .iter()
        .filter(|ep| !is_extra_episode_title(&ep.title))
        .collect();
    if main_only.is_empty() {
        return (0, None);
    }
    summarize_slice(&main_only)
}

/// 追更引擎
pub struct FollowEngine {
    registry: Arc<Registry>,
    db: Arc<Db>,
}

impl FollowEngine {
    pub fn new(registry: Arc<Registry>, db: Arc<Db>) -> Self {
        Self { registry, db }
    }

    /// 检查全部追更条目
    ///
    /// `max_items` 限制单轮检查数量（避免一次请求过多被风控）。
    pub async fn check_all(&self, max_items: usize) -> Res<Vec<UpdateInfo>> {
        let following = self.db.list_following()?;
        let mut updates = Vec::new();

        for fav in following.into_iter().take(max_items) {
            // 单个失败不中断整轮（错误隔离）
            match self.check_one(&fav).await {
                Ok(Some(info)) => updates.push(info),
                Ok(None) => {}
                Err(e) => {
                    log::warn!("追更检查失败 {}: {e}", fav.key);
                }
            }
            // 串行 + 间隔，避免触发站点风控
            tokio::time::sleep(Duration::from_millis(400)).await;
        }

        // 记录巡检时间
        let now = chrono::Utc::now().timestamp_millis();
        let _ = self.db.set_meta("last_follow_check", &now.to_string());

        Ok(updates)
    }

    /// 检查单个收藏
    ///
    /// 返回 `Some(UpdateInfo)` 表示有新集；`None` 表示无更新。
    pub async fn check_one(&self, fav: &Favorite) -> Res<Option<UpdateInfo>> {
        let provider = self
            .registry
            .get(&fav.provider)
            .ok_or_else(|| format!("找不到 Provider: {}", fav.provider))?;

        // 站点已标记失效则跳过
        if !provider.manifest().working {
            return Err("该源已失效，跳过".into());
        }

        let id = MediaId::new(&fav.provider, &fav.native_id);

        // 超时保护
        let detail = tokio::time::timeout(Duration::from_secs(20), provider.detail(&id))
            .await
            .map_err(|_| "详情请求超时".to_string())?
            .map_err(|e| e.message.clone())?;

        let (new_count, latest_title) = episode_summary(&detail.episodes);
        let raw_line_max = raw_longest_line_count(&detail.episodes);
        let total_episodes_len = detail.episodes.len();
        let detail_cover = detail.cover.clone();
        let now = chrono::Utc::now().timestamp_millis();

        // 跨网络 .await 后在数据库锁内重读当前活行，仅更新追更计数与时间戳列，
        // 绝不覆写并发修改的 favorited / following / deleted / note 等字段。
        self.db.apply_follow_check(&fav.key, |current| {
            let old_count = current.last_episode_count;
            let previous_title = current.last_episode_title.as_deref().unwrap_or_default();
            let previous_number = parse_canonical_episode_number(
                &fold_fullwidth_ascii(previous_title)
                    .split_whitespace()
                    .collect::<String>()
                    .to_lowercase(),
            );
            let may_correct = old_count > new_count
                && !previous_number.is_some_and(|number| number > new_count)
                && latest_title.is_some_and(|title| !is_extra_episode_title(title));
            let legacy_multi_line_total = may_correct
                && old_count as usize == total_episodes_len
                && raw_line_max < old_count;
            let inflated_extra_baseline = may_correct && raw_line_max == old_count;

            if old_count == 0 || legacy_multi_line_total || inflated_extra_baseline {
                let unread_count = if inflated_extra_baseline {
                    current
                        .unread_count
                        .saturating_sub(old_count - new_count)
                        .min(new_count)
                } else {
                    current.unread_count.min(new_count)
                };
                return (
                    crate::store::FollowCheckUpdate {
                        last_episode_count: new_count,
                        last_episode_title: latest_title.map(str::to_owned),
                        unread_count,
                        last_checked_at: now,
                        last_update_at: current.last_update_at,
                        updated_at: now,
                    },
                    None,
                );
            }

            if new_count > old_count {
                let added = new_count - old_count;
                let latest_owned = latest_title.map(str::to_owned);
                return (
                    crate::store::FollowCheckUpdate {
                        last_episode_count: new_count,
                        last_episode_title: latest_owned.clone(),
                        unread_count: current.unread_count + added,
                        last_checked_at: now,
                        last_update_at: now,
                        updated_at: now,
                    },
                    Some(UpdateInfo {
                        key: current.key.clone(),
                        title: current.title.clone(),
                        cover: detail_cover.or_else(|| current.cover.clone()),
                        provider: current.provider.clone(),
                        old_count,
                        new_count,
                        added,
                        latest_title: latest_owned,
                    }),
                );
            }

            let updated_at = if current.updated_at > 0 {
                current.updated_at
            } else {
                now
            };
            (
                crate::store::FollowCheckUpdate {
                    last_episode_count: current.last_episode_count,
                    last_episode_title: current.last_episode_title.clone(),
                    unread_count: current.unread_count,
                    last_checked_at: now,
                    last_update_at: current.last_update_at,
                    updated_at,
                },
                None,
            )
        })
    }
}

// ─────────────────────────── 测试 ───────────────────────────

// ═══════════════════════════════════════════════════════════════════════
//  ★ 共享 helper：取某条目当前的最新集数
// ═══════════════════════════════════════════════════════════════════════
//
// # 为什么做成自由函数（而不是塞进某个命令里）
//
// 这段逻辑有**两个调用方**：
// ```text
// ① FollowEngine::check_one  —— 巡检时比对集数
// ② set_following 命令        —— 开启追更时记基准
// ```
// 按 code-reuse guide 的 Pattern 4（「同一段逻辑出现两次就该抽出来」），
// 必须只有一个 owner —— 否则两边的超时值、`.max(1)` 之类的细节
// 会各自漂移，而**漂移不会报错**，只会让「基准集数」和「巡检比对」
// 用了不同口径，表现为假的更新提示。
//
// # 与原版的一致性
//
// 原版 `lib.rs` 的 `current_episode_count` 与 `follow.rs` 的 `check_one`
// 也是各写了一份（同样的 20 秒超时、同样的 `.max(1)`）。
// 这里合并成一处，**行为不变** —— 只是去掉重复。
//
// # 两个必须保留的细节
//
// ```text
// · 20 秒超时 —— 用户在界面上点「追更」时会同步等这个调用，
//                站点卡住会让按钮一直转圈（原版注释明确）
// · episodes.len().max(1) —— 电影/单集没有剧集列表，
//                            当 1 集处理，否则会变成 0
//                            （0 会触发"首次检查"分支，逻辑就错了）
// ```
pub async fn current_episode_count(
    registry: &crate::registry::Registry,
    fav: &Favorite,
) -> Res<u32> {
    let provider = registry
        .get(&fav.provider)
        .ok_or_else(|| format!("找不到 Provider: {}", fav.provider))?;

    /*
     * ⚠️ `detail` 要的是 `MediaId`（provider + native），不是一个字符串。
     *    照抄 `check_one` 的构造方式，别自己拼。
     */
    let id = MediaId::new(&fav.provider, &fav.native_id);
    let detail = tokio::time::timeout(Duration::from_secs(20), provider.detail(&id))
        .await
        .map_err(|_| "取详情超时".to_string())?
        .map_err(|e| e.message.clone())?;

    Ok(episode_summary(&detail.episodes).0)
}
#[cfg(test)]
mod tests {
    use super::*;
    // 注意：不要 glob 导入 crate::provider::*，它会带入 model::Result 别名，
    // 遮蔽标准库 Result，导致 `Result<T, E>` 两参数形式编译失败。
    use crate::model::{
        Capabilities, Episode, MediaDetail, MediaKind, PlayRequest, ProviderError,
        ProviderManifest, StreamCandidate,
    };
    use crate::provider::MediaProvider;
    use async_trait::async_trait;

    /// 可编程的假 Provider，用于测试追更逻辑
    struct FakeProvider {
        manifest: ProviderManifest,
        episode_count: std::sync::Mutex<usize>,
        fail: std::sync::Mutex<bool>,
    }

    impl FakeProvider {
        fn new(count: usize) -> Self {
            Self {
                manifest: ProviderManifest {
                    id: "fake".into(),
                    name: "测试源".into(),
                    version: "1".into(),
                    kind: "builtin".into(),
                    source_type: None,
                    description: None,
                    icon: None,
                    hidden: false,
                    id_prefixes: vec![],
                    capabilities: Capabilities::default(),
                    cover_headers: Vec::new(),
                    config: Vec::new(),
                    api_version: 1,
                    theme_color: None,
                    working: true,
                    broken_reason: None,
                    enabled: None,
                },
                episode_count: std::sync::Mutex::new(count),
                fail: std::sync::Mutex::new(false),
            }
        }
        fn set_count(&self, n: usize) {
            *self.episode_count.lock().unwrap() = n;
        }
        fn set_fail(&self, f: bool) {
            *self.fail.lock().unwrap() = f;
        }
    }

    #[async_trait]
    impl MediaProvider for FakeProvider {
        fn manifest(&self) -> &ProviderManifest {
            &self.manifest
        }

        async fn detail(&self, id: &MediaId) -> crate::model::Result<MediaDetail> {
            if *self.fail.lock().unwrap() {
                return Err(ProviderError::network("模拟失败"));
            }
            let n = *self.episode_count.lock().unwrap();
            Ok(MediaDetail {
                id: id.clone(),
                title: "测试剧".into(),
                cover: None,
                description: None,
                badges: vec![],
                kind: MediaKind::Series,
                meta: serde_json::Map::new(),
                sources: vec![],
                episodes: (1..=n)
                    .map(|i| Episode {
                        id: i.to_string(),
                        title: format!("第{i:02}集"),
                        order: i as u32,
                        player_id: None,
                        flag: String::new(),
                    })
                    .collect(),
            })
        }

        async fn resolve(
            &self,
            _id: &MediaId,
            _r: &PlayRequest,
        ) -> crate::model::Result<Vec<StreamCandidate>> {
            Ok(vec![])
        }
    }

    fn setup(count: usize) -> (FollowEngine, Arc<FakeProvider>, Arc<Db>) {
        let registry = Arc::new(Registry::new());
        let fake = Arc::new(FakeProvider::new(count));
        registry.register(fake.clone() as Arc<dyn MediaProvider>);
        let db = Arc::new(Db::in_memory().unwrap());
        (FollowEngine::new(registry, db.clone()), fake, db)
    }

    fn fav() -> Favorite {
        Favorite {
            key: "fake:show1".into(),
            provider: "fake".into(),
            native_id: "show1".into(),
            title: "测试剧".into(),
            cover: None,
            group_name: None,
            kind: "series".into(),
            // 「既收藏又追更」——最常见的用户状态
            favorited: true,
            following: true,
            last_episode_count: 0,
            last_episode_title: None,
            unread_count: 0,
            last_checked_at: 0,
            last_update_at: 0,
            note: None,
            created_at: 1,
            updated_at: 1,
            deleted: false,
        }
    }

    #[tokio::test]
    async fn cms_follow_counts_episodes_per_line_and_repairs_legacy_totals() {
        use crate::tvbox::TvboxAppleCmsProvider;
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let provider = TvboxAppleCmsProvider::new("iris", "Iris", &base, vec![]).unwrap();
        let server = tokio::spawn(async move {
            for counts in [vec![3, 3, 3], vec![3, 3, 3], vec![3, 3, 3, 3], vec![3, 4, 2], vec![3], vec![4]] {
                let (mut socket, _) = listener.accept().await.unwrap();
                socket.read(&mut [0; 4096]).await.unwrap();
                let mut lines = Vec::new();
                let mut urls = Vec::new();
                for (line, count) in counts.into_iter().enumerate() {
                    lines.push(format!("线路{line}"));
                    urls.push((1..=count)
                        .map(|n| format!("第{n}集${base}/{line}/{n}.mp4"))
                        .collect::<Vec<_>>().join("#"));
                }
                let body = serde_json::json!({"list": [{
                    "vod_id": "show1", "vod_name": "Iris",
                    "vod_play_from": lines.join("$$$"), "vod_play_url": urls.join("$$$")
                }]}).to_string();
                let response = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                socket.write_all(response.as_bytes()).await.unwrap();
            }
        });

        let registry = Arc::new(Registry::new());
        registry.register(Arc::new(provider));
        let db = Arc::new(Db::in_memory().unwrap());
        let engine = FollowEngine::new(registry.clone(), db.clone());
        let legacy = Favorite {
            key: "iris:show1".into(),
            provider: "iris".into(),
            last_episode_count: 9,
            unread_count: 1,
            last_update_at: 42,
            ..fav()
        };
        db.upsert_favorite(&legacy).unwrap();
        let saved = || db.get_favorite(&legacy.key).unwrap().unwrap();
        assert_eq!(current_episode_count(&registry, &legacy).await.unwrap(), 3);
        assert!(engine.check_one(&legacy).await.unwrap().is_none());
        assert_eq!(saved().last_episode_count, 3);
        assert_eq!(saved().last_episode_title.as_deref(), Some("第3集"));
        assert!(engine.check_one(&saved()).await.unwrap().is_none());
        assert_eq!(saved().unread_count, 1);
        assert_eq!(saved().last_update_at, 42);

        let update = engine.check_one(&saved()).await.unwrap().unwrap();
        assert_eq!((update.old_count, update.new_count, update.added), (3, 4, 1));
        assert_eq!(update.latest_title.as_deref(), Some("第4集"));
        for _ in 0..2 {
            assert!(engine.check_one(&saved()).await.unwrap().is_none());
            assert_eq!(saved().last_episode_count, 4);
            assert_eq!(saved().unread_count, 2);
        }
        server.await.unwrap();
    }

    #[tokio::test]
    async fn first_check_sets_baseline_without_alerting() {
        let (engine, _fake, db) = setup(10);
        db.upsert_favorite(&fav()).unwrap();

        // ★ 首次检查不应报"更新 10 集"，只建立基线
        let r = engine.check_one(&db.get_favorite("fake:show1").unwrap().unwrap()).await.unwrap();
        assert!(r.is_none(), "首次检查不应产生更新提示");

        let f = db.get_favorite("fake:show1").unwrap().unwrap();
        assert_eq!(f.last_episode_count, 10);
        assert_eq!(f.unread_count, 0);
    }

    #[tokio::test]
    async fn detects_new_episodes() {
        let (engine, fake, db) = setup(10);
        db.upsert_favorite(&fav()).unwrap();
        // 建立基线
        engine.check_one(&db.get_favorite("fake:show1").unwrap().unwrap()).await.unwrap();

        // 更新到 13 集
        fake.set_count(13);
        let r = engine
            .check_one(&db.get_favorite("fake:show1").unwrap().unwrap())
            .await
            .unwrap()
            .expect("应检测到更新");

        assert_eq!(r.added, 3);
        assert_eq!(r.old_count, 10);
        assert_eq!(r.new_count, 13);
        assert_eq!(r.latest_title.as_deref(), Some("第13集"));

        let f = db.get_favorite("fake:show1").unwrap().unwrap();
        assert_eq!(f.unread_count, 3);
    }

    #[tokio::test]
    async fn unread_accumulates_across_checks() {
        let (engine, fake, db) = setup(10);
        db.upsert_favorite(&fav()).unwrap();
        engine.check_one(&db.get_favorite("fake:show1").unwrap().unwrap()).await.unwrap();

        // 第一次更新 +2
        fake.set_count(12);
        engine.check_one(&db.get_favorite("fake:show1").unwrap().unwrap()).await.unwrap();
        assert_eq!(db.get_favorite("fake:show1").unwrap().unwrap().unread_count, 2);

        // 第二次更新 +1 → 累计 3（而不是被覆盖为 1）
        fake.set_count(13);
        engine.check_one(&db.get_favorite("fake:show1").unwrap().unwrap()).await.unwrap();
        assert_eq!(
            db.get_favorite("fake:show1").unwrap().unwrap().unread_count,
            3,
            "未读应累加而非覆盖"
        );
    }

    #[tokio::test]
    async fn no_update_returns_none() {
        let (engine, _fake, db) = setup(10);
        db.upsert_favorite(&fav()).unwrap();
        engine.check_one(&db.get_favorite("fake:show1").unwrap().unwrap()).await.unwrap();

        let r = engine.check_one(&db.get_favorite("fake:show1").unwrap().unwrap()).await.unwrap();
        assert!(r.is_none());
    }

    #[tokio::test]
    async fn check_all_isolates_failures() {
        let (engine, fake, db) = setup(10);
        // 两个收藏，一个会失败
        db.upsert_favorite(&fav()).unwrap();
        let mut f2 = fav();
        f2.key = "fake:show2".into();
        f2.native_id = "show2".into();
        db.upsert_favorite(&f2).unwrap();

        engine.check_all(10).await.unwrap();

        // 让 provider 失败
        fake.set_fail(true);
        fake.set_count(20);
        // ★ 不应 panic / 不应中断，只是没有更新结果
        let updates = engine.check_all(10).await.unwrap();
        assert!(updates.is_empty(), "provider 失败时不应产生更新，但也不应崩溃");
    }

    struct CustomEpisodesProvider {
        manifest: ProviderManifest,
        episodes: std::sync::Mutex<Vec<Episode>>,
    }

    impl CustomEpisodesProvider {
        fn new(episodes: Vec<Episode>) -> Self {
            Self {
                manifest: ProviderManifest {
                    id: "custom".into(),
                    name: "测试自定义剧集源".into(),
                    version: "0.1.0".into(),
                    kind: "builtin".into(),
                    source_type: None,
                    description: None,
                    icon: None,
                    hidden: false,
                    id_prefixes: vec![],
                    capabilities: Capabilities::default(),
                    cover_headers: Vec::new(),
                    config: Vec::new(),
                    api_version: 1,
                    theme_color: None,
                    working: true,
                    broken_reason: None,
                    enabled: None,
                },
                episodes: std::sync::Mutex::new(episodes),
            }
        }

        fn set_episodes(&self, episodes: Vec<Episode>) {
            *self.episodes.lock().unwrap() = episodes;
        }
    }

    #[async_trait]
    impl MediaProvider for CustomEpisodesProvider {
        fn manifest(&self) -> &ProviderManifest {
            &self.manifest
        }

        async fn detail(&self, id: &MediaId) -> crate::model::Result<MediaDetail> {
            Ok(MediaDetail {
                id: id.clone(),
                title: "长篇测试剧".into(),
                cover: None,
                description: None,
                badges: vec![],
                kind: MediaKind::Series,
                meta: serde_json::Map::new(),
                sources: vec![],
                episodes: self.episodes.lock().unwrap().clone(),
            })
        }

        async fn resolve(
            &self,
            _id: &MediaId,
            _r: &PlayRequest,
        ) -> crate::model::Result<Vec<StreamCandidate>> {
            Ok(vec![])
        }
    }

    fn make_main_episodes(count: u32, line: &str) -> Vec<Episode> {
        (1..=count)
            .map(|i| Episode {
                id: format!("{line}-{i}"),
                title: format!("第{i}集"),
                order: i,
                player_id: None,
                flag: line.to_string(),
            })
            .collect()
    }

    #[tokio::test]
    async fn ignores_trailers_extras_and_same_line_duplicates_without_false_206_alert() {
        let mut initial = make_main_episodes(205, "4K线路");
        let provider = Arc::new(CustomEpisodesProvider::new(initial.clone()));
        let registry = Arc::new(Registry::new());
        registry.register(provider.clone() as Arc<dyn MediaProvider>);
        let db = Arc::new(Db::in_memory().unwrap());
        let engine = FollowEngine::new(registry.clone(), db.clone());

        let item = Favorite {
            key: "custom:long1".into(),
            provider: "custom".into(),
            native_id: "long1".into(),
            title: "长篇测试剧".into(),
            ..fav()
        };
        db.upsert_favorite(&item).unwrap();

        // 首次建立 205 集基线
        assert!(engine
            .check_one(&db.get_favorite("custom:long1").unwrap().unwrap())
            .await
            .unwrap()
            .is_none());
        let baseline = db.get_favorite("custom:long1").unwrap().unwrap();
        assert_eq!(baseline.last_episode_count, 205);
        assert_eq!(baseline.last_episode_title.as_deref(), Some("第205集"));

        // 源站塞入第206集预告、花絮以及同线路重复第205集 → 仍只计 205 集正片，绝不虚报更新
        initial.push(Episode {
            id: "preview-206".into(),
            title: "第206集预告".into(),
            order: 206,
            player_id: None,
            flag: "4K线路".into(),
        });
        initial.push(Episode {
            id: "extra-205".into(),
            title: "205集幕后花絮".into(),
            order: 207,
            player_id: None,
            flag: "4K线路".into(),
        });
        initial.push(Episode {
            id: "dup-205".into(),
            title: "第 205 集".into(),
            order: 208,
            player_id: None,
            flag: "4K线路".into(),
        });
        provider.set_episodes(initial.clone());

        assert_eq!(current_episode_count(&registry, &baseline).await.unwrap(), 205);
        let check = engine
            .check_one(&db.get_favorite("custom:long1").unwrap().unwrap())
            .await
            .unwrap();
        assert!(check.is_none(), "附加预告/花絮与重复集不得触发 206 集虚报");
        let after = db.get_favorite("custom:long1").unwrap().unwrap();
        assert_eq!(after.last_episode_count, 205);
        assert_eq!(after.unread_count, 0);
        assert_eq!(after.last_episode_title.as_deref(), Some("第205集"));

        // 当真正的第206集正片上线时，准确检测 +1 更新
        initial.push(Episode {
            id: "main-206".into(),
            title: "第206集".into(),
            order: 209,
            player_id: None,
            flag: "4K线路".into(),
        });
        provider.set_episodes(initial);
        let real_update = engine
            .check_one(&db.get_favorite("custom:long1").unwrap().unwrap())
            .await
            .unwrap()
            .expect("真实第206集正片上线应触发更新");
        assert_eq!((real_update.old_count, real_update.new_count, real_update.added), (205, 206, 1));
        assert_eq!(real_update.latest_title.as_deref(), Some("第206集"));
    }

    #[tokio::test]
    async fn partial_or_preview_only_snapshots_do_not_lower_a_confirmed_baseline() {
        let provider = Arc::new(CustomEpisodesProvider::new(make_main_episodes(3, "A")));
        let registry = Arc::new(Registry::new());
        registry.register(provider.clone());
        let db = Arc::new(Db::in_memory().unwrap());
        let engine = FollowEngine::new(registry, db.clone());
        let mut item = Favorite {
            key: "custom:partial".into(),
            provider: "custom".into(),
            native_id: "partial".into(),
            last_episode_title: Some("第206集预告".into()),
            last_episode_count: 206,
            unread_count: 2,
            last_update_at: 42,
            ..fav()
        };
        let saved = || db.get_favorite("custom:partial").unwrap().unwrap();
        db.upsert_favorite(&item).unwrap();
        assert!(engine.check_one(&item).await.unwrap().is_none());
        assert_eq!(saved().last_episode_count, 206);

        item.last_episode_title = Some("第206集".into());
        db.upsert_favorite(&item).unwrap();
        let mut partial = make_main_episodes(205, "A");
        let mut trailer = make_main_episodes(1, "A").pop().unwrap();
        trailer.title = "第207集预告".into();
        partial.push(trailer.clone());
        assert_eq!(episode_summary(&[trailer.clone()]), (0, None));
        for snapshot in [partial, vec![trailer], make_main_episodes(206, "A")] {
            provider.set_episodes(snapshot);
            assert!(engine.check_one(&saved()).await.unwrap().is_none());
            let row = saved();
            assert_eq!(row.last_episode_count, 206);
            assert_eq!(row.last_episode_title.as_deref(), Some("第206集"));
            assert_eq!((row.unread_count, row.last_update_at), (2, 42));
        }
    }

    #[tokio::test]
    async fn heals_dirty_206_baseline_down_to_205_and_converges_unread() {
        let mut episodes = make_main_episodes(205, "蓝光");
        episodes.push(Episode {
            id: "trailer-206".into(),
            title: "第206集预告".into(),
            order: 206,
            player_id: None,
            flag: "蓝光".into(),
        });
        let provider = Arc::new(CustomEpisodesProvider::new(episodes));
        let registry = Arc::new(Registry::new());
        registry.register(provider as Arc<dyn MediaProvider>);
        let db = Arc::new(Db::in_memory().unwrap());
        let engine = FollowEngine::new(registry, db.clone());

        // 模拟历史库已经把 205 正片 + 1 预告误存成了 206，且虚增了 1 集 unread_count
        let dirty = Favorite {
            key: "custom:dirty206".into(),
            provider: "custom".into(),
            native_id: "dirty206".into(),
            title: "长篇测试剧".into(),
            last_episode_count: 206,
            last_episode_title: Some("第206集预告".into()),
            unread_count: 1,
            ..fav()
        };
        db.upsert_favorite(&dirty).unwrap();

        let r = engine.check_one(&dirty).await.unwrap();
        assert!(r.is_none(), "治愈回落不应产生更新弹窗");

        let healed = db.get_favorite("custom:dirty206").unwrap().unwrap();
        assert_eq!(healed.last_episode_count, 205);
        assert_eq!(healed.last_episode_title.as_deref(), Some("第205集"));
        assert_eq!(healed.unread_count, 0);
    }

    #[tokio::test]
    async fn check_one_preserves_concurrent_unfavorite_and_unfollow_across_await() {
        use std::sync::Mutex as StdMutex;
        struct MutatingDetailProvider {
            manifest: ProviderManifest,
            episodes: StdMutex<Vec<Episode>>,
            on_detail: StdMutex<Option<Box<dyn FnOnce() + Send>>>,
        }
        #[async_trait]
        impl MediaProvider for MutatingDetailProvider {
            fn manifest(&self) -> &ProviderManifest {
                &self.manifest
            }
            async fn detail(&self, id: &MediaId) -> crate::model::Result<MediaDetail> {
                if let Some(cb) = self.on_detail.lock().unwrap().take() {
                    cb();
                }
                Ok(MediaDetail {
                    id: id.clone(),
                    title: "并发剧".into(),
                    cover: None,
                    description: None,
                    badges: vec![],
                    kind: MediaKind::Series,
                    meta: serde_json::Map::new(),
                    sources: vec![],
                    episodes: self.episodes.lock().unwrap().clone(),
                })
            }
            async fn resolve(
                &self,
                _id: &MediaId,
                _r: &PlayRequest,
            ) -> crate::model::Result<Vec<StreamCandidate>> {
                Ok(vec![])
            }
        }

        let db = Arc::new(Db::in_memory().unwrap());
        let provider = Arc::new(MutatingDetailProvider {
            manifest: ProviderManifest {
                id: "mut_src".into(),
                name: "Mutating".into(),
                version: "0.1.0".into(),
                kind: "builtin".into(),
                source_type: None,
                description: None,
                icon: None,
                hidden: false,
                id_prefixes: vec![],
                capabilities: Capabilities::default(),
                cover_headers: Vec::new(),
                config: Vec::new(),
                api_version: 1,
                theme_color: None,
                working: true,
                broken_reason: None,
                enabled: None,
            },
            episodes: StdMutex::new(make_main_episodes(12, "A")),
            on_detail: StdMutex::new(None),
        });
        let registry = Arc::new(Registry::new());
        registry.register(provider.clone());
        let engine = FollowEngine::new(registry, db.clone());

        // 场景 1：巡检网络请求途中用户取消收藏（仍保持追更）→ 巡检写入更新不得把 favorited 覆写回 true
        let row1 = Favorite {
            key: "mut_src:c1".into(),
            provider: "mut_src".into(),
            native_id: "c1".into(),
            favorited: true,
            following: true,
            last_episode_count: 10,
            ..fav()
        };
        db.upsert_favorite(&row1).unwrap();
        {
            let db_c = db.clone();
            let mut mutated = row1.clone();
            mutated.favorited = false;
            mutated.updated_at = row1.updated_at + 50;
            *provider.on_detail.lock().unwrap() = Some(Box::new(move || {
                db_c.upsert_favorite(&mutated).unwrap();
            }));
        }
        let upd = engine.check_one(&row1).await.unwrap();
        assert!(upd.is_some());
        let after1 = db.get_favorite("mut_src:c1").unwrap().unwrap();
        assert!(!after1.favorited, "并发取消收藏不应被巡检回写覆写回 true");
        assert!(after1.following);
        assert_eq!(after1.last_episode_count, 12);
        assert_eq!(after1.unread_count, 2);

        // 场景 2：巡检网络请求途中用户取消追更并落墓碑 → 巡检不得复活该条目
        let row2 = Favorite {
            key: "mut_src:c2".into(),
            provider: "mut_src".into(),
            native_id: "c2".into(),
            favorited: false,
            following: true,
            last_episode_count: 10,
            ..fav()
        };
        db.upsert_favorite(&row2).unwrap();
        {
            let db_c = db.clone();
            let mut tomb = row2.clone();
            tomb.following = false;
            tomb.deleted = true;
            tomb.unread_count = 0;
            tomb.updated_at = row2.updated_at + 50;
            *provider.on_detail.lock().unwrap() = Some(Box::new(move || {
                db_c.upsert_favorite(&tomb).unwrap();
            }));
        }
        let upd2 = engine.check_one(&row2).await.unwrap();
        assert!(upd2.is_none(), "中途取消追更后不应再产生更新通知");
        let after2 = db.get_favorite("mut_src:c2").unwrap().unwrap();
        assert!(after2.deleted && !after2.following, "墓碑行不得被并发巡检复活");
        assert_eq!(after2.unread_count, 0);
    }
}

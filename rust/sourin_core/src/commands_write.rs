// ═══════════════════════════════════════════════════════════════════════
//  批次 2 · 写入命令 —— 从 Tauri lib.rs 搬过来的（2026-09-22）
// ═══════════════════════════════════════════════════════════════════════
//
// # 为什么单独一个文件
//
// 批次 1（只读）放在 `commands.rs` 里就够了（每个都是 1-3 行）。
// 但写入命令带**大量语义注释**（两个原版真机测出来的 bug 修复），
// 塞进 `commands.rs` 会让那个文件失去「薄适配层」的可读性。
//
// # 这批的纪律
//
// ```text
// 只读命令  → 可以直接对真实库验证
// 写入命令  → **必须**用隔离数据目录（绝不能在用户库上试写）
// ```
//
// # 两个必须逐字保留的原版修复（抄漏就重现 bug）
//
// ```text
// ① 封面 URL 必须先 unproxy 再落库
//    否则下次启动端口变了 → 封面必然裂
//
// ② 「追更」与「收藏」是**独立状态**
//    追更不要求先收藏；取消收藏不动追更
// ```
//
// # 为什么命令是 `async fn`
//
// `set_favorite` / `set_following` 在开启追更时要调平台的 `detail()`
// （网络请求）来记基准集数。所以它们是 `async`，
// 在 `ffi.rs` 里必须走 `with_state_async`。

use crate::state::AppState;
use crate::store::{Favorite, HistoryEntry, Progress, SkipMarker};

/// progress / skip_marker / favorite 的统一主键格式
///
/// ⚠️ 这个格式是**契约**：原版全项目都是 `"{provider}:{id}"`。
/// 拼错不会报错，只会静默查不到（返回 None）——
/// 所以只在**一处**定义，不允许多处各写一遍。
///
/// ★★★ 2026-10-12：上句对 `progress` 要打个折扣 —— progress 的主键
/// **已从按作品扩成按集**（`provider:native_id:episode_id`，见
/// `store::progress_key`）。`item_key` 在这里仍是**按作品键**，用途变成：
/// ```text
/// · get_progress(provider,id)  → 查该作品**最新一集**的进度（store.rs 的 get_progress）
/// · repoint_item(provider,id)  → 换源时按**作品**维度搬迁（逐集搬）
/// ```
/// ⇒ favorites / skip_markers / history 仍是按作品一行（未变）；
///    progress 的**落库主键**由 `store::progress_key` 生成，与此处的
///    `item_key` 只共享前两段（`progress_key` 内部用它拼 `item_key` 列）。
fn item_key(provider: &str, id: &str) -> String {
    format!("{provider}:{id}")
}

// ═══════════════════════════════════════════════════════════════════════
//  播放进度
// ═══════════════════════════════════════════════════════════════════════

/// 保存播放进度（**同时写一条历史**）
///
/// # 原版行为（`lib.rs` save_progress）
///
/// ```text
/// ① 封面 URL 先还原成原始地址 —— 见下
/// ② upsert_progress
/// ③ **再 add_history 一条**（历史与进度是两套数据，都要写）
/// ```
///
/// # ★ 为什么要 unproxy 封面
///
/// 真 bug（原版 2026-09-20 实测发现）：详情页拿到的 cover 已被换成
/// **流代理地址**：
/// ```text
/// http://127.0.0.1:61522/s/18d6e2dc5080d6b809cc4efb368
/// ```
/// 那是**本次运行**的临时地址（端口随机、token 存在内存表里）。
/// 直接落库 → 下次启动端口变了、token 表空了 → **封面必然裂**。
///
/// 实测表现（原版注释记录）：重启后「继续观看」页 16 张图里 1 张裂，
/// `complete=true` 但 `naturalWidth=0`。
///
/// 修法：持久化只存**原始 URL**；展示时代理层重新包一层 ——
/// 临时地址不落库，每次运行现生成。这才是正确的生命周期。
#[allow(clippy::too_many_arguments)]
pub fn save_progress(
    state: &AppState,
    provider: &str,
    id: &str,
    title: &str,
    cover: Option<String>,
    episode_id: Option<String>,
    episode_title: Option<String>,
    position: u64,
    duration: u64,
    finished: Option<bool>,
) -> Result<(), String> {
    let key = item_key(provider, id);
    let now = chrono::Utc::now().timestamp_millis();

    // ★ 落库前还原封面原始地址
    let cover = crate::library_covers::durable(state, cover.as_deref());

    state.db.upsert_progress(&Progress {
        key: key.clone(),
        provider: provider.to_string(),
        native_id: id.to_string(),
        title: title.to_string(),
        cover: cover.clone(),
        episode_id,
        episode_title: episode_title.clone(),
        position,
        duration,
        /*
         * 观看超过 95% 自动标记看完
         *
         * ⚠️ `duration.max(1)` 不能省 —— 直播/未知时长的 duration 是 0，
         *    不防就会除零 panic，而 panic 跨 FFI 边界是 UB。
         */
        finished: finished.unwrap_or(duration > 0 && position * 100 / duration.max(1) >= 95),
        updated_at: now,
    })?;

    // 同时写一条历史（原版如此）
    state.db.add_history(&HistoryEntry {
        key,
        provider: provider.to_string(),
        native_id: id.to_string(),
        title: title.to_string(),
        cover,
        episode_title,
        position,
        duration,
        watched_at: now,
    })
}

/// Delayed metadata request contains no playback or ordering fields.
#[derive(Debug)]
pub(crate) struct ProgressMetadataPatch {
    provider: String,
    id: String,
    episode_id: Option<String>,
    expected_title: String,
    expected_cover: Option<String>,
    title: String,
    cover: Option<String>,
}

impl ProgressMetadataPatch {
    pub(crate) fn from_args(args: &crate::args::Args<'_>) -> Result<Self, String> {
        let provider = args.str("provider")?.to_string();
        let id = args.str("id")?.to_string();
        if provider.trim().is_empty() || id.trim().is_empty() { return Err("播放记录标识不能为空".into()); }
        Ok(Self {
            provider, id,
            episode_id:args.nullable_str("episode_id")?.map(str::to_owned),
            expected_title:args.str("expected_title")?.to_string(),
            expected_cover:args.nullable_str("expected_cover")?.map(str::to_owned),
            title:args.str("title")?.to_string(),
            cover:args.nullable_str("cover")?.map(str::to_owned),
        })
    }
}

pub(crate) fn patch_progress_metadata(state: &AppState, patch: &ProgressMetadataPatch) -> Result<(), String> {
    let expected_cover = crate::library_covers::durable(state, patch.expected_cover.as_deref());
    // An expired wrapper cannot represent a known null snapshot. Refuse the
    // cover update while allowing the independent title comparison to proceed.
    let unresolved_expected = patch.expected_cover.as_deref().is_some_and(|value| !value.trim().is_empty())
        && expected_cover.is_none();
    let cover = if unresolved_expected { None } else {
        crate::library_covers::durable(state, patch.cover.as_deref())
    };
    state.db.patch_progress_metadata(&patch.provider, &patch.id, patch.episode_id.as_deref(),
        &patch.expected_title, expected_cover.as_deref(), &patch.title, cover.as_deref())
}

/// 清空观看历史
pub fn clear_history(state: &AppState) -> Result<(), String> {
    state.db.clear_history()
}

// ═══════════════════════════════════════════════════════════════════════
//  片头 / 片尾跳过点
// ═══════════════════════════════════════════════════════════════════════

/// 设置片头/片尾跳过点
///
/// # ★ 区间校验（后端也挡一道，不能只靠前端）
///
/// 原版注释记录的真实原因：
/// > 前端会挡，但**遥控端可能直接发命令**，不经过前端校验 ——
/// > 上一版就是这样漏掉了 `skip_confirm` 的防呆，
/// > 结果把整个视频（1420 秒）设成了片头（实测踩到）。
///
/// 规则：
/// ```text
/// ① 每个区间内部：start < end
/// ② 片头整体在片尾之前：intro_end <= outro_start
/// ```

/// 中插区间的**校验 + 归一化**（纯函数，唯一实现）
///
/// 规则与理由：
/// ```text
/// ① 每段 end > start          —— 反了就是"负时长"，播到那会立刻 seek 回去、死循环
/// ② 段数上限 200              —— 防止一次塞几万段把库撑爆（也防 UI 卡死）
/// ③ 按 (start,end) 升序 + 去重 —— 与 store.rs 的 merge_spans 同口径；
///    不排序的话库里顺序不确定，UI 上中插会"乱跳"
/// ```
/// ⚠️ 校验必须在**写库之前**（本函数被 `set_skip_marker` 在 upsert 之前调用）——
///    否则坏数据会半写进库（真实事故：遥控端直接发命令绕过前端防呆）。
pub fn normalize_midrolls(
    midrolls: Vec<crate::store::SkipSpan>,
) -> Result<Vec<crate::store::SkipSpan>, String> {
    if midrolls.len() > 200 {
        return Err(format!(
            "中插区间最多 200 段，实际 {} 段（一次塞太多会把库撑爆）",
            midrolls.len()
        ));
    }
    for (i, s) in midrolls.iter().enumerate() {
        if s.end <= s.start {
            return Err(format!(
                "第 {} 段 end 必须大于 start（实际 start={} end={}）",
                i + 1,
                s.start,
                s.end
            ));
        }
    }
    let mut v = midrolls;
    v.sort_by_key(|s| (s.start, s.end));
    v.dedup_by_key(|s| (s.start, s.end));
    Ok(v)
}

#[allow(clippy::too_many_arguments)]
pub fn set_skip_marker(
    state: &AppState,
    provider: &str,
    id: &str,
    title: Option<String>,
    intro_start: Option<u64>,
    intro_end: Option<u64>,
    outro_start: Option<u64>,
    outro_end: Option<u64>,
    auto_skip: Option<bool>,
    midrolls: Vec<crate::store::SkipSpan>,
    replace: bool,
) -> Result<(), String> {
    if let (Some(s), Some(e)) = (intro_start, intro_end) {
        if s >= e {
            return Err("片头的开始必须早于结束".into());
        }
    }
    if let (Some(s), Some(e)) = (outro_start, outro_end) {
        if s >= e {
            return Err("片尾的开始必须早于结束".into());
        }
    }
    if let (Some(ie), Some(os)) = (intro_end, outro_start) {
        if ie > os {
            return Err("片头必须结束于片尾开始之前".into());
        }
    }

    /*
     * ★ 中插区间的校验（**必须在写库之前** —— 否则坏数据会半写进库）
     *
     * 为什么命令层要自己校验一遍（而不是信任调用方）：
     * ```text
     * 遥控端/脚本可能直接发命令，不经过 UI 的前端防呆（本仓真实事故：
     * 上一版把整个视频 1420 秒设成了片头）。
     * ```
     * 规则：
     * ```text
     * ① 每段 end > start（u64 ⇒ start >= 0 天然成立）
     * ② 段数上限 200（防止有人一次性塞几万段把库撑爆）
     * ③ 按 (start, end) 升序 + 完全相同去重 —— 与 store.rs 的 merge_spans 同口径，
     *    否则库里顺序不确定，UI 上会看到"中插顺序乱跳"
     * ```
     */
    let midrolls = normalize_midrolls(midrolls)?;

    let marker = SkipMarker {
        key: item_key(provider, id),
        provider: provider.to_string(),
        native_id: id.to_string(),
        title: title.unwrap_or_default(),
        intro_start,
        intro_end,
        outro_start,
        outro_end,
        auto_skip,
        midrolls,
        updated_at: chrono::Utc::now().timestamp_millis(),
    };
    if replace {
        state.db.replace_skip_marker(&marker)
    } else {
        state.db.upsert_skip_marker(&marker)
    }
}

/// 清除某作品的跳过点
pub fn clear_skip_marker(state: &AppState, provider: &str, id: &str) -> Result<(), String> {
    state.db.clear_skip_marker(&item_key(provider, id))
}

/// 记忆一条片头终点（T7 记忆式；一期只有 intro 分支——片尾推理被批复砍掉）
///
/// # 返回值
/// `Ok(true)` = 写入；`Ok(false)` = 被「声明优先」拦截（库级兜底，见
/// `upsert_skip_memory`）——调用方据此**不打扰用户**（不出 flash）。
pub fn set_skip_memory(
    state: &AppState,
    provider: &str,
    id: &str,
    title: Option<String>,
    intro_end: Option<u64>,
) -> Result<bool, String> {
    if let Some(v) = intro_end {
        if v == 0 {
            return Err("记忆的片头终点必须大于 0 秒".into());
        }
    }
    state.db.upsert_skip_memory(&crate::store::SkipMemory {
        key: item_key(provider, id),
        provider: provider.to_string(),
        native_id: id.to_string(),
        title: title.unwrap_or_default(),
        intro_end,
        outro_start: None,
        updated_at: chrono::Utc::now().timestamp_millis(),
    })
}

// ═══════════════════════════════════════════════════════════════════════
//  收藏 / 追更
// ═══════════════════════════════════════════════════════════════════════

/// 把收藏标记为已读（清未读计数）
pub fn mark_favorite_read(state: &AppState, key: &str) -> Result<(), String> {
    state
        .db
        .mark_favorite_read(key, chrono::Utc::now().timestamp_millis())
}

/// 取消收藏
///
/// # ★ 写墓碑而不是真删
///
/// 原版注释：
/// > 写墓碑而非真删（否则会被其他设备的旧数据复活）
///
/// 这是**同步**场景的必要设计：真删了，另一端（或云端）还以为这条
/// 存在，下次同步会把它"复活"回来。墓碑是一条 `deleted=1` 的记录，
/// 能把删除动作同步出去。
pub fn remove_favorite(state: &AppState, key: &str) -> Result<(), String> {
    state
        .db
        .tombstone_favorite(key, chrono::Utc::now().timestamp_millis())
}

/// 设置/取消收藏
///
/// # ★★ 两条 Owner 明确纠正过的语义（抄漏就重现 bug）
///
/// **① 追更与收藏是独立状态**
/// > 「追更并不代表就要收藏，这是独立的状态」
///
/// 所以「取消收藏」**只清 favorited，不动 following** ——
/// 用户可能"不收藏了，但还想盯着看它更新"。
///
/// **② 封面必须先 unproxy 再落库**
/// 同 `save_progress` —— 临时代理地址落库必然导致下次启动裂图。
///
/// ⚠️ unproxy 放在函数**最前面**（而不是某个分支里）——
///    这样"收藏"与"取消收藏"两条路径都覆盖到，
///    而且返回值里带的也是干净地址。
pub async fn set_favorite(
    state: &AppState,
    provider: &str,
    id: &str,
    on: bool,
    title: Option<String>,
    cover: Option<String>,
    kind: Option<String>,
    following: Option<bool>,
) -> Result<Favorite, String> {
    let key = item_key(provider, id);
    let cover = crate::library_covers::durable(state, cover.as_deref());

    let pre = state.db.get_favorite(&key)?;
    if pre.is_none() && !on {
        return Err(format!("{key} 不在收藏里"));
    }

    // 若本次准备新开追更，先在写库前抓基准集数，避免跨网络 .await 持有过期快照覆写并发变更。
    let pre_following = pre.as_ref().is_some_and(|f| !f.deleted && f.following);
    let fetched_baseline = if following == Some(true) && !pre_following {
        let probe = Favorite {
            key: key.clone(),
            provider: provider.to_string(),
            native_id: id.to_string(),
            title: String::new(),
            cover: None,
            group_name: None,
            kind: kind.clone().unwrap_or_else(|| "series".into()),
            favorited: false,
            following: true,
            last_episode_count: 0,
            last_episode_title: None,
            unread_count: 0,
            last_checked_at: 0,
            last_update_at: 0,
            note: None,
            created_at: 0,
            updated_at: 0,
            deleted: false,
        };
        Some(
            crate::follow::current_episode_count(&state.registry, &probe)
                .await
                .unwrap_or(0),
        )
    } else {
        None
    };

    let now = chrono::Utc::now().timestamp_millis();
    let mut fav = match state.db.get_favorite(&key)? {
        Some(f) => f,
        None => {
            if !on {
                return Err(format!("{key} 不在收藏里"));
            }
            Favorite {
                key: key.clone(),
                provider: provider.to_string(),
                native_id: id.to_string(),
                title: title.clone().unwrap_or_default(),
                cover: cover.clone(),
                group_name: None,
                kind: kind.clone().unwrap_or_else(|| "series".into()),
                favorited: false,
                following: false,
                last_episode_count: 0,
                last_episode_title: None,
                unread_count: 0,
                last_checked_at: 0,
                last_update_at: 0,
                note: None,
                created_at: now,
                updated_at: now,
                deleted: false,
            }
        }
    };

    let was_following = !fav.deleted && fav.following;

    // 补全元信息（详情页会传；列表页可能只传 key）
    if let Some(t) = title {
        if !t.is_empty() && fav.title.is_empty() {
            fav.title = t;
        }
    }
    fav.cover = crate::library_covers::durable(state, fav.cover.as_deref()).or(cover);

    // ★ 只动 favorited —— following 保持原样（独立状态）
    fav.favorited = on;

    /*
     * 显式传了 following 才动它
     *
     * 注意这里**不是**「取消收藏就关追更」—— 那是被明确纠正过的错误行为。
     * 只有调用方**明确传了** `following` 才改。
     */
    if let Some(f) = following {
        if f && !was_following {
            fav.last_episode_count = fetched_baseline.unwrap_or(0);
            fav.unread_count = 0;
            fav.last_update_at = 0;
            fav.last_episode_title = None;
        }
        fav.following = f;
    }

    if !fav.following {
        fav.unread_count = 0;
    }
    fav.deleted = !fav.favorited && !fav.following;
    fav.updated_at = now;
    state.db.upsert_favorite(&fav)?;
    Ok(fav)
}

/// 设置/取消追更
///
/// # ★★★ 追更**不要求先收藏**（Owner 的第二次纠正）
///
/// > 追更并不代表就要收藏，这是独立的状态
///
/// # 原先错在哪
///
/// 这条命令原来是「库里没这行就直接返回 None」。但一行只有在
/// "收藏过或追更过"时才存在，所以「只追更不收藏」根本无从建立：
/// ```text
/// ① 用户从没碰过这个内容
/// ② 点「追更」→ 库里没这行 → 返回 None → 什么都没发生 ★
/// ```
///
/// # 现在
///
/// 不存在就**新建一行**，但 `favorited: false` ——
/// 于是它出现在追更列表里，**不出现在收藏列表里**。
///
/// # ★★ 开启追更时必须立刻记基准集数
///
/// Owner 的核心要求：
/// > 而追更，是**收藏的时候是多少集**，当更新的时候，
/// > 要在追更那个页面，显示出来这个更新了
///
/// 「更新了」的判据是 `平台当前集数 > 基准集数`。若不在这里记基准：
/// ```text
/// ① 用户开启追更（基准 = 0）
/// ② 首次巡检 → 平台 10 集 > 0 → 判定"更新了 10 集" ★ 必然误报
/// ```
/// 用户明明只是刚点了「追更」，立刻收到 10 条"更新"——
/// 这是**必然发生**的假更新，不是偶发。
///
/// # 抓基准失败不能阻断开追更
///
/// 抓基准要调平台的 `detail()`（网络请求）。失败就报错不让开追更，
/// 体验很差（断网就不能追更了）。所以：
/// ```text
/// 抓到了 → 用真实值当基准 ✅
/// 抓不到 → 保持 0，但**同时把 unread 清零**，
///          且首次巡检会走"初始化"路径（只记基准、不报更新）
/// ```
/// 见 `follow.rs::check_one` 里 `old_count == 0` 的分支。
pub async fn set_following(
    state: &AppState,
    provider: &str,
    id: &str,
    following: bool,
    title: Option<String>,
    cover: Option<String>,
    kind: Option<String>,
) -> Result<Option<Favorite>, String> {
    let cover = crate::library_covers::durable(state, cover.as_deref());
    let key = item_key(provider, id);

    let pre = state.db.get_favorite(&key)?;
    if pre.is_none() && !following {
        /* 关一个本来就不存在的追更 → 幂等空操作，不是错误 */
        return Ok(None);
    }

    // ★ 从「未追更（含首次建行或墓碑复活）」→「追更」时先抓基准集数，
    //   跨 .await 后重读 DB 再仅修改追更字段，避免覆写并发收藏/已读操作。
    let pre_following = pre.as_ref().is_some_and(|f| !f.deleted && f.following);
    let fetched_baseline = if following && !pre_following {
        let probe = Favorite {
            key: key.clone(),
            provider: provider.to_string(),
            native_id: id.to_string(),
            title: String::new(),
            cover: None,
            group_name: None,
            kind: kind.clone().unwrap_or_else(|| "series".into()),
            favorited: false,
            following: true,
            last_episode_count: 0,
            last_episode_title: None,
            unread_count: 0,
            last_checked_at: 0,
            last_update_at: 0,
            note: None,
            created_at: 0,
            updated_at: 0,
            deleted: false,
        };
        match crate::follow::current_episode_count(&state.registry, &probe).await {
            Ok(n) => {
                log::info!("开启追更 {}：基准集数 = {n}", key);
                Some(n)
            }
            Err(e) => {
                log::warn!(
                    "开启追更 {}：抓基准失败（首次巡检时会补记）: {e}",
                    key
                );
                Some(0)
            }
        }
    } else {
        None
    };

    let now = chrono::Utc::now().timestamp_millis();
    let mut fav = match state.db.get_favorite(&key)? {
        Some(f) => f,
        None => {
            if !following {
                return Ok(None);
            }
            Favorite {
                key: key.clone(),
                provider: provider.to_string(),
                native_id: id.to_string(),
                title: title.clone().unwrap_or_default(),
                cover: cover.clone(),
                group_name: None,
                kind: kind.clone().unwrap_or_else(|| "series".into()),
                // ★ 只追更，不收藏
                favorited: false,
                following: false,
                last_episode_count: 0,
                last_episode_title: None,
                unread_count: 0,
                last_checked_at: 0,
                last_update_at: 0,
                note: None,
                created_at: now,
                updated_at: now,
                deleted: false,
            }
        }
    };

    let was_following = !fav.deleted && fav.following;

    // 补全元信息（列表页只有标题时也能建行）
    if let Some(t) = title {
        if !t.is_empty() && fav.title.is_empty() {
            fav.title = t;
        }
    }
    fav.cover = crate::library_covers::durable(state, fav.cover.as_deref()).or(cover);

    if following && !was_following {
        fav.last_episode_count = fetched_baseline.unwrap_or(0);
        fav.last_episode_title = None;
        // 新开追更不该带着旧的未读
        fav.unread_count = 0;
        fav.last_update_at = 0;
    }

    fav.following = following;
    if !fav.following {
        fav.unread_count = 0;
    }
    fav.deleted = !fav.favorited && !fav.following;
    fav.updated_at = now;
    state.db.upsert_favorite(&fav)?;
    Ok(Some(fav))
}

// ═══════════════════════════════════════════════════════════════════════
//  ★★★ 换源：把记录搬到新 key（task-67 需求⑤）
// ═══════════════════════════════════════════════════════════════════════

/// 换源时把记录从旧 key **搬到**新 key
///
/// # Owner 原话（逐字）
///
/// ```text
/// 追更收藏历史，当我换源之后，这三个记录却没有更新，
/// 返回再进去却还是老的源，这也是错误的
/// ```
///
/// # 根因
///
/// 四张表（`favorites` / `progress` / `history` / `skip_markers`）的 key
/// 全是 [`item_key`] 拼出来的 `<provider>:<id>`：
/// ```text
/// 换源 ⇒ provider 变 ⇒ ★ key 变 ⇒ 写入是【新行】，旧行原样留着
/// ```
/// 于是列表里那一条仍然指向**旧源**（点进去是旧源的详情页）。
///
/// # ★ 为什么参数是 provider/id 而不是直接给 key
///
/// key 的拼法**只有一处**（[`item_key`]）。让调用方在 Dart 侧自己拼
/// `"$provider:$id"` 就是**第二份实现** —— 本项目反复踩过
/// "两处同构必然漂"的坑，所以这里只接受两半，由本函数拼。
///
/// # ★ 只接受"跨源"的迁移
///
/// ```text
/// fromProvider == toProvider ⇒ 直接返回（**不迁移**）
/// ```
/// 理由（Lead 裁决）：同 provider 内换**线路**（`player_page._remoteSwitchSource`
/// 的 `switch_source`）provider/id 都不变；而"同 provider 不同 id"是**另一部作品**，
/// 迁移会把两部不相干的作品的记录**混在一起**（严重）。
/// ⇒ 唯一合法的迁移是 **provider 变了**。
///
/// # 失败语义
///
/// 迁移失败**不阻断换源** —— 调用方（`media_page._onDetailSwitchSource`）
/// 会 catch 住并如实记日志，然后继续播放。记录搬不动也得让用户能看。
pub fn repoint_item(
    state: &AppState,
    from_provider: &str,
    from_id: &str,
    to_provider: &str,
    to_id: &str,
) -> Result<(), String> {
    /*
     * ★★ 跨源守卫（防误迁移）
     *
     * 这不是"优化"，是**正确性**：同 provider 内换 id 是另一部作品，
     * 迁移会把 A 的进度/收藏写到 B 上。
     */
    if from_provider == to_provider {
        log::debug!(
            "repoint_item: 同一个 provider({from_provider}) ⇒ 不迁移（换线路不是换源）"
        );
        return Ok(());
    }
    if from_id.is_empty() || to_id.is_empty() || to_provider.is_empty() {
        return Err(format!(
            "repoint_item 参数不完整: from={from_provider}:{from_id} to={to_provider}:{to_id}"
        ));
    }

    let from_key = item_key(from_provider, from_id);
    let to_key = item_key(to_provider, to_id);
    if from_key == to_key {
        return Ok(());
    }

    log::info!("★ 换源迁移记录: {from_key} → {to_key}");
    state.db.repoint_item(&from_key, &to_key)
}

#[cfg(test)]
#[path = "progress_metadata_cas_tests.rs"]
mod progress_metadata_cas_tests;

#[cfg(test)]
mod midroll_tests {
    use super::*;
    use crate::store::SkipSpan;

    fn sp(a: u64, b: u64) -> SkipSpan {
        SkipSpan { start: a, end: b }
    }

    #[test]
    fn midrolls_sorted_and_deduped() {
        // ★ 顺序不确定 ⇒ 归一化后必须按 (start,end) 升序且完全相同的去重
        let out = normalize_midrolls(vec![sp(1200, 1260), sp(600, 660), sp(600, 660)]).unwrap();
        assert_eq!(out, vec![sp(600, 660), sp(1200, 1260)]);
    }

    #[test]
    fn midrolls_rejects_reversed_span_with_index() {
        let err = normalize_midrolls(vec![sp(600, 660), sp(1200, 1200)]).unwrap_err();
        assert!(err.contains("第 2 段"), "文案要点名第几段：{err}");
        assert!(err.contains("end 必须大于 start"), "{err}");
    }

    #[test]
    fn midrolls_rejects_too_many() {
        let many: Vec<SkipSpan> = (0..201).map(|i| sp(i * 10, i * 10 + 5)).collect();
        let err = normalize_midrolls(many).unwrap_err();
        assert!(err.contains("最多 200 段"), "{err}");
    }

    #[test]
    fn empty_midrolls_is_fine() {
        assert!(normalize_midrolls(Vec::new()).unwrap().is_empty());
    }

    #[tokio::test]
    async fn set_following_first_time_fetches_baseline_and_unfollow_clears_unread_and_tombstones() {
        use crate::model::{
            Capabilities, Episode, MediaDetail, MediaId, MediaKind, PlayRequest, ProviderManifest,
            StreamCandidate,
        };
        use crate::provider::MediaProvider;
        use crate::{proxy::ProxyStore, registry::Registry, remote::RemoteHub, store::Db, streamproxy::StreamProxy};
        use async_trait::async_trait;
        use std::sync::{Arc, RwLock, atomic::{AtomicBool, AtomicI64, AtomicU64}};

        struct StaticDetailProvider {
            manifest: ProviderManifest,
        }
        #[async_trait]
        impl MediaProvider for StaticDetailProvider {
            fn manifest(&self) -> &ProviderManifest {
                &self.manifest
            }
            async fn detail(&self, id: &MediaId) -> crate::model::Result<MediaDetail> {
                Ok(MediaDetail {
                    id: id.clone(),
                    title: "样片".into(),
                    cover: None,
                    description: None,
                    badges: vec![],
                    kind: MediaKind::Series,
                    meta: serde_json::Map::new(),
                    sources: vec![],
                    episodes: (1..=3)
                        .map(|i| Episode {
                            id: format!("ep-{i}"),
                            title: format!("第{i}集"),
                            order: i,
                            player_id: None,
                            flag: "线路A".into(),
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

        let proxy = Arc::new(ProxyStore::new());
        let registry = Arc::new(Registry::new());
        registry.register(Arc::new(StaticDetailProvider {
            manifest: ProviderManifest {
                id: "test_src".into(),
                name: "Test Source".into(),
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
        }));
        let state = AppState {
            registry,
            db: Arc::new(Db::in_memory().unwrap()),
            proxy: proxy.clone(),
            sync: tokio::sync::RwLock::new(None),
            device_id: "test-dev".into(),
            data_dir: std::path::PathBuf::from("unused-test"),
            third_party: RwLock::new(Vec::new()),
            remote: Arc::new(RemoteHub::new()),
            stream_proxy: Arc::new(StreamProxy::with_proxy_store(proxy)),
            cover_repair: tokio::sync::Mutex::new(Default::default()),
            providers_updated_at: AtomicI64::new(0),
            auto_loop_started: AtomicBool::new(false),
            js_mutation_epoch: AtomicU64::new(0),
            js_reload_sequence: AtomicU64::new(0),
        };

        let created = set_following(
            &state,
            "test_src",
            "100",
            true,
            Some("样片".into()),
            None,
            Some("series".into()),
        )
        .await
        .unwrap()
        .expect("首次仅追更应新建记录");
        assert!(!created.favorited);
        assert!(created.following);
        assert!(!created.deleted);
        assert_eq!(created.last_episode_count, 3, "首次仅追更必须同步抓基准集数");

        // 模拟巡检产生 2 集未读后取消追更
        let mut with_unread = created.clone();
        with_unread.unread_count = 2;
        state.db.upsert_favorite(&with_unread).unwrap();
        assert_eq!(state.db.total_unread().unwrap(), 2);

        let closed = set_following(&state, "test_src", "100", false, None, None, None)
            .await
            .unwrap()
            .expect("取消追更应返回更新后的墓碑行");
        assert!(!closed.following);
        assert!(!closed.favorited);
        assert!(closed.deleted, "未收藏且取消追更后必须转为 deleted=true 墓碑");
        assert_eq!(closed.unread_count, 0, "取消追更必须清零 unread_count");
        assert_eq!(state.db.total_unread().unwrap(), 0, "total_unread 不得残留已取消追更条目的未读");
    }
}

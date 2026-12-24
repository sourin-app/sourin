// ═══════════════════════════════════════════════════════════════════════
//  命令实现 —— 从 Tauri lib.rs 搬过来的（2026-09-22）
// ═══════════════════════════════════════════════════════════════════════
//
// # 搬运规则（机械但必须一致）
//
// ```text
// 原版：async fn xxx(state: tauri::State<'_, AppState>, a: T, b: U) -> Result<R, String>
// 这里：pub async fn xxx(state: &AppState, a: T, b: U) -> Result<R, String>
// ```
// 只改签名，**函数体一行不动** —— 这样行为才和原版完全一致
//（Owner 的要求：操作逻辑保持一样）。
//
// # 与 FFI 层的分工
//
// ```text
// 本文件        → 纯 Rust，参数是 Rust 类型，返回 Result<T, String>
// ffi.rs        → 负责 JSON ↔ Rust 类型的转换与分发
// ```
// 分开的好处：本文件可以被单元测试直接调用（不需要造 JSON），
// 而 FFI 层只做薄薄一层适配。
//
// # 已搬 / 待搬
//
// 90 个命令不可能一轮搬完。这里按「先只读、后写入」的顺序搬：
// ```text
// 只读类（无副作用，最好验证）  ← 先搬这些
// 写入类（改数据，要小心）
// 网络类（异步、要真发请求）
// ```
// 每搬一个就在 `ffi.rs` 的 dispatch 里挂上，**边搬边验证**。

use crate::state::AppState;

// ═══════════════════════════════════════════════════════════════════════
//  源的启停与顺序（持久化文件）
// ═══════════════════════════════════════════════════════════════════════
//
// 原版 lib.rs:185-260。这几个 helper 是 list_providers /
// set_provider_enabled / set_provider_order 的共同依赖。

fn disabled_file(dir: &std::path::Path) -> std::path::PathBuf {
    dir.join("disabled-providers.json")
}

fn order_file(dir: &std::path::Path) -> std::path::PathBuf {
    dir.join("provider-order.json")
}

/// 读取「已停用」的源 id 列表
///
/// 文件不存在或损坏 → 空列表（即「全部启用」）——
/// 这是安全的默认值：宁可多显示一个源，也不要让用户以为源丢了。
pub fn load_disabled(dir: &std::path::Path) -> Vec<String> {
    std::fs::read_to_string(disabled_file(dir))
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default()
}

/// 保存「已停用」列表（原子写）
pub fn save_disabled(dir: &std::path::Path, list: &[String]) -> Result<(), String> {
    let p = disabled_file(dir);
    let tmp = p.with_extension("json.tmp");
    let body = serde_json::to_string_pretty(list).map_err(|e| e.to_string())?;
    std::fs::write(&tmp, body).map_err(|e| format!("写入失败: {e}"))?;
    std::fs::rename(&tmp, &p).map_err(|e| format!("替换失败: {e}"))
}

/// 读取用户保存的源顺序
pub fn load_order(dir: &std::path::Path) -> Vec<String> {
    std::fs::read_to_string(order_file(dir))
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default()
}

/// 保存源顺序（原子写）
pub fn save_order(dir: &std::path::Path, list: &[String]) -> Result<(), String> {
    let p = order_file(dir);
    let tmp = p.with_extension("json.tmp");
    let body = serde_json::to_string_pretty(list).map_err(|e| e.to_string())?;
    std::fs::write(&tmp, body).map_err(|e| format!("写入失败: {e}"))?;
    std::fs::rename(&tmp, &p).map_err(|e| format!("替换失败: {e}"))
}

// ═══════════════════════════════════════════════════════════════════════
//  命令实现
// ═══════════════════════════════════════════════════════════════════════

/// 列出所有内容源（含启用状态）
///
/// 源：原版 `lib.rs` 的 `list_providers`
///
/// # ★ 为什么「是否启用」从**文件**读而不是从 registry 读
///
/// ```text
/// 两种做法：
///   a) 从 disabled-providers.json 读（持久化的真相）
///   b）从 registry 的 handle 读（运行时的真相）
/// ```
/// 选 (a)：它同时覆盖「刚改还没落盘」与「重启后恢复」两种情况，
/// 且不会因为某个源没注册上而漏掉。
pub fn list_providers(state: &AppState) -> Result<Vec<crate::model::ProviderManifest>, String> {
    Ok(listed_provider_manifests(state).into_iter().map(|(manifest, _)| manifest).collect())
}

pub fn list_providers_with_health(state: &AppState) -> Result<Vec<serde_json::Value>, String> {
    listed_provider_manifests(state).into_iter().map(|(manifest, health)| {
        let mut value = serde_json::to_value(manifest).map_err(|e| e.to_string())?;
        value["health_config_managed"] = serde_json::json!(health.is_some());
        if let Some(health) = health {
            value["health_config_tag"] = serde_json::json!(health.config_tag);
        }
        Ok(value)
    }).collect()
}

fn listed_provider_manifests(state: &AppState) -> Vec<(crate::model::ProviderManifest, Option<crate::health_config::HealthLease>)> {
    let disabled = load_disabled(&state.data_dir);
    let mut list = state.registry.manifests_with_health();
    // Startup converts legacy solo scope to saved switches. Display and fanout
    // use the same selection, while settings can still enable any other source.
    let agg = crate::tvbox_aggregate::load(&state.data_dir);
    list.retain(|(m, _)| m.id != crate::tvbox_aggregate::AGGREGATE_ID && m.kind != "declarative");
    for (m, _) in &mut list {
        m.enabled = Some(crate::source_catalog::provider_enabled(m, &disabled, &agg));
        if m.kind == "tvbox" {
            m.hidden = false;
        }
    }
    list
}

/// 读取某个源是否启用
pub fn get_provider_enabled(state: &AppState, id: &str) -> Result<bool, String> {
    if id == crate::registry::DEMO_PROVIDER_ID {
        return Ok(false);
    }
    let disabled = load_disabled(&state.data_dir);
    let aggregate = crate::tvbox_aggregate::load(&state.data_dir);
    if let Some(provider) = state.registry.get(id) {
        return Ok(crate::source_catalog::provider_enabled(
            provider.manifest(),
            &disabled,
            &aggregate,
        ));
    }
    let resolved = crate::persist::resolve_provider_alias(&state.data_dir, id);
    if let Some(provider) = state.registry.get(&resolved) {
        return Ok(crate::source_catalog::provider_enabled(
            provider.manifest(),
            &disabled,
            &aggregate,
        ));
    }
    Ok(!disabled.iter().any(|value| value == id || value == &resolved))
}

/// 读取当前源顺序（未设置过时返回注册顺序）
pub fn get_provider_order(state: &AppState) -> Result<Vec<String>, String> {
    let saved = load_order(&state.data_dir);
    if saved.is_empty() {
        return Ok(state.registry.apply_default_order());
    }
    /*
     * ★★★ 必须与**实际注册的源**对齐后再返回
     *     （2026-09-23 发现并修正的移植错误）
     *
     * # 我第一版漏了什么
     *
     * 我直接 `Ok(saved)` 把文件里的原始列表返回了。但那个文件是**历史**
     * —— 里面可能有：
     * ```text
     * · 已经被删掉的源（卸载了插件）
     * · 刚装的新源（还没进这个文件）
     * ```
     *
     * 实测踩到的表现（真数据）：
     * ```text
     * provider-order.json 里有 27 条
     * 但实际只有 26 个源
     * → 设置页的排序面板会显示 27 行，其中一行是**不存在的源**
     * → 用户点「保存」后，那行幽灵项被清掉，顺序「莫名其妙」变了
     * ```
     *
     * 原版用 `registry.reorder()` 做对齐 —— 它是个**稳定排序**：
     * 不在 ids 里的项保持原有相对顺序自动落到末尾。
     */
    Ok(state.registry.reorder(&saved))
}

/// 是否已启动
pub fn is_started() -> bool {
    super::ffi::state().is_some()
}

// ═══════════════════════════════════════════════════════════════════════
//  批次 1 · 只读命令（2026-09-22）
// ═══════════════════════════════════════════════════════════════════════
//
// # 为什么先搬只读命令
//
// ```text
// 只读 → 无副作用 → 可以直接对**真实用户库**验证（只读安全）
// 写入 → 有副作用 → 必须用独立数据目录
// ```
// 先做只读的，能在不碰用户数据的前提下确认「搬运是否正确」。
//
// # 搬运规则（与原版严格一致）
//
// 原版（`src-tauri/src/lib.rs`）：
// ```rust
// #[tauri::command]
// async fn get_progress(state: State<AppState>, provider: String, id: String)
//     -> Result<Option<Progress>, String> {
//     state.db.get_progress(&format!("{provider}:{id}"))
// }
// ```
// 这里改成 `(state: &AppState, ...)`，**函数体一行不改** ——
// 行为才和原版完全一致（Owner 要求「操作逻辑保持一样」）。
//
// # ★ 复合键的格式必须一致
//
// ```text
// "{provider}:{id}"
// ```
// 原版所有按作品索引的表（progress / skip_marker / favorite /
// following）都用这个格式。**格式错了会静默查不到**（不报错、
// 只是返回 None），所以每个命令都要照抄这段 format，不能自己发挥。

/// progress 表的**按作品键**格式（原版全项目统一）
///
/// 单独抽出来是为了**只在一处定义** —— 这是契约，
/// 分散写两次就可能不一致，而后果是静默查不到。
///
/// ★★★ 2026-10-12：`progress` 的**落库主键**已从按作品扩成**按集**
/// （`provider:native_id:episode_id`，见 `store::progress_key`）。
/// 但这个 `item_key` 仍是**按作品键**，用途变成：
/// ```text
/// get_progress(provider,id) → 查该作品**最新一集**的进度
///                             （store.rs 的 get_progress 按 item_key + MAX(updated_at)）
/// ```
/// ⇒ 对 [`get_progress`] 命令的**对外契约没变**（还是收 provider+id，返回一条），
///   只是返回的那条从"唯一一行"变成"该作品最近看的那一集"。
/// favorites / skip_markers / history 仍是按作品一行（未变）。
fn item_key(provider: &str, id: &str) -> String {
    format!("{provider}:{id}")
}

/// 读播放进度
pub fn get_progress(
    state: &AppState,
    provider: &str,
    id: &str,
) -> Result<Option<crate::store::Progress>, String> {
    state.db.get_progress(&item_key(provider, id))
}

/// 继续观看列表
pub fn continue_watching(
    state: &AppState,
    limit: Option<u32>,
) -> Result<Vec<crate::store::Progress>, String> {
    state.db.continue_watching(limit.unwrap_or(20))
}

pub fn continue_watching_count(state: &AppState) -> Result<u64, String> {
    state.db.continue_watching_count()
}

/// Library display path; synchronization still uses the durable DB representation.
pub async fn continue_watching_for_ui(
    state: &AppState, limit: Option<u32>,
) -> Result<Vec<crate::store::Progress>, String> {
    let mut items = continue_watching(state, limit)?;
    for item in &mut items {
        item.cover = crate::library_covers::for_display(
            state, &item.provider, &item.native_id, item.cover.as_deref(),
        ).await;
    }
    Ok(items)
}

pub async fn list_history_for_ui(
    state: &AppState, limit: Option<u32>,
) -> Result<Vec<crate::store::HistoryEntry>, String> {
    let mut items = list_history(state, limit)?;
    for item in &mut items {
        item.cover = crate::library_covers::for_display(
            state, &item.provider, &item.native_id, item.cover.as_deref(),
        ).await;
    }
    Ok(items)
}

/// 全部进度（同步用）
pub fn list_all_progress(
    state: &AppState,
) -> Result<Vec<crate::store::Progress>, String> {
    state.db.list_all_progress()
}

/// 观看历史
pub fn list_history(
    state: &AppState,
    limit: Option<u32>,
) -> Result<Vec<crate::store::HistoryEntry>, String> {
    state.db.list_history(limit.unwrap_or(100))
}

/// 读片头/片尾跳过点
pub fn get_skip_marker(
    state: &AppState,
    provider: &str,
    id: &str,
) -> Result<Option<crate::store::SkipMarker>, String> {
    state.db.get_skip_marker(&item_key(provider, id))
}

/// 读「生效」跳过点：声明式 ⊕ 记忆式（T7，[`merge_skip`] 字段级 fallback）
///
/// ⚠️ 消费方只有播放页的 `_loadSkipMarker`（一换一换到这里）。
/// `get_skip_marker` 保持**纯声明**语义——跳过弹窗用它做草稿预填，
/// 绝不能被记忆值污染（否则弹窗把记忆当声明展示）。
pub fn get_effective_skip_marker(
    state: &AppState,
    provider: &str,
    id: &str,
) -> Result<Option<crate::store::SkipMarker>, String> {
    let key = item_key(provider, id);
    let declared = state.db.get_skip_marker(&key)?;
    let memory = state.db.get_skip_memory(&key)?;
    Ok(crate::store::merge_skip(declared, memory))
}

/// 列出全部跳过点（同步用；设置页做统计也用）
pub fn list_skip_markers(
    state: &AppState,
) -> Result<Vec<crate::store::SkipMarker>, String> {
    state.db.list_skip_markers()
}

/// 收藏列表
/// 收藏列表
///
/// ⚠️ `list_favorites(include_deleted)` 的布尔参数是**墓碑开关**：
/// ```text
/// false → 只返回有效的（UI 用这个）
/// true  → 连已删除的墓碑一起返回（同步用，否则删除同步不出去）
/// ```
/// 原版命令层传的是什么要看调用点 —— 这里保留为参数，
/// 默认 false（UI 语义）。
pub async fn list_favorites(
    state: &AppState,
    following_only: bool,
) -> Result<Vec<crate::store::Favorite>, String> {
    /*
     * ★★★ 参数是 `following_only`，**不是** `include_deleted`
     *     （2026-09-23 发现并修正的移植错误）
     *
     * # 我第一版写错了
     *
     * 我把它当成 `list_favorites(include_deleted)` 直接透传给
     * 数据库层。但原版这个命令的参数语义完全不同 ——
     * 它是一个**二选一的分派**：
     * ```text
     * following_only = true  → list_following_for_ui()  追更列表（UI 排序）
     * following_only = false → list_favorites(false)    收藏列表
     * ```
     *
     * # 为什么这个错误很隐蔽
     *
     * 两个参数都是 `bool`，**编译期完全看不出来**。
     * 而传错的表现是：
     * ```text
     * 追更页调 list_favorites(true)
     *   → 我这边返回"全部行（含墓碑）"
     *   → 追更页会显示一堆已删除的内容 ★
     * ```
     * 只有真跑界面才能发现。
     *
     * # 为什么用 `list_following_for_ui` 而不是 `list_following`
     *
     * 原版注释：
     * > 用**界面排序**的那个查询（按最近有更新排前面）
     * > ⚠️ 不要用 `list_following()` —— 那是**巡检队列**的顺序
     * >    （最久没查的优先），给用户看会显得毫无规律。
     * >    两者在 2026-09-20 拆分，各有各的语义。
     */
    let mut list = if following_only {
        state.db.list_following_for_ui()?
    } else {
        state.db.list_favorites(false)?
    };

    for item in &mut list {
        item.cover = crate::library_covers::for_display(
            state, &item.provider, &item.native_id, item.cover.as_deref(),
        ).await;
    }

    Ok(list)
}

/// 追更列表（UI 形态，带未读）
pub fn list_following_for_ui(
    state: &AppState,
) -> Result<Vec<crate::store::Favorite>, String> {
    state.db.list_following_for_ui()
}

/// 未读总数（底栏徽章用）
pub fn total_unread(state: &AppState) -> Result<u32, String> {
    state.db.total_unread()
}

/// 平台历史镜像列表
/// 平台历史镜像（原始 JSON —— 这是「备份平面」，结构由各平台决定）
pub fn list_platform_history(
    state: &AppState,
    limit: u32,
) -> Result<Vec<serde_json::Value>, String> {
    state.db.list_platform_history(limit)
}

// ═══════════════════════════════════════════════════════════════════════
//  批次 3 · 搜索（2026-09-22）
// ═══════════════════════════════════════════════════════════════════════
//
// # 搜索结果也要代取封面
//
// 原版注释：
// > 与详情页同理 —— 这是**第三个（也是最后一个）**会出现封面的出口。
// > 三处都覆盖到才算完整：`get_list` / `get_rank` / `get_detail` / `search_all`
//
// 漏掉这里的后果是「搜索页的 外部视频站结果全是裂图」，而列表页正常 ——
// 那种"只有某个页面裂"的表现很难联想到代理，值得记住这条注释。

/// 跨源搜索（等全部源返回后一次性给结果）
///
/// # 与原版一致的行为
///
/// ```text
/// ① 并发/串行由 `registry.search_all` 决定（已搬）
/// ② 结果里每个源的封面都走 proxy_covers
/// ③ `skipped` 字段列出**被跳过的源及原因** ——
///    UI 据此明确告知用户「哪些源没搜到」，而不是静默失败
/// ```
fn search_registry(state: &AppState) -> std::sync::Arc<crate::registry::Registry> {
    state.registry.clone()
}

pub async fn search_all(
    state: &AppState,
    keyword: &str,
    page: u32,
) -> Result<crate::registry::SearchAllResult, String> {
    let mut r = search_registry(state).search_all(keyword, page).await;

    /*
     * ★ 搜索结果的封面也要代取
     *
     * 与详情页同理 —— 这是第三个（也是最后一个）会出现封面的出口。
     * 三处都覆盖到才算完整：get_list / get_rank / get_detail / search_all。
     */
    for (pid, _pname, pg) in r.results.iter_mut() {
        crate::home::proxy_covers(state, pid, &mut pg.items).await;
    }

    Ok(r)
}

/// 流式搜索的一帧（对应原版 `SearchStreamEvent`）
///
/// # 为什么传「整个 Page」而不是拆开的字段
///
/// 原版注释：
/// > channel 里传「整个 Page」而不是拆开的字段 ——
/// > 这样 `items` / `page_count` / `total` 不会各自漂移。
///
/// 这是个好设计：如果事件里逐个字段传，将来 Page 加字段时
/// 事件定义要跟着改，而**忘了改不会报错**（只是新字段丢失）。
#[derive(Debug, Clone, serde::Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum SearchStreamEvent {
    /// 该源搜到了内容
    Hit {
        provider: String,
        provider_name: String,
        items: Vec<crate::model::MediaItem>,
        page: u32,
        /*
         * ⚠️ 这两个是 `Option` + `skip_serializing_if`
         *
         * 我第一版写成了裸 `u32` / `u64`，编译直接报
         * `expected u32, found Option<u32>` —— 这是好事，
         * 类型系统挡住了我"想当然"。
         *
         * 为什么原版是 Option：**很多源不返回总数**（尤其第三方接口），
         * 这时 UI 应该不显示「共 N 条」而不是显示「共 0 条」。
         * `skip_serializing_if` 让字段在 None 时**整个不出现在 JSON 里**，
         * Dart 侧 `json['page_count']` 得 null —— 语义清晰。
         */
        #[serde(skip_serializing_if = "Option::is_none")]
        page_count: Option<u32>,
        #[serde(skip_serializing_if = "Option::is_none")]
        total: Option<u64>,
    },
    /// 该源失败 / 无结果 / 已失效
    Miss {
        provider: String,
        reason: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        error_kind: Option<crate::model::ErrorKind>,
    },
}

/// 流式搜索 —— 每完成一个源就回调一次
///
/// # 为什么需要流式版
///
/// `search_all` 要等**所有**源返回才给结果。而源有几十个，
/// 最慢的那个决定整体等待时间（实测有的源要 10 秒以上）。
/// 流式版让用户**边搜边看**，体验差别很大。
///
/// # 回调返回 false = 用户关掉了搜索页
///
/// 原版注释：
/// > send 失败 = 前端不听了 → 返回 false 提前停止
///
/// 这个提前停止很重要：用户已经离开搜索页了，
/// 还在后台跑几十个网络请求是纯浪费（而且可能触发站点的频率限制）。
///
/// # ★ 为什么中间要一个 channel（照抄原版结构）
///
/// 两个约束在打架：
/// ```text
/// ① registry.search_all_stream 的回调是**同步**的（FnMut）
/// ② 取封面 proxy_covers 是**异步**的（要 await 网络/启动代理）
/// ```
/// 同步回调里不能 await，所以必须把「搜索」与「取封面」拆成两条
/// 并发的任务，中间用一个 channel 连起来 —— 这正是原版的做法：
/// ```text
/// 生产者：跑搜索，每完成一个源就 tx.send
/// 消费者：rx.recv → await 取封面 → 回调给前端
/// tokio::join! 让两者并发（取封面不阻塞后面的源开始搜索）
/// ```
/// 我第一版试图让回调直接发事件（不取封面），并把这个差异写进注释 ——
/// 但那是**功能缺失**（搜索页的 外部视频站封面会全裂），不是可以接受的近似。
/// 所以按原版结构重做。
/// # ★★ 为什么生产者必须 `tokio::spawn`（2026-09-22 实测踩到死锁）
///
/// 我第一版照抄原版结构写了 `tokio::join!(search_fut, drain_fut)`，
/// 结果**挂死**。实测证据：
/// ```text
/// 取消测试: 收到 2 事件，耗时 29.7s
///   → 若真并发，2 个事件应在 ~2s 内到、然后立刻取消
///   → 实际 29.7s ≈ 整个搜索耗时
///   ★ drain_fut 被**饿死**，事件全堆在 channel 里
///
/// 完整流式: 超时挂死
/// ```
///
/// **根因**：`tokio::join!` 把两个 future 跑在**同一个任务**上，
/// 只是交替 poll —— 不是真并发。于是：
/// ```text
/// ① search_fut 长时间在 await 网络 → drain_fut 很少被 poll
/// ② search_fut 跑完后，它持有的 `tx`（被 move 进闭包）
///    仍未释放（future 还没被 drop，因为 join! 要等两边都完成）
/// ③ drain_fut 的 `rx.recv()` 于是永远 Pending → 死锁
/// ```
///
/// **修法**：`tokio::spawn` 让生产者成为**独立任务**：
/// ```text
/// · 真正并发 → 事件即时送达（这才是流式的意义）
/// · 生产者任务结束时其 future 被 drop → tx 释放
///   → rx.recv() 返回 None → drain 正常结束
/// ```
///
/// ⚠️ 注意：**不能照抄原版的 `join!`**。原版能工作是因为
///    Tauri 的 `Channel` 由框架持有，`tx` 的生命周期与 future 无关；
///    而这里的 `tx` 是被闭包捕获的，生命周期就绑在 future 上。
///    这是「结构相同但语义不同」的典型陷阱。
pub async fn search_all_stream<F>(
    state: &AppState, keyword: &str, page: u32, mut on_event: F,
) -> Result<(), String>
where F: FnMut(SearchStreamEvent) -> bool,
{
    search_all_stream_with_health(state, keyword, page, |event, _| on_event(event)).await
}

pub async fn search_all_stream_with_health<F>(
    state: &AppState, keyword: &str, page: u32, mut on_event: F,
) -> Result<(), String>
where F: FnMut(SearchStreamEvent, Option<crate::health_config::HealthLease>) -> bool,
{
    /*
     * channel 里传「整个 Page」而不是拆开的字段 ——
     * 这样 `items` / `page_count` / `total` 不会各自漂移。
     * 正常空页与类型化失败一同穿过通道，保持原请求的健康归属。
     */
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<(
        crate::registry::SearchOutcome,
        Option<crate::health_config::HealthLease>,
    )>();

    /*
     * ★ 生产者：**spawn 成独立任务**（不是 join!）—— 见上面的说明。
     *
     * `Registry` 是 `Arc<Registry>`（`AppState.registry`），
     * 内部用 `RwLock`，可以跨任务共享。
     */
    let registry = search_registry(state);
    let keyword_owned = keyword.to_string();
    let producer = tokio::spawn(async move {
        registry
            .search_all_stream_typed(&keyword_owned, page, |outcome, health| {
                // send 失败 = 消费者不听了（已 break）→ 提前停止
                tx.send((outcome, health)).is_ok()
            })
            .await;
    });

    /*
     * 消费者循环：从 channel 取结果 → 代取封面 → 推给前端。
     *
     * `rx.recv()` 返回 None 有两种情况：
     * ```text
     * ① 生产者正常跑完 → tx 被 drop → None（正常结束）
     * ② 生产者任务被 abort → tx 被 drop → None
     * ```
     */
    let mut cancelled = false;
    while let Some((outcome, health)) = rx.recv().await {
        let ev = match outcome {
            Ok((pid, pname, pg)) => {
                let mut items = pg.items;
                /*
                 * ★ 搜索结果的封面也要代取
                 *
                 * 与详情页同理 —— 这是第三个（也是最后一个）
                 * 会出现封面的出口。三处都覆盖到才算完整：
                 * get_list / get_rank / get_detail / search_all(+本流式版)
                 */
                crate::home::proxy_covers(state, &pid, &mut items).await;
                SearchStreamEvent::Hit {
                    provider: pid,
                    provider_name: pname,
                    items,
                    page: pg.page,
                    page_count: pg.page_count,
                    total: pg.total,
                }
            }
            Err((pid, error)) => SearchStreamEvent::Miss {
                provider: pid,
                error_kind: error.as_ref().map(|e| e.kind),
                reason: error.map(|e| e.message).unwrap_or_default(),
            },
        };

        if !on_event(ev, health) {
            cancelled = true;
            break;
        }
    }

    /*
     * ★★ 取消时必须 **abort** 生产者，而不是 await 它
     *（2026-09-22 实测踩到：取消后仍等了 32 秒）
     *
     * # 为什么 `await` 不行
     *
     * 实测数据：
     * ```text
     * 取消测试: 收到 2 事件，耗时 32.82s
     * ```
     * 收到 2 个事件后 `break` 了，但整个函数**仍要等 30 秒**才返回。
     *
     * 原因有两层：
     * ```text
     * ① 我 break 后写了 `producer.await` —— 那会**等生产者跑完**
     *    剩下的源（每个 1-20 秒）→ 直接拖 30 秒
     *
     * ② 即便去掉 await，生产者也不会立刻停：
     *    `tx.send` 失败才能让 search_all_stream 提前 return，
     *    而**当前正在跑的那个源**（`p.search().await`）不会被打断 ——
     *    必须等它跑完（可能 20 秒）才轮到下一次 send
     * ```
     *
     * # 所以必须 abort
     *
     * `abort()` 会在下一个 await 点直接丢弃该任务的 future ——
     * 正在进行的网络请求随之取消（reqwest 的 future drop 会关闭连接）。
     *
     * # ⚠️ 这与原版有行为差异（诚实记录）
     *
     * 原版用 `tokio::join!(search_fut, drain_fut)`：
     * ```text
     * 前端 drop 接收端 → Channel::send 失败 → search 循环 return
     * → search_fut 完成 → join! 结束
     * ```
     * 它**能**提前结束，因为 Tauri 的 `Channel` 是框架对象，
     * 前端 drop 后 send 立刻失败；而且当时那个源的请求同样不会被打断，
     * 所以原版其实也要等「当前源跑完」。
     *
     * 我这里 abort 更彻底（连当前源也取消）—— 对用户是更好的体验，
     * 且**不改变任何结果语义**（取消就是不要结果了）。
     */
    if cancelled {
        producer.abort();
        /*
         * abort 后仍要 await 一次：`abort()` 只是"请求取消"，
         * 任务真正结束前它的 Drop 不会跑。await 保证 tx 已释放、
         * 不会留下悬空任务。
         *
         * 这里 await 是**安全的**（不会长等）：abort 后任务会在
         * 下一个 await 点立刻结束。
         */
        let _ = producer.await;
    } else if let Err(e) = producer.await {
        // 生产者 panic 不该传播到 FFI 边界（那是 UB）
        log::warn!("流式搜索的生产者任务异常结束: {e}");
    }

    Ok(())
}

// ═══════════════════════════════════════════════════════════════════════
//  批次 4 · 直播（2026-09-22）
// ═══════════════════════════════════════════════════════════════════════
//
// # 四个命令都是薄适配器
//
// ```text
// get_live_channels → registry.live_all()
// get_live_stream   → provider.live_stream(channel_id)
// get_epg           → provider.epg(channel_id, None)
// get_timeshift     → provider.timeshift(channel_id, start, end)
// ```
// 底层（`Registry::live_all` / `Provider` trait 的四个方法）都已在
// 早前的搬运里完成，所以这批只是接线。
//
// # ⚠️ 一个必须保留的细节：`epg` 的第二个参数是 `None`
//
// ```text
// p.epg(&channel_id, None)
//                    ^^^^ 这个 None 是**刻意的**
// ```
// 原版就是这样调的。它表示"不带日期参数，取默认（今天）"。
// 不要"顺手"补一个日期参数 —— 那会改变行为，
// 而不同源对日期的解析方式不一致，容易踩坑。

/// 全部直播频道（按源分组）
///
/// # 返回结构是**手搓 JSON** 而不是结构体
///
/// 原版用 `serde_json::json!` 现场构造：
/// ```text
/// { "provider": id, "providerName": name, "channels": [...] }
/// ```
/// 注意字段名是 **camelCase**（`providerName`）—— 这是给前端直接用的，
/// 原版前端就是读 `providerName`。所以这里**照抄**，不改成 snake_case
///（改了前端要跟着改，而"操作逻辑保持一致"要求前端尽量能照搬）。
pub async fn get_live_channels(
    state: &AppState,
) -> Result<Vec<serde_json::Value>, String> {
    let groups = state.registry.live_all().await;
    Ok(groups
        .into_iter()
        .map(|(id, name, channels)| {
            let has_catalog = state
                .registry
                .get(&id)
                .is_some_and(|p| p.has_live_catalog());
            serde_json::json!({
                "provider": id,
                "providerName": name,
                "probeLiveOnly": false,
                "hasCatalog": has_catalog,
                "channels": channels
            })
        })
        .collect())
}

/// 流式直播频道加载事件（序列化协议供 FFI `live_channels_stream` 使用）
#[derive(Debug, Clone, serde::Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum LiveStreamEvent {
    Init {
        total: usize,
    },
    Group {
        provider: String,
        #[serde(rename = "providerName")]
        provider_name: String,
        #[serde(rename = "probeLiveOnly")]
        probe_live_only: bool,
        #[serde(rename = "hasCatalog")]
        has_catalog: bool,
        channels: Vec<crate::model::LiveChannel>,
        done: usize,
        total: usize,
    },
    ProviderEmpty {
        provider: String,
        #[serde(rename = "providerName")]
        provider_name: String,
        done: usize,
        total: usize,
    },
    ProviderError {
        provider: String,
        #[serde(rename = "providerName")]
        provider_name: String,
        error: String,
        done: usize,
        total: usize,
    },
    Done {
        done: usize,
        total: usize,
    },
}

/// 流式获取全部直播频道：每完成一个直播源立即回调一次，全部结束后发送 `Done`
pub async fn get_live_channels_stream<F>(
    state: &AppState,
    on_event: F,
) -> Result<(), String>
where
    F: FnMut(LiveStreamEvent) -> bool,
{
    get_live_channels_stream_with_timeout(state, crate::registry::DEFAULT_LIVE_TIMEOUT, on_event)
        .await
}

pub async fn get_live_channels_stream_with_timeout<F>(
    state: &AppState,
    timeout: std::time::Duration,
    mut on_event: F,
) -> Result<(), String>
where
    F: FnMut(LiveStreamEvent) -> bool,
{
    let (done, total, cancelled) = state
        .registry
        .live_all_stream_with_timeout(timeout, |ev| {
            let mapped = match ev {
                crate::registry::LiveProviderEvent::Init { total } => {
                    LiveStreamEvent::Init { total }
                }
                crate::registry::LiveProviderEvent::Group {
                    provider,
                    provider_name,
                    probe_live_only,
                    has_catalog,
                    channels,
                    done,
                    total,
                } => LiveStreamEvent::Group {
                    provider,
                    provider_name,
                    probe_live_only,
                    has_catalog,
                    channels,
                    done,
                    total,
                },
                crate::registry::LiveProviderEvent::ProviderEmpty {
                    provider,
                    provider_name,
                    done,
                    total,
                } => LiveStreamEvent::ProviderEmpty {
                    provider,
                    provider_name,
                    done,
                    total,
                },
                crate::registry::LiveProviderEvent::ProviderError {
                    provider,
                    provider_name,
                    error,
                    done,
                    total,
                } => LiveStreamEvent::ProviderError {
                    provider,
                    provider_name,
                    error,
                    done,
                    total,
                },
            };
            on_event(mapped)
        })
        .await;
    if !cancelled {
        let _ = on_event(LiveStreamEvent::Done { done, total });
    }
    Ok(())
}

/// 取某频道的播放地址（可能多个候选）
///
/// ══════════════════════════════════════════════════════════════════════
/// VERIFICATION TOOL -- NOT PART OF THE PRODUCT BEHAVIOUR
/// 见 `tools/live_probe_count.ps1`。环境变量 `SOURIN_LIVE_PROBE_COUNT`
/// 门控，生产**永不开启**（不设则只做一次 `var_os` 查表，零日志零 IO）。
/// ══════════════════════════════════════════════════════════════════════
///
/// # 探针：`SOURIN_LIVE_PROBE_COUNT=1` ⇒ 记录每次**真实网络探测**（2026-10-18）
///
/// # 为什么需要它（Owner：直播页每次都刷新全量的检测，迟早要被拉黑）
/// ```text
/// 持久化（live-availability.json + LiveAvailabilityProbe::seed）的单测
/// 用 fake fetcher 计数 —— 那是**单测层面**的证据。
/// 真实启动路径上到底跳没跳过，必须在**真实进程**里数。
/// 本仓已发生多次「单测绿但真实路径没生效」。
///
/// ⇒ 这个探针是**唯一**能回答"启动时真发了几个请求"的位置：
///   直播页的每一次探测都必须经过 `get_live_stream`，
///   没有任何旁路（它不直接碰 HTTP）。
///
/// ★ 它实际抓到的缺陷（2026-10-18）：
///   `live-availability.json` 被写成 `{"data":{}}`（空），
///   ⇒ 下次启动读不到任何条目 ⇒ 全量重探 1136 次。
///   单测全绿，只有这个计数器能看见。
/// ```
///
/// ⚠️ 生产恒不开（无该环境变量 ⇒ 只做一次 `var_os` 查表，零日志零开销）。
/// # 为什么同时写文件（不止 stderr）
/// ```text
/// Windows 上被重定向到**管道**的 stdout/stderr 是**块缓冲**（4KB）。
/// 应用启动后若输出不多，缓冲区一直不 flush ⇒ force-kill 时全丢
/// （实测：只抓到 5 行启动期日志）。
/// ⇒ 探针自己追加写文件，`flush` 同步落盘，不依赖任何缓冲。
/// 文件路径可用 `SOURIN_LIVE_PROBE_FILE` 覆盖。
/// ```
fn live_probe_log(provider: &str, channel_id: &str, n: u64) {
    if std::env::var_os("SOURIN_LIVE_PROBE_COUNT").is_none() {
        return;
    }
    /*
     * 时间戳（毫秒，自 UNIX epoch）—— 用于回答 Owner P0 的关键问题：
     * 「这 1269 次请求是**集中**在几秒内（被拉黑风险高），
     *   还是**分散**在几分钟里（风险低）？」
     *
     * ⚠️ 只在探针开启时取时间（无环境变量时第一行就 return）⇒ 生产零开销。
     * ⚠️ 用 `SystemTime` 而不是格式化日期：只做减法算速率，不需要可读性，
     *    也不引入 chrono 依赖。
     */
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    let line = format!("[LIVE-PROBE-COUNT] #{n} {now_ms} {provider}/{channel_id}");
    eprintln!("{line}");
    let path = std::env::var("SOURIN_LIVE_PROBE_FILE")
        .unwrap_or_else(|_| ".probe/live-probe-calls.txt".to_string());
    if let Some(dir) = std::path::Path::new(&path).parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)
    {
        use std::io::Write;
        let _ = writeln!(f, "{line}");
        let _ = f.flush();
    }
}

pub async fn get_live_stream(
    state: &AppState,
    provider: &str,
    channel_id: &str,
) -> Result<Vec<crate::model::StreamCandidate>, String> {
    get_live_stream_with_options(state, provider, channel_id, None, None).await
}

fn stream_matches_quality(s: &crate::model::StreamCandidate, wanted_lower: &str) -> bool {
    s.quality_id
        .as_deref()
        .is_some_and(|q| q.trim().eq_ignore_ascii_case(wanted_lower))
        || s.quality
            .as_deref()
            .is_some_and(|q| q.trim().eq_ignore_ascii_case(wanted_lower))
        || s.label
            .as_deref()
            .is_some_and(|l| l.trim().eq_ignore_ascii_case(wanted_lower))
        || s.url.eq_ignore_ascii_case(wanted_lower)
}

fn stream_matches_line(s: &crate::model::StreamCandidate, wanted_lower: &str) -> bool {
    s.line_id
        .as_deref()
        .is_some_and(|l| l.trim().eq_ignore_ascii_case(wanted_lower))
        || s.line
            .as_deref()
            .is_some_and(|l| l.trim().eq_ignore_ascii_case(wanted_lower))
        || s.label
            .as_deref()
            .is_some_and(|l| l.trim().eq_ignore_ascii_case(wanted_lower))
        || s.url.eq_ignore_ascii_case(wanted_lower)
}

pub fn prioritize_live_stream_quality(
    streams: &mut Vec<crate::model::StreamCandidate>,
    quality: Option<&str>,
) {
    prioritize_live_stream_selection(streams, None, quality);
}

pub fn prioritize_live_stream_selection(
    streams: &mut Vec<crate::model::StreamCandidate>,
    line: Option<&str>,
    quality: Option<&str>,
) {
    let wanted_line = line
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .map(str::to_ascii_lowercase);
    let wanted_quality = quality
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .map(str::to_ascii_lowercase);
    if wanted_line.is_none() && wanted_quality.is_none() {
        return;
    }
    let picked_pos = match (wanted_line.as_deref(), wanted_quality.as_deref()) {
        (Some(l), Some(q)) => streams
            .iter()
            .position(|s| stream_matches_line(s, l) && stream_matches_quality(s, q))
            .or_else(|| streams.iter().position(|s| stream_matches_quality(s, q)))
            .or_else(|| streams.iter().position(|s| stream_matches_line(s, l))),
        (None, Some(q)) => streams.iter().position(|s| stream_matches_quality(s, q)),
        (Some(l), None) => streams.iter().position(|s| stream_matches_line(s, l)),
        (None, None) => None,
    };
    if let Some(pos) = picked_pos {
        if pos > 0 {
            let picked = streams.remove(pos);
            streams.insert(0, picked);
        }
    }
}

pub async fn get_live_stream_with_quality(
    state: &AppState,
    provider: &str,
    channel_id: &str,
    quality: Option<&str>,
) -> Result<Vec<crate::model::StreamCandidate>, String> {
    get_live_stream_with_options(state, provider, channel_id, None, quality).await
}

pub async fn get_live_stream_with_options(
    state: &AppState,
    provider: &str,
    channel_id: &str,
    line: Option<&str>,
    quality: Option<&str>,
) -> Result<Vec<crate::model::StreamCandidate>, String> {
    /*
     * 计数器：进程内自增。
     *
     * ⚠️ 用 `AtomicU64` 而不是 `Mutex<u64>`：
     *   探测是**并发**的（`probe()` 里有并发池），锁会让计数本身
     *   成为串行点，改变被测行为（观察者效应）。
     */
    static PROBE_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let n = PROBE_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1;
    live_probe_log(provider, channel_id, n);

    if provider == crate::registry::DEMO_PROVIDER_ID {
        return Err(crate::registry::DEMO_READONLY_ERR.to_string());
    }
    let p = match state.registry.get_enabled(provider) {
        Some(p) => p,
        None if state.registry.get(provider).is_some() => {
            return Err(format!("内容源 {provider} 已停用"));
        }
        None => return Err(format!("找不到 Provider: {provider}")),
    };
    let req = crate::model::LiveStreamRequest {
        line: line.map(str::trim).filter(|v| !v.is_empty()).map(str::to_string),
        quality: quality
            .map(str::trim)
            .filter(|v| !v.is_empty())
            .map(str::to_string),
    };
    let mut streams = p
        .live_stream_with_options(channel_id, &req)
        .await
        .map_err(|e| e.message)?;
    let proxy = state.proxy.effective(provider);
    if proxy.uses_proxy() && proxy.scope == crate::proxy::ProxyScope::All {
        let before = streams.len();
        streams.retain(|stream| !reqwest::Url::parse(&stream.url)
            .is_ok_and(|url| url.scheme() == "rtmp"));
        if before != 0 && streams.is_empty() {
            return Err("当前全部流量代理无法转发这条直播线路（RTMP）".into());
        }
    }
    prioritize_live_stream_selection(&mut streams, line, quality);
    Ok(streams)
}

/// 获取指定直播插件的多级目录树（插件 → 平台 → 分类 → 子分类）
pub async fn get_live_catalog(
    state: &AppState,
    provider: &str,
    parent_id: Option<&str>,
) -> Result<Vec<crate::model::LiveCatalogNode>, String> {
    if provider == crate::registry::DEMO_PROVIDER_ID {
        return Err(crate::registry::DEMO_READONLY_ERR.to_string());
    }
    let p = match state.registry.get_enabled(provider) {
        Some(p) => p,
        None if state.registry.get(provider).is_some() => {
            return Err(format!("内容源 {provider} 已停用"));
        }
        None => return Err(format!("找不到 Provider: {provider}")),
    };
    if !p.has_live_catalog() {
        return Ok(Vec::new());
    }
    p.live_catalog(parent_id).await.map_err(|e| e.message)
}

/// 分页获取指定直播插件某目录节点下的直播间列表
pub async fn get_live_category_channels(
    state: &AppState,
    provider: &str,
    node_id: &str,
    page: u32,
) -> Result<crate::model::Page<crate::model::LiveChannel>, String> {
    if provider == crate::registry::DEMO_PROVIDER_ID {
        return Err(crate::registry::DEMO_READONLY_ERR.to_string());
    }
    let p = match state.registry.get_enabled(provider) {
        Some(p) => p,
        None if state.registry.get(provider).is_some() => {
            return Err(format!("内容源 {provider} 已停用"));
        }
        None => return Err(format!("找不到 Provider: {provider}")),
    };
    let page = page.max(1);
    p.live_category_channels(node_id, page)
        .await
        .map_err(|e| e.message)
}


/// 取电子节目单（EPG）
///
/// ⚠️ 第二个参数固定传 `None` —— 见本批次开头的说明。
pub async fn get_epg(
    state: &AppState,
    provider: &str,
    channel_id: &str,
) -> Result<Vec<crate::model::EpgEntry>, String> {
    if provider == crate::registry::DEMO_PROVIDER_ID {
        return Err(crate::registry::DEMO_READONLY_ERR.to_string());
    }
    let p = match state.registry.get_enabled(provider) {
        Some(p) => p,
        None if state.registry.get(provider).is_some() => {
            return Err(format!("内容源 {provider} 已停用"));
        }
        None => return Err(format!("找不到 Provider: {provider}")),
    };
    p.epg(channel_id, None).await.map_err(|e| e.message)
}

/// 时移回看（取某个时间段的流）
///
/// `start` / `end` 是 Unix 时间戳（秒）。
pub async fn get_timeshift(
    state: &AppState,
    provider: &str,
    channel_id: &str,
    start: i64,
    end: i64,
) -> Result<crate::model::StreamCandidate, String> {
    if provider == crate::registry::DEMO_PROVIDER_ID {
        return Err(crate::registry::DEMO_READONLY_ERR.to_string());
    }
    let p = match state.registry.get_enabled(provider) {
        Some(p) => p,
        None if state.registry.get(provider).is_some() => {
            return Err(format!("内容源 {provider} 已停用"));
        }
        None => return Err(format!("找不到 Provider: {provider}")),
    };
    p.timeshift(channel_id, start, end)
        .await
        .map_err(|e| e.message)
}


// ═══════════════════════════════════════════════════════════════════════
//  测试
// ═══════════════════════════════════════════════════════════════════════

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp_dir(tag: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!(
            "sourin-cmd-test-{tag}-{}",
            chrono::Utc::now().timestamp_nanos_opt().unwrap_or(0)
        ));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    /// ★ 损坏的停用清单必须降级为「全部启用」
    ///
    /// 为什么这个默认值是对的：如果反过来（损坏 = 全部停用），
    /// 用户会看到「所有源都没了」而不知道原因 —— 那是灾难性的。
    /// 宁可多显示一个源。
    #[test]
    fn corrupt_disabled_list_means_all_enabled() {
        let dir = tmp_dir("corrupt-disabled");
        std::fs::write(disabled_file(&dir), "not json at all").unwrap();
        let got = load_disabled(&dir);
        assert!(got.is_empty(), "损坏的停用清单应降级为『全部启用』");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 停用列表的写入/读回
    #[test]
    fn disabled_roundtrip() {
        let dir = tmp_dir("disabled-rt");
        save_disabled(&dir, &["srca".into(), "srcl".into()]).unwrap();
        let back = load_disabled(&dir);
        assert_eq!(back.len(), 2);
        assert!(back.contains(&"srca".to_string()));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 顺序的写入/读回
    #[test]
    fn order_roundtrip() {
        let dir = tmp_dir("order-rt");
        save_order(&dir, &["a".into(), "b".into(), "c".into()]).unwrap();
        assert_eq!(load_order(&dir), vec!["a", "b", "c"]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 两个清单用**不同文件**，不能串
    #[test]
    fn disabled_and_order_use_different_files() {
        let dir = tmp_dir("separate");
        save_disabled(&dir, &["x".into()]).unwrap();
        save_order(&dir, &["y".into()]).unwrap();
        assert_eq!(load_disabled(&dir), vec!["x"]);
        assert_eq!(load_order(&dir), vec!["y"]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 原子写不留临时文件
    #[test]
    fn saves_are_atomic() {
        let dir = tmp_dir("atomic2");
        save_disabled(&dir, &[]).unwrap();
        save_order(&dir, &[]).unwrap();
        assert!(!disabled_file(&dir).with_extension("json.tmp").exists());
        assert!(!order_file(&dir).with_extension("json.tmp").exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn prioritize_live_stream_quality_moves_selected_quality_to_front() {
        let mut streams = vec![
            crate::model::StreamCandidate::new("https://cdn.invalid/8m.m3u8", crate::model::StreamKind::Hls)
                .with_quality("蓝光8M")
                .with_label("蓝光8M"),
            crate::model::StreamCandidate::new("https://cdn.invalid/4m.m3u8", crate::model::StreamKind::Hls)
                .with_quality("蓝光4M")
                .with_label("蓝光4M"),
            crate::model::StreamCandidate::new("https://cdn.invalid/sd.m3u8", crate::model::StreamKind::Hls)
                .with_quality("流畅")
                .with_label("流畅"),
        ];
        prioritize_live_stream_quality(&mut streams, Some("蓝光4M"));
        assert_eq!(streams[0].quality.as_deref(), Some("蓝光4M"));
        assert_eq!(streams.len(), 3);

        prioritize_live_stream_quality(&mut streams, Some("不存在的档位"));
        assert_eq!(streams[0].quality.as_deref(), Some("蓝光4M"), "未命中时保持当前顺序不丢流");
    }

    #[test]
    fn prioritize_live_stream_selection_prefers_exact_line_and_quality_pair() {
        let make = |url: &str, line: &str, line_id: &str, quality: &str, quality_id: &str| {
            crate::model::StreamCandidate::new(url, crate::model::StreamKind::Hls)
                .with_line(line)
                .with_line_id(line_id)
                .with_quality(quality)
                .with_quality_id(quality_id)
                .with_label(format!("{line} · {quality}"))
        };
        let mut streams = vec![
            make("https://cdn.invalid/l1-8m.m3u8", "主线路", "l1", "蓝光8M", "q8"),
            make("https://cdn.invalid/l1-4m.m3u8", "主线路", "l1", "蓝光4M", "q4"),
            make("https://cdn.invalid/l2-8m.m3u8", "备用线", "l2", "蓝光8M", "q8"),
            make("https://cdn.invalid/l2-4m.m3u8", "备用线", "l2", "蓝光4M", "q4"),
        ];

        // 精确命中 (line, quality)
        prioritize_live_stream_selection(&mut streams, Some("备用线"), Some("蓝光4M"));
        assert_eq!(streams[0].url, "https://cdn.invalid/l2-4m.m3u8");
        assert_eq!(streams.len(), 4);

        // 支持 line_id + quality_id 精确命中
        prioritize_live_stream_selection(&mut streams, Some("l1"), Some("q4"));
        assert_eq!(streams[0].url, "https://cdn.invalid/l1-4m.m3u8");

        // 组合缺失时优先回退同清晰度
        prioritize_live_stream_selection(&mut streams, Some("不存在的线路"), Some("蓝光8M"));
        assert_eq!(streams[0].quality.as_deref(), Some("蓝光8M"));

        // 仅传 line 时置顶该线路
        prioritize_live_stream_selection(&mut streams, Some("备用线"), None);
        assert_eq!(streams[0].line.as_deref(), Some("备用线"));
    }

}

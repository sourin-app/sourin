//! 本地数据层 —— 收藏 / 追更 / 观看进度 / 观看历史
//!
//! # 数据平面（Owner 确认的边界）
//!
//! | 平面 | 数据 | 方向 | 冲突策略 |
//! |---|---|---|---|
//! | **独立平面** | 我们的**收藏 + 追更 + 进度** | 多设备**双向同步** | LWW + 墓碑 |
//! | **备份平面** | 第三方站点**自带**的历史 | 平台 → 云盘**单向镜像** | 按平台时间戳覆盖 |
//!
//! 两者混在一起会互相打架；分开后互不干扰，模型反而更简单。
//!
//! # 为什么本地 SQLite 是真相源
//!
//! 离线优先：断网不影响使用；云盘（WebDAV/OneDrive/GDrive）只是同步通道。

use crate::provider::UserRecord;
use rusqlite::{params, Connection, OptionalExtension};
use std::path::Path;
use std::sync::{Arc, Mutex};

/// `favorites` 的列清单 —— **唯一来源**，避免多处 SELECT 漂移
///
/// ★ 加字段时只改这里（配合 `row_to_favorite`），
///   不要在每个 SELECT 里手抄一遍。
///
/// ⚠️ 这个教训是踩出来的：`favorites` 的列清单原先在**四个** SELECT 里
///    各抄了一份（list_favorites 两个分支 + list_following + get_favorite），
///    加列时漏一个就会出现「某个入口读出来是新字段、另一个是默认值」——
///    这次加 `last_update_at` 时若手抄，就会有 1/4 的概率漏。
///
/// ⚠️ 顺序必须与 [`row_to_favorite`] 的 `r.get(N)` 下标**逐一对齐**。
const FAV_COLS: &str = "key,provider,native_id,title,cover,group_name,kind,favorited,following,\
     last_episode_count,last_episode_title,unread_count,last_checked_at,last_update_at,\
     note,created_at,updated_at,deleted";

/// `progress` 的列清单 —— **唯一来源**（理由同 [`FAV_COLS`]）
///
/// ⚠️ 顺序必须与 [`row_to_progress`] 的 `r.get(N)` 下标**逐一对齐**。
/// ⚠️ `item_key` **不在**这里 —— 它是**查询用**的派生列（`provider:native_id`），
///    `Progress` 结构体不持有它（结构体只带按集的 `key`）。
///    ⇒ `INSERT` 语句里要**显式**多写一列 `item_key`，其余 SELECT 不必带它。
const PROG_COLS: &str = "key,provider,native_id,title,cover,episode_id,episode_title,\
     position,duration,finished,updated_at";

/// `history` 的列清单 —— **唯一来源**（理由同 [`FAV_COLS`]）
///
/// ⚠️ 顺序必须与 [`row_to_history`] 的 `r.get(N)` 下标**逐一对齐**。
const HIST_COLS: &str = "key,provider,native_id,title,cover,episode_title,\
     position,duration,watched_at";

/// 追更列表的排序（**给界面看的**）
///
/// # Owner 的要求
///
/// > 而且按照最近有更新的进行一个排序才对
///
/// # 规则
///
/// ```text
/// ① 有未读的排最前（unread_count > 0）
///     —— 用户打开追更页最想看的就是"哪些更新了"
/// ② 都无未读时，按**最近检测到更新**的时间降序（last_update_at DESC）
/// ③ 再按开启追更的时间（updated_at DESC）兜底
/// ```
///
/// ⚠️ **绝不能**用 `last_checked_at` 排 —— 它每轮巡检都变，
///    顺序会自己乱跳（详见 `Favorite::last_update_at` 的说明）。
const FOLLOW_ORDER: &str = "ORDER BY (unread_count > 0) DESC, last_update_at DESC, updated_at DESC";

/// 巡检队列的排序（**给轮询用的**，与界面排序不同）
///
/// 语义：**最久没检查的排最前** —— 保证每个条目都有机会被检查到，
/// 而不是总检查最近更新的那几个（那样冷门条目永远不更新）。
const FOLLOW_CHECK_ORDER: &str = "ORDER BY last_checked_at ASC";

/// `#[serde(default = "...")]` 用的常量 true
///
/// 单独抽出来是因为 serde 的 `default = "路径"` 只接受**函数路径**，
/// 不能直接写 `true` 字面量。
///
/// ⚠️ 它只是缺省值，**不保证不变量** —— 旧格式的墓碑行会因此拿到
/// `favorited=true`，必须由 [`Normalize::normalize`] 再清成 false。
/// 详见 [`Favorite::favorited`]。
fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct Favorite {
    /// `"{provider}:{native_id}"`
    pub key: String,
    pub provider: String,
    pub native_id: String,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cover: Option<String>,
    /// 用户自己的分组（与平台的 want/watching 无关）
    #[serde(skip_serializing_if = "Option::is_none")]
    pub group_name: Option<String>,
    /// 内容类型：movie | series | variety
    pub kind: String,
    // ── 两种**互相独立**的状态 ──
    //
    // ★★★ 2026-09-20：收藏与追更彻底拆开（Owner 两次纠正）
    //
    // Owner 的原话：
    // > 收藏和追更是两个语义，我发现我现在点击收藏就会触发追更
    // > 这是两个完全不同的功能啊
    // > 收藏是仅仅收藏
    // > 而追更，是 收藏的时候是多少集，当更新的时候，
    // > 要在追更那个页面，显示出来这个更新了，
    // > 而且按照最近有更新的进行一个排序才对
    //
    // 紧接着纠正（我当时理解成"追更 ⊆ 收藏"，错了）：
    // > **追更并不代表就要收藏，这是独立的状态**
    //
    // # 正确的模型（四个组合都合法）
    //
    // ```text
    // favorited  following   含义
    //    ✅         ❌       只是收藏了，不关心更新
    //    ❌         ✅       ★ 只追更，不收藏（"我在等它更新"）
    //    ✅         ✅       既收藏又追更
    //    ❌         ❌       行已无用 → deleted=1（墓碑）
    // ```
    //
    // # 为什么必须新增 `favorited` 字段
    //
    // 原先用 `deleted` **同时**表达"取消收藏"与"行已删除"两件事 ——
    // 于是取消收藏必然把追更一起杀掉（`list_following` 要过滤 deleted=0）。
    // 拆开后：
    // ```text
    // favorited  是否在收藏列表里
    // following  是否在追更列表里
    // deleted    ★ 只表示"这一行两个状态都没了，可以当墓碑"
    // ```
    /// 是否在**收藏列表**里（与追更独立）
    ///
    /// ★ `#[serde(default)]` 是**必须的**（2026-09-21 实测补上）：
    ///   这个字段是后加的，而它要反序列化的对象**不只是本地库**，
    ///   还有云盘上 `data/favorites.jsonl` 与备份 zip 里**升级前写下的旧行**。
    ///   没有 default 时旧行会直接解析失败 —— 实测
    ///   `jsonl_ignores_blank_lines` 报
    ///   `JSONL 全部 1 行都无法解析，可能不是本应用的备份`，
    ///   而该报错会让**整份远端同步中断**（`parse_jsonl` 的错误向上传播，
    ///   见 `sync_favorites` 与 `put_with_remerge`）。
    ///
    /// ⚠️ 缺省值取 `true`，但**光靠它不够** —— 必须配合 [`Normalize`]：
    /// ```text
    /// 旧行两类          缺省成     normalize 后
    /// deleted=0         true      true    ← 可见收藏，保留
    /// deleted=1         true  ✗   false   ← 墓碑，必须清掉
    /// ```
    /// 若缺省成 `false`，可见收藏会变成「行还活着但不在收藏列表里」，
    /// 用户的收藏会**在界面上凭空消失**；
    /// 若只有 `true` 而没有 normalize，墓碑会变成
    /// `favorited=1, deleted=1`，而 [`Self::list_favorites`] 只按
    /// `favorited=1` 过滤（**不带 deleted 条件**）——
    /// 于是**用户删掉的收藏会重新出现**（同时违反本文件反复声明的不变量
    /// `deleted=1 ⇔ !favorited && !following`）。
    #[serde(default = "default_true")]
    pub favorited: bool,
    /// 是否在**追更列表**里（与收藏独立）
    pub following: bool,
    /// 最近一次已知的集数 —— **开启追更时记下基准**，之后由检查更新
    ///
    /// ⚠️ 语义是"用户上次看到的集数"（基准），不是"最新的集数"。
    ///    新增集数 = 平台当前集数 − 这个值。
    pub last_episode_count: u32,
    /// 上次见到的最新集标题
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_episode_title: Option<String>,
    /// ★ 未读更新数（新集数 - 上次已读）
    pub unread_count: u32,
    /*
     * ★★ 两个时间字段，**用途不同，不能混用**（2026-09-20 新增后者）
     *
     * ```text
     * last_checked_at  最近一次"检查"的时间 —— 轮询队列用（最久没查的优先）
     * last_update_at   ★ 最近一次"检测到更新"的时间 —— 界面排序用
     * ```
     *
     * ⚠️ 为什么排序不能用 `last_checked_at`：
     *    它**每轮巡检都会变**，于是追更列表的顺序会自己乱跳 ——
     *    用户刚看到的"《X》更新了"下次刷新就跑到别处去了。
     *
     *    而 `last_update_at` 只在**真有新集**时才变，
     *    所以"最近有更新的排最前"是稳定且符合直觉的。
     */
    pub last_checked_at: i64,
    /// ★ 最近一次**检测到更新**的时间（毫秒）—— 追更页排序依据
    ///
    /// 0 表示"从未检测到更新"（刚开启追更、或一直没更新）。
    /// 排序时这些排在**有更新的之后**，再按开启时间兜底。
    ///
    /// ★ `#[serde(default)]` 同样是必须的 —— 理由同 [`Self::favorited`]：
    ///   旧 JSONL / 旧备份里没有这个字段。缺省 0 正好是
    ///   "从未检测到更新"的既有语义，排序时会自然沉到后面。
    #[serde(default)]
    pub last_update_at: i64,
    /// 备注
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    /// 创建时间（毫秒）
    pub created_at: i64,
    /// 更新时间（毫秒）—— LWW 依据
    pub updated_at: i64,
    /// ★ 墓碑：删除不真删，否则会被其他设备的旧数据复活
    pub deleted: bool,
}

/**
 * 反序列化后强制恢复 `Favorite` 的不变量
 *
 * # 为什么需要（2026-09-21 实测发现的真 bug）
 *
 * `favorited` / `last_update_at` 是**后加**的字段，而 `Favorite` 要反序列化的
 * 不只是本地库，还有**升级前**写到云盘 `data/favorites.jsonl` 与备份 zip 里的旧行。
 * 给它们加 `#[serde(default)]` 能让旧行解析成功（否则整份同步中断），
 * 但**缺省值对墓碑是错的**：
 *
 * ```text
 * 旧行              serde 缺省     本函数修正后
 * deleted=0        favorited=true   favorited=true    ← 正确
 * deleted=1        favorited=true   favorited=false   ★ 必须清掉
 * ```
 *
 * 若不清掉，墓碑会落成 `favorited=1, deleted=1`，而
 * [`Db::list_favorites`] **只按 `favorited=1` 过滤**（不带 `deleted` 条件），
 * 于是**用户删掉的收藏会重新出现在列表里** —— 正是墓碑机制要防的事。
 *
 * # 为什么放在反序列化而不是各个写入点
 *
 * 写入点有 4 处（`sync_favorites` 的两条分支、`put_with_remerge` 的回调、
 * `follow.rs` 的巡检），**漏一个就复现**。放在这里一次兜住所有入口，
 * 与 `MediaId` 手写 `Serialize` 锁定契约是同一个思路：
 * **把不变量钉在类型边界上，而不是指望每个调用方记得**。
 */
pub trait Normalize {
    /// 修正反序列化后可能违反的不变量（就地修改）
    fn normalize(&mut self);
}

impl Normalize for Favorite {
    fn normalize(&mut self) {
        if self.deleted {
            /*
             * 墓碑：两个"在列表里"的状态都必须为假。
             *
             * `unread_count` 一并清零 —— 墓碑不该带着未读角标，
             * 这与数据库迁移里的回填口径一致（见 `Db::migrate`）。
             */
            self.favorited = false;
            self.following = false;
            self.unread_count = 0;
        } else if !self.favorited && !self.following {
            /*
             * 两个状态都为假、又不是墓碑 → 这一行没有任何意义。
             *
             * ⚠️ 这里**不能**自作主张翻成 favorited=true：
             *    那会把"只追更不收藏"以外的未知状态猜成收藏。
             *    只把 deleted 补上，语义与 `tombstone_favorite` 一致。
             */
            self.deleted = true;
        }
    }
}

/// `Progress` 没有后加的字段，无需修正 —— 但要让 `parse_jsonl` 的泛型约束成立
impl Normalize for Progress {
    fn normalize(&mut self) {}
}

/// 观看进度
///
/// # ★★★ 主键口径（2026-10-12 由「按作品」改成「**按集**」）
///
/// ```text
/// 老：key = "provider:native_id"              一个作品**一行** ⇒ 换集就覆盖
/// 新：key = "provider:native_id:episode_id"   一个作品**每集一行**
///     （episode_id 为 null 时空串哨兵 —— 见 `progress_key`）
/// ```
/// 另存一列 `item_key`（= `provider:native_id`，**非唯一**，有索引）用于
/// 「按作品」维度的查询（续播入口 [`Db::get_progress`]、换源 `repoint_item`）。
///
/// ⚠️ `key` 仍然**保留**（不是冗余可删的）：它是**这一行**的身份，
///    同步/备份的 jsonl 也带着它；但它**只能由 [`progress_key`] 一处生成** ——
///    写库时由 `upsert_progress` **从三列重新推出**，不信任调用方传进来的值。
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct Progress {
    /// ★ 按集主键 `provider:native_id:episode_id`（空串哨兵）—— **唯一**
    pub key: String,
    pub provider: String,
    pub native_id: String,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cover: Option<String>,
    /// 剧集 id（点播单集时为 None）
    #[serde(skip_serializing_if = "Option::is_none")]
    pub episode_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub episode_title: Option<String>,
    /// 播放位置（秒）
    pub position: u64,
    /// 总时长（秒）
    pub duration: u64,
    /// 是否已看完
    pub finished: bool,
    pub updated_at: i64,
}

/// 追更巡检结果的最小列集合 —— 仅用于 `Db::apply_follow_check` 在锁内局部 UPDATE，
/// 避免跨网络 `.await` 后整行 `upsert_favorite` 覆写并发修改的 `favorited`/`following`/`deleted`。
#[derive(Debug, Clone)]
pub struct FollowCheckUpdate {
    pub last_episode_count: u32,
    pub last_episode_title: Option<String>,
    pub unread_count: u32,
    pub last_checked_at: i64,
    pub last_update_at: i64,
    pub updated_at: i64,
}

/// 跨设备同步墓碑（存储于独立表 `sync_tombstones`，记录换源迁移或清空历史产生的删除键）
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SyncTombstone {
    pub plane: String,
    pub key: String,
    pub provider: String,
    pub native_id: String,
    pub episode_id: Option<String>,
    pub deleted_at: i64,
}

/// 观看历史（我们自己的，独立平面）
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct HistoryEntry {
    pub key: String,
    pub provider: String,
    pub native_id: String,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cover: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub episode_title: Option<String>,
    pub position: u64,
    pub duration: u64,
    pub watched_at: i64,
}

/// ★★ 片头/片尾跳过点（按**作品**存）
///
/// # 为什么按作品而不是按集
///
/// 同一部剧每集的片头位置基本一致 —— 按集存会让用户每集都设一次。
///
/// # 为什么进数据库
///
/// 这是「用户数据」，应该参与云盘同步（换设备不用重设）。
/// 原先只在 localStorage，换设备就丢。
///
/// ══════════════════════════════════════════════════════════════════════
/// ★★★ 2026-09-19 改成**区间**语义（Owner 给了参照图）
/// ══════════════════════════════════════════════════════════════════════
///
/// Owner 原话：
/// > 设置片头片尾应该是独立的…点击后如图，
/// > 是可以配置**开始是从 xx 秒开始 xx 秒跳转**的，结尾也是一样，
/// > 不是简单粗暴设置个片头的时间、片尾的时间就结束了。
///
/// 参照图（某播放器的「设置片头片尾」弹窗）：
/// ```text
/// 片头时长37秒，片尾时长35秒
/// [============|———————————————|=============]
/// 片头 00:00:12 - 00:00:49          01:44:12 - 01:44:47 片尾
/// 仅针对同一文件夹选集生效
///                            [重置]  [确认设置]
/// ```
///
/// ## 我上一版错在哪
///
/// 只存了 `intro_end` / `outro_start` 两个**单点** ——
/// 那只能表达"从这里开始跳"，表达不了"**哪一段**是片头"。
/// 用户看不到"片头从 12 秒到 49 秒"这个区间，
/// 也就无法判断设得对不对（参照图里那个蓝色区间块就是给人看的）。
///
/// ## 现在的语义
///
/// | 字段 | 含义 | 播放时的行为 |
/// |---|---|---|
/// | `intro_start` / `intro_end` | 片头**区间** | 播到 `intro_start` → 跳到 `intro_end` |
/// | `outro_start` / `outro_end` | 片尾**区间** | 播到 `outro_start` → 跳到 `outro_end` |
///
/// ⚠️ 兼容旧数据：上一版只写了 `intro_end`（单点）。
///    读出来时若 `intro_start` 为空，视为 `0`（从开头就是片头）——
///    那正是旧版本的隐含语义。
/// 一段可跳区间（秒，半开 `[start, end)`）—— 目前用于中插广告
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct SkipSpan {
    pub start: u64,
    pub end: u64,
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct SkipMarker {
    /// `provider:native_id`
    pub key: String,
    pub provider: String,
    pub native_id: String,
    pub title: String,
    /// 片头**开始**位置（秒）。`None` = 未设置
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub intro_start: Option<u64>,
    /// 片头**结束**位置（秒）—— 播到这里就跳过去
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub intro_end: Option<u64>,
    /// 片尾**开始**位置（秒）—— 播到这里就跳
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub outro_start: Option<u64>,
    /// 片尾**结束**位置（秒）。`None` = 跳到视频结尾
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub outro_end: Option<u64>,
    /// 中插广告区间（秒，**半开** `[start, end)`）
    ///
    /// # 为什么单独一个字段而不是挤进 intro/outro
    /// `intro_*` / `outro_*` 各只有一对边界，**表达不了"片中间有 N 段"**。
    /// 旧数据没有这个键 ⇒ `#[serde(default)]` 反序列化成空数组，**不会炸**（有往返测试钉住）。
    /// 排序按起点升序；空数组时不序列化（旧客户端看到的是"没有这个键"，与旧行为一致）。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub midrolls: Vec<SkipSpan>,

    /// 本作品是否启用自动跳过。`None` = 跟随全局开关
    #[serde(skip_serializing_if = "Option::is_none")]
    pub auto_skip: Option<bool>,
    pub updated_at: i64,
}

/// 每条目「记忆式」跳过（T7，对标参考 APK 的 `History.opening/ending`）
///
/// # 与 [`SkipMarker`]（声明式）的关系
/// ```text
/// 两层独立存储、字段级 fallback：声明 > 记忆（见 [`merge_skip`]）。
/// 声明 = 用户/内容方明确设过的场景表；记忆 = 从用户 seek 行为推断的片头终点。
/// ```
/// 一期只写 `intro_end`（片尾推理被砍，见建表注释）；outro 列为二期保留。
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct SkipMemory {
    /// `provider:native_id`（与 skip_markers 同键）
    pub key: String,
    pub provider: String,
    pub native_id: String,
    pub title: String,
    /// 记忆的片头**结束**位置（秒），起点固定 0。`None` = 未记
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub intro_end: Option<u64>,
    /// 记忆的片尾**开始**位置（秒）。一期恒空
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub outro_start: Option<u64>,
    pub updated_at: i64,
}

/// 声明式 ⊕ 记忆式：**字段级 fallback，声明优先**（T7 设计批复）
///
/// ```text
/// effective.intro_end   = 声明.intro_end   ?? 记忆.intro_end
/// effective.outro_start = 声明.outro_start ?? 记忆.outro_start
/// ```
/// 声明只设了一个字段时，另一字段仍可用记忆；记忆行不存在时原样返回声明。
/// ⚠️ 消费方只有 `get_effective_skip_marker`（播放页读取）——
/// `get_skip_marker`（跳过弹窗草稿预填）**绝不能**走这里，
/// 否则弹窗把记忆当声明展示 = 静默改用户数据。
pub fn merge_skip(declared: Option<SkipMarker>, memory: Option<SkipMemory>) -> Option<SkipMarker> {
    let mem = match memory {
        Some(m) => m,
        // 没有记忆 ⇒ 声明原样（含 None ⇒ None，行为与 T7 之前逐字节相同）
        None => return declared,
    };
    Some(match declared {
        Some(mut d) => {
            if d.intro_end.is_none() {
                d.intro_end = mem.intro_end;
            }
            if d.outro_start.is_none() {
                d.outro_start = mem.outro_start;
            }
            d
        }
        None => SkipMarker {
            key: mem.key,
            provider: mem.provider,
            native_id: mem.native_id,
            title: mem.title,
            // 记忆片头是单点语义（参考 opening）：起点固定 0。
            // intro_end 也为空时不给起点（否则 windowsOf 拿到 [0, 无) 这种残区间）
            intro_start: if mem.intro_end.is_some() { Some(0) } else { None },
            intro_end: mem.intro_end,
            outro_start: mem.outro_start,
            outro_end: None,
            midrolls: Vec::new(),
            auto_skip: None,
            updated_at: mem.updated_at,
        },
    })
}

/// 追更检查结果
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct UpdateInfo {
    pub key: String,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cover: Option<String>,
    pub provider: String,
    /// 之前记录的集数
    pub old_count: u32,
    /// 现在检测到的集数
    pub new_count: u32,
    /// 新增集数
    pub added: u32,
    /// 最新一集标题
    #[serde(skip_serializing_if = "Option::is_none")]
    pub latest_title: Option<String>,
}

/// 本地数据库
/// 中插区间的**并集**（换源迁移用）：按起点排序 + 完全相同的去重
///
/// 为什么不"取其一"：中插是**多段**，取其一等于静默丢掉另一侧用户标过的广告。
fn merge_spans(a: &[SkipSpan], b: &[SkipSpan]) -> Vec<SkipSpan> {
    let mut v: Vec<SkipSpan> = a.iter().chain(b.iter()).cloned().collect();
    v.sort_by_key(|s| (s.start, s.end));
    v.dedup_by_key(|s| (s.start, s.end));
    v
}

/// 批量备份导入的统计结果（供 `commands_backup::backup_import_sync` 汇总）
#[derive(Debug, Default)]
pub struct BackupWatchImportStats {
    pub favorites_added: usize,
    pub favorites_updated: usize,
    pub following_added: usize,
    pub progress_updated: usize,
    pub history_added: usize,
    pub skip_updated: usize,
    pub skipped: Vec<String>,
}

pub struct Db {
    conn: Arc<Mutex<Connection>>,
}

impl Drop for Db {
    fn drop(&mut self) {
        if Arc::strong_count(&self.conn) == 1 {
            if let Ok(conn) = self.conn.lock() {
                let _ = conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
            }
        }
    }
}

impl Db {
    /// 打开（或创建）数据库
    pub fn open(path: impl AsRef<Path>) -> Result<Self, String> {
        let conn = Connection::open(path).map_err(|e| format!("打开数据库失败: {e}"))?;
        let db = Self {
            conn: Arc::new(Mutex::new(conn)),
        };
        db.migrate()?;
        Ok(db)
    }

    /// 内存库（测试用）
    pub fn in_memory() -> Result<Self, String> {
        let conn = Connection::open_in_memory().map_err(|e| format!("建库失败: {e}"))?;
        let db = Self {
            conn: Arc::new(Mutex::new(conn)),
        };
        db.migrate()?;
        Ok(db)
    }

    fn migrate(&self) -> Result<(), String> {
        let conn = self.conn.lock().unwrap();
        conn.execute_batch(
            r#"
            PRAGMA busy_timeout = 5000;
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA wal_autocheckpoint = 200;
            PRAGMA journal_size_limit = 1048576;
            PRAGMA foreign_keys = ON;

            -- 收藏 + 追更（独立平面）
            CREATE TABLE IF NOT EXISTS favorites (
                key                 TEXT PRIMARY KEY,
                provider            TEXT NOT NULL,
                native_id           TEXT NOT NULL,
                title               TEXT NOT NULL,
                cover               TEXT,
                group_name          TEXT,
                kind                TEXT NOT NULL DEFAULT 'series',
                -- ★ 两个独立状态（2026-09-20 拆开，原先只有 following）
                favorited           INTEGER NOT NULL DEFAULT 1,
                following           INTEGER NOT NULL DEFAULT 0,
                last_episode_count  INTEGER NOT NULL DEFAULT 0,
                last_episode_title  TEXT,
                unread_count        INTEGER NOT NULL DEFAULT 0,
                last_checked_at     INTEGER NOT NULL DEFAULT 0,
                -- ★ 最近一次"检测到更新"的时间（界面排序用，与 last_checked_at 不同）
                last_update_at      INTEGER NOT NULL DEFAULT 0,
                note                TEXT,
                created_at          INTEGER NOT NULL,
                updated_at          INTEGER NOT NULL,
                deleted             INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS idx_fav_updated ON favorites(updated_at);
            CREATE INDEX IF NOT EXISTS idx_fav_following ON favorites(following, deleted);

            -- 观看进度（独立平面）
            --
            -- ★★★ 2026-10-12：主键从「**按作品**」改成「**按集**」
            --
            -- # 为什么要改（Owner 报的场景，老口径做不到）
            --
            -- > 如果第3集我看过了,时间是22分钟,我看到20分钟,然后我又从第2集看,
            -- > 正好第二集结束自动切换到下一集,那么第三集应该从头播放
            -- > 或者 有个提示从头播放
            --
            -- 老口径 `key = "provider:native_id"`（PRIMARY KEY）⇒ 一个作品**只有一行**
            -- ⇒ 换集就覆盖 ⇒ 第3集看到 20 分钟的记录会被第2集顶掉 ⇒ 上面的场景
            -- 根本表达不出来。实测用户真实库 52 行，每作品恰好一行。
            --
            -- # 新口径
            --
            -- ```text
            -- key        = "provider:native_id:episode_id"（episode_id 为 null 时空串）
            -- item_key   = "provider:native_id"（**非唯一**，作品维度查询用）
            -- ```
            -- ⚠️ `key` **保留**（不是冗余可删）：它是这一行的身份，同步 jsonl 也带它。
            --    但只有一处生成它 —— `upsert_progress` 从三列**重新推出**（见 `progress_key`）。
            --
            -- ⚠️ `item_key` 列是**新增**的：`get_progress_for_item`（续播）、
            --    `repoint_item`（换源）都按作品维度查，逐行解析 key 太脆且慢。
            CREATE TABLE IF NOT EXISTS progress (
                key             TEXT PRIMARY KEY,   -- provider:native_id:episode_id（空串哨兵）
                item_key        TEXT NOT NULL,       -- provider:native_id（非唯一）
                provider        TEXT NOT NULL,
                native_id       TEXT NOT NULL,
                title           TEXT NOT NULL,
                cover           TEXT,
                episode_id      TEXT,
                episode_title   TEXT,
                position        INTEGER NOT NULL DEFAULT 0,
                duration        INTEGER NOT NULL DEFAULT 0,
                finished        INTEGER NOT NULL DEFAULT 0,
                updated_at      INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_prog_updated ON progress(updated_at DESC);
            -- ⚠️ `idx_prog_item`（作品维度索引）**不在这里建**：
            --    老库此刻的 progress 还是旧结构（**没有 item_key 列**），
            --    在这里 CREATE INDEX 会因"no such column"报错。
            --    ⇒ 统一挪到 `migrate()` 末尾、迁移完成**之后**再建
            --    （新库 / 老库迁移后都走那一处，只一处真相）。

            -- 观看历史（独立平面，我们自己的）
            CREATE TABLE IF NOT EXISTS history (
                key             TEXT PRIMARY KEY,
                provider        TEXT NOT NULL,
                native_id       TEXT NOT NULL,
                title           TEXT NOT NULL,
                cover           TEXT,
                episode_title   TEXT,
                position        INTEGER NOT NULL DEFAULT 0,
                duration        INTEGER NOT NULL DEFAULT 0,
                watched_at      INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_hist_time ON history(watched_at DESC);
            CREATE INDEX IF NOT EXISTS idx_hist_item ON history(provider, native_id);

            -- 平台自带历史的备份镜像（备份平面，只读）
            CREATE TABLE IF NOT EXISTS platform_history (
                key             TEXT PRIMARY KEY,
                provider        TEXT NOT NULL,
                native_id       TEXT NOT NULL,
                title           TEXT NOT NULL,
                cover           TEXT,
                episode_title   TEXT,
                position        INTEGER NOT NULL DEFAULT 0,
                duration        INTEGER NOT NULL DEFAULT 0,
                platform_time   INTEGER NOT NULL,
                captured_at     INTEGER NOT NULL,
                device_id       TEXT NOT NULL DEFAULT ''
            );
            CREATE INDEX IF NOT EXISTS idx_phist_provider ON platform_history(provider, platform_time DESC);

            -- 同步元数据（LWW 水位）
            CREATE TABLE IF NOT EXISTS sync_meta (
                k TEXT PRIMARY KEY,
                v TEXT NOT NULL
            );

            -- 同步删除墓碑（用于换源迁移 / 清空历史后的跨设备防复活，不污染本地业务表）
            CREATE TABLE IF NOT EXISTS sync_tombstones (
                plane      TEXT NOT NULL,
                key        TEXT NOT NULL,
                provider   TEXT NOT NULL DEFAULT '',
                native_id  TEXT NOT NULL DEFAULT '',
                episode_id TEXT,
                deleted_at INTEGER NOT NULL,
                PRIMARY KEY (plane, key)
            );

            -- ★★ 片头/片尾跳过点（按**作品**存，不是按集）
            --
            -- 为什么按作品：同一部剧每集的片头位置基本一致，
            -- 按集存会让用户每集都要设一次。
            --
            -- 为什么进数据库而不是 localStorage：
            -- 这两个值属于「用户数据」，应该参与云盘同步 ——
            -- 换设备后不该重新设一遍。见 sync/mod.rs 的独立平面说明。
            --
            -- ★★★ 2026-09-19：改成**区间**语义（Owner 给了参照图）
            --
            -- 参照图里是 `片头 00:00:12 - 00:00:49` —— **两个端点**。
            -- 我上一版只存了"片头结束位置"一个点，表达不了那个区间，
            -- 用户也就看不到"片头到底是从哪到哪"。
            CREATE TABLE IF NOT EXISTS skip_markers (
                key         TEXT PRIMARY KEY,   -- provider:native_id
                provider    TEXT NOT NULL,
                native_id   TEXT NOT NULL,
                title       TEXT NOT NULL DEFAULT '',
                -- 片头**区间**：播到 intro_start → 跳到 intro_end
                intro_start INTEGER,
                intro_end   INTEGER,
                -- 片尾**区间**：播到 outro_start → 跳到 outro_end
                outro_start INTEGER,
                outro_end   INTEGER,
                -- 本作品是否启用自动跳过（NULL = 跟随全局开关）
                auto_skip   INTEGER,
                updated_at  INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_skip_updated ON skip_markers(updated_at DESC);

            -- ★★ T7：每条目「记忆式」跳过层（对标参考 APK 的 History.opening/ending）
            --
            -- 为什么单独一张表而不是给 skip_markers 加列：
            -- `list_skip_markers` / 设置页「N 个作品已设置」数的是**声明**，
            -- 记忆行混进去会把"没人声明过的作品"也数出来（静默改用户数据的观感）。
            --
            -- 一期只有 intro_end 会写（片尾推理被 Owner/Lead 砍掉：
            -- 片尾误记的代价是静默吃掉结局）；outro_start 列保留给二期，免迁移。
            CREATE TABLE IF NOT EXISTS skip_memory (
                key         TEXT PRIMARY KEY,   -- provider:native_id（与 skip_markers 同键）
                provider    TEXT NOT NULL,
                native_id   TEXT NOT NULL,
                title       TEXT NOT NULL DEFAULT '',
                -- 记忆的片头**结束**位置（秒）。起点固定 0（参考 opening 的单点语义）
                intro_end   INTEGER,
                -- 记忆的片尾**开始**位置（秒）。一期恒空
                outro_start INTEGER,
                updated_at  INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_skip_memory_updated ON skip_memory(updated_at DESC);
            "#,
        )
        .map_err(|e| format!("建表失败: {e}"))?;

        /*
         * ★ 老库补列（`CREATE TABLE IF NOT EXISTS` 不会给已存在的表加列）
         *
         * ⚠️ SQLite 没有 `ADD COLUMN IF NOT EXISTS`，重复执行会报
         *    "duplicate column name" —— 所以**必须先查 PRAGMA 再决定加不加**，
         *    不能无脑 execute 然后忽略错误（那会掩盖真正的错误）。
         */
        let columns_of = |table: &str| -> Result<Vec<String>, String> {
            let mut stmt = conn
                .prepare(&format!("PRAGMA table_info({table})"))
                .map_err(|e| format!("读取 {table} 表结构失败: {e}"))?;
            let rows = stmt
                .query_map([], |r| r.get::<_, String>(1))
                .map_err(|e| e.to_string())?;
            Ok(rows.filter_map(|r| r.ok()).collect())
        };

        let existing = columns_of("skip_markers")?;
        for col in ["intro_start", "outro_end"] {
            if !existing.iter().any(|c| c == col) {
                conn.execute(
                    &format!("ALTER TABLE skip_markers ADD COLUMN {col} INTEGER"),
                    [],
                )
                .map_err(|e| format!("补列 {col} 失败: {e}"))?;
                log::info!("skip_markers 已补列 {col}");
            }
        }
        /*
         * ★★ 2026-10-26：中插区间 `midrolls` 落库（**TEXT 存 JSON 数组**）
         *
         * # 为什么是 TEXT 不是多列
         * 中插是 **N 段**区间（`[(600,660),(1200,1260),…]`），列表达不了变长；
         * 拆 `midroll_1_start/…` 会写死上限，用户加第 4 段就没地方放。
         * ⇒ 存 JSON 字符串，读的时候 `serde_json` 解析。
         *
         * # 为什么不用动 schema 版本
         * 本库的迁移是"按列存在性补列"（上面那个 for 就是先例），
         * 没有 `user_version` 版本机 ⇒ 加列即可，老库打开时自动补。
         */
        if !existing.iter().any(|c| c == "midrolls") {
            conn.execute(
                "ALTER TABLE skip_markers ADD COLUMN midrolls TEXT",
                [],
            )
            .map_err(|e| format!("补列 midrolls 失败: {e}"))?;
            log::info!("skip_markers 已补列 midrolls（TEXT/JSON）");
        }

        /*
         * ★★ favorites 补 `last_update_at`（2026-09-20）
         *
         * 为「追更页按最近有更新排序」而加。老库里的值默认 0
         * （表示"从未检测到更新"）—— 排序时会排在**有更新的之后**，
         * 这是合理的老数据语义：既然没记过，就当没更新过。
         */
        let fav_cols = columns_of("favorites")?;
        if !fav_cols.iter().any(|c| c == "last_update_at") {
            conn.execute(
                "ALTER TABLE favorites ADD COLUMN last_update_at INTEGER NOT NULL DEFAULT 0",
                [],
            )
            .map_err(|e| format!("favorites 补列 last_update_at 失败: {e}"))?;
            log::info!("favorites 已补列 last_update_at");
        }

        /*
         * ★★ favorites 补 `favorited`（2026-09-20）
         *
         * # 为什么需要（Owner 的第二次纠正）
         *
         * > 追更并不代表就要收藏，这是独立的状态
         *
         * 原先 `deleted` 一个字段同时表达"取消收藏"与"行已删除"，
         * 导致「取消收藏」必然杀掉追更。拆出 `favorited` 后两者独立。
         *
         * # 回填规则（老数据的语义翻译）
         *
         * ```text
         * deleted=0  → favorited=1   可见的收藏，当然在收藏列表里
         * deleted=1  → favorited=0   墓碑，当作已取消收藏
         * ```
         *
         * ⚠️ 默认值给 1 是有意的：`ALTER TABLE ADD COLUMN ... DEFAULT 1`
         *    会把**已有行**也填成 1，正好符合 `deleted=0` 那批的语义；
         *    然后立刻用一条 UPDATE 把墓碑修正成 0。
         *    这样两步后老库的 (favorited, following) 组合与原来一致。
         */
        if !fav_cols.iter().any(|c| c == "favorited") {
            conn.execute(
                "ALTER TABLE favorites ADD COLUMN favorited INTEGER NOT NULL DEFAULT 1",
                [],
            )
            .map_err(|e| format!("favorites 补列 favorited 失败: {e}"))?;

            /*
             * ── 回填（把老数据翻译成新模型）──
             *
             * # 老数据的实际形态（迁移前实测）
             *
             * ```text
             * deleted=0                    → 可见的收藏
             * deleted=1, following=0       → 干净的墓碑
             * deleted=1, following=1       ★ 不一致：墓碑但 following 还留着
             * ```
             *
             * 第三种是**老代码留下的脏数据**：老版 `tombstone` 只写
             * `deleted=1`，**没有清 following**；而 `list_following`
             * 过滤 `deleted=0`，所以那个 following 永远看不到 ——
             * 它一直是"隐形"的。
             *
             * # 翻译规则：以**老模型下可观测的行为**为准
             *
             * ```text
             * 老：favorited 看 deleted        新：favorited = (deleted=0)
             * 老：追更列表 = deleted=0 AND following=1
             * 新：追更列表 = deleted=0 AND following=1   ← 保持同一个 WHERE
             * ```
             *
             * 所以对 `deleted=1` 的行**把 following 也清成 0**：
             * ```text
             * ① 保证新不变量成立：deleted=1 ⇔ !favorited && !following
             * ② 避免一个隐患：那些行若被"重新收藏"复活，
             *    favorited 变 1、following 仍是 1 →
             *    ★ 会**突然出现在追更列表**里，而用户从没做过这个操作
             * ```
             */
            conn.execute(
                "UPDATE favorites SET favorited = 0, following = 0, unread_count = 0 \
                 WHERE deleted = 1",
                [],
            )
            .map_err(|e| format!("回填 favorited 失败: {e}"))?;
            log::info!("favorites 已补列 favorited，并按 deleted 回填（含清理脏 following）");
        }

        /*
         * ★ 不变量修复（每次启动都跑，幂等）
         *
         * 新模型的硬性不变量：
         * ```text
         * deleted=1  ⇔  !favorited && !following
         * ```
         *
         * 为什么要单独跑一次（而不是只在补列时做）：
         * 补列只发生**一次**，但老库里的脏数据（`deleted=1, following=1`）
         * 在那之前就存在了；而且万一将来某个分支又写出不一致的行，
         * 这里能兜住。
         *
         * ⚠️ 只修**违反不变量**的行，不碰任何合法行 —— 所以幂等且无害。
         */
        let fixed = conn
            .execute(
                "UPDATE favorites SET following=0, unread_count=0 \
                 WHERE deleted=1 AND following=1",
                [],
            )
            .map_err(|e| format!("修复 favorites 不变量失败: {e}"))?;
        if fixed > 0 {
            log::info!("favorites 修复了 {fixed} 行不一致（墓碑却还开着追更）");
        }

        /*
         * ════════════════════════════════════════════════════════════════
         * ★★★ progress 主键迁移：按作品 → **按集**（2026-10-12）
         * ════════════════════════════════════════════════════════════════
         *
         * # 为什么必须重建表
         *
         * ```text
         * SQLite **不支持** ALTER TABLE ... 改 PRIMARY KEY。
         * 要把 key 的口径从 "provider:native_id" 换成
         * "provider:native_id:episode_id"，只能：
         *   建新表 → 搬数据 → 丢旧表 → 改名
         * ```
         *
         * # 幂等性（两种情况都会走进来，都必须正确）
         *
         * ```text
         * ① 老库：progress 有 key 但**没有** item_key 列 ⇒ 走迁移
         * ② 新库 / 已迁移过的库：CREATE TABLE IF NOT EXISTS 已建好新表
         *    （含 item_key）⇒ **跳过**，什么都不做
         * ```
         * 判据就是 `PRAGMA table_info(progress)` 里有没有 `item_key`
         * —— 与上面 skip_markers / favorites 补列用的是同一套手法。
         *
         * # key 回填
         *
         * ```text
         * 老 key = provider:native_id
         * 新 key = provider:native_id || ':' || COALESCE(episode_id, '')
         * ⇒ episode_id 为 NULL 的老行 ⇒ "provider:native_id:"（空串哨兵）
         * ```
         * ★ 老库里每个 (provider,native_id) **恰好一行**（老 key 是主键）
         *   ⇒ 迁移**不可能**产生键冲突 ⇒ 迁移前后**行数不变**（由测试钉死）。
         *
         * # 备份
         *
         * 迁移前把 `progress` 的**行数 + 全部原始行**打进日志（前缀
         * `progress 迁移`），即使出问题也能从日志回溯；行数前后相比不变
         * 也在这里 log 出来作证据。
         */
        let prog_cols = columns_of("progress")?;
        let needs_progress_migration = !prog_cols.iter().any(|c| c == "item_key");
        if needs_progress_migration {
            // ── 迁移前备份：把老行逐条落日志（可回溯）──
            let before_count: i64 = conn
                .query_row("SELECT COUNT(*) FROM progress", [], |r| r.get(0))
                .map_err(|e| format!("progress 迁移：迁移前统计行数失败: {e}"))?;
            {
                let mut stmt = conn
                    .prepare(
                        "SELECT key,provider,native_id,title,episode_id,position,duration,\
                         finished,updated_at FROM progress",
                    )
                    .map_err(|e| format!("progress 迁移：读取备份失败: {e}"))?;
                let rows = stmt
                    .query_map([], |r| {
                        Ok(format!(
                            "key={:?} provider={:?} native_id={:?} title={:?} \
                             episode_id={:?} pos={} dur={} finished={} updated_at={}",
                            r.get::<_, String>(0)?,
                            r.get::<_, String>(1)?,
                            r.get::<_, String>(2)?,
                            r.get::<_, String>(3)?,
                            r.get::<_, Option<String>>(4)?,
                            r.get::<_, i64>(5)?,
                            r.get::<_, i64>(6)?,
                            r.get::<_, i32>(7)?,
                            r.get::<_, i64>(8)?,
                        ))
                    })
                    .map_err(|e| format!("progress 迁移：读取备份失败: {e}"))?;
                for row in rows {
                    log::info!("progress 迁移 备份: {}", row.map_err(|e| e.to_string())?);
                }
            }

            /*
             * ⚠️ 事务包裹：建新表 / 搬数据 / 丢旧表 / 改名 —— 要么全成、要么全不。
             *    中途失败留下"半新半旧"的表是最难诊断的状态。
             * ⚠️ `unchecked_transaction` 而不是 `transaction`：本函数只借到
             *    `MutexGuard`（要 `&mut Connection`）—— 与本文件其它处同一手法。
             */
            let tx = conn
                .unchecked_transaction()
                .map_err(|e| format!("progress 迁移：开启事务失败: {e}"))?;

            /*
             * ⚠️ 下面 `SELECT` 里拼 key/item_key 的**字符串拼法**必须与
             *    `progress_key` / `item_key_of` **逐字一致**：
             * ```text
             * key      = provider || ':' || native_id || ':' || COALESCE(episode_id,'')
             * item_key = provider || ':' || native_id
             * ```
             *    这是全仓唯一一处"在 SQL 里拼键"，无法复用 Rust 函数
             *    （要一行 SQL 搞定整表搬迁）。一致性由迁移测试钉死：
             *    `progress_migration_rewrites_key_and_preserves_data` 断言
             *    迁移后的 key 逐字等于 `progress_key(...)` 的结果。
             */
            tx.execute_batch(
                r#"
                CREATE TABLE progress_new (
                    key             TEXT PRIMARY KEY,
                    item_key        TEXT NOT NULL,
                    provider        TEXT NOT NULL,
                    native_id       TEXT NOT NULL,
                    title           TEXT NOT NULL,
                    cover           TEXT,
                    episode_id      TEXT,
                    episode_title   TEXT,
                    position        INTEGER NOT NULL DEFAULT 0,
                    duration        INTEGER NOT NULL DEFAULT 0,
                    finished        INTEGER NOT NULL DEFAULT 0,
                    updated_at      INTEGER NOT NULL
                );

                /*
                 * key 回填：三列拼新 key（episode_id NULL ⇒ 空串哨兵）
                 * item_key 回填：provider:native_id（按作品维度）
                 *
                 * ══════════════════════════════════════════════════════
                 * ★★★ `INSERT OR IGNORE` + `ORDER BY updated_at DESC`
                 *     —— 旧库**允许**两行拼出同一个新 key
                 * ══════════════════════════════════════════════════════
                 *
                 * 老 schema 的主键是 `key`，而老 `upsert_progress` 把调用方
                 * 传的 `p.key` **原样存**，不校验 `key == provider||':'||native_id`
                 * ⇒ 库里可能有两行 key 不同、但 (provider,native_id,episode_id)
                 * 完全相同：
                 * ```text
                 * 行 A: key="srca:3611"     provider=srca native_id=3611 ep="ep1"
                 * 行 B: key="srca-dup:9999" provider=srca native_id=3611 ep="ep1"
                 * ⇒ 两行都拼出 "srca:3611:ep1" ⇒ 主键冲突
                 * ```
                 * ★ 若用普通 `INSERT`：冲突 ⇒ 事务失败 ⇒ `Db::open` 返回 Err
                 *   ⇒ `State::new` **回退到内存库** ⇒ 用户"所有记录都没了"，
                 *   且**每次启动都重试、每次都失败**（实测报错逐字：
                 *   `UNIQUE constraint failed: progress_new.key`）。
                 *
                 * ⇒ 撞键时**保留 `updated_at` 最新的那条**：先按 updated_at
                 *   倒序插入，后面的同键行被 `OR IGNORE` 丢掉 ——
                 *   于是"先插进去的"就是最新的。与 `repoint_item` 的
                 *   "取新/取 max" 是同一条裁决。
                 * ★ 行数**允许减少**（这是预期的合并），下面按"合并了几条"
                 *   如实记录，而不再当成错误。
                 *
                 * ══════════════════════════════════════════════════════
                 * ⚠️⚠️ episode_id **不做 TRIM** —— 必须与 Rust 侧
                 *    `progress_key` 逐字一致（那边也**不 trim**，见其文档）。
                 *    SQLite 的 `TRIM(x)` 默认只去半角空格，而 Rust 的
                 *    `str::trim` 去所有 Unicode 空白 —— 两套规则永远追不平，
                 *    所以口径统一为「NULL ⇒ 空串，其余原样」。
                 *    若只在这里补 TRIM，带空白的行反而会与写入口径裂开
                 *    ⇒ 同一集在库里裂成两行（详见 `progress_key` 的文档）。
                 */
                INSERT OR IGNORE INTO progress_new
                    (key,item_key,provider,native_id,title,cover,episode_id,
                     episode_title,position,duration,finished,updated_at)
                SELECT
                    provider || ':' || native_id || ':' || COALESCE(episode_id,''),
                    provider || ':' || native_id,
                    provider, native_id, title, cover, episode_id,
                    episode_title, position, duration, finished, updated_at
                FROM progress
                ORDER BY updated_at DESC;

                DROP TABLE progress;
                ALTER TABLE progress_new RENAME TO progress;
                "#,
            )
            .map_err(|e| format!("progress 迁移：重建表失败: {e}"))?;

            // 索引随 DROP 一起没了 —— 重建（沿用原索引名，另加作品维度索引）
            tx.execute_batch(
                r#"
                CREATE INDEX IF NOT EXISTS idx_prog_updated ON progress(updated_at DESC);
                CREATE INDEX IF NOT EXISTS idx_prog_item ON progress(item_key, updated_at DESC);
                "#,
            )
            .map_err(|e| format!("progress 迁移：重建索引失败: {e}"))?;

            let after_count: i64 = tx
                .query_row("SELECT COUNT(*) FROM progress", [], |r| r.get(0))
                .map_err(|e| format!("progress 迁移：迁移后统计行数失败: {e}"))?;

            /*
             * ★★★ 校验必须在 `commit()` **之前** —— 否则校验形同虚设
             *
             * ══════════════════════════════════════════════════════════════
             * 2026-10-13 修正（CodeRabbit 在 PR #21 上点出，现场核实成立）
             * ══════════════════════════════════════════════════════════════
             *
             * 原顺序是「先 commit、再比行数」。真出现不一致时：
             * ```text
             * 第一次 open：表已经替换完、事务已提交 ⇒ 才 return Err
             * 第二次 open：`item_key` 列**已存在** ⇒ 迁移被跳过 ⇒ 静默成功
             * ```
             * ⇒ 注释写着"决不允许静默改变行数"，但用户只会在第一次启动时
             *   看到一次报错，数据**已经**被替换掉了 —— 校验等于没有。
             *
             * ★ 移到 commit 前：`return Err` 时 `tx` 被 drop，
             *   SQLite 事务**自动回滚** ⇒ 老表原样保留 ⇒ 下次启动重试。
             *
             * ⚠️ 2026-10-13 合并 PR #23 时的口径调整：判据按上面那段
             *   `INSERT OR IGNORE` 的论证走 —— 行数**变少**是**预期**的
             *   （老库两行拼出同一个新 key）⇒ 只有**变多**才是硬错误。
             *   若照抄 `before_count != after_count`，正常的键合并会被判成
             *   迁移失败 ⇒ 老库**永远打不开**（每次启动都在同一处回滚）。
             */
            if after_count > before_count {
                /*
                 * ★ 行数**变多**仍是硬错误（迁移只可能合并、不可能凭空造行）。
                 * ⚠️ 此处 `tx` 尚未 commit ⇒ 直接返回即回滚，磁盘不受影响。
                 */
                return Err(format!(
                    "progress 迁移：行数异常增加（迁移前 {before_count} / 迁移后 {after_count}）\
                     —— 迁移只可能合并重复行，不可能增加行数，请检查迁移 SQL"
                ));
            }
            if after_count < before_count {
                /*
                 * ★ 行数**变少**是**预期**的合并结果（见上面 `INSERT OR IGNORE`
                 *   的论证：老库允许两行拼出同一个新 key）。
                 *   ★ 不报错，但**不许静默** —— 如实记下合并了几条。
                 */
                log::warn!(
                    "progress 主键迁移：合并了 {} 条「新 key 相同」的旧记录\
                     （保留 updated_at 最新的那条）：{before_count} 行 → {after_count} 行",
                    before_count - after_count
                );
            }
            tx.commit()
                .map_err(|e| format!("progress 迁移：提交事务失败: {e}"))?;
            log::info!(
                "progress 主键迁移完成（按作品 → 按集）：{before_count} 行 → {after_count} 行"
            );
        }

        /*
         * ★ 作品维度索引 —— 只在这里建一次（迁移完成后）
         *
         * 新库：progress 一上来就有 item_key 列 ⇒ 直接建。
         * 老库：上面刚迁移完 ⇒ 此刻也有 item_key 列 ⇒ 能建。
         * ⚠️ **不能**放进开头那段 `execute_batch` —— 那里老库的 progress
         *    还没有 item_key 列，`CREATE INDEX` 会因 "no such column" 报错。
         * 幂等：`IF NOT EXISTS`。
         */
        conn.execute(
            "CREATE INDEX IF NOT EXISTS idx_prog_item ON progress(item_key, updated_at DESC)",
            [],
        )
        .map_err(|e| format!("建进度作品维度索引失败: {e}"))?;

        let _ = conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");

        Ok(())
    }

    // ─────────────────── 收藏 + 追更 ───────────────────

    pub fn upsert_favorite(&self, f: &Favorite) -> Result<(), String> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            r#"INSERT INTO favorites
                (key,provider,native_id,title,cover,group_name,kind,favorited,following,
                 last_episode_count,last_episode_title,unread_count,last_checked_at,
                 last_update_at,
                 note,created_at,updated_at,deleted)
               VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18)
               ON CONFLICT(key) DO UPDATE SET
                 title=excluded.title, cover=excluded.cover, group_name=excluded.group_name,
                 kind=excluded.kind, favorited=excluded.favorited,
                 following=excluded.following,
                 last_episode_count=excluded.last_episode_count,
                 last_episode_title=excluded.last_episode_title,
                 unread_count=excluded.unread_count,
                 last_checked_at=excluded.last_checked_at,
                 last_update_at=excluded.last_update_at,
                 note=excluded.note, updated_at=excluded.updated_at, deleted=excluded.deleted"#,
            params![
                f.key, f.provider, f.native_id, f.title, f.cover, f.group_name, f.kind,
                f.favorited as i32, f.following as i32,
                f.last_episode_count, f.last_episode_title,
                f.unread_count, f.last_checked_at, f.last_update_at,
                f.note, f.created_at, f.updated_at,
                f.deleted as i32
            ],
        )
        .map_err(|e| format!("写入收藏失败: {e}"))?;
        if !f.deleted {
            let _ = conn.execute(
                "DELETE FROM sync_tombstones WHERE plane='favorites' AND key=?1",
                params![f.key],
            );
        }
        Ok(())
    }

    /// 单事务批量导入备份的观影与跳过点数据（favorites / following / progress / history / skip_markers）。
    ///
    /// 使用预编译 `INSERT ... ON CONFLICT(...) DO UPDATE ... WHERE excluded.updated_at > ...`
    /// 消除逐条 SELECT + 独立事务 fsync，同时保留老格式 `progress_key` 重建、本机分组/备注保留与墓碑清理语义。
    pub fn import_backup_watch_data(
        &self,
        favorites: &[Favorite],
        following: &[Favorite],
        progress: &[Progress],
        history: &[HistoryEntry],
        skip_markers: &[SkipMarker],
    ) -> Result<BackupWatchImportStats, String> {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn
            .transaction()
            .map_err(|e| format!("开启备份导入事务失败: {e}"))?;
        let mut stats = BackupWatchImportStats::default();

        // ── ① 收藏 / 追更 ──
        if !favorites.is_empty() || !following.is_empty() {
            let mut existing_favs: std::collections::HashSet<String> = {
                let mut q = tx
                    .prepare("SELECT key FROM favorites")
                    .map_err(|e| format!("查询已有收藏键失败: {e}"))?;
                let rows = q
                    .query_map([], |r| r.get::<_, String>(0))
                    .map_err(|e| format!("读取已有收藏键失败: {e}"))?;
                rows.collect::<Result<_, _>>()
                    .map_err(|e| format!("收集已有收藏键失败: {e}"))?
            };
            let mut upsert_fav = tx
                .prepare(
                    r#"INSERT INTO favorites
                        (key,provider,native_id,title,cover,group_name,kind,favorited,following,
                         last_episode_count,last_episode_title,unread_count,last_checked_at,
                         last_update_at,note,created_at,updated_at,deleted)
                       VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18)
                       ON CONFLICT(key) DO UPDATE SET
                         title=excluded.title,
                         cover=excluded.cover,
                         group_name=COALESCE(excluded.group_name, favorites.group_name),
                         kind=excluded.kind,
                         favorited=excluded.favorited,
                         following=excluded.following,
                         last_episode_count=excluded.last_episode_count,
                         last_episode_title=excluded.last_episode_title,
                         unread_count=excluded.unread_count,
                         last_checked_at=excluded.last_checked_at,
                         last_update_at=excluded.last_update_at,
                         note=COALESCE(excluded.note, favorites.note),
                         updated_at=excluded.updated_at,
                         deleted=excluded.deleted
                       WHERE excluded.updated_at > favorites.updated_at"#,
                )
                .map_err(|e| format!("预编译收藏导入语句失败: {e}"))?;
            let mut del_fav_tomb = tx
                .prepare("DELETE FROM sync_tombstones WHERE plane='favorites' AND key=?1")
                .map_err(|e| format!("预编译收藏墓碑清理失败: {e}"))?;

            for (batch, is_follow) in [(favorites, false), (following, true)] {
                for f in batch {
                    match upsert_fav.execute(params![
                        f.key,
                        f.provider,
                        f.native_id,
                        f.title,
                        f.cover,
                        f.group_name,
                        f.kind,
                        f.favorited as i32,
                        f.following as i32,
                        f.last_episode_count,
                        f.last_episode_title,
                        f.unread_count,
                        f.last_checked_at,
                        f.last_update_at,
                        f.note,
                        f.created_at,
                        f.updated_at,
                        f.deleted as i32
                    ]) {
                        Ok(changed) => {
                            if changed > 0 {
                                if existing_favs.insert(f.key.clone()) {
                                    if is_follow {
                                        stats.following_added += 1;
                                    } else {
                                        stats.favorites_added += 1;
                                    }
                                } else {
                                    stats.favorites_updated += 1;
                                }
                                if !f.deleted {
                                    let _ = del_fav_tomb.execute(params![f.key]);
                                }
                            }
                        }
                        Err(e) => {
                            stats
                                .skipped
                                .push(format!("收藏 {} 写入失败: {e}", f.key));
                        }
                    }
                }
            }
        }

        // ── ② 进度：按三列重建按集键，按 updated_at 取新 ──
        if !progress.is_empty() {
            let mut upsert_prog = tx
                .prepare(
                    r#"INSERT INTO progress
                        (key,item_key,provider,native_id,title,cover,episode_id,episode_title,
                         position,duration,finished,updated_at)
                       VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12)
                       ON CONFLICT(key) DO UPDATE SET
                         item_key=excluded.item_key,
                         title=CASE WHEN excluded.title <> '' THEN excluded.title ELSE progress.title END,
                         cover=COALESCE(excluded.cover, progress.cover),
                         episode_id=excluded.episode_id,
                         episode_title=excluded.episode_title,
                         position=excluded.position,
                         duration=excluded.duration,
                         finished=excluded.finished,
                         updated_at=excluded.updated_at
                       WHERE excluded.updated_at > progress.updated_at"#,
                )
                .map_err(|e| format!("预编译进度导入语句失败: {e}"))?;
            let mut del_prog_tomb = tx
                .prepare("DELETE FROM sync_tombstones WHERE plane='progress' AND key=?1")
                .map_err(|e| format!("预编译进度墓碑清理失败: {e}"))?;

            for p in progress {
                let key = progress_key(&p.provider, &p.native_id, p.episode_id.as_deref());
                let item_key = item_key_of(&p.provider, &p.native_id);
                let effective_cover = p
                    .cover
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .or_else(|| lookup_existing_item_cover(&tx, &item_key, &p.provider, &p.native_id));
                if let Ok(changed) = upsert_prog.execute(params![
                    key,
                    item_key,
                    p.provider,
                    p.native_id,
                    p.title,
                    effective_cover,
                    p.episode_id,
                    p.episode_title,
                    p.position,
                    p.duration,
                    p.finished as i32,
                    p.updated_at
                ]) {
                    if changed > 0 {
                        stats.progress_updated += 1;
                        let _ = del_prog_tomb.execute(params![key]);
                    }
                }
            }
        }

        // ── ③ 历史 ──
        if !history.is_empty() {
            let mut upsert_hist = tx
                .prepare(
                    r#"INSERT INTO history
                        (key,provider,native_id,title,cover,episode_title,position,duration,watched_at)
                       VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)
                       ON CONFLICT(key) DO UPDATE SET
                         title=CASE WHEN excluded.title <> '' THEN excluded.title ELSE history.title END,
                         cover=COALESCE(excluded.cover, history.cover),
                         episode_title=excluded.episode_title,
                         position=excluded.position,
                         duration=excluded.duration,
                         watched_at=excluded.watched_at"#,
                )
                .map_err(|e| format!("预编译历史导入语句失败: {e}"))?;
            for h in history {
                let cover = h
                    .cover
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty());
                if upsert_hist
                    .execute(params![
                        h.key,
                        h.provider,
                        h.native_id,
                        h.title,
                        cover,
                        h.episode_title,
                        h.position,
                        h.duration,
                        h.watched_at
                    ])
                    .is_ok()
                {
                    stats.history_added += 1;
                }
            }
        }

        // ── ④ 片头片尾：按时间戳取新 ──
        if !skip_markers.is_empty() {
            let mut upsert_skip = tx
                .prepare(
                    r#"INSERT INTO skip_markers
                        (key,provider,native_id,title,intro_start,intro_end,outro_start,outro_end,auto_skip,updated_at,midrolls)
                       VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)
                       ON CONFLICT(key) DO UPDATE SET
                         title       = excluded.title,
                         intro_start = COALESCE(excluded.intro_start, skip_markers.intro_start),
                         intro_end   = COALESCE(excluded.intro_end,   skip_markers.intro_end),
                         outro_start = COALESCE(excluded.outro_start, skip_markers.outro_start),
                         outro_end   = COALESCE(excluded.outro_end,   skip_markers.outro_end),
                         auto_skip   = COALESCE(excluded.auto_skip,   skip_markers.auto_skip),
                         midrolls    = COALESCE(excluded.midrolls,    skip_markers.midrolls),
                         updated_at  = excluded.updated_at
                       WHERE excluded.updated_at > skip_markers.updated_at"#,
                )
                .map_err(|e| format!("预编译跳过点导入语句失败: {e}"))?;
            for m in skip_markers {
                if let Ok(changed) = upsert_skip.execute(params![
                    m.key,
                    m.provider,
                    m.native_id,
                    m.title,
                    m.intro_start.map(|v| v as i64),
                    m.intro_end.map(|v| v as i64),
                    m.outro_start.map(|v| v as i64),
                    m.outro_end.map(|v| v as i64),
                    m.auto_skip.map(|b| if b { 1i64 } else { 0i64 }),
                    m.updated_at,
                    serde_json::to_string(&m.midrolls).unwrap_or_else(|_| "[]".to_string()),
                ]) {
                    if changed > 0 {
                        stats.skip_updated += 1;
                    }
                }
            }
        }

        tx.commit()
            .map_err(|e| format!("提交备份导入事务失败: {e}"))?;
        Ok(stats)
    }

    /// Distinct persisted covers for one exact identity, without UI resume
    /// filters or preview limits. No episode metadata or other identity is read.
    pub fn library_cover_variants(
        &self, provider: &str, native_id: &str,
    ) -> Result<Vec<Option<String>>, String> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT cover FROM progress \
             WHERE item_key=?3 AND provider=?1 AND native_id=?2 \
             UNION SELECT cover FROM history WHERE provider=?1 AND native_id=?2 \
             ORDER BY cover",
        ).map_err(|e| e.to_string())?;
        let rows = stmt.query_map(
            params![provider, native_id, item_key_of(provider, native_id)],
            |row| row.get(0),
        ).map_err(|e| e.to_string())?;
        rows.collect::<Result<Vec<_>, _>>().map_err(|e| e.to_string())
    }

    /// Conditionally update only the selected cover fields for one identity.
    pub fn repair_library_cover(
        &self, provider: &str, native_id: &str, expected: &[Option<String>], cover: &str,
    ) -> Result<usize, String> {
        let mut conn = self.conn.lock().unwrap();
        let transaction = conn.transaction().map_err(|e| e.to_string())?;
        let mut changed = 0;
        for table in ["favorites", "progress", "history"] {
            for old in expected {
                changed += transaction.execute(
                    &format!("UPDATE {table} SET cover=?1 WHERE provider=?2 AND native_id=?3 AND cover IS ?4"),
                    params![cover, provider, native_id, old],
                ).map_err(|e| e.to_string())?;
            }
        }
        transaction.commit().map_err(|e| e.to_string())?;
        Ok(changed)
    }

    pub fn list_favorites(&self, include_deleted: bool) -> Result<Vec<Favorite>, String> {
        let conn = self.conn.lock().unwrap();
        /*
         * ★ 用 `favorited=1` 而不是 `deleted=0`
         *
         * 语义差别（Owner 的第二次纠正）：
         * ```text
         * deleted=0             "行还活着"（可能只是追更、没收藏）
         * favorited=1           ★ "在收藏列表里"
         * ```
         * 只追更不收藏的条目 deleted=0 但 favorited=0，
         * 用 deleted=0 过滤会把它错误地显示在收藏列表里。
         */
        let sql = if include_deleted {
            format!("SELECT {FAV_COLS} FROM favorites ORDER BY updated_at DESC")
        } else {
            format!("SELECT {FAV_COLS} FROM favorites WHERE deleted=0 AND favorited=1 ORDER BY updated_at DESC")
        };
        let mut stmt = conn.prepare(&sql).map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([], row_to_favorite)
            .map_err(|e| e.to_string())?;
        rows.collect::<Result<Vec<_>, _>>().map_err(|e| e.to_string())
    }

    /// 仅追更中的（用于巡检）
    ///
    /// ⚠️ 排序是 [`FOLLOW_CHECK_ORDER`]（最久没查的优先），
    ///    **不是**界面要的顺序 —— 界面用 [`Self::list_following_for_ui`]。
    ///
    /// ★ 2026-09-20 拆分：原先界面与巡检**共用**这一个查询，
    ///   于是想给界面改排序就会把巡检的公平性搞坏（冷门条目永远轮不到）。
    ///
    /// ★ 过滤条件用 `following=1`（不看 `favorited`）——
    ///    **只追更不收藏**的条目也要被巡检。
    pub fn list_following(&self) -> Result<Vec<Favorite>, String> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(&format!(
                "SELECT {FAV_COLS} FROM favorites \
                 WHERE deleted=0 AND following=1 {FOLLOW_CHECK_ORDER}"
            ))
            .map_err(|e| e.to_string())?;
        let rows = stmt.query_map([], row_to_favorite).map_err(|e| e.to_string())?;
        rows.collect::<Result<Vec<_>, _>>().map_err(|e| e.to_string())
    }

    /// 追更列表（**给界面看的排序**）
    ///
    /// 排序规则见 [`FOLLOW_ORDER`] —— Owner 要求「按最近有更新的排前面」。
    pub fn list_following_for_ui(&self) -> Result<Vec<Favorite>, String> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(&format!(
                "SELECT {FAV_COLS} FROM favorites \
                 WHERE deleted=0 AND following=1 {FOLLOW_ORDER}"
            ))
            .map_err(|e| e.to_string())?;
        let rows = stmt.query_map([], row_to_favorite).map_err(|e| e.to_string())?;
        rows.collect::<Result<Vec<_>, _>>().map_err(|e| e.to_string())
    }

    pub fn get_favorite(&self, key: &str) -> Result<Option<Favorite>, String> {
        let conn = self.conn.lock().unwrap();
        conn.query_row(
            &format!("SELECT {FAV_COLS} FROM favorites WHERE key=?1"),
            params![key],
            row_to_favorite,
        )
        .optional()
        .map_err(|e| e.to_string())
    }

    /// 标记已读（清空未读计数）
    pub fn mark_favorite_read(&self, key: &str, now: i64) -> Result<(), String> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE favorites SET unread_count=0, updated_at=?1 WHERE key=?2",
            params![now, key],
        )
        .map_err(|e| e.to_string())?;
        Ok(())
    }

    /// 取消收藏（**不影响追更**）—— Owner 的第二次纠正
    ///
    /// # 语义（两个状态独立）
    ///
    /// ```text
    /// 取消收藏 → favorited=0，following **原样保留**
    ///            「我不收藏了，但还想盯着看它更新」
    /// ```
    ///
    /// ★ 只有当**两个状态都为 0** 时，这一行才没有意义 → 写墓碑。
    ///   这样墓碑的语义就干净了：`deleted=1 ⇔ !favorited && !following`。
    ///
    /// ⚠️ 不能再无条件 `deleted=1` —— 那会把追更一起杀掉，
    ///    正是 Owner 说的"追更不代表就要收藏，这是独立的状态"。
    pub fn unfavorite(&self, key: &str, now: i64) -> Result<(), String> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE favorites \
             SET favorited=0, \
                 deleted = CASE WHEN following=0 THEN 1 ELSE 0 END, \
                 updated_at=?1 \
             WHERE key=?2",
            params![now, key],
        )
        .map_err(|e| e.to_string())?;
        Ok(())
    }

    /// 关闭追更（**不影响收藏**）
    ///
    /// 同理：两个都为 0 才写墓碑。
    pub fn unfollow(&self, key: &str, now: i64) -> Result<(), String> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE favorites \
             SET following=0, unread_count=0, \
                 deleted = CASE WHEN favorited=0 THEN 1 ELSE 0 END, \
                 updated_at=?1 \
             WHERE key=?2",
            params![now, key],
        )
        .map_err(|e| e.to_string())?;
        Ok(())
    }

    /// 彻底删除（**两个状态一起清**）—— 用于"从追更页彻底移除"这类明确意图
    pub fn tombstone_favorite(&self, key: &str, now: i64) -> Result<(), String> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE favorites \
             SET favorited=0, following=0, unread_count=0, deleted=1, updated_at=?1 \
             WHERE key=?2",
            params![now, key],
        )
        .map_err(|e| e.to_string())?;
        Ok(())
    }

    /// 清理过期墓碑（默认 90 天）
    pub fn purge_tombstones(&self, before_ms: i64) -> Result<usize, String> {
        let conn = self.conn.lock().unwrap();
        let n = conn
            .execute(
                "DELETE FROM favorites WHERE deleted=1 AND updated_at < ?1",
                params![before_ms],
            )
            .map_err(|e| e.to_string())?;
        let n2 = conn
            .execute(
                "DELETE FROM sync_tombstones WHERE deleted_at < ?1",
                params![before_ms],
            )
            .map_err(|e| e.to_string())?;
        Ok(n + n2)
    }

    /// 原子应用追更巡检结果：在锁内重读当前活行（deleted=0 且 following=1），
    /// 仅更新追更计数与时间戳列，绝不覆写并发修改的 favorited/following/deleted/note 等字段。
    pub fn apply_follow_check<F, R>(&self, key: &str, compute: F) -> Result<Option<R>, String>
    where
        F: FnOnce(&Favorite) -> (FollowCheckUpdate, Option<R>),
    {
        let conn = self.conn.lock().unwrap();
        let current: Option<Favorite> = conn
            .query_row(
                &format!("SELECT {FAV_COLS} FROM favorites WHERE key=?1"),
                params![key],
                row_to_favorite,
            )
            .optional()
            .map_err(|e| format!("读取追更记录失败: {e}"))?;
        let Some(current) = current else {
            return Ok(None);
        };
        if current.deleted || !current.following {
            return Ok(None);
        }
        let (upd, outcome) = compute(&current);
        conn.execute(
            "UPDATE favorites \
             SET last_episode_count=?1, last_episode_title=?2, unread_count=?3, \
                 last_checked_at=?4, last_update_at=?5, updated_at=?6 \
             WHERE key=?7 AND deleted=0 AND following=1",
            params![
                upd.last_episode_count,
                upd.last_episode_title,
                upd.unread_count,
                upd.last_checked_at,
                upd.last_update_at,
                upd.updated_at,
                key,
            ],
        )
        .map_err(|e| format!("更新追更检查状态失败: {e}"))?;
        Ok(outcome)
    }

    /// 记录跨设备同步墓碑（如换源删除旧键或清空进度后抑制云端旧行复活）
    pub fn record_sync_tombstone(
        &self,
        plane: &str,
        key: &str,
        provider: &str,
        native_id: &str,
        episode_id: Option<&str>,
        deleted_at: i64,
    ) -> Result<(), String> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO sync_tombstones (plane, key, provider, native_id, episode_id, deleted_at) \
             VALUES (?1, ?2, ?3, ?4, ?5, ?6) \
             ON CONFLICT(plane, key) DO UPDATE SET \
               provider=excluded.provider, native_id=excluded.native_id, \
               episode_id=excluded.episode_id, \
               deleted_at=MAX(sync_tombstones.deleted_at, excluded.deleted_at)",
            params![plane, key, provider, native_id, episode_id, deleted_at],
        )
        .map_err(|e| format!("写入同步墓碑失败: {e}"))?;
        Ok(())
    }

    /// 列出指定同步平面的墓碑
    pub fn list_sync_tombstones(&self, plane: &str) -> Result<Vec<SyncTombstone>, String> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(
                "SELECT plane, key, provider, native_id, episode_id, deleted_at \
                 FROM sync_tombstones WHERE plane=?1 ORDER BY deleted_at DESC",
            )
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(params![plane], |r| {
                Ok(SyncTombstone {
                    plane: r.get(0)?,
                    key: r.get(1)?,
                    provider: r.get(2)?,
                    native_id: r.get(3)?,
                    episode_id: r.get(4)?,
                    deleted_at: r.get(5)?,
                })
            })
            .map_err(|e| e.to_string())?;
        rows.collect::<Result<Vec<_>, _>>().map_err(|e| e.to_string())
    }

    /// 删除指定按集键的进度记录（同步收到远端删除墓碑时调用）
    pub fn delete_progress_exact(&self, key: &str) -> Result<(), String> {
        let conn = self.conn.lock().unwrap();
        conn.execute("DELETE FROM progress WHERE key=?1", params![key])
            .map_err(|e| format!("删除进度失败: {e}"))?;
        Ok(())
    }

    /// 读取最近一次清空历史/进度的水位时间戳（0 表示从未清空）
    pub fn get_progress_cleared_at(&self) -> Result<i64, String> {
        Ok(self
            .get_meta("progress_cleared_at")?
            .and_then(|s| s.parse::<i64>().ok())
            .unwrap_or(0))
    }

    /// 全部追更中条目的总未读数（Tab 角标用；未开启追更的不计入）
    pub fn total_unread(&self) -> Result<u32, String> {
        let conn = self.conn.lock().unwrap();
        let n: i64 = conn
            .query_row(
                "SELECT COALESCE(SUM(unread_count),0) FROM favorites WHERE deleted=0 AND following=1",
                [],
                |r| r.get(0),
            )
            .map_err(|e| e.to_string())?;
        Ok(n as u32)
    }

    // ─────────────────── 进度 ───────────────────

    /// Metadata is a delayed observation, not a new playback event. Field CAS
    /// operates under the connection lock and never inserts or changes time.
    #[allow(clippy::too_many_arguments)]
    pub fn patch_progress_metadata(
        &self, provider: &str, native_id: &str, episode_id: Option<&str>,
        expected_title: &str, expected_cover: Option<&str>, title: &str, cover: Option<&str>,
    ) -> Result<(), String> {
        let key = progress_key(provider, native_id, episode_id);
        let item_key = item_key_of(provider, native_id);
        let conn = self.conn.lock().unwrap();
        let title = title.trim();
        let cover = cover.map(str::trim).filter(|cover| !cover.is_empty());
        let update_title = expected_title.trim().is_empty() && !title.is_empty();
        let updated_target = conn.execute(
            "UPDATE progress SET \
             title=CASE WHEN ?2 AND title=?3 THEN ?4 ELSE title END, \
             cover=CASE WHEN ?5 IS NOT NULL AND cover IS ?6 THEN ?5 ELSE cover END \
             WHERE key=?1",
            params![key, update_title, expected_title, title, cover, expected_cover],
        ).map_err(|_| "补全播放记录信息失败".to_string())?;
        if let Some(new_cover) = cover {
            if updated_target > 0 {
                let expected_nonempty = expected_cover
                    .map(str::trim)
                    .filter(|value| !value.is_empty());
                conn.execute(
                    "UPDATE progress SET cover=?1 \
                     WHERE item_key=?2 AND key<>?3 \
                       AND (cover IS NULL OR TRIM(cover) = '' OR (?4 IS NOT NULL AND cover=?4))",
                    params![new_cover, item_key, key, expected_nonempty],
                )
                .map_err(|_| "同步同作品进度封面失败".to_string())?;
                conn.execute(
                    "UPDATE history SET cover=?1 \
                     WHERE provider=?2 AND native_id=?3 \
                       AND (cover IS NULL OR TRIM(cover) = '')",
                    params![new_cover, provider, native_id],
                )
                .map_err(|_| "同步同作品历史封面失败".to_string())?;
            }
        }
        Ok(())
    }

    pub fn upsert_progress(&self, p: &Progress) -> Result<(), String> {
        let conn = self.conn.lock().unwrap();
        /*
         * ════════════════════════════════════════════════════════════════
         * ★★★ 2026-09-26：`title` / `cover` **不得**被空值覆盖
         * ════════════════════════════════════════════════════════════════
         *
         * # 为什么（Owner 报的「播放记录显示 ？，没有封面没有名字」）
         *
         * 原语句是 `title=excluded.title, cover=excluded.cover` —— **无条件覆盖**。
         * 而写库的调用方可能**还不知道**标题/封面：
         * ```text
         * 合并页一进页就起播（要立刻记进度），但标题要等详情 IPC 回来才知道
         * ⇒ 那几秒内 `title` 是空串、`cover` 是 None
         * ⇒ 每次这样的写入都把一个**本来正确的**标题/封面**清成空**
         * ```
         * ★ 实测用户真实库：3 条记录 `title=''` + `cover=NULL`
         *   （`.probe/ROOTCAUSE-panel-and-history.md`）
         *
         * # 修法：`CASE WHEN` 守卫 —— **新值为空时保留旧值**
         *
         * ```sql
         * title = CASE WHEN excluded.title <> '' THEN excluded.title ELSE title END
         * cover = COALESCE(excluded.cover, cover)
         * ```
         * ★ 放在**存储层**而不是调用方，理由：
         * ```text
         * ① 这是**数据完整性**约束，不是某个调用方的业务逻辑
         * ② 调用方有多个（播放器定时/退出、遥控、同步）—— 逐个改必然漏
         * ③ 空标题**永远**不是有效更新 ⇒ 该约束对任何调用方都成立
         * ```
         * ⚠️ 反向影响：**无法用空值清空标题**（那本来也不是有效操作）。
         *    真要清空得走别的路径（删除记录），语义上更正确。
         *
         * ⚠️ `position`/`duration`/`episode_id` **不加**守卫 ——
         *    它们是"当前播放状态"，本来就该被最新值覆盖（position=0 是合法的）。
         *
         * ════════════════════════════════════════════════════════════════
         * ★★★ 2026-10-12：key **由本函数从三列推出**，不信任调用方
         * ════════════════════════════════════════════════════════════════
         *
         * ```text
         * 传进来的 p.key **不用于落库**：本函数用 progress_key(provider,
         * native_id, episode_id) 重新算，并以它做 ON CONFLICT 的目标。
         * ```
         * 理由（本仓铁律「只在一处生成」）：
         * ```text
         * ① 若信任调用方传的 key，就有**两个生成点**（调用方 + 这里），
         *    而调用方有多个（播放器 / 遥控 / 同步 / 备份导入）⇒ 迟早漂
         * ② key 与 (provider,native_id,episode_id) 必须**始终一致**是不变量；
         *    由本函数统一推导 ⇒ 不变量天然成立，调用方传错也只影响它自己那个字段
         * ③ 同步/备份导进来的 jsonl 可能**带着老口径的 key**
         *    （`provider:native_id`），忽略它、按三列重算 ⇒ 老数据自动升级
         * ```
         * ⚠️ `Progress.key` 字段本身**保留**（同步 jsonl / 返回给 Dart 都要它），
         *    读出来时 `row_to_progress` 会填上（= 表里那条按集 key）。
         */
        let key = progress_key(&p.provider, &p.native_id, p.episode_id.as_deref());
        let item_key = item_key_of(&p.provider, &p.native_id);
        let effective_cover = p
            .cover
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .or_else(|| lookup_existing_item_cover(&conn, &item_key, &p.provider, &p.native_id));
        conn.execute(
            r#"INSERT INTO progress
                 (key,item_key,provider,native_id,title,cover,episode_id,episode_title,position,duration,finished,updated_at)
               VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12)
               ON CONFLICT(key) DO UPDATE SET
                 item_key=excluded.item_key,
                 title=CASE WHEN excluded.title <> '' THEN excluded.title ELSE title END,
                 cover=COALESCE(excluded.cover, cover),
                 episode_id=excluded.episode_id, episode_title=excluded.episode_title,
                 position=excluded.position, duration=excluded.duration,
                 finished=excluded.finished, updated_at=excluded.updated_at"#,
            params![
                key, item_key, p.provider, p.native_id, p.title, effective_cover, p.episode_id,
                p.episode_title, p.position, p.duration, p.finished as i32, p.updated_at
            ],
        )
        .map_err(|e| format!("写入进度失败: {e}"))?;
        let _ = conn.execute(
            "DELETE FROM sync_tombstones WHERE plane='progress' AND key=?1",
            params![key],
        );
        Ok(())
    }

    /// 续播入口：最近在看的
    ///
    /// ★ 按集扩容后同一作品可能有多行（每集一行）—— 这里**按作品去重**，
    ///   每组取 `updated_at` 最新那一集（用户直觉上的「上次看到哪」）。
    ///   ⚠️ 不去重的话同一部剧会在「继续观看」里刷屏（第3集、第2集、第1集各一张卡）。
    pub fn continue_watching(&self, limit: u32) -> Result<Vec<Progress>, String> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(&format!(
                "SELECT {PROG_COLS} FROM ( \
                     SELECT {PROG_COLS}, \
                            RANK() OVER (PARTITION BY item_key ORDER BY updated_at DESC) AS rnk \
                     FROM progress \
                 ) \
                 WHERE rnk = 1 AND finished = 0 AND position > 5 \
                 ORDER BY updated_at DESC LIMIT ?1"
            ))
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(params![limit], row_to_progress)
            .map_err(|e| e.to_string())?;
        rows.collect::<Result<Vec<_>, _>>().map_err(|e| e.to_string())
    }

    /// Count the same rows as continue_watching without its preview limit.
    pub fn continue_watching_count(&self) -> Result<u64, String> {
        self.conn.lock().unwrap().query_row(
            "SELECT COUNT(*) FROM ( \
                 SELECT finished, position, \
                        RANK() OVER (PARTITION BY item_key ORDER BY updated_at DESC) AS rnk \
                 FROM progress \
             ) \
             WHERE rnk = 1 AND finished = 0 AND position > 5",
            [],
            |row| row.get(0),
        ).map_err(|e| e.to_string())
    }

    /// 全部进度记录（**同步用**：需要全量，不能只看「最近在看的」）
    ///
    /// 与 `continue_watching` 的区别：那个带 `finished=0 AND position>5` 的业务过滤
    /// **且按作品去重**，只适合首页展示；同步必须拿到**每一集**的全量，
    /// 否则另一台设备就只知道"最新那集"，中间几集的进度同步不过去
    /// —— 而这正是本轮「按集扩容」要支持的场景。
    pub fn list_all_progress(&self) -> Result<Vec<Progress>, String> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(&format!(
                "SELECT {PROG_COLS} FROM progress ORDER BY updated_at DESC"
            ))
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([], row_to_progress)
            .map_err(|e| e.to_string())?;
        rows.collect::<Result<Vec<_>, _>>().map_err(|e| e.to_string())
    }

    /// 读某个**作品**的进度 —— 返回该作品里 **updated_at 最新**的那一集
    ///
    /// # 参数是**作品键**（`provider:native_id`），不是按集键
    ///
    /// 这是「详情页续播条」「继续观看」等入口要的语义：用户问的是
    /// 「这部片我看到哪了」。按集扩容后同一作品有多行，取最新那一行
    /// 正是用户直觉上的「上次看到哪」。
    ///
    /// ⚠️ 与 `commands::get_progress`（也用作品键 `item_key`）**同一个口径**。
    ///    Dart 侧 `SourinApi.getProgress(provider, id)` 传的也是这两半。
    pub fn get_progress(&self, item_key: &str) -> Result<Option<Progress>, String> {
        let conn = self.conn.lock().unwrap();
        conn.query_row(
            &format!(
                "SELECT {PROG_COLS} FROM progress WHERE item_key=?1 \
                 ORDER BY updated_at DESC LIMIT 1"
            ),
            params![item_key],
            row_to_progress,
        )
        .optional()
        .map_err(|e| e.to_string())
    }

    /// 读某个作品的**全部集**进度（按 updated_at DESC）—— 换源迁移用
    pub fn list_progress_for_item(&self, item_key: &str) -> Result<Vec<Progress>, String> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(&format!(
                "SELECT {PROG_COLS} FROM progress WHERE item_key=?1 \
                 ORDER BY updated_at DESC"
            ))
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(params![item_key], row_to_progress)
            .map_err(|e| e.to_string())?;
        rows.collect::<Result<Vec<_>, _>>().map_err(|e| e.to_string())
    }

    /// 按**按集键**精确读一行（内部/测试用；对外用作品键的 [`Self::get_progress`]）
    pub fn get_progress_exact(&self, key: &str) -> Result<Option<Progress>, String> {
        let conn = self.conn.lock().unwrap();
        conn.query_row(
            &format!("SELECT {PROG_COLS} FROM progress WHERE key=?1"),
            params![key],
            row_to_progress,
        )
        .optional()
        .map_err(|e| e.to_string())
    }

    // ─────────────────── 历史（我们自己的） ───────────────────

    pub fn add_history(&self, h: &HistoryEntry) -> Result<(), String> {
        let conn = self.conn.lock().unwrap();
        let cover = h
            .cover
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        conn.execute(
            r#"INSERT INTO history
                 (key,provider,native_id,title,cover,episode_title,position,duration,watched_at)
               VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)
               ON CONFLICT(key) DO UPDATE SET
                 title=CASE WHEN excluded.title <> '' THEN excluded.title ELSE title END,
                 cover=COALESCE(excluded.cover, cover),
                 episode_title=excluded.episode_title, position=excluded.position,
                 duration=excluded.duration, watched_at=excluded.watched_at"#,
            params![
                h.key, h.provider, h.native_id, h.title, cover, h.episode_title,
                h.position, h.duration, h.watched_at
            ],
        )
        .map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn list_history(&self, limit: u32) -> Result<Vec<HistoryEntry>, String> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(&format!(
                "SELECT {HIST_COLS} FROM history ORDER BY watched_at DESC LIMIT ?1"
            ))
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(params![limit], row_to_history)
            .map_err(|e| e.to_string())?;
        rows.collect::<Result<Vec<_>, _>>().map_err(|e| e.to_string())
    }

    /**
     * 清空播放历史
     *
     * ★★★ **必须同时清两张表**（真 bug，2026-09-19 实测发现）
     *
     * # 数据模型：两张表分工不同
     *
     * ```text
     * history   历史流水   每次播放追加一条，用于「播放历史」列表
     *                       （list_history）
     * progress  进度记录   ★ 每个作品**每集一行**（key = provider:native_id:episode_id），
     *                       存"看到第几秒"，用于「继续观看」与续播（continue_watching）
     *                       （2026-10-12 前是"每个内容一行"，换集就覆盖）
     * ```
     *
     * `continue_watching` 读的是 **progress**，
     * 而原先这里只 `DELETE FROM history` —— **两张表互不影响**。
     *
     * # 实测到的现象
     *
     * 界面里「我的」的「播放历史」tab 用的是 `continue_watching`，
     * 于是点了「清空历史」之后：
     *
     * ```text
     * apiListHistory:       0    ← 清掉了
     * apiContinueWatching: 12    ← ★ 一条没动
     * 标签显示「播放历史 12」，但下面的卡片是空的
     * ```
     *
     * 用户看到的是「清空成功了」+「还剩 12 条」两个矛盾的信号。
     *
     * # 为什么两张都要清
     *
     * 用户的意图是"别再显示我看过什么了" ——
     * 只清一张等于**只做了一半**：
     * · 只清 history → 列表还留着（本 bug）
     * · 只清 progress → "继续观看"还留着，首页还在推荐
     *
     * 而且历史条目本身是隐私敏感的（反映看过什么），
     * 清不干净等于这个功能没有意义。
     *
     * ⚠️ 用事务包起来：两张表要么都清、要么都不清。
     *    否则中途失败会留下"一半清了一半没有"的诡异状态。
     */
    pub fn clear_history(&self) -> Result<(), String> {
        let now = chrono::Utc::now().timestamp_millis();
        let conn = self.conn.lock().unwrap();
        conn.execute("BEGIN", []).map_err(|e| e.to_string())?;
        let r = (|| -> Result<(), String> {
            // 为已有进度行写同步墓碑并推进全局清空水位，防止云同步将已清空的历史/进度复活
            conn.execute(
                "INSERT INTO sync_tombstones (plane, key, provider, native_id, episode_id, deleted_at) \
                 SELECT 'progress', key, provider, native_id, episode_id, MAX(?1, updated_at + 1) FROM progress WHERE true \
                 ON CONFLICT(plane, key) DO UPDATE SET \
                   provider=excluded.provider, native_id=excluded.native_id, \
                   episode_id=excluded.episode_id, \
                   deleted_at=MAX(sync_tombstones.deleted_at, excluded.deleted_at)",
                params![now],
            )
            .map_err(|e| e.to_string())?;
            conn.execute(
                "INSERT INTO sync_meta (k, v) VALUES ('progress_cleared_at', ?1) \
                 ON CONFLICT(k) DO UPDATE SET \
                   v = CAST(MAX(CAST(sync_meta.v AS INTEGER), CAST(excluded.v AS INTEGER)) AS TEXT)",
                params![now.to_string()],
            )
            .map_err(|e| e.to_string())?;
            conn.execute("DELETE FROM history", [])
                .map_err(|e| e.to_string())?;
            /*
             * progress 表同时承担"续播位置"这个职责 ——
             * 清空历史时一并清掉才符合用户预期
             * （否则点开一个看过的片子还会从上次的位置续播）。
             */
            conn.execute("DELETE FROM progress", [])
                .map_err(|e| e.to_string())?;
            Ok(())
        })();
        match r {
            Ok(()) => {
                conn.execute("COMMIT", []).map_err(|e| e.to_string())?;
                Ok(())
            }
            Err(e) => {
                // 失败要回滚，不能留一半
                let _ = conn.execute("ROLLBACK", []);
                Err(e)
            }
        }
    }

    // ─────────────────── 片头/片尾跳过点 ───────────────────

    /// 把一行 `skip_markers` 转成 `SkipMarker`
    ///
    /// ⚠️ 抽出来是因为有**三处**（get / list / 将来的导出）要按同样的
    ///    列顺序解析 —— 列顺序一变就要改三处，很容易漏。
    ///    这里集中一处，SQL 里的 SELECT 也用同一个常量。
    /// ⚠️ **顺序即索引**：`row_to_skip` 用 0..10 取值。
    /// 新增列一律**加在末尾**（这次是 `midrolls` = 10），不要插到中间打乱既有索引。
    ///
    /// ★★★ **本文件里 `skip_markers` 的列清单共 3 处，加字段必须逐处跟**：
    /// ```text
    /// ① 这里 SKIP_COLS ............ SELECT 用（读）
    /// ② upsert_skip_marker 的 INSERT（写）
    /// ③ repoint_item 的 INSERT ...... 换源迁移（写）
    /// ```
    /// 漏第 ③ 处的后果不是"报错"，而是**用户换源后中插静默消失**
    /// （2026-10-26 实测踩到：加 `midrolls` 时只改了 ①②，两条 repoint 测试红）。
    const SKIP_COLS: &'static str =
        "key,provider,native_id,title,intro_start,intro_end,outro_start,outro_end,auto_skip,updated_at,midrolls";

    fn row_to_skip(r: &rusqlite::Row<'_>) -> rusqlite::Result<SkipMarker> {
        Ok(SkipMarker {
            key: r.get(0)?,
            provider: r.get(1)?,
            native_id: r.get(2)?,
            title: r.get(3)?,
            intro_start: r.get::<_, Option<i64>>(4)?.map(|v| v as u64),
            intro_end: r.get::<_, Option<i64>>(5)?.map(|v| v as u64),
            outro_start: r.get::<_, Option<i64>>(6)?.map(|v| v as u64),
            outro_end: r.get::<_, Option<i64>>(7)?.map(|v| v as u64),
            auto_skip: r.get::<_, Option<i64>>(8)?.map(|v| v != 0),
            /*
             * ★ 中插（库里是 JSON TEXT）：解析失败 ⇒ **空数组**，绝不 panic。
             *   与 Dart 侧 `midrolls ?? const []` 同口径 —— 坏数据宁可少跳过，
             *   也不能让"读一条收藏/跳过点"整条失败。
             */
            midrolls: r
                .get::<_, Option<String>>(10)?
                .and_then(|t| serde_json::from_str::<Vec<SkipSpan>>(&t).ok())
                .unwrap_or_default(),
            updated_at: r.get(9)?,
        })
    }

    /// ★ T7：`skip_memory` 的列清单（顺序即 [`Self::row_to_memory`] 的索引）
    const SKIP_MEMORY_COLS: &'static str = "key,provider,native_id,title,intro_end,outro_start,updated_at";

    fn row_to_memory(r: &rusqlite::Row<'_>) -> rusqlite::Result<SkipMemory> {
        Ok(SkipMemory {
            key: r.get(0)?,
            provider: r.get(1)?,
            native_id: r.get(2)?,
            title: r.get(3)?,
            intro_end: r.get::<_, Option<i64>>(4)?.map(|v| v as u64),
            outro_start: r.get::<_, Option<i64>>(5)?.map(|v| v as u64),
            updated_at: r.get(6)?,
        })
    }

    /// 读某作品的跳过点（不存在返回 `None`）
    pub fn get_skip_marker(&self, key: &str) -> Result<Option<SkipMarker>, String> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(&format!(
                "SELECT {} FROM skip_markers WHERE key=?1",
                Self::SKIP_COLS
            ))
            .map_err(|e| e.to_string())?;
        let mut rows = stmt.query_map(params![key], Self::row_to_skip).map_err(|e| e.to_string())?;
        match rows.next() {
            Some(Ok(m)) => Ok(Some(m)),
            Some(Err(e)) => Err(e.to_string()),
            None => Ok(None),
        }
    }

    /// 列出全部跳过点（同步用：需要全量）
    pub fn list_skip_markers(&self) -> Result<Vec<SkipMarker>, String> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(&format!(
                "SELECT {} FROM skip_markers ORDER BY updated_at DESC",
                Self::SKIP_COLS
            ))
            .map_err(|e| e.to_string())?;
        let rows = stmt.query_map([], Self::row_to_skip).map_err(|e| e.to_string())?;
        rows.collect::<Result<Vec<_>, _>>().map_err(|e| e.to_string())
    }

    /// 写入/更新跳过点
    ///
    /// ⚠️ 用**部分更新**语义：`None` 表示"这次不动这一项"，
    ///    而不是"把它清空"。清空要用 `clear_skip_marker`。
    ///
    /// 为什么：用户可能只重设片头，那时不该把片尾也抹掉。
    pub fn upsert_skip_marker(&self, m: &SkipMarker) -> Result<(), String> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            r#"INSERT INTO skip_markers
                (key,provider,native_id,title,intro_start,intro_end,outro_start,outro_end,auto_skip,updated_at,midrolls)
               VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)
               ON CONFLICT(key) DO UPDATE SET
                 title       = excluded.title,
                 -- ★ COALESCE：新值为 NULL 时保留旧值（部分更新语义）
                 intro_start = COALESCE(excluded.intro_start, skip_markers.intro_start),
                 intro_end   = COALESCE(excluded.intro_end,   skip_markers.intro_end),
                 outro_start = COALESCE(excluded.outro_start, skip_markers.outro_start),
                 outro_end   = COALESCE(excluded.outro_end,   skip_markers.outro_end),
                 auto_skip   = COALESCE(excluded.auto_skip,   skip_markers.auto_skip),
                 /*
                  * ★ 中插「不是」部分更新语义：我们总是传非 NULL 的 JSON 文本
                  *   （空数组是 `"[]"`，不是 NULL）⇒ 这一行「一定会覆盖」旧值。
                  *   行为上就是"用户把中插删光 ⇒ 库里也变空"，**这是对的**；
                  *   ⚠️ 别看到"COALESCE"就以为它保留了旧值 —— COALESCE 只对 NULL 生效。
                  */
                 midrolls    = COALESCE(excluded.midrolls, skip_markers.midrolls),
                 updated_at  = excluded.updated_at"#,
            params![
                m.key,
                m.provider,
                m.native_id,
                m.title,
                m.intro_start.map(|v| v as i64),
                m.intro_end.map(|v| v as i64),
                m.outro_start.map(|v| v as i64),
                m.outro_end.map(|v| v as i64),
                m.auto_skip.map(|b| if b { 1i64 } else { 0i64 }),
                m.updated_at,
                // ★ 空数组也照传（`"[]"`）⇒ 覆盖旧值是**有意**的，见上面的 SQL 注释
                serde_json::to_string(&m.midrolls).unwrap_or_else(|_| "[]".to_string()),
            ],
        )
        .map_err(|e| format!("写入跳过点失败: {e}"))?;
        Ok(())
    }

    /// Commit a complete editor snapshot. Empty points really clear old values;
    /// old remembered skips cannot fill the removed points back in. The memory
    /// and declared marker changes share one transaction, including all-empty reset.
    pub fn replace_skip_marker(&self, m: &SkipMarker) -> Result<(), String> {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction().map_err(|e| e.to_string())?;
        tx.execute("DELETE FROM skip_memory WHERE key=?1", params![m.key])
            .map_err(|e| format!("写入跳过点失败: {e}"))?;
        if m.intro_start.is_none() && m.intro_end.is_none()
            && m.outro_start.is_none() && m.outro_end.is_none() && m.midrolls.is_empty()
        {
            tx.execute("DELETE FROM skip_markers WHERE key=?1", params![m.key])
                .map_err(|e| format!("写入跳过点失败: {e}"))?;
        } else {
            tx.execute(
                r#"INSERT INTO skip_markers
                    (key,provider,native_id,title,intro_start,intro_end,outro_start,outro_end,auto_skip,updated_at,midrolls)
                   VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)
                   ON CONFLICT(key) DO UPDATE SET
                     title=excluded.title,
                     intro_start=excluded.intro_start, intro_end=excluded.intro_end,
                     outro_start=excluded.outro_start, outro_end=excluded.outro_end,
                     auto_skip=excluded.auto_skip, midrolls=excluded.midrolls,
                     updated_at=excluded.updated_at"#,
                params![m.key, m.provider, m.native_id, m.title,
                    m.intro_start.map(|v| v as i64), m.intro_end.map(|v| v as i64),
                    m.outro_start.map(|v| v as i64), m.outro_end.map(|v| v as i64),
                    m.auto_skip.map(|b| if b { 1i64 } else { 0i64 }), m.updated_at,
                    serde_json::to_string(&m.midrolls).map_err(|e| e.to_string())?],
            ).map_err(|e| format!("写入跳过点失败: {e}"))?;
        }
        tx.commit().map_err(|e| format!("写入跳过点失败: {e}"))
    }

    /// 清除某作品的跳过设置（「取消跳过」用）
    ///
    /// ★ T7：**连记忆一起删**（对齐参考的清理语义：删 History 即清 opening/ending）。
    /// 设置页/弹窗/远端三条既有清除路径都汇到本方法 ⇒ 记忆的清除零新增 UI。
    pub fn clear_skip_marker(&self, key: &str) -> Result<(), String> {
        let conn = self.conn.lock().unwrap();
        conn.execute("DELETE FROM skip_markers WHERE key=?1", params![key])
            .map_err(|e| e.to_string())?;
        conn.execute("DELETE FROM skip_memory WHERE key=?1", params![key])
            .map_err(|e| e.to_string())?;
        Ok(())
    }

    // ─────────────────── 记忆式跳过（T7） ───────────────────

    /// 读某作品的记忆行（不存在返回 `None`）
    pub fn get_skip_memory(&self, key: &str) -> Result<Option<SkipMemory>, String> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(&format!(
                "SELECT {} FROM skip_memory WHERE key=?1",
                Self::SKIP_MEMORY_COLS
            ))
            .map_err(|e| e.to_string())?;
        let mut rows = stmt.query_map(params![key], Self::row_to_memory).map_err(|e| e.to_string())?;
        match rows.next() {
            Some(Ok(m)) => Ok(Some(m)),
            Some(Err(e)) => Err(e.to_string()),
            None => Ok(None),
        }
    }

    /// 写入/更新记忆行
    ///
    /// # 返回值：`Ok(false)` = 被「声明优先」拦截，没写
    ///
    /// ★ 硬要求 A（T7 批复）：该字段已有**声明**值 ⇒ 不写。
    /// 否则"用户再怎么 seek 都落库"，声明被记忆值悄悄顶掉（读数倒置）。
    /// Dart 侧分类器也拦一道（那里还管 flash 不打扰用户），这里是库级兜底——
    /// 遥控端/脚本可能直接发命令，不经过 Dart。
    pub fn upsert_skip_memory(&self, m: &SkipMemory) -> Result<bool, String> {
        let conn = self.conn.lock().unwrap();
        /*
         * ⚠️ 列可能是 NULL（声明行只设了片尾）⇒ 内层必须取 `Option<i64>`：
         *    `.optional()` 只把「行不存在」变 None，**不**把「NULL 列」变 None
         *    （实测：外层标 Option<i64> 会让闭包被推导成 `i64`，
         *    NULL 行直接炸 `Invalid column type Null` —— 有单测钉着这一条）。
         */
        let declared: Option<Option<i64>> = conn
            .query_row(
                "SELECT intro_end FROM skip_markers WHERE key=?1",
                params![m.key],
                |r| r.get::<_, Option<i64>>(0),
            )
            .optional()
            .map_err(|e| e.to_string())?;
        if declared.flatten().is_some() && m.intro_end.is_some() {
            return Ok(false);
        }
        conn.execute(
            r#"INSERT INTO skip_memory
                (key,provider,native_id,title,intro_end,outro_start,updated_at)
               VALUES (?1,?2,?3,?4,?5,?6,?7)
               ON CONFLICT(key) DO UPDATE SET
                 title       = excluded.title,
                 intro_end   = COALESCE(excluded.intro_end,   skip_memory.intro_end),
                 outro_start = COALESCE(excluded.outro_start, skip_memory.outro_start),
                 updated_at  = excluded.updated_at"#,
            params![
                m.key,
                m.provider,
                m.native_id,
                m.title,
                m.intro_end.map(|v| v as i64),
                m.outro_start.map(|v| v as i64),
                m.updated_at,
            ],
        )
        .map_err(|e| format!("写入记忆跳过点失败: {e}"))?;
        Ok(true)
    }

    // ═══════════════════════════════════════════════════════════════════
    //  ★★★ 换源：把记录从旧 key 搬到新 key（task-67 需求⑤）
    // ═══════════════════════════════════════════════════════════════════

    /**
     * 把 `from_key` 的四张表记录**搬到** `to_key`，并删掉旧行
     *
     * # 为什么需要它（Owner 原话）
     *
     * > 追更收藏历史，当我换源之后，这三个记录却没有更新，
     * > 返回再进去却还是老的源，这也是错误的
     *
     * # 根因（实测确认）
     *
     * 四张表的 key 全是 `<provider>:<native_id>`（见 `commands_write::item_key`）：
     * ```text
     * 换源 ⇒ provider 变 ⇒ ★ key 变 ⇒ 写入是【新行】，旧行原样留着
     * 全项目没有任何 repoint / alias 路径
     * ```
     * ⚠️ 2026-10-12 按集扩容后：`progress` 的**落库主键**变成按集
     *    （`provider:native_id:episode_id`），但本操作的 `from_key` / `to_key`
     *    仍是**作品键** —— progress 段改成**逐集配对迁移**（见 ② 段注释），
     *    其余三张表仍按作品一行。
     * 实测用户库：`progress` 16 行但只有 15 个不同标题 ——
     * 《老舅》同时有 `360:86969`（pos=4）与 `caiji:74774`（pos=1）。
     *
     * # ★ 为什么是**一个原子操作**（而不是 Dart 侧"删+写"两步）
     *
     * ```text
     * 两步之间崩溃/断电 ⇒ 记录**直接丢失**（删了但没写成功）
     * ⇒ 必须在一个事务里做完四张表
     * ```
     *
     * # ★★ 合并策略（Lead 已逐条裁决，不是我的自由发挥）
     *
     * ## 前提：progress / history 走**三态**，不是一刀切
     *
     * ```text
     * ① TO 无行                 ⇒ FROM 行【整行】搬到 TO 的 key（原值照搬）
     * ② TO 有行 + 集号【匹配】   ⇒ 保留 TO 那一行，只把 position 覆盖为 max
     * ③ TO 有行 + 集号【不匹配】 ⇒ TO 行**完全不动**，FROM 行删掉
     *                              （= "只保留新源自己的记录"）
     * ```
     *
     * ★ m00753 ④：为什么 TO 无行时**不**重置为 0
     * ```text
     * ① 裁决里那句"集号不同 ⇒ 只保留新源自己的记录"是【冲突消解】规则；
     *    TO 无行时**不存在**"新源自己的记录" ⇒ 前提不成立 ⇒ 不触发
     * ② ★★ TO 无行是**最常见**的触发场景（用户因为当前源卡/坏而换源，
     *    新源从没看过）。在那里重置为 0 ⇒ 每次换源都丢进度 ⇒ 功能变成有害的
     * ③ "宁可从头，不要错位"约束的是"我们**知道**会错位"的情形
     *    （两边都有行且集号不同），不是"我们不知道"的情形
     * ```
     *
     * ★ m00753 ⑤：集号匹配的三态判定
     * ```text
     * 两边都解析不出集号（都 null） ⇒ **视为匹配**（单片：position 是同一段
     *                                视频的时间偏移，携带有意义）
     * 只有一侧 null               ⇒ **不匹配**（取保守侧）
     * 两边都有且相等              ⇒ 匹配
     * 两边都有且不等              ⇒ 不匹配
     * ```
     * ⇒ 实现上就是 `ep_f == ep_t` 的 `Option` 比较：`None == None` 为真，
     *   `None == Some(_)` 为假 —— **恰好**就是上面四条。
     *
     * ## 字段级规则
     *
     * | 字段 | 取值 | 理由 |
     * |---|---|---|
     * | `position` | **max(FROM, TO)** | ★ m00753 ③：单调不减 —— 换源不该让进度**倒退**（与 Legado 在 (chapterIndex, chapterPos) 上取单调 max 一致）。m00370 的"取 FROM"是**没有集号概念时**定的，已被取代 |
     * | `following` / `favorited` | **OR** | 两者是**独立位**（`store.rs` 与 `detail_page.dart` 的长注释） |
     * | `title` / `cover` / `episode_id` / `episode_title` / `duration` | **TO 的** | 行现在属于新源，内容元数据应反映新源（m00753 ⑦） |
     * | `unread_count` | **max** | 别把"有新集"这个信息丢了 |
     * | `created_at` | **min** | 保留最早那次 |
     * | `updated_at` | **max** | LWW 依据（m00753 ⑦：用户正在看时周期性保存会自然刷新它） |
     * | `last_episode_count` / `last_episode_title` | **TO 的** | 巡检会刷新它 |
     * | `finished` | **FROM 中 `updated_at` 最新那行的** | ✅ **已裁决**（m01279 第四节 + 2026-10-13 CR #23:2009 细化，见下）—— 取 TO 的会让"继续观看"立刻消失 |
     * | `history.watched_at` | **max** | 最近一次观看（m00589 裁决，m00753 ⑦ 未涉及） |
     * | `skip_markers` 四个端点 | **FROM 的非 null 优先，缺的用 TO 补** | "我看到的设置不该变"比"新源上可能有的旧设置"更可预测 |
     *
     * ## ✅ `finished` 取 **FROM 的** —— 已裁决（m01279 第四节）
     *
     * ```text
     * m00753 ⑦ 说"保留 TO 那一行，只把 position 覆盖为 max"——
     *   字面读 ⇒ finished 取 TO 的；
     *   但它的括注只列了 duration / episode_title / updated_at（**内容**列），
     *   理由是"行现在属于新源" ⇒ 那是**内容身份**论证，对**用户状态**列不成立。
     *
     * ★ Lead 已就此补一条裁决（m01279 第四节）：
     *   「`finished` **保持取 FROM 的**，与 ⑦『只覆盖 position』的字面不同，
     *     理由是**行为**：TO.finished=true + FROM=false 时若取 TO，
     *     `continue_watching` 的 `finished=0` 过滤会把这一行**立刻从
     *     「继续观看」里抹掉** —— 用户刚换源就看到记录"消失"，
     *     正是 task-67 要消灭的那类症状。」
     * ```
     *
     * ⇒ **已裁决：取 FROM 的**（`finished: f.finished`）。这不是待复核项，
     *   而是最终规格 —— 谁要改成 TO 的，必须先推翻上面那条**行为**论证。
     *
     * ★★★ 2026-10-13 细化（CodeRabbit #23:2009 —— 原实现有个**顺序**漏洞）：
     *   FROM 可能有多行（每集一行）都配到**同一个** TO 行，而 `finished: f.finished`
     *   的字面语义是「**最后迭代到**的那条 FROM 行说了算」——
     *   读 FROM 的 SQL 原先**没有 `ORDER BY`** ⇒ SQLite 不承诺顺序 ⇒
     *   `finished` 变成**不确定**值：
     * ```text
     * FROM A(position 800, finished=false, updated_at 2000)
     * FROM B(position  50, finished=true , updated_at 1000)
     * 若 B 最后迭代 ⇒ 落库 position=800 + finished=true
     *   ⇒ continue_watching 的 `finished=0` 过滤把整条**丢掉**
     *   ⇒ 用户换源后「继续观看」入口**消失**（正是本节要消灭的症状）
     * ```
     *   ⇒ 修法：读 FROM 的 SQL 加 `ORDER BY updated_at ASC`
     *     （见 `repoint_item` 里读 FROM 那段的完整论证）⇒
     *     **`finished` = `updated_at` 最新那条 FROM 行的值**，可复现。
     *   ★ `position` 取 max 与迭代顺序**无关**，本子句只决定 `finished`。
     *   ★ 回归锁：`repoint_finished_follows_newest_from_row`。
     *
     * # ★ 旧行 **DELETE**，不是 tombstone
     *
     * ```text
     * ① progress / history **根本没有 deleted 列** ⇒ 墓碑那套在它们身上不适用；
     *    若 favorites 单独留墓碑，三个表口径就不一致
     * ② 留墓碑会让 list_favorites(include_deleted:true)（**备份导出**在用）
     *    把同一部作品数成两条 ⇒ 备份里出现重复 ⇒ 与"合并"目标自相矛盾
     * ```
     *
     * # 幂等 / 边界
     *
     * ```text
     * · from_key == to_key        ⇒ 直接返回（什么都不做）
     * · from 四张表都没有记录      ⇒ 什么都不做（**不报错**）
     * · to 已有行（如《老舅》）    ⇒ 按上表合并，★ 不丢字段、不产生重复
     * ```
     */
    pub fn repoint_item(&self, from_key: &str, to_key: &str) -> Result<(), String> {
        if from_key == to_key {
            return Ok(());
        }
        /*
         * ★ provider / native_id 从 **to_key 解析**，而不是让调用方传 ——
         *   理由是"新行的 provider 必须与新 key 一致"是**不变量**，
         *   让调用方传就多了一个能传错的自由度（且传错不报错，只会静默不一致）。
         */
        let (to_provider, to_native_id) = split_item_key(to_key)?;
        /*
         * ★ `from_key` 也要**校验**（不只是 to_key）
         *
         * 若只校验 to_key：一个拼错的 from_key（如漏了冒号）会**静默地**
         * 什么都不做 —— 用户以为记录搬过去了，实际没有。
         * 本项目反复强调"失败要响亮，不许静默吞掉" ⇒ 两个都校验。
         */
        let _ = split_item_key(from_key)?;

        let conn = self.conn.lock().unwrap();

        /*
         * ⚠️ `unchecked_transaction` 而不是 `transaction`：
         *    `transaction()` 要 `&mut Connection`，而这里只借到 `MutexGuard`。
         *    与 `save_platform_history` 用的是同一个手法（本文件已有先例）。
         */
        let tx = conn
            .unchecked_transaction()
            .map_err(|e| format!("换源迁移开启事务失败: {e}"))?;

        // ── ① favorites（收藏 + 追更，两个独立位取 OR）──
        {
            let from: Option<Favorite> = tx
                .query_row(
                    &format!("SELECT {FAV_COLS} FROM favorites WHERE key=?1"),
                    params![from_key],
                    row_to_favorite,
                )
                .optional()
                .map_err(|e| format!("换源迁移：读 favorites 失败: {e}"))?;

            if let Some(f) = from {
                let to: Option<Favorite> = tx
                    .query_row(
                        &format!("SELECT {FAV_COLS} FROM favorites WHERE key=?1"),
                        params![to_key],
                        row_to_favorite,
                    )
                    .optional()
                    .map_err(|e| format!("换源迁移：读 favorites(目标) 失败: {e}"))?;

                let merged = match to {
                    None => Favorite {
                        key: to_key.to_string(),
                        provider: to_provider.clone(),
                        native_id: to_native_id.clone(),
                        ..f
                    },
                    Some(t) => Favorite {
                        key: to_key.to_string(),
                        provider: to_provider.clone(),
                        native_id: to_native_id.clone(),
                        // ★ 标题/封面取 TO 的（用户正在看新源），目标缺封面时保留原封面
                        title: t.title,
                        cover: t
                            .cover
                            .filter(|s| !s.trim().is_empty())
                            .or(f.cover),
                        group_name: t.group_name,
                        kind: t.kind,
                        // ★ 两个独立位取 OR
                        favorited: f.favorited || t.favorited,
                        following: f.following || t.following,
                        // ★ 巡检基准取 TO 的
                        last_episode_count: t.last_episode_count,
                        last_episode_title: t.last_episode_title,
                        // ★ 未读取 max
                        unread_count: f.unread_count.max(t.unread_count),
                        last_checked_at: f.last_checked_at.max(t.last_checked_at),
                        last_update_at: f.last_update_at.max(t.last_update_at),
                        note: t.note.or(f.note),
                        // ★ created 取 min，updated 取 max
                        created_at: f.created_at.min(t.created_at),
                        updated_at: f.updated_at.max(t.updated_at),
                        // ★ 合并后这行必须"活着"（否则用户会看到收藏凭空消失）
                        deleted: f.deleted && t.deleted,
                    },
                };
                tx.execute(
                    &format!(
                        "INSERT INTO favorites ({FAV_COLS}) \
                         VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18) \
                         ON CONFLICT(key) DO UPDATE SET \
                           provider=excluded.provider, native_id=excluded.native_id, \
                           title=excluded.title, cover=excluded.cover, \
                           group_name=excluded.group_name, kind=excluded.kind, \
                           favorited=excluded.favorited, following=excluded.following, \
                           last_episode_count=excluded.last_episode_count, \
                           last_episode_title=excluded.last_episode_title, \
                           unread_count=excluded.unread_count, \
                           last_checked_at=excluded.last_checked_at, \
                           last_update_at=excluded.last_update_at, \
                           note=excluded.note, created_at=excluded.created_at, \
                           updated_at=excluded.updated_at, deleted=excluded.deleted"
                    ),
                    params![
                        merged.key,
                        merged.provider,
                        merged.native_id,
                        merged.title,
                        merged.cover,
                        merged.group_name,
                        merged.kind,
                        merged.favorited as i32,
                        merged.following as i32,
                        merged.last_episode_count as i64,
                        merged.last_episode_title,
                        merged.unread_count as i64,
                        merged.last_checked_at,
                        merged.last_update_at,
                        merged.note,
                        merged.created_at,
                        merged.updated_at,
                        merged.deleted as i32,
                    ],
                )
                .map_err(|e| format!("换源迁移：写 favorites 失败: {e}"))?;

                tx.execute("DELETE FROM favorites WHERE key=?1", params![from_key])
                    .map_err(|e| format!("换源迁移：删旧 favorites 失败: {e}"))?;

                let tomb_ts = chrono::Utc::now()
                    .timestamp_millis()
                    .max(f.updated_at.saturating_add(1));
                tx.execute(
                    "INSERT INTO sync_tombstones (plane, key, provider, native_id, episode_id, deleted_at) \
                     VALUES ('favorites', ?1, ?2, ?3, NULL, ?4) \
                     ON CONFLICT(plane, key) DO UPDATE SET \
                       provider=excluded.provider, native_id=excluded.native_id, \
                       deleted_at=MAX(sync_tombstones.deleted_at, excluded.deleted_at)",
                    params![from_key, f.provider, f.native_id, tomb_ts],
                )
                .map_err(|e| format!("换源迁移：写 favorites 同步墓碑失败: {e}"))?;
                tx.execute(
                    "DELETE FROM sync_tombstones WHERE plane='favorites' AND key=?1",
                    params![to_key],
                )
                .map_err(|e| format!("换源迁移：清理目标 favorites 墓碑失败: {e}"))?;
            }
        }

        // ── ② progress（★ 按集：FROM 的每一集分别走三态）──
        {
            /*
             * ══════════════════════════════════════════════════════════════
             * ★★★ 2026-10-12 按集扩容后：**逐集**迁移
             * ══════════════════════════════════════════════════════════════
             *
             * 老实现只处理「一行」（老 key 是主键）。现在 FROM 作品可能有多行
             * （每集一行）⇒ 必须**逐集**配对：
             *
             * ```text
             * for FROM 的每一集 f:
             *   to_same = TO 里**同一集**的行（按 episode_id 配，退而按集号标题配）
             *   to_same = None + 目标 key 未被 TO 占用 ⇒ f 整行搬到 TO（原值照搬）
             *   to_same = None + 目标 key 已被 TO 占用 ⇒ TO 行不动，f 删掉
             *   to_same = Some ⇒ 保留 TO 行，position 取 max、finished 取 FROM
             * ```
             *
             * ★ 「TO 的哪一行算同一集」的判据：**episode_id 相等优先**；
             *   两边都没有 episode_id（老数据 / 单片）时退化成按
             *   `episode_number_from_title` 的集号比较（老口径的那套，
             *   集号都解析不出 ⇒ 视为同一集）。
             *   这套判据不是新发明 —— 老代码里"集号匹配"就是 `ep_f == ep_t`，
             *   这里只是把它从"整部作品一行"细化到"逐集配对"。
             *
             * ★★★ 第二态（目标 key 已被占用）是 2026-10-13 补的守卫，
             *   见下方 `if to_same.is_none()` 块的论证（#21:1826 Major）。
             *   它正是注释原先写的「TO 行不动，f 删掉」——老实现**有**这条，
             *   按集扩容时丢了，现在补回来。
             *
             * ⚠️ FROM 全部行迁移完成后统一 `DELETE ... WHERE item_key=from_key`
             *    —— 因为逐集 upsert 时新行的 item_key 已经变成 to_key。
             */
            let from_rows: Vec<Progress> = {
                let mut stmt = tx
                    .prepare(&format!(
                        /*
                         * ★★ `ORDER BY updated_at ASC` 是**判据的一部分**（2026-10-13，
                         *    CodeRabbit #23:2009）：下面 Some 臂的 `finished: f.finished`
                         *    语义就是「**最后迭代到**的那条 FROM 行说了算」。没有 ORDER BY 时
                         *    SQLite 不承诺顺序 ⇒ 升序让「`updated_at` 最新」那条最后迭代 ⇒
                         *    `finished` = 用户**最新一次**播放的完成状态（可复现）。
                         *
                         * ```text
                         * FROM A(position 800, finished=false, updated_at 2000)
                         * FROM B(position  50, finished=true , updated_at 1000)
                         * 无 ORDER BY ⇒ 若 B 最后迭代 ⇒ 落库 position=800 + finished=true
                         *   ⇒ continue_watching 的 `finished=0` 过滤把整条**丢掉**
                         *   ⇒ 用户换源后「继续观看」入口**消失**
                         * ```
                         * ⚠️ `position` 取 max 与顺序无关，本子句只决定 `finished`。
                         * ⚠️ 与迁移段那句 `ORDER BY updated_at DESC` 方向相反，**各自自洽**：
                         *    那里要「先插最新」好让 `INSERT OR IGNORE` 撞键时保留最新那条。
                         */
                        "SELECT {PROG_COLS} FROM progress WHERE item_key=?1 \
                         ORDER BY updated_at ASC"
                    ))
                    .map_err(|e| format!("换源迁移：读 progress 失败: {e}"))?;
                let rows = stmt
                    .query_map(params![from_key], row_to_progress)
                    .map_err(|e| format!("换源迁移：读 progress 失败: {e}"))?;
                rows.collect::<Result<Vec<_>, _>>()
                    .map_err(|e| format!("换源迁移：读 progress 失败: {e}"))?
            };
            /*
             * ⚠️ `mut` 是必需的：本循环会**回写**配对结果（见下方
             *    `to_rows[i] = merged`）。不回写 ⇒ 多条 FROM 行配到同一
             *    TO 行时，后一轮用**陈旧**的 `t.position` 算 max，
             *    把前一轮写进去的较大值覆盖掉（用户进度倒退）。
             *    论证与判据见 CodeRabbit #23:1891 / #24:1924 线程。
             */
            let mut to_rows: Vec<Progress> = {
                let mut stmt = tx
                    .prepare(&format!(
                        "SELECT {PROG_COLS} FROM progress WHERE item_key=?1"
                    ))
                    .map_err(|e| format!("换源迁移：读 progress(目标) 失败: {e}"))?;
                let rows = stmt
                    .query_map(params![to_key], row_to_progress)
                    .map_err(|e| format!("换源迁移：读 progress(目标) 失败: {e}"))?;
                rows.collect::<Result<Vec<_>, _>>()
                    .map_err(|e| format!("换源迁移：读 progress(目标) 失败: {e}"))?
            };

            if !from_rows.is_empty() {
                for f in &from_rows {
                    /*
                     * 在 TO 里找**同一集**的行：
                     * ① 两侧 `episode_id` 都非空且**相等** ⇒ 就是同一集（强判据）
                     * ② 其余一切情况（有一侧为空 / 两侧都有但**不相等**）⇒ 一律退化成
                     *    按集号标题配（`episode_number_from_title`）——
                     *    两侧集号都解析不出 ⇒ 视为同一集（单片，老口径语义）
                     *
                     * ★★ ② 里「两侧都有但**不相等**」必须**回退**，不能直接判成不同集：
                     *    跨源时两边的 `episode_id` 属于**各自源的命名空间**
                     *    （srca `48884` / srcv `51463`），恒不相等；
                     *    不回退 ⇒ 同一集被拆成两行（实测见本文件
                     *    `repoint_pairs_across_sources_with_different_episode_id_namespaces`）。
                     *    `local:rewatch-*`（本地缓存页会话）的 `episode_id` 是**文件名**，
                     *    与站点集 id 同样不可比 ⇒ 同样必须回退。
                     *
                     * ⚠️ 2026-10-13 合并 PR #23（origin/main）时的裁决：main 侧写法是
                     *    `(Some(a), Some(b)) if !a.is_empty() && !b.is_empty() => a == b`
                     *    —— 它**没有回退**（`a == b` 为 false 就直接判「不是同一集」），
                     *    与本分支 2026-10-12 修掉的是**同一个** bug。
                     *    ⇒ 取「相等才是真、其余一律回退集号」的**肯定式**匹配。
                     *
                     * ★ 为什么是**下标**而不是引用：每轮写完库后要把合并结果写回
                     *    `to_rows`（内存快照，见下方写回处）。否则 FROM 有两行配到
                     *    **同一个** TO 行时，第二轮会用 TO 的**原始** position 重算 max，
                     *    把第一轮刚写进去的大 position 覆盖成小的 ⇒ 而 FROM 行随后被
                     *    DELETE ⇒ 用户进度**永久丢失**。
                     */
                    let ep_f = episode_number_from_title(f.episode_title.as_deref());
                    let to_idx: Option<usize> = to_rows.iter().position(|t| {
                        /*
                         * ★ 肯定式：只有「两侧都非空且逐字相等」才直接判同一集；
                         *   其余一律回退集号（含两侧都有但不相等的情形）。
                         */
                        if f.episode_id.is_some() && f.episode_id == t.episode_id {
                            return true;
                        }
                        let ep_t = episode_number_from_title(t.episode_title.as_deref());
                        /*
                         * ★ 两侧都解析不出集号 ⇒ 视为同一集（单片；
                         *   原来 episode_id 的同款语义，改由集号表达）。
                         */
                        ep_f == ep_t
                    });

                    /*
                     * ══════════════════════════════════════════════════════════
                     * ★★★ 空集号撞键守卫（CodeRabbit #21:1826 —— Major）
                     * ══════════════════════════════════════════════════════════
                     *
                     * 两边的 episode_id **都为空**时，目标 key 退化成
                     * `provider:native_id:`（空串哨兵）—— **整个作品只有一把**。
                     * 于是出现这条路径：
                     *
                     * ```text
                     * FROM a:1  episode_id=None  标题「第08集」 position=700
                     * TO   b:2  episode_id=None  标题「第01集」 position=30
                     *   ↓ 集号 8 ≠ 1 ⇒ to_same = None（"TO 里没有这一集"）
                     *   ↓ 但 progress_key(to,to_id,None) == "b:2:" == TO 行的 key
                     *   ↓ INSERT ... ON CONFLICT(key) DO UPDATE ⇒ 把 TO 的 30 秒
                     *     用 FROM 第08集的 700 秒整行盖掉
                     * ```
                     *
                     * ⇒ 用户看到的是「换源后第 01 集的进度变成了第 08 集的」。
                     *   这正是本函数文档里那条「TO 同一集有行 + 集号不匹配
                     *   ⇒ TO 行不动，f 删掉」的语义 —— 按集扩容时丢了，补回来。
                     *
                     * ★ 判据用 `progress_key` 现算，**不能**用 `t.key`：
                     *   `Progress::key` 可能是空串（本函数自己构造的行就是），
                     *   只有现算出来的 key 才与 INSERT 的冲突目标同口径。
                     * ★ 只用 `to_same.is_none()` 时守：`Some` 臂走的是
                     *   「保留 TO 行 + max(position)」，那是**同一集**的正常合并，
                     *   不能因为 key 相同就丢。
                     */
                    if to_idx.is_none()
                        && to_rows.iter().any(|t| {
                            progress_key(&t.provider, &t.native_id, t.episode_id.as_deref())
                                == progress_key(
                                    &to_provider,
                                    &to_native_id,
                                    f.episode_id.as_deref(),
                                )
                        })
                    {
                        /*
                         * ★ 直接跳过 ⇒ 这一集的 FROM 行既不搬也不写
                         *   （循环末尾统一 `DELETE ... WHERE item_key=from_key`
                         *   会把它删掉）⇒ TO 那一行**一个字节都不动**。
                         */
                        continue;
                    }
                    /*
                     * ★ 借出 `&to_rows[i]` 只是为了让两条臂的形状与改前一致；
                     *   这个借用在本行 match 结束时即失效，后面才能写回。
                     */
                    let merged = match to_idx.map(|i| &to_rows[i]) {
                        None => Progress {
                            key: String::new(), // 落库时由 progress_key 重算
                            provider: to_provider.clone(),
                            native_id: to_native_id.clone(),
                            ..f.clone()
                        },
                        Some(t) => {
                            /*
                             * ★ 集号匹配（走到这里必然匹配：要么 episode_id 相等，
                             *   要么集号标题解析相等）⇒ 保留 TO 行，
                             *   position 取 max、finished 取 FROM，其余列取 TO。
                             *   规则与老实现逐字一致（m00753 ③⑦ / m01279）。
                             */
                            Progress {
                                key: String::new(), // 落库时由 progress_key 重算
                                provider: to_provider.clone(),
                                native_id: to_native_id.clone(),
                                cover: t
                                    .cover
                                    .clone()
                                    .filter(|s| !s.trim().is_empty())
                                    .or_else(|| f.cover.clone()),
                                // ★ position 单调不减 —— 换源不该让进度倒退
                                position: f.position.max(t.position),
                                /*
                                 * ✅ `finished` 取 **FROM** 的 —— **已裁决**
                                 *    （m01279 第四节）。完整论证见 `repoint_item`
                                 *    文档的「`finished` 取 FROM 的」一节。
                                 */
                                finished: f.finished,
                                // ★ 其余列（title/episode_id/episode_title/
                                //   duration/updated_at）保持 **TO** 的（m00753 ⑦）
                                ..t.clone()
                            }
                        }
                    };

                    /*
                     * ⚠️ 这里**不能**复用 `upsert_progress` —— 它带
                     *    `title = CASE WHEN excluded.title <> '' ...` 的空值守卫，
                     *    而本操作要的是**精确写入合并结果**。
                     * ⚠️ 但 key/item_key **必须**与 `upsert_progress` 同一口径
                     *    ⇒ 用同一对生成函数（`progress_key` / `item_key_of`）。
                     */
                    let new_key = progress_key(
                        &merged.provider,
                        &merged.native_id,
                        merged.episode_id.as_deref(),
                    );
                    let new_item_key = item_key_of(&merged.provider, &merged.native_id);
                    tx.execute(
                        r#"INSERT INTO progress
                             (key,item_key,provider,native_id,title,cover,episode_id,
                              episode_title,position,duration,finished,updated_at)
                           VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12)
                           ON CONFLICT(key) DO UPDATE SET
                             item_key=excluded.item_key,
                             provider=excluded.provider, native_id=excluded.native_id,
                             title=excluded.title, cover=excluded.cover,
                             episode_id=excluded.episode_id,
                             episode_title=excluded.episode_title,
                             position=excluded.position, duration=excluded.duration,
                             finished=excluded.finished, updated_at=excluded.updated_at"#,
                        params![
                            new_key,
                            new_item_key,
                            merged.provider,
                            merged.native_id,
                            merged.title,
                            merged.cover,
                            merged.episode_id,
                            merged.episode_title,
                            merged.position as i64,
                            merged.duration as i64,
                            merged.finished as i32,
                            merged.updated_at,
                        ],
                    )
                    .map_err(|e| format!("换源迁移：写 progress 失败: {e}"))?;

                    /*
                     * ══════════════════════════════════════════════════════
                     * ★★★ 把刚写进去的那一行**同步回内存快照**（2026-10-13 修正）
                     * ══════════════════════════════════════════════════════
                     *
                     * `to_rows` 是循环**开始前**读的一次快照，而 `to_idx` 每轮
                     * 都在它上面查 —— 不写回的话，TO 里同一集的行会一直停留在
                     * **原始值**：
                     *
                     * ```text
                     * FROM 两行都配到同一个 TO 行（TO.position = 100）：
                     *   第一轮 f.position = 800 ⇒ 写 max(800, 100) = 800 ✅
                     *   第二轮 f.position =  50 ⇒ 用**原始** 100 重算
                     *                            max(50, 100) = 100 ⇒ 覆盖成 100 ❌
                     * 随后 FROM 的全部行被 DELETE ⇒ 用户 800 秒**永久丢失**
                     * ```
                     *
                     * `finished` 同理：会变成**最后一个** FROM 行的值，取决于
                     * `from_rows` 的读取顺序（SQLite 未承诺顺序）⇒ 不确定。
                     * 本函数上面声明的「position 单调不减」在写回前**不成立**。
                     *
                     * ⚠️ 写回的是 `merged`（provider/native_id 已改成 TO 的），
                     *    下一轮从它算 max ⇒ 内存与库里的行**始终同值**。
                     * ⚠️ `merged` 在此之前只被 `params!` **借**过（`&$param`），
                     *    所有权仍完整 ⇒ 可以直接 move 进快照。
                     */
                    if let Some(i) = to_idx {
                        to_rows[i] = merged;
                    }
                }

                /*
                 * ★ 删掉 FROM 作品的**全部旧行**（逐集 upsert 后它们还留着，
                 *   item_key 仍是 from_key），并写同步墓碑防云端复活。
                 */
                let now_ms = chrono::Utc::now().timestamp_millis();
                for f in &from_rows {
                    let old_key = progress_key(&f.provider, &f.native_id, f.episode_id.as_deref());
                    let tomb_ts = now_ms.max(f.updated_at.saturating_add(1));
                    tx.execute(
                        "INSERT INTO sync_tombstones (plane, key, provider, native_id, episode_id, deleted_at) \
                         VALUES ('progress', ?1, ?2, ?3, ?4, ?5) \
                         ON CONFLICT(plane, key) DO UPDATE SET \
                           provider=excluded.provider, native_id=excluded.native_id, \
                           episode_id=excluded.episode_id, \
                           deleted_at=MAX(sync_tombstones.deleted_at, excluded.deleted_at)",
                        params![old_key, f.provider, f.native_id, f.episode_id, tomb_ts],
                    )
                    .map_err(|e| format!("换源迁移：写 progress 同步墓碑失败: {e}"))?;
                }
                tx.execute(
                    "DELETE FROM sync_tombstones WHERE plane='progress' AND provider=?1 AND native_id=?2",
                    params![to_provider, to_native_id],
                )
                .map_err(|e| format!("换源迁移：清理目标 progress 墓碑失败: {e}"))?;
                tx.execute(
                    "DELETE FROM progress WHERE item_key=?1",
                    params![from_key],
                )
                .map_err(|e| format!("换源迁移：删旧 progress 失败: {e}"))?;
            }
        }

        // ── ③ history（与 progress 同一套三态；watched_at 取 max）──
        {
            let from: Option<HistoryEntry> = tx
                .query_row(
                    &format!("SELECT {HIST_COLS} FROM history WHERE key=?1"),
                    params![from_key],
                    row_to_history,
                )
                .optional()
                .map_err(|e| format!("换源迁移：读 history 失败: {e}"))?;

            if let Some(f) = from {
                let to: Option<HistoryEntry> = tx
                    .query_row(
                        &format!("SELECT {HIST_COLS} FROM history WHERE key=?1"),
                        params![to_key],
                        row_to_history,
                    )
                    .optional()
                    .map_err(|e| format!("换源迁移：读 history(目标) 失败: {e}"))?;

                /*
                 * ★ history 走**与 progress 完全相同**的三态 —— 理由：
                 *   两张表的 (position, duration, episode_title) 语义一致，
                 *   若只给 progress 加集号守卫，同一部作品在两张表里会
                 *   **各说各话**（一张携带、一张不携带）⇒ 更难解释的 bug。
                 */
                let merged = match to {
                    None => HistoryEntry {
                        key: to_key.to_string(),
                        provider: to_provider.clone(),
                        native_id: to_native_id.clone(),
                        ..f
                    },
                    Some(t) => {
                        let ep_f = episode_number_from_title(f.episode_title.as_deref());
                        let ep_t = episode_number_from_title(t.episode_title.as_deref());
                        if ep_f == ep_t {
                            HistoryEntry {
                                key: to_key.to_string(),
                                provider: to_provider.clone(),
                                native_id: to_native_id.clone(),
                                cover: t
                                    .cover
                                    .filter(|s| !s.trim().is_empty())
                                    .or(f.cover),
                                // ★★ 与 progress 同一规则：单调不减（m00753 ③）
                                position: f.position.max(t.position),
                                // ★ 最近一次观看取 max（m00589 裁决，未被取代）
                                watched_at: f.watched_at.max(t.watched_at),
                                // ★ title / episode_title / duration 保持 TO 的
                                ..t
                            }
                        } else {
                            // ★ 集号不匹配 ⇒ TO 行完全不动（同 progress）
                            t
                        }
                    }
                };
                tx.execute(
                    &format!(
                        "INSERT INTO history ({HIST_COLS}) \
                         VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9) \
                         ON CONFLICT(key) DO UPDATE SET \
                           provider=excluded.provider, native_id=excluded.native_id, \
                           title=excluded.title, cover=excluded.cover, \
                           episode_title=excluded.episode_title, \
                           position=excluded.position, duration=excluded.duration, \
                           watched_at=excluded.watched_at"
                    ),
                    params![
                        merged.key,
                        merged.provider,
                        merged.native_id,
                        merged.title,
                        merged.cover,
                        merged.episode_title,
                        merged.position as i64,
                        merged.duration as i64,
                        merged.watched_at,
                    ],
                )
                .map_err(|e| format!("换源迁移：写 history 失败: {e}"))?;

                tx.execute("DELETE FROM history WHERE key=?1", params![from_key])
                    .map_err(|e| format!("换源迁移：删旧 history 失败: {e}"))?;
            }
        }

        // ── ④ skip_markers（★ 同一个坑，别漏：也是 provider:id 分键）──
        {
            let from: Option<SkipMarker> = tx
                .query_row(
                    &format!("SELECT {} FROM skip_markers WHERE key=?1", Self::SKIP_COLS),
                    params![from_key],
                    Self::row_to_skip,
                )
                .optional()
                .map_err(|e| format!("换源迁移：读 skip_markers 失败: {e}"))?;

            if let Some(f) = from {
                let to: Option<SkipMarker> = tx
                    .query_row(
                        &format!("SELECT {} FROM skip_markers WHERE key=?1", Self::SKIP_COLS),
                        params![to_key],
                        Self::row_to_skip,
                    )
                    .optional()
                    .map_err(|e| format!("换源迁移：读 skip_markers(目标) 失败: {e}"))?;

                /*
                 * ★ 四个端点：**FROM 的非 null 优先，缺的用 TO 补**
                 *   论证（Lead 裁决）：用户刚设好的片头片尾要**跟着内容走**；
                 *   换源后"我看到的设置不该变"比"新源上可能存在的旧设置"更可预测。
                 */
                let merged = match to {
                    None => SkipMarker {
                        key: to_key.to_string(),
                        provider: to_provider.clone(),
                        native_id: to_native_id.clone(),
                        ..f
                    },
                    Some(t) => SkipMarker {
                        key: to_key.to_string(),
                        provider: to_provider.clone(),
                        native_id: to_native_id.clone(),
                        title: t.title,
                        intro_start: f.intro_start.or(t.intro_start),
                        intro_end: f.intro_end.or(t.intro_end),
                        outro_start: f.outro_start.or(t.outro_start),
                        outro_end: f.outro_end.or(t.outro_end),
                        auto_skip: f.auto_skip.or(t.auto_skip),
                        /*
                         * ★★★ 中插：**并集**（from ∪ to），不是取其一、更不是清空。
                         *
                         * 论证：片头/片尾各只有一对端点，所以"from 优先、缺的用 to 补"
                         * 是对的；而中插是**多段**，"取其一"会静默丢掉另一侧用户标过的广告
                         * （换源后广告又冒出来，用户会以为设置丢了）。
                         * ⇒ 合并 + 按起点排序 + 去重。
                         */
                        midrolls: merge_spans(&f.midrolls, &t.midrolls),
                        updated_at: f.updated_at.max(t.updated_at),
                    },
                };
                tx.execute(
                    &format!(
                        "INSERT INTO skip_markers ({}) \
                         VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11) \
                         ON CONFLICT(key) DO UPDATE SET \
                           provider=excluded.provider, native_id=excluded.native_id, \
                           title=excluded.title, intro_start=excluded.intro_start, \
                           intro_end=excluded.intro_end, outro_start=excluded.outro_start, \
                           outro_end=excluded.outro_end, auto_skip=excluded.auto_skip, \
                           midrolls=excluded.midrolls, \
                           updated_at=excluded.updated_at",
                        Self::SKIP_COLS
                    ),
                    params![
                        merged.key,
                        merged.provider,
                        merged.native_id,
                        merged.title,
                        merged.intro_start.map(|v| v as i64),
                        merged.intro_end.map(|v| v as i64),
                        merged.outro_start.map(|v| v as i64),
                        merged.outro_end.map(|v| v as i64),
                        merged.auto_skip.map(|v| v as i32),
                        merged.updated_at,
                        // ★ 中插跟着搬（不是 "[]" —— 那等于静默丢用户数据）
                        serde_json::to_string(&merged.midrolls)
                            .unwrap_or_else(|_| "[]".to_string()),
                    ],
                )
                .map_err(|e| format!("换源迁移：写 skip_markers 失败: {e}"))?;

                /*
                 * ★★★ 旧行必须删掉（与 favorites / progress / history 三张表一致）
                 *
                 * ══════════════════════════════════════════════════════
                 * ⚠️ 这一行曾被**变异测试脚本删掉**且**没有还原**
                 *    （原地留了一句 `// MUT: skip_markers 的旧行没删`）
                 * ══════════════════════════════════════════════════════
                 *
                 * # 后果（不是"少删一行数据"这么轻）
                 * ```text
                 * 换源后：新键有 merged 行 ✓，旧键**还留着原行**
                 * ⇒ `list_skip_markers()` 返回**两条**同一部作品
                 * ⇒ 用户在片头片尾页看到重复条目；
                 *   且**两个 key 的端点可能不同**（合并时是 FROM 优先，
                 *   但旧行没动 ⇒ 旧行保持原样）⇒ 「我设的片头怎么变了/多了一条」
                 * ```
                 *
                 * # 为什么两条 Rust 测试当场就红了
                 * ```text
                 * store::tests::repoint_moves_all_four_tables_and_deletes_old_rows
                 *   panicked: 旧跳过点必须删掉
                 * store::tests::repoint_skip_markers_prefers_from_and_fills_from_to
                 *   panicked: 旧行必须删掉
                 * ```
                 * ★ 也就是说：**测试一直在守着这条**，是变异脚本没还原干净。
                 * ⇒ 教训（本仓铁律）：**变异脚本必须能证明自己还原干净**
                 *   （逐字节哈希 + 复跑全绿），否则它会**把缺陷留在代码里**。
                 */
                tx.execute("DELETE FROM skip_markers WHERE key=?1", params![from_key])
                    .map_err(|e| format!("换源迁移：删旧 skip_markers 失败: {e}"))?;
            }
        }

        // ── ⑤ skip_memory（T7：与 ④ 同一套手法 —— FROM 非 null 优先，缺的用 TO 补）──
        {
            let from: Option<SkipMemory> = tx
                .query_row(
                    &format!("SELECT {} FROM skip_memory WHERE key=?1", Self::SKIP_MEMORY_COLS),
                    params![from_key],
                    Self::row_to_memory,
                )
                .optional()
                .map_err(|e| format!("换源迁移：读 skip_memory 失败: {e}"))?;

            if let Some(f) = from {
                let to: Option<SkipMemory> = tx
                    .query_row(
                        &format!("SELECT {} FROM skip_memory WHERE key=?1", Self::SKIP_MEMORY_COLS),
                        params![to_key],
                        Self::row_to_memory,
                    )
                    .optional()
                    .map_err(|e| format!("换源迁移：读 skip_memory(目标) 失败: {e}"))?;

                let merged = match to {
                    None => SkipMemory {
                        key: to_key.to_string(),
                        provider: to_provider.clone(),
                        native_id: to_native_id.clone(),
                        ..f
                    },
                    Some(t) => SkipMemory {
                        key: to_key.to_string(),
                        provider: to_provider.clone(),
                        native_id: to_native_id.clone(),
                        title: t.title,
                        intro_end: f.intro_end.or(t.intro_end),
                        outro_start: f.outro_start.or(t.outro_start),
                        updated_at: f.updated_at.max(t.updated_at),
                    },
                };
                tx.execute(
                    &format!(
                        "INSERT INTO skip_memory ({}) \
                         VALUES (?1,?2,?3,?4,?5,?6,?7) \
                         ON CONFLICT(key) DO UPDATE SET \
                           provider=excluded.provider, native_id=excluded.native_id, \
                           title=excluded.title, intro_end=excluded.intro_end, \
                           outro_start=excluded.outro_start, updated_at=excluded.updated_at",
                        Self::SKIP_MEMORY_COLS
                    ),
                    params![
                        merged.key,
                        merged.provider,
                        merged.native_id,
                        merged.title,
                        merged.intro_end.map(|v| v as i64),
                        merged.outro_start.map(|v| v as i64),
                        merged.updated_at,
                    ],
                )
                .map_err(|e| format!("换源迁移：写 skip_memory 失败: {e}"))?;

                tx.execute("DELETE FROM skip_memory WHERE key=?1", params![from_key])
                    .map_err(|e| format!("换源迁移：删旧 skip_memory 失败: {e}"))?;
            }
        }

        tx.commit()
            .map_err(|e| format!("换源迁移提交事务失败: {e}"))?;
        Ok(())
    }

    // ─────────────────── 平台历史备份（备份平面） ───────────────────

    pub fn save_platform_history(
        &self,
        provider: &str,
        device_id: &str,
        records: &[UserRecord],
    ) -> Result<usize, String> {
        let conn = self.conn.lock().unwrap();
        let now = chrono::Utc::now().timestamp_millis();
        let tx = conn.unchecked_transaction().map_err(|e| e.to_string())?;
        let mut n = 0;
        for r in records {
            tx.execute(
                r#"INSERT INTO platform_history
                     (key,provider,native_id,title,cover,episode_title,position,duration,platform_time,captured_at,device_id)
                   VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)
                   ON CONFLICT(key) DO UPDATE SET
                     position=excluded.position, duration=excluded.duration,
                     platform_time=excluded.platform_time, captured_at=excluded.captured_at"#,
                params![
                    r.key, provider, r.native_id, r.title, r.cover,
                    r.payload.get("episode_title").and_then(|v| v.as_str()),
                    r.position.unwrap_or(0) as i64,
                    r.duration.unwrap_or(0) as i64,
                    // 平台自己的时间戳优先
                    r.payload.get("platform_time").and_then(|v| v.as_i64()).unwrap_or(r.updated_at),
                    now, device_id
                ],
            )
            .map_err(|e| e.to_string())?;
            n += 1;
        }
        tx.commit().map_err(|e| e.to_string())?;
        Ok(n)
    }

    pub fn list_platform_history(&self, limit: u32) -> Result<Vec<serde_json::Value>, String> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(
                "SELECT key,provider,native_id,title,cover,episode_title,position,duration,platform_time,captured_at
                 FROM platform_history ORDER BY platform_time DESC LIMIT ?1",
            )
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(params![limit], |r| {
                Ok(serde_json::json!({
                    "key": r.get::<_, String>(0)?,
                    "provider": r.get::<_, String>(1)?,
                    "native_id": r.get::<_, String>(2)?,
                    "title": r.get::<_, String>(3)?,
                    "cover": r.get::<_, Option<String>>(4)?,
                    "episode_title": r.get::<_, Option<String>>(5)?,
                    "position": r.get::<_, i64>(6)?,
                    "duration": r.get::<_, i64>(7)?,
                    "platform_time": r.get::<_, i64>(8)?,
                    "captured_at": r.get::<_, i64>(9)?,
                }))
            })
            .map_err(|e| e.to_string())?;
        rows.collect::<Result<Vec<_>, _>>().map_err(|e| e.to_string())
    }

    // ─────────────────── 同步元数据 ───────────────────

    pub fn set_meta(&self, k: &str, v: &str) -> Result<(), String> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO sync_meta(k,v) VALUES(?1,?2) ON CONFLICT(k) DO UPDATE SET v=excluded.v",
            params![k, v],
        )
        .map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn get_meta(&self, k: &str) -> Result<Option<String>, String> {
        let conn = self.conn.lock().unwrap();
        conn.query_row("SELECT v FROM sync_meta WHERE k=?1", params![k], |r| r.get(0))
            .optional()
            .map_err(|e| e.to_string())
    }

    /// 只读查询收藏/追更/观看历史/观看进度引用的全部 provider ID，用于迁移择主。
    pub fn referenced_providers(&self) -> std::collections::HashSet<String> {
        let mut out = std::collections::HashSet::new();
        let Ok(conn) = self.conn.lock() else {
            return out;
        };
        for sql in [
            "SELECT DISTINCT provider FROM favorites WHERE deleted = 0",
            "SELECT DISTINCT provider FROM history",
            "SELECT DISTINCT provider FROM progress",
        ] {
            if let Ok(mut stmt) = conn.prepare(sql) {
                if let Ok(rows) = stmt.query_map([], |r| r.get::<_, String>(0)) {
                    for id in rows.flatten() {
                        if !id.is_empty() {
                            out.insert(id);
                        }
                    }
                }
            }
        }
        out
    }
}

/// 把 `<provider>:<native_id>` 拆成两半
///
/// # 为什么用 `split_once` 而不是 `split(':')`
///
/// `native_id` **本身可能含冒号** —— 实测用户库里有：
/// ```text
/// srcv:av:BV1Bfex6tEEH        provider=srcv  native_id=av:BV1Bfex6tEEH
/// srcv:srcv:av:BV1B8ZJYTEPg  ★ provider=srcv  native_id=srcv:av:BV1B8ZJYTEPg
/// ```
/// ⇒ 只能按**第一个**冒号切。用 `split(':')` 取第二段会把
///   `native_id` 截断成 `av`（**静默**写错 provider/native_id）。
///
/// ★ 与 `commands_write::item_key`（`format!("{provider}:{id}")`）是**逆运算**，
///   两处必须同时成立。
fn split_item_key(key: &str) -> Result<(String, String), String> {
    match key.split_once(':') {
        Some((p, id)) if !p.is_empty() && !id.is_empty() => {
            Ok((p.to_string(), id.to_string()))
        }
        _ => Err(format!("非法的记录 key（应为 <provider>:<id>）: {key:?}")),
    }
}

/// `progress` 的**按集主键** —— 全仓库**唯一**的生成点
///
/// ```text
/// progress_key(provider, native_id, episode_id)
///   = "{provider}:{native_id}:{episode_id or ''}"
/// ```
///
/// # ★★ 为什么 `episode_id` 为 null 时用**空串哨兵**，而不是留 null
///
/// SQLite 的 `PRIMARY KEY` / `UNIQUE` **允许重复 NULL**（NULL ≠ NULL）——
/// 若把 `episode_id` 直接放进主键，**所有 episode_id 为 NULL 的行会失去唯一约束**
/// ⇒ 同一个单片会被反复插入成几百行。
/// ⇒ 用空串显式表达「没有集号」：`"srcv:BV1: "` 里的第三段是空串，
///   于是 `provider:native_id:` 这个键**唯一**，单片也只有一行。
///
/// # ★★★ 与 `split_item_key`（`<provider>:<native_id>` 的逆运算）的关系
///
/// `split_item_key` 是**作品键**的拆分，本函数产出的是**按集键**——
/// 二者**不是**逆运算（按集键多一段）。换源迁移（`repoint_item`）走的是
/// **作品键**（`item_key` 列），不解析按集键；所以本函数不需要配套的 `split`。
/// ⚠️ 但两者有**共同前缀**：`progress_key` 的前两段就是 `item_key`——
///    生成 `item_key` 只在一处（[`item_key_of`]），别在这里手拼。
pub(crate) fn progress_key(provider: &str, native_id: &str, episode_id: Option<&str>) -> String {
    /*
     * ⚠️ 这里**不做 trim** —— 与迁移 SQL 的 `COALESCE(episode_id,'')` 必须
     *    逐字一致（见 `Db::migrate` 里 progress 重建表的注释）。
     *
     * ══════════════════════════════════════════════════════════════════
     * ★★★ 2026-10-13 修正（CodeRabbit 在 PR #21 / #23 / #24 上各点了一次）
     * ══════════════════════════════════════════════════════════════════
     *
     * 原来这里是 `episode_id.map(str::trim)`，而迁移 SQL 只写
     * `COALESCE(episode_id,'')` —— 两边口径不同：
     *
     * ```text
     * 老库某行 episode_id = " ep1 "
     *   迁移后 key = "p:1: ep1 "     （不 trim）
     *   之后 upsert_progress 同集 ⇒ key = "p:1:ep1"（trim 过）
     *   ⇒ 冲突目标不同 ⇒ **同一集裂成两行**
     *   ⇒ get_progress 按 item_key + updated_at 排序取一行，
     *     在两行之间"跳"；commands_backup 用 progress_key 重建 key 再
     *     get_progress_exact ⇒ 查不到迁移来的那行 ⇒ 时间戳守卫失效
     * ```
     *
     * # 为什么是「都不 trim」而不是「SQL 里也 TRIM」
     *
     * SQLite 的 `TRIM(x)` **默认只去半角空格**（要覆盖 TAB / 换行 得显式
     * 传字符集），而 Rust 的 `str::trim` 按 `char::is_whitespace` 去**所有
     * Unicode 空白**（含 U+3000 全角空格、U+00A0 等）。
     * 两套规则**永远追不平** —— 补字符集也只是把不等价的地方推远一点。
     * ⇒ 唯一能"逐字一致"的规则是：**NULL ⇒ 空串，其余原样**。
     *   代价：老库里带空白的 episode_id 会原样进 key（罕见到可以忽略），
     *   好处：写入口径**只有一条**，不可能再漂移。
     */
    let ep = episode_id.unwrap_or("");
    format!("{provider}:{native_id}:{ep}")
}

/// `progress` 的**作品键**（拆出来单列，索引用）—— 与 `commands_write::item_key` 同构
///
/// ⚠️ 这里再写一遍 `format!("{provider}:{id}")` 是因为 `store.rs` 拿不到
///    `commands_write` 的私有 `item_key`（两者模块边界不同）；两处形状由
///    `split_item_key` 的逆运算契约钉住（`store.rs:1883-1894`）。
fn item_key_of(provider: &str, native_id: &str) -> String {
    format!("{provider}:{native_id}")
}

fn is_inheritable_cover(value: &str) -> bool {
    let trimmed = value.trim();
    !trimmed.is_empty() && !trimmed.starts_with("http://127.0.0.1:")
}

fn lookup_existing_item_cover(
    conn: &Connection,
    item_key: &str,
    provider: &str,
    native_id: &str,
) -> Option<String> {
    let from_progress: Option<String> = conn
        .query_row(
            "SELECT cover FROM progress \
             WHERE item_key=?1 AND cover IS NOT NULL AND TRIM(cover) <> '' \
             ORDER BY updated_at DESC LIMIT 1",
            params![item_key],
            |r| r.get(0),
        )
        .optional()
        .ok()
        .flatten()
        .filter(|s: &String| is_inheritable_cover(s));
    if from_progress.is_some() {
        return from_progress;
    }

    let from_favorite: Option<String> = conn
        .query_row(
            "SELECT cover FROM favorites \
             WHERE key=?1 AND cover IS NOT NULL AND TRIM(cover) <> '' \
             LIMIT 1",
            params![item_key],
            |r| r.get(0),
        )
        .optional()
        .ok()
        .flatten()
        .filter(|s: &String| is_inheritable_cover(s));
    if from_favorite.is_some() {
        return from_favorite;
    }

    conn.query_row(
        "SELECT cover FROM history \
         WHERE provider=?1 AND native_id=?2 AND cover IS NOT NULL AND TRIM(cover) <> '' \
         ORDER BY watched_at DESC LIMIT 1",
        params![provider, native_id],
        |r| r.get(0),
    )
    .optional()
    .ok()
    .flatten()
    .filter(|s: &String| is_inheritable_cover(s))
}

// ─────────────── 集号解析（换源合并用，必须与 Dart 逐字一致）───────────────

/// ECMAScript `\s` 的**显式**等价类 —— 必须逐字对齐 Dart 的 `RegExp` 语义
///
/// # ★★ 为什么**不能**用 Rust 的 `\s`
///
/// ```text
/// Dart 的 RegExp 是 **ECMAScript** 语义；Rust 的 regex 默认 **Unicode** 语义。
/// 两者的 `\s` **不等价**，实测（.probe/t67u_ws_probe.dart）：
///
///   U+0085 NEL   Dart 不认（⇒ null）   Rust `\s` = \p{White_Space} **认**  ⇒ 分歧
///   U+FEFF BOM   Dart **认**（⇒ 1）     Rust `\s` **不认**              ⇒ 分歧
/// ```
/// ⇒ 若照抄 Dart 的 `\s`，Rust 侧会在两个字符上**静默**给出不同答案，
///   而分歧只在"换源合并到底携不携带进度"上体现 —— 最难发现的一类。
///
/// # ECMAScript 的 `\s` = WhiteSpace ∪ LineTerminator
///
/// ```text
/// U+0009 TAB   U+000A LF    U+000B VT    U+000C FF    U+000D CR   U+0020 SP
/// U+00A0 NBSP  U+1680 OGHAM SP
/// U+2000..U+200A（EN QUAD .. HAIR SP）
/// U+2028 LS    U+2029 PS    U+202F NNBSP U+205F MMSP U+3000 IDEOGRAPHIC SP
/// U+FEFF ZWNBSP（★ 是 WhiteSpace，虽然名字叫"零宽"）
/// ```
/// ⚠️ **不含** U+0085（NEL）、**不含** U+200B（ZWSP）—— 实测两者都不匹配。
const ECMA_WS: &str = "\t\n\x0B\x0C\r \u{00A0}\u{1680}\u{2000}-\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}";

/// 编译好的集号正则（只编译一次）
///
/// 等价于 Dart 的 `RegExp(r'第\s*(\d+)\s*[集话話]')`，但：
/// ```text
/// \s ⇒ 显式 ECMA_WS 字符类（见上）
/// \d ⇒ [0-9]（★ 不能用 \d：Rust 的 \d = \p{Nd}，会认阿拉伯-印度数字
///              '第٣集' ⇒ Dart null / Rust 3 ⇒ 分歧）
/// ```
/// ★ 语义也是 leftmost-first（与 ECMAScript 相同）⇒
///   `第1集第2集` 两侧都取**第一个**匹配（实测 = 1）。
fn episode_re() -> &'static regex::Regex {
    static RE: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    RE.get_or_init(|| {
        regex::Regex::new(&format!(
            "第[{ws}]*([0-9]+)[{ws}]*[集话話]",
            ws = ECMA_WS
        ))
        .expect("集号正则必须能编译（写错了就是编译期以外最响的失败）")
    })
}

/// 从「第NN集」这类标题里解析集号（1-based）；解析不出返回 `None`
///
/// # ★★★ 这是 `lib/core/models.dart:1577 episodeNumberFromTitle` 的 **Rust 镜像**
///
/// ```text
/// 两份实现必须**逐字等价** —— 因为换源合并发生在 Rust 侧，
/// 而 Dart 侧手上只有 FROM 那一半（TO 的行只有 Rust 读得到）。
/// 让 Dart 去查 TO 的行会变成"两次 FFI + TOCTOU"，更糟（m00753 ⑥ 的裁决）。
/// ⇒ 两份实现被**同一张夹具**钉住：
///      test/fixtures/episode_number_cases.json
///    Dart 侧：test/t67_episode_fixture_test.dart
///    Rust 侧：本文件的 episode_number_fixture_matches_dart
///   夹具漂了 ⇒ 两侧一起红。
/// ```
///
/// # 与 Dart 版逐条对齐的三个点（都是实测出来的，不是照抄）
///
/// ```text
/// ① 全角数字先归一化（'第０１集' ⇒ '第01集'）—— 与 Dart 的
///    replaceAllMapped(RegExp(r'[０-９]'), -0xFEE0) 同一手法
/// ② 解析用 **i64**：Dart 的 int 在 64 位平台是 i64，
///    int.tryParse('9223372036854775808') ⇒ null（溢出）
///    Rust 若用 u64/u128 会解析成功 ⇒ 分歧（实测钉在夹具里）
/// ③ 前导零：两侧都跳过再判溢出（'09223372036854775808' ⇒ null；
///    '09223372036854775807' ⇒ 9223372036854775807）—— 已实测一致
/// ```
fn episode_number_from_title(title: Option<&str>) -> Option<i64> {
    let t = title?;
    if t.is_empty() {
        return None;
    }
    // ── ① 全角数字 U+FF10..=U+FF19 ⇒ ASCII '0'..='9' ──
    let normalized: String = t
        .chars()
        .map(|c| {
            let u = c as u32;
            if (0xFF10..=0xFF19).contains(&u) {
                char::from_u32(u - 0xFEE0).unwrap_or(c)
            } else {
                c
            }
        })
        .collect();

    // ── ② 匹配（firstMatch 语义由 regex 的 leftmost-first 保证）──
    let caps = episode_re().captures(&normalized)?;
    // ── ③ i64 解析（溢出 ⇒ None，与 Dart int.tryParse 一致）──
    let n: i64 = caps.get(1)?.as_str().parse().ok()?;
    // ── ④ 守卫：0 与负数都不算集号（'第000集' ⇒ None）──
    if n <= 0 {
        return None;
    }
    Some(n)
}

fn row_to_favorite(r: &rusqlite::Row<'_>) -> rusqlite::Result<Favorite> {    Ok(Favorite {
        key: r.get(0)?,
        provider: r.get(1)?,
        native_id: r.get(2)?,
        title: r.get(3)?,
        cover: r.get(4)?,
        group_name: r.get(5)?,
        kind: r.get(6)?,
        favorited: r.get::<_, i32>(7)? != 0,
        following: r.get::<_, i32>(8)? != 0,
        last_episode_count: r.get::<_, i64>(9)? as u32,
        last_episode_title: r.get(10)?,
        unread_count: r.get::<_, i64>(11)? as u32,
        last_checked_at: r.get(12)?,
        last_update_at: r.get(13)?,
        note: r.get(14)?,
        created_at: r.get(15)?,
        updated_at: r.get(16)?,
        deleted: r.get::<_, i32>(17)? != 0,
    })
}

fn row_to_progress(r: &rusqlite::Row<'_>) -> rusqlite::Result<Progress> {
    Ok(Progress {
        key: r.get(0)?,
        provider: r.get(1)?,
        native_id: r.get(2)?,
        title: r.get(3)?,
        cover: r.get(4)?,
        episode_id: r.get(5)?,
        episode_title: r.get(6)?,
        position: r.get::<_, i64>(7)? as u64,
        duration: r.get::<_, i64>(8)? as u64,
        finished: r.get::<_, i32>(9)? != 0,
        updated_at: r.get(10)?,
    })
}

/// `history` 行 → [`HistoryEntry`]
///
/// ⚠️ 下标必须与 [`HIST_COLS`] **逐一对齐**（原先这段是内联在
///    `list_history` 的闭包里的，`repoint_item` 要复用 ⇒ 抽出来）。
fn row_to_history(r: &rusqlite::Row<'_>) -> rusqlite::Result<HistoryEntry> {
    Ok(HistoryEntry {
        key: r.get(0)?,
        provider: r.get(1)?,
        native_id: r.get(2)?,
        title: r.get(3)?,
        cover: r.get(4)?,
        episode_title: r.get(5)?,
        position: r.get::<_, i64>(6)? as u64,
        duration: r.get::<_, i64>(7)? as u64,
        watched_at: r.get(8)?,
    })
}

// ─────────────────────────── 测试 ───────────────────────────

#[cfg(test)]
mod tests {

    // ══════════════════════════════════════════════════════════════════
    //  中插区间 `midrolls` 的**持久化**（2026-10-26）
    //  —— "字段加了但没入库" 是最隐蔽的假实现：内存里对、重启就丢
    // ══════════════════════════════════════════════════════════════════

    use super::*;

    /// 造一条跳过点（不用 `SkipMarker::new` —— 它没有这个构造器）
    fn marker(key: &str, title: &str) -> SkipMarker {
        SkipMarker {
            key: key.into(),
            provider: "p".into(),
            native_id: "n".into(),
            title: title.into(),
            intro_start: None,
            intro_end: None,
            outro_start: None,
            outro_end: None,
            midrolls: Vec::new(),
            auto_skip: None,
            updated_at: 1_700_000_000,
        }
    }

    fn tmp_store(tag: &str) -> (std::path::PathBuf, Db) {
        let dir = std::env::temp_dir().join(format!(
            "store_midroll_{tag}_{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let p = dir.join("s.db");
        let _ = std::fs::remove_file(&p);
        let st = Db::open(&p).expect("建库");
        (p, st)
    }

    fn span(a: u64, b: u64) -> SkipSpan {
        SkipSpan { start: a, end: b }
    }

    // ══════════════════════════════════════════════════════════════════
    //  记忆式跳过 skip_memory（T7）
    //  —— 判据全部注入证红：改坏任何一条 ⇒ 对应用例立刻红
    // ══════════════════════════════════════════════════════════════════

    fn memory(key: &str, intro_end: Option<u64>) -> SkipMemory {
        SkipMemory {
            key: key.into(),
            provider: "p".into(),
            native_id: "n".into(),
            title: "剧".into(),
            intro_end,
            outro_start: None,
            updated_at: 1_700_000_100,
        }
    }

    /// 记忆往返 + **重开库**还在（"真持久化"的唯一证据，同 midrolls 门禁①口径）
    #[test]
    fn skip_memory_roundtrip_survives_reopen() {
        let (path, st) = tmp_store("mem_roundtrip");
        st.upsert_skip_memory(&memory("p:n", Some(69))).expect("写入");
        drop(st);

        let st2 = Db::open(&path).expect("重开库");
        let got = st2.get_skip_memory("p:n").expect("读").expect("必须存在");
        assert_eq!(got.intro_end, Some(69), "★ 记忆必须真的落进 SQLite");
        assert_eq!(got.outro_start, None, "★ 一期不写片尾记忆");
    }

    /// ★ 硬要求 A（库级兜底）：该字段已有**声明**值 ⇒ 记忆不写（返回 false）
    ///
    /// 注入：删掉 upsert_skip_memory 里的声明拦截 ⇒ 本条红。
    #[test]
    fn skip_memory_write_blocked_when_declared() {
        let (_p, st) = tmp_store("mem_declared");
        let mut m = marker("p:n", "剧");
        m.intro_end = Some(50);
        st.upsert_skip_marker(&m).expect("先写声明");

        let wrote = st
            .upsert_skip_memory(&memory("p:n", Some(120)))
            .expect("不应报错");
        assert!(!wrote, "★★ 声明在 ⇒ 记忆不得落库（否则声明被悄悄顶掉）");
        assert!(st.get_skip_memory("p:n").expect("读").is_none());
    }

    /// 声明行存在但 **intro_end 为空**（只声明了片尾）⇒ 记忆照常写（字段级，不是行级）
    #[test]
    fn skip_memory_write_allowed_when_declared_field_empty() {
        let (_p, st) = tmp_store("mem_declared_partial");
        let mut m = marker("p:n", "剧");
        m.outro_start = Some(900);
        st.upsert_skip_marker(&m).expect("先写声明（仅片尾）");

        let wrote = st.upsert_skip_memory(&memory("p:n", Some(69))).expect("不应报错");
        assert!(wrote, "★ 拦截是**字段级**的：片头没声明 ⇒ 记忆照写");
    }

    /// 清除声明 ⇒ **连记忆一起删**（对齐参考清理语义；三条清除路径都汇到这里）
    #[test]
    fn clear_skip_marker_also_clears_memory() {
        let (_p, st) = tmp_store("mem_clear");
        st.upsert_skip_memory(&memory("p:n", Some(69))).expect("写入");
        st.clear_skip_marker("p:n").expect("清除");
        assert!(
            st.get_skip_memory("p:n").expect("读").is_none(),
            "★★ 清除必须连带记忆 —— 否则声明清掉后旧记忆复燃误跳"
        );
    }

    #[test]
    fn skip_snapshot_commit_failure_keeps_declared_and_memory_rows() {
        let (_path, st) = tmp_store("snapshot_rollback");
        st.upsert_skip_memory(&memory("p:n", Some(45))).unwrap();
        let mut original=marker("p:n","saved");
        original.intro_start=Some(10); original.intro_end=Some(50);
        st.upsert_skip_marker(&original).unwrap();
        st.conn.lock().unwrap().execute_batch(
            "CREATE TRIGGER reject_snapshot BEFORE INSERT ON skip_markers BEGIN SELECT RAISE(ABORT,'snapshot failure'); END;"
        ).unwrap();
        let mut replacement=original.clone(); replacement.intro_start=None;
        assert!(st.replace_skip_marker(&replacement).is_err());
        assert_eq!(st.get_skip_marker("p:n").unwrap().unwrap().intro_start,Some(10));
        assert_eq!(st.get_skip_memory("p:n").unwrap().unwrap().intro_end,Some(45),"a failed snapshot must roll back its earlier memory deletion");
        st.conn.lock().unwrap().execute_batch(
            "DROP TRIGGER reject_snapshot; CREATE TRIGGER reject_reset BEFORE DELETE ON skip_markers BEGIN SELECT RAISE(ABORT,'reset failure'); END;"
        ).unwrap();
        assert!(st.replace_skip_marker(&marker("p:n","empty")).is_err());
        assert_eq!(st.get_skip_marker("p:n").unwrap().unwrap().intro_end,Some(50));
        assert_eq!(st.get_skip_memory("p:n").unwrap().unwrap().intro_end,Some(45));
    }

    #[test]
    fn skip_snapshot_null_edges_and_reset_survive_database_reopen() {
        let (path, st)=tmp_store("snapshot_reopen");
        let mut original=marker("p:n","saved");
        original.intro_start=Some(10);original.intro_end=Some(50);
        original.outro_start=Some(500);original.outro_end=Some(550);
        st.upsert_skip_marker(&original).unwrap();
        original.intro_start=None;
        st.replace_skip_marker(&original).unwrap();
        drop(st);
        let st=Db::open(&path).unwrap();
        let got=st.get_skip_marker("p:n").unwrap().unwrap();
        assert_eq!(got.intro_start,None); assert_eq!(got.intro_end,Some(50));
        assert_eq!(got.outro_start,Some(500)); assert_eq!(got.outro_end,Some(550));
        st.replace_skip_marker(&marker("p:n","empty")).unwrap();
        drop(st);
        let st=Db::open(&path).unwrap();assert!(st.get_skip_marker("p:n").unwrap().is_none());
    }

    /// merge：声明优先，字段级 fallback（含"声明只设了一个字段"）
    #[test]
    fn merge_skip_declared_wins_field_level() {
        let mut d = marker("p:n", "声明");
        d.intro_end = Some(50); // 声明了片头
        let mem = memory("p:n", Some(120)); // 记忆了另一个值

        let got = merge_skip(Some(d.clone()), Some(mem.clone())).expect("有声明必有结果");
        assert_eq!(got.intro_end, Some(50), "★ 声明优先：记忆不得顶掉声明");
        assert_eq!(got.outro_start, None, "★ 双方都没片尾 ⇒ 保持空");

        d.outro_start = Some(900);
        let got = merge_skip(Some(d), Some(mem));
        assert_eq!(got.expect("有").outro_start, Some(900));
    }

    /// merge：只有记忆 ⇒ 变成可消费的 SkipMarker（片头起点固定 0，参考 opening 单点）
    #[test]
    fn merge_skip_memory_only_becomes_marker() {
        let got = merge_skip(None, Some(memory("p:n", Some(69)))).expect("记忆在 ⇒ 有结果");
        assert_eq!(got.intro_start, Some(0), "★ 记忆片头是单点语义：起点固定 0");
        assert_eq!(got.intro_end, Some(69));
        assert_eq!(got.midrolls, Vec::new());
        assert_eq!(got.auto_skip, None, "★ 跟随全局开关");

        // 没记忆没声明 ⇒ None（与 T7 之前逐字节同行为）
        assert!(merge_skip(None, None).is_none());
        // 有声明没记忆 ⇒ 声明原样
        let d = marker("p:n", "声明");
        let got = merge_skip(Some(d), None).expect("有");
        assert_eq!(got.title, "声明");
    }

    /// ★ ON CONFLICT DO UPDATE 分支常驻覆盖（复审点名：此前实证过但测试用完即删）
    ///
    /// ① 同 key 二写必须**真覆盖**（`intro_end` 不是 COALESCE 保旧的列）
    /// ② 对照：声明出现后写被拦，记忆行保持原值，生效值读数仍是声明
    #[test]
    fn skip_memory_upsert_updates_same_key_and_declared_still_wins() {
        let (_p, st) = tmp_store("mem_update");
        // ① 同 key 二写：90 → 150 ⇒ 覆盖为 150（记忆可修正，互检 P2-1 的库侧证据）
        st.upsert_skip_memory(&memory("p:n", Some(90))).expect("第一次写入");
        let wrote = st.upsert_skip_memory(&memory("p:n", Some(150))).expect("第二次写入");
        assert!(wrote);
        let got = st.get_skip_memory("p:n").expect("读").expect("行必须存在");
        assert_eq!(
            got.intro_end,
            Some(150),
            "★★ ON CONFLICT 分支必须覆盖为最新值——若这里读到 90，说明更新语义坏了"
        );

        // ② 对照：声明 50 ⇒ 记忆写被拦（false），记忆行保持 150 不动
        let mut d = marker("p:n", "剧");
        d.intro_end = Some(50);
        st.upsert_skip_marker(&d).expect("先声明");
        let wrote = st.upsert_skip_memory(&memory("p:n", Some(200))).expect("不报错");
        assert!(!wrote, "★ 声明在 ⇒ 记忆写被拦");
        assert_eq!(
            st.get_skip_memory("p:n").unwrap().unwrap().intro_end,
            Some(150),
            "被拦 ⇒ 记忆行保持原值（不被半写）"
        );
        // 生效值（播放页读的）= 声明 50 —— 读数不许倒置
        let eff = merge_skip(
            st.get_skip_marker("p:n").unwrap(),
            st.get_skip_memory("p:n").unwrap(),
        )
        .expect("声明在 ⇒ 有生效值");
        assert_eq!(eff.intro_end, Some(50), "★★ 生效值必须还是声明的 50");
    }

    /// 换源迁移：记忆跟着搬 + 旧行删掉（与 skip_markers ④ 同一套手法）
    #[test]
    fn repoint_moves_skip_memory_and_deletes_old() {
        let dir = std::env::temp_dir().join(format!(
            "store_mem_repoint_{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let p = dir.join("s.db");
        let _ = std::fs::remove_file(&p);
        let db = Db::open(&p).expect("建库");

        db.upsert_skip_memory(&memory("from:1", Some(69))).expect("写入 FROM 侧");
        db.repoint_item("from:1", "to:2").expect("迁移");
        drop(db);

        let st2 = Db::open(&p).expect("重开库");
        assert!(st2.get_skip_memory("from:1").expect("读").is_none(), "★ 旧行必须删掉");
        let got = st2.get_skip_memory("to:2").expect("读").expect("★ 记忆必须跟着内容走");
        assert_eq!(got.intro_end, Some(69));
        assert_eq!(got.provider, "to", "★ provider/native_id 从 to_key 解析（函数内不变量）");
    }

    /// ★★★ 门禁①：写入 ⇒ **关连接并重开库** ⇒ 读回来一模一样
    ///
    /// 这条是"真持久化"的唯一证据：只测同一个 `Store` 实例读回，
    /// 内存缓存也能骗过去（那就等于没验）。
    /// 注入：把 upsert 的 `midrolls` 参数改传 `"[]"`（或删掉该列）⇒ 本条红。
    #[test]
    fn midrolls_survive_reopen() {
        let (path, st) = tmp_store("reopen");
        let mut m = marker("p:n", "标题");
        m.midrolls = vec![span(600, 660), span(1200, 1260)];
        st.upsert_skip_marker(&m).expect("写入");
        drop(st); // ★ 关连接

        let st2 = Db::open(&path).expect("重开库");
        let got = st2.get_skip_marker("p:n").expect("读").expect("必须存在");
        assert_eq!(
            got.midrolls,
            vec![span(600, 660), span(1200, 1260)],
            "★ 中插必须真的落进 SQLite；读回不一致 = 重启即丢"
        );
    }

    /// ★★ 门禁②：老库（表里**没有** midrolls 列）打开后自动补列，且旧数据不丢
    #[test]
    fn old_db_gets_midrolls_column_without_losing_data() {
        let dir = std::env::temp_dir().join(format!("store_midroll_mig_{}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let path = dir.join("old.db");
        let _ = std::fs::remove_file(&path);
        {
            // 手搓一个"老 schema"（没有 midrolls 列）并塞一行
            let conn = rusqlite::Connection::open(&path).expect("开老库");
            conn.execute_batch(
                "CREATE TABLE skip_markers (
                    key TEXT PRIMARY KEY, provider TEXT NOT NULL, native_id TEXT NOT NULL,
                    title TEXT NOT NULL DEFAULT '', intro_start INTEGER, intro_end INTEGER,
                    outro_start INTEGER, outro_end INTEGER, auto_skip INTEGER,
                    updated_at INTEGER NOT NULL);
                 INSERT INTO skip_markers
                    (key,provider,native_id,title,intro_start,intro_end,outro_start,outro_end,auto_skip,updated_at)
                    VALUES ('old:1','old','1','老数据',12,49,NULL,NULL,NULL,1700000000);",
            )
            .expect("造老库");
        }
        let st = Db::open(&path).expect("打开老库（应自动补列）");
        let got = st.get_skip_marker("old:1").expect("读").expect("旧行必须还在");
        assert_eq!(got.title, "老数据", "旧数据不许丢");
        assert_eq!(got.intro_start, Some(12));
        assert!(got.midrolls.is_empty(), "老库没有中插 ⇒ 空数组（不是报错）");
    }

    /// ★★ 门禁③：库里的 midrolls 是**坏 JSON** ⇒ 空数组，不许 panic / 不许整条读失败
    #[test]
    fn corrupt_midrolls_json_degrades_to_empty() {
        let (path, st) = tmp_store("corrupt");
        let mut m = marker("p:n", "标题");
        m.midrolls = vec![span(600, 660)];
        st.upsert_skip_marker(&m).expect("写入");
        // 直接把库里的值改成坏 JSON
        {
            let conn = rusqlite::Connection::open(&path).expect("开库");
            conn.execute("UPDATE skip_markers SET midrolls='{oops' WHERE key='p:n'", [])
                .expect("写坏值");
        }
        drop(st);
        let st2 = Db::open(&path).expect("重开");
        let got = st2.get_skip_marker("p:n").expect("读不许失败").expect("行还在");
        assert!(got.midrolls.is_empty(), "坏 JSON ⇒ 空数组（与 Dart 的 ?? const [] 同口径）");
        assert_eq!(got.title, "标题", "其余字段不受影响");
    }

    use super::*;

    fn fav(key: &str, following: bool) -> Favorite {
        Favorite {
            key: key.into(),
            provider: "srcl".into(),
            native_id: key.split(':').nth(1).unwrap_or("x").into(),
            title: format!("测试 {key}"),
            cover: None,
            group_name: None,
            kind: "series".into(),
            // 这些用例都在验证「收藏列表」的行为，故必须是真收藏
            favorited: true,
            following,
            last_episode_count: 10,
            last_episode_title: Some("第10集".into()),
            unread_count: 0,
            last_checked_at: 0,
            last_update_at: 0,
            note: None,
            created_at: 1000,
            updated_at: 1000,
            deleted: false,
        }
    }


    // ── ★ midrolls 的向后兼容（"旧数据不能炸"就是靠这条钉住）──────────────
    #[test]
    fn skip_marker_midrolls_roundtrip() {
        // ① 旧 JSON：**没有** midrolls 键 ⇒ 必须能反序列化，且为空数组
        let old = r#"{"key":"p:n","provider":"p","native_id":"n","title":"t",
                      "intro_start":0,"intro_end":69,"updated_at":0}"#;
        let m: SkipMarker = serde_json::from_str(old).expect("旧数据必须能读");
        assert!(m.midrolls.is_empty(), "缺 midrolls ⇒ 空数组，不是报错");
        assert_eq!(m.intro_end, Some(69));

        // ② 新 JSON：带 midrolls ⇒ 往返后一模一样
        let with = SkipMarker {
            midrolls: vec![
                SkipSpan { start: 600, end: 660 },
                SkipSpan { start: 900, end: 940 },
            ],
            ..m
        };
        let json = serde_json::to_string(&with).expect("序列化");
        assert!(json.contains("midrolls"), "非空时必须序列化出来：{json}");
        let back: SkipMarker = serde_json::from_str(&json).expect("再读回来");
        assert_eq!(back.midrolls, with.midrolls, "★ 往返必须一致");

        // ③ 空数组 ⇒ 不序列化该键（旧客户端看到的就是"没有这个键"）
        let empty = SkipMarker { midrolls: Vec::new(), ..back };
        let j2 = serde_json::to_string(&empty).expect("序列化");
        assert!(!j2.contains("midrolls"), "空数组不写盘：{j2}");
    }

    #[test]
    fn favorite_roundtrip() {
        let db = Db::in_memory().unwrap();
        db.upsert_favorite(&fav("srcl:a", true)).unwrap();
        let list = db.list_favorites(false).unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].title, "测试 srcl:a");
        assert!(list[0].following);
    }

    #[test]
    fn tombstone_hides_but_keeps() {
        let db = Db::in_memory().unwrap();
        db.upsert_favorite(&fav("srcl:a", false)).unwrap();
        db.tombstone_favorite("srcl:a", 2000).unwrap();

        // 正常查询看不到
        assert_eq!(db.list_favorites(false).unwrap().len(), 0);
        // 但记录仍在（墓碑）
        let all = db.list_favorites(true).unwrap();
        assert_eq!(all.len(), 1);
        assert!(all[0].deleted);
    }

    #[test]
    fn tombstone_purge_respects_cutoff() {
        let db = Db::in_memory().unwrap();
        db.upsert_favorite(&fav("srcl:old", false)).unwrap();
        db.tombstone_favorite("srcl:old", 1000).unwrap();
        // cutoff 之后，不应被清理
        assert_eq!(db.purge_tombstones(500).unwrap(), 0);
        // cutoff 之前，应被清理
        assert_eq!(db.purge_tombstones(2000).unwrap(), 1);
        assert_eq!(db.list_favorites(true).unwrap().len(), 0);
    }

    /// ★★★ 取消收藏**不得**影响追更（Owner 报的真 bug，2026-09-21）
    ///
    /// # Owner 原话
    ///
    /// > 在追更和收藏都打开的情况下，无法取消收藏
    /// > 必须要取消追更，才能取消收藏，**这两个是不需要联动的**
    ///
    /// # 这个用例锁的是"数据库层不联动"
    ///
    /// 前端当时用 `!deleted` 当"是否已收藏"，而 `unfavorite` 在
    /// `following=1` 时**故意不写墓碑**（`deleted` 保持 0）——
    /// 于是前端算出 `isFav=true`，表现为"取消不掉"。
    ///
    /// ⚠️ 关键断言是 **`deleted` 仍为 0** ——
    ///    它不是 bug，而是本文件反复声明的不变量
    ///    （`deleted=1 ⇔ !favorited && !following`）。
    ///    真正要修的是**消费方用错了字段**（前端已改为读 `favorited`）。
    ///    若哪天有人"顺手"把这里改成无条件写墓碑，
    ///    这个用例会红 —— 那正是为了防止把联动又加回来。
    #[test]
    fn unfavorite_does_not_touch_following() {
        let db = Db::in_memory().unwrap();
        // 既收藏又追更
        db.upsert_favorite(&fav("srcl:a", true)).unwrap();

        db.unfavorite("srcl:a", 2000).unwrap();

        let f = db.get_favorite("srcl:a").unwrap().expect("行应仍在");
        assert!(!f.favorited, "收藏应被取消");
        assert!(f.following, "★ 追更必须原样保留 —— 两个状态不联动");
        assert!(
            !f.deleted,
            "★ 追更还开着时不能写墓碑（不变量：deleted=1 ⇔ 两者皆假）"
        );

        // 收藏列表里没有了，但追更列表里还在
        assert_eq!(db.list_favorites(false).unwrap().len(), 0);
        assert_eq!(db.list_following_for_ui().unwrap().len(), 1);
    }

    /// 反过来：关闭追更**不得**影响收藏
    #[test]
    fn unfollow_does_not_touch_favorited() {
        let db = Db::in_memory().unwrap();
        db.upsert_favorite(&fav("srcl:a", true)).unwrap();

        db.unfollow("srcl:a", 2000).unwrap();

        let f = db.get_favorite("srcl:a").unwrap().expect("行应仍在");
        assert!(f.favorited, "★ 收藏必须原样保留 —— 两个状态不联动");
        assert!(!f.following, "追更应被关闭");
        assert!(!f.deleted, "收藏还开着时不能写墓碑");

        assert_eq!(db.list_favorites(false).unwrap().len(), 1);
        assert_eq!(db.list_following_for_ui().unwrap().len(), 0);
    }

    /// ★ 两个都关掉之后**才**写墓碑（不变量成立）
    #[test]
    fn tombstone_only_after_both_states_off() {
        let db = Db::in_memory().unwrap();
        db.upsert_favorite(&fav("srcl:a", true)).unwrap();

        db.unfavorite("srcl:a", 2000).unwrap();
        assert!(!db.get_favorite("srcl:a").unwrap().unwrap().deleted);

        db.unfollow("srcl:a", 3000).unwrap();
        let f = db.get_favorite("srcl:a").unwrap().unwrap();
        assert!(f.deleted, "两个状态都没了 → 才写墓碑");
        assert!(!f.favorited && !f.following);
    }

    /// ★ 「只追更不收藏」必须能被追更列表查到
    ///
    /// 这是解耦后新引入的合法状态，也是首页「最近追更」原先**漏掉**的那批：
    /// 后端 `list_favorites(false)` 的 SQL 是 `WHERE favorited=1`，
    /// 所以只追更的条目在收藏查询里**查不到**，必须走
    /// `list_following_for_ui()`。前端 MyShelf 原先只查前者。
    #[test]
    fn follow_only_row_is_listed_in_following_not_favorites() {
        let db = Db::in_memory().unwrap();
        let mut f = fav("srcl:only-follow", true);
        f.favorited = false; // ★ 只追更、不收藏
        db.upsert_favorite(&f).unwrap();

        assert_eq!(
            db.list_favorites(false).unwrap().len(),
            0,
            "只追更不收藏 → 不在收藏列表里"
        );
        assert_eq!(
            db.list_following_for_ui().unwrap().len(),
            1,
            "★ 但必须在追更列表里（否则首页追更 tab 看不到它）"
        );
    }

    #[test]
    fn follow_list_and_unread() {
        let db = Db::in_memory().unwrap();
        db.upsert_favorite(&fav("srcl:a", true)).unwrap();
        db.upsert_favorite(&fav("srcl:b", false)).unwrap();

        assert_eq!(db.list_following().unwrap().len(), 1);

        // 模拟追更：新增 2 集，未读 2
        let mut f = db.get_favorite("srcl:a").unwrap().unwrap();
        f.unread_count = 2;
        f.last_episode_count = 12;
        db.upsert_favorite(&f).unwrap();
        assert_eq!(db.total_unread().unwrap(), 2);

        db.mark_favorite_read("srcl:a", 3000).unwrap();
        assert_eq!(db.total_unread().unwrap(), 0);
    }

    #[test]
    fn progress_continue_watching_filters_early_exit() {
        let db = Db::in_memory().unwrap();
        // position <= 5 的不应出现在续播（避免误点即记录）
        db.upsert_progress(&Progress {
            key: "srcl:x".into(),
            provider: "srcl".into(),
            native_id: "x".into(),
            title: "X".into(),
            cover: None,
            episode_id: None,
            episode_title: None,
            position: 3,
            duration: 100,
            finished: false,
            updated_at: 1,
        })
        .unwrap();
        assert_eq!(db.continue_watching(10).unwrap().len(), 0);

        // 正常进度应出现
        db.upsert_progress(&Progress {
            key: "srcl:y".into(),
            provider: "srcl".into(),
            native_id: "y".into(),
            title: "Y".into(),
            cover: None,
            episode_id: None,
            episode_title: None,
            position: 60,
            duration: 100,
            finished: false,
            updated_at: 2,
        })
        .unwrap();
        let cw = db.continue_watching(10).unwrap();
        assert_eq!(cw.len(), 1);
        assert_eq!(cw[0].title, "Y");
    }

    #[test]
    fn continue_watching_count_matches_latest_episode_filters_without_preview_limit() {
        let db = Db::in_memory().unwrap();
        let insert = |native_id: &str, episode_id: &str, position, finished, updated_at| {
            db.upsert_progress(&Progress {
                key: String::new(),
                provider: "fixture".into(),
                native_id: native_id.into(),
                title: native_id.into(),
                cover: None,
                episode_id: Some(episode_id.into()),
                episode_title: Some(episode_id.into()),
                position,
                duration: 100,
                finished,
                updated_at,
            })
            .unwrap();
        };
        for index in 0..25 {
            insert(&format!("series-{index}"), "episode-1", 60, false, 100);
        }
        // A newer episode replaces the older episode of the same work.
        insert("series-0", "episode-2", 70, false, 200);
        // Filtering happens after finding the latest episode for a work.
        insert("finished", "episode-1", 60, false, 100);
        insert("finished", "episode-2", 100, true, 200);
        insert("early-exit", "episode-1", 60, false, 100);
        insert("early-exit", "episode-2", 5, false, 200);

        assert_eq!(db.continue_watching(12).unwrap().len(), 12);
        assert_eq!(db.continue_watching(20).unwrap().len(), 20);
        assert_eq!(db.continue_watching(100).unwrap().len(), 25);
        assert_eq!(db.continue_watching_count().unwrap(), 25);
    }

    #[test]
    fn continue_watching_count_preserves_existing_timestamp_tie_semantics() {
        let db = Db::in_memory().unwrap();
        assert_eq!(db.continue_watching_count().unwrap(), 0);
        for episode_id in ["episode-1", "episode-2"] {
            db.upsert_progress(&Progress {
                key: String::new(),
                provider: "fixture".into(),
                native_id: "same-work".into(),
                title: "Same work".into(),
                cover: None,
                episode_id: Some(episode_id.into()),
                episode_title: None,
                position: 60,
                duration: 100,
                finished: false,
                updated_at: 100,
            })
            .unwrap();
        }
        let rows = db.continue_watching(100).unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(db.continue_watching_count().unwrap(), rows.len() as u64);
    }

    #[test]
    fn history_and_platform_backup_are_separate_planes() {
        let db = Db::in_memory().unwrap();

        // 独立平面：我们自己的历史
        db.add_history(&HistoryEntry {
            key: "srcl:a".into(),
            provider: "srcl".into(),
            native_id: "a".into(),
            title: "我们的记录".into(),
            cover: None,
            episode_title: Some("第1集".into()),
            position: 30,
            duration: 100,
            watched_at: 5000,
        })
        .unwrap();
        assert_eq!(db.list_history(10).unwrap().len(), 1);

        // 备份平面：平台自带历史（镜像）
        let rec = UserRecord {
            key: "srca:history:51720".into(),
            provider: "srca".into(),
            kind: "history".into(),
            native_id: "51720".into(),
            title: "平台番剧".into(),
            cover: None,
            position: Some(167556),
            duration: Some(1439916),
            payload: serde_json::json!({"episode_title":"第18集","platform_time": 1789385000})
                .as_object()
                .unwrap()
                .clone(),
            updated_at: 1789385000000,
            deleted: false,
        };
        assert_eq!(
            db.save_platform_history("srca", "dev1", &[rec]).unwrap(),
            1
        );
        assert_eq!(db.list_platform_history(10).unwrap().len(), 1);
        // 两个平面互不干扰
        assert_eq!(db.list_history(10).unwrap().len(), 1);
    }

    #[test]
    fn meta_roundtrip() {
        let db = Db::in_memory().unwrap();
        assert!(db.get_meta("watermark").unwrap().is_none());
        db.set_meta("watermark", "12345").unwrap();
        assert_eq!(db.get_meta("watermark").unwrap().unwrap(), "12345");
    }

    // ═══════════════════════════════════════════════════════════════════
    //  ★★★ 2026-09-26：`upsert_progress` 的"空值不得覆盖"守卫
    // ═══════════════════════════════════════════════════════════════════
    //
    // # 用户原话（Owner）
    //
    // > 还有，播放记录多了几个 显示 ？ 的记录，没有封面没有名字点进去才知道是什么
    //
    // # 为什么要这几条测试
    //
    // 原语句 `title=excluded.title, cover=excluded.cover` 是**无条件覆盖**，
    // 而合并页"一进页就起播、标题要等详情 IPC"⇒ 那几秒内写库会把
    // **本来正确的**标题/封面清成空。
    //
    // ★ 实测用户真实库（`.probe/ROOTCAUSE-panel-and-history.md`）：
    //   15 行里 3 行 `title='' + cover=NULL`，正是这么来的。
    //
    // ⚠️ 反向也要测（第 3 条）：**非空的新值必须能覆盖**
    //    —— 否则"修复"就变成了"标题永远改不了"，那是另一个 bug。

    /// 造一条进度记录（测试用）
    fn prog(key: &str, title: &str, cover: Option<&str>, pos: u64) -> Progress {
        Progress {
            key: key.into(),
            provider: "srca".into(),
            native_id: key.split(':').nth(1).unwrap_or("x").into(),
            title: title.into(),
            cover: cover.map(|s| s.to_string()),
            episode_id: None,
            episode_title: None,
            position: pos,
            duration: 1000,
            finished: false,
            updated_at: 1000,
        }
    }

    #[test]
    fn empty_title_must_not_overwrite_existing() {
        let db = Db::in_memory().unwrap();
        // ① 先写入**正确**的标题与封面
        db.upsert_progress(&prog("srca:3862", "无职转生", Some("https://x/c.jpg"), 77))
            .unwrap();
        // ② 再写入**还不知道标题**的一次（合并页起播那几秒的真实形态）
        db.upsert_progress(&prog("srca:3862", "", None, 80)).unwrap();

        let list = db.list_all_progress().unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(
            list[0].title, "无职转生",
            "★ 空标题**不得**覆盖已有标题 —— 否则播放记录又变成「？」"
        );
        assert_eq!(
            list[0].cover.as_deref(),
            Some("https://x/c.jpg"),
            "★ None 封面**不得**覆盖已有封面"
        );
        // ★ 但 position 必须**照常更新**（它是"当前播放状态"，本就该被最新值覆盖）
        assert_eq!(list[0].position, 80, "★ position 必须仍然被更新（只有 title/cover 加守卫）");
    }

    #[test]
    fn nonempty_title_and_cover_still_update() {
        let db = Db::in_memory().unwrap();
        db.upsert_progress(&prog("srca:a", "旧名", Some("https://x/old.jpg"), 10))
            .unwrap();
        db.upsert_progress(&prog("srca:a", "新名", Some("https://x/new.jpg"), 20))
            .unwrap();

        let list = db.list_all_progress().unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(
            list[0].title, "新名",
            "★ 非空新值**必须**能覆盖 —— 否则修成了「标题永远改不了」"
        );
        assert_eq!(list[0].cover.as_deref(), Some("https://x/new.jpg"));
        assert_eq!(list[0].position, 20);
    }

    #[test]
    fn empty_title_on_first_insert_stays_empty() {
        let db = Db::in_memory().unwrap();
        // 首次插入（没有旧行可保留）⇒ 守卫**不**适用 ⇒ 就是空
        // ★ 这条防的是"守卫写成了无条件 COALESCE(旧值)"那种越界修复。
        db.upsert_progress(&prog("srca:b", "", None, 5)).unwrap();
        let list = db.list_all_progress().unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].title, "", "首次插入没有旧值可保留 ⇒ 空就是空");
    }

    // ═══════════════════════════════════════════════════════════════════
    //  ★★★ task-67 需求⑤：换源迁移（repoint_item）
    // ═══════════════════════════════════════════════════════════════════

    /// 造一条带完整字段的 `Favorite`（用于验证 OR / min / max 的合并）
    fn fav_full(
        key: &str,
        favorited: bool,
        following: bool,
        unread: u32,
        created: i64,
        updated: i64,
    ) -> Favorite {
        Favorite {
            key: key.into(),
            provider: key.split(':').next().unwrap_or("x").into(),
            native_id: key.split_once(':').map(|(_, b)| b).unwrap_or("x").into(),
            title: format!("标题 {key}"),
            cover: Some(format!("https://x/{key}.jpg")),
            group_name: None,
            kind: "series".into(),
            favorited,
            following,
            last_episode_count: 12,
            last_episode_title: Some("第12集".into()),
            unread_count: unread,
            last_checked_at: 0,
            last_update_at: 0,
            note: None,
            created_at: created,
            updated_at: updated,
            deleted: false,
        }
    }

    fn prog_full(key: &str, title: &str, pos: u64, dur: u64, finished: bool) -> Progress {
        Progress {
            key: key.into(),
            provider: key.split(':').next().unwrap_or("x").into(),
            native_id: key.split_once(':').map(|(_, b)| b).unwrap_or("x").into(),
            title: title.into(),
            cover: Some(format!("https://x/{key}.jpg")),
            episode_id: Some("ep-1".into()),
            episode_title: Some("第01集".into()),
            position: pos,
            duration: dur,
            finished,
            updated_at: 1000,
        }
    }

    /// 造一条**指定集名**的 `Progress` —— 换源合并的集号匹配测试要用它
    ///
    /// ★ 与 [`prog_full`] 的区别：`prog_full` 的集名**恒为** `'第01集'`，
    ///   而集号匹配的三种情形（相同 / 不同 / 一侧 null / 两侧 null）
    ///   必须能**逐个构造**，否则测不到守卫。
    fn prog_ep(
        key: &str,
        title: &str,
        pos: u64,
        dur: u64,
        finished: bool,
        ep: &str,
    ) -> Progress {
        Progress {
            episode_title: Some(ep.into()),
            /*
             * ★ 2026-10-12 按集扩容后：`episode_id` 是**逐集不同**的真标识。
             *   `prog_full` 原来把它恒设成 `Some("ep-1")`（老口径下它不影响
             *   换源配对 —— 配对只看 episode_title 的集号）。现在配对视
             *   **episode_id 优先**，若这里仍恒为 "ep-1"，两组不同集会被
             *   误判成**同一集** ⇒ 老测试的语义就失真了。
             *
             * ⚠️ 只在集标题**真能解析出集号**时才合成 id：
             *   "第08集" ⇒ Some("ep-8")；"正片" / "原声版"（解析不出）⇒ None
             *   —— 于是「两侧都解析不出集号」的单片配对仍走**标题回退**分支
             *   （两边都 None ⇒ 视为同一集），与老裁决逐字一致。
             */
            episode_id: episode_number_from_title(Some(ep)).map(|n| format!("ep-{n}")),
            ..prog_full(key, title, pos, dur, finished)
        }
    }

    fn hist(key: &str, pos: u64, watched_at: i64) -> HistoryEntry {
        HistoryEntry {
            key: key.into(),
            provider: key.split(':').next().unwrap_or("x").into(),
            native_id: key.split_once(':').map(|(_, b)| b).unwrap_or("x").into(),
            title: format!("标题 {key}"),
            cover: None,
            episode_title: Some("第01集".into()),
            position: pos,
            duration: 2700,
            watched_at,
        }
    }

    /// 造一条**指定集名**的 `HistoryEntry` —— history 段的集号匹配测试要用它
    ///
    /// ★ 与 [`hist`] 的区别：`hist` 的集名**恒为** `'第01集'`，
    ///   而 "集号写法不同但**语义相同**"（`'第01集'` vs `'第1集'`，
    ///   都解析成 1）这种情形必须能**逐个构造**，否则测不出 `..t` / `..f` 的区别。
    fn hist_ep(key: &str, pos: u64, watched_at: i64, ep: &str) -> HistoryEntry {
        HistoryEntry {
            episode_title: Some(ep.into()),
            ..hist(key, pos, watched_at)
        }
    }

    #[test]
    fn split_item_key_handles_colons_inside_native_id() {
        // ★ 实测用户库里真的有这种 key（srcv 的 native_id 自带 "av:"）
        assert_eq!(
            split_item_key("srcv:av:BV1Bfex6tEEH").unwrap(),
            ("srcv".to_string(), "av:BV1Bfex6tEEH".to_string()),
            "★ 只能按**第一个**冒号切 —— 否则 native_id 会被截断成 av"
        );
        assert!(split_item_key("nocolon").is_err());
        assert!(split_item_key(":x").is_err());
        assert!(split_item_key("x:").is_err());
    }

    #[test]
    fn repoint_moves_all_four_tables_and_deletes_old_rows() {
        let db = Db::in_memory().unwrap();
        db.upsert_favorite(&fav_full("360:86969", true, true, 0, 100, 200))
            .unwrap();
        db.upsert_progress(&prog_full("360:86969", "老舅", 600, 2777, false))
            .unwrap();
        db.add_history(&hist("360:86969", 600, 5000)).unwrap();
        db.upsert_skip_marker(&SkipMarker {
            key: "360:86969".into(),
            provider: "360".into(),
            native_id: "86969".into(),
            title: "老舅".into(),
            intro_start: Some(0),
            intro_end: Some(90),
            outro_start: None,
            outro_end: None,
            auto_skip: Some(true),
            midrolls: Vec::new(),
            updated_at: 700,
        })
        .unwrap();

        db.repoint_item("360:86969", "caiji:74774").unwrap();

        // ① 旧行**必须**全部消失
        assert!(db.get_favorite("360:86969").unwrap().is_none(), "旧收藏行必须删掉");
        assert!(db.get_progress("360:86969").unwrap().is_none(), "旧进度行必须删掉");
        assert!(
            db.get_skip_marker("360:86969").unwrap().is_none(),
            "旧跳过点必须删掉"
        );
        assert_eq!(
            db.list_history(100).unwrap().iter().filter(|h| h.key == "360:86969").count(),
            0,
            "旧历史行必须删掉"
        );

        // ② 新行**必须**全部存在，且 provider/native_id 与新 key 一致
        let f = db.get_favorite("caiji:74774").unwrap().expect("新收藏行必须存在");
        assert_eq!(f.provider, "caiji");
        assert_eq!(f.native_id, "74774");
        let p = db.get_progress("caiji:74774").unwrap().expect("新进度行必须存在");
        assert_eq!((p.provider.as_str(), p.native_id.as_str()), ("caiji", "74774"));
        let s = db.get_skip_marker("caiji:74774").unwrap().expect("新跳过点必须存在");
        assert_eq!((s.provider.as_str(), s.native_id.as_str()), ("caiji", "74774"));
        assert_eq!(
            db.list_history(100).unwrap().iter().filter(|h| h.key == "caiji:74774").count(),
            1,
            "新历史行必须恰好一条"
        );

        // ③ 数量不增不减（不重复）
        assert_eq!(db.list_favorites(true).unwrap().len(), 1);
        assert_eq!(db.list_all_progress().unwrap().len(), 1);
        assert_eq!(db.list_history(100).unwrap().len(), 1);
        assert_eq!(db.list_skip_markers().unwrap().len(), 1);
    }

    /// ★★★ 《老舅》真实例子：**TO 行已存在** ⇒ 合并后不丢、不重
    #[test]
    fn repoint_merges_when_target_row_already_exists_laojiu_case() {
        let db = Db::in_memory().unwrap();

        // FROM = 360:86969（用户在 360 看到 600 秒）
        /*
         * ★★★ 这些数值是**刻意选**的 —— 为了让每条合并规则都有**分辨力**
         *
         * # 我第一版选的数值让两条断言**没有分辨力**（红度证明 M10 抓到的）
         * ```text
         * 第一版：FROM unread=0 / TO unread=3
         *   max(0,3) = 3，而"取 TO 的" = 3  ⇒ ★ 两者**同值** ⇒ 断言分不出来
         *   ⇒ 把 `max` 改成"取 TO 的"，测试**照样绿**（M10 实测仍绿）
         * 第一版：FROM updated=200 / TO updated=950
         *   max(200,950) = 950，而"取 TO 的" = 950 ⇒ ★ 同样分不出来
         * ```
         * ⇒ 现在刻意让 **FROM 的值更大**（unread 7>3、updated 2000>950），
         *   于是 max 与"取 TO"**必然不同** ⇒ 断言才有分辨力。
         * ★ 教训：**"合并规则"的测试里，两侧的值必须让规则产生可观测差异** ——
         *   否则测到的是"两条路径恰好同值"，不是"规则正确"。
         *   ★★ 而这类缺陷**只有红度证明能发现**：测试本身全绿，看起来完美。
         */
        db.upsert_favorite(&fav_full("360:86969", true, false, 7, 100, 2000))
            .unwrap();
        db.upsert_progress(&prog_full("360:86969", "老舅(360)", 600, 2777, false))
            .unwrap();
        db.add_history(&hist("360:86969", 600, 5000)).unwrap();

        // TO = caiji:74774（已存在：追更中、有 3 条未读、position 只有 100）
        let mut to_fav = fav_full("caiji:74774", false, true, 3, 900, 950);
        to_fav.title = "老舅(新源)".into();
        db.upsert_favorite(&to_fav).unwrap();
        db.upsert_progress(&prog_full("caiji:74774", "老舅(新源)", 100, 2759, false))
            .unwrap();
        db.add_history(&hist("caiji:74774", 100, 1000)).unwrap();

        db.repoint_item("360:86969", "caiji:74774").unwrap();

        // ① 不重复
        assert_eq!(db.list_favorites(true).unwrap().len(), 1, "★ 不许出现两行");
        assert_eq!(db.list_all_progress().unwrap().len(), 1, "★ 不许出现两行");
        assert_eq!(db.list_history(100).unwrap().len(), 1, "★ 不许出现两行");

        // ② favorited/following 取 OR
        let f = db.get_favorite("caiji:74774").unwrap().unwrap();
        assert!(f.favorited, "★ OR：FROM 收藏过 ⇒ 合并后仍是收藏");
        assert!(f.following, "★ OR：TO 在追更 ⇒ 合并后仍在追更");

        // ③ ★★ unread 取 **max(7,3)=7** —— 刻意让 FROM 更大，否则与"取 TO 的"同值
        assert_eq!(
            f.unread_count, 7,
            "★ unread 取 max —— 别把'有新集'丢了。\
             ⚠️ FROM=7 > TO=3 是**刻意**的：若取 TO 的会得到 3 ⇒ 断言能分辨"
        );
        assert_eq!(f.created_at, 100, "★ created_at 取 min（保留最早那次）");
        // ④ ★★ updated 取 **max(2000,950)=2000** —— 同样刻意让 FROM 更大
        assert_eq!(
            f.updated_at, 2000,
            "★ updated_at 取 max（LWW 依据）。\
             ⚠️ FROM=2000 > TO=950 是刻意的：若取 TO 的会得到 950 ⇒ 断言能分辨"
        );

        // ④ title/cover 取 TO 的（用户正在看新源）
        let p = db.get_progress("caiji:74774").unwrap().unwrap();
        assert_eq!(p.title, "老舅(新源)", "★ 标题取 TO 的（详情页会回填真标题）");
        assert_eq!(p.provider, "caiji");

        /*
         * ⑤ ★★ position 取 **max(600,100)=600**
         *
         * ⚠️ ★★★ 这条断言**只能分辨一半** —— 必须知道它的边界：
         * ```text
         * max(600,100) = 600 == FROM  ⇒ 能分辨"取 max" vs "取 TO 的"(100)
         *                            ⇒ ✗ **不能**分辨"取 max" vs "取 FROM 的"
         * ```
         * 数学上无解：`max` 不可能同时不等于两个操作数。
         * ⇒ "取 max" vs "取 FROM" 这一半**只能**由 **TO > FROM** 的样本分辨，
         *   那个样本是《无职转生》（FROM=91 / TO=766）——
         *   见 `repoint_position_takes_max_when_to_is_larger_mushoku_case`。
         * ★ 这也正是 m00753 ③ 说"无职转生那组是红度证明的唯一锚点"的原因。
         */
        assert_eq!(
            p.position, 600,
            "★★ position 取 max(600,100)=600 —— \
             ⚠️ 本样本 FROM>TO ⇒ 只能分辨'取 max' vs '取 TO 的'；\
             '取 max' vs '取 FROM 的'由无职转生那组分辨"
        );
        // ⑥ ★ 集号匹配（两边都是 '第01集'）⇒ 走合并分支；finished 取 FROM 的
        assert!(
            !p.finished,
            "★ finished 取 FROM 的（决策点，见 repoint_item 文档）。\
             ⚠️ 本样本 FROM 只有**一行** ⇒ 分辨不出「取 FROM 的」与\
             「取 updated_at 最新那条 FROM 行的」—— 后者由\
             `repoint_finished_follows_newest_from_row` 守住"
        );

        // ⑦ history：watched_at 取 max（5000），position 取 max(600,100)=600
        let h = &db.list_history(100).unwrap()[0];
        assert_eq!(h.watched_at, 5000, "★ watched_at 取 max（最近一次观看）");
        assert_eq!(h.position, 600, "★ 观看位置同样取 max（与 progress 同一规则）");
    }

    /// ★★★ 《无职转生》样本：**TO > FROM** ⇒ 这是"取 max" vs "取 FROM" 的**唯一锚点**
    ///
    /// # 为什么必须单独一条（不是重复劳动）
    ///
    /// ```text
    /// 《老舅》那组：FROM=600 > TO=100 ⇒ max=600=FROM
    ///   ⇒ 能分辨 "取 max" vs "取 TO 的"，但**分辨不出** "取 max" vs "取 FROM 的"
    /// ```
    /// ★ `max` **不可能**同时不等于两个操作数 ⇒ 必须**两个方向各一个样本**：
    /// ```text
    /// 《老舅》      FROM > TO  ⇒ 守住"别退回到 TO"
    /// 《无职转生》  TO   > FROM ⇒ 守住"别退回到 FROM"  ← 本用例
    /// ```
    /// # 真实读数（`.probe/dbcopy-t67c`）
    ///
    /// ```text
    /// srca:3862      pos=91    dur=...  （旧源）
    /// 另一源同作品      pos=766             （新源）
    /// ⇒ 换源后必须 = 766（单调不减）；若取 FROM 的会**倒退**成 91
    /// ```
    /// ★ 用户会因为"进度从 766 退到 91"而立刻发现 —— 这正是本任务要修的
    ///   那类"换源后记录不对"的症状。
    #[test]
    fn repoint_position_takes_max_when_to_is_larger_mushoku_case() {
        let db = Db::in_memory().unwrap();

        // FROM = 旧源，只看到 91 秒
        db.upsert_progress(&prog_ep("srca:3862", "无职转生", 91, 1440, false, "第01集"))
            .unwrap();
        // TO = 新源，已经看到 766 秒（★ 刻意让 TO 更大）
        db.upsert_progress(&prog_ep("other:999", "无职转生", 766, 1440, false, "第01集"))
            .unwrap();

        db.repoint_item("srca:3862", "other:999").unwrap();

        let p = db.get_progress("other:999").unwrap().expect("合并后必须有行");
        assert_eq!(
            p.position, 766,
            "★★★ position 取 **max(91,766)=766** —— \
             ★ 这是「取 max」与「取 FROM」的**唯一可区分样本**：\
             若取 FROM 的会得到 91 ⇒ 用户进度**倒退** 675 秒"
        );
        // ★ 反向：确认这个样本真的有分辨力（91 ≠ 766）
        assert_ne!(
            91, 766,
            "★ 仪器自检：两个数必须不同，否则本用例失去分辨力"
        );
        assert_eq!(db.list_all_progress().unwrap().len(), 1, "★ 不许出现两行");
    }

    /// ★★★ 集号**不同** ⇒ **两集各自独立存活**（按集扩容后的语义）
    ///
    /// ```text
    /// 老口径（一个作品一行）：TO 有行 + 集号不同 ⇒ TO 行不动，FROM 行删掉
    /// 新口径（一个作品每集一行）：FROM 的第08集与 TO 的第01集**不是同一集**
    ///   ⇒ 第08集搬到新源的作品下**自成一行**，第01集原样保留
    ///   ★ 这正是 Owner 要的："第3集看过 20 分钟" 不该被 "第2集" 顶掉
    /// ```
    ///
    /// ★ 真实形态：时光代理人那组（FROM='第08集' / TO='第01集'）。
    ///   迁移后**不许**把第08集的 700 秒**错位**到第01集上 ——
    ///   但要保留成独立的一行。
    #[test]
    fn repoint_keeps_both_episodes_when_episode_numbers_differ() {
        let db = Db::in_memory().unwrap();

        // FROM 看到第 8 集 700 秒
        db.upsert_progress(&prog_ep("a:1", "时光代理人", 700, 1440, false, "第08集"))
            .unwrap();
        // TO 只看过第 1 集 30 秒
        db.upsert_progress(&prog_ep("b:2", "时光代理人", 30, 1440, false, "第01集"))
            .unwrap();

        db.repoint_item("a:1", "b:2").unwrap();

        // ★ 第01集那条：position 仍是 30（**不许**被第08集的 700 覆盖）
        let ep1 = db
            .get_progress_exact(&progress_key("b", "2", Some("ep-1")))
            .unwrap()
            .expect("TO 的第01集行必须还在");
        assert_eq!(
            ep1.position, 30,
            "★★★ 第08集（700s）**不许错位**到第01集上 ⇒ 第01集仍是 30s。\
             若携带（取 max 得 700）⇒ 用户会在'第01集'上看到第08集的进度 ⇒ 错位"
        );
        assert_eq!(
            ep1.episode_title.as_deref(),
            Some("第01集"),
            "★ 第01集行的 episode_title 不许被 FROM 覆盖"
        );

        // ★ 第08集那条：搬到新源作品下，**自成一行**，原值照搬
        let ep8 = db
            .get_progress_exact(&progress_key("b", "2", Some("ep-8")))
            .unwrap()
            .expect("★ 第08集必须作为**独立一行**搬过来 —— 这正是按集扩容的意义");
        assert_eq!(ep8.position, 700, "★ 第08集的位置原值照搬");
        assert_eq!(ep8.provider, "b");
        assert_eq!(ep8.native_id, "2");

        // ★ FROM 作品下不许再有任何行
        assert!(db.get_progress("a:1").unwrap().is_none(), "★ FROM 作品必须清空");
        assert_eq!(db.list_all_progress().unwrap().len(), 2, "★ 两集各自一行");
    }

    /// ★★ 集号：**只有一侧能解析出** ⇒ 判成**不同集** ⇒ 各自独立成行
    ///
    /// ```text
    /// FROM='正片'（解析不出集号）/ TO='第01集'（集号 1）
    /// ⇒ 不许把 FROM 的 500s 错位到 TO 的第01集上（保守侧，m00753 ⑤）
    /// ⇒ 两者是不同集，各存一行
    /// ```
    #[test]
    fn repoint_keeps_separate_when_only_one_side_has_episode_number() {
        let db = Db::in_memory().unwrap();
        db.upsert_progress(&prog_ep("a:1", "某片", 500, 1440, false, "正片"))
            .unwrap();
        db.upsert_progress(&prog_ep("b:2", "某片", 20, 1440, false, "第01集"))
            .unwrap();

        db.repoint_item("a:1", "b:2").unwrap();

        // TO 的第01集：20s **原样**（不许被 500 覆盖）
        let ep1 = db
            .get_progress_exact(&progress_key("b", "2", Some("ep-1")))
            .unwrap()
            .expect("TO 的第01集行必须还在");
        assert_eq!(
            ep1.position, 20,
            "★★ 一侧解析不出集号（'正片'）⇒ 判成不同集（保守侧）⇒ 不携带 500s。\
             ★ 若写成'都 null 才不同集'，这里会错误地把 500s 携带到第01集上"
        );
        // FROM 的'正片'（无集号 ⇒ 空串哨兵键）：独立成行搬过来
        let zhengpian = db
            .get_progress_exact(&progress_key("b", "2", None))
            .unwrap()
            .expect("★ '正片'也作为独立一行搬过来");
        assert_eq!(zhengpian.position, 500);
        assert_eq!(db.list_all_progress().unwrap().len(), 2, "★ 两行各自独立");
    }

    /// ★★ 集号：**两边都 null** ⇒ 视为匹配（单片，m00753 ⑤）
    #[test]
    fn repoint_carries_when_both_sides_have_no_episode_number() {
        let db = Db::in_memory().unwrap();
        db.upsert_progress(&prog_ep("a:1", "某电影", 500, 5400, false, "正片"))
            .unwrap();
        db.upsert_progress(&prog_ep("b:2", "某电影", 20, 5400, false, "原声版"))
            .unwrap();

        db.repoint_item("a:1", "b:2").unwrap();

        let p = db.get_progress("b:2").unwrap().unwrap();
        assert_eq!(
            p.position, 500,
            "★★ 两边都解析不出集号 ⇒ **视为匹配**（单片：position 是同一段视频的\
             时间偏移，携带有意义）⇒ 取 max(500,20)=500。\
             ★ 若判成不匹配，用户换源后单片进度会**每次丢光**"
        );
    }

    /// ★★★ 空集号撞键守卫（CodeRabbit #21:1826 —— Major）
    ///
    /// ```text
    /// FROM srca:1  episode_id=None  标题「第08集」 position=700
    /// TO   srca:2  episode_id=None  标题「第01集」 position= 30
    /// ```
    ///
    /// 集号 8≠1 ⇒ `to_same = None` ⇒ 走 None 臂整行搬到 TO。
    /// ★ 但 None 臂算出的目标 key 是
    /// `progress_key(to_provider, to_native_id, f.episode_id)` ——
    /// 而 `f.episode_id` 也是 None ⇒ key = `"srca:2:"`，
    /// **正是 TO 那行自己的 key**（老库 `episode_id` 为 NULL ⇒ 空串哨兵）。
    /// ⇒ `INSERT … ON CONFLICT(key) DO UPDATE` 会把 TO 的 30 秒
    /// **整行**换成 FROM 的 700 秒 ⇒ 用户在「第01集」上看到第08集的进度。
    ///
    /// ★ 守卫语义（CR 给的裁决）：键冲突时**退回老语义「保留 TO、丢弃 f」**
    /// —— 这与 [`repoint_keeps_both_episodes_when_episode_numbers_differ`]
    /// 的「第08集独立成行」不冲突：那里 `episode_id` 是 `Some("ep-8")`，
    /// 目标 key 与 TO 的 `"b:2:ep-1"` 不同 ⇒ 守卫不触发、照旧搬过去。
    #[test]
    fn repoint_keeps_target_row_when_empty_episode_id_would_collide() {
        let db = Db::in_memory().unwrap();

        // FROM：episode_id=None（老库口径）+ 标题能解析出集号 8
        let mut f = prog("srca:1", "某片", None, 700);
        f.episode_title = Some("第08集".into());
        db.upsert_progress(&f).unwrap();

        // TO：episode_id=None + 标题能解析出集号 1
        let mut t = prog("srca:2", "某片", None, 30);
        t.episode_title = Some("第01集".into());
        db.upsert_progress(&t).unwrap();

        db.repoint_item("srca:1", "srca:2").unwrap();

        let keep = db
            .get_progress_exact("srca:2:")
            .unwrap()
            .expect("TO 的空集号行必须还在（它就是老库里的那一行）");
        assert_eq!(
            keep.position, 30,
            "★★★ 空集号撞键 ⇒ 必须**保留 TO、丢弃 FROM**：\
             若携带（取 max 得 700）⇒ 用户在「第01集」上看到第08集的进度。\
             修前这里会得到 700"
        );
        assert_eq!(
            keep.episode_title.as_deref(),
            Some("第01集"),
            "★ 保留的必须是 TO 那一行 —— 标题不许被 FROM 的「第08集」覆盖"
        );
        assert_eq!(
            db.list_all_progress().unwrap().len(),
            1,
            "★ 守卫 `continue` ⇒ FROM 那行被丢弃，TO 那行原样留下，总数仍是 1"
        );
    }

    /// ★★★ 撞键守卫的**反向**：`episode_id` 非空 ⇒ 目标 key 不与 TO 相撞
    /// ⇒ 第08集必须**照旧独立成行**搬过去（守卫不许误伤按集扩容的主路径）
    ///
    /// ★ 这条与上一条成对：单看任何一条，都可能被一个「永远 `continue`」
    ///   或「永远不 `continue`」的实现骗过。
    ///
    /// ⚠️ 2026-10-13 合并 origin/main（PR #23）时**改写了本用例的构造**：
    ///   原版两侧都用 `prog_ep`，`episode_id` 是**合成**的
    ///   （「第08集」⇒ `Some("ep-8")` / 「第01集」⇒ `Some("ep-1")`）——
    ///   那依赖 main 侧「两侧 id 都非空且不等 ⇒ 直接判不同集」的写法。
    ///   合并后的判据是**肯定式**：id 不等**一律回退集号**（跨源 id 属于
    ///   各自命名空间、恒不相等；不回退会把同一集拆成两行，见
    ///   `repoint_pairs_across_sources_with_different_episode_id_namespaces`）。
    ///   ⇒ 本用例改成让 **FROM 的 `episode_id` 为 `None`**：
    ///   `progress_key(srca, 2, None) == "srca:2:"` 与 TO 的
    ///   `"srca:2:ep-1"` **不同** ⇒ 守卫不误伤（守卫只在 id 都为空时触发）。
    #[test]
    fn repoint_still_moves_row_when_episode_id_makes_key_distinct() {
        let db = Db::in_memory().unwrap();
        // FROM：老库口径的**空** episode_id（标题仍能解析出集号 8）
        let mut f = prog("srca:1", "某片", None, 700);
        f.episode_title = Some("第08集".into());
        db.upsert_progress(&f).unwrap();
        db.upsert_progress(&prog_ep("srca:2", "某片", 30, 1440, false, "第01集"))
            .unwrap();

        db.repoint_item("srca:1", "srca:2").unwrap();

        let ep8 = db
            .get_progress_exact("srca:2:")
            .unwrap()
            .expect("★ 第08集必须独立成行搬过来（守卫只挡**撞键**，不挡正常搬运）");
        assert_eq!(ep8.position, 700);
        assert_eq!(ep8.provider, "srca");
        assert_eq!(ep8.native_id, "2");
        assert_eq!(
            ep8.episode_title.as_deref(),
            Some("第08集"),
            "★ 搬过来的行保留 FROM 的集标题（None 臂整行照搬）"
        );
        let ep1 = db
            .get_progress_exact(&progress_key("srca", "2", Some("ep-1")))
            .unwrap()
            .expect("TO 的第01集行不动");
        assert_eq!(ep1.position, 30);
    }

    /// ★★★ `to_rows` 必须**回写**（CodeRabbit #23:1891 / #24:1924）
    ///
    /// ```text
    /// TO   srca:9  episode_id=None  标题「第01集」 position=100
    /// FROM srca:1  episode_id=x1    标题「第01集」 position=800
    /// FROM srca:1  episode_id=x2    标题「第01集」 position= 50
    /// ```
    ///
    /// 甲的 episode_id 是 `Some("x1")`、TO 的是 `None` ⇒ 不满足
    /// 「两侧都非空」⇒ 退化成按集号配：`Some(1) == Some(1)` ⇒ 甲配到 TO；
    /// 乙同理 ⇒ **两条 FROM 行配到同一 TO 行**。
    ///
    /// `to_rows` 是循环前的一次性快照 ⇒ 不回写时：
    /// ```text
    /// 第 1 轮：max(800,100)=800 ⇒ 落库 800
    /// 第 2 轮：max( 50,100)=100 ⇒ 落库 100   ← 800 秒被抹掉
    /// ```
    /// ⇒ 直接违反本段自己声明的「position 单调不减」。
    ///
    /// ★ 甲、乙的 `episode_id` **必须不同**（x1 / x2）：
    ///   否则两行算出的 key 相同 ⇒ `upsert_progress` 就把它们合并成一行 ⇒
    ///   一次调用里根本不会出现「两条 FROM 行」。
    #[test]
    fn repoint_writeback_keeps_max_position_across_multiple_from_rows() {
        let db = Db::in_memory().unwrap();

        let mut to = prog("srca:9", "某片", None, 100);
        to.episode_title = Some("第01集".into());
        db.upsert_progress(&to).unwrap();

        let mut a = prog("srca:1", "某片", None, 800);
        a.episode_id = Some("x1".into());
        a.episode_title = Some("第01集".into());
        db.upsert_progress(&a).unwrap();

        let mut b = prog("srca:1", "某片", None, 50);
        b.episode_id = Some("x2".into());
        b.episode_title = Some("第01集".into());
        db.upsert_progress(&b).unwrap();

        assert_eq!(
            db.list_progress_for_item("srca:1").unwrap().len(),
            2,
            "★ 前置条件：FROM 作品下必须真有**两行**（episode_id 不同 ⇒ key 不同）"
        );

        db.repoint_item("srca:1", "srca:9").unwrap();

        let merged = db
            .get_progress_exact("srca:9:")
            .unwrap()
            .expect("TO 的空集号行必须还在（merged 的 episode_id 来自 ..t ⇒ None）");
        assert_eq!(
            merged.position, 800,
            "★★★ 同一次换源里两条 FROM 行配到同一 TO 行 ⇒ 必须取到最大的 800。\
             修前第 2 轮拿的是**旧快照**的 100 ⇒ 落库 100，用户 800 秒被抹掉"
        );
        assert_eq!(
            db.list_all_progress().unwrap().len(),
            1,
            "★ 两条 FROM 行都合进 TO 的同一行 ⇒ FROM 作品必须清空"
        );
    }

    /// ★★★★ `finished` 必须跟 **`updated_at` 最新**那条 FROM 行走
    ///
    /// ══════════════════════════════════════════════════════════════════
    /// # CodeRabbit #23:2009（Minor / Quick win）—— 原实现有个**顺序**漏洞
    /// ══════════════════════════════════════════════════════════════════
    ///
    /// `finished: f.finished` 的字面语义是「**最后迭代到**的 FROM 行说了算」，
    /// 而读 FROM 的 SQL 原先**没有 `ORDER BY`** ⇒ SQLite 不承诺顺序：
    /// ```text
    /// FROM A  position 800  finished=false  updated_at 2000  （较新）
    /// FROM B  position  50  finished=true   updated_at 1000  （较旧）
    /// 若 B 最后迭代 ⇒ 落库 position=800 + finished=true
    ///   ⇒ continue_watching 的 `finished=0` 过滤把整条丢掉
    ///   ⇒ 用户换源后「继续观看」入口**消失**
    /// ```
    /// ★ 修法：读 FROM 的 SQL 加 `ORDER BY updated_at ASC`
    ///   ⇒ 「`updated_at` 最新」那条最后迭代 ⇒ `finished` 取它的值。
    ///
    /// ⚠️ 本用例刻意让**插入顺序与 `updated_at` 顺序相反**（先插的那条
    ///   `updated_at` 更大）：没有 `ORDER BY` 时扫描序通常就是插入序 ⇒
    ///   修复前会拿到**旧**那条的 `finished=true` ⇒ 本用例变红。
    #[test]
    fn repoint_finished_follows_newest_from_row() {
        let db = Db::in_memory().unwrap();

        // TO：集号 1，未看完
        let mut to = prog_ep("b:2", "某片", 100, 1440, false, "第01集");
        to.episode_id = Some("y1".into());
        db.upsert_progress(&to).unwrap();

        // FROM A：**先**插，position 最大、未看完、updated_at 最新
        let mut a = prog_ep("a:1", "某片", 800, 1440, false, "第01集");
        a.episode_id = Some("x1".into());
        a.updated_at = 2000;
        db.upsert_progress(&a).unwrap();

        // FROM B：**后**插，position 小、**已看完**、updated_at 更旧
        let mut b = prog_ep("a:1", "某片", 50, 1440, true, "第1集");
        b.episode_id = Some("x2".into());
        b.updated_at = 1000;
        db.upsert_progress(&b).unwrap();

        assert_eq!(
            db.list_progress_for_item("a:1").unwrap().len(),
            2,
            "★ 仪器自检：FROM 必须有两行（episode_id 不同 ⇒ key 不同）"
        );

        db.repoint_item("a:1", "b:2").unwrap();

        let merged = db
            .get_progress_exact("b:2:y1")
            .unwrap()
            .expect("合并后仍应是 TO 那一行（匹配臂保留 TO 身份）");
        assert_eq!(merged.position, 800, "★ position 取全局 max(800,50,100)=800");
        assert!(
            !merged.finished,
            "★★★★ `finished` 必须来自 `updated_at` **最新**那条 FROM 行（A，false）。\
             若拿到 true（旧那条 B 的值）⇒ continue_watching 的 `finished=0` \
             过滤会把整条丢掉 ⇒ 用户换源后「继续观看」入口**消失**"
        );
    }

    /// ★★★★ 匹配分支下 **`episode_title` 取 TO 的**（真回归锁，m01279 要求）
    ///
    /// ══════════════════════════════════════════════════════════════════
    /// ★ 为什么必须新增这一条：现有的匹配分支样本**全都分辨不出**
    ///   `..t` 与 `..f` 的区别
    /// ══════════════════════════════════════════════════════════════════
    ///
    /// ```text
    /// repoint_position_takes_max_when_to_is_larger_mushoku_case
    ///     两侧 episode_title **都是 "第01集"** ⇒ 同值 ⇒ 改 ..t→..f 看不出来
    /// repoint_does_not_carry_when_episode_numbers_differ
    ///     走 `else { t }` 分支 ⇒ 与 ..t 无关
    /// repoint_carries_whole_row_when_target_has_no_row
    ///     走 None 分支（用 `..f`，本来就是对的）
    /// repoint_carries_when_both_sides_have_no_episode_number
    ///     ★ 唯一的匹配分支异字符串样本（"正片" / "原声版"），
    ///       但它**只断言了 position** ⇒ 仍然分辨不出 episode_title
    /// ```
    ///
    /// ⇒ 本用例两侧集名**写法不同、语义相同**（都解析成 1 ⇒ 进匹配分支），
    ///   然后断言合并结果里的 `episode_title` 是 **TO 的 `'第1集'`**。
    ///   ★ 一旦把 `..t` 改成 `..f`，这条**立刻变红** —— 它才是真的回归锁。
    /// ★★★ 跨源换源：两源的 `episode_id` **命名空间不同**时仍须配对
    ///
    /// ══════════════════════════════════════════════════════════════════
    /// # 这是 CodeRabbit 在 PR #17 上点出的形态（2026-10-12）
    /// ══════════════════════════════════════════════════════════════════
    ///
    /// `repoint_item` **只在跨源时**被调用（`commands_write::repoint_item`
    /// 有 `from_provider == to_provider` 的入口守卫）。而跨源时两边的
    /// `episode_id` 来自**各自源自己的命名空间**，压根不是一套：
    ///
    /// ```text
    /// srca    的「第01集」⇒ episode_id = "48884"
    /// srcv  的「第01集」⇒ episode_id = "51463"
    /// ⇒ `(Some(a), Some(b)) if a == b` 恒为 **false**
    /// ⇒ 两个 `Some` 都非空 ⇒ **根本退不到** `episode_number_from_title` 分支
    /// ⇒ 同一集被判成两集 ⇒ TO 出现**两行第01集**
    /// ```
    ///
    /// # 为什么现有用例抓不到（★ 仪器盲区）
    ///
    /// [`prog_ep`] 把 `episode_id` **由集名推导**（`第01集` ⇒ `Some("ep-1")`）
    /// ⇒ FROM 与 TO **共用同一套 id 命名空间** ⇒ 匹配永远成功。
    /// 真实世界的两个源**不会**共享命名空间 —— 本用例就是来补这个盲区的：
    /// 两侧显式给**不同命名空间**的 `episode_id`。
    ///
    /// # 后果（不是"多一行"这么轻）
    ///
    /// ```text
    /// ① 同一集在 TO 下出现两行（一行带 FROM 的 id、一行带 TO 的 id）
    ///    ⇒ 「继续观看」里同一部剧同一集两张卡
    /// ② `position` 取 max（m00753 ③）**永远不会执行** ⇒ 死代码
    ///    ⇒ 无职转生那组（91 vs 766）实测走不到 ⇒ 用户进度**倒退**
    /// ③ 被搬过去的那行带着 FROM 的 episode_id ⇒ 新源**找不到这一集**
    /// ```
    #[test]
    fn repoint_pairs_across_sources_with_different_episode_id_namespaces() {
        let db = Db::in_memory().unwrap();

        // FROM = 旧源 srca；TO = 新源 srcv（★ provider 必须不同）
        // ★ 两侧 episode_id **显式写成不同命名空间**（真实形态）
        //   集名写法也不同（"第1集" vs "第01集"）但**集号相同**
        let mut f = prog_ep("srca:3611", "某片", 91, 1440, false, "第1集");
        f.episode_id = Some("48884".into()); // srca 自己的 id
        db.upsert_progress(&f).unwrap();

        let mut t = prog_ep("srcv:999", "某片", 766, 1440, false, "第01集");
        t.episode_id = Some("51463".into()); // srcv 自己的 id —— 与 FROM 不同
        db.upsert_progress(&t).unwrap();

        // ★ 仪器自检：两个 id 必须**真的不同**，否则本用例退化成老形态、失去分辨力
        assert_ne!(
            "48884", "51463",
            "★ 仪器自检：两侧 episode_id 必须不同（这正是跨源的真实形态）"
        );

        db.repoint_item("srca:3611", "srcv:999").unwrap();

        let all = db.list_all_progress().unwrap();
        assert_eq!(
            all.len(),
            1,
            "★★★ 同一集跨源必须配成**一行** —— \
             实际 {} 行。两源的 episode_id 命名空间不同，\
             若配对**先**按 episode_id 比且**不再退**到集号，就会得到两行。\
             行：{:?}",
            all.len(),
            all.iter().map(|p| (p.key.clone(), p.episode_id.clone())).collect::<Vec<_>>()
        );

        let merged = &all[0];
        assert_eq!(
            merged.position, 766,
            "★★ position 取 **max(91,766)=766** —— \
             若这里得到 91，说明「跨源配对失败 ⇒ 取 max 成了死代码」\
             ⇒ 用户换源后进度**倒退** 675 秒"
        );
        assert_eq!(
            merged.episode_id.as_deref(),
            Some("51463"),
            "★★ 合并后必须带 **TO（新源）** 的 episode_id —— \
             带 FROM 的 id 新源**找不到这一集**"
        );
        assert_eq!(
            merged.key, "srcv:999:51463",
            "★ 合并后的 key 用 TO 的身份 + TO 的 id"
        );
    }

    /// ★★★ 跨源换源：两源的 `episode_id` **命名空间不同**时仍须配对（history 侧）
    ///
    /// ★ 与上面 progress 那条**同一形态**，但走 `HistoryEntry` 臂 ——
    ///   两张表必须**同一套配对语义**，否则同一部作品在两张表里各说各话。
    #[test]
    fn repoint_history_pairs_across_sources_with_different_episode_id_namespaces() {
        let db = Db::in_memory().unwrap();

        db.add_history(&hist_ep("srca:3611", 91, 1_000, "第1集"))
            .unwrap();
        db.add_history(&hist_ep("srcv:999", 766, 2_000, "第01集"))
            .unwrap();

        db.repoint_item("srca:3611", "srcv:999").unwrap();

        let h = db.list_history(50).unwrap();
        assert_eq!(
            h.len(),
            1,
            "★★★ history 侧：跨源同一集必须配成一行（与 progress 同一套语义）"
        );
        assert_eq!(
            h[0].position, 766,
            "★★ history 的 position 也取 max（91 vs 766）"
        );
        assert_eq!(h[0].watched_at, 2_000, "★ watched_at 取 max");
    }

    #[test]
    fn repoint_matched_arm_keeps_target_episode_title() {
        let db = Db::in_memory().unwrap();
        // ★ FROM 用 "第01集"、TO 用 "第1集" —— 字符串**不同**，
        //   但 episode_number_from_title 都得到 Some(1) ⇒ 进匹配分支。
        //   ★ 这正是**真实用户库**里的写法（srca 写 "第01集"、
        //     hongniuzy2 写 "第1集"，见 .probe/dbcopy-t67c 的读数）。
        db.upsert_progress(&prog_ep("a:1", "某片", 100, 1440, false, "第01集"))
            .unwrap();
        db.upsert_progress(&prog_ep("b:2", "某片", 766, 1440, false, "第1集"))
            .unwrap();

        // ★ 仪器自检：两个集名字符串必须不同，否则本用例失去分辨力
        assert_ne!(
            "第01集", "第1集",
            "★ 仪器自检：两侧集名字符串必须不同"
        );
        // ★ 仪器自检：必须都解析成 Some(1)（否则走的是 else 分支，测不到 ..t）
        assert_eq!(episode_number_from_title(Some("第01集")), Some(1));
        assert_eq!(episode_number_from_title(Some("第1集")), Some(1));

        db.repoint_item("a:1", "b:2").unwrap();

        let p = db.get_progress("b:2").unwrap().unwrap();
        assert_eq!(
            p.episode_title.as_deref(),
            Some("第1集"),
            "★★★★ 匹配分支下 episode_title 必须取 **TO 的**（'第1集'）。\
             ★ 若得到 '第01集' ⇒ 合并臂退化成了 `..f`（取 FROM 的）—— \
             行现在属于新源，集名必须跟着行所属的源走。\
             ⚠️ 旧断言对此**零分辨力**：Progress 臂里本来就没有任何 \
             会命中的正则，`..t`→`..f` 改前改后都不命中（m01279 一节的量化）"
        );
        // ★ position 仍取 max（本样本 TO=766 > FROM=100）
        assert_eq!(p.position, 766, "★ position 取 max(100,766)=766");
        // ★ duration 也来自 TO（本样本两侧同值 1440 ⇒ 无分辨力，仅作存在性检查）
        assert_eq!(p.duration, 1440, "★ duration 来自 TO 的（本样本两侧同值）");
    }

    /// ★★★★ history 段的同构回归锁：匹配分支下 `episode_title` 取 TO 的
    ///
    /// ★ 为什么 progress 那条不够：history 是**另一条** `Some(t) =>` 臂、
    ///   另一份源码。只锁 progress 的话，history 臂被人改成 `..f` 仍然全绿。
    ///   （这正是 m01279 说的"该用例对 progress 段的合并语义零分辨力"的同型问题。）
    #[test]
    fn repoint_matched_arm_keeps_target_episode_title_in_history() {
        let db = Db::in_memory().unwrap();
        db.add_history(&hist_ep("a:1", 100, 5000, "第01集")).unwrap();
        db.add_history(&hist_ep("b:2", 766, 1000, "第1集")).unwrap();

        // ★ 仪器自检：与 progress 那条同款 —— 字符串不同、集号相同
        assert_eq!(episode_number_from_title(Some("第01集")), Some(1));
        assert_eq!(episode_number_from_title(Some("第1集")), Some(1));

        db.repoint_item("a:1", "b:2").unwrap();

        let h = db
            .list_history(100)
            .unwrap()
            .into_iter()
            .find(|h| h.key == "b:2")
            .expect("★ TO 行必须还在");
        assert_eq!(
            h.episode_title.as_deref(),
            Some("第1集"),
            "★★★★ history 匹配分支下 episode_title 必须取 TO 的 —— \
             若得到 '第01集' ⇒ HistoryEntry 臂退化成了 `..f`"
        );
        assert_eq!(h.position, 766, "★ history 的 position 也取 max(100,766)");
        assert_eq!(
            h.watched_at, 5000,
            "★ watched_at 取 max(5000,1000)=5000（history 特有列）"
        );
    }

    /// ★★★ TO **无行** ⇒ FROM 行**整行**搬到 TO 的 key（原值照搬，不重置为 0）
    ///
    /// m00753 ④：这是**最常见**的触发场景（用户因为当前源卡/坏而换源，
    /// 新源从没看过）。在那里重置为 0 ⇒ 每次换源都丢进度 ⇒ 功能反而有害。
    #[test]
    fn repoint_carries_whole_row_when_target_has_no_row() {
        let db = Db::in_memory().unwrap();
        db.upsert_progress(&prog_ep("a:1", "某片", 512, 1440, false, "第03集"))
            .unwrap();

        db.repoint_item("a:1", "b:2").unwrap();

        let p = db.get_progress("b:2").unwrap().expect("必须搬到新 key");
        assert_eq!(p.position, 512, "★★★ 原值照搬 —— 不许重置为 0");
        assert_eq!(p.duration, 1440, "★ duration 一并带过来");
        assert_eq!(p.episode_title.as_deref(), Some("第03集"), "★ 集名一并带过来");
        assert_eq!(p.title, "某片", "★ 标题一并带过来");
        assert!(db.get_progress("a:1").unwrap().is_none(), "★ 旧行删掉");
    }

    /// ★★★ 集号解析器必须与 Dart 侧**逐字一致**（读**同一张**夹具）
    ///
    /// # 夹具位置与两侧读法
    ///
    /// ```text
    /// 夹具：test/fixtures/episode_number_cases.json
    ///   Dart 侧：test/t67_episode_fixture_test.dart
    ///   Rust 侧：本测试
    /// ```
    /// ⚠️ ★ 路径必须是 `../../test/...`（**两个** `..`）——
    ///   `cargo test` 的 cwd 是**包根** `rust/sourin_core/`，
    ///   一个 `..` 会落到 `rust/` 下（那里没有 `test/`）。
    ///   实测：`rust/sourin_core/../test/fixtures/...` ⇒ **不存在**；
    ///         `rust/sourin_core/../../test/fixtures/...` ⇒ 存在。
    ///   失败信息里会打印 cwd，就是为了让这个错误一眼可诊断。
    /// ★ 夹具是**静态**的（不是 Dart 测试落盘生成）——
    ///   生成式夹具会**自愈**：Dart 解析器一旦漂移，测试就把漂移后的结果
    ///   写进夹具 ⇒ Dart 侧永远绿、只剩 Rust 侧变红，夹具再也说不清
    ///   "原本约定了什么"。静态夹具让两份实现都被同一个第三方钉住。
    #[test]
    fn episode_number_fixture_matches_dart() {
        let path = std::path::Path::new("../../test/fixtures/episode_number_cases.json");
        let raw = std::fs::read_to_string(path).unwrap_or_else(|e| {
            panic!(
                "★★★ 夹具读不到: {} （{e}）\n\
                 cwd = {:?}\n\
                 ★ 夹具是 Dart/Rust 两份集号实现的**唯一**共同契约，缺了它\
                 两侧会静默分歧",
                path.display(),
                std::env::current_dir()
            )
        });
        let v: serde_json::Value =
            serde_json::from_str(&raw).expect("夹具必须是合法 JSON");
        let cases = v["cases"].as_array().expect("夹具必须有 cases 数组");

        // ★ 仪器自检：夹具不许被删空（空夹具 ⇒ 断言空洞，永远绿）
        assert!(
            cases.len() >= 20,
            "★ 仪器自检：夹具只有 {} 条（应 ≥20）—— 空夹具会让本测试失去意义",
            cases.len()
        );

        let mut mismatches: Vec<String> = Vec::new();
        for c in cases {
            let input = c["input"].as_str();
            let expected = if c["expected"].is_null() {
                None
            } else {
                c["expected"].as_i64()
            };
            let actual = episode_number_from_title(input);
            if actual != expected {
                mismatches.push(format!(
                    "  input={:?}\n    Dart 夹具 = {:?}\n    Rust 实测 = {:?}",
                    input, expected, actual
                ));
            }
        }
        assert!(
            mismatches.is_empty(),
            "★★★ Rust 集号解析与 Dart 不一致（{} / {} 条）：\n{}\n\
             ★ 两份实现必须逐字等价 —— 否则换源时\"携不携带进度\"会静默分歧。\n\
             ★ 若**有意**改了集号语义，必须同时更新夹具 + 重跑 Dart 侧\
             （dart run .probe/t67t_ep_probe.dart）。",
            mismatches.len(),
            cases.len(),
            mismatches.join("\n")
        );
    }

    /// ★★★ `split_item_key` 必须容忍**双前缀**（生产数据里真实存在）
    ///
    /// # 实据
    ///
    /// `.probe/dbcopy-t67c` 里有这条 key：
    /// ```text
    /// srcv:srcv:av:BV1B8ZJYTEPg
    ///   ^^^^^^^^  ^^^^^^^^ ^^^^^^^^^^^^
    ///   provider  多余前缀  native_id 的真身
    /// ```
    /// ⇒ 按**第一个**冒号切 ⇒ native_id = `srcv:av:BV1B8ZJYTEPg`（完整）。
    ///
    /// ⚠️ 若用 `split(':')` 取第二段 ⇒ native_id 变成 `srcv`
    ///   ⇒ 换源迁移会把它**迁到错误的作品**上（静默、且不可逆）。
    /// ★ 这是 m00753 ② 点名要单独加的一条。
    #[test]
    fn split_item_key_keeps_double_prefixed_native_id_intact() {
        assert_eq!(
            split_item_key("srcv:srcv:av:BV1B8ZJYTEPg").unwrap(),
            (
                "srcv".to_string(),
                "srcv:av:BV1B8ZJYTEPg".to_string()
            ),
            "★★★ 双前缀行：provider 取第一段，native_id 必须是**剩下全部**。\
             截断成 'srcv' 会把记录迁到错误作品上"
        );
        // ★ 与既有单前缀用例并存，证明两种形态都对
        assert_eq!(
            split_item_key("srcv:av:BV1Bfex6tEEH").unwrap(),
            ("srcv".to_string(), "av:BV1Bfex6tEEH".to_string()),
        );
    }

    /// ★★ skip_markers：**FROM 的非 null 优先，缺的用 TO 补**
    /// ★★★ 换源迁移时**中插必须跟着搬**（不许静默丢）
    ///
    /// # 这条挡的是什么（2026-10-26 实测踩到）
    /// ```text
    /// repoint_item 里那条 INSERT 是**整段硬编码列清单**（不走 SKIP_COLS），
    /// 加 `midrolls` 时只改了 SKIP_COLS 与 upsert ⇒
    ///   ① 11 列 10 占位符 ⇒ 语句直接失败（"10 values for 11 columns"）
    ///   ② 就算把占位符补上，若值仍传 `Vec::new()` ⇒ 用户换源后**中插广告区间消失**
    /// ```
    /// 注入验证：把 `merge` 里的 `midrolls:` 改回 `Vec::new()` ⇒ 本条立刻红。
    #[test]
    fn repoint_carries_midrolls_to_target() {
        let db = Db::in_memory().unwrap();
        // FROM：2 段中插
        db.upsert_skip_marker(&SkipMarker {
            key: "from:1".into(),
            provider: "from".into(),
            native_id: "1".into(),
            title: "某剧".into(),
            intro_start: None,
            intro_end: None,
            outro_start: None,
            outro_end: None,
            auto_skip: None,
            midrolls: vec![
                SkipSpan { start: 600, end: 660 },
                SkipSpan { start: 1200, end: 1260 },
            ],
            updated_at: 100,
        })
        .unwrap();
        // TO：1 段中插（且与 FROM 不重叠）⇒ 迁移后应是**并集 3 段**
        db.upsert_skip_marker(&SkipMarker {
            key: "to:2".into(),
            provider: "to".into(),
            native_id: "2".into(),
            title: "某剧".into(),
            intro_start: None,
            intro_end: None,
            outro_start: None,
            outro_end: None,
            auto_skip: None,
            midrolls: vec![SkipSpan { start: 1800, end: 1860 }],
            updated_at: 50,
        })
        .unwrap();

        db.repoint_item("from:1", "to:2").unwrap();

        let got = db.get_skip_marker("to:2").unwrap().expect("迁移后必须有 to 行");
        assert_eq!(
            got.midrolls,
            vec![
                SkipSpan { start: 600, end: 660 },
                SkipSpan { start: 1200, end: 1260 },
                SkipSpan { start: 1800, end: 1860 },
            ],
            "★ FROM 的 2 段必须跟着搬过来，并与 TO 的 1 段合成并集（按起点排序）"
        );
        assert!(
            db.get_skip_marker("from:1").unwrap().is_none(),
            "旧行必须删掉"
        );
    }


    #[test]
    fn repoint_skip_markers_prefers_from_and_fills_from_to() {
        let db = Db::in_memory().unwrap();
        // FROM 只设了片头
        db.upsert_skip_marker(&SkipMarker {
            key: "360:86969".into(),
            provider: "360".into(),
            native_id: "86969".into(),
            title: "老舅".into(),
            intro_start: Some(5),
            intro_end: Some(95),
            outro_start: None,
            outro_end: None,
            auto_skip: None,
            midrolls: Vec::new(),
            updated_at: 100,
        })
        .unwrap();
        // TO 只设了片尾
        db.upsert_skip_marker(&SkipMarker {
            key: "caiji:74774".into(),
            provider: "caiji".into(),
            native_id: "74774".into(),
            title: "老舅".into(),
            intro_start: None,
            intro_end: None,
            outro_start: Some(2500),
            outro_end: Some(2700),
            auto_skip: Some(false),
            midrolls: Vec::new(),
            updated_at: 200,
        })
        .unwrap();

        db.repoint_item("360:86969", "caiji:74774").unwrap();

        let s = db.get_skip_marker("caiji:74774").unwrap().unwrap();
        assert_eq!(s.intro_start, Some(5), "★ FROM 有值 ⇒ 用 FROM 的");
        assert_eq!(s.intro_end, Some(95), "★ FROM 有值 ⇒ 用 FROM 的");
        assert_eq!(s.outro_start, Some(2500), "★ FROM 是 null ⇒ 用 TO 补");
        assert_eq!(s.outro_end, Some(2700), "★ FROM 是 null ⇒ 用 TO 补");
        assert_eq!(s.auto_skip, Some(false), "★ FROM 是 null ⇒ 用 TO 补");
        assert!(db.get_skip_marker("360:86969").unwrap().is_none(), "旧行必须删掉");
    }

    #[test]
    fn repoint_is_idempotent_and_noop_when_source_missing() {
        let db = Db::in_memory().unwrap();

        // ① from 四张表都没有 ⇒ 什么都不做，**不报错**
        db.repoint_item("ghost:1", "caiji:74774")
            .expect("from 不存在时必须成功（空操作），不许报错");
        assert_eq!(db.list_favorites(true).unwrap().len(), 0);

        // ② from == to ⇒ 空操作（不删自己）
        db.upsert_progress(&prog_full("caiji:74774", "老舅", 300, 2700, false))
            .unwrap();
        db.repoint_item("caiji:74774", "caiji:74774").unwrap();
        assert_eq!(
            db.list_all_progress().unwrap().len(),
            1,
            "★ from == to 必须原样保留（若写成'先删后写'会把唯一那行删掉）"
        );

        // ③ 非法 key ⇒ 报错（不 panic）
        assert!(db.repoint_item("nocolon", "caiji:74774").is_err());
        assert!(db.repoint_item("caiji:74774", "nocolon").is_err());
    }

    /// ★★ 合并后**不许**留下墓碑 —— 否则备份导出会把同一部作品数成两条
    #[test]
    fn repoint_leaves_no_tombstone_in_favorites() {
        let db = Db::in_memory().unwrap();
        db.upsert_favorite(&fav_full("360:86969", true, true, 0, 100, 200))
            .unwrap();
        db.repoint_item("360:86969", "caiji:74774").unwrap();

        // include_deleted=true 是**备份导出**用的口径
        let all = db.list_favorites(true).unwrap();
        assert_eq!(
            all.len(),
            1,
            "★★ 备份口径下也**只能有一条** —— 留墓碑会让备份里出现重复，\
             与'合并'目标自相矛盾"
        );
        assert!(!all[0].deleted, "合并后的行必须是活行");
    }

    // ═══════════════════════════════════════════════════════════════════
    //  ★★★ 真实数据实测（默认 #[ignore]，需显式 --ignored 才跑）
    // ═══════════════════════════════════════════════════════════════════

    // This historical assertion set runs only against a caller-selected snapshot.
    // Resolve no real application directory and perform no I/O on missing input.
    fn explicit_repoint_snapshot(
        input: Option<std::ffi::OsString>,
    ) -> Result<std::path::PathBuf, &'static str> {
        let value = input.ok_or("SOURIN_T67_SNAPSHOT_DB must name an explicit snapshot")?;
        let text = value.to_str().ok_or("snapshot path must be Unicode")?;
        if text.trim().is_empty()
            || text.chars().any(char::is_control)
            || text.split(['/', '\\']).any(|part| part == "." || part == "..")
        {
            return Err("snapshot path must be nonempty without dot traversal");
        }
        let path = std::path::PathBuf::from(&value);
        if !path.is_absolute() {
            return Err("snapshot path must be absolute");
        }
        #[cfg(windows)]
        if !matches!(path.components().next(), Some(std::path::Component::Prefix(prefix))
            if matches!(prefix.kind(), std::path::Prefix::Disk(_) | std::path::Prefix::VerbatimDisk(_)))
        {
            return Err("snapshot path must use a local disk");
        }
        Ok(path)
    }

    #[test]
    fn repoint_snapshot_input_fails_before_any_io_without_explicit_absolute_path() {
        assert!(explicit_repoint_snapshot(None).is_err());
        for value in ["", " ", "relative.db", "../snapshot.db", "folder/../snapshot.db"] {
            assert!(explicit_repoint_snapshot(Some(value.into())).is_err(), "{value}");
        }
    }

    #[test]
    fn repoint_snapshot_input_preserves_an_explicit_task_path() {
        let path = std::env::temp_dir().join("sourin-snapshot-input-does-not-read.db");
        assert!(path.is_absolute());
        assert_eq!(explicit_repoint_snapshot(Some(path.as_os_str().to_owned())).unwrap(), path);
        let traversal = std::env::temp_dir().join(".").join("snapshot.db");
        assert!(explicit_repoint_snapshot(Some(traversal.into_os_string())).is_err());
    }

    /// 在**用户真实数据的只读副本**上跑一次真实换源
    ///
    /// # 为什么 `#[ignore]`
    ///
    /// 它依赖 `.probe/dbcopy-t67c/`（含 WAL 的一致性快照）。
    /// 那个目录是**取证件**，不该成为单测的硬依赖 ——
    /// 缺了它会让 `cargo test --release --lib` 基线**变红**，
    /// 而基线是全队的判据。⇒ 默认跳过，显式 `--ignored` 才跑。
    ///
    /// # ★★ 基准为什么是 `t67c` 而不是 `t67` / `t67b`
    ///
    /// `.probe/dbcopy-t67/` 手工复制时**漏了 `-wal`/`-shm`** ⇒ 陈旧快照
    /// （16 行 vs 活库 27 行，少 11 行）。Lead 曾拿它当基准，已纠正。
    /// 手工复制 db+wal+shm 在写入进行中还会拿到**撕裂**快照。
    /// ⇒ 唯一有效基准是 **`t67c`**（SQLite backup API + 源库 `mode=ro` 取的）。
    /// 旧那份留着但标注"无效基准"，别删。
    ///
    /// # 跑法
    ///
    /// ```powershell
    /// $env:SOURIN_T67_SNAPSHOT_DB = "<OWNED_SNAPSHOT_DB>"
    /// cargo test --release --lib real_user_data_repoint -- --ignored --nocapture
    /// ```
    ///
    /// # ★ 为什么必须在**副本**上跑
    ///
    /// 用户真实库 `%APPDATA%\app.sourin.player\` **绝不能碰**
    /// （本仓铁律；而且它此刻正被运行中的客户端持有）。
    /// 快照由 `.probe/t67e_live_snapshot.py` 用 SQLite backup API 取，
    /// 源库以 `mode=ro` 只读打开。
    ///
    /// # ★★ 这条测的正是《老舅》那个真实形态
    ///
    /// ```text
    /// 360:86969     pos=4    dur=2777   （旧源）
    /// caiji:74774   pos=1    dur=2759   （新源，★ TO 行**已存在**）
    /// ⇒ 换源后：两条变一条、且指向 caiji
    /// ```
    #[test]
    #[ignore = "依赖 .probe/dbcopy-t67c/ 取证件；用 --ignored 显式跑"]
    fn real_user_data_repoint_laojiu() {
        let snap = explicit_repoint_snapshot(std::env::var_os("SOURIN_T67_SNAPSHOT_DB"))
            .expect("必须显式选择原有一致性快照；不发现或回退真实用户库");
        assert!(snap.is_file(), "显式快照不是可用文件: {}", snap.display());

        // ★ 在**临时副本**上跑 —— 绝不改动取证件本身
        let tmp = std::env::temp_dir().join(format!(
            "t67_e2e_{}_{}.db",
            std::process::id(),
            chrono::Utc::now().timestamp_millis()
        ));
        let _ = std::fs::remove_file(&tmp);
        std::fs::copy(snap, &tmp).expect("复制快照失败");

        let db = Db::open(&tmp).unwrap();

        // ── 前置：确认快照里确实是那两条 ──
        let before: Vec<Progress> = db
            .list_all_progress()
            .unwrap()
            .into_iter()
            .filter(|p| p.title == "老舅")
            .collect();
        assert_eq!(
            before.len(),
            3,
            "前置：t67c 里《老舅》必须是 **3** 条（360:86969 + caiji:74774 + caiji-2:74774）—— \
             ⚠️ 无效基准 t67 里只有 2 条，若这里变成 2 说明快照又用错了"
        );
        let from = before.iter().find(|p| p.key == "360:86969").expect("360 行");
        let to = before.iter().find(|p| p.key == "caiji:74774").expect("caiji 行");
        eprintln!(
            "[E2E] 迁移前: 360:86969 pos={} dur={} | caiji:74774 pos={} dur={}",
            from.position, from.duration, to.position, to.duration
        );
        /*
         * ★ 仪器自检：两侧 duration 必须**不同**，否则下面那条
         *   「duration 取 TO 的」断言**失去分辨力**（两条规则同值 ⇒ 假证据）。
         *   实测 t67c：FROM.duration=2777 / TO.duration=2759 ⇒ 可分辨。
         */
        assert_ne!(
            from.duration, to.duration,
            "★ 仪器自检：两侧 duration 必须不同（FROM={} TO={}），\
             否则「duration 取 TO 的」这条断言无法分辨",
            from.duration, to.duration
        );
        // ★ 前置：favorites 里只有 caiji 那条（360 没有 favorites 行）
        let fav_before = db.list_favorites(true).unwrap();
        assert!(
            fav_before.iter().any(|f| f.key == "caiji:74774"),
            "前置：favorites 里必须有 caiji:74774"
        );
        assert!(
            !fav_before.iter().any(|f| f.key == "360:86969"),
            "前置：360:86969 本来不在 favorites 里"
        );

        // ── ★ 执行真实迁移（生产代码路径）──
        db.repoint_item("360:86969", "caiji:74774").unwrap();

        // ── 后置 ①：progress 里《老舅》**只剩一条**，且指向 caiji ──
        let after: Vec<Progress> = db
            .list_all_progress()
            .unwrap()
            .into_iter()
            .filter(|p| p.title == "老舅")
            .collect();
        assert_eq!(
            after.len(),
            2,
            "★★★ 迁移后《老舅》剩 **2** 条（caiji:74774 合并后仍在 + caiji-2:74774 未被碰）—— \
             360:86969 必须消失、caiji:74774 必须留下，两条并一条"
        );
        let a = after
            .iter()
            .find(|p| p.key == "caiji:74774")
            .expect("★ 合并后的 caiji:74774 行必须在");
        assert_eq!(a.key, "caiji:74774", "★ 合并目标必须指向**新源**");
        assert_eq!(a.provider, "caiji");
        assert_eq!(a.native_id, "74774");
        eprintln!(
            "[E2E] 迁移后: key={} pos={} dur={} title={:?}",
            a.key, a.position, a.duration, a.title
        );
        /*
         * ★★ m00753 ③④⑦：TO 有行 + 集号匹配（两侧都是 '第01集' ⇒ 1 == 1）
         *    ⇒ 保留 TO 那一行，只把 position 覆盖为 max(FROM, TO)。
         *
         * ⚠️ 本组的**分辨力有限**，如实记录：
         *    FROM.position=4 / TO.position=1 ⇒ max = 4 = **恰好等于** from.position
         *    ⇒ 这条断言只能分辨「取 max」vs「取 TO 的」，**不能**分辨
         *      「取 max」vs「取 FROM 的」—— 数学上 max 不可能同时不等于两个操作数。
         *    ⇒ 「取 max」vs「取 FROM 的」由下面的**无职转生**那组分辨
         *      （FROM=91 / TO=766 ⇒ max=766 ≠ 91）。
         */
        assert_eq!(
            a.position,
            from.position.max(to.position),
            "★★ position 必须取 **max(FROM={}, TO={})={}**（m00753 ③）—— \
             单调不减，绝不丢进度",
            from.position,
            to.position,
            from.position.max(to.position)
        );
        // ★ 反向断言：不许取 TO 的（若取 TO 的这里会得到 1）
        assert_ne!(
            a.position, to.position,
            "★★ 不许取 **TO 的** position（{}）—— 那会让用户进度倒退",
            to.position
        );
        /*
         * ★★ m00753 ⑦：TO 有行 + 匹配 ⇒ 除 position 外**其余列保持 TO 的**。
         *    本组 FROM.duration=2777 ≠ TO.duration=2759 ⇒ **有分辨力**
         *    （上面的 assert_ne! 仪器自检已确认两者不同）。
         */
        assert_eq!(
            a.duration, to.duration,
            "★★★ duration 必须取 **TO** 的（{}）—— 行现在属于新源，\
             duration 应反映新源（FROM 的是 {}）",
            to.duration, from.duration
        );
        assert_ne!(
            from.duration, to.duration,
            "★ 仪器自检：两侧 duration 必须不同，否则上一条断言无分辨力"
        );

        // ── 后置 ②：旧 key 在**四张表**里都不存在了 ──
        assert!(db.get_progress("360:86969").unwrap().is_none(), "旧 progress 行必须没了");
        assert!(db.get_favorite("360:86969").unwrap().is_none(), "旧 favorites 行必须没了");
        assert!(
            !db.list_history(100_000)
                .unwrap()
                .iter()
                .any(|h| h.key == "360:86969"),
            "旧 history 行必须没了"
        );
        assert!(
            db.get_skip_marker("360:86969").unwrap().is_none(),
            "旧 skip_markers 行必须没了"
        );

        // ── 后置 ③：history 里《老舅》也剩 2 条（同一套三态语义）──
        let hist: Vec<_> = db
            .list_history(100_000)
            .unwrap()
            .into_iter()
            .filter(|h| h.title == "老舅")
            .collect();
        assert_eq!(
            hist.len(),
            2,
            "★★ history 里《老舅》剩 2 条（caiji:74774 + caiji-2:74774）—— \
             ★ progress 与 history 必须**同一套语义**，否则同一作品两表各说各话"
        );
        let h = hist
            .iter()
            .find(|h| h.key == "caiji:74774")
            .expect("★ 合并后的 caiji:74774 history 行必须在");
        assert_eq!(
            h.position,
            from.position.max(to.position),
            "★★ history 的 position 同样取 **max**（m00753 ③）"
        );
        assert_eq!(
            h.duration, to.duration,
            "★★ history 的 duration 同样取 **TO** 的（m00753 ⑦）"
        );

        // ── 后置 ④：favorites 那条仍在（OR 合并：本来就有的不能丢）──
        let fav_after = db.list_favorites(true).unwrap();
        let hit = fav_after
            .iter()
            .find(|f| f.key == "caiji:74774")
            .expect("★★ caiji:74774 的收藏行必须还在（不能因为迁移把它弄丢）");
        assert!(hit.favorited, "★ 原本 favorited=1 ⇒ 合并后仍为真");
        assert_eq!(
            fav_after.iter().filter(|f| f.title == "老舅").count(),
            1,
            "★★ favorites 里《老舅》只能一条（caiji-2:74774 本来就没有 favorites 行）"
        );

        // ── 后置 ⑤：★ 全表行数守恒（27 行 → 26 行，不是 27 也不是 25）──
        let n_prog = db.list_all_progress().unwrap().len();
        eprintln!("[E2E] progress 总行数 = {n_prog}（迁移前 27）");
        assert_eq!(
            n_prog, 26,
            "★★★ 迁移后 progress 必须**少一行**（27 → 26）—— \
             360:86969 并进已存在的 caiji:74774，且旧行已删"
        );

        // ═══════════════════════════════════════════════════════════════
        //  ★★★★ m00753 ③ 的**唯一可区分锚点**：无职转生那组
        //
        //  FROM = srca:3862        pos=91   dur=1420  ep='第01集' ⇒ 集号 1
        //  TO   = hongniuzy2:150722  pos=766  dur=1420  ep='第1集'  ⇒ 集号 1
        //  ⇒ 集号**匹配** ⇒ position = max(91, 766) = **766**
        //
        //  ★ 为什么必须用它：老舅那组 FROM=4 > TO=1 ⇒ max 恰好等于 FROM，
        //    分辨不出「取 max」与「取 FROM 的」。只有**本组** FROM < TO，
        //    两条规则给出**不同**答案（91 vs 766）⇒ 有分辨力。
        //    ⚠️ 若这里得到 91，说明实现退化回 m00370 的"取 FROM"。
        // ═══════════════════════════════════════════════════════════════
        let m_from_key = "srca:3862";
        let m_to_key = "hongniuzy2:150722";

        let m_before: Vec<Progress> = db
            .list_all_progress()
            .unwrap()
            .into_iter()
            .filter(|p| p.key == m_from_key || p.key == m_to_key)
            .collect();
        assert_eq!(m_before.len(), 2, "前置：无职转生那组必须两条都在");
        let mf = m_before.iter().find(|p| p.key == m_from_key).expect("srca 行");
        let mt = m_before.iter().find(|p| p.key == m_to_key).expect("hongniuzy2 行");
        eprintln!(
            "[E2E] 无职转生 改前: srca:3862 pos={} dur={} ep={:?} | \
             hongniuzy2:150722 pos={} dur={} ep={:?}",
            mf.position, mf.duration, mf.episode_title, mt.position, mt.duration, mt.episode_title
        );
        // ★ 仪器自检：两个 position 必须**不同**，且 FROM < TO —— 否则失去分辨力
        assert_ne!(
            mf.position, mt.position,
            "★ 仪器自检：无职转生那组两侧 position 必须不同（FROM={} TO={}）",
            mf.position, mt.position
        );
        assert!(
            mf.position < mt.position,
            "★★ 仪器自检：必须 FROM < TO（FROM={} TO={}）—— \
             只有这个方向才能分辨「取 max」与「取 FROM 的」；\
             若反向，两条规则同值 ⇒ 本用例失去分辨力",
            mf.position, mt.position
        );
        // ★ 仪器自检：两侧集号必须都解析成 1（否则走的不是"匹配"分支）
        assert_eq!(
            episode_number_from_title(mf.episode_title.as_deref()),
            Some(1),
            "★ 仪器自检：FROM 的集名 {:?} 必须解析成 1",
            mf.episode_title
        );
        assert_eq!(
            episode_number_from_title(mt.episode_title.as_deref()),
            Some(1),
            "★ 仪器自检：TO 的集名 {:?} 必须解析成 1（'第1集' 没有前导零）",
            mt.episode_title
        );
        // ★ 前置：favorites 与 skip_markers 里只有 FROM 侧（TO 侧无行）
        let m_fav_before = db.list_favorites(true).unwrap();
        assert!(
            m_fav_before.iter().any(|f| f.key == m_from_key),
            "前置：favorites 里必须有 srca:3862（following=1 那行）"
        );
        assert!(
            !m_fav_before.iter().any(|f| f.key == m_to_key),
            "前置：favorites 里**没有** hongniuzy2:150722 ⇒ 走「整行搬过去」分支"
        );
        assert!(
            db.get_skip_marker(m_from_key).unwrap().is_some(),
            "前置：skip_markers 里必须有 srca:3862"
        );
        assert!(
            db.get_skip_marker(m_to_key).unwrap().is_none(),
            "前置：skip_markers 里**没有** hongniuzy2:150722 ⇒ 整行搬过去"
        );

        // ── ★ 执行第二组真实迁移 ──
        db.repoint_item(m_from_key, m_to_key).unwrap();

        // ── 后置 ⑥：★ 无职转生 position 91 → **766**（唯一可区分锚点）──
        let m_after = db
            .get_progress(m_to_key)
            .unwrap()
            .expect("★ hongniuzy2:150722 的行必须在");
        eprintln!(
            "[E2E] 无职转生 改后: {} pos={} dur={} ep={:?}",
            m_after.key, m_after.position, m_after.duration, m_after.episode_title
        );
        assert_eq!(
            m_after.position, 766,
            "★★★★ 无职转生：position 必须 = max(91, 766) = **766** —— \
             ⚠️ 若得到 91，说明实现退化回 m00370 的「取 FROM 的」\
             （用户进度倒退 675 秒）。这是全库**唯一**能分辨两条规则的样本。\
             改前={} 改后={}",
            mf.position, m_after.position
        );
        assert_eq!(m_after.position, mf.position.max(mt.position), "★ 同上，用 max 表达式复核");
        assert_ne!(
            m_after.position, mf.position,
            "★★ 反向断言：不许等于 FROM 的 91 —— 那正是被取代的旧规则"
        );
        // ★ 其余列保持 TO 的（本组两侧 duration 都是 1420，**无分辨力**，如实记录）
        assert_eq!(m_after.duration, mt.duration, "★ duration 取 TO 的（本组两侧同值 1420，无分辨力）");
        assert_eq!(
            m_after.episode_title, mt.episode_title,
            "★★ episode_title 必须保持 **TO** 的（'第1集'）—— 行属于新源"
        );
        // ★★ `updated_at` 取 **TO 的**，不是 max —— m00753 ⑦ 明确列了
        //    「其余列（duration / episode_title / updated_at）保持 TO 的」。
        //    ★ 本组两侧 updated_at 恰好**不同**（TO=1790593398542 <
        //      FROM=1790657967225）⇒ 这条断言**有分辨力**：
        //      取 max 会得到 1790657967225 ⇒ 立刻变红。
        //      （我第一版这里写成了 `max`，E2E 当场抓出来了 —— 见下面的自检。）
        assert_ne!(
            mf.updated_at, mt.updated_at,
            "★ 仪器自检：两侧 updated_at 必须不同，否则本断言失去分辨力"
        );
        assert_eq!(
            m_after.updated_at, mt.updated_at,
            "★★ progress 的 updated_at 取 **TO 的**（m00753 ⑦：其余列保持 TO 的）—— \
             行现在属于新源，时间戳由新源后续的周期性保存自然刷新。\
             ⚠️ 若得到 {}（= max）说明写成了 `max`",
            mt.updated_at.max(mf.updated_at)
        );
        // ★ 旧行必须消失
        assert!(
            db.get_progress(m_from_key).unwrap().is_none(),
            "★★ srca:3862 的 progress 行必须被删（不丢进度也不能留重影）"
        );

        // ── 后置 ⑦：history 同步（同一套三态）──
        let m_hist: Vec<_> = db
            .list_history(100_000)
            .unwrap()
            .into_iter()
            .filter(|h| h.key == m_from_key || h.key == m_to_key)
            .collect();
        assert_eq!(
            m_hist.len(),
            1,
            "★★ history 里无职转生那组也必须只剩 **一条**（两条并一条）"
        );
        assert_eq!(m_hist[0].key, m_to_key);
        assert_eq!(
            m_hist[0].position, 766,
            "★★★★ history 的 position 同样必须 = **766**（与 progress 一致）"
        );
        assert_eq!(
            m_hist[0].episode_title, mt.episode_title,
            "★★ history 的 episode_title 同样保持 TO 的"
        );

        // ── 后置 ⑧：favorites 的 srca:3862 行**整行搬**到 hongniuzy2:150722 ──
        let m_fav_after = db.list_favorites(true).unwrap();
        assert!(
            m_fav_after.iter().all(|f| f.key != m_from_key),
            "★★ favorites 里 srca:3862 必须没了"
        );
        let m_fav_new = m_fav_after
            .iter()
            .find(|f| f.key == m_to_key)
            .expect("★★★ favorites 里必须出现 hongniuzy2:150722（TO 无行 ⇒ 整行搬）");
        assert!(
            m_fav_new.following,
            "★★ following=1 必须带过来（追更标记不能丢）—— 这正是本任务报的症状之一"
        );
        assert_eq!(
            m_fav_new.unread_count, 1,
            "★ unread_count=1 必须带过来"
        );
        assert_eq!(
            m_fav_new.last_episode_count, 14,
            "★ last_episode_count=14 必须带过来"
        );
        assert_eq!(
            m_fav_new.last_episode_title.as_deref(),
            Some("第14集"),
            "★ last_episode_title 必须带过来"
        );
        assert!(
            !m_fav_new.favorited,
            "★ 原本 favorited=0 ⇒ 搬过来仍是 0（TO 无行，没有 OR 对象）"
        );

        // ── 后置 ⑨：skip_markers 的 srca:3862 行整行搬到 hongniuzy2:150722 ──
        assert!(
            db.get_skip_marker(m_from_key).unwrap().is_none(),
            "★★ skip_markers 里 srca:3862 必须没了"
        );
        let m_skip = db
            .get_skip_marker(m_to_key)
            .unwrap()
            .expect("★★★ skip_markers 里必须出现 hongniuzy2:150722（TO 无行 ⇒ 整行搬）");
        assert_eq!(m_skip.intro_end, Some(69), "★ intro_end=69 必须带过来");
        assert_eq!(m_skip.intro_start, Some(0), "★ intro_start=0 必须带过来");

        // ═══════════════════════════════════════════════════════════════
        //  ★★ m00753 ②：双前缀坏行必须**完整保留** native_id
        //
        //  t67c 里 `srcv:srcv:av:BV1B8ZJYTEPg` 与
        //  `srcv:av:BV1B8ZJYTEPg` **并存**（前者是生产数据里已有的坏行）。
        //  `split_item_key` 用 `split_once(':')` ⇒
        //      provider='srcv', native_id='srcv:av:BV1B8ZJYTEPg'
        //  ★ 若用 `split(':')` 取第二段，native_id 会被截成 'srcv'
        //    ⇒ 迁到**错误作品**。
        // ═══════════════════════════════════════════════════════════════
        let dbl = "srcv:srcv:av:BV1B8ZJYTEPg";
        let single = "srcv:av:BV1B8ZJYTEPg";
        let dbl_row = db
            .get_progress(dbl)
            .unwrap()
            .expect("★★ 前置：t67c 里必须存在双前缀那条 progress 行");
        assert_eq!(
            dbl_row.native_id, "srcv:av:BV1B8ZJYTEPg",
            "★★★ 双前缀行的 native_id 必须**完整**（含内层 'srcv:'）—— \
             截断成 'srcv' 会把它迁到错误作品"
        );
        assert_eq!(dbl_row.provider, "srcv", "★ provider 仍是第一段");
        assert_eq!(dbl_row.position, 15, "★ 双前缀行 pos=15（对照单前缀行 pos=6）");
        let single_row = db
            .get_progress(single)
            .unwrap()
            .expect("★ 前置：t67c 里必须存在单前缀那条 progress 行");
        assert_eq!(single_row.native_id, "av:BV1B8ZJYTEPg", "★ 单前缀行 native_id='av:BV1B8ZJYTEPg'");
        assert_eq!(single_row.position, 6, "★ 单前缀行 pos=6");
        assert_ne!(
            dbl_row.position, single_row.position,
            "★ 仪器自检：两条 position 必须不同（15 vs 6），否则无法分辨它们是否被混淆"
        );
        /*
         * ★ 两者 provider **相同**（都是 'srcv'）⇒
         *   `commands_write::repoint_item` 的 `from_provider == to_provider`
         *   守卫会**正确拦住** —— 它们不该被迁移（同一源内的 id 漂移）。
         *   这里直接调 `Db::repoint_item`（无守卫），所以只验证
         *   `split_item_key` 的解析结果，不验证守卫（守卫由 Dart 契约测试覆盖）。
         */
        let (dp, dn) = split_item_key(dbl).unwrap();
        assert_eq!(
            (dp.as_str(), dn.as_str()),
            ("srcv", "srcv:av:BV1B8ZJYTEPg"),
            "★★★ split_item_key 必须用 split_once：双前缀 ⇒ native_id 完整不丢"
        );

        drop(db);
        let _ = std::fs::remove_file(&tmp);
        eprintln!("[E2E] ✓ 真实数据实测通过（副本已删，用户库未被碰）");
    }

    // ══════════════════════════════════════════════════════════════════
    //  ★★★ 进度主键迁移：按作品 → 按集（2026-10-12）
    // ══════════════════════════════════════════════════════════════════
    //
    // 这一组测试的本质：**造一个老 schema 的库**（progress 的 key 是
    // `provider:native_id`、**没有 item_key 列**），跑 `Db::open`（内部
    // `migrate()`），断言迁移结果。全部用临时库，**绝不碰用户真实库**。

    /// 造一个**老口径**的 progress 库（只有 key，无 item_key），并塞进给定行
    ///
    /// 返回临时文件路径。逐字建的是**迁移前**的表：
    /// ```sql
    /// CREATE TABLE progress (key TEXT PRIMARY KEY, ...);  -- 只有按作品 key
    /// ```
    fn old_schema_db(rows: &[(&str, &str, &str, &str, Option<&str>, i64, i64, bool, i64)]) -> std::path::PathBuf {
        use std::sync::atomic::{AtomicU64, Ordering};
        // ★ 进程内唯一序号：单靠毫秒时间戳会让并发用例撞到同一个文件
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let tmp = std::env::temp_dir().join(format!(
            "prog_mig_{}_{}_{}.db",
            std::process::id(),
            chrono::Utc::now().timestamp_millis(),
            SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = std::fs::remove_file(&tmp);
        let conn = Connection::open(&tmp).unwrap();
        conn.execute_batch(
            r#"
            CREATE TABLE progress (
                key             TEXT PRIMARY KEY,
                provider        TEXT NOT NULL,
                native_id       TEXT NOT NULL,
                title           TEXT NOT NULL,
                cover           TEXT,
                episode_id      TEXT,
                episode_title   TEXT,
                position        INTEGER NOT NULL DEFAULT 0,
                duration        INTEGER NOT NULL DEFAULT 0,
                finished        INTEGER NOT NULL DEFAULT 0,
                updated_at      INTEGER NOT NULL
            );
            CREATE INDEX idx_prog_updated ON progress(updated_at DESC);
            "#,
        )
        .unwrap();
        for (key, provider, native_id, title, episode_id, pos, dur, fin, up) in rows {
            conn.execute(
                "INSERT INTO progress \
                 (key,provider,native_id,title,cover,episode_id,episode_title,position,duration,finished,updated_at) \
                 VALUES (?1,?2,?3,?4,NULL,?5,NULL,?6,?7,?8,?9)",
                params![key, provider, native_id, title, episode_id, pos, dur, *fin as i32, up],
            )
            .unwrap();
        }
        drop(conn);
        tmp
    }

    /// ★ 迁移正确性：老 schema → migrate() ⇒ 行数不变、key 换新口径、数据逐字保留
    #[test]
    fn progress_migration_rewrites_key_and_preserves_data() {
        // 四行：一集有 id、一条 null 集（空串哨兵）、另一作品、一条**带空白**的集号
        let tmp = old_schema_db(&[
            ("srca:3611", "srca", "3611", "长剧", Some("48884"), 2971, 9285, false, 111),
            ("srca:3612", "srca", "3612", "单片", None, 42, 5400, false, 222),
            ("srcv:BV1", "srcv", "BV1", "番", Some("51463"), 100, 1440, true, 333),
            ("srca:3613", "srca", "3613", "留白集", Some(" ep1 "), 7, 1440, false, 444),
        ]);

        let db = Db::open(&tmp).unwrap();
        let all = db.list_all_progress().unwrap();

        // ① 行数不变（老 key 是主键 ⇒ 每作品一行 ⇒ 新 key 只更细 ⇒ 必须相等）
        assert_eq!(all.len(), 4, "★ 迁移不得增减行数");

        // ② 新 key 口径：provider:native_id:episode_id（null ⇒ 空串）
        let long = all.iter().find(|p| p.title == "长剧").unwrap();
        assert_eq!(long.key, "srca:3611:48884", "★ 有集号 ⇒ 拼上集号");
        let single = all.iter().find(|p| p.title == "单片").unwrap();
        assert_eq!(
            single.key, "srca:3612:",
            "★★ 老行 episode_id 为 NULL ⇒ 空串哨兵（不能留 null，否则唯一约束失效）"
        );
        /*
         * ★★ SQL 迁移里拼的 key 必须**逐字等于** Rust `progress_key` 的结果
         *    —— 这是全仓唯一一处"在 SQL 里拼键"（见迁移处的注释），
         *    一致性只能靠这条断言钉死（改了任一处，这里必红）。
         */
        for p in &all {
            assert_eq!(
                p.key,
                progress_key(&p.provider, &p.native_id, p.episode_id.as_deref()),
                "★★ 迁移 SQL 拼出的 key 必须与 progress_key() 逐字一致（两处拼法漂了）"
            );
        }

        // ③ 旧数据逐字保留
        assert_eq!(long.position, 2971, "★ position 逐字保留");
        assert_eq!(long.duration, 9285, "★ duration 逐字保留");
        assert_eq!(long.provider, "srca");
        assert_eq!(long.native_id, "3611");
        assert_eq!(long.episode_id.as_deref(), Some("48884"));
        assert!(!long.finished);
        assert_eq!(long.updated_at, 111);
        assert_eq!(single.episode_id, None, "★ 老 null 集号仍是 null（列本身）");
        /*
         * ★★★ 带空白的集号**原样进 key**（CodeRabbit 在 PR #21 / #23 / #24 各点了一次）
         *
         * 迁移 SQL 只写 `COALESCE(episode_id,'')`，而 `progress_key` 以前写
         * `episode_id.map(str::trim)` —— 两边口径不同 ⇒ 同一集裂成两行。
         * 最终裁决是「**都不 trim**」（理由见 `progress_key` 的文档：SQLite 的
         * `TRIM(x)` 只去半角空格，Rust 的 `str::trim` 去所有 Unicode 空白，
         * 两套规则永远追不平）。
         *
         * ★ 本行就是那条裁决的**回归锁**：若哪天有人把 `str::trim` 加回去，
         *   `progress_key` 会得到 `"srca:3613:ep1"` ⇒ 与下面这个字面量不等 ⇒ 红。
         */
        let padded = all.iter().find(|p| p.title == "留白集").unwrap();
        assert_eq!(
            padded.key, "srca:3613: ep1 ",
            "★★★ 带空白的 episode_id 必须**原样**进 key（不 trim）—— \
             与迁移 SQL 的 COALESCE(episode_id,'') 逐字一致。\
             若这里是 \"srca:3613:ep1\"，说明 progress_key 又 trim 了 ⇒ \
             与迁移来的行**裂成两条** ⇒ 续播会在这两行之间跳"
        );
        assert_eq!(
            padded.episode_id.as_deref(), Some(" ep1 "),
            "★ 列本身也不得被改写（迁移只拼 key，不动 episode_id）"
        );

        // ④ 按作品键查最新一集也能查到（item_key 列回填正确）
        let by_item = db.get_progress("srca:3611").unwrap().expect("按作品键应查到");
        assert_eq!(by_item.key, "srca:3611:48884");

        drop(db);
        let _ = std::fs::remove_file(&tmp);
    }

    /// ★★★ 迁移：旧行的 `key` 与 `provider:native_id` **不一致**时不许炸
    ///
    /// ══════════════════════════════════════════════════════════════════
    /// # 为什么这是**真实**场景（不是构造出来的）
    /// ══════════════════════════════════════════════════════════════════
    ///
    /// 老 schema 的主键是 `key`，而老 `upsert_progress` 把调用方传的
    /// `p.key` **原样存进去** —— 它**不校验** `key == provider||':'||native_id`。
    /// 所以库里完全可能有两行：
    ///
    /// ```text
    /// 行 A: key = "srca:3611"   provider=srca native_id=3611 episode_id="ep1"
    /// 行 B: key = "srca-dup:3612" provider=srca native_id=3611 episode_id="ep1"
    ///       ↑ key 不同（主键不冲突，老库收得下）但 (provider,native_id,episode_id) 完全相同
    /// ```
    ///
    /// 迁移按**三列**拼新 key ⇒ 两行都拼出 `srca:3611:ep1`
    /// ⇒ `INSERT INTO progress_new` **主键冲突** ⇒ 事务失败 ⇒ 迁移报错。
    ///
    /// # 后果（为什么必须修，而不是"反正数据脏"）
    ///
    /// ```text
    /// 迁移失败 ⇒ Db::open 返回 Err ⇒ State::new 回退到**内存库**
    /// ⇒ 该次运行磁盘库完全不可用，新写入也不持久化
    /// ⇒ 用户看到"所有记录都没了"，而且**每次启动都重试、每次都失败**
    /// ```
    ///
    /// ⇒ 迁移必须**容错**：撞键时保留 `updated_at` 较新的那条（与
    ///   `repoint_item` 的"取 max/取新"一致），并**如实记录合并了几条**。
    #[test]
    fn progress_migration_tolerates_key_collisions_from_divergent_old_keys() {
        // 两行的 (provider,native_id,episode_id) 完全相同 ⇒ 新 key 必然相撞
        let tmp = old_schema_db(&[
            // key 与 provider:native_id 一致（正常行），updated_at 较旧
            ("srca:3611", "srca", "3611", "旧的那条", Some("ep1"), 10, 100, false, 111),
            // ★ key 与三列**不一致**（老库允许），但三列与上一行相同，updated_at 较新
            ("srca-dup:9999", "srca", "3611", "新的那条", Some("ep1"), 99, 100, false, 999),
        ]);

        // ★ 老库自己收得下这两行（key 不同 ⇒ 主键不冲突）
        {
            let c = Connection::open(&tmp).unwrap();
            let n: i64 = c
                .query_row("SELECT COUNT(*) FROM progress", [], |r| r.get(0))
                .unwrap();
            assert_eq!(n, 2, "★ 仪器自检：老库确实同时存下了这两行");
        }

        // ★★★ 迁移不许失败（失败 ⇒ 回退内存库 ⇒ 用户数据"全没了"）
        let db = Db::open(&tmp).expect(
            "★★★ 迁移撞键不许让 Db::open 失败 —— \
             失败会让 State 回退到内存库，用户看到所有记录消失",
        );

        let all = db.list_all_progress().unwrap();
        assert_eq!(all.len(), 1, "★ 撞键的两行应合并成一行（不是报错、也不是留两行）");
        let merged = &all[0];
        assert_eq!(merged.key, "srca:3611:ep1", "★ 合并后的 key 是三列口径");
        assert_eq!(
            merged.position, 99,
            "★★ 撞键时保留 **updated_at 较新**的那条 —— \
             与 repoint_item「取新/取 max」同一条裁决"
        );
        assert_eq!(merged.title, "新的那条", "★ 保留的是较新的那条整行");

        drop(db);
        let _ = std::fs::remove_file(&tmp);
    }

    /// ★ 迁移幂等：连跑两次 migrate() ⇒ 结果一致、不报错、不重复
    #[test]
    fn progress_migration_is_idempotent() {
        let tmp = old_schema_db(&[(
            "srca:3611",
            "srca",
            "3611",
            "长剧",
            Some("48884"),
            2971,
            9285,
            false,
            111,
        )]);

        let db1 = Db::open(&tmp).unwrap();
        let first = db1.list_all_progress().unwrap();
        drop(db1);

        // 再打开一次（migrate 会再跑一遍）—— 必须幂等
        let db2 = Db::open(&tmp).unwrap();
        let second = db2.list_all_progress().unwrap();
        assert_eq!(first.len(), second.len(), "★ 重复迁移不得增加行数");
        assert_eq!(
            first.iter().map(|p| p.key.clone()).collect::<Vec<_>>(),
            second.iter().map(|p| p.key.clone()).collect::<Vec<_>>(),
            "★ 重复迁移后 key 完全一致"
        );
        assert_eq!(second[0].position, 2971, "★ 重复迁移不得改动数据");
        drop(db2);
        let _ = std::fs::remove_file(&tmp);
    }

    /// ★★ 按集共存（**核心 —— 这就是 Owner 要的**）
    ///
    /// 同一作品写两条不同 episode_id 的进度 ⇒ **两行都在**。
    /// ⚠️ 改前（PK 按作品）⇒ 第二行覆盖第一行 ⇒ 只剩最后一行 ⇒ 本用例**红**。
    #[test]
    fn progress_coexists_per_episode() {
        let db = Db::in_memory().unwrap();

        // 第3集：看到 22 分钟里的 20 分钟
        db.upsert_progress(&Progress {
            key: String::new(),
            provider: "srca".into(),
            native_id: "3611".into(),
            title: "长剧".into(),
            cover: None,
            episode_id: Some("ep3".into()),
            episode_title: Some("第03集".into()),
            position: 1320,
            duration: 1320,
            finished: false,
            updated_at: 1000,
        })
        .unwrap();
        // 第2集：看到结束（会自动切下一集 —— Owner 的场景）
        db.upsert_progress(&Progress {
            key: String::new(),
            provider: "srca".into(),
            native_id: "3611".into(),
            title: "长剧".into(),
            cover: None,
            episode_id: Some("ep2".into()),
            episode_title: Some("第02集".into()),
            position: 1300,
            duration: 1320,
            finished: false,
            updated_at: 2000,
        })
        .unwrap();

        let all = db.list_all_progress().unwrap();
        assert_eq!(
            all.len(),
            2,
            "★★★ 同一作品的两集必须**都留着**（按集主键）—— \
             老口径下第2集会把第3集顶掉，只剩 1 行 ⇒ 本断言红"
        );
        // 第3集的 20 分钟还在
        let ep3 = db.get_progress_exact("srca:3611:ep3").unwrap().expect("第3集行");
        assert_eq!(ep3.position, 1320, "★ 第3集的位置必须原样保留，不被第2集覆盖");
        // 按作品键取到的是**最新**那集（第2集，updated_at 更大）
        let latest = db.get_progress("srca:3611").unwrap().unwrap();
        assert_eq!(latest.episode_id.as_deref(), Some("ep2"), "★ 按作品取最新一集");
    }

    /// ★ episode_id=NULL 行的唯一性（防 SQLite「重复 NULL」陷阱）
    ///
    /// 同一作品写两条 NULL 集的进度 ⇒ **只有一行**。
    /// ⚠️ 若把 episode_id 直接进主键（不留空串哨兵），这里会变成 2 行 ⇒ 红。
    #[test]
    fn progress_null_episode_rows_stay_unique() {
        let db = Db::in_memory().unwrap();
        let mk = |pos: u64, up: i64| Progress {
            key: String::new(),
            provider: "srca".into(),
            native_id: "9999".into(),
            title: "单片".into(),
            cover: None,
            episode_id: None,
            episode_title: None,
            position: pos,
            duration: 5400,
            finished: false,
            updated_at: up,
        };
        db.upsert_progress(&mk(100, 1000)).unwrap();
        db.upsert_progress(&mk(500, 2000)).unwrap();

        let all = db.list_all_progress().unwrap();
        assert_eq!(
            all.len(),
            1,
            "★★ episode_id=NULL 的行必须唯一（空串哨兵）—— 直用 NULL 进主键会 \
             因「NULL≠NULL」失去唯一约束 ⇒ 这里会变成 2 行"
        );
        assert_eq!(all[0].position, 500, "★ 后写覆盖先写（同一集）");
        assert_eq!(all[0].key, "srca:9999:", "★ 空串哨兵键");
    }

    /// ★ 换源迁移在新 key 下仍正确（单集：搬行 + 删旧）
    #[test]
    fn progress_repoint_moves_episode_rows() {
        let db = Db::in_memory().unwrap();
        db.upsert_progress(&prog_ep("360:86969", "老舅", 600, 2777, false, "第01集"))
            .unwrap();
        db.repoint_item("360:86969", "caiji:74774").unwrap();

        assert!(db.get_progress("360:86969").unwrap().is_none(), "★ 旧作品必须清空");
        let p = db.get_progress("caiji:74774").unwrap().expect("新作品应有行");
        assert_eq!(p.provider, "caiji");
        assert_eq!(p.native_id, "74774");
        assert_eq!(p.position, 600);
        assert_eq!(db.list_all_progress().unwrap().len(), 1, "★ 不重复");
    }

    #[test]
    fn upsert_progress_inherits_cover_from_same_item_tables() {
        let db = Db::in_memory().unwrap();

        // 1) Inherit from existing progress of same item_key
        db.upsert_progress(&Progress {
            key: String::new(),
            provider: "p1".into(),
            native_id: "id1".into(),
            title: "剧集A".into(),
            cover: Some("https://img.example/ep1.jpg".into()),
            episode_id: Some("ep1".into()),
            episode_title: Some("第1集".into()),
            position: 100,
            duration: 1000,
            finished: false,
            updated_at: 1000,
        })
        .unwrap();
        db.upsert_progress(&Progress {
            key: String::new(),
            provider: "p1".into(),
            native_id: "id1".into(),
            title: "剧集A".into(),
            cover: None,
            episode_id: Some("ep2".into()),
            episode_title: Some("第2集".into()),
            position: 20,
            duration: 1000,
            finished: false,
            updated_at: 2000,
        })
        .unwrap();
        assert_eq!(
            db.get_progress_exact("p1:id1:ep2").unwrap().unwrap().cover.as_deref(),
            Some("https://img.example/ep1.jpg")
        );

        // 2) Inherit from favorites when no progress has a cover
        db.upsert_favorite(&Favorite {
            key: "p2:id2".into(),
            provider: "p2".into(),
            native_id: "id2".into(),
            title: "电影B".into(),
            cover: Some("https://img.example/fav.jpg".into()),
            group_name: None,
            kind: "movie".into(),
            favorited: true,
            following: false,
            last_episode_count: 1,
            last_episode_title: None,
            unread_count: 0,
            last_checked_at: 0,
            last_update_at: 0,
            note: None,
            created_at: 100,
            updated_at: 100,
            deleted: false,
        })
        .unwrap();
        db.upsert_progress(&Progress {
            key: String::new(),
            provider: "p2".into(),
            native_id: "id2".into(),
            title: "电影B".into(),
            cover: None,
            episode_id: None,
            episode_title: None,
            position: 50,
            duration: 500,
            finished: false,
            updated_at: 1500,
        })
        .unwrap();
        assert_eq!(
            db.get_progress("p2:id2").unwrap().unwrap().cover.as_deref(),
            Some("https://img.example/fav.jpg")
        );

        // 3) Inherit from history when neither progress nor favorites has a cover
        db.add_history(&HistoryEntry {
            key: "p3:id3".into(),
            provider: "p3".into(),
            native_id: "id3".into(),
            title: "电影C".into(),
            cover: Some("https://img.example/hist.jpg".into()),
            episode_title: None,
            position: 10,
            duration: 200,
            watched_at: 1000,
        })
        .unwrap();
        db.upsert_progress(&Progress {
            key: String::new(),
            provider: "p3".into(),
            native_id: "id3".into(),
            title: "电影C".into(),
            cover: None,
            episode_id: None,
            episode_title: None,
            position: 30,
            duration: 200,
            finished: false,
            updated_at: 2000,
        })
        .unwrap();
        assert_eq!(
            db.get_progress("p3:id3").unwrap().unwrap().cover.as_deref(),
            Some("https://img.example/hist.jpg")
        );
    }

    #[test]
    fn add_history_conflict_updates_nonempty_title_and_cover_without_clobbering() {
        let db = Db::in_memory().unwrap();
        db.add_history(&HistoryEntry {
            key: "p:1".into(),
            provider: "p".into(),
            native_id: "1".into(),
            title: String::new(),
            cover: None,
            episode_title: Some("第1集".into()),
            position: 10,
            duration: 100,
            watched_at: 1000,
        })
        .unwrap();
        db.add_history(&HistoryEntry {
            key: "p:1".into(),
            provider: "p".into(),
            native_id: "1".into(),
            title: "补全片名".into(),
            cover: Some("https://img.example/full.jpg".into()),
            episode_title: Some("第1集".into()),
            position: 40,
            duration: 100,
            watched_at: 2000,
        })
        .unwrap();
        let row = db.list_history(10).unwrap().remove(0);
        assert_eq!(row.title, "补全片名");
        assert_eq!(row.cover.as_deref(), Some("https://img.example/full.jpg"));

        // Subsequent empty title / None cover must keep existing metadata
        db.add_history(&HistoryEntry {
            key: "p:1".into(),
            provider: "p".into(),
            native_id: "1".into(),
            title: String::new(),
            cover: None,
            episode_title: Some("第2集".into()),
            position: 50,
            duration: 100,
            watched_at: 3000,
        })
        .unwrap();
        let row2 = db.list_history(10).unwrap().remove(0);
        assert_eq!(row2.title, "补全片名");
        assert_eq!(row2.cover.as_deref(), Some("https://img.example/full.jpg"));
    }

    #[test]
    fn repoint_item_preserves_source_cover_when_target_cover_is_empty() {
        let db = Db::in_memory().unwrap();
        let src_cover = "https://img.example/from.jpg";
        db.upsert_favorite(&Favorite {
            key: "src:1".into(),
            provider: "src".into(),
            native_id: "1".into(),
            title: "作品".into(),
            cover: Some(src_cover.into()),
            group_name: None,
            kind: "series".into(),
            favorited: true,
            following: false,
            last_episode_count: 1,
            last_episode_title: None,
            unread_count: 0,
            last_checked_at: 0,
            last_update_at: 0,
            note: None,
            created_at: 100,
            updated_at: 100,
            deleted: false,
        })
        .unwrap();
        db.upsert_favorite(&Favorite {
            key: "dst:2".into(),
            provider: "dst".into(),
            native_id: "2".into(),
            title: "作品新".into(),
            cover: None,
            group_name: None,
            kind: "series".into(),
            favorited: true,
            following: false,
            last_episode_count: 2,
            last_episode_title: None,
            unread_count: 0,
            last_checked_at: 0,
            last_update_at: 0,
            note: None,
            created_at: 200,
            updated_at: 200,
            deleted: false,
        })
        .unwrap();
        db.upsert_progress(&Progress {
            key: String::new(),
            provider: "src".into(),
            native_id: "1".into(),
            title: "作品".into(),
            cover: Some(src_cover.into()),
            episode_id: Some("ep1".into()),
            episode_title: Some("第1集".into()),
            position: 100,
            duration: 500,
            finished: false,
            updated_at: 1000,
        })
        .unwrap();
        db.upsert_progress(&Progress {
            key: String::new(),
            provider: "dst".into(),
            native_id: "2".into(),
            title: "作品新".into(),
            cover: None,
            episode_id: Some("ep1".into()),
            episode_title: Some("第1集".into()),
            position: 50,
            duration: 500,
            finished: false,
            updated_at: 1100,
        })
        .unwrap();
        db.add_history(&HistoryEntry {
            key: "src:1".into(),
            provider: "src".into(),
            native_id: "1".into(),
            title: "作品".into(),
            cover: Some(src_cover.into()),
            episode_title: Some("第1集".into()),
            position: 100,
            duration: 500,
            watched_at: 1000,
        })
        .unwrap();
        db.add_history(&HistoryEntry {
            key: "dst:2".into(),
            provider: "dst".into(),
            native_id: "2".into(),
            title: "作品新".into(),
            cover: None,
            episode_title: Some("第1集".into()),
            position: 50,
            duration: 500,
            watched_at: 1100,
        })
        .unwrap();

        db.repoint_item("src:1", "dst:2").unwrap();
        assert_eq!(
            db.get_favorite("dst:2").unwrap().unwrap().cover.as_deref(),
            Some(src_cover)
        );
        assert_eq!(
            db.get_progress("dst:2").unwrap().unwrap().cover.as_deref(),
            Some(src_cover)
        );
        assert_eq!(
            db.list_history(10).unwrap()[0].cover.as_deref(),
            Some(src_cover)
        );
    }

    #[test]
    fn patch_progress_metadata_propagates_cover_to_missing_history_and_sibling_progress() {
        let db = Db::in_memory().unwrap();
        let bad = "https://img.example/bad.jpg";
        let good = "https://img.example/good.jpg";

        db.upsert_progress(&Progress {
            key: String::new(),
            provider: "p".into(),
            native_id: "id".into(),
            title: String::new(),
            cover: Some(bad.into()),
            episode_id: Some("ep1".into()),
            episode_title: Some("第1集".into()),
            position: 10,
            duration: 100,
            finished: false,
            updated_at: 100,
        })
        .unwrap();
        db.upsert_progress(&Progress {
            key: String::new(),
            provider: "p".into(),
            native_id: "id".into(),
            title: "剧名".into(),
            cover: Some(bad.into()),
            episode_id: Some("ep2".into()),
            episode_title: Some("第2集".into()),
            position: 20,
            duration: 100,
            finished: false,
            updated_at: 200,
        })
        .unwrap();
        db.add_history(&HistoryEntry {
            key: "p:id".into(),
            provider: "p".into(),
            native_id: "id".into(),
            title: "剧名".into(),
            cover: None,
            episode_title: Some("第1集".into()),
            position: 10,
            duration: 100,
            watched_at: 150,
        })
        .unwrap();

        db.patch_progress_metadata("p", "id", Some("ep1"), "", Some(bad), "剧名", Some(good))
            .unwrap();

        assert_eq!(
            db.get_progress_exact("p:id:ep1").unwrap().unwrap().cover.as_deref(),
            Some(good)
        );
        assert_eq!(
            db.get_progress_exact("p:id:ep2").unwrap().unwrap().cover.as_deref(),
            Some(good)
        );
        assert_eq!(
            db.list_history(10).unwrap()[0].cover.as_deref(),
            Some(good)
        );
    }

    #[test]
    fn sqlite_wal_pragmas_and_drop_checkpoint_truncate() {
        let dir = std::env::temp_dir().join(format!(
            "sourin-store-wal-{}-{}",
            std::process::id(),
            chrono::Utc::now().timestamp_nanos_opt().unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let db_path = dir.join("dsh-media.db");
        {
            let db = Db::open(&db_path).expect("open db");
            let conn = db.conn.lock().unwrap();
            let journal: String = conn
                .query_row("PRAGMA journal_mode", [], |r| r.get(0))
                .unwrap();
            let sync_mode: i64 = conn
                .query_row("PRAGMA synchronous", [], |r| r.get(0))
                .unwrap();
            let busy: i64 = conn
                .query_row("PRAGMA busy_timeout", [], |r| r.get(0))
                .unwrap();
            let autockpt: i64 = conn
                .query_row("PRAGMA wal_autocheckpoint", [], |r| r.get(0))
                .unwrap();
            let size_limit: i64 = conn
                .query_row("PRAGMA journal_size_limit", [], |r| r.get(0))
                .unwrap();
            assert_eq!(journal.to_ascii_lowercase(), "wal");
            assert_eq!(sync_mode, 1, "synchronous=NORMAL 对应 1");
            assert_eq!(busy, 5000);
            assert_eq!(autockpt, 200);
            assert_eq!(size_limit, 1048576);
            drop(conn);

            db.add_history(&HistoryEntry {
                key: "p:wal".into(),
                provider: "p".into(),
                native_id: "wal".into(),
                title: "WAL测试".into(),
                cover: None,
                episode_title: None,
                position: 30,
                duration: 120,
                watched_at: 1000,
            })
            .unwrap();
        }
        // Db Drop 执行了 PRAGMA wal_checkpoint(TRUNCATE)，WAL 文件应为 0 字节或已回收
        let wal_path = dir.join("dsh-media.db-wal");
        if wal_path.exists() {
            assert_eq!(std::fs::metadata(&wal_path).unwrap().len(), 0);
        }
        let reopened = Db::open(&db_path).expect("reopen");
        assert_eq!(reopened.list_history(10).unwrap().len(), 1);
        drop(reopened);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn continue_watching_window_function_picks_latest_episode_and_hides_finished_latest() {
        let db = Db::in_memory().unwrap();
        for (ep, pos, ts) in [("ep1", 30, 3000), ("ep2", 45, 4000), ("ep3", 60, 5000)] {
            db.upsert_progress(&Progress {
                key: String::new(),
                provider: "p".into(),
                native_id: "multi-ep".into(),
                title: "多集剧".into(),
                cover: None,
                episode_id: Some(ep.into()),
                episode_title: Some(ep.into()),
                position: pos,
                duration: 100,
                finished: false,
                updated_at: ts,
            })
            .unwrap();
        }
        // 同作品最新一集已看完时，不应回退显示旧的未看完剧集
        db.upsert_progress(&Progress {
            key: String::new(),
            provider: "p".into(),
            native_id: "finished-latest".into(),
            title: "已看完剧".into(),
            cover: None,
            episode_id: Some("ep1".into()),
            episode_title: None,
            position: 40,
            duration: 100,
            finished: false,
            updated_at: 1000,
        })
        .unwrap();
        db.upsert_progress(&Progress {
            key: String::new(),
            provider: "p".into(),
            native_id: "finished-latest".into(),
            title: "已看完剧".into(),
            cover: None,
            episode_id: Some("ep2".into()),
            episode_title: None,
            position: 100,
            duration: 100,
            finished: true,
            updated_at: 2000,
        })
        .unwrap();

        let cards = db.continue_watching(10).unwrap();
        assert_eq!(cards.len(), 1, "多集不同时间戳应仅保留最新 1 张卡片");
        assert_eq!(cards[0].episode_id.as_deref(), Some("ep3"));
        assert_eq!(db.continue_watching_count().unwrap(), 1);
    }

    #[test]
    fn import_backup_watch_data_single_tx_respects_lww_and_local_fields() {
        let db = Db::in_memory().unwrap();
        db.upsert_favorite(&Favorite {
            key: "p:1".into(),
            provider: "p".into(),
            native_id: "1".into(),
            title: "旧标题".into(),
            cover: None,
            group_name: Some("本机分组".into()),
            kind: "series".into(),
            favorited: true,
            following: false,
            last_episode_count: 1,
            last_episode_title: None,
            unread_count: 0,
            last_checked_at: 0,
            last_update_at: 0,
            note: Some("本机备注".into()),
            created_at: 10,
            updated_at: 100,
            deleted: false,
        })
        .unwrap();
        db.upsert_progress(&Progress {
            key: String::new(),
            provider: "p".into(),
            native_id: "1".into(),
            title: "新本地进度".into(),
            cover: None,
            episode_id: Some("ep1".into()),
            episode_title: None,
            position: 80,
            duration: 100,
            finished: false,
            updated_at: 200,
        })
        .unwrap();

        let stats = db
            .import_backup_watch_data(
                &[
                    // 更旧：跳过
                    Favorite {
                        key: "p:1".into(),
                        provider: "p".into(),
                        native_id: "1".into(),
                        title: "倒退标题".into(),
                        cover: None,
                        group_name: None,
                        kind: "series".into(),
                        favorited: true,
                        following: false,
                        last_episode_count: 1,
                        last_episode_title: None,
                        unread_count: 0,
                        last_checked_at: 0,
                        last_update_at: 0,
                        note: None,
                        created_at: 10,
                        updated_at: 50,
                        deleted: false,
                    },
                    // 更新且 group_name/note 为 None：保留本机分组与备注
                    Favorite {
                        key: "p:1".into(),
                        provider: "p".into(),
                        native_id: "1".into(),
                        title: "远端新标题".into(),
                        cover: None,
                        group_name: None,
                        kind: "series".into(),
                        favorited: true,
                        following: true,
                        last_episode_count: 2,
                        last_episode_title: None,
                        unread_count: 1,
                        last_checked_at: 0,
                        last_update_at: 0,
                        note: None,
                        created_at: 10,
                        updated_at: 150,
                        deleted: false,
                    },
                ],
                &[Favorite {
                    key: "p:2".into(),
                    provider: "p".into(),
                    native_id: "2".into(),
                    title: "新追更".into(),
                    cover: None,
                    group_name: None,
                    kind: "series".into(),
                    favorited: false,
                    following: true,
                    last_episode_count: 1,
                    last_episode_title: None,
                    unread_count: 0,
                    last_checked_at: 0,
                    last_update_at: 0,
                    note: None,
                    created_at: 10,
                    updated_at: 100,
                    deleted: false,
                }],
                &[
                    // 老格式两段 key + 旧时间戳：不得倒退
                    Progress {
                        key: "p:1".into(),
                        provider: "p".into(),
                        native_id: "1".into(),
                        title: "旧备份".into(),
                        cover: None,
                        episode_id: Some("ep1".into()),
                        episode_title: None,
                        position: 10,
                        duration: 100,
                        finished: false,
                        updated_at: 100,
                    },
                    // 新集：应写入
                    Progress {
                        key: "p:1".into(),
                        provider: "p".into(),
                        native_id: "1".into(),
                        title: "第2集".into(),
                        cover: None,
                        episode_id: Some("ep2".into()),
                        episode_title: None,
                        position: 35,
                        duration: 100,
                        finished: false,
                        updated_at: 300,
                    },
                ],
                &[HistoryEntry {
                    key: "p:1".into(),
                    provider: "p".into(),
                    native_id: "1".into(),
                    title: "历史1".into(),
                    cover: None,
                    episode_title: None,
                    position: 35,
                    duration: 100,
                    watched_at: 300,
                }],
                &[SkipMarker {
                    key: "p:1".into(),
                    provider: "p".into(),
                    native_id: "1".into(),
                    title: "跳过1".into(),
                    intro_start: Some(0),
                    intro_end: Some(90),
                    outro_start: None,
                    outro_end: None,
                    auto_skip: Some(true),
                    updated_at: 300,
                    midrolls: vec![],
                }],
            )
            .expect("batch import");

        assert_eq!(stats.favorites_added, 0);
        assert_eq!(stats.favorites_updated, 1);
        assert_eq!(stats.following_added, 1);
        assert_eq!(stats.progress_updated, 1);
        assert_eq!(stats.history_added, 1);
        assert_eq!(stats.skip_updated, 1);

        let fav = db.get_favorite("p:1").unwrap().unwrap();
        assert_eq!(fav.title, "远端新标题");
        assert_eq!(fav.group_name.as_deref(), Some("本机分组"));
        assert_eq!(fav.note.as_deref(), Some("本机备注"));
        assert_eq!(db.get_progress_exact("p:1:ep1").unwrap().unwrap().position, 80);
        assert_eq!(db.get_progress_exact("p:1:ep2").unwrap().unwrap().position, 35);
    }
}

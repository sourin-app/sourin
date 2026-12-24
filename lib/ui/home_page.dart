// ═══════════════════════════════════════════════════════════════════════
//  发现页 —— 对齐原版 HomeView.vue（713 行）
// ═══════════════════════════════════════════════════════════════════════
//
// 页面完全数据驱动：拿到什么 Provider 就渲染什么区块，
// **接入新视频站不需要改这个文件**。
//
// # ★★ 三条从原版继承的加载策略（都是实测得出的，别"优化"掉）
//
// ## ① 每次进首页都刷新源列表（不是只在为空时）
//
// 原版注释记录的真 bug：
// > 原写法是 `if (!providerList.length) await loadProviders()`
// > —— 只在"列表为空"时才拉。而**装完插件后列表并不为空**（只是旧数据），
// > 于是永远不会更新。更糟的是在 Android 上装第一个插件时：
// > 装之前列表里只有被停用的 demo，装完回来因为长度非 0，
// > **依然不重新拉** → 首页还是空的。用户必须重启应用。
// >
// > 为什么现在可以无条件拉：`list_providers` 是**纯本地**调用，
// > 不联网、不新建 JS runtime，实测 <10ms。
//
// ## ② 分区骨架没变就不换引用
//
// 原版注释：
// > Vue 的列表渲染按引用比对。`content.home()` 每次都返回新数组，
// > 于是 240 张卡片全部重建 DOM（实测 2158 个节点）。
// > 实测对比：切到搜索页 1ms / 切回首页 **360ms**。
//
// Flutter 侧对应的是：**不要在数据没变时 setState** ——
// 那会让整个 `ListView` 重建。这里用「指纹比对」实现同样的语义。
//
// ## ③ 区块内容按需刷新 + 只拉当前源
//
// 原版注释：
// > 原先无条件重拉全部区块 —— 实测后果：切走再切回首页要 **4.2 秒**
// > （13 个区块 × 每个一次插件调用，某电视台的栏目列表单次就 ~690ms）。
// > 再加一条：**只拉当前显示的源** —— 4 源 × 8 区块 ≈ 30 次请求
// > 降到 **8 次**。
//
// 现在的策略：
// ```text
// 已有数据 → 保留，不重拉（内容不会秒变）
// 无数据   → 拉
// force    → 全拉（用户手动刷新）
// ```

import 'settings/source_discovery_page.dart';

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kDebugMode, visibleForTesting;
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart';

import 'widgets/miuix_controls.dart' as ui;

import '../core/device.dart';
import '../core/disk_cache.dart';
import '../core/ffi.dart' show HealthLease, SourinCore, userErrorText;
import '../core/home_failure_retry.dart';
import '../core/home_click_action.dart';
import '../core/home_mode.dart';
import '../core/home_recommendation_rotator.dart';
import '../core/media_badge_formatter.dart';
import '../core/provider_display.dart';
import '../core/json_utils.dart' show jmapOrNull, jmap, jlist;
import '../core/snapshot_cover_codec.dart';
import '../core/sourin_api.dart';
import '../core/source_health.dart';
import '../core/source_origin_display.dart';
import '../core/ui_prefs.dart';
import 'live_availability.dart';
import 'browse_page.dart';
import 'open_detail.dart';
import '../shell.dart' show AppTab;
import 'scroll_to_top.dart';
import 'settings_page.dart';
import 'tokens.dart';
import 'tv/tv_empty_source_guide.dart';
import 'tv/tv_focus_surface.dart';
import 'widgets/app_menu.dart';
import 'widgets/home_cinema_view.dart';
import 'widgets/fade_in_sliver.dart';
import 'widgets/poster_card.dart';
import 'widgets/press_feedback.dart';
import 'widgets/my_shelf.dart';
import 'widgets/app_inline_spinner.dart';
import 'widgets/app_loading.dart';
import 'widgets/source_bar.dart';
import 'widgets/sourin_scroll_behavior.dart';
import 'webhome/webhome_page.dart';
import 'webhome/webhome_store.dart';
import '../design/icons/app_icons.dart';

/// 首页直播条只展示这几个常用频道，完整列表在「直播」页
///
/// ⚠️ 与原版 `HomeView.vue` L31 的 `LIVE_PREVIEW` **完全一致** ——
///    顺序、id、显示名都不要改（id 是 srcl 源的频道标识）。
const kLivePreview = <({String id, String name})>[
  (id: 'srcl1', name: 'SRCL-1'),
  (id: 'srcl2', name: 'SRCL-2'),
  (id: 'srcl5', name: 'SRCL-5'),
  (id: 'srcl6', name: 'SRCL-6'),
  (id: 'srcl8', name: 'SRCL-8'),
  (id: 'srcl13', name: 'SRCL-13'),
  (id: 'srcljilu', name: 'SRCL-9'),
  (id: 'srclchild', name: 'SRCL-14'),
];

/// 这个源能不能给**首页**提供内容（首页分区）
///
/// # 判据是**能力位**，不是源 id 白名单
///
/// ```text
/// providesHomeContent(p)  <=>  p.capabilities.vod
/// ```
/// ★ 绝不写成 `p.id != 'iptv' && p.id != 'tvbox-live'` 这种**枚举** ——
///   新装一个纯直播源就又漏了。本项目已有教训：
///   **生成闸必须是谓词，不是枚举**。
///
/// # 为什么 `vod == false` 就等于「首页没内容」
///
/// 首页的分区来自 `getHome()`，而 `home_all()`
/// （`rust/sourin_core/src/registry.rs:406-435`）只把 `home()` **返回非空**
/// 的源放进聚合（`:428 if let Ok(sections) = p.home().await { if !sections.is_empty() {`）。
/// 而 `MediaProvider::home()` 的默认实现就是 `Ok(vec![])`
/// （`rust/sourin_core/src/provider.rs:230-232`）——
/// 纯直播源**没有覆写它**（实测全仓只有 `srcl.js:386` / `srca.js:361` /
/// `demo.js:81` 覆写了 `home()`；`iptv.js` / `tvbox-live.js` 里
/// `home` 零命中）。
/// ```text
/// iptv.js:642-647        vod: false, live: true   ← 纯直播
/// tvbox-live.js:44-49    vod: false, live: true   ← 纯直播
/// srcl.js:371            vod: true,  live: true   ← ★ 不是纯直播，必须留下
/// ```
/// ⇒ 选中纯直播源时首页必然只剩空态 —— 而源**明明是启用的**，
///   用户看到「还没有可用的内容源 / 在设置里启用或导入一个内容源」
///   完全摸不着头脑。这就是 Owner 报的那个问题。
///
/// # ★ 字段名核对（不做这一步就会写出一个**永远为假**的闸）
///
/// ```text
/// Dart   lib/core/models.dart:298   vod: j['vod'] as bool? ?? false
/// Rust   rust/sourin_core/src/model.rs:559-561
///        #[derive(Debug, Clone, Default, Serialize, Deserialize)]
///        pub struct Capabilities { pub vod: bool, pub live: bool, ... }
///        ↑ ★ 结构体上**没有** #[serde(rename_all = ...)] ⇒ 原样发 "vod"
/// ```
/// ⇒ 两边**逐字一致**。
/// ⚠️ `models.dart:128-156` 记着一个真 bug：旧 Dart 字段
///    `rank` / `category` / `platform_history` / `login` 后端**从不下发**
///    ⇒ 永远 false（JSON 缺键被 `?? false` 兜住，不抛异常、测试全绿）。
///    所以用能力位之前**必须**像上面这样把两边字段名对一遍。
///
/// # 实测读数（真实 28 个源：`.probe/t352-vod/out/01_providers.json`）
///
/// ```text
/// vod == true    26 个  ← 保留（srca / srcv / srcl / 154 / demo /
///                          各 api-* 与 *zyapi 聚合站 …）
/// vod == false    2 个  ← 只有这两个被排除（iptv / tvbox-live）
/// ```
/// ★ 即：这个过滤在真实数据上**只减 2 个**，不会误伤点播源。
bool providesHomeContent(ProviderManifest p) =>
    !p.isStandaloneDanmaku && (p.capabilities.vod || isCatalogOnlyProvider(p));

/// 从「已启用的源」里挑出**首页可用的**那些（顺序原样保留）
///
/// ⚠️ 顺序**绝不能重排** —— 那是用户在设置页拖出来的顺序
///    （`provider-order.json`）。这里只做**减法**。
List<ProviderManifest> homeSourceList(List<ProviderManifest> all) {
  final filtered = all
      .where(
        (p) =>
            p.enabled &&
            p.working &&
            !p.hidden &&
            !isDemoProvider(p.id) &&
            p.id != kTvboxAggregateId &&
            p.kind != 'declarative' &&
            providesHomeContent(p),
      )
      .toList();
  // 仅视频信息/目录来源插件（catalogOnly）默认置顶，保持用户排序中的相对顺序。
  final catalogSources =
      filtered.where(isCatalogOnlyProvider).toList(growable: false);
  if (catalogSources.isNotEmpty) {
    final others = filtered
        .where((p) => !isCatalogOnlyProvider(p))
        .toList(growable: false);
    return <ProviderManifest>[...catalogSources, ...others];
  }
  return filtered;
}

/// 空态该说哪句话 —— **分情况**（2026-10-15 修正）
///
/// 返回 `(标题, 说明, 是不是"真的没启用源")`。
///
/// # 为什么不能只有一句「还没有可用的内容源」
///
/// 那句话只在**一个**情形下是真的：用户确实一个能上首页的源都没启用。
/// 其余情形说它都是**误导** —— 本文件早先的注释自己就承认过这一点
///（`loadAll` 里「空态那句文案…是误导的…本轮不改」那段），现在补上。
///
/// ```text
/// ① enabled 为空          → 真的没启用源     → 「还没有可用的内容源」
/// ② 有源但当前源取不到    → 该源这次没给内容 → 「『源名』暂时没有内容」
/// ③ 有源但 id 对不上      → 解析异常，同 ① 的兜底（不猜源名）
/// ```
///
/// ⚠️ 判据是 `enabled.isEmpty` 而**不是** `current.isEmpty`：
///    后者在「只启用了纯直播源」时也为空，那种情况说「去设置里启用」
///    同样对不上（用户启用了，只是首页用不了）。
///
/// ⚠️ 情形 ② **不**断言「需要登录」：登录态是宿主**猜**的
///   （`login_required` 只挡取流、不挡浏览），猜错就把用户引到登录页白跑一趟。
///    只说「暂时没有内容」这个**确定的事实**。
(String, String, bool) emptyStateText({
  required List<ProviderManifest> enabled,
  required String current,
}) {
  final name = enabled
      .where((p) => p.id == current)
      .map((p) => p.name)
      .firstOrNull;

  if (enabled.isEmpty || name == null) {
    return ('还没有可用的内容源', '在设置里启用或导入一个内容源即可开始', true);
  }
  return ('「$name」暂时没有内容', '可以点击刷新重试，或换一个源看看', false);
}

// ═══════════════════════════════════════════════════════════════════════
//  ★★★ task-11：首页列表的**进程级内存缓存**（切源不重拉 = stale-while-revalidate）
// ═══════════════════════════════════════════════════════════════════════
//
// Owner 原话（逐字）：
// > 这些封面啊,什么的信息能不能也做一下缓存?不然太耗费流量和使用感觉,
// > 每次都重载
// > 我在首页每次切换源的时候都要重载,我想如果有缓存就好了
//
// # ★ 先把「封面」与「列表」分开 —— 这两个的现状**完全不同**
//
// ```text
// 封面 → ★ 本来就有缓存，而且是**字节级**的：
//          · Flutter 侧 ImageCache（同一个 URL 不会解码两次）
//          · 核心侧 URL→token 复用（同一 URL 复用同一 token，浏览器缓存才生效）
//          ⇒ 这一半用户的直觉（"不是有缓存吗"）是对的：再给封面加一层
//            （precache / 调大 maximumSizeBytes）**买不到任何东西** ——
//            字节本来就在，问题不在字节。
// 列表 → ✗ **零缓存**：切一次源 = 1 次 get_home + 每个区块 1 次 get_list
//          ⇒ 骨架/占位停留数秒 = 用户说的"重载"
// ```
// ⇒ 所以本任务做的是**列表数据**缓存，不是图片缓存。
//
// # 真机读数（隔离数据目录 + 真核心 + 真网络，task-6 探针产物）
//
// ```text
// 源: srcl（已启用 3 个；首页可用 1 个 —— 纯直播源被 homeSourceList 排除）
// 实测 getHome 耗时: 1597ms / 803ms（同一台机器两次读数）
// 待加载区块 9 个（当前源=srcl）        ← 9 次 get_list
// 渲染完成: 分区=9 卡片=160
// ```
// ⇒ 冷切一次源 ≈ 1 次 get_home（0.8~1.6s）+ 9 次 get_list（网络往返）。
//   切走再切回来**每次都重来**，这就是"太耗费流量 + 每次都重载"的成因。
//
// # 设计（三条，先定判据再写代码）
//
// ```text
// ① 键 = provider id（首页没有 tab 这一层 —— 「我的」那三个 tab 走 MyShelf
//    自己的刷新路径，与本缓存无关，别混为一谈）
// ② 命中 ⇒ 数据**进这次 setState**，第一帧就有卡片（不经过骨架屏），
//    紧接着后台 loadAll(force: true) 去对新的 ⇒ 先看旧的、新的自己追上来
// ③ 上限 = LRU 12 个源 + TTL 10 分钟 + 骨架指纹不符即作废
// ```
//
// # ★ 为什么不放在 HomePageState 的字段里
//
// 放字段里 = "本页实例"的缓存，而"切走再回来"有可能换实例
// （本项目踩过：内容区曾用换 key 触发重挂载 ⇒ 整个 State 重建）。
// 放**文件级 final** ⇒ 进程活多久它活多久。
// ⚠️ 代价是必须自己管上限 —— 所以 LRU + TTL 是**硬约束**，不是优化项。

/// 首页列表缓存的**条目上限**（LRU 淘汰用；硬约束，见上面 ③）
///
/// ```text
/// 一个条目 ≈ 该源的 _groups（分区骨架，很小）
///          + 各区块 items 的**引用**（列表对象共享，不做深拷贝）
/// 实测 srcl 源 9 个区块 / 160 张卡 ⇒ 一个条目 ≈ 160 个引用
/// 12 个条目 ≈ 2000 个引用 ⇒ 与"一屏 160 张卡"同一个量级，不会失控
/// ```
/// ★ 定成 12 而不是"无限"：用户可能装几十个源，来回切不能让内存线性涨。
const int kHomeCacheMaxEntries = 12;

/// 快照的**存活时长**：null = **永不失效**（默认，Owner 2026-10-15 明确要求）
///
/// # Owner 原话
/// ```text
/// > 不限制时间,可以启动后异步刷新替换,切换源检测时间对比 然后再替换
/// ```
/// ⇒ 缓存**不因为"存了多久"而作废**。旧数据照样先画出来，
///   紧接着由后台刷新替换成新的（stale-while-revalidate 的 revalidate 那一半）。
///
/// # 为什么还留着这个参数（而不是直接删掉）
/// ```text
/// ① 它是**机制**不是策略：`take()` 里那段判断仍然被测着
///    （t11_cache_unit_test 显式传一个 ttl 来验它真的会作废）
/// ② 以后若有别的调用方需要"只认 5 分钟内的"，注入即可，不必重写
/// ```
/// ★ 默认 null（不限）—— 生产走的**就是**这一条，与 Owner 的要求一致。
///
/// ⚠️ 别把它和 [kHomeCacheFreshFor] 混为一谈：
/// ```text
/// freshFor(30s) → 命中之后**要不要去后台对新的**（revalidate 的节流）
/// ttl(null)     → 命中**之前**这份快照还算不算数（本参数，默认永不作废）
/// ```
const Duration? kHomeCacheTtl = null;

/// 「新鲜窗口」：快照存下来不到这么久 ⇒ **连后台刷新都不用发**
///
/// ★ 为什么需要（不加它，用户点一下底栏就会立刻重发一轮请求）
/// ```text
/// 回首页 → shell 的 _switchTo(home) → loadAll(force: false)
///   ⇒ 那一步的语义是「内容可能变了，去对一下」
///   ⇒ 但用户刚在 2 秒前看过这个源、缓存就是那一刻存的
///     ⇒ 立刻重新发一轮 get_list = 纯浪费（也正是用户抱怨的"每次都重拉"）
/// ```
/// # 与 TTL 的区别（两个阈值，管的不是同一件事）
/// ```text
/// freshFor(30s) → 命中之后**要不要去后台对新的**（revalidate 的节流）
/// ttl(10min)    → 命中**之前**这份快照还算不算数（stale 的上限）
/// ```
/// ⚠️ 有意的代价：这 30 秒内**不会**发现源那边新上的内容。
///    用户手动下拉刷新永远是 `force: true` ⇒ **不受本窗口影响**。
const Duration kHomeCacheFreshFor = Duration(seconds: 30);
const Duration kHomeSoftRefreshCatalog = Duration(minutes: 30);
const Duration kHomeSoftRefreshNormal = Duration(minutes: 15);
const int kHomeBackgroundRefreshConcurrency = 2;

/// 自动降级候选评分排序：有效分类数最多 -> 首屏/缓存条目总数最多 -> 最近可用性最佳与延迟最低。
List<ProviderManifest> rankHomeFallbackSources(
  List<ProviderManifest> candidates, {
  required Map<String, ({int sectionCount, int itemCount})> metrics,
  Set<String> excludedIds = const <String>{},
}) {
  final filtered = candidates
      .where(
        (p) =>
            !excludedIds.contains(p.id) &&
            !isDemoProvider(p.id) &&
            !isCatalogOnlyProvider(p),
      )
      .toList();
  filtered.sort((a, b) {
    final ma = metrics[a.id];
    final mb = metrics[b.id];
    final secCmp = (mb?.sectionCount ?? 0).compareTo(ma?.sectionCount ?? 0);
    if (secCmp != 0) return secCmp;
    final itemCmp = (mb?.itemCount ?? 0).compareTo(ma?.itemCount ?? 0);
    if (itemCmp != 0) return itemCmp;
    final avA = SourceAvailabilityStore.of(a.id);
    final avB = SourceAvailabilityStore.of(b.id);
    final rankA = SourceAvailabilityStore.availabilityPriorityOf(a.id);
    final rankB = SourceAvailabilityStore.availabilityPriorityOf(b.id);
    final rankCmp = rankA.compareTo(rankB);
    if (rankCmp != 0) return rankCmp;
    final latA = avA?.latencyMs ?? 1 << 30;
    final latB = avB?.latencyMs ?? 1 << 30;
    return latA.compareTo(latB);
  });
  return filtered;
}

/// 一个源的首页列表快照（分区骨架 + 各区块 items）
///
/// ⚠️ `groups` / `items` 里存的是**引用**，靠的是"只整体替换、从不原地改"
///    （`loadAll` 里 `if (changed) { _groups = next; }`）、
///    存下来的不会被后续刷新改脏 —— 所以不需要深拷贝。
class HomeSnapshot {
  HomeSnapshot({
    required this.fingerprint,
    required this.groups,
    required Map<String, List<MediaItem>> items,
    required this.at,
    String? cacheDate,
  })  : items = Map<String, List<MediaItem>>.unmodifiable(items),
        explicitCacheDate = normalizeHomeDateKey(cacheDate) != null,
        cacheDate = normalizeHomeDateKey(cacheDate) ?? formatHomeDateKey(at);

  /// 分区骨架指纹（就是 `_fingerprint`）—— 骨架变了，这份快照就不作数了
  final String fingerprint;

  /// 该源的分区列表（只含**这个源**的 ProviderGroup）
  final List<ProviderGroup> groups;

  /// `provider::sectionId` → items（含"已知为空"的键，见 `_switchSource` 的说明）
  final Map<String, List<MediaItem>> items;

  /// 存入时刻（TTL 判据）
  final DateTime at;

  /// 写入时对应的自然日（`YYYY-MM-DD`，用于跨自然日触发后台强制刷新）
  final String cacheDate;

  /// 标记 `cacheDate` 是否由构造/磁盘显式提供（兼容未传入自定义 `cacheDate` 的旧快照）
  final bool explicitCacheDate;

  /// 判断本快照相对 [now] 是否已跨自然日。
  bool isCrossDay(DateTime now) => isHomeCacheCrossDay(
        cacheDate: cacheDate,
        cachedAt: at,
        now: now,
      );

  /// 卡片总数（探针读数用：证明"秒开的第一帧"里真的有内容）
  int get cardCount {
    var n = 0;
    for (final l in items.values) {
      n += l.length;
    }
    return n;
  }

  /// 序列化 —— **给磁盘缓存用**（见 core/disk_cache.dart）
  ///
  /// # 为什么要带 fingerprint 和 at
  /// ```text
  /// fingerprint → 读回来时判"骨架还是不是同一个"（源被启停过就不作数）
  /// at          → Owner 要的"检测时间对比"：够新就不发请求，旧了才异步替换
  /// ```
  Map<String, dynamic> toJson() => <String, dynamic>{
    'fingerprint': fingerprint,
    'at': at.millisecondsSinceEpoch,
    'cacheDate': cacheDate,
    'groups': [for (final g in groups) g.toJson()],
    // ⚠️ items 的键是 'provider::sectionId' —— 原样存（它就是 _sectionItems 的键）
    'items': <String, dynamic>{
      for (final e in items.entries)
        e.key: [for (final it in e.value) it.toJson()],
    },
  };

  /// 反序列化 —— 与 [toJson] 逐键对称
  ///
  /// ★ 复用**现成的** ProviderGroup.fromJson / MediaItem.fromJson ——
  ///   不另写一套映射（那样必然与线上报文漂移，见 models.dart 里
  ///   note/subtitle 那个静默 bug）。
  static HomeSnapshot? fromJson(Map<String, dynamic> j) {
    try {
      final fp = j['fingerprint'] as String?;
      final atMs = (j['at'] as num?)?.toInt();
      if (fp == null || atMs == null) return null;
      final rawGroups = <ProviderGroup>[
        for (final g in (j['groups'] as List? ?? const []))
          ProviderGroup.fromJson(jmapOrNull(g) ?? const {}),
      ];
      final removedSectionKeys = <String>{};
      for (final g in rawGroups) {
        for (final s in g.sections) {
          if (isUpcomingHomeSection(s)) {
            removedSectionKeys.add('${g.provider}::${s.id}');
          }
        }
      }
      final groups = filterUpcomingHomeGroups(rawGroups);
      final items = <String, List<MediaItem>>{};
      final rawItems = j['items'];
      if (rawItems is Map) {
        for (final e in rawItems.entries) {
          final key = e.key.toString();
          if (removedSectionKeys.contains(key)) continue;
          final sep = key.indexOf('::');
          final sectionPart = sep >= 0 ? key.substring(sep + 2) : key;
          final lowerSec = sectionPart.toLowerCase();
          if (lowerSec.contains('movie_soon') ||
              lowerSec.contains('coming_soon') ||
              sectionPart.contains('即将上映') ||
              sectionPart.contains('未上映')) {
            continue;
          }
          final list = e.value;
          if (list is! List) continue;
          items[key] = <MediaItem>[
            for (final it in list)
              MediaItem.fromJson(jmapOrNull(it) ?? const {}),
          ];
        }
      }
      return HomeSnapshot(
        fingerprint: fp,
        groups: groups,
        items: items,
        at: DateTime.fromMillisecondsSinceEpoch(atMs),
        cacheDate: j['cacheDate'] as String?,
      );
    } catch (_) {
      // 坏数据 ⇒ 当作没有缓存（调用方走冷加载）
      return null;
    }
  }
}

/// 首页列表的**进程级**缓存（LRU + TTL）
///
/// # 为什么不能只用一个 Map + "看着差不多就清"
///
/// ```text
/// 只清"太大"的表  → 用户装 30 个源来回切 ⇒ 30 份列表常驻（线性涨，无上限）✗
/// LRU（本实现）    → 最近用过的 12 个留下，最久的**真的被删掉**        ✓
/// ```
/// ★ "真的被删掉"是硬约束（任务书第 4 条）：
///   `_entries.remove(oldest)` 之后没有别处再持有它 ⇒ 真的可回收。
///   （只"标记不命中"却留着对象 = 内存照涨，等于没做上限。）
class HomeListCache {
  HomeListCache({
    this.maxEntries = kHomeCacheMaxEntries,
    this.ttl = kHomeCacheTtl,
  });

  final int maxEntries;

  /// null = 永不失效（默认）—— 见 [kHomeCacheTtl] 的说明
  final Duration? ttl;

  /// ★ 用 `Map` 的**插入序**当 LRU 序：命中时先 remove 再写回 = 挪到末尾。
  ///   不引第三方 LRU 实现（本仓不许加依赖）。
  final Map<String, HomeSnapshot> _entries = <String, HomeSnapshot>{};
  // Revision metadata lives only while an asynchronous preload is in flight.
  final Map<String, int> _lastPut = <String, int>{};
  int _activePreloads = 0;
  int _revision = 0;
  int _clearGeneration = 0;

  /// ★★ 探针开关：置 false 后本缓存**完全不起作用**（take 恒 null、put 空操作）
  ///
  /// # 为什么必须留这个开关（第一版探针缺了它，得出了一个**站不住的结论**）
  /// ```text
  /// 我原本用一个"阳性对照"来证明判据有效：把缓存 clear() 掉再切回 A，
  /// 期望"第一帧没有卡片"。实测**有 4 张卡片、0 次请求** ⇒ 对照失败。
  /// 原因不在缓存，而在页面**本来就保留着** `_sectionItems`
  ///   （它从不被清空，`build()` 又按 `_currentSource` 过滤）
  ///   ⇒ 切回已看过的源，**改之前也是秒出**。
  /// ⇒ 要量"我的改动到底带来了什么"，必须能真的**退回改之前的行为**，
  ///   而 clear() 做不到这件事（clear 只清缓存，清不掉 `_sectionItems`）。
  /// ```
  bool enabled = true;

  // ── 探针读数（判据必须与判据对象**同源**：要测"命中没有"，就记命中本身）──
  //
  // ★★ 为什么**不**用 `if (kDebugMode)` 门控（第一版就是这么写的，真机读数全 0）
  // ```text
  // 真机探针是 `flutter build windows --release` 构建的 ⇒ kDebugMode=false
  //   ⇒ 计数器一次都不自增 ⇒ hits=0 misses=0 puts=0（而缓存其实工作得好好的）
  //   ⇒ 那几条"仪器同源"的断言全部假红，看起来像缓存没生效。
  // ```
  // 代价：4 个 int 自增。与"切源要不要重发 9 次 get_list"相比可以忽略 ——
  // 而这几个数**是**证明本任务生效的唯一同源证据（见 t11 探针产物）。
  int hits = 0;
  int misses = 0;
  int puts = 0;
  int evictions = 0;

  /// 当前驻留条目数（探针用它证明"上限真的生效"）
  int get length => _entries.length;

  /// 取快照：**未过期** 且 **指纹一致** 才算命中（命中会做 LRU 提升）
  ///
  /// ⚠️ 不命中时**顺手删掉**这一条（过期/作废的数据不占名额、不占内存）。
  ///
  /// # ★★★ `fingerprint` 传空串 = "我还不知道骨架，先给我这份"（2026-10-15）
  ///
  /// # 为什么必须留这个口子（实机抓到的真缺陷）
  ///
  /// ```text
  /// 冷启动时序（探针 .probe/ops/cachedemo 实测）：
  ///   shell 预热读盘 → homeListCache 里已有快照 ✓
  ///   home.initState → loadAll() → take(current, fingerprint: _fingerprint)
  ///     ⚠️ 此刻 _fingerprint 还是初始值 **空串**！
  ///        （它要等 getHome() 返回后才被填上）
  ///   ⇒ 快照指纹("srca:...|...") ≠ 空串 ⇒ **判不命中**
  ///   ⇒ ★ 更糟：take() 顺手把那条**删掉了** ⇒ 等真指纹到手也找不回来
  /// ⇒ 表现：预热日志写着"N 个源"（读盘确实成功），
  ///   但一条 [HOME] 缓存命中 都没有 ⇒ 重启后**照样冷加载**。
  /// ```
  /// ⇒ 空串是"未知"，不是"不符"。未知时**先信这份缓存**：
  ///   反正紧接着的 `loadAll` 会拿到全量骨架，指纹随后就被填真；
  ///   而内容马上会被后台刷新替换（Owner 要的 stale-while-revalidate）。
  ///
  /// ⚠️ 指纹**非空**时判据逐字不变（用户启停过源 ⇒ 旧快照仍然作废）。
  HomeSnapshot? take(
    String provider, {
    required String fingerprint,
    required DateTime now,
  }) {
    if (!enabled) {
      misses++;
      return null;
    }
    final s = _entries.remove(provider);
    if (s == null) {
      misses++;
      return null;
    }
    // ★ ttl == null ⇒ 只比指纹，不因"存了多久"作废（Owner：不限制时间）
    final expired = ttl != null && now.difference(s.at) > ttl!;
    // ★ 空串 = 调用方还不知道骨架 ⇒ 不当成"不符"（见上面那段）
    final fpMismatch = fingerprint.isNotEmpty && s.fingerprint != fingerprint;
    if (expired || fpMismatch) {
      misses++;
      return null;
    }
    _entries[provider] = s; // 挪到末尾 = 最近使用
    hits++;
    return s;
  }

  /// 只读窥探缓存快照（不计 hits/misses，用于多级自动降级评分）
  HomeSnapshot? peek(String provider) => _entries[provider];

  void put(String provider, HomeSnapshot s) {
    if (provider.isEmpty || !enabled) return;
    if (_activePreloads > 0) _lastPut[provider] = ++_revision;
    _entries.remove(provider);
    _entries[provider] = s;
    puts++;
    while (_entries.length > maxEntries) {
      final oldest = _entries.keys.first; // 插入序最前 = 最久未用
      _entries.remove(oldest);
      evictions++;
    }
    // ★ 落盘（写穿）—— Owner 要的"重启后还在"就靠这一行
    unawaited(_persist(provider, s));
  }

  /// 磁盘缓存的文件名（**每个源一个文件**）
  ///
  /// # 为什么按源分文件，而不是一个大 JSON
  /// ```text
  /// 大 JSON  → 写一个源要把**所有**源重写一遍（12 个源 × 160 卡）
  ///             而且任意一次写坏 = 全部源的缓存一起丢
  /// 每源一个 → 只写动过的那个；坏一个只丢一个源
  /// ```
  /// ⚠️ 文件名要**净化**：provider id 来自插件（可能含路径分隔符），
  ///    直接拼进路径等于把用户目录交给插件控制。
  static String _fileNameFor(String provider) {
    final safe = provider.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');
    return 'home-cache-$safe.json';
  }

  static Future<void> _persist(String provider, HomeSnapshot s) =>
      SnapshotCacheWrites.run(
        name: _fileNameFor(provider),
        snapshot: s.toJson(),
        write: (data) =>
            DiskCache.write(_fileNameFor(provider), data, at: s.at),
        convert: SnapshotCoverCodec.homeToDurable,
      );

  /// ★ 启动预热：把磁盘上的快照读回内存
  ///
  /// # 为什么必须 await（不能 unawaited）
  /// ```text
  /// 首帧就要命中 ⇒ 缓存必须**在 build 之前**已经躺在 _entries 里
  ///   否则第一帧仍然是骨架（那就等于没做）
  /// ```
  /// ⚠️ 只读**上限条数**：磁盘上可能躺着几十个源的旧文件
  ///    （maxEntries 淘汰只作用于内存），全读进来就绕过了 LRU 上限。
  ///    取最近修改的 maxEntries 个 —— 与 LRU 的意图一致（最近用过的）。
  ///
  /// 返回读回来的条数（探针/门禁读数）。
  Future<int> preload() async {
    if (!enabled) return 0;
    final revision = _revision;
    final clearGeneration = _clearGeneration;
    _activePreloads++;
    try {
      final d = DiskCache.dataDir;
      if (d == null || d.isEmpty) return 0;
      final dir = Directory(d);
      if (!await dir.exists()) return 0;
      final files = <FileSystemEntity>[];
      await for (final e in dir.list()) {
        final n = e.path.split(Platform.pathSeparator).last;
        if (n.startsWith('home-cache-') && n.endsWith('.json')) {
          files.add(e);
        }
      }
      if (files.isEmpty) return 0;
      // 最近修改的优先（≈ 最近用过的源）
      final withTime = <(File, DateTime)>[];
      for (final e in files) {
        try {
          withTime.add((File(e.path), await File(e.path).lastModified()));
        } catch (_) {}
      }
      withTime.sort((a, b) => b.$2.compareTo(a.$2));
      var loaded = 0;
      for (final (f, _) in withTime.take(maxEntries)) {
        final name = f.path.split(Platform.pathSeparator).last;
        final entry = await DiskCache.read(name);
        if (entry?.data == null) continue;
        final raw = jmapOrNull(entry!.data);
        if (raw == null) continue;
        final restored = await SnapshotCoverCodec.homeToDisplay(raw);
        final snap = HomeSnapshot.fromJson(restored);
        if (snap == null) continue;
        /*
         * ⚠️ provider 名从**快照内容**里取，不从文件名取 ——
         *    文件名是净化过的（正则把非 [A-Za-z0-9_.-] 换成了 _），
         *    不可逆：'某源:主' 与 '某源_主' 会撞成同一个文件名。
         *    而 _entries 的键必须是**真 provider**（take() 按它查）。
         */
        final pid = snap.groups.isNotEmpty ? snap.groups.first.provider : '';
        if (pid.isEmpty) continue;
        // Reading and native registration both yield. A newer live snapshot or
        // an explicit clear always wins over the preload that started earlier.
        if (!enabled ||
            _clearGeneration != clearGeneration ||
            DiskCache.dataDir != d) {
          return loaded;
        }
        if ((_lastPut[pid] ?? 0) > revision) continue;
        if (!_entries.containsKey(pid) && _entries.length >= maxEntries)
          continue;
        // ⚠️ 不走 put()：put 会再写一次盘（预热不该产生写）
        _entries.remove(pid);
        _entries[pid] = snap;
        loaded++;
      }
      return loaded;
    } catch (e) {
      debugPrint('[HOME] 磁盘缓存预热失败（当作无缓存）: $e');
      return 0;
    } finally {
      if (--_activePreloads == 0) _lastPut.clear();
    }
  }

  /// 异步清理磁盘上已不在当前活跃源白名单内的孤儿 `home-cache-*.json` 文件。
  ///
  /// 默认在白名单为空时不执行清理，避免源表拉取失败或空源态误删有效缓存。
  Future<int> pruneOrphanDiskFiles(
    Iterable<String> activeProviderIds, {
    bool allowEmptyWhitelist = false,
  }) async {
    final d = DiskCache.dataDir;
    if (d == null || d.isEmpty) return 0;
    final allowedFiles = <String>{
      for (final id in activeProviderIds)
        if (id.trim().isNotEmpty) _fileNameFor(id.trim()),
    };
    if (allowedFiles.isEmpty && !allowEmptyWhitelist) return 0;
    final dirGen = DiskCache.dataDirGeneration;
    try {
      final dir = Directory(d);
      if (!await dir.exists()) return 0;
      var removed = 0;
      await for (final entity in dir.list()) {
        if (DiskCache.dataDirGeneration != dirGen) return removed;
        if (entity is! File) continue;
        final name = entity.path.split(Platform.pathSeparator).last;
        if (!name.startsWith('home-cache-') || !name.endsWith('.json')) {
          continue;
        }
        if (allowedFiles.contains(name)) continue;
        try {
          await entity.delete();
          removed++;
        } catch (_) {}
      }
      return removed;
    } catch (e) {
      debugPrint('[HOME] 孤儿磁盘缓存清理失败（忽略）: $e');
      return 0;
    }
  }

  /// 彻底清空（测试启动前调用）
  void clear() {
    _clearGeneration++;
    _lastPut.clear();
    _entries.clear();
  }
}

/// ★★ task-11 的缓存实例 —— **产品走的就是这一个**
///
/// # 为什么把产品实例直接当探针（而不是另建一个计数器）
///
/// 本项目踩过两次"仪器与被测对象不是同一个东西"（见 `debugLoadAllCalls`
/// 记的两条教训）。这里反过来：产品调的就是 `homeListCache`，
/// 测试读它的 `hits / misses / puts / evictions / length` ——
/// **判据与被测属性同源**。
///
/// ⚠️ 计数器只在 debug 自增；release 下缓存照常工作，只是不计数。
final HomeListCache homeListCache = HomeListCache();

/// ★★ 探针：`loadAll` 的**调用记录**（task-41）
///
/// # 为什么需要它（两个"日志判据失效"的原因叠加）
///
/// 我原本想用 `[HOME] loadAll 开始 (force=..., reason=...)` 的**文本计数**
/// 来断言"保活生效（`initState` 只 1 次）+ 刷新仍在（`tab-switch` 仍在）"。
/// 但实测**两条路都不通**：
/// ```text
/// ① 无核心环境：`loadAll` 在第一个 IPC 就抛 ⇒ 后面的日志打不出
///    （fix-autoscroll 的读数 home_renders = 0→0 就是这个）
/// ② ★ 即使在有输出的情况下，在 `flutter_test` 里覆盖 `debugPrint`
///    **也捕获不到**这些调用（binding 会接管/重置它）
///    ⇒ 我在测试里 `debugPrint = (m,{w}) => log.add(m)`，计数**恒为 0**，
///      而原始输出里明明有那几行
/// ```
/// ⇒ ★ 结论：**要测"某个函数被调用了几次"，就直接记调用本身，
///   不要记它的副作用（一行日志）** —— 判据与被测属性同源。
///
/// ⚠️ 只在 debug 下写入（见 `loadAll` 里的 `kDebugMode` 判断），
///    release 构建**零开销**。
/// ⚠️ 测试用 `debugLoadAllCalls.clear()` 在启动前清空。
final List<({bool force, String reason})> debugLoadAllCalls =
    <({bool force, String reason})>[];

/// ★★ task-6 探针：首页直播条的**过闸读数**（闸前候选 N / 闸后渲染 M）
///
/// # 为什么要成对记两个数
///
/// 判据是这一对**同源**读数：
/// ```text
/// N = 直播条本来会画几个 chip（= `kLivePreview` 的长度，8）
/// M = 过完可用性闸之后**真正画出来**的 chip 数
/// ```
/// ★ 只报 M 没有意义：M=0 既可能是"闸生效了"，也可能是"直播条压根没渲染"
///   （当前源不是 srcl / 页面还在骨架态）—— 两个原因读数**相同**。
/// ⇒ 必须成对记录，且由**渲染路径自己**写（同 `debugLoadAllCalls` 的教训：
///   要测"画了几个"，就直接记渲染时那个数，不要记它的副作用）。
///
/// ⚠️ 只在 debug 下写入（`kDebugMode`），release 构建零开销。
final List<({int candidates, int rendered})> debugHomeLiveStrip =
    <({int candidates, int rendered})>[];

/// 最近一次直播条渲染读数（`null` = 本次会话还没渲染过直播条）
({int candidates, int rendered})? get debugHomeLiveStripLast =>
    debugHomeLiveStrip.isEmpty ? null : debugHomeLiveStrip.last;

/// 探针可读的**闸前候选名单**（`provider::channelId`）
///
/// ★ 有它才能回答"这 8 个候选里**具体哪几个**被闸掉了" ——
///   只看 `rendered=0` 无法区分"全被闸掉"和"渲染路径根本没跑到"。
final List<String> debugHomeLiveStripCandidates = <String>[];

/// 探针可读的**过闸后名单**（同上，两者都为空 = 直播条没渲染）
final List<String> debugHomeLiveStripPassed = <String>[];

// ═══════════════════════════════════════════════════════════════════════
//  ★★★ N9（2026-10-27）：聚合源首页**二级横向渠道条** + 分批加载
// ═══════════════════════════════════════════════════════════════════════
//
// # Owner 原话
// ```text
// > 首页的 tvbox 聚合源，本身是一个多渠道的，支持有二级横向渠道，
// > 不然一次性加载太多非常卡顿
// ```
//
// # 改前是什么形态（为什么要改）
// ```text
// 聚合 provider 的 home() 把**全部子站**的 home() 扇出、拼成一大坨
//   （台账43 端到端 items=130；首页日志一次 getHome 返回 26 个分组）
// 首页拿到什么铺什么 ⇒ 子站越多，首屏请求越放大（N 个子站 = N 次
//   child.home()）+ 卡片量越大 ⇒ 越卡。
// ```
//
// # 改后（本文件负责 UI 层，数据层由 Rust `channels()`/`channel_home()` 提供）
// ```text
// 聚合源在首页只占**一个区块**（渠道条 + 当前渠道的内容）：
//   首屏只发 1 个渠道的请求（= 第一个渠道）而不是 N 个
//   点别的渠道才发那一个渠道的请求；已看过的渠道**不再重发**（缓存）
//   切渠道只换"当前渠道那一棵子树"，不整页 setState
// ```
//
// # ⚠️⚠️ 与直播条的分流（漏了这条，聚合区块会**静默消失**）
// ```text
// 改前 home_page 里只有一句 `if (src.type == 'custom') _LiveStrip(...)`
//   —— 它把**所有** custom 区块当直播条画，名单为空时整块零尺寸消失。
// 而收敛后聚合源的 home() 只有一个区块，正是
//   Custom{key:"tvbox_agg_channels"}（见 n8b0-spec-audit §5）
// ⇒ 必须**按 key 分流**（不是按 type）：
//     key == 'tvbox_agg_channels' ⇒ 渠道条那一块
//     其它 custom                  ⇒ 直播条（srcl 的「正在直播」）
// ```
const String kTvboxAggChannelsKey = 'tvbox_agg_channels';

/// 聚合源的 provider id（= Rust `tvbox_aggregate::AGGREGATE_ID`，**固定值**）
///
/// ⚠️ 只用来判"这条是不是聚合源"，不用来**构造**请求 ——
///    命令自带聚合源 id，Dart 侧不传 `provider`（见下面的契约说明）。
const String kTvboxAggregateId = 'tvbox_agg';

/// Historical probe switch; production channel rails always use Miuix cards.
@visibleForTesting
bool debugSkipGlassAggChannelRail = false;

/// 一个聚合**渠道**（TVBox 子站）
///
/// 契约（tvbox-rust 2026-10-27 冻结，逐字）：
/// ```jsonc
/// {"ok":true,"aggregateId":"tvbox_agg",
///  "channels":[{"id":"sub1","name":"某站","enabled":true}]}
/// ```
/// ★ 字段名是 `id`/`name`（**不是** channel_id/channel_name）；
///   `channels` 是对象里的数组，**不是**裸数组。
/// ★ `id` 与 `MediaId.provider`、`PersistedProvider::Tvbox.id` **同一个字符串**
///   ⇒ 它同时就是"按渠道取数"要传的 channel_id，不需要第二份映射。
/// ★ csp「尚未实现」类根本不在 registry ⇒ 不会出现在这里（不是被过滤掉的）。
class AggChannel {
  const AggChannel({required this.id, required this.name, this.enabled = true});

  final String id;
  final String name;

  /// 该渠道是否启用（契约里有这个字段；本条 UI 不据此过滤 ——
  /// 命令侧只会返回可用的渠道，这里原样透传以免与 Rust 口径打架）
  final bool enabled;

  static AggChannel? fromJson(Map<String, dynamic> j) {
    final id = '${j['id'] ?? ''}'.trim();
    if (id.isEmpty) return null;
    final name = '${j['name'] ?? ''}'.trim();
    return AggChannel(
      id: id,
      // 名字为空是可能的（子站 manifest 没填 name）⇒ 退回 id，
      // 绝不画一个空的药丸（用户点了不知道点的是什么）
      name: name.isEmpty ? id : name,
      enabled: j['enabled'] != false,
    );
  }
}

/// 聚合渠道清单的**解析结果**（与 FFI 报文分开：解析是纯函数，可离线测）
class AggChannelsPayload {
  const AggChannelsPayload({
    this.ok = false,
    this.channels = const <AggChannel>[],
  });

  /// 契约里的 `ok` 字段。★ `ok:false` 时错误文案在 `error` 字段里，
  /// 由 `SourinCore` 那一层按既有 `err_json` 分类抛出来 ⇒ 到这里只会是 true。
  final bool ok;
  final List<AggChannel> channels;

  static AggChannelsPayload fromJson(Map<String, dynamic> j) {
    final raw = j['channels'];
    final out = <AggChannel>[];
    if (raw is List) {
      for (final c in raw) {
        if (c is Map) {
          final ch = AggChannel.fromJson(c.cast<String, dynamic>());
          if (ch != null) out.add(ch);
        }
      }
    }
    return AggChannelsPayload(ok: j['ok'] != false, channels: out);
  }
}

/// 按渠道取数的**解析结果**
///
/// 契约（同上，逐字）：
/// ```jsonc
/// {"ok":true,"channelId":"sub1","channelName":"某站",
///  "sections":[ Section... ]}
/// ```
/// 其中每个 `Section` 就是旧 `home()` 循环里**单个子站**那一段的形状：
/// ```text
/// id     = "sub1::<原区块 id>"
/// title  = "某站 · 原标题"（子站名为空白则**退回原标题**）
/// source = Category{category_id:"sub1::<原分类>"}
/// ```
/// ⇒ ★ **零新路由代码**：这些 id 直接把 `list()` 路由回对应子站
///   （`tvbox_aggregate.rs` 的 `child::category` 前缀路由，既有能力）。
class AggChannelHome {
  const AggChannelHome({
    this.ok = false,
    this.channelId = '',
    this.channelName = '',
    this.sections = const <Section>[],
  });

  final bool ok;
  final String channelId;
  final String channelName;
  final List<Section> sections;

  static AggChannelHome fromJson(Map<String, dynamic> j) => AggChannelHome(
    ok: j['ok'] != false,
    channelId: '${j['channelId'] ?? ''}',
    channelName: '${j['channelName'] ?? ''}',
    // ★ 复用现成的 `Section.fromJson` —— 不另写一套映射
    //   （另写必然与线上报文漂移，见 models.dart 里 note/subtitle 那个静默 bug）
    sections: jlist<Section>(j['sections'], Section.fromJson),
  );
}

/// 渠道清单与按渠道取数的**真实实现**（不经门禁 seam）
///
/// ⚠️ 命令名与参数是**契约**，不许在别处再写一遍字面量
///   （改了字段名只该改一处 —— 同 `args.rs` 那句"契约的唯一所有者"）。
class TvboxAggChannelApi {
  TvboxAggChannelApi._();

  /// 命令：`tvbox_agg_channels`，args `{}`（**sync**：只读 registry + 配置，不联网）
  static const String channelsCmd = 'tvbox_agg_channels';

  /// 命令：`tvbox_agg_channel_home`，args `{"channel_id": "<子站 provider id>"}`
  /// （**async**：要发网络请求）
  ///
  /// ★ **没有** `provider` 参数 —— 聚合源 id 是固定常量，命令自带。
  static const String channelHomeCmd = 'tvbox_agg_channel_home';

  static Future<AggChannelsPayload> channelsReal() async {
    final r = await SourinCore.callAsync(channelsCmd, const {});
    return AggChannelsPayload.fromJson(jmap(r));
  }

  static Future<AggChannelHome> channelHomeReal(String channelId) async {
    final r = await SourinCore.callAsync(channelHomeCmd, {
      'channel_id': channelId,
    });
    return AggChannelHome.fromJson(jmap(r));
  }
}

/// ═══════════════════════════════════════════════════════════════════════
//  ★★★ N9 门禁注入点：渠道清单 / 按渠道取数的替身（**生产恒 null**）
// ═══════════════════════════════════════════════════════════════════════
//
// # 链路现状（2026-10-27，**已联通** —— 曾有一段"未落盘"的注释，已更正）
// ```text
// Rust 侧（tvbox-rust task-1 完成）：
//   tvbox_aggregate.rs  channels_of / channel_home_of /
//                       command_channels / command_channel_home
//   home() 已收敛为**单个**渠道条区块（Custom{key:"tvbox_agg_channels"}）
// ffi.rs（Lead 接线完成，cargo check --lib 0 error）：
//   "tvbox_agg_channels"        sync ，args {}          （只读 registry+配置，零网络）
//   "tvbox_agg_channel_home"    async，args {channel_id} （要发网络请求）
// DLL：四份副本已同步（仓根 / windows/ / build/.../Release / rust/.../release）
// ```
// ⇒ **生产路径就是真 FFI**，不是桩。
//
// # 那为什么还留着这两个注入点
// ```text
// ① 门禁要**数请求次数**（"请求数 == 已看过的渠道数"）—— 需要确定性地喂
//    N 个渠道 + 可控延迟，真注册表里未必有 N 个子站；
// ② 与 `debugHomeFetcher` / `debugListFetcher` **同一条纪律**：
//    默认 null ⇒ 生产路径逐字走真 FFI；装了替身才拐弯（探针进程退出即恢复，
//    产品代码里零赋值）。
// ```
// ⚠️ 真联通本身另有证据：`test/zz_n9_agg_channel_rail_test.dart` 的 **⑥ 组**
//    走的就是**真核心**（`SourinCore.startAsync` + 真 DLL + 回环 HTTP），
//    不经 seam —— 那是"命令名/参数名/返回形状对得上"的判据。
typedef AggChannelsFetcher = Future<AggChannelsPayload> Function();
typedef AggChannelHomeFetcher = Future<AggChannelHome> Function(
  String channelId,
);

/// 门禁注入点（**生产恒 null**）
@visibleForTesting
AggChannelsFetcher? debugAggChannelsFetcher;

/// 门禁注入点（**生产恒 null**）
@visibleForTesting
AggChannelHomeFetcher? debugAggChannelHomeFetcher;

/// 装/卸这两个注入点（`null` = 恢复真实 FFI 实现）
@visibleForTesting
void debugSetAggChannelFetchers({
  AggChannelsFetcher? channels,
  AggChannelHomeFetcher? channelHome,
}) {
  debugAggChannelsFetcher = channels;
  debugAggChannelHomeFetcher = channelHome;
}

/// 走**生产路径**取渠道清单（只有装了替身才拐弯）
Future<AggChannelsPayload> fetchAggChannels() {
  final f = debugAggChannelsFetcher;
  if (f != null) return f();
  return TvboxAggChannelApi.channelsReal();
}

/// 走**生产路径**按渠道取数
Future<AggChannelHome> fetchAggChannelHome(String channelId) {
  final f = debugAggChannelHomeFetcher;
  if (f != null) return f(channelId);
  return TvboxAggChannelApi.channelHomeReal(channelId);
}

/// ★★★ N9 探针：**按渠道取数的请求计数**（懒加载证据的**同源**读数）
///
/// # 为什么不是"数日志"（本仓已踩过两次）
/// ```text
/// ① 无核心环境：请求在第一个 IPC 就抛 ⇒ 后面的日志打不出
/// ② flutter_test 里覆盖 debugPrint **捕获不到**（binding 会接管）
/// ⇒ 要量"发了几次请求"，就直接记**请求本身**，不记它的副作用。
/// ```
/// # 判据形状（N9 的核心判据）
/// ```text
/// 请求数 == 已看过的渠道数
///   ⇒ 首屏 1 次（只有第一个渠道被看过）
///   ⇒ 点第 2 个渠道后 2 次（第 1 个**不重发**）
///   ⇒ 切回第 1 个渠道后**仍然是 2 次**（缓存命中，不重发）
/// 若有人把它改回"进区块就全量扇出 N 个子站" ⇒ 首屏就是 N 次 ⇒ 断言红。
/// ```
/// ⚠️ **不**用 `kDebugMode` 门控：真机探针是 release 构建（`kDebugMode=false`），
///    门控会让计数器恒为 0 ⇒ 假红。代价只有一个 int 自增。
final List<String> debugAggChannelHomeCalls = <String>[];

/// 清空读数（门禁/探针启动前调用）
@visibleForTesting
void debugClearAggChannelReadouts() {
  debugAggChannelHomeCalls.clear();
  debugHomeAggChannelRenders.clear();
  debugHomeAggRailSelections.clear();
}

/// ★★★ N9 探针：渠道条的**渲染读数**（防"结构判据被注释满足"）
///
/// 记录 `(渠道数, 当前渠道 id, 该渠道 sections 数)` —— 由**渲染路径自己**写。
/// ★ 三件事只有它有读数：① 渠道条真的画了（渠道数 > 0）② 当前是哪个渠道
///   ③ 该渠道的内容区块有几个（= 二级内容真的换了，不是只换了个高亮）。
final List<({int channels, String current, int sections})>
debugHomeAggChannelRenders = <({int channels, String current, int sections})>[];

/// 最近一次聚合渠道条渲染读数（`null` = 本次会话还没渲染过）
({int channels, String current, int sections})?
get debugHomeAggChannelRenderLast =>
    debugHomeAggChannelRenders.isEmpty ? null : debugHomeAggChannelRenders.last;

/// ★★★ N9 探针：渠道条的**选择记录**（用户/探针点了哪个渠道）
///
/// 与渲染读数分开：一个渠道"被选中"与"被画出来"是两件事 ——
/// 合成一个数就分不清"点了没反应"与"点了但条没渲染"。
final List<String> debugHomeAggRailSelections = <String>[];

/// 发现页
class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    this.onOpenDetail,
    this.onDirectPlayCatalogItem,
    this.onDirectPlayItem,
    this.onPickSourceAndPlay,
    this.onWorkTap,
    this.fetchHeroBackdrop,
    this.onOpenProgressDetail,
    this.onOpenLocalHistory,
    this.onOpenLive,
    this.onBrowse,
    this.onShelfPlay,
    this.onSeeAllShelf,
    this.onManageSources,
    this.isTv = false,
    this.catalogClock,
  });

  /// 点卡片 → 详情页
  ///
  /// ⚠️ 原版注释：
  /// > 这里必须**跳详情页**，不能直接开播放器：
  /// > 多集内容需要选集、多源内容需要换源，这些都挂在 DetailView 上。
  /// > 直接开播放器会让用户**永远只能看第一集**。
  final void Function(String provider, String id)? onOpenDetail;

  /// 点击仅推荐榜单源（如豆瓣推荐）卡片时跳过源详情，直接进入自动寻源播放
  final void Function(MediaItem item)? onDirectPlayCatalogItem;

  /// 模式 2（直接播放）：点击普通源作品卡片时优先连接当前源起播，失败自动跨源回退
  final void Function(MediaItem item, {String? providerName})? onDirectPlayItem;

  /// 模式 1（影院大图）：点击焦点大图或海报卡片时弹出选源播放面板直达播放器
  final void Function(
    MediaItem item, {
    String? preferProvider,
    String? preferProviderName,
  })? onPickSourceAndPlay;

  /// 统一作品点击路由（由 shell 根据点击行为配置分发至直达播放页或单页详情页）
  final void Function(
    MediaItem item, {
    String? preferProvider,
    String? preferProviderName,
  })? onWorkTap;

  /// 影院焦点舞台横版 16:9 剧照拉取回调（传入豆瓣 subjectId）
  final Future<String?> Function(String subjectId)? fetchHeroBackdrop;

  /// Opens the same detail route while retaining the clicked history episode.
  final void Function(String provider, String id, String episodeId)?
      onOpenProgressDetail;
  final ValueChanged<Progress>? onOpenLocalHistory;

  /// 点直播频道 → 直接进播放器（直播没有剧集/多源，跳详情是多余一步）
  ///
  /// ⚠️ ★ task-6：第一个参数是**频道所属的源**（旧签名只有 channelId/name）。
  ///
  /// # 错在哪
  ///
  /// 旧签名不带源 ⇒ 接收方（`shell.dart:4913 _openLiveChannel`）只能把
  /// `provider` **写死成 'srcl'`**（`shell.dart:4923`）。
  /// 于是"从哪个源看到的频道"这个信息**在回调边界上被丢掉了**，
  /// 播放器永远去 srcl 取流 —— 换成别的源必然取不到流（黑屏/报错）。
  ///
  /// # 为什么这么改
  ///
  /// 源不是"猜"出来的：直播条里的每个频道都是**按 (provider, channelId)
  /// 探出来的**（见 `HomePageState._probeLiveStrip`），
  /// ⇒ 让同一个 provider 原样带上去，回调两侧才指向同一个源。
  final void Function(String provider, String channelId, String name)?
  onOpenLive;

  /// 「查看全部」→ 浏览页
  final void Function(String provider, String sectionTitle, SectionSource src)?
  onBrowse;

  /// 点「我的」卡片 → 进播放器（续播）
  ///
  /// ⚠️ 与其它区块不同：这些是"我自己的数据"，
  ///    用户点它就是要**接着看**，不是去浏览详情。
  final void Function(
    String provider,
    String id,
    String title,
    String? cover,
    String? episodeId,
  )?
  onShelfPlay;

  /// ★★ task-65：「我的」版块的「查看更多」→ 切到追更页并激活对应 tab
  ///
  /// 参数是**追更页的 tab key**（`'following'` / `'all'` / `'continue'`）——
  /// 由 `MyShelf` 按当前 tab 算好（见 `shelfTabToFollowKey`）。
  ///
  /// ⚠️ 为什么不让本页自己切：切 tab 是 **shell** 的职责
  ///    （`AppTab` 与底栏选中态都在那里）。本页只上报意图。
  final void Function(String followTabKey)? onSeeAllShelf;

  final VoidCallback? onManageSources;

  final bool isTv;

  /// Clock for the short-lived in-memory metadata cache.
  @visibleForTesting
  final DateTime Function()? catalogClock;

  @override
  State<HomePage> createState() => HomePageState();
}

class _HomeFailedSection {
  const _HomeFailedSection({
    required this.provider,
    required this.sectionId,
    required this.source,
    required this.configuration,
    required this.revision,
    required this.epoch,
  });

  final String provider;
  final String sectionId;
  final SectionSource source;
  final SourceConfigurationToken configuration;
  final int revision;
  final int epoch;
}

class HomePageState extends State<HomePage> {
  /// 「我的」版块的 key —— 切回首页时要刷新它
  ///
  /// 原版注释：
  /// > 本页在 `keepAlivePages` 里，`onMounted` **只执行一次**。
  /// > 而首页内容是会变的：用户在设置页导入/停用了源、
  /// > 「我的」三合一的收藏/追更/历史变了。
  final _shelfKey = GlobalKey<MyShelfState>();
  List<ProviderGroup> _groups = [];

  /// 区块内容缓存：`provider::sectionId` → items
  ///
  /// 用双冒号分隔（原版也是）—— 因为 provider id 里可能含单冒号，
  /// 单冒号做分隔符会切错。
  final Map<String, List<MediaItem>> _sectionItems = {};
  final Map<String, String> _sectionErrors = {};
  final Map<String, _HomeFailedSection> _failedSectionRequests = {};
  final Set<String> _retryingSources = {};
  final Set<String> _manualRefreshes = {};

  /// ★★★ task-11：**已经拉过**（哪怕结果是空）的区块键集合
  ///
  /// # 为什么必须有它 —— 否则"空区块"会让缓存与请求**无限循环**
  ///
  /// 判"要不要拉"原来只看 `_sectionItems[key]?.isEmpty ?? true`（现在同时看 `_loadedBy`），
  /// 而"拉过但结果为空"与"从来没拉过"**在这个判据下完全同形**。
  /// 以前无所谓（每次进页面都全拉一遍），但缓存命中后就成了真问题：
  /// ```text
  /// 命中缓存 → 后台 force 重拉 → 某区块**仍然为空**（源那边确实没有内容）
  ///   → 没有本集合 ⇒ 它下一帧又算"没拉过" ⇒ 再拉 ⇒ …
  /// ```
  /// ⇒ 把"拉过"记成**独立的事实**，别用"列表是不是空的"去推断。
  ///   （同一条纪律见 `MyShelf` 的 `return null`：失败/空/没拉过必须分得开。）
  ///
  /// ★★ task-11 改成**按源分表**（原来是全局一张表）
  ///
  /// # 为什么必须按源分（我发现的一处真实错配）
  /// ```text
  /// 全局表 + 缓存命中时 `_sectionLoaded.addAll(snapshot.keys)`：
  ///   快照里的键格式是 `provider::sectionId` ⇒ 加进去是**带前缀**的，
  ///   而第 ④ 步判断用的是 `g.provider::s.id` ⇒ 前缀与区块所属的源**都对**，
  ///   看起来没事。但反过来：用户切到 A 源时拉过 A 的区块，
  ///   切到 B 源后 `_sectionLoaded` 里仍留着 A 的键 —— 一旦两个源有**同名**区块 id
  ///   （聚合站很常见：`hot` / `new` / `tv`），B 源的同名区块就会被误判成"拉过"
  ///   ⇒ **永远显示空轨道**，而且没有任何报错。
  /// ```
  /// ⇒ 按源分表，语义上根本不可能串台。
  final Map<String, Set<String>> _loadedBy = <String, Set<String>>{};
  List<Favorite> _cinemaFollowing = const <Favorite>[];
  List<Favorite> _cinemaFavorites = const <Favorite>[];
  List<HistoryEntry> _cinemaHistory = const <HistoryEntry>[];

  bool _loading = true;
  String? _error;
  bool _providerListError = false;

  // ══════════════════════════════════════════════════════════════════════
  //  ★★★ N9（2026-10-27）：聚合源**二级渠道**的 UI 状态
  // ══════════════════════════════════════════════════════════════════════
  //
  // # 为什么这些状态**不放在** HomePageState
  //
  // 全部放在 `_AggChannelsBlock` 自己的 State 里 —— 那是本任务"切渠道
  // **不整页 setState**"这条判据的**结构性保证**：
  // ```text
  // 渠道条只是那一块区块的子树 ⇒ 它 setState 只重建自己
  //   （不进 HomePageState.build ⇒ 不重建整页 ListView / 不重算 visible）
  // ```
  // 放在这里（HomePageState）就会变成"整页 setState"，
  // 而判据恰恰是"不整页" —— 那是最容易被写错、也最难被事后发现的一条
  //（表现只是"切渠道会闪一下"，不会有任何报错）。
  //
  // ⇒ 因此本类里**没有** N9 的渠道字段；见 `_AggChannelsBlockState`。

  /// ★★ task-11：dispose 后禁止再写状态（异步回来的后台刷新 / 缓存写入检查它）
  ///
  /// 原来这里只有一个 `mounted` —— 那对**同步**的 setState 够用，
  /// 但缓存写入（`_cacheSource`）不是 setState，它会在 State 已经销毁后
  /// 继续往进程级缓存里写。写进去的内容本身没问题（就是那个源的快照），
  /// 但**读 `_groups` / `_sectionItems` 去组装**这个动作在已销毁的 State 上
  /// 是没有意义的 —— 显式记一个 flag 比靠 `mounted` 的边界语义更清楚。
  bool _disposed = false;

  /// 当前显示的源
  ///
  /// ══════════════════════════════════════════════════════════════════
  /// ★★★ 持久化：从 `UiPrefs` 读回上次选中的源（2026-09-24 补齐）
  /// ══════════════════════════════════════════════════════════════════
  ///
  /// # 用户指出「首页的选中源记录」没做
  ///
  /// 之前 `_currentSource` **只在内存里** —— 关掉应用再打开就回到第一个源。
  /// 用户在多源之间选了一个想看的，下次打开又得重选。
  ///
  /// # 原版怎么做（`stores/app.ts`）
  ///
  /// ```ts
  /// const HOME_SOURCE_KEY = "dsh.homeSource";
  /// const homeSource = ref<string>(readHomeSource());
  ///
  /// // 写盘防抖（用户可能快速连点几个源）
  /// watch(homeSource, (v) => {
  ///   saveTimer = window.setTimeout(() => {
  ///     if (v) localStorage.setItem(HOME_SOURCE_KEY, v);
  ///     else localStorage.removeItem(HOME_SOURCE_KEY);
  ///   }, 300);
  /// });
  /// ```
  ///
  /// ⚠️ 原版注释特别强调**键要独立**：
  /// > 它和播放偏好（`dsh.playprefs`）没关系。混在一起的话，
  /// > 「清空播放偏好」会顺带把首页选中的源也清掉 ——
  /// > 那是两件不相干的事。
  ///
  /// 所以用 `UiPrefs.homeSource`（键 `dsh.homeSource`），
  /// **不是** `dsh.srcpref.*`（那是"某作品用哪条播放线路"）。
  ///
  /// # 为什么不用自己写防抖
  ///
  /// 原版要防抖是因为 `localStorage.setItem` 是**同步 + 落盘**的，
  /// 连点会阻塞主线程。而 `UiPrefs.set` 本身就有
  /// `_flushSoon()` 合并（见那里的注释）—— 所以直接调即可。
  String _currentSource = UiPrefs.homeSource;

  /// 已启用**且首页可用**的源（切换条用）
  ///
  /// ⚠️ 它**不是**「所有已启用的源」—— 纯直播源
  ///    （`capabilities.vod == false`）已在 [homeSourceList] 里被排除。
  ///    「一共启用了几个」这个读数仍然完整保留在日志里
  ///    （见 `loadAll` 的 `[HOME] 已启用 → N 个` 那一行）。
  List<ProviderManifest> _enabled = [];
  (String, String)? _unavailableHomeHint;

  /// 每个源各记各的滚动位置（同一页面内换源用）
  final Map<String, double> _railScroll = {};
  final _scrollController = ScrollController();
  VoidCallback? _unregisterScrollToTop;

  /// Current provider's structure, also used for its content snapshot.
  String _fingerprint = '';
  String _shownSource = '';

  /// Metadata of sources already visited; unvisited sources are loaded on demand.
  List<ProviderGroup> _allGroups = [];

  String _sourceFingerprint(String provider) => _allGroups
      .where((group) => group.provider == provider)
      .map(
        (group) =>
            '${group.provider}:${group.sections.map((s) => s.id).join(",")}',
      )
      .join('|');
  // ════════════════════════════════════════════════════════════════════
  //  ★★★ task-6：首页直播条的**可用性闸**（Owner 第 8 条）
  // ════════════════════════════════════════════════════════════════════
  //
  // Owner 原话（逐字）：
  // > 只能黑屏的兼容不了直接放弃不要出现
  //
  // # 错在哪（行号）
  //
  // 直播条整条链路**零可用性判定**：
  // ```text
  // :1099-1100  if (src.type == 'custom') _LiveStrip(onOpenLive: onOpenLive)
  // :1285       itemCount: kLivePreview.length          ← 恒 8
  // :1288       final ch = kLivePreview[i]
  // :1291       onTap: () => onOpenLive?.call(ch.id, ch.name)
  // ```
  // 它直接渲染 `kLivePreview` 里写死的 8 个频道名，**一次网络都不发**
  // ⇒ 无论这 8 个台此刻有没有可播线路，都会画出来；
  //   用户点进去 ⇒ 播放器取到的全是 `drmProtected: true` 的线
  //   ⇒ 黑屏。用户看到的就是"一排能点、点了全黑"的假入口。
  //
  // # 为什么这么改（而不是"写死 srcl 不可用"）
  //
  // 判据必须**动态探测**，理由见 `live_availability.dart` 文件头：
  // 某电视台 CDN 地址会过期/更换，内容方哪天取消加密就会变成可用 ——
  // 写死过滤会造成**永久性假阴性**，比多显示几个台危险得多。
  //
  // 所以复用直播页（`live_page.dart:188`）那一套：
  // `LiveAvailabilityProbe` 探测 → `classifyStreams` 分类。
  // ★ 本页**自己持有一个探针实例**（不跨页共享）——
  //   本页与直播页的刷新时机、TTL 需求都不同，共享一个对象会让
  //   两页互相污染缓存（还多一条跨文件依赖）。
  LiveAvailabilityProbe _liveProbe = LiveAvailabilityProbe();

  /// 上一次「直播条探测」的批次号
  ///
  /// ⚠️ 与 `live_page.dart` 的批次守卫同一个理由：探测是**异步**的，
  ///    用户可能在探测期间切源/刷新 —— 回来时必须丢掉**过期批次**的结果，
  ///    否则会把旧源的可用性写到新源的头上（串台）。
  int _liveProbeGen = 0;

  /// 直播条过闸（只留 `playable`；其余一律不画）
  ///
  /// # 四档怎么处理（判据与直播页**刻意不同**，这里必须说清）
  ///
  /// ```text
  /// playable     → 画        有带视频的可播线路
  /// audioOnly    → ★ 不画    只有音频线 ⇒ 点进去是黑屏，正是 Owner 第 8 条
  /// unavailable  → 不画      一条可播线路都没有
  /// unknown      → ★ 不画    还没探到 / 探测失败
  /// ```
  ///
  /// ## ★ 为什么这里把 `unknown` 也闸掉（直播页却把它当"显示"）
  ///
  /// `shouldShowByDefault(unknown) == true` 的理由是"**探不到 ≠ 不可用**"，
  /// 那条规则针对的是**直播页的完整频道列表** —— 少一个台是用户的损失。
  /// 但首页这条是 `kLivePreview` 写死的 **8 个入口**，不是用户的频道清单：
  /// ```text
  /// 画出来 = 给用户一个"能点"的承诺
  /// 而 unknown 档的承诺**兑现不了**（要么黑屏、要么多等一次取流）
  /// ⇒ 首页宁可不画：用户想看直播，走「直播」页那条完整列表（那里
  ///   会把 unknown 如实显示出来，一个台都不少）
  /// ```
  /// ⇒ 一句话：**「不漏台」的诉求在直播页满足，「不画假入口」的诉求在首页满足。**
  ///   两处判据不同是**有意的**，不是不一致。
  ///
  /// ## ★ 为什么不能"塞个 unknown 占位"（Lead 明确要求）
  ///
  /// 那等于把"探不到"伪装成"可以点" —— 用户点下去还是黑屏，
  /// 只是多绕一圈。宁可**整块不出现**（见 `_LiveStrip` 的空列表分支）。
  List<({String id, String name})> _liveStripGate(String provider) {
    final passed = <({String id, String name})>[];
    for (final ch in kLivePreview) {
      if (_liveProbe.cached(provider, ch.id) == LiveAvailability.playable) {
        passed.add(ch);
      }
    }
    return passed;
  }

  /// 记录一次直播条渲染读数（★ 只在 debug 下，见顶部 `debugHomeLiveStrip`）
  void _recordLiveStrip(int candidates, int rendered, String provider) {
    if (!kDebugMode) return;
    debugHomeLiveStrip.add((candidates: candidates, rendered: rendered));
    debugHomeLiveStripCandidates
      ..clear()
      ..addAll(kLivePreview.map((c) => '$provider::${c.id}'));
    debugHomeLiveStripPassed
      ..clear()
      ..addAll(_liveStripGate(provider).map((c) => '$provider::${c.id}'));
    debugPrint(
      '[HOME] 直播条: 闸前候选=$candidates 闸后渲染=$rendered'
      '（源=$provider）',
    );
  }

  /// 探测当前源的直播条频道（**只为过闸**，结果进探针缓存）
  ///
  /// # 为什么用 `probe()` 而不是自己循环 `cached()`
  ///
  /// `probe()` 内部有并发池（`concurrency: 8`）与 TTL 跳过逻辑，
  /// 自己循环等于把那份逻辑抄一遍（还容易抄漏"已缓存就跳过"）。
  ///
  /// ★ 只探 `kLivePreview` 这 8 个 —— **不探该源的全部频道**：
  ///   首页只需要这 8 个的结论，多探的请求是纯浪费
  ///   （直播页要探全部，是因为它要显示全部）。
  ///
  /// ⚠️ 探测**失败**时 `probe()` 会记 `unknown`（见那里的注释）——
  ///    本闸把 unknown 当"不画"处理，所以失败不会变成假入口。
  Future<void> _probeLiveStrip(String provider) async {
    final gen = ++_liveProbeGen;
    // 拿不到频道列表也照探：探针只按 (provider, channelId) 取流，
    // 列表只是用来喂 probe() 的形状（LiveGroup）。
    final groups = <LiveGroup>[
      LiveGroup(
        provider: provider,
        providerName: provider,
        channels: [
          for (final c in kLivePreview) LiveChannel(id: c.id, name: c.name),
        ],
      ),
    ];
    try {
      final n = await _liveProbe.probe(groups);
      // ★ 过期批次直接丢（用户可能已切源）
      if (!mounted || gen != _liveProbeGen) return;
      debugPrint(
        '[HOME] 直播条探测完成: 新探到 $n 个'
        '（源=$provider）⇒ 可播=${_liveStripGate(provider).length}'
        '/${kLivePreview.length}',
      );
      setState(() {});
    } catch (e) {
      // 探测整体失败不影响首页其它内容（错误隔离，同 _loadSection）
      debugPrint('[HOME] 直播条探测失败: $e');
    }
  }

  /// 若当前源有 `type:'custom'`（直播条）区块 ⇒ 排一次探测
  ///
  /// ★ 判据用 `_groups` 而不是 `_enabled`：区块列表只有 `getHome()`
  ///   回来之后才知道（`_groups` 是它的缓存），而"这个源有没有直播条"
  ///   正是由区块决定的。
  ///
  /// ⚠️ 只在 `!_loading` 之后调用（见 `loadAll` 尾部）——
  ///    探测本身与骨架无关，但它会 setState，提前跑会白重建一次。
  void _maybeProbeLiveStrip() {
    final provider = _currentSource;
    if (provider.isEmpty) return;
    /*
     * ══════════════════════════════════════════════════════════════════
     * ★★★ N9：聚合渠道条**不是**直播条 —— 判据要排除它（按 key，不是按 type）
     * ══════════════════════════════════════════════════════════════════
     *
     * # 真机验收抓到的（`.probe/n9-ui-real-*.log`，不是推测）
     * ```text
     * [LIVE-PROBE] 探测失败 tvbox_agg/srclchild: 该源不支持直播
     * [LIVE-PROBE] 探测失败 tvbox_agg/srcljilu  : 该源不支持直播
     * … 共 8 条（= `kLivePreview` 的长度），首屏就发出去了
     * ```
     * 原因：判据只看了 `s.source.type == 'custom'`，而**聚合源的渠道条区块
     * 正好也是 custom**（`Custom{key:"tvbox_agg_channels"}`）
     *   ⇒ 聚合源被当成"有直播条的源" ⇒ 为它探 8 个 `srcl*` 频道
     *   ⇒ 8 次**必然失败**的请求（聚合源没有直播能力）。
     *
     * ⇒ 这与本任务要消灭的"请求放大"是同一类问题（首屏多打 8 个请求），
     *   所以必须在**同一处判据**上排除 —— 用 key，与渲染分流同源。
     */
    final hasCustom = _groups
        .where((g) => g.provider == provider)
        .expand((g) => g.sections)
        .any(
          (s) =>
              s.source.type == 'custom' &&
              !_SectionBlock._isAggChannelsSection(s),
        );
    if (!hasCustom) return;
    unawaited(_probeLiveStrip(provider));
  }

  /// 探针钩子：让测试注入一个假 fetch（**不碰真网络**）
  ///
  /// ⚠️ 只在测试里用。生产路径永远走 `LiveAvailabilityProbe` 的默认实现
  ///    （`SourinApi.getLiveStream`）。
  @visibleForTesting
  void debugSetLiveProbeFetch(
    Future<List<StreamCandidate>> Function(String provider, String channelId)
    fetch,
  ) {
    _liveProbe = LiveAvailabilityProbe(fetch: fetch);
  }

  /// ★★★ task-11 探针读数值：**渲染真正会用到的那几份状态**
  ///
  /// # 为什么必须有它（而不是在探针里数屏幕上的组件）
  ///
  /// 判据必须是「**用户看到卡片了没有**」，而：
  /// ```text
  /// 数屏幕上的 PosterCard → 受懒加载 / sliver cacheExtent 影响
  ///                         （屏幕外的区块根本没 build ⇒ 数出来恒偏小）
  /// 数 debugPrint 的文本   → 本项目已实测：binding 会接管 debugPrint ✗
  /// ```
  /// ⇒ 直接读「这一帧要拿去画卡片的那两份状态」（`_groups` × `_sectionItems`），
  ///   与 `build()` 里 `_itemsOf(g.provider, s.id)` 读的**是同一份数据**。
  ///   （同一条纪律见文件头的 `debugLoadAllCalls`：判据要与被测属性同源。）
  ///
  /// ⚠️ 只读不写；`@visibleForTesting` 只影响 lint 提示，不影响行为。
  @visibleForTesting
  ({String source, int groups, int sections, int cards, bool loading})
  get debugHomeReadout {
    var sections = 0;
    var cards = 0;
    for (final g in _groups) {
      if (_currentSource.isNotEmpty && g.provider != _currentSource) continue;
      for (final s in g.sections) {
        sections++;
        cards += _itemsOf(g.provider, s.id).length;
      }
    }
    return (
      source: _currentSource,
      groups: _groups.length,
      sections: sections,
      cards: cards,
      loading: _loading,
    );
  }

  /// ★★ task-11 探针入口：**完全走生产路径**地切一次源
  ///
  /// 就是源条 `onSelect` 接的那个函数（`SourceBar(onSelect: _switchSource)`）——
  /// 探针不自己模拟点击（指针注入会受窗口位置/遮挡影响），
  /// 直接调同一个回调 ⇒ 走的还是同一条代码路径。
  @visibleForTesting
  void debugSwitchSource(String id) => _switchSource(id);

  /// ★★ task-11 探针入口：跑一次**生产的按需补拉**（`_ensureSections`）
  ///
  /// 探针用它把"装完源之后可能存在的空快照"补实，然后再开始测量 ——
  /// ⚠️ 走的是产品路径，不是探针自己造的请求。
  @visibleForTesting
  Future<void> debugEnsureSections(String provider) =>
      _ensureSections(provider);
  @override
  void initState() {
    super.initState();
    // 原版 `onMounted(() => loadAll({ force: true }))`
    //
    // ★ `reason: 'initState'` —— **只有这里**代表"页面被重建"
    //   （保活失效时它会在每次切回时多跑一次；见 `loadAll` 的说明）
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => loadAll(force: false, reason: 'initState'),
    );
    // ★ T6 webHome：双模式开关（加载/启用/停用/自动回退都经它通知）
    WebHomeController.instance
      ..addListener(_onWebHomeChanged)
      ..ensureLoaded();
    HomeModeStore.current.addListener(_onHomeModeChanged);
    HomeClickActionStore.current.addListener(_onHomeModeChanged);
    _unregisterScrollToTop = TabScrollToTopRegistry.register(AppTab.home, () {
      if (mounted) {
        unawaited(scrollControllerToTop(_scrollController, context: context));
      }
    });
  }

  void _onWebHomeChanged() {
    if (_disposed) return;
    if (mounted) setState(() {});
  }

  void _onHomeModeChanged() {
    if (_disposed) return;
    if (HomeModeStore.current.value == HomeLayoutMode.cinema) {
      unawaited(_refreshCinemaHistory());
      if (!_userSwitchedSourceThisSession && _enabled.isNotEmpty) {
        final cinemaCatalog = _enabled
            .where(
              (p) =>
                  isCatalogOnlyProvider(p) &&
                  !_sessionUnavailableSources.contains(p.id),
            )
            .firstOrNull;
        if (cinemaCatalog != null && cinemaCatalog.id != _currentSource) {
          unawaited(loadAll(force: false, reason: 'mode-switch'));
        }
      }
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    // ★ task-11：先置 flag 再 super —— 异步回来的后台刷新会看它
    _disposed = true;
    WebHomeController.instance.removeListener(_onWebHomeChanged);
    HomeModeStore.current.removeListener(_onHomeModeChanged);
    HomeClickActionStore.current.removeListener(_onHomeModeChanged);
    _unregisterScrollToTop?.call();
    _scrollController.dispose();
    super.dispose();
  }

  /// 拉取首页全部数据
  ///
  /// [force] 强制重新拉取（忽略缓存）
  ///
  /// [reason] **仅用于日志**的调用来源标记（task-41 加）
  ///
  /// # 为什么需要它（一个读数、三个原因）
  ///
  /// `[HOME] loadAll 开始 (force=$force)` 这行日志的 `force=true` 有**三个**来源：
  /// ```text
  /// ① initState                → force=true   ← ★ **只有这条**代表"页面被重建"（缺陷）
  /// ② onRefresh（用户下拉）      → force=true
  /// ③ shell 的 onProvidersChanged → force=true
  ///    （在设置页改源后刷新首页）
  /// ```
  /// ⇒ ★ 拿"`force=true` 出现几次"当"页面有没有重建"的判据**会误判**：
  ///   用户在设置页停用了一个源、再回首页 → 计数 +1 → 断言失败，
  ///   **但保活是好的**。
  ///
  /// ⇒ 所以加一个**枚举**形式的 `reason`（白名单，不是自由文本 ——
  ///   后人加调用点时会被类型系统提醒）。
  ///   判据变成：**`reason=initState` 只出现 1 次**（只有启动那一次）。
  ///
  /// ★ 一般教训（铁律 71）：
  ///   **读数有多因时，判据必须先分离原因** ——
  ///   否则修好一个原因后读数不变，会被误判为"没修好"；
  ///   弄坏另一个原因后读数变好，会被误判为"修好了"。
  ///   ★ 尤其是多个原因**分属不同人的不同任务**时（这里是 task-36 / task-41 /
  ///     设置页逻辑），最容易漏掉第三者 ⇒ 设计判据时要把**所有调用点 grep 全**。
  ///
  /// ⚠️ 它**只影响 debugPrint**，零行为影响。
  int _aggregateRevision = 0;
  int _homeLoadEpoch = 0;
  int _coverRefreshEpoch = 0;
  int _refreshEpoch = 0;
  int _heroRotationEpoch = 0;
  final Map<String, DateTime> _catalogFetchedAt = {};
  final Set<String> _sessionUnavailableSources = <String>{};
  bool _userSwitchedSourceThisSession = false;
  int _bgRefreshToken = 0;

  DateTime _now() => (widget.catalogClock ?? DateTime.now)();

  @visibleForTesting
  int get debugRefreshEpoch => _refreshEpoch;

  @visibleForTesting
  int get debugHeroRotationEpoch => _heroRotationEpoch;

  void _bumpHeroRotationEpoch() {
    if (!mounted || _disposed) return;
    setState(() => _heroRotationEpoch++);
  }

  Duration _softRefreshIntervalFor(String provider) =>
      _isCatalogProviderId(provider)
          ? kHomeSoftRefreshCatalog
          : kHomeSoftRefreshNormal;

  bool _isCatalogProviderId(String provider) =>
      CatalogOnlyProviderStore.contains(provider) ||
      _enabled.any((p) => p.id == provider && isCatalogOnlyProvider(p));

  Map<String, ({int sectionCount, int itemCount})> _collectSourceMetrics(
    List<ProviderManifest> sources,
  ) {
    final out = <String, ({int sectionCount, int itemCount})>{};
    for (final s in sources) {
      var secCount = 0;
      var itemCount = 0;
      final liveGroups =
          _allGroups.where((g) => g.provider == s.id).toList(growable: false);
      if (liveGroups.isNotEmpty) {
        for (final g in liveGroups) {
          for (final sec in g.sections) {
            if (sec.source.type == 'custom') continue;
            secCount++;
            itemCount += _itemsOf(s.id, sec.id).length;
          }
        }
      } else {
        final snap = homeListCache.peek(s.id);
        if (snap != null) {
          for (final g in snap.groups) {
            for (final sec in g.sections) {
              if (sec.source.type == 'custom') continue;
              secCount++;
              itemCount += (snap.items['${s.id}::${sec.id}'] ?? const []).length;
            }
          }
        }
      }
      out[s.id] = (sectionCount: secCount, itemCount: itemCount);
    }
    return out;
  }

  String _pickPrimaryHomeSource(
    List<ProviderManifest> homeSources, {
    required String preferred,
    Set<String> excluded = const <String>{},
    bool preferCatalogInCinema = false,
  }) {
    if (homeSources.isEmpty) return '';
    // 已启用的只读信息源（catalogOnly）处于可用态时优先展示；若已被用户手动禁用则不在 homeSources 内，绝不自动重开。
    final catalog = homeSources
        .where(
          (p) => isCatalogOnlyProvider(p) && !excluded.contains(p.id),
        )
        .firstOrNull;
    if (catalog != null) {
      if (preferCatalogInCinema) return catalog.id;
      if (preferred == catalog.id) return catalog.id;
      if (preferred.isEmpty ||
          excluded.contains(preferred) ||
          !homeSources.any((p) => p.id == preferred)) {
        return catalog.id;
      }
    }
    if (preferred.isNotEmpty &&
        !excluded.contains(preferred) &&
        homeSources.any((p) => p.id == preferred)) {
      return preferred;
    }
    final ranked = rankHomeFallbackSources(
      homeSources,
      metrics: _collectSourceMetrics(homeSources),
      excludedIds: excluded,
    );
    if (ranked.isNotEmpty) return ranked.first.id;
    final remaining =
        homeSources.where((p) => !excluded.contains(p.id)).firstOrNull;
    return remaining?.id ?? homeSources.first.id;
  }

  Future<bool> _attemptAutoFallback({
    required String failedProvider,
    required List<ProviderManifest> homeSources,
    required int epoch,
  }) async {
    if (!mounted || _disposed || epoch != _homeLoadEpoch) return false;
    _sessionUnavailableSources.add(failedProvider);
    if (_isCatalogProviderId(failedProvider)) {
      debugPrint(
        '[HOME] 信息源($failedProvider)本次会话暂不可用，临时降级到其他启用源（不永久禁用、不覆写偏好）',
      );
    }
    final candidates = homeSources
        .where(
          (p) =>
              p.id != failedProvider &&
              !_sessionUnavailableSources.contains(p.id),
        )
        .toList();
    if (candidates.isEmpty) return false;
    final nextId = _pickPrimaryHomeSource(
      candidates,
      preferred: '',
      excluded: _sessionUnavailableSources,
    );
    if (nextId.isEmpty || nextId == failedProvider) return false;
    debugPrint('[HOME] 首页主源自动降级：$failedProvider -> $nextId');
    setState(() {
      _enabled = homeSources;
      _currentSource = nextId;
      _groups = [];
      _fingerprint = _sourceFingerprint(nextId);
      _error = null;
      _loading = true;
    });
    await loadAll(force: false, reason: 'auto-fallback');
    return true;
  }

  Future<void> _runWithConcurrencyLimit(
    List<Future<void> Function()> tasks, {
    required int maxConcurrent,
  }) async {
    if (tasks.isEmpty) return;
    final limit = maxConcurrent.clamp(1, tasks.length);
    var cursor = 0;
    Future<void> worker() async {
      while (true) {
        if (_disposed || !mounted) return;
        final idx = cursor++;
        if (idx >= tasks.length) return;
        await tasks[idx]();
      }
    }

    await Future.wait([for (var i = 0; i < limit; i++) worker()]);
  }

  void _scheduleSilentBackgroundRefresh({
    required String provider,
    required int epoch,
    required List<({String sectionId, SectionSource source})> sections,
    bool rotateHeroOnComplete = false,
  }) {
    if (sections.isEmpty) return;
    final token = ++_bgRefreshToken;
    unawaited(() async {
      final tasks = <Future<void> Function()>[
        for (final s in sections)
          () async {
            if (_disposed ||
                !mounted ||
                token != _bgRefreshToken ||
                epoch != _homeLoadEpoch ||
                provider != _currentSource) {
              return;
            }
            await _loadSection(
              provider,
              s.sectionId,
              s.source,
              silentBackground: true,
            );
          },
      ];
      await _runWithConcurrencyLimit(
        tasks,
        maxConcurrent: kHomeBackgroundRefreshConcurrency,
      );
      if (!_disposed &&
          mounted &&
          token == _bgRefreshToken &&
          epoch == _homeLoadEpoch &&
          provider == _currentSource) {
        _cacheSource(provider);
        if (rotateHeroOnComplete) {
          _bumpHeroRotationEpoch();
        }
      }
    }());
  }

  Future<void> _refreshCurrentSource() async {
    final provider = _currentSource;
    // The registry can fail before any source is selected. Its retry must
    // reload local metadata instead of silently returning for an empty id.
    if ((provider.isEmpty && !_providerListError) ||
        _manualRefreshes.contains(provider)) {
      return;
    }
    setState(() {
      _manualRefreshes.add(provider);
      _coverRefreshEpoch++;
    });
    try {
      await loadAll(force: true, reason: 'user-refresh');
    } finally {
      if (mounted) setState(() => _manualRefreshes.remove(provider));
    }
  }

  Future<void> loadAll({
    bool force = false,
    String reason = 'unspecified',
  }) async {
    debugPrint('[HOME] loadAll 开始 (force=$force, reason=$reason)');
    final epoch = ++_homeLoadEpoch;
    final isManualRefresh = force && reason == 'user-refresh';
    if (isManualRefresh) {
      _refreshEpoch++;
      if (!mounted || _disposed || epoch != _homeLoadEpoch) return;
    }
    if (reason == 'providers-changed' || reason == 'github-source-enabled') {
      _catalogFetchedAt.clear();
      _sessionUnavailableSources.clear();
      _aggregateRevision++;
      _liveProbeGen++;
      homeListCache.clear();
      if (mounted) {
        setState(() {
          _enabled = [];
          _unavailableHomeHint = null;
          _groups = [];
          _allGroups = [];
          _sectionItems.clear();
          _loadedBy.clear();
          _sectionErrors.clear();
          _failedSectionRequests.clear();
          _retryingSources.clear();
          _fingerprint = '';
          _loading = true;
          _error = null;
        });
      }
    }
    /*
     * ★★ 探针记录（task-41）—— 让 `reason` 变成**可运行时读取**的计数
     *
     * # 为什么不能靠 `debugPrint` 的文本捕获（我实测踩到）
     *
     * 我在测试里 `debugPrint = (m, {wrapWidth}) => log.add(m)`，
     * 结果 **计数恒为 0**，而日志**确实打印了**（原始输出里能看到）。
     * ⇒ 在 `flutter_test` 里覆盖 `debugPrint` **捕获不到**这些调用
     *   （binding 会在测试启动时接管/重置它）。
     * ★ 这是**第二个**独立的"日志判据失效"原因 ——
     *   第一个是"无核心时 loadAll 在 IPC 前就抛，日志打不出"。
     *   ⇒ 两个原因叠加，难怪 fix-autoscroll 的探针读数恒为 0。
     *
     * ⇒ 改成**运行时变量**记录：不依赖日志管线，直接读数组。
     *   ★ 这与"判据要同源"一致：我要测"loadAll 被谁调用了几次"，
     *     那就直接记**调用本身**，而不是它的副作用（一行日志）。
     *
     * ⚠️ 只在 debug 下记录（`kDebugMode`），release 构建**零开销**。
     *    测试跑在 debug 下 ⇒ 能读到。
     */
    if (kDebugMode) {
      debugLoadAllCalls.add((force: force, reason: reason));
    }
    /*
     * ★ 同时刷新「我的」版块
     *
     * 原版注释：
     * > 而首页内容是会变的：用户在设置页导入/停用了源、
     * > 「我的」三合一的收藏/追更/历史变了。
     *
     * ⚠️ 不 await —— 「我的」是独立数据平面，
     *    让它自己慢慢加载，不阻塞内容分区（那要 4 秒）。
     */
    if (reason != 'source-switch') {
      unawaited(_shelfKey.currentState?.load() ?? Future.value());
      if (HomeModeStore.current.value == HomeLayoutMode.cinema) {
        unawaited(_refreshCinemaHistory());
      }
    }
    unawaited(SourceOriginRegistry.refresh());
    var providersLoaded = false;
    try {
      // ① 无条件刷新源列表（见文件头注释 —— 这是修过的真 bug）
      final providers = await SourinApi.listProviders();
      if (!mounted || epoch != _homeLoadEpoch) return;
      providersLoaded = true;
      if (_providerListError) {
        setState(() {
          _providerListError = false;
          _error = null;
        });
      }
      debugPrint('[HOME] listProviders → ${providers.length} 个');
      final enabled = providers.where((p) => p.enabled).toList();
      /*
       * ★★★ 首页源条只显示**能给首页提供内容**的源（2026-10-01）
       *
       * # Owner 原话
       * > 然后直播源不能作为首页的,只能作为直播源显示在直播页
       *
       * # 为什么必须有这一步
       *
       * `enabled` 只回答了「用户要不要它」，没回答「它能不能给首页内容」。
       * 纯直播源（`vod == false`）的 `home()` 是默认实现 ⇒ 返回空 vec
       * ⇒ 用户在首页选中它以后**什么都看不到**，而源明明是启用的。
       * 判据与实测见 [providesHomeContent]。
       *
       * ⚠️ `_enabled` 从此装的是**过滤后**的列表 —— 下游两处都靠它：
       *    ① 源切换条（`SourceBar(sources: _enabled, …)`）
       *    ② `_currentSource` 的回退解析（见下面那段）
       * 两处必须**同源**：只改一处就会出现「条上没有它、
       * 当前源却还是它」的错配（那正是空态与解析打架的成因）。
       */
      final homeSources = homeSourceList(enabled);
      final visibleEnabled = enabled.where(
        (p) =>
            !p.hidden &&
            !isDemoProvider(p.id) &&
            p.id != kTvboxAggregateId &&
            p.kind != 'declarative',
      );
      final (String, String)? unavailableHomeHint =
          homeSources.isNotEmpty || visibleEnabled.isEmpty
          ? null
          : visibleEnabled.any((p) => providesHomeContent(p) && !p.working)
          ? ('已启用的首页内容源暂不可用', '源已声明不可用，可在设置中查看原因或更新配置')
          : ('已启用的源不提供首页内容', '在设置中启用支持首页内容的源');
      debugPrint(
        '[HOME] 已启用 → ${enabled.length} 个: '
        '${enabled.take(5).map((p) => p.id).join(", ")}',
      );
      debugPrint(
        '[HOME] 其中首页可用 → ${homeSources.length} 个'
        '（排除纯直播源 ${enabled.length - homeSources.length} 个：'
        '${enabled.where((p) => !providesHomeContent(p)).map((p) => p.id).join(", ")}）',
      );

      /*
       * 当前源的解析顺序（与原版 `store.activeHomeSource` 等价）：
       * ```text
       * ① 用户上次选的（_currentSource）—— 前提是它还在启用列表里
       * ② 否则取第一个启用的源（优雅回退，而不是白屏）
       * ```
       * ⚠️ 原版注释强调过：**上次选的那个源被停用/删掉了**时要优雅回退。
       */
      var current = _currentSource;
      /*
       * ⚠️ 这里判的是 `homeSources` 而**不是** `enabled`（2026-10-01）
       *
       * 边界：用户上次在首页选的正是某个纯直播源（比如 `iptv`），
       * 而它现在被过滤掉了。若这里仍按 `enabled` 判，`current` 会
       * **保持 `iptv` 不变** ⇒ 源条上没有它、`visible` 又取不到它的分区
       * ⇒ 页面停在空态，且 `UiPrefs` 里一直存着这个首页用不了的 id。
       * 按 `homeSources` 判 ⇒ 走「上次选的源不可用」那条既有回退路径，
       * 优雅落到第一个首页可用的源上，并落盘。
       *
       * 若 `homeSources` 为空（用户只启用了纯直播源）⇒ `current = ''`
       * ⇒ `visible` 为空 ⇒ 显示空态。这是**唯一自洽**的结果：
       * 首页确实一个可展示的源都没有。此时不会与解析打架 ——
       * 两者用的是同一个列表，不存在「有当前源但没内容」的中间态。
       * ✅ 空态文案已在 2026-10-15 修正：由 `_buildEmptyState()` **分情况**选，
       *    这种「启用了源但首页用不了」的情形不再说「还没有可用的内容源」。
       *    （原文案确实**是误导的** —— 用户明明启用了源。）
       *    ★ 这里刻意**不写行号** —— 本文件每次改动都会让行号漂，
       *      写死行号的注释必然过期（我自己这一轮就把空态从 :714
       *      推到了 :837）。引用**内容**比引用**位置**耐用。
       */
      final preferCatalogInCinema =
          HomeModeStore.current.value == HomeLayoutMode.cinema &&
          !_userSwitchedSourceThisSession;
      final needsRebind = current.isEmpty ||
          !homeSources.any((p) => p.id == current) ||
          _sessionUnavailableSources.contains(current) ||
          (preferCatalogInCinema &&
              homeSources.any(
                (p) =>
                    isCatalogOnlyProvider(p) &&
                    !_sessionUnavailableSources.contains(p.id),
              ) &&
              !homeSources.any(
                (p) => p.id == current && isCatalogOnlyProvider(p),
              ));
      if (needsRebind) {
        final picked = _pickPrimaryHomeSource(
          homeSources,
          preferred: current,
          excluded: _sessionUnavailableSources,
          preferCatalogInCinema: preferCatalogInCinema,
        );
        final currentInvalid =
            current.isEmpty || !homeSources.any((p) => p.id == current);
        current = picked;
        if (currentInvalid && !_sessionUnavailableSources.contains(_currentSource)) {
          UiPrefs.setHomeSource(current);
        }
      }

      // Source availability is local and must reach the screen before the
      // potentially slow home request. All-off never fetches or revives data.
      final sourcesChanged = !sourceBarSourcesEqual(_enabled, homeSources);
      if (homeSources.isNotEmpty &&
          (reason == 'initState' ||
              reason == 'providers-changed' ||
              reason == 'github-source-enabled' ||
              sourcesChanged)) {
        unawaited(
          homeListCache.pruneOrphanDiskFiles(homeSources.map((p) => p.id)),
        );
      }
      final clearHome =
          homeSources.isEmpty &&
          (_groups.isNotEmpty ||
              _allGroups.isNotEmpty ||
              _sectionItems.isNotEmpty ||
              _loadedBy.isNotEmpty ||
              _error != null ||
              _loading);
      if (sourcesChanged) {
        _catalogFetchedAt.clear();
        final allowed = homeSources.map((p) => p.id).toSet();
        _allGroups = _allGroups
            .where((g) => allowed.contains(g.provider))
            .toList();
      }
      if (current != _currentSource) {
        _groups = [];
        _fingerprint = _sourceFingerprint(current);
      }
      if (sourcesChanged ||
          current != _currentSource ||
          clearHome ||
          unavailableHomeHint != _unavailableHomeHint) {
        setState(() {
          _enabled = homeSources;
          _unavailableHomeHint = unavailableHomeHint;
          _currentSource = current;
          if (homeSources.isEmpty) {
            _groups = [];
            _allGroups = [];
            _sectionItems.clear();
            _loadedBy.clear();
            _sectionErrors.clear();
            _failedSectionRequests.clear();
            _retryingSources.clear();
            _loading = false;
            _error = null;
          }
        });
      }
      if (homeSources.isEmpty) return;

      /*
       * ② 首次进入才显示骨架屏
       *
       * 原版注释：
       * > 返回本页时若把 loading 置回 true，整个首页会**闪一下骨架**
       * > （内容明明还在内存里）。只在「没有任何数据」时才显示加载态。
       */
      /*
       * ★★★ task-11：整页刷新时也先亮缓存
       *
       * 这条路径覆盖「回首页 / 刷新 / 设置页改完源 / 用户下拉」——
       * 与 _switchSource 的命中判据**同源**（都用 homeListCache.take），
       * 所以不会出现「切源秒开、回首页还是要等」这种只修一半的状态。
       *
       * ⚠️ `_groups.isEmpty` 这个判据的方向**反了**：它是「没有骨架就不显示加载态」，
       *    而缓存命中意味着**数据已经在手上** ⇒ 同样不该显示加载态。
       *    ⇒ 改成 `_groups.isEmpty && cachedTop == null`。
       */
      final cachedTop = homeListCache.take(
        current,
        fingerprint: _fingerprint,
        now: DateTime.now(),
      );
      final cachedTopGroups = cachedTop == null
          ? const <ProviderGroup>[]
          : filterUpcomingHomeGroups(cachedTop.groups);
      final hasCachedSnapshot = cachedTop != null && cachedTopGroups.isNotEmpty;
      final wallNow = DateTime.now();
      final isCrossDaySnapshot =
          hasCachedSnapshot && cachedTop.isCrossDay(wallNow);
      final effectiveCrossDaySnapshot = hasCachedSnapshot &&
          (widget.catalogClock != null && !cachedTop.explicitCacheDate
              ? isCrossDaySnapshot
              : (widget.catalogClock != null
                  ? cachedTop.isCrossDay(widget.catalogClock!())
                  : isCrossDaySnapshot));
      final softRefreshWindow = _softRefreshIntervalFor(current);
      final cachedTopAge =
          hasCachedSnapshot ? wallNow.difference(cachedTop.at) : null;
      final snapshotSoftFresh =
          hasCachedSnapshot &&
          !effectiveCrossDaySnapshot &&
          cachedTopAge != null &&
          !cachedTopAge.isNegative &&
          cachedTopAge <= softRefreshWindow;
      final showSkeleton = _groups.isEmpty && !hasCachedSnapshot;
      if (hasCachedSnapshot && _groups.isEmpty) {
        debugPrint(
          '[HOME] 整页刷新前命中缓存（源=$current）：'
          '分区=${cachedTopGroups.length} 卡片=${cachedTop.cardCount} ⇒ 先画它',
        );
        if (mounted) {
          setState(() {
            // Publish both the section structure and its contents before the
            // metadata request. Items alone remain hidden behind the skeleton.
            // Local availability has already excluded disabled providers.
            _groups = cachedTopGroups;
            _sectionItems.addAll(cachedTop.items);
            _loading = false;
            _error = null;
            // ⚠️ 不动 `_loadedBy`：它是"这个 State 拉过"的事实，
            //    而快照是**上一个** State 拉的（见那个字段的说明）。
            //    这里要的都是"有没有数据可画"，`_sectionItems` 已经回答了。
          });
        }
      }
      final t0 = DateTime.now();
      final fetchedAt = _catalogFetchedAt[current];
      final catalogAge = fetchedAt == null
          ? null
          : _now().difference(fetchedAt);
      final reuseCatalog =
          !force &&
          !effectiveCrossDaySnapshot &&
          ((widget.catalogClock == null &&
                  snapshotSoftFresh &&
                  cachedTopGroups.isNotEmpty) ||
              ((reason == 'tab-switch' || reason == 'source-switch') &&
                  !sourcesChanged &&
                  _error == null &&
                  catalogAge != null &&
                  !catalogAge.isNegative &&
                  catalogAge <= kHomeCacheFreshFor));
      var catalogFetchFailed = false;
      final List<ProviderGroup> next;
      if (reuseCatalog) {
        final fromAll = _allGroups.where((g) => g.provider == current).toList();
        next = filterUpcomingHomeGroups(
          fromAll.isNotEmpty ? fromAll : cachedTopGroups,
        );
        if (fromAll.isEmpty && next.isNotEmpty) {
          _allGroups = [
            ..._allGroups.where((g) => g.provider != current),
            ...next,
          ];
        }
        _catalogFetchedAt.putIfAbsent(current, _now);
      } else {
        _catalogFetchedAt.remove(current);
        debugPrint('[HOME] 请求当前源目录（源=$current）');
        List<ProviderGroup> fetched;
        try {
          fetched = await SourinApi.getProviderHome(current);
        } catch (e) {
          if (!mounted || epoch != _homeLoadEpoch || current != _currentSource) {
            return;
          }
          if (hasCachedSnapshot) {
            debugPrint('[HOME] 源($current)目录刷新失败，保留现有缓存快照: $e');
            fetched = cachedTopGroups;
            catalogFetchFailed = true;
          } else {
            final fellBack = await _attemptAutoFallback(
              failedProvider: current,
              homeSources: homeSources,
              epoch: epoch,
            );
            if (fellBack) return;
            rethrow;
          }
        }
        if (!mounted || epoch != _homeLoadEpoch || current != _currentSource) {
          return;
        }
        next = filterUpcomingHomeGroups(
          fetched.where((g) => g.provider == current).toList(),
        );
        if (!catalogFetchFailed) {
          _catalogFetchedAt[current] = _now();
        }
        _allGroups = [
          ..._allGroups.where((g) => g.provider != current),
          ...next,
        ];
      }
      if (catalogFetchFailed) {
        if (mounted && _loading) setState(() => _loading = false);
        return;
      }
      debugPrint(
        '[HOME] 当前源目录${reuseCatalog ? "复用" : "返回"}（源=$current）：'
        '${next.length}个分组，耗时${DateTime.now().difference(t0).inMilliseconds}ms',
      );
      final fp = _sourceFingerprint(current);
      final changed =
          fp != _fingerprint ||
          _groups.any((g) => g.provider != current) ||
          (_groups.isEmpty && next.isNotEmpty);
      if (changed || _loading != showSkeleton || _error != null) {
        setState(() {
          if (changed) _groups = next;
          _loading = showSkeleton;
          _error = null;
        });
      }
      _fingerprint = fp;

      /*
       * ④ 区块内容按需刷新 + **只拉当前源**
       *
       * 已有数据 → 跳过；force → 全拉；只处理当前源的分区。
       *
       * ★★ task-11：加了一条**新鲜度闸**（recentlyFresh）
       *
       * # 为什么（不加它，用户点回首页的**那一刻**就会重新发一轮请求）
       *
       * ```text
       * 回首页 → _switchTo(home) → loadAll(force: false, reason: tab-switch)
       *   这条路径**本来就是设计成「要刷新」的**（原版 onActivated）——
       *   对「内容可能变了」是对的，但对着**刚刚缓存过 2 秒**的源就是纯浪费：
       *   用户点一下底栏 ⇒ 立刻重新发一轮 get_list。
       * ```
       * ⇒ 快照足够新（kHomeCacheFreshFor）时跳过补拉。
       * ⚠️ 这是**有意的权衡**，代价写清楚：这段时间内不会去对新的，
       *    而窗口只有 30 秒（用户手动下拉刷新**永远**是 force，不受它影响）。
       */
      final recent = homeListCache.take(
        current,
        fingerprint: _fingerprint,
        now: DateTime.now(),
      );
      final recentItems = recent?.items ?? const <String, List<MediaItem>>{};
      final nowForFresh = DateTime.now();
      final recentCrossDay =
          effectiveCrossDaySnapshot ||
          (recent != null &&
              (widget.catalogClock != null && recent.explicitCacheDate
                  ? recent.isCrossDay(_now())
                  : recent.isCrossDay(nowForFresh)));
      final recentAge =
          recent == null ? null : nowForFresh.difference(recent.at);
      final recentlyFresh =
          recent != null &&
          !recentCrossDay &&
          recentAge != null &&
          !recentAge.isNegative &&
          recentAge <=
              (reason == 'user-refresh'
                  ? kHomeCacheFreshFor
                  : softRefreshWindow);
      if (recentlyFresh) {
        debugPrint(
          '[HOME] 快照足够新（源=$current，存了 '
          '${recentAge.inSeconds}s）'
          ' ⇒ 仅复用已取得的区块，缺项仍需加载',
        );
      }

      final pendingTasks = <Future<void> Function()>[];
      final silentRefreshSections =
          <({String sectionId, SectionSource source})>[];
      for (final g in _groups) {
        if (current.isNotEmpty && g.provider != current) continue;
        for (final s in g.sections) {
          final key = '${g.provider}::${s.id}';
          final has = (_sectionItems[key]?.isNotEmpty) ?? false;
          _rememberItemsCovers(
            has ? _sectionItems[key]! : s.items,
            fallbackProvider: g.provider,
          );
          final tried = (_loadedBy[g.provider] ?? const <String>{}).contains(
            s.id,
          );
          /*
           * ⚠️ tried 参与判据是**必须**的：没有它，一个「拉过但确实是空」的区块
           *    会在**每一帧**都被算成「没拉过」⇒ 无限重拉（见 _loadedBy 的说明）。
           */
          final cachedSection = recentlyFresh && recentItems.containsKey(key);
          if (force) {
            pendingTasks.add(() => _loadSection(g.provider, s.id, s.source));
          } else if (!has && !tried && !cachedSection) {
            pendingTasks.add(() => _loadSection(g.provider, s.id, s.source));
          } else if (has &&
              (recentCrossDay || (!recentlyFresh && recent != null))) {
            silentRefreshSections.add((sectionId: s.id, source: s.source));
          }
        }
      }
      debugPrint(
        '[HOME] 待加载区块 ${pendingTasks.length} 个，后台静默刷新 ${silentRefreshSections.length} 个'
        '（当前源=$current）',
      );
      await _runWithConcurrencyLimit(
        pendingTasks,
        maxConcurrent:
            reason == 'user-refresh' ? 4 : kHomeBackgroundRefreshConcurrency,
      );
      if (!mounted || epoch != _homeLoadEpoch) return;
      debugPrint('[HOME] 全部区块加载完成');
      if (silentRefreshSections.isNotEmpty) {
        _scheduleSilentBackgroundRefresh(
          provider: current,
          epoch: epoch,
          sections: silentRefreshSections,
          rotateHeroOnComplete: recentCrossDay,
        );
      }
      if (isManualRefresh || (recentCrossDay && silentRefreshSections.isEmpty)) {
        _bumpHeroRotationEpoch();
      }

      if (mounted && _loading) setState(() => _loading = false);

      // 若当前源所有非 custom 有效分类均加载失败且无缓存条目，触发自动降级（豆瓣同时自动禁用）
      final currentVisibleGroups =
          _groups.where((g) => g.provider == current).toList();
      final nonCustomSections = [
        for (final g in currentVisibleGroups)
          for (final s in g.sections)
            if (s.source.type != 'custom') s,
      ];
      final anyRenderableItems = nonCustomSections.any(
        (s) => _itemsOf(current, s.id).isNotEmpty,
      );
      final allSectionsFailedOrEmpty = nonCustomSections.isEmpty ||
          (!anyRenderableItems &&
              nonCustomSections.every(
                (s) =>
                    _sectionErrors.containsKey('$current::${s.id}') ||
                    (_loadedBy[current]?.contains(s.id) ?? false),
              ));
      if (allSectionsFailedOrEmpty &&
          reason != 'source-switch' &&
          homeSources.length > 1) {
        final fellBack = await _attemptAutoFallback(
          failedProvider: current,
          homeSources: homeSources,
          epoch: epoch,
        );
        if (fellBack) return;
      }

      /*
       * ★ task-11：loadAll 换源时把视口复位到顶部
       *
       * # 为什么需要（缓存**放大**了这个问题）
       *
       * 冷加载时 `_loading = true` ⇒ 骨架屏高度很短 ⇒ `ScrollPosition`
       * 自动被钳到 0（反正没内容可滚）。而缓存命中时 `_loading = false`
       * 且**满屏内容**：用户上一次在 A 源滚到 3000，切到 B 源后
       * 视口**留在 3000** ⇒ 看到的是 B 源中段（甚至一片空白）。
       * 对用户来说这正是「切源没生效 / 又白屏了」。
       *
       * ⚠️ 只在**当前显示的源真的换了**时复位：同一个源的下拉刷新/后台刷新
       *    不该把用户正在看的位置顶掉（那是「刷新把页面弹回顶部」的老毛病）。
       */
      if (mounted && current != _shownSource) {
        _shownSource = current;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_scrollController.hasClients) return;
          _scrollController.jumpTo(0);
        });
      }

      /*
       * ★★★ task-11：把这一轮的结果存进缓存（stale-while-revalidate 的写入端）
       *
       * ⚠️ 必须放在 `await Future.wait(pending)` **之后** ——
       *    存早了会把「还没拉回来的空 items」当结果存进缓存，
       *    于是下次命中直接画出空轨道（看起来像「源里没内容」）。
       *
       * ⚠️ 存的是**当前源的子集 + 子集指纹**（见 _cacheSource）——
       *    命中判据与写入判据必须是同一个指纹，否则永不命中。
       */
      final skippedWriteOnFreshReuse =
          reuseCatalog &&
          pendingTasks.isEmpty &&
          silentRefreshSections.isEmpty;
      if (!skippedWriteOnFreshReuse &&
          (!recentCrossDay || silentRefreshSections.isEmpty)) {
        _cacheSource(current);
      }

      /*
       * ★ 渲染探针（2026-09-23）—— **不依赖屏幕**
       *
       * # 为什么必须有它
       *
       * 截图验证有个致命前提：屏幕得是亮的、会话得是解锁的。
       * 实测踩到过：机器锁屏后抓到的全是锁屏画面，多次截图 SHA256
       * 完全相同 —— 看起来极像「应用没渲染」，实际是验证手段失效。
       *
       * 所以把**真实渲染的数据量**打到 stdout。这个探针在锁屏下依然有效，
       * 而且比截图更能说明问题：
       * ```text
       * 截图只能看出「有没有内容」
       * 这个能看出「渲染了几个源 / 几个区块 / 几张卡片」
       * ```
       */
      var sections = 0;
      var cards = 0;
      for (final g in _groups) {
        if (_currentSource.isNotEmpty && g.provider != _currentSource) continue;
        for (final s in g.sections) {
          sections++;
          cards += _itemsOf(g.provider, s.id).length;
        }
      }
      /*
       * ⚠️ 这个探针报的是**首页可用**的源数，不是「一共启用了几个」
       *    （2026-10-01 明确语义，免得两个数被读成同一个）
       *
       * ```text
       * [HOME] 已启用 → N 个            ← 全部已启用（含纯直播源）
       * [HOME] 其中首页可用 → M 个      ← 过滤后
       * [HOME] 渲染完成: 启用源=M 个    ← ★ 本行 = M，与源条上药丸数一致
       * ```
       * 为什么让本行报 M：它是**渲染**探针（注释开头就写了
       * 「把真实渲染的数据量打到 stdout」），而源条现在渲染的正是
       * `_enabled` = M 个。报 N 会与源条上实际药丸数**对不上**。
       * N 没有丢 —— 上面那两行仍然完整打印。
       */
      debugPrint(
        '[HOME] 渲染完成: 启用源=${_enabled.length} 个'
        '（首页可用，已排除纯直播源）'
        '（当前=$_currentSource）'
        ' 分区=$sections 卡片=$cards 错误=${_error ?? "无"}',
      );

      /*
       * ★★★ task-6：首页直播条的**可用性探测**（Owner 第 8 条）
       *
       * # 为什么要在这里排、而不是在 build 里排
       *
       * ```text
       * build 每次重建都会跑（滚动、setState、主题变化…）
       *   ⇒ 排在这里等于"每帧都可能触发一次探测调度"
       * ```
       * 而 `loadAll` 是"页面数据刷新"的唯一入口
       *（initState / 下拉刷新 / 切源 / shell 通知）—— 与探测的
       * 生命周期**天然对齐**：内容刷新了，可用性跟着重判一次。
       *
       * ★ 只探**当前源**且该源真的声明了 `type:'custom'` 区块 ——
       *   实测（task-4）28 个源里只有 `srcl` 有这种区块，
       *   其余源在这里**零请求**（见下面 `hasCustom`）。
       *
       * ⚠️ **不 await**：直播条探测要发 8 个取流请求，
       *    await 会把"首页渲染完成"推迟到探测结束之后 ——
       *    而直播条是**次要内容**，不该拖慢首屏。
       *    结果回来后由 `_probeLiveStrip` 自己 setState 补画。
       */
      _maybeProbeLiveStrip();
    } catch (e) {
      final message = providersLoaded
          ? SourceFailure.fromError(e).safeSummary
          : '暂时无法读取本机的内容源列表，请重试。';
      debugPrint('[HOME] loadAll 失败：$message');
      if (mounted &&
          epoch == _homeLoadEpoch &&
          (_error != message || _loading)) {
        setState(() {
          _error = message;
          _providerListError = !providersLoaded;
          _loading = false;
        });
      }
    }
  }

  /// 加载一个首页区块
  ///
  /// # ★ 必须**同时支持 category 与 rank 两种来源**
  ///
  /// 原版注释：
  /// > 早先只处理 `category`，而 srca 的首页声明的是
  /// > `SectionSource::Rank`（「TV番组榜」「剧场番组榜」）——
  /// > 于是那两个区块永远显示「暂无内容」
  /// > （声明了却拉不到，是真实的半成品缺陷）。
  ///
  /// `custom` 型（直播条）不需要拉数据，模板里直接渲染固定频道，
  /// 故这里显式跳过而不是报错。
  Future<void> _loadSection(
    String provider,
    String sectionId,
    SectionSource src, {
    SourceConfigurationToken? retryConfiguration,
    void Function(bool? succeeded)? onOutcome,
    bool silentBackground = false,
  }) async {
    final key = '$provider::$sectionId';
    final revision = _aggregateRevision;
    final epoch = _homeLoadEpoch;
    final health = SourceHealthStore.instance;
    final configuration = retryConfiguration ?? health.captureConfiguration(provider);
    HealthLease? actualLease;
    var sawLease = false;
    var conflictingLease = false;
    void captureLease(HealthLease? lease) {
      if (sawLease &&
          (actualLease?.providerId != lease?.providerId ||
              actualLease?.configTag != lease?.configTag)) {
        conflictingLease = true;
      }
      actualLease = lease;
      sawLease = true;
    }

    bool ownsConfiguration() => configuration != null &&
        health.isConfigurationCurrent(configuration) &&
        sawLease && !conflictingLease && configuration.matchesLease(actualLease);
    bool mayPublish() => mounted && !_disposed &&
        revision == _aggregateRevision && epoch == _homeLoadEpoch &&
        (retryConfiguration == null || ownsConfiguration());
    bool? outcome;
    try {
      if (retryConfiguration != null &&
          (!health.isConfigurationCurrent(retryConfiguration) ||
              !retryConfiguration.retryAllowed)) return;
      final dateKey = formatHomeDateKey(_now());
      final rotationEpoch = _refreshEpoch;
      final watchedIds = <String>{
        for (final entry in _cinemaHistory) ...[
          if (entry.key.trim().isNotEmpty) entry.key.trim(),
          if (entry.nativeId.trim().isNotEmpty) entry.nativeId.trim(),
          if (entry.provider.trim().isNotEmpty &&
              entry.nativeId.trim().isNotEmpty)
            '${entry.provider.trim()}:${entry.nativeId.trim()}',
        ],
      };
      final watchedTitles = <String>{
        for (final entry in _cinemaHistory)
          if (entry.title.trim().isNotEmpty) entry.title.trim(),
      };
      final targetPage = homeSectionPageForEpoch(
        dateKey: dateKey,
        sectionId: '$provider::$sectionId',
        refreshEpoch: rotationEpoch,
      );
      final isCatalogRecommended =
          CatalogOnlyProviderStore.contains(provider) ||
          _enabled.any(
            (p) => p.id == provider && isCatalogOnlyProvider(p),
          );
      final effectiveTargetPage = isCatalogRecommended ? targetPage : 1;
      if (src.isCategory && src.categoryId != null) {
        final rawItems = await _fetchItemsWithPageFallback(
          targetPage: effectiveTargetPage,
          fetcher: (page) async => (await SourinApi.getList(
            provider,
            src.categoryId!,
            page: page,
            onHealthLease: captureLease,
          )).items,
        );
        final rotatedItems = isCatalogRecommended
            ? rotateHomeSectionItems(
                rawItems,
                dateKey: dateKey,
                sectionId: '$provider::$sectionId',
                refreshEpoch: rotationEpoch,
                watchedIds: watchedIds,
                watchedTitles: watchedTitles,
              )
            : rawItems;
        if (mayPublish()) {
          outcome = true;
          _rememberItemsCovers(rotatedItems, fallbackProvider: provider);
          setState(() {
            _sectionItems[key] = rotatedItems;
            _sectionErrors.remove(key);
            _failedSectionRequests.remove(key);
            // ★ task-11：**空结果也算"拉过"** —— 否则缓存命中后的后台刷新
            //   会把这个空区块判成"没拉过"，一帧一次地重拉（见 _loadedBy）。
            _markLoaded(provider, sectionId);
          });
        }
      } else if (src.isRank && src.rankId != null) {
        final rawItems = await _fetchItemsWithPageFallback(
          targetPage: effectiveTargetPage,
          fetcher: (page) async => (await SourinApi.getRank(
            provider,
            src.rankId!,
            page: page,
            onHealthLease: captureLease,
          )).items,
        );
        final rotatedItems = isCatalogRecommended
            ? rotateHomeSectionItems(
                rawItems,
                dateKey: dateKey,
                sectionId: '$provider::$sectionId',
                refreshEpoch: rotationEpoch,
                watchedIds: watchedIds,
                watchedTitles: watchedTitles,
              )
            : rawItems;
        if (mayPublish()) {
          outcome = true;
          _rememberItemsCovers(rotatedItems, fallbackProvider: provider);
          setState(() {
            _sectionItems[key] = rotatedItems;
            _sectionErrors.remove(key);
            _failedSectionRequests.remove(key);
            _markLoaded(provider, sectionId);
          });
        }
      }
      // 其它类型（custom / static / recent）由界面自行处理，无需预取
    } catch (e) {
      // Keep successful/cached sections visible. Transport failure is not an
      // empty catalog, and an old configuration may not restore its errors.
      final message = SourceFailure.fromError(e).safeSummary;
      debugPrint(
        '[HOME] 区块 $sectionId 加载失败'
        '${silentBackground ? "（后台静默刷新，保留旧缓存）" : "（静默隐藏空分类）"}: $message',
      );
      if (mayPublish()) {
        outcome = false;
        if (silentBackground && (_sectionItems[key]?.isNotEmpty ?? false)) {
          return;
        }
        setState(() {
          _sectionErrors[key] = message;
          if (ownsConfiguration()) {
            _failedSectionRequests[key] = _HomeFailedSection(
              provider: provider,
              sectionId: sectionId,
              source: src,
              configuration: configuration!,
              revision: revision,
              epoch: epoch,
            );
          } else {
            _failedSectionRequests.remove(key);
          }
        });
      }
    } finally {
      onOutcome?.call(outcome);
    }
  }

  Future<List<MediaItem>> _fetchItemsWithPageFallback({
    required int targetPage,
    required Future<List<MediaItem>> Function(int page) fetcher,
  }) async {
    if (targetPage <= 1) {
      return fetcher(1);
    }
    try {
      final items = await fetcher(targetPage);
      if (items.isNotEmpty) return items;
    } catch (_) {
      // 榜单条目不足一页时（如正在热映）分页可能报错或返回空，回退第 1 页兜底。
    }
    return fetcher(1);
  }

  /// A source card retries only concrete failed home requests already retained
  /// by this page. It never changes selection, source settings or the catalog.
  Future<HomeFailureRetryResult> retryFailedSectionsFromSourceCard(
    String provider,
  ) async {
    if (!mounted || _disposed || provider != _currentSource) {
      return const HomeFailureRetryResult(HomeFailureRetryStatus.unavailable);
    }
    if (_retryingSources.contains(provider) ||
        _manualRefreshes.contains(provider) || _loading) {
      return const HomeFailureRetryResult(HomeFailureRetryStatus.busy);
    }
    final revision = _aggregateRevision;
    final epoch = _homeLoadEpoch;
    final retained = _failedSectionRequests.entries.where((entry) =>
      entry.value.provider == provider && entry.value.revision == revision &&
      entry.value.epoch == epoch &&
      _sectionErrors.containsKey(entry.key)).map((entry) => entry.value).toList();
    if (retained.isEmpty) {
      return const HomeFailureRetryResult(HomeFailureRetryStatus.unavailable);
    }
    final health = SourceHealthStore.instance;
    bool isCurrent() => mounted && !_disposed && revision == _aggregateRevision &&
        epoch == _homeLoadEpoch && provider == _currentSource &&
        retained.every((request) =>
          health.isConfigurationCurrent(request.configuration) &&
          request.configuration.retryAllowed);
    setState(() => _retryingSources.add(provider));
    var attempted = 0;
    var succeeded = 0;
    var failed = 0;
    HomeFailureRetryResult result(HomeFailureRetryStatus status) =>
        HomeFailureRetryResult(status,
          attempted: attempted, succeeded: succeeded, failed: failed);
    try {
      final providers = await SourinApi.listProviders();
      if (!isCurrent()) return result(HomeFailureRetryStatus.stale);
      if (!homeSourceList(providers).any((p) => p.id == provider)) {
        return result(HomeFailureRetryStatus.unavailable);
      }
      for (final request in retained) {
        if (!isCurrent()) return result(HomeFailureRetryStatus.stale);
        final key = '$provider::${request.sectionId}';
        if (!_sectionErrors.containsKey(key) ||
            !identical(_failedSectionRequests[key], request)) {
          return result(HomeFailureRetryStatus.stale);
        }
        bool? outcome;
        attempted++;
        await _loadSection(
          provider, request.sectionId, request.source,
          retryConfiguration: request.configuration,
          onOutcome: (value) => outcome = value,
        );
        if (!isCurrent() || outcome == null) {
          return result(HomeFailureRetryStatus.stale);
        }
        if (outcome!) {
          succeeded++;
        } else {
          failed++;
        }
      }
      if (isCurrent()) _cacheSource(provider);
      return result(HomeFailureRetryStatus.completed);
    } catch (_) {
      return result(HomeFailureRetryStatus.failed);
    } finally {
      if (mounted && !_disposed && revision == _aggregateRevision) {
        setState(() => _retryingSources.remove(provider));
      }
    }
  }

  Future<void> _retryFailedSections(String provider) async {
    if (_retryingSources.contains(provider)) return;
    final revision = _aggregateRevision;
    final sections = (_allGroups.isEmpty ? _groups : _allGroups)
        .where((group) => group.provider == provider)
        .expand((group) => group.sections)
        .where(
          (section) => _sectionErrors.containsKey('$provider::${section.id}'),
        )
        .toList();
    if (sections.isEmpty) return;
    setState(() => _retryingSources.add(provider));
    try {
      await Future.wait(
        sections.map(
          (section) => _loadSection(provider, section.id, section.source),
        ),
      );
      if (mounted && revision == _aggregateRevision) _cacheSource(provider);
    } finally {
      if (mounted && revision == _aggregateRevision) {
        setState(() => _retryingSources.remove(provider));
      }
    }
  }

  List<MediaItem> _itemsOf(String provider, String sectionId) {
    final raw = _sectionItems['$provider::$sectionId'] ?? const <MediaItem>[];
    if (raw.isEmpty) return raw;
    final now = _now();
    var hasUpcoming = false;
    for (final item in raw) {
      if (isUpcomingMediaItem(item, now: now)) {
        hasUpcoming = true;
        break;
      }
    }
    if (!hasUpcoming) return raw;
    return raw
        .where((item) => !isUpcomingMediaItem(item, now: now))
        .toList(growable: false);
  }

  /// 标记「provider 的这个区块已经拉过」（**空结果也算**）
  void _markLoaded(String provider, String sectionId) {
    (_loadedBy[provider] ??= <String>{}).add(sectionId);
  }

  /// 该区块**有没有数据可画**
  ///
  /// ⚠️ 只看 `_sectionItems`，**不看** `_loadedBy` —— 两者回答的是不同问题：
  /// ```text
  /// _sectionItems 有内容吗 → "现在画得出来吗"  ⇒ 决定**切源那一刻要不要补拉**
  /// _loadedBy 拉过了吗     → "还要不要再试一次" ⇒ 决定**按需刷新要不要跳过**
  /// ```
  /// ★ 分开的理由：一个区块可能"拉过但确实是空的"（源那边没有内容）。
  ///   那时切源**不该**为它发请求（用户要的"不重拉"），
  ///   而按需刷新时也没必要再打一次（`_loadedBy` 让它跳过）。
  bool _hasItems(String provider, Section s) =>
      (_sectionItems['$provider::${s.id}']?.isNotEmpty) ?? false;

  /// Explicit probe prefetch uses the same per-provider API and section loader.
  /// It does not change the user's visible selection.
  Future<void> _ensureSections(String provider) async {
    if (!_enabled.any((p) => p.id == provider)) return;
    final revision = _aggregateRevision;
    final epoch = _homeLoadEpoch;
    var groups = _allGroups.where((g) => g.provider == provider).toList();
    if (groups.isEmpty) {
      groups = await SourinApi.getProviderHome(provider);
      if (!mounted ||
          revision != _aggregateRevision ||
          epoch != _homeLoadEpoch) {
        return;
      }
      groups = filterUpcomingHomeGroups(
        groups.where((g) => g.provider == provider).toList(),
      );
      _allGroups = [
        ..._allGroups.where((g) => g.provider != provider),
        ...groups,
      ];
      _catalogFetchedAt[provider] = (widget.catalogClock ?? DateTime.now)();
    }
    await Future.wait([
      for (final group in groups)
        for (final section in group.sections)
          if (!_hasItems(provider, section) &&
              !(_loadedBy[provider]?.contains(section.id) ?? false))
            _loadSection(provider, section.id, section.source),
    ]);
    if (mounted && revision == _aggregateRevision && epoch == _homeLoadEpoch) {
      _cacheSource(provider);
    }
  }

  /// 切源
  ///
  /// 同一页面内换源，**每个源各记各的滚动位置**
  ///（切走再切回来要回到原位置，不被别的源带跑）。
  void _switchSource(String id) {
    if (id == _currentSource || !_enabled.any((p) => p.id == id)) return;
    _userSwitchedSourceThisSession = true;
    _sessionUnavailableSources.remove(id);
    if (_scrollController.hasClients) {
      _railScroll[_currentSource] = _scrollController.offset;
    }
    // Invalidate immediately, before the local provider-list await in loadAll.
    ++_homeLoadEpoch;
    final fingerprint = _sourceFingerprint(id);
    final now = DateTime.now();
    final cached = homeListCache.take(
      id,
      fingerprint: fingerprint,
      now: now,
    );
    setState(() {
      _currentSource = id;
      _shownSource = id;
      _groups = filterUpcomingHomeGroups(
        cached?.groups ?? _allGroups.where((g) => g.provider == id).toList(),
      );
      if (cached != null) _sectionItems.addAll(cached.items);
      _fingerprint = fingerprint.isEmpty
          ? (cached?.fingerprint ?? '')
          : fingerprint;
      _loading = _groups.isEmpty;
      _error = null;
    });
    UiPrefs.setHomeSource(id);
    final stale =
        cached != null &&
        !cached.isCrossDay(now) &&
        now.difference(cached.at) > kHomeCacheFreshFor;
    unawaited(() async {
      await loadAll(force: stale, reason: 'source-switch');
      if (mounted && id == _currentSource && cached == null) _restoreScroll(id);
    }());
    _maybeProbeLiveStrip();
    _restoreScroll(id);
  }

  void _restoreScroll(String id) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || id != _currentSource || !_scrollController.hasClients) {
        return;
      }
      final target = _railScroll[id] ?? 0;
      _scrollController.jumpTo(
        target.clamp(0, _scrollController.position.maxScrollExtent),
      );
    });
  }

  /// Save successful content without renewing freshness after a failed refresh.
  void _cacheSource(String provider) {
    // ★ dispose 之后不再组装快照：State 已经没了，_groups/_sectionItems 的语义
    //   在这里不再保证（见 _disposed 的说明）。缓存里那一份保持不变即可。
    if (_disposed ||
        provider.isEmpty ||
        !_enabled.any((p) => p.id == provider)) {
      return;
    }
    final prefix = "$provider::";
    if (_sectionErrors.keys.any((key) => key.startsWith(prefix))) return;
    final mine = <String, List<MediaItem>>{};
    for (final e in _sectionItems.entries) {
      if (e.key.startsWith(prefix)) mine[e.key] = e.value;
    }
    final groups = (_allGroups.isEmpty ? _groups : _allGroups)
        .where((g) => g.provider == provider)
        .toList();
    if (groups.isEmpty) return;
    final now = DateTime.now();
    final cacheDateNow = widget.catalogClock?.call() ?? now;
    homeListCache.put(
      provider,
      HomeSnapshot(
        fingerprint: _sourceFingerprint(provider),
        groups: groups,
        items: mine,
        at: now,
        cacheDate: formatHomeDateKey(cacheDateNow),
      ),
    );
    debugPrint(
      "[HOME] 缓存写入（源=$provider）：分区=${groups.length} "
      "区块=${mine.length} 驻留=${homeListCache.length}/"
      "${homeListCache.maxEntries}",
    );
  }

  void _rememberItemCover(MediaItem item, {String? fallbackProvider}) {
    final cover = item.cover?.trim() ?? '';
    if (cover.isEmpty) return;
    final (rawProvider, nativeId) = _splitKey(item.id.trim());
    final effectiveProvider = rawProvider.isNotEmpty
        ? rawProvider
        : (item.provider?.trim().isNotEmpty == true
              ? item.provider!.trim()
              : (fallbackProvider?.trim().isNotEmpty == true
                    ? fallbackProvider!.trim()
                    : _currentSource.trim()));
    WorkCoverCache.remember(
      provider: effectiveProvider,
      id: nativeId,
      title: item.title,
      year: item.year,
      cover: cover,
    );
  }

  void _rememberItemsCovers(
    Iterable<MediaItem> items, {
    String? fallbackProvider,
  }) {
    for (final item in items) {
      _rememberItemCover(item, fallbackProvider: fallbackProvider);
    }
  }

  /// `srcl:abc` → (provider, id)
  (String, String) _splitKey(String key) {
    final i = key.indexOf(':');
    if (i < 0) return ('', key);
    return (key.substring(0, i), key.substring(i + 1));
  }

  void _openDetail(MediaItem item) {
    final (provider, id) = _splitKey(item.id);
    final effectiveProvider = provider.isNotEmpty
        ? provider
        : (item.provider?.trim().isNotEmpty == true
              ? item.provider!.trim()
              : _currentSource);
    _rememberItemCover(item, fallbackProvider: effectiveProvider);
    if (item.note?.trim() == '目录' && provider.isNotEmpty && id.isNotEmpty) {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => BrowsePage(
            provider: provider,
            categoryId: id,
            title: item.title,
            onOpenDetail: widget.onOpenDetail,
            isTv: widget.isTv,
            isDirectory: true,
          ),
        ),
      );
      return;
    }
    final manifest =
        _enabled.where((p) => p.id == effectiveProvider).firstOrNull;
    final isCatalog =
        CatalogOnlyProviderStore.contains(effectiveProvider) ||
        (manifest != null && isCatalogOnlyProvider(manifest));
    if (widget.onWorkTap != null) {
      final preferProvider = isCatalog ? null : effectiveProvider;
      final preferProviderName = preferProvider == null
          ? null
          : (manifest != null
                ? formatProviderDisplayName(
                    manifest.name,
                    providerId: manifest.id,
                  )
                : formatProviderDisplayName(
                    preferProvider,
                    providerId: preferProvider,
                  ));
      widget.onWorkTap!(
        item,
        preferProvider: preferProvider,
        preferProviderName: preferProviderName,
      );
      return;
    }
    if (isCatalog && widget.onDirectPlayCatalogItem != null) {
      widget.onDirectPlayCatalogItem!(item);
      return;
    }
    widget.onOpenDetail?.openWork(effectiveProvider, id, item.title);
  }

  void _openCinemaDetail(MediaItem item) {
    final (provider, id) = _splitKey(item.id);
    final effectiveProvider = provider.isNotEmpty
        ? provider
        : (item.provider?.trim().isNotEmpty == true
              ? item.provider!.trim()
              : _currentSource);
    _rememberItemCover(item, fallbackProvider: effectiveProvider);
    final manifest =
        _enabled.where((p) => p.id == effectiveProvider).firstOrNull;
    final isCatalog =
        CatalogOnlyProviderStore.contains(effectiveProvider) ||
        (manifest != null && isCatalogOnlyProvider(manifest));
    if (widget.onPickSourceAndPlay != null) {
      final preferProvider = isCatalog ? null : effectiveProvider;
      final preferProviderName = preferProvider == null
          ? null
          : (manifest != null
                ? formatProviderDisplayName(
                    manifest.name,
                    providerId: manifest.id,
                  )
                : formatProviderDisplayName(
                    preferProvider,
                    providerId: preferProvider,
                  ));
      widget.onPickSourceAndPlay!(
        item,
        preferProvider: preferProvider,
        preferProviderName: preferProviderName,
      );
      return;
    }
    _openCinemaPickSource(item);
  }

  void _openCinemaPickSource(MediaItem item) {
    final (provider, id) = _splitKey(item.id);
    final effectiveProvider = provider.isNotEmpty
        ? provider
        : (item.provider?.trim().isNotEmpty == true
              ? item.provider!.trim()
              : _currentSource);
    _rememberItemCover(item, fallbackProvider: effectiveProvider);
    if (item.note?.trim() == '目录' && provider.isNotEmpty && id.isNotEmpty) {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => BrowsePage(
            provider: provider,
            categoryId: id,
            title: item.title,
            onOpenDetail: widget.onOpenDetail,
            isTv: widget.isTv,
            isDirectory: true,
          ),
        ),
      );
      return;
    }
    final manifest =
        _enabled.where((p) => p.id == effectiveProvider).firstOrNull;
    final isCatalog =
        CatalogOnlyProviderStore.contains(effectiveProvider) ||
        (manifest != null && isCatalogOnlyProvider(manifest));
    if (widget.onWorkTap != null) {
      final preferProvider = isCatalog ? null : effectiveProvider;
      final preferProviderName = preferProvider == null
          ? null
          : (manifest != null
                ? formatProviderDisplayName(
                    manifest.name,
                    providerId: manifest.id,
                  )
                : formatProviderDisplayName(
                    preferProvider,
                    providerId: preferProvider,
                  ));
      widget.onWorkTap!(
        item,
        preferProvider: preferProvider,
        preferProviderName: preferProviderName,
      );
      return;
    }
    if (widget.onPickSourceAndPlay != null) {
      final preferProvider = isCatalog ? null : effectiveProvider;
      final preferProviderName = preferProvider == null
          ? null
          : (manifest != null
                ? formatProviderDisplayName(
                    manifest.name,
                    providerId: manifest.id,
                  )
                : formatProviderDisplayName(
                    preferProvider,
                    providerId: preferProvider,
                  ));
      widget.onPickSourceAndPlay!(
        item,
        preferProvider: preferProvider,
        preferProviderName: preferProviderName,
      );
      return;
    }
    if (isCatalog && widget.onDirectPlayCatalogItem != null) {
      widget.onDirectPlayCatalogItem!(item);
      return;
    }
    widget.onOpenDetail?.openWork(effectiveProvider, id, item.title);
  }

  Future<void> _refreshCinemaHistory() async {
    List<Favorite>? allFavs;
    List<HistoryEntry>? historyEntries;
    await Future.wait([
      () async {
        try {
          allFavs = await SourinApi.listFavorites();
        } catch (_) {
          allFavs = null;
        }
      }(),
      () async {
        try {
          historyEntries = await SourinApi.listHistory(limit: 50);
        } catch (_) {
          historyEntries = null;
        }
      }(),
    ]);
    if (!mounted || _disposed) return;
    if (allFavs == null && historyEntries == null) return;
    setState(() {
      if (allFavs != null) {
        final active = allFavs!.where((f) => !f.deleted).toList(growable: false);
        _cinemaFollowing = active
            .where((f) => f.following)
            .toList(growable: false);
        _cinemaFavorites = active
            .where((f) => f.favorited)
            .toList(growable: false);
      }
      if (historyEntries != null) {
        _cinemaHistory = historyEntries!;
      }
    });
  }

  bool get _isTvMode => widget.isTv || Device.isTv;

  HomeLayoutMode _resolveEffectiveHomeMode() {
    if (_isTvMode && UiPrefs.get(UiPrefs.homeModeKey) == null) {
      return HomeLayoutMode.cinema;
    }
    return HomeModeStore.current.value;
  }

  void _openSourceManagement(BuildContext context) {
    final customHandler = widget.onManageSources;
    if (customHandler != null) {
      customHandler();
      return;
    }
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => SettingsPage(
          isTv: _isTvMode,
          onProvidersChanged: () =>
              unawaited(loadAll(force: true, reason: 'tv-empty-guide')),
        ),
      ),
    );
  }

  Widget _buildHomeModeMenuButton(BuildContext context) {
    final mode = _resolveEffectiveHomeMode();
    final isTvMode = _isTvMode;
    final colors = Theme.of(context).colorScheme;
    final menuButton = AppMenuButton<HomeLayoutMode>(
      key: const ValueKey<String>('home-mode-switch-button'),
      tooltip: '首页模式：${mode.label}',
      icon: AppIcons.tune,
      iconSize: 18,
      showFocusBorder: isTvMode,
      subtleCircle: !isTvMode,
      items: [
        for (final m in HomeLayoutMode.values)
          AppMenuItem<HomeLayoutMode>(
            value: m,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 18,
                  child: m == mode
                      ? Icon(AppIcons.check, size: 15, color: colors.primary)
                      : null,
                ),
                const SizedBox(width: Sp.x1),
                Text(
                  m.label,
                  style: TextStyle(
                    fontSize: FontSizes.sm,
                    fontWeight: m == mode
                        ? FontWeights.semibold
                        : FontWeights.regular,
                    color: m == mode ? colors.primary : colors.onSurface,
                    letterSpacing: 0,
                  ),
                ),
              ],
            ),
          ),
      ],
      onSelected: HomeModeStore.set,
    );
    if (!isTvMode) return menuButton;
    return TvFocusSurface(
      borderRadius: Radii.rFull,
      focusScale: 1.08,
      child: menuButton,
    );
  }

  /// ★★ task-11 探针：当前**已经建到树上**的卡片元素数（用户真能看到的那些）
  ///
  /// # 为什么它和 debugHomeReadout.cards 是两个不同的数，且两个都要
  ///
  /// ```text
  /// debugHomeReadout.cards  = 这一帧**有数据**的卡片数（状态层）
  /// debugBuiltCards         = 其中**已经真的 build 出元素**的（渲染层）
  /// ```
  /// 只看前者可能被「数据在但没渲染」骗过（懒加载、布局异常、可见性闸）；
  /// 只看后者则分不清「没数据」与「没滚到」。两个一起看才能说「用户看到了」。
  ///
  /// ⚠️ `visitChildElements` 会触发**按需 build**（这正是我们要的：
  ///    它量的就是「如果现在要画，能画出来几张」），且不会改任何状态。
  @visibleForTesting
  int get debugBuiltCards {
    var n = 0;
    void walk(Element e) {
      if (e.widget is PosterCard) n++;
      e.visitChildElements(walk);
    }

    final el = context as Element;
    el.visitChildElements(walk);
    return n;
  }

  /// 空态：文案由顶层纯函数 [emptyStateText] 决定（便于单测直接覆盖）
  Widget _buildEmptyState() {
    final hint = _unavailableHomeHint;
    if (_enabled.isEmpty && _isTvMode) {
      return TvEmptySourceGuide(
        title: hint?.$1 ?? '还没有可用的内容源',
        subtitle: hint?.$2 ?? '用手机扫码进入局域网遥控页，直接推送 TVBox 或直播源链接即可开看',
        onRefreshSources: () => loadAll(force: true, reason: 'tv-empty-guide'),
        onManageSources: () => _openSourceManagement(context),
      );
    }
    if (_enabled.isEmpty && hint != null) {
      return _EmptyState(
        icon: AppIcons.inbox_outlined,
        title: hint.$1,
        desc: hint.$2,
      );
    }
    final (title, desc, noSourceAtAll) = emptyStateText(
      enabled: _enabled,
      current: _currentSource,
    );
    if (noSourceAtAll && _isTvMode) {
      return TvEmptySourceGuide(
        title: title,
        onRefreshSources: () => loadAll(force: true, reason: 'tv-empty-guide'),
        onManageSources: () => _openSourceManagement(context),
      );
    }
    return _EmptyState(
      icon: noSourceAtAll ? AppIcons.movie_outlined : AppIcons.inbox_outlined,
      title: title,
      desc: desc,
    );
  }

  @override
  Widget build(BuildContext context) {
    /*
     * ══════════════════════════════════════════════════════════════════
     * ★ T6 webHome 双模式接入点（唯一）
     * ══════════════════════════════════════════════════════════════════
     *
     * 判据收口在 `WebHomeController.showWebHome`（启用 + 未回退 + HTML
     * 非空）。命中时整页交给 HTML 首页 —— 回调复用 shell 传进来的
     * onOpenDetail / onOpenLive（与原生卡片同一去路，不另造导航）。
     *
     * # 为什么在 build 顶部而不是包一层
     * 原生分支零改动（下面的 RefreshIndicator 原样）—— HTML 模式出任何
     * 问题，回退路径就是"不再命中这个 if"，原生首页一行没动。
     */
    if (WebHomeController.instance.showWebHome) {
      return WebHomePage(
        key: ValueKey<String>(
          '${WebHomeController.instance.activeId}:${WebHomeController.instance.html.hashCode}',
        ),
        onOpenDetail: widget.onOpenDetail,
        onOpenLive: widget.onOpenLive,
        onBackToNative: () =>
            WebHomeController.instance.backToNativeForThisSession(),
      );
    }

    final visible = _groups.where((g) => g.provider == _currentSource).toList();
    // 单分类 403/失败无缓存时静默隐藏该分类；同时统一过滤未上映/即将上映分区。
    final renderableGroups = <ProviderGroup>[
      for (final group in visible)
        ProviderGroup(
          provider: group.provider,
          providerName: group.providerName,
          sections: [
            for (final section in group.sections)
              if (!isUpcomingHomeSection(section) &&
                  (!_sectionErrors.containsKey(
                        '${group.provider}::${section.id}',
                      ) ||
                      _itemsOf(group.provider, section.id).isNotEmpty))
                section,
          ],
        ),
    ].where((g) => g.sections.isNotEmpty).toList();
    final hasVisibleSections = renderableGroups.isNotEmpty;

    final homeMode = _resolveEffectiveHomeMode();
    if (homeMode == HomeLayoutMode.cinema) {
      Widget? errorBanner;
      if (!_loading && _error != null && _providerListError) {
        errorBanner = _SourceFailureCard(
          count: 0,
          title: hasVisibleSections
              ? '正在显示上次内容，内容源列表读取失败'
              : '内容源列表读取失败',
          message: _error!,
          retrying: _manualRefreshes.contains(_currentSource),
          onRetry: _refreshCurrentSource,
        );
      }
      final showEmpty = !_loading && !hasVisibleSections && errorBanner == null;
      return HomeCinemaView(
        enabledSources: _enabled,
        currentSource: _currentSource,
        groups: renderableGroups,
        itemsOf: _itemsOf,
        isSectionLoading: (provider, sectionId) =>
            !_sectionItems.containsKey('$provider::$sectionId') &&
            !(_loadedBy[provider]?.contains(sectionId) ?? false),
        onSelectSource: _switchSource,
        onRefresh: _refreshCurrentSource,
        onPickSourceAndPlay: _openCinemaPickSource,
        onOpenHeroDetail: _openCinemaDetail,
        fetchHeroBackdrop: widget.fetchHeroBackdrop,
        followingItems: _cinemaFollowing,
        favoriteItems: _cinemaFavorites,
        watchHistory: _cinemaHistory,
        clock: widget.catalogClock,
        refreshEpoch: _heroRotationEpoch,
        discoveryNotice: SourceDiscoveryEntry(
          noticeOnly: true,
          onSourcesChanged: () =>
              loadAll(force: true, reason: 'github-source-enabled'),
        ),
        myShelf: PosterRetryScope(
          token: (_currentSource, _coverRefreshEpoch),
          child: MyShelf(
            key: _shelfKey,
            compact: true,
            isTv: widget.isTv,
            onPlay: widget.onShelfPlay,
            onOpenDetail: widget.onOpenDetail,
            onOpenProgressDetail: widget.onOpenProgressDetail,
            onOpenLocalHistory: widget.onOpenLocalHistory,
            onSeeAll: widget.onSeeAllShelf,
          ),
        ),
        onBrowse: widget.onBrowse,
        modeSwitchButton: _buildHomeModeMenuButton(context),
        refreshing: _manualRefreshes.contains(_currentSource),
        loading: _loading,
        errorBanner: errorBanner,
        emptyState: showEmpty ? _buildEmptyState() : null,
        isTv: _isTvMode,
        scrollController: _scrollController,
      );
    }

    /*
     * ══════════════════════════════════════════════════════════════════
     * ★★★ 从 `ListView` 改成 `CustomScrollView`（2026-09-24 用户要求 sticky）
     * ══════════════════════════════════════════════════════════════════
     *
     * 用户原话：
     * > 这个源切换,随着页面滚动也没有媳妇(吸附)在顶部
     *
     * # 为什么要换 widget（不能用 ListView 做到）
     *
     * ```text
     * ListView          → 所有子项都是**平级**的，没有一个能"钉住"
     * CustomScrollView  → 子项是 **sliver**，而
     *                     `SliverPersistentHeader(pinned: true)`
     *                     正是"滚到顶就钉住"的标准做法
     * ```
     * 原版是 CSS `position: sticky` —— `SliverPersistentHeader` 是
     * Flutter 里语义完全对应的东西。
     *
     * # 层级（与原版一致）
     *
     * ```text
     * CustomScrollView
     *  ├ SliverToBoxAdapter  错误条（可选）
     *  ├ SliverToBoxAdapter  「我的」
     *  ├ SliverPersistentHeader(pinned) ← ★ 源条吸附
     *  ├ SliverToBoxAdapter  骨架 / 空状态
     *  └ SliverList          内容分区
     * ```
     *
     * ⚠️ `padding` 的处理变了：`ListView(padding:)` 现在要拆开——
     *    顶部内边距放进第一个 sliver、底部放进最后一个。
     *    直接丢掉的话顶部会贴着标题栏、底部会被悬浮底栏盖住。
     */
    return ui.RefreshIndicator(
      // 用户手动刷新 → force 全拉（原版的刷新语义）
      onRefresh: _refreshCurrentSource,
      /*
       * ★★★ 2026-10-03【内容带】补上原版 `.container` 那一层（**本页唯一缺的层**）
       *
       * # 原版长什么样（`src/design/base.css:549-554`）
       * ```text
       * .container { width:100%; max-width:var(--content-max-w); margin:0 auto;
       *              padding: 0 var(--sp-6) }
       * 窄档       { padding: 0 var(--sp-4) }
       * TV 档      { max-width:none; padding: max(var(--sp-6), var(--tv-safe-x)) }  --tv-safe-x = 5vw
       * ```
       * 原版 7 个视图的根**都是** `div.container`（`HomeView.vue:348` 等）⇒ 首页本来就有这层。
       *
       * # 为什么必须用**外层 `Padding`**（不是 `Center` / `ConstrainedBox`）
       * 见 `lib/ui/tokens.dart:364-380`：`Center` 给子件的是 **loose** 约束，
       * `RenderViewport.sizedByParent == true` 取 `constraints.biggest` ⇒ 视口仍是整窗宽 ⇒ 空操作。
       * `Padding` 先把 maxWidth 减掉 2*side 再传下去 ⇒ 视口真的变窄。
       * 而 `CustomScrollView` **没有** `padding:` 参数（SDK `scroll_view.dart:722-747` 只有 `slivers:`）
       * ⇒ 只能用外层 `Padding`（browse/search 两页同形，见 `browse_page.dart:445`）。
       *
       * # 判据（真浏览器权威读数，`.probe/_m4_readings.txt`）
       * ```text
       * TV 逻辑 960 : 容器 padL = max(24, 960×5%) = 48  ⇒ 分区卡左沿 48+24 = 72  dp = 144 px
       * 桌面 1904   : 容器 padL = 24，居中 (1904−1440)/2 = 232 ⇒ 分区卡左沿 280
       * 窄档 500    : 容器 padL = 16 ⇒ 分区卡左沿 32
       * ```
       *
       * ★ 上表是**原版**读数。★ 2026-10-04 起我们不再封顶 1440
       *   ⇒ 桌面 1904 的居中偏移 232 变成 **0**，分区卡左沿 = 24+24 = **48**
       *   （TV / 窄档两档本来就没有居中那一步，读数不变）。
       *
       * ⚠️ 本页此前**只有** 24 dp 那**一层**（子件各自写死 `AppMetrics.contentPadding` 扮演
       *    `.container`）⇒ TV 实测内容左边界只有 **48 px**，而搜索页是 96 px
       *    （`.probe/layout-dev/g-00-boot.png` vs `tv1-d-results.png`，同设备同会话）。
       *    ⇒ 首页当时是**侵入了 TV 5vw 安全区**的，本次一并消掉这个不一致。
       *
       * ⚠️ `sideInsetForWindow` 在 TV 档返回 0（`tokens.dart:357-362`），这是**对的**：
       *    原版 TV 的 `max-width: none` ⇒ 没有居中那一步，只有 5vw 内边距。
       *    所以 TV 的容器层 = `0 + max(24, 5%×band)`，逐位等于 `max(var(--sp-6), --tv-safe-x)`。
       */
      // HTML 配置入口移至设置页；保留内容的既有布局约束。
      child: Stack(
        children: [
          Positioned.fill(
            child: Padding(
              padding: Layout.horizontalInsetOf(context),
              child: CustomScrollView(
                clipBehavior: Clip.antiAlias,
                controller: _scrollController,
                slivers: [
                  // ── 顶部内边距（原来是 ListView.padding.top）──
                  const SliverToBoxAdapter(
                    child: SizedBox(height: AppMetrics.homeTopPadding),
                  ),

                  /*
           * ★★★ 「我的」三合一版块（收藏 / 追更 / 历史）
           *
           * 原版注释解释了为什么合成一个版块：
           * > 这三者都是「用户自己的数据」（独立平面），且**高度重叠**
           * > —— 同一部番可能同时出现在收藏和历史里。分成三个横排
           * > 区块会让首页变成一长条重复内容，故用 **tabs 切换**。
           *
           * ⚠️ 放在 SourceBar **之前**（原版也是这个顺序）——
           *    原版注释：
           *    > 它管的是**下面的内容区显示哪个源**，
           *    > 所以「我的」在前、源切换条在后。
           */
                  SliverToBoxAdapter(
                    child: SourceDiscoveryEntry(
                      noticeOnly: true,
                      onSourcesChanged: () =>
                          loadAll(force: true, reason: 'github-source-enabled'),
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: PosterRetryScope(
                      token: (_currentSource, _coverRefreshEpoch),
                      child: MyShelf(
                        key: _shelfKey,
                        compact: true,
                        isTv: widget.isTv,
                        onPlay: widget.onShelfPlay,
                        onOpenDetail: widget.onOpenDetail,
                        onOpenProgressDetail: widget.onOpenProgressDetail,
                        onOpenLocalHistory: widget.onOpenLocalHistory,
                        // ★ task-65：「查看更多」→ 交给 shell 切 tab
                        onSeeAll: widget.onSeeAllShelf,
                      ),
                    ),
                  ),
                  const SliverToBoxAdapter(child: SizedBox(height: Sp.x6)),

                  // ── 经典模式顶部吸附全源切换条（豆瓣启用时首位、禁用即消失）──
                  SliverPersistentHeader(
                    pinned: true,
                    delegate: _StickySourceBar(
                      visibleCount: visibleSourceList(_enabled).length,
                      child: SourceBar(
                        key: sourceBarKey,
                        sources: _enabled,
                        current: _currentSource,
                        onSelect: _switchSource,
                      ),
                      refreshing: _manualRefreshes.contains(_currentSource),
                      onRefresh: _currentSource.isEmpty
                          ? null
                          : _refreshCurrentSource,
                      modeSwitchButton: _buildHomeModeMenuButton(context),
                      homeMode: homeMode,
                    ),
                  ),

                  // Loading keeps the source rail interactive; real content
                  // retains the existing sliver fade and lazy section layout.
                  if (!_loading && _error != null && _providerListError)
                    SliverToBoxAdapter(
                      child: _SourceFailureCard(
                        count: 0,
                        title: hasVisibleSections
                            ? '正在显示上次内容，内容源列表读取失败'
                            : '内容源列表读取失败',
                        message: _error!,
                        retrying: _manualRefreshes.contains(_currentSource),
                        onRetry: _refreshCurrentSource,
                      ),
                    ),
                  if (_loading)
                    const SliverFillRemaining(
                      hasScrollBody: false,
                      child: Center(child: AppLoading()),
                    ),

                  // ── 空状态（★ 淡入）──
                  if (!_loading &&
                      !hasVisibleSections &&
                      !_providerListError)
                    FadeInSliver(
                      sliver: SliverToBoxAdapter(child: _buildEmptyState()),
                    ),

                  // ── 内容分区（只渲染当前源；★ 淡入）──
                  if (!_loading)
                    FadeInSliver(
                      sliver: PosterRetryScope(
                        token: (_currentSource, _coverRefreshEpoch),
                        child: SliverList(
                        delegate: SliverChildListDelegate([
                          for (final g in renderableGroups)
                            for (final s in g.sections)
                              _SectionBlock(
                                  aggregateRevision: _aggregateRevision,
                                  provider: g.provider,
                                  section: s,
                                  items: _itemsOf(g.provider, s.id),
                                  loading:
                                      (s.source.isCategory ||
                                          s.source.isRank) &&
                                      !_sectionItems.containsKey(
                                        '${g.provider}::${s.id}',
                                      ) &&
                                      !(_loadedBy[g.provider]?.contains(s.id) ??
                                          false),
                                  onOpenDetail: _openDetail,
                                  onOpenLive: widget.onOpenLive,
                                  onBrowse: widget.onBrowse,
                                  /*
                         * ★ task-6：把"**过闸后的名单**"和"记录读数"交给区块。
                         *
                         * # 为什么闸在这里过（而不是在 build 里算好）
                         *
                         * 闸的键是 `(provider, channelId)` —— 这里的
                         * `g.provider` 就是**这个区块自己的源**，
                         * 两者天然对齐，不会串台。
                         *
                         * # 为什么 `custom` 型才过闸
                         *
                         * `custom` 是"区块内容由界面自己画"的类型
                         *（实测只有 `srcl` 的「正在直播」用了它，
                         * 见 `srcl.js:391`）⇒ 只有它才需要直播条的判定；
                         * 其它类型的区块传空名单，不产生任何请求/查询。
                         */
                                  liveStrip: s.source.type == 'custom'
                                      ? _liveStripGate(g.provider)
                                      : const <({String id, String name})>[],
                                  onLiveStripRendered: _recordLiveStrip,
                                  /*
                         * ★★★ N9：给聚合渠道条的**按渠道取数**通道。
                         *
                         * 只对渠道条那一条区块有意义（其余区块拿到也用不上）——
                         * 传的是首页那两个私有读写的**包装**，不是新状态，
                         * 所以渠道条拉回来的内容跟普通区块走同一份
                         * `_sectionItems`（卡片渲染 / 缓存 / 命中判据**同源**）。
                         */
                                  itemsOf: _itemsOf,
                                  loadSectionItems: (sec) => _loadSection(
                                    g.provider,
                                    sec.id,
                                    sec.source,
                                  ),
                                  isTv: widget.isTv,
                                ),
                        ]),
                        ),
                      ),
                    ),

                  // ── 底部内边距（原来是 ListView.padding.bottom）──
                  // ★ 页面级留白只在这里放一次（Sp.bottomBarInset = 90dp，给悬浮底栏让位）；
                  //   分区自己的间距走 _SectionBlock 里的 Sp.x8。
                  // ⚠️ 这里**不能**加 `const`：`Sp.bottomBarInset` 是 getter
                  //   （`tokens.dart:73 static double get bottomBarInset => Device.isTv ? 110 : 90;`），
                  //   带 getter 就不是常量表达式 ⇒ `flutter build` 的 kernel_snapshot 阶段直接报
                  //   "The invocation of 'bottomBarInset' is not allowed in a constant expression"。
                  //   （同类警告见 search_page.dart:632 / live_page.dart:1588 / settings_page.dart:3203）
                  SliverToBoxAdapter(
                    child: SizedBox(height: Sp.bottomBarInset),
                  ),
                ],
              ),
            ), // ← 内容带那层 Padding 的收口（见上面那段长注释）
          ), // Positioned.fill
        ],
      ),
    );
  }
}

/// 源条的 GlobalKey —— 让 `SliverPersistentHeader` 重建时**保住 State**
///
/// # 为什么必须有（2026-09-24 踩到的坑）
///
/// `SliverPersistentHeaderDelegate.build()` 会在滚动时被**反复调用**。
/// 每次调用都 `new SourceBar(...)` —— 如果**没有 key**：
/// ```text
/// Flutter 比对 widget 树 → runtimeType 相同 → 复用 Element
/// ```
/// 通常能保住 State，但 `SliverPersistentHeader` 在 pinned 状态切换时
/// 会**重建整棵子树**，State 丢失后：
/// ```text
/// · ScrollController 重新创建 → 滚动位置归零
/// · 用户滚到第 10 个源，一滚动全跳回第 1 个
/// ```
/// 显式给 GlobalKey 让 Flutter **跨位置**保持同一个 Element，
/// 这是唯一可靠的保证。
final sourceBarKey = GlobalKey();

/// 「吸附在顶部」的源条 sliver
class _StickySourceBar extends SliverPersistentHeaderDelegate {
  _StickySourceBar({
    required this.child,
    required this.visibleCount,
    this.refreshing = false,
    this.onRefresh,
    this.modeSwitchButton,
    this.homeMode = HomeLayoutMode.classic,
  });

  final SourceBar child;
  final bool refreshing;
  final VoidCallback? onRefresh;
  final Widget? modeSwitchButton;
  final HomeLayoutMode homeMode;

  /// ★★★ 本次实际使用的 extent（见 [extentFor]）
  late final double _extentNow = extentFor(visibleCount);

  /// 源条**可见的**源数（调用方按 `SourceBar` 的同一判据算好传进来）
  final int visibleCount;

  /// ★★★ 源条此刻真的占多高（而不是恒定 60）
  ///
  /// # 为什么不能恒定（实测到的真崩溃，Owner「很多地方我都感觉卡卡的」之一）
  ///
  /// `RenderSliverPinnedPersistentHeader.performLayout`（SDK
  /// `rendering/sliver_persistent_header.dart:420-444`）算的是：
  ///
  /// ```dart
  /// layoutChild(...);                       // 子件按 maxExtent 布局
  /// layoutExtent = clamp(maxExtent - scrollOffset, 0, remainingPaint);
  /// paintExtent  = min(childExtent, remainingPaint);   // ★ 读子件的真实高度
  /// ```
  ///
  /// `layoutExtent` 用的���**我们报的** `maxExtent`，`paintExtent` 用的是
  /// **子件实测的** `childExtent`。两者一旦不一致就炸：
  ///
  /// ```text
  /// SliverGeometry is not valid: The "layoutExtent" exceeds the "paintExtent".
  /// The paintExtent is 16.0, but the layoutExtent is 60.0.
  /// ```
  ///
  /// # 16.0 是怎么来的（探针实测，`test/t1009_sliver_probe_test.dart`）
  ///
  /// ⚠️ 这段是**改判前的成因**，保留它是为了让后人知道 16 这个数从哪来
  ///    —— 但它描述的形态现在已经**不复存在**，别拿它当现状：
  ///
  /// ```text
  /// 那时  `SourceBar` 在可见源少于 2 个时返回 `SizedBox.shrink()`
  ///       （`source_bar.dart`：`if (sources.length <= 1) return …`）
  ///       而 `_StickySourceBar.build` 给它包了 `Padding(vertical: 8)`：
  ///         8（上） + 0（shrink） + 8（下） = 16  ← childExtent = 16
  ///       外层照报 `min == max == 60` ⇒ 60 > 16 ⇒ 断言炸。
  /// ```
  ///
  /// ★★ 2026-10-31 起两侧都变了，且必须**同向**：
  /// ```text
  /// SourceBar：单源早退**已删**（Owner「就算只有一个源也要显示」）
  /// extentFor：单源也不再归零（`== 0` 而非 `<= 1`，见本页下面那段）
  /// ⇒ 单源时 childExtent = 8 + 44（真药丸）+ 8 = 60，与 maxExtent 一致
  ///   ⇒ 那个"60 > 16"的非法几何在**两种**形态下都不存在了。
  /// ```
  /// ⚠️ **反向的记忆**：正因为当年是"靠两边对齐才不炸"，
  ///    所以删早退时**必须同时**改这里的 extent —— 只改一半就会一边通行
  ///    （本批真机判读打回的正是这半个改动：单源时条画出来了，
  ///    但宿主把它压成 0 高度，肉眼完全看不到）。
  ///
  /// ⚠️ 这是**每个用户都会踩**的形态：新装、只用了一个源、或者把源都停了。
  ///   真机上一旦不对齐表现为整个页面**每帧抛异常**，也就是"到处都卡"的来源之一。
  /// ⚠️ 也因此这条修复是**全局**的：它对所有页面都生效（首页是这个 sliver 的
  ///   唯一宿主），而 `flutter test` 里因为没有核心库、源恒为 0，**必现**。
  ///
  /// # 修法：extent 跟着"源条会不会画出来"走
  ///
  /// 判据与 `SourceBar` 共用 [visibleSourceList] 的结果（调用方传进来），
  /// 不在这里重写一遍"少于 2 个就隐藏"—— 两处各写一遍必然漂。
  ///
  /// # ★★★ 2026-10-31 Owner 改判：**单源也显示**（`<= 1` ⇒ `== 0`）
  ///
  /// Owner 原话（逐字）：
  /// > 首页就算只有一个源也要显示那个液态选择的
  ///
  /// ```text
  /// 改前   visibleCount <= 1 ? 0 : _extent
  ///        ⇒ 单源时 SourceBar 自己会画（早退已删），
  ///          但**宿主把整条压成 0 高度** ⇒ 肉眼**完全看不到**。
  ///          （commit 6452525 只删了 source_bar.dart 那一半 —— 这里漏了。）
  /// 改后   visibleCount == 0 ? 0 : _extent
  ///        ⇒ 只有"一个可用源都没有"才不占位；单个源**照常占位 60**。
  /// ```
  ///
  /// # ⚠️ 真正"没有"的门槛是 **0**，不是 1
  /// ```text
  /// 0 个源 ⇒ 条上没有任何药丸 ⇒ 占位才是纯粹的空白（该隐藏）
  /// 1 个源 ⇒ 条上有**一颗**选中态药丸 ⇒ 它就是要给用户看的那个东西
  /// ```
  ///
  /// # 点击重选为什么零副作用（早退删掉后唯一的顾虑）
  /// ```text
  /// 单源时那颗药丸默认就是选中态（current 必然等于它）⇒ 再点它 =
  /// `_switchSource` 的同源守卫（`if (id == _currentSource) return`）直接短路
  /// ⇒ **零重载**。这条守卫是 SourceBar 与这里共用的同一份保证
  /// （见 `source_bar.dart` 的"单源**也渲染**"注释）。
  /// ```
  static double extentFor(int visibleCount) => visibleCount == 0 ? 0 : _extent;

  /// 源条自身高度 44 + 上下各 8 的呼吸空间
  ///
  /// # 为什么留 8px（而不是贴死在顶部）
  ///
  /// 原版注释：
  /// > `top: var(--sp-3)` 而不是 0 —— 否则滚动时切换条会**贴死在窗口顶部**
  ///
  /// ⚠️ `minExtent` 必须**等于** `maxExtent`：
  ///    不等的话源条会随滚动**伸缩**（`SliverPersistentHeader` 的
  ///    默认行为是把手势位移映射成 extent 变化）——
  ///    那是给"可折叠大标题"用的，我们不想要。
  static const double _extent = 44 + 8 + 8;

  @override
  double get minExtent => _extentNow;

  @override
  double get maxExtent => _extentNow;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    /*
     * ⚠️ 用 `Padding` 包一层（而不是让子项自己撑）——
     *    `SliverPersistentHeader` 给的是**紧约束**（高度 == extent），
     *    子项如果直接是 44px 的 Center 会溢出。
     *
     * ★ 源条隐藏时（**一个可用源都没有**，见 [extentFor]）
     *   **连 Padding 都不能给**：
     *   Padding(vertical: 8) 即便包着 `SizedBox.shrink()` 也有 16 高，
     *   而此刻 extent 是 0 ⇒ `layoutExtent(0) > paintExtent(16)`
     *   反而**多造一处**非法几何。两者必须同步。
     *
     * ⚠️ 门槛是 **0 个源**，不是 1 个（2026-10-31 Owner 改判）：
     *    单源时这里必须**照常**给 Padding —— 不给的话 childExtent 变 44，
     *    而 maxExtent 是 60 ⇒ 又一处 `60 > 44` 的非法几何。
     */
    if (_extentNow == 0) return child;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: (onRefresh == null && modeSwitchButton == null)
          ? child
          : Row(
              children: [
                Expanded(child: child),
                if (onRefresh != null) ...[
                  const SizedBox(width: Sp.x2),
                  ui.IconButton(
                    key: const ValueKey('home-refresh-current-source'),
                    tooltip: '刷新当前源',
                    showFocusBorder: Device.isTv,
                    onPressed: refreshing ? null : onRefresh,
                    icon: refreshing
                        ? const AppInlineSpinner()
                        : const Icon(AppIcons.refresh),
                  ),
                ],
                if (modeSwitchButton != null) ...[
                  const SizedBox(width: Sp.x1),
                  modeSwitchButton!,
                ],
              ],
            ),
    );
  }

  /// ★ 必须比 extent：源数跨过 0/1 的门槛时 extent 会变
  /// （2026-10-31 起门槛是 **0** —— 单个源也占位，见 [extentFor]）；
  /// 不比它就会用着**上一次**的 extent —— 那正是非法几何的来源。
  @override
  bool shouldRebuild(_StickySourceBar old) =>
      old._extentNow != _extentNow ||
      refreshing != old.refreshing ||
      onRefresh != old.onRefresh ||
      homeMode != old.homeMode ||
      (modeSwitchButton == null) != (old.modeSwitchButton == null) ||
      !child.hasSameConfiguration(old.child);
}

/// ★★ 门禁注入点：造一个**真正的** `_StickySourceBar`（不是测试复刻品）
///
/// # 为什么必须有它（2026-10-31 T4 收尾：单源漏改的补漏）
/// ```text
/// 已有的 `test/source_bar_test.dart` 里有一个同构的 `_TestHeader` ——
/// 它再像也不是产品代码。本批真机判读打回的那个缺口是：
///   source_bar.dart 的单源早退**已经删了**，
///   但 home_page.dart 的 `extentFor` 还留着 `visibleCount <= 1 ? 0`
///   ⇒ 单源时宿主把整条压成 0 高度 ⇒ 肉眼完全看不到。
/// 而**只挂 SourceBar 自己**的门禁（zz_source_pill_unify）永远抓不到它 ——
///   源条自己画得出来，是**宿主没给它空间**。
/// ⇒ 门禁必须能拿到**生产那一个 delegate** 去量 extent，
///   否则"判据与被测对象不同源"，漏改会静静地再来一次。
/// ```
/// ⚠️ 与 `debugSkipGlassAggChannelRail` / `debugSetAggChannelFetchers`
///    同一条纪律：它只是把**私有类的构造函数**暴露出来，
///    判据（extent 怎么算）仍然只在 `extentFor` 一处 —— 没有第二份实现。
/// ⚠️ `key` 参数留给需要复用同一个 SourceBar State 的门禁；
///    不传就走 `sourceBarKey`（与生产同一个）。
@visibleForTesting
_StickySourceBar debugStickySourceBar({
  required int visibleCount,
  required List<ProviderManifest> sources,
  required String current,
  required ValueChanged<String> onSelect,
  Key? key,
}) => _StickySourceBar(
  visibleCount: visibleCount,
  child: SourceBar(
    key: key ?? sourceBarKey,
    sources: sources,
    current: current,
    onSelect: onSelect,
  ),
);

// ═══════════════════════════════════════════════════════════════════════
//  区块
// ═══════════════════════════════════════════════════════════════════════

class _SectionBlock extends StatelessWidget {
  const _SectionBlock({
    this.loading = false,
    this.aggregateRevision = 0,
    required this.provider,
    required this.section,
    required this.items,
    required this.onOpenDetail,
    this.onOpenLive,
    this.onBrowse,
    this.liveStrip = const <({String id, String name})>[],
    this.onLiveStripRendered,
    required this.itemsOf,
    required this.loadSectionItems,
    this.isTv = false,
  });

  final String provider;
  final int aggregateRevision;
  final bool loading;
  final Section section;
  final List<MediaItem> items;
  final void Function(MediaItem) onOpenDetail;

  /// ★★★ N9：**按渠道取数**的两个回调（只有聚合渠道条用）
  ///
  /// # 为什么不让渠道条自己去调 `_itemsOf`
  /// ```text
  /// `_itemsOf` 读的是 `HomePageState._sectionItems`（首页私有状态）——
  /// 渠道条够不到它。而渠道条**必须**把拉回来的 items 交给首页那个
  /// 同一份表，否则：
  ///   ① 卡片点了没反应（首页按 `_sectionItems` 画轨道，不是按渠道条的私有表）
  ///   ② 切走再切回来又得重拉（缓存不在它手里）
  /// ⇒ 传两个函数进来（读一份 / 写一份），而不是让它自己造一份并行状态。
  ///   ★ 这也正是"复用首页既有磁盘缓存机制"这条要求的接线方式。
  /// ```
  final List<MediaItem> Function(String provider, String sectionId) itemsOf;
  final Future<void> Function(Section section) loadSectionItems;
  final bool isTv;

  /// 这条区块是不是**聚合源的渠道条**（判据：`SectionSource.key`）
  ///
  /// ⚠️ 判据放在**一处**（本文件级的函数）而不是散在 build 里 ——
  ///    `_SectionBlock` 的「查看全部」分流与内容区路由必须**同源**，
  ///    只改一处就会出现"标题行给它「去直播」，内容区却给它渠道条"
  ///    这种自相矛盾的区块（用户点「去直播」去了直播页，而下面画的是渠道条）。
  static bool _isAggChannelsSection(Section s) =>
      s.source.type == 'custom' && s.source.key == kTvboxAggChannelsKey;

  /// 点直播频道 → 进播放器
  ///
  /// ★ task-6：第一个参数是**频道所属的源**（旧签名丢了它，
  ///   接收方只能把 provider 写死成 'srcl'）。详见 [HomePage.onOpenLive]。
  final void Function(String provider, String channelId, String name)?
  onOpenLive;

  final void Function(String provider, String sectionTitle, SectionSource src)?
  onBrowse;

  /// ★ task-6：**已过闸**的直播频道名单（只含 `playable`）
  ///
  /// ⚠️ 这里**不再是** `kLivePreview` 全量 —— 由 `HomePageState._liveStripGate`
  ///    按 (provider, channelId) 的探测结果筛过。空列表 = 整块不渲染。
  final List<({String id, String name})> liveStrip;

  /// 直播条**渲染完**之后的回调（参数：闸前候选数 / 闸后渲染数）
  ///
  /// ★ 探针读数必须由**渲染路径自己**上报 —— 见 `debugHomeLiveStrip` 的说明。
  final void Function(int candidates, int rendered, String provider)?
  onLiveStripRendered;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final src = section.source;

    /*
     * ★ 内容带（t508）：本块自带的「第二层」横向内边距
     *
     * 原版 `.section__head` 自己就带 `padding: 0 var(--sp-6)`
     *   （`src\design\base.css:867-874`，窄档 `:877` 换成 `var(--sp-4)`）——
     * 它是 `.container` 的**子元素**，所以视觉上是 ×2：
     *   容器内边距(24) + 轨道内边距(24) = **48**。
     * ⇒ 页面根那层带（`horizontalInsetOf`）落地后，这里**保留** 24，
     *   正好还原原版的 ×2；若也归零就只剩 24（少一层）。
     *
     * ⚠️ 与 `_Rail` 的 `padding` 必须**同源同值**：两处都调
     *    `Layout.railPaddingOf(context)`，任何一处漏改都会让
     *    标题行与卡片左边缘错位（原版这两者对齐）。
     *
     * ★★ t510 修正：原来调的是 `Layout.contentPaddingOf`（= `paddingFor`），
     *   它在 TV 上会走 `tvPaddingFor` = `max(24, 5vw)` ⇒ TV@960 得 **48**，
     *   于是 48(容器) + 48(轨道) = **96dp = 192px**（模拟器实测就是这个数，
     *   目标 144px）。原版轨道那层在 TV 上**恒为 24** —— m4 读数
     *   `secHeadPadL=24px` / `secRailPadL=24px`（四档全是 24）
     *   ⇒ 换成 `railPaddingOf`（窄档 16 / 其余 24）。
     */
    final band = Layout.bandFor(MediaQuery.sizeOf(context).width);
    final railInset = Layout.isNarrow(band) && !isTv && !Device.isTv
        ? 0.0
        : Layout.railPaddingOf(context);

    return Padding(
      // 段间距走原版 .section + .section { margin-top: var(--sp-8) }（= 32px）。
      // ⚠️ 这里不是放 Sp.bottomBarInset 的地方 —— 那是页面级底部留白
      //（给悬浮底栏让位，见 tokens.dart:53-73），放在每个分区上会累加：
      // 8 个分区 × 90dp ≈ 720dp 死白，真机实测段间距 89.9dp。
      //（Sp.x8 是 `static const double x8 = 32` ⇒ 这里可以加 const；
      //  别和上面那个 getter 的坑搞混）
      padding: const EdgeInsets.only(bottom: Sp.x8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ── 标题行 + 「查看全部」──
          if (!_SectionBlock._isAggChannelsSection(section))
            Padding(
              padding: EdgeInsets.symmetric(horizontal: railInset),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      section.title,
                      style: TextStyle(
                        fontSize: FontSizes.lg,
                        fontWeight: FontWeight.w600,
                        color: colors.onSurface,
                      ),
                    ),
                  ),
                  /*
                 * 「查看全部」的三种去向（与原版一一对应）：
                 * ```text
                 * category → 浏览页（带分类参数）
                 * rank     → 浏览页（带榜单参数，复用同一页面）
                 * custom   → 直播页
                 * ```
                 */
                  if (src.isCategory || src.isRank)
                    _MoreButton(
                      label: '查看全部',
                      onTap: () => onBrowse?.call(provider, section.title, src),
                    )
                  // ★★★ N9：聚合渠道条区块**不给**「去直播」——
                  //   它既不是 category 也不是 rank，旧代码按 `type == custom`
                  //   一律给「去直播」⇒ 点它会把用户送去直播页（完全不相干）。
                  else if (src.type == 'custom' &&
                      !_SectionBlock._isAggChannelsSection(section))
                    _MoreButton(
                      label: '去直播',
                      onTap: () => onBrowse?.call(provider, section.title, src),
                    ),
                ],
              ),
            ),
          if (!_SectionBlock._isAggChannelsSection(section))
            const SizedBox(height: Sp.x4),

          // ── 直播区块：横向频道条 ──
          /*
           * ★★★ task-6：**先过闸，再决定画不画**（Owner 第 8 条）
           *
           * # 错在哪
           *
           * 旧代码这里只有一句 `if (src.type == 'custom')` ——
           * 只要区块是 custom 型就无条件画直播条，
           * 条里的频道名直接来自写死的 `kLivePreview`，
           * **完全没问过"这些台现在能不能播"**。
           *
           * # 为什么这么改
           *
           * `liveStrip` 是**已过闸**的名单（只含 `playable`，见
           * `HomePageState._liveStripGate`）。★ 空名单时
           * `_LiveStrip` 返回零尺寸组件 ⇒ 这一块**整个消失**，
           * 不会留下一条 44dp 的空带（那看起来像"加载失败"，
           * 比不显示更糟 —— 与 `_Rail` 的「暂无内容」占位是两回事：
           * 那里是"区块有标题但没有内容"，这里是"区块本身不该存在"）。
           *
           * ⚠️ `onLiveStripRendered` 把**闸前/闸后**两个数一起报上去 ——
           *    只报闸后数无法区分"闸生效了"与"直播条压根没渲染"。
           */
          /*
           * ══════════════════════════════════════════════════════════════
           * ★★★ N9（2026-10-27）：与**聚合渠道条**分流 —— 判据是 key，
           *       **不是** type
           * ══════════════════════════════════════════════════════════════
           *
           * # 不分流会怎样（一个**静默**的故障，不报任何错）
           * ```text
           * 收敛后聚合源的 home() 只返回**一个**区块，它的 source 正是
           *   Custom{key:"tvbox_agg_channels"}（n8b0-spec-audit §5）
           * 而旧代码 `if (src.type == 'custom')` 把**所有** custom 都当直播条 ⇒
           *   聚合区块走的是 `_LiveStrip(liveStrip: 空名单)`
           *   ⇒ 零尺寸组件 ⇒ **整个聚合区块消失**
           *   ⇒ 用户看不到渠道条，也不会看到任何报错
           * ```
           * ⇒ **先判 key，再判 type**（顺序也是契约的一部分：
           *   写在 `else` 前面，聚合源一进来就走渠道条那条路）。
           *
           * ⚠️ 为什么用 key 而不是"`provider == 'tvbox_agg'`"：
           *    ① key 是**区块自己声明的**取数方式（`SectionSource::Custom` 的
           *       语义就是"界面按这个 key 自己解释"），判 provider 等于绕过契约；
           *    ② 将来别的源用同一个 key ⇒ 行为自动一致，不需要改两处。
           *    实测：`srcl` 的「正在直播」的 key 不是它（见 `srcl.js:391`）
           *    ⇒ 两条路天然互斥。
           */
          if (_SectionBlock._isAggChannelsSection(section))
            const SizedBox.shrink()
          // ── 直播区块：横向频道条 ──
          else if (src.type == 'custom')
            _LiveStrip(
              provider: provider,
              channels: liveStrip,
              onOpenLive: onOpenLive,
              onRendered: onLiveStripRendered,
            )
          // ── 榜单区块：带序号的紧凑卡片 ──
          /*
           * ★ 为什么榜单用「带序号」而不是普通海报轨道
           *
           * 原版注释：
           * > 主流站点（Netflix Top 10 / 某视频站排行榜 / 腾讯热榜）都用大序号，
           * > 因为「排行」本身就是核心信息 —— 用海报轨道会把这个信息丢掉。
           * > 仍然可横向滚动，信息与操作与原来完全一致。
           */
          else if (loading && items.isEmpty)
            Padding(
              padding: EdgeInsets.symmetric(
                horizontal: railInset,
                vertical: Sp.x3,
              ),
              child: Row(
                children: [
                  const AppInlineSpinner(size: Sp.x4),
                  const SizedBox(width: Sp.x2),
                  Text(
                    '正在加载',
                    style: TextStyle(color: colors.onSurfaceVariant),
                  ),
                ],
              ),
            )
          else if (src.isRank && items.isNotEmpty)
            _Rail(
              provider: provider,
              items: items,
              sectionTitle: section.title,
              ranked: true,
              isTv: isTv,
              onOpenDetail: onOpenDetail,
            )
          // ── 普通区块：海报轨道 ──
          else
            _Rail(
              provider: provider,
              items: items,
              sectionTitle: section.title,
              ranked: false,
              isTv: isTv,
              onOpenDetail: onOpenDetail,
            ),
        ],
      ),
    );
  }
}

/// 分区海报视图：非 TV 端渲染固定行上限的多行静态网格，TV 端保留遥控横向轨道。
class _Rail extends StatelessWidget {
  const _Rail({
    required this.provider,
    required this.items,
    this.sectionTitle,
    required this.ranked,
    required this.onOpenDetail,
    this.isTv = false,
  });

  final String provider;
  final List<MediaItem> items;
  final String? sectionTitle;
  final bool ranked;
  final void Function(MediaItem) onOpenDetail;
  final bool isTv;

  static final RegExp _ratingPattern = RegExp(
    r'^(?:评分\s*[:：]\s*)?(10(?:\.0)?|[0-9](?:\.[0-9])?)\s*分?$',
  );

  Widget _buildPosterItem(
    BuildContext context,
    int i, {
    double? width,
    bool compactRank = false,
  }) {
    final colors = Theme.of(context).colorScheme;
    final it = items[i];
    final rawId = it.id.trim();
    final colon = rawId.indexOf(':');
    final effectiveProvider = colon > 0
        ? rawId.substring(0, colon).trim()
        : (it.provider?.trim().isNotEmpty == true
              ? it.provider!.trim()
              : provider.trim());
    final nativeId = colon > 0 ? rawId.substring(colon + 1).trim() : rawId;
    WorkCoverCache.remember(
      provider: effectiveProvider,
      id: nativeId,
      title: it.title,
      year: it.year,
      cover: it.cover,
    );
    final covers = WorkCoverCache.lookupAll(
      provider: effectiveProvider,
      id: nativeId,
      title: it.title,
      year: it.year,
    );
    final ratingText = it.badges
        .where((badge) => _ratingPattern.hasMatch(badge.trim()))
        .firstOrNull;
    final noteRating = _ratingPattern.firstMatch(it.note?.trim() ?? '');
    final releaseStatus = formatMediaStatusBadge(
      it,
      sectionTitle: sectionTitle,
    );
    final rating = ratingText == null
        ? noteRating?.group(1)
        : _ratingPattern.firstMatch(ratingText.trim())?.group(1);

    final rankWidth = compactRank ? 22.0 : 30.0;
    final cardWidth = width == null
        ? null
        : (ranked ? math.max(60.0, width - rankWidth) : width);

    final card = PressFeedback(
      child: PosterCard(
        title: it.title,
        cover: it.cover,
        fallbackCovers: covers,
        width: cardWidth,
        subtitle: noteRating == null && releaseStatus == null ? it.note : null,
        releaseStatus: releaseStatus,
        badge: rating,
        titleLines: 1,
        onTap: () => onOpenDetail(it),
      ),
    );

    if (!ranked) return card;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: rankWidth,
          child: Padding(
            padding: EdgeInsets.only(top: compactRank ? Sp.x2 : Sp.x4),
            child: Text(
              '${i + 1}',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: compactRank ? FontSizes.lg : FontSizes.xl,
                fontWeight: FontWeights.semibold,
                color: i < 3
                    ? colors.primary
                    : colors.onSurfaceVariant.withValues(alpha: 0.5),
              ),
            ),
          ),
        ),
        if (width == null) card else Expanded(child: card),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final band = Layout.bandFor(MediaQuery.sizeOf(context).width);
    final isNarrow = Layout.isNarrow(band);
    final horizontalPad = isNarrow && !isTv && !Device.isTv
        ? 0.0
        : Layout.railPaddingOf(context);

    if (items.isEmpty) {
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: horizontalPad),
        child: Text(
          '暂无内容',
          style: TextStyle(
            fontSize: FontSizes.sm,
            color: colors.onSurfaceVariant.withValues(alpha: 0.7),
          ),
        ),
      );
    }

    if (isTv || Device.isTv) {
      return SizedBox(
        height: PosterCard.heightOf(context, hasSubtitle: true) + Sp.x2 * 2,
        child: SourinHorizontalRail(
          child: ListView.separated(
            clipBehavior: Clip.antiAlias,
            scrollDirection: Axis.horizontal,
            padding: EdgeInsets.symmetric(
              horizontal: Layout.railPaddingOf(context),
              vertical: Sp.x2,
            ),
            itemCount: items.length,
            separatorBuilder: (_, __) => const SizedBox(width: Sp.x3),
            itemBuilder: (context, i) => _buildPosterItem(context, i),
          ),
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: horizontalPad, vertical: Sp.x2),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final available = constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : math.max(
                  0.0,
                  Layout.innerWidthFor(band) - horizontalPad * 2,
                );
          final gap = Layout.gapFor(band);
          final minCell = isNarrow ? Layout.minCellNarrow : Layout.minCellWide;
          final rawCols = ((available + gap) / (minCell + gap)).floor();
          final columns = rawCols.clamp(Layout.minColumns, Layout.maxColumns);
          final cellWidth = math.max(
            60.0,
            (available - gap * (columns - 1)) / columns,
          );
          final maxRows = isNarrow ? 3 : 2;
          final visibleCount = math.min(items.length, columns * maxRows);
          final rowCount = (visibleCount + columns - 1) ~/ columns;
          final mainAxisGap = isNarrow ? Sp.x3 : Sp.x4;

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var row = 0; row < rowCount; row++) ...[
                if (row > 0) SizedBox(height: mainAxisGap),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (var col = 0; col < columns; col++) ...[
                      if (col > 0) SizedBox(width: gap),
                      Expanded(
                        child: row * columns + col < visibleCount
                            ? _buildPosterItem(
                                context,
                                row * columns + col,
                                width: cellWidth,
                                compactRank: isNarrow,
                              )
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ],
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

/// 直播频道条
///
/// ★★★ task-6 改动（Owner 第 8 条「只能黑屏的兼容不了直接放弃不要出现」）
///
/// # 错在哪
///
/// 旧实现里这一条的数据源是**写死的常量**：
/// ```text
/// :1285  itemCount: kLivePreview.length     ← 恒 8，与网络无关
/// :1288  final ch = kLivePreview[i]
/// ```
/// 它**不接收任何"哪些台可用"的输入**，也从不发请求 ⇒ 8 个台名
/// 必然画出来。而实测（task-4）这 8 个台在 srcl 源里**全部**只有
/// `drmProtected: true` 的视频线（0 个非 DRM 视频线、20/20 仅音频）
/// ⇒ 用户点任意一个都是黑屏。这就是"一排能点、点了全黑"的假入口。
///
/// # 为什么这么改
///
/// 把数据源从"写死的 `kLivePreview`"换成"**调用方过闸后的名单**"
///（`channels`）。本组件从此**不再自己决定画什么** ——
/// 它只负责把名单画出来，以及**名单为空时整块不出现**：
/// ```text
/// channels.isEmpty ⇒ 返回零尺寸组件
///   ⇒ 连外面那层 44dp 的 SizedBox 都不存在（不是"空盒子"）
/// ```
/// ★ 为什么必须是"整块消失"而不是"留个空盒子"：
///   空盒子看起来像**加载失败/坏了**，用户会以为应用出问题；
///   而这一块本来就只是"快捷入口"，没有它首页依然完整
///   （想看直播走「直播」页那条完整列表）。
class _LiveStrip extends StatelessWidget {
  const _LiveStrip({
    required this.provider,
    required this.channels,
    this.onOpenLive,
    this.onRendered,
  });

  /// 这些频道所属的源（点进去时要原样带上去 —— 见 [onOpenLive]）
  final String provider;

  /// ★ **已过闸**的频道名单（只含 `playable`；由 `_liveStripGate` 产出）
  final List<({String id, String name})> channels;

  /// 点频道 → 进播放器
  ///
  /// ★ task-6：第一个参数是 `provider`（本组件自己那份，不是猜的）——
  ///   旧签名只有 `(channelId, name)`，接收方只能写死 'srcl'。
  final void Function(String provider, String channelId, String name)?
  onOpenLive;

  /// 渲染读数上报（闸前候选数 / 闸后渲染数 / 源）
  final void Function(int candidates, int rendered, String provider)?
  onRendered;

  @override
  Widget build(BuildContext context) {
    /*
     * ★ 先上报读数，再决定画不画
     *
     * # 为什么上报必须放在"空名单提前 return"**之前**
     *
     * 验收要的是「闸前候选 N / 闸后渲染 M」这一对读数 ——
     * 而本次实测的恰恰是 **N=8 / M=0**（全被闸掉）那一档。
     * 若空名单不上报，这一档就**根本没有读数**（读数只在"有台可播"时才有），
     * 而那正是要证明的那一档 ⇒ 判据会缺掉最关键的一次测量。
     *
     * # 那"读数存在"会不会把两种情况混起来？
     *
     * 不会 —— 读数本身就是**渲染路径跑过的证据**：
     * ```text
     * 有读数            = 本源的 custom 区块真的渲染过 ⇒ (N, M) 可信
     * 没有任何读数       = 这条路径压根没跑（源没有 custom 区块 / 还在骨架态）
     * ```
     * 两个问题分别由"读数的**值**"和"读数的**有无**"回答，互不干扰。
     */
    onRendered?.call(kLivePreview.length, channels.length, provider);

    /*
     * ★★★ 全不可播 ⇒ **整块不渲染**（Owner 第 8 条）
     *
     * 返回零尺寸组件而不是"高度 44 的空容器"：
     * 空盒子看起来像**加载失败/坏了**，而这一块本来就只是快捷入口 ——
     * 没有它首页依然完整（想看直播走「直播」页那条完整列表）。
     */
    if (channels.isEmpty) return const SizedBox.shrink();

    final colors = Theme.of(context).colorScheme;

    return SizedBox(
      height: 44,
      child: SourinHorizontalRail(
        child: ListView.separated(
          clipBehavior: Clip.antiAlias,
          scrollDirection: Axis.horizontal,
          /*
         * ★ 内容带：**零**横向内边距（原来是 24）。
         *
         * 原版 `.live-strip { display:flex; gap:var(--sp-2); padding-bottom:var(--sp-2) }
         * （`HomeView.vue:680-684`）**没有**横向 padding，而且它（`:466`）是
         * `.section__head`（`:426`）的**兄弟**、直接挂在 `.section` 里
         * ⇒ 左沿 = `.container` 那一层，**没有**第二层。
         * ⇒ 现在由页根的 `Layout.horizontalInsetOf` 给。
         *
         * ⚠️ 与 `.section__rail` 的区别正在这里：轨道自己也带 `--sp-6`
         *    （`base.css:906-915`）⇒ 轨道是 ×2，直播条是 ×1。
         */
          padding: EdgeInsets.zero,
          // ★ task-6：数据源从写死的 kLivePreview 换成**过闸后的名单**
          //   （长度可能小于 kLivePreview，为 0 时上面已提前 return）
          itemCount: channels.length,
          separatorBuilder: (_, __) => const SizedBox(width: Sp.x2),
          itemBuilder: (context, i) {
            final ch = channels[i];
            /*
           * ★ 2026-10-15（Owner：「…换成 ui 框架提供的…不手写组件」）
           *
           * 改前是 InkWell + Container(decoration:) 手写胶囊。这是「点一下
           * 去直播」的动作入口 ⇒ 换成框架的 `ActionChip`（圆点走 avatar）。
           * 描边 / 圆角 / 内边距 / 字号全部显式给死 ⇒ 长相与改前一致。
           */
            return Center(
              child: ui.TextButton.icon(
                // ★ task-6：把 provider 原样带上 —— 接收方不再猜源
                onPressed: () => onOpenLive?.call(provider, ch.id, ch.name),
                label: Text(
                  ch.name,
                  style: TextStyle(
                    fontSize: FontSizes.sm,
                    color: colors.onSurface,
                  ),
                ),
                icon: Container(
                  width: 6,
                  height: 6,
                  decoration: const BoxDecoration(
                    color: AppColors.liveDot,
                    shape: BoxShape.circle,
                  ),
                ),
                style: ui.TextButton.styleFrom(
                  side: BorderSide(color: colors.outlineVariant),
                  shape: const RoundedRectangleBorder(
                    borderRadius: Radii.rFull,
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: Sp.x4,
                    vertical: Sp.x2,
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// ═══════════════════════════════════════════════════════════════════════
/// ★★★ N9（2026-10-27）：聚合源的**二级横向渠道条** + 分批加载
/// ═══════════════════════════════════════════════════════════════════════
///
/// # Owner 原话
/// ```text
/// > 首页的 tvbox 聚合源，本身是一个多渠道的，支持有二级横向渠道，
/// > 不然一次性加载太多非常卡顿
/// ```
///
/// # 形态（与 `source_bar` / 旧04 的横向轨道**同一套**）
/// ```text
/// _Rail / _LiveStrip / SourceBar / my_shelf
///   └ 都是：横向滚动条 + 「选中那个更亮一层」的药丸
/// SourinHorizontalRail  ← 鼠标拖拽 + 局部关滚动条（旧04 的既有组件）
/// ```
/// ★ **复用 `SourinHorizontalRail`，不造第二套横向选择条**（N9 修法方向 4）。
///   `setState` 只发生在本组件内部 ⇒ 切渠道**不整页 setState**
///   （HomePageState.build 一个字节都不跑，见 `_AggChannelsBlockState` 的说明）。
///
/// # 懒加载（本任务的核心判据）
/// ```text
/// 进入区块        ⇒ 只拉**第 1 个渠道**（`_ensureLoaded(first)`）
/// 点第 k 个渠道   ⇒ 只拉**第 k 个**（已拉过的直接命中，不重发）
/// 切回来          ⇒ 命中，0 请求
/// ⇒ 不变式：请求数 == 已看过的渠道数（`debugAggChannelHomeCalls`）
/// ```
/// ⚠️ **不是**"进区块就把 N 个子站全拉一遍"——那正是要改掉的扇出放大。
///
/// # 内容怎么画
/// ```text
/// 每个渠道的 sections 拿到后，**逐条走首页既有的 `_loadSection`** ——
/// 而 `_loadSection` 对 `Category{category_id:"sub1::电影"}` 调的是
/// `SourinApi.getList('tvbox_agg', 'sub1::电影')`，
/// 由 Rust 侧既有的 `child::category` 前缀路由回子站（**零新路由代码**）。
/// ★ items 落进首页**同一份** `_sectionItems` ⇒ 卡片渲染 / 缓存 / 命中判据同源。
/// ```
/// ⚠️ 类名**不带下划线**（`AggChannelsBlock`）—— 与 `MyShelf` / `SourceBar` 同例。
///
/// # 为什么（本轮唯一"多暴露一个符号"的地方，理由记在这里）
/// ```text
/// 门禁必须能**真挂载**这一块并驱动"点渠道" —— 而 `_` 前缀的类
/// 只有同文件可见 ⇒ 门禁只能退化成"读源码断言源码里有某个字符串"，
/// 那种判据**满足不了本任务的核心判据**：
///   请求数 == 已看过的渠道数（要真发请求、真数次数）
///   切渠道只换当前渠道子树（要真点、真看旧内容被替换）
/// ⇒ 做成 public + `@visibleForTesting` 说明，而不是把判据降级成静态文本。
/// ```
/// ★ 它**不是**对外 API 面（`home_page.dart` 之外没有任何生产代码引用它；
///   `design/` 侧也不用）。若将来要收回去，改回 `_` 前缀 + 让门禁改走
///   `HomePage` 挂载即可（届时判据强度会下降，见上）。
@visibleForTesting
class AggChannelsBlock extends StatefulWidget {
  const AggChannelsBlock({
    super.key,
    required this.provider,
    required this.onOpenDetail,
    required this.itemsOf,
    required this.loadItems,
    this.revision = 0,
  });

  /// 本区块所属的源（= 聚合源 id，`tvbox_agg`）
  final String provider;

  /// Increment when source preferences change, even if the home section ids
  /// remain identical.
  final int revision;

  final void Function(MediaItem) onOpenDetail;

  /// 读首页那份 `_sectionItems`
  final List<MediaItem> Function(String provider, String sectionId) itemsOf;

  /// 把一个区块的取数**交给首页**去拉（落进同一份 `_sectionItems`）
  final Future<void> Function(Section section) loadItems;

  @override
  State<AggChannelsBlock> createState() => AggChannelsBlockState();
}

@visibleForTesting
class AggChannelsBlockState extends State<AggChannelsBlock> {
  List<AggChannel> _channels = const <AggChannel>[];
  int _epoch = 0;

  /// 当前选中的渠道 id（空串 = 还没有渠道）
  String _current = '';

  /// ★★★ 懒加载的**唯一判据**：哪些渠道的 sections **已经在手上**
  ///
  /// # 为什么不是"items 非空就算拉过"（本仓踩过的同一个坑）
  /// ```text
  /// "拉过但结果为空"与"从来没拉过"在"items 是否为空"这个判据下**完全同形**
  ///   ⇒ 空渠道会被**每一帧**判成没拉过 ⇒ 无限重拉
  /// （同 `HomePageState._loadedBy` 那条注释，2026-10-26 实机踩过）
  /// ```
  /// ⇒ 把"拉过"记成**独立的事实**，不用"列表是不是空的"去推断。
  final Set<String> _loadedChannels = <String>{};

  /// 每个渠道的 sections（骨架）—— 只在**该渠道被看过之后**才有值
  final Map<String, List<Section>> _sectionsByChannel =
      <String, List<Section>>{};

  /// ★ 每渠道的失败原因（**不**让一个渠道失败把整块变成错误）
  ///
  /// # 为什么必须按渠道分开（而不是一个全局 `_error`）
  /// ```text
  /// 渠道 2 挂了 ⇒ 全局 _error ⇒ 渠道 1 的内容跟着消失 ⇒ 用户觉得"整个源坏了"，
  ///   而其实只有 1 个子站不可达（聚合源的既有纪律是"单站失败隔离"，
  ///   见 tvbox_aggregate.rs 文件头的硬纪律 ①）。
  /// ```
  /// ⇒ 失败**挂在这个渠道上**，只把该渠道那块换成原因文案。
  final Map<String, String> _channelErrors = <String, String>{};

  bool _loadingChannels = false;

  /// 清单本身的失败（拿不到渠道 ⇒ 整块只能如实报错，没有内容可画）
  String? _listError;

  @override
  void initState() {
    super.initState();
    // ★ 进区块 ⇒ **只取渠道清单 + 只拉第一个渠道**（不是 N 个）
    unawaited(_loadChannels());
  }

  @override
  void didUpdateWidget(AggChannelsBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revision == widget.revision &&
        oldWidget.provider == widget.provider) {
      return;
    }
    _channels = const [];
    _current = '';
    _loadedChannels.clear();
    _sectionsByChannel.clear();
    _channelErrors.clear();
    unawaited(_loadChannels());
  }

  /// 取渠道清单，然后**只拉第一个渠道**的数据
  ///
  /// # 为什么清单与首渠道内容分两步（不能合成一次请求）
  /// ```text
  /// 合成一次 ⇒ 服务端必须返回"清单 + 全部渠道内容" ⇒ 又变回扇出放大。
  /// 而清单本身是**只读 registry + 配置**（Rust 侧 sync 命令，毫秒级零网络），
  ///   拿到它才知道"第一个渠道是哪个" ⇒ 两步是懒加载的**必然形状**。
  /// ```
  Future<void> _loadChannels() async {
    final epoch = ++_epoch;
    setState(() {
      _loadingChannels = true;
      _listError = null;
    });
    try {
      final payload = await fetchAggChannels();
      if (!mounted || epoch != _epoch) return;
      /*
       * ★ 真机读数（N9 UI 层的"实机/实网"证据）——
       *   渠道条那一块**只有这里**会出现在 stdout 上，没有它就只能靠测试。
       *   两个数回答两个不同的问题：
       *     channels=0 ⇒ 命令通了但这个源没有可用渠道（正常形态）
       *     抛错       ⇒ 命令没接入/源坏了（下面 catch 里如实打原因）
       */
      debugPrint(
        '[HOME] 聚合渠道清单: ${payload.channels.length} 个'
        '（${payload.channels.take(5).map((c) => c.id).join(", ")}）'
        '${payload.channels.length > 5 ? "…" : ""}',
      );
      setState(() {
        _channels = payload.channels;
        _loadingChannels = false;
        // 当前渠道：保持已选的（切走再回来不跳），否则落到第一个
        if (_channels.isNotEmpty && !_channels.any((c) => c.id == _current)) {
          _current = _channels.first.id;
        }
      });
      // ★ 首屏**只拉 1 个渠道** —— 这就是"不再全量扇出"的那一条
      if (_channels.isNotEmpty) {
        await _ensureLoaded(_current);
      }
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      /*
       * ★ 真机读数：**接口未联通**必须在这里留下痕迹 ——
       *   `ffi.rs` 的默认分支会回
       *   `这个功能（\`tvbox_agg_channels\`）在当前版本还没有接入…`（kind=unsupported），
       *   本行会把它原样打出来 ⇒ 交付说明里的"依赖未联通"**有实机读数可查**，
       *   而不是靠声明。
       */
      debugPrint('[HOME] ★ 聚合渠道清单**取不到**（渠道条不画）: $e');
      setState(() {
        _loadingChannels = false;
        // ★ 如实报错（不许吞异常装没事）——接口没接上时用户看到
        //   "这个功能还没有接入"，而不是一个空条（看起来像"源里没渠道"）
        _listError = userErrorText(e, fallback: '没有读到聚合渠道，请稍后重试');
      });
    }
  }

  /// ★★★ 按渠道取数（**懒加载的落点**：只有这里会发请求）
  ///
  /// [channelId] 的渠道已经拉过 ⇒ **直接返回，一个请求都不发**。
  Future<void> _ensureLoaded(String channelId) async {
    if (channelId.isEmpty) return;
    final epoch = _epoch;
    if (_loadedChannels.contains(channelId)) return;
    /*
     * ⚠️ 先登记、再 await：否则同一渠道被快速点两次（或渠道条重建触发
     *    第二次 `_ensureLoaded`）会**并发发两次请求** ——
     *    计数判据"请求数 == 已看过的渠道数"当场变红，
     *    而用户侧表现为"点一下卡两下"（同一个内容拉两遍）。
     */
    _loadedChannels.add(channelId);
    // ★ 读数必须记在**发请求之前**（同"记调用本身、不记副作用"那条纪律）
    debugAggChannelHomeCalls.add(channelId);
    try {
      final home = await fetchAggChannelHome(channelId);
      if (!mounted || epoch != _epoch) return;
      debugPrint(
        '[HOME] 按渠道取数完成（渠道=$channelId）: '
        '${home.sections.length} 个区块',
      );
      setState(() {
        _sectionsByChannel[channelId] = home.sections;
        // 成功 ⇒ 清掉上一次的失败（渠道恢复可达时不该继续挂着旧错误）
        _channelErrors.remove(channelId);
      });
      /*
       * ★★★ 关键接线：把这些区块的**内容**交给首页既有路径去拉。
       *
       * ⚠️ 必须 `await` 完（而不是 unawaited）：探针/门禁要在
       *    "渠道切换完成后"读到这张渠道的卡片 —— 不 await 就会读到
       *    "区块骨架在、卡片还没回来"的中间态，判据变成时序彩票。
       */
      for (final s in home.sections) {
        if (!mounted || epoch != _epoch) return;
        await widget.loadItems(s);
      }
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      debugPrint('[HOME] ★ 按渠道取数失败（渠道=$channelId）: $e');
      setState(() {
        // ★ 失败要**可查**、且**不连坐**：原因挂在这个渠道上，
        //   只把该渠道那块换成原因文案（同聚合源"单站失败隔离"的既有纪律）
        _channelErrors[channelId] = userErrorText(
          e,
          fallback: '这个渠道没有取到内容，请稍后重试',
        );
      });
    }
  }

  void _select(String id) {
    if (id == _current) return;
    // ★ 读数：选择本身（与"渲染出来"分开记 —— 见两个探针的说明）
    debugHomeAggRailSelections.add(id);
    // ★★★ 只 setState **本组件** ⇒ 只重建这一个区块的子树，
    //     HomePageState.build 不跑（"切渠道不整页 setState"的结构性保证）
    setState(() => _current = id);
    unawaited(_ensureLoaded(id));
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    /*
     * ★★★ 渲染读数（防"结构判据被注释满足"）
     *
     * 由**渲染路径自己**写，与 `debugHomeLiveStrip` 同一条纪律：
     * 要测"渠道条画了没有 / 画了几个渠道"，就直接记渲染时那个数。
     *
     * ⚠️⚠️ 读数**记在渠道条自己那个 widget 里**（`_AggChannelRail.build`），
     *    **不是**在这里记 —— 这里只记 `_channels.length` 的话，把渠道条
     *    整段注释掉、只留数据加载，读数**照样是 3** ⇒ "结构判据"变成假绿
     *    （注入 B 实测抓到过：渠道条没了，读数仍是 3 ⇒ 那条断言绿着）。
     *    记在 rail 的 build 里 ⇒ 渠道条不在树上 ⇒ **这一轮没有人写读数**
     *    ⇒ 判据读到的是清空后的 null ⇒ 真的红。
     */

    // ── 清单失败：如实显示原因，不留空条 ──
    if (_listError != null) {
      return Padding(
        padding: EdgeInsets.symmetric(
          horizontal: Layout.railPaddingOf(context),
        ),
        child: Text(
          _listError!,
          style: TextStyle(fontSize: FontSizes.sm, color: colors.error),
        ),
      );
    }

    // ── 清单还在路上：与首页其它区块一致用骨架感（一行浅条）──
    if (_loadingChannels && _channels.isEmpty) {
      return SizedBox(
        height: 40,
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: Layout.railPaddingOf(context),
          ),
          child: Text(
            '正在读取渠道…',
            style: TextStyle(
              fontSize: FontSizes.sm,
              color: colors.onSurfaceVariant.withValues(alpha: 0.7),
            ),
          ),
        ),
      );
    }

    // ── 一个渠道都没有：**如实说"还没导入"**（与"接口没接上"分开）──
    /*
     * ★★★ 两种"空"必须分得开（Lead 2026-10-27 复核点名的语义细节）
     * ```text
     * ① `ok:true` + `channels: []`  ⇒ **命令通了**，但这个源还没有可用子站
     *    （用户还没导入过 TVBox 订阅 / 子站全被移除）
     *    ⇒ 文案要说"还没导入聚合源" —— 这是**用户可行动**的状态
     * ② `unsupported`（ffi.rs 默认分支）⇒ **功能没接线**
     *    ⇒ 走上面的 `_listError` 分支，把核心原文如实显示
     * ```
     * ⚠️ 两者都"画不出渠道条"，但**成因与用户该做的事完全不同**：
     *    合成一个"什么都不显示" ⇒ 用户没法区分"我该去导入"
     *    和"这版没这功能"（后者该去更新版本）。
     * ★ 这与 `_LiveStrip` 空名单"整块消失"**有意不同**：那里空 = "现在没有
     *   能播的台"（临时态，且直播页有完整列表兜底）；这里空 = "还没有源"
     *   （需要用户动作，不给提示就是纯静默）。
     */
    if (_channels.isEmpty) {
      return Padding(
        padding: EdgeInsets.symmetric(
          horizontal: Layout.railPaddingOf(context),
        ),
        child: Text(
          '没有已启用的聚合子源，可在源设置中管理',
          style: TextStyle(
            fontSize: FontSizes.sm,
            color: colors.onSurfaceVariant.withValues(alpha: 0.7),
          ),
        ),
      );
    }

    final sections = _sectionsByChannel[_current] ?? const <Section>[];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // ── 二级横向渠道条 ──
        SizedBox(
          height: 44,
          child: _AggChannelRail(
            channels: _channels,
            current: _current,
            // ★ 当前渠道的二级内容区块数 —— 与渠道条一起上报，
            //   读数的**有无**回答"条画了没有"，读数的**值**回答"换没换内容"
            currentSections: _sectionsByChannel[_current]?.length ?? 0,
            onSelect: _select,
          ),
        ),
        const SizedBox(height: Sp.x4),

        // ── 当前渠道的二级内容（每个区块一条海报轨道）──
        if (_channelErrors[_current] != null)
          Padding(
            padding: EdgeInsets.symmetric(
              horizontal: Layout.railPaddingOf(context),
            ),
            child: Text(
              _channelErrors[_current]!,
              style: TextStyle(fontSize: FontSizes.sm, color: colors.error),
            ),
          )
        else if (sections.isEmpty)
          Padding(
            padding: EdgeInsets.symmetric(
              horizontal: Layout.railPaddingOf(context),
            ),
            child: Text(
              '这个渠道还在加载…',
              style: TextStyle(
                fontSize: FontSizes.sm,
                color: colors.onSurfaceVariant.withValues(alpha: 0.7),
              ),
            ),
          )
        else
          for (final s in sections)
            Padding(
              padding: const EdgeInsets.only(bottom: Sp.x6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: EdgeInsets.only(
                      left: Layout.isNarrow(
                                Layout.bandFor(MediaQuery.sizeOf(context).width),
                              ) &&
                              !Device.isTv
                          ? 0.0
                          : Layout.railPaddingOf(context),
                      bottom: Sp.x3,
                    ),
                    child: Text(
                      sourceDisplayLabel(s.title.split(' · ').last),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: FontSizes.base,
                        fontWeight: FontWeight.w600,
                        color: colors.onSurface,
                      ),
                    ),
                  ),
                  _Rail(
                    provider: widget.provider,
                    items: widget.itemsOf(widget.provider, s.id),
                    ranked: false,
                    onOpenDetail: widget.onOpenDetail,
                  ),
                ],
              ),
            ),
      ],
    );
  }
}

/// 二级横向渠道条（N9）
///
/// # 为什么要单独一个 widget（**不是为了复用**，是为了判据有牙）
/// ```text
/// 渲染读数必须记在"渠道条**自己**的 build" 里：
///   把条整段去掉 ⇒ 本 widget 不在树上 ⇒ **这一轮没有读数** ⇒
///   "结构判据"读到 null ⇒ 红。
/// 记在父组件（AggChannelsBlock.build）里 ⇒ 条没了读数照样有 ⇒ 假绿
///   （注入 B 实测抓到过：条全注释掉，读数仍是 3 ⇒ 断言绿着）。
/// ```
/// ★ 这是本仓反复出现的那条纪律：**判据要与被测属性同源** ——
///   要测"条画了没有"，就在**条的 build** 里记，而不是在它外面记。
class _AggChannelRail extends StatelessWidget {
  const _AggChannelRail({
    required this.channels,
    required this.current,
    required this.currentSections,
    required this.onSelect,
  });

  final List<AggChannel> channels;
  final String current;
  final int currentSections;
  final void Function(String id) onSelect;

  @override
  Widget build(BuildContext context) {
    // ★ 读数（同源：本函数跑了 ⇒ 条真的被画了）
    debugHomeAggChannelRenders.add((
      channels: channels.length,
      current: current,
      sections: currentSections,
    ));

    // The surface owns appearance; the shared rail preserves mouse drag/scroll.
    final rail = SourinHorizontalRail(
      child: ListView.separated(
        // ★ 与 `_LiveStrip` 逐字同款：内容带**零**横向内边距
        //  （页根的 horizontalInsetOf 已经给了那一层）
        clipBehavior: Clip.antiAlias,
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.zero,
        itemCount: channels.length,
        separatorBuilder: (_, __) => const SizedBox(width: Sp.x2),
        itemBuilder: (context, i) {
          final ch = channels[i];
          final active = ch.id == current;
          return Center(
            child: SourcePill(
              label: ch.name,
              providerId: ch.id,
              active: active,
              secondary: true,
              onTap: () => onSelect(ch.id),
            ),
          );
        },
      ),
    );
    return SizedBox(height: 44, child: rail);
  }
}

/// 「查看全部」按钮
class _MoreButton extends StatelessWidget {
  const _MoreButton({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(6),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        hoverColor: colors.onSurface.withValues(alpha: 0.06),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  letterSpacing: 0,
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 2),
              Icon(
                AppIcons.chevron_right,
                size: 14,
                color: colors.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SourceFailureCard extends StatelessWidget {
  const _SourceFailureCard({
    required this.count,
    required this.message,
    required this.retrying,
    required this.onRetry,
    this.title,
  });

  final String? title;
  final int count;
  final String message;
  final bool retrying;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: Sp.x6),
      child: miuix.MiuixCard(
        child: Padding(
          padding: const EdgeInsets.all(Sp.x4),
          child: Row(
            children: [
              Icon(AppIcons.error_outline, color: colors.onSurfaceVariant),
              const SizedBox(width: Sp.x3),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title ?? '$count 个分类暂时无法加载',
                      style: const TextStyle(
                        fontSize: FontSizes.base,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: Sp.x1),
                    Text(
                      message,
                      style: TextStyle(
                        fontSize: FontSizes.sm,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: Sp.x3),
              ui.TextButton(
                onPressed: retrying ? null : onRetry,
                child: Text(retrying ? '正在重试' : '重试'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 空状态
class _EmptyState extends StatelessWidget {
  const _EmptyState({
    required this.icon,
    required this.title,
    required this.desc,
  });

  final IconData icon;
  final String title;
  final String desc;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    // ★ 内容带（t508）：整页空态在原版里也是 `.container` 的子节点、
    //   自身不带横向内边距 ⇒ 只该有页面根那**一层** 24。
    //   ⚠️ 这里原来是 24，页面根加带后会变成 ×2 ⇒ 归零。
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Sp.x16),
      child: Column(
        children: [
          Icon(
            icon,
            size: 56,
            color: colors.onSurfaceVariant.withValues(alpha: 0.4),
          ),
          const SizedBox(height: Sp.x4),
          Text(
            title,
            style: TextStyle(
              fontSize: FontSizes.base,
              fontWeight: FontWeight.w600,
              color: colors.onSurface,
            ),
          ),
          const SizedBox(height: Sp.x2),
          Text(
            desc,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: FontSizes.sm,
              color: colors.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

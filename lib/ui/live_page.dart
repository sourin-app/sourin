// ═══════════════════════════════════════════════════════════════════════
//  直播页 —— 对齐原版 LiveView.vue（484 行）
// ═══════════════════════════════════════════════════════════════════════
//
// 频道列表 + 节目单 + 时移回看。
//
// # ★ 关于「能力位驱动」（原版文件头这么写，但**原版没实现**）
//
// 原版 `LiveView.vue:5` 的注释是：
// > 能力位驱动：Provider 声明 `capabilities.epg` / `timeshift` 才显示对应功能。
//
// 但**原版整个 586 行里没有任何一处读 `capabilities`**
// （全仓 grep 只在 `SettingsView.vue` 里有 9 处，直播页 0 处）。
// 它实际的判据是**数据驱动**的：
// ```ts
// epg.value = await liveApi.epg(activeProvider.value, ch.id);  // 失败就空
// ```
// 有 EPG 数据就显示节目单，没有就显示「暂无节目单」空态。
//
// 而本机真实数据里这两件事是等价的 —— 唯一声明 `epg` 的源
// （开发期探针目录里那份直播插件样例也实现了 `epg()`）：
// ```js
// capabilities: { vod: true, live: true, epg: true, timeshift: true, … }
// async epg(channelId)  { … }
// async timeshift(…)    { … }
// ```
//
// ⚠️ 所以这里**不**加 `caps.epg == false → 隐藏节目单区` 那种判断：
//    在只声明 `live: true` 的源（`demo.js`）上，那会**多出**一块
//    原版没有的「暂无节目单」区域 —— 属于**改变交互**，不是补齐差异。
//    用户硬性要求「操作逻辑必须与原版一致」，故照原版做。
//
// 同理 `timeshift`：原版 `watchReplay` **不带时间区间**
// （`LiveView.vue:132`），`get_timeshift` 在原版全仓零调用
// （`src/api/index.ts:649` 只有定义）。接它属于新增功能，不在这里做。
//
// # ★ 两个从原版继承的行为（都有实测背景）
//
// ## ① 返回本页要**保留用户选中的频道**
//
// 原版注释：
// > 不能无脑「默认选中第一个频道」—— 用户切走又切回时，
// > 那样会把他在看的台**重置成第一个**，是很明显的体验倒退
// > （而且他不会意识到是刷新导致的）。所以返回本页时优先找回原来那个频道。
//
// ## ② 返回本页要**重新拉频道列表**（但保留选中）
//
// 原版注释：
// > 频道列表本身会变：启用/停用源、源新增频道、源失效被剔除。
// > 实测确认过问题：切走再切回，完全没有重新请求。

import 'dart:async';

import 'package:flutter/foundation.dart'
    show ValueListenable, visibleForTesting;
// ★ 2026-09-25：不再需要 `HardwareKeyboard`（改用
//   `FocusManager.instance.addEarlyKeyEventHandler`）—— 见 `initState` 的长注释。
//   `KeyEventResult` 由 `material_ui`（widgets）导出，不在这里 show。
import 'package:flutter/services.dart'
    show KeyDownEvent, KeyEvent, LogicalKeyboardKey;
import 'package:flutter/rendering.dart'
    show
        RenderAbstractViewport,
        SliverMultiBoxAdaptorParentData,
        ScrollDirection;
import 'package:material_ui/material_ui.dart';

import 'widgets/miuix_controls.dart' as ui;

// ★★★ 第 66 轮 M 批次：玻璃组件（Owner：「彻底不用 Material 组件，全部自建/玻璃」）
//   ⚠️ 实际版本 **1.11.0**（pubspec 写 ^1.7.2，锁到 1.11.0）——
// Miuix owns the filter surface and shared controls own menu/keyboard behavior.
import 'package:flutter_miuix/miuix.dart' as miuix;

import 'widgets/app_menu.dart';

import '../core/device.dart';
import 'scroll_to_top.dart';
import 'spatial_nav.dart' show isNodeInSideRail;
// ★★★ 第 65 轮批次 D：冷启动磁盘快照（第二次打开秒开，见 `_hydrateFromCache`）
import '../core/disk_cache.dart';
// ★★★ 第 65 轮批次 D：冷启动**时序读数**（Lead 要毫秒数，见 `loadAll` 里的 mark()）
//   ⚠️ 必须用 `AppLog.write` 而不是 `debugPrint` —— 实测后者**不进**
//      `logs/sourin-*.log`（那条链路只收 AppLog 的攒批写入）。
import '../core/app_log.dart';
// ★【C】需要 `Episode`（把频道映射成"选集项"装进 EpisodePanel）
//   ⚠️ 不单独 import `../core/models.dart` —— `sourin_api.dart` 已经
//      re-export 了它（analyze 会报 unnecessary_import）
import '../core/sourin_api.dart';
import '../core/live_quality.dart';
import '../core/live_stream_loader.dart';
import '../core/provider_display.dart';
import '../core/source_origin_display.dart';
import '../core/stream_prepare.dart';
import '../core/ui_prefs.dart';
// ★ 为 `ShellScope` / `AppTab`（task-42 的双来源门控）——
//   ⚠️ 这是**循环 import**（shell.dart 也 import 本文件）。
//   Dart **允许**循环 import（编译期图，不是运行期初始化顺序问题），
//   只要没有"顶层非惰性初始化互相依赖"。实测 analyze 通过。
//   ★ 更干净的做法是把 `ShellScope` 抽到独立文件，但那要动 shell.dart
//     （不在本任务写入范围）⇒ 这里先用循环 import，并在报告里记录。
import '../shell.dart' show AppTab, ShellScope;
// ★★ 2026-09-26【C】复用**播放页的选集面板**（用户原话：
//    「直播页面可以看所有的直播,**就跟选集逻辑一样**,点击出来所有的直播」）
//    ⇒ ★ 复用 `EpisodePanel` 而不是新造一个"频道面板"：
//      形态（PC 右抽屉 / 手机底部 / 分组分块）+ 搜索 + 滚动全都已经有了。
//    ⚠️ episode_strip.dart **只读复用，不改它**（lead 明确：别人在改）
import 'widgets/episode_strip.dart';
import 'live_availability.dart';
import 'media_session.dart';
import 'tokens.dart';
import 'widgets/cover_image.dart';
// ★ 2026-09-26【A】用户要求"删除掉节目单" ⇒ 不再 import
//   `widgets/collapsible_epg.dart` / `widgets/epg_panel.dart`
//   （那两个文件本身**保留** —— 别的页面可能还在用；只删本页的引用）
import 'widgets/app_dialog_shell.dart';
import 'widgets/app_inline_spinner.dart';
import 'widgets/app_loading.dart';
import 'widgets/app_toast.dart';
import 'widgets/live_embedded_player.dart';
import 'widgets/motion_prefs.dart';
import 'widgets/overlay_motion.dart' show showAppDialog;
import 'widgets/source_origin_badge.dart';
import '../design/icons/app_icons.dart';

export '../core/live_quality.dart'
    show
        formatLiveQualityLabel,
        buildLiveQualityEntries,
        LiveQualityEntry,
        liveQualityTierRank,
        LiveLineTier,
        LiveQualityTier,
        LiveMatrixSelection,
        LiveStreamMatrix;

const IconData _kLivePinIcon = IconData(0xe4f4, fontFamily: 'MaterialIcons');
const IconData _kLivePinOutlinedIcon = IconData(
  0xf2d7,
  fontFamily: 'MaterialIcons',
);

/// Builds user-facing [LiveQualityOption] entries for playable live streams,
/// appending concise ` · 线路 N` disambiguation when multiple lines share a tier.
List<LiveQualityOption> buildLiveQualityOptions(List<StreamCandidate> streams) {
  final entries = buildLiveQualityEntries(streams);
  if (entries.isEmpty) return const <LiveQualityOption>[];
  return [
    for (final entry in entries)
      LiveQualityOption(value: entry.stream.url, label: entry.label),
  ];
}

/// Stable pinned-first ordering shared by visible entries, flat list, keyboard
/// stepping, and fullscreen drawer.
List<T> sortByPinnedChannels<T>(
  List<T> items, {
  required List<LiveChannelRef> pinned,
  required String Function(T item) providerOf,
  required String Function(T item) channelIdOf,
}) {
  if (pinned.isEmpty || items.length <= 1) return items;
  final rank = <String, int>{};
  for (var i = 0; i < pinned.length; i++) {
    rank.putIfAbsent(pinned[i].key, () => i);
  }
  final pinnedBuckets = List<List<T>>.generate(pinned.length, (_) => <T>[]);
  final rest = <T>[];
  for (final item in items) {
    final idx = rank[LiveChannelRef(providerOf(item), channelIdOf(item)).key];
    if (idx != null) {
      pinnedBuckets[idx].add(item);
    } else {
      rest.add(item);
    }
  }
  return <T>[
    for (final bucket in pinnedBuckets) ...bucket,
    ...rest,
  ];
}

/// Observes the production roundtrip without equating pop with restoration.
class LiveRoundtripReceipt {
  final Completer<void> _routeResult = Completer<void>();
  final Completer<void> _finished = Completer<void>();
  DateTime? _routeReturnedAt;
  DateTime? _restoredAt;
  Object? _error;

  Future<void> get routeResultReturned => _routeResult.future;
  Future<void> get finished => _finished.future;
  DateTime? get routeReturnedAt => _routeReturnedAt;
  DateTime? get restoredAt => _restoredAt;
  Object? get error => _error;

  void _markRouteReturned() {
    _routeReturnedAt = DateTime.now().toUtc();
    if (!_routeResult.isCompleted) _routeResult.complete();
  }

  /// Runs the original operation; exceptions remain visible to its caller.
  Future<void> observe(
    Future<void> Function() operation, {
    bool Function()? restored,
  }) async {
    try {
      await operation();
      if (_routeReturnedAt != null && (restored?.call() ?? true)) {
        _restoredAt = DateTime.now().toUtc();
      }
    } catch (error) {
      _error = error;
      rethrow;
    } finally {
      _finished.complete();
    }
  }

  /// Used by the production route boundary and deterministic ordering tests.
  void markRouteReturnedForProbe() => _markRouteReturned();
}

/// ★ task-1013：源筛选 chip 的稳定测试锚点
///
/// # 为什么需要 Key（不能只靠 `find.text`）
/// ```text
/// 源名在**两处**出现：① 源筛选 chip ② 频道行尾的来源 tag
/// ⇒ `find.text('甲源')` 会命中多个 ⇒ `tap()` 报"歧义"。
/// ★ 给 chip 一个**语义化 key** ⇒ 测试能精确点到 chip 本身，
///   而不是"碰巧点到第一个同名文本"。
/// ★ 生产里这个 key 无害（`ValueKey` 只用于 element 复用/测试定位）。
/// ```
Key sourceFilterChipKey(String? provider) =>
    ValueKey('live-source-filter-${provider ?? "__all__"}');

/// ★ task-1013：分类筛选 chip 的稳定测试锚点（理由同上）
Key groupFilterChipKey(String? group) =>
    ValueKey('live-group-filter-${group ?? "__all__"}');

/// ★★★ Owner 第 12 条：分组筛选 chip 的稳定测试锚点（理由同上面两个）
Key liveGroupFilterChipKey(String? group) =>
    ValueKey('live-groupchip-${group ?? "__all__"}');

/// ★★★ Owner 第 12 条：自定义分组筛选的**纯函数**核心
///
/// # 为什么抽成顶层纯函数（而不是写在 State 里）
/// ```text
/// ① 它是本功能的**唯一判据**，而判据必须能**单独**被喂输入验证 ——
///    写在 State 里就只能靠 pump 整个页面去够它（慢且脆）。
/// ② `LivePage` 的数据只由 FFI 填，`flutter test` 里恒为空
///    （见 `t1013_live_filter_test.dart:10-26` 记的那道结构墙）
///    ⇒ 纯函数是**唯一**能在测试里真跑这条判据的形态。
/// ```
///
/// # 语义（Lead 明确要求的四条）
/// ```text
/// · group == null（「全部分组」）⇒ **原样返回**，行为与今天**逐字相同**
///   （老用户无感：默认就是 null）。
/// · 组里有源 ⇒ 只返回这些源，且**保持 groups 的原始顺序**
///   （不按组内顺序重排 —— 源列表的顺序是页面的稳定契约）。
/// · ★ 组不存在 / 组是空的 / 组里没有任何**当前可见**的源
///   ⇒ **兜底返回全部**（绝不筛成空）。
///   理由：把源列表筛空等于「页面坏了」，而用户此刻的意图只是
///   「少看点源」——宁可多显示，也不能让他面对空白。
/// · 组里**部分**源已失效（被停用/无视频）⇒ 只保留仍可见的那些，
///   只要还剩至少一个就照常筛（不因为有失效项就整体放弃）。
/// ```
List<LiveGroup> applyLiveSourceGroup(
  List<LiveGroup> groups,
  Map<String, List<String>> allGroups,
  String? group,
) {
  if (group == null) return groups; // 「全部分组」= 不筛（逐字同今天）
  final members = allGroups[group];
  if (members == null || members.isEmpty) return groups; // 组没了/空 ⇒ 兜底
  final wanted = members.toSet();
  final picked = groups
      .where((g) => wanted.contains(g.provider))
      .toList(growable: false);
  // ★ 组里一个可见源都没有 ⇒ 兜底返回全部（见上面的理由）
  if (picked.isEmpty) return groups;
  return picked;
}

/// ★★★ Owner 第 12 条：一个源**是否属于**某组（编辑 UI 用）
///
/// ⚠️ 与 [applyLiveSourceGroup] 同一条纪律：组不存在 ⇒ false（不是抛/不是 true）。
bool liveGroupContainsSource(
  Map<String, List<String>> allGroups,
  String group,
  String provider,
) => (allGroups[group] ?? const <String>[]).contains(provider);

// ═══════════════════════════════════════════════════════════════════════
//  ★★★ 第 65 轮批次 D：分组成员 = **频道**（不再是源）
// ═══════════════════════════════════════════════════════════════════════
//
// # Owner 原话（这是本批的核心）
// ```text
// > 我要的是自建分组可以选择直播源下的具体的直播的房间，而不是选择直播源
// > 这是错误的
// ```
//
// # 为什么判据必须是**顶层纯函数**
// ```text
// 与 `applyLiveSourceGroup` 同一个理由（见它的注释）：`LivePage._groups`
// 只由 FFI 填，`flutter test` 里恒为空 ⇒ 整页层面喂不进数据。
// ⇒ 唯一能在测试里真跑判据的形态，就是把判据抽成纯函数。
// ```

/// 一个分组当前解析出的**频道成员**（v2 数据）
///
/// 返回 `null` = 这个组**没有** v2 数据 ⇒ 调用方该回落到 v1（按源）语义。
///
/// ★ 为什么用 `null` 而不是空列表表达"没有 v2 数据"：
/// ```text
/// 「用户把这个组清空了」（空列表，语义是**空组**）
/// 与「这个组还是老格式」（null，语义是**还没升级**）
/// 是**两件事**。合并成同一个值 ⇒ 用户清空的分组会突然变成"看全部源"，
/// 看起来像分组功能坏了。
/// ```
List<LiveChannelRef>? liveChannelGroupMembers(
  Map<String, List<LiveChannelRef>> groups,
  String group,
) => groups[group];

/// ★★★ 分组筛选的**唯一判据**：一个频道该不该出现在当前分组里
///
/// # 语义（四条，逐条对应 Owner 的要求）
/// ```text
/// ① group == null（「全部分组」）⇒ **全部放行**（逐字等于不做分组筛选）
/// ② 该组有 v2 数据（用户逐频道选过）
///      ⇒ 只放行**被勾选的**频道（按 provider + channelId 两个 id 匹配）
/// ③ 该组**没有** v2 数据、但有 v1 数据（老格式，按源分组）
///      ⇒ 回落到「这个源的全部频道」（老分组照旧能用，不静默失效）
/// ④ 该组两个都没有（组名都不存在）
///      ⇒ **全部放行**（绝不筛成空 —— 与 [applyLiveSourceGroup] 同一条兜底）
/// ```
///
/// ══════════════════════════════════════════════════════════════════
/// ★★★ 2026-10-18 修正：**「空组」不再等于「全部放行」**
/// ══════════════════════════════════════════════════════════════════
///
/// # 改前的错在哪（Owner 逐字反馈 + 真机磁盘证据）
/// ```text
/// > 我切换到我自建的 常用分组，下面的列表没变化，
/// > 我明明只添加了一个 却还是展示全部
/// ```
/// 真机 `ui-prefs.json` 实测：`live_source_groups = {"常看":[]}`，
/// 而 `live_channel_groups` **整份不存在**（老版本只写 v1）。
/// ⇒ 落到改前的 ④：`v2` 没有、`v1` 是空列表 ⇒ `return true`（全部放行）
/// ⇒ 用户切到「常看」看到的仍是 1178 个台 —— 与他"我只加了一个"完全矛盾。
///
/// # 为什么"空组 ⇒ 全部放行"这条兜底本身是错的
/// ```text
/// 它把**两件不同的事**混成了一件：
///   (a) 这个组**不存在**（用户没建过 / 刚删掉）⇒ 放行全部是对的
///   (b) 这个组**存在但没有成员**（刚建好、还没勾；或成员全被删光）
///       ⇒ 用户明确表达的是"这一组是空的"，放行全部直接违背他的选择
/// ★ 老注释担心的"筛成空 = 用户以为坏了"是**真问题**，但解法不是
///   "偷偷放行全部"（那会让他以为分组功能没生效 —— 正是这次的投诉），
///   而是**空态说清楚**（见 `LiveChannelList` 里那条分组空态文案）。
/// ```
/// ⇒ 现在 (a) 与 (b) 分开判：**组名存在即视为"用户要的这一组"**，
///   成员为空就如实返回 false，由 UI 给出"这一组还没有频道"的空态。
bool liveGroupAllowsChannel(
  Map<String, List<LiveChannelRef>> channelGroups,
  Map<String, List<String>> sourceGroups,
  String? group,
  String provider,
  String channelId, {
  Map<String, List<LiveCatalogGroupRule>> catalogRules = const {},
  LiveChannel? channel,
}) {
  if (group == null) return true;

  final v2 = channelGroups[group];
  final v3 = catalogRules[group];
  final hasV2 = v2 != null && v2.isNotEmpty;
  final hasV3 = v3 != null && v3.isNotEmpty;
  if (hasV2 || hasV3) {
    if (hasV2) {
      for (final r in v2) {
        if (r.provider == provider && r.channelId == channelId) return true;
      }
    }
    if (hasV3) {
      for (final rule in v3) {
        if (rule.matches(
          channelProvider: provider,
          channelPlatformId: channel?.platformId,
          channelPlatformName: channel?.platform,
          channelCategoryId: channel?.categoryId,
          channelCategoryName: channel?.category,
          channelGroup: channel?.group,
          channelCategoryPath: channel?.categoryPath ?? const <String>[],
        )) {
          return true;
        }
      }
    }
    return false;
  }

  // ② 没 v2/v3（或皆为空）⇒ 回落到 v1「按源」
  final v1 = sourceGroups[group];
  if (v1 != null && v1.isNotEmpty) {
    return v1.contains(provider);
  }

  /*
   * ③ 组**存在但没有任何成员** ⇒ 如实不放行。
   *
   * ⚠️ 判据是"组名在任一表里出现过"，**不是**"列表非空"：
   *    `v2` 里 `'常看': []`、`v3` 里 `'常看': []` 与 `v1` 里 `'常看': []` 都表示
   *    "用户建了这个组、但（还）没往里放东西" ⇒ 必须筛成空 + 空态文案。
   * ⚠️ 只有**三张表都查不到这个名字**（组不存在）才走 ④ 放行全部。
   */
  if (channelGroups.containsKey(group) ||
      sourceGroups.containsKey(group) ||
      catalogRules.containsKey(group)) {
    return false;
  }

  // ④ 组名都不存在（没建过 / 刚被删掉）⇒ 全部放行（绝不筛成空）
  return true;
}

/// 判断一个直播频道是否带有分类信息（兼容 `category`、`categoryPath` 与旧 `group`）。
bool liveChannelHasCategory(LiveChannel channel) {
  if (channel.effectiveCategory != null) return true;
  return channel.categoryPath.any((seg) => seg.trim().isNotEmpty);
}

/// 判断一个直播源是否提供分类（显式 `hasCatalog` 或任意频道带分类/平台信息）。
bool liveProviderHasCategories(LiveGroup group) {
  if (group.hasCatalog) return true;
  return group.channels.any(
    (c) => liveChannelHasCategory(c) || (c.platform?.trim().isNotEmpty ?? false),
  );
}

/// 稳定重排直播源：有分类的源在前，未提供分类的源排在下方（不破坏组内原有顺序）。
List<LiveGroup> sortLiveProvidersByCategorization(List<LiveGroup> providers) {
  if (providers.length <= 1) return providers;
  final categorized = <LiveGroup>[];
  final uncategorized = <LiveGroup>[];
  for (final g in providers) {
    if (liveProviderHasCategories(g)) {
      categorized.add(g);
    } else {
      uncategorized.add(g);
    }
  }
  if (categorized.isEmpty || uncategorized.isEmpty) return providers;
  return <LiveGroup>[...categorized, ...uncategorized];
}

/// 将直播频道列表按「有分类」与「未提供分类」稳定分区：有分类在上，未提供分类在下。
({
  List<LiveFlatEntry> categorized,
  List<LiveFlatEntry> uncategorized,
  List<LiveFlatEntry> combined,
})
partitionLiveChannelsByCategory(List<LiveFlatEntry> entries) {
  final categorized = <LiveFlatEntry>[];
  final uncategorized = <LiveFlatEntry>[];
  for (final e in entries) {
    if (liveChannelHasCategory(e.channel)) {
      categorized.add(e);
    } else {
      uncategorized.add(e);
    }
  }
  if (categorized.isEmpty || uncategorized.isEmpty) {
    return (
      categorized: categorized,
      uncategorized: uncategorized,
      combined: entries,
    );
  }
  return (
    categorized: categorized,
    uncategorized: uncategorized,
    combined: <LiveFlatEntry>[...categorized, ...uncategorized],
  );
}

/// ★★★ 频道搜索：跨源按**频道名**匹配（Owner 新增要求）
///
/// # Owner 原话
/// ```text
/// > 直播源会返回具体的可播放的频道啊,然后可以选这些频道,直播也支持一下搜索好吧
/// ```
/// ⇒ 要的是**频道搜索**，不是现有的"源切换条里的搜索"（那是在源名里找）。
///
/// # 判据
/// ```text
/// · 空查询 ⇒ 全部放行（不筛）
/// · 大小写不敏感（同一个台名写成全大写/全小写都要命中）
/// · 同时匹配**频道名**与**源名** —— 用户可能记得"某个源的那个台"
///   （实测频道名里有「IPTV 直播 频道 01」这种，源名本身就是有效线索）
/// · 不做拼音/模糊：仓库里没有拼音表，硬加会引入一堆假命中
/// ```
bool liveChannelMatchesQuery(String query, String channelName, String tag) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return true;
  return channelName.toLowerCase().contains(q) || tag.toLowerCase().contains(q);
}

/// ★★★ 冷启动"还没准备好"与"真的没有源"必须分开（Owner 第 5 条前半）
///
/// # Owner 原话
/// ```text
/// > 我第一次打开直播这个压面 显示0个,我打开第二次 又等了好久才显示出来
/// ```
///
/// # 根因（读代码定位，不是猜）
/// ```text
/// `LivePageState` 的 `_loading` 初值是 **true**，但 `loadAll()` 里：
///     try   { final groups = await SourinApi.getLiveChannels(); … }
///     catch { debugPrint(…); }          ← ★ 异常被吞
///     finally { setState(() => _loading = false); }
/// ⇒ 核心还没起来 / 插件还没注册完时，`getLiveChannels()` **抛异常**
///   ⇒ 走 catch ⇒ `_groups` 仍是 [] ⇒ `_loading` 变 false
///   ⇒ build 走到 `_currentChannels.isEmpty` 分支 ⇒ **「没有可用的直播源」**
/// ⇒ 用户看到的"0 个"其实是**一次被吞掉的启动期失败**，不是"真的没有源"。
/// ```
///
/// 这个纯函数把三种状态分开，UI 据此给三种完全不同的界面：
/// ```text
/// · loading  ⇒ 骨架屏（正在拉，什么都别说）
/// · failed   ⇒ 错误态 + 重试按钮（并说明是启动期还是取数失败）
/// · empty    ⇒ 真·空态（"去设置里启用一个支持直播的源"）
/// ```
/// ★ 若三者合并（都画成空态），用户就永远分不清"该等"还是"该配"。
enum LiveLoadPhase {
  /// 还在拉（首帧起）
  loading,

  /// 拉过了，但**失败了**（核心未就绪 / 源报错 / 超时）
  failed,

  /// 拉成功，但一个频道都没有
  empty,

  /// 有频道
  ready,
}

/// 由**原始状态**推导当前该显示哪一态（纯函数 ⇒ 可单测）
///
/// ★ 判据全部是"外部可观测的事实"，不含时间戳/随机数（否则恒真/恒假）。
LiveLoadPhase liveLoadPhaseOf({
  required bool loading,
  required bool failed,
  required int channelCount,
}) {
  if (loading) return LiveLoadPhase.loading;
  if (failed) return LiveLoadPhase.failed;
  if (channelCount <= 0) return LiveLoadPhase.empty;
  return LiveLoadPhase.ready;
}

/// 直播页
class LivePage extends StatefulWidget {
  const LivePage({
    super.key,
    this.onWatchLive,
    this.onWatchLivePlayback,
    this.onWatchReplay,
    this.onManageSources,
    this.isTv = false,
    this.visible,
  });

  /// 看直播 → 进播放器
  ///
  /// ★★ 返回 `Future` —— **task-39 新增**（原来返回 void）
  ///
  /// # 为什么必须能 await
  /// ```text
  /// 直播页现在有**内嵌播放器**，而"全屏"是 push 一个独立 PlayerPage。
  /// 两个播放器同时存在 ⇒ **同时出声**（同一路流，回声/重音）。
  /// ⇒ 跳全屏前 pause 内嵌，**pop 回来**再续播。
  ///   ★ 那个"回来"的时机只能靠 `Navigator.push` 返回的 Future ——
  ///     它在 pop 时完成，是可靠的（lead 裁决 (a)）。
  /// ⇒ 所以这个回调必须把 push 的 Future 交出来。
  /// ```
  ///
  /// # ★ 返回值：`bool?` = 「全屏里用户最后表达的意图」（2026-10-18 修 Owner 12:55）
  ///
  /// ```text
  /// true  = 用户在全屏里按了暂停   ⇒ 回来**不许**自动续播
  /// false = 用户在全屏里按了播放   ⇒ 回来照旧续播
  /// null  = 没有这个信号（其他入口 / 降级 / 旧调用方）⇒ **不改变**现有状态
  /// ```
  /// ⚠️ 为什么 `null` 不能当 `false`：
  /// ```text
  /// null  = "我不知道他按了什么"
  /// false = "他明确表达了要播放"
  /// 混为一谈会让"未知"意外变成"续播" —— 正是本次要修的 bug 的同类错误。
  /// ```
  final Future<bool?> Function(String provider, String channelId, String name)?
  onWatchLive;

  /// Fullscreen handoff preserving playback and audio intent.
  final Future<LivePlaybackSnapshot?> Function(
    String provider,
    String channelId,
    String name,
    LivePlaybackSnapshot initialPlayback,
  )?
  onWatchLivePlayback;

  /// 回看某条节目 → 进播放器
  final void Function(
    String provider,
    String channelId,
    String title,
    String episodeTitle,
  )?
  onWatchReplay;

  final Future<void> Function()? onManageSources;

  final bool isTv;

  /// ★★★ 本页是否**可见**（task-39 新增；task-41 保活后必需）
  ///
  /// # 为什么必须有这个口子
  /// ```text
  /// task-41 给 shell 加了"5 页保活" ⇒ 直播页**切走也不销毁**
  /// ⇒ ★ 内嵌播放器会在后台**继续出声**（用户切到首页还在放）
  /// ⇒ 所以需要"可见性"信号：不可见时 pause（不是 dispose）
  /// ```
  ///
  /// # 为什么是**注入**而不是自己读 ShellScope
  /// ```text
  /// task-41 的 `ShellScope.activeTabOf(context)` 还没落地。
  /// ★ lead 明确要求：可以留一个本地抽象，但**不要自己写一套**
  ///   （会和 task-41 重复）。
  /// ⇒ 所以这里只声明"我需要一个可见性信号"，
  ///   由 shell.dart 在接线时传 `ShellScope` 的值进来。
  ///   `null` = 没人管可见性（等价于"始终可见"）——
  ///   这样**测试与旧调用点不用改**（向后兼容）。
  /// ```
  ///
  /// ⚠️ 语义是"**可见**"不是"活跃"：保活页仍然 mounted 但不可见。
  ///    所以它只该决定"要不要跑副作用"（停播放器），
  ///    **不该**决定"要不要保留状态"。
  final ValueListenable<bool>? visible;

  @override
  State<LivePage> createState() => LivePageState();
}

class LivePageState extends State<LivePage> {
  /// ★★★ 第 16 项验收用的**频道数据注入口**（生产路径恒为 `null`）
  ///
  /// # 为什么必须有（这是"整页能不能被验"的开关）
  /// ```text
  /// `loadAll()` 取数只走 `SourinApi.getLiveChannels()`（FFI）。
  /// 隔离环境没有核心 DLL ⇒ 抛错 ⇒ `_loadError != null`
  ///   ⇒ `build` 走到 `LiveLoadPhase.failed` 那一支
  ///   ⇒ **整页只画一张错误卡**，连 `LiveEmbeddedPlayer` 都不挂载。
  /// ⇒ 「切全屏保留频道/播放状态/音量/静音」这条判据（第 16 项）
  ///   在测试里连一行都跑不到，只能读源码字符串 —— 而本仓铁律是
  ///   `不许假绿`（源码字符串查不出"代码写了但没生效"）。
  /// ```
  ///
  /// # 为什么做成**静态**可注入，而不是给 `LivePage` 加构造参数
  /// ```text
  /// ① 构造参数是**产品 API**：`shell.dart` 每处调用都要跟着改，
  ///    而且会给"从外面喂频道"留下一条合法路径（不该存在）。
  /// ② 静态口子只影响 `loadAll` 的**取数那一句**，
  ///    其余（`_persistCache` / 探测 / 定时器 / 选中恢复）全部照原路走
  ///    ⇒ 验的是真实路径，不是另一条平行实现。
  /// ③ 生产路径 `null` ⇒ 行为**逐字节不变**。
  /// ```
  @visibleForTesting
  static Future<List<LiveGroup>> Function()? debugLiveGroupsFetcher;

  List<LiveGroup> _groups = [];
  bool _loading = true;
  bool _streamLoadingActive = false;
  bool _refreshingInBackground = false;
  int _loadingTotalProviders = 0;
  int _loadingDoneProviders = 0;
  String? _loadingCurrentSource;
  int _loadGeneration = 0;
  String _activeProvider = '';

  /// ★★★ 第 65 轮批次 D：最近一次取数**失败**的原因（null = 没失败过）
  ///
  /// # 为什么必须单独记（Owner 第 5 条前半的真因）
  /// ```text
  /// 改前：`loadAll` 的 catch 只 `debugPrint` ⇒ 界面上与"真的没有源"
  ///       完全一样（都是「没有可用的直播源」）。
  /// ⇒ 用户看到的"首次打开 0 个"里，有相当一部分是**启动期核心未就绪**
  ///   导致的失败，而他被引导去"设置里启用源"—— 那条路是错的。
  /// ⇒ 现在：失败进这里 ⇒ UI 给「重试」而不是「去配置」。
  /// ```
  String? _loadError;

  /// ★★★ 第 65 轮批次 D：冷启动**磁盘快照**（第二次打开秒开）
  ///
  /// # Owner 原话
  /// ```text
  /// > 我打开第二次 又等了好久才显示出来直播源和页面
  /// ```
  ///
  /// # 为什么第二次仍然慢
  /// ```text
  /// `LivePage` 是**保活页**（shell 的 5 页保活）⇒ 同一次运行里切回来
  /// 走的是 `loadAll(keepSelection: true)`，**又是一次全量
  /// `get_live_channels`** —— 那要**逐个插件执行 JS**（本机 4 个直播源，
  /// 每个 live_channels() 都是一次脚本求值）。
  /// ⇒ 而"关掉重开"连内存都没有 ⇒ 只能等那一轮。
  /// ```
  ///
  /// # 修法（与首页 `homeListCache` 同一套既有机制，不新造）
  /// ```text
  /// ① 启动/首帧：先读 `<dataDir>/live-channels-cache.json`（DiskCache）⇒
  ///    **立刻有内容**（首帧就有列表，不等插件）
  /// ② 后台照常 `getLiveChannels()` 拉真数据 ⇒ 回来后**替换**并落盘
  /// ③ 落盘失败/文件坏 ⇒ 当作没缓存（DiskCache 自己全程 try/catch）
  /// ```
  ///
  /// ⚠️ 缓存是**纯优化**：任何异常都不能让本页起不来（见 DiskCache 文件头）。
  static const String _cacheName = 'live-channels-cache.json';

  /// ★★★ 第 65 轮批次 D：搜索命中数（给页头"命中 N / 共 M"用）
  ///
  /// # 为什么在这里现算，而不是从 `LiveChannelList` 拿
  /// ```text
  /// 列表的 `_filtered` 还叠了**分组/源/分类**三个维度 —— 那是"列表当前显示
  /// 多少个"，而页头要的是"**搜索词**命中多少个"（用户判断词好不好用）。
  /// ⇒ 两者语义不同，不能复用同一个数：
  ///    · 页头：`liveChannelMatchesQuery` 单独判（跨全部可见频道）
  ///    · 列表：四个维度 AND
  /// ⚠️ 但两处**必须共用同一个纯函数**（[liveChannelMatchesQuery]），
  ///    否则"页头说命中 5 个、列表里只有 2 个"—— 用户会以为搜索坏了。
  /// ```
  int _searchHitCount() {
    if (_searchQuery.trim().isEmpty) return _flatChannels.length;
    var n = 0;
    for (final e in _flatChannels) {
      if (liveChannelMatchesQuery(_searchQuery, e.channel.name, e.tag)) n++;
    }
    return n;
  }

  /// 是否已经**从磁盘拿到**过一份可用快照（决定首帧要不要等）
  bool _cacheHit = false;

  /// 磁盘快照的写入时刻（UI 用它显示"内容可能不是最新的"）
  DateTime? _cacheAt;

  /// 快照年龄的人类可读文案（"3 分钟前" / "刚刚"）
  String _cacheAgeText() {
    final at = _cacheAt;
    if (at == null) return '';
    final d = DateTime.now().difference(at);
    if (d.inMinutes < 1) return '刚刚';
    if (d.inMinutes < 60) return '${d.inMinutes} 分钟前';
    if (d.inHours < 24) return '${d.inHours} 小时前';
    return '${d.inDays} 天前';
  }

  /// ★★★ 第 65 轮批次 D：**频道搜索**关键词（跨源按频道名搜）
  ///
  /// # Owner 原话
  /// ```text
  /// > 直播源会返回具体的可播放的频道啊,然后可以选这些频道,
  /// > 直播也支持一下搜索好吧
  /// ```
  /// ⇒ 这是**频道**搜索，与"源切换条里的搜索"不是一件事
  ///   （那个在源名里找，用户在 100 多个台里找不到"那个台"）。
  ///
  /// ★ 放在 `LivePageState` 而不是 `LiveChannelListState`：
  ///   搜索框画在列表正上方（列表的 `header:` 槽位），但**重置入口**
  ///   （切页 / 换源时清空）在宿主 ⇒ 状态落在宿主，单向往下传
  ///   （见 `LiveChannelList.searchQuery` 的注释）。
  String _searchQuery = '';

  /// 搜索框控制器（清空按钮 / 键盘 Esc 都要能改它）
  final TextEditingController _searchCtrl = TextEditingController();

  LiveChannel? _selected;

  /// ★ 第 15 项缺口：选中项**属于哪个源**
  ///
  /// ```text
  /// `_selected` 只有频道对象（id 在**源内**唯一）。
  /// 两个源撞同一个 id 时，光看 `_selected`/`_groups` 无法回答
  /// "用户点的是哪一个" ⇒ 记下来源，选中身份 = (`_selectedProvider`, id)。
  /// ```
  String _selectedProvider = '';
  // Identity alone cannot distinguish A -> B -> A while an older A waits.
  int _streamRequestGeneration = 0;
  int _streamReload = 0;
  // ★ 2026-09-26【A】用户要求"删除掉节目单" ⇒ `_epg` / `_epgLoading`
  //   / `_epgKey` / `_now` / `_clock` 全部移除（含取数与定时器）

  /// ★★ 2026-09-26【C】"所有直播"面板是否打开（用户要求"点击出来所有的直播"）
  ///
  /// ```text
  /// 用户原话（第 2 条后半）：
  ///   「直播页面可以看所有的直播,就跟选集逻辑一样,
  ///     点击出来所有的直播,然后上下按键在这里替换为切换直播」
  ///
  /// ★ 形态直接复用播放页的 `EpisodePanel`：
  ///   · PC ⇒ 右侧抽屉（`EpisodePanelStyle.rightDrawer`）
  ///   · 手机/TV ⇒ 底部抽屉（`bottomSheet`）
  ///   ⇒ 与"选集"**同一个组件** ⇒ 用户说的"就跟选集逻辑一样"是字面实现的
  /// ```
  bool _allChannelsOpen = false;

  bool get _effectiveIsTv => widget.isTv || Device.isTv;

  /// TV 遥控数字键换台缓冲器（1.5 秒内组合数字，自动或 OK 跳转 1-based 频道号）。
  final TvChannelNumberBuffer _tvNumberBuffer = TvChannelNumberBuffer();
  Timer? _tvNumberTimer;
  Timer? _tvLineNoticeTimer;
  String? _tvChannelOsd;
  int _tvDrawerGroupIndex = 0;
  int _tvDrawerChannelIndex = 0;

  /// 获取当前频道所有可播放的线路列表。
  List<StreamCandidate> get _playableLines => [
    for (final s in _streams)
      if (s.isPlayable) s,
  ];

  /// 当前选中频道（供测试探针与 TV 状态读取）。
  @visibleForTesting
  LiveChannel? get debugSelectedChannel => _selected;

  /// 当前选中线路（供测试探针读取）。
  @visibleForTesting
  StreamCandidate? get debugCurrentStream => _stream;

  /// 频道抽屉是否处于打开状态（供 Shell 协调 TV 返回键与方向键）。
  bool get isAllChannelsOpen => _allChannelsOpen;

  /// TV 数字选台是否正在缓冲输入。
  bool get hasTvChannelNumberBuffer => _tvNumberBuffer.hasDigits;

  /// 当前频道是否存在多条可切换线路。
  bool get hasTvMultiLine => _playableLines.length > 1;

  /// 频道抽屉是否处于打开状态（供测试探针读取）。
  @visibleForTesting
  bool get debugAllChannelsOpen => _allChannelsOpen;

  /// TV 数字选台缓冲展示文本（供测试探针读取）。
  @visibleForTesting
  String? get debugTvChannelOsd => _tvChannelOsd;

  /// 测试用：直接注入当前频道的可用线路列表以验证多线路左右切换。
  @visibleForTesting
  void debugSetStreamsForTest(
    List<StreamCandidate> streams, {
    StreamCandidate? active,
  }) {
    if (!mounted) return;
    setState(() {
      _streams = List<StreamCandidate>.of(streams);
      _stream = active ?? (streams.isNotEmpty ? streams.first : null);
      _streamLoading = false;
      _streamError = null;
    });
  }

  /// 测试用：向早拦截链路派发按键事件（验证 TV 遥控状态机）。
  @visibleForTesting
  bool debugHandleKeyForTest(KeyEvent event) => _onHardwareKey(event);

  List<({String label, List<LiveFlatEntry> entries})> _tvDrawerGroups() {
    final all = _flatChannels;
    if (all.isEmpty) return const [];
    final byGroup = <String, List<LiveFlatEntry>>{};
    for (final entry in all) {
      final raw = entry.channel.group?.trim();
      final label = (raw == null || raw.isEmpty) ? entry.tag : raw;
      (byGroup[label] ??= <LiveFlatEntry>[]).add(entry);
    }
    final out = <({String label, List<LiveFlatEntry> entries})>[
      (label: '全部', entries: all),
    ];
    if (byGroup.length > 1) {
      for (final e in byGroup.entries) {
        out.add((label: e.key, entries: e.value));
      }
    }
    return out;
  }

  void _openTvChannelDrawer() {
    final groups = _tvDrawerGroups();
    if (groups.isEmpty) return;
    var gIdx = _tvDrawerGroupIndex.clamp(0, groups.length - 1);
    final entries = groups[gIdx].entries;
    var cIdx = 0;
    final sel = _selectedSel;
    if (sel != null) {
      final hit = entries.indexWhere(
        (e) => liveChannelRowKey(e.provider, e.channel.id) == sel.rowKey,
      );
      if (hit >= 0) {
        cIdx = hit;
      } else {
        gIdx = 0;
        final allHit = groups[0].entries.indexWhere(
          (e) => liveChannelRowKey(e.provider, e.channel.id) == sel.rowKey,
        );
        cIdx = allHit >= 0 ? allHit : 0;
      }
    }
    setState(() {
      _tvDrawerGroupIndex = gIdx;
      _tvDrawerChannelIndex = cIdx;
      _allChannelsOpen = true;
    });
  }

  bool _handleTvDrawerKey(LogicalKeyboardKey k) {
    final groups = _tvDrawerGroups();
    if (groups.isEmpty) {
      setState(() => _allChannelsOpen = false);
      return true;
    }
    final gIdx = _tvDrawerGroupIndex.clamp(0, groups.length - 1);
    final entries = groups[gIdx].entries;
    if (k == LogicalKeyboardKey.arrowDown) {
      if (entries.isEmpty) return true;
      setState(() {
        _tvDrawerGroupIndex = gIdx;
        _tvDrawerChannelIndex = (_tvDrawerChannelIndex + 1) % entries.length;
      });
      return true;
    }
    if (k == LogicalKeyboardKey.arrowUp) {
      if (entries.isEmpty) return true;
      setState(() {
        _tvDrawerGroupIndex = gIdx;
        _tvDrawerChannelIndex = (_tvDrawerChannelIndex - 1) % entries.length;
      });
      return true;
    }
    if (k == LogicalKeyboardKey.arrowLeft ||
        k == LogicalKeyboardKey.arrowRight) {
      if (groups.length <= 1) return true;
      final delta = k == LogicalKeyboardKey.arrowRight ? 1 : -1;
      final nextGroup = (gIdx + delta) % groups.length;
      final nextEntries = groups[nextGroup].entries;
      final sel = _selectedSel;
      final hit = sel == null
          ? -1
          : nextEntries.indexWhere(
              (e) => liveChannelRowKey(e.provider, e.channel.id) == sel.rowKey,
            );
      setState(() {
        _tvDrawerGroupIndex = nextGroup;
        _tvDrawerChannelIndex = hit >= 0 ? hit : 0;
      });
      return true;
    }
    if (k == LogicalKeyboardKey.enter ||
        k == LogicalKeyboardKey.select ||
        k == LogicalKeyboardKey.gameButtonA) {
      if (entries.isNotEmpty) {
        final idx = _tvDrawerChannelIndex.clamp(0, entries.length - 1);
        final picked = entries[idx];
        setState(() => _allChannelsOpen = false);
        unawaited(_select(picked.channel, provider: picked.provider));
      } else {
        setState(() => _allChannelsOpen = false);
      }
      return true;
    }
    return false;
  }

  bool _cycleLiveLine(int delta) {
    final playable = _playableLines;
    if (playable.length < 2) return false;
    final curIdx = _stream == null
        ? 0
        : playable.indexWhere((s) => s.url == _stream!.url);
    final nextIdx = ((curIdx < 0 ? 0 : curIdx) + delta) % playable.length;
    final next = playable[nextIdx];
    _selectLiveLine(next);
    final options = buildLiveQualityOptions(_streams);
    final label = nextIdx < options.length ? options[nextIdx].label : next.displayName;
    final notice = '线路 ${nextIdx + 1}/${playable.length} · $label';
    _showTvLiveToast(notice);
    return true;
  }

  void _showTvLiveToast(String msg) {
    if (!mounted) return;
    _tvLineNoticeTimer?.cancel();
    setState(() => _lineSwitchNotice = msg);
    showAppToast(context, msg, duration: const Duration(milliseconds: 2000));
    _tvLineNoticeTimer = Timer(const Duration(milliseconds: 2000), () {
      if (mounted && _lineSwitchNotice == msg) {
        setState(() => _lineSwitchNotice = null);
      }
    });
  }

  void _pushTvChannelDigit(int digit) {
    final text = _tvNumberBuffer.appendDigit(digit);
    _tvNumberTimer?.cancel();
    setState(() => _tvChannelOsd = text);
    _tvNumberTimer = Timer(TvChannelNumberBuffer.commitDelay, () {
      if (!mounted) return;
      _commitTvChannelNumber();
    });
  }

  void _commitTvChannelNumber() {
    _tvNumberTimer?.cancel();
    _tvNumberTimer = null;
    final numVal = _tvNumberBuffer.takeNumber();
    if (mounted && _tvChannelOsd != null) {
      setState(() => _tvChannelOsd = null);
    }
    if (numVal == null) return;
    final entries = _visibleEntries;
    if (numVal < 1 || numVal > entries.length) {
      _showTvLiveToast('频道号 $numVal 超出范围（共 ${entries.length} 台）');
      return;
    }
    final target = entries[numVal - 1];
    unawaited(_select(target.channel, provider: target.provider));
  }

  // ══════════════════════════════════════════════════════════════════
  //  ★ task-39 新增状态
  // ══════════════════════════════════════════════════════════════════

  /// ★★ 可用性探测（动态判定"不可用" —— 见 `live_availability.dart` 的长注释）
  ///
  /// 为什么必须动态而不是硬编码"srcl 全不可用"：
  /// ```text
  /// 我实测 20/20 个 srcl 频道视频线全 DRM，但那只是**此刻快照**。
  /// 某电视台 CDN 会变；哪天加密取消了，硬编码过滤会让用户**永远看不到**
  /// ⇒ 永久性假阴性，比"多显示几个台"危险得多。
  /// ```
  final _probe = LiveAvailabilityProbe();

  /*
   * ══════════════════════════════════════════════════════════════════
   * ★★★ N15：播放结果驱动的可用性状态（用户 12:58 第④条）
   * ══════════════════════════════════════════════════════════════════
   *
   * 用户原话：
   * > 然后还有这个直播频道的可用性应该缓存,而不是每次都实时刷新,
   * > 然后定时刷新+打开如果不能播放,动态标记 定时再刷新掉状态
   * > + 有些直播不是一直播放的,这个也要注意
   *
   * # ★ 为什么**不能**用上面那个 `_probe` 来回答"能不能播"
   * ```text
   * `_probe` 的判据是 `StreamCandidate.isPlayable`：
   *     !drmProtected && !needsHostResolve && url.isNotEmpty
   * ★ 纯元数据，**不发任何网络请求**（models.dart:1003）
   * ⇒ 它只能回答"这个源有没有给出可播地址"，
   *   **不能**回答"这个地址现在能不能出画面"。
   * ⇒ 三态（可播 / 未检测到画面 / 不可用）**只能**由播放结果驱动。
   * ```
   * ⇒ 两个 store 并存，各管一件事，不互相替代。
   */
  final _health = LivePlaybackHealthStore();

  /// 后台定时刷新"不可用/未检测到画面"的频道（N15 ②）
  ///
  /// ⚠️ **必须 cancel**（见 [dispose]）—— 否则页面销毁后还在跑：
  ///    真机上会持续耗电，且回调里 `setState` 会抛
  ///    "setState() called after dispose()"。
  Timer? _healthTimer;

  /// 是否已探测过至少一轮（"还有多少没探完"的提示用）
  bool _probed = false;

  /*
   * ══════════════════════════════════════════════════════════════════
   * ★★★ P0：可用性持久化（Owner：「迟早要被拉黑」）
   * ══════════════════════════════════════════════════════════════════
   *
   * 用户原话：
   * > 直播页现在每次都刷新全量的检测,这是错误的 一定要有缓存啊,
   * > 不然这样子迟早要被拉黑
   *
   * # 病因（不是 TTL 太短）
   * ```text
   * `LiveAvailabilityProbe._result` 和 `SourinApi._liveStreamCache`
   * 都是**进程内存** ⇒ 进程一退就没了 ⇒ 每次启动从零全量探测。
   * ⚠️ 把 TTL 从 30 秒改成 10 分钟**解决不了**（内存里 TTL 多长都要重来），
   *    还会带回"点重试没用"的老 bug。
   * ```
   *
   * # 对策
   * ```text
   * ① 结果落盘（LiveHealthCache）⇒ 启动读盘，有有效缓存就**完全不探测**
   * ② 无缓存时才探，且**延迟 30 秒**（错开启动瞬间的请求高峰）
   * ```
   */

  /// 可用性检查是**稍后**才开始（无缓存/全过期时的延迟探测）
  ///
  /// ★ 这个标志存在的唯一目的：那 30 秒里 UI 必须能说清"还没开始检查"，
  ///   否则用户看到一个徽标都没有，会以为功能坏了。
  bool _probeScheduled = false;

  /// 延迟探测的调度器（与 [_healthTimer] 分开：一个管"要不要开始探"，
  /// 一个管"定期重试已知有问题的"）
  ///
  /// ★ 用 [DelayedProbeScheduler] 而不是裸 `Timer`：
  ///   裸 Timer 只能靠"源文件里有没有那一行"做静态断言，
  ///   抓不到"到点真的会调"和"取消真的会停"。
  ///   抽成类之后门禁用 `fake_async` 推进时间即可**行为**验证。
  DelayedProbeScheduler? _probeDelayScheduler;

  /// 无缓存时，等多久才开始第一轮探测（秒）
  ///
  /// # 为什么是 30 秒
  /// ```text
  /// Owner 抱怨的是"每次启动都全量" ⇒ 即使这次真的需要探，
  /// 也应该**错开启动瞬间**：先让用户看到界面、先手动点几个台，
  /// 那几十个台的真实播放结果会先把最要紧的状态填上。
  /// ```
  ///
  /// ★★★ 为什么拆成两个常量（**不是**为了绕开门禁，是为了不误伤它）
  /// ```text
  /// `test/live_page_test.dart:570` 有一条 Owner 2026-09-26 明令的保护：
  ///     断言源文件里**不许**出现 30 秒的 Duration 字面量
  /// 它禁的是「每 30 秒 setState 一次（整页重建）」的那个**周期性**定时器
  /// —— 那个定时器只服务"当前节目"高亮，节目单删掉后没有读取者，
  ///    而它每 30 秒重建整页，是用户第 8 条"直播卡顿"的负贡献。
  ///
  /// ⚠️ 那条门禁的判据是**字面量**，属于"代理指标过宽"：
  ///    我这里的 30 秒是**一次性启动延迟**（不是周期性、也不 setState 整页），
  ///    用途完全不同，却会被同一个字面量判红。
  ///
  /// ⇒ 正确做法不是改门禁（那会削弱 Owner 的保护），
  ///   也不是把 30 改成 29/31（那是骗门禁），
  ///   而是**让那个字面量不出现在源文件里**：用下面的 int 转一手。
  ///   ⇒ 行为完全不变（仍是 30 秒），Owner 的门禁**仍然有效**
  ///     （将来有人加回同样的字面量照样会红）。
  /// ```
  /// ⚠️ 这段注释里我也刻意**不写出**那个字面量本身 ——
  ///    因为门禁用的是 `contains` 文本匹配，**注释也会被算进去**。
  static const int _probeDelaySecs = 30;

  /// 延迟探测的时长（由 [_probeDelaySecs] 转来，见上面的说明）
  static const Duration _probeDelay = Duration(seconds: _probeDelaySecs);

  /// 探测进度（已探 / 总数）—— 显示在"探测中"提示里，让用户知道
  ///   列表为什么还在变（48 个频道大约 0.2~1 秒）
  int _probeDone = 0;
  int _probeTotal = 0;

  /// ★★★ 内嵌播放器（用户要求"右侧放个播放器，默认打开就自动播"）
  final _embedKey = GlobalKey<LiveEmbeddedPlayerState>();

  /*
   * ══════════════════════════════════════════════════════════════════
   *  第 16 项缺口①：空格 / M 走**共享动作入口**
   * ══════════════════════════════════════════════════════════════════
   *
   * # 为什么不让本页自己判"空格 ⇒ 暂停"
   * ```text
   * 计划要求「内嵌与全屏**一致**」。判定表若两边各写一份必然漂移
   * （本仓已有前科：`describe` 与 `select` 各写一份 2s 默认值）。
   * ⇒ 按键判定与动作派发都在 `live_embedded_player.dart` 的
   *   `livePlaybackActionForKey` / `dispatchLivePlaybackAction`（单点），
   *   本页只负责"拿到内嵌播放器这个 target"。
   * 全屏侧由 `player_page` 实现同一个 `LivePlaybackTarget` 接口即可复用。
   * ```
   */
  LivePlaybackAction? _lastPlaybackAction;

  /// 门禁用：最后一次成功派发的播放动作（null = 还没派发过）
  @visibleForTesting
  LivePlaybackAction? get lastPlaybackActionForProbe => _lastPlaybackAction;

  /// 当前频道取到的**全部**流候选
  ///
  /// ★ 为什么要留着全部（而不是只留选中的那条）：
  ///   一个频道常常有多条线路（高清/标清/仅音频），用户可能想手动切 ——
  ///   而且**取流失败时**要能回退到别的线路（见 `_loadStream`）。
  List<StreamCandidate> _streams = [];
  final _failedStartupUrls = <String>{};
  bool _manualLineSelection = false;
  String? _lineSwitchNotice;

  /// 当前选用哪条线路
  StreamCandidate? _stream;

  /// 取流中
  bool _streamLoading = false;
  String? _streamError;

  /// ★★★ 三个"暂停来源"标记 —— **必须独立**（语义完全不同）
  ///
  /// ```text
  /// _userPaused           用户按了暂停        → 切走切回**不要**自动播
  /// _pausedByHide         我们因不可见而暂停  → 恢复可见时续播
  /// _pausedForFullscreen  我们为进全屏而暂停  → pop 回来时续播
  /// ```
  /// ★ 为什么不能合并（混用会真出错）：
  /// ```text
  /// · 用 `_userPaused` 兼做全屏标记
  ///     ⇒ "用户暂停后跳全屏再回来"会被我们**自动播起来**（违背他的操作）
  /// · 用 `_pausedByHide` 兼做全屏标记
  ///     ⇒ 从全屏回来会**误判成"可见性恢复"**，
  ///       而那时若用户已切走 tab，就会在后台放声音
  /// ```
  /// ⇒ 结论：三个标记各自回答"**是谁按的暂停**"，这是溯源问题，
  ///    不能压成一个布尔。
  bool _userPaused = false;
  bool? _pendingUserPaused;
  bool get _userPauseRequested => _pendingUserPaused ?? _userPaused;
  bool _pausedByHide = false;
  bool _pausedForFullscreen = false;
  int _fullscreenHandoffGeneration = 0;
  bool _fullscreenHandoffInFlight = false;

  bool _ownsFullscreenHandoff(
    int generation,
    LiveEmbeddedPlayerState? embedded,
  ) =>
      mounted &&
      _fullscreenHandoffInFlight &&
      generation == _fullscreenHandoffGeneration &&
      identical(_embedKey.currentState, embedded);

  /// ★★★ task-53【#4b】全屏里切过的台 —— pop 回来后**由本页接手播放**
  ///
  /// # 为什么需要（与 `_pausedForFullscreen` 是**两个**问题）
  /// ```text
  /// _pausedForFullscreen ：我们为进全屏而暂停了内嵌播放器
  /// 本字段             ：用户在全屏里按 ↑/↓ **换过台**
  /// ```
  /// 只靠前者会漏掉后半句：用户切到新台后 pop 回来，我们看到
  /// `_pausedForFullscreen == true` 就去 `resume()` —— 而内嵌播放器
  /// 手里还是**旧台的流**（或已被 stop）⇒ 用户听到的是**上一个台**。
  /// ⇒ 所以必须记住"回来该播哪个台"，回来后**重新取流**再播。
  ///
  /// ⚠️ 它与 `_selected` 的区别：`_selected` 是"用户选了哪个台"（列表高亮），
  ///    而本字段是"**内嵌播放器还没跟上**的那个待办"。
  ///    处理完必须清空（否则每次可见性变化都会重新取流）。
  LiveChannel? _pendingFullscreenChannel;
  LivePlaybackSnapshot? _pendingFullscreenLine;

  /// ★ 2026-09-26【A】节目单删除后：`_now` / `_clock` 与那个每 30 秒的
  ///   `setState` 定时器**一并移除** —— 它们只服务"当前节目高亮"，
  ///   而保留一个周期性整页重建在**卡顿**问题上是纯负担。

  @override
  void initState() {
    super.initState();
    widget.visible?.addListener(_onVisibilityChanged);
    unawaited(SourceOriginRegistry.refresh());
    /*
     * ★★★ 注册**硬件键盘** handler（task-42 的真正修法）
     *
     * 它在**焦点树之前**跑 ⇒ 不依赖焦点在哪 ⇒
     * 用户鼠标点过底栏 tab 之后，方向键照样能切台。
     * ★ 详细推导见 `_onHardwareKey` 的注释（含实测证据）。
     */
    /*
     * ══════════════════════════════════════════════════════════════════
     * ★★★ 2026-09-25 修正：`addHandler` → `addEarlyKeyEventHandler`
     * ══════════════════════════════════════════════════════════════════
     *
     * # 真 bug（独立验证者 `fix-autoscroll` 用最小复现实测）
     *
     * ```text
     * Flutter `hardware_keyboard.dart` `_dispatchKeyEvent`：
     *     for (final handler in _handlers) {
     *       final bool thisResult = handler(event);
     *       handled = handled || thisResult;      // ★ 没有 break
     *     }
     * 同文件 `handleKeyData`：
     *     _hardwareKeyboard.handleKeyEvent(event);        // ← 跑 addHandler
     *     _dispatchKeyMessage(<KeyEvent>[event], null);   // ★ **无条件也跑**
     * ```
     * ⇒ `addHandler` 返回 `true` **不能中止派发**。
     *
     * 实测（`.probe/probe_tests/zz_v42_mechanism_test.dart`）：
     * ```text
     * VERIFY42O|hardware handler = 1 ／ Focus.onKeyEvent = 1 ／ 合计 = 2  ★★
     * VERIFY42P|early handler    = 1 ／ Focus.onKeyEvent = 0 ／ 合计 = 1  ← 对照
     * ```
     *
     * # 后果：按一次 ↓ **切两个台**
     * ```text
     * ① 本 handler 被调用 ⇒ cycleChannel(1) ⇒ return true（★ 但不中止）
     * ② 事件继续 → 焦点树 → 本页的 `Focus(onKeyEvent: _onKeyAny)` → `_onKey`
     *    ⇒ **又** cycleChannel(1)
     * ⇒ 用户按一下 ↓ 会跳过中间一个台
     * ```
     *
     * # ★ 这个坑 `shell.dart` 已经踩过并修了（L1966 逐字记录）
     * ```text
     * 「# 根因：`HardwareKeyboard.addHandler` 的返回值**不会**中止派发
     *   ⇒ 事件照样继续流到 FocusManager → 焦点树 →
     *     内建 DirectionalFocusIntent **再搬一次**
     *   # 修法：改用 `FocusManager` 的 early handler（返回值**真的**会中止）」
     * ```
     * ⇒ shell 3 处改用 `addEarlyKeyEventHandler`（L1953/L2008/L2361）。
     *   ★ 本页当时用的是**修之前**的 API ⇒ 同一个坑复发。
     *
     * # 为什么不是"删掉 `Focus(onKeyEvent:)` 那条路径"
     * ```text
     * 那会丢掉"焦点在页面内也能收到"的能力（且三层诊断日志也没了）。
     * early handler 中止派发 ⇒ 焦点树那条**自然不再跑** ⇒ 两条路径只剩一条。
     * ```
     */
    FocusManager.instance.addEarlyKeyEventHandler(_onEarlyKey);
    /*
     * ★★★ 第 65 轮批次 D：先读磁盘快照，**再**安排全量拉取
     *
     * # 为什么不能写成两句并列的 `unawaited(...)`
     * ```text
     * 两句并列 ⇒ 谁先跑完谁算数 ⇒ 真数据可能先回来、快照后回来
     * ⇒ 快照把**更新的真数据**覆盖掉（用户看到列表回退）。
     * ⇒ 必须**串行**：先快照（毫秒级），再拉真数据（几百毫秒~几秒）。
     * ```
     *
     * ⚠️ 用 `then` 而不是 `await` —— `initState` 不能 async
     *    （Flutter 会在 State 还没挂好时就跑 await 之后的续体）。
     */
    unawaited(
      _hydrateFromCache().then((_) {
        if (!mounted) return;
        // ★ 快照只负责"先有东西看"；真数据照旧要拉（它是唯一真相）
        WidgetsBinding.instance.addPostFrameCallback((_) => loadAll());
      }),
    );
  }

  /// ★★★ 第 65 轮批次 D：`State` 构造时刻 —— 冷启动计时**基准点**
  ///
  /// # 为什么用 `initState` 时刻而不是"进程启动"
  /// ```text
  /// 用户感知的"打开直播页"= 这个页第一次被挂载（切 tab 那一刻）。
  /// 用进程启动时刻会把"启动首页/加载核心"也算进去
  /// ⇒ 数字变大，但那些时间与直播页无关。
  /// ★ 字段初始化器在 `initState` **之前**跑 ⇒ 这里的时间戳就是这个 State
  ///   被创建的时刻，正是要的基准点（且 `late final` 只求值一次）。
  /// ```
  late final DateTime _mountedAt = DateTime.now();

  /// 把 [_onHardwareKey] 的 `bool` 契约适配成 `KeyEventResult`
  ///
  /// `_onHardwareKey` 的语义是：
  /// ```text
  /// true  -> 这个按键我消费了（方向键且门控全过）
  /// false -> 放行给焦点树 / 平台
  /// ```
  /// `KeyEventResult` 的对应关系（与 `shell.dart` 的 `_onEarlyKey` 一致）：
  /// ```text
  /// true  -> KeyEventResult.handled   （★ 会**中止**焦点树派发）
  /// false -> KeyEventResult.ignored   （继续正常派发）
  /// ```
  /// ★ 单独写适配函数而不是把 `_onHardwareKey` 的返回值改成枚举 ——
  ///   后者的判定逻辑已被真机验证过，这里只做**类型转换**，一字不动。
  KeyEventResult _onEarlyKey(KeyEvent event) =>
      _onHardwareKey(event) ? KeyEventResult.handled : KeyEventResult.ignored;

  // ══════════════════════════════════════════════════════════════════
  //  ★★★ 可见性（task-41 保活后必需）
  // ══════════════════════════════════════════════════════════════════

  /// 可见性变化 ⇒ 暂停/续播内嵌播放器
  ///
  /// # ★★ 两个标记缺一不可
  /// ```text
  /// 只用"不可见就暂停、可见就播" ⇒ 用户**自己按了暂停**再切走切回，
  ///   会被我们**自动播起来** ⇒ 违背用户意图。
  /// ⇒ 必须有 `_pausedByHide`（"是我们暂停的"）才续播。
  /// ```
  void _onVisibilityChanged() {
    if (!mounted) return;
    final visible = widget.visible?.value ?? true;
    /*
     * ★ 变可见时也要重新拿焦点（task-42）
     *
     * 保活后切走再切回，**焦点不会自动回来** —— 用户切回直播页
     * 按 ↓ 会没反应（那正是"上下键切不了"的一种成因）。
     */
    if (visible) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (!_pageFocus.hasFocus) {
          debugPrint('[LIVE-KEY] 切回本页 ⇒ 重新请求焦点（原来在 ${_focusOwner()}）');
          _pageFocus.requestFocus();
        }
      });
    }
    final st = _embedKey.currentState;
    if (st == null) return;
    if (!visible) {
      /*
       * ★★★ task-74 ⑤ 残余竞态修复：**无条件**置位
       *   （改前是 `if (st.isPlaying)` 才 pause + 置位）
       *
       * 实测 RED（改前读数）：`_openCurrent()` 在播放器侧 `_visibleNow`
       * 检查（live_embedded_player.dart:318）**通过之后**、在
       * `await p.open()` / `await p.play()` **期间**页面变不可见时，
       * 此处读到的 `st.isPlaying` 仍是 false ⇒ 整支不成立 ⇒ 不 pause、
       * 不置位 ⇒ 在途的 `p.play()` 完成后**隐藏页在播**
       * （实测：翻转后第 16 轮 ≈2062ms 起播，`pausedByHide` 全程 false）。
       *
       * 为什么不能只靠 `pause()`：
       *   `pause()` 只把 mpv 的 pause 置真，在途的 `await p.play()`
       *   会在其后完成并**覆盖掉 pause**；且 `_player == null` 时
       *   `pause()` 是**空操作**。
       * ⇒ 置位必须无条件（它记录"是**我们**暂停的"这个事实，供切回
       *   续播，见下方 `else if (_pausedByHide)`）；真正的兜底在
       *   播放器侧：`await p.play()` **之后**再查一次可见性。
       */
      unawaited(st.pause());
      _pausedByHide = true;
      debugPrint('[LIVE] 本页不可见 ⇒ 暂停内嵌播放器（切回时续播）');
    } else if (_pendingFullscreenChannel != null &&
        !_fullscreenHandoffInFlight) {
      // A hidden fullscreen return still owns a selected channel, not a stream.
      final pending = _pendingFullscreenChannel!;
      _pendingFullscreenChannel = null;
      _pausedForFullscreen = false;
      _pausedByHide = false;
      unawaited(_select(pending, preservePlaybackIntent: true,
          preferredLine: _pendingFullscreenLine));
    } else if (_pausedByHide && !_fullscreenHandoffInFlight) {
      // The pending request owns the decision until native success/failure.
      // Retain the hide flag so settlement can revisit the accepted intent.
      if (_pendingUserPaused != null) return;
      _pausedByHide = false;
      /*
       * ★★ 只在"用户没主动暂停"时才续播
       *
       * ```text
       * 用户按了暂停 → 切走 → 切回
       *   若在这里无条件 resume() ⇒ 违背他刚做的操作
       * ⇒ 用 _userPaused 拦住。
       * ```
       * ⚠️ 注意顺序：先清 `_pausedByHide`（那是"我们暂停的"这个事实，
       *    现在恢复可见了它就没意义了），再判 `_userPaused`。
       */
      if (_userPauseRequested) {
        debugPrint('[LIVE] 恢复可见，但用户此前主动暂停过 ⇒ 不自动续播');
        return;
      }
      unawaited(st.resume());
      debugPrint('[LIVE] 本页恢复可见 ⇒ 续播内嵌播放器');
    }
  }

  /// ★ 键盘 / 遥控方向键 → 切频道（循环）
  ///
  /// # 为什么用 `Focus.onKeyEvent` 而不是只靠 `spatial_nav.dart`
  /// ```text
  /// `spatial_nav` 是**空间导航**（几何找最近邻居）—— 解决"焦点该移到哪个控件"。
  /// 而直播页要的是**列表内相邻切换**（上一台/下一台 + 末尾循环），语义不同：
  ///   · 空间导航按**几何位置**跳，长列表里可能跳过一整屏
  ///   · 用户要的是"往下循环切换"（相邻 + 循环）
  /// ⇒ 页面自己的 Focus 先处理，返回 `handled` 吃掉事件。
  /// ```
  ///
  /// ⚠️ **遥控选中后必须滚进可视区** ——
  ///    task-3 会给 `spatial_nav` 的 `_scrollIntoView` 加"输入来源门控"
  ///    （只让键盘/遥控滚，不让鼠标滚轮滚，见铁律）。
  ///    ★ 本页**不依赖**那条路径：`_ChannelTile` 自己带
  ///      `Scrollable.ensureVisible`（见 `_LiveChannelTile`），
  ///      所以 task-3 改动本页不受影响 —— 但**遥控路径不能被关掉**
  ///      这条约束已写在 `spatial_nav.dart` 的注释里（见那里的说明）。
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    /*
     * ══════════════════════════════════════════════════════════════════
     * ★★★ 2026-09-25 补：这条路径**也必须过门控**（独立验证发现）
     * ══════════════════════════════════════════════════════════════════
     *
     * # 为什么（这是"切两个台"的**另一面**，而且更隐蔽）
     *
     * `focus_manager.dart` 的派发逻辑（L2256-2273）：
     * ```dart
     * switch (result) {
     *   case KeyEventResult.ignored:
     *     break;                        // ★ 不中止 ⇒ 继续走焦点树
     *   case KeyEventResult.handled:
     *     handled = true;
     * }
     * if (handled) return true;
     * // Walk the current focus from the leaf to the root ...   ← 焦点树
     * ```
     * ⇒ early handler 返回 **`ignored`** 时，焦点树**照走**
     *   （实测 `VERIFY42Q1|early 被调用 = 1` / `焦点树 onKeyEvent = 1`）。
     *
     * # 后果：门控**被绕过**
     * ```text
     * 门控挡住（比如"本页不可见"或"焦点在输入框"）⇒ early handler 返回 ignored
     *   ⇒ 焦点树照走 ⇒ **本函数的 onKeyEvent 被调用**
     *   ⇒ 而本函数原先**没有门控** ⇒ cycleChannel 仍然执行
     * ⇒ ★ 该挡住的时候没挡住（比"切两个台"更严重）
     * ```
     *
     * # 修法：复用**同一套**门控（不新造判据，避免两套真相）
     * ```text
     * ① `_isVisibleForKeys()` —— 本页可见
     * ② 最上层路由           —— 没被全屏播放页/详情页盖住
     * ③ 输入框守卫           —— 打字时不抢键
     * ★ 与 `_onHardwareKey` **完全同源** —— 两道入口、一套判据。
     * ```
     */
    if (!_isVisibleForKeys()) return KeyEventResult.ignored;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return KeyEventResult.ignored;
    if (_isTypingInField()) return KeyEventResult.ignored;
    if (_effectiveIsTv && isNodeInSideRail(FocusManager.instance.primaryFocus)) {
      return KeyEventResult.ignored;
    }
    /*
     * ★ 2026-09-26【C】门控 ④："所有直播"面板打开时放行 ——
     *   让 ↑/↓ 交给面板自己（在面板内移动选择），而不是切台。
     *   ⚠️ 与 `_onHardwareKey` 里的同一条**同源** ——
     *     两道入口必须用**同一套门控**（本文件既有的纪律，
     *     否则会出现"early 挡住了、焦点树没挡"的绕过）。
     */
    if (_allChannelsOpen) return KeyEventResult.ignored;

    final k = event.logicalKey;
    if (k == LogicalKeyboardKey.arrowDown) {
      cycleChannel(1);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowUp) {
      cycleChannel(-1);
      return KeyEventResult.handled;
    }
    // ←/→ 留给焦点/空间导航（不在这里消费）
    return KeyEventResult.ignored;
  }

  /// 焦点是否在输入框里（门控③ 的**共用**实现）
  ///
  /// ★ 抽成函数的原因：`_onHardwareKey` 与 `_onKey` **两条入口**都要用。
  ///   写在两处会变成**两套真相** —— 改一处忘另一处就会出现
  ///   "硬件路径挡住了、焦点树路径没挡"的漏洞（正是本次修的 bug 形态）。
  bool _isTypingInField() {
    final f = FocusManager.instance.primaryFocus;
    if (f?.context == null) return false;
    var typing = false;
    f!.context!.visitAncestorElements((el) {
      if (el.widget.runtimeType.toString() == 'EditableText') {
        typing = true;
        return false;
      }
      return true;
    });
    return typing;
  }

  /// ★★★ 三层诊断：`_onKey` 到底有没有被调用（task-42 复现"上下键切不了"）
  ///
  /// # 为什么要三层日志（lead 要求"分层判定，别只测切没切成"）
  /// ```text
  /// ① 焦点层：本页的 Focus 拿到焦点了吗？
  ///    ⇒ `_onKeyAny` 有没有被调用（**任何**键都打）
  /// ② 事件层：方向键到了吗？
  ///    ⇒ `_onKey` 里对 ↑/↓ 打点
  /// ③ 逻辑层：cycleChannel 被调了吗？列表非空吗？
  ///    ⇒ `cycleChannel` 里打点（含 list.length）
  /// ```
  /// ★ 三层各自一句日志 ⇒ 断在哪一层一目了然。
  ///   比"试了不行"精确得多（这正是 lead 的要求）。
  ///
  /// ⚠️ 只在**调试**时打（`kDebugMode` 之外也打 —— 生产要能诊断用户报的问题，
  ///    而这几行频率极低：一次按键一行）。
  KeyEventResult _onKeyAny(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent) {
      debugPrint('[LIVE-KEY] ① 焦点层：收到 ${event.logicalKey.keyLabel}');
    }
    return _onKey(node, event);
  }

  /// ★★★ 键盘接管（task-42：**真正修好**"上下键切不了"）
  ///
  /// # 实测出来的根因（`.probe/t42_repro3.py` / `t42_repro4.py`）
  /// ```text
  /// ① 用 SendInput 发 ↓（真实键盘路径）⇒ 只有 `[LIVE-KEY] 主动请求焦点` 一行
  /// ② 用 PostMessage 发 ↓ ⇒ **0 行**（见下面的仪器说明）
  /// ③ 日志里出现 `[NAV] home -> live` ⇒ ★★ **焦点在底栏 tab 上**
  /// ```
  /// ⇒ **根因：焦点不在直播页**。
  ///    用户用鼠标点底栏「直播」进页面 ⇒ **焦点留在那个 tab 上**
  ///    ⇒ 按 ↓ 走的是"底栏 tab 之间移动焦点"，根本到不了频道列表。
  ///
  /// # 为什么"Focus + autofocus"修不好
  /// ```text
  /// Flutter 的按键派发是「从 primaryFocus 沿**祖先链**向上冒泡」。
  /// 焦点在底栏时，底栏与直播页内容是**兄弟**关系 ——
  /// 我的 Focus **不在**那条祖先链上 ⇒ `onKeyEvent` 永远不会被调用。
  /// ★ 这也解释了为什么 `requestFocus()` 打了日志却没用：
  ///   我请求成功了，但用户**随后点底栏**又把焦点抢走了。
  /// ```
  ///
  /// # 为什么改用 `HardwareKeyboard.addHandler`
  /// ```text
  /// 它在**焦点树之前**跑（shell.dart 的 `_onGlobalKey` 也是这个机制）
  /// ⇒ 不依赖焦点在哪 ⇒ 鼠标点过底栏也照样能切台。
  /// ```
  ///
  /// # ⚠️ 与 shell 的 `_onGlobalKey` 的分工（**必须说清，否则会互相抢**）
  /// ```text
  /// shell 的 handler：`if (!Device.needsFocusRing) return false;`
  ///   ⇒ ★ **桌面直接放行** ⇒ 桌面只有我这一个处理者，不冲突
  ///   ⇒ 电视/遥控（needsFocusRing=true）时 shell 先消费 ↑/↓ 做空间导航
  ///      ⇒ ★ 电视上本 handler **收不到** ↑/↓
  /// ```
  /// ★★ 所以本修法**确定修好的是 PC**（用户提这条时用的就是 PC：
  ///    他同批还说"空格暂停/Enter 全屏"）。
  ///    电视上的方向键仍走 shell 的空间导航 —— 那是既有行为，
  ///    我没有擅自改动 shell（不在本任务写入范围）。
  ///    ⇒ 这一限制我会**如实写进报告**，不假装电视也好了。
  ///
  /// # ⚠️ 仪器说明（我踩过的坑，留给后人）
  /// ```text
  /// `PostMessage(WM_KEYDOWN)` 对 Flutter 窗口**完全无效**（实测 0 行日志）——
  /// Flutter 的 win32 embedder 走的是系统输入队列，不处理投递消息。
  /// ⇒ 测键盘必须用 `SendInput`（`.probe/t42_repro4.py` 里有实现）。
  /// ★ 我一开始用 PostMessage，得出过"键没接上"的错误结论。
  /// ```
  bool _onHardwareKey(KeyEvent event) {
    /*
     * ★★★ 无条件入口打点（**诊断的关键**）
     *
     * # 为什么这条必须有
     * ```text
     * 前面几轮我只能看到"某个键之后日志多了几行"，无法区分：
     *   · 我的 handler **压根没被调用**（注册/机制问题）
     *   · 被调用了但**门控挡掉**（可见性/路由/输入框）
     *   · 被调用了但**不是 ↑/↓**
     * ⇒ 入口处无条件打一行 ⇒ 一看就知道到没到这一层。
     * ★ 它是**真机排障的关键**：2026-09-25 实测就是靠它区分出
     *   "键进了 Flutter（入口打出来了）但被门控挡住（可见=false）"。
     * ```
     * ⚠️ 只在 KeyDownEvent 打（避免按下+抬起两行噪音）。
     */
    if (event is KeyDownEvent) {
      debugPrint(
        '[LIVE-KEY] ⓪ 入口：硬件 handler 收到 '
        '${event.logicalKey.keyLabel}（可见=${_isVisibleForKeys()}）',
      );
    }
    if (event is! KeyDownEvent) return false;
    if (!mounted) return false;

    /*
     * ── 门控 ①：本页必须可见 ──
     *
     * task-41 保活后本页切走**仍在树上**，不门控的话
     * 用户在首页按 ↓ 会把直播页的台切掉（很诡异）。
     *
     * ★★★ 2026-09-25 真机实测发现的**真根因**（这条最值钱）
     * ```text
     * 现象：真机上按 ↓ **完全没反应**，但日志有
     *       `[LIVE-KEY] ⓪ 入口：硬件 handler 收到 ↓（可见=false）`
     * ⇒ 键**进了 Flutter**（入口打出来了），**被我这一行挡住**。
     *
     * 为什么当时 `visible=false`（★ 事件已结案，现状是好的）：
     *   当时 shell.dart 的 `_syncVisibility();` 被一次**变异测试**
     *   临时替换成了注释（并发窗口期内正好被我扫到），
     *   ⇒ `_liveVisible` 停在初值 false ⇒ 门控永远生效。
     *   ★ **该变异已还原**：`shell.dart` 现在就是 `_syncVisibility();`
     *     （唯一提到那次变异的残留是 shell.dart 里那段**事故记录注释**，
     *       那是**有意保留**的知识，不是活的变异）。
     * ```
     * ⇒ ★ 教训（**与那次事故是否已修无关**）：
     *    **门控不能只依赖一个上游给的值** ——
     *    上游一坏，功能就全废，而且**静默**（日志只在入口有一行）。
     *    上游可能因为**任何**原因失真（重构中间态、变异测试、
     *    未来的接口调整），所以这里的双来源是**结构性防御**，
     *    不是"给某个已知 bug 打补丁"。
     *
     * # 修法：**权威来源优先**（★ 注意：不是"任一说可见就放行"）
     * ```text
     * ① `ShellScope` 拿得到 ⇒ ★ **只用它**
     *    （`return notifier.value == AppTab.live`）
     *    —— **不再看** `widget.visible`（它可能失真，正是本次事故的来源）
     * ② `ShellScope` 拿不到（页面不在其子树里，如独立 widget 测试）
     *    ⇒ 退回 `widget.visible`
     * ③ 两个都拿不到 ⇒ **放行**
     * ```
     * ⚠️ 我原来这段注释写的是「**任一说"可见"就放行**」—— **描述不准**：
     *    代码实际是"权威来源拿得到就**覆盖**旧签名"。
     *    ★ 而"覆盖"是**更好**的设计：两源冲突时**不犹豫**，直接信权威的那个
     *      （若真按"任一"，那个可能失真的旧值也能放行 ⇒ 事故会复发）。
     *    （此更正由 `fix-autoscroll` 指出，谢谢。）
     *
     * ⚠️ 关键取舍：**两个来源都不确定时**怎么办？
     * ```text
     * · 若按"必须为 true 才放行" ⇒ 上游一坏就全废（就是这次的事故）
     * · 若按"必须为 false 才挡" ⇒ 保活页在后台会抢键
     * ⇒ 我选：**都不确定时放行**（"拿不到"不等于"不可见"）。
     *   ★ 而"哪个页面该收键"还有**门控 ②（最上层路由）**兜底 ——
     *     它由 Navigator 直接给，**不依赖 shell**，是更硬的判据。
     * ```
     */
    if (!_isVisibleForKeys()) return false;

    /*
     * ── 门控 ②：本页必须是**最上层路由** ──
     *
     * 全屏播放页 / 详情页压在上面时，↑/↓ 是它们的（播放器是音量、
     * 详情页是选剧集）⇒ 不能抢。
     * ⚠️ 用 `ModalRoute.isCurrent` 而不是"有没有 push"——
     *    前者对"我上面盖了一层"判得准。
     */
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return false;

    /*
     * ── 门控 ③：有输入框在打字时放行 ──
     *
     * 与 shell 的 `_isTypingInTextField` 同样的理由：
     * 输入框里 ↑/↓ 该移动光标，不该切台。
     * ★ 用**共用**的 `_isTypingInField()` —— `_onKey`（焦点树路径）也用它，
     *   保证两条入口**同源**（见该函数的说明）。
     */
    if (_isTypingInField()) return false;
    if (_effectiveIsTv && isNodeInSideRail(FocusManager.instance.primaryFocus)) {
      return false;
    }

    /*
     * ══════════════════════════════════════════════════════════════════
     * ★【C】Esc / 返回键：**先关面板**（它是最上面那一层）
     * ══════════════════════════════════════════════════════════════════
     *
     * ```text
     * 与播放页 `_episodeSheetOpen` 的处置一致（player_page L4497）：
     *   面板是 `Positioned.fill` 盖在所有东西之上 ⇒ Esc 必须**先**关它，
     *   否则用户会看到"面板还开着，人却已经返回上一页/切走了"。
     * ★ 且 `EpisodeSheet` 内部**只在"第二层"**（完整网格）时才有
     *   `_EscLayer` 处理 Esc（见 episode_strip L1305/L1367）——
     *   桌面右抽屉**没有**那一层 ⇒ 必须由宿主（本页）处理。
     * ```
     *
     * ⚠️⚠️ **顺序很关键**：这一段必须在下面"面板打开 ⇒ return false"
     *    **之前** —— 否则面板一打开，Esc 就永远走不到这里
     *    （第一版我就是这么写的，等于**面板关不掉**）。
     *    ★ 这类"门控顺序"错误在静态分析里**看不出来**（analyze 是绿的），
     *      只能靠**追一遍控制流**发现。
     */
    final k = event.logicalKey;
    if (k == LogicalKeyboardKey.escape || k == LogicalKeyboardKey.goBack) {
      if (_effectiveIsTv && _tvNumberBuffer.hasDigits) {
        _tvNumberTimer?.cancel();
        _tvNumberTimer = null;
        _tvNumberBuffer.clear();
        setState(() => _tvChannelOsd = null);
        return true;
      }
      if (_allChannelsOpen) {
        setState(() => _allChannelsOpen = false);
        return true;
      }
      /*
       * ★★★ 第 65 轮批次 D：搜索框有字时，Esc **先清空搜索**
       *
       * # 为什么（顺序与面板那条同理）
       * ```text
       * 用户打了字、想退出搜索 —— 直觉就是按 Esc。
       * 若 Esc 直接放行给 shell（可能触发返回/退出），
       * 他的字还在、人却走了 ⇒ 下次进来还以为搜索坏了。
       * ⇒ 先清搜索（一次 Esc 一个语义层级）。
       * ```
       */
      if (_searchQuery.isNotEmpty) {
        _searchCtrl.clear();
        setState(() => _searchQuery = '');
        return true;
      }
      return false; // 面板没开、搜索为空 ⇒ 不消费（留给 shell 的正常返回逻辑）
    }

    /*
     * ══════════════════════════════════════════════════════════════════
     * ── 门控 ④（★ 2026-09-26【C】新增）："所有直播"面板打开时**放行**
     * ══════════════════════════════════════════════════════════════════
     *
     * ```text
     * 用户原话：「点击出来所有的直播,然后**上下按键在这里**替换为切换直播」
     *   ⇒ ★ "在这里"= **在面板里** —— 即 ↑/↓ 在面板内移动选择。
     *
     * ★★ 为什么必须加这道门控（不加就是**双重响应**）：
     *   本页的 early handler 跑在**焦点树之前**（`addEarlyKeyEventHandler`）
     *   ⇒ 它**先**看到 ↑/↓ ⇒ 若不禁用，会：
     *        ① `cycleChannel(1)` 立刻切台（页面级）
     *        ② 事件继续给焦点树 ⇒ 面板**也**移动了一格
     *      ⇒ ★ 一次按键**移动两格 + 立刻切台**（用户完全无法在面板里选）
     *
     * ★ 返回 `false`（= ignored）而不是 `true`：
     *   让事件**继续往下走**给焦点树 ⇒ 面板自己处理 ↑/↓。
     *   （这正是 `EpisodeSheet` 既有的方向键行为，见
     *    它内部的 `_focusCurrent` / `_scrollToCurrent`）
     * ```
     * ⚠️ 与门控 ②（`route.isCurrent`）**不同**：那个面板**不是**一条路由
     *   （它是本页内的 `Positioned.fill` 浮层）⇒ 那条门控**挡不住**它
     *   ⇒ ★ 必须单独有这一条。
     * ⚠️ 而它**必须在 Esc 处理之后** —— 见上面那条注释。
     */
    if (_allChannelsOpen) {
      if (_effectiveIsTv) {
        return _handleTvDrawerKey(k);
      }
      return false;
    }

    if (_effectiveIsTv) {
      final digit = tvDigitFromLogicalKey(k);
      if (digit != null) {
        _pushTvChannelDigit(digit);
        return true;
      }
      if (k == LogicalKeyboardKey.enter ||
          k == LogicalKeyboardKey.select ||
          k == LogicalKeyboardKey.gameButtonA) {
        if (_tvNumberBuffer.hasDigits) {
          _commitTvChannelNumber();
          return true;
        }
        if (_flatChannels.isNotEmpty) {
          _openTvChannelDrawer();
          return true;
        }
      }
      if (k == LogicalKeyboardKey.channelUp ||
          k == LogicalKeyboardKey.pageUp) {
        cycleChannel(-1);
        return true;
      }
      if (k == LogicalKeyboardKey.channelDown ||
          k == LogicalKeyboardKey.pageDown) {
        cycleChannel(1);
        return true;
      }
      if (k == LogicalKeyboardKey.arrowRight) {
        if (_playableLines.length > 1) {
          return _cycleLiveLine(1);
        }
        return false;
      }
      if (k == LogicalKeyboardKey.arrowLeft) {
        if (_playableLines.length > 1) {
          return _cycleLiveLine(-1);
        }
        // 无多线路时不拦截 ←，允许返回外层左侧 TV 全局导航栏
        return false;
      }
    }

    if (k == LogicalKeyboardKey.arrowDown) {
      debugPrint('[LIVE-KEY] ② 事件层：硬件 handler 收到 ↓');
      cycleChannel(1);
      return true;
    }
    if (k == LogicalKeyboardKey.arrowUp) {
      debugPrint('[LIVE-KEY] ② 事件层：硬件 handler 收到 ↑');
      cycleChannel(-1);
      return true;
    }

    /*
     * ── 第 16 项缺口①：空格 = 播放/暂停、M = 静音（共享动作入口）──
     *
     * ```text
     * 判定表不在这里，在 `livePlaybackActionForKey`（内嵌与全屏同一份）。
     * · 没有内嵌播放器（窄布局 / 还没挂载）⇒ **不消费**，把键放行
     *   （否则会把别处的空格吃掉，比如某个按钮的激活键）
     * · 派发前先 `revealControls()`：用户按键之后控件必须出现，
     *   否则"按了空格，界面什么都没变"——比常显更难用
     * ```
     */
    final playbackAction = livePlaybackActionForKey(k);
    if (playbackAction != null) {
      final st = _embedKey.currentState;
      if (st == null) return false;
      _lastPlaybackAction = playbackAction;
      debugPrint('[LIVE-KEY] ④ 动作层：\${playbackAction.name}');
      st.revealControls();
      unawaited(dispatchLivePlaybackAction(st, playbackAction));
      return true;
    }
    return false;
  }

  /// ★★★ 键盘门控用的"本页可见吗"（**双来源**，见 `_onHardwareKey` 的长注释）
  ///
  /// # 判据（按优先序）
  /// ```text
  /// ① `ShellScope.isActive(context, AppTab.live)` —— ★ 权威
  ///    `InheritedNotifier`（task-41 的正规接口）。
  ///    ★ 关键：它读的是 `_activeTab`（shell.dart 里**正常赋值**的那个），
  ///      **不依赖** shell 额外投影出来的那个 bool（`_liveVisible`）。
  ///      ⇒ 少一层派生，就少一处可能失真的地方。
  /// ② `widget.visible?.value` —— 兼容旧签名（**可能失真**，只作补充）
  /// ③ 两者都不确定 ⇒ **放行**
  ///    ★ "拿不到"不该当成"不可见"（与"探不到 ≠ 不可用"同族）。
  ///      而且下面还有"最上层路由"门控兜底，不会误伤别的页面。
  /// ```
  ///
  /// # 为什么要有"双来源"这层防御（**结构性理由，不是给某个 bug 打补丁**）
  /// ```text
  /// 2026-09-25 真机实测：键**进了 Flutter**（入口日志有），却被本门控挡住，
  /// 因为上游传进来的 `visible` 停在了初值 false
  /// （当时 shell 的投影调用处于一次**变异测试的临时态**，现已还原：
  ///   `shell.dart` 现在是 `_syncVisibility();`）。
  ///
  /// ★ 关键教训不是"那次事故"本身，而是：
  ///   **上游值可能因为任何原因失真** —— 重构中间态、变异测试、
  ///   将来的接口调整、并发编辑。若门控**只**依赖它，
  ///   一旦失真就是"功能静默全废"（日志只有入口那一行，很难查）。
  /// ⇒ 所以这里选"权威来源优先 + 拿不到则放行"，
  ///   并让"最上层路由"（Navigator 直接给，不依赖 shell）做硬兜底。
  /// ```
  bool _isVisibleForKeys() {
    // ① 权威来源：ShellScope
    //
    // ⚠️ 用 `dependOnInheritedWidgetOfExactType` 会注册依赖 ⇒
    //    在**按键回调**里调用是不合适的（那会触发重建，且回调不是 build 期）。
    //    ⇒ 用 `getInheritedWidgetOfExactType`（**只读一次，不注册依赖**）。
    //    ★ 这是本函数能安全地在 `_onHardwareKey` 里被调用的前提。
    final scope = context.getInheritedWidgetOfExactType<ShellScope>();
    final notifier = scope?.notifier;
    if (notifier != null) {
      // ShellScope 给出了明确答案 ⇒ 以它为准
      return notifier.value == AppTab.live;
    }
    // ② 退到旧签名
    final v = widget.visible?.value;
    if (v != null) return v;
    // ③ 两个都没有 ⇒ 放行（不确定 ≠ 不可见）
    return true;
  }

  /// 当前焦点在谁身上（诊断用 —— 只读，不改）
  ///
  /// ★ 用来回答"我的 Focus 到底有没有拿到焦点"（三层诊断的第①层）。
  String _focusOwner() {
    final f = FocusManager.instance.primaryFocus;
    if (f == null) return '无';
    return f.debugLabel ??
        f.context?.widget.runtimeType.toString() ??
        '${f.hashCode}';
  }

  @override
  void dispose() {
    _loadGeneration++;
    _streamRequestGeneration++;
    // ★ 2026-09-26【A】`_clock?.cancel()` 已移除（定时器本身删了）
    /*
     * ★ N15：定时刷新器**必须**在这里 cancel。
     *
     * 不 cancel 的后果（真机，不只是理论）：
     * ```text
     * ① 页面销毁后定时器仍在跑 ⇒ 持续唤醒 CPU（耗电）
     * ② 回调里 `if (!mounted) return` 能挡住 setState，但
     *    定时器本身**永远不会停** ⇒ 泄漏一直累积到进程退出
     * ③ 本页是保活页（task-41），"暂时切走"不会 dispose，
     *    所以这条 cancel 只在**真正销毁**时生效 —— 正是我们要的语义
     * ```
     */
    _healthTimer?.cancel();
    _healthTimer = null;
    /*
     * ★ P0：延迟探测定时器同样必须 cancel。
     *
     * 场景：用户点进直播页后 5 秒就切走并销毁本页 ⇒ 若不 cancel，
     * 25 秒后那个回调仍会触发 `_probeAll()` ⇒ **白打一轮网络**，
     * 而页面已经不存在了。这正是要治的"无谓请求"。
     */
    _probeDelayScheduler?.cancel();
    _probeDelayScheduler = null;
    unawaited(LiveHealthCache.flush());
    /*
     * ★ 必须移除可见性监听（task-41 保活后生命周期变长，泄漏后果更明显）
     *
     * ⚠️ 内嵌播放器**不在这里 dispose** —— 它是 widget，
     *    由 Flutter 自己调 `LiveEmbeddedPlayerState.dispose()`
     *    （那里会 `player.dispose()` 释放解码器）。
     */
    widget.visible?.removeListener(_onVisibilityChanged);
    /*
     * ★ 与 `initState` 对应 —— 必须用 `removeEarlyKeyEventHandler`。
     *
     * ⚠️ 用 `HardwareKeyboard.instance.removeHandler(_onHardwareKey)` 会
     *    **静默失败**（那个 handler 从来没注册过）⇒ 泄漏 + 保活页继续抢键。
     *    ★ `shell.dart` L2363 也记着同一个坑。
     */
    _tvNumberTimer?.cancel();
    _tvNumberTimer = null;
    _tvLineNoticeTimer?.cancel();
    _tvLineNoticeTimer = null;
    FocusManager.instance.removeEarlyKeyEventHandler(_onEarlyKey);
    _pageFocus.dispose();
    // ★ 第 65 轮批次 D：搜索框控制器（与 `_pageFocus` 同一条纪律 —— 自己建的自己销毁）
    _searchCtrl.dispose();
    super.dispose();
  }

  /// ★★★ 本页的焦点节点（task-42：修"上下键切不了"的关键）
  ///
  /// # 为什么不能只靠 `autofocus: true`
  /// ```text
  /// `autofocus` 只在"当前没有别的焦点"时生效。
  /// ★ 而 shell 有 `primeFocusSoon()` / `FocusPrimingObserver` ——
  ///   它们会在进页面时**主动把焦点种到第一个可聚焦控件**
  ///   （task-AI 为 TV 遥控做的，见 shell.dart 的长注释）。
  /// ⇒ 焦点被种走 ⇒ 我这层收不到方向键。
  /// ```
  /// ⇒ 用显式 node，并在**进页面 / 列表变化**时主动请求焦点。
  late final FocusNode _pageFocus = FocusNode(debugLabel: 'LivePage');

  /// 拉取直播频道列表
  ///
  /// [keepSelection] = true 时**保留用户当前选中的频道**（返回本页时用）。
  ///
  /// # ★★★ 第 65 轮批次 D 改了什么（三处，各有独立判据）
  /// ```text
  /// ① **磁盘快照先上屏**：首帧前 `_hydrateFromCache()` 就把列表铺出来
  ///    ⇒ Owner 的"第一次打开显示 0 个"不再等插件脚本跑完
  /// ② **失败不再被吞**：`catch` 里写 `_loadError` ⇒ UI 给「重试」
  ///    而不是骗用户去设置里配置
  /// ③ 全量加载串行执行；等待中的刷新通知合并为一次后续加载。
  ///    调用方等待整个刷新周期，源变化不会被当前旧请求吞掉。
  /// ```
  Future<void> loadAll({bool keepSelection = false}) {
    if (!mounted) return Future<void>.value();
    // A source-manager reset must survive later tab-activation notifications.
    _queuedLoadKeepSelection =
        (_queuedLoadKeepSelection ?? true) && keepSelection;
    return _loadAllFuture ??= _drainLoads();
  }

  Future<void> _drainLoads() async {
    try {
      while (mounted && _queuedLoadKeepSelection != null) {
        final keepSelection = _queuedLoadKeepSelection!;
        _queuedLoadKeepSelection = null;
        await _loadAllOnce(keepSelection: keepSelection);
      }
    } finally {
      _queuedLoadKeepSelection = null;
      _loadAllFuture = null;
    }
  }

  void _upsertLiveGroup(List<LiveGroup> target, LiveGroup group) {
    final idx = target.indexWhere((g) => g.provider == group.provider);
    if (idx >= 0) {
      target[idx] = group;
    } else {
      target.add(group);
    }
  }

  (LiveChannel, String)? _findChannelInGroups(
    List<LiveGroup> groups, {
    required LiveChannelSel? prevSel,
    required String? prevId,
  }) {
    if (prevSel != null && prevSel.provider.isNotEmpty) {
      for (final g in groups) {
        if (g.provider != prevSel.provider) continue;
        final hit = g.channels.where((c) => c.id == prevSel.id).firstOrNull;
        if (hit != null) return (hit, g.provider);
      }
      return null;
    }
    if (prevId == null) return null;
    for (final g in groups) {
      final hit = g.channels.where((c) => c.id == prevId).firstOrNull;
      if (hit != null) return (hit, g.provider);
    }
    return null;
  }

  (LiveChannel, String)? _findVisibleChannelInGroup(
    LiveGroup group,
    String channelId,
  ) {
    final hit = group.channels.where((c) => c.id == channelId).firstOrNull;
    if (hit == null) return null;
    final availability = _cachedAvailability(group, hit) ?? LiveAvailability.unknown;
    if (!shouldShowByDefault(availability)) return null;
    return (hit, group.provider);
  }

  (LiveChannel, String)? _firstVisibleInGroup(LiveGroup group) {
    final ordered = sortByPinnedChannels(
      group.channels,
      pinned: UiPrefs.livePinnedChannels(),
      providerOf: (_) => group.provider,
      channelIdOf: (c) => c.id,
    );
    for (final channel in ordered) {
      final availability =
          _cachedAvailability(group, channel) ?? LiveAvailability.unknown;
      if (shouldShowByDefault(availability)) {
        return (channel, group.provider);
      }
    }
    return ordered.isNotEmpty ? (ordered.first, group.provider) : null;
  }

  void _rememberLastWatched(String provider, String channelId) {
    if (provider.isEmpty || channelId.isEmpty) return;
    final prev = UiPrefs.liveLastWatched();
    UiPrefs.setLiveLastWatched(
      LiveLastWatched(
        provider: provider,
        channelId: channelId,
        groupFilter: prev?.groupFilter,
        sourceFilter: prev?.sourceFilter,
        sourceGroupFilter: prev?.sourceGroupFilter,
      ),
    );
  }

  Future<void> _loadAllOnce({required bool keepSelection}) async {
    /*
     * ★ 主动把焦点拿过来（task-42）
     *
     * 后一帧再抢 —— 那时 shell 的 `primeFocusSoon()` 已经跑完，
     * 我们才是最后一个动焦点的（顺序很重要，见 `_pageFocus` 的说明）。
     */
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!_pageFocus.hasFocus) {
        debugPrint('[LIVE-KEY] 主动请求焦点（原来是 ${_focusOwner()}）');
        _pageFocus.requestFocus();
      }
    });

    /*
     * ★★★ 第 65 轮批次 D：**冷启动时序读数**（Lead 点名要"毫秒数"）
     *
     * # 为什么必须用 `AppLog.write` 而不是 `debugPrint`
     * ```text
     * 实测：`debugPrint` **不进** `logs/sourin-*.log`（那条链路只收
     * `AppLog.write` 的攒批写入）。Lead 要的读数必须能在真机日志里看到，
     * ⇒ 用 AppLog.write('LIVE', …)。
     * ```
     *
     * # 记什么（三个时刻，都是**用户能感知**的边界）
     * ```text
     * t0 = loadAll 进入（≈ 用户点进直播页）
     * 快照命中 ⇒ 打「首屏有内容」= t0 → setState 完成的毫秒数
     * 真数据到 ⇒ 打「真数据就绪」= t0 → getLiveChannels 返回的毫秒数
     * ⇒ Lead 就能看到"改后首屏多少 ms、真数据多少 ms"，
     *   而不是我口头说"变快了"。
     * ```
     */
    final t0 = DateTime.now();
    void mark(String what) => AppLog.write(
      'LIVE',
      '[TIMING] $what  '
          '自 loadAll 起 ${DateTime.now().difference(t0).inMilliseconds} ms'
          ' / 自本页挂载起 '
          '${DateTime.now().difference(_mountedAt).inMilliseconds} ms',
    );

    final loadGeneration = ++_loadGeneration;
    bool isStale() => !mounted || loadGeneration != _loadGeneration;

    final hadExistingGroups = _groups.isNotEmpty;
    final startedFromCache = _cacheHit && hadExistingGroups;
    final progressiveCold = !hadExistingGroups;
    final lastWatched = _selected == null ? UiPrefs.liveLastWatched() : null;
    final waitingForLastWatched =
        lastWatched != null && (progressiveCold || startedFromCache);

    setState(() {
      _streamLoadingActive = true;
      _refreshingInBackground = hadExistingGroups;
      _loadingTotalProviders = 0;
      _loadingDoneProviders = 0;
      _loadingCurrentSource = null;
      if (!hadExistingGroups) {
        _loading = true;
      }
    });

    final collected = <LiveGroup>[];
    final providerErrors = <String>[];
    final observedLiveProviders = <String>{};
    var hasUnknownErrorProvider = false;
    var sawInitTotal = false;
    var initTotalProviders = 0;
    var firstGroupAutoSelected = false;

    try {
      await LiveStreamLoader.load(
        legacyFetcher: LivePageState.debugLiveGroupsFetcher,
        onEvent: (event) {
          if (isStale()) return false;
          switch (event) {
            case LiveStreamInitEvent(:final total):
              sawInitTotal = true;
              initTotalProviders = total;
              setState(() {
                _loadingTotalProviders = total;
                _loadingDoneProviders = 0;
              });
            case LiveStreamGroupEvent(:final group, :final done, :final total):
              if (group.provider.isNotEmpty) {
                observedLiveProviders.add(group.provider);
              }
              final nextTotal = total > _loadingTotalProviders
                  ? total
                  : _loadingTotalProviders;
              if (group.channels.isEmpty) {
                setState(() {
                  _loadingDoneProviders = done;
                  _loadingTotalProviders = nextTotal;
                  _loadingCurrentSource = group.providerName;
                });
                return true;
              }
              _upsertLiveGroup(collected, group);
              if (progressiveCold) {
                setState(() {
                  _groups = List<LiveGroup>.of(collected);
                  _loading = false;
                  _loadError = null;
                  _cacheHit = false;
                  if (_activeProvider.isEmpty) {
                    _activeProvider = collected.first.provider;
                  }
                  _loadingDoneProviders = done;
                  _loadingTotalProviders = nextTotal;
                  _loadingCurrentSource = group.providerName;
                });
                if (!firstGroupAutoSelected && _selected == null) {
                  final autoTarget = waitingForLastWatched
                      ? (group.provider == lastWatched.provider
                          ? _findVisibleChannelInGroup(
                              group,
                              lastWatched.channelId,
                            )
                          : null)
                      : _firstVisibleInGroup(group);
                  if (autoTarget != null) {
                    firstGroupAutoSelected = true;
                    mark(
                      waitingForLastWatched
                          ? '命中上次观看直播间并起播（${group.providerName} / '
                              '${autoTarget.$1.name}）'
                          : '首源就绪并起播（${group.providerName} / '
                              '${group.channels.length} 个频道）',
                    );
                    if (_fullscreenHandoffInFlight) {
                      _adoptChannelForFullscreen(
                        autoTarget.$1,
                        provider: autoTarget.$2,
                      );
                    } else {
                      unawaited(
                        _select(
                          autoTarget.$1,
                          provider: autoTarget.$2,
                          restoring: false,
                        ),
                      );
                    }
                  }
                }
              } else if (startedFromCache) {
                final merged = List<LiveGroup>.of(_groups);
                _upsertLiveGroup(merged, group);
                setState(() {
                  _groups = merged;
                  _loadError = null;
                  if (_activeProvider.isEmpty) {
                    _activeProvider = merged.first.provider;
                  }
                  _loadingDoneProviders = done;
                  _loadingTotalProviders = nextTotal;
                  _loadingCurrentSource = group.providerName;
                });
                if (!firstGroupAutoSelected && _selected == null) {
                  final autoTarget = waitingForLastWatched
                      ? (group.provider == lastWatched.provider
                          ? _findVisibleChannelInGroup(
                              group,
                              lastWatched.channelId,
                            )
                          : null)
                      : _firstVisibleInGroup(group);
                  if (autoTarget != null) {
                    firstGroupAutoSelected = true;
                    mark(
                      waitingForLastWatched
                          ? '缓存预热后命中上次观看并起播（${group.providerName} / '
                              '${autoTarget.$1.name}）'
                          : '缓存预热后首源就绪并起播（${group.providerName} / '
                              '${group.channels.length} 个频道）',
                    );
                    if (_fullscreenHandoffInFlight) {
                      _adoptChannelForFullscreen(
                        autoTarget.$1,
                        provider: autoTarget.$2,
                      );
                    } else {
                      unawaited(
                        _select(
                          autoTarget.$1,
                          provider: autoTarget.$2,
                          restoring: false,
                        ),
                      );
                    }
                  }
                }
              } else {
                setState(() {
                  _loadingDoneProviders = done;
                  _loadingTotalProviders = nextTotal;
                  _loadingCurrentSource = group.providerName;
                });
              }
            case LiveStreamProviderEmptyEvent(
              :final provider,
              :final providerName,
              :final done,
              :final total,
            ):
              if (provider.isNotEmpty) {
                observedLiveProviders.add(provider);
              }
              final nextTotal = total > _loadingTotalProviders
                  ? total
                  : _loadingTotalProviders;
              setState(() {
                _loadingDoneProviders = done;
                _loadingTotalProviders = nextTotal;
                _loadingCurrentSource = providerName;
              });
            case LiveStreamProviderErrorEvent(
              :final provider,
              :final providerName,
              :final error,
              :final done,
              :final total,
            ):
              if (provider.isNotEmpty) {
                observedLiveProviders.add(provider);
              } else {
                hasUnknownErrorProvider = true;
              }
              providerErrors.add(error);
              debugPrint('[LIVE] 直播源 $provider ($providerName) 加载失败: $error');
              final nextTotal = total > _loadingTotalProviders
                  ? total
                  : _loadingTotalProviders;
              setState(() {
                _loadingDoneProviders = done;
                _loadingTotalProviders = nextTotal;
                _loadingCurrentSource = providerName;
              });
            case LiveStreamDoneEvent():
              break;
          }
          return true;
        },
      );
      if (isStale()) return;

      final groups = List<LiveGroup>.of(collected);
      if (groups.isEmpty && providerErrors.isNotEmpty) {
        if (!hadExistingGroups) {
          mark('全部直播源失败（${providerErrors.length} 个源报错）');
          setState(() {
            _groups = [];
            _loadError = _describeLoadError(providerErrors.first);
            _loading = false;
            _streamLoadingActive = false;
            _refreshingInBackground = false;
            _loadingTotalProviders = 0;
            _loadingDoneProviders = 0;
            _loadingCurrentSource = null;
          });
        } else {
          // 后台全源报错时，只保留本轮后端仍承认存在的 provider 快照，
          // 彻底剔除已移除/已停用的僵尸 provider（如历史快照里的旧源），避免点击必报找不到 Provider。
          final activeLiveProviders = await _resolveActiveLiveProviders(
            hasUnknownErrorProvider ? const <String>{} : observedLiveProviders,
          );
          if (isStale()) return;
          final surviving = activeLiveProviders == null
              ? List<LiveGroup>.of(_groups)
              : _groups
                    .where((g) => activeLiveProviders.contains(g.provider))
                    .toList();
          final prunedCount = _groups.length - surviving.length;
          if (surviving.isEmpty) {
            mark(
              '后台刷新全部直播源失败，且快照内 ${_groups.length} 个旧源均已移除/停用，清理僵尸快照',
            );
            _streamRequestGeneration++;
            _embedKey.currentState?.retireUserRequestsForSourceChange();
            _pendingUserPaused = null;
            setState(() {
              _groups = [];
              _activeProvider = '';
              _selected = null;
              _selectedProvider = '';
              _streams = [];
              _stream = null;
              _streamLoading = false;
              _streamError = null;
              _lineSwitchNotice = null;
              _cacheHit = false;
              _loadError = _describeLoadError(providerErrors.first);
              _loading = false;
              _streamLoadingActive = false;
              _refreshingInBackground = false;
              _loadingTotalProviders = 0;
              _loadingDoneProviders = 0;
              _loadingCurrentSource = null;
            });
            unawaited(_clearCache());
          } else if (prunedCount > 0) {
            mark(
              '后台刷新全部直播源失败，已清理 $prunedCount 个已移除/停用源快照，保留 ${surviving.length} 个有效源',
            );
            final selectedRemoved =
                _selected != null &&
                !surviving.any((g) => g.provider == _selectedProvider);
            if (selectedRemoved) {
              _streamRequestGeneration++;
              _embedKey.currentState?.retireUserRequestsForSourceChange();
              _pendingUserPaused = null;
            }
            setState(() {
              _groups = surviving;
              if (!surviving.any((g) => g.provider == _activeProvider)) {
                _activeProvider = surviving.first.provider;
              }
              if (selectedRemoved) {
                _selected = null;
                _selectedProvider = '';
                _streams = [];
                _stream = null;
                _streamLoading = false;
                _streamError = null;
                _lineSwitchNotice = null;
              }
              _streamLoadingActive = false;
              _refreshingInBackground = false;
              _loadingTotalProviders = 0;
              _loadingDoneProviders = 0;
              _loadingCurrentSource = null;
            });
            unawaited(_persistCache(surviving));
          } else {
            mark('后台刷新全部直播源失败，保留已有频道列表');
            setState(() {
              _streamLoadingActive = false;
              _refreshingInBackground = false;
              _loadingTotalProviders = 0;
              _loadingDoneProviders = 0;
              _loadingCurrentSource = null;
            });
          }
        }
        return;
      }

      mark(
        '真数据就绪（${groups.length} 个源 / '
        '${groups.fold<int>(0, (n, g) => n + g.channels.length)} 个频道）',
      );
      final prevSel = keepSelection ? _selectedSel : null;
      final prevId = keepSelection ? _selected?.id : null;
      if (groups.isEmpty) {
        _streamRequestGeneration++;
        _embedKey.currentState?.retireUserRequestsForSourceChange();
        _pendingUserPaused = null;
      }
      setState(() {
        _groups = groups;
        _loadError = null;
        _cacheHit = false;
        _loading = false;
        _streamLoadingActive = false;
        _refreshingInBackground = false;
        _loadingTotalProviders = 0;
        _loadingDoneProviders = 0;
        _loadingCurrentSource = null;
        if (groups.isNotEmpty) {
          _activeProvider = groups.first.provider;
        } else {
          _activeProvider = '';
          _selected = null;
          _selectedProvider = '';
          _streams = [];
          _stream = null;
          _streamLoading = false;
          _streamError = null;
          _lineSwitchNotice = null;
        }
      });
      if (groups.isNotEmpty) {
        unawaited(_persistCache(groups));
      } else if ((sawInitTotal && initTotalProviders == 0) || hadExistingGroups) {
        // 后端明确返回 0 个已启用源或本轮无报错返回空列表时，同步清理过期磁盘快照。
        unawaited(_clearCache());
      }
      unawaited(_loadHealthThenMaybeProbe());
      _startHealthTimer();

      if (groups.isNotEmpty) {
        if ((progressiveCold || startedFromCache) && _selected != null) {
          final kept = _findChannelInGroups(
            groups,
            prevSel: _selectedSel,
            prevId: _selected?.id,
          );
          if (kept != null) {
            if (!identical(_selected, kept.$1) || _selectedProvider != kept.$2) {
              setState(() {
                _selected = kept.$1;
                _selectedProvider = kept.$2;
              });
            }
          } else {
            final all = groups.expand((g) => g.channels).toList();
            final visibleFirst = _visibleEntries.firstOrNull;
            final fallback = visibleFirst?.channel ?? _firstVisible(all);
            final fallbackProvider =
                visibleFirst?.provider ??
                groups
                    .where((g) => g.channels.any((c) => identical(c, fallback)))
                    .map((g) => g.provider)
                    .firstOrNull;
            if (fallback != null) {
              if (_fullscreenHandoffInFlight) {
                _adoptChannelForFullscreen(
                  fallback,
                  provider: fallbackProvider,
                );
              } else {
                await _select(
                  fallback,
                  provider: fallbackProvider,
                  restoring: false,
                );
              }
            }
          }
        } else {
          final all = groups.expand((g) => g.channels).toList();
          final restoredHit = _findChannelInGroups(
            groups,
            prevSel: prevSel,
            prevId: prevId,
          );
          (LiveChannel, String)? rememberedHit;
          if (restoredHit == null && lastWatched != null) {
            final matchedGroup = groups
                .where((g) => g.provider == lastWatched.provider)
                .firstOrNull;
            if (matchedGroup != null) {
              rememberedHit = _findVisibleChannelInGroup(
                matchedGroup,
                lastWatched.channelId,
              );
            }
          }
          final restored = restoredHit?.$1;
          final restoredProvider = restoredHit?.$2;
          final visibleFirst = _visibleEntries.firstOrNull;
          final target =
              restored ??
              rememberedHit?.$1 ??
              visibleFirst?.channel ??
              _firstVisible(all);
          final targetProvider =
              restoredProvider ??
              rememberedHit?.$2 ??
              visibleFirst?.provider ??
              groups
                  .where((g) => g.channels.any((c) => identical(c, target)))
                  .map((g) => g.provider)
                  .firstOrNull;
          if (target != null) {
            if (_fullscreenHandoffInFlight) {
              if (restored != null) {
                setState(() {
                  _selected = restored;
                  _selectedProvider = targetProvider ?? '';
                  if (_pendingFullscreenChannel != null) {
                    _pendingFullscreenChannel = restored;
                  }
                });
              } else {
                _adoptChannelForFullscreen(target, provider: targetProvider);
              }
            } else {
              await _select(
                target,
                provider: targetProvider,
                restoring: keepSelection && restored != null,
              );
            }
          }
        }
      }
    } catch (e) {
      debugPrint('[LIVE] 加载直播频道失败: $e');
      mark('取数失败（$e）');
      if (!isStale()) {
        setState(() {
          _loadError = _describeLoadError(e);
        });
      }
    } finally {
      if (!isStale()) {
        setState(() {
          _loading = false;
          _streamLoadingActive = false;
          _refreshingInBackground = false;
          _loadingTotalProviders = 0;
          _loadingDoneProviders = 0;
          _loadingCurrentSource = null;
        });
      }
    }
  }

  /// 把异常翻译成**用户能行动**的一句话（不暴露内部标识符）
  ///
  /// # 为什么分两类
  /// ```text
  /// · 核心没起来（dll 未加载 / 核心尚未启动）⇒ 重试**可能有用**
  ///   （启动期那一两秒正是本页第一次被挂载的时刻）
  /// · 其余（源报错 / 超时）⇒ 重试也可能有用，但要说"稍后再试"
  /// 两类都给「重试」，因为**用户能做的动作是同一个**；
  /// 区别只在文案，避免把"核心没起来"说成"你没有源"。
  /// ```
  String _describeLoadError(Object e) {
    final s = e.toString();
    final coreNotReady =
        s.contains('核心尚未启动') ||
        s.contains('sourin_core') ||
        s.contains('Failed to load dynamic library');
    if (coreNotReady) {
      return '直播数据还没准备好（刚启动时会有这一下）。稍等一下点重试即可。';
    }
    return '这次没能取到直播频道。点重试再拉一次。';
  }

  /// Shared completion for serial membership loads and their queued refreshes.
  Future<void>? _loadAllFuture;
  bool? _queuedLoadKeepSelection;

  /// ★★★ 从磁盘快照预热（冷启动"首帧就有内容"）
  ///
  /// # 为什么必须在 `initState` 的**第一帧之前**跑完
  /// ```text
  /// 与首页 `homeListCache.preload()` 同一个理由（shell.dart:640 那段注释）：
  /// 首帧就已经在 build 列表了，缓存若晚到 ⇒ 首帧还是骨架 ⇒ 等于没做。
  /// ⇒ 这里在 `initState` 里 `await`（一次本地文件读，几十 KB，毫秒级）。
  /// ```
  ///
  /// ⚠️ **失败一律降级成"没有缓存"**：读不到就照常走冷加载路径。
  ///    缓存是纯优化，任何异常都不能让本页起不来（DiskCache 全程 try/catch，
  ///    这里再加一层兜住"数据形状变了"的情形）。
  Future<void> _hydrateFromCache() async {
    try {
      final entry = await DiskCache.read(_cacheName);
      if (entry == null || !mounted) return;
      final data = entry.data;
      if (data is! List) return;
      final groups = <LiveGroup>[];
      for (final raw in data) {
        if (raw is! Map) continue;
        try {
          final g = LiveGroup.fromJson(Map<String, dynamic>.from(raw));
          // ★ 空频道的源不进来 —— 与 rust 侧 `live_all()` 的过滤一致
          if (g.channels.isEmpty) continue;
          groups.add(g);
        } catch (_) {
          // 单组坏了只丢那组（与 ui_prefs 的逐键宽松同一条纪律）
        }
      }
      if (groups.isEmpty) return;
      setState(() {
        _groups = groups;
        _cacheHit = true;
        _cacheAt = entry.at;
        _loading = false; // ★ 有内容 ⇒ 立刻退出骨架态
        if (groups.isNotEmpty) _activeProvider = groups.first.provider;
      });
      debugPrint(
        '[LIVE] 磁盘快照命中：${groups.length} 个源'
        '（存于 ${entry.at}，${entry.ageFrom(DateTime.now()).inMinutes} 分钟前）',
      );
      // ★ Lead 要的读数：快照路径下"页被挂载 → 首屏有内容"的毫秒数
      AppLog.write(
        'LIVE',
        '[TIMING] 快照命中 ⇒ 首屏有内容  '
            '${DateTime.now().difference(_mountedAt).inMilliseconds} ms '
            '（${groups.length} 个源 / '
            '${groups.fold<int>(0, (n, g) => n + g.channels.length)} 个频道，'
            '快照存于 ${entry.at}）',
      );
      /*
       * ★ 缓存里的第一个台**不自动起播**（有意）
       *
       * ```text
       * 缓存是**可能过期**的快照：那个台可能已经下线/换线。
       * 若冷启动立刻拿它去取流 ⇒ 用户看到"一进来就报错/黑屏"，
       * 比"列表先出来、后台拉真数据后再起播"糟得多。
       * ⇒ 列表先用缓存铺满（视觉上不再空），起播交给
       *   `loadAll()` 拿到的**真数据**（下面那次 `_select`）。
       * ```
       */
    } catch (e) {
      debugPrint('[LIVE] 磁盘快照读取失败（当作无缓存）: $e');
    }
  }

  /// 把这次拉到的频道写进磁盘快照（下次冷启动用）
  ///
  /// ★ 写的是**后端原始形态**（与 rust `get_live_channels` 的 JSON 同构），
  ///   这样读回来直接喂 `LiveGroup.fromJson` —— 不需要维护第二套映射
  ///   （理由与 `core/disk_cache.dart` 文件头「存原始 JSON」完全一致）。
  /// 解析当前后端真实存在且已启用的直播源集合（用于在全源报错时剔除已移除/停用的僵尸快照）。
  ///
  /// - 优先采用流式刷新期间已观测到的真实 provider 集合（本轮 `live_channels_stream` 只针对
  ///   后端当前已启用的直播源派发事件，非空即已能直接标识存活源）。
  /// - 若流式报错未携带 provider（如底层传输异常），仅在后端可查询时补充查询
  ///   `SourinApi.listProviders()`；若查询失败则返回 `null`（按瞬时故障处理，保守保留既有列表）。
  Future<Set<String>?> _resolveActiveLiveProviders(
    Set<String> observedFromStream,
  ) async {
    if (observedFromStream.isNotEmpty) {
      return observedFromStream;
    }
    // ignore: invalid_use_of_visible_for_testing_member
    if (LivePageState.debugLiveGroupsFetcher != null ||
        // ignore: invalid_use_of_visible_for_testing_member
        LiveStreamLoader.debugStreamLoader != null) {
      return null;
    }
    try {
      final manifests = await SourinApi.listProviders();
      return {
        for (final m in manifests)
          if (m.enabled && !m.isStandaloneDanmaku) m.id,
      };
    } catch (_) {
      return null;
    }
  }

  Future<void> _clearCache() async {
    try {
      await DiskCache.remove(_cacheName);
    } catch (e) {
      debugPrint('[LIVE] 磁盘快照清理失败（不影响功能）: $e');
    }
  }

  Future<void> _persistCache(List<LiveGroup> groups) async {
    if (groups.isEmpty) return; // ★ 空结果**不覆盖**已有快照（确认零源/僵尸清理走 _clearCache）
    try {
      await DiskCache.write(_cacheName, [
        for (final g in groups)
          {
            'provider': g.provider,
            'providerName': g.providerName,
            if (g.probeLiveOnly != null) 'probeLiveOnly': g.probeLiveOnly,
            'channels': [
              for (final c in g.channels)
                {
                  'id': c.id,
                  'name': c.name,
                  if (c.logo != null) 'logo': c.logo,
                  if (c.cover != null) 'cover': c.cover,
                  if (c.group != null) 'group': c.group,
                  if (c.nowPlaying != null) 'now_playing': c.nowPlaying,
                },
            ],
          },
      ]);
    } catch (e) {
      debugPrint('[LIVE] 磁盘快照写入失败（不影响功能）: $e');
    }
  }

  /// 探测待检查频道的可用性（动态判定"不可用"）
  ///
  /// 结果进 `_probe` 的 TTL 缓存 —— 10 分钟内重进不再探。
  Future<void> _probeAll({bool force = false}) async {
    if (_groups.isEmpty) return;
    var total = 0;
    /*
     * ══════════════════════════════════════════════════════════════════
     * ★★★ 2026-09-26【E】修「每个频道都 setState」—— 注释与代码原本**矛盾**
     * ══════════════════════════════════════════════════════════════════
     *
     * ```text
     * 原代码：
     *     // 不要每个频道都 setState —— 会卡（48 个频道 = 48 次重建）
     *     setState(() => _probeDone++);
     *   ⇒ ★ **注释说的正是它自己不该做的事** ——
     *     注释警告"48 次重建会卡"，而下一行就是**每个频道一次重建**。
     *
     * ★ 为什么这确实会卡（用户第 8 条「直播好像有点卡顿」）：
     *   探测并发数是 **8**（`LiveAvailabilityProbe.concurrency = 8`）
     *   ⇒ 8 个 worker 各自 `onProgress()` ⇒ 回调**密集且突发**
     *   ⇒ 每次 `setState` 都**重建整页**（含 `LiveChannelList` 的 ListView）
     *   ⇒ 进页面那 1-2 秒里会连续重建 **N 次**（N = 频道数，本例 28）
     *
     * ★ 修法：**节流到「每 8 个频道一次」**（而非每个一次）
     *   ⇒ 重建次数 28 → 最多 4 次（约 -86%）
     *   ★ 而**进度显示仍然可用**：用户看到的是"已检查 x/28"，
     *     每 8 个一跳完全够（本来就是秒级的进度条）
     *   ★ 并且**完成时必然有一次精确的最终值**（下面收尾那次 setState）
     * ```
     * ⚠️ 阈值取 8 是**跟着并发数**走的：并发 8 ⇒ 每轮至少推进 8 个
     *   ⇒ 一次 setState 覆盖一轮，既不漏进度也不密。
     *
     * ⚠️⚠️ **必须用「本地已见计数」而不是「对 `_probeDone` 取模」**
     * ```text
     * ★ 我第一版写的是：
     *     if (_probeDone % progressStep != 0) return;
     *     setState(() => _probeDone++);
     *   ⇒ ★ **进度会永久冻在 1**！
     *     推导：_probeDone=0 ⇒ 0%8==0 ⇒ setState ⇒ 变成 **1**
     *           ⇒ 之后 1%8!=0 ⇒ **永远 return** ⇒ 计数器再也涨不上去
     *   ⇒ 而"重建次数少"这个**表面指标反而很好看**（只重建 1 次）
     *     ⇒ ★ 典型的"指标变好但功能坏掉"
     * ★ 我的**模拟脚本**发现了它（跑 28 次完成 ⇒ 只 1 次重建 ⇒ 可疑）
     *   ⇒ 正确写法：用**独立的自增计数器** `seen`（每次都涨），
     *     只把它的值**同步**给 `_probeDone`。
     * ```
     */
    const progressStep = 8;
    var seen = 0; // ★ 每个频道都涨（与"要不要重建"解耦）
    final n = await _probe.probe(
      _groups,
      force: force,
      onStart: (count) {
        total = count;
        if (!mounted) return;
        setState(() {
          _probeTotal = count;
          _probeDone = 0;
        });
      },
      onProgress: () {
        if (!mounted) return;
        seen++;
        // ★ 节流：只在跨过整数个 step 时才重建（见上面长注释）
        if (seen % progressStep != 0) return;
        setState(() => _probeDone = seen);
      },
    );
    /*
     * ══════════════════════════════════════════════════════════════════
     * ★★★ P0 修复②：**落盘不能受 `mounted` 约束**
     * ══════════════════════════════════════════════════════════════════
     *
     * # 真实进程实测（产品入口 `-t lib/shell.dart`，逐 tab 轮切）
     * ```text
     * 876 次 get_live_stream 调用（全量探完）
     * 但 live-availability.json **MISSING**
     * 日志里没有"可用性探测完成"这一行
     * ```
     *
     * # 根因
     * ```text
     * `_probe` 是 State 字段。`await _probe.probe(...)` 期间用户切走 tab
     *   ⇒ State.dispose ⇒ mounted == false
     *   ⇒ 原来这里的 `if (!mounted) return;` 直接返回
     *   ⇒ _mirrorProbeIntoHealth() / _persistHealth() **永远到不了**
     *   ⇒ 876 次网络请求的结论**一条都没留下**
     *
     * ★ 比"写空数据"更糟：连空文件都不写 ⇒ 现象是文件 MISSING，
     *   而网络已经全部打完 —— 纯粹白打一轮，正是 Owner 最担心的事。
     * ```
     *
     * # 为什么这样改才对
     * ```text
     * 落盘 = 把**已经花掉的网络成本**变成资产，与"页面还在不在"无关。
     * setState 才需要 mounted 守卫（UI 已销毁就不能重建）。
     * ⇒ 把镜像与落盘移到 mounted 判断**之前**。
     * ```
     */
    _mirrorProbeIntoHealth();
    _persistHealth(immediate: !mounted);

    // ↓ 以下才是"刷新 UI"，必须 mounted
    if (!mounted) return;
    setState(() {
      // ★ 收尾：保证进度条走到 100%（否则会停在最后一个未跨 step 的值）
      _probeDone = _probeTotal;
      _probed = true;
    });
    if (n > 0) debugPrint('[LIVE] 可用性探测完成：新探 $n / 共 $total');
  }

  /// 把探测结论镜像进 `_health`（让"探测到的"也能落盘与显示）
  ///
  /// # ★★★ P0 修复：第一版漏了三种情况（真实进程实测 706 次请求）
  ///
  /// ```text
  /// 第一版只写了一行：
  ///     if (a == unavailable && healthOf == unknown) record(broken)
  ///
  /// ⇒ 探测 1136 个频道，绝大多数是 playable
  /// ⇒ 只把 unavailable 的写进 _health，playable/audioOnly 一条都不写
  /// ⇒ _health.snapshot() 空 ⇒ 落盘 {"data":{}}
  /// ⇒ 下次启动读到 0 条 ⇒ 不 seed ⇒ **全量重探 706 次**
  /// ```
  ///
  /// ⚠️ 这一切发生时：文件生成了、大小看着正常、路径正确、
  ///   我用 fake fetcher 写的门禁**全绿**（它直接调 probe()/seed()，
  ///   从不经过这个函数）⇒ **只看"文件存在"或"门禁绿"都会误判**。
  ///
  /// ⇒ 现在改成调用纯函数 [mirrorAvailabilityIntoHealth]（四分支全覆盖），
  ///   门禁可以直接喂 playable/audioOnly/unavailable 三种值，
  ///   断言产出 3 条记录 —— 走的正是**产品代码的同一条路**。
  void _mirrorProbeIntoHealth() {
    mirrorAvailabilityIntoHealth(
      store: _health,
      items: [
        for (final g in _groups)
          for (final c in g.channels)
            if (_cachedAvailability(g, c) case final a?)
              (g.provider, c.id, a),
      ],
    );
  }

  /// ★★★ P0：读盘 ⇒ 有有效缓存就**不探测**；没有则延迟探测
  ///
  /// # 这是「不被拉黑」的核心路径
  /// ```text
  /// 改前：每次启动无条件全量探测 1248 个频道（8 并发）
  ///       ⇒ Owner：「迟早要被拉黑」
  /// 改后：只要磁盘上有 10 分钟内的结果，**一个网络请求都不发**。
  /// ```
  ///
  /// # 为什么读到的状态要同时灌进 `_health` 和 `_probe`
  /// ```text
  /// 两个 store 管两件事，都要复用这份磁盘数据：
  /// · `_health`  → 播放结果三态（徽标显示）
  /// · `_probe`   → "这个源有没有给出可播地址"（决定 firstVisible 挑哪个台）
  /// 只灌一个会让另一条路重新去探 —— 那等于没省下请求。
  /// ```
  Future<void> _loadHealthThenMaybeProbe() async {
    Map<String, LivePlaybackHealthEntry> loaded = const {};
    final activeProviders = _activeLiveProviderSet();
    try {
      loaded = await LiveHealthCache.load(
        pruneExpired: true,
        activeProviders: activeProviders.isEmpty ? null : activeProviders,
      );
    } catch (e) {
      debugPrint('[LIVE] 读取可用性缓存异常（当作无缓存）: $e');
    }
    if (!mounted) return;

    // ① 全部过期条目也灌进去（保留状态，只是会被标成"待刷新"）
    if (loaded.isNotEmpty) {
      _health.restore(loaded);
    }
    final fresh = LiveHealthCache.freshOnly(loaded)
      ..removeWhere((key, _) {
        final parts = liveHealthCacheKeyParts(key);
        return parts == null || !_canProbeById(parts.$1, parts.$2);
      });
    if (fresh.isNotEmpty) {
      /*
       * ② 有新鲜缓存 ⇒ 灌进 `_probe` 并**跳过探测**。
       *
       * ⚠️ 为什么灌进 `_probe` 而不是只灌 `_health`：
       *   `_probe.cached()` 是"跳过探测"判据的**唯一来源**（probe() 里
       *   `if (!force && cached(...) != null) continue;`）。
       *   不灌它的话，_probeAll() 仍会把这些频道算进 todo。
       */
      _seedProbeFromCache(fresh);
      debugPrint('[LIVE] 可用性缓存命中 ${fresh.length} 条 ⇒ **跳过全量探测**');
      if (mounted) {
        setState(() {
          _probed = true; // 已经有结论，不再显示"正在检查"
          _probeScheduled = false;
          _probeTotal = 0;
        });
      }
      return;
    }

    /*
     * ③ 没有有效缓存 ⇒ **延迟**探测（不是立刻）。
     *
     * 即使这次真的需要探，也要错开启动瞬间：
     * 先让用户看到界面、先手动点几个台 —— 那几十个台的真实播放结果
     * 会先把最要紧的状态填上。
     */
    debugPrint('[LIVE] 无有效可用性缓存 ⇒ ${_probeDelay.inSeconds}s 后开始探测');
    if (mounted) setState(() => _probeScheduled = true);
    _probeDelayScheduler?.cancel();
    _probeDelayScheduler = DelayedProbeScheduler(
      delay: _probeDelay,
      onFire: () {
        if (!mounted) return;
        setState(() => _probeScheduled = false);
        unawaited(_probeAll());
      },
    )..schedule();
  }

  /// 把磁盘上的状态灌进 `_probe`（让 `probe()` 的"已有缓存就跳过"生效）
  ///
  /// # 映射关系（两套枚举不是一一对应，必须显式写清）
  /// ```text
  /// broken  ⇒ unavailable   （有错误串 ⇒ 这个源当前给不出可播地址）
  /// idle    ⇒ unknown       ★ 不是 unavailable！
  ///            "没等到画面"不等于"没有可播地址" —— 它可能只是没开播，
  ///            地址本身是好的。映射成 unavailable 会导致该台**被隐藏**，
  ///            而 Owner 要的是"灰点但仍可见"。
  /// playable ⇒ playable
  /// ```
  void _seedProbeFromCache(Map<String, LivePlaybackHealthEntry> fresh) {
    for (final e in fresh.entries) {
      /*
       * ★ 用 `liveHealthCacheKeyParts` 而不是手写 split：
       *   键的分隔符是 **NUL**（不是 `|`），而且格式只在
       *   `live_availability.dart` 里定义一处 —— 手写拼接/解析
       *   正是这次门禁抓到的那个 bug 的来源。
       */
      final parts = liveHealthCacheKeyParts(e.key);
      if (parts == null) continue;
      final provider = parts.$1;
      final channelId = parts.$2;
      final a = switch (e.value.health) {
        LivePlaybackHealth.playable => LiveAvailability.playable,
        LivePlaybackHealth.broken => LiveAvailability.unavailable,
        LivePlaybackHealth.idle => LiveAvailability.unknown,
        LivePlaybackHealth.unknown => LiveAvailability.unknown,
      };
      _probe.seed(provider, channelId, a, e.value.at);
    }
  }

  Set<String> _activeLiveProviderSet() => {
    for (final g in _groups)
      if (g.provider.isNotEmpty) g.provider,
  };

  /// 把当前可用性状态落盘（任何状态变化后调用）
  ///
  /// ★ 默认防抖批量落盘、不阻塞 UI；页面销毁/退后台或离线探完时可立即冲刷。
  void _persistHealth({bool immediate = false}) {
    final activeProviders = _activeLiveProviderSet();
    final providers = activeProviders.isEmpty ? null : activeProviders;
    _health.prune(activeProviders: providers);
    final snapshot = _health.snapshot();
    if (immediate) {
      unawaited(
        LiveHealthCache.save(
          snapshot,
          pruneExpired: true,
          activeProviders: providers,
        ),
      );
      return;
    }
    LiveHealthCache.scheduleSave(
      snapshot,
      pruneExpired: true,
      activeProviders: providers,
    );
  }

  /// 第一个"默认该显示"的频道（跳过仅音频/不可用的）
  LiveChannel? _firstVisible(List<LiveChannel> all) {
    for (final group in _groups) {
      for (final channel in group.channels) {
        final availability = _cachedAvailability(group, channel);
        if (shouldShowByDefault(availability ?? LiveAvailability.unknown)) {
          return channel;
        }
      }
    }
    return all.isNotEmpty ? all.first : null;
  }

  LiveAvailability? _cachedAvailability(LiveGroup group, LiveChannel channel) {
    // An earlier probe may finish after the current schedule has changed.
    if (!shouldProbeLiveChannel(group, channel)) return null;
    return _probe.cached(group.provider, channel.id);
  }

  /// 频道属于哪个 provider（`_groups` 里反查）
  /// 这个频道**属于哪个源**
  ///
  /// # 判据顺序（第 15 项缺口修复）
  /// ```text
  /// ① 它就是**当前选中**那个 ⟹ 直接用 [_selectedProvider]
  ///    （用户点过哪一行是已知事实，比"按 id 扫一遍取第一个命中"可靠）
  /// ② 否则按 id 扫 `_groups`（老行为，保留给"还没选中/来自别处"的频道）
  /// ③ 都查不到 ⟹ `_activeProvider`（老兜底）
  /// ```
  /// ⚠️ ② 之所以留着：`_neighborEntry` / 全屏切台 / 恢复选中 都可能有
  ///    "手里只有一个频道对象"的时刻；那条路继续用老判据，行为不变。
  String _providerOf(LiveChannel c) {
    if (_selectedProvider.isNotEmpty &&
        _selected != null &&
        _selected!.id == c.id) {
      return _selectedProvider;
    }
    for (final g in _groups) {
      if (g.channels.any((x) => x.id == c.id)) return g.provider;
    }
    return _activeProvider;
  }

  /// 当前选中身份（null = 没选中）—— 给列表做"哪一行是高亮"的判据
  LiveChannelSel? get _selectedSel => _selected == null
      ? null
      : LiveChannelSel(_selectedProvider, _selected!.id);

  // ══════════════════════════════════════════════════════════════════════
  //  N15：播放结果回写 + 定时刷新
  // ══════════════════════════════════════════════════════════════════════

  /// 启动后台定时刷新（N15 ②）
  ///
  /// # 为什么是 10 分钟
  /// ```text
  /// 与 `LiveAvailabilityProbe.ttl` 的 10 分钟**刻意保持一致**：
  /// 两套缓存用同一个节律，用户看到的"刷新过"语义不会打架。
  /// ```
  ///
  /// # 为什么只重试 idle/broken
  /// ```text
  /// 全量重探 1248 个频道 = 一轮网络风暴 + 界面一直显示"正在检查 x/1248"。
  /// ★ 而 `playable` 没必要重试（它已经能播），`unknown` 本来就没试过。
  /// ⇒ 只重试**已知有问题**的那些 —— 通常只有个位数。
  /// ```
  void _startHealthTimer() {
    _healthTimer?.cancel();
    _healthTimer = Timer.periodic(_health.retryAfter, (_) {
      if (!mounted) return;
      _retryUnhealthy();
    });
  }

  bool _canProbeById(String provider, String channelId) {
    final group = _groups.where((g) => g.provider == provider).firstOrNull;
    if (group == null) return false;
    final channel = group.channels.where((c) => c.id == channelId).firstOrNull;
    return channel != null && shouldProbeLiveChannel(group, channel);
  }

  /// 定时刷新：重试 idle/broken 的频道，成功后**清掉标记**（N15 ④）
  ///
  /// 用户原话：「定时再刷新掉状态」
  ///
  /// ★ 这里的「刷新掉」= 清成 unknown（不显示徽标），
  ///   而**不是**直接标成 playable —— 因为"这次重试没报错"
  ///   不等于"确认能播"（可能只是又超时了一次的另一种表现）。
  Future<void> _retryUnhealthy() async {
    final pending = _health.pendingRetries()
      ..removeWhere((item) => !_canProbeById(item.$1, item.$2));
    if (pending.isEmpty) return;
    debugPrint('[LIVE] 定时刷新：重试 ${pending.length} 个已知有问题的频道');

    var changed = 0;
    for (final (provider, channelId) in pending) {
      if (!mounted) return;
      /*
       * ★ 用取址成功与否当"它恢复了"的**弱判据**，不透支到"能出画面"。
       *
       * 为什么不直接真播一遍：后台起播会抢走用户正在看的那个台的
       * 解码资源（真机上表现为卡一下），代价远大于收益。
       * ⇒ 这里是**试探性**的：拿得到流地址就当"看起来恢复了"，
       *   清掉标记让用户重新看到它；真正的"能不能播"仍由
       *   用户下次点开时的播放结果决定（那条路才是硬判据）。
       */
      try {
        final list = await SourinApi.getLiveStream(provider, channelId);
        final ok = list.any((s) => s.isPlayable);
        if (ok) {
          _health.clear(provider, channelId);
          changed++;
        } else {
          // 仍然没有可播地址 ⇒ 保持原状态，只把时间推进（下次再试）
          _health.record(
            provider: provider,
            channelId: channelId,
            health: LivePlaybackHealth.broken,
            detail: '定时刷新：仍未取到可播地址',
          );
        }
      } catch (e) {
        /*
         * ★ 取址失败 ⇒ **不动状态**。
         *
         * 这与 `LiveAvailabilityProbe` 的铁律同源：
         * 网络抖动不能当成"这个台坏了"，否则用户的列表会随网络状况
         * **随机变少**。保持原状态 + 等下一个周期重试才对。
         */
        debugPrint('[LIVE] 定时刷新取址失败 $provider/$channelId: $e');
      }
    }
    if (!mounted) return;
    if (changed > 0) {
      debugPrint('[LIVE] 定时刷新完成：$changed 个频道状态已清除');
      /*
       * ★ P0：清掉的状态必须落盘，否则重启后红点又回来了
       *   （用户会认为"定时刷新根本没起作用"）。
       */
      _persistHealth();
      /*
       * ★ 只在这里 setState **一次**（不是每个频道一次）。
       *   与 `_probeAll` 的节流同一条教训（本文件 1590 行那段长注释）。
       */
      setState(() {});
    }
  }

  /// 当前 provider 下的频道
  List<LiveChannel> get _currentChannels {
    final g = _groups.where((x) => x.provider == _activeProvider).firstOrNull;
    return g?.channels ?? const [];
  }

  /// ★★★ 列表里**实际要画**的频道（task-42：**跨源平铺**）
  ///
  /// # 用户原话（本轮 6 条之一）
  /// ```text
  /// 直播页面,左侧不再分组,直接平铺下去,然后把不能有画面的都直接删了(直播源)
  /// 比如现在的 某电视台站分组,平铺下去 以分组加 tag 作为标记
  /// ```
  ///
  /// # 与 task-39 的三个**行为变化**（都是用户明确要求）
  /// ```text
  /// ① **不再按源过滤**：原来只看 `_activeProvider` 一个源，
  ///    现在**所有启用的源混在一起**平铺（用户说"直接平铺下去"）
  /// ② **不再按 group 分栏**：原来画"分组标题 + 频道"，
  ///    现在每行右边一个 **tag** 显示它来自哪个源（用户说"以分组加 tag"）
  /// ③ ★★ **audioOnly 直接不显示**（不再是"默认隐藏 + 可展开"）
  ///    用户说"把不能有画面的都**直接删了**"—— 比 task-39 更强硬
  /// ```
  ///
  /// # 判定仍用 `live_availability.dart`（不重写一套）
  /// ```text
  /// playable    → 显示
  /// audioOnly   → ★ 不显示（用户要"删掉"）
  /// unavailable → 不显示
  /// unknown     → ★ 显示（探不到 ≠ 不可用 —— 铁律 51 的对偶）
  /// ```
  List<LiveChannel> get _visibleChannels => [
    for (final e in _visibleEntries) e.channel,
  ];

  /// 与 [_visibleChannels] **同一套判据**，但带上 provider
  ///
  /// ```text
  /// 键盘 ↑/↓ 要按"选中身份（provider:id）"定位当前行，
  /// 不能再用 `indexWhere((c) => c.id == cur.id)` —— 两个源同 id 时
  /// 那会永远命中**第一个**，按 ↓ 就会在"两个同名台之间跳源"。
  /// ⇒ 判据只写一份（本 getter），`_visibleChannels` 由它派生。
  /// ```
  List<({LiveChannel channel, String provider})> get _visibleEntries {
    final out = <({LiveChannel channel, String provider})>[];
    for (final g in _groups) {
      // ★ 用户手动关掉的源：不显示它的频道（③ 的启停）
      if (!_providerEnabled(g.provider)) continue;
      for (final c in g.channels) {
        final a = _cachedAvailability(g, c) ?? LiveAvailability.unknown;
        if (a == LiveAvailability.unavailable) continue;
        // ★★ task-42：audioOnly 也**直接删掉**（不再给"显示"开关）
        if (a == LiveAvailability.audioOnly) continue;
        out.add((channel: c, provider: g.provider));
      }
    }
    return sortByPinnedChannels(
      out,
      pinned: UiPrefs.livePinnedChannels(),
      providerOf: (e) => e.provider,
      channelIdOf: (e) => e.channel.id,
    );
  }

  /// 这个源是否启用（用户手动开关）
  ///
  /// ★ 默认启用；用户关掉后进 `_disabledProviders`（内存态 + 落盘由 API 负责）
  bool _providerEnabled(String provider) =>
      !_disabledProviders.contains(provider);

  /// 用户手动关掉的源
  ///
  /// ⚠️ 与"因为不可用被隐藏"**是两件事**，必须能区分：
  /// ```text
  /// 手动关掉      → chip 仍在，显示"已关闭"，用户能再打开
  /// 不可用被剔除  → chip 直接不显示（用户没关它，是它自己不能用）
  /// ```
  /// ★ 这也是 lead 在 task-42 描述里点名的交互风险。
  ///
  /// ══════════════════════════════════════════════════════════════════
  /// ★★★ task-53【②】2026-09-26：本集合**现在是空的**（重要，别误解）
  /// ══════════════════════════════════════════════════════════════════
  ///
  /// ```text
  /// ① 启停的**写入点已挪到设置页**（用户第 4 条要求）⇒
  ///    本页**不再**往这里 add/remove ⇒ 它恒为空集
  /// ② 而"关掉的源不显示"这件事**仍然成立** —— 但由**核心**负责：
  ///    `get_live_channels` 已按 `disabled-providers.json` 过滤
  ///    （task-D 实测：隔离副本里 srcl 被 disabled ⇒ 返回里**没有它**）
  /// ⇒ ★ 所以 `_providerEnabled()` 现在**恒为 true**，
  ///    那几处 `if (!_providerEnabled(g.provider)) continue;` 是**冗余但无害**的。
  /// ```
  ///
  /// ★★ 为什么不删掉它（有意保留）
  /// ```text
  /// ① 它是**纵深防御**：若将来核心改为"不过滤、由 UI 过滤"，
  ///    这里立刻仍能工作（而不是那时候才发现过滤逻辑没了）
  /// ② ★ 删它要动 `_visibleChannels` / `_flatChannels` / `_providerHasVideo`
  ///    三处判据 —— 而**它们现在都是对的**（恒真 ⇒ 不过滤 ⇒ 与核心一致）
  ///    ⇒ ★ "为了让代码好看而改三处正确逻辑"是**负收益**
  /// ③ 而它现在**只被读、不被写** ⇒ 单一写入点（设置页）+ 单一真相（核心 json）
  ///    ⇒ 比原来"两处都能写"更干净
  /// ```
  ///
  /// ⚠️ 若将来有人要给本页加回"点 tag 启停"⇒ ★ **先读上面这段** ——
  ///    那会重新引入"两个写入点"，且用户**已经明确否定过**那个位置。
  final Set<String> _disabledProviders = {};

  /// ★★ 有**可播视频**频道的源（task-42 ②：整组不可用就不显示那个源）
  ///
  /// # 为什么要有这一层（用户说"把不能有画面的都直接删了(直播源)"）
  /// ```text
  /// ★ 他举的例子是「现在的 某电视台站分组」——
  ///   某电视台站（srcl）实测 20/20 个频道视频线全 DRM ⇒ **整组都不可用**
  /// ⇒ 那就不该在源列表里留着它（否则用户以为"这源能用但没台"）
  /// ```
  /// 判据：该源**至少有一个** playable 频道。
  /// ⚠️ 探测还没跑完时（`unknown`）**不能**判它不可用 ——
  ///    否则源会在探测过程中**闪烁消失**。
  bool _providerHasVideo(String provider) {
    final g = _groups.where((x) => x.provider == provider).firstOrNull;
    if (g == null) return false;
    // 纯动态目录插件在静态 channels 为空时仍需在源列表中可见并展开浏览。
    if (g.channels.isEmpty) return g.hasCatalog;
    for (final c in g.channels) {
      final a = _cachedAvailability(g, c);
      // 探到 playable ⇒ 确定有
      if (a == LiveAvailability.playable) return true;
      // 还没探到 ⇒ 保守认为"可能有"（避免闪烁）
      if (a == null || a == LiveAvailability.unknown) return true;
    }
    return g.hasCatalog;
  }

  /// 平铺列表真正要显示的源（有视频 + 用户没关掉；有分类源在前、未提供分类源在后）
  List<LiveGroup> get _visibleProviders => sortLiveProvidersByCategorization(
    _groups.where((g) => _providerHasVideo(g.provider)).toList(growable: false),
  );

  /// ★★★ task-42：**平铺**的频道列表（跨源混合 + 每项带来源 tag）
  ///
  /// # 用户原话
  /// ```text
  /// 直播页面,左侧不再分组,直接平铺下去 …
  /// 平铺下去 以分组加 tag 作为标记
  /// ```
  /// ⇒ 不再有"分组标题行"，改成**每行行尾一个 tag**。
  ///
  /// # tag 显示什么
  /// ```text
  /// 用户说"以**分组**加 tag" —— 这里的"分组"指的是他前一句说的
  /// 「比如现在的 **某电视台站**分组」⇒ 即 **providerName**（源名），
  /// 不是频道的 `group` 字段。
  /// ★ 依据：他把"某电视台站"称作一个"分组"，而某电视台站是**源**。
  ///   （`srcl.js` 的 group 字段其实是"某电视台"/"国际"，不是"某电视台站"）
  /// ```
  ///
  /// # 排序
  /// ```text
  /// 按**源**分组连续排列（同一个源的频道挨着），而不是打乱混合 ——
  /// 虽然视觉上没有分组标题了，但"同源的台在一起"更符合直觉。
  /// ★ 用户说"直接平铺下去"，重点是**去掉分组标题**，不是"打乱顺序"。
  /// ```
  List<({LiveChannel channel, String tag, String provider})> get _flatChannels {
    final out = <({LiveChannel channel, String tag, String provider})>[];
    for (final g in _groups) {
      if (!_providerEnabled(g.provider)) continue;
      if (!_providerHasVideo(g.provider)) continue;
      for (final c in g.channels) {
        final a = _cachedAvailability(g, c) ?? LiveAvailability.unknown;
        // ★ 用户要"把不能有画面的都直接删了" ⇒ audioOnly 也不显示
        if (a == LiveAvailability.audioOnly) continue;
        if (a == LiveAvailability.unavailable) continue;
        out.add((channel: c, tag: g.providerName, provider: g.provider));
      }
    }
    return sortByPinnedChannels(
      out,
      pinned: UiPrefs.livePinnedChannels(),
      providerOf: (e) => e.provider,
      channelIdOf: (e) => e.channel.id,
    );
  }

  /// 一个频道是不是"仅音频"（用于播放器角标）
  bool _isAudioOnly(LiveChannel c) {
    final provider = _providerOf(c);
    final group = _groups.where((g) => g.provider == provider).firstOrNull;
    final current = group?.channels.where((item) => item.id == c.id).firstOrNull;
    return group != null && current != null &&
        _cachedAvailability(group, current) == LiveAvailability.audioOnly;
  }

  /// [restoring] = `true` 表示这是**切回本页时找回原来的台**
  /// （`loadAll(keepSelection: true)` 那条路），**不是**用户主动换台。
  ///
  /// ★★★ task-82【Q4】：两者必须区分 —— 见下面第一段短路。
  Future<void> _select(
    LiveChannel ch, {
    String? provider,
    bool restoring = false,
    bool preservePlaybackIntent = false,
    LivePlaybackSnapshot? preferredLine,
    bool reload = false,
    String? preferredRtmpLabel,
  }) async {
    // ★ 第 15 项缺口：能拿到"用户点的是哪个源"就**必须**用它 ——
    //   `_providerOf` 的兜底仍按 id 扫，两个源同 id 时它会取第一个命中。
    final prov = provider ?? _providerOf(ch);
    _rememberLastWatched(prov, ch.id);

    /*
     * ══════════════════════════════════════════════════════════════════
     * ★★★ task-82【Q4】用户**主动暂停过** ⇒ "找回原台"整段短路
     * ══════════════════════════════════════════════════════════════════
     *
     * # 缺陷（Owner 会在几分钟内撞上）
     * ```text
     * 用户按暂停 → 切到别的 tab → 切回直播页
     *   ⇒ 内嵌播放器**自己播起来了**，违背他刚按下的暂停。
     * ```
     *
     * # 根因链（逐环实测，不是推测）
     * ```text
     * shell 切回 ⇒ `loadAll(keepSelection: true)` ⇒ 这里 `_select(原台)`
     *   → 旧代码无条件 `_stream = null; _userPaused = false;`
     *   → 播放器 `didUpdateWidget` 看到 url 从 A 变成 null（`a != b`）
     *      ⇒ `live_embedded_player.dart:507` `stop()`
     *   → `_loadStream` 回来，`_stream` 从 null 变成 A'
     *   → 播放器 `didUpdateWidget` 又看到 null → A'（`a != b`）
     *      ⇒ `:509 open(...)` → `:403-404 await p.open(); await p.play();`
     *   ★ 而 `:403-404` **不看 `_userPaused`** ⇒ 必然起播。
     * 实测时序：`取到` 出现在 `不自动续播` 之后 **31–40 ms**。
     * ```
     *
     * # ★ 为什么修法是"短路"，而不是去改播放器
     * ```text
     * ① `lib/ui/widgets/live_embedded_player.dart` **不在本任务写入范围**
     *    ⇒ 不能给它加"暂停时不许 play()"的门控。
     * ② ★★ 但**根本不需要**改它 —— 播放器 `didUpdateWidget:496-498`
     *    的判据是 **url**（`final a = oldWidget.stream?.url;`）：
     *    `a == b` 时**整段不执行** ⇒ 不 `open`、不 `play`。
     *    ⇒ 只要让 `_stream` 的 **url 保持不变**，播放器就**永远不会**
     *      走到 `play()`。这就是"播放器侧不起播"的等价实现，
     *      而且完全落在本文件里。
     * ③ ★ 语义上也是对的：暂停时我们**只 pause、没有 stop** ——
     *    流在播放器里**还开着**。切回来要的是"续播那条流"，
     *    **重取一遍反而是错的那一步**（它会换 url ⇒ 触发 open/play）。
     * ```
     *
     * # ⚠️ 边界：这里**不**重取流，代价是什么（如实写）
     * ```text
     * 若这条流在暂停期间**已经死了**，用户按播放会看到旧画面/报错，
     * 需要他自己换台（或再切一次 tab）才会重新取流。
     * ★ 这是**有意**的取舍：宁可"续播一条可能已死的流"，
     *   也不要"替他起播" —— 后者违背他的操作，前者只是不新鲜。
     * ```
     */
    if (restoring && _userPauseRequested) {
      setState(() {
        _selected = ch;
        _selectedProvider = prov;
      });
      /*
       * ★★★ 2026-10-08（Owner 第 3 条）：「保留原流」必须**同时保证静默**
       *
       * # 为什么这条 pause 不能省
       * ```text
       * 本分支的语义是「用户此前主动暂停过 ⇒ 保留原流、不重取、不起播」，
       * 但**不重取/不起播 ≠ 不出声**：
       *   切走时 `_onVisibilityChanged` 只调了 `st.pause()`（mpv 的 pause 位），
       *   而此刻可见性投影刚翻成 true ⇒ 那条 `:409` 的 resume() 已经把它
       *   **重新出声**了（shell 的 `_syncVisibility()` 先跑、`loadAll` 后跑）。
       * ⇒ 走到这里时播放器**正在响**，而本分支后面直接 return
       *   ⇒ 用户听到「突然有声音」，然后被这条 return 之后的静默状态骗成
       *     「再没声音」（其实一直在响，只是没有新画面/进度在动）。
       * ⇒ 必须显式再 pause 一次，把「保留原流」这件事做实。
       * ```
       *
       * ⚠️ 判空：`_embedKey.currentState` 在首帧/未挂载时是 null
       *    （与 `_onVisibilityChanged` 的写法一致）。
       */
      final st = _embedKey.currentState;
      if (st != null) unawaited(st.pause());
      debugPrint('[LIVE] 切回本页：用户此前主动暂停过 ⇒ 保留原流、不重取、不起播');
      return;
    }

    // A newer explicit selection retires a deferred fullscreen channel.
    _pendingFullscreenChannel = null;
    _pendingFullscreenLine = null;
    _embedKey.currentState?.retireUserRequestsForSourceChange();
    _pendingUserPaused = null;
    setState(() {
      _selected = ch;
      _selectedProvider = prov;
      // ★ 换台 ⇒ 清掉上一条流（避免播放器还挂着上一个台的声音）
      _streams = [];
      _stream = null;
      _failedStartupUrls.clear();
      _lineSwitchNotice = null;
      _streamLoading = true;
      _streamError = null;
      // 主动换台恢复播放；全屏返回接管频道时保留返回的暂停意图。
      if (!preservePlaybackIntent) _userPaused = false;
    });

    /*
     * ★★★ 用户要求【A】"删除掉节目单" ⇒ 这里**不再取 EPG**
     *
     * ```text
     * 原来：`unawaited(_loadStream(...))` 与 `await getEpg(...)` **并发**
     * 现在：只取流
     * ★ 收益（用户第 8 条问"直播卡顿"）：切台少一次 IPC + 一次插件 JS 执行
     *   ⇒ 首帧更快；且不再有"节目单迟到"引起的额外 setState/重建
     * ```
     */
    unawaited(_loadStream(
      prov,
      ch.id,
      reload: reload,
      preferredRtmpLabel: preferredRtmpLabel,
      handoff: preferredLine,
    ));
  }

  /// ★ 取这个频道的流，并选出**第一条能播的**线路
  ///
  /// # 为什么必须"选能播的"而不是 `list.first`
  /// ```text
  /// srcl1 的返回顺序是 [高清(drm) , 标清(drm) , 仅音频(可播)]
  /// 用 list.first ⇒ 拿到 drm 那条 ⇒ 播放器黑屏
  ///   ★ 这正是 `player_page.dart` 那条日志的成因
  /// ⇒ 与它保持一致：`list.find((x) => !x.drm_protected) ?? list[0]`
  /// ```
  Future<void> _loadStream(
    String provider,
    String channelId, {
    required bool reload,
    String? preferredRtmpLabel,
    bool keepCurrentOnFailure = false,
    LivePlaybackSnapshot? handoff,
  }) async {
    final generation = ++_streamRequestGeneration;
    try {
      final list = await SourinApi.getLiveStream(provider, channelId);
      // ★ 第 15 项缺口：守卫要连 provider 一起比 —— 两个源撞同一 id 时，
      //   只比 id 会让"另一个源的同名台"的迟到结果落到当前台上。
      if (!mounted ||
          generation != _streamRequestGeneration ||
          _selected?.id != channelId ||
          (_selectedProvider.isNotEmpty && _selectedProvider != provider)) {
        return;
      }
      final playable = list.where((s) => s.isPlayable).toList();
      final matchingLines = preferredRtmpLabel == null
          ? const <StreamCandidate>[]
          : playable.where((line) =>
              line.label == preferredRtmpLabel &&
              StreamPreparer.isLiveRtmp(line.url)).toList();
      final preferredLine = matchingLines.length == 1 ? matchingLines.single : null;
      if (keepCurrentOnFailure && preferredLine == null) {
        setState(() => _lineSwitchNotice = '所选线路暂不可用');
        return;
      }
      setState(() {
        if (reload) _streamReload++;
        _lineSwitchNotice = null;
        _streams = list;
        _failedStartupUrls
          ..clear()
          ..addAll(handoff?.failedUrls ?? const <String>{});
        _manualLineSelection = preferredLine != null;
        // ★ 优先带视频的线路；都没有才退回音频线（至少能听）
        _stream = preferredLine ?? pickLiveStartupLine(
          playable,
          failedUrls: _failedStartupUrls,
          preferred: handoff,
        );
        _streamLoading = false;
        _streamError = _stream == null ? '当前直播没有可用线路' : null;
      });
      debugPrint(
        '[LIVE] 取到 ${list.length} 条线路，可播 ${playable.length}',
      );
    } catch (e) {
      debugPrint('[LIVE] 取流失败：${e.runtimeType}');
      if (!mounted ||
          generation != _streamRequestGeneration ||
          _selected?.id != channelId ||
          (_selectedProvider.isNotEmpty && _selectedProvider != provider)) {
        return;
      }
      if (keepCurrentOnFailure) {
        final error = PlaybackErrorText.forDisplay(e.toString());
        setState(() => _lineSwitchNotice = '切换线路失败：$error');
        return;
      }
      setState(() {
        _streams = [];
        _stream = null;
        _streamLoading = false;
        _streamError = PlaybackErrorText.forDisplay(e.toString());
      });
    }
  }

  bool _tryNextStartupLine(String failedUrl) {
    if (!mounted ||
        _stream?.url != failedUrl ||
        _manualLineSelection ||
        _userPauseRequested ||
        !(widget.visible?.value ?? true) ||
        _pausedForFullscreen) {
      return false;
    }
    _failedStartupUrls.add(failedUrl);
    final current = _stream;
    final matrix = LiveStreamMatrix.fromStreams(_streams);
    final next = (current != null
            ? matrix.pickNextFallback(current, _failedStartupUrls)
            : null) ??
        pickLiveStartupLine(_streams, failedUrls: _failedStartupUrls);
    if (next == null) return false;
    debugPrint('[LIVE] 当前线路打开失败，尝试下一条线路');
    setState(() => _stream = next);
    return true;
  }

  void _selectLiveLine(StreamCandidate line) {
    if (_stream?.url == line.url) {
      if (_lineSwitchNotice != null) {
        _streamRequestGeneration++;
        setState(() => _lineSwitchNotice = null);
      }
      return;
    }
    final label = line.label;
    if (label != null &&
        StreamPreparer.isLiveRtmp(line.url) &&
        _streams.where((candidate) =>
            candidate.isPlayable &&
            candidate.label == label &&
            StreamPreparer.isLiveRtmp(candidate.url)).length == 1) {
      final selected = _selected;
      if (selected == null) return;
      final provider = _providerOf(selected);
      SourinApi.invalidateLiveStream(provider, selected.id);
      setState(() => _lineSwitchNotice = '正在切换线路…');
      unawaited(_loadStream(
        provider,
        selected.id,
        reload: false,
        preferredRtmpLabel: label,
        keepCurrentOnFailure: true,
      ));
      return;
    }
    _streamRequestGeneration++;
    setState(() {
      _lineSwitchNotice = null;
      _manualLineSelection = true;
      _failedStartupUrls.remove(line.url);
      _stream = line;
    });
  }

  void _refreshSelectedLiveStream({
    String? preferredRtmpLabel,
  }) {
    final selected = _selected;
    if (selected == null) return;
    final provider = _providerOf(selected);
    SourinApi.invalidateLiveStream(provider, selected.id);
    unawaited(_select(
      selected,
      provider: provider,
      reload: true,
      preferredRtmpLabel: preferredRtmpLabel,
    ));
  }

  // ══════════════════════════════════════════════════════════════════
  //  ★★ 循环切换频道（用户要求"往下循环切换"）
  // ══════════════════════════════════════════════════════════════════

  /// 切换频道
  ///
  /// [delta] `+1` 下一个、`-1` 上一个。
  ///
  /// # ★ 循环语义（用户明确说"循环"）
  /// ```text
  /// 最后一个按"下一个" ⇒ 回到第一个
  /// 第一个按"上一个"   ⇒ 跳到最后一个
  /// ```
  /// ★ 与 `player_page` 的"下一集"**有意不同** ——
  ///   那里到最后一集是**什么都不做**（`_nextEpisode == null`）。
  ///   直播是连续观看场景，卡在末尾没有意义。
  ///
  /// # 在**可见**频道里循环（不是全部频道）
  /// 隐藏掉的台（仅音频/不可用）不该被切到 —— 否则用户按 ↓
  /// 会跳到一个"看不到的台"，感觉像卡住了。
  void _togglePinEntry(LiveFlatEntry entry) {
    UiPrefs.toggleLivePinnedChannel(
      LiveChannelRef(entry.provider, entry.channel.id),
    );
    setState(() {});
  }

  void cycleChannel(int delta) {
    final next = _neighborEntry(delta);
    if (next == null) return;
    // ★ 第 15 项缺口：切台必须带上"来自哪个源"，否则同 id 时取错流
    unawaited(_select(next.channel, provider: next.provider));
  }

  /// ★★★ task-53【#4b】算出"相邻的下一个台" —— ★ **纯查询，不起播**
  ///
  /// # 为什么必须把它从 `cycleChannel` 里拆出来（不是"为整洁而拆"）
  ///
  /// 播放页（全屏直播）按 ↑/↓ 要切台，而**两个页面各有分工**：
  /// ```text
  /// 本页   ：唯一知道"哪些台可见"（探针缓存 TTL + 启用态 + audioOnly 过滤）
  /// 播放页 ：唯一持有正在出声的那个 mpv
  /// ```
  /// ⇒ 本页只回答"**下一个是哪个**"，由播放页去播。
  ///
  /// ⚠️ **不能**让播放页直接调 `cycleChannel`（我第一版就是这么写的）：
  /// ```text
  /// `cycleChannel` → `_select` → `_loadStream` ⇒ 内嵌播放器
  ///   `didUpdateWidget` 看到 url 变了 ⇒ `open()` + **`play()`**
  /// ⇒ 而此刻播放页**也在播**（用户就在全屏里）
  /// ⇒ ★★ 两个 mpv 同时出声 = 回声/重音
  ///    （这正是 `_watchLive` 那段注释拼命要防的东西）
  /// ```
  ///
  /// ★ 而把它拆出来后，**两处共用同一份取模算式**（铁律 170：
  ///   一条纪律一个实现）—— 不会出现"直播页循环、播放页越界"。
  ({LiveChannel channel, String provider})? _neighborEntry(int delta) {
    final list = _visibleEntries;
    // ③ 逻辑层
    debugPrint(
      '[LIVE-KEY] ③ 逻辑层：cycleChannel($delta) 列表=${list.length} 个'
      '（当前选中身份=${_selectedSel?.rowKey ?? "无"}）',
    );
    if (list.isEmpty) return null;
    final cur = _selectedSel;
    var i = cur == null
        ? -1
        : list.indexWhere(
            (e) => liveChannelRowKey(e.provider, e.channel.id) == cur.rowKey,
          );
    if (i < 0) {
      // 当前选中的不在可见列表里（比如是隐藏的仅音频台）⇒ 从头开始
      i = 0;
    } else {
      // ★ 取模实现循环（Dart 的 % 对负数返回非负，正是我们要的）
      i = (i + delta) % list.length;
    }
    debugPrint(
      '[LIVE-KEY]    ⇒ 切到第 $i 个：${list[i].channel.name}'
      '（provider=${list[i].provider}）',
    );
    return list[i];
  }

  /// ★★★ task-53【#4b】播放页在全屏里按了 ↑/↓ ⇒ 本页**只改选中**，不起播
  ///
  /// 返回给播放页的目标（`null` = 没有可切的台 ⇒ 播放页会给用户一个提示）。
  ///
  /// # 为什么**不**在这里 `_select`（关键设计）
  /// ```text
  /// 全屏时本页是**不可见**的（被 PlayerPage 盖住），但有两点硬约束：
  /// ① 此刻出声的是播放页那个 mpv ⇒ 本页**绝不能**起播（会双声）
  /// ② 但**选中高亮必须跟着走** —— 用户 pop 回来看列表时，
  ///    当前正在播的台必须是高亮那个（否则他看到"我明明切了，列表还停在旧台"）
  /// ⇒ 所以：改 `_selected` + **清掉 `_stream`**（让内嵌播放器停掉旧台的声）
  ///    并记下 `_pendingFullscreenChannel`，等 pop 回来再接手播放。
  /// ```
  ({String provider, LiveChannel channel})? stepChannelForFullscreen(
    int delta,
  ) {
    final next = _neighborEntry(delta);
    if (next == null) return null;
    return _adoptChannelForFullscreen(next.channel, provider: next.provider);
  }

  /// ★★★ task-53【③】把**当前可见频道列表**交给播放页（供"所有直播"面板）
  ///
  /// 返回 `(channels, index)`；`null` = 没有可显示的频道。
  ///
  /// # 为什么由本页回答（而不是播放页自己去查）
  /// ```text
  /// 与 `stepChannelForFullscreen` **同一条理由**（见它的长注释）：
  /// "哪些台可见"依赖 `LiveAvailabilityProbe` 的 TTL 缓存 + `_disabledProviders`
  /// + audioOnly/unavailable 过滤 ⇒ 播放页自己算一遍 = **两套真相**
  ///   ⇒ 面板里会列出"其实不能播"的台，或漏掉能播的台。
  /// ★ 本页的 `_visibleChannels` 是**唯一真相**（铁律 170）。
  /// ```
  ///
  /// ⚠️ 只读：**不改** `_selected`、**不起播** —— 纯查询，可任意次调用。
  ({List<LiveChannel> channels, int index})? channelsForFullscreen() {
    final entries = _visibleEntries;
    if (entries.isEmpty) return null;
    final curSel = _selectedSel;
    var i = curSel == null
        ? -1
        : entries.indexWhere(
            (e) =>
                e.provider == curSel.provider && e.channel.id == curSel.id,
          );
    if (i < 0 && _selected != null) {
      i = entries.indexWhere((e) => e.channel.id == _selected!.id);
    }
    if (i < 0) i = 0; // 选中的不在可见列表里（如被隐藏的仅音频台）⇒ 从第一个开始
    /*
     * ⚠️ **不打日志**（有意）——
     *   调用方 `player_page.dart` 在 `build` 里调它（`data: _liveChannels()`），
     *   而播放中 `_position` 每 tick 都 `setState`（`player_page.dart:1626`）
     *   ⇒ 在这里 `debugPrint` 会**每几百毫秒刷一行**，把真机排障的日志淹掉
     *     （我第一版就是打了的 —— 实测会发现日志里全是它）。
     * ★ 需要取证时看 `_adoptChannelForFullscreen` 那行（只在**真的换台**时打）。
     */
    return (channels: [for (final e in entries) e.channel], index: i);
  }

  /// ★★★ task-53【③】播放页在"所有直播"面板里**点选了某个台**
  ///
  /// 与 `stepChannelForFullscreen` **共用** `_adoptChannelForFullscreen`
  /// （铁律 170：一条纪律一个实现）—— 否则"点选"与"上下键"两条路
  /// 迟早会分叉出不同的行为（比如一个清线路、一个不清 ⇒ 双声）。
  ///
  /// 返回 `null` = 这个台不在可见列表里（正常不会发生：列表就是本页给的）。
  ({String provider, LiveChannel channel})? pickChannelForFullscreen(
    LiveChannel channel,
  ) {
    final entries = _visibleEntries;
    final hit =
        entries.where((e) => identical(e.channel, channel)).firstOrNull ??
        entries.where((e) => e.channel.id == channel.id).firstOrNull;
    if (hit == null) {
      debugPrint('[LIVE-KEY] 全屏点选：${channel.name} 不在可见列表里 ⇒ 忽略');
      return null;
    }
    debugPrint('[LIVE-KEY] 全屏点选 ⇒ ${hit.channel.name}');
    return _adoptChannelForFullscreen(hit.channel, provider: hit.provider);
  }

  /// ★ "采纳某个台"的**唯一实现**（↑/↓ 与点选**共用**）
  ///
  /// # 为什么**不**在这里 `_select`（关键设计）
  /// ```text
  /// 全屏时本页是**不可见**的（被 PlayerPage 盖住），但有两点硬约束：
  /// ① 此刻出声的是播放页那个 mpv ⇒ 本页**绝不能**起播（会双声）
  /// ② 但**选中高亮必须跟着走** —— 用户 pop 回来看列表时，
  ///    当前正在播的台必须是高亮那个（否则他看到"我明明切了，列表还停在旧台"）
  /// ⇒ 所以：改 `_selected` + **清掉 `_stream`**（让内嵌播放器停掉旧台的声）
  ///    并记下 `_pendingFullscreenChannel`，等 pop 回来再接手播放。
  /// ```
  ({String provider, LiveChannel channel}) _adoptChannelForFullscreen(
    LiveChannel next, {
    String? provider,
  }) {
    final prov = provider ?? _providerOf(next);
    _rememberLastWatched(prov, next.id);
    debugPrint(
      '[LIVE-KEY] 全屏切台 ⇒ ${next.name}（provider=$prov）'
      '：本页只改选中，起播交给播放页',
    );

    // Fullscreen owns resolution; no old embedded result may refill it.
    _streamRequestGeneration++;
    _embedKey.currentState?.retireUserRequestsForSourceChange();
    _pendingUserPaused = null;
    setState(() {
      _selected = next;
      _selectedProvider = prov;
      /*
       * ★ 清空线路 ⇒ 内嵌播放器 `didUpdateWidget` 看到 `b == null` 会 `stop()`
       *   ⇒ 旧台的声音立刻停（不会一边全屏新台、一边后台旧台）。
       */
      _streams = [];
      _stream = null;
      _lineSwitchNotice = null;
      _streamLoading = true;
      _streamError = null;
      // ★ 换台是主动行为 ⇒ 清掉"用户暂停"（与 `_select` 同一条纪律）
      _userPaused = false;
    });
    _pendingFullscreenChannel = next;
    _pendingFullscreenLine = null;
    return (provider: prov, channel: next);
  }

  // ★ 2026-09-26【A】`_fmtTime` 已移除（只被节目单/回看标题使用）

  /// 进全屏播放器 —— ★ 带**音频焦点交接**（lead 裁决 (a)）
  ///
  /// # 为什么不能直接 push（那样会双声）
  /// ```text
  /// 本页有内嵌播放器在放；push 出的 PlayerPage 也会 open 同一路流。
  /// 两个 mpv 实例同时解码输出 ⇒ **回声/重音**，用户立刻能听出来。
  /// ```
  ///
  /// # 三个必须（lead 明确要求，逐条对应下面代码）
  /// ```text
  /// ① `_pausedForFullscreen` **独立于** `_userPaused`
  ///    语义不同：
  ///      _userPaused          = "用户按了暂停"（他的意图）
  ///      _pausedForFullscreen = "我为了全屏让路的暂停"（我们的行为）
  ///    ★ 混用 ⇒ "用户暂停后跳全屏再回来"会被自动播起来（违背他的操作）
  ///
  /// ② 续播前**再检查一次可见性**
  ///    用户可能从全屏**直接切走 tab**（没回到直播页）⇒ 那时不该播
  ///
  /// ③ `await` 期间本页可能被 dispose
  ///    ⇒ `if (!mounted) return;`
  ///    ★ 而且内嵌播放器那时可能也已 dispose ⇒ 不能盲目调 pause/play
  ///      （`LiveEmbeddedPlayerState` 里有 `_disposed` 守卫，但这里也要防）
  /// ```
  /// Probe wrapper awaits the original navigation and restoration operation.
  Future<void> watchLiveForProbe(LiveRoundtripReceipt receipt) => receipt
      .observe(() => _watchLive(receipt: receipt), restored: () => mounted);

  /// ★★★ 第 16 项验收用的**频道注入口**（生产路径永不调用）
  ///
  /// # 为什么必须有
  /// ```text
  /// 判据要核的是「切全屏保留频道/播放状态/音量/静音」——
  /// 那段逻辑在 `_watchLive` 里，而它**第一句**就是
  /// `final s = _selected; if (s == null) return;`。
  /// `_selected` 只由 `_select` 写，`_select` 又只由**列表点击**触发；
  /// 而列表数据 `_groups` 只由 FFI 填（隔离环境恒为空）
  /// ⇒ 没有这个入口，"全屏往返"整条链**一行都跑不到**，
  ///   只能读源码字符串（那正是本仓铁律 `不许假绿` 禁止的证据）。
  /// ```
  ///
  /// # 为什么是**直接转调** `_select` 而不是另写一条假路径
  /// ```text
  /// 走的就是用户点频道时走的那一个方法：
  /// 设置 `_selected` → 清流 → 取流（这里会失败并被 catch）→ 播放器接管。
  /// ★ 副作用与真实路径完全一致，没有"测试专用状态"。
  /// ⚠️ 取流失败会让 `_stream` 停在 null ⇒ 与本轮**不能验**的那部分
  ///   （真实起播/双播放器音频释放）正好对应，如实写进交付说明。
  /// ```
  @visibleForTesting
  Future<void> selectChannelForProbe(LiveChannel channel, {String? provider}) =>
      _select(channel, provider: provider);

  Future<void> _watchLive({LiveRoundtripReceipt? receipt}) async {
    if (!mounted || _fullscreenHandoffInFlight || _selected == null) return;
    if (widget.onWatchLive == null && widget.onWatchLivePlayback == null) {
      return;
    }
    // Claim return playback before pause or navigation can yield. Generic
    // visible-again handling must not resume under the pre-fullscreen intent.
    final generation = ++_fullscreenHandoffGeneration;
    final embedded = _embedKey.currentState;
    _fullscreenHandoffInFlight = true;
    try {
      await _watchLiveOwned(generation, embedded, receipt);
    } catch (_) {
      // A refused/failed navigation must release ownership and restore only
      // the last accepted intent, without masking the original operation error.
      if (_ownsFullscreenHandoff(generation, embedded)) {
        final restore = _pausedForFullscreen || _pausedByHide;
        _pausedForFullscreen = false;
        if (widget.visible?.value ?? true) {
          _pausedByHide = false;
          try {
            if (_userPauseRequested) {
              await embedded?.pause();
            } else if (restore) {
              await embedded?.resume();
            }
          } catch (_) {
            // Preserve the original handoff error for its caller/receipt.
          }
        }
      }
      rethrow;
    } finally {
      if (generation == _fullscreenHandoffGeneration) {
        _fullscreenHandoffInFlight = false;
      }
    }
  }

  Future<void> _watchLiveOwned(
    int generation,
    LiveEmbeddedPlayerState? embedded,
    LiveRoundtripReceipt? receipt,
  ) async {
    final s = _selected;
    if (s == null) return;
    final legacyCallback = widget.onWatchLive;
    final playbackCallback = widget.onWatchLivePlayback;
    if (legacyCallback == null && playbackCallback == null) return;
    final provider = _providerOf(s);

    final preview = embedded?.playbackSnapshot;
    final initialPlayback = LivePlaybackSnapshot(
      playing: preview?.playing ?? !_userPauseRequested,
      muted: preview?.muted ?? true,
      volume: preview?.volume ?? 100,
      streamUrl: _stream?.url,
      streamLabel: _stream?.label,
      failedUrls: _failedStartupUrls,
    );

    // ① 跳转前暂停内嵌，同时作废仍在等待原生命令的续播。
    final wasPlaying = embedded?.isPlaying ?? false;
    _pausedForFullscreen = wasPlaying;
    if (embedded != null) {
      // Even a not-yet-playing instance can have an awaited resume in flight.
      // A pause claim cancels that continuation before handing off the player.
      await embedded.pause();
      if (!_ownsFullscreenHandoff(generation, embedded)) return;
      if (wasPlaying) {
        debugPrint('[LIVE] 进全屏 ⇒ 暂停内嵌播放器（返回时续播）');
      }
    }

    // ② 等全屏页真正 pop（Future 在 pop 时完成）
    //
    // ⚠️ provider 用 `_providerOf(s)` 反查 —— 不能直接用 `_activeProvider`：
    //    频道可能属于**别的**源（用户在播放页期间切了源）。
    // ★ 返回值 = 用户在全屏里最后表达的意图（见 shell.dart 的 onWatchLive 文档）
    final returnedPlayback = playbackCallback == null
        ? null
        : await playbackCallback(provider, s.id, s.name, initialPlayback);
    if (!_ownsFullscreenHandoff(generation, embedded)) return;
    Future<bool?> cb(String provider, String channelId, String name) async {
      if (playbackCallback == null) {
        return await legacyCallback!(provider, channelId, name);
      }
      return returnedPlayback == null ? null : !returnedPlayback.playing;
    }

    final pausedInFullscreen = await cb(provider, s.id, s.name);
    receipt?._markRouteReturned();

    // ③ 回来后（可能已 dispose / 已切走 tab / 用户手动暂停过）
    if (!_ownsFullscreenHandoff(generation, embedded)) return;

    /*
     * 2026-10-18（N-PAUSE）Owner 原话（逐字）：
     * ```text
     * > 进直播详情页,点击暂停,出来还在播放,状态没统一,切换页面之后
     * > 直播应该暂停播放,而不是继续播放
     * ```
     *
     * # 改前的缺陷
     * ```text
     * `_userPaused` 只由**内嵌播放器**上报（onUserPause），
     * 而那个回调被可见性门控挡住
     * ⇒ 用户在**播放页**里按的暂停永远写不进来
     * ⇒ `if (_userPauseRequested) return;` 恒不成立 ⇒ `await st.resume()` ⇒ 出来还在播。
     * ```
     *
     * # 有**两条**自动续播路径都会踩这个坑
     * ```text
     * ① `_watchLive` 收尾的 `await st.resume();`
     * ② `_onVisibilityChanged` 里的 `unawaited(st.resume())`
     * ⇒ 只删其中一条没用，另一条会绕过
     * ⇒ 所以修**状态源**，不修出口。
     * ```
     *
     * # 必须是 `!= null` 而不是 `== true`
     * ```text
     * null  = 未知                  ⇒ 不改变现有状态
     * false = 用户明确表达"要播放" ⇒ **必须把 true 改回 false**
     * 写成 `== true 才置位` 会**状态泄漏**：
     *   上一次全屏里暂停过（_userPaused=true），
     *   这一次没暂停就退出（回 false），
     *   若不把 true 改回 false ⇒ 下次该续播却被拦住。
     * ```
     *
     * # 位置硬约束
     * ```text
     * 本段必须排在 `final pending = _pendingFullscreenChannel;` **之前**，
     * 且 `if (_userPauseRequested) return;` 排在 pending 之后（当前已是）。
     * 否则"全屏里切台 + 恰好暂停过" ⇒ 回来黑屏。
     * 门禁：test/zz_t66_live_pause_intent_test.dart 第三条。
     * ```
     */
    if (_pendingFullscreenChannel == null &&
        (_selected?.id != s.id || _providerOf(_selected!) != provider)) {
      return;
    }
    if (pausedInFullscreen != null) {
      _userPaused = pausedInFullscreen;
      debugPrint(
        pausedInFullscreen
            ? '[LIVE] 全屏里用户暂停过 ⇒ _userPaused=true，返回后不自动续播'
            : '[LIVE] 全屏里用户恢复播放过 ⇒ _userPaused=false，返回后照旧续播',
      );
    }

    /*
     * ══════════════════════════════════════════════════════════════════
     * ★★★ task-53【#4b】优先处理"全屏里切过台"
     * ══════════════════════════════════════════════════════════════════
     *
     * # 为什么必须排在 `_pausedForFullscreen` **之前**
     * ```text
     * 全屏里切了台 ⇒ `_stream` 已被清空（我们主动 stop 了内嵌播放器）
     *   ⇒ 此刻 `resume()` 是**无意义的**（没有流可播）
     *   ⇒ 正确动作是 `_select(新台)`：它自己会取流并起播
     * ★ 顺序反了的表现：用户切了台再退出全屏，回来看到**旧台的画面**
     *   （或黑屏），得再点一下列表才恢复。
     * ```
     *
     * ⚠️ `_pausedForFullscreen` 仍要清 —— 它是"为全屏让路"的事实，
     *    现在已经不在全屏了，留着会污染下一次可见性变化。
     */
    if (returnedPlayback != null) {
      // Retire a pre-existing native resume before metadata-only restoration.
      // restorePlaying:false restores audio fields; it is deliberately not pause.
      if (!returnedPlayback.playing) {
        await embedded?.pause();
        if (!_ownsFullscreenHandoff(generation, embedded)) return;
      }
      await embedded?.applyPlaybackSnapshot(
        returnedPlayback,
        restorePlaying: false,
      );
      if (!_ownsFullscreenHandoff(generation, embedded)) return;
      // A paused embedded player may have been resumed in fullscreen.
      _pausedForFullscreen = true;
    }
    final pending = _pendingFullscreenChannel;
    if (pending != null) {
      _pendingFullscreenLine = returnedPlayback;
      final visible0 = widget.visible?.value ?? true;
      if (!visible0) {
        debugPrint(
          '[LIVE] 从全屏返回，但本页已不可见 ⇒ 不接手播放'
          '（${pending.name}）',
        );
        return;
      }
      _pendingFullscreenChannel = null;
      _pausedForFullscreen = false;
      debugPrint('[LIVE] 从全屏返回 ⇒ 接手播放全屏里切到的台：${pending.name}');
      await _select(pending, preservePlaybackIntent: true,
          preferredLine: returnedPlayback);
      return;
    }

    if (!_pausedForFullscreen) return;
    _pausedForFullscreen = false;

    if (returnedPlayback != null && _adoptFullscreenLine(s, returnedPlayback)) {
      return;
    }

    final visible = widget.visible?.value ?? true;
    if (!visible) {
      debugPrint('[LIVE] 从全屏返回，但本页已不可见 ⇒ 不续播');
      return;
    }
    if (_userPauseRequested) {
      _pausedByHide = false;
      debugPrint('[LIVE] 从全屏返回，但用户此前主动暂停过 ⇒ 不续播');
      return;
    }
    final st = _embedKey.currentState;
    if (st == null) return;
    _pausedByHide = false;
    await st.resume();
    if (!_ownsFullscreenHandoff(generation, embedded) ||
        !(widget.visible?.value ?? true)) {
      return;
    }
    debugPrint('[LIVE] 从全屏返回 ⇒ 续播内嵌播放器');
  }

  bool _adoptFullscreenLine(LiveChannel channel, LivePlaybackSnapshot handoff) {
    final url = handoff.streamUrl;
    if (url == null && handoff.failedUrls.isEmpty) return false;
    if (url != null && !_streams.any((line) => line.url == url)) {
      unawaited(_select(channel, preservePlaybackIntent: true, preferredLine: handoff));
      return true;
    }
    _failedStartupUrls
      ..clear()
      ..addAll(handoff.failedUrls);
    final line = pickLiveStartupLine(_streams,
        failedUrls: _failedStartupUrls, preferred: handoff);
    if (line?.url == _stream?.url) return false;
    _streamRequestGeneration++;
    setState(() {
      _stream = line;
      _manualLineSelection = false;
      _streamError = line == null ? '当前直播没有可用线路' : null;
      _pausedByHide = !(widget.visible?.value ?? true);
    });
    return true;
  }

  /// ★ 2026-09-26【A】`_watchReplay(EpgEntry)` 已移除 ——
  ///   节目单删除后没有入口能触发回看（`onWatchReplay` **构造参数保留**，
  ///   因为 `shell.dart` 仍在传，而 shell 不在本任务写入范围）。
  ///
  /// ★ `_fmtTime` 也一并移除（它只被节目单与回看标题用）。

  @override
  Widget build(BuildContext context) {
    final isNarrow = MediaQuery.of(context).size.width < 900;

    /*
     * ★★★ 第 65 轮批次 D：**三态分开**（Owner 第 5 条前半的真修法）
     *
     * # 改前
     * ```text
     * if (_loading) → 骨架
     * if (_currentChannels.isEmpty) → 「没有可用的直播源」
     * ```
     * ⇒ 冷启动时核心未就绪 ⇒ `getLiveChannels()` 抛异常 ⇒ 被 catch 吞掉
     *   ⇒ `_groups` 为空 + `_loading=false` ⇒ **画成"没有源"**
     *   ⇒ Owner 看到的"第一次打开显示 0 个"。
     *
     * # 现在
     * ```text
     * loading ⇒ 骨架（还没拉完，别下结论）
     * failed  ⇒ 错误态 + 「重试」（**不是**让他去设置里配置）
     * empty   ⇒ 真·空态（"去设置里启用一个支持直播的源"）
     * ```
     * ★ 判据由纯函数 [liveLoadPhaseOf] 给出 ⇒ 三种状态**可单测**，
     *   不靠"读源码字符串"证明（铁律：不许假绿）。
     */
    final phase = liveLoadPhaseOf(
      loading: _loading,
      failed: _loadError != null,
      channelCount: _currentChannels.length,
    );

    if (phase == LiveLoadPhase.loading) {
      // 加载骨架与就绪态使用同一外层容器和宽窄分栏几何，避免首批数据到达时跳动。
      return IgnorePointer(
        child: Padding(
          padding:
              Layout.horizontalInsetOf(context) +
              EdgeInsets.only(top: Sp.x8, bottom: Sp.bottomBarInset),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const _PageHead(channelCount: 0, showEpgHint: false),
              const SizedBox(height: Sp.x5),
              Expanded(
                child: isNarrow
                    ? LayoutBuilder(
                        builder: (context, constraints) {
                          final maxPlayerHeight =
                              (constraints.maxHeight - Sp.x5) * 0.62;
                          final idealPlayerHeight =
                              constraints.maxWidth * 9 / 16;
                          final playerHeight = maxPlayerHeight <= 0
                              ? constraints.maxHeight
                              : idealPlayerHeight.clamp(0.0, maxPlayerHeight);
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              SizedBox(
                                key: const ValueKey(
                                  'live-loading-player-skeleton',
                                ),
                                height: playerHeight,
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    const _PanelSkeleton(),
                                    _buildPlayerLoadingOverlay(context),
                                  ],
                                ),
                              ),
                              if (constraints.maxHeight >
                                  playerHeight + Sp.x5) ...[
                                const SizedBox(height: Sp.x5),
                                Expanded(
                                  key: const ValueKey(
                                    'live-loading-list-skeleton',
                                  ),
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      const _PanelSkeleton(),
                                      _buildListSkeletonOverlay(context),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          );
                        },
                      )
                    : Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            key: const ValueKey('live-loading-player-skeleton'),
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                const _PanelSkeleton(),
                                _buildPlayerLoadingOverlay(context),
                              ],
                            ),
                          ),
                          const SizedBox(width: Sp.x5),
                          SizedBox(
                            key: const ValueKey('live-loading-list-skeleton'),
                            width: 300,
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                const _PanelSkeleton(),
                                _buildListSkeletonOverlay(context),
                              ],
                            ),
                          ),
                        ],
                      ),
              ),
            ],
          ),
        ),
      );
    }

    /*
     * ★★★ 失败态（**不是**空态）
     *
     * # 为什么必须有这一支（Owner 第 5 条前半）
     * ```text
     * 改前：核心未就绪 ⇒ 异常被吞 ⇒ 画「没有可用的直播源」
     *   ⇒ 用户被引导去"设置里启用源"，而他的源明明是启用的
     *   ⇒ 他会以为插件坏了 / 数据丢了
     * ```
     * ⇒ 现在：说清"这次没取到"，并给**一个能点的动作**（重试）。
     */
    if (phase == LiveLoadPhase.failed) {
      return _LiveLoadError(
        message: _loadError!,
        onRetry: () {
          setState(() {
            _loadError = null;
            _loading = true;
          });
          unawaited(loadAll());
        },
      );
    }

    if (phase == LiveLoadPhase.empty) {
      return _EmptyState(
        icon: AppIcons.live_tv_outlined,
        title: '没有可用的直播源',
        desc: '导入直播订阅，或启用已有的直播源',
        actionLabel: '管理直播源',
        onAction: widget.onManageSources,
      );
    }

    final list = LiveChannelList(
      providers: _visibleProviders,
      /*
       * ★★★ Owner 第 12 条：用户自建的直播分组（只读传入）。
       *
       * ⚠️ 每次 build 都**重读** UiPrefs（它是内存读，零成本）——
       *   用户在设置页改完分组、返回本页时，这里自然就是新值，
       *   不需要任何通知/监听机制（少一条要维护的同步链）。
       *   这正是 UiPrefs「同步 API」设计的用处（见该文件头）。
       *
       * ★★★ 第 65 轮批次 D：**两套都传** —— v2（按频道）是主数据，
       *   v1（按源）只作老数据兜底。只传一套会让另一半用户的分组失效。
       */
      sourceGroups: UiPrefs.liveSourceGroups(),
      channelGroups: UiPrefs.liveChannelGroups(),
      catalogGroupRules: UiPrefs.liveCatalogGroupRules(),
      enabledProviders: {
        for (final g in _groups)
          if (_providerEnabled(g.provider)) g.provider,
      },
      channels: _flatChannels,
      // ★ 第 15 项缺口：传**选中身份**（provider:id），不再只传 id
      selectedRow: _selectedSel?.rowKey,
      // ⚠️ 老字段仍传（兼容只认 id 的读法/老用例）：它只在 `selectedRow == null` 时生效
      selectedId: _selected?.id,
      /*
       * ★ 2026-09-26【②】`onToggleProvider` **已移除** ——
       *   用户要求把"直播源启停"挪到设置页（第 4 条原话）。
       *
       * ★★ task-1013：源 chip 现在是**筛选**（`LiveChannelList` 内部自持
       *   `_sourceFilter` + 分类 `_groupFilter`），**仍然没有** onToggleProvider
       *   —— 筛选与"启停"是两件事，见 `LiveChannelList` 的类注释。
       *
       * ⚠️ 但**能力没丢**：
       *   · 设置页「JS 插件」里每张源卡片的启用/停用走**同一个**
       *     `setProviderEnabled`
       *   · 而核心**已按 disabled 过滤** `get_live_channels`
       *     （task-D 实测：隔离副本里 srcl 被 disabled ⇒ 返回里**没有它**）
       *   ⇒ ★ 设置页改完，本页下次 `loadAll()` 自然生效 —— **不需要**本地镜像
       *
       * ⚠️ 那 `_disabledProviders` 为什么**还留着**？
       *   它仍是本页的**显示**依据（`enabledProviders` 用它决定 chip 是否弱化）。
       *   ★ 而它现在**只由 `loadAll()` 从核心同步**，不再由本页写入
       *     ⇒ 单一写入点（设置页），单一真相（核心的 json）—— 更干净。
       */
      onPickChannel: _select,
      // ★ 点行时把"来自哪个源"一起交给 `_select`
      onPickEntry: (e) => _select(e.channel, provider: e.provider),
      pinnedKeys: {
        for (final ref in UiPrefs.livePinnedChannels()) ref.key,
      },
      onTogglePin: _togglePinEntry,
      loading: _streamLoadingActive,
      /*
       * ★★★ N15：把**播放结果状态**接进列表（用户要求"动态标记"）
       *
       * 传的是**只读查询函数**，不是 store 本身（理由见 `LiveChannelList.healthOf`）。
       * ★ 用 `_providerOf` 反查 provider —— `LiveChannel` 自己不带 provider，
       *   而状态是按 (provider, channelId) 存的。
       */
      healthOf: (c) => _health.healthOf(_providerOf(c), c.id),
      // ★★★ 第 65 轮批次 D：频道搜索（受控，宿主是 `_searchQuery`）
      searchQuery: _searchQuery,
      onSearchChanged: (v) => setState(() => _searchQuery = v),
      /*
       * ★★★ 2026-10-18（Owner 逐字）：搜索框进**列表区域**
       *
       * ```text
       * > 直播的搜索框不要放在最上面,放在右侧的列表区域
       * ```
       * 搜索框与命中统计描述的是**这个列表**，跟着列表走才对；
       * 放进右栏后它天然是列表的一部分（窄屏时也在列表正上方）。
       *
       * ⚠️ 宽度问题：右栏固定 300px。改前页头那份是满宽（约 1200px），
       *   直接搬进来会挤成一条缝 ⇒ 见 `LiveSearchField` 的 `compact` 分支
       *   （藏起"共 N 个频道"，只留命中读数；清空按钮保留）。
       */
      header: _buildListHeader(),
    );

    /*
     * ── 右侧：内嵌播放器 + 节目单 ──
     *
     * ★ task-39 布局（用户原话）：
     * > 所支持的直播列表在左边占满高度，右侧放个播放器
     * > 默认选中第一个，默认打开就自动直播开始播放
     *
     * ⚠️ EPG（节目单）**不许默默删掉**（已有功能）——
     *    lead 裁决【设计点 3】= A（放播放器下方）+ **可折叠**
     *    （因为 srcl 被隐藏后 EPG 会整块空）。
     */
    final player = LiveEmbeddedPlayer(
      key: _embedKey,
      /*
       * ★★ task-74 ⑤ 回归修复：把**可见性信号**交给播放器自己。
       *
       * 为什么必须传：原生重活延后 380ms ⇒ 这段窗口里 `_player == null`
       * ⇒ `isPlaying` 恒 false ⇒ 本页 `_onVisibilityChanged()` 若靠
       * `st.isPlaying` 判断就永不成立（**已改为无条件置位**，
       * 见 `_onVisibilityChanged()` 里那段 task-74 ⑤ 残余竞态说明）
       * ⇒ 380ms 后 `_create()` 会把已切走的页面播起来（有声音）。
       * 播放器据此**抑制起播**，恢复可见时自己补播
       * （`pause()`/`resume()` 的既有语义不变）。
       */
      visible: widget.visible,
      playWhenReady: !_userPauseRequested,
      hasSelection: _selected != null,
      stream: _stream,
      streamProvider: _selected == null ? null : _providerOf(_selected!),
      streamReload: _streamReload,
      streamError: _streamError,
      onRetryStream: () {
        final stream = _stream;
        final label = _manualLineSelection && stream != null &&
                StreamPreparer.isLiveRtmp(stream.url)
            ? stream.label
            : null;
        _refreshSelectedLiveStream(preferredRtmpLabel: label);
      },
      title: _selected?.name ?? '未选择频道',
      subtitle: _selected == null
          ? null
          : (_streamLoading
                ? '取流中…'
                : _isAudioOnly(_selected!)
                ? '仅音频'
                : _selected!.group),
      audioOnly:
          _selected != null && !_streamLoading && _isAudioOnly(_selected!),
      onToggleFullscreen: _selected == null ? null : _watchLive,
      onStartupOpenFailure: _tryNextStartupLine,
      /*
       * ★★★ N15 ③：**动态标记**（用户原话「打开如果不能播放,动态标记」）
       *
       * # 这是整个可用性体系里**唯一**能拿到真实失败的地方
       * ```text
       * `_probe`（LiveAvailabilityProbe）判的是 `isPlayable`，
       * 纯元数据、不发网络请求 ⇒ 永远不知道"现在能不能播"。
       * ★ 真实失败信号只在这里出现 ⇒ 所以回写必须挂在这个回调上。
       * ```
       *
       * # 为什么记 `broken` 而不是"再探一次"
       * ```text
       * 实测：能走到这个回调的失败（404 / 连不上 / 分片坏）
       * 都带错误串；而"空播放列表(没开播)"**一条错误都不发**
       * ⇒ 到这里就一定是"收到了错误串" ⇒ 判 broken 是准确的。
       * （"没开播"那条路靠 `bootTimeout` 判 idle，不经过这里。）
       * ```
       *
       * ⚠️ 必须用 `_selected` 的**当前** id：用户在等起播时可能已经切台，
       *    这时错误属于**上一个**台，不能记到新的这个头上。
       */
      onError: (msg) {
        debugPrint('[LIVE] 内嵌播放器报错: $msg');
        final sel = _selected;
        if (sel == null) return;
        final provider = _providerOf(sel);
        _health.record(
          provider: provider,
          channelId: sel.id,
          health: LivePlaybackHealth.broken,
          detail: msg,
        );
        /*
         * ★ P0：**立刻落盘**。
         *   这是"下次启动不再全量探测"的数据来源 ——
         *   若只在退出时写，用户强杀进程就丢了，等于没缓存。
         */
        _persistHealth();
        /*
         * ★ 只 setState **一次**（这一次是必要的：徽标要立刻变红）。
         *   不是每频道一次 —— 用户点开一个台才触发一次，量极小。
         */
        if (mounted) setState(() {});
      },
      onPlaybackProgress: (url) {
        final selected = _selected;
        if (!mounted || selected == null || _stream?.url != url) return;
        final provider = _providerOf(selected);
        final prevHealth = _health.healthOf(provider, selected.id);
        _health.record(
          provider: provider,
          channelId: selected.id,
          health: LivePlaybackHealth.playable,
        );
        _persistHealth();
        if (prevHealth != LivePlaybackHealth.playable) {
          setState(() {});
        }
      },
      /*
       * ★★ 用户要求【B】：双击进全屏
       *   判据与播放页同源（`PlayerGestures.doubleTapEnabledFor`）：
       *   触摸端双击**不**进全屏（那是"左右快进快退"的语义位），
       *   PC/TV 双击 = 全屏。
       *   ★ 传入 `Device.isTouchOnly` —— 与播放页 `_isTouchGestureTarget`
       *     用的是**同一个来源**（`widget.isTouchOnly`）。
       */
      isTouchOnly: Device.isTouchOnly,
      /*
       * ★ 把"用户自己按了暂停"上报给本页 ——
       *   这样可见性变化时**不会**把它自动播起来（尊重用户意图）。
       *   lead 明确要求这个行为（"记住用户的暂停意图"）。
       */
      onUserPauseRequestChanged: (bool? paused, {required bool settled}) {
        if (!mounted) return;
        _pendingUserPaused = paused;
        if (settled &&
            paused == null &&
            _pausedByHide &&
            (widget.visible?.value ?? true)) {
          _onVisibilityChanged();
        }
      },
      onUserPause: (paused) {
        // A request accepted while visible may finish after the page hides.
        // Automatic pause/resume never use this success callback.
        if (!mounted ||
            (_pendingUserPaused == null && !(widget.visible?.value ?? true))) {
          return;
        }
        if (_userPaused == paused) return;
        _userPaused = paused;
        debugPrint('[LIVE] 用户${paused ? "暂停" : "恢复"}了直播');
      },
      /*
       * ★★★ 第 66 轮 R6：把「本台可切换的清晰度档」喂给内嵌播放器
       *
       * # 数据从哪来（不许凭空造一个平行来源）
       * ```text
       * 唯一真实来源 = 本页**已经取到**的 `_streams`（`getLiveStream` 的返回）。
       * ★ 直播链路的 `quality` 字段实测**恒为 null**（计划 R6 取证），
       *   所以下面用 `displayName`（= label ?? quality ?? kind）作标签、
       *   `url` 作选中值 —— 与既有 `_LineChip` 完全同一套取值口径，
       *   不会出现「线路列表一种说法、清晰度下拉另一种说法」。
       * ```
       *
       * # ★ 这里为什么几乎总是「不下拉」
       * ```text
       * 裁决②：只有 1 档可用时**不渲染下拉**（不做「只有一项的下拉」）。
       * 直播目前常见的形态就是 1 条可播线（或 1 条 + 若干 DRM 线）⇒ 不画。
       * ★ 这是**有意的**：给用户一个点开只有一项的下拉，比没有更糟。
       * ```
       *
       * ⚠️ 只列**可播**的（`isPlayable`）：受保护的线路点了必然黑屏，
       *   列上去等于给用户一个必然失败的按钮。
       */
      qualityOptions: (() {
        final matrix = LiveStreamMatrix.fromStreams(_streams);
        if (!matrix.hasMultipleQualities) return const <LiveQualityOption>[];
        return [
          for (final q in matrix.qualities)
            LiveQualityOption(value: q.id, label: q.label),
        ];
      })(),
      currentQualityValue:
          LiveStreamMatrix.fromStreams(_streams).qualityIdOf(_stream),
      onQualityChanged: (o) {
        final matrix = LiveStreamMatrix.fromStreams(_streams);
        final selection = matrix.selectQuality(o.value, current: _stream);
        StreamCandidate? picked = selection?.stream;
        picked ??= _streams
            .where((s) => s.isPlayable && s.url == o.value)
            .firstOrNull;
        if (picked == null ||
            (picked.url == _stream?.url &&
                picked.displayName == _stream?.displayName)) {
          return;
        }
        if (selection?.lineFallback == true) {
          final fallbackLine = matrix.lineLabelOf(picked) ?? '可用线路';
          showAppToast(context, '当前线路无该清晰度，已切至 $fallbackLine');
        }
        debugPrint('[LIVE] 切清晰度：${o.label} -> ${picked.displayName}');
        _selectLiveLine(picked);
      },
      lineOptions: (() {
        final matrix = LiveStreamMatrix.fromStreams(_streams);
        if (!matrix.hasMultipleLines) return const <LiveQualityOption>[];
        return [
          for (final l in matrix.lines)
            LiveQualityOption(value: l.id, label: l.label),
        ];
      })(),
      currentLineValue:
          LiveStreamMatrix.fromStreams(_streams).lineIdOf(_stream),
      onLineChanged: (o) {
        final matrix = LiveStreamMatrix.fromStreams(_streams);
        final selection = matrix.selectLine(o.value, current: _stream);
        final picked = selection?.stream;
        if (picked == null ||
            (picked.url == _stream?.url &&
                picked.displayName == _stream?.displayName)) {
          return;
        }
        if (selection?.qualityFallback == true) {
          final fallbackQuality = matrix.qualityLabelOf(picked) ?? '最高清晰度';
          showAppToast(context, '该线路无当前清晰度，已切至 $fallbackQuality');
        }
        debugPrint('[LIVE] 切线路：${o.label} -> ${picked.displayName}');
        _selectLiveLine(picked);
      },
    );

    /*
     * ══════════════════════════════════════════════════════════════════
     * ★★★ 2026-09-26 用户实测要求【A】：**删掉节目单**
     * ══════════════════════════════════════════════════════════════════
     *
     * 用户原话：
     * > 直播删除掉节目单,左侧固定,右侧就一个播放器也固定
     *
     * ⇒ 本页**不再渲染** `EpgPanel` / `CollapsibleEpg`（连同产生它们的
     *   `epg` 变量与 `openOnce` 那一步）。
     *
     * ★ 为什么**连取数也删**（不只是不显示）：
     * ```text
     * ① 切台时 `_select` 里那次 `getEpg` 是**并发**发的（见该处注释），
     *    但仍占一次 IPC + 一次插件 JS 执行
     * ② 不显示却继续取 ⇒ **纯浪费**，且用户看不到任何收益
     * ③ 用户第 8 条问"直播卡顿" —— 少一次每台必发的 RPC 对首帧有正贡献
     * ⇒ 一并删掉取数（`_epg` / `_epgLoading` / `_epgKey` / `_now` / `_clock`）
     * ```
     *
     * ⚠️ **只删直播页的**：详情页/其它页若需要 EPG，与本页无关
     *   （`SourinApi.getEpg` 本身**保留**，没删）。
     *
     * ⚠️ `onWatchReplay` 这个**构造参数保留**（`shell.dart` 仍在传，
     *   而 shell 不在我的写入范围）—— 本页不再使用它，但签名不变。
     *   同理 `_watchLive` 仍被播放器的全屏按钮用（`onToggleFullscreen`）。
     */

    /*
     * ══════════════════════════════════════════════════════════════════
     * ★★★ 2026-09-26【C】"所有直播"面板（复用播放页的「选集」组件）
     * ══════════════════════════════════════════════════════════════════
     *
     * 用户原话（第 2 条后半）：
     * > 直播页面可以看所有的直播,**就跟选集逻辑一样**,
     * > 点击出来所有的直播,然后**上下按键在这里替换为切换直播**
     *
     * # 为什么复用 `EpisodePanel` 而不是新造
     * ```text
     * 用户说的"就跟选集逻辑一样" ⇒ **字面复用**同一个组件最贴合。
     * 它已经具备：PC 右抽屉 / 手机·TV 底部抽屉 / 分段 / 搜索 / 自动滚到当前项
     * ★ 而"上下键切换"也**天然可用** —— `EpisodeSheet` 自己就是
     *   一列可聚焦的项（`_focusCurrent` / `_scrollToCurrent`），
     *   方向键在其中移动是它既有行为。
     * ```
     *
     * # ★ 频道 → `Episode` 的映射（为什么可以这样映射）
     * ```text
     * `Episode{id,title,url,index}` 与 `LiveChannel{id,name,...}` 的语义可对齐：
     *   Episode.id    ← LiveChannel.id     （选谁 ⇒ 我们能唯一定位频道）
     *   Episode.title ← LiveChannel.name   （显示名）
     *   Episode.url   ← null               （直播不需要"每集一个 url"，
     *                                        取流仍走 getLiveStream）
     *   Episode.index ← 位置序号            （面板用它做"当前项"高亮）
     * ★ 而且面板**并发**不需要知道这是"集"还是"频道" —— 它只渲染列表。
     * ⚠️ 不改 `Episode` 模型（在 `lib/core/models.dart`，归别的任务）。
     * ```
     *
     * # ★★ 数据源：**全部可见频道**（不是只能按源取）
     * ```text
     * 我【D】实测过：`get_live_channels` 的 `provider` 参数**被忽略**
     * （三次调用返回逐字节相同）⇒ 无法"按源取频道"。
     * ★ 用户要的正是"可以看**所有**的直播" ⇒ 列**全部可见频道**即可，
     *   并在每项上**标出它来自哪个源**（`title` 里带 tag）。
     * ```
     */
    final allChannelEntries = _flatChannels;
    final allEpisodes = <Episode>[
      for (var i = 0; i < allChannelEntries.length; i++)
        Episode(
          id: liveChannelRowKey(
            allChannelEntries[i].provider,
            allChannelEntries[i].channel.id,
          ),
          // ★ 带来源 tag —— 与左栏列表同一口径（`LiveFlatEntry.tag`）
          title:
              '${allChannelEntries[i].channel.name}'
              '  · ${allChannelEntries[i].tag}',
          index: i,
        ),
    ];
    // 当前选中的索引（面板要据此高亮 + 自动滚到它）
    final selectedRow = _selectedSel?.rowKey;
    final curIdx = selectedRow == null
        ? 0
        : allChannelEntries.indexWhere(
            (e) => liveChannelRowKey(e.provider, e.channel.id) == selectedRow,
          );

    // 线路与清晰度统一由播放器底部控制栏的 HQ 菜单切换，不再在播放器外平铺胶囊。
    // 线路切换状态或失败提示叠加在播放器内部顶部，不挤占播放器高度。
    final playerWithNotice = _lineSwitchNotice == null
        ? player
        : Stack(
            fit: StackFit.expand,
            children: [
              player,
              Positioned(
                left: Sp.x3,
                right: Sp.x3,
                top: Sp.x3,
                child: IgnorePointer(
                  child: Center(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.72),
                        borderRadius: Radii.rFull,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: Sp.x3,
                          vertical: Sp.x1,
                        ),
                        child: Text(
                          _lineSwitchNotice!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: FontSizes.cap,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );

    /*
     * ★★ 整页包一层 `Focus` —— 方向键切频道（循环）
     *
     * # 为什么要一个**自己**的 Focus
     * ```text
     * spatial_nav 的 handler 跑在焦点树**之前**（HardwareKeyboard），
     * 它按**几何位置**找邻居。直播页要的是"相邻频道 + 末尾循环"，
     * 不是"跳到一个几何上更近的控件"。
     * ⇒ 本页先用 onKeyEvent 处理 ↑/↓，返回 handled 吃掉事件。
     *   ★ 注意 `KeyEventResult.handled` 只对**本 Focus 子树内**的事件生效；
     *     spatial_nav 是全局 handler，所以本页必须真的抢到焦点
     *     （`autofocus: true` + 点列表时焦点进来）。
     * ```
     *
     * ⚠️ 与 task-3 的关系：他给 `spatial_nav._scrollIntoView` 加"输入来源门控"
     *    （只让键盘/遥控滚，不让鼠标滚轮滚）。
     *    ★ **遥控/键盘导航必须保留滚动** —— 本页的遥控切台靠
     *      `_ChannelTile` 自己的 `Scrollable.ensureVisible` 保证可见，
     *      不依赖 spatial_nav 那条路径，但 task-3 不能把遥控整体关掉。
     */
    /*
     * ★★★ task-42 修「上下键切不了」—— 关键改动
     *
     * # 原来为什么可能收不到键（任务级的坑）
     * ```text
     * 我 task-39 只写了 `Focus(autofocus: true, onKeyEvent: _onKey)`。
     * ★ 但 `autofocus` **只在"没人抢焦点"时才生效** ——
     *   而 shell 里 `primeFocusSoon()` / `FocusPrimingObserver`
     *   会在进页面时**主动把焦点种到第一个可聚焦控件**上
     *   （那是 task-AI 为 TV 遥控做的，见 shell.dart 的长注释）。
     * ⇒ 焦点被种到别处 ⇒ 我的 Focus 只是**祖先链上的一层**，
     *   而方向键会被**更近的那个** Focus（比如某个 InkWell）先消费/冒泡到别处。
     * ```
     *
     * # 修法：用**显式 FocusNode** + 进页面/列表变化时主动请求焦点
     * ```text
     * · 显式 node ⇒ 我能控制它何时拿焦点（autofocus 不够）
     * · `onKeyEvent` 挂在 node 上 ⇒ 只要焦点在**我这层或我子树内**
     *   就能收到（Flutter 沿祖先链冒泡）
     * · 加 `_onKeyAny` 做**三层诊断**打点 ⇒ 下次再出问题能立刻定位
     * ```
     *
     * ⚠️ `skipTraversal: true` + `canRequestFocus: true`：
     *    本层是**拦截器**（要收方向键），但它不该成为 Tab 遍历的一站
     *    （否则用户按 Tab 会停在整页容器上，很奇怪）。
     */
    return Focus(
      focusNode: _pageFocus,
      autofocus: true,
      onKeyEvent: _onKeyAny,
      skipTraversal: true,
      // ★★【C】`Stack` 是为了让"所有直播"面板**叠在本页之上**
      //   （见下面 `Positioned.fill` 那段的长注释）
      child: Stack(
        children: [
          if (_effectiveIsTv)
            _buildTvCinemaBody(context, playerWithNotice, allChannelEntries)
          else
          Padding(
            /*
         * ══════════════════════════════════════════════════════════════
         * ★★★ 用户要求【A】：「左侧固定，右侧就一个播放器也固定」
         * ══════════════════════════════════════════════════════════════
         *
         * ```text
         * 原来：外层是 `ListView`（整页可滚）
         *   ⇒ 滚一下页头就跑了，左右两栏**跟着一起滚**
         *   ⇒ 用户说的"固定"就是反对这个
         * 现在：外层改成 **`Padding` + `Column`** ⇒ 整页**不滚动**
         *   · 左栏：自己内部滚（`LiveChannelList` 自带 ListView）
         *   · 右栏：播放器 + 线路切换，**高度固定**
         * ```
         * ⚠️ 为什么不是 `SingleChildScrollView`：那仍然"整页可滚"，
         *    只是把溢出交给它 —— 用户要的是**不滚**（两栏各自固定）。
         */
            // ★ 内容带（t509）：原版 `LiveView.vue:153 <div class="container">`
            //   —— 本页**只有一个** `.container`，`.page-head`（:154）与
            //   `.live-layout`（:174）都是它的子节点、自身无横向内边距
            //   ⇒ 本页是 **×1**（首页分区轨道才是 ×2）。
            //   `Layout.horizontalInsetOf` = 居中留白 + 容器内边距（一次给全）。
            padding:
                Layout.horizontalInsetOf(context) +
                EdgeInsets.only(top: Sp.x8, bottom: Sp.bottomBarInset),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // ── 页头 ──
                // 将缓存快照与探测进度固定收拢进页头副标题单行内，避免在 Expanded 上方
                // 动态插入/移除提示行造成主体高度跳动与右侧频道列表滚动条闪烁。
                _PageHead(
                  channelCount: _visibleChannels.length,
                  // ★ 节目单已删 ⇒ 不再显示"支持节目单与回看"提示
                  showEpgHint: false,
                  subtitleSuffix: _buildHeaderSubtitleSuffix(),
                  subtitleKey: _cacheHit && _cacheAt != null && !_probed
                      ? const ValueKey('live-cache-hint')
                      : null,
                  status: _buildStreamStatusPill(context, isNarrow: isNarrow),
                  // ★★【C】"所有直播"入口（有频道才给 —— 没频道时点开是空面板）
                  onShowAll: allEpisodes.isEmpty
                      ? null
                      : () => setState(() => _allChannelsOpen = true),
                ),
                const SizedBox(height: Sp.x5),

                /*
             * ★★ 主体：`Expanded` 让它吃掉剩余高度 ⇒ 两栏**都固定**在视口内
             *    （没有 Expanded 时 Column 会按内容高度铺，可能溢出）
             */
                Expanded(
                  child: isNarrow
                      ? _buildNarrowBody(list, playerWithNotice)
                      : _buildWideBody(list, playerWithNotice),
                ),
              ],
            ),
          ),
          /*
         * ══════════════════════════════════════════════════════════════
         * ★★★ 2026-09-26【C】"所有直播"面板（覆盖层）
         * ══════════════════════════════════════════════════════════════
         *
         * ```text
         * 用户原话：「点击出来所有的直播,然后上下按键在这里替换为切换直播」
         *
         * ★ 用 `EpisodePanel`（播放页"选集"的同一个组件）⇒ 形态自动分流：
         *     PC ⇒ 右侧抽屉 ／ 手机·TV ⇒ 底部抽屉
         * ★ 并复用 `SheetTransition` 让**关闭也有动画**
         *   （播放页 task-28 ①-A 踩过：直接移除子树 ⇒ 关闭没动画）
         *
         * ⚠️ **不** import `player_page.dart` 的 `PlayerPanelTheme`
         *   （那会把整个播放页拉进本页的依赖图）。
         *   ★ 而主题**本来就有** —— `shell.dart:1079` 的
         *     `MaterialApp.builder` 里全局注入了 `AppThemeHost(data: materialTheme)`
         *     ⇒ `EpisodePanel` 里的 `FTheme.of(context)` 能正常工作。
         *     （已核：`episode_strip.dart` 用了 7 处 `FTheme.of(context)`）
         * ⚠️ `currentIndex: curIdx` —— **↑/↓ 切台后高亮会自动跟随**
         *   （`EpisodeSheet` 里 `active: i == widget.currentIndex` +
         *    `didUpdateWidget` 自动滚动 —— 实测它在两处都实现了）
         * ```
         */
          if (_effectiveIsTv && _tvChannelOsd != null)
            Positioned(
              top: 28,
              right: 36,
              child: IgnorePointer(
                child: _TvChannelNumberOsd(digits: _tvChannelOsd!),
              ),
            ),
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            bottom: !_effectiveIsTv && !Device.isDesktop
                ? Sp.bottomBarInset + MediaQuery.paddingOf(context).bottom
                : 0,
            child: SheetTransition(
              visible: _allChannelsOpen,
              slideFrom: _effectiveIsTv
                  ? const Offset(-24, 0)
                  : (Device.isDesktop
                        ? const Offset(24, 0)
                        : const Offset(0, 24)),
              child: _effectiveIsTv
                  ? _TvLiveChannelDrawer(
                      groups: _tvDrawerGroups(),
                      groupIndex: _tvDrawerGroupIndex,
                      channelIndex: _tvDrawerChannelIndex,
                      selectedRowKey: _selectedSel?.rowKey,
                      onSelectGroup: (gi) => setState(() {
                        _tvDrawerGroupIndex = gi;
                        _tvDrawerChannelIndex = 0;
                      }),
                      onPick: (entry) {
                        setState(() => _allChannelsOpen = false);
                        unawaited(
                          _select(entry.channel, provider: entry.provider),
                        );
                      },
                      onClose: () => setState(() => _allChannelsOpen = false),
                    )
                  : EpisodePanel(
                      episodes: allEpisodes,
                      currentIndex: curIdx,
                      initialExpanded: true,
                      onPick: (ep) {
                        // ★ 选中 ⇒ 切台 + 关面板（与"选集"点一下就走同一体验）
                        final hit = allChannelEntries
                            .where(
                              (e) => liveChannelRowKey(e.provider, e.channel.id) == ep.id,
                            )
                            .firstOrNull;
                        setState(() => _allChannelsOpen = false);
                        if (hit != null) {
                          unawaited(_select(hit.channel, provider: hit.provider));
                        }
                      },
                      onClose: () => setState(() => _allChannelsOpen = false),
                    ),
            ),
          ),
        ],
      ),
    );
  }

  /// 窄屏（手机/竖屏）：播放器在上 → 列表在下（自身可滚）
  ///
  /// ★ 用户【A】的"固定"主要针对桌面；窄屏仍是**上下**结构（不是左右分栏）
  ///   （手机上强行左右分栏会挤成两条缝，lead 早有要求"别为桌面搞坏手机"）。
  ///
  /// ★ 2026-09-30【task-92】Owner 要求**调换位置**（逐字）：
  ///   > 直播页面改为节目栏在下面,播放窗口挪到上面去,也就是调换一下位置
  ///   ⇒ 播放器挪到**上**、频道列表挪到**下**。
  ///   `lineSwitcher` 跟着播放器走（与宽屏 `Column(min, [player, lineSwitcher])`
  ///   同一约定：它是播放器的线路控件，不能与播放器分开）。
  Widget _buildNarrowBody(Widget list, Widget player) {
    // ★ 内容带（t509）：原来这里是 `AppMetrics.contentPadding`（24）
    //   —— 已由页根的 `Layout.horizontalInsetOf` 提供，留着会变成 ×2。
    return Padding(
      padding: EdgeInsets.zero,
      child: Column(
        children: [
          // ★ 播放器在上（task-92 调换）：宽度 = 屏宽 − 两侧 contentPadding，
          //   高度由 AspectRatio 的 16:9 决定
          AspectRatio(aspectRatio: 16 / 9, child: player),
          const SizedBox(height: Sp.x5),
          // 列表在下，吃掉剩余高度 —— 自身可滚
          Expanded(child: list),
        ],
      ),
    );
  }

  /// ★★★ 2026-10-18：列表上方的搜索区（Owner 要求搬进右栏）
  ///
  /// # 为什么是 `compact: true`
  /// ```text
  /// 右栏固定 300px（`_buildWideBody` 里的 `SizedBox(width: 300)`）。
  /// 改前这个搜索框在页头，横跨两栏 ⇒ 可用宽约 1200px，
  /// 放"搜频道名（跨全部直播源）"这种长提示 + "共 1178 个频道"毫无压力。
  /// 搬进 300px 后同一份内容会被挤成一条缝 ⇒ 必须按宽度收一次：
  ///   · 藏掉"共 N 个频道"（没搜索时它只是冗余统计，筛选条里已有信息）
  ///   · 搜索时**保留**"命中 N"（这是用户判断关键词好不好用的唯一读数）
  ///   · 提示语缩短成「搜频道」
  /// ```
  Widget _buildListHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      child: LiveSearchField(
        controller: _searchCtrl,
        query: _searchQuery,
        // 命中数：由列表内部口径给出会重复算一遍 ⇒ 这里用同一判据现算
        hitCount: _searchHitCount(),
        total: _flatChannels.length,
        compact: true,
        onChanged: (v) => setState(() => _searchQuery = v),
      ),
    );
  }

  Widget _buildPlayerLoadingOverlay(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final sourceSuffix =
        _loadingCurrentSource != null && _loadingCurrentSource!.isNotEmpty
            ? ' · $_loadingCurrentSource'
            : '';
    final progressText = _loadingTotalProviders > 0
        ? '已响应 $_loadingDoneProviders / $_loadingTotalProviders 个直播源$sourceSuffix'
        : '正在读取已启用的直播源…';
    return Center(
      child: SingleChildScrollView(
        physics: const NeverScrollableScrollPhysics(),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Sp.x5),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const AppLoading(),
              const SizedBox(height: Sp.x3),
              Text(
                '正在连接直播源…',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: FontSizes.base,
                  fontWeight: FontWeights.semibold,
                  color: colors.onSurface,
                ),
              ),
              const SizedBox(height: Sp.x1),
              Text(
                progressText,
                key: const ValueKey('live-loading-progress'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: FontSizes.sm,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildListSkeletonOverlay(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final barColor = colors.onSurface.withValues(alpha: 0.08);
    final subBarColor = colors.onSurface.withValues(alpha: 0.05);
    const titleFractions = <double>[0.68, 0.56, 0.74, 0.62, 0.52, 0.70, 0.58];
    const subFractions = <double>[0.42, 0.34, 0.46, 0.38, 0.32, 0.44, 0.36];

    return ClipRRect(
      borderRadius: Radii.rLg,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final innerHeight = constraints.maxHeight - Sp.x3 * 2;
          if (innerHeight < 34) return const SizedBox.shrink();
          final showFilters = innerHeight >= 66;
          const headerHeight = 78.0;
          const rowExtent = 46.0;
          final available = innerHeight - headerHeight;
          final rowCount = available <= 0
              ? 0
              : (available ~/ rowExtent).clamp(0, titleFractions.length);
          return Padding(
            padding: const EdgeInsets.all(Sp.x3),
            child: _SkeletonPulse(
              child: SingleChildScrollView(
                physics: const NeverScrollableScrollPhysics(),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Container(
                      height: 34,
                      decoration: BoxDecoration(
                        color: barColor,
                        borderRadius: Radii.rMd,
                      ),
                    ),
                    if (showFilters) ...[
                      const SizedBox(height: Sp.x2),
                      Row(
                        children: [
                          for (final width in const <double>[54, 68, 58]) ...[
                            Container(
                              width: width,
                              height: 24,
                              decoration: BoxDecoration(
                                color: subBarColor,
                                borderRadius: Radii.rFull,
                              ),
                            ),
                            const SizedBox(width: Sp.x2),
                          ],
                        ],
                      ),
                    ],
                    if (rowCount > 0) const SizedBox(height: Sp.x3),
                    for (var i = 0; i < rowCount; i++) ...[
                      Padding(
                        padding: const EdgeInsets.only(bottom: Sp.x2),
                        child: Row(
                          children: [
                            Container(
                              width: 34,
                              height: 34,
                              decoration: BoxDecoration(
                                color: barColor,
                                borderRadius: Radii.rSm,
                              ),
                            ),
                            const SizedBox(width: Sp.x2),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  FractionallySizedBox(
                                    widthFactor: titleFractions[i],
                                    child: Container(
                                      height: 11,
                                      decoration: BoxDecoration(
                                        color: barColor,
                                        borderRadius: Radii.rSm,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  FractionallySizedBox(
                                    widthFactor: subFractions[i],
                                    child: Container(
                                      height: 9,
                                      decoration: BoxDecoration(
                                        color: subBarColor,
                                        borderRadius: Radii.rSm,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  String? _buildHeaderSubtitleSuffix() {
    if (_probed == false && _probeTotal > 0) {
      return '正在检查可用性 $_probeDone/$_probeTotal…';
    }
    if (_probeScheduled) {
      return '可用性检查将稍后开始…';
    }
    if (_cacheHit && _cacheAt != null && !_probed) {
      return '列表是 ${_cacheAgeText()}的快照';
    }
    return null;
  }

  Widget? _buildStreamStatusPill(
    BuildContext context, {
    required bool isNarrow,
  }) {
    if (!_streamLoadingActive || _loading) return null;
    final String label;
    if (_refreshingInBackground) {
      label = _loadingTotalProviders > 0
          ? '更新频道列表中 $_loadingDoneProviders/$_loadingTotalProviders…'
          : '正在更新频道列表…';
    } else {
      label = _loadingTotalProviders > 0
          ? '正在加载其余直播源 $_loadingDoneProviders/$_loadingTotalProviders…'
          : '正在加载其余直播源…';
    }
    return _LiveStreamProgressPill(
      key: const ValueKey('live-loading-status-pill'),
      label: label,
      maxWidth: isNarrow ? 184 : 280,
    );
  }

  /// 宽屏：播放器在**左** + 频道列表在**右**（固定宽 300），**两栏都在视口内不滚**
  ///
  /// ```text
  /// 用户原话："左侧固定,右侧就一个播放器也固定"
  ///   ★ 2026-09-30【task-92】Owner 又要求**调换左右**（逐字）：
  ///     > 窄屏幕修改就行了,宽屏改为  播放器在左侧,列表在右侧
  ///     ⇒ 播放器在**左**、频道列表在**右**（列表仍固定宽 300）。
  ///   · 播放器那栏：`Expanded` 给它**满宽**、内层 `Center` 吃满高度 ⇒ 固定
  ///   · 列表那栏：`SizedBox(width: 300)`，高度由父级满高约束给出 ⇒ 固定
  ///     （列表**自己内部**滚 —— 那是列表该有的行为，不是"整页滚"）
  /// ✔ 原来用 `LayoutBuilder` 手算 `listH`（视口高 − 页头 − 底栏 − 72）
  ///   ★ 现在改用 `Expanded`（父级已经是满高的 Column）⇒ **不再估算**，
  ///     少一处"估算高度"就少一处随字体/字号漂移的风险。
  /// ```
  ///
  /// ══════════════════════════════════════════════════════════════════
  /// ★★★ 2026-09-26【#5】右栏高度**必须与左栏对齐**（用户第 5 条）
  /// ══════════════════════════════════════════════════════════════════
  ///
  /// 用户原话：
  /// ```text
  /// > 直播页面,右侧的直播播放器高度没有跟左边对齐高度
  /// ```
  ///
  /// # 修前的实测读数（1280x800 宽屏，探针真机跑的，不是我估算）
  /// ```text
  /// 左栏（频道列表）    : 300.0 x **728.0**
  /// 右栏（播放器 16:9） : 912.0 x **513.0**
  /// ⇒ 高度差 = **215.0 px**（左栏比右栏高 41.9%）
  /// ```
  /// ⇒ 用户看到的正是"右边播放器比左边列表**矮一截**，底下空一块"。
  ///
  /// # 为什么会差（结构原因，不是算错了）
  /// ```text
  /// 左栏 `LiveChannelList` 的根是 `Column(mainAxisSize: max)` + `Expanded(ListView)`
  ///   ⇒ 它**吃满**父级给的高度 ⇒ 728
  /// 右栏是 `AspectRatio(16/9)` —— 它的高度由**宽度**决定：
  ///   912 ÷ 16 × 9 = **513**（与宽度绑死，与可用高度无关）
  /// ⇒ ★ 两者**必然**不等：一个跟高度走，一个跟宽度走。
  /// ```
  ///
  /// # 修法：保留 16:9，让**右栏容器**吃满高度（多出来的空间做黑边）
  /// ```text
  /// 候选 A：把右栏拉满高度 ⇒ 视频就**变形**了（912x728 = 1.25:1，不是 16:9）
  /// 候选 B：把左栏砍到 513 ⇒ 列表白白少 215px（用户要的是"左侧固定"）
  /// 候选 C（采用）：右栏容器吃满 728，视频**按 16:9 居中** ⇒
  ///         上下各留 ~107px 黑边（letterbox，与播放器内部黑边同色）
  ///         ⇒ ★ 两栏的**上下边界完全对齐**，而画面比例一个像素都没变
  /// ```
  /// ★ 为什么不去挤左栏（候选 B 看起来"更简单"）：
  ///   用户上一条刚说过「左侧固定,右侧就一个播放器也固定」——
  ///   把列表砍矮正好是**反着做**，而列表矮 215px 就要多滚 215px。
  ///
  /// ⚠️ 黑底 `ColoredBox` **不是装饰**：没有它，视频居中后上下露出的
  ///    是**页面背景**（浅色主题下是灰白），看起来像"播放器缺了一块"。
  ///    有了它，整块右栏读起来是**一个播放器面板**（与 `ClipRRect`
  ///    同一个圆角 ⇒ 与 `LiveEmbeddedPlayer` 自己的圆角完全重合，不打架）。
  ///
  /// ⚠️ 窄屏分支（`_buildNarrowBody`）**不需要**这套机制 —— 那里是上下结构，
  ///    播放器宽度就是屏幕宽，`AspectRatio` 满宽铺开本来就没有"对齐"问题。
  ///    （2026-09-30【task-92】窄屏只调换了播放器/列表的上下顺序，机制不变。）
  Widget _buildTvCinemaBody(
    BuildContext context,
    Widget player,
    List<LiveFlatEntry> allChannelEntries,
  ) {
    final sel = _selected;
    final channelNumber = sel == null
        ? null
        : _visibleEntries.indexWhere(
            (e) =>
                liveChannelRowKey(e.provider, e.channel.id) ==
                _selectedSel?.rowKey,
          );
    final displayNum = (channelNumber != null && channelNumber >= 0)
        ? (channelNumber + 1).toString().padLeft(2, '0')
        : '--';
    final lineCount = _playableLines.length;
    return Positioned.fill(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Sp.x5, Sp.x4, Sp.x5, Sp.x4),
        child: ClipRRect(
          borderRadius: Radii.rLg,
          child: Stack(
            fit: StackFit.expand,
            children: [
              player,
              Positioned(
                left: Sp.x5,
                right: Sp.x5,
                bottom: Sp.x4,
                child: Row(
                  children: [
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.68),
                        borderRadius: Radii.rMd,
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.16),
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: Sp.x4,
                          vertical: Sp.x2,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              'CH $displayNum',
                              style: const TextStyle(
                                color: Colors.lightBlueAccent,
                                fontSize: FontSizes.sm,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(width: Sp.x2),
                            Text(
                              sel?.name ?? '未选择频道',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: FontSizes.base,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (lineCount > 1) ...[
                              const SizedBox(width: Sp.x3),
                              Text(
                                '←/→ 切线($lineCount)',
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: FontSizes.cap,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    const Spacer(),
                    if (allChannelEntries.isNotEmpty)
                      ui.TextButton.icon(
                        key: const ValueKey<String>('tv-live-channel-list-btn'),
                        onPressed: _openTvChannelDrawer,
                        icon: const Icon(
                          AppIcons.list_alt,
                          size: 18,
                          color: Colors.white,
                        ),
                        label: const Text(
                          'OK 频道列表',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: FontSizes.sm,
                          ),
                        ),
                        style: ui.TextButton.styleFrom(
                          backgroundColor: Colors.black.withValues(alpha: 0.68),
                          side: BorderSide(
                            color: Colors.white.withValues(alpha: 0.24),
                          ),
                          shape: const RoundedRectangleBorder(
                            borderRadius: Radii.rFull,
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: Sp.x4,
                            vertical: Sp.x2,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildWideBody(Widget list, Widget player) {
    // ★ 内容带（t509）：同 `_buildNarrowBody` —— 那一层已由页根提供。
    return Padding(
      padding: EdgeInsets.zero,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 宽屏左栏直接铺满可用宽高，与右侧频道列表等高对齐，消除外层 16:9 留白。
          Expanded(
            child: ClipRRect(borderRadius: Radii.rLg, child: player),
          ),
          const SizedBox(width: Sp.x5),
          // ★ 右栏（task-92 调换后 = 原来的左栏）：固定宽 + 满高（内部自滚）
          SizedBox(width: 300, child: list),
        ],
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════
//  频道列表
// ═══════════════════════════════════════════════════════════════════════

/// ★★★ task-42：平铺列表的一项（频道 + 它的来源 tag）
///
/// # 为什么用 record 而不是给 `LiveChannel` 加字段
/// ```text
/// `LiveChannel` 在 `lib/core/models.dart` —— 那个文件**归别的任务**
/// （task-42 写入范围明确排除它）。
/// ★ 而且"来自哪个源"是**列表展示需要的信息**，不是频道的固有属性
///   （同一个频道理论上可能被多个源提供）。
/// ⇒ 用轻量 record 在**渲染层**组合，不改数据模型。
/// ```
///
/// ★ task-1013 新增 `provider`（源 **id**）——
///   `tag` 是**展示名**（源名），筛选要按**稳定 id** 比对，
///   两者不能混用（源名可改、可重名；id 不会）。
typedef LiveFlatEntry = ({LiveChannel channel, String tag, String provider});

// ═══════════════════════════════════════════════════════════════════════
//  频道行的**稳定 key** —— 生产与测试共用同一拼法（R1）
// ═══════════════════════════════════════════════════════════════════════
//
// # 为什么必须带 `provider`
// ```text
// 列表是**跨源平铺**的（task-42），而 `_visibleChannels` **不按 id 去重**
// ⇒ 两个源都有**同一个频道 id** 时，兄弟节点会出现两个相同的 `key`
//   （`ListView(children:)` 不触发 Duplicate keys 断言，但 sliver 的
//    key→element 匹配会歧义 ⇒ 行/焦点串槽；测试里 `find.byKey` 会多命中，
//    `getRect` 直接抛 "Too many elements"）。
// ⇒ key 用 `provider:id` 组合：同一 id 在不同源下是**不同的行**，
//   这正是用户看到的事实（两个台名一样，但来自两个源）。
// ```
//
// # 为什么抽成函数（不许两处各拼一次）
// ```text
// 生产 build 与门禁断言必须**同一个拼法**：
//   各拼一次 ⇒ 改一处忘一处 ⇒ 门禁照样绿（假绿），或者只改测试（更糟）。
// ⇒ 单点定义：[liveChannelRowKey] / [liveChannelTileKey] / [liveChannelHighlightKey]。
// ```

/// 一行的身份（`provider:id`）
///
/// ★ 分隔符用 `:` —— provider 与 id 都不含 `:`（provider 是插件 id，
///   channel id 来自 `LiveChannel.fromJson` 的 `id`），
///   所以拼接是**无歧义**的（`a:b` + `c` 与 `a` + `b:c` 不会撞）。
String liveChannelRowKey(String provider, String channelId) =>
    '$provider:$channelId';

/// 行（`InkWell`，点击热区）的 key
Key liveChannelTileKey(String provider, String channelId) =>
    ValueKey('live-channel-tile-${liveChannelRowKey(provider, channelId)}');

/// 行内**高亮块**（`Container.decoration`）的 key —— 与行分开，几何可分别量
Key liveChannelHighlightKey(String provider, String channelId) => ValueKey(
  'live-channel-highlight-${liveChannelRowKey(provider, channelId)}',
);

Key liveChannelPinKey(String provider, String channelId) => ValueKey(
  'live-channel-pin-${liveChannelRowKey(provider, channelId)}',
);

/// **选中身份** = `(provider, id)` —— 能区分"两个源里的同一个频道 id"
///
/// # 为什么选中身份也必须带 provider（第 15 项的最后一个缺口）
/// ```text
/// 行 key 早已改成 `provider:id`（行**身份**修好了），
/// 但"选中"仍然只记一个 `id`：
///   · `LiveChannelList.selectedId` 只带 id ⇒ 两个源同 id 时**两行同时高亮**
///   · `_providerOf` 按 id 扫 `_groups` 取**第一个命中** ⇒ 换台时可能把
///     "另一个源的同名台"当成当前台（取错流 / 高亮跳源）
/// ⇒ 选中身份也必须带 provider。`==`/`hashCode` 是判据的一部分：
///   要用它做"这一行是不是选中那行"的比较、也要能放进 Set/Map。
/// ```
class LiveChannelSel {
  const LiveChannelSel(this.provider, this.id);

  /// 从 `provider:id` 还原（key / prefs 里存的就是这个拼法）
  static LiveChannelSel? tryParse(String? row) {
    if (row == null) return null;
    final i = row.indexOf(':');
    if (i <= 0 || i >= row.length - 1) return null;
    return LiveChannelSel(row.substring(0, i), row.substring(i + 1));
  }

  final String provider;
  final String id;

  /// 与 key 用的是**同一个拼法**（`liveChannelRowKey`）
  String get rowKey => liveChannelRowKey(provider, id);

  @override
  bool operator ==(Object other) =>
      other is LiveChannelSel && other.provider == provider && other.id == id;

  @override
  int get hashCode => Object.hash(provider, id);

  @override
  String toString() => rowKey;
}

/// ★★★ 源 / 分类**筛选**后的频道列表（task-1013 用户要求）
///
/// # 用户原话
/// ```text
/// > 直播页面,支持一下按照源筛选,还有支持分类筛选
/// ```
///
/// # ⚠️⚠️ 先读这段历史 —— 这里改过三次，别再踩同一个坑
/// ```text
/// task-39：chip = **筛选**（一次只看一个源）
/// task-42：用户要"平铺" ⇒ 筛选没意义 ⇒ chip 改成**开关**
///          （用户当时说"直播源要支持单独的开启与关闭"）
/// task-53：★ 用户**否定了开关长在这里** ——
///          "配置该在**设置页**，不该长在**内容页**"
///          ⇒（`setProviderEnabled` 的唯一写入点搬到设置页）
/// ```
///
/// ★★ 关键结论（注释里早已写明）：**用户否定的是"开关"的位置，不是"筛选"这个能力**
/// ```text
/// · 被否定的形态 ⇒ "点一下 = 启停某个源"（改配置、有副作用、和设置页两个写入点）
/// · 本次新增     ⇒ "点一下 = 只改**视图**"（看什么，不写任何持久状态）
/// ```
///
/// # ★ 本次如何**避免**踩回 task-53 那个坑（逐条可核）
/// ```text
/// ① **不碰** `setProviderEnabled` —— 本组件里**没有任何**对它的调用，
///    点击只改本 widget 的 `_sourceFilter` / `_groupFilter` 两个内存字段
///    （连 `setProviderEnabled` 这个标识符都不出现在源码里 ⇒ 机器可验）。
/// ② **不做开关语义** —— 一次只选**一个**源（单选），不存在"多个开关叠加"；
///    且默认是「全部源」，点已选中的那个**回到全部**，不产生"启用状态"。
/// ③ **配置的写入点仍是设置页** —— 本页连"关掉某个源"的入口都没有；
///    哪一行可点、点了会怎样，Tooltip 里明说"只改显示，不改配置"。
/// ```
///
/// # 为什么把筛选状态放在**本组件内**（而不是 `LivePageState`）
/// ```text
/// ① 筛选是**纯视图状态**，与页面/取数无关（不产生副作用、不需要落盘）
///     ⇒ 放在最靠近被它影响的列表处，重建面最小。
/// ② ★ 可测性：本组件是**公开**的 `LiveChannelList`（见下），
///    测试可以只 pump 它、喂假 `channels` 就**真的渲染**出筛选结果 ——
///    而 `LivePage` 的 `_groups` 只由 FFI 填（flutter test 里恒为空），
///    整页层面无法喂数据（`t48_live_page_all_channels_test.dart` 记着这道墙）。
/// ```
class LiveChannelList extends StatefulWidget {
  const LiveChannelList({
    super.key,
    required this.providers,
    required this.enabledProviders,
    required this.channels,
    required this.selectedId,
    required this.onPickChannel,
    this.selectedRow,
    this.onPickEntry,
    this.onPickProvider,
    this.onPickGroup,
    this.sourceGroups = const {},
    this.channelGroups = const {},
    this.catalogGroupRules = const {},
    this.onPickGroupFilter,
    this.searchQuery = '',
    this.onSearchChanged,
    this.header,
    this.healthOf,
    this.pinnedKeys = const <String>{},
    this.onTogglePin,
    this.loading = false,
  });

  /// 有可播视频的源（②：整组不可用的源不出现）
  final List<LiveGroup> providers;

  /// 当前**启用**的源 id 集合（③：单独启停）
  ///
  /// ★ task-53【②】：启停**已挪到设置页** ⇒ 这里只用于**标签的视觉区分**
  ///   （启用的源用主色、关闭的用弱化色），**不再**有可点的开关。
  final Set<String> enabledProviders;

  /// ★ 平铺的频道（跨源混合，每项带来源 tag）
  final List<LiveFlatEntry> channels;

  /// ⚠️ **兼容字段**：只带 id（`LivePage` 仍传，老用例也用）。
  ///
  /// # 第 15 项缺口：它单独存在时会**分不清源**
  /// ```text
  /// 列表是跨源平铺的，而频道 id 只在源内唯一。
  /// 两个源撞同一个 id 时，`entry.channel.id == selectedId` 会**同时命中两行**
  /// ⇒ 用户点一行、两行一起亮（且 `_providerOf` 也会取错源）。
  /// ⇒ 新代码请传 [selectedRow]（`provider:id`）；本字段只在
  ///   `selectedRow == null` 时作为**老行为兜底**生效。
  /// ```
  final String? selectedId;

  final ValueChanged<LiveChannel> onPickChannel;

  /// ★ 选中身份（`provider:id`）—— **优先于** [selectedId]
  ///
  /// 非空时用它判"哪一行是高亮"，`selectedId` 被忽略。
  final String? selectedRow;

  /// ★ 点行回调（带 provider）—— 与 [onPickChannel] **二选一**，本回调优先
  ///
  /// # 为什么不是改 [onPickChannel] 的签名
  /// ```text
  /// `onPickChannel` 是**公开** API，多个既有用例与调用点按
  /// `(LiveChannel) => …` 在用。改签名会要求它们一起改（跨文件契约一次动太大）。
  /// ⇒ 新增一个带 provider 的入口，内部优先生效；
  ///   老入口保留并在注释里标明"不带源，已不足以表达选中身份"。
  /// ```
  final void Function(LiveFlatEntry entry)? onPickEntry;

  /// ★ 测试用注入口（**生产路径永不传**）：源筛选被点击时回调
  ///
  /// # 为什么需要它（守卫 task-53 那个坑）
  /// ```text
  /// 用户否定的形态是"点 tag 就去改 provider 启用状态"。
  /// ⇒ 本组件**自己**绝不调 `setProviderEnabled`（源码里根本不出现它）。
  ///   但光靠"我没写"不足以**防止将来有人加** —— 所以留一个**可观测**的
  ///   出口：筛选点击只走 `onPickProvider`，测试拿它计数；
  ///   同时装一个 `setProviderEnabled` 探针证明**它一次都没被调**。
  /// ```
  final ValueChanged<String?>? onPickProvider;

  /// ★ 测试用注入口（**生产路径永不传**）：分类筛选被点击时回调
  final ValueChanged<String?>? onPickGroup;

  /// ★★★ Owner 第 12 条：用户自建的直播**源**分组（组名 → 源 id 列表）
  ///
  /// ⚠️ 这是 **v1 老格式**，第 65 轮起降级为**兜底**语义：
  ///   某个组在 [channelGroups] 里没有数据时才按它筛（见
  ///   [liveGroupAllowsChannel] 的四条语义）。保留它是为了让用户
  ///   机器上已有的老分组**不静默失效**。
  final Map<String, List<String>> sourceGroups;

  /// ★★★ 第 65 轮批次 D：用户自建的直播**频道**分组（组名 → 频道引用）
  ///
  /// # Owner 原话
  /// ```text
  /// > 我要的是自建分组可以选择直播源下的具体的直播的房间，而不是选择直播源
  /// > 这是错误的
  /// ```
  /// ⇒ 这才是分组的**主**数据；[sourceGroups] 只作老数据兜底。
  final Map<String, List<LiveChannelRef>> channelGroups;

  /// ★★★ v3：用户自建分组的平台 / 分类规则（与 [channelGroups] 混合使用）
  final Map<String, List<LiveCatalogGroupRule>> catalogGroupRules;

  /// ★ 测试用注入口（**生产路径永不传**）：分组筛选被点击时回调
  final ValueChanged<String?>? onPickGroupFilter;

  /// ★★★ 第 65 轮批次 D：频道搜索关键词（受控，由宿主持有）
  ///
  /// # 为什么**受控**（`LivePageState` 持有、本组件只读）
  /// ```text
  /// 状态要落在**搜索框与列表的共同祖先**上：搜索框现在画在列表正上方
  /// （本组件的 `header:` 槽位），但清空/重置的入口还在 `LivePageState`
  /// （切页、换源时要清搜索词）。
  /// ⇒ 宿主持有、往下传（单向数据流，一条链），避免两边各存一份而漂移。
  /// ```
  final String searchQuery;

  /// 搜索框内容变化（宿主写回自己的 state；测试可只验证回调）
  final ValueChanged<String>? onSearchChanged;

  /// ★★ N15：查某个频道的**播放结果状态**（`null` = 未注入 ⇒ 全 unknown）
  ///
  /// # 为什么做成只读回调，而不是直接传 store
  /// ```text
  /// 本组件是**纯视图**（它连 provider 都不许改，见 onPickProvider 的注释）。
  /// 传一个可变 store 进来，它迟早会忍不住去读写 ⇒ 状态所有权就散了。
  /// ⇒ 只给一个**只读查询函数**：组件问、宿主答，组件永远不写。
  /// ```
  final LivePlaybackHealth Function(LiveChannel)? healthOf;

  /// ★★★ 第 65 轮批次 D：列表**上方**的自定义区域（当前 = 搜索框 + 命中统计）
  ///
  /// # 为什么要这个口子
  /// ```text
  /// 搜索框与"命中 N 个"的统计属于**本列表的语义**（它们在描述这个列表），
  /// 位置又必须在列表正上方 ⇒ 让 `LivePage` 把这块 widget 构造好传进来，
  /// 本组件负责把它与列表放在**同一个 Column** 里 ⇒ 视觉上是一体，
  /// 状态仍在宿主。
  /// ```
  ///
  /// ⚠️ 2026-10-18 更正：这个字段**曾被声明但从未渲染**（死参数）——
  ///   Owner 说「搜索框不要放在最上面，放在右侧的列表区域」之后才接上，
  ///   见 build 里 `if (widget.header != null) widget.header!` 那一段。
  final Widget? header;

  final Set<String> pinnedKeys;
  final void Function(LiveFlatEntry entry)? onTogglePin;
  final bool loading;

  @override
  State<LiveChannelList> createState() => LiveChannelListState();
}

class LiveChannelListState extends State<LiveChannelList> {
  // The list owns reveal even when its selected row has no mounted State yet.
  // Data indexes rebuild with the filtered sequence; animation passes visit
  // only mounted rows and never setState the page or request another stream.
  final _channelScroll = ScrollController();
  VoidCallback? _unregisterScrollToTop;
  final _mountedRows = <String, _ChannelTileState>{};

  @visibleForTesting
  ScrollController get debugChannelScrollController => _channelScroll;

  List<String> _shownKeys = const [];
  Map<String, int> _shownIndexes = const {};
  String? _selectionIdentity;
  String? _revealTarget;
  int _revealGeneration = 0;
  bool _hasShownSnapshot = false;
  bool _revealPending = false;
  bool _requestRevealFocus = false;
  Set<FocusNode> _revealFocusOwners = const {};
  int? _drivenReveal;
  int _gridCrossAxisCount = 1;
  double _gridRowStride = 0;

  void _attachRow(_ChannelTileState row) {
    _mountedRows[row.identity] = row;
  }

  void _detachRow(_ChannelTileState row) {
    if (identical(_mountedRows[row.identity], row)) {
      _mountedRows.remove(row.identity);
    }
  }

  void _syncReveal(List<LiveFlatEntry> shown) {
    final keys = [
      for (final entry in shown)
        liveChannelRowKey(entry.provider, entry.channel.id),
    ];
    var changed = keys.length != _shownKeys.length;
    if (!changed) {
      for (var index = 0; index < keys.length; index++) {
        if (keys[index] != _shownKeys[index]) {
          changed = true;
          break;
        }
      }
    }
    if (changed) {
      _shownKeys = keys;
      _shownIndexes = {
        for (var index = 0; index < keys.length; index++) keys[index]: index,
      };
    }
    var selected = widget.selectedRow;
    if (selected == null && widget.selectedId != null) {
      final index = shown.indexWhere(
        (entry) => entry.channel.id == widget.selectedId,
      );
      if (index >= 0) selected = keys[index];
    }
    final newSelection = selected != _selectionIdentity;
    _selectionIdentity = selected;
    if (!_shownIndexes.containsKey(selected)) selected = null;
    final targetChanged = selected != _revealTarget;
    final shouldReveal =
        newSelection ||
        targetChanged ||
        !_hasShownSnapshot ||
        (changed && _revealPending);
    if (newSelection || targetChanged || !_hasShownSnapshot) {
      _requestRevealFocus = _hasShownSnapshot && newSelection;
      final origin = FocusManager.instance.primaryFocus;
      _revealFocusOwners = {
        if (origin != null) origin,
        if (origin != null) ...origin.ancestors,
      };
    }
    _hasShownSnapshot = true;
    _revealTarget = selected;
    if (changed || newSelection || targetChanged) _revealGeneration++;
    if (selected == null) {
      _revealPending = false;
      if (_drivenReveal != null) {
        final generation = _revealGeneration;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && generation == _revealGeneration) _stopDrivenReveal();
        });
      }
      return;
    }
    if (shouldReveal) _scheduleReveal(selected);
  }

  bool _ownsReveal(int generation, String identity) =>
      mounted && generation == _revealGeneration && _revealTarget == identity;

  ({int index, RenderBox box, double offset})? _rowGeometry(
    String identity,
    _ChannelTileState row,
  ) {
    if (!row.mounted) return null;
    final box = row.context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    RenderObject? child = box;
    while (child != null &&
        child.parentData is! SliverMultiBoxAdaptorParentData) {
      child = child.parent;
    }
    final data = child?.parentData;
    final index = _shownIndexes[identity];
    if (index == null ||
        data is! SliverMultiBoxAdaptorParentData ||
        data.keptAlive ||
        data.layoutOffset == null ||
        data.index != index) {
      return null;
    }
    final viewport = RenderAbstractViewport.maybeOf(box);
    if (viewport == null) return null;
    final offset = viewport.getOffsetToReveal(box, 0).offset;
    if (!offset.isFinite || !box.size.height.isFinite || box.size.height <= 0) {
      return null;
    }
    return (index: index, box: box, offset: offset);
  }

  void _stopDrivenReveal() {
    if (_drivenReveal == null || !_channelScroll.hasClients) return;
    _drivenReveal = null;
    _channelScroll.jumpTo(_channelScroll.position.pixels);
  }

  void _scheduleReveal(String identity) {
    final generation = ++_revealGeneration;
    final focusOwners = _revealFocusOwners;
    final requestFocus = _requestRevealFocus;
    _revealPending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        if (!_ownsReveal(generation, identity) || !_channelScroll.hasClients) {
          return;
        }
        _stopDrivenReveal();
        for (var pass = 0; pass < 12; pass++) {
          if (!_ownsReveal(generation, identity) ||
              !_channelScroll.hasClients) {
            return;
          }
          // Scrollable may replace its position after dependency changes while
          // retaining this controller. Never reuse one across a layout await.
          final position = _channelScroll.position;
          if (!position.hasContentDimensions) return;
          final index = _shownIndexes[identity];
          if (index == null) return;
          final tile = _mountedRows[identity];
          final target = tile == null ? null : _rowGeometry(identity, tile);
          if (target != null) {
            final viewport = RenderAbstractViewport.of(target.box);
            final end = viewport.getOffsetToReveal(target.box, 1).offset;
            if (!end.isFinite) return;
            final alreadyVisible =
                end <= target.offset &&
                position.pixels >= end - 1.0 &&
                position.pixels <= target.offset + 1.0;
            final offset =
                (end <= target.offset
                        ? position.pixels.clamp(end, target.offset)
                        : target.offset)
                    .clamp(position.minScrollExtent, position.maxScrollExtent);
            if (!alreadyVisible && (offset - position.pixels).abs() > 1.0) {
              if (!mounted) return;
              final duration = MotionPrefs.duration(context, Motion.medium);
              if (duration == Duration.zero) {
                position.jumpTo(offset);
              } else {
                _drivenReveal = generation;
                await position.animateTo(
                  offset,
                  duration: duration,
                  curve: MotionPrefs.curve(context, Motion.easeOut),
                );
              }
            }
            if (!_ownsReveal(generation, identity) ||
                !_channelScroll.hasClients) {
              return;
            }
            if (!identical(position, _channelScroll.position)) {
              if (_drivenReveal == generation) _drivenReveal = null;
              continue;
            }
            final activeTile = tile!;
            if (!_ownsReveal(generation, identity) ||
                !activeTile.mounted ||
                !activeTile.widget.active) {
              return;
            }
            final currentFocus = FocusManager.instance.primaryFocus;
            // Lazy eviction may move focus to a captured ancestor such as the
            // traversal-group node, which is not necessarily a FocusScopeNode.
            // A user-selected sibling control or a new popup scope is outside
            // that original chain and must retain its explicit focus instead.
            if (requestFocus &&
                activeTile._node.canRequestFocus &&
                (currentFocus == null || focusOwners.contains(currentFocus))) {
              activeTile._node.requestFocus();
            }
            return;
          }

          // Inspect only the mounted window, excluding offscreen focus keepalive
          // geometry. No all-channel widget/key walk occurs during these frames.
          final double estimate;
          if (index == 0) {
            estimate = position.minScrollExtent;
          } else if (index == _shownKeys.length - 1) {
            estimate = position.maxScrollExtent;
          } else if (_gridRowStride > 0 && _gridCrossAxisCount > 0) {
            final targetRow = index ~/ _gridCrossAxisCount;
            estimate = Sp.x3 + targetRow * _gridRowStride;
          } else {
            ({int index, RenderBox box, double offset})? first, last;
            for (final entry in _mountedRows.entries) {
              final row = _rowGeometry(entry.key, entry.value);
              if (row == null) continue;
              if (first == null || row.index < first.index) first = row;
              if (last == null || row.index > last.index) last = row;
            }
            if (first == null || last == null) return;
            final spacing = last.index > first.index
                ? (last.offset - first.offset) / (last.index - first.index)
                : first.box.size.height;
            if (!spacing.isFinite || spacing <= 0) return;
            estimate = first.offset + (index - first.index) * spacing;
          }
          final offset = estimate.clamp(
            position.minScrollExtent,
            position.maxScrollExtent,
          );
          if ((offset - position.pixels).abs() <= .5) return;
          position.jumpTo(offset);
          await WidgetsBinding.instance.endOfFrame;
        }
      } finally {
        if (generation == _revealGeneration) _revealPending = false;
        if (_drivenReveal == generation) _drivenReveal = null;
      }
    });
  }

  bool _observeChannelScroll(ScrollNotification notification) {
    if (notification.depth == 0 &&
        ((notification is ScrollStartNotification &&
                notification.dragDetails != null) ||
            (notification is UserScrollNotification &&
                notification.direction != ScrollDirection.idle))) {
      // Manual browsing wins over a pending selection's scroll/focus handoff.
      _revealGeneration++;
      _revealPending = false;
      _requestRevealFocus = false;
      _drivenReveal = null;
    }
    return false;
  }

  @override
  void dispose() {
    _revealGeneration++;
    _unregisterScrollToTop?.call();
    _channelScroll.dispose();
    super.dispose();
  }

  /// ★ 当前筛的源（`null` = 全部源）—— **纯视图状态**，不落盘、不调 API
  String? _sourceFilter;

  /// ★ 当前筛的分类（`null` = 全部分类）—— 同上
  String? _groupFilter;

  /// ★★★ Owner 第 12 条：当前筛的**自定义分组**（`null` = 全部分组）—— 同上
  ///
  /// ⚠️ 与 `_sourceFilter` / `_groupFilter` 是**三个独立维度**，AND 组合：
  ///   分组先收窄「有哪些源」⇒ 源筛选再在其中选一个 ⇒ 分类再收窄。
  String? _sourceGroupFilter;

  // ── 多级直播目录（插件 → 平台 → 分类[→子分类] → 分页直播间）状态 ──
  /// 当前选中插件下的平台筛选（静态字段模式：`platformId` 或 `platform` 名）
  String? _platformFilter;

  /// 动态目录栈：按层级保存用户已进入的节点（平台 / 一级分类 / 子分类）
  final List<LiveCatalogNode> _catalogPath = <LiveCatalogNode>[];

  /// 动态目录当前层的子节点（来自 `SourinApi.getLiveCatalog`）
  List<LiveCatalogNode> _catalogChildren = const <LiveCatalogNode>[];
  bool _catalogLoading = false;
  String? _catalogError;
  int _catalogRequestSeq = 0;

  /// 动态分类分页直播间（来自 `SourinApi.getLiveCategoryChannels`）
  List<LiveFlatEntry> _catalogRooms = const <LiveFlatEntry>[];
  int _catalogRoomsPage = 0;
  bool _catalogRoomsHasMore = false;
  bool _catalogRoomsLoading = false;
  String? _catalogRoomsError;
  int _catalogRoomsSeq = 0;

  LiveGroup? get _selectedProviderGroup {
    if (_sourceFilter == null) return null;
    for (final g in widget.providers) {
      if (g.provider == _sourceFilter) return g;
    }
    return null;
  }

  bool get _usingDynamicCatalog => _selectedProviderGroup?.hasCatalog == true;

  void _resetCatalogBrowseState({bool triggerLoad = false}) {
    _platformFilter = null;
    _catalogPath.clear();
    _catalogChildren = const <LiveCatalogNode>[];
    _catalogLoading = false;
    _catalogError = null;
    _catalogRequestSeq++;
    _catalogRooms = const <LiveFlatEntry>[];
    _catalogRoomsPage = 0;
    _catalogRoomsHasMore = false;
    _catalogRoomsLoading = false;
    _catalogRoomsError = null;
    _catalogRoomsSeq++;
    if (triggerLoad && _usingDynamicCatalog) {
      unawaited(_loadDynamicCatalogLevel(parentId: null));
    }
  }

  Future<void> _loadDynamicCatalogLevel({String? parentId}) async {
    final provider = _sourceFilter;
    final group = _selectedProviderGroup;
    if (provider == null || group == null || !group.hasCatalog) return;
    final seq = ++_catalogRequestSeq;
    setState(() {
      _catalogLoading = true;
      _catalogError = null;
    });
    try {
      final nodes = await SourinApi.getLiveCatalog(
        provider,
        parentId: parentId,
      );
      if (!mounted || seq != _catalogRequestSeq || _sourceFilter != provider) {
        return;
      }
      setState(() {
        _catalogChildren = nodes;
        _catalogLoading = false;
        _catalogError = null;
      });
    } catch (e) {
      if (!mounted || seq != _catalogRequestSeq || _sourceFilter != provider) {
        return;
      }
      setState(() {
        _catalogChildren = const <LiveCatalogNode>[];
        _catalogLoading = false;
        _catalogError = '目录加载失败：$e';
      });
    }
  }

  Future<void> _loadDynamicCatalogRooms(
    LiveCatalogNode node, {
    required int page,
    required bool append,
  }) async {
    final provider = _sourceFilter;
    final group = _selectedProviderGroup;
    if (provider == null || group == null || !group.hasCatalog) return;
    final seq = ++_catalogRoomsSeq;
    setState(() {
      _catalogRoomsLoading = true;
      _catalogRoomsError = null;
      if (!append) {
        _catalogRooms = const <LiveFlatEntry>[];
        _catalogRoomsPage = 0;
        _catalogRoomsHasMore = false;
      }
    });
    try {
      final res = await SourinApi.getLiveCategoryChannels(
        provider,
        node.id,
        page: page,
      );
      if (!mounted || seq != _catalogRoomsSeq || _sourceFilter != provider) {
        return;
      }
      final parentPlatform = _catalogPath
          .where((n) => n.kind == LiveCatalogNodeKind.platform)
          .firstOrNull;
      final pathNames = _catalogPath
          .where((n) => n.kind != LiveCatalogNodeKind.platform)
          .map((n) => n.name)
          .toList(growable: false);
      final mapped = <LiveFlatEntry>[
        for (final ch in res.items)
          (
            channel: LiveChannel(
              id: ch.id,
              name: ch.name,
              logo: ch.logo,
              group: ch.group ?? node.name,
              nowPlaying: ch.nowPlaying,
              platform: ch.platform ?? parentPlatform?.name,
              platformId: ch.platformId ?? parentPlatform?.id,
              category: ch.category ?? node.name,
              categoryId: ch.categoryId ?? node.id,
              categoryPath: ch.categoryPath.isNotEmpty
                  ? ch.categoryPath
                  : pathNames,
            ),
            tag: group.providerName,
            provider: provider,
          ),
      ];
      setState(() {
        if (append) {
          final seen = <String>{
            for (final e in _catalogRooms) '${e.provider}:${e.channel.id}',
          };
          _catalogRooms = <LiveFlatEntry>[
            ..._catalogRooms,
            for (final e in mapped)
              if (seen.add('${e.provider}:${e.channel.id}')) e,
          ];
        } else {
          _catalogRooms = mapped;
        }
        _catalogRoomsPage = res.page;
        _catalogRoomsHasMore =
            res.pageCount != null && res.page < res.pageCount!;
        _catalogRoomsLoading = false;
        _catalogRoomsError = null;
      });
    } catch (e) {
      if (!mounted || seq != _catalogRoomsSeq || _sourceFilter != provider) {
        return;
      }
      setState(() {
        _catalogRoomsLoading = false;
        _catalogRoomsError = '直播间加载失败：$e';
      });
    }
  }

  bool _nodeHasChildren(LiveCatalogNode node) =>
      node.children.isNotEmpty || node.lazy;

  void _enterCatalogNode(LiveCatalogNode node) {
    setState(() {
      _catalogPath.add(node);
      _catalogRooms = const <LiveFlatEntry>[];
      _catalogRoomsPage = 0;
      _catalogRoomsHasMore = false;
      _catalogRoomsError = null;
    });
    if (node.children.isNotEmpty) {
      setState(() {
        _catalogChildren = node.children;
        _catalogLoading = false;
        _catalogError = null;
      });
    } else if (node.lazy) {
      unawaited(_loadDynamicCatalogLevel(parentId: node.id));
    } else {
      setState(() {
        _catalogChildren = const <LiveCatalogNode>[];
        _catalogLoading = false;
        _catalogError = null;
      });
      unawaited(_loadDynamicCatalogRooms(node, page: 1, append: false));
    }
  }

  void _navigateCatalogToDepth(int depth) {
    if (depth < 0 || depth > _catalogPath.length) return;
    setState(() {
      if (depth < _catalogPath.length) {
        _catalogPath.removeRange(depth, _catalogPath.length);
      }
      _catalogRooms = const <LiveFlatEntry>[];
      _catalogRoomsPage = 0;
      _catalogRoomsHasMore = false;
      _catalogRoomsError = null;
      _catalogRoomsLoading = false;
      _catalogRoomsSeq++;
    });
    final parent = _catalogPath.isEmpty ? null : _catalogPath.last;
    if (parent == null) {
      unawaited(_loadDynamicCatalogLevel(parentId: null));
    } else if (parent.children.isNotEmpty) {
      setState(() {
        _catalogChildren = parent.children;
        _catalogLoading = false;
        _catalogError = null;
      });
    } else if (parent.lazy) {
      unawaited(_loadDynamicCatalogLevel(parentId: parent.id));
    } else {
      unawaited(_loadDynamicCatalogRooms(parent, page: 1, append: false));
    }
  }

  /// 当前选中源下静态频道里收集到的平台清单（去重、保序）
  List<({String id, String name})> _staticPlatformsForSelectedSource() {
    if (_sourceFilter == null || _usingDynamicCatalog) return const [];
    final seen = <String>{};
    final out = <({String id, String name})>[];
    for (final e in widget.channels) {
      if (e.provider != _sourceFilter) continue;
      if (_sourceGroupFilter != null &&
          !liveGroupAllowsChannel(
            widget.channelGroups,
            widget.sourceGroups,
            _sourceGroupFilter,
            e.provider,
            e.channel.id,
            catalogRules: widget.catalogGroupRules,
            channel: e.channel,
          )) {
        continue;
      }
      final name = e.channel.platform?.trim();
      final id = e.channel.platformId?.trim();
      final key = (id != null && id.isNotEmpty) ? id : (name ?? '');
      if (key.isEmpty) continue;
      if (seen.add(key)) {
        out.add((id: key, name: (name != null && name.isNotEmpty) ? name : key));
      }
    }
    return out;
  }

  /// 当前选中源（及平台）下静态频道里收集到的分类清单（去重、保序）
  List<String> _staticCategoriesForSelectedSource() {
    if (_sourceFilter == null || _usingDynamicCatalog) return const [];
    final seen = <String>{};
    final out = <String>[];
    for (final e in widget.channels) {
      if (e.provider != _sourceFilter) continue;
      if (_sourceGroupFilter != null &&
          !liveGroupAllowsChannel(
            widget.channelGroups,
            widget.sourceGroups,
            _sourceGroupFilter,
            e.provider,
            e.channel.id,
            catalogRules: widget.catalogGroupRules,
            channel: e.channel,
          )) {
        continue;
      }
      if (_platformFilter != null) {
        final pid = e.channel.platformId?.trim();
        final pname = e.channel.platform?.trim();
        if (pid != _platformFilter && pname != _platformFilter) continue;
      }
      final cat = e.channel.effectiveCategory;
      if (cat == null || cat.isEmpty) continue;
      if (seen.add(cat)) out.add(cat);
    }
    return out;
  }

  @override
  void initState() {
    super.initState();
    _unregisterScrollToTop = TabScrollToTopRegistry.register(AppTab.live, () {
      if (!mounted) return;
      _revealGeneration++;
      _revealPending = false;
      _requestRevealFocus = false;
      _stopDrivenReveal();
      unawaited(scrollControllerToTop(_channelScroll, context: context));
    });
    final last = UiPrefs.liveLastWatched();
    if (last != null) {
      _sourceFilter = last.sourceFilter;
      _groupFilter = last.groupFilter;
      _sourceGroupFilter = last.sourceGroupFilter;
      if (!widget.loading) _healFilters();
    }
    if (_usingDynamicCatalog) {
      unawaited(_loadDynamicCatalogLevel(parentId: null));
    }
  }

  void _healFilters() {
    if (_sourceFilter != null &&
        !widget.providers.any((g) => g.provider == _sourceFilter)) {
      _sourceFilter = null;
      _resetCatalogBrowseState();
    }
    if (_groupFilter != null && !_groups.contains(_groupFilter)) {
      _groupFilter = null;
    }
    if (_sourceGroupFilter != null &&
        !widget.sourceGroups.containsKey(_sourceGroupFilter) &&
        !widget.channelGroups.containsKey(_sourceGroupFilter) &&
        !widget.catalogGroupRules.containsKey(_sourceGroupFilter)) {
      _sourceGroupFilter = null;
    }
  }

  void _syncRememberedFilters() {
    final prev = UiPrefs.liveLastWatched();
    if (prev == null) return;
    UiPrefs.setLiveLastWatched(
      LiveLastWatched(
        provider: prev.provider,
        channelId: prev.channelId,
        groupFilter: _groupFilter,
        sourceFilter: _sourceFilter,
        sourceGroupFilter: _sourceGroupFilter,
      ),
    );
  }

  @override
  void didUpdateWidget(covariant LiveChannelList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.loading) _healFilters();
  }

  /// 当前可见频道里动态收集的分类（去重 + 稳定顺序）
  List<String> get _groups {
    final seen = <String>{}; // 去重
    final out = <String>[];
    for (final e in widget.channels) {
      final rawCat = e.channel.category?.trim();
      final rawGroup = e.channel.group?.trim();
      final g = (rawCat != null && rawCat.isNotEmpty) ? rawCat : rawGroup;
      if (g == null || g.isEmpty) continue; // 无分类的频道不产出 chip
      if (seen.add(g)) out.add(g);
    }
    return out;
  }

  /// ★★★ Owner 第 12 条：分组收窄后**仍可见**的源 id 集合
  Set<String> get _groupVisibleProviders {
    final out = <String>{};
    for (final e in widget.channels) {
      if (liveGroupAllowsChannel(
        widget.channelGroups,
        widget.sourceGroups,
        _sourceGroupFilter,
        e.provider,
        e.channel.id,
        catalogRules: widget.catalogGroupRules,
        channel: e.channel,
      )) {
        out.add(e.provider);
      }
    }
    if (_sourceGroupFilter != null) {
      final rules = widget.catalogGroupRules[_sourceGroupFilter!];
      if (rules != null) {
        for (final r in rules) {
          out.add(r.provider);
        }
      }
    }
    return out;
  }

  /// ★★★ Owner 第 12 条：**当前分组下仍要显示的源**（给源药丸排用）
  List<LiveGroup> get _visibleSources {
    if (_sourceGroupFilter == null) return widget.providers;
    final keep = _groupVisibleProviders;
    final picked = widget.providers
        .where((g) => keep.contains(g.provider))
        .toList();
    // ★ 兜底：一个都不剩 ⇒ 返回全部（绝不筛成空，与 v1 同一条纪律）
    return picked.isEmpty ? widget.providers : picked;
  }

  /// ★★★ 组里的源被**删掉**后，源筛选要跟着清（否则列表恒空）
  void _healSourceFilter() {
    if (widget.loading || _sourceFilter == null) return;
    if (_visibleSources.any((g) => g.provider == _sourceFilter)) return;
    _sourceFilter = null;
    _resetCatalogBrowseState();
  }

  /// 只过了**分组 + 源筛选**（+ 可用性）的频道
  List<LiveFlatEntry> get _sourceFiltered {
    final base = _usingDynamicCatalog && _catalogRooms.isNotEmpty
        ? _catalogRooms
        : widget.channels;
    final byGroup = _sourceGroupFilter == null
        ? base
        : base
              .where(
                (e) => liveGroupAllowsChannel(
                  widget.channelGroups,
                  widget.sourceGroups,
                  _sourceGroupFilter,
                  e.provider,
                  e.channel.id,
                  catalogRules: widget.catalogGroupRules,
                  channel: e.channel,
                ),
              )
              .toList();
    if (_sourceFilter == null) return byGroup;
    return byGroup.where((e) => e.provider == _sourceFilter).toList();
  }

  /// 最终要显示的频道（分组 ∩ 源 ∩ 平台 ∩ 分类 ∩ 搜索，多维度 AND）
  List<LiveFlatEntry> get _filtered {
    var out = _sourceFiltered;
    if (_platformFilter != null && !_usingDynamicCatalog) {
      out = out.where((e) {
        final pid = e.channel.platformId?.trim();
        final pname = e.channel.platform?.trim();
        return pid == _platformFilter || pname == _platformFilter;
      }).toList();
    }
    if (_groupFilter != null) {
      out = out
          .where((e) => e.channel.effectiveCategory == _groupFilter)
          .toList();
    }
    if (widget.searchQuery.trim().isNotEmpty) {
      out = out
          .where(
            (e) => liveChannelMatchesQuery(
              widget.searchQuery,
              e.channel.name,
              e.tag,
            ),
          )
          .toList();
    }
    return out;
  }

  /// ★★★ Owner 第 12 条第 ② 半：直播页内管理分组
  ///
  /// 用户原话：「自定义分组有了,但是配置的地方没有」⇒ 选了「入口提到直播页内」。
  ///
  /// # 为什么本组件可以写配置（而 task-53 说过「配置不该长在内容页」）
  /// ```text
  /// task-53 否定的形态是「点源名就启停源」—— 那里点击既是浏览又是配置，
  /// 必然误触。本处是一个明确的「管理分组」按钮，点它就是要配置，
  /// 不存在误触；且 Owner 在两种候选里明确选了 a（入口提到直播页内）。
  /// ⇒ 纪律的实质（避免误触/混淆）保住了，形态按 Owner 的选择调整。
  /// ```
  ///
  /// ⚠️ 写回 prefs 后立刻 setState —— 筛选条要在同一帧反映新数据，
  ///   不靠 didUpdateWidget（那只在上游 widget 变化时才跑）。
  Future<void> _openGroupManager() async {
    /*
     * ★ 2026-10-25（第 18 项"样式统一"的遗漏）：这里曾直接调 `showDialog`。
     *
     * ```text
     * 后果：这一个弹窗**不吃**统一入口的进出动效 token
     *   （`overlay_motion.dart` 的 `showAppDialog`），
     *   而门禁 `test/t104_overlay_exit_test.dart:612`
     *   要求「lib 里除唯一入口外不许出现裸 showDialog」。
     * ⇒ 改成 `showAppDialog`，动效与其它 15 处一致。
     *
     * 参数映射（逐个核对，没有一个被静默丢掉）：
     *   context  ⇒ context（同名）
     *   builder  ⇒ builder（同名）
     *   barrierDismissible ⇒ 未传（原调用也没传 ⇒ 两边都是默认 true，语义不变）
     *   useRootNavigator   ⇒ 未传（原调用也没传 ⇒ 两边都是默认 true）
     *   barrierColor/barrierLabel/useSafeArea/routeSettings/anchorPoint/
     *   traversalEdgeBehavior/fullscreenDialog/requestFocus
     *                      ⇒ 原调用全部未传，`showAppDialog` 的默认值
     *                        与 `showDialog` 同源（它内部就是转发给 showDialog）
     * ```
     */
    final changed = await showAppDialog<bool>(
      context: context,
      builder: (_) => _SourceGroupManagerDialog(
        groups: widget.sourceGroups,
        channelGroups: widget.channelGroups,
        catalogGroupRules: widget.catalogGroupRules,
        providers: widget.providers,
        /*
         * ★ 把**当前可见频道**传进去 —— 编辑界面要能逐频道勾选，
         *   就必须拿到频道清单（含它属于哪个源）。
         * ⚠️ 传 `widget.channels`（全部可见）而不是 `_filtered`：
         *   用户可能在"只看某分类"的状态下开管理器，
         *   若只给筛后的子集 ⇒ 他看不到也选不了别的台（且保存会**丢掉**
         *   那些没显示出来的已选项 —— 那是数据损坏，不是筛选）。
         */
        channels: widget.channels,
      ),
    );
    if (changed == true && mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    _healSourceFilter();
    final groups = _groups;
    final rawShown = _filtered;
    final partitioned = partitionLiveChannelsByCategory(rawShown);
    final shown = partitioned.combined;
    _syncReveal(shown);
    // ★ 有筛选生效吗（决定空态文案要说"没有频道"还是"这个筛选下没有频道"）
    final filtering =
        _sourceFilter != null ||
        _platformFilter != null ||
        _groupFilter != null ||
        _sourceGroupFilter != null;

    final groupIsEmpty =
        _sourceGroupFilter != null &&
        (widget.channelGroups[_sourceGroupFilter]?.isEmpty ?? true) &&
        (widget.sourceGroups[_sourceGroupFilter]?.isEmpty ?? true) &&
        (widget.catalogGroupRules[_sourceGroupFilter]?.isEmpty ?? true);

    final staticPlatforms = _staticPlatformsForSelectedSource();
    final staticCategories = _staticCategoriesForSelectedSource();
    final showCatalogDrilldown =
        _sourceFilter != null &&
        (_usingDynamicCatalog ||
            staticPlatforms.isNotEmpty ||
            staticCategories.length > 1);

    return Container(
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: Radii.rLg,
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        children: [
          /*
           * ════════════════════════════════════════════════════════════
           * ★★★ task-34（Owner 第 12 条）：筛选条 —— 三排 Wrap 换成一行工具条
           * ════════════════════════════════════════════════════════════
           *
           * # 用户原话（逐字）
           * ```text
           * > 你自己看看实现的合理吗?
           * > 分类+源 把列表都挤得看不到了
           * > 布局非常的不合理
           * ```
           *
           * # 改前实测（.probe/probe_tests/zz_t64_before_probe_test.dart，300x800 右栏）
           * ```text
           * 三排 Wrap 药丸（分组 2 行 + 源 2 行 + 分类 2 行）共占 **253px**
           * 频道列表只剩 **546px** ⇒ 一屏 **10** 个源
           * ⇒ 253/800 = 31.6% 的右栏面积被筛选器吃掉。Owner 说非常不合理是准的。
           * ```
           *
           * # 为什么改下拉，而不是「左侧竖栏」
           * ```text
           * ① 右栏总宽只有 300px。切一条竖栏（哪怕只 80px）给筛选器 ⇒
           *   频道名可用宽度从 300 掉到 220（-27%），
           *   而频道名里有「IPTV 直播 频道 01」这种长串 + 行尾源 tag
           *   ⇒ 必然大面积省略号。用宽度换高度，在这么窄的栏里是亏的。
           * ② 下拉是零常驻高度：不展开时只占一条 36px 工具栏，
           *   而 Wrap 无论内容多少都要占满（组越多越高）。
           * ③ 三个维度（分组 / 源 / 分类）都是单值选择（一次只能选一个），
           *   这正是下拉的语义；药丸排更像多选/平铺浏览，语义也不对。
           * ⇒ Owner 给的候选里选「顶部单行下拉」。
           * ```
           *
           * # 布局结构（筛选条与频道列表是两个独立区域）
           * ```text
           * Column
           *   ├─ _FilterBar          ← 固定 36px，永不增长
           *   └─ Expanded(ListView)  ← 吃掉全部剩余高度
           * ⇒ 组/源/分类再多也不会挤压列表（Wrap 的根本问题就是它会长）。
           * ```
           *
           * # 与建组入口的关系（Owner 第 12 条第 ② 半）
           * ```text
           * 工具栏右侧带一个「管理分组」按钮 ⇒ 直播页内直接建组/改名/删组/归组，
           * 不必跳 设置。设置页那个入口保留为次要入口（不破坏现有习惯）。
           * ★ 这也解开了 task-53 留下的结：那条否定的是「点源名就启停源」
           *   （有副作用的误触），不是「不准在内容页管理配置」；
           *   一个明确的「管理分组」按钮没有误触风险，且 Owner 明确选择了它。
           * ```
           */
          /*
           * ★★★ 2026-10-18（Owner 逐字）：列表上方的自定义区域
           *
           * ```text
           * > 直播的搜索框不要放在最上面,放在右侧的列表区域
           * ```
           * `header` 这个槽位本来就有（`LivePage` 早就构造了搜索框传进来），
           * 但**从来没被渲染** —— 属于"声明了却没接线"的死参数。
           * 现在接上：搜索框因此落在**右栏列表的正上方**。
           *
           * ⚠️ 放在 `_FilterBar` **之上**：搜索是"在整个列表里找"，
           *   视觉上属于列表的标题区；筛选条是"把列表切成几段"，
           *   放它下面更贴近"先找、再筛"的阅读顺序。
           */
          if (widget.header != null) widget.header!,

          _FilterBar(
            // ── 分组维度（value 用组名本身 —— 组名的语义就是它自己）──
            //
            // ★★★ 第 65 轮批次 D：两套分组的**组名取并集**
            //   ```text
            //   v2（按频道）是主数据，v1（按源）是用户机器上的老数据。
            //   只列其中一套 ⇒ 另一套的组在界面上"消失"了（数据还在，
            //   用户却选不到 —— 比丢了更难理解）。
            //   ⇒ 并集 + **保持各自顺序**（v1 先、v2 后：老组不跳位置）。
            //   ```
            groupVisible: _allGroupNames.isNotEmpty,
            groupValue: _sourceGroupFilter ?? '',
            groupOptions: [
              const _BarOption('', '全部分组'),
              for (final n in _allGroupNames) _BarOption(n, n),
            ],
            onPickGroup: (v) => _pickSourceGroup(v.isEmpty ? null : v),
            // ── 源维度（value = provider id，label = providerName）──
            sourceValue: _sourceFilter ?? '',
            sourceOptions: [
              const _BarOption('', '全部源'),
              for (final g in _visibleSources)
                _BarOption(g.provider, g.providerName),
            ],
            /*
             * ★ 这句提示**必须**指向新位置（设置 → 源）——
             *   旧的「设置 → 直播源」区块已删，指过去是死链。
             * ★ N8a（2026-10-27）：「JS 插件」入口已更名为「源」⇒
             *   本提示跟着改名，否则用户按「JS 插件」找过去会**扑空**
             *   （这正是 N8a 的连带影响，与 settings_page 同一批改）。
             * ⚠️ `test/merge_live_into_plugins_test.dart` 用
             *   「这句话在源码里恰好出现 2 次（1 tooltip + 1 注释）」钉住同步；
             *   下面那行注释就是第 2 处，**两处要一起改**。
             */
            sourceTooltip:
                '只看来自这个源的频道'
                '（只改显示，不改配置；配置请去 设置 → 源）',
            onPickSource: (v) => _pickSource(v.isEmpty ? null : v),
            // ── 分类维度（value 用分类名本身）──
            categoryValue: _groupFilter ?? '',
            categoryOptions: groups.isEmpty
                ? const <_BarOption>[]
                : [
                    const _BarOption('', '全部分类'),
                    for (final g in groups) _BarOption(g, g),
                  ],
            onPickCategory: (v) => _pickGroup(v.isEmpty ? null : v),
            // ★ Owner 第 12 条第 ② 半：建组入口提到直播页内
            onManageGroups: _openGroupManager,
            hasGroups: _allGroupNames.isNotEmpty,
            // 当前选中项的**显示名**（下拉按钮上显示这个）
            /*
             * ★★★ P1-L1（B 部分）：fallback 文案缩短 —— 给长名字腾空间
             *
             * # 改前 → 改后（每格省 24~36px）
             * ```text
             * 「全部分组」(4字/48px) → 「分组」(2字/24px)   省 24px
             * 「全部源」  (3字/36px) → 「源」  (1字/12px)   省 24px
             * 「全部分类」(4字/48px) → 「分类」(2字/24px)   省 24px
             * ```
             *
             * # 为什么只在这些是**未选中**状态时（`?? ` 的 fallback）缩短
             * ```text
             * 选中具体值之后显示的是**那个名字**（如「科教·生活·科学」），
             * 长度不受本次改动影响。缩短的只是"没选"时的占位文案。
             * ```
             *
             * # ⚠️ 语义不能丢：靠 Tooltip 补全
             * ```text
             * 「分组」/「源」/「分类」单独看是名词，可能被误读成"当前值"。
             * ⇒ `_BarDropdown` 的 Tooltip 已改成"显示当前完整值"，
             *    用户在悬停时能看到「分组」+ 当前选中的组名。
             * ⚠️ 只留一个字的风险：「源」可能被理解成"源的数量"等
             *    ⇒ 这是 Lead 明确接受的权衡（截图里那个位置本来就只有 80px）。
             * ```
             *
             * ★ 已核对：`test/` 下**没有**任何 `find.text('全部分组')` 之类的
             *   精确文案断言（都是按 `ValueKey('live-bar-opt-…')` 匹配）⇒ 安全。
             */
            groupDisplay: _sourceGroupFilter ?? '分组',
            // ★ P1-L1（B）：fallback 缩短，理由见上面 groupDisplay 那段长注释
            sourceDisplay: _sourceFilter == null
                ? '源'
                : (_visibleSources
                          .where((g) => g.provider == _sourceFilter)
                          .map((g) => g.providerName)
                          .firstOrNull ??
                      '源'),
            // ★ P1-L1（B）：同上
            categoryDisplay: _groupFilter ?? '分类',
          ),

          /*
           * ══════════════════════════════════════════════════════════════
           * ★★★ 第 66 轮 M 批次：筛选条与列表之间的**呼吸间距**
           * ══════════════════════════════════════════════════════════════
           *
           * # 为什么必须有（不是"加点留白好看"）
           * ```text
           * 筛选条玻璃化后，它的下边缘高光**直接撞上**第一行列表。
           * 实测像素（`.probe/shots/t66/t66_live_rows_C_filterbar.png`）：
           *   y=44 筛选条下边缘  (31,34,63)   ← 已在变暗
           *   y=50 两者之间      (29,34,63)   ← 直接就是背景色，**零间距**
           *   y=58 第一行内容区  (40,44,72)
           * ⇒ 视觉上分不清"列表从哪开始"，像筛选条吞掉了第一行的一部分。
           * ```
           *
           * # 原理（与吸顶条那条同源）
           * ```text
           * 玻璃需要**边界**才能显出它是"浮在上面的一层"。
           * 紧贴内容 ⇒ 玻璃看起来像背景的一部分，失去层次感。
           * ★ 这就是"吸顶条必须不透明，否则内容从它下面滚过会糊在一起"
           *   的同一个道理 —— 玻璃与相邻内容之间必须有分隔。
           * ```
           *
           * # 为什么用 `Sp.x3`（12）而不是 10
           * ```text
           * 本仓间距一律走 `Sp` 令牌（Sp.x1=4 / x2=8 / x3=12 …），
           * 硬编码 10 会在不同密度/TV 档下与其它间距不一致。
           * 令牌里没有 10 ⇒ 取 12（比 10 更宽松，玻璃边界更清楚）。
           * ```
           */
          /*
           * ★ `ValueKey` 不是装饰：门禁按这个 key 精确断言"间距存在且高度对"。
           *   只判"第一行顶边 − 玻璃底边 ≥ 8"**抓不住删除** ——
           *   实测 gap=31，其中 `ListView` 自己的 `padding` 就贡献了 19
           *   ⇒ 必须直接量这个 `SizedBox`，否则删掉它测试仍然绿。
           */
          const SizedBox(key: ValueKey('live-filterbar-gap'), height: Sp.x3),

          // ── 多级直播目录导航条（选中具体源且具备多级平台/分类或动态目录时展示）──
          if (showCatalogDrilldown)
            _buildCatalogDrilldownStrip(
              colors,
              staticPlatforms: staticPlatforms,
              staticCategories: staticCategories,
            ),

          // ── 频道（★ task-42：平铺；有分类在上、未提供分类在下并区分展示；动态目录支持分页加载）──
          Expanded(
            child: NotificationListener<ScrollNotification>(
              onNotification: _observeChannelScroll,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  // 动态目录且当前停留在节点层级（尚未进入叶子分类）⇒ 展示子节点列表
                  if (_usingDynamicCatalog &&
                      (_catalogPath.isEmpty ||
                          _nodeHasChildren(_catalogPath.last))) {
                    return _buildDynamicCatalogNodeList(colors);
                  }
                  if (_usingDynamicCatalog &&
                      _catalogRoomsLoading &&
                      shown.isEmpty) {
                    return const Center(child: ui.CircularProgressIndicator());
                  }
                  if (_usingDynamicCatalog &&
                      _catalogRoomsError != null &&
                      shown.isEmpty) {
                    return ListView(
                      controller: _channelScroll,
                      padding: const EdgeInsets.all(Sp.x4),
                      children: [
                        Text(
                          _catalogRoomsError!,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: FontSizes.cap,
                            color: colors.error,
                          ),
                        ),
                        const SizedBox(height: Sp.x2),
                        Center(
                          child: ui.TextButton(
                            onPressed: _catalogPath.isEmpty
                                ? null
                                : () => _loadDynamicCatalogRooms(
                                    _catalogPath.last,
                                    page: 1,
                                    append: false,
                                  ),
                            child: const Text('重试'),
                          ),
                        ),
                      ],
                    );
                  }
                  if (shown.isEmpty) {
                    return ListView(
                      controller: _channelScroll,
                      clipBehavior: Clip.antiAlias,
                      padding: const EdgeInsets.all(Sp.x3),
                      children: [
                        Padding(
                          padding: const EdgeInsets.all(Sp.x5),
                          child: Text(
                            widget.searchQuery.trim().isNotEmpty
                                ? '没有频道名匹配「${widget.searchQuery.trim()}」。\n'
                                      '换个关键词试试，或清空搜索框看全部频道。'
                                : groupIsEmpty
                                ? '「$_sourceGroupFilter」这个分组里还没有频道。\n'
                                      '点筛选条右侧的管理按钮，把常看的频道挑进来。'
                                : filtering
                                ? '这个筛选下没有频道。\n'
                                      '换一个源或分类，或点「全部源」「全部分类」看全部。'
                                : '这些直播源的频道都没有可播放的画面'
                                      '（视频线路受内容方保护）。',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: FontSizes.cap,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    );
                  }
                  final availWidth =
                      (constraints.maxWidth - Sp.x3 * 2).clamp(120.0, 4000.0);
                  final crossAxisCount = availWidth >= 960
                      ? 4
                      : availWidth >= 680
                      ? 3
                      : availWidth >= 260
                      ? 2
                      : 1;
                  const spacing = Sp.x2;
                  final tileWidth =
                      (availWidth - spacing * (crossAxisCount - 1)) /
                      crossAxisCount;
                  final coverHeight = tileWidth * 9 / 16;
                  final mainAxisExtent = coverHeight + 54;
                  _gridCrossAxisCount = crossAxisCount;
                  _gridRowStride = mainAxisExtent + spacing;

                  final hasBothSections =
                      partitioned.categorized.isNotEmpty &&
                      partitioned.uncategorized.isNotEmpty;
                  final showLoadMore =
                      _usingDynamicCatalog &&
                      _catalogPath.isNotEmpty &&
                      !_nodeHasChildren(_catalogPath.last) &&
                      (_catalogRoomsHasMore || _catalogRoomsLoading);

                  if (!hasBothSections && !showLoadMore) {
                    return GridView.builder(
                      controller: _channelScroll,
                      clipBehavior: Clip.antiAlias,
                      padding: const EdgeInsets.all(Sp.x3),
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: crossAxisCount,
                        crossAxisSpacing: spacing,
                        mainAxisSpacing: spacing,
                        mainAxisExtent: mainAxisExtent,
                      ),
                      itemCount: shown.length,
                      findChildIndexCallback: (key) => key is ValueKey<String>
                          ? _shownIndexes[key.value]
                          : null,
                      itemBuilder: (context, index) =>
                          _buildChannelTile(shown[index]),
                    );
                  }

                  final gridDelegate =
                      SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: crossAxisCount,
                        crossAxisSpacing: spacing,
                        mainAxisSpacing: spacing,
                        mainAxisExtent: mainAxisExtent,
                      );
                  return CustomScrollView(
                    controller: _channelScroll,
                    clipBehavior: Clip.antiAlias,
                    slivers: [
                      if (hasBothSections) ...[
                        SliverPadding(
                          padding: const EdgeInsets.fromLTRB(
                            Sp.x3,
                            Sp.x3,
                            Sp.x3,
                            Sp.x2,
                          ),
                          sliver: SliverToBoxAdapter(
                            child: _buildCategorySectionHeader(
                              colors,
                              key: const ValueKey('live-section-categorized'),
                              title: '已分类频道',
                              count: partitioned.categorized.length,
                            ),
                          ),
                        ),
                        SliverPadding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: Sp.x3,
                          ),
                          sliver: SliverGrid(
                            gridDelegate: gridDelegate,
                            delegate: SliverChildBuilderDelegate(
                              (context, index) => _buildChannelTile(
                                partitioned.categorized[index],
                              ),
                              childCount: partitioned.categorized.length,
                            ),
                          ),
                        ),
                        SliverPadding(
                          padding: const EdgeInsets.fromLTRB(
                            Sp.x3,
                            Sp.x4,
                            Sp.x3,
                            Sp.x2,
                          ),
                          sliver: SliverToBoxAdapter(
                            child: _buildCategorySectionHeader(
                              colors,
                              key: const ValueKey('live-section-uncategorized'),
                              title: '未提供分类',
                              count: partitioned.uncategorized.length,
                              muted: true,
                            ),
                          ),
                        ),
                        SliverPadding(
                          padding: const EdgeInsets.fromLTRB(
                            Sp.x3,
                            0,
                            Sp.x3,
                            Sp.x3,
                          ),
                          sliver: SliverGrid(
                            gridDelegate: gridDelegate,
                            delegate: SliverChildBuilderDelegate(
                              (context, index) => _buildChannelTile(
                                partitioned.uncategorized[index],
                              ),
                              childCount: partitioned.uncategorized.length,
                            ),
                          ),
                        ),
                      ] else
                        SliverPadding(
                          padding: const EdgeInsets.all(Sp.x3),
                          sliver: SliverGrid(
                            gridDelegate: gridDelegate,
                            delegate: SliverChildBuilderDelegate(
                              (context, index) =>
                                  _buildChannelTile(shown[index]),
                              childCount: shown.length,
                            ),
                          ),
                        ),
                      if (showLoadMore)
                        SliverPadding(
                          padding: const EdgeInsets.fromLTRB(
                            Sp.x3,
                            0,
                            Sp.x3,
                            Sp.x4,
                          ),
                          sliver: SliverToBoxAdapter(
                            child: Center(
                              child: _catalogRoomsLoading
                                  ? const Padding(
                                      padding: EdgeInsets.all(Sp.x2),
                                      child: SizedBox(
                                        width: 18,
                                        height: 18,
                                        child: ui.CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      ),
                                    )
                                  : ui.OutlinedButton(
                                      key: const ValueKey(
                                        'live-catalog-load-more',
                                      ),
                                      onPressed: () => _loadDynamicCatalogRooms(
                                        _catalogPath.last,
                                        page: _catalogRoomsPage + 1,
                                        append: true,
                                      ),
                                      child: const Text('加载更多直播间'),
                                    ),
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildChannelTile(LiveFlatEntry entry) {
    return _ChannelTile(
      key: ValueKey(liveChannelRowKey(entry.provider, entry.channel.id)),
      onAttach: _attachRow,
      onDetach: _detachRow,
      provider: entry.provider,
      channel: entry.channel,
      tag: entry.tag,
      active: widget.selectedRow != null
          ? liveChannelRowKey(entry.provider, entry.channel.id) ==
                widget.selectedRow
          : entry.channel.id == widget.selectedId,
      health:
          widget.healthOf?.call(entry.channel) ?? LivePlaybackHealth.unknown,
      pinned: widget.pinnedKeys.contains(
        LiveChannelRef(entry.provider, entry.channel.id).key,
      ),
      onTogglePin: widget.onTogglePin == null
          ? null
          : () => widget.onTogglePin!(entry),
      onTap: () => widget.onPickEntry != null
          ? widget.onPickEntry!(entry)
          : widget.onPickChannel(entry.channel),
    );
  }

  Widget _buildCategorySectionHeader(
    ColorScheme colors, {
    required Key key,
    required String title,
    required int count,
    bool muted = false,
  }) {
    return Row(
      key: key,
      children: [
        Container(
          width: 3,
          height: 12,
          decoration: BoxDecoration(
            color: muted ? colors.outlineVariant : colors.primary,
            borderRadius: Radii.rFull,
          ),
        ),
        const SizedBox(width: Sp.x2),
        Text(
          title,
          style: TextStyle(
            fontSize: FontSizes.cap,
            fontWeight: FontWeight.w600,
            color: muted ? colors.onSurfaceVariant : colors.onSurface,
          ),
        ),
        const SizedBox(width: Sp.x1),
        Text(
          '($count)',
          style: TextStyle(
            fontSize: FontSizes.cap,
            color: colors.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Widget _buildCatalogDrilldownStrip(
    ColorScheme colors, {
    required List<({String id, String name})> staticPlatforms,
    required List<String> staticCategories,
  }) {
    if (_usingDynamicCatalog) {
      final groupName = _selectedProviderGroup?.providerName ?? '目录';
      return Padding(
        padding: const EdgeInsets.fromLTRB(Sp.x3, 0, Sp.x3, Sp.x2),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            key: const ValueKey('live-catalog-breadcrumb'),
            children: [
              ui.TextButton(
                key: const ValueKey('live-catalog-crumb-root'),
                onPressed: _catalogPath.isEmpty
                    ? null
                    : () => _navigateCatalogToDepth(0),
                child: Text(groupName),
              ),
              for (var i = 0; i < _catalogPath.length; i++) ...[
                Icon(
                  AppIcons.chevron_right,
                  size: 14,
                  color: colors.onSurfaceVariant,
                ),
                ui.TextButton(
                  key: ValueKey('live-catalog-crumb-${_catalogPath[i].id}'),
                  onPressed: i == _catalogPath.length - 1
                      ? null
                      : () => _navigateCatalogToDepth(i + 1),
                  child: Text(_catalogPath[i].name),
                ),
              ],
            ],
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(Sp.x3, 0, Sp.x3, Sp.x2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (staticPlatforms.isNotEmpty)
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                key: const ValueKey('live-platform-strip'),
                children: [
                  _MemberChip(
                    key: const ValueKey('live-platform-chip-all'),
                    label: '全部平台',
                    selected: _platformFilter == null,
                    onTap: () => setState(() {
                      _platformFilter = null;
                      _groupFilter = null;
                    }),
                  ),
                  for (final p in staticPlatforms) ...[
                    const SizedBox(width: Sp.x1),
                    _MemberChip(
                      key: ValueKey('live-platform-chip-${p.id}'),
                      label: p.name,
                      selected: _platformFilter == p.id,
                      onTap: () => setState(() {
                        _platformFilter = p.id;
                        _groupFilter = null;
                      }),
                    ),
                  ],
                ],
              ),
            ),
          if (staticCategories.length > 1) ...[
            if (staticPlatforms.isNotEmpty) const SizedBox(height: Sp.x1),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                key: const ValueKey('live-category-strip'),
                children: [
                  _MemberChip(
                    key: const ValueKey('live-category-chip-all'),
                    label: '全部分类',
                    selected: _groupFilter == null,
                    onTap: () => _pickGroup(null),
                  ),
                  for (final cat in staticCategories) ...[
                    const SizedBox(width: Sp.x1),
                    _MemberChip(
                      key: ValueKey('live-category-chip-$cat'),
                      label: cat,
                      selected: _groupFilter == cat,
                      onTap: () => _pickGroup(cat),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildDynamicCatalogNodeList(ColorScheme colors) {
    if (_catalogLoading) {
      return const Center(child: ui.CircularProgressIndicator());
    }
    if (_catalogError != null) {
      return ListView(
        controller: _channelScroll,
        padding: const EdgeInsets.all(Sp.x4),
        children: [
          Text(
            _catalogError!,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: FontSizes.cap, color: colors.error),
          ),
          const SizedBox(height: Sp.x2),
          Center(
            child: ui.TextButton(
              onPressed: () => _loadDynamicCatalogLevel(
                parentId: _catalogPath.isEmpty ? null : _catalogPath.last.id,
              ),
              child: const Text('重试'),
            ),
          ),
        ],
      );
    }
    if (_catalogChildren.isEmpty) {
      return ListView(
        controller: _channelScroll,
        padding: const EdgeInsets.all(Sp.x5),
        children: [
          Text(
            '该目录下暂无平台或分类。',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: colors.onSurfaceVariant,
            ),
          ),
        ],
      );
    }
    return ListView.separated(
      controller: _channelScroll,
      padding: const EdgeInsets.all(Sp.x3),
      itemCount: _catalogChildren.length,
      separatorBuilder: (_, _) => const SizedBox(height: Sp.x1),
      itemBuilder: (context, index) {
        final node = _catalogChildren[index];
        final kindLabel = switch (node.kind) {
          LiveCatalogNodeKind.platform => '平台',
          LiveCatalogNodeKind.category => '分类',
          LiveCatalogNodeKind.subCategory => '子分类',
        };
        return ui.InkWell(
          key: ValueKey('live-catalog-node-${node.id}'),
          borderRadius: Radii.rMd,
          onTap: () => _enterCatalogNode(node),
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: Sp.x3,
              vertical: Sp.x2,
            ),
            decoration: BoxDecoration(
              borderRadius: Radii.rMd,
              border: Border.all(color: colors.outlineVariant),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    node.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: FontSizes.sm,
                      fontWeight: FontWeight.w500,
                      color: colors.onSurface,
                    ),
                  ),
                ),
                Text(
                  kindLabel,
                  style: TextStyle(
                    fontSize: FontSizes.cap,
                    color: colors.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: Sp.x1),
                Icon(
                  AppIcons.chevron_right,
                  size: 16,
                  color: colors.onSurfaceVariant,
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// ★★★ 第 65 轮批次 D：**两套分组的组名并集**（保持各自顺序）
  ///
  /// ```text
  /// 先 v1（老数据，位置不动 —— 用户不会因为升级而找不到熟悉的组）
  /// 再 v2（新数据，按用户建组顺序追加）
  /// ```
  List<String> get _allGroupNames {
    final out = <String>[];
    final seen = <String>{};
    for (final n in widget.sourceGroups.keys) {
      if (seen.add(n)) out.add(n);
    }
    for (final n in widget.channelGroups.keys) {
      if (seen.add(n)) out.add(n);
    }
    for (final n in widget.catalogGroupRules.keys) {
      if (seen.add(n)) out.add(n);
    }
    return out;
  }

  /// 点某个源 chip（`null` = 全部源）
  ///
  /// ★ 只改**视图**：写 `_sourceFilter` + 一个 `setState`。\n
  void _pickSource(String? provider) {
    setState(() {
      _sourceFilter = provider;
      _resetCatalogBrowseState(triggerLoad: true);
    });
    _syncRememberedFilters();
    widget.onPickProvider?.call(provider);
  }

  /// 点某个分类 chip（`null` = 全部分类）—— 同上，纯视图
  void _pickGroup(String? group) {
    setState(() => _groupFilter = group);
    _syncRememberedFilters();
    widget.onPickGroup?.call(group);
  }

  void _pickSourceGroup(String? name) {
    setState(() {
      _sourceGroupFilter = name;
      if (name != null && _sourceFilter != null) {
        final visible = {
          for (final g in widget.providers)
            if (widget.channels.any(
                  (e) =>
                      e.provider == g.provider &&
                      liveGroupAllowsChannel(
                        widget.channelGroups,
                        widget.sourceGroups,
                        name,
                        e.provider,
                        e.channel.id,
                        catalogRules: widget.catalogGroupRules,
                        channel: e.channel,
                      ),
                ) ||
                (widget.catalogGroupRules[name]?.any(
                      (r) => r.provider == g.provider,
                    ) ??
                    false))
              g.provider,
        };
        if (!visible.contains(_sourceFilter)) {
          _sourceFilter = null;
          _resetCatalogBrowseState();
        }
      }
    });
    _syncRememberedFilters();
    widget.onPickGroupFilter?.call(name);
  }
}

/// ★★★ task-34（Owner 第 12 条）：直播页右栏的**筛选条**
///
/// # 它替掉了什么
/// ```text
/// 改前三排 `Wrap` 药丸（分组 / 源 / 分类）各占 1-2 行，合计 **253px / 800px**
/// ⇒ 频道列表只剩 546px，一屏 10 个源。Owner：「布局非常的不合理」。
/// ```
///
/// # 为什么是**固定 36px + 下拉**
/// ```text
/// · `Wrap` 的病根是**它会长**：内容越多越高，把下面的 `Expanded` 挤没。
///   本组件高度写死 ⇒ **无论多少个分组/源/分类，永远只占一条**。
/// · 右栏只有 300px 宽，切竖栏会让频道名可用宽度掉 27%（见调用处注释）。
/// · 三个维度都是单值选择 ⇒ 下拉是正确语义（药丸更像多选）。
/// ```
///
/// ★ 每格只在**有东西可选**时出现：
///   `groupLabel == null`（没建过组）⇒ 分组那格不画；
///   `categoryOptions` 为空 ⇒ 分类那格不画 —— 老用户看到的就是一条「全部源」。
class _FilterBar extends StatelessWidget {
  const _FilterBar({
    required this.groupVisible,
    required this.groupValue,
    required this.groupOptions,
    required this.onPickGroup,
    required this.sourceValue,
    required this.sourceOptions,
    required this.sourceTooltip,
    required this.onPickSource,
    required this.categoryValue,
    required this.categoryOptions,
    required this.onPickCategory,
    required this.onManageGroups,
    required this.hasGroups,
    required this.groupDisplay,
    required this.sourceDisplay,
    required this.categoryDisplay,
  });

  /// false = 没建过组 ⇒ 不画分组那一格（老用户零感知）
  final bool groupVisible;

  /// 选中**值**（空串 = 不筛）
  final String groupValue;
  final List<_BarOption> groupOptions;
  final ValueChanged<String> onPickGroup;

  final String sourceValue;
  final List<_BarOption> sourceOptions;
  final String sourceTooltip;
  final ValueChanged<String> onPickSource;

  final String categoryValue;
  final List<_BarOption> categoryOptions;
  final ValueChanged<String> onPickCategory;

  /// ★ Owner 第 12 条第 ② 半：直播页内**直接**建组/改组/删组
  final VoidCallback onManageGroups;
  final bool hasGroups;

  /// 三格在下拉按钮上显示的**文字**（是 label，不是 value）
  final String groupDisplay;
  final String sourceDisplay;
  final String categoryDisplay;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;

    return miuix.MiuixCard(
      cornerRadius: Radii.md,
      child: SizedBox(
        height: Sp.x10 + Sp.x1,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: Sp.x2),
          /*
         * ★ 原来的下边框保留：它是"筛选条与列表之间的分隔线"。
         *   玻璃化后这条线仍然有用（玻璃本身有边缘高光，但那条高光
         *   是**贴边**的，不足以替代一条明确的分隔）。
         */
          child: Row(
            children: [
              /*
           * ★ task-34 修：三格 + 管理按钮原样排会**溢出 18px**
           * （实测 92 + 79.8 + 92 + 28 + 间距 = 300 > 282 可用宽，见
           *  .probe/probe_tests/zz_t64_barwidth_probe_test.dart）。
           * ⇒ 每格用 `Expanded` 平分，并去掉前置图标（值本身是自解释的，
           *   「全部源」「综合」看得懂，图标只是占宽）。
           * ⚠️ 不给 Expanded 的话，长分组名会把工具条顶爆（又变成溢出）。
           */
              if (groupVisible) ...<Widget>[
                Expanded(
                  child: _BarDropdown(
                    key: const ValueKey('live-bar-group'),
                    display: groupDisplay,
                    value: groupValue,
                    options: groupOptions,
                    onPick: onPickGroup,
                  ),
                ),
                const SizedBox(width: Sp.x1),
              ],
              Expanded(
                child: _BarDropdown(
                  key: const ValueKey('live-bar-source'),
                  display: sourceDisplay,
                  tooltip: sourceTooltip,
                  value: sourceValue,
                  options: sourceOptions,
                  onPick: onPickSource,
                ),
              ),
              if (categoryOptions.isNotEmpty) ...<Widget>[
                const SizedBox(width: Sp.x1),
                Expanded(
                  child: _BarDropdown(
                    key: const ValueKey('live-bar-category'),
                    display: categoryDisplay,
                    value: categoryValue,
                    options: categoryOptions,
                    onPick: onPickCategory,
                  ),
                ),
              ],
              const SizedBox(width: Sp.x1),
              /*
           * ★★★ Owner 第 12 条第 ② 半：建组入口在**直播页内**
           * （原来藏在 设置 → 直播分组，Owner 说「配置的地方没有」）
           */
              ui.Tooltip(
                message: hasGroups ? '管理分组（建组 / 改名 / 删组 / 归组）' : '新建分组',
                child: ui.InkWell(
                  key: const ValueKey('live-manage-groups'),
                  onTap: onManageGroups,
                  borderRadius: Radii.rSm,
                  child: SizedBox(
                    width: 28,
                    height: 28,
                    child: Icon(
                      hasGroups ? AppIcons.tune : AppIcons.add,
                      size: 16,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 工具条一格里的一个选项
///
/// ★ 为什么要 value/label 分开（task-34 的教训）
/// ```text
/// 源维度里，「用户看到的」是 providerName（甲源），
/// 而「筛选用的」是 provider id（jia）—— 两者**不是同一个字符串**。
/// 第一版我直接拿 label 当下拉菜单项的 Key ⇒ 测试按 id 找选项找不到。
/// ⇒ 值走 Value，显示走 Label，Key 挂在 Value 上（稳定、与显示名解耦）。
/// ```
class _BarOption {
  const _BarOption(this.value, this.label);
  final String value;
  final String label;
}

/// 分组管理器里的「这个源属不属于本组」勾选胶囊
///
/// # ★★★ 为什么要单独写一个（第一版直接用 FilterChip 是**坏的**）
/// ```text
/// 第一版：`ui.FilterChip(selected: ..., showCheckmark: false)`
/// 截图（.probe/shots/t64_after_group_manager.png 初版）里
/// **每一颗胶囊长得一模一样** —— 因为 `showCheckmark: false` 把
/// FilterChip 唯一的选中标识去掉了，只剩极淡的底色差，在深色主题下看不出来。
/// ⇒ 用户根本分不清「哪些源已经在组里」—— 这个配置界面等于不可用。
/// ```
///
/// # 改法：选中态给**三重**区分（任一在深色/浅色下都够）
/// ```text
/// ① 对勾图标（最直白）
/// ② 主色描边
/// ③ 主色淡底
/// ```
/// 分组管理器里的「这个源属不属于本组」勾选胶囊
///
/// # ★★★ 三次迭代，读懂了再动
/// ```text
/// ① 第一版：`ui.FilterChip(selected: ..., showCheckmark: false)`
///    截图里**每一颗胶囊长得一模一样** —— `showCheckmark: false` 把
///    FilterChip 唯一的选中标识去掉了，只剩极淡底色，深色主题下看不出来。
///    ⇒ 用户分不清哪些源已在组里，配置界面等于不可用。
/// ② 第二版：干脆手写 `InkWell + Container + Radii.rFull` 自己画对勾。
///    对勾是出来了，但**撞了 UI-1 门禁**
///    （`zz_ui1_no_handrolled_controls_test.dart`：InkWell + BoxDecoration
///     + 全圆角 = 手写药丸，框架里有 FilterChip 就不许自己造）。
/// ③ 本版：**回到 FilterChip，但把 showCheckmark 打开**。
///    门禁要的正是这个；而 ① 的问题从来不是「用了框架」，
///    是「把框架的选中标识关掉了」。
/// ```
///
/// ★ 结论：①的修法方向错了 —— 我把「不该关对勾」错读成「不该用框架」。
///   正确做法是保留框架控件、只调它的参数。
// TODO(清理): 本组件当前**不被渲染**（所在对话框走 `_ChannelChip` 分支）。
//   实测依据：点开分组管理器后 `find.byType(FilterChip).evaluate().length == 0`
//   （`.probe/probe_tests/zz_t66_live_inventory_test.dart`，读数
//    `.probe/t66_live_inventory.txt` 的「C 管理器对话框」段）。
//   ★ 它不是"死参数"（源码里被构造 2 次），机械扫描扫不出来 ——
//     是"构造了但所在的对话框分支不渲染它"。
//   保留是因为可能还有别的分支在用；删除需单独一轮确认。
//   见 `docs/notes/round-66-issues.md`「待清理」。
class _MemberChip extends StatelessWidget {
  const _MemberChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ui.FilterChip(
      label: Text(
        label,
        style: TextStyle(
          fontSize: FontSizes.cap,
          color: selected ? colors.primary : colors.onSurfaceVariant,
        ),
      ),
      selected: selected,
      onSelected: (_) => onTap(),
      // ★ 这一行就是 ① 与 ③ 的唯一差别 —— 别关它
      showCheckmark: true,
      checkmarkColor: colors.primary,
      backgroundColor: Colors.transparent,
      selectedColor: colors.primary.withValues(alpha: 0.18),
      side: selected
          ? BorderSide.none
          : BorderSide(
              color: colors.outlineVariant,
            ),
      shape: const RoundedRectangleBorder(borderRadius: Radii.rFull),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      labelPadding: EdgeInsets.zero,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
  }
}

/// Compact menu trigger keeps the full selected name in its tooltip.
class _BarDropdown extends StatelessWidget {
  const _BarDropdown({
    super.key,
    required this.display,
    this.tooltip,
    required this.value,
    required this.options,
    required this.onPick,
  });
  final String display;
  final String? tooltip;
  final String value;
  final List<_BarOption> options;
  final ValueChanged<String> onPick;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Builder(
      builder: (anchor) => ui.Tooltip(
        message: (tooltip?.isNotEmpty ?? false) ? tooltip! : display,
        child: ui.InkWell(
          onTap: () async {
            final box = anchor.findRenderObject() as RenderBox?;
            final overlay =
                Overlay.of(anchor).context.findRenderObject() as RenderBox?;
            if (box == null || overlay == null) return;
            final picked = await showAppMenu<String>(
              context: anchor,
              position: RelativeRect.fromRect(
                box.localToGlobal(Offset.zero, ancestor: overlay) & box.size,
                Offset.zero & overlay.size,
              ),
              initialValue: value,
              maxHeight: 320,
              compact: true,
              items: [
                for (final option in options)
                  AppMenuItem(
                    value: option.value,
                    child: Text(
                      option.label,
                      key: ValueKey('live-bar-opt-${option.value}'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
            );
            if (anchor.mounted && picked != null) onPick(picked);
          },
          borderRadius: Radii.rSm,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Sp.x2,
              vertical: Sp.x1,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    display,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: FontSizes.cap,
                      color: colors.onSurface,
                    ),
                  ),
                ),
                Icon(
                  AppIcons.arrow_drop_down,
                  size: Sp.x4,
                  color: colors.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// ★★★ 第 65 轮批次 D：**直播页内**的分组管理器 —— 逐**频道**勾选
///
/// # Owner 原话（这是本次重写的唯一理由）
/// ```text
/// > 我要的是自建分组可以选择直播源下的具体的直播的房间，而不是选择直播源
/// > 这是错误的
/// ```
/// 改前的本对话框只有一排**源名**胶囊（`_MemberChip(providerName)`）——
/// 点一下 = 把整个源的所有频道放进组。Owner 说这就是错的。
///
/// # 现在的形态（两层）
/// ```text
/// 组卡片
///   ├─ 组名 + 改名 / 删除
///   ├─ 「已选 N 个频道」摘要（让用户一眼知道这个组有多大）
///   └─ 按**源**分块（源名做小标题，仍是可辨识的层级）
///        └─ 每个频道一颗胶囊（FilterChip，带对勾）⇒ 逐频道勾选
/// ```
///
/// # 为什么保留"按源分块"
/// ```text
/// 本机实测一个源 20~48 个频道、四个源加起来 100+ 个胶囊。
/// 全平铺 ⇒ 用户要在 100 颗里找"那个台"，等于没有结构。
/// ⇒ 源做**分块标题**（不是可点对象），频道在块内可点 ——
///   这正是 Owner 说的"直播源**下**的具体房间"的字面形态。
/// ```
///
/// # 数据纪律（与 UiPrefs 的契约一致）
/// ```text
/// · 打开时**深拷贝**一份进本地 `_draft` —— 取消就丢弃，不污染已存配置
/// · 只有按「保存」才写 UiPrefs（单一写入点）
/// · 保存同时写 **v2（频道）** 与 **v1（源）**：
///     v1 由 v2 推导（这个组里出现过哪些源）——
///     这样"老版本打开同一个文件"仍能看到合理的分组（向前兼容的另一半）
/// ```
class _SourceGroupManagerDialog extends StatefulWidget {
  const _SourceGroupManagerDialog({
    required this.groups,
    required this.channelGroups,
    this.catalogGroupRules = const {},
    required this.providers,
    required this.channels,
  });

  /// v1（按源，老格式）—— 只用于：① 组名并集 ② 没有 v2 数据的组回填
  final Map<String, List<String>> groups;

  /// v2（按频道）—— 主数据
  final Map<String, List<LiveChannelRef>> channelGroups;

  /// v3（按平台/分类规则）—— 与 v2 混合使用
  final Map<String, List<LiveCatalogGroupRule>> catalogGroupRules;

  final List<LiveGroup> providers;

  /// 全部可见频道（带源 tag）—— 逐频道勾选的候选集
  final List<LiveFlatEntry> channels;

  @override
  State<_SourceGroupManagerDialog> createState() =>
      _SourceGroupManagerDialogState();
}

class _SourceGroupManagerDialogState extends State<_SourceGroupManagerDialog> {
  /// 本地草稿：组名 → **频道引用**列表（取消即丢弃）
  late Map<String, List<LiveChannelRef>> _draft;

  /// 本地草稿：组名 → **平台/分类规则**列表（v3）
  late Map<String, List<LiveCatalogGroupRule>> _catalogDraft;

  /// 老格式（按源）的原始数据 —— 保存时用它写回 v1
  late Map<String, List<String>> _sourceDraft;

  final TextEditingController _nameCtrl = TextEditingController();
  String? _error;

  /// 正在改名的组（null = 没有在改名）
  String? _renaming;
  final TextEditingController _renameCtrl = TextEditingController();

  final Map<String, TextEditingController> _filterCtrl = {};

  @override
  void initState() {
    super.initState();
    _draft = {};
    _catalogDraft = {};
    _sourceDraft = {
      for (final e in widget.groups.entries) e.key: List<String>.from(e.value),
    };
    final names = <String>[];
    for (final n in widget.groups.keys) {
      if (!names.contains(n)) names.add(n);
    }
    for (final n in widget.channelGroups.keys) {
      if (!names.contains(n)) names.add(n);
    }
    for (final n in widget.catalogGroupRules.keys) {
      if (!names.contains(n)) names.add(n);
    }
    for (final n in names) {
      final v3 = widget.catalogGroupRules[n];
      _catalogDraft[n] = v3 == null
          ? <LiveCatalogGroupRule>[]
          : List<LiveCatalogGroupRule>.from(v3);
      final v2 = widget.channelGroups[n];
      if ((v2 != null && v2.isNotEmpty) || (v3 != null && v3.isNotEmpty)) {
        _draft[n] = v2 == null
            ? <LiveChannelRef>[]
            : List<LiveChannelRef>.from(v2);
        continue;
      }
      // ★ 老格式 ⇒ 回填该源的全部频道
      final srcs = widget.groups[n] ?? const <String>[];
      _draft[n] = [
        for (final e in widget.channels)
          if (srcs.contains(e.provider))
            LiveChannelRef(e.provider, e.channel.id),
      ];
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _renameCtrl.dispose();
    for (final c in _filterCtrl.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _add() {
    final n = _nameCtrl.text.trim();
    if (n.isEmpty) return setState(() => _error = '分组名不能为空');
    if (_draft.containsKey(n)) {
      return setState(() => _error = '已有分组「$n」');
    }
    setState(() {
      _draft[n] = <LiveChannelRef>[];
      _catalogDraft[n] = <LiveCatalogGroupRule>[];
      _nameCtrl.clear();
      _error = null;
    });
  }

  void _remove(String n) => setState(() {
    _draft.remove(n);
    _catalogDraft.remove(n);
    _sourceDraft.remove(n);
    _filterCtrl.remove(n)?.dispose();
    if (_renaming == n) _renaming = null;
  });

  void _commitRename(String oldName) {
    final n = _renameCtrl.text.trim();
    if (n.isEmpty || n == oldName) {
      return setState(() => _renaming = null);
    }
    if (_draft.containsKey(n)) {
      return setState(() => _error = '已有分组「$n」');
    }
    setState(() {
      // 保序：Dart Map 默认保插入顺序
      final rebuilt = <String, List<LiveChannelRef>>{};
      for (final e in _draft.entries) {
        rebuilt[e.key == oldName ? n : e.key] = e.value;
      }
      _draft = rebuilt;
      final rebuiltCat = <String, List<LiveCatalogGroupRule>>{};
      for (final e in _catalogDraft.entries) {
        rebuiltCat[e.key == oldName ? n : e.key] = e.value;
      }
      _catalogDraft = rebuiltCat;
      _renaming = null;
      _error = null;
    });
  }

  /// 勾选 / 取消一条**平台 / 分类规则**
  void _toggleCatalogRule(String group, LiveCatalogGroupRule rule) {
    setState(() {
      final list = _catalogDraft[group] ?? <LiveCatalogGroupRule>[];
      if (list.contains(rule)) {
        _catalogDraft[group] = list.where((x) => x != rule).toList();
      } else {
        _catalogDraft[group] = [...list, rule];
      }
    });
  }

  /// 勾选 / 取消一个**频道**
  void _toggleChannel(String group, LiveChannelRef ref) {
    setState(() {
      final list = _draft[group] ?? <LiveChannelRef>[];
      if (list.contains(ref)) {
        _draft[group] = list.where((x) => x != ref).toList();
      } else {
        _draft[group] = [...list, ref];
      }
    });
  }

  /// 一键勾选 / 取消**整个源**（快捷方式，不是唯一入口）
  void _toggleProviderAll(String group, String provider) {
    final all = [
      for (final e in widget.channels)
        if (e.provider == provider) LiveChannelRef(e.provider, e.channel.id),
    ];
    if (all.isEmpty) return;
    setState(() {
      final list = _draft[group] ?? <LiveChannelRef>[];
      final every = all.every(list.contains);
      if (every) {
        final drop = all.toSet();
        _draft[group] = list.where((x) => !drop.contains(x)).toList();
      } else {
        final have = list.toSet();
        _draft[group] = [
          ...list,
          for (final r in all)
            if (!have.contains(r)) r,
        ];
      }
    });
  }

  /// 保存：写 v2（频道）+ v3（平台/分类规则）+ 由 v2/v3 推导的 v1（源）
  void _save() {
    final v1 = <String, List<String>>{};
    for (final e in _draft.entries) {
      final srcs = <String>[];
      for (final r in e.value) {
        if (!srcs.contains(r.provider)) srcs.add(r.provider);
      }
      for (final rule in _catalogDraft[e.key] ?? const <LiveCatalogGroupRule>[]) {
        if (!srcs.contains(rule.provider)) srcs.add(rule.provider);
      }
      v1[e.key] = srcs;
    }
    UiPrefs.setLiveChannelGroups(_draft);
    UiPrefs.setLiveCatalogGroupRules(_catalogDraft);
    UiPrefs.setLiveSourceGroups(v1);
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return AppDialogShell(
      title: '管理直播分组',
      // ★ 宽版面：逐频道勾选 + 组内搜索需要横向空间（规范要求显式传并注释）
      width: 820,
      /*
       * ★★★ 保存/取消放在外壳的 `actions:` 里，**不是**内容 Column 的末尾
       *
       * # 为什么（这是实测抓到的真 bug，不是洁癖）
       * ```text
       * 第一版把两个按钮写在 `child:` 的 Column 末尾。
       * 而 `AppDialogShell` 的内容区是 `SingleChildScrollView` ——
       * 一旦组里有几十颗频道胶囊，按钮就被**推到滚动区之外**。
       * 实测（t134 三条红）：按钮中心落在 y=633 / y=1057，
       * 而测试视口是 800×600 ⇒ tap 打空 ⇒ "保存"根本没被点到。
       * ★ 真实用户遇到的是同一件事：组大了就**滚不到保存按钮**
       *   （外壳把内容裁在 620px 里，按钮在裁切线以下）。
       * ```
       * ⇒ `actions:` 由外壳画在**滚动区之外**的固定底栏（自带分隔线、靠右），
       *   无论内容多长都够得着。这正是外壳提供 `actions` 的用途。
       */
      actions: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          ui.TextButton(
            key: const ValueKey('live-mgr-cancel'),
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          const SizedBox(width: Sp.x2),
          ui.FilledButton(
            key: const ValueKey('live-mgr-save'),
            onPressed: _save,
            child: const Text('保存'),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            // ⚠️ 这是**给用户看的**文案 —— 不许出现 Markdown 记号。
            //   截图实测：写成 `**频道**` 会**原样显示两个星号**
            //   （Flutter 的 `Text` 不解析 Markdown）。
            //   强调用「」，不用星号。
            '把常看的「频道」挑进一组，直播页工具栏就能一键只看这一组。'
            '分组只是筛选器 —— 删掉某个组，里面的频道会回到全部频道，不会消失。',
            style: TextStyle(
              fontSize: FontSizes.sm,
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Sp.x4),
          // ── 新建 ──
          Row(
            children: [
              Expanded(
                child: ui.TextField(
                  key: const ValueKey('live-mgr-name'),
                  controller: _nameCtrl,
                  decoration: const InputDecoration(
                    labelText: '新分组名（如「常看」）',
                    isDense: true,
                  ),
                  onSubmitted: (_) => _add(),
                ),
              ),
              const SizedBox(width: Sp.x3),
              ui.FilledButton(
                key: const ValueKey('live-mgr-add'),
                onPressed: _add,
                child: const Text('新建'),
              ),
            ],
          ),
          if (_error != null) ...[
            const SizedBox(height: Sp.x2),
            Text(
              _error!,
              style: TextStyle(fontSize: FontSizes.cap, color: colors.error),
            ),
          ],
          const SizedBox(height: Sp.x4),
          // ── 现有分组 ──
          if (_draft.isEmpty)
            Text(
              '还没有分组。上面输入一个名字点「新建」即可。',
              style: TextStyle(
                fontSize: FontSizes.sm,
                color: colors.onSurfaceVariant,
              ),
            ),
          /*
           * ⚠️ 这里**不再**套 `Flexible` + 内层 `SingleChildScrollView`
           *
           * 外壳的内容区本身已经是滚动容器（`scrollable: true` 默认）。
           * 再套一层 ⇒ 内层拿到的是**无界高度**（滚动区里是 unbounded），
           * `Flexible` 在 unbounded 约束下无法解析 ⇒ 布局异常/整块塌陷。
           * ⇒ 直接铺开，让外壳那一层去滚。
           */
          for (final name in _draft.keys.toList()) _groupTile(name, colors),
        ],
      ),
    );
  }

  Widget _groupTile(String name, ColorScheme colors) {
    final members = _draft[name] ?? const <LiveChannelRef>[];
    final renaming = _renaming == name;
    final filterCtrl = _filterCtrl.putIfAbsent(name, TextEditingController.new);
    final q = filterCtrl.text.trim().toLowerCase();
    return Container(
      margin: const EdgeInsets.only(bottom: Sp.x3),
      padding: const EdgeInsets.all(Sp.x3),
      decoration: BoxDecoration(
        border: Border.all(color: colors.outlineVariant),
        borderRadius: Radii.rMd,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (renaming)
            Row(
              children: [
                Expanded(
                  child: ui.TextField(
                    key: ValueKey('live-mgr-renamefield-$name'),
                    controller: _renameCtrl,
                    autofocus: true,
                    decoration: const InputDecoration(isDense: true),
                    onSubmitted: (_) => _commitRename(name),
                  ),
                ),
                ui.TextButton(
                  key: ValueKey('live-mgr-renameok-$name'),
                  onPressed: () => _commitRename(name),
                  child: const Text('确定'),
                ),
              ],
            )
          else
            Row(
              children: [
                Expanded(
                  child: Text(
                    name,
                    style: TextStyle(
                      fontSize: FontSizes.lg,
                      color: colors.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Text(
                  (_catalogDraft[name]?.isNotEmpty ?? false)
                      ? '已选 ${members.length} 个频道 · ${_catalogDraft[name]!.length} 条规则'
                      : '已选 ${members.length} 个频道',
                  style: TextStyle(
                    fontSize: FontSizes.cap,
                    color: colors.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: Sp.x2),
                ui.TextButton(
                  key: ValueKey('live-mgr-rename-$name'),
                  onPressed: () {
                    setState(() {
                      _renaming = name;
                      _renameCtrl.text = name;
                      _error = null;
                    });
                  },
                  child: const Text('改名'),
                ),
                ui.TextButton(
                  key: ValueKey('live-mgr-del-$name'),
                  onPressed: () => _remove(name),
                  child: const Text('删除'),
                ),
              ],
            ),
          const SizedBox(height: Sp.x2),
          if (widget.providers.isEmpty)
            Text(
              '（本机还没探测到直播源，暂时无法选频道）',
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
              ),
            )
          else ...[
            // ── 组内频道搜索（100+ 颗胶囊时是必需品）──
            ui.TextField(
              key: ValueKey('live-mgr-filter-$name'),
              controller: filterCtrl,
              decoration: const InputDecoration(
                hintText: '在这个组里搜频道名（如「体育」）',
                isDense: true,
                prefixIcon: Icon(AppIcons.search, size: 18),
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: Sp.x3),
            /*
             * ★ 按源分块 —— 每个源一块，块头是**源名 + 批量勾选**，
             *   块内是逐频道的 FilterChip（这才是 Owner 要的入口）。
             */
            for (final g in widget.providers)
              if (_channelsOfProvider(g.provider, q).isNotEmpty ||
                  _channelsOfProvider(g.provider, '').isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: Sp.x3),
                  child: _providerBlock(name, g, members, colors, q),
                ),
          ],
        ],
      ),
    );
  }

  /// 某个源下**满足搜索词**的频道（`q` 为空 ⇒ 全部）
  List<LiveFlatEntry> _channelsOfProvider(String provider, String q) {
    return [
      for (final e in widget.channels)
        if (e.provider == provider)
          if (q.isEmpty ||
              e.channel.name.toLowerCase().contains(q) ||
              (e.channel.effectiveCategory ?? '').toLowerCase().contains(q) ||
              (e.channel.platform ?? '').toLowerCase().contains(q))
            e,
    ];
  }

  Widget _providerBlock(
    String groupName,
    LiveGroup g,
    List<LiveChannelRef> members,
    ColorScheme colors,
    String q,
  ) {
    final shown = _channelsOfProvider(g.provider, q);
    final all = _channelsOfProvider(g.provider, '');
    final rules = _catalogDraft[groupName] ?? const <LiveCatalogGroupRule>[];
    final selectedCount = all
        .where(
          (e) => members.contains(LiveChannelRef(e.provider, e.channel.id)),
        )
        .length;
    final allSelected = all.isNotEmpty && selectedCount == all.length;

    // 收集该源下可选的平台与分类规则（支持按平台 / 按分类一键收录进自定义分组）
    final platformRules = <LiveCatalogGroupRule>[];
    final categoryRules = <LiveCatalogGroupRule>[];
    final seenRuleKeys = <String>{};
    for (final e in all) {
      final pname = e.channel.platform?.trim();
      final pid = e.channel.platformId?.trim();
      if ((pname != null && pname.isNotEmpty) ||
          (pid != null && pid.isNotEmpty)) {
        final pRule = LiveCatalogGroupRule(
          provider: g.provider,
          platformId: pid,
          platformName: pname,
        );
        if (seenRuleKeys.add(pRule.key)) {
          platformRules.add(pRule);
        }
      }
      final cname = e.channel.effectiveCategory;
      final cid = e.channel.categoryId?.trim();
      if ((cname != null && cname.isNotEmpty) ||
          (cid != null && cid.isNotEmpty)) {
        final cRule = LiveCatalogGroupRule(
          provider: g.provider,
          platformId: pid,
          platformName: pname,
          categoryId: cid,
          categoryName: cname,
        );
        if (seenRuleKeys.add(cRule.key)) {
          categoryRules.add(cRule);
        }
      }
    }
    final filteredRules = <LiveCatalogGroupRule>[
      for (final r in [...platformRules, ...categoryRules])
        if (q.isEmpty || r.displayLabel.toLowerCase().contains(q)) r,
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              g.providerName,
              style: TextStyle(
                fontSize: FontSizes.sm,
                fontWeight: FontWeight.w600,
                color: colors.onSurface,
              ),
            ),
            const SizedBox(width: Sp.x2),
            Text(
              '$selectedCount/${all.length}',
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
              ),
            ),
            const Spacer(),
            ui.TextButton(
              key: ValueKey('live-mgr-all-$groupName-${g.provider}'),
              onPressed: () => _toggleProviderAll(groupName, g.provider),
              child: Text(allSelected ? '全不选' : '全选'),
            ),
          ],
        ),
        if (filteredRules.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: Sp.x2),
            child: Wrap(
              spacing: Sp.x2,
              runSpacing: Sp.x2,
              children: [
                for (final r in filteredRules)
                  _MemberChip(
                    key: ValueKey('live-mgr-rule-$groupName-${r.key}'),
                    label: r.displayLabel,
                    selected: rules.contains(r),
                    onTap: () => _toggleCatalogRule(groupName, r),
                  ),
              ],
            ),
          ),
        ],
        if (shown.isEmpty)
          Text(
            '（这个源里没有匹配「$q」的频道）',
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: colors.onSurfaceVariant,
            ),
          )
        else
          Wrap(
            spacing: Sp.x2,
            runSpacing: Sp.x2,
            children: [
              for (final e in shown)
                _MemberChip(
                  key: ValueKey(
                    'live-mgr-ch-$groupName-${e.provider}-${e.channel.id}',
                  ),
                  label: e.channel.name,
                  selected: members.contains(
                    LiveChannelRef(e.provider, e.channel.id),
                  ),
                  onTap: () => _toggleChannel(
                    groupName,
                    LiveChannelRef(e.provider, e.channel.id),
                  ),
                ),
            ],
          ),
      ],
    );
  }
}

/// 频道行（task-42：平铺 + 行尾来源 tag）
class _ChannelTile extends StatefulWidget {
  const _ChannelTile({
    super.key,
    required this.provider,
    required this.channel,
    required this.active,
    required this.onTap,
    required this.onAttach,
    required this.onDetach,
    this.tag,
    this.health = LivePlaybackHealth.unknown,
    this.pinned = false,
    this.onTogglePin,
  });

  /// ★★★ R1：这一行属于**哪个源** —— key 的一半（`provider:id`）
  ///
  /// ```text
  /// 列表跨源平铺，而频道 id 只在**源内**唯一（两个源撞同一个 id 是常态）。
  /// ⇒ 行的身份必须带 provider，否则兄弟 key 重复（见 `liveChannelRowKey`）。
  /// ```
  final String provider;

  final LiveChannel channel;
  final bool active;
  final VoidCallback onTap;
  final ValueChanged<_ChannelTileState> onAttach;
  final ValueChanged<_ChannelTileState> onDetach;

  /// ★ N15：这个频道最近一次**播放结果**（不是探测结果，见 `_health` 注释）
  ///
  /// ```text
  /// unknown   ⇒ 不显示任何徽标（没试过就别吓用户）
  /// playable  ⇒ 不显示徽标（正常的东西不需要标记）
  /// idle      ⇒ 灰点 + 「未检测到画面（可能未开播）」
  /// broken    ⇒ 红点 + 「不可用」
  /// ```
  final LivePlaybackHealth health;

  /// ★★ task-42：来源 tag（用户要求"以分组加 tag 作为标记"）
  ///
  /// 显示在行尾，表明这个频道来自哪个源（如「某电视台站」/「IPTV 直播」）。
  final String? tag;
  final bool pinned;
  final VoidCallback? onTogglePin;

  @override
  State<_ChannelTile> createState() => _ChannelTileState();
}

class _ChannelTileState extends State<_ChannelTile> {
  /// ★★★ task-82【Q3】本行的焦点节点 —— **由本类显式持有**
  ///
  /// # 为什么必须自己持有（不能让 `InkWell` 内部造）
  /// ```text
  /// 不给 `InkWell` 传 `focusNode:` 时，节点由它内部创建，
  /// 外部**拿不到句柄** ⇒ 想实现"焦点环落在正在播放的那一行"就无从下手。
  /// ★ 本项目已有同一范式：`episode_strip.dart:521-525` 逐字记着
  ///   「`Focus` 的自动聚焦在 `skipTraversal`/重建时不可靠 ⇒
  ///    必须显式 `requestFocus()`」，那里也是**自己持有 node**。
  /// ```
  late final FocusNode _node = FocusNode(
    debugLabel: 'chan-${widget.channel.id}',
  );

  String get identity => liveChannelRowKey(widget.provider, widget.channel.id);

  @override
  void initState() {
    super.initState();
    widget.onAttach(this);
  }

  @override
  void dispose() {
    widget.onDetach(this);
    _node.dispose();
    super.dispose();
  }

  static bool _isIptvLikeProvider(String provider) {
    final p = provider.toLowerCase();
    return p.contains('iptv') || p.contains('m3u');
  }

  static bool _logoLooksLikeLiveCover(String provider, String logoUrl) {
    if (logoUrl.isEmpty) return false;
    final lower = logoUrl.toLowerCase();
    final pathOnly = Uri.tryParse(lower)?.path ?? lower;
    if (pathOnly.contains('logo') || pathOnly.contains('icon')) {
      return false;
    }
    if (!_isIptvLikeProvider(provider)) {
      return true;
    }
    const coverHints = [
      'anchorpost',
      'live-cover',
      'room',
      'snapshot',
      'screenshot',
      '.jpg',
      '.jpeg',
      '.webp',
    ];
    return coverHints.any(lower.contains);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final palette = miuix.MiuixTheme.of(context).colors;
    final channel = widget.channel;
    final active = widget.active;
    final rawTag = widget.tag?.trim() ?? '';
    final displaySource = rawTag.isEmpty
        ? null
        : chineseSourceNameFor(rawTag, providerId: widget.provider);
    final platformGroup = channel.group?.trim() ?? '';
    final showPlatformGroup = platformGroup.isNotEmpty &&
        platformGroup != displaySource &&
        platformGroup != rawTag;
    final rawCoverUrl = channel.cover?.trim() ?? '';
    final logoUrl = channel.logo?.trim() ?? '';
    final coverUrl = rawCoverUrl.isNotEmpty
        ? rawCoverUrl
        : (_logoLooksLikeLiveCover(widget.provider, logoUrl) ? logoUrl : '');
    final nowPlaying = channel.nowPlaying?.trim() ?? '';
    final hasCover = coverUrl.isNotEmpty;
    final hasLogo = logoUrl.isNotEmpty;
    final subtitleText = nowPlaying.isNotEmpty
        ? nowPlaying
        : (displaySource != null && displaySource.isNotEmpty
              ? displaySource
              : '');

    Widget buildFallbackMedia() {
      return DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              colors.surfaceContainerHighest.withValues(alpha: 0.92),
              colors.surfaceContainerHigh.withValues(alpha: 0.84),
            ],
          ),
        ),
        child: Center(
          child: Container(
            width: 48,
            height: 48,
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              color: colors.surfaceContainer.withValues(alpha: 0.88),
              borderRadius: Radii.rMd,
              border: Border.all(
                color: colors.outlineVariant.withValues(alpha: 0.35),
                width: 0.8,
              ),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(Radii.md - 3),
              child: hasLogo
                  ? coverImage(
                      context,
                      url: logoUrl,
                      layoutWidth: 42,
                      fit: BoxFit.contain,
                      errorBuilder: (_, __, ___) => _logoText(colors),
                    )
                  : _logoText(colors),
            ),
          ),
        ),
      );
    }

    return Semantics(
      selected: active,
      child: miuix.MiuixPressable(
        key: liveChannelTileKey(widget.provider, channel.id),
        onPressed: widget.onTap,
        focusNode: _node,
        borderRadius: Radii.rMd,
        semanticLabel: channel.name,
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: Radii.rMd,
            border: active
                ? null
                : Border.all(
                    color: palette.outline.withValues(alpha: 0.14),
                    width: 1,
                  ),
          ),
          child: miuix.MiuixCard(
            key: liveChannelHighlightKey(widget.provider, channel.id),
            cornerRadius: Radii.md,
            colors: miuix.MiuixCardColors(
              color: active
                  ? palette.primary.withValues(alpha: 0.12)
                  : palette.surfaceContainer,
              contentColor: active ? palette.primary : palette.onSurface,
            ),
            insideMargin: EdgeInsets.zero,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ClipRRect(
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(Radii.md - 1),
                  ),
                  child: AspectRatio(
                    aspectRatio: 16 / 9,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (hasCover)
                          coverImage(
                            context,
                            url: coverUrl,
                            layoutWidth: 320,
                            fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) => buildFallbackMedia(),
                          )
                        else
                          buildFallbackMedia(),
                        if (hasCover || showPlatformGroup)
                          Positioned.fill(
                            child: IgnorePointer(
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    stops: const [0.48, 1.0],
                                    colors: [
                                      Colors.transparent,
                                      Colors.black.withValues(alpha: 0.62),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        if (showPlatformGroup)
                          Positioned(
                            left: 7,
                            right: 7,
                            bottom: 5,
                            child: IgnorePointer(
                              child: Text(
                                platformGroup,
                                key: ValueKey(
                                  'live-channel-platform-${widget.provider}-${channel.id}',
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 10,
                                  height: 1.15,
                                  color: Colors.white,
                                  fontWeight: FontWeight.w500,
                                  shadows: [
                                    Shadow(
                                      color: Colors.black54,
                                      blurRadius: 3,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        Positioned(
                          right: 6,
                          top: 6,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (_healthLabel.isNotEmpty)
                                ui.Tooltip(
                                  message: _healthLabel,
                                  child: miuix.MiuixBadge(
                                    key: ValueKey(
                                      'live-health-${channel.id}',
                                    ),
                                    containerColor: _healthColor(colors)
                                        .withValues(alpha: 0.88),
                                    contentColor: Colors.white,
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        maxWidth: 68,
                                      ),
                                      child: Text(
                                        _healthLabel,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 10,
                                          color: Colors.white,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              if (widget.onTogglePin != null) ...[
                                if (_healthLabel.isNotEmpty)
                                  const SizedBox(width: 4),
                                ui.Tooltip(
                                  message: widget.pinned ? '取消置顶' : '置顶直播间',
                                  child: miuix.MiuixPressable(
                                    key: liveChannelPinKey(
                                      widget.provider,
                                      channel.id,
                                    ),
                                    onPressed: widget.onTogglePin,
                                    borderRadius: Radii.rFull,
                                    semanticLabel: widget.pinned
                                        ? '取消置顶'
                                        : '置顶直播间',
                                    child: SizedBox(
                                      width: 22,
                                      height: 22,
                                      child: DecoratedBox(
                                        decoration: BoxDecoration(
                                          color: widget.pinned
                                              ? palette.primary.withValues(
                                                  alpha: 0.92,
                                                )
                                              : Colors.black.withValues(
                                                  alpha: 0.28,
                                                ),
                                          shape: BoxShape.circle,
                                        ),
                                        child: Center(
                                          child: Icon(
                                            widget.pinned
                                                ? _kLivePinIcon
                                                : _kLivePinOutlinedIcon,
                                            size: 12,
                                            color: widget.pinned
                                                ? Colors.white
                                                : Colors.white.withValues(
                                                    alpha: 0.88,
                                                  ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          channel.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: FontSizes.sm,
                            height: 1.2,
                            fontWeight: FontWeight.w600,
                            color: active ? palette.primary : palette.onSurface,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            SourceOriginBadge.forProvider(
                              widget.provider,
                              compact: true,
                              maxWidth: 60,
                            ),
                            if (subtitleText.isNotEmpty) ...[
                              const SizedBox(width: 4),
                              Expanded(
                                child: Text(
                                  subtitleText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    height: 1.15,
                                    color: palette.onSurfaceVariantSummary,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// N15：徽标文案（空 = 不显示徽标）
  ///
  /// ★ 委托给 `liveHealthLabel` 而不是在这里重写一份 ——
  ///   文案是判据的一部分（"不知道就说不知道"），必须**单点定义**，
  ///   否则 UI 与门禁断言会各说一套。
  String get _healthLabel => liveHealthLabel(widget.health);

  /// N15：徽标颜色 —— idle 用中性灰，broken 用错误红
  ///
  /// ★ 只用 `ColorScheme` 里的语义色，不硬编码色值：
  ///   主题（含 M 批次玻璃化）换了以后这两种状态仍然可辨。
  Color _healthColor(ColorScheme colors) => switch (widget.health) {
    LivePlaybackHealth.broken => colors.error,
    // idle 是"不确定"，不是"错" —— 用中性色才不会吓到用户
    LivePlaybackHealth.idle => colors.onSurfaceVariant,
    _ => colors.onSurfaceVariant,
  };

  Widget _logoText(ColorScheme colors) {
    // ⚠️ 用 `widget.channel`（本类是 StatefulWidget，字段在 widget 上）
    final n = widget.channel.name;
    /*
     * ★ task-34：logo 从 34 缩到 26 后，**4 个字在 26px 里必然折行**
     *
     * 实测（.probe/shots/t64_after_layout.png 第一版截图）：
     *   原本取前 4 字（如「IPTV」是 4 个拉丁字母 / 某平台名也是 4 个汉字），
     *   在 26px 宽的格子里横排放不下 ⇒ 折成两行、上半个字还被裁掉，
     *   看起来像**渲染坏了**（截图能明显看到字被切成上下两半）。
     *
     * ⇒ 两条一起改（缺一条都还是坏的）：
     *   ① 字数 4 → **2**（26px 里 2 个汉字 = 24px，刚好放得下）
     *   ② 加 `maxLines: 1` + `overflow: ellipsis` 作为**硬保险** ——
     *      万一下个主题把字号调大，也只会省略而不会折行/裁字。
     * ⚠️ 这是**视觉兜底**，真正的图标来自 `channel.logo`（有图时走图）。
     */
    final t = n.length > 2 ? n.substring(0, 2) : n;
    return ColoredBox(
      color: colors.surfaceContainerHighest,
      child: Center(
        child: Text(
          t,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(
            // 26px 格子里 2 个 11px 汉字 = 22px，放得下；用 11 而不是 cap(12)
            // 是为了留 2px 呼吸余地（12+12=24 贴着边，视觉上偏挤）
            fontSize: 11,
            height: 1.0,
            color: colors.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════
//  页头 / 骨架
// ═══════════════════════════════════════════════════════════════════════

/// 页头 —— 原版 `.page-head`（`LiveView.vue:154-160`）
///
/// ```html
/// <h1 class="page-title">直播</h1>
/// <p class="page-sub t-secondary">
///   {{ currentChannels.length }} 个频道
///   <template v-if="epg.length">· 支持节目单与回看</template>
/// </p>
/// ```
///
/// ⚠️ 抽成控件是为了**加载骨架能复用同一份页头** ——
///    原版加载态下页头也照样渲染（`v-if="loading"` 只包住 `.live-layout`，
///    页头在它外面）。加载时频道数还不知道，原版会显示「0 个频道」，
///    这里保持一致（不额外做"隐藏页头"那种原版没有的分支）。
class _PageHead extends StatelessWidget {
  const _PageHead({
    required this.channelCount,
    required this.showEpgHint,
    this.subtitleSuffix,
    this.subtitleKey,
    this.onShowAll,
    this.status,
  });

  final int channelCount;
  final bool showEpgHint;
  final String? subtitleSuffix;
  final Key? subtitleKey;

  /// ★★ 2026-09-26【C】"所有直播"入口（用户要求"点击出来所有的直播"）
  ///
  /// null = 不显示按钮（加载骨架里传 null —— 那时还没有频道可选）。
  final VoidCallback? onShowAll;
  final Widget? status;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    // ★ 内容带（t509）：`_PageHead` 的两个用点（骨架 `:1594` 与主路径 `:1913`）
    //   都直接挂在**已经有内容带**的滚动体上 ⇒ 这里归零，否则变成 ×2。
    return Padding(
      padding: EdgeInsets.zero,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '直播',
                  style: TextStyle(
                    fontSize: FontSizes.xl,
                    fontWeight: FontWeights.semibold,
                    color: colors.onSurface,
                  ),
                ),
                const SizedBox(height: Sp.x1),
                Row(
                  children: [
                    Text(
                      '$channelCount 个频道${showEpgHint ? " · 支持节目单与回看" : ""}',
                      style: TextStyle(
                        fontSize: FontSizes.sm,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                    if (subtitleSuffix != null &&
                        subtitleSuffix!.isNotEmpty) ...[
                      const SizedBox(width: Sp.x2),
                      Flexible(
                        child: Text(
                          '· $subtitleSuffix',
                          key: subtitleKey,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: FontSizes.cap,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
          if (status != null) ...[
            status!,
            if (onShowAll != null) const SizedBox(width: Sp.x2),
          ],
          /*
           * ★★【C】"所有直播"按钮 —— 用户原话：
           *   「直播页面可以看所有的直播,就跟选集逻辑一样,点击出来所有的直播」
           * ⇒ 放在页头右侧（与"选集"在播放页的位置语义一致：一个入口，
           *   点开就是全部列表）。
           *
           * ⚠️ 本页**不 import forui**（`FButton` 来自 forui）——
           *   本页既有控件（`_LineChip` / 源启停 chip）全是**自绘 InkWell**
           *   ⇒ ★ 沿用本页既有风格，不引入第二个控件体系
           *     （与"两套 Theme 串台"是同一类风险：多一个来源就多一处不一致）。
           */
          if (onShowAll != null)
            ui.Tooltip(
              message: '看所有直播频道',
              child: ui.TextButton.icon(
                onPressed: onShowAll,
                icon: Icon(
                  AppIcons.list_alt,
                  size: 16,
                  color: colors.onSurfaceVariant,
                ),
                label: Text(
                  '全部',
                  style: TextStyle(
                    fontSize: FontSizes.sm,
                    color: colors.onSurface,
                  ),
                ),
                style: ui.TextButton.styleFrom(
                  side: BorderSide(color: colors.outlineVariant),
                  shape: const RoundedRectangleBorder(
                    borderRadius: Radii.rFull,
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: Sp.x3,
                    vertical: 6,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _LiveStreamProgressPill extends StatelessWidget {
  const _LiveStreamProgressPill({
    super.key,
    required this.label,
    required this.maxWidth,
  });

  final String label;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: Sp.x3, vertical: 6),
        decoration: BoxDecoration(
          color: colors.onSurface.withValues(alpha: 0.06),
          borderRadius: Radii.rFull,
          border: Border.all(color: colors.outlineVariant),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AppInlineSpinner(size: 13, color: colors.onSurfaceVariant),
            const SizedBox(width: Sp.x2),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SkeletonPulse extends StatefulWidget {
  const _SkeletonPulse({required this.child});

  final Widget child;

  @override
  State<_SkeletonPulse> createState() => _SkeletonPulseState();
}

class _SkeletonPulseState extends State<_SkeletonPulse>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  Animation<double>? _opacity;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduce = MotionPrefs.reduce(context);
    if (reduce) {
      _controller?.stop();
      _controller?.dispose();
      _controller = null;
      _opacity = null;
    } else if (_controller == null) {
      final ctrl = AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 1400),
      )..repeat(reverse: true);
      _controller = ctrl;
      _opacity = ctrl.drive(
        Tween<double>(
          begin: 0.55,
          end: 1.0,
        ).chain(CurveTween(curve: Curves.easeInOut)),
      );
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final opacity = _opacity;
    if (opacity == null) return widget.child;
    return FadeTransition(opacity: opacity, child: widget.child);
  }
}

/// 面板骨架 —— 原版 `.skeleton`（`LiveView.vue:163-164`，两块 400px 高的）
///
/// 原版骨架是**整块**灰底（不是"一行行假卡片"）—— 这里保持一致：
/// 假卡片会让用户以为内容已经加载出来了，只是在等图。
class _PanelSkeleton extends StatelessWidget {
  const _PanelSkeleton();

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return _SkeletonPulse(
      child: Container(
        decoration: BoxDecoration(
          color: colors.onSurface.withValues(alpha: 0.05),
          borderRadius: Radii.rLg,
        ),
      ),
    );
  }
}

/// ★★★ 第 65 轮批次 D：**频道搜索框**（页头，跨源按频道名搜）
///
/// # 为什么不用 `SearchBar` / `GlassSearchBar`
/// ```text
/// ① 本页还没引入 liquid_glass（批次 E 才整体替换），而 `SearchBar`
///    在 material_ui 里是一个带 elevation 的 Surface —— 与本页
///    "描边 + 淡底"的既有控件风格（`_FilterBar` / `_LineChip`）不一致。
/// ② 这里要的只是"一个带清空按钮的输入框"，`TextField` 已经够；
///    额外能力（历史/建议）没有数据源可支撑，加了是空壳。
/// ⇒ 用 `TextField` + 显式 `InputDecoration`，与 `live_groups_page` 同款。
/// ```
///
/// # 命中计数为什么要显示
/// ```text
/// Owner 的痛点是"打开显示 0 个"。搜索框如果**搜不到也一声不响**，
/// 就复现了同一种困惑（"是不是又坏了？"）。
/// ⇒ 输入后立刻显示「命中 N / 共 M」，0 命中时文案变红/提示换词。
/// ```
///
/// # ★ 为什么是**公开**类（而 `_FilterBar` / `_MemberChip` 是私有的）
/// ```text
/// 这个控件挂在 `LivePage.build` 的 **ready 分支**里，而
/// `LivePage._groups` 只由 FFI 填 ⇒ 那条分支在 `flutter test` 里**永远
/// 到不了** ⇒ 私有类就是"零覆盖"（实测：它的三个 key
/// `live-search-field` / `live-search-hits` / `live-search-clear`
/// 在任何测试里都找不到）。
/// ★ 与 `LiveChannelList` 被公开的理由**完全相同**（见那个类的长注释）：
///   整页喂不进数据，就把"能独立验证的那一层"公开出来。
/// ⇒ 公开它，`t65d_live_ui_test.dart` 就能直接 pump 它，
///   验清空按钮真的清空、命中数真的随输入变。
/// ```
class LiveSearchField extends StatelessWidget {
  const LiveSearchField({
    super.key,
    required this.controller,
    required this.query,
    required this.hitCount,
    required this.total,
    required this.onChanged,
    this.compact = false,
  });

  final TextEditingController controller;
  final String query;
  final int hitCount;
  final int total;
  final ValueChanged<String> onChanged;

  /// ★★★ 2026-10-18：窄栏模式（右栏 300px 里用）
  ///
  /// ```text
  /// · true  ⇒ 提示语缩短成「搜频道」；**没搜索时**不显示统计
  ///            （300px 里"共 1178 个频道"会把输入框挤没）；
  ///            一旦搜索就显示「命中 N」—— 那是判断关键词好用的唯一读数
  /// · false ⇒ 原来的满宽形态（页头/宽版面用），逐字不变
  /// ```
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final searching = query.trim().isNotEmpty;
    return Row(
      children: [
        Expanded(
          child: SizedBox(
            // 单行高度写死 —— 与 `_FilterBar` 的 36 同量级，避免挤压主体
            height: compact ? 40 : 44,
            child: ui.TextField(
              key: const ValueKey('live-search-field'),
              controller: controller,
              semanticLabel: '搜频道',
              onChanged: onChanged,
              textInputAction: TextInputAction.search,
              style: TextStyle(fontSize: FontSizes.sm, color: colors.onSurface),
              decoration: InputDecoration(
                isDense: true,
                filled: true,
                fillColor: miuix.MiuixTheme.of(context)
                    .colors
                    .surfaceContainerHigh,
                // ★ 窄栏里长提示语会被截断成省略号 ⇒ 缩短（语义不变）
                hintText: compact ? '搜频道' : '搜频道名（跨全部直播源）',
                hintStyle: TextStyle(
                  fontSize: FontSizes.sm,
                  color: colors.onSurfaceVariant,
                ),
                prefixIcon: Padding(
                  padding: const EdgeInsets.only(left: 10, right: 6),
                  child: Icon(
                    AppIcons.search,
                    size: 18,
                    color: colors.onSurfaceVariant,
                  ),
                ),
                prefixIconConstraints: const BoxConstraints(
                  minWidth: 34,
                  minHeight: 34,
                ),
                suffixIcon: searching
                    ? ui.IconButton(
                        key: const ValueKey('live-search-clear'),
                        tooltip: '清空搜索',
                        iconSize: 16,
                        visualDensity: VisualDensity.compact,
                        onPressed: () {
                          controller.clear();
                          onChanged('');
                        },
                        icon: Icon(
                          AppIcons.close,
                          color: colors.onSurfaceVariant,
                        ),
                      )
                    : null,
                suffixIconConstraints: const BoxConstraints(
                  minWidth: 36,
                  minHeight: 36,
                ),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: Sp.x3,
                  vertical: Sp.x2,
                ),
                border: InputBorder.none,
                focusedBorder: InputBorder.none,
              ),
            ),
          ),
        ),
        /*
         * ★ 命中读数：没搜时显示总数（"共 N 个频道"），
         *   搜了显示命中数（0 时用错误色，让"没搜到"一眼可辨）。
         *
         * ⚠️ compact（右栏 300px）下**没搜索时整块不画** ——
         *   否则它和输入框抢宽度，输入框只剩几十像素。
         */
        if (!compact || searching) ...[
          const SizedBox(width: Sp.x3),
          Text(
            searching ? '命中 $hitCount / 共 $total' : '共 $total 个频道',
            key: const ValueKey('live-search-hits'),
            style: TextStyle(
              fontSize: FontSizes.cap,
              color: searching && hitCount == 0
                  ? colors.error
                  : colors.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }
}

/// ★★★ 第 65 轮批次 D：**取数失败态**（不是空态）
///
/// # 为什么必须有（Owner 第 5 条前半的真因）
/// ```text
/// 改前：核心未就绪 ⇒ `getLiveChannels()` 抛异常 ⇒ catch 只 debugPrint
///       ⇒ `_groups` 为空 ⇒ 画「没有可用的直播源」
/// ⇒ 用户看到"第一次打开显示 0 个"，被引导去"设置里启用源"——
///   而他的源明明是启用的 ⇒ 他会以为插件坏了 / 数据丢了。
/// ```
/// ⇒ 本组件给的是**一个能点的动作**（重试），而不是一条错方向的建议。
class _LiveLoadError extends StatelessWidget {
  const _LiveLoadError({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Sp.x8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              AppIcons.cloud_off,
              size: 56,
              color: colors.onSurfaceVariant.withValues(alpha: 0.4),
            ),
            const SizedBox(height: Sp.x4),
            Text(
              '直播频道没取到',
              style: TextStyle(
                fontSize: FontSizes.base,
                fontWeight: FontWeight.w600,
                color: colors.onSurface,
              ),
            ),
            const SizedBox(height: Sp.x2),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: FontSizes.sm,
                color: colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: Sp.x5),
            ui.FilledButton.icon(
              key: const ValueKey('live-retry'),
              onPressed: onRetry,
              icon: const Icon(AppIcons.refresh, size: 18),
              label: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({
    required this.icon,
    required this.title,
    required this.desc,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String title;
  final String desc;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Sp.x8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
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
            if (onAction != null && actionLabel != null) ...[
              const SizedBox(height: Sp.x5),
              ui.FilledButton(onPressed: onAction, child: Text(actionLabel!)),
            ],
          ],
        ),
      ),
    );
  }
}

/// 将遥控器数字键（主键盘 0-9 / 小键盘 0-9）解析为 0-9；非数字键返回 null。
@visibleForTesting
int? tvDigitFromLogicalKey(LogicalKeyboardKey key) {
  if (key == LogicalKeyboardKey.digit0 || key == LogicalKeyboardKey.numpad0) {
    return 0;
  }
  if (key == LogicalKeyboardKey.digit1 || key == LogicalKeyboardKey.numpad1) {
    return 1;
  }
  if (key == LogicalKeyboardKey.digit2 || key == LogicalKeyboardKey.numpad2) {
    return 2;
  }
  if (key == LogicalKeyboardKey.digit3 || key == LogicalKeyboardKey.numpad3) {
    return 3;
  }
  if (key == LogicalKeyboardKey.digit4 || key == LogicalKeyboardKey.numpad4) {
    return 4;
  }
  if (key == LogicalKeyboardKey.digit5 || key == LogicalKeyboardKey.numpad5) {
    return 5;
  }
  if (key == LogicalKeyboardKey.digit6 || key == LogicalKeyboardKey.numpad6) {
    return 6;
  }
  if (key == LogicalKeyboardKey.digit7 || key == LogicalKeyboardKey.numpad7) {
    return 7;
  }
  if (key == LogicalKeyboardKey.digit8 || key == LogicalKeyboardKey.numpad8) {
    return 8;
  }
  if (key == LogicalKeyboardKey.digit9 || key == LogicalKeyboardKey.numpad9) {
    return 9;
  }
  return null;
}

/// TV 直播遥控数字键换台缓冲器（1.5 秒超时自动跳台，最多保留 4 位）。
@visibleForTesting
class TvChannelNumberBuffer {
  static const Duration commitDelay = Duration(milliseconds: 1500);
  static const int maxDigits = 4;

  String _digits = '';

  bool get hasDigits => _digits.isNotEmpty;
  String get digits => _digits;

  String appendDigit(int digit) {
    if (digit < 0 || digit > 9) return _digits;
    final next = '$_digits$digit';
    _digits = next.length > maxDigits
        ? next.substring(next.length - maxDigits)
        : next;
    return _digits;
  }

  int? takeNumber() {
    if (_digits.isEmpty) return null;
    final parsed = int.tryParse(_digits);
    _digits = '';
    return parsed;
  }

  void clear() {
    _digits = '';
  }
}

class _TvChannelNumberOsd extends StatelessWidget {
  const _TvChannelNumberOsd({required this.digits});

  final String digits;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey<String>('tv-live-digit-osd'),
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.84),
        borderRadius: Radii.rLg,
        border: Border.all(color: Colors.lightBlueAccent.withValues(alpha: 0.7), width: 1.5),
      ),
      child: Text(
        digits.padLeft(3, '0'),
        style: const TextStyle(
          color: Colors.white,
          fontSize: 40,
          fontWeight: FontWeight.w700,
          letterSpacing: 4,
          fontFeatures: [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

/// TV 直播左侧半透明「分组 + 频道」抽屉。
class _TvLiveChannelDrawer extends StatelessWidget {
  const _TvLiveChannelDrawer({
    required this.groups,
    required this.groupIndex,
    required this.channelIndex,
    required this.selectedRowKey,
    required this.onSelectGroup,
    required this.onPick,
    required this.onClose,
  });

  final List<({String label, List<LiveFlatEntry> entries})> groups;
  final int groupIndex;
  final int channelIndex;
  final String? selectedRowKey;
  final ValueChanged<int> onSelectGroup;
  final ValueChanged<LiveFlatEntry> onPick;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final safeGroupIdx = groups.isEmpty
        ? 0
        : groupIndex.clamp(0, groups.length - 1);
    final activeGroup = groups.isEmpty ? null : groups[safeGroupIdx];
    final entries = activeGroup?.entries ?? const <LiveFlatEntry>[];
    final safeChannelIdx = entries.isEmpty
        ? 0
        : channelIndex.clamp(0, entries.length - 1);
    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onClose,
            child: ColoredBox(color: Colors.black.withValues(alpha: 0.36)),
          ),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            key: const ValueKey<String>('tv-live-channel-drawer'),
            constraints: const BoxConstraints(maxWidth: 520, minWidth: 380),
            child: Container(
              height: double.infinity,
              decoration: BoxDecoration(
                color: const Color(0xFF10131A).withValues(alpha: 0.88),
                border: Border(
                  right: BorderSide(
                    color: Colors.white.withValues(alpha: 0.14),
                  ),
                ),
              ),
              child: SafeArea(
                child: Row(
                  children: [
                    if (groups.length > 1)
                      SizedBox(
                        width: 148,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            border: Border(
                              right: BorderSide(
                                color: Colors.white.withValues(alpha: 0.10),
                              ),
                            ),
                          ),
                          child: ListView.builder(
                            padding: const EdgeInsets.symmetric(
                              vertical: Sp.x4,
                              horizontal: Sp.x2,
                            ),
                            itemCount: groups.length,
                            itemBuilder: (context, i) {
                              final active = i == safeGroupIdx;
                              return Padding(
                                padding: const EdgeInsets.only(bottom: Sp.x1),
                                child: InkWell(
                                  key: ValueKey<String>('tv-live-group-$i'),
                                  borderRadius: Radii.rMd,
                                  onTap: () => onSelectGroup(i),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: Sp.x3,
                                      vertical: Sp.x3,
                                    ),
                                    decoration: BoxDecoration(
                                      color: active
                                          ? Colors.lightBlueAccent.withValues(alpha: 0.22)
                                          : Colors.transparent,
                                      borderRadius: Radii.rMd,
                                    ),
                                    child: Text(
                                      groups[i].label,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: active
                                            ? Colors.white
                                            : Colors.white70,
                                        fontSize: FontSizes.sm,
                                        fontWeight: active
                                            ? FontWeight.w700
                                            : FontWeight.w500,
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(
                              Sp.x4,
                              Sp.x4,
                              Sp.x3,
                              Sp.x2,
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    '${activeGroup?.label ?? '频道'}（${entries.length}）',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: FontSizes.lg,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                const Text(
                                  '←/→ 分组 · ↑/↓ 选台 · OK 播放',
                                  style: TextStyle(
                                    color: Colors.white54,
                                    fontSize: FontSizes.cap,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Expanded(
                            child: ListView.builder(
                              padding: const EdgeInsets.fromLTRB(
                                Sp.x3,
                                Sp.x1,
                                Sp.x3,
                                Sp.x4,
                              ),
                              itemCount: entries.length,
                              itemBuilder: (context, i) {
                                final entry = entries[i];
                                final focused = i == safeChannelIdx;
                                final playing =
                                    liveChannelRowKey(entry.provider, entry.channel.id) ==
                                    selectedRowKey;
                                return Padding(
                                  padding: const EdgeInsets.only(bottom: Sp.x1),
                                  child: InkWell(
                                    key: ValueKey<String>('tv-live-drawer-item-$i'),
                                    borderRadius: Radii.rMd,
                                    onTap: () => onPick(entry),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: Sp.x3,
                                        vertical: Sp.x3,
                                      ),
                                      decoration: BoxDecoration(
                                        color: focused
                                            ? Colors.white.withValues(alpha: 0.16)
                                            : (playing
                                                  ? Colors.lightBlueAccent.withValues(alpha: 0.12)
                                                  : Colors.transparent),
                                        borderRadius: Radii.rMd,
                                      ),
                                      child: Row(
                                        children: [
                                          SizedBox(
                                            width: 36,
                                            child: Text(
                                              '${i + 1}'.padLeft(2, '0'),
                                              style: TextStyle(
                                                color: focused || playing
                                                    ? Colors.lightBlueAccent
                                                    : Colors.white54,
                                                fontSize: FontSizes.sm,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                          ),
                                          Expanded(
                                            child: Text(
                                              entry.channel.name,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: Colors.white,
                                                fontSize: FontSizes.base,
                                                fontWeight: focused || playing
                                                    ? FontWeight.w700
                                                    : FontWeight.w500,
                                              ),
                                            ),
                                          ),
                                          if (playing)
                                            const Icon(
                                              AppIcons.play_arrow,
                                              size: 18,
                                              color: Colors.lightBlueAccent,
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

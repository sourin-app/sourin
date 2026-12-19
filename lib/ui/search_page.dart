// ═══════════════════════════════════════════════════════════════════════
//  搜索页 —— 对齐原版 SearchView.vue（400 行）
// ═══════════════════════════════════════════════════════════════════════
//
// 跨 Provider 聚合搜索。
//
// # 关键设计：**错误隔离**
//
// 单个源失败不影响其他源的结果，且失败的源会明确列在下方
//（而非静默消失）。
//
// # ★★★ 流式搜索（Owner 的要求，2026-09-19）
//
// 原版注释：
// > 搜索页面,不应该等待所有源一起搜索完毕再显示出来,
// > **搜索结束一个就显示一个**,后面的往里面 push 就行了
//
// ```text
// 改之前:  [等 25 个源全部跑完，可能十几秒] → 一次性显示全部
// 改之后:  [0.5 秒] 出现第 1 个源的结果 → 用户已经能点了
//          [1.3 秒] 又冒出 3 个
//          [2.1 秒] 再 5 个 …
// ```
//
// # ★★ 三个容易写错的点（原版都踩过）
//
// ## ① 新搜索必须**取消**上一次
//
// 原版注释：
// > 用户连续改关键词时，旧的那次还在跑 —— 不取消的话旧结果会
// > **混进新结果里**（"幽灵结果"）。
//
// ## ② 立刻清空旧结果，而不是等第一个源回来再清
//
// 原版注释：
// > 否则用户改了关键词后，会先看到**旧关键词的结果**挂在那里，
// > 几秒后才被替换 —— 看起来像"搜索没生效"。
//
// ## ③ 骨架屏只在「一个源都还没回来」时显示
//
// 原版注释：
// > 改之前是无条件「只要还在搜就盖住全部结果」。
// > 但流式搜索下，**第一个源回来后就应该能看到内容**，
// > 如果骨架还盖着，用户仍然要等全部跑完才看得见 —— 白改了。
// > 所以条件收紧成：**正在搜 且 目前一个结果都没有**。

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;

import 'widgets/miuix_controls.dart' as ui;

import '../core/device.dart';
import '../core/ffi.dart';
import '../core/provider_display.dart';
import '../core/ui_prefs.dart';
import '../core/sourin_api.dart';
import '../core/source_discovery.dart';
import '../core/media_badge_formatter.dart';
import '../core/source_health.dart';
import '../core/source_origin_display.dart';
import '../core/title_match.dart';
import '../core/work_search_cache.dart';
// 聚合源的 id 与「子站清单」FFI 契约的唯一所有者都在 home_page（不许在这里再写一遍字面量）
import 'home_page.dart' show kTvboxAggregateId, TvboxAggChannelApi;
import 'open_detail.dart';
import 'remote_bridge.dart';
import 'tokens.dart';
import 'tv/tv_search_keyboard.dart';
import 'widgets/fade_in_sliver.dart';
import 'widgets/poster_card.dart';
import 'widgets/shelf_tabs.dart';
import 'widgets/settings_kit.dart';
import 'widgets/sourin_scroll_behavior.dart';
import 'widgets/source_origin_badge.dart';
import 'widgets/source_pan_badge.dart';
import 'widgets/work_source_detail_page.dart' show SearchHit;
import '../design/icons/app_icons.dart';

export 'widgets/work_source_detail_page.dart' show SearchHit;

/// 一个命中源的结果组：(provider 标识, 源显示名, 该源返回的条目)
///
/// ★ 提成 typedef 是为了让**排序判据**能作为参数传递并被单独测试，
///   而不是把 record 字面量散落在 build 与回调里。
typedef SearchHitGroup = ({
  String provider,
  String name,
  List<MediaItem> items,
});

/// ★★ 按**匹配度**给整组排序（task-73 的核心判据）
///
/// # 判据
/// ```text
/// 组的分数 = 组内**最高**分（`bestTitleScore`）
/// 降序；**同分保持到达顺序**（稳定排序）
/// ```
///
/// # 为什么用组内最高分而不是平均分
///
/// 一个源返回 30 条时通常只有 1~2 条是用户要的，取平均会让
/// 「准确命中了 1 条、其余是噪声」的这种**最准的源**排到后面。
/// 详见 `lib/core/title_match.dart` 的 `bestTitleScore`。
///
/// # 为什么排序判据要提成**顶层函数**
///
/// `_hits` 的重排在 widget 测试里没有 FFI 就走不到（见 `debugBeginSearch`），
/// 而排序规则本身是纯逻辑 ⇒ 提出来可以直接喂输入断言输出。
/// ★ 但**只有这个函数被测是不够的**（那是"测了个没人用的东西"）——
///   所以另有 `debugFeedHit` 让真 widget 树走**同一条代码路径**
///   （`_addHit`），用 `tester.getRect` 读坐标断言渲染顺序。
MediaItem? _bestItemInGroup(String keyword, SearchHitGroup group) {
  MediaItem? bestItem;
  var bestScore = -1.0;
  for (final item in group.items) {
    final score = titleSimilarity(keyword, item.title);
    if (score > bestScore) {
      bestScore = score;
      bestItem = item;
    }
  }
  return bestItem;
}

List<String?> _groupQualityHints(
  String keyword,
  SearchHitGroup group, {
  MediaItem? bestItem,
}) {
  final target = bestItem ?? _bestItemInGroup(keyword, group);
  return <String?>[
    if (target != null) target.note,
    if (target != null) ...target.badges,
  ];
}

List<SearchHitGroup> rankHitGroups(
  String keyword,
  List<SearchHitGroup> groups,
) {
  final byTitle = stableRankDesc(groups, (g) => bestTitleScore(keyword, g.items));
  final indexed = byTitle.indexed.toList();
  indexed.sort((a, b) {
    final scoreCmp = bestTitleScore(
      keyword,
      b.$2.items,
    ).compareTo(bestTitleScore(keyword, a.$2.items));
    if (scoreCmp != 0) return scoreCmp;
    final keyA = _groupProvider(a.$2.provider, a.$2.items) ?? a.$2.provider;
    final keyB = _groupProvider(b.$2.provider, b.$2.items) ?? b.$2.provider;
    final bestA = _bestItemInGroup(keyword, a.$2);
    final bestB = _bestItemInGroup(keyword, b.$2);
    final qualityCmp = SourceQualityCache.compareRankedSource(
      a: keyA,
      b: keyB,
      providerA: a.$2.provider,
      providerB: b.$2.provider,
      mediaIdA: bestA?.id,
      mediaIdB: bestB?.id,
      hintsA: _groupQualityHints(keyword, a.$2, bestItem: bestA),
      hintsB: _groupQualityHints(keyword, b.$2, bestItem: bestB),
      webOnlyA: isWebOnlySourceHint(a.$2.name),
      webOnlyB: isWebOnlySourceHint(b.$2.name),
      unprobedPanShareA: sourcePanLabel(providerId: keyA) != null,
      unprobedPanShareB: sourcePanLabel(providerId: keyB) != null,
    );
    if (qualityCmp != 0) return qualityCmp;
    return a.$1.compareTo(b.$1);
  });
  return [for (final item in indexed) item.$2];
}

/// 从聚合条目的 id 里取出**子站 id**
///
/// # 形状（Rust `tvbox_aggregate.rs` 的 `wrap_item` 定的）
/// ```text
/// "<聚合id>:<子站id>::<子站原始 id>"   →  返回 "<子站id>"
/// 例：tvbox_agg:csp-4k-zhinan::https://…  →  csp-4k-zhinan
/// ```
/// 认不出来（没有 `:` 或没有 `::`）⇒ `null`，由调用方兜底成"不分组的原样一组"。
String? aggregateChildOf(String id) {
  final i = id.indexOf(':');
  if (i < 0) return null;
  final rest = id.substring(i + 1);
  final j = rest.indexOf('::');
  if (j <= 0) return null;
  return rest.substring(0, j);
}

/// Search splits aggregate hits by child, but the switch dialog can mix them.
/// A badge describes the entire group, never just the first matching item.
String? _groupProvider(String provider, List<MediaItem> items) {
  if (provider != kTvboxAggregateId) return provider;
  String? child;
  for (final item in items) {
    if (!item.id.startsWith('$kTvboxAggregateId:')) return null;
    final id = aggregateChildOf(item.id);
    if (id == null || (child != null && child != id)) return null;
    child = id;
  }
  return child;
}

String? sourceGroupPanLabel(String provider, List<MediaItem> items) =>
    sourcePanLabel(providerId: _groupProvider(provider, items));

Widget? sourceGroupPanBadge(
  String provider,
  List<MediaItem> items, {
  double gap = 4,
}) {
  final id = _groupProvider(provider, items);
  if (id == null) return null;
  Widget? badge() {
    final label = sourcePanLabel(providerId: id);
    if (label == null) return null;
    final badge = SourcePanBadge(label: label);
    return gap == 0
        ? badge
        : Padding(padding: EdgeInsets.only(right: gap), child: badge);
  }

  if (!id.startsWith('github-')) return badge();
  return ValueListenableBuilder<DiscoverySnapshot?>(
    valueListenable: SourceDiscoveryService.current,
    builder: (_, _, _) => badge() ?? const SizedBox.shrink(),
  );
}

Widget? sourceGroupOriginBadge(
  String provider,
  List<MediaItem> items, {
  double leftGap = Sp.x2,
  double topGap = 0,
  double? maxWidth,
}) {
  final id = _groupProvider(provider, items);
  if (id == null || id.trim().isEmpty) return null;
  return ValueListenableBuilder<int>(
    valueListenable: SourceOriginRegistry.revision,
    builder: (context, _, _) {
      if (SourceOriginRegistry.originsOf(id).isEmpty) {
        return const SizedBox.shrink();
      }
      final badge = SourceOriginBadge.forProvider(
        id,
        compact: true,
        maxWidth: maxWidth,
      );
      if (leftGap == 0 && topGap == 0) return badge;
      return Padding(
        padding: EdgeInsets.only(left: leftGap, top: topGap),
        child: badge,
      );
    },
  );
}

/// 把一个 `hit` 事件拆成**按源分组**的若干组
///
/// # ★★★ 2026-10-28（Owner：原版搜「老舅」几十条、按源分组，我们做不到）
/// ```text
/// 非聚合源：一组（与改前一致）。
/// 聚合源（`tvbox_agg`）：它的 items 是**十几个子站拼起来的**，
///   而流式搜索是按 **provider** 分组的 ⇒ 改前全部条目挤在
///   「TVBox 聚合」一个组里 —— 用户看不出哪条来自哪个站，
///   也没法像原版那样"左边一排源、每组几条"。
/// ⇒ 按条目 id 里的子站前缀拆开，组标题用子站名
///   （名字来自 `tvbox_agg_channels`；拿不到就退回子站 id —— 不画空标题）。
/// ```
///
/// ⚠️ **不许丢条目**：拆分前后 `items` 总数必须相等（`None` 兜底组也保留全部）。
///   `split_preserves_every_item` 守这条 —— 丢一条就是"搜索结果变少"的静默 bug。
List<SearchHitGroup> splitAggregateHit(
  SearchStreamEvent ev, {
  Map<String, String> channelNames = const <String, String>{},
}) {
  final single = <SearchHitGroup>[
    (provider: ev.provider, name: ev.providerName, items: ev.items),
  ];
  // 非聚合源 / 空结果 ⇒ 保持改前行为（空结果也要留组标题，见 `_addHit` 注释）
  if (ev.provider != kTvboxAggregateId || ev.items.isEmpty) return single;

  final order = <String>[];
  final buckets = <String, List<MediaItem>>{};
  for (final it in ev.items) {
    final key = aggregateChildOf(it.id) ?? '';
    final bucket = buckets[key];
    if (bucket == null) {
      order.add(key);
      buckets[key] = <MediaItem>[it];
    } else {
      bucket.add(it);
    }
  }
  // 一个都没拆出来 ⇒ 原样一组（不许产出空列表把结果吞掉）
  if (order.length == 1 && order.first == '') return single;

  return [
    for (final k in order)
      (
        provider: ev.provider,
        name: k.isEmpty
            ? ev.providerName
            : (channelNames[k] ?? k), // ★ 名字缺失退回 id，绝不画空标题
        items: buckets[k]!,
      ),
  ];
}

/// 搜索页
class SearchPage extends StatefulWidget {
  const SearchPage({
    super.key,
    this.onOpenDetail,
    this.onOpenAggregatedWork,
    this.isTv = false,
  });

  /// 点结果卡片 → 详情页
  ///
  /// ⚠️ 与首页一致：**必须跳详情页**而非直接开播放器，
  ///    否则多集内容无法选集、多源内容无法换源。
  final void Function(String provider, String id)? onOpenDetail;

  /// 点「按作品聚合」卡片 → 影视详情页（携带已命中的全部聚合源直接选源与选集）。
  final void Function(MediaItem item, List<SearchHit> initialHits)?
      onOpenAggregatedWork;

  final bool isTv;

  @override
  State<SearchPage> createState() => SearchPageState();
}

class SearchPageState extends State<SearchPage> {
  /*
   * ══════════════════════════════════════════════════════════════════════
   * ★★★ 第 66 轮轨道 F / L2：搜索页的内容区上限 + 搜索框上限
   * ══════════════════════════════════════════════════════════════════════
   *
   * # Owner 的原话（本轮投诉）
   * > 所有内容都在左边，右边全空
   * > 输入框太丑，什么都没有
   *
   * # 取证（`.probe/probe_tests/zz_t66_l1*.dart`，真渲染树实测）
   * ```text
   * 视口 800  ⇒ 搜索框 w=620   右空 117
   * 视口 1920 ⇒ 搜索框 w=1740  右空 117   ← 一条 1740px 的长条
   * 视口 2560 ⇒ 搜索框 w=2380  右空 117   ← 一条 2380px 的长条
   * ```
   * ⇒ 输入框**跟着窗口无限拉伸**，文字全挤在左端 ⇒ 正是"丑"的主因。
   *
   * # 为什么这个常量写在**本页**，而不是复用 `tokens.dart:684`
   * ```text
   * tokens.dart 那个 `Layout.contentMaxWidth = 1440` 自己的文档明写：
   *   「生产代码已不再引用本常量…不要在当代代码里引用它」
   * （它保留只是为留下原版数值。2026-10-04 Owner 要求"两侧占满"后废弃）
   * ⇒ 引用它会与该文档冲突；而**改**它更不行（会动 20+ 调用点，
   *   且等于撤销 Owner 那次决定）。
   * ⇒ 在本页新建一个页面内常量：**值同 1440，语义是本页自己的**。
   * ```
   *
   * # 为什么是 1440（这个数**不是**我拍的）
   * ```text
   * 它来自原版 CSS 的 `--content-max-w: 1440px`（见 tokens.dart:679 的出处说明），
   * 是这套设计语言原本就有的"内容带"宽度。我沿用它，不再另造数字。
   * ```
   */
  static const double _kContentMaxWidth = 1440;

  /// ★ 2026-11-01：左栏源切换的两个常量
  ///
  /// ```text
  /// · _kSourceRailWidth      左栏玻璃卡宽度（224 ≈ 一行"源名+条数"的舒适宽）
  /// · _kSourceRailBreakpoint 内容带 ≥ 720px 走左右分栏；更窄走顶部 chips
  ///   （720 与文件头注释里"窄屏 640 断点"同档位再放宽一档 —— chips 在
  ///    640 以下会横向挤爆；分栏在 720 以下会把结果区压到不可读）
  /// ```
  static const double _kSourceRailWidth = 224;
  static const double _kSourceRailBreakpoint = 720;
  static const double _kTvControlRailWidth = 360;
  static const String _kSearchHistoryPrefKey = 'dsh.search.history';
  static const int _kSearchHistoryLimit = 8;

  /*
   * ══════════════════════════════════════════════════════════════════════
   * ★★★ 为什么**没有**"搜索框独立宽度上限"（第一版有 720，已删）
   * ══════════════════════════════════════════════════════════════════════
   *
   * # 第一版做法（已废弃）
   * ```text
   * 给搜索框单独设 cap = 720，用 Align(center) 居中。
   * 想法是"单行输入框宽到 720 就够了，再宽是空槽"。
   * ```
   *
   * # 实测把它否掉了（`.probe/probe_tests/zz_t66_l2_after_test.dart`）
   * ```text
   * 量"搜索框左缘 − 页头标题左缘"（错位量）：
   *   视口 800  : cap=720 ⇒ 16px  |  cap=960 ⇒ 0    |  满宽 ⇒ 0
   *   视口 1400 : cap=720 ⇒ 316px |  cap=960 ⇒ 196  |  满宽 ⇒ 0
   *   视口 1920 : cap=720 ⇒ 336px |  cap=960 ⇒ 216  |  满宽 ⇒ 0
   *   视口 2560 : cap=720 ⇒ 336px |  cap=960 ⇒ 216  |  满宽 ⇒ 0
   * ```
   * 截图 `.probe/shots/t66/` 第一版产物：页头「搜索」在 x=584，
   * 搜索框在 x=920 —— **错位 336px**，框浮在中间、标题在左边，看着像坏了。
   *
   * # 根因（这条是通用的，不只是本页）
   * ```text
   * 页头标题 / 搜索框 / 结果栅格**共用同一条内容带内边距**
   * （:580-581 / :615 / :1011-1012 / :1064 全调 Layout.contentPaddingOf
   *   或 contentInsetOf）⇒ 它们天然左对齐。
   * 而"框自己居中"意味着框的左缘 = 内容带左缘 + (内容带宽 − cap)/2
   * ⇒ 只要 cap < 内容带宽，就**必然**与左对齐的页头错位。
   * ⇒ 这不是"720 太小"，是"自己居中"与"左基线对齐"二者不可兼得。
   * ```
   *
   * # 结论
   * ```text
   * 搜索框吃满内容带（不设独立 cap）⇒ 与页头、与结果栅格三者一条基线。
   * "框会不会太宽"由 `_kContentMaxWidth = 1440` 统一约束，
   * 不需要、也不应该再给单行输入框设第二个上限。
   * ```
   */

  final _controller = TextEditingController();
  final _focusNode = FocusNode();

  void focusInput() {
    if (mounted && _focusNode.canRequestFocus) _focusNode.requestFocus();
  }

  /// 「文本是否为空」的上一次取值（[_onSearchChanged] 的重建闸门用）
  ///
  /// ★ task-3 IME：清空按钮的可见性、搜索按钮的可用性都只依赖
  ///   `_controller.text` **是否为空**这一点 —— 状态没翻转就不需要重建。
  ///   初始 controller 为空 ⇒ `true`。
  bool _wasEmpty = true;

  /// onChanged 的重建闸门：只在「文本是否为空」**翻转**时才 setState
  ///
  /// # 改之前的真缺陷（task-3，Owner 现场反馈「连续输入中文会失效」）
  /// ```text
  /// 原来是 onChanged: (_) => setState(() {}) —— IME 组合期（拼音串还没上屏）
  /// 的**每一次组合更新**都会触发 onChanged ⇒ 全页 setState。本页的搜索框住在
  /// SliverPersistentHeader 里，delegate.shouldRebuild 因 child 每次都是新实例
  /// 而恒为 true ⇒ 组合期内**每一帧**都在重建页头 delegate + 结果栅格。
  /// ```
  ///
  /// # 为什么改成"空/非空翻转才重建"是**行为等价**的
  /// ```text
  /// build 里依赖 _controller.text 的只有两处：清空按钮（text.isNotEmpty 才画）
  /// 与搜索按钮（text.trim().isEmpty 才禁用）—— 都只看"是否为空"。
  /// 组合期文本从非空到非空的更新，两处的取值都不变 ⇒ 不重建是等价的。
  /// （搜索按钮还依赖 _searching，但那几处本来就有自己的 setState。）
  /// ```
  void _onSearchChanged() {
    final empty = _controller.text.isEmpty;
    if (empty != _wasEmpty) {
      setState(() => _wasEmpty = empty);
    }
  }

  /// 搜索框那层 `Container` 的 GlobalKey
  ///
  /// ★ task-74：搜索框现在住在 `SliverPersistentHeader` 里，而
  ///   `SliverPersistentHeaderDelegate.build()` 在**滚动过程中会被反复调用**
  ///   （`shrinkOffset` 每帧都在变），每次都返回一棵新子树。
  ///
  ///   没有显式 key 时，Flutter 靠 runtimeType 相同 + 位置稳定复用 Element
  ///   —— `TextField` 内部的 `EditableTextState`（光标、选区、输入法组合态）
  ///   **通常**能保住。这里是把这个身份**显式化**，不再依赖"通常"。
  ///
  ///   ⚠️ 诚实说明：我**没有**在本次改动里复现出"不加 key 就丢状态"的现场。
  ///   加它的依据是本仓库已有的同款真实事故
  ///   （`lib/ui/home_page.dart:752-769`：`SliverPersistentHeader` 里
  ///     `SourceBar` 的 `ScrollController` 被重建 ⇒ 用户滚到第 10 个源，
  ///     一滚动全跳回第 1 个），代价为零而收益是消除一类隐患。
  final _searchBoxKey = GlobalKey();

  bool _searching = false;
  bool _searched = false;

  /// 命中的源：(provider, providerName, items)
  ///
  /// ★ 顺序 = **匹配度降序**（不是到达顺序）—— 见 `rankHitGroups`。
  List<SearchHitGroup> _hits = [];

  /// 左栏选中的源：null = 「全部」，非空 = 仅看该源的结果。
  String? _selectedSource;

  /// 「全部」视角下的展示模式：默认按作品聚合，可切换回按源分组。
  SearchViewMode _viewMode = SearchViewMode.byWork;

  /// 「全部」视角下的内容类型筛选：区分影视正片与视频/音乐（UGC/音乐合集/短视频）。
  SearchContentKind _contentKind = SearchContentKind.all;

  /// 本次搜索期间收集的归一化标题 → 去重有效封面池（跨源兜底复用）。
  final Map<String, List<String>> _searchCoverPool = <String, List<String>>{};

  /// 当前视角是否走「按作品聚合」网格。
  bool get _isAggregatedWorkView =>
      _selectedSource == null && _viewMode == SearchViewMode.byWork;

  /// 左栏/筛选生效后真正渲染的结果组
  List<SearchHitGroup> get _visibleHits => _selectedSource == null
      ? _hits
      : _hits.where((h) => h.name == _selectedSource).toList(growable: false);

  /// 窄屏文字标签只需名称和数量；宽屏直接使用命中组保留子源身份。
  ///
  /// 每行 = (源显示名, 该源条数)；顺序跟随 `_hits`（匹配度降序）。
  /// 失败源不进左栏（它们在 `_SkippedList` 有专门的去处，两处不重复）。
  List<({String name, int count})>? get _sourceRailData => _hits.isEmpty
      ? null
      : [for (final h in _hits) (name: h.name, count: h.items.length)];

  /// 被跳过的源：(provider, reason)
  List<({String provider, String name, String reason})> _skipped = [];

  /// 已搜完的源数（用于"已搜 12/25 个源"的进度提示）
  ///
  /// 流式搜索下，用户能实时看到"还在搜，已经搜了 12 个"，
  /// 而不是干等一个转圈 —— 这是流畅感的关键。
  int _settled = 0;
  int _totalProviders = 0;
  int _enabledSourceCount = 0;
  bool _providerLoading = true;
  bool _providerLoadFailed = false;

  /// 当前这次搜索的关键词
  ///
  /// ★ task-73 ⑤：排序判据是 `titleSimilarity(keyword, item.title)`，
  ///   所以关键词必须能到达**处理事件的代码**（`_addHit`）。
  ///   它原来是 `_doSearch()` 的**局部变量** —— 局部变量到不了那里。
  ///
  /// ⚠️ 为什么**不能**改在渲染时才排序：
  ///   用户改了关键词后，**上一次搜索的延迟结果仍会到达**
  ///   （`_cancelCurrent()` 实际取消不掉 —— `_currentToken` 从来没被
  ///     赋成真实 token，见 `_doSearch` 的说明）。
  ///   若在渲染时排序，那些旧结果会被**新关键词**打分 —— 顺序更乱。
  ///   ⇒ 一律在**收到事件的那一刻**用**当时那个关键词**算分并固化。
  String _lastKeyword = '';

  /// 聚合源子站 id → 显示名（"全部"里按源分组时的组标题）
  ///
  /// ★ 来自 `tvbox_agg_channels`（**sync、零网络**，只读 registry + 配置）。
  ///   读不到 ⇒ 组标题退回子站 id —— 分组本身不依赖它（那只看条目 id 前缀）。
  Map<String, String> _aggChannelNames = const <String, String>{};

  /// ★ 测试注入口（**生产恒 null**）：子站清单的替身
  ///
  /// `flutter test` 里没有核心 DLL ⇒ 真实命令必然抛异常 ⇒ 组标题会退回子站 id，
  /// 于是"按源分组且标题是**子站名**"这条在测试里永远验不到（假绿）。
  /// 本仓既有同款先例：`debugTvboxAggregateFetcher`、`debugAggChannelHomeFetcher`。
  @visibleForTesting
  static Future<Map<String, String>> Function()? debugAggChannelNamesFetcher;

  static Future<void> Function(String, bool Function(SearchStreamEvent))?
  _debugSearchStreamRunner;

  @visibleForTesting
  static Future<void> Function(String, bool Function(SearchStreamEvent))?
  get debugSearchStreamRunner => _debugSearchStreamRunner;

  @visibleForTesting
  static set debugSearchStreamRunner(
    Future<void> Function(String, bool Function(SearchStreamEvent))? value,
  ) {
    _debugSearchStreamRunner = value;
    if (value == null) WorkSearchCache.clear(removeDisk: false);
  }

  @visibleForTesting
  static Future<RemoteStatus> Function()? debugTvRemoteStatusLoader;

  // Track last consumed push event by instance identity so lazy-mounted
  // SearchPage consumes the initial push without replaying across rebuilds.
  static RemoteSearchPushEvent? _lastConsumedSearchPush;

  int _providerEpoch = 0;
  RemoteStatus? _tvRemoteStatus;
  bool _tvRemoteLoading = false;
  List<String> _searchHistory = const <String>[];

  bool get _isTvMode => widget.isTv || Device.isTv;
  int _searchEpoch = 0;
  Set<String>? _enabledProviderIds;
  Map<String, String> _providerNames = const {};
  Set<String> _unavailableProviderIds = const {};
  String? _sourceFingerprint;
  DateTime? _cachedAt;
  bool _forceRefreshNext = false;
  Future<void>? _providerLoad;

  static Future<Map<String, String>> _fetchAggChannelNames() async {
    final f = debugAggChannelNamesFetcher;
    if (f != null) return f();
    final p = await TvboxAggChannelApi.channelsReal();
    // ⚠️ 名字为空 ⇒ 用 id 兜底（`AggChannel.fromJson` 已经这样做了，这里再过一遍
    //   是为了"契约万一变了"也不画空标题）
    return {
      for (final c in p.channels)
        c.id: chineseSourceNameFor(c.name.isEmpty ? c.id : c.name, providerId: c.id),
    };
  }

  Future<void> _loadAggChannelNames() async {
    final epoch = _providerEpoch;
    try {
      final m = await _fetchAggChannelNames();
      if (mounted && epoch == _providerEpoch) {
        // Only incoming hits consume these names; their own update renders them.
        _aggChannelNames = m;
      }
    } catch (e) {
      debugPrint('[SEARCH] 子站名清单读取失败（组标题退回子站 id，不影响结果）: $e');
    }
  }

  /// 当前这次搜索的 token（用于取消）
  ///
  /// ⚠️ 用户连续改关键词时，旧的那次还在跑 ——
  ///    不取消的话旧结果会**混进新结果里**（"幽灵结果"）。
  int? _currentToken;

  @override
  void initState() {
    super.initState();
    final pendingPush = RemoteBridgeEvents.searchPush.value;
    RemoteBridgeEvents.searchPush.addListener(_onRemoteSearchPush);
    _searchHistory = _loadSearchHistory();
    _providerLoad = _loadProviderCount();
    // ★ 聚合源"按源分组"的组标题（零网络命令；失败只退回子站 id）
    _loadAggChannelNames();
    unawaited(SourceOriginRegistry.refresh());
    if (_isTvMode) {
      unawaited(_loadTvRemoteStatus());
    }
    if (pendingPush != null && !identical(pendingPush, _lastConsumedSearchPush)) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _onRemoteSearchPush());
    }
  }

  @override
  void didUpdateWidget(covariant SearchPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.isTv &&
        _isTvMode &&
        _tvRemoteStatus == null &&
        !_tvRemoteLoading) {
      unawaited(_loadTvRemoteStatus());
    }
  }

  @override
  void dispose() {
    // 离开页面时取消 —— 别让搜索在后台白跑
    RemoteBridgeEvents.searchPush.removeListener(_onRemoteSearchPush);
    _cancelCurrent();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  List<String> _loadSearchHistory() {
    final raw = UiPrefs.get(_kSearchHistoryPrefKey);
    if (raw == null || raw.trim().isEmpty) return const <String>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const <String>[];
      return decoded
          .whereType<String>()
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .take(_kSearchHistoryLimit)
          .toList(growable: false);
    } catch (_) {
      return const <String>[];
    }
  }

  void _recordSearchHistory(String keyword) {
    final kw = keyword.trim();
    if (kw.isEmpty) return;
    final next = <String>[
      kw,
      for (final item in _searchHistory)
        if (item != kw) item,
    ].take(_kSearchHistoryLimit).toList(growable: false);
    _searchHistory = next;
    UiPrefs.set(_kSearchHistoryPrefKey, jsonEncode(next));
  }

  Future<void> _loadTvRemoteStatus() async {
    if (_tvRemoteLoading) return;
    if (mounted) {
      setState(() => _tvRemoteLoading = true);
    }
    final loader = debugTvRemoteStatusLoader ?? SourinApi.remoteStatus;
    RemoteStatus? resolved;
    try {
      resolved = await loader();
    } catch (_) {
      resolved = null;
    }
    if (!mounted) return;
    setState(() {
      _tvRemoteStatus = resolved;
      _tvRemoteLoading = false;
    });
  }

  void _setKeywordText(String text) {
    _controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _wasEmpty = text.isEmpty;
    if (mounted) {
      setState(() {});
    }
  }

  void _appendTvChar(String ch) {
    _setKeywordText('${_controller.text}$ch');
  }

  void _backspaceTvChar() {
    final text = _controller.text;
    if (text.isEmpty) return;
    final runes = text.runes.toList();
    if (runes.isEmpty) return;
    runes.removeLast();
    _setKeywordText(String.fromCharCodes(runes));
  }

  void _selectTvQuickKeyword(String kw) {
    final trimmed = kw.trim();
    if (trimmed.isEmpty) return;
    _setKeywordText(trimmed);
    unawaited(_doSearch());
  }

  void _onRemoteSearchPush() {
    if (!mounted) return;
    final event = RemoteBridgeEvents.searchPush.value;
    if (event == null || identical(event, _lastConsumedSearchPush)) return;
    final kw = event.keyword.trim();
    if (kw.isEmpty) return;
    _lastConsumedSearchPush = event;
    _setKeywordText(kw);
    unawaited(_doSearch());
  }

  Future<void> _loadProviderCount() async {
    final epoch = _providerEpoch;
    try {
      final providers = await SourinApi.listProviders();
      final enabled = providers
          .where((p) => p.enabled)
          .toList(growable: false);
      // Aggregate children search independently; the fan-out entry is not an
      // additional target. Read capabilities rather than guessing from names.
      final sources = enabled.where((p) => p.id != kTvboxAggregateId);
      final searchableCount = sources.where((p) => p.capabilities.search).length;
      if (mounted && epoch == _providerEpoch) {
        // Membership must refresh even when the displayed count is unchanged.
        _enabledProviderIds = enabled.map((p) => p.id).toSet();
        _sourceFingerprint = WorkSearchCache.computeSourceFingerprint(providers);
        _providerNames = {
          for (final p in enabled)
            p.id: chineseSourceNameFor(p.name, providerId: p.id),
        };
        _unavailableProviderIds = {
          for (final p in enabled)
            if (!p.working) p.id,
        };
        if (_totalProviders != searchableCount ||
            _enabledSourceCount != sources.length ||
            _providerLoading || _providerLoadFailed) {
          setState(() {
            _totalProviders = searchableCount;
            _enabledSourceCount = sources.length;
            _providerLoading = false;
            _providerLoadFailed = false;
          });
        }
      }
    } catch (e) {
      debugPrint('[SEARCH] 取源数失败: $e');
      if (mounted && epoch == _providerEpoch) {
        setState(() {
          _providerLoading = false;
          _providerLoadFailed = true;
        });
      }
    }
  }

  void _cancelCurrent() {
    // Returning false from the next stream event cancels native work; the
    // epoch also rejects late events/completions when no native token exists.
    _searchEpoch++;
    final t = _currentToken;
    if (t != null) {
      SourinCore.cancelStream(t);
      _currentToken = null;
    }
  }

  /// Refresh source metadata and invalidate results after a source preference
  /// changes. Keep the input so the user can repeat the same search.
  Future<void> providersChanged() async {
    if (!mounted) return;
    WorkSearchCache.invalidateForProvidersChanged();
    _cancelCurrent();
    _providerEpoch++;
    setState(() {
      _hits = [];
      _skipped = [];
      _selectedSource = null;
      _contentKind = SearchContentKind.all;
      _searchCoverPool.clear();
      _aggChannelNames = const {};
      _searching = false;
      _searched = false;
      _settled = 0;
      _lastKeyword = '';
      _cachedAt = null;
      _sourceFingerprint = null;
      _forceRefreshNext = false;
      _enabledProviderIds = const {};
      _providerNames = const {};
      _unavailableProviderIds = const {};
      _totalProviders = 0;
      _enabledSourceCount = 0;
      _providerLoading = true;
      _providerLoadFailed = false;
    });
    _providerLoad = _loadProviderCount();
    await Future.wait([_providerLoad!, _loadAggChannelNames()]);
  }

  Future<void> _refreshSearch() {
    _forceRefreshNext = true;
    return _doSearch();
  }

  Future<void> _doSearch() async {
    final kw = _controller.text.trim();
    if (kw.isEmpty) return;
    final sameCachedKeyword =
        _cachedAt != null &&
        WorkSearchCache.normalizeKey(_lastKeyword) ==
            WorkSearchCache.normalizeKey(kw);
    final forceRefresh = _forceRefreshNext || sameCachedKeyword;
    _forceRefreshNext = false;
    final providerEpoch = _providerEpoch;
    await _providerLoad;
    if (!mounted ||
        providerEpoch != _providerEpoch ||
        _providerLoadFailed ||
        _totalProviders == 0) {
      return;
    }

    // ★ 取消上一次（否则旧源的延迟结果会追加到新列表里）
    _cancelCurrent();

    final epoch = _searchEpoch;
    final sourceFingerprint = _sourceFingerprint;
    final sourceRevision = WorkSearchCache.sourceRevision;

    setState(() {
      _searching = true;
      _searched = true;
      _settled = 0;
      _cachedAt = null;
      /*
       * ⚠️ 这里**立刻清空**结果，而不是等第一个源回来再清。
       *    否则用户改了关键词后，会先看到**旧关键词的结果**挂在那里，
       *    几秒后才被替换 —— 看起来像"搜索没生效"。
       */
      _hits = [];
      _skipped = [];
      // ★ 换词 ⇒ 旧词的选中源对新词无意义，回到「全部」
      _selectedSource = null;
      _contentKind = SearchContentKind.all;
      _searchCoverPool.clear();
      // ★ 事件的打分基准 —— 必须在清空结果的同时定下来
      _lastKeyword = kw;
      _recordSearchHistory(kw);
    });

    try {
      if (_enabledProviderIds?.isEmpty ?? true) {
        setState(() => _searching = false);
        return;
      }
      if (!forceRefresh && sourceFingerprint != null) {
        final cached = await WorkSearchCache.get(
          kw,
          sourceFingerprint: sourceFingerprint,
        );
        if (!mounted || epoch != _searchEpoch) return;
        if (cached != null) {
          for (final ev in cached.events) {
            if (!mounted || epoch != _searchEpoch) return;
            _addHit(kw, ev);
          }
          if (mounted && epoch == _searchEpoch) {
            setState(() {
              _cachedAt = cached.cachedAt;
              _searching = false;
              _currentToken = null;
            });
          }
          return;
        }
      }
      final runSearch = debugSearchStreamRunner ?? SourinApi.searchAllStream;
      final collector = SearchCacheWriteCollector();
      var aborted = false;
      var completedNormally = false;
      await runSearch(kw, (ev) {
        if (!mounted || epoch != _searchEpoch) return false;

        if (ev.kind == SearchEventKind.error) {
          aborted = true;
        } else {
          collector.record(ev);
        }

        switch (ev.kind) {
          case SearchEventKind.hit:
            /*
             * ★ 每搜到一个源就追加 —— 这就是"搜完一个显示一个"的实现点
             *
             * ★ task-73：追加之后**按匹配度重排**（见 `_addHit`）。
             *
             * ⚠️ 关键词传的是**闭包捕获的 kw**，不是 `_lastKeyword` ——
             *    上一次搜索的延迟结果到达时，必须用**它自己那次**的
             *    关键词打分，否则会被新关键词错误地重排。
             */
            _addHit(kw, ev);

          case SearchEventKind.miss:
            setState(() {
              /*
               * ⚠️ reason 为空 = 搜到了但没结果，**不算"跳过"**
               *
               * 原版：`if (r.reason) { ... }`
               * 把"没结果"也列进"未能返回结果"会让用户以为源坏了。
               */
              _addSkipped(ev);
              _settled++;
            });

          case SearchEventKind.done:
          case SearchEventKind.error:
            // 这两个由 callStream 内部处理，不会走到这里
            break;
        }
        return true;
      });

      if (!aborted && mounted && epoch == _searchEpoch) {
        completedNormally = true;
      }
      if (completedNormally &&
          sourceFingerprint != null &&
          collector.shouldCache(cancelled: false)) {
        WorkSearchCache.put(
          kw,
          collector.hitEvents,
          sourceFingerprint: sourceFingerprint,
          expectedSourceRevision: sourceRevision,
        );
      }

      if (mounted && epoch == _searchEpoch) {
        setState(() {
          _searching = false;
          _currentToken = null;
        });
      }
    } catch (e) {
      debugPrint('[SEARCH] 搜索失败: $e');
      if (mounted && epoch == _searchEpoch) {
        setState(() {
          _searching = false;
          _currentToken = null;
        });
      }
    }
  }

  /// 收到**一个源**的命中结果：追加 + 按匹配度重排
  ///
  /// # ★★ 流式回填 vs 排序的取舍（task-73 ③ —— 这是**明确的**产品决策）
  ///
  /// ```text
  /// 选的是：**保留流式回填，并在每次回填后重排**
  ///
  /// 理由：流式是 Owner 2026-09-19 亲自提的要求（见文件头 L12-23 的原话）——
  ///       "搜索结束一个就显示一个"，实测首个结果 0.25 秒就到，
  ///       而非流式版要干等 37 秒。**为了排序而放弃流式是明显的倒退。**
  ///
  /// 代价（如实说明，不掩盖）：先到的组可能被后到的更匹配的组**挤下去**，
  ///       所以用户在搜索过程中会看到结果列表重排。
  ///
  /// 为什么这个代价可接受：
  ///   · 用户明确要求"匹配度高的排上面"——重排正是他要的效果
  ///   · 重排只发生在**新结果到达**时（不是每帧），一个源只触发一次
  ///   · 同分组用稳定排序 ⇒ 不会出现"两个同分的结果来回换位"的抖动
  ///   · 搜索通常在 1~3 秒内结束，之后顺序就稳定了
  ///
  /// ❌ 已考虑并否决的方案：先缓冲、等全部源返回再排序显示
  ///      （那会退回"干等 37 秒"的体验，Owner 已经为此提过一次意见）
  /// ```
  ///
  /// ⚠️ 用「新列表」而不是 `_hits.add(...)` —— 后者在某些情况下
  ///    不会触发重建（列表引用没变）。
  void _addHit(String keyword, SearchStreamEvent ev) {
    if (_enabledProviderIds != null &&
        !_enabledProviderIds!.contains(ev.provider))
      return;
    setState(() {
      /*
       * ★★★ 2026-10-28：聚合源的事件要**先按子站拆开**再加进 `_hits`。
       * ```text
       * 改前：一个聚合事件 = 一个组 ⇒ 十几个子站的条目挤在「TVBox 聚合」下，
       *       与 Owner 要的"像原版那样按源分组"不符（他数的是每组几条）。
       * 拆开与排序都走真代码：`splitAggregateHit`（纯函数，有门禁）→ `rankHitGroups`。
       * ```
       */
      final groups = splitAggregateHit(ev, channelNames: _aggChannelNames);
      _recordCovers(groups);
      _hits = rankHitGroups(keyword, [
        ..._hits,
        for (final g in groups)
          (
            provider: g.provider,
            name: chineseSourceNameFor(
              g.name,
              providerId: g.provider == kTvboxAggregateId ? null : g.provider,
            ),
            items: rankItemsByTitleDesc(keyword, g.items),
          ),
      ]);
      _settled++;
    });
  }

  /// ★ 测试注入口（`@visibleForTesting`）：等于真实链路里
  /// `_doSearch()` 开头那段 setState 的效果（清空 + 记录关键词 + 进入结果态）。
  @visibleForTesting
  void debugBeginSearch(String keyword) {
    setState(() {
      _searching = true;
      _searched = true;
      _settled = 0;
      _hits = [];
      _skipped = [];
      _selectedSource = null; // ★ 与 _doSearch 同一复位（换词回「全部」）
      _contentKind = SearchContentKind.all;
      _searchCoverPool.clear();
      _lastKeyword = keyword;
    });
  }

  /// ★ 测试注入口：喂一个 `hit` 事件 —— 走的是**真实那条代码路径**
  /// （`_addHit`），不是测试里另写一份排序。
  @visibleForTesting
  void debugFeedHit(SearchStreamEvent ev) => _addHit(_lastKeyword, ev);

  /// ★ 测试注入口：喂一条"该源失败/被跳过"事件 ⇒ 写进 `_skipped`
  ///
  /// # 为什么必须有它（门禁缺口的实证）
  /// ```text
  /// `debugFeedHit` → `_addHit` **只碰 `_hits`**，从来不写 `_skipped`
  /// ⇒ 在测试里喂 `failed(...)` 只会建出一个**空组**（组标题照样显示源名），
  ///   `_SkippedList`（`源名 · 原因` 那段）**从未被任何门禁执行过**：
  ///     ① 把 `'· ${s.reason}'` 换成固定串 ⇒ 测试仍绿
  ///     ② 整段删掉 `for (final s in skipped)` ⇒ 测试仍绿
  ///   这是"门禁看着绿、其实没覆盖"的又一例。
  /// ```
  /// ⚠️ 写入逻辑与真实流回调**同一份**（见上方 `case SearchEventKind.hit` 那段）：
  ///    reason 为空 = 搜到了但没结果，**不算"跳过"**。
  @visibleForTesting
  void debugFeedSkipped(SearchStreamEvent ev) {
    final reason = ev.reason;
    if (reason == null || reason.isEmpty) return;
    setState(() {
      _addSkipped(ev);
      _settled++;
    });
  }

  void _addSkipped(SearchStreamEvent event) {
    final reason = event.reason;
    if (reason == null || reason.isEmpty) return;
    final name = event.providerName.trim().isNotEmpty
        ? event.providerName
        : _providerNames[event.provider] ?? '';
    _skipped = [
      ..._skipped,
      (
        provider: event.provider,
        name: name,
        reason: _unavailableProviderIds.contains(event.provider)
            ? '源已声明不可用，可在设置中查看原因或更新配置'
            : SourceFailure.fromError(
                SourinCoreException(reason, event.errorKind ?? 'other'),
              ).safeSummary,
      ),
    ];
  }

  /// ★ 测试注入口：等于 `_loadProviderCount()` **成功**时的效果。
  ///
  /// # 为什么单独开一个口子（而不是塞进 `debugBeginSearch`）
  ///
  /// 因为 `build` 里的分支顺序是：
  /// ```
  ///   if (_totalProviders == 0)       ← 先判这个
  ///     『当前没有支持搜索的内容源』
  ///   else if (_searching && _hits.isEmpty)
  ///     骨架
  ///   else if (_searched) … 结果 …
  /// ```
  /// ⇒ `_totalProviders == 0` 会**挡住整个结果区**：
  ///    一个源明明回来了、`_hits` 里也真有数据，
  ///    界面上却还是那句"没有支持搜索的内容源"。
  ///
  /// ⚠️ 而 `flutter test` 里 `listProviders()` 必然抛异常（无核心 DLL）⇒
  ///    `_totalProviders` 恒为 0 ⇒ 结果区**永远不渲染** ⇒
  ///    所有"顺序"断言都会退化成对空树的断言（铁律 149）。
  ///
  /// ⇒ 这个口子只补**环境前置条件**，不改任何渲染逻辑；
  ///    与 `debugBeginSearch` 各对应真实链路里的一段（`_doSearch` / `_loadProviderCount`）。
  @visibleForTesting
  void debugSetProviderCount(int n) {
    setState(() {
      _totalProviders = n;
      _enabledSourceCount = n;
      _providerLoading = false;
      _providerLoadFailed = false;
    });
  }

  /// ★ 测试注入口：模拟**流结束**（真实链路里 `_doSearch` 的 try 结束分支，见 :394-400）
  ///
  /// # 为什么必须有它（而不是把断言放宽）
  /// ```text
  /// 界面上「没有找到相关内容」只在 `_totalResults == 0 && !_searching` 时渲染；
  /// 而 `_searching` 只由**流结束**置 false。没有这个口子时，门禁只能断言
  /// "空结果不白屏"（空态文案 or 进度行）—— 那比"必须是空态文案"弱一档。
  /// ⇒ 补这一段环境前置条件，**不改任何渲染逻辑**（生产从不调用）。
  /// ```
  @visibleForTesting
  void debugEndSearch() {
    setState(() {
      _searching = false;
      _currentToken = null;
    });
  }

  void _recordCovers(Iterable<SearchHitGroup> groups) {
    for (final group in groups) {
      for (final item in group.items) {
        final cover = WorkCoverCache.firstNonEmpty([item.cover]);
        if (cover == null) continue;
        final colon = item.id.indexOf(':');
        final provider = colon > 0 ? item.id.substring(0, colon) : group.provider;
        final rawId = colon > 0 ? item.id.substring(colon + 1) : item.id;
        WorkCoverCache.remember(
          provider: provider,
          id: rawId,
          title: item.title,
          cover: cover,
        );
        final normKey = normalizeSearchWorkTitle(item.title);
        if (normKey.isEmpty) continue;
        final bucket = _searchCoverPool.putIfAbsent(normKey, () => <String>[]);
        if (!bucket.contains(cover)) {
          bucket.add(cover);
        }
      }
    }
  }

  ({String? cover, List<String> fallbacks}) _resolveItemCovers(MediaItem item) {
    final seen = <String>{};
    final ordered = <String>[];
    void addCandidate(String? raw) {
      final clean = WorkCoverCache.firstNonEmpty([raw]);
      if (clean != null && seen.add(clean)) {
        ordered.add(clean);
      }
    }

    addCandidate(item.cover);
    final normKey = normalizeSearchWorkTitle(item.title);
    if (normKey.isNotEmpty) {
      final pool = _searchCoverPool[normKey];
      if (pool != null) {
        for (final url in pool) {
          addCandidate(url);
        }
      }
    }
    final colon = item.id.indexOf(':');
    final provider = colon > 0 ? item.id.substring(0, colon) : null;
    final rawId = colon > 0 ? item.id.substring(colon + 1) : item.id;
    addCandidate(
      WorkCoverCache.lookup(provider: provider, id: rawId, title: item.title),
    );
    if (ordered.isEmpty) {
      return (cover: null, fallbacks: const <String>[]);
    }
    return (
      cover: ordered.first,
      fallbacks: ordered.length > 1
          ? List<String>.unmodifiable(ordered.sublist(1))
          : const <String>[],
    );
  }

  void _clear() {
    _cancelCurrent();
    setState(() {
      _controller.clear();
      _wasEmpty = true; // ★ 与闸门的缓存同步，否则下一次输入的首字翻转会被漏掉
      _hits = [];
      _skipped = [];
      _selectedSource = null; // ★ 清空 ⇒ 回「全部」
      _contentKind = SearchContentKind.all;
      _searchCoverPool.clear();
      _searched = false;
      _searching = false;
      _settled = 0;
      _lastKeyword = '';
      _cachedAt = null;
      _forceRefreshNext = false;
    });
  }

  void _openAggregatedWork(AggregatedSearchWork work) {
    final primary = work.primaryItem;
    final resolvedCover = WorkCoverCache.firstNonEmpty([
      work.cover,
      ...work.fallbackCovers,
      primary.cover,
      _resolveItemCovers(primary).cover,
    ]);
    final colon = primary.id.indexOf(':');
    final primaryProvider = colon > 0
        ? primary.id.substring(0, colon)
        : work.primaryProvider;
    final primaryRawId =
        colon > 0 ? primary.id.substring(colon + 1) : primary.id;
    if (resolvedCover != null) {
      WorkCoverCache.remember(
        provider: primaryProvider,
        id: primaryRawId,
        title: primary.title,
        cover: resolvedCover,
      );
    }
    for (final hit in work.hits) {
      final hitCover = WorkCoverCache.firstNonEmpty([
        hit.item.cover,
        resolvedCover,
      ]);
      if (hitCover == null) continue;
      final idx = hit.item.id.indexOf(':');
      final hp = idx > 0 ? hit.item.id.substring(0, idx) : hit.provider;
      final hid = idx > 0 ? hit.item.id.substring(idx + 1) : hit.item.id;
      WorkCoverCache.remember(
        provider: hp,
        id: hid,
        title: hit.item.title,
        cover: hitCover,
      );
    }
    final handler = widget.onOpenAggregatedWork;
    if (handler != null) {
      final representative =
          resolvedCover != null && (primary.cover?.trim().isEmpty ?? true)
              ? MediaItem(
                  id: primary.id,
                  title: primary.title,
                  cover: resolvedCover,
                  note: primary.note,
                  year: primary.year,
                  category: primary.category,
                  badges: primary.badges,
                  provider: primary.provider ?? work.primaryProvider,
                )
              : primary;
      handler(representative, work.hits);
      return;
    }
    _open(primary, cover: resolvedCover);
  }

  void _open(MediaItem item, {String? cover}) {
    final i = item.id.indexOf(':');
    if (i < 0) return;
    final provider = item.id.substring(0, i);
    final id = item.id.substring(i + 1);
    final resolvedCover = WorkCoverCache.firstNonEmpty([
      cover,
      item.cover,
      _resolveItemCovers(item).cover,
    ]);
    if (resolvedCover != null) {
      WorkCoverCache.remember(
        provider: provider,
        id: id,
        title: item.title,
        cover: resolvedCover,
      );
    }
    widget.onOpenDetail?.openWork(provider, id, item.title);
  }

  int get _totalResults => _hits.fold(0, (n, h) => n + h.items.length);

  List<SearchHitGroup> _filterHitGroupsByKind(
    List<SearchHitGroup> groups,
    SearchContentKind kind,
  ) {
    if (kind == SearchContentKind.all) return groups;
    final out = <SearchHitGroup>[];
    for (final group in groups) {
      final matched = <MediaItem>[
        for (final item in group.items)
          if (classifySearchEntryKind(
                provider: group.provider,
                sourceName: group.name,
                item: item,
              ) ==
              kind)
            item,
      ];
      if (matched.isNotEmpty) {
        out.add((provider: group.provider, name: group.name, items: matched));
      }
    }
    return out;
  }

  List<Widget> _buildResultSlivers(
    BuildContext context, {
    required List<AggregatedSearchWork> aggregatedWorks,
    required bool isNarrow,
    required bool showSourceChips,
  }) {
    final filmTvCount = aggregatedWorks
        .where((w) => w.contentKind == SearchContentKind.filmTv)
        .length;
    final videoMusicCount = aggregatedWorks
        .where((w) => w.contentKind == SearchContentKind.videoMusic)
        .length;
    final showContentKindFilter =
        _selectedSource == null && videoMusicCount > 0;
    final effectiveKind =
        showContentKindFilter ? _contentKind : SearchContentKind.all;
    final filteredWorks = effectiveKind == SearchContentKind.all
        ? aggregatedWorks
        : aggregatedWorks
              .where((w) => w.contentKind == effectiveKind)
              .toList(growable: false);
    final filteredGroups = _selectedSource != null
        ? _visibleHits
        : _filterHitGroupsByKind(_visibleHits, effectiveKind);
    final summarySourceCount = _selectedSource != null
        ? _visibleHits.length
        : (effectiveKind == SearchContentKind.all
              ? _hits.length
              : filteredGroups.length);
    final summaryTotalResults = _selectedSource != null
        ? _totalResults
        : (effectiveKind == SearchContentKind.all
              ? _totalResults
              : filteredGroups.fold(0, (n, h) => n + h.items.length));
    return [
      if (showSourceChips && (_hits.length > 1 || _selectedSource != null)) ...[
        SliverToBoxAdapter(
          child: _SourceChips(
            key: const Key('search-source-chips'),
            selected: _selectedSource,
            sources: _sourceRailData ?? const [],
            onSelect: (name) => setState(() => _selectedSource = name),
          ),
        ),
        const SliverToBoxAdapter(child: SizedBox(height: Sp.x2)),
      ],
      if (_providerLoading)
        const SliverToBoxAdapter(
          child: EmptyState(
            icon: AppIcons.travel_explore_outlined,
            title: '正在读取内容源',
          ),
        )
      else if (_providerLoadFailed)
        SliverToBoxAdapter(
          child: Column(
            children: [
              const EmptyState(
                icon: AppIcons.travel_explore_outlined,
                title: '内容源读取失败',
                hint: '请重新读取后再试',
                padding: EdgeInsets.symmetric(vertical: Sp.x6),
              ),
              ui.TextButton(
                onPressed: providersChanged,
                child: const Text('重新读取内容源'),
              ),
            ],
          ),
        )
      else if (_totalProviders == 0)
        SliverToBoxAdapter(
          child: EmptyState(
            icon: AppIcons.travel_explore_outlined,
            title: _enabledSourceCount == 0
                ? '尚未启用内容源'
                : '已启用的内容源暂不支持搜索',
            hint: _enabledSourceCount == 0
                ? '在设置中启用或导入支持搜索的内容源'
                : '可在设置中启用其他支持搜索的内容源',
          ),
        )
      else if (_searching && _hits.isEmpty)
        const SliverToBoxAdapter(child: _SearchSkeleton())
      else if (_searched)
        FadeInSliver(
          sliver: SliverMainAxisGroup(
            slivers: [
              if (_totalResults == 0 && !_searching)
                const SliverToBoxAdapter(child: _NoResult())
              else if (_totalResults > 0) ...[
                SliverToBoxAdapter(
                  child: _SearchResultSummaryBar(
                    sourceCount: summarySourceCount,
                    workCount: filteredWorks.length,
                    totalResults: summaryTotalResults,
                    selectedGroup: _selectedSource != null ||
                            (isNarrow && _hits.length == 1)
                        ? _visibleHits.firstOrNull
                        : null,
                    showViewMode: _selectedSource == null,
                    viewMode: _viewMode,
                    onViewModeChanged: (mode) {
                      if (_viewMode != mode) {
                        setState(() => _viewMode = mode);
                      }
                    },
                    showContentKindFilter: showContentKindFilter,
                    contentKind: effectiveKind,
                    allWorkCount: aggregatedWorks.length,
                    filmTvCount: filmTvCount,
                    videoMusicCount: videoMusicCount,
                    onContentKindChanged: (kind) {
                      if (_contentKind != kind) {
                        setState(() => _contentKind = kind);
                      }
                    },
                    cachedAt: _cachedAt,
                    onRefresh: _searching ? null : _refreshSearch,
                  ),
                ),
                if (_isAggregatedWorkView)
                  if (filteredWorks.isEmpty)
                    const SliverToBoxAdapter(child: _NoResult())
                  else
                    _buildAggregatedWorkSliver(
                      context,
                      filteredWorks,
                    )
                else if (effectiveKind == SearchContentKind.all)
                  for (final h in _visibleHits)
                    ..._buildSourceGroupSlivers(
                      context,
                      h,
                      showHeader: _selectedSource == null,
                    )
                else if (filteredGroups.isEmpty)
                  const SliverToBoxAdapter(child: _NoResult())
                else
                  for (final h in filteredGroups)
                    ..._buildSourceGroupSlivers(
                      context,
                      h,
                      showHeader: _selectedSource == null,
                    ),
              ],
              if (_searching)
                SliverToBoxAdapter(
                  child: _SearchProgress(
                    settled: _settled,
                    total: _totalProviders,
                  ),
                ),
            ],
          ),
        )
      else
        const SliverToBoxAdapter(child: _IdleHint()),

      if (_searched && _skipped.isNotEmpty)
        SliverToBoxAdapter(child: _SkippedList(skipped: _skipped)),

      // 底部让位（悬浮底栏盖在所有路由之上，额外留白防遮挡卡片标题）
      SliverToBoxAdapter(
        child: SizedBox(height: Sp.bottomBarInset + Sp.x6),
      ),
    ];
  }

  Widget _buildTvLayout(
    BuildContext context, {
    required List<AggregatedSearchWork> aggregatedWorks,
  }) {
    final colors = Theme.of(context).colorScheme;
    final canSearch =
        !_providerLoading && !_providerLoadFailed && _totalProviders > 0;
    return Padding(
      padding: Layout.sideInsetOf(context),
      child: LayoutBuilder(
        builder: (context, cons) {
          final railWidth = cons.maxWidth >= 900
              ? _kTvControlRailWidth
              : math.max(300.0, math.min(_kTvControlRailWidth, cons.maxWidth * 0.44));
          return Row(
            key: const ValueKey<String>('tv-search-two-column'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: railWidth,
                child: TvSearchKeyboard(
                  keyword: _controller.text,
                  searching: _searching,
                  canSearch: canSearch,
                  onAppendChar: _appendTvChar,
                  onBackspace: _backspaceTvChar,
                  onClear: _clear,
                  onSubmit: _doSearch,
                  onSelectKeyword: _selectTvQuickKeyword,
                  historyKeywords: _searchHistory,
                  remoteStatus: _tvRemoteStatus,
                  remoteLoading: _tvRemoteLoading,
                  onRefreshRemote: () => unawaited(_loadTvRemoteStatus()),
                ),
              ),
              VerticalDivider(
                width: 1,
                thickness: 1,
                color: colors.outlineVariant.withValues(alpha: 0.35),
              ),
              Expanded(
                child: FocusTraversalGroup(
                  policy: ReadingOrderTraversalPolicy(),
                  child: CustomScrollView(
                    key: const ValueKey<String>('search-results-scroll'),
                    clipBehavior: Clip.antiAlias,
                    slivers: [
                      const SliverToBoxAdapter(child: SizedBox(height: Sp.x4)),
                      ..._buildResultSlivers(
                        context,
                        aggregatedWorks: aggregatedWorks,
                        isNarrow: true,
                        showSourceChips: true,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final miuixColors = miuix.MiuixTheme.of(context).colors;
    final aggregatedWorks = (_selectedSource == null && _hits.isNotEmpty)
        ? aggregateSearchHits(
            _lastKeyword,
            _hits,
            coverPool: _searchCoverPool,
          )
        : const <AggregatedSearchWork>[];

    if (_isTvMode) {
      return _buildTvLayout(context, aggregatedWorks: aggregatedWorks);
    }

    return Padding(
      padding: Layout.sideInsetOf(context),
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _kContentMaxWidth),
          child: LayoutBuilder(
            builder: (context, cons) {
              final barHeight = _searchBarHeightOf(context);
              final isNarrow = cons.maxWidth < _kSourceRailBreakpoint;
              final results = CustomScrollView(
                key: const ValueKey<String>('search-results-scroll'),
                clipBehavior: Clip.antiAlias,
                slivers: [
                  // ── 紧凑页头 ──（随内容滚走，尽快在首屏露出搜索结果）
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.only(
                        top: Sp.x3,
                        left: Layout.contentPaddingOf(context),
                        right: Layout.contentPaddingOf(context),
                      ),
                      child: Text(
                        '搜索',
                        key: const ValueKey<String>('search-page-title'),
                        style: TextStyle(
                          fontSize: FontSizes.xl,
                          fontWeight: FontWeights.semibold,
                          color: colors.onSurface,
                          height: 1.25,
                        ),
                      ),
                    ),
                  ),

                  // ── 搜索框 ──（pinned：滚到哪都留在视口顶）
                  SliverPersistentHeader(
                    pinned: true,
                    delegate: _StickySearchBar(
                      minExtent: barHeight,
                      maxExtent: barHeight + _kSearchBarTopGap,
                      background: colors.surface,
                      child: Padding(
                        padding: Layout.contentInsetOf(context),
                        child: TextFieldTapRegion(
                          child: GestureDetector(
                            behavior: HitTestBehavior.translucent,
                            excludeFromSemantics: true,
                            onTap: focusInput,
                            child: miuix.MiuixCard(
                              key: _searchBoxKey,
                              cornerRadius: Radii.lg,
                              colors: miuix.MiuixCardColors(
                                color: miuixColors.surface,
                                contentColor: miuixColors.onSurface,
                              ),
                              insideMargin: const EdgeInsets.symmetric(
                                horizontal: Sp.x3,
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    AppIcons.search,
                                    size: 18,
                                    color: colors.onSurfaceVariant,
                                  ),
                                  const SizedBox(width: Sp.x2),
                                  Expanded(
                                    child: ui.TextField(
                                      controller: _controller,
                                      semanticLabel: '搜索关键词',
                                      focusNode: _focusNode,
                                      cursorColor: colors.primary,
                                      textInputAction: TextInputAction.search,
                                      onSubmitted: (_) => _doSearch(),
                                      onChanged: (_) => _onSearchChanged(),
                                      decoration: InputDecoration(
                                        isDense: true,
                                        hintText: '输入片名、剧名或关键词…',
                                        border: InputBorder.none,
                                        focusedBorder: InputBorder.none,
                                        fillColor: miuixColors.surface,
                                      ),
                                      style: const TextStyle(
                                        fontSize: FontSizes.base,
                                      ),
                                    ),
                                  ),
                                  if (_controller.text.isNotEmpty)
                                    ui.IconButton(
                                      onPressed: _clear,
                                      icon: const Icon(AppIcons.close, size: 16),
                                      tooltip: '清空',
                                    ),
                                  const SizedBox(width: Sp.x1),
                                  SizedBox(
                                    width:
                                        MediaQuery.textScalerOf(context)
                                            .scale(FontSizes.base) *
                                        5,
                                    height: barHeight - 10,
                                    child: ui.FilledButton(
                                      style: ui.FilledButton.styleFrom(
                                        padding: EdgeInsets.zero,
                                      ),
                                      onPressed:
                                          (_searching ||
                                              _providerLoading ||
                                              _providerLoadFailed ||
                                              _totalProviders == 0 ||
                                              _controller.text.trim().isEmpty)
                                          ? null
                                          : _doSearch,
                                      child: Center(
                                        child: Text(
                                          _searching ? '搜索中…' : '搜索',
                                          semanticsLabel:
                                              _searching ? '正在搜索' : '开始搜索',
                                          textAlign: TextAlign.center,
                                          maxLines: 1,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),

                  const SliverToBoxAdapter(child: SizedBox(height: Sp.x3)),

                  ..._buildResultSlivers(
                    context,
                    aggregatedWorks: aggregatedWorks,
                    isNarrow: isNarrow,
                    showSourceChips: isNarrow,
                  ),
                ],
              );
              if (!isNarrow && _hits.isNotEmpty) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(
                        left: Sp.x3,
                        top: Sp.x3,
                      ),
                      child: SizedBox(
                        width: _kSourceRailWidth,
                        child: _SourceRail(
                          key: const ValueKey<String>('search-source-rail'),
                          selected: _selectedSource,
                          sources: _hits,
                          onSelect: (name) =>
                              setState(() => _selectedSource = name),
                        ),
                      ),
                    ),
                    const SizedBox(width: Sp.x2),
                    Expanded(child: results),
                  ],
                );
              }
              return results;
            },
          ),
        ),
      ),
    );
  }

  Widget _buildAggregatedWorkSliver(
    BuildContext context,
    List<AggregatedSearchWork> works,
  ) {
    final inset = Layout.contentInsetOf(context);
    return SliverLayoutBuilder(
      builder: (ctx, constraints) {
        final band = constraints.crossAxisExtent.isFinite
            ? constraints.crossAxisExtent
            : MediaQuery.sizeOf(ctx).width;
        final cols = Layout.columnsForBand(band);
        final cellWidth = Layout.cellWidthFor(band, cols);
        return SliverPadding(
          padding: EdgeInsets.only(
            left: inset.left,
            right: inset.right,
            top: Sp.x2,
            bottom: Sp.x4,
          ),
          sliver: SliverGrid(
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: cols,
              crossAxisSpacing: Layout.gapFor(band),
              mainAxisSpacing: Sp.x5,
              mainAxisExtent: PosterCard.heightOf(
                ctx,
                width: cellWidth,
                hasSubtitle: true,
              ),
            ),
            delegate: SliverChildBuilderDelegate(
              (_, i) {
                final work = works[i];
                return PosterCard(
                  title: work.primaryItem.title,
                  cover: work.cover,
                  fallbackCovers: work.fallbackCovers,
                  badge: work.badge,
                  releaseStatus: work.releaseStatus,
                  subtitle: work.subtitle,
                  width: cellWidth,
                  titleLines: 1,
                  onTap: () => _openAggregatedWork(work),
                );
              },
              childCount: works.length,
            ),
          ),
        );
      },
    );
  }

  List<Widget> _buildSourceGroupSlivers(
    BuildContext context,
    SearchHitGroup group, {
    required bool showHeader,
  }) {
    final colors = Theme.of(context).colorScheme;
    final inset = Layout.contentInsetOf(context);
    return [
      if (showHeader)
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.only(
              bottom: Sp.x3,
              left: inset.left,
              right: inset.right,
            ),
            child: Row(
              children: [
                Container(
                  width: 4,
                  height: 18,
                  decoration: BoxDecoration(
                    color: colors.primary,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(width: Sp.x2),
                if (sourceGroupPanBadge(group.provider, group.items)
                    case final badge?)
                  badge,
                Flexible(
                  child: Text(
                    group.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: FontSizes.lg,
                      fontWeight: FontWeight.w600,
                      color: colors.onSurface,
                    ),
                  ),
                ),
                if (sourceGroupOriginBadge(group.provider, group.items)
                    case final originBadge?)
                  originBadge,
                const SizedBox(width: Sp.x2),
                Text(
                  '${group.items.length} 个结果',
                  style: TextStyle(
                    fontSize: FontSizes.cap,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      SliverLayoutBuilder(
        builder: (ctx, constraints) {
          final band = constraints.crossAxisExtent.isFinite
              ? constraints.crossAxisExtent
              : MediaQuery.sizeOf(ctx).width;
          final cols = Layout.columnsForBand(band);
          final cellWidth = Layout.cellWidthFor(band, cols);
          return SliverPadding(
            padding: EdgeInsets.only(
              left: inset.left,
              right: inset.right,
              top: Sp.x2,
              bottom: showHeader ? Sp.x6 : Sp.x4,
            ),
            sliver: SliverGrid(
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: cols,
                crossAxisSpacing: Layout.gapFor(band),
                mainAxisSpacing: Sp.x5,
                mainAxisExtent: PosterCard.heightOf(
                  ctx,
                  width: cellWidth,
                  hasSubtitle: true,
                ),
              ),
              delegate: SliverChildBuilderDelegate(
                (_, i) {
                  final item = group.items[i];
                  final statusBadge = formatMediaStatusBadge(item);
                  final resolved = _resolveItemCovers(item);
                  return PosterCard(
                    title: item.title,
                    cover: resolved.cover,
                    fallbackCovers: resolved.fallbacks,
                    subtitle: statusBadge == null ? item.note : null,
                    releaseStatus: statusBadge,
                    width: cellWidth,
                    titleLines: 1,
                    onTap: () => _open(item, cover: resolved.cover),
                  );
                },
                childCount: group.items.length,
              ),
            ),
          );
        },
      ),
    ];
  }
}

/// 吸顶搜索框在展开态下相对页头的顶距。
const double _kSearchBarTopGap = Sp.x3;

// ═══════════════════════════════════════════════════════════════════════
//  ★ task-74：搜索框吸顶条
// ═══════════════════════════════════════════════════════════════════════
//
// Owner 原话（m04668）：
// > 搜索页面,搜索框固定在上面,下面内容区域滚动
//
// # 为什么用 `SliverPersistentHeader(pinned: true)` 而不是自己监听滚动偏移
//
// 与 `lib/ui/widgets/settings_sub_page.dart:220-227` 的结论同源（照抄既有惯用法）：
// ```text
// ① Flutter 的**惯用法**（用户说"参考 github 开源项目"）
// ② pinned 的语义就是"滚到哪都留在视口顶" —— 正是用户要的
// ③ 比"监听滚动偏移 + AnimatedPositioned 自己摆"稳：
//    后者要与滚动物理/回弹/焦点滚动打架，本项目已有 `spatial_nav`
//    的 `ensureVisible` 与滚轮互相干扰的前例（task-3）
// ```
// `ListView` 的所有子项是平级的，没有一个能"钉住"；
// `CustomScrollView` 的子项是 sliver，而 `SliverPersistentHeader` 正是
// Flutter 里对应 CSS `position: sticky` 的东西
// （同款改造见 `lib/ui/home_page.dart:565-594` 的源条吸附）。

/// 搜索框吸顶条的**吸顶高度**（= 搜索框自身的高度）
///
/// ★ 实测值，不是估的：探针 `.probe/probe_tests/t75_measure_probe_test.dart`
///   在视口 1400×900 下量得搜索框那个 `Container` 高 **50**
///   —— `TextField` / `FilledButton` 各 48（高度由主题决定）+ 上下各 1px 边框。
///
/// ⚠️ `SliverPersistentHeader` 给子件的是**紧约束**：子件高度不等于 extent
///   就会报 `RenderFlex overflowed`。所以这个数字必须与真实高度一致 ——
///   `test/t75_search_pinned_test.dart` 会渲染整页并滚动，溢出会直接让测试变红。
double _searchBarHeightOf(BuildContext context) => math.max(
  50,
  MediaQuery.textScalerOf(context).scale(FontSizes.base) * 1.4 + Sp.x4,
);

/// 搜索框的吸顶条
class _StickySearchBar extends SliverPersistentHeaderDelegate {
  const _StickySearchBar({
    required this.minExtent,
    required this.maxExtent,
    required this.background,
    required this.child,
  });

  /// 吸顶后的高度（= 搜索框自身高度）
  @override
  final double minExtent;

  /// 未滚动时的展开高度（= 吸顶高度 + [AppMetrics.homeTopPadding]）
  @override
  final double maxExtent;

  /// ★★ pinned 条**必须不透明**
  ///
  /// 它 pinned 在顶部、内容从**它下面**滚过 —— 若透明，
  /// 结果卡片会与搜索框叠在一起。用 `colors.surface`
  /// （与页面底色同源，见 `lib/ui/app_theme.dart:350`：浅色下
  /// `surface = LightTokens.bgBase = #EEF0F6`）。
  ///
  /// ⚠️ 不要拿搜索框**自身**那层
  ///    `surfaceContainerHighest.withValues(alpha: 0.35)` 当条背景：
  ///    那是框内填充（设计的一部分，保留），但它透光 ——
  ///    滚动时内容会从框外那 [AppMetrics.homeTopPadding] 里透出来。
  ///
  /// ⚠️ 也不要用 `FTheme.colors.background` —— forui 的
  ///    `neutral.light.background` 是**纯白 #FFFFFF**，会白叠白
  ///    （见 `lib/ui/app_theme.dart:191-196`）。
  final Color background;

  final Widget child;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    /*
     * `maxExtent - shrinkOffset` 随滚动从 maxExtent 递减到 minExtent；
     * 多出来的那截（= homeTopPadding）通过 padTop 还给子件 ⇒
     * 展开时顶距 20、吸顶后收到 0，且子件**始终**是 minExtent 高。
     *
     * ★ 这与 `settings_sub_page.dart` 的 `_StickyBackBar` 是同一套算法
     *   （那里是"返回条 + 大标题收起"，这里是"搜索框 + 顶距收起"）。
     */
    final h = (maxExtent - shrinkOffset).clamp(minExtent, maxExtent);
    final padTop = ((maxExtent - shrinkOffset) - minExtent).clamp(
      0.0,
      maxExtent - minExtent,
    );
    return Container(
      height: h,
      color: background,
      padding: EdgeInsets.only(top: padTop),
      child: child,
    );
  }

  @override
  bool shouldRebuild(_StickySearchBar old) =>
      old.minExtent != minExtent ||
      old.maxExtent != maxExtent ||
      old.background != background ||
      old.child != child;
}

// ═══════════════════════════════════════════════════════════════════════
//  方案 A：跨源作品聚合（纯逻辑，可直接单测）
// ═══════════════════════════════════════════════════════════════════════

enum SearchViewMode { byWork, bySource }

/// 搜索结果的内容大类：用于在「全部」视角下将影视正片与 UGC/音乐合集/短视频分层筛选。
enum SearchContentKind { all, filmTv, videoMusic }

final _videoMusicSourcePattern = RegExp(
  r'(?:音乐|听海|裤峨|短视频|合集|播客|有声|电台|听歌|相声|小品|儿歌|广场舞|k歌|歌单|曲库|戏曲|评书|ugc|mv|kuwo|kugou|music|short|podcast|radio|audio|fm)',
  caseSensitive: false,
);

/// 仅含短时长（如 1:23 / 0:45 / 12:34）的 note，常见于短视频/音频切片条目。
final _shortDurationOnlyPattern = RegExp(
  r'^(?:0?d|1d|2d|3d|4d|5d):[0-5]d(?:s*|.*)?$',
);

/// 显式 UP 主 / 小号 / 个人作者类的副标题或来源标记。
final _ugcCreatorHintPattern = RegExp(
  r'(?:^|s|·)(?:up主|up[:：s]|作者[:：]|小号|手工|鬼畜|混剪|翻唱|演奏|二创|搬运|剪辑|vlog)',
  caseSensitive: false,
);

/// 判断单条搜索命中是否属于「视频/音乐」（UGC、音乐合集、短视频），其余归为「影视」。
SearchContentKind classifySearchEntryKind({
  required String provider,
  required String sourceName,
  required MediaItem item,
}) {
  final effectiveProvider = _entryAvailabilityKey(provider, item.id);
  final sourceSignal = '$provider $effectiveProvider $sourceName';
  if (_videoMusicSourcePattern.hasMatch(sourceSignal)) {
    return SearchContentKind.videoMusic;
  }
  final category = item.category?.trim() ?? '';
  if (category.isNotEmpty && _videoMusicSourcePattern.hasMatch(category)) {
    return SearchContentKind.videoMusic;
  }
  final note = item.note?.trim() ?? '';
  if (note.isNotEmpty && _shortDurationOnlyPattern.hasMatch(note)) {
    return SearchContentKind.videoMusic;
  }
  if (note.isNotEmpty && _ugcCreatorHintPattern.hasMatch(note)) {
    return SearchContentKind.videoMusic;
  }
  if (_ugcCreatorHintPattern.hasMatch(sourceName)) {
    return SearchContentKind.videoMusic;
  }
  return SearchContentKind.filmTv;
}

final _trailingTagPattern = RegExp(
  r'(?:\s*[\[(（【]\s*(?:(?:19|20)\d{2}|4k|2k|1080p?|720p?|hd|bd|tc|ts|uhd|hdr|超清|高清|蓝光|标清|枪版)\s*[\])）】])+\s*$',
  caseSensitive: false,
);

final _qualityPattern = RegExp(
  r'(?:4K|2K|1080P|720P|UHD|HDR|BD|HD|蓝光|超清|高清)',
  caseSensitive: false,
);

/// 归一化搜索片名用于跨源聚合：先去掉末尾纯画质/年份括号标签，再复用 WorkCoverCache 规范化。
String normalizeSearchWorkTitle(String raw) {
  final stripped = raw.trim().replaceAll(_trailingTagPattern, '').trim();
  final norm = WorkCoverCache.normalizeTitle(stripped);
  if (norm.isNotEmpty) return norm;
  return WorkCoverCache.normalizeTitle(raw);
}

String? _extractQualityBadge(MediaItem item) {
  for (final raw in item.badges) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) continue;
    final m = _qualityPattern.firstMatch(trimmed);
    if (m != null) return m.group(0)!.toUpperCase();
  }
  final note = item.note?.trim() ?? '';
  if (note.isNotEmpty) {
    final m = _qualityPattern.firstMatch(note);
    if (m != null) return m.group(0)!.toUpperCase();
  }
  return null;
}

class AggregatedSearchWork {
  const AggregatedSearchWork({
    required this.normalizedTitle,
    required this.primaryItem,
    required this.primaryProvider,
    required this.primarySourceName,
    required this.cover,
    required this.fallbackCovers,
    required this.sourceCount,
    required this.sourceNames,
    required this.releaseStatus,
    required this.badge,
    required this.subtitle,
    this.contentKind = SearchContentKind.filmTv,
    this.hits = const <SearchHit>[],
  });

  final String normalizedTitle;
  final MediaItem primaryItem;
  final String primaryProvider;
  final String primarySourceName;
  final String? cover;
  final List<String> fallbackCovers;
  final int sourceCount;
  final List<String> sourceNames;
  final String? releaseStatus;
  final String? badge;
  final String? subtitle;
  final SearchContentKind contentKind;
  final List<SearchHit> hits;
}

class _HitEntry {
  const _HitEntry({
    required this.provider,
    required this.sourceName,
    required this.item,
  });

  final String provider;
  final String sourceName;
  final MediaItem item;
}

/// 将多源命中结果按归一化片名聚合为作品列表，优选主条目与跨源封面链。
List<AggregatedSearchWork> aggregateSearchHits(
  String keyword,
  List<SearchHitGroup> groups, {
  Map<String, List<String>> coverPool = const <String, List<String>>{},
}) {
  if (groups.isEmpty) return const <AggregatedSearchWork>[];
  final order = <String>[];
  final buckets = <String, List<_HitEntry>>{};
  for (final group in groups) {
    for (final item in group.items) {
      final norm = normalizeSearchWorkTitle(item.title);
      final key = norm.isEmpty ? 'id:${item.id}' : norm;
      final list = buckets[key];
      final entry = _HitEntry(
        provider: group.provider,
        sourceName: group.name,
        item: item,
      );
      if (list == null) {
        order.add(key);
        buckets[key] = <_HitEntry>[entry];
      } else {
        list.add(entry);
      }
    }
  }

  final totalGroups = groups.length;
  final works = <AggregatedSearchWork>[];
  for (final key in order) {
    final entries = buckets[key]!;
    final rankedEntries = entries.indexed.toList()
      ..sort((a, b) {
        final scoreA = _entryPriorityScore(
          keyword,
          a.$2.item,
          provider: a.$2.provider,
          sourceName: a.$2.sourceName,
        );
        final scoreB = _entryPriorityScore(
          keyword,
          b.$2.item,
          provider: b.$2.provider,
          sourceName: b.$2.sourceName,
        );
        final cmp = scoreB.compareTo(scoreA);
        if (cmp != 0) return cmp;
        final keyA = _entryAvailabilityKey(a.$2.provider, a.$2.item.id);
        final keyB = _entryAvailabilityKey(b.$2.provider, b.$2.item.id);
        final qualityCmp = SourceQualityCache.compareRankedSource(
          a: keyA,
          b: keyB,
          providerA: a.$2.provider,
          providerB: b.$2.provider,
          mediaIdA: a.$2.item.id,
          mediaIdB: b.$2.item.id,
          hintsA: [
            a.$2.item.note,
            ...a.$2.item.badges,
          ],
          hintsB: [
            b.$2.item.note,
            ...b.$2.item.badges,
          ],
          webOnlyA: isWebOnlySourceHint(a.$2.sourceName),
          webOnlyB: isWebOnlySourceHint(b.$2.sourceName),
          unprobedPanShareA: sourcePanLabel(providerId: keyA) != null,
          unprobedPanShareB: sourcePanLabel(providerId: keyB) != null,
        );
        if (qualityCmp != 0) return qualityCmp;
        return a.$1.compareTo(b.$1);
      });
    final sortedEntries = [for (final item in rankedEntries) item.$2];
    final _HitEntry best = sortedEntries.first;

    final seenSources = <String>{};
    final sourceNames = <String>[];
    void addSourceName(String name) {
      final clean = name.trim();
      if (clean.isNotEmpty && seenSources.add(clean)) {
        sourceNames.add(clean);
      }
    }

    addSourceName(best.sourceName);
    for (final e in sortedEntries) {
      addSourceName(e.sourceName);
    }
    final sourceCount = sourceNames.isEmpty ? 1 : sourceNames.length;

    final seenCovers = <String>{};
    final covers = <String>[];
    void addCover(String? raw) {
      final clean = WorkCoverCache.firstNonEmpty([raw]);
      if (clean != null && seenCovers.add(clean)) {
        covers.add(clean);
      }
    }

    addCover(best.item.cover);
    for (final e in entries) {
      addCover(e.item.cover);
    }
    final normTitle = normalizeSearchWorkTitle(best.item.title);
    if (normTitle.isNotEmpty) {
      final pooled = coverPool[normTitle];
      if (pooled != null) {
        for (final url in pooled) {
          addCover(url);
        }
      }
    }
    final colon = best.item.id.indexOf(':');
    final itemProvider = colon > 0
        ? best.item.id.substring(0, colon)
        : best.provider;
    final itemRawId = colon > 0
        ? best.item.id.substring(colon + 1)
        : best.item.id;
    addCover(
      WorkCoverCache.lookup(
        provider: itemProvider,
        id: itemRawId,
        title: best.item.title,
      ),
    );

    String? releaseStatus = formatMediaStatusBadge(best.item);
    if (releaseStatus == null) {
      for (final e in entries) {
        releaseStatus = formatMediaStatusBadge(e.item);
        if (releaseStatus != null) break;
      }
    }

    String? quality = _extractQualityBadge(best.item);
    if (quality == null) {
      for (final e in entries) {
        quality = _extractQualityBadge(e.item);
        if (quality != null) break;
      }
    }

    final badge = sourceCount > 1 ? '$sourceCount 源' : quality;
    final primaryNote = best.item.note?.trim() ?? '';
    String? subtitle;
    if (sourceCount > 1) {
      final summary = quality ??
          (releaseStatus == null &&
                  primaryNote.isNotEmpty &&
                  primaryNote.length <= 16
              ? primaryNote
              : null);
      subtitle = summary == null
          ? '${best.sourceName}等'
          : '${best.sourceName}等 · $summary';
    } else if (releaseStatus == null && primaryNote.isNotEmpty) {
      subtitle = primaryNote;
    } else if (releaseStatus == null || totalGroups > 1) {
      subtitle = best.sourceName;
    } else {
      subtitle = null;
    }

    final seenHitKeys = <String>{};
    final orderedHits = <SearchHit>[];
    void addHitEntry(_HitEntry e) {
      final hitKey = '${e.provider}|${e.item.id}';
      if (!seenHitKeys.add(hitKey)) return;
      orderedHits.add((
        provider: e.provider,
        providerName: e.sourceName,
        item: e.item,
      ));
    }

    addHitEntry(best);
    for (final e in sortedEntries) {
      addHitEntry(e);
    }

    // 只要聚合桶内有任意一个影视正片源命中，就归为「影视」；仅被视频/音乐源命中才归为「视频/音乐」。
    var hasFilmTvHit = false;
    for (final e in entries) {
      if (classifySearchEntryKind(
            provider: e.provider,
            sourceName: e.sourceName,
            item: e.item,
          ) ==
          SearchContentKind.filmTv) {
        hasFilmTvHit = true;
        break;
      }
    }
    final contentKind = hasFilmTvHit
        ? SearchContentKind.filmTv
        : SearchContentKind.videoMusic;

    works.add(
      AggregatedSearchWork(
        normalizedTitle: normTitle,
        primaryItem: best.item,
        primaryProvider: best.provider,
        primarySourceName: best.sourceName,
        cover: covers.isEmpty ? null : covers.first,
        fallbackCovers: covers.length > 1
            ? List<String>.unmodifiable(covers.sublist(1))
            : const <String>[],
        sourceCount: sourceCount,
        sourceNames: List<String>.unmodifiable(sourceNames),
        releaseStatus: releaseStatus,
        badge: badge,
        subtitle: subtitle,
        contentKind: contentKind,
        hits: List<SearchHit>.unmodifiable(orderedHits),
      ),
    );
  }

  // 「全部」视角按作品排序：
  // 1) 多源影视正片 > 单源影视 > 视频/音乐（避免单源音乐合集/短视频挤占第一排）
  // 2) 同大类内仍严格按标题匹配度降序，同分保持到达顺序（稳定排序）。
  final ranked = works.indexed.toList()
    ..sort((a, b) {
      final kindRankA = a.$2.contentKind == SearchContentKind.filmTv ? 0 : 1;
      final kindRankB = b.$2.contentKind == SearchContentKind.filmTv ? 0 : 1;
      if (kindRankA != kindRankB) return kindRankA.compareTo(kindRankB);

      if (a.$2.contentKind == SearchContentKind.filmTv) {
        final multiA = a.$2.sourceCount > 1 ? 0 : 1;
        final multiB = b.$2.sourceCount > 1 ? 0 : 1;
        if (multiA != multiB) {
          final simA = titleSimilarity(keyword, a.$2.primaryItem.title);
          final simB = titleSimilarity(keyword, b.$2.primaryItem.title);
          // 多源正片显著优先于单源，除非单源与关键词完全精确匹配而多源完全不沾边。
          if (simA > 0 && simB > 0) {
            return multiA.compareTo(multiB);
          }
        }
      }

      final simCmp = titleSimilarity(
        keyword,
        b.$2.primaryItem.title,
      ).compareTo(titleSimilarity(keyword, a.$2.primaryItem.title));
      if (simCmp != 0) return simCmp;
      if (a.$2.sourceCount != b.$2.sourceCount) {
        return b.$2.sourceCount.compareTo(a.$2.sourceCount);
      }
      return a.$1.compareTo(b.$1);
    });
  return [for (final item in ranked) item.$2];
}

String _entryAvailabilityKey(String provider, String itemId) {
  if (provider == kTvboxAggregateId) {
    final child = aggregateChildOf(itemId);
    if (child != null && child.isNotEmpty) return child;
  }
  return provider;
}

double _entryPriorityScore(
  String keyword,
  MediaItem item, {
  String? provider,
  String? sourceName,
}) {
  final similarity = titleSimilarity(keyword, item.title);
  final hasCover = WorkCoverCache.firstNonEmpty([item.cover]) != null;
  final hasStatus = formatMediaStatusBadge(item) != null;
  final hasNote = (item.note?.trim().isNotEmpty ?? false);
  final hints = <String?>[item.note, ...item.badges];
  double qualityBonus = 0.0;
  if (provider != null && provider.trim().isNotEmpty) {
    final availKey = _entryAvailabilityKey(provider, item.id);
    final entryRec = EntryQualityCache.recordOf(provider, item.id) ??
        EntryQualityCache.recordOf(availKey, item.id);
    final status = SourceAvailabilityStore.of(availKey)?.status;
    if ((entryRec != null && !entryRec.available) ||
        (entryRec == null && SourceQualityCache.isMarkedInvalid(availKey))) {
      qualityBonus = -50.0;
    } else if (status == SourceAvailabilityStatus.catalogOnly ||
        status == SourceAvailabilityStatus.demoReadonly ||
        isWebOnlySourceHint(sourceName) ||
        hasWebOnlySourceHint(hints)) {
      qualityBonus = -30.0;
    } else if (status == SourceAvailabilityStatus.loginRequired) {
      qualityBonus = -15.0;
    } else if (entryRec != null &&
        entryRec.available &&
        entryRec.maxHeight > 0) {
      qualityBonus = 10.0 + entryRec.qualityTier * 2.0;
    } else if (sourcePanLabel(providerId: availKey) != null) {
      qualityBonus = -5.0;
    } else {
      final hintTier = qualityTierForHeight(
        parseQualityHeightFromHints(hints),
      );
      if (hintTier >= 5) {
        qualityBonus = 6.0;
      } else if (hintTier == 4) {
        qualityBonus = 3.0;
      } else if (hintTier > 0) {
        qualityBonus = hintTier * 0.25;
      }
    }
  }
  // 标题相似度为主键，其次优先可用高清晰度源、有效封面与状态元数据，无效/仅网页/需登录源沉底。
  return similarity * 100 +
      qualityBonus +
      (hasCover ? 1.0 : 0.0) +
      (hasStatus ? 0.2 : 0.0) +
      (hasNote ? 0.05 : 0.0);
}

// ═══════════════════════════════════════════════════════════════════════
//  子组件
// ═══════════════════════════════════════════════════════════════════════

class _SearchResultSummaryBar extends StatelessWidget {
  const _SearchResultSummaryBar({
    required this.sourceCount,
    required this.workCount,
    required this.totalResults,
    required this.selectedGroup,
    required this.showViewMode,
    required this.viewMode,
    required this.onViewModeChanged,
    this.showContentKindFilter = false,
    this.contentKind = SearchContentKind.all,
    this.allWorkCount = 0,
    this.filmTvCount = 0,
    this.videoMusicCount = 0,
    this.onContentKindChanged,
    this.cachedAt,
    this.onRefresh,
  });

  final int sourceCount;
  final int workCount;
  final int totalResults;
  final SearchHitGroup? selectedGroup;
  final bool showViewMode;
  final SearchViewMode viewMode;
  final ValueChanged<SearchViewMode> onViewModeChanged;
  final bool showContentKindFilter;
  final SearchContentKind contentKind;
  final int allWorkCount;
  final int filmTvCount;
  final int videoMusicCount;
  final ValueChanged<SearchContentKind>? onContentKindChanged;
  final DateTime? cachedAt;
  final VoidCallback? onRefresh;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final inset = Layout.contentInsetOf(context);
    final group = selectedGroup;
    return Padding(
      key: const ValueKey<String>('search-summary-bar'),
      padding: EdgeInsets.only(
        left: inset.left,
        right: inset.right,
        bottom: Sp.x3,
      ),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: Sp.x3,
        runSpacing: Sp.x2,
        children: [
          if (group != null)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 4,
                  height: 16,
                  decoration: BoxDecoration(
                    color: colors.primary,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(width: Sp.x2),
                if (sourceGroupPanBadge(group.provider, group.items)
                    case final badge?)
                  badge,
                Flexible(
                  child: Text(
                    group.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: FontSizes.base,
                      fontWeight: FontWeight.w600,
                      color: colors.onSurface,
                    ),
                  ),
                ),
                if (sourceGroupOriginBadge(group.provider, group.items)
                    case final originBadge?)
                  originBadge,
                const SizedBox(width: Sp.x2),
                Text(
                  '${group.items.length} 条结果',
                  style: TextStyle(
                    fontSize: FontSizes.cap,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            )
          else
            Text(
              '共 $sourceCount 个源 · $workCount 部作品（$totalResults 条结果）',
              style: TextStyle(
                fontSize: FontSizes.sm,
                color: colors.onSurfaceVariant,
              ),
            ),
          if (showContentKindFilter || showViewMode || cachedAt != null)
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: Sp.x2,
              runSpacing: Sp.x2,
              children: [
                if (showContentKindFilter && onContentKindChanged != null)
                  _ContentKindSegment(
                    key: const ValueKey<String>('search-content-kind-switch'),
                    kind: contentKind,
                    allCount: allWorkCount,
                    filmTvCount: filmTvCount,
                    videoMusicCount: videoMusicCount,
                    onChanged: onContentKindChanged!,
                  ),
                if (cachedAt != null)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        WorkSearchCache.formatAgeLabel(cachedAt!),
                        key: const ValueKey<String>('search-cache-age'),
                        style: TextStyle(
                          fontSize: FontSizes.cap,
                          letterSpacing: 0,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: Sp.x1),
                      ui.IconButton(
                        key: const ValueKey<String>('search-cache-refresh'),
                        tooltip: '重新搜索',
                        showFocusBorder: false,
                        onPressed: onRefresh,
                        icon: Icon(
                          AppIcons.refresh,
                          size: 16,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                if (showViewMode)
                  _ViewModeSegment(
                    key: const ValueKey<String>('search-view-mode-switch'),
                    mode: viewMode,
                    onChanged: onViewModeChanged,
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class _ContentKindSegment extends StatelessWidget {
  const _ContentKindSegment({
    super.key,
    required this.kind,
    required this.allCount,
    required this.filmTvCount,
    required this.videoMusicCount,
    required this.onChanged,
  });

  final SearchContentKind kind;
  final int allCount;
  final int filmTvCount;
  final int videoMusicCount;
  final ValueChanged<SearchContentKind> onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final trackColor = isDark
        ? colors.onSurface.withValues(alpha: 0.08)
        : colors.onSurface.withValues(alpha: 0.06);
    final activeColor = isDark
        ? colors.surfaceContainerHigh
        : colors.surfaceContainerLowest;

    Widget buildTab({
      required Key key,
      required String label,
      required int count,
      required SearchContentKind target,
    }) {
      final active = kind == target;
      return Semantics(
        key: key,
        button: true,
        selected: active,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            onTap: () => onChanged(target),
            behavior: HitTestBehavior.opaque,
            child: AnimatedContainer(
              duration: Motion.fast,
              curve: Motion.easeOut,
              padding: const EdgeInsets.symmetric(
                horizontal: Sp.x3,
                vertical: 5,
              ),
              decoration: BoxDecoration(
                color: active ? activeColor : Colors.transparent,
                borderRadius: BorderRadius.circular(Radii.sm),
                boxShadow: active && !isDark
                    ? [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.06),
                          blurRadius: 4,
                          offset: const Offset(0, 1),
                        ),
                      ]
                    : null,
              ),
              child: Text(
                '$label $count',
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  color: active ? colors.onSurface : colors.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        color: trackColor,
        borderRadius: BorderRadius.circular(Radii.sm + 2),
      ),
      child: Padding(
        padding: const EdgeInsets.all(2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            buildTab(
              key: const ValueKey<String>('search-content-kind-all'),
              label: '全部',
              count: allCount,
              target: SearchContentKind.all,
            ),
            buildTab(
              key: const ValueKey<String>('search-content-kind-film-tv'),
              label: '影视',
              count: filmTvCount,
              target: SearchContentKind.filmTv,
            ),
            buildTab(
              key: const ValueKey<String>('search-content-kind-video-music'),
              label: '视频/音乐',
              count: videoMusicCount,
              target: SearchContentKind.videoMusic,
            ),
          ],
        ),
      ),
    );
  }
}

class _ViewModeSegment extends StatelessWidget {
  const _ViewModeSegment({
    super.key,
    required this.mode,
    required this.onChanged,
  });

  final SearchViewMode mode;
  final ValueChanged<SearchViewMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final trackColor = isDark
        ? colors.onSurface.withValues(alpha: 0.08)
        : colors.onSurface.withValues(alpha: 0.06);
    final activeColor = isDark
        ? colors.surfaceContainerHigh
        : colors.surfaceContainerLowest;

    Widget buildTab({
      required Key key,
      required String label,
      required SearchViewMode target,
    }) {
      final active = mode == target;
      return Semantics(
        key: key,
        button: true,
        selected: active,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            onTap: () => onChanged(target),
            behavior: HitTestBehavior.opaque,
            child: AnimatedContainer(
              duration: Motion.fast,
              curve: Motion.easeOut,
              padding: const EdgeInsets.symmetric(
                horizontal: Sp.x3,
                vertical: 5,
              ),
              decoration: BoxDecoration(
                color: active ? activeColor : Colors.transparent,
                borderRadius: BorderRadius.circular(Radii.sm),
                boxShadow: active && !isDark
                    ? [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.06),
                          blurRadius: 4,
                          offset: const Offset(0, 1),
                        ),
                      ]
                    : null,
              ),
              child: Text(
                label,
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  color: active ? colors.onSurface : colors.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        color: trackColor,
        borderRadius: BorderRadius.circular(Radii.sm + 2),
      ),
      child: Padding(
        padding: const EdgeInsets.all(2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            buildTab(
              key: const ValueKey<String>('search-view-mode-work'),
              label: '按作品',
              target: SearchViewMode.byWork,
            ),
            buildTab(
              key: const ValueKey<String>('search-view-mode-source'),
              label: '按源',
              target: SearchViewMode.bySource,
            ),
          ],
        ),
      ),
    );
  }
}

/// 搜索进行中的进度行
///
/// # 为什么单独一个零件
///
/// 它现在**与「有没有结果」无关**地显示（见 build 里那处改动），
/// 两种情形下文案不一样：
/// ```text
/// 命中过 → 「还在搜索…（已搜 3/12 个源）」
/// 一条没中 → 「正在搜索 12 个内容源…」（不能写"已搜"，还没结果）
/// ```
class _SearchProgress extends StatelessWidget {
  const _SearchProgress({required this.settled, required this.total});

  final int settled;
  final int total;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final label = settled > 0
        ? '还在搜索…（已搜 $settled${total > 0 ? "/$total" : ""} 个源）'
        : '正在搜索 ${total > 0 ? "$total " : ""}个内容源…';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Sp.x8),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          SizedBox(
            width: 15,
            height: 15,
            child: miuix.MiuixCircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: Sp.x3),
          Text(
            label,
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

class _SkippedList extends StatelessWidget {
  const _SkippedList({required this.skipped});

  final List<({String provider, String name, String reason})> skipped;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: Layout.contentInsetOf(context),
      child: miuix.MiuixCard(
        insideMargin: const EdgeInsets.all(Sp.x4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(AppIcons.error_outline, size: 14, color: colors.error),
                const SizedBox(width: Sp.x2),
                Text(
                  '${skipped.length} 个源未能返回结果',
                  style: TextStyle(
                    fontSize: FontSizes.sm,
                    fontWeight: FontWeight.w600,
                    color: colors.onSurface,
                  ),
                ),
              ],
            ),
            const SizedBox(height: Sp.x3),
            for (final s in skipped)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      chineseSourceNameFor(
                        s.name.isEmpty ? s.provider : s.name,
                        providerId: s.provider,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: FontSizes.sm,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: Sp.x1),
                    Text(
                      '· ${s.reason}',
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: FontSizes.sm,
                        color: colors.onSurfaceVariant.withValues(alpha: 0.7),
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
}

class _NoResult extends StatelessWidget {
  const _NoResult();

  @override
  Widget build(BuildContext context) => const EmptyState(
    icon: AppIcons.search_off,
    title: '没有找到相关内容',
    hint: '换个关键词试试，或检查是否已启用对应内容源',
  );
}

/// 搜索页的「还没搜」引导
///
/// ★ 与 [_NoResult] 走**同一个** [EmptyState] 零件 —— 两个空态的
///   图标 / 标题 / 说明三层节奏必须一致，否则用户会以为
///   「换了页面」（其实只是没搜 vs 搜了没找到）。
class _IdleHint extends StatelessWidget {
  const _IdleHint();

  @override
  Widget build(BuildContext context) => const EmptyState(
    icon: AppIcons.search,
    title: '搜索全部内容源',
    hint: '输入关键词后回车即可同时搜索',
  );
}

class _SearchSkeleton extends StatelessWidget {
  const _SearchSkeleton();

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    /*
     * ★★ 骨架必须与真实结果**逐值同形**，否则骨架→内容那一帧会跳高
     *
     * 原实现画的是**横向** `ListView`（一排 6 张，`posterWidth` 宽），
     * 真实结果却是**网格**（`cols` 列、每行 `cols` 张）：
     * ```text
     * 骨架行高 = railHeight(2)        = 148/0.667 + meta(2)
     * 网格行高 = posterWidth/aspect + meta(2) —— 同一个值 ✓
     * ```
     * 行高对得上，但**列数与每行张数**对不上（6 vs cols），
     * 换成内容时整块宽度重排 ⇒ 肉眼可见的"一跳"。
     *
     * ⇒ 这里也按 `Layout.columnsForBand` 铺成同样的网格，
     *    并且条数取 `cols × 2`（两整行），落位与内容逐格一致。
     */
    final band = Layout.bandFor(MediaQuery.sizeOf(context).width);
    final cols = Layout.columnsForBand(band);
    final inset = Layout.contentInsetOf(context);
    final gap = Layout.gapFor(band);

    Widget bar(double w, double h) => Container(
      width: w,
      height: h,
      decoration: BoxDecoration(
        color: colors.onSurface.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(4),
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var g = 0; g < 2; g++)
          Padding(
            padding: const EdgeInsets.only(bottom: Sp.x8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: EdgeInsets.only(
                    left: inset.left,
                    right: inset.right,
                    bottom: Sp.x2,
                  ),
                  child: Row(
                    children: [
                      bar(4, 18),
                      const SizedBox(width: Sp.x2),
                      bar(110, 18),
                    ],
                  ),
                ),
                Padding(
                  padding: inset,
                  child: GridView.builder(
                    clipBehavior: Clip.antiAlias,
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: cols,
                      crossAxisSpacing: gap,
                      mainAxisSpacing: Sp.x5,
                      mainAxisExtent: PosterCard.heightOf(
                        context,
                        width: Layout.cellWidthFor(band, cols),
                        hasSubtitle: true,
                      ),
                    ),
                    itemCount: cols * 2,
                    itemBuilder: (_, __) => DecoratedBox(
                      decoration: BoxDecoration(
                        color: colors.onSurface.withValues(alpha: 0.07),
                        borderRadius: Radii.rMd,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════
//  ★ 2026-11-01：左栏源切换（对标参考的搜索聚合 UX）
// ═══════════════════════════════════════════════════════════════════════
//
// Owner 原话：
// > 搜索页，在左侧加上搜索出来的源，我可以快速切换点击源，切换到对应源的结果，查看
//
// # 设计要点
// ```text
// · 数据 = `_hits`（已按源拆组），左栏只是同一份数据的另一种呈现 —— 不发新请求。
// · 「全部」永远在第一行（选中态即默认态 ⇒ 零破坏）；
// · 每源一行 = 源显示名 + 该源条数（用户凭它判断"哪个源有货"）；
// · 失败源不在这里（`_SkippedList` 是它们的去处，两处不重复）；
// · 列表和结果区域使用实际 Miuix 卡片，颜色由当前 Miuix 主题提供。
// ```

/// 左栏（宽窗口）：柔和侧栏容器 + 「全部 N」+ 每源胶囊项（消除白卡叠白卡）
class _SourceRail extends StatelessWidget {
  const _SourceRail({
    super.key,
    required this.selected,
    required this.sources,
    required this.onSelect,
  });

  final String? selected;
  final List<SearchHitGroup> sources;
  final ValueChanged<String?> onSelect;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final railSurface = isDark
        ? colors.surfaceContainerLow
        : colors.surfaceContainerLowest.withValues(alpha: 0.72);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: railSurface,
        borderRadius: Radii.rLg,
        border: Border.all(
          color: colors.outlineVariant.withValues(alpha: isDark ? 0.28 : 0.45),
          width: 1,
        ),
      ),
      child: ClipRRect(
        borderRadius: Radii.rLg,
        child: ListView.builder(
          padding: EdgeInsets.fromLTRB(
            Sp.x2,
            Sp.x2,
            Sp.x2,
            Sp.bottomBarInset + Sp.x6,
          ),
          cacheExtent: 0,
          itemCount: sources.length + 1,
          itemBuilder: (context, i) {
            if (i == 0) {
              return _SourceRailItem(
                key: const ValueKey<String>('search-source-all'),
                name: '全部',
                count: sources.fold(0, (n, s) => n + s.items.length),
                selected: selected == null,
                onTap: () => onSelect(null),
              );
            }
            final s = sources[i - 1];
            return _SourceRailItem(
              key: ValueKey<String>('search-source-row-${s.name}'),
              name: s.name,
              count: s.items.length,
              selected: selected == s.name,
              panBadge: sourceGroupPanBadge(s.provider, s.items, gap: 4),
              originBadge: sourceGroupOriginBadge(
                s.provider,
                s.items,
                leftGap: 0,
                topGap: 4,
                maxWidth: 168,
              ),
              onTap: () => onSelect(s.name),
            );
          },
        ),
      ),
    );
  }
}

class _SourceRailItem extends StatefulWidget {
  const _SourceRailItem({
    super.key,
    required this.name,
    required this.count,
    required this.selected,
    required this.onTap,
    this.panBadge,
    this.originBadge,
  });

  final String name;
  final int count;
  final bool selected;
  final VoidCallback onTap;
  final Widget? panBadge;
  final Widget? originBadge;

  @override
  State<_SourceRailItem> createState() => _SourceRailItemState();
}

class _SourceRailItemState extends State<_SourceRailItem> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isSel = widget.selected;
    final bgColor = isSel
        ? colors.primary.withValues(alpha: isDark ? 0.22 : 0.12)
        : (_hovered
              ? colors.onSurface.withValues(alpha: isDark ? 0.07 : 0.045)
              : Colors.transparent);
    final countBg = isSel
        ? colors.primary
        : colors.onSurface.withValues(alpha: isDark ? 0.12 : 0.07);
    final countFg = isSel ? colors.onPrimary : colors.onSurfaceVariant;

    return Padding(
      padding: const EdgeInsets.only(bottom: Sp.x1),
      child: Semantics(
        selected: isSel,
        button: true,
        child: Shortcuts(
          shortcuts: const {
            SingleActivator(LogicalKeyboardKey.select): ActivateIntent(),
          },
          child: Actions(
            actions: {
              ActivateIntent: CallbackAction<ActivateIntent>(
                onInvoke: (_) {
                  widget.onTap();
                  return null;
                },
              ),
            },
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              onEnter: (_) {
                if (!_hovered) setState(() => _hovered = true);
              },
              onExit: (_) {
                if (_hovered) setState(() => _hovered = false);
              },
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onTap,
                child: AnimatedContainer(
                  duration: Motion.fast,
                  curve: Motion.easeOut,
                  padding: const EdgeInsets.symmetric(
                    horizontal: Sp.x2,
                    vertical: Sp.x2,
                  ),
                  decoration: BoxDecoration(
                    color: bgColor,
                    borderRadius: Radii.rMd,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          if (isSel)
                            Container(
                              width: 3,
                              height: 14,
                              margin: const EdgeInsets.only(right: Sp.x2),
                              decoration: BoxDecoration(
                                color: colors.primary,
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                          if (widget.panBadge != null) widget.panBadge!,
                          Expanded(
                            child: Text(
                              widget.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: FontSizes.sm,
                                fontWeight: isSel
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                                color: isSel
                                    ? colors.primary
                                    : colors.onSurface,
                              ),
                            ),
                          ),
                          const SizedBox(width: Sp.x2),
                          DecoratedBox(
                            decoration: BoxDecoration(
                              color: countBg,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              child: Text(
                                ShelfTabs.displayCount(widget.count),
                                style: TextStyle(
                                  fontSize: FontSizes.cap,
                                  fontWeight: isSel
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                  color: countFg,
                                  height: 1.15,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      if (widget.originBadge != null)
                        Padding(
                          padding: EdgeInsets.only(left: isSel ? 11 : 0),
                          child: widget.originBadge!,
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 窄窗口降级：顶部横向 chips（同一份数据同一份交互）
class _SourceChips extends StatelessWidget {
  const _SourceChips({
    super.key,
    required this.selected,
    required this.sources,
    required this.onSelect,
  });

  final String? selected;
  final List<({String name, int count})> sources;
  final ValueChanged<String?> onSelect;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark = colors.brightness == Brightness.dark;
    return SizedBox(
      height: 32,
      child: SourinHorizontalRail(
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: Layout.contentInsetOf(context),
          itemCount: sources.length + 1,
          separatorBuilder: (_, _) => const SizedBox(width: Sp.x2),
          itemBuilder: (context, index) {
            final source = index == 0 ? null : sources[index - 1];
            final active = selected == source?.name;
            return ui.ChoiceChip(
              label: Text(source == null
                  ? '全部'
                  : '${source.name} ${ShelfTabs.displayCount(source.count)}'),
              selected: active,
              showCheckmark: false,
              shape: const RoundedRectangleBorder(borderRadius: Radii.rFull),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              selectedColor: colors.primary.withValues(alpha: isDark ? 0.22 : 0.12),
              backgroundColor: colors.onSurface.withValues(alpha: isDark ? 0.08 : 0.05),
              labelStyle: TextStyle(
                color: active ? colors.primary : colors.onSurfaceVariant,
                fontSize: FontSizes.cap,
              ),
              onSelected: (_) => onSelect(source?.name),
            );
          },
        ),
      ),
    );
  }
}

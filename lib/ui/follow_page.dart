// ═══════════════════════════════════════════════════════════════════════
//  追更页 —— 对齐原版 FollowView.vue（527 行）
// ═══════════════════════════════════════════════════════════════════════
//
// 收藏 + 追更 + 未读更新 + 继续观看。
//
// # 数据平面说明（原版注释）
//
// > 这里全部是**独立平面**（我们自己的收藏与追更），
// > 与「平台自带历史备份」是两回事，互不干扰。
//
// # 三个 tab
//
// ```text
// 追更中      followingOnly=true    （list_following_for_ui，按最近更新排）
// 全部收藏    followingOnly=false   （只含 favorited=1）
// 播放历史    loadWatchHistory
// ```
//
// # ★★★ 这个页面踩过两个真 bug，都要保持修好的状态
//
// ## ① 切追更开关必须用 `setFollowing`，**不能**用 `toggleFavorite`
//
// 原版注释：
// > 这里原先调 `favApi.toggle(...)`，而 `toggle_favorite` 是
// > **"不存在就新建、已删除就复活"** 的语义 —— 它**没有删除分支**。
// > 于是「点铃铛关掉追更」会**让已取消的收藏复活**：
// > ```text
// > 用户在详情页取消收藏   → DB deleted=1（收藏列表里没有了）
// > 回追更页点了一下铃铛   → deleted 被翻回 0
// >                      → ★ 「全部收藏」里它又出现了
// > ```
// > `setFollowing` 只改 `following` 字段，绝不碰收藏状态。
//
// ## ② 失败也要 `load()`
//
// 原版注释：
// > 之前这里没有 try/catch，失败会冒泡上去导致
// > 后面的 `load()` 不执行 —— 界面停在旧状态，
// > 用户以为点成功了。现在无论成败都刷新。

import '../core/library_cover_recovery.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show mapEquals;

import 'widgets/compact_shelf_card.dart';
import 'widgets/shelf_tabs.dart';
import 'widgets/watch_history.dart';

import 'package:material_ui/material_ui.dart';

import '../core/device.dart';
import '../core/progress_backfill.dart';
import '../core/progress_origin.dart' show kProgressLocalProvider;
import '../core/sourin_api.dart';
import '../core/ui_prefs.dart';
import '../design/icons/app_icons.dart';
import '../design/theme/app_theme.dart';
import '../shell.dart' show AppTab;
import '../ui/app_palette.dart';
import '../ui/theme/app_colors.dart';
import 'open_detail.dart';
import 'scroll_to_top.dart';
import 'tokens.dart';
import 'widgets/app_toast.dart';
import 'widgets/motion_prefs.dart';
import 'widgets/poster_card.dart';

/// 追更页
bool abDisableFollowRefresh = false;

/// ★ 仅供 OPS 探针：置 true 时恢复旧行为（依赖 `_ModalScopeStatus`）。生产恒 false。
bool abLegacyFollowRouteDependency = false;

/// ★★ Owner 2026-10-11 第 2 条：路由依赖的重建边界（与 `my_shelf.dart` 的
/// `_RouteGate` **同一套办法**，两处必须一致）。
///
/// 只做「检测 + 回调」、不做渲染：`build` 直接 `return widget.child;`
/// ⇒ 框架 `Element.updateChild` 见 `child.widget == newWidget`（同一实例）
/// 会跳过重建 ⇒ 依赖触发的那次重建只重建本小壳，不波及整棵追更页子树。
/// 详见 `my_shelf.dart` 里 `_RouteGate` 的长注释。
class _FollowRouteGate extends StatefulWidget {
  const _FollowRouteGate({required this.child, required this.onReturn});

  final Widget child;
  final VoidCallback onReturn;

  @override
  State<_FollowRouteGate> createState() => _FollowRouteGateState();
}

class _FollowRouteGateState extends State<_FollowRouteGate> {
  bool _wasCovered = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final isCurrent = ModalRoute.isCurrentOf(context) ?? true;
    if (!isCurrent) {
      _wasCovered = true;
      return;
    }
    if (_wasCovered) {
      _wasCovered = false;
      // ⚠️ 推到帧边界之后（避开构建阶段 + 推离返回帧）—— 与 my_shelf 的
      //    `_RouteGate` 同一纪律，见那里的长注释。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            (ModalRoute.isCurrentOf(context) ?? true) &&
            TickerMode.getValuesNotifier(context).value.enabled) {
          widget.onReturn();
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class FollowPage extends StatefulWidget {
  const FollowPage({
    super.key,
    this.onPlay,
    this.onOpenDetail,
    this.onOpenProgressDetail,
    this.onOpenLocalHistory,
    this.onUnreadChanged,
    this.isTv = false,
    this.initialTab,
    this.backfillOverride,
  });

  /// 点条目 → 进播放器（续播）
  final void Function(
    String provider,
    String id,
    String title,
    String? cover,
    String? episodeId,
  )?
  onPlay;

  final void Function(String provider, String id)? onOpenDetail;

  /// Opens the same detail route while retaining the clicked history episode.
  final void Function(String provider, String id, String episodeId)?
      onOpenProgressDetail;
  final ValueChanged<Progress>? onOpenLocalHistory;

  /// 未读数变化 → 通知 shell 更新底栏徽章
  final ValueChanged<int>? onUnreadChanged;

  final bool isTv;

  /// ★★ task-65：进页时**初始激活**哪个 tab（`null` = 用默认 `following`）
  ///
  /// # 为什么需要它（Owner 原话）
  ///
  /// > 首页的 追更，历史，收藏 应该有一个**查看更多**按钮……
  /// > 点一下就跳转到 追更页面，**激活对应的 tab**，
  /// > 比如我从首页的追更点击查看更多 就跳转到 追更页面的**追更为激活状态**
  ///
  /// # 取值
  ///
  /// ```text
  /// 'following'  追更（默认）
  /// 'all'        收藏
  /// 'continue'   历史
  /// ```
  /// 与 [FollowPageState._tab] 是**同一套字符串 key**（见 `_FollowTab.key`
  /// 的说明：不用枚举 `name` 是因为 `continueWatching != 'continue'`）。
  ///
  /// ⚠️ 非法值**不会崩**：`initState` 里经 [FollowPageState.isValidTab]
  ///    校验，非法则回退默认（并在 debug 下打一行日志）。
  ///    ★ 不静默吞掉 —— 但要"响亮地退回安全值"而不是崩页面。
  final String? initialTab;

  /// ★★ task-74 ①：标题回填器的**注入口**（`null` ⇒ 用真实网络实现）
  ///
  /// # Owner 原话（逐字）
  ///
  /// > 追更页面有个未知,点进去明明有信息,也能播放,像这些信息,
  /// > 要么缓存,要么每次点进去 能访问就更新,不能访问就保留,
  /// > 或者你自己想一个优化方案
  ///
  /// # 为什么要有这个参数（而不是直接 `new` 一个）
  ///
  /// 回填**必须联网**（调 `getDetail`）。而 widget 测试里：
  /// ```text
  /// ① 真实 FFI 调不通（`sourin_core.dll` 在测试进程里加载失败）
  /// ② 就算通了，测试也不该打真实网络 —— 慢、不可重复、依赖源站
  /// ③ 而"失败静默、不重试、并发上限"这些**恰恰是最需要被测的行为**
  /// ```
  /// ⇒ 把回填器做成可注入，测试注入假 fetcher/saver，
  ///   就能**确定性地**覆盖成功、失败、去重三条路径。
  ///
  /// ⚠️ 与 [initialTab] 一样，这是**可选**参数：生产路径不传（用真实实现）。
  ///    本仓先例：`skip_marker_dialog.dart` 的 `streamUrl`、
  ///    `detail_page.dart` 的可注入 fetcher。
  final ProgressTitleBackfill? backfillOverride;

  @override
  State<FollowPage> createState() => FollowPageState();
}

class FollowPageState extends State<FollowPage> with WidgetsBindingObserver {
  /// 当前 tab
  ///
  /// ⚠️ 原版默认是 `following`（追更中）—— 不是"全部收藏"。
  String _tab = 'following';

  List<Favorite> _following = [];
  List<Favorite> _allFavs = [];
  List<Progress> _continueList = [];
  int? _historyCount;

  /// ★★ task-74 ①：标题回填器（懒建一次，会话内复用 ⇒ `_tried` 去重集有效）
  ///
  /// ⚠️ 必须**复用同一个实例**：去重集 `_tried` 挂在实例上。
  ///    若每次 `_load` 都 `new` 一个，切 tab 回来就会把失败的条目
  ///    **重打一遍网络** —— 那正是这个任务要避免的。
  ProgressTitleBackfill? _backfillCache;

  /// 取回填器（首次访问时创建；测试可经 `widget.backfillOverride` 注入）
  ProgressTitleBackfill get _backfill =>
      _backfillCache ??= (widget.backfillOverride ?? ProgressTitleBackfill());

  bool _loading = true;
  // Tab, route and app-resume refreshes share one accepted request owner.
  int _loadGeneration = 0;

  bool _ownsLoad(int generation) => mounted && generation == _loadGeneration;

  // Hidden keep-alive pages still accept local data, but do not start remote
  // repair/backfill/sweeps. This read adds no inherited rebuild dependency.
  bool get _canRunRemoteWork =>
      mounted && TickerMode.getValuesNotifier(context).value.enabled;
  // ★ 2026-10-18（Owner 第 12 条）：`String? _toast` 字段已删除 ——
  //   `_flash` 改走 `showAppToast`，本页不再自己持有提示状态。

  /// 是否**已经加载成功过一次**（决定要不要显示整页骨架）
  ///
  /// # 为什么不能直接用 `_loading`
  ///
  /// 同一个真 bug 在设置页也犯过（用户报「设置页往下滑会自动往上滚」）：
  /// ```text
  /// if (_loading) return 骨架;     // ← 整个列表被替换
  /// return ListView(...);          // ← 重建时滚动位置从 0 开始
  /// ```
  /// 本页的刷新入口很多（切 tab 回来、从详情页返回、播放页返回、
  /// 应用回前台）—— 每次刷新都把列表换成骨架，用户就会看到
  /// **列表闪一下 + 滚动位置跳回顶部**。
  ///
  /// 所以骨架只在**首次**显示：`_loading && !_loadedOnce`。
  /// 之后的刷新都是"数据原地更新"。
  bool _loadedOnce = false;

  /// 本页是否曾经**被别的路由盖住**过
  ///
  /// # 为什么需要这个标记（Flutter 里没有现成的 `onActivated`）
  ///
  /// 原版是 Vue Router 的 KeepAlive 页面，有 `onActivated` 钩子：
  /// ```js
  /// onActivated(loadAll);   // 每次**返回**本页都重新拉
  /// ```
  /// 原版注释说明了为什么必须刷：
  /// > 本页在 keepAlivePages 里，onMounted 只跑一次。
  /// > 而这里的数据很容易在别处被改：
  /// >   · 在播放页看完一集 → 进度变了
  /// >   · 在详情页点了「追更」/「收藏」→ 列表应立刻反映
  /// > 不刷新就会出现「明明刚追更，回来却看不到」。
  ///
  /// Flutter 侧**没有** `onActivated`：本页在 `IndexedStack` 里常驻，
  /// 从详情页/播放页返回时**不会**重建，也不会触发 `initState`。
  /// 切底栏 tab 那条路径由 shell 的 `_followKey.currentState?.loadAll()`
  /// 覆盖了，但「详情页返回」这条**没被覆盖**。
  ///
  /// ★ 2026-10-11：这个「被盖住」标记与 `didChangeDependencies` 依赖一起
  ///   挪进了 `_FollowRouteGate`：依赖还在（契约不变），但重建边界收窄到
  ///   那个小壳 —— 从详情页/播放页返回时**不再重建整棵追更页子树**。
  ///   见 `_FollowRouteGate` 与 `refreshOnReturn()` 的长注释。

  late PageController _pageController;
  int? _programmaticPageTarget;
  final ScrollController _followingScrollController = ScrollController();
  final ScrollController _allFavsScrollController = ScrollController();
  final ScrollController _continueScrollController = ScrollController();
  VoidCallback? _unregisterScrollToTop;

  static int _indexOfTabKey(String key) {
    final idx = _FollowTab.values.indexWhere((t) => t.key == key);
    return idx >= 0 ? idx : 0;
  }

  ScrollController get activeScrollController => switch (_tab) {
    'all' => _allFavsScrollController,
    'continue' => _continueScrollController,
    _ => _followingScrollController,
  };

  void _syncPageToTab(String key, {required bool animate}) {
    final target = _indexOfTabKey(key);
    if (!_pageController.hasClients) {
      // 首次载入时页面仍显示骨架，保留此时收到的切页请求。
      _pageController.dispose();
      _pageController = PageController(initialPage: target);
      return;
    }
    final currentPage = _pageController.page;
    if (currentPage != null && (currentPage - target).abs() < 0.001) return;
    final reduceMotion =
        !mounted || widget.isTv || Device.isTv || MotionPrefs.reduce(context);
    if (!animate || reduceMotion) {
      _programmaticPageTarget = target;
      _pageController.jumpToPage(target);
      _programmaticPageTarget = null;
      return;
    }
    _programmaticPageTarget = target;
    unawaited(
      _pageController
          .animateToPage(
            target,
            duration: MotionPrefs.duration(
              context,
              const Duration(milliseconds: 240),
            ),
            curve: MotionPrefs.curve(context, Motion.easeOut),
          )
          .whenComplete(() {
            if (_programmaticPageTarget == target) {
              _programmaticPageTarget = null;
            }
          }),
    );
  }

  void _handlePageChanged(int index) {
    if (index < 0 || index >= _FollowTab.values.length) return;
    if (_programmaticPageTarget != null) {
      if (index == _programmaticPageTarget) {
        _programmaticPageTarget = null;
      }
      return;
    }
    final nextTab = _FollowTab.values[index];
    if (nextTab.key == _tab) return;
    debugPrint('[FOLLOW] 滑动切 tab: $_tab -> ${nextTab.key}（随后静默重拉）');
    setState(() => _tab = nextTab.key);
    unawaited(_refreshOnEnter());
  }

  @override
  void initState() {
    super.initState();
    _restorePersistedSweepState();
    WidgetsBinding.instance.addObserver(this);
    /*
     * ★ task-65：进页时按 `initialTab` 激活对应 tab（「查看更多」跳转用）
     *
     * ⚠️ 放在 `initState` 而**不是** `build` 里读 ——
     *    在 build 里改状态会触发 "setState during build" 断言。
     */
    _applyRequestedTab(widget.initialTab, reason: 'initState', inInit: true);
    _pageController = PageController(initialPage: _indexOfTabKey(_tab));
    _unregisterScrollToTop = TabScrollToTopRegistry.register(
      AppTab.follow,
      () {
        if (mounted) {
          unawaited(
            scrollControllerToTop(activeScrollController, context: context),
          );
        }
      },
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => loadAll());
  }

  /// 父级把 `initialTab` 改了（同一个 FollowPage 实例被复用）⇒ 跟着切
  ///
  /// ★ 为什么必须有：`shell.dart` 用 `_contentFor` **保活**了本页
  ///   （切走不销毁）⇒ 第二次点「查看更多」时**不会**重建 State ⇒
  ///   只读 `initState` 的话，第二次跳转**不会切 tab**。
  ///   这正是"保活 + 构造参数"组合下最容易漏的一处。
  @override
  void didUpdateWidget(FollowPage old) {
    super.didUpdateWidget(old);
    if (old.initialTab != widget.initialTab) {
      _applyRequestedTab(widget.initialTab, reason: 'didUpdateWidget');
    }
  }

  /// tab key 是否合法（三个之一）
  ///
  /// ★ 提成**静态纯函数** ⇒ 可被单测直接覆盖，不必挂 widget 树。
  static bool isValidTab(String? key) =>
      key != null && _FollowTab.values.any((t) => t.key == key);

  /// ★★ task-65：当前激活的 tab key（**只读观测口**）
  String get activeTabKey => _tab;

  /// 应用一个"请求的 tab"（来自 `initialTab` 或 [showTab]）
  ///
  /// 非法值 ⇒ **响亮地退回**（debug 日志 + 保持当前值），不崩、不静默。
  void _applyRequestedTab(
    String? key, {
    required String reason,
    bool inInit = false,
  }) {
    if (key == null) return; // 没请求 ⇒ 保持现状
    if (!isValidTab(key)) {
      debugPrint(
        '[FOLLOW] ★ 非法 tab key "$key"（来自 $reason）'
        '⇒ 保持当前 "$_tab"。合法值：'
        '${_FollowTab.values.map((t) => t.key).join(" / ")}',
      );
      return;
    }
    if (key == _tab) return; // 已经是它了 ⇒ 不动（避免无谓重建）
    debugPrint('[FOLLOW] $reason 激活 tab: $_tab -> $key');
    if (inInit) {
      _tab = key;
    } else {
      setState(() => _tab = key);
      _syncPageToTab(key, animate: false);
    }
  }

  /// ★★ task-65：**公开入口** —— 让外层（`shell.dart`）请求切到某个 tab
  bool showTab(String key) {
    if (!isValidTab(key)) {
      debugPrint(
        '[FOLLOW] ★ showTab("$key") 非法 ⇒ 忽略。合法值：'
        '${_FollowTab.values.map((t) => t.key).join(" / ")}',
      );
      return false;
    }
    if (key != _tab) {
      debugPrint('[FOLLOW] showTab 激活 tab: $_tab -> $key');
      setState(() => _tab = key);
      _syncPageToTab(key, animate: false);
    }
    return true;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _unregisterScrollToTop?.call();
    _pageController.dispose();
    _followingScrollController.dispose();
    _allFavsScrollController.dispose();
    _continueScrollController.dispose();
    super.dispose();
  }

  /// ★ 应用回到前台时刷新（用户要求「追更页面应该是自动更新」）
  ///
  /// # 为什么这条必要
  ///
  /// 用户的使用场景是「切出去看别的 / 手机上看完一集再回来」——
  /// 回到前台时进度、未读数、收藏都可能已经变了。
  /// 不刷新就显示的是离开那一刻的旧数据。
  ///
  /// ⚠️ 用 `resumed` 而不是 `inactive`：`inactive` 在**弹窗、
  ///    下拉通知栏、切换窗口**时都会触发，太频繁（每次都会打一遍
  ///    三个 IPC）。`resumed` 才是"用户真的回来了"。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted && _loadedOnce) {
      // silent：回前台时列表已经在屏幕上，不该闪骨架
      unawaited(_refreshOnEnter());
    }
  }

  /// ★ 从别的页面（详情页 / 播放页）返回时刷新
  ///
  /// ═══════════════════════════════════════════════════════════════════
  /// ★★★ Owner 2026-10-11 第 2 条：「从播放页返回还是非常卡顿」
  /// ═══════════════════════════════════════════════════════════════════
  ///
  /// # 原实现与它的代价
  /// ```text
  /// 原来在**本 State** 的 `didChangeDependencies` 里依赖 `_ModalScopeStatus`
  /// ⇒ 一 pop 就在**返回帧同步**重建整棵追更页子树。
  /// 实测（.probe/ops/zz_ops_return_probe2_test.dart）：
  ///   开本重建 → 返回帧 min 79.50ms；关掉本重建 → min 54.48ms
  ///   ⇒ 这一条 ≈ 25ms（与首页 MyShelf 的 ~51ms 叠加）。
  /// ```
  ///
  /// # 现在改成什么：把依赖锁进**只检测、不渲染**的小壳 `_FollowRouteGate`
  /// ```text
  /// 与 my_shelf.dart 的 `_RouteGate` **同一套办法**（两处必须一致）：
  /// 小壳自己依赖 `_ModalScopeStatus`，`build` 直接 `return widget.child;`
  /// ⇒ 依赖触发的那次重建只重建小壳，**不再波及**整棵追更页子树。
  /// 真正刷新时由小壳回调 `refreshOnReturn()`（走 `_refreshOnEnter()`）。
  /// ```
  ///
  /// ⚠️ 依赖必须**留在本页内部** —— `test/t36_cache_refresh_test.dart` 的
  ///    同类契约要求「独立挂载也会在返回时刷新」（不经过 shell）。
  ///
  /// ★ 语义保持与原版**逐字一致**：仍然要求 `_loadedOnce`
  ///   （原版的 `if (mounted && _loadedOnce)` 就是这条）。
  void refreshOnReturn() {
    if (abDisableFollowRefresh) return; // A/B 实验开关（生产恒 false）
    if (!_canRunRemoteWork) return;
    if (_loadedOnce) unawaited(_refreshOnEnter());
  }

  /// ★ 自动更新三模块（**所有"回到本页"的入口都走这里**）
  ///
  /// # 用户要求
  ///
  /// > 追更页面,去掉检查更新,应该是自动更新 这三个模块的数据
  ///
  /// # 为什么抽成一个方法（而不是三处各写一遍）
  ///
  /// 「自动更新」= **两个不同代价的动作**，漏掉任一个都会看起来像没更新：
  /// ```text
  /// ① _load(silent) + _refreshUnread   读本地 DB（快）
  ///    → 「追更中 / 最近收藏 / 播放历史」三个列表的**内容与顺序**
  ///    → 底栏未读徽章
  /// ② _maybeSweep                      联网巡检（慢、有节流）
  ///    → 「N 部有更新」那块提示 + unread_count
  /// ```
  /// 三个入口（切回本 tab / 从详情页返回 / 应用回前台）都必须做**两件**，
  /// 所以只有一处实现。分散写必然出现"某个入口只刷新了列表、
  /// 没跑巡检"，表现就是**从不同路径回来看到的内容不一样**——
  /// 这种 bug 极难复现。
  ///
  /// ⚠️ 用 `unawaited` 而不是 `await`：巡检可能要十几秒（联网逐条
  ///    detail），不能拖住列表刷新 —— 用户该立刻看到列表，
  ///    然后"N 部有更新"稍后自己冒出来。
  Future<void> _refreshOnEnter() async {
    // _load claims its generation synchronously before yielding to core reads.
    final loading = _load(silent: true);
    final generation = _loadGeneration;
    await loading;
    if (!_ownsLoad(generation)) return;
    unawaited(_maybeSweep());
  }

  /// 拉取全部数据
  ///
  /// 列表与历史总数并发读取。
  ///
  /// ★ 这是**公开**方法：`shell.dart` 在切回本 tab 时通过
  /// `_followKey.currentState?.loadAll()` 调它。
  ///（原版是 Vue Router 的 `onActivated(loadAll)`。）
  Future<void> loadAll() async {
    final loading = _load();
    final generation = _loadGeneration;
    await loading;
    if (!_ownsLoad(generation)) return;
    // 切回本 tab 也算"回到本页" —— 同样要跑巡检（内部有节流）
    unawaited(_maybeSweep());
  }

  /// 切换 tab —— **先切、再静默重拉**
  ///
  /// # 用户要求（task-36）
  ///
  /// > 还有，每个页面不应该每次点进去都是完全新的状态，页面应该有缓存
  /// > 但是像首页的。追更收藏历史  还有。**追更页面的这三个**，
  /// > **切换页面应该要自动刷新的**
  ///
  /// # 与首页「我的」同一套办法（`my_shelf.dart` 的 `_selectTab`）
  ///
  /// 两处必须一致 —— 本项目已踩过"一个页面对、一个页面不对"的坑
  /// （见 `test/shelf_card_opens_detail_test.dart`：用户原话
  /// 「追更页面这三个点进去正常，首页的是直接进播放页」）。
  ///
  /// # 三个约束（与首页「我的」逐条相同）
  ///
  /// ```text
  /// ① 必须重拉        —— 否则"自动刷新"是假的
  /// ② 不能闪骨架      —— _load(silent: true) 不置 _loading
  /// ③ 不能卡住交互    —— unawaited，不 await（_load 的 FFI 并发执行）
  /// ```
  ///
  /// ★ 顺序：**先 setState 再刷新** —— tab 的视觉反馈必须立刻发生。
  ///
  /// # ★★ 「点**当前** tab 也刷新」是**设计决定**，不是用户明确要求
  ///
  /// 同 `my_shelf.dart` 的 `_selectTab`（那里有完整说明）：
  /// 用户原话「切换页面应该要自动刷新的」**没有**说点当前 tab 要不要刷新。
  /// 这里做成也刷新，Lead 2026-09-25 裁决**保留**。
  ///
  /// ⚠️ 要撤就两处一起撤 —— 本项目已踩过"一个页面对、一个页面不对"的坑。
  void _selectTab(_FollowTab t) {
    // ★ 与 `my_shelf.dart` 同款：成功的刷新不打日志，
    //   所以"切 tab 有没有触发刷新"必须自己记一行（可观测性）
    debugPrint('[FOLLOW] 切 tab: $_tab -> ${t.key}（随后静默重拉）');
    final changed = t.key != _tab;
    if (changed) {
      setState(() => _tab = t.key);
      _syncPageToTab(t.key, animate: true);
    }
    // ★ 点当前 tab 也刷新（用户"想看看有没有新的"时最自然的动作）
    //   ⚠️ 设计决定（用户未明确要求），Lead 裁决保留
    unawaited(_refreshOnEnter());
  }

  /// 拉三个列表（追更 / 收藏 / 继续观看）
  ///
  /// [silent] 为 true 时**不显示骨架**（数据原地更新）。
  ///
  /// # 为什么要有 silent 这个参数（而不是干脆不设 `_loading`）
  ///
  /// `_loading` 还兼任"这次请求还在飞"的判据。刷新期间用户如果又
  /// 切了 tab，界面不该在这中间闪一下骨架 —— 所以刷新走 silent，
  /// 只有**首次**（`!_loadedOnce`）才把 `_loading` 置起来显示骨架。
  Future<void> _load({bool silent = false}) async {
    if (!mounted) return;
    final generation = ++_loadGeneration;
    if (mounted && !silent) setState(() => _loading = true);
    try {
      /*
       * ★ 并发拉三个列表与历史总数
       *
       * ```text
       * listFavorites(followingOnly: true)   追更列表
       * listFavorites(followingOnly: false)  收藏列表
       * loadWatchHistory(20)                 历史预览和分集进度
       * ```
       */
      final results = await Future.wait<Object?>([
        SourinApi.listFavorites(followingOnly: true)
            .then<Object?>((v) => v)
            .catchError((e) {
              debugPrint('[FOLLOW] 取追更失败（保留旧数据）: $e');
              return null;
            }),
        SourinApi.listFavorites(followingOnly: false)
            .then<Object?>((v) => v)
            .catchError((e) {
              debugPrint('[FOLLOW] 取收藏失败（保留旧数据）: $e');
              return null;
            }),
        loadWatchHistory(limit: 20, logTag: 'FOLLOW'),
      ]);

      if (!_ownsLoad(generation)) return;
      /*
       * ★★★ Owner 2026-10-11 第 2 条（第三次报）：「从播放页返回还是非常卡顿」
       *      + 「缓存下来不用重建，是不是能缓冲很大压力」
       *
       * 与 `my_shelf.dart::load()` **同一套办法、同一纪律**（两处必须一致）：
       * 数据没变就**不 setState**，避免每次返回都无条件重建整棵追更页子树。
       * 根因/A-B 实测见 `my_shelf.dart` 里那段长注释。
       *
       * ⚠️ 保**刷新语义**：数据真变了（新追更 / 进度变）⇒ 指纹变 ⇒ 照常 setState。
       */
      final following = results[0] as List<Favorite>?;
      final favorites = results[1] as List<Favorite>?;
      final loaded = results[2] as WatchHistoryLoad;
      final history = loaded.preview?.rows;
      final anyListSucceeded =
          following != null || favorites != null || history != null;
      final nextF = following ?? _following;
      final nextA = favorites ?? _allFavs;
      final nextC = history ?? _continueList;
      final nextProgressByKey = latestProgressByFavoriteKey(
        favorites: <Favorite>[...nextF, ...nextA],
        allProgress: loaded.progress ?? const <Progress>[],
        fallbackHistory: nextC,
      );
      final nextCount = loaded.preview?.count ?? _historyCount;
      final sigBefore = _followSignature(_following, _allFavs, _continueList);
      final sigAfter = _followSignature(nextF, nextA, nextC);
      final progressChanged = !sameProgressMap(_progressByKey, nextProgressByKey);
      if (sigBefore != sigAfter ||
          progressChanged ||
          nextCount != _historyCount ||
          (anyListSucceeded && !_loadedOnce)) {
        setState(() {
          _following = nextF;
          _allFavs = nextA;
          _continueList = nextC;
          _progressByKey = nextProgressByKey;
          _historyCount = nextCount;
          if (anyListSucceeded) _loadedOnce = true;
        });
      }

      if (loaded.progress case final all?) _refreshUnread(all);

      /*
       * ★★ task-74 ①：**渲染完之后**再回填标题（不阻塞首屏）
       *
       * # 为什么必须放在 setState 之后、且用 unawaited
       *
       * ```text
       * 回填要打网络（getDetail，可能几百 KB）
       * 若 await 它 ⇒ 首屏要多等一次网络往返才能显示列表
       * ⇒ 用户看到的是"追更页变慢了"，而不是"标题补上了"
       * ```
       * ★ 这正是 Owner 要的顺序：先让**已有信息**上屏，
       *   能访问的稍后自己更新，不能访问的**保留**占位符。
       *
       * ⚠️ 只在这里发起 —— **绝不在 `build()` 里**发请求
       *    （`build` 每帧都可能跑 ⇒ 会变成每帧一个网络请求）。
       */
      if (anyListSucceeded) {
        unawaited(_refreshRemoteAfterFrame(generation));
      }
    } catch (e) {
      if (!_ownsLoad(generation)) return;
      debugPrint('[FOLLOW] 加载追更失败: $e');
    } finally {
      // ★ 与 my_shelf 同款：只在 `_loading` 真的是 true 时才 setState
      //   （刷新路径 `_loading` 本就 false ⇒ 无谓的重建去掉）。
      if (_ownsLoad(generation) && _loading) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _refreshRemoteAfterFrame(int generation) async {
    // Retained tab entry starts local reads before the parent rebuilds its
    // TickerMode. Checking after that frame preserves the visible-entry refresh.
    await WidgetsBinding.instance.endOfFrame;
    if (!_ownsLoad(generation) || !_canRunRemoteWork) return;
    unawaited(_backfillTitles());
    final changed = await LibraryCoverRecovery.repair();
    if (changed > 0 && _ownsLoad(generation) && _canRunRemoteWork) {
      await _load(silent: true);
    }
  }

  /// 「追更页」三份列表的**渲染指纹**（详见 `my_shelf.dart::_shelfSignature`）。
  ///
  /// 只含**会被画出来**的字段 —— 数据没变就不重建。字段清单必须与
  /// 追更页卡片真正读的字段一致；两处要同步改（漏字段 ⇒ 漏刷新）。
  ///
  /// 进度条百分比与剩余时间的变化频率不同，刷新时同时比较两者。
  /// 测试可见的包装 —— 让门禁能**直接**比"同一份数据改动前后指纹是否变"，
  /// 而不必靠"多 pump 几帧看重建数"间接推断。
  ///
  /// ⚠️ 直接转发 [_followSignature]，**不复制**一份逻辑
  ///    （影子测试比没测试更糟 —— 本仓已有先例）。
  @visibleForTesting
  static String debugFollowSignature(
    List<Favorite> following,
    List<Favorite> allFavs,
    List<Progress> cont,
  ) => _followSignature(following, allFavs, cont);

  static String _followSignature(
    List<Favorite> following,
    List<Favorite> allFavs,
    List<Progress> cont,
  ) {
    final b = StringBuffer();
    void addFav(Favorite f) {
      b
        ..write(f.key)
        ..write('\u0001')
        ..write(f.title)
        ..write('\u0001')
        ..write(f.cover ?? '')
        ..write('\u0001')
        ..write(f.lastEpisodeTitle ?? '')
        ..write('\u0001')
        ..write(f.lastEpisodeCount)
        ..write('\u0001')
        ..write(f.unreadCount)
        ..write('\u0001')
        ..write(f.following)
        ..write('\u0002');
    }

    for (final f in following) {
      addFav(f);
    }
    b.write('\u0003');
    for (final f in allFavs) {
      addFav(f);
    }
    b.write('\u0003');
    for (final p in cont) {
      b
        ..write(p.key)
        ..write('\u0001')
        ..write(p.title)
        ..write('\u0001')
        ..write(p.episodeTitle ?? '')
        ..write('\u0001')
        ..write(p.cover ?? '')
        ..write('\u0001')
        ..write(percentOf(p))
        ..write('\u0001')
        ..write(historyRemaining(p))
        ..write('\u0001')
        ..write(p.duration)
        ..write('\u0002');
    }
    return b.toString();
  }

  /// fix/return-jank-signature ①：进度百分比 —— 与 `Progress.percent` / 卡片
  /// 进度条（`_ContinueList` 的 `p.percent / 100.0`）**同一个量**。
  ///
  /// ⚠️ 与 `my_shelf.dart::percentOf` **同一公式**：两处都是"指纹要和渲染
  ///    用同一个量"这条纪律（本仓已踩过"两处同构必须一起改"的坑）。
  static int percentOf(Progress p) =>
      p.duration > 0 ? ((p.position * 100) ~/ p.duration).clamp(0, 100) : 0;

  /// ★★ task-74 ①：对「（标题未知）」的播放记录做**异步回填**
  ///
  /// # Owner 原话（逐字）
  ///
  /// > 追更页面有个未知,点进去明明有信息,也能播放,像这些信息,
  /// > 要么缓存,要么每次点进去 能访问就更新,不能访问就保留,
  /// > 或者你自己想一个优化方案
  ///
  /// # 这条路径做三件事
  ///
  /// ```text
  /// ① 判据：哪些行**需要**回填  → needsTitleBackfill（唯一下拉点）
  /// ② 联网：getDetail(provider, nativeId) ⇒ 拿到真标题/封面
  /// ③ 落库：saveProgress(...) ⇒ **下次进页面 DB 里就有标题了**
  ///                          （= Owner 说的"缓存"，无需新表）
  /// ```
  ///
  /// # ★ 为什么"落库"这一步是这个方案的**核心**
  ///
  /// 只改内存的话，用户切走再回来 ⇒ `_load` 从 DB 读回**旧的空标题**
  /// ⇒ 标题又变回「（标题未知）」，且**每次进页面都要重打一遍网络**。
  /// 写回 DB 之后：
  /// ```text
  /// 第一次进页面   → 打网络 → 补上 → 落库
  /// 之后每次进页面 → 读 DB 直接就有标题，**零网络**
  /// ```
  /// 这正是 Owner 说的「要么缓存」——
  /// **`progress` 表本身就是那个缓存**，不需要新建任何表/字段。
  ///
  /// # ★ 为什么失败**什么都不做**（对应"不能访问就保留"）
  ///
  /// ```text
  /// 回填是**尽力而为**的旁路，不是主功能：
  /// · 失败 ⇒ 那条继续显示「（标题未知）」= "保留" ✅
  /// · 失败若写空值 ⇒ 把一条**有集名**的记录写得更差 ❌
  /// · 失败若删行   ⇒ 用户的观看记录消失 ❌❌（最严重）
  /// ```
  /// ⇒ 实现里任何异常都被吞掉（见 `progress_backfill.dart` 的 `_one`），
  ///   本方法**不 try/catch** 也安全 —— 但为了"即使回填器自己有 bug
  ///   也不能把追更页搞崩"，这里再兜一层。
  ///
  /// # ⚠️ 本方法**不**设 `_loading`、**不** await（由调用方 `unawaited`）
  Future<void> _backfillTitles() async {
    if (!_canRunRemoteWork) return;
    try {
      final patched = await _backfill.backfill(_continueList);
      /*
       * ⚠️ 三个必须的判断：
       * ```text
       * patched.isEmpty  ⇒ 没补到任何东西（全失败/全不需要）⇒ 别 setState
       *                    （无谓重建会让列表闪一下）
       * !mounted         ⇒ 页面已销毁 ⇒ setState 会抛
       *                    （回填是网络往返，回来时页面很可能已经不在了）
       * ```
       */
      if (patched.isEmpty || !mounted) return;
      setState(() {
        _continueList = mergeBackfilled(_continueList, patched);
      });
      debugPrint(
        '[FOLLOW] ★ 标题回填成功 ${patched.length} 条'
        '（已写回 DB ⇒ 下次进页面零网络）',
      );
    } catch (e) {
      // 回填绝不影响主流程 —— 失败只记一行，界面保持占位符
      debugPrint('[FOLLOW] 标题回填跳过: $e');
    }
  }

  // ══════════════════════════════════════════════════════════════════════
  //  task-74 ① 的**测试注入口**（与 `my_shelf.dart:253 debugSetData` 同手法）
  // ══════════════════════════════════════════════════════════════════════
  //
  // # 为什么必须有这两个口子
  //
  // 「标题回填」的触发条件是「`_continueList` 里有**空标题**的行」。
  // 而 `_continueList` 唯一的**生产**来源是 `_load()` 里那三个 FFI：
  // ```text
  // listFavorites(followingOnly: true)
  // listFavorites(followingOnly: false)
  // loadWatchHistory(limit: 20, logTag: 'FOLLOW')
  // ```
  // ★ `flutter test` 里 `sourin_core.dll` 加载失败 ⇒ 三路**必然全失败**
  //   ⇒ `_continueList` 永远是空 ⇒ 回填**根本没机会跑**
  //   ⇒ 「补上了没」「失败会不会崩」「会不会重复打网络」**全都测不到**。
  //
  // # 为什么是**两个**而不是一个
  //
  // ```text
  // debugSetContinueList  注入数据（替代 _load 的第三路）
  // debugRunBackfill      手动跑一次并**等它结束**
  // ```
  // ⚠️ 生产路径里回填是 `unawaited(_backfillTitles())` —— 那个 future
  //    **拿不到** ⇒ 测试没法知道"回填结束了没" ⇒ 必须有一个**可 await**
  //    的入口。否则断言只能靠"多 pump 几帧"猜时间，
  //    而本仓已经因为"猜时间"翻过车（见 `.probe/flutter_test_lock.ps1` 头注释）。
  //
  // ⚠️ 两者都**不改变任何生产行为**：生产路径既不调它们，
  //    也没有任何生产分支依赖它们。

  /// 测试用：直接设定「继续观看」列表（`null` 语义同 `debugSetData`：不动）
  @visibleForTesting
  void debugSetContinueList(List<Progress> list) {
    setState(() {
      _continueList = list;
      _historyCount = list.length;
    });
  }

  /// 测试用：手动跑一次标题回填并**等它结束**
  ///
  /// ⚠️ 直接转发 `_backfillTitles()` —— 故意**不复制**一份逻辑，
  ///    否则测的就不是生产那条路了（那正是"影子测试"）。
  @visibleForTesting
  Future<void> debugRunBackfill() => _backfillTitles();

  /// 测试用：读当前「继续观看」列表（观测回填有没有真的改到状态）
  @visibleForTesting
  List<Progress> get debugContinueList => List.unmodifiable(_continueList);

  static final _extraEpisode = RegExp(
    r'预告|花絮|彩蛋|特辑|片花|先导|纯享|陪看|采访|trailer|teaser|(?:^|[^a-z])(?:pv|cm|mv)(?:$|[^a-z])',
    caseSensitive: false,
  );
  static final _numberedEpisode = RegExp(
    r'^(?:第|ep(?:isode)?)?\s*(\d{1,4})\s*[集话話回期]?$',
    caseSensitive: false,
  );

  /// 底部徽标的总数（追更**还剩多少集没看**，task-40）
  ///
  /// # ★ 与旧实现的区别（用户明确要求改语义）
  ///
  /// 旧：`SourinApi.totalUnread()` → `SUM(unread_count)`
  ///     = "自上次巡检后更新了几集"，且**只在巡检时变**。
  /// 新：Σ(每部剧的 `总集数 − 已看集数`)
  ///     = 用户要的"追更还有多少集没看"。
  ///
  /// ⚠️ 用 `listAllProgress()` 而**不是** `continueWatching()`：
  ///    后者带 `WHERE finished=0 AND position > 5`（store.rs:909），
  ///    会把"已看完的剧"整个滤掉 ⇒ 看完一集后徽标**不会减少**。
  ///
  /// ⚠️ 失败静默（不清零）—— 与 task-36 那条"失败不许清空"同一原则。
  void _refreshUnread(List<Progress> all) {
    try {
      // 进度键按集生成，追更键按作品生成；重看早期集数不应增加未看数。
      final highest = <(String, String), int>{};
      for (final p in all) {
        final title = p.episodeTitle?.trim();
        if (title == null || _extraEpisode.hasMatch(title)) continue;
        final number = episodeNumberFromTitle(title) ??
            int.tryParse(_numberedEpisode.firstMatch(title)?.group(1) ?? '');
        final work = (p.provider, p.nativeId);
        if (number != null && number > (highest[work] ?? 0)) {
          highest[work] = number;
        }
      }
      final byKey = followRemainingByKey(
        following: _following,
        allProgress: [
          for (final f in _following)
            if (highest[(f.provider, f.nativeId)] case final watched?)
              Progress(
                key: f.key,
                provider: f.provider,
                nativeId: f.nativeId,
                title: f.title,
                episodeTitle: '第$watched集',
              ),
        ],
      );
      var sum = 0;
      for (final v in byKey.values) {
        sum += v;
      }
      widget.onUnreadChanged?.call(sum);
      if (mounted && !mapEquals(_remainingByKey, byKey)) {
        setState(() => _remainingByKey = byKey);
      }
      debugPrint('[FOLLOW] 追更还剩 = $sum（${_following.length} 部）');
    } catch (e) {
      debugPrint('[FOLLOW] 取未读数失败（保留旧值）: $e');
    }
  }

  /// 每部追更剧「还剩几集没看」—— 卡片徽标用
  ///
  /// ★ 与底部徽标**同一个** `followRemainingByKey`，避免两处漂。
  ///   ⚠️ 由 `_FavGrid` 通过构造参数接收（它是独立的 StatelessWidget，
  ///      拿不到本 State 的字段）。
  Map<String, int> _remainingByKey = const {};
  Map<String, Progress> _progressByKey = const {};

  /// ★ 追更巡检 —— 自动路径（原「检查更新」按钮的功能搬到这里）
  ///
  /// # 用户要求
  ///
  /// > 追更页面,去掉检查更新,应该是自动更新 这三个模块的数据
  ///
  /// # 为什么不能直接删掉它（这个判断很重要）
  ///
  /// 「检查更新」按钮原先调 `check_updates` —— 它做的是**追更巡检**：
  /// ```text
  /// FollowEngine::check_all  → 逐个追更条目去插件 detail() 拉最新集数
  ///                          → 比对 last_episode_count → 算出"新增 N 集"
  ///                          → 写 unread_count，返回 Vec<UpdateInfo>
  /// ```
  /// ⚠️ 这与 [_load] **不是一回事**：
  /// ```text
  /// _load()         只读本地 DB（3 个 IPC，毫秒级）
  /// check_updates   真的联网问每个插件（20 个源 × detail 超时 20s）
  /// ```
  /// 所以巡检**必须独立调度** —— 只刷新列表的话，"有没有新集"
  /// 永远不会被重新计算，那块「N 部有更新」的提示会永远空着。
  ///
  /// # ★ 调度策略（三档，都与"用户正在看这一页"绑定）
  ///
  /// ```text
  /// ① 节流：距上次巡检 < _sweepInterval → 跳过
  ///    理由：巡检很贵（联网 + 逐条 detail）。切 tab 来回切
  ///    不该每次都触发一轮 20 源的网络请求。
  ///
  /// ② 触发点 = 与 `_load(silent: true)` 完全相同的三处：
  ///    · didChangeDependencies（从详情页/播放页返回）
  ///    · didChangeAppLifecycleState(resumed)（应用回前台）
  ///    · shell 切回本 tab 时调的 `loadAll()`
  ///    理由：这三处正是"用户回到追更页"的全部入口 ——
  ///    巡检要在用户**看得到**的时候做才有意义。
  ///
  /// ③ 不做定时轮询（`Timer.periodic`）
  ///    理由：定时器在页面不可见时也会跑，等于后台空转联网。
  ///    追更数据的"新鲜度"要求不高（新集不会几分钟出一集），
  ///    而代价是实打实的网络请求 —— 不划算。
  /// ```
  ///
  /// ⚠️ 节流窗口 [_sweepInterval] 取 **10 分钟**：
  ///    比"每集更新间隔"（通常几小时~一天）小得多，
  ///    用户任何一次正经回到追更页都会看到最新数据；
  ///    又足够挡住"反复切 tab"造成的重复巡检。
  static const Duration _sweepInterval = Duration(minutes: 10);
  static const String _kLastSweepPrefKey = 'follow.sweep.last_at';
  static const String _kItemSweepPrefKey = 'follow.sweep.items';
  static const int _kMaxPersistedItemSweeps = 128;

  DateTime? _lastSweepAt;
  final Map<String, DateTime> _itemLastSweepAt = <String, DateTime>{};

  void _restorePersistedSweepState() {
    final rawLast = UiPrefs.get(_kLastSweepPrefKey);
    if (rawLast != null) {
      final ms = int.tryParse(rawLast.trim());
      if (ms != null && ms > 0) {
        _lastSweepAt = DateTime.fromMillisecondsSinceEpoch(ms);
      }
    }
    final rawItems = UiPrefs.get(_kItemSweepPrefKey);
    if (rawItems != null && rawItems.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawItems);
        if (decoded is Map) {
          for (final e in decoded.entries) {
            final k = e.key?.toString().trim() ?? '';
            final v = e.value;
            final ms = v is int ? v : int.tryParse('$v');
            if (k.isNotEmpty && ms != null && ms > 0) {
              _itemLastSweepAt[k] = DateTime.fromMillisecondsSinceEpoch(ms);
            }
          }
        }
      } catch (_) {}
    }
  }

  void _persistSweepTimestamp(DateTime at) {
    UiPrefs.set(_kLastSweepPrefKey, at.millisecondsSinceEpoch.toString());
  }

  void _recordItemSweepTimestamps(DateTime at, List<UpdateInfo> updates) {
    final keys = <String>{
      for (final f in _following)
        if (f.key.trim().isNotEmpty) f.key.trim(),
      for (final u in updates)
        if (u.key.trim().isNotEmpty) u.key.trim(),
    };
    if (keys.isEmpty) return;
    for (final k in keys) {
      _itemLastSweepAt.remove(k);
      _itemLastSweepAt[k] = at;
    }
    while (_itemLastSweepAt.length > _kMaxPersistedItemSweeps) {
      _itemLastSweepAt.remove(_itemLastSweepAt.keys.first);
    }
    UiPrefs.set(
      _kItemSweepPrefKey,
      jsonEncode(<String, int>{
        for (final e in _itemLastSweepAt.entries)
          e.key: e.value.millisecondsSinceEpoch,
      }),
    );
  }

  /// 读取某部追更作品最近一次巡检时间（供诊断与测试使用）。
  @visibleForTesting
  DateTime? lastItemSweepAt(String key) => _itemLastSweepAt[key];

  /// 是否需要跑巡检（纯判断，**不发请求** —— 方便单测）
  ///
  /// 抽成独立方法是为了可测：widget 测试里直接断言"什么时候该跑、
  /// 什么时候该跳过"，不用等真实的 10 分钟。
  @visibleForTesting
  bool shouldSweep(DateTime now) {
    final last = _lastSweepAt;
    if (last == null) return true; // 首次必跑
    return now.difference(last) >= _sweepInterval;
  }

  /// 跑一次追更巡检（**节流后**）
  ///
  /// ⚠️ 与 [_load] 分开：`_load` 是"读列表"，这个是"联网算有没有新集"。
  ///    两者互不阻塞 —— 巡检慢（可能十几秒），不该拖住列表显示。
  Future<void> _maybeSweep() async {
    if (!mounted) return;
    final generationAtEntry = _loadGeneration;
    await WidgetsBinding.instance.endOfFrame;
    if (!_ownsLoad(generationAtEntry) || !_canRunRemoteWork) return;
    if (!shouldSweep(DateTime.now())) return;
    // ★ 先记时间再发请求 —— 否则并发调用（切 tab + 回前台同时触发）
    //   会各自看到"没跑过"，于是打两轮巡检
    _lastSweepAt = DateTime.now();
    _persistSweepTimestamp(_lastSweepAt!);
    try {
      final updates = await SourinApi.checkUpdates(maxItems: 50);
      if (!mounted) return;
      _recordItemSweepTimestamps(_lastSweepAt!, updates);
      /*
       * 巡检会改 `unread_count`（新增集数 → 未读），所以要把
       * 列表与底栏徽章一起刷新，否则界面显示的还是巡检前的状态。
       */
      await _load(silent: true);
    } catch (e) {
      /*
       * ⚠️ 自动路径**不弹 toast**：巡检是后台行为，用户没主动点，
       *    失败时弹一个红条只会造成困惑（"我没点它啊？"）。
       *    如实记日志即可 —— 下次回到本页会重试。
       */
      debugPrint('[FOLLOW] 自动巡检失败（下次回本页重试）: $e');
    }
  }

  Future<void> _markRead(Favorite f) async {
    try {
      await SourinApi.markFavoriteRead(f.key);
    } catch (e) {
      debugPrint('[FOLLOW] 标记已读失败: $e');
    }
    await _load();
  }

  /// ★★★ 切换追更开关 —— **已移除**（2026-09-25）
  ///
  /// # 为什么删掉（不是忘了写）
  ///
  /// 用户原话：
  /// > 追更这里 下面的 这两个操作按钮很丑,直接删了吧
  ///
  /// 卡片下面那一行按钮（追更铃铛 / 标记已读 / 取消收藏）整个删掉了，
  /// 所以这个方法没有调用点了。
  ///
  /// # ★ 能力没有丢 —— 它搬到了详情页
  ///
  /// 「开启 / 取消追更」现在从**详情页**操作
  ///（`lib/ui/detail_page.dart` 的 `_toggleFollow`，同样用 `setFollowing`）。
  /// 用户点卡片 → 进详情页 → 在那里追更/收藏，路径是通的。
  ///
  /// ⚠️ 原版（`FollowView.vue:98-127`）那条真 bug 的教训**没有丢**：
  ///    「切追更必须用 `setFollowing`，不能用 `toggleFavorite`」
  ///    （后者有"已删除就复活"的语义，会让取消掉的收藏复活）。
  ///    这条不变量现在由 `lib/ui/detail_page.dart` 守着，
  ///    回归断言在 `test/detail_follow_test.dart` 里已改指到那个文件。

  /// ★ 打开**详情页**（用户要求：三个 tab 点进去都进详情页，不是播放页）
  ///
  /// 用户原话：
  /// > 最近追更 最近收藏 播放历史 点进去都应该进 详情页,而不是播放页
  ///
  /// # 为什么不再走播放页
  ///
  /// 原先三个 tab 的点击**全部**落到 `onPlay` → 直接 push 播放器。
  /// 用户要的是先看详情页（简介 / 选集 / 换源），再决定播哪一集。
  ///
  /// # provider / id 缺失时**如实处理**，不静默
  ///
  /// 老数据可能缺 `provider` / `native_id`。这时**不能**静默什么都不做
  /// —— 用户点了没反应是最难查的表现。所以：记日志 + 明确提示。
  void _openDetailFor(Favorite f) {
    if (f.provider.isEmpty || f.nativeId.isEmpty) {
      debugPrint(
        '[FOLLOW] 无法打开详情：provider="${f.provider}" '
        'id="${f.nativeId}"（数据不完整）',
      );
      _flash('这条记录缺少来源信息，无法打开详情');
      return;
    }
    /*
     * ★★ 顺带清掉未读（**这是删按钮后的必要补偿**，不是新功能）
     *
     * # 为什么必须做
     *
     * `unread_count` 的清零入口，全项目**只有** `mark_favorite_read` 一处，
     * 而它原先唯一的调用点就是被删掉的「标记已读」按钮：
     * ```text
     * lib/core/sourin_api.dart   markFavoriteRead  ← 定义
     * lib/ui/follow_page.dart    _markRead         ← 唯一的调用点（原按钮）
     * rust/.../store.rs:788      UPDATE favorites SET unread_count=0
     * ```
     * 按钮删了但不清未读 → 红点**永远消不掉**，用户只能一直看着它。
     * 那是删按钮引入的**新 bug**，必须一起解决。
     *
     * # 为什么是「打开详情页」这个时机
     *
     * 红点的语义是「有**你还没看过**的更新」。用户点进详情页就是
     * "我来看这个更新了" —— 这是最自然、也最不需要额外 UI 的时机。
     *（原版是让用户点一个 ✓ 按钮；按钮被用户要求删了，
     *  这个时机就是它的等价替代。）
     *
     * ⚠️ 只在 `unreadCount > 0` 时调用 —— 避免每次点卡片都白打一次 IPC。
     */
    if (f.unreadCount > 0) _markRead(f);
    widget.onOpenDetail?.openWork(f.provider, f.nativeId, f.title);
  }

  /// 继续观看 → 详情页（用户要求「播放历史 点进去也应该进详情页」）
  ///
  /// ⚠️ 与 [_openDetailFor] 分开：`Progress` **没有**未读概念
  ///    （未读是「追更」特有的字段，见 `Favorite.unreadCount`），
  ///    所以这里不需要清未读那一步。
  void _openDetailForProgress(Progress p) {
    if (p.provider.isEmpty || p.nativeId.isEmpty) {
      debugPrint(
        '[FOLLOW] 无法打开详情：provider="${p.provider}" '
        'id="${p.nativeId}"（数据不完整）',
      );
      _flash('这条记录缺少来源信息，无法打开详情');
      return;
    }
    final openLocal = widget.onOpenLocalHistory;
    if (p.provider == kProgressLocalProvider && openLocal != null) {
      openLocal(p);
      return;
    }
    final episodeId = p.episodeId;
    final openProgress = widget.onOpenProgressDetail;
    if (episodeId != null && episodeId.isNotEmpty && openProgress != null) {
      openProgress(p.provider, p.nativeId, episodeId);
      return;
    }
    widget.onOpenDetail?.openWork(p.provider, p.nativeId, p.title);
  }

  /// 弹一条操作反馈 —— ★ 2026-10-18（Owner 第 12 条）：改走**统一 toast**
  ///
  /// Owner 原话：「统一toast提示样式,不要自己写,要用自带的」。
  ///
  /// 改前是本页自写的一套（`setState(_toast)` + 4 秒 `Future.delayed` +
  /// build() 里一个 `Positioned` + 黑底 85% 胶囊）。
  /// 现在统一到 `lib/ui/widgets/app_toast.dart` 的 `showAppToast`：
  /// 宿主挂在 `MaterialApp.builder`（Navigator 之外）⇒ 追更页作为
  /// 一个 tab 页也天然能弹，且与设置页/详情页**同一套样式**。
  void _flash(String msg) {
    if (!mounted) return;
    showAppToast(context, msg);
  }

  @override
  Widget build(BuildContext context) {
    // 探针 A/B：legacy=true 时把依赖挂回**本 State**（复刻旧行为：整棵子树重建）。
    if (abLegacyFollowRouteDependency) ModalRoute.isCurrentOf(context);
    return _FollowRouteGate(
      onReturn: refreshOnReturn,
      child: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    final colors = _followColors(context);
    final isTvMode = widget.isTv || Device.isTv;
    final releaseStatuses = <String, String?>{
      for (final f in [..._allFavs, ..._following])
        '${f.provider}:${f.nativeId}': PosterCard.releaseStatusFor(
          note: f.lastEpisodeTitle,
          episodeCount: f.lastEpisodeCount,
        ),
    };

    return Stack(
      children: [
        Padding(
          padding: const EdgeInsets.only(top: Sp.x8).add(Layout.sideInsetOf(context)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // ── 顶部固定页头 ──
              Padding(
                padding: Layout.contentInsetOf(context),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '追更',
                      style: TextStyle(
                        fontSize: FontSizes.xl,
                        fontWeight: FontWeights.semibold,
                        color: colors.onSurface,
                      ),
                    ),
                    const SizedBox(height: Sp.x1),
                    Text.rich(
                      TextSpan(
                        children: [
                          const TextSpan(text: '收藏与追更是'),
                          TextSpan(
                            text: '你自己的数据',
                            style: TextStyle(
                              color: colors.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const TextSpan(text: '，跨设备同步；平台自带历史仅作备份'),
                        ],
                      ),
                      style: TextStyle(
                        fontSize: FontSizes.sm,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: Sp.x5),

              // Selection changes refresh cached data through the existing _selectTab path.
              Padding(
                padding: Layout.contentInsetOf(context),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: _FollowTabs(
                    current: _FollowTab.values.firstWhere(
                      (t) => t.key == _tab,
                      orElse: () => _FollowTab.following,
                    ),
                    countOf: (t) => switch (t) {
                      _FollowTab.following => _following.length,
                      _FollowTab.all => _allFavs.length,
                      _FollowTab.continueWatching =>
                        _historyCount ?? _continueList.length,
                    },
                    onSelect: _selectTab,
                  ),
                ),
              ),
              const SizedBox(height: Sp.x5),

              // ── 下方三页可左右滑动内容区（移除顶部更新大横幅，改为卡片右上角 N集未看 角标）──
              Expanded(
                child: (_loading && !_loadedOnce)
                    ? SingleChildScrollView(
                        padding: EdgeInsets.only(bottom: Sp.bottomBarInset),
                        child: const _FollowSkeleton(),
                      )
                    : PageView(
                        key: const ValueKey('follow-tab-pageview'),
                        controller: _pageController,
                        physics: isTvMode
                            ? const NeverScrollableScrollPhysics()
                            : const PageScrollPhysics(),
                        onPageChanged: _handlePageChanged,
                        children: [
                          _FavGrid(
                            list: _following,
                            emptyTitle: '还没有追更的内容',
                            onOpen: _openDetailFor,
                            remaining: _remainingByKey,
                            progressByKey: _progressByKey,
                            scrollController: _followingScrollController,
                          ),
                          _FavGrid(
                            list: _allFavs,
                            emptyTitle: '还没有收藏',
                            onOpen: _openDetailFor,
                            remaining: _remainingByKey,
                            progressByKey: _progressByKey,
                            scrollController: _allFavsScrollController,
                          ),
                          _ContinueList(
                            list: _continueList,
                            releaseStatuses: releaseStatuses,
                            remaining: historyRemaining,
                            onTap: _openDetailForProgress,
                            scrollController: _continueScrollController,
                          ),
                        ],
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
//  子组件
// ═══════════════════════════════════════════════════════════════════════

/// The same Miuix tab component as the homepage shelf; keys retain data identity.
class _FollowTabs extends StatelessWidget {
  const _FollowTabs({
    required this.current,
    required this.countOf,
    required this.onSelect,
  });
  final _FollowTab current;
  final int Function(_FollowTab) countOf;
  final ValueChanged<_FollowTab> onSelect;

  static const _order = [
    _FollowTab.following,
    _FollowTab.all,
    _FollowTab.continueWatching,
  ];

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => SizedBox(
      width: math.min(ShelfTabs.widthOf(context), constraints.maxWidth),
      child: ShelfTabs(
        selected: _order.indexOf(current),
        counts: [for (final tab in _order) countOf(tab)],
        onSelected: (index) => onSelect(_order[index]),
      ),
    ),
  );
}

enum _FollowTab {
  following('追更', 'following'),
  all('收藏', 'all'),
  continueWatching('历史', 'continue');

  const _FollowTab(this.label, this.key);

  /// 显示文案
  final String label;

  /// ★ 与 `FollowPageState._tab` 对应的字符串 key
  ///
  /// ⚠️ **为什么不直接用 `name`**：状态字段 `_tab` 是既有代码与
  ///    测试都依赖的字符串（`'following'` / `'all'` / `'continue'`），
  ///    而枚举名 `continueWatching` ≠ `'continue'`。
  ///    显式给出 key 让**映射关系只有一处**，改枚举名不会静默改掉状态值。
  final String key;
}

/// 播放记录的**显示标题**（逐级兜底，**永不返回空串**）
///
/// ═══════════════════════════════════════════════════════════════════════
/// ★★★ 为什么追更页也要有它（Owner 报的「？」在**两条**渲染路径上）
/// ═══════════════════════════════════════════════════════════════════════
///
/// Owner 原话：
/// > 播放记录多了几个 显示 ？ 的记录，没有封面没有名字点进去才知道是什么
///
/// # 同一份数据，两个组件各画一遍
///
/// ```text
/// 首页「我的」→ 播放历史 = MyShelf._cards → PosterCard     ✓ task-63 已修
/// 追更页 → 「历史」tab   = _ContinueList → _ContinueCard   ✗ 本条修的就是它
/// ```
/// ★ 两者共用历史预览数据。
///   所以 task-63 只修首页时，Owner 那句投诉在追更页**依然存在**。
///   活库实测（只读）：`srca:3841` `title=''` `cover=NULL`
///   ⇒ 追更页「历史」tab 仍会画出 `?`。
///
/// # 兜底顺序（与 `my_shelf.dart::_historyTitle` **同一套口径**）
///
/// ```text
/// ① p.title        源给的正式名（最好，直接显示）
/// ② p.episodeTitle 退而求其次：至少告诉用户"看到哪一集"
/// ③ '（标题未知）'  ★ 中性、不假装、不像 bug
/// ```
/// ⚠️ ③ **必须存在**，不能只靠 ②：
///    实测那 3 条坏记录 `episode_title` **也是 NULL**
///    （`360:86969` / `srca:3862` / `srca:3841` 三条全为 None）
///    ⇒ 只做 ② 的话它们仍然是空，等于没修。
///
/// # ★ 为什么占位是「（标题未知）」而不是别的
///
/// ```text
/// · 不含 '?' —— ★ Owner 反感的就是那个字符（UI 语义是"出错"，
///   而这里**没有出错**，只是数据里没标题）
/// · 用**全角括号**包裹 ⇒ 一眼看出"这是占位，不是真片名"
///   （若直接写"标题未知"，用户会以为那部片就叫这个）
/// · 中性、不假装、语言一致（本项目 UI 全中文）
/// ```
String progressDisplayTitle(Progress p) {
  if (p.title.trim().isNotEmpty) return p.title;
  final et = historyEpisodeTitle(p);
  if (et != null && et.trim().isNotEmpty) return et;
  return '（标题未知）';
}

/// 播放记录的**「第几集」文案**（与 [progressDisplayTitle] 配对，防重复）
///
/// # 为什么需要它（这是加兜底时**新引入**的边角情况）
///
/// 原写法是 `p.episodeTitle ?? "单集"` —— 单看是对的。
/// 但 [progressDisplayTitle] 现在也会拿 `episodeTitle` 兜底 ⇒
/// ```text
/// title 为空、episodeTitle = "第01集" 时：
///   标题   = "第01集"   ← 兜底来的
///   副标题 = "第01集"   ← 同一句
/// ⇒ 卡片上出现**两遍同样的字**
/// ```
/// ⇒ 副标题必须**知道标题用掉了什么**。
///
/// # 规则（与 `my_shelf.dart::_historySubtitle` 同构）
///
/// ```text
/// ① 标题已经是 episodeTitle（兜底用掉了）⇒ 退回「单集」
/// ② 标题是 p.title 且 episodeTitle 非空   ⇒ 用 episodeTitle（正常情况）
/// ③ 没有 episodeTitle                     ⇒ 用「单集」
/// ```
/// ⚠️ 用**同一个判据函数**（[progressDisplayTitle]）判断"标题用掉了什么"，
///    而不是在这里重写一遍"title 是否为空"—— 否则两处判据会漂。
String progressDisplayEpisode(Progress p) {
  final et = historyEpisodeTitle(p);
  final hasEp = et != null && et.trim().isNotEmpty;
  if (!hasEp) return '单集';
  // ① 标题就是这一集的名字 ⇒ 别再说一遍
  if (progressDisplayTitle(p) == et) return '单集';
  // ② 正常情况：标题是片名，这一栏是集名
  return et;
}

/// 卡片网格的**列数**（三个 tab 共用 —— 一处定义，不会漂）
///
/// # 为什么提成共享函数（task-65）
///
/// Owner 原话：
/// > 追更页面的 追更 收藏 历史，都要是**卡片布局**，不要一行一个，太占用空间了
///
/// 追更 / 收藏 本来就走 `_FavGrid`（`GridView`），只有**历史**是
/// `Column` + 整宽 `Container`（一行一个）。
///
/// ★ 把列数公式提出来而不是在历史那边**再写一遍**，理由是本仓反复踩的
///   "两处同构必须一起改"：
/// ```text
/// 若 _ContinueList 自己写一份 (usable / (posterWidth + Sp.x3)).floor()
///   ⇒ 将来谁调了 posterWidth 或间距，只改一处 ⇒ 两个 tab 列数不同
///   ⇒ 表现是"历史比追更挤/松"，很难被发现是"公式漂了"
/// ```
///
/// ⚠️ 下界 2 保证**极窄屏**也不会退化成一行一个（那正是 Owner 抱怨的形态）；
///    上界 12 防超宽屏上一行几十张。
///
/// # ★ 2026-10 修正：同一个 48 被减了**两次**（task-74⑤ 漏网的那一半）
///
/// 入参 `availableWidth` 的含义是「本区**可用**宽度」，也就是**减过左右
/// 内边距之后**的那个宽度 —— 而它两个调用点传的都是 `LayoutBuilder` 的
/// `c.maxWidth`（外面的 `Padding` 已经把 48 减掉了）。旧实现又减了一次：
/// ```text
/// 1366px 窗口：本区可用宽 = 1366 − 48 = 1318
///   正解  (1318 − 48) / (152 + 16) = 7 列   ← 与原版 CSS `auto-fill` 一致
///   旧实现 (1318 − 0) / (148 + 12) = 8 列   ← 每张卡窄 12px，整行错位
/// ```
///
/// ★★ 2026-10 二次修正：上面那一改只做了一半。
///
/// [Layout.columnsForBand] 的入参是**内容带宽度**（**没**减过内边距 ——
/// 减内边距是在它内部做的），而本函数的入参是**已经减过**的本区可用宽。
/// 两者差一个「两侧内边距」（48）。
///
/// 顺带把 640px 断点、`auto-fill` 的 152/112 列宽下限、`--poster-gap` 间距
/// 一起对齐（该函数的全宽度表已逐值验证过）。
///
/// ⚠️ 传入的必须仍是**本区可用宽度**（`LayoutBuilder` 的 `maxWidth`），
///    不是整窗宽度 —— 本页可能被放进比窗口窄的容器里（见 `_ContinueList`）。
int followGridColumns(double availableWidth) =>
    Layout.columnsForBand(availableWidth);

/// 把「本区可用宽」（= 轨道宽 − 两侧内边距，即 LayoutBuilder 的 maxWidth）
/// 还原成 [Layout.columnsForBand] / [Layout.gapFor] 要的**内容带宽度**。
///
/// ★★ 为什么需要它（2026-10 二次修正）
///
/// 外层 Padding 用的是 Layout.contentInsetOf ⇒ LayoutBuilder 拿到的
/// maxWidth **已经减过一次内边距**，而 [Layout.columnsForBand] /
/// [Layout.gapFor] 的入参是**没减过**的内容带宽度，内部还会再减一次。
/// 少加回这 48 会让窗口在 1400px 附近**少算一列**：
/// ```text
/// 1400px 窗口：本区可用宽 = 1400 − 48 = 1352
///   正解    (1400 − 48 + 16) / (152 + 16) = 1368 / 168 = 8.14 → 8 列
///   只改一半 (1352 + 16) / (152 + 16) = 1320 / 168 = 7.85 → 7 列 ✗
/// ```
double _followBandFor(BuildContext context, double availableWidth) =>
    availableWidth + Layout.contentPaddingOf(context) * 2;

/// All library grids use the real cell width and one title line. The optional
/// context keeps the public geometry helper usable outside a widget while
/// production follows the current text scaler.
double followGridAspect([BuildContext? context, double? width]) {
  final cellWidth = width ?? AppMetrics.posterWidth;
  final height = context == null
      ? CompactShelfCard.defaultHeightForWidth(cellWidth)
      : CompactShelfCard.heightOf(context, cardWidth: cellWidth);
  return cellWidth / height;
}

double _followCellWidth(BuildContext context, double available) {
  final band = _followBandFor(context, available);
  final cols = followGridColumns(band);
  return (available - Layout.gapFor(band) * (cols - 1)) / cols;
}

/// 继续观看（历史）—— **卡片网格**（task-65 从"一行一个"改过来）
///
/// ═══════════════════════════════════════════════════════════════════════
/// ★★★ 改之前是什么样（Owner 原话：「太占用空间了」）
/// ═══════════════════════════════════════════════════════════════════════
///
/// ```dart
/// Column(children: [
///   for (final p in list)
///     Container(   // ← 整宽，一行一个
///       child: Row([封面 60, 标题/进度, ▶]),
///     ),
/// ])
/// ```
/// ⇒ 每条记录占**一整行**（宽 ~1200px），而它只用了左边 ~300px
///   ⇒ 右边 900px 全是空的，一屏只看得到 3-4 条。
///
/// ⇒ 现在改成与 `_FavGrid` **同一套几何**（列数 / aspect 都走共享函数），
///   一屏能看十几条，且三个 tab 视觉一致。
///
/// # ★ 保留的行为（一个都不能丢）
///
/// ```text
/// 封面          仍有（网格里的 AspectRatio(2/3)）
/// 标题          仍有
/// 进度条        仍有（贴在封面**底部**，位置与原来一致）
/// 第N集 · 剩M分钟  仍有（作为副标题）
/// onTap         ★ 仍然是 `onTap(p)` ⇒ `_openDetailForProgress` ⇒ **进详情页**
///                 ⚠️ 不许改成"直接播放" —— Owner 明确要求过：
///                 > 最近追更 最近收藏 播放历史 点进去都应该进 详情页,而不是播放页
/// ```
class _ContinueList extends StatelessWidget {
  const _ContinueList({
    required this.list,
    this.releaseStatuses = const {},
    required this.remaining,
    required this.onTap,
    this.scrollController,
  });

  final List<Progress> list;
  final Map<String, String?> releaseStatuses;
  final String Function(Progress) remaining;
  final void Function(Progress) onTap;
  final ScrollController? scrollController;

  @override
  Widget build(BuildContext context) {
    if (list.isEmpty) {
      return SingleChildScrollView(
        controller: scrollController,
        padding: EdgeInsets.only(bottom: Sp.bottomBarInset),
        child: const _EmptyBlock(
          icon: AppIcons.history,
          title: '还没有观看记录',
          desc: '开始播放后，这里会显示观看记录',
        ),
      );
    }

    return Padding(
      // ★ 窄屏收一档（16）、宽屏 24 —— 与原版 `.container` 的 640px 断点一致
      padding: Layout.contentInsetOf(context),
      child: LayoutBuilder(
        builder: (ctx, c) {
          final cols = followGridColumns(_followBandFor(context, c.maxWidth));
          final gap = Layout.gapFor(_followBandFor(context, c.maxWidth));
          return GridView.builder(
            key: const PageStorageKey('follow-history'),
            controller: scrollController,
            clipBehavior: Clip.hardEdge,
            padding: EdgeInsets.only(
              top: Sp.x2,
              bottom: Sp.bottomBarInset,
            ),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: cols,
              crossAxisSpacing: gap,
              mainAxisSpacing: Sp.x6,
              childAspectRatio: followGridAspect(
                context,
                _followCellWidth(context, c.maxWidth),
              ),
            ),
            itemCount: list.length,
            itemBuilder: (_, i) {
              final p = list[i];
              return _ContinueCard(
                progress: p,
                releaseStatus: releaseStatuses['${p.provider}:${p.nativeId}'],
                remaining: remaining(p),
                onTap: () => onTap(p),
                /*
                 * ★ task-74⑤：把**本格实际宽度**交给卡片，让它按真实显示尺寸解码封面。
                 *
                 * 算式与 `SliverGridDelegateWithFixedCrossAxisCount` 内部逐字同源：
                 *   可用宽 = 总宽 − 间距 × (列数 − 1)，单格宽 = 可用宽 / 列数。
                 * `c.maxWidth` 已经是**减过外层 `contentPadding`** 的本区宽
                 * （`Padding` 在 `LayoutBuilder` 外面）⇒ 这里**不再**减 contentPadding，
                 * 否则会算窄（封面解码尺寸偏小 ⇒ 糊）。
                 */
                coverWidth: (c.maxWidth - gap * (cols - 1)) / cols,
              );
            },
          );
        },
      ),
    );
  }
}

/// 「继续观看」的一张卡（几何与 `PosterCard` 一致，多了**进度条**）
///
/// ⚠️ 单独一个组件而不是塞进 `PosterCard`：`PosterCard` 吃的是
///    `title/cover/subtitle`（领域无关），而这里要画 `percent` 进度条。
///    给 `PosterCard` 加一个"进度"参数会让它认识 `Progress` ——
///    破坏它"不认识任何平台/模型"的定位（见该文件头注释）。
class _ContinueCard extends StatelessWidget {
  const _ContinueCard({
    required this.progress,
    required this.remaining,
    required this.onTap,
    required this.coverWidth,
    this.releaseStatus,
  });

  final Progress progress;
  final String remaining;
  final VoidCallback onTap;
  final double coverWidth;
  final String? releaseStatus;

  @override
  Widget build(BuildContext context) {
    final p = progress;
    final covers = WorkCoverCache.lookupAll(
      provider: p.provider,
      id: p.nativeId,
      title: p.title,
    );
    return CompactShelfCard(
      cardWidth: coverWidth,
      title: progressDisplayTitle(p),
      cover: WorkCoverCache.firstNonEmpty([p.cover, ...covers]),
      fallbackCovers: covers,
      subtitle: '${progressDisplayEpisode(p)} · $remaining',
      badge: p.provider == kProgressLocalProvider ? '本地' : null,
      releaseStatus: releaseStatus,
      percent: p.percent,
      onTap: onTap,
    );
  }
}

/// 收藏 / 追更网格
class _FavGrid extends StatelessWidget {
  const _FavGrid({
    required this.list,
    required this.emptyTitle,
    required this.onOpen,
    this.remaining = const {},
    this.progressByKey = const {},
    this.scrollController,
  });

  final List<Favorite> list;
  final String emptyTitle;

  /// 点卡片 → 打开**详情页**（用户要求，不是播放页）
  final void Function(Favorite) onOpen;

  /// 每部剧「还剩几集没看」（key → 剩余数）
  final Map<String, int> remaining;

  /// 每部追更/收藏匹配到的最新观看进度（key → Progress）
  final Map<String, Progress> progressByKey;

  final ScrollController? scrollController;

  @override
  Widget build(BuildContext context) {
    if (list.isEmpty) {
      return SingleChildScrollView(
        controller: scrollController,
        padding: EdgeInsets.only(bottom: Sp.bottomBarInset),
        child: _EmptyBlock(
          icon: AppIcons.star_border,
          title: emptyTitle,
          desc: '在详情页点击收藏，即可在这里追踪更新',
        ),
      );
    }

    return Padding(
      // ★ 窄屏收一档（16）、宽屏 24 —— 与原版 `.container` 的 640px 断点一致
      padding: Layout.contentInsetOf(context),
      child: LayoutBuilder(
        builder: (ctx, c) => GridView.builder(
          key: PageStorageKey(emptyTitle),
          controller: scrollController,
          clipBehavior: Clip.hardEdge,
          padding: EdgeInsets.only(
            top: Sp.x2,
            bottom: Sp.bottomBarInset,
          ),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: followGridColumns(
              _followBandFor(context, c.maxWidth),
            ),
            // ★ 宽档 16（原版 `--poster-gap`）/ 窄档 12 —— 与 `_ContinueList` 同源
            crossAxisSpacing: Layout.gapFor(
              _followBandFor(context, c.maxWidth),
            ),
            mainAxisSpacing: Sp.x6,
            // Same card geometry for favorites, history and the skeleton.
            childAspectRatio: followGridAspect(
              context,
              _followCellWidth(context, c.maxWidth),
            ),
          ),
          itemCount: list.length,
          itemBuilder: (_, i) {
            final f = list[i];
            final unwatched = remaining[f.key] ?? 0;
            final progress = progressByKey[f.key];
            final coverWidth = _followCellWidth(context, c.maxWidth);
            final releaseStatus = PosterCard.releaseStatusFor(
              note: f.lastEpisodeTitle,
              episodeCount: f.lastEpisodeCount,
            );
            final covers = WorkCoverCache.lookupAll(
              provider: f.provider,
              id: f.nativeId,
              title: f.title,
            );
            return CompactShelfCard(
              cardWidth: coverWidth,
              title: f.title,
              cover: WorkCoverCache.firstNonEmpty([f.cover, ...covers]),
              fallbackCovers: covers,
              subtitle: favoriteProgressSubtitle(
                f,
                progress: progress,
                fallbackSubtitle: releaseStatus == null
                    ? f.lastEpisodeTitle
                    : null,
              ),
              releaseStatus: releaseStatus,
              // 右上角展示 `N集未看` 胶囊角标，左上角数字圆点置 0 避免双角标重复。
              unread: 0,
              badge: unwatched > 0 ? '$unwatched集未看' : null,
              percent: (progress != null && progress.percent > 0)
                  ? progress.percent
                  : null,
              onTap: () => onOpen(f),
            );
          },
        ),
      ),
    );
  }
}

/// ★★ `_MiniButton` —— **已删除**（2026-09-25）
///
/// # 为什么删
///
/// 用户原话：
/// > 追更这里 下面的 这两个操作按钮很丑,直接删了吧
///
/// 这个小组件原先只服务于卡片下那一行按钮（追更铃铛 / 标记已读 /
/// 取消收藏），三个调用点全在那一行里。整行删掉后它没有任何调用点。
///
/// ⚠️ **能力没有丢**，都搬到了详情页（`lib/ui/detail_page.dart`）：
/// ```text
/// 追更 / 取消追更   → 详情页的追更按钮（_toggleFollow，同样用 setFollowing）
/// 取消收藏         → 详情页的收藏按钮（_toggleFav）
/// 标记已读         → ★ 改成"打开详情页时自动清未读"
///                    （见 `_openDetailFor` 里的说明 —— 这是必要的补偿，
///                      否则红点永远消不掉）
/// ```
/// 所以这里删的是**一个 UI 组件**，不是一项能力。
///
/// ⚠️ 保留这段注释（而不是整块删掉不留痕）是为了让后来者能对上
///    "这行按钮去哪了"这个问题 —— 否则下一个代理会以为是自己看漏了。

class _EmptyBlock extends StatelessWidget {
  const _EmptyBlock({
    required this.icon,
    required this.title,
    required this.desc,
  });

  final IconData icon;
  final String title;
  final String desc;

  @override
  Widget build(BuildContext context) {
    final colors = _followColors(context);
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

class _FollowSkeleton extends StatelessWidget {
  const _FollowSkeleton();

  @override
  Widget build(BuildContext context) {
    final colors = _followColors(context);

    return Padding(
      // ★ 与 `_ContinueList` / `_FavGrid` 逐字同一套内边距（640px 断点）
      padding: Layout.contentInsetOf(context),
      /*
       * ★★ 骨架的列数必须与**真实网格**逐值相同，否则"骨架 → 内容"
       *   淡入的那一帧卡片会整体跳位（本仓对这条最敏感，见 task-80）。
       *
       * ⚠️ 这里比 `_ContinueList` / `_FavGrid` **多**引入了一个
       *    `LayoutBuilder`：那两个在 `LayoutBuilder` 里，骨架在外面。
       *    ★ 2026-10-04 起内容带不再封顶（`band == 整窗宽`）⇒ 用 `MediaQuery`
       *    取整窗宽其实也**已经**等价了；保留 `LayoutBuilder` 是为了不动结构，
       *    且将来若恢复 1440 封顶它仍然正确（那时 `MediaQuery` 会算错列数）。
       */
      child: LayoutBuilder(
        builder: (ctx, c) => GridView.builder(
          clipBehavior: Clip.none,
          padding: const EdgeInsets.symmetric(vertical: Sp.x2),
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: followGridColumns(
              _followBandFor(context, c.maxWidth),
            ),
            crossAxisSpacing: Layout.gapFor(
              _followBandFor(context, c.maxWidth),
            ),
            mainAxisSpacing: Sp.x5,
            // ★ 必须与 followGridAspect() 逐值相同（否则骨架→内容卡跳位）
            childAspectRatio: followGridAspect(
              context,
              _followCellWidth(context, c.maxWidth),
            ),
          ),
          itemCount: 8,
          itemBuilder: (_, __) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                    color: colors.onSurface.withValues(alpha: 0.05),
                    borderRadius: Radii.rMd,
                  ),
                ),
              ),
              const SizedBox(height: Sp.x2),
              Container(
                height: 12,
                width: 90,
                decoration: BoxDecoration(
                  color: colors.onSurface.withValues(alpha: 0.05),
                  borderRadius: BorderRadius.circular(6),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
//  Semantic color compatibility for poster content and Miuix interaction surfaces
// ═══════════════════════════════════════════════════════════════════════════

/// 取语义色 —— **优先走 AppThemeScope，未接线时按 Theme.brightness 兜底**
///
/// # ★★★ 为什么需要兜底（2026-10-18 实测，不是防御性编程）
///
/// ```text
/// `AppTheme.of(context)` 在 `lib/design/theme/app_theme.dart:58` 是
/// **刻意不兜底**的 —— 查不到 AppThemeScope 就 `assert` 失败。设计意图正确：
///   > 静默回落会把"忘了包 AppThemeScope"变成"看起来能跑但全是错色"
///
/// 但实测：`AppThemeScope` 在 `lib/` 里**零实例化**（grep 只命中定义处），
/// 根仍是 `MaterialApp`（shell.dart:1930）。⇒ 直接换成 `AppTheme.of`
/// 会让**整个追更页在真机上断言崩溃**，而不是"颜色不对"。
/// ```
///
/// ⇒ 过渡期用本函数：有 scope 就用它（M1 的语义色层），
///   没有就按 `Theme.brightness` 从 `AppPalette` 现造一份。
///   **两者给出的是同一组角色名**，所以调用点 `colors.onSurface` 不用改。
///
/// ⚠️ 等 `shell.dart` 接上 `AppThemeScope` 之后，本函数应退化为
///    `AppTheme.of(context).colors` 一行 —— 那时删掉兜底分支即可。
// TODO(M4): AppThemeScope 接上后本函数退化为 AppTheme.of(context).colors
AppSemanticColors _followColors(BuildContext context) {
  final scope = AppThemeScope.maybeOf(context);
  if (scope != null) return scope.colors;

  /*
   * 兜底：与 AppThemeData 内部完全相同的派生路径（AppColors.derive），
   * 只是原料从 AppPalette 的静态实例来。
   * ★ 不复用 AppThemeData 是为了避免在这里 new 一个 typeface（它要查平台）。
   */
  final isLight = Theme.of(context).brightness == Brightness.light;
  final pal = isLight ? AppPalette.light : AppPalette.dark;
  return AppSemanticColors.derive(
    brightness: isLight ? Brightness.light : Brightness.dark,
    background: pal.background,
    card: pal.card,
    border: pal.border,
    foreground: pal.foreground,
    mutedForeground: pal.mutedForeground,
    primary: pal.primary,
    primaryForeground: pal.primaryForeground,
    error: pal.error,
  );
}



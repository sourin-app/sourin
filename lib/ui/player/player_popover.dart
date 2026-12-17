// ═══════════════════════════════════════════════════════════════════════
//  播放器的「悬浮小窗」（popover）—— 替代原来的弹窗 / 抽屉
// ═══════════════════════════════════════════════════════════════════════
//
//  # 为什么要有这个组件（Owner 2026-10-09 第 12 条）
//
//  > 清晰度,可以像 srcv 或者某长视频站那样,悬浮上去出现一个小小的
//  > 操作窗口,而不是非要弹窗、抽屉,本来就不用展示太多数据,
//  > 干嘛要搞个弹窗
//
//  这些操作（倍速 / 线路 / 字幕 / 音轨 / 弹幕开关）的共同特征是
//  **数据量很小、需要频繁来回切** —— 用全屏 scrim 或 320~380 宽的抽屉
//  装 3~7 行字，是把「选一个」放大成「离开播放页」。
//
//  # 三种输入都要能用（这是本组件存在的理由，不是装饰）
//
//  ```text
//  桌面   悬停 ~150ms 后弹出；鼠标移进面板保持；移出后延迟收起；
//         点一下也能开 / 关（不靠 hover 的人也能用）
//  触摸   点按切换（悬停根本不存在）
//  TV     焦点进入按钮即展开；方向键在选项间移动；Esc / 返回键关闭
//  ```
//
//  ⚠️ 焦点这一路是**必须**的：TV 上没有鼠标，popover 只做「点击展开」
//    就等于功能缺失；方向键走 `Focus` 的默认遍历即可，不额外做 roving。
//
//  # 动画：≤150ms 的淡入 + 6px 位移，不用 BackdropFilter
//
//  `BackdropFilter` 在视频层上代价极高（每帧一次全屏读回），
//  播放器页面绝不加；半透明白/黑卡片就够（某视频站 / 腾讯都是这个观感）。

import 'dart:async';

// ⚠️ 仓库铁律：lib/ 下**禁止** `package:flutter/material.dart`（test/theme_regression_test.dart
//   全文本扫描）；`package:flutter/widgets.dart` / `rendering.dart` 是允许的
//   （material_ui 只 re-export 了 widgets.dart，没有 rendering.dart ⇒ 这里必须显式引）。
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart'
    show
        HardwareKeyboard,
        KeyEvent,
        KeyDownEvent,
        KeyRepeatEvent,
        LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;

import '../tokens.dart';
import '../theme/miuix_palette.dart';
import '../widgets/miuix_controls.dart' as ui;
import '../../design/icons/app_icons.dart';

/// popover 的 id 常量 —— 开关与按钮用**同一份**字符串
class PlayerPopoverIds {
  const PlayerPopoverIds._();

  static const rate = 'rate';
  static const quality = 'quality';
  static const tracks = 'tracks';
  static const more = 'more';
}

/// 一条 popover 选项（值类型由调用点决定）
class PopoverOption<T> {
  const PopoverOption({
    required this.value,
    required this.label,
    this.hint,
    this.checked = false,
    this.enabled = true,
  });

  final T value;
  final String label;

  /// 次要说明（清晰度「1080P · 6Mbps」这种），可空
  final String? hint;

  /// 是否为当前选中项 —— 画对勾 + 高亮
  final bool checked;

  final bool enabled;
}

/// popover 的开合真值源
///
/// ★ 为什么放在 State 里而不是让每个按钮各自 `setState`：
///   Esc / 返回键必须能一次关掉**当前**那个 popover，而页面里同时可能
///   有一个「更多」浮层、一个「线路」popover。真值只有一份才关得掉。
class PopoverController extends ChangeNotifier {
  String? _openId;
  Timer? _closeTimer;
  Object? _closeTimerOwner;
  final Map<Object, String> _focusHolds = <Object, String>{};
  final Map<Object, String> _hoverHolds = <Object, String>{};
  final Map<Object, String> _pointerHolds = <Object, String>{};
  final Map<String, FocusNode> _anchorFocus = <String, FocusNode>{};

  /// 每个 popover 入口的**屏幕矩形**（id → 那枚按钮当前占据的 Rect）
  ///
  /// ★★ OPS-5 ②（Owner 2026-10-10 反馈第 2 条）：面板以前只会贴在窗口右下角，
  ///    因为控制器里**一个几何量都没有**（只有 `_openId`）⇒ 面板无从知道
  ///    按钮在哪。这里补上「按钮在哪」这一半。
  ///
  /// # 为什么是「探针自己写进来」而不是「面板去读按钮的 RenderBox」
  /// ```text
  /// 面板与按钮是**兄弟**（都挂在页面那个整屏 Stack 下）。
  /// 面板布局时去读按钮的 `RenderBox.size` 会撞上框架断言：
  ///   'sizeAccessAllowed': RenderBox.size accessed beyond the scope of
  ///   resize, layout, or permitted parent access
  /// —— 只有父节点才有权读子节点的 size。
  /// ⇒ 反过来：按钮那侧挂一个零尺寸的**探针**（`PopoverAnchorProbe`），
  ///   它在**自己的** `performLayout` / `paint` 里算出自己的屏幕矩形并写进这里。
  ///   底栏在 Stack 里排在面板之前 ⇒ 同一帧内按钮先布局、面板后布局，
  ///   面板读到的永远是**本帧**的几何。
  /// ```
  final Map<String, Rect> _anchorRects = <String, Rect>{};

  /// 谁写的这条矩形（探针的 RenderObject）—— 卸载时用来防止误删新探针的登记
  final Map<String, Object> _anchorOwners = <String, Object>{};

  /// 面板那一层自己的 key —— 把按钮的**全局**矩形换算成面板层的**局部**矩形
  ///
  /// 为什么需要换算：`SingleChildLayoutDelegate` 返回的偏移是相对面板层自己的
  /// 坐标系，而探针量到的是全局坐标。两者只有在「面板层恰好贴在屏幕左上角」
  /// 时才相等（播放页有标题栏 / 安全区时就不等）⇒ 老老实实换算。
  final GlobalKey _layerKey = GlobalKey();

  GlobalKey get layerKey => _layerKey;

  bool _refreshScheduled = false;
  bool _geometryWatchScheduled = false;
  bool _disposed = false;

  /// 当前展开的按钮 id（null = 都没展开）
  String? get openId => _openId;

  bool isOpen(String id) => _openId == id;

  /// 探针上报自己的**全局**矩形（由 `_RenderPopoverAnchorProbe` 在自己的 paint 里调用）
  ///
  /// ⚠️ 这里**不能同步 notifyListeners()**：paint 之后同帧还有别的事要做，
  ///    同步唤醒监听者会在帧中途再排一次 build。改成**帧后**通知，
  ///    且只在矩形**真的变了**时才排（否则每帧都通知 = 每帧都重建）。
  void reportAnchorRect(String id, Object owner, Rect globalRect) {
    if (_disposed) return;
    final layer = _layerBox;
    final rect = layer == null
        ? globalRect
        : layer.globalToLocal(globalRect.topLeft) & globalRect.size;
    final changed = _anchorRects[id] != rect;
    _anchorOwners[id] = owner;
    _anchorRects[id] = rect;
    if (changed) _scheduleRefresh();
  }

  RenderBox? get _layerBox {
    // This key belongs to CustomSingleChildLayout, a RenderObjectElement.
    // It remains registered briefly while deactivated; findRenderObject()
    // would assert before we could reject its detached render object.
    final element = _layerKey.currentContext;
    final ro = element is RenderObjectElement ? element.renderObject : null;
    return ro is RenderBox && ro.attached ? ro : null;
  }

  /// ★★★ CR-10（CodeRabbit 未解决线程）：锚点几何**变化之后**必须重新量取。
  ///
  /// # 为什么单靠探针的 paint 上报不够
  /// ```text
  /// 祖先里有一层 repaint boundary（生产里就是底栏外面那层 Opacity，
  /// player_bottom_bar.dart:311；RenderOpacity.isRepaintBoundary == alpha > 0，
  /// proxy_box.dart:884）时，框架在 object.dart 的 _compositeChild 里
  /// 只改 childOffsetLayer.offset 就把**整棵子层**复用掉 ⇒ 子树（含探针）
  /// 的 paint **一次都不跑** ⇒ 控制器留着旧矩形，面板停在旧位置。
  /// （实测：把底栏整体平移 220px，按钮跑到 512..592，面板仍停在 644..812。）
  /// ```
  ///
  /// # 这条防线：面板开着时，每帧自己复核一次几何
  /// ```text
  /// 只搭「下一帧发生时的顺风车」：每帧结束后自己量一次（globalToLocal 走的是
  /// 逐级 applyPaintTransform，**不受层复用影响**），跟控制器里存的对一下，
  /// 不一样就通知面板挪位。
  ///
  /// 为什么这样比探针可靠：探针的 paint 只在「子树真的重画」时跑，而这条路径
  /// 依赖的正是「子树没重画」；反过来由消费者（控制器）主动量，
  /// 无论框架走的是重画还是层复用，读到的都是本帧的真值。
  ///
  /// 成本：每帧一次 Rect 比较 + 一次 localToGlobal（面板关着时 _openId 为 null
  /// 直接返回，一个字节都不量）。**不排帧、不重绘**。
  /// ```
  void watchAnchorGeometry() {
    if (_disposed || _openId == null || _geometryWatchScheduled) return;
    // Opening another panel before the pending callback runs must reuse the
    // same watcher. Otherwise each switch adds a permanent callback chain.
    _geometryWatchScheduled = true;
    /*
     * ⚠️ 用 addPostFrameCallback 而**不是** scheduleFrameCallback：
     *    后者会 `scheduleFrame()` ⇒ 每帧都排一帧 ⇒ 应用永远不进入 idle
     *    （实测：测试结束时报 "An animation is still running even after the
     *    widget tree was disposed. There was one transient callback left."，
     *    真机上则是永久 60fps 空转、白耗电）。
     *    这里只搭「下一帧发生时的顺风车」：没有帧就不跑，也不去排帧。
     */
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _geometryWatchScheduled = false;
      if (_disposed || _openId == null) return;
      /*
       * 自己量一次（走 globalToLocal ⇒ 逐级 applyPaintTransform，
       * 不受「祖先整层复用」影响），跟控制器里存的对一下；
       * 不一样就通知面板挪位。
       * 每帧成本 = 一次 Rect 比较 + 一次 localToGlobal，不排帧、不重绘。
       */
      final id = _openId;
      final owner = id == null ? null : _anchorOwners[id];
      final layer = _layerBox;
      if (id != null &&
          owner is RenderBox &&
          owner.attached &&
          owner.hasSize &&
          layer != null) {
        final rect =
            layer.globalToLocal(owner.localToGlobal(Offset.zero)) & owner.size;
        if (_anchorRects[id] != rect) {
          _anchorRects[id] = rect;
          notifyListeners();
        }
      }
      watchAnchorGeometry(); // 面板还开着 ⇒ 继续盯下一帧
    });
  }

  /// 帧后刷新面板位置（窗口缩放 / 横竖屏切换后按钮挪了位，面板要跟着挪）
  void _scheduleRefresh() {
    if (_refreshScheduled || _disposed) return;
    _refreshScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _refreshScheduled = false;
      if (!_disposed) notifyListeners();
    });
  }

  /// 探针卸载时注销（只在自己还是登记人时才删）
  void forgetAnchorRect(String id, Object owner) {
    if (!identical(_anchorOwners[id], owner)) return;
    _anchorOwners.remove(id);
    _anchorRects.remove(id);
  }

  /// 当前展开那枚按钮的屏幕矩形（还没上报 / 已卸载 ⇒ null）
  Rect? anchorRectOf(String? id) => id == null ? null : _anchorRects[id];

  void toggle(String id) {
    _closeTimer?.cancel();
    if (_openId == id) {
      close();
    } else {
      _openId = id;
      notifyListeners();
      watchAnchorGeometry();
    }
  }

  /// 悬停到期时**只展开、不切换**（此时若已展开就什么都不做）
  void toggleOpen(String id) {
    _closeTimer?.cancel();
    if (_openId == id) return;
    _openId = id;
    notifyListeners();
    watchAnchorGeometry();
  }

  void close({bool restoreFocus = false}) {
    _closeTimer?.cancel();
    final id = _openId;
    if (id == null) return;
    // Only return focus from a keyboard interaction inside this panel.
    final anchor = _anchorFocus[id];
    if (restoreFocus &&
        _focusHolds.containsValue(id) &&
        FocusManager.instance.highlightMode == FocusHighlightMode.traditional &&
        anchor?.context != null) {
      anchor!.requestFocus();
    }
    _openId = null;
    notifyListeners();
  }

  /// 指针**进了面板** —— 取消「收起」计时
  void holdOpen() {
    _closeTimer?.cancel();
    _closeTimerOwner = null;
  }

  /// All pointer regions share the same lifetime; a late anchor exit must not
  /// close the panel after the pointer has already entered its surface.
  void setHoverWithin(Object owner, {required bool hovering, String? id}) {
    if (hovering && (id ?? _openId) != null) {
      _hoverHolds[owner] = (id ?? _openId)!;
      holdOpen();
    } else {
      _hoverHolds.remove(owner);
    }
  }

  /// Pointer capture retains a drag even when it leaves the surface.
  void setPointerPressed(Object owner, {required bool pressed}) {
    if (pressed && _openId != null) {
      _pointerHolds[owner] = _openId!;
      holdOpen();
    } else {
      _pointerHolds.remove(owner);
    }
  }

  bool get _heldOpen =>
      _focusHolds.containsValue(_openId) ||
      _hoverHolds.containsValue(_openId) ||
      _pointerHolds.containsValue(_openId);

  /// Editing or keyboard navigation keeps this panel open even when the mouse
  /// leaves its anchor. Explicit close/toggle still takes effect immediately.
  void setFocusWithin(Object owner, {required bool focused}) {
    if (focused && _openId != null) {
      _focusHolds[owner] = _openId!;
      holdOpen();
    } else {
      _focusHolds.remove(owner);
    }
  }

  /// A panel can disappear while its focus-loss notification is pending.
  /// Cancel only that panel's delayed close, not a newer anchor's request.
  void releaseFocusOwner(Object owner) {
    _focusHolds.remove(owner);
    _hoverHolds.remove(owner);
    _pointerHolds.remove(owner);
    if (identical(_closeTimerOwner, owner)) {
      _closeTimer?.cancel();
      _closeTimerOwner = null;
    }
  }

  /// 指针**离开了面板** —— 重新武装收起计时
  void armClose({Object? owner}) {
    if (_openId == null || _heldOpen) return;
    _closeTimer?.cancel();
    _closeTimerOwner = owner;
    _closeTimer = Timer(closeDelay, () {
      if (!_heldOpen) close();
    });
  }

  /*
   * ══════════════════════════════════════════════════════════════════════
   * ★★★ 2026-10-13（Owner）：250ms -> 450ms
   * ══════════════════════════════════════════════════════════════════════
   *
   * Owner 原话（逐字）：
   * ```text
   * > 这个悬浮窗距离底部太多了,往上挪的过程中就可能悬浮窗关闭了
   * ```
   *
   * # 250ms 为什么不够
   * ```text
   * 按钮上沿 ↔ 面板下沿之间有一条 `spacing = Sp.x2 = 8px` 的真空
   * （player_bottom_bar.dart 的 `spacing: Sp.x2`）。
   * 指针从按钮挪进面板**必须横穿它**，而在这 8px 里两边都不是 hover 区
   * ⇒ onExit ⇒ armClose 起计时。
   * 250ms 内没走到面板 ⇒ 关。Owner 观感就是"往上挪的过程中自己关了"。
   * ```
   *
   * # 为什么是 450ms（不是无限长）
   * ```text
   * 太长 ⇒ 鼠标早移开、面板还赖着 ⇒ 观感是"关不掉"。
   * 450ms 约等于"从容地挪 300px"所需时间，够跨 8px 缝。
   * ★ 与 `hoverDelay`(150ms) 不对称是**有意的**：
   *   进入要"跟手"，离开要"宽容"（急着关才是 bug）。
   * ```
   *
   * ⚠️ 试过但**失败**的两种"填缝"方案（详见 `_PopoverKeepAliveState` 类文档）：
   *    面板侧补桥（两个 MouseRegion 有竞态 / 一个 MouseRegion 框不住溢出）。
   *    按钮侧包 Column 补桥会改布局、破坏按钮在底栏 Row 里的排布。
   * ⇒ 本版只调这个延时值 —— 最小、最安全、不改任何几何。
   */
  static const Duration closeDelay = Duration(milliseconds: 450);

  @override
  void dispose() {
    _disposed = true;
    _closeTimer?.cancel();
    _focusHolds.clear();
    _hoverHolds.clear();
    _pointerHolds.clear();
    _anchorFocus.clear();
    super.dispose();
  }
}

/// 面板外观 —— 某视频站 / 某长视频站那一档
class PlayerPopoverSurface extends StatelessWidget {
  const PlayerPopoverSurface({
    super.key,
    required this.child,
    this.width = 168,
  });

  final Widget child;
  final double width;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: width,
      child: miuix.MiuixTheme(
        data: miuixThemeData(Brightness.dark),
        child: miuix.MiuixCard(
          cornerRadius: Radii.lg,
          insideMargin: const EdgeInsets.symmetric(vertical: Sp.x2),
          child: child,
        ),
      ),
    );
  }
}

/// 面板里的一行
class PopoverRow extends StatelessWidget {
  const PopoverRow({
    super.key,
    required this.label,
    this.hint,
    this.checked = false,
    this.checkedColor = const Color(0xFF32C7FF),
    this.onTap,
    this.focusNode,
  });

  final String label;
  final String? hint;
  final bool checked;
  final Color checkedColor;
  final VoidCallback? onTap;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    return MergeSemantics(
      child: Semantics(
        selected: checked,
        child: ui.TextButton(
          focusNode: focusNode,
          onPressed: onTap,
          style: ui.TextButton.styleFrom(
            minimumSize: const Size(0, 38),
            padding: const EdgeInsets.symmetric(
              horizontal: Sp.x3,
              vertical: Sp.x2,
            ),
            shape: RoundedRectangleBorder(borderRadius: Radii.rSm),
            backgroundColor: checked
                ? checkedColor.withAlpha(0x18)
                : Colors.transparent,
            foregroundColor: const Color(0xFFF2F2F2),
            disabledForegroundColor: const Color(0xFF7A7A7A),
          ),
          child: Row(
            children: [
              // ★ 固定宽度的对勾槽：勾与不勾时文字**不左右跳**
              SizedBox(
                width: 18,
                child: checked
                    ? Icon(
                        AppIcons.check,
                        size: 15,
                        color: checkedColor,
                      )
                    : null,
              ),
              const SizedBox(width: Sp.x1),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: onTap == null
                        ? const Color(0xFF7A7A7A)
                        : const Color(0xFFF2F2F2),
                    fontSize: FontSizes.sm,
                  ),
                ),
              ),
              if (hint != null && hint!.isNotEmpty) ...[
                const SizedBox(width: Sp.x2),
                Text(
                  hint!,
                  style: const TextStyle(
                    color: Color(0xFF8C8C8C),
                    fontSize: FontSizes.cap,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 面板里的分组标题（紧凑，不抢视线）
class PopoverGroupLabel extends StatelessWidget {
  const PopoverGroupLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(Sp.x3, Sp.x2, Sp.x3, Sp.x1),
    child: Text(
      text,
      style: const TextStyle(color: Color(0xFF8C8C8C), fontSize: FontSizes.cap),
    ),
  );
}

/// 面板与按钮之间的分隔线
class PopoverDivider extends StatelessWidget {
  const PopoverDivider({super.key});

  @override
  Widget build(BuildContext context) => const Padding(
    padding: EdgeInsets.symmetric(vertical: Sp.x1, horizontal: Sp.x2),
    child: ui.Divider(height: 1, color: Color(0x1FFFFFFF)),
  );
}

/// 淡入 + 6px 位移（≤150ms）
///
/// ★ 用 `TweenAnimationBuilder` 而不是逐帧 `setState`：面板内容（含列表）只在
///   「开 / 关」时重建一次，动画帧只驱动 Opacity/Transform。
/// ★ 面板整体放在 `IgnorePointer` 里而不是靠 opacity 归零 ——
///   否则透明的那一帧仍然吃掉画面左上角的点击（这是「残留」的第二层）。
class PopoverMotion extends StatelessWidget {
  const PopoverMotion({
    super.key,
    required this.visible,
    required this.child,
    this.placement = PopoverPlacement.above,
    this.onEnd,
  });

  final bool visible;
  final Widget child;
  final PopoverPlacement placement;
  final VoidCallback? onEnd;

  /// 进场位移的方向：上方弹出的往**下**落一点，下方弹出的往**上**升一点
  Offset get _offset => placement == PopoverPlacement.above
      ? const Offset(0, -6)
      : const Offset(0, 6);

  @override
  Widget build(BuildContext context) {
    // ★ 用框架自带的两条隐式动画，而不是自己驱动一条 Tween：
    //    的 child 只在 tween **端点变化**时重建，
    //   加上第一帧 t=0 直接返回 shrink，那条写法在「开关来回切」时会出现
    //   首帧空档与硬切。AnimatedOpacity / AnimatedSlide 的端点语义清楚。
    return IgnorePointer(
      ignoring: !visible,
      child: AnimatedSlide(
        duration: Motion.fast,
        curve: Motion.easeOut,
        offset: visible ? Offset.zero : _offset / 24,
        child: AnimatedOpacity(
          duration: Motion.fast,
          curve: Motion.easeOut,
          opacity: visible ? 1 : 0,
          onEnd: onEnd,
          child: ExcludeFocus(
            excluding: !visible,
            child: ExcludeSemantics(excluding: !visible, child: child),
          ),
        ),
      ),
    );
  }
}

enum PopoverPlacement { above, below }

/// 面板自身的「移入保持」壳
///
/// ★ 指针从按钮挪进面板的路上会经过一小段空白（按钮上沿到面板下沿之间的缝）。
///   没有这层壳，`PopoverAnchorButton` 的 250ms 收起计时会在指针**还没进面板**
///   时到点 ⇒ 面板消失、用户永远点不进去。
/// ⇒ 这层壳在**指针进面板**的那一刻取消那个计时。
class PopoverKeepAlive extends StatefulWidget {
  const PopoverKeepAlive({
    super.key,
    required this.controller,
    required this.child,
  });

  final PopoverController controller;
  final Widget child;

  @override
  State<PopoverKeepAlive> createState() => _PopoverKeepAliveState();
}

class _PopoverKeepAliveState extends State<PopoverKeepAlive> {
  bool _pointerInside = false;
  bool _focused = false;
  bool _keyboardIntent = false;
  final Map<int, PointerDeviceKind> _pressedPointers =
      <int, PointerDeviceKind>{};
  final FocusNode _focusNode = FocusNode(
    canRequestFocus: false,
    skipTraversal: true,
    debugLabel: 'Player popover contents',
  );

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addEarlyKeyEventHandler(_observeKeyboardIntent);
  }

  // Child controls may consume keys before Focus.onKeyEvent bubbles. Observe
  // the event before traversal moves focus into this panel, then keep the hold
  // scoped to this node when its focus-change callback runs.
  KeyEventResult _observeKeyboardIntent(KeyEvent event) {
    if (widget.controller.openId != null &&
        (event is KeyDownEvent || event is KeyRepeatEvent)) {
      _keyboardIntent = true;
      _syncFocusHold();
      // The panel is a sibling above the bar. Reading-order traversal from
      // its anchor otherwise visits unrelated bar/sidebar buttons first.
      // Transfer only an explicit forward Tab from this panel's own anchor;
      // opening by hover or pointer must leave the current focus untouched.
      final keyboard = HardwareKeyboard.instance;
      final anchor = widget.controller._anchorFocus[widget.controller.openId];
      if (event.logicalKey == LogicalKeyboardKey.tab &&
          !keyboard.isShiftPressed &&
          !keyboard.isControlPressed &&
          !keyboard.isAltPressed &&
          !keyboard.isMetaPressed &&
          anchor?.hasPrimaryFocus == true) {
        final first = _focusNode.traversalDescendants.firstOrNull;
        if (first != null) {
          FocusTraversalPolicy.defaultTraversalRequestFocusCallback(first);
          return KeyEventResult.handled;
        }
      }
    }
    return KeyEventResult.ignored;
  }

  bool get _editingFocus {
    final context = FocusManager.instance.primaryFocus?.context;
    return context?.widget is EditableText ||
        context?.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  void _syncFocusHold() {
    widget.controller.setFocusWithin(
      this,
      focused: _focused && (_keyboardIntent || _editingFocus),
    );
  }

  void _onFocusChange(bool focused) {
    _focused = focused;
    if (!focused) _keyboardIntent = false;
    _syncFocusHold();
    if (!focused && !_pointerInside) widget.controller.armClose(owner: this);
  }

  void _endPointer(int pointer) {
    final kind = _pressedPointers.remove(pointer);
    widget.controller.setPointerPressed(
      this,
      pressed: _pressedPointers.isNotEmpty,
    );
    _syncFocusHold();
    // Touch, stylus and remote interactions have no hover exit to dismiss on.
    if (kind == PointerDeviceKind.mouse && !_pointerInside) {
      widget.controller.armClose(owner: this);
    }
  }

  @override
  void didUpdateWidget(covariant PopoverKeepAlive oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.releaseFocusOwner(this);
      _syncFocusHold();
      widget.controller.setHoverWithin(this, hovering: _pointerInside);
      widget.controller.setPointerPressed(
        this,
        pressed: _pressedPointers.isNotEmpty,
      );
    }
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_observeKeyboardIntent);
    widget.controller.releaseFocusOwner(this);
    _focusNode.dispose();
    super.dispose();
  }

  /// 焦点保活不改变几何；鼠标区域仍不在这里补桥。
  ///
  /// # 试过、且实测失败的三版（记下免得后人重走）
  /// ```text
  /// ① 面板 MouseRegion + 桥 MouseRegion（两个 region）:
  ///    跨边界必有 exit/enter，**顺序不可控**（实测 armClose 赢）⇒ 仍会关。
  /// ② 单 MouseRegion + Stack{child, Positioned(bottom:-12)}:
  ///    `MouseRegion` 命中盒**只认自己 size**，Positioned 溢出部分不在盒里
  ///    ⇒ 实测 getRect(MouseRegion) 只到面板下沿 ⇒ 进桥 = 离开区域。
  /// ③ 单 MouseRegion + Column{child, SizedBox(12)}（把桥并进布局盒）:
  ///    命中盒**确实**高了 12px，但 `_PopoverAnchorDelegate` 用 childSize.height
  ///    定位 ⇒ 即便在 delegate 里减掉 12px，**面板也不再居中到按钮**
  ///    （实测：面板中心 704 ≠ 按钮中心 207 ⇒ 锚点上报路径被这条改变打断）。
  /// ```
  /// ⇒ 结论：桥这条路在本仓的 popover 架构里**代价大于收益**。
  ///   保留**唯一**那个安全改动：`PopoverController.closeDelay` 250ms → 450ms
  ///   （见那里的推导）—— 它只改"给多少时间"，不动任何几何。
  @override
  Widget build(BuildContext context) => Focus(
    focusNode: _focusNode,
    canRequestFocus: false,
    skipTraversal: true,
    onFocusChange: _onFocusChange,
    onKeyEvent: (_, event) {
      if (event is KeyDownEvent &&
          event.logicalKey == LogicalKeyboardKey.escape &&
          widget.controller.openId != null) {
        widget.controller.close(restoreFocus: true);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    },
    child: MouseRegion(
      onEnter: (_) {
        _pointerInside = true;
        widget.controller.setHoverWithin(this, hovering: true);
      },
      onExit: (_) {
        _pointerInside = false;
        widget.controller.setHoverWithin(this, hovering: false);
        widget.controller.armClose(owner: this);
      },
      child: Listener(
        onPointerDown: (event) {
          _keyboardIntent = false;
          _pressedPointers[event.pointer] = event.kind;
          widget.controller.setPointerPressed(this, pressed: true);
          _syncFocusHold();
        },
        onPointerUp: (event) => _endPointer(event.pointer),
        onPointerCancel: (event) => _endPointer(event.pointer),
        // Keep menu rows consecutive in keyboard traversal even when the
        // player's controls or retained detail panel overlap their y positions.
        child: FocusTraversalGroup(child: widget.child),
      ),
    ),
  );
}

/// 悬停 ~150ms 展开的入口按钮（桌面）
///
/// # 三种输入的分工（同一个按钮上）
/// ```text
/// 悬停 150ms   → 展开（`_openHoverTimer`）——「鼠标只是路过就弹出」是 某视频站的观感
/// 移出         → 250ms 后收起（`_closeHoverTimer`）—— 给「从按钮挪进面板」留路
/// 点击 / 确认键 → 切换（`_onTap`）—— 触摸与 TV 走这条；桌面也支持不靠悬停
/// ```
///
/// ⚠️ 那 250ms 的延迟**不能省**：某视频站/腾讯的按钮与面板之间有一条空隙，
///   用户要移过那条缝；零延迟会让指针一离开按钮面板就消失，永远点不进去。
///
/// # 为什么不用 `MenuAnchor` / `Tooltip`
/// `MenuAnchor` 会把菜单挂到 overlay 里（层级与命中测试都另起一套），
/// 而这里要的是「贴在按钮上方、跟着按钮走」的小卡片；自己挂在一个
/// `Stack` 里位置更可控、也更容易做交叉淡出。
/// 锚点探针 —— 把「这枚按钮在屏幕上的矩形」上报给 `PopoverController`。
///
/// ★★ OPS-5 ②：面板与按钮是兄弟节点，面板**不能**去读按钮的 `RenderBox`
///    （框架断言：只有父节点有权读子节点 size —— 实测报错原文：
///    'sizeAccessAllowed': RenderBox.size accessed beyond the scope of
///    resize, layout, or permitted parent access）。
///    反过来让按钮自己上报：探针在**自己的** `paint` 里算 `offset & size`，
///    这两个量它自己有权读；且 Stack 的子件按顺序布局绘制 ⇒ 按钮先于面板
///    完成绘制，面板同一帧就能拿到本帧的正确矩形。
///
/// 为什么是 `paint` 而不是 `performLayout`：`paint` 时自己的 `size` 已定稿，
/// 祖先链的布局也全部完成（不会读到半成品）。零尺寸、不拦截命中测试，
/// 对按钮本身没有任何影响。
class _PopoverAnchorProbe extends SingleChildRenderObjectWidget {
  const _PopoverAnchorProbe({
    required this.controller,
    required this.id,
    required super.child,
  });

  final PopoverController controller;
  final String id;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderPopoverAnchorProbe(controller: controller, id: id);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderPopoverAnchorProbe renderObject,
  ) => renderObject
    ..controller = controller
    ..id = id;
}

class _RenderPopoverAnchorProbe extends RenderProxyBox {
  _RenderPopoverAnchorProbe({
    required PopoverController controller,
    required String id,
  }) {
    // ⚠️ 不能写成 `this._controller` 初始化形参：下面有同名 setter，
    //    初始化形参会和 setter 冲突（analyzer: prefer_initializing_formals
    //    在这条上无法满足，故在构造函数体里赋值并显式豁免）。
    // ignore: prefer_initializing_formals
    _controller = controller;
    // ignore: prefer_initializing_formals
    _id = id;
  }

  late PopoverController _controller;
  set controller(PopoverController value) {
    if (identical(_controller, value)) return;
    _controller.forgetAnchorRect(_id, this);
    _controller = value;
  }

  late String _id;
  set id(String value) {
    if (_id == value) return;
    _controller.forgetAnchorRect(_id, this);
    _id = value;
  }

  bool _reported = false;

  /// 上一次上报的**全局**矩形 —— 只在真的变了的时候才上报
  Rect? _lastGlobalRect;

  /// 正在上报（防重入：`localToGlobal` 要沿祖先链走，本类自己也在链上）
  bool _reporting = false;

  /// 把**此刻**的全局矩形重新量一遍并上报
  ///
  /// ★★ CR-10（CodeRabbit 未解决线程）：原来这段只在 [paint] 里跑，
  ///    而**祖先只改偏移**时框架根本不会重跑子树的 paint。
  /// ```text
  /// 生产里的祖先链上有 Opacity（底栏的淡入淡出），而
  /// RenderOpacity.isRepaintBoundary == (alpha > 0) —— 淡入完成后它就是一个
  /// **repaint boundary**。此时把底栏整体平移（滑入/滑出、舞台缩放）只会让
  /// 它的偏移变，框架在 object.dart 的 _compositeChild 里直接
  /// childOffsetLayer.offset = offset 复用整个子层 ⇒
  /// 子树（含本探针）的 paint **一次都不跑** ⇒ 控制器留着旧矩形，
  /// 面板停在旧位置（实测：底栏平移 220px 后面板停在离按钮 220px 处）。
  /// ```
  /// ⇒ 两条补救：
  ///   ① 这里多挂一条 [applyPaintTransform]（祖先在算这一支的全局变换时
  ///      必然被走过；语义树开着时就会经过，真机上是每帧的常态）；
  ///   ② 更要紧的是消费者侧：`PopoverController.watchAnchorGeometry()`
  ///      在面板开着时每帧自己复核一次几何 —— 无论框架走的是重画还是
  ///      层复用，读到的都是本帧真值。
  void _report() {
    if (_reporting || !attached || !hasSize) return;
    if (size.width <= 0 || size.height <= 0) return;
    _reporting = true;
    try {
      final Rect globalRect = localToGlobal(Offset.zero) & size;
      if (globalRect == _lastGlobalRect) return;
      _lastGlobalRect = globalRect;
      _reported = true;
      _controller.reportAnchorRect(_id, this, globalRect);
      /*
       * 让本节点也重画一次。
       *
       * ⚠️ 绘制期（`paint` 里）**绝不能**调 —— `object.dart` 在 `paint` 返回后
       *    立刻断言 `!_needsPaint`（"The paint() method didn't mark us dirty
       *    again"），在那里标脏会直接抛断言。
       *    只有**布局期**那条路径允许（那时本帧还没进绘制阶段）。
       */
    } finally {
      _reporting = false;
    }
  }

  @override
  void performLayout() {
    // 重新布局 = 几何可能整体变了 ⇒ 清掉去重记录，让下一次上报一定发出
    _lastGlobalRect = null;
    super.performLayout();
  }

  @override
  void applyPaintTransform(RenderObject child, Matrix4 transform) {
    // ★ 布局/变换期的另一条上报路径（见 [_report] 的长注释）
    _report();
    super.applyPaintTransform(child, transform);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    // 自己的 size + 自己的 offset（= 相对最近的 repaint boundary / 祖先）
    // ⇒ 换算成**全局**坐标再上报，控制器那边再换算成面板层的局部坐标。
    _report();
    super.paint(context, offset);
  }

  @override
  void detach() {
    _lastGlobalRect = null;
    if (_reported) _controller.forgetAnchorRect(_id, this);
    super.detach();
  }
}

class PopoverAnchorButton extends StatefulWidget {
  const PopoverAnchorButton({
    super.key,
    required this.controller,
    required this.id,
    required this.child,
    this.tooltip,
    this.focusNode,
  });

  final PopoverController controller;

  /// 与 `PopoverController.toggle` 用的同一个 id
  final String id;
  final Widget child;
  final String? tooltip;
  final FocusNode? focusNode;

  @override
  State<PopoverAnchorButton> createState() => PopoverAnchorButtonState();
}

class PopoverAnchorButtonState extends State<PopoverAnchorButton> {
  Timer? _openTimer;
  Timer? _closeTimer;

  /// 悬停展开的等待时间 —— 150ms：某视频站那一档，短到像"跟手"，长到不会路过就弹
  static const Duration hoverDelay = Duration(milliseconds: 150);

  /// 移出后收起的等待 —— 与 `PopoverController.closeDelay` 同一份
  static const Duration closeDelay = PopoverController.closeDelay;

  bool get _isOpen => widget.controller.isOpen(widget.id);

  void _registerFocus() {
    final node = widget.focusNode;
    if (node != null) widget.controller._anchorFocus[widget.id] = node;
  }

  void _unregisterFocus(PopoverAnchorButton anchor) {
    final nodes = anchor.controller._anchorFocus;
    if (identical(nodes[anchor.id], anchor.focusNode)) nodes.remove(anchor.id);
  }

  @override
  void initState() {
    super.initState();
    _registerFocus();
  }

  @override
  void didUpdateWidget(covariant PopoverAnchorButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.id != widget.id ||
        oldWidget.controller != widget.controller ||
        oldWidget.focusNode != widget.focusNode) {
      _unregisterFocus(oldWidget);
      _registerFocus();
    }
  }

  @override
  void dispose() {
    _unregisterFocus(widget);
    _openTimer?.cancel();
    _closeTimer?.cancel();
    widget.controller.releaseFocusOwner(this);
    super.dispose();
  }

  void _armOpen() {
    _closeTimer?.cancel();
    if (_isOpen) return;
    _openTimer?.cancel();
    _openTimer = Timer(hoverDelay, () {
      if (mounted) widget.controller.toggleOpen(widget.id);
    });
  }

  void _armClose() {
    _openTimer?.cancel();
    if (!_isOpen) return;
    widget.controller.armClose();
  }

  void _onTap() {
    _openTimer?.cancel();
    _closeTimer?.cancel();
    widget.controller.toggle(widget.id);
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) {
        widget.controller.setHoverWithin(this, hovering: true, id: widget.id);
        _armOpen();
      },
      onExit: (_) {
        widget.controller.setHoverWithin(this, hovering: false);
        _armClose();
      },
      // ★ 探针包在**最外层**：上报的矩形 = 按钮本体（含 Tooltip / 内边距），
      //   面板右缘对齐的就是它。零尺寸，不影响任何布局。
      child: _PopoverAnchorProbe(
        controller: widget.controller,
        id: widget.id,
        child: Listener(
          // Observe the press before nested button recognizers enter the
          // player's double-tap arena. A delayed single tap must not toggle
          // a panel that the same pointer's pending hover just opened.
          onPointerDown: (_) => _openTimer?.cancel(),
          child: ui.Tooltip(
            message: widget.tooltip ?? '',
            child: Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onKeyEvent: (_, event) {
                // Keyboard opening leaves focus on the anchor. Dismiss its
                // menu before Escape reaches an underlying player panel.
                if (event is KeyDownEvent &&
                    event.logicalKey == LogicalKeyboardKey.escape &&
                    _isOpen) {
                  widget.controller.close(restoreFocus: true);
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _onTap,
                child: widget.child,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

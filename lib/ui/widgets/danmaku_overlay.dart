// ═══════════════════════════════════════════════════════════════════════
//  弹幕渲染层（task-13 ⑦ 层(b)：本地弹幕）
// ═══════════════════════════════════════════════════════════════════════
//
// #  职责边界（别把两层搞混）
//
// ```text
// lib/core/danmaku.dart                纯 Dart：HTTP + 解析 + 轨道分配（可单测）
// lib/ui/widgets/danmaku_overlay.dart  ← 本文件：只负责照着排版结果画出来
// ```
// 本文件不做任何时间/轨道计算 —— 每条弹幕在第几轨道、什么时候进出，
// 全部来自 DanmakuLayout。这样不重叠这个验收点可以在没有渲染器的情况下
// 用纯计算证明（见 test/task13_danmaku_test.dart 的 900 帧逐帧相交检测），
// 渲染层只保证画出来的就是排版算出来的。
//
// # ★ 为什么必须自驱动帧循环（不能只靠 position 流）
//
// _onPositionTick 的触发源是 mpv 的 time-pos，实测每秒只有几次，
// 而且生产代码里 setState 还被 secChanged 守卫（见 player_page.dart:2083）。
// 拿它当渲染时钟 ⇒ 滚动弹幕会以 4fps 一跳一跳地走，那是动画坏了，
// 不是弹幕。
//
// 所以：位置流只用来校准，帧循环用 Ticker 自己走：
// ```text
// t = 锚点位置 + (本地经过的时间) × 倍速
// 位置流每来一次 ⇒ 与本地预测比一下
//   |差| ≤ 0.35s  ⇒ 不动（保持平滑，避免每秒一次的小跳变）
//   |差| > 0.35s  ⇒ 重新锚定（seek / 起播 / 暂停恢复 / 累积漂移）
// ```
// 于是误差有界（≤0.35s，对弹幕来说看不出来），而画面始终是平滑的。
//
// # 几何：必须自己算 contain 矩形
//
// Video widget 自己铺满整屏、内部按 BoxFit.contain 居中
// （实测见 player_page.dart:6875-6883）。所以弹幕层必须用同一套几何，
// 否则画面有黑边时弹幕会画到黑边上（那是错的）。
// danmakuContainRect 就是那段算法，与描边层（player_page.dart:6939-6947）
// 逐像素一致 —— 两处都改时必须一起改。
//
// # 禁止 `package:flutter/material.dart`
//
// 项目用拆包后的 material_ui（见 test/material_split_test.dart）。
// Ticker 不在 material_ui 的导出面（scheduler 不被转出），
// 所以这里显式 import package:flutter/scheduler.dart —— 实测必需。

import 'dart:math' as math;

// ★ 只为了 `Ticker`（material_ui 不转出 scheduler，实测）
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/danmaku.dart';
import '../tokens.dart';
import 'danmaku_settings_dialog.dart';

/// 弹幕基准字号（px，逻辑像素）
///
/// 乘上用户设置的 `fontScale` 才是真实字号。
/// 取 24 的依据：1280x800 窗口下与常见网页播放器的字号观感接近，
/// 且 24 × 1.35 = 32.4px 行高 ⇒ 800 高能排 24 条轨道，够用。
const double kDanmakuBaseFontSize = 24;

/// 行高系数（与 `DanmakuTrackAllocator` 的缺省值一致，别在两处写死不同的数）
const double kDanmakuLineHeightFactor = 1.35;

/// 同轨道两条滚动弹幕的最小空隙（px）
const double kDanmakuGap = 24;

/// 固定弹幕（顶部/底部）的停留时长（秒）
const double kDanmakuFixedSeconds = 4.0;

/// 文本测量缓存的容量上限（超过就整体清空重建）
const int kDanmakuMaxTextPainters = 3000;

/// 探针帧记录上限（超过就停止追加，只置一个截断标志）
const int kDanmakuMaxProbeFrames = 6000;

/// 窗口化排布向前预取秒数（降低正常播放时的重排频次）
const double kDanmakuWindowLookaheadSeconds = 45.0;

/// 距窗口末尾不足该秒数时平滑推进下一个时间窗口
const double kDanmakuWindowRefillMarginSeconds = 10.0;

/// 文本宽度测量缓存上限
const int kDanmakuMaxWidthCacheEntries = 4000;

/// `BoxFit.contain` 的矩形；[aspect] 拿不到时返回 null（= 不画）
///
/// ⚠️ 与描边层（player_page.dart 里那段 `LayoutBuilder`）**必须一致** ——
///    两处算的是同一个画面区域，一处改了另一处也要改。
Rect? danmakuContainRect(Size box, double? aspect) {
  if (aspect == null || aspect <= 0 || box.width <= 0 || box.height <= 0) {
    return null;
  }
  var w = box.width;
  var h = w / aspect;
  if (h > box.height) {
    h = box.height;
    w = h * aspect;
  }
  return Rect.fromLTWH((box.width - w) / 2, (box.height - h) / 2, w, h);
}

// -----------------------------------------------------------------------
//  探针读数（真进程实测用；生产路径里只是几个自增，没有分支依赖它们）
// -----------------------------------------------------------------------

/// 一帧的渲染读数
class DanmakuFrameSample {
  const DanmakuFrameSample({
    required this.time,
    required this.trackedLeft,
    required this.visible,
    required this.overlapPairs,
  });

  /// 这一帧用的时间（秒）
  final double time;

  /// 被跟踪的那条滚动弹幕的左边界；不可见时为 null
  final double? trackedLeft;

  /// 这一帧画了几条
  final int visible;

  /// 这一帧检测到的矩形相交对数（**必须恒为 0**）
  final int overlapPairs;

  @override
  String toString() => 't=${time.toStringAsFixed(3)} '
      'left=${trackedLeft == null ? "-" : trackedLeft!.toStringAsFixed(1)} '
      'visible=$visible overlap=$overlapPairs';
}

/// 最近一帧的汇总读数
class DanmakuRenderStats {
  const DanmakuRenderStats({
    required this.laneCount,
    required this.placed,
    required this.dropped,
    required this.visible,
    required this.time,
    required this.canvasWidth,
    required this.canvasHeight,
    required this.fontSize,
    required this.speedPxPerSecond,
  });

  final int laneCount;
  final int placed;
  final int dropped;
  final int visible;
  final double time;
  final double canvasWidth;
  final double canvasHeight;
  final double fontSize;
  final double speedPxPerSecond;

  @override
  String toString() => '轨道=$laneCount 排版=$placed 丢弃=$dropped '
      '可见=$visible t=${time.toStringAsFixed(2)} '
      '画面=${canvasWidth.toStringAsFixed(0)}x${canvasHeight.toStringAsFixed(0)} '
      '字号=${fontSize.toStringAsFixed(1)} '
      '速度=${speedPxPerSecond.toStringAsFixed(1)}px/s';
}

/// 弹幕逐帧探针开关（默认关闭；生产路径零遍历、零 O(V²) 相交检测、零采样驻留）。
/// 单测与实测探针调用 [debugDanmakuResetProbeStats] 时会自动开启。
bool debugDanmakuProbeEnabled = false;

/// 最近一帧的汇总（未渲染过时为 null）
DanmakuRenderStats? debugDanmakuLastStats;

/// 真正执行了 `paint()` 的帧数（**证明帧循环真的在跑**）
int debugDanmakuPaintedFrames = 0;

/// 出现过矩形相交的帧数（**必须恒为 0**）
int debugDanmakuOverlapFrames = 0;

/// 单帧最多检测到几对相交
int debugDanmakuMaxOverlapPairs = 0;

/// 逐帧采样（有上限）
final List<DanmakuFrameSample> debugDanmakuFrames = <DanmakuFrameSample>[];

/// 采样是否因为超过上限而停止追加
bool debugDanmakuFramesTruncated = false;

/// 探针：轨道重排总次数（供性能回归测试验证视觉变更零重排）
int debugDanmakuLayoutBuilds = 0;

/// 探针：文本排版缓存非空清空次数（供性能回归测试验证调参零清缓存）
int debugDanmakuTextCacheClears = 0;

/// 清零探针读数（每次实测前调一次，否则会读到上一轮的累积值）
void debugDanmakuResetProbeStats({bool enable = true}) {
  debugDanmakuProbeEnabled = enable;
  debugDanmakuLastStats = null;
  debugDanmakuPaintedFrames = 0;
  debugDanmakuOverlapFrames = 0;
  debugDanmakuMaxOverlapPairs = 0;
  debugDanmakuFrames.clear();
  debugDanmakuFramesTruncated = false;
  debugDanmakuLayoutBuilds = 0;
  debugDanmakuTextCacheClears = 0;
}

// -----------------------------------------------------------------------
//  可见区间索引（避免每帧全表扫描）
// -----------------------------------------------------------------------

/// 按 `enterAt` 排序的可见区间索引
///
/// # 为什么需要它
///
/// `DanmakuLayout.at(t)` 是 O(n) 全表扫描。真实弹幕库单集 800~10000 条，
/// 60fps 下就是 60 万次比较/秒 —— 能跑，但没必要。
///
/// # 正确性依据
///
/// 每条弹幕的可见区间长度有上界（滚动 = `(画宽+文本宽)/速度`，
/// 固定 = `fixedSeconds`）⇒ `enterAt < t - maxSpan` 的**必然**不可见。
/// 于是只需要在 `[t - maxSpan, t]` 这个窗口里筛 —— 结果与全表扫描**完全一致**，
/// 不是近似。
class _LayoutIndex {
  _LayoutIndex(List<DanmakuPlacement> all)
      : sorted = List<DanmakuPlacement>.of(all)
          ..sort((a, b) => a.enterAt.compareTo(b.enterAt)) {
    var span = 0.0;
    for (final p in sorted) {
      final s = p.exitAt - p.enterAt;
      if (s > span) span = s;
    }
    maxSpan = span;
  }

  final List<DanmakuPlacement> sorted;

  /// 可见区间长度的上界（秒）
  late final double maxSpan;

  bool get isEmpty => sorted.isEmpty;

  int get length => sorted.length;

  /// 第一个 `enterAt > t` 的下标
  int _upperBound(double t) {
    var lo = 0;
    var hi = sorted.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (sorted[mid].enterAt > t) {
        hi = mid;
      } else {
        lo = mid + 1;
      }
    }
    return lo;
  }

  /// 第一个 `enterAt >= t` 的下标
  int _lowerBound(double t) {
    var lo = 0;
    var hi = sorted.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (sorted[mid].enterAt >= t) {
        hi = mid;
      } else {
        lo = mid + 1;
      }
    }
    return lo;
  }

  /// 某个时刻真正可见的那些（与 `layout.at(t)` 逐条等价）
  List<DanmakuPlacement> visibleAt(double t) {
    final hi = _upperBound(t);
    final lo = _lowerBound(t - maxSpan);
    final out = <DanmakuPlacement>[];
    for (var i = lo; i < hi; i++) {
      final p = sorted[i];
      if (p.visibleAt(t)) out.add(p);
    }
    return out;
  }
}

// -----------------------------------------------------------------------
//  文本测量缓存
// -----------------------------------------------------------------------

class _DanmakuText {
  _DanmakuText(this.fill, this.stroke);

  final TextPainter fill;
  final TextPainter stroke;

  double get width => fill.width;

  void dispose() {
    fill.dispose();
    stroke.dispose();
  }
}

/// 文本 → 已排版的 [TextPainter]（含描边层）
///
/// # 为什么必须缓存
///
/// `TextPainter.layout()` 是弹幕渲染里最贵的一步（要跑一遍文字排版）。
/// 60fps × 几十条可见弹幕 = 每秒上千次排版，不缓存会明显掉帧。
/// 弹幕文本重复率高（"哈哈" / "666" / "前排"），缓存命中率很好。
class _TextCache {
  final Map<String, _DanmakuText> _map = <String, _DanmakuText>{};

  int get length => _map.length;

  void clear() {
    if (_map.isNotEmpty) {
      debugDanmakuTextCacheClears++;
    }
    for (final t in _map.values) {
      t.dispose();
    }
    _map.clear();
  }

  _DanmakuText get({
    required String text,
    required double fontSize,
    required Color color,
  }) {
    final key = '$text\u0001${fontSize.toStringAsFixed(2)}'
        '\u0001${color.toARGB32()}';
    final hit = _map[key];
    if (hit != null) return hit;

    if (_map.length >= kDanmakuMaxTextPainters) clear();

    final strokeW = math.max(2.0, fontSize * 0.12);
    final fill = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          fontSize: fontSize,
          fontWeight: FontWeight.w600,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final stroke = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          fontSize: fontSize,
          fontWeight: FontWeight.w600,
          foreground: Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = strokeW
            ..strokeJoin = StrokeJoin.round
            ..color = Colors.black.withValues(alpha: 0.85),
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();

    final made = _DanmakuText(fill, stroke);
    _map[key] = made;
    return made;
  }
}
// -----------------------------------------------------------------------
//  渲染 widget
// -----------------------------------------------------------------------

/// 弹幕层
///
/// 用法（在播放页的视频 Stack 里，视频画面之后、描边层之前）：
/// ```dart
/// Positioned.fill(
///   child: IgnorePointer(
///     child: DanmakuOverlay(
///       aspect: _displayAspect,
///       comments: _danmakuComments,
///       position: _position,
///       playing: _playing,
///       rate: _rate,
///       enabled: _danmaku,
///       fontScale: DanmakuConfig.fontScale,
///       opacity: DanmakuConfig.opacity,
///       speed: DanmakuConfig.speed,
///       area: DanmakuConfig.area,
///     ),
///   ),
/// )
/// ```
///
/// ⚠️ 外层**必须**是 `IgnorePointer` —— 弹幕层不能吃掉播放页的手势
///    （单击显示控制条 / 双击快进退 / 长按倍速都靠那些手势）。
class DanmakuOverlay extends StatefulWidget {
  const DanmakuOverlay({
    super.key,
    required this.aspect,
    required this.comments,
    required this.position,
    required this.playing,
    this.rate = 1.0,
    this.enabled = true,
    this.fontScale = DanmakuConfig.defaultFontScale,
    this.opacity = DanmakuConfig.defaultOpacity,
    this.speed = DanmakuConfig.defaultSpeed,
    this.area = DanmakuConfig.defaultArea,
    this.areaGuide = false,
    this.badge,
  });

  /// 视频真实宽高比（`_displayAspect`）；null = 拿不到 ⇒ 不画
  final double? aspect;

  /// 已按时间排好序的弹幕
  final List<DanmakuComment> comments;

  /// 播放器位置（**只用来校准**，见文件头）
  final Duration position;

  final bool playing;

  /// 播放倍速（本地时钟按它推进；位置流会持续纠偏）
  final double rate;

  /// 总开关（false 时既不排版也不画）
  final bool enabled;

  /// 字号缩放（`DanmakuConfig.fontScale`）
  final double fontScale;

  /// 不透明度（`DanmakuConfig.opacity`）
  final double opacity;

  /// 一条弹幕从右边缘走到左边缘的秒数（越大越慢）
  final double speed;

  /// 纵向可占用比例（`DanmakuConfig.area`）—— 顶部往下量的显示区域
  final double area;

  /// ★ 2026-10-11：是否显示「显示区域引导遮罩」（半透明边界 + 区域填充）。
  ///
  /// 由宿主（player_page）在**用户拖动"显示区域"滑杆期间**置 true ⇒ 画面上
  /// 出现 某视频站那种半透明分界；松手后宿主置 false，本层自己淡出（见
  /// [DanmakuAreaGuide] 的类文档）。非拖动期间恒 false ⇒ 不挡画面。
  final bool areaGuide;

  /// 画面左上角的角标文字（用来**如实标注**"这批弹幕是哪来的"）
  final String? badge;

  @override
  State<DanmakuOverlay> createState() => _DanmakuOverlayState();
}

class _DanmakuOverlayState extends State<DanmakuOverlay>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_onTick);

  /// 本地时钟（**一直在跑**，暂停时只是不用它推进）
  final Stopwatch _sw = Stopwatch()..start();

  /// 只触发重绘、不触发重建（弹幕每秒 60 帧，走 setState 会重建整棵子树）
  final ValueNotifier<int> _repaint = ValueNotifier<int>(0);

  final _TextCache _cache = _TextCache();
  final Map<String, double> _widthCache = <String, double>{};
  double _widthCacheFontSize = -1;

  /// 本地时钟的锚点：`_anchorPos` 秒对应 `_anchorWall` 这个本地时刻
  double _anchorPos = 0;
  double _anchorWall = 0;

  /// 当前用于绘制的时刻（秒）
  double _t = 0;

  DanmakuLayout? _layout;
  _LayoutIndex? _index;

  /// 排版缓存键（任一变化都要重排）
  List<Object?>? _layoutKey;
  Size? _lastCanvasSize;
  double _windowSafeStart = double.infinity;
  double _windowSafeEnd = double.negativeInfinity;
  bool _windowCoversAll = false;

  /// 引导遮罩监听源（缓存实例避免 build 时反复分配 Listenable.merge）
  late final Listenable _areaGuideListenable = Listenable.merge(<Listenable>[
    DanmakuConfig.areaGuideActive,
    DanmakuConfig.visualRevision,
  ]);

  /// 被跟踪的那条滚动弹幕在 `_index.sorted` 里的下标（探针用，-1 = 没有）
  int _tracked = -1;

  bool _tickerActive = false;

  @override
  void initState() {
    super.initState();
    _anchorPos = widget.position.inMicroseconds / 1e6;
    _anchorWall = _sw.elapsedMicroseconds / 1e6;
    _t = _anchorPos;
    DanmakuConfig.visualRevision.addListener(_onVisualRevision);
    DanmakuConfig.layoutRevision.addListener(_onLayoutRevision);
  }

  @override
  void didUpdateWidget(DanmakuOverlay old) {
    super.didUpdateWidget(old);

    final reported = widget.position.inMicroseconds / 1e6;
    final oldReported = old.position.inMicroseconds / 1e6;
    final predicted = _computeT();

    /*
     * ★ 校准规则（文件头有完整推导）
     *
     * 暂停/恢复、倍速变化 ⇒ **立刻**重新锚定（这两件事本地时钟推不出来）；
     * 位置流报来的新值只在**偏差超过阈值**时才采纳 ——
     * 否则每秒都会有一次肉眼可见的小跳变。
     */
    final rateChanged = widget.rate != old.rate;
    final playChanged = widget.playing != old.playing;
    if (playChanged || rateChanged || (reported - predicted).abs() > 0.35) {
      _anchorPos = reported;
      _anchorWall = _sw.elapsedMicroseconds / 1e6;
    } else if (reported != oldReported) {
      // 小偏差：不动锚点（保持平滑），但把当前时刻更新到预测值
      _t = predicted;
    }

    if (!widget.playing) _t = _anchorPos;
  }

  @override
  void dispose() {
    DanmakuConfig.visualRevision.removeListener(_onVisualRevision);
    DanmakuConfig.layoutRevision.removeListener(_onLayoutRevision);
    if (_tickerActive) _ticker.stop();
    _ticker.dispose();
    _cache.clear();
    _widthCache.clear();
    _repaint.dispose();
    super.dispose();
  }

  void _onVisualRevision() {
    if (!mounted) return;
    _repaint.value++;
  }

  void _onLayoutRevision() {
    if (!mounted) return;
    final canvas = _lastCanvasSize;
    if (widget.enabled && canvas != null) {
      _ensureLayout(canvas);
      _syncTicker();
    }
    _repaint.value++;
  }

  double _computeT() {
    if (!widget.playing) return _anchorPos;
    final wall = _sw.elapsedMicroseconds / 1e6;
    return _anchorPos + (wall - _anchorWall) * widget.rate;
  }

  void _onTick(Duration _) {
    if (!mounted) return;
    _t = _computeT();
    final canvas = _lastCanvasSize;
    if (widget.enabled && canvas != null && _needsWindowRefresh(_t)) {
      _ensureLayout(canvas, forceWindowRefresh: true);
    }
    // ★ 只标脏绘制，不 setState（整页重建的代价在播放页里非常贵）
    _repaint.value++;
  }

  void _syncTicker() {
    final want = widget.enabled &&
        widget.playing &&
        widget.comments.isNotEmpty;
    if (want == _tickerActive) return;
    _tickerActive = want;
    if (want) {
      _ticker.start();
    } else {
      _ticker.stop();
      _t = _computeT();
    }
  }

  /// 排版时用的文本宽度测量（单次轻量测量 + 独立缓存，不污染绘制缓存）
  double _measure(String text, double fontSize) {
    if ((_widthCacheFontSize - fontSize).abs() > 0.001) {
      _widthCache.clear();
      _widthCacheFontSize = fontSize;
    }
    final hit = _widthCache[text];
    if (hit != null) return hit;
    if (_widthCache.length >= kDanmakuMaxWidthCacheEntries) {
      _widthCache.clear();
    }
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: DanmakuTextColors.body,
          fontSize: fontSize,
          fontWeight: FontWeight.w600,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final w = tp.width;
    tp.dispose();
    _widthCache[text] = w;
    return w;
  }

  bool _needsWindowRefresh(double t) {
    if (_layout == null) return true;
    if (_windowCoversAll) return false;
    return t < _windowSafeStart || t > _windowSafeEnd;
  }

  static bool _passesTextFilter(DanmakuComment c) {
    final words = DanmakuConfig.blockWords;
    if (words.isEmpty) return true;
    if (DanmakuConfig.blockRegex) {
      for (final w in words) {
        try {
          if (RegExp(w).hasMatch(c.text)) return false;
        } catch (_) {}
      }
      return true;
    }
    for (final w in words) {
      if (c.text.contains(w)) return false;
    }
    return true;
  }

  void _ensureLayout(Size canvas, {bool forceWindowRefresh = false}) {
    _lastCanvasSize = canvas;
    final effectiveFontScale =
        DanmakuConfig.previewFontScale ?? widget.fontScale;
    final effectiveSpeed = DanmakuConfig.previewSpeed ?? widget.speed;
    final fontSize = kDanmakuBaseFontSize * effectiveFontScale;
    // 秒/屏 → px/s（画宽越宽，同样"几秒走完"就越快）
    final pxPerSecond = canvas.width / math.max(effectiveSpeed, 0.1);
    final key = <Object?>[
      canvas.width,
      canvas.height,
      fontSize,
      pxPerSecond,
      widget.area,
      widget.comments.length,
      identityHashCode(widget.comments),
      DanmakuConfig.blockRegex,
      DanmakuConfig.blockWords.join('\u0001'),
    ];
    final old = _layoutKey;
    final sameKey = old != null && _sameKey(old, key);
    if (sameKey && !forceWindowRefresh && !_needsWindowRefresh(_t)) return;
    _layoutKey = key;

    final lookback = math.max(15.0, effectiveSpeed * 2.0);
    final winStart = _t - lookback;
    final winEnd = _t + kDanmakuWindowLookaheadSeconds;
    final l = DanmakuTrackAllocator.layoutWindow(
      comments: widget.comments,
      windowStart: winStart,
      windowEnd: winEnd,
      canvasWidth: canvas.width,
      canvasHeight: canvas.height,
      fontSize: fontSize,
      lineHeight: fontSize * kDanmakuLineHeightFactor,
      speed: pxPerSecond,
      area: widget.area,
      fixedSeconds: kDanmakuFixedSeconds,
      gap: kDanmakuGap,
      measure: _measure,
      filter: _passesTextFilter,
    );
    debugDanmakuLayoutBuilds++;
    _layout = l;
    _index = _LayoutIndex(l.placements);
    if (widget.comments.isEmpty) {
      _windowCoversAll = true;
      _windowSafeStart = double.negativeInfinity;
      _windowSafeEnd = double.infinity;
    } else {
      final firstT = widget.comments.first.time;
      final lastT = widget.comments.last.time;
      final coversStart = firstT >= winStart;
      final coversEnd = lastT <= winEnd;
      _windowCoversAll = coversStart && coversEnd;
      _windowSafeStart = coversStart
          ? double.negativeInfinity
          : (_t - lookback * 0.5);
      _windowSafeEnd = coversEnd
          ? double.infinity
          : (winEnd - kDanmakuWindowRefillMarginSeconds);
    }
    _tracked = -1;
    for (var i = 0; i < l.placements.length; i++) {
      if (!l.placements[i].fixed) {
        _tracked = i;
        break;
      }
    }
  }

  static bool _sameKey(List<Object?> a, List<Object?> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) {
        final rect = danmakuContainRect(
          Size(box.maxWidth, box.maxHeight),
          widget.aspect,
        );
        if (rect == null) return const SizedBox.shrink();

        // Empty input must replace the previous layout, including while paused.
        if (widget.enabled) {
          _ensureLayout(Size(rect.width, rect.height));
        }
        _syncTicker();

        final index = _index;
        final layout = _layout;
        /*
         * ★ 2026-10-11（Owner 第 ① 条）：引导遮罩是**独立于弹幕数据**的一层。
         *
         * 判据：拖动"显示区域"滑杆时，即使当前**一条弹幕都没有 / 弹幕开关关着**
         * （用户正拖的就是"弹幕显示区域"，很可能此刻没弹幕），画面上也必须出现
         * 那条半透明分界线 —— 否则这枚滑杆就失去可视反馈（正是 Owner 的不满意点）。
         * ⇒ 引导遮罩走"与 badge 同款"的常挂路径，不跟着弹幕层一起消失。
         */
        if (!widget.enabled ||
            index == null ||
            layout == null ||
            widget.comments.isEmpty) {
          return _overlayScaffold(rect, const SizedBox.shrink());
        }

        return _overlayScaffold(
          rect,
          RepaintBoundary(
            child: CustomPaint(
              size: Size(rect.width, rect.height),
              painter: _DanmakuPainter(
                layoutProvider: () => _layout,
                indexProvider: () => _index,
                trackedProvider: () => _tracked,
                clock: () => _t,
                opacityProvider: () =>
                    DanmakuConfig.previewOpacity ?? widget.opacity,
                areaProvider: () => DanmakuConfig.previewArea ?? widget.area,
                cache: _cache,
                repaint: _repaint,
              ),
            ),
          ),
        );
      },
    );
  }

  /// 画布层 + 角标 + 显示区域引导遮罩（三者同层、都在 `rect` 之内）。
  ///
  /// [canvasChild] 传"没有弹幕"时为空盒；引导遮罩与角标**始终**在这里组装，
  /// 于是「拖显示区域滑杆时弹幕恰好为空」也能看到分界线。
  Widget _overlayScaffold(Rect rect, Widget canvasChild) {
    return Stack(
      children: [
        Positioned(
          left: rect.left,
          top: rect.top,
          width: rect.width,
          height: rect.height,
          child: canvasChild,
        ),
        if (widget.badge != null && widget.badge!.isNotEmpty)
          Positioned(
            left: rect.left + Sp.x2,
            top: rect.top + Sp.x2,
            child: _badge(widget.badge!),
          ),
        /*
         * ★ 引导遮罩放在**最后**（Stack 里最后画的在最上面）——
         *   拖动中它必须盖过弹幕，用户才看得清"弹幕区到此为止"。
         */
        Positioned(
          left: rect.left,
          top: rect.top,
          width: rect.width,
          height: rect.height,
          child: ListenableBuilder(
            listenable: _areaGuideListenable,
            builder: (context, _) => DanmakuAreaGuide(
              visible: widget.areaGuide || DanmakuConfig.areaGuideActive.value,
              area: DanmakuConfig.previewArea ?? widget.area,
            ),
          ),
        ),
      ],
    );
  }

  Widget _badge(String text) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: Sp.x2,
        vertical: Sp.x1,
      ),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(Radii.xs),
      ),
      child: Text(
        text,
        style: const TextStyle(
          color: DanmakuTextColors.badgeText,
          fontSize: FontSizes.cap,
        ),
      ),
    );
  }
}

/// ★★★ 2026-10-11（Owner 第 ① 条）：弹幕**显示区域引导遮罩**。
///
/// # Owner 原话（逐字）
/// ```text
/// > 那个遮挡区域我对现在的不满意,要按照某视频站的那个去做
/// 追问"哪一点不满意"⇒「1 2 3 4我都要」，其中第 ① 条就是本控件的由来：
///   现在的弹幕设置**没有任何视觉反馈** —— 用户拖"显示区域"滑杆时，
///   画面上什么也看不到，不知道弹幕会被限制在哪。
/// ```
///
/// # 某视频站的真实行为（本控件的形态依据）
/// ```text
/// 某视频站拖"显示区域"滑杆时，播放画面上会出现一条**半透明分界线** + 下半区
/// 被压暗，直观标出"弹幕只在这个范围内"。松手后淡出。
/// ⇒ 本控件：拖动期间（[visible]==true）画 ① 半透明填充（弹幕区内浅、
///   区外更暗）+ ② 一条 1px 的边界线；松手后 180ms 淡出。
/// ```
///
/// # 为什么"只在拖动时显示 + 松手淡出"（保守取舍）
/// ```text
/// 一直显示会**持续遮挡画面**（用户看视频时不想总有一条线压在脸上）；
/// 只在拖动时出现是 某视频站的做法，也是"信息价值最高、干扰最小"的时刻。
/// ⇒ 若做不到"精确复刻 某视频站时机"，选这个最保守的形态（任务书要求的兜底方案）。
/// ```
///
/// # 为什么放在 `DanmakuOverlay` **内部**（复用 danmakuContainRect）
/// ```text
/// 分界线必须落在**视频画面**的矩形里（不是整块黑底），而"画面矩形"正是
/// DanmakuOverlay 已经算好的 `danmakuContainRect`（复刻 BoxFit.contain）。
/// 放到播放页当独立 overlay 的话，要为它再算一遍同一套几何 —— 两处几何
/// 一旦漂移，线就会画歪。⇒ 复用同一处，几何天然一致。
/// ```
class DanmakuAreaGuide extends StatefulWidget {
  const DanmakuAreaGuide({
    super.key,
    required this.visible,
    required this.area,
  });

  /// 是否处于"拖动显示区域"状态（false ⇒ 淡出后自动隐藏）
  final bool visible;

  /// 显示区域比例（0.1 ~ 1.0），**从顶部往下量**
  final double area;

  @override
  State<DanmakuAreaGuide> createState() => _DanmakuAreaGuideState();
}

class _DanmakuAreaGuideState extends State<DanmakuAreaGuide>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
  );

  @override
  void initState() {
    super.initState();
    if (widget.visible) _anim.value = 1;
  }

  @override
  void didUpdateWidget(DanmakuAreaGuide old) {
    super.didUpdateWidget(old);
    if (widget.visible) {
      _anim.forward();
    } else {
      _anim.reverse();
    }
  }

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: FadeTransition(
        opacity: _anim,
        child: CustomPaint(
          painter: _AreaGuidePainter(
            area: widget.area,
            lineColor: DanmakuTextColors.areaGuideLine,
            insideColor: DanmakuTextColors.areaGuideInside,
            outsideColor: DanmakuTextColors.areaGuideOutside,
          ),
        ),
      ),
    );
  }
}

class _AreaGuidePainter extends CustomPainter {
  const _AreaGuidePainter({
    required this.area,
    required this.lineColor,
    required this.insideColor,
    required this.outsideColor,
  });

  final double area;
  final Color lineColor;
  final Color insideColor;
  final Color outsideColor;

  @override
  void paint(Canvas canvas, Size size) {
    // 与 `DanmakuTrackAllocator.layout` 同一口径：区域高度 = 画面高 * area（顶部往下）
    final boundary = (size.height * area.clamp(0.0, 1.0))
        .clamp(0.0, size.height);
    final inside = Rect.fromLTWH(0, 0, size.width, boundary);
    final outside = Rect.fromLTWH(
      0,
      boundary,
      size.width,
      math.max(0, size.height - boundary),
    );
    // 弹幕区：极淡的白（提示"这里可以放弹幕"）
    if (inside.height > 0) {
      canvas.drawRect(inside, Paint()..color = insideColor);
    }
    // 区外：更暗一层（提示"这里不再有弹幕"）—— 这一层是"遮罩"感的主体
    if (outside.height > 0) {
      canvas.drawRect(outside, Paint()..color = outsideColor);
    }
    // 边界线：给出一条明确的"到此为止"，比纯遮罩更好读
    final y = boundary;
    canvas.drawLine(
      Offset(0, y),
      Offset(size.width, y),
      Paint()
        ..color = lineColor
        ..strokeWidth = 1.5,
    );
  }

  @override
  bool shouldRepaint(_AreaGuidePainter old) =>
      old.area != area ||
      old.lineColor != lineColor ||
      old.insideColor != insideColor ||
      old.outsideColor != outsideColor;
}

class _DanmakuPainter extends CustomPainter {
  _DanmakuPainter({
    required this.layoutProvider,
    required this.indexProvider,
    required this.trackedProvider,
    required this.clock,
    required this.opacityProvider,
    required this.areaProvider,
    required this.cache,
    required Listenable repaint,
  }) : super(repaint: repaint);

  final DanmakuLayout? Function() layoutProvider;
  final _LayoutIndex? Function() indexProvider;
  final int Function() trackedProvider;

  /// 读当前时刻（由宿主 State 维护，见文件头的时钟推导）
  final double Function() clock;

  final double Function() opacityProvider;
  final double Function() areaProvider;
  final _TextCache cache;

  static bool _passesVisualFilter(
    DanmakuPlacement p,
    double lineHeight,
    double maxBottom,
  ) {
    if (p.laneTop + lineHeight > maxBottom + 0.001) return false;
    final c = p.comment;
    if (DanmakuConfig.colorOnly && DanmakuConfig.isWhiteColor(c.color)) {
      return false;
    }
    return DanmakuConfig.shouldShow(
      mode: c.mode,
      text: c.text,
      color: c.color,
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    final layout = layoutProvider();
    final index = indexProvider();
    if (layout == null || index == null) return;

    final t = clock();
    final effectiveArea = areaProvider().clamp(0.05, 1.0);
    final maxBottom = math.max(
      layout.canvasHeight * effectiveArea,
      layout.lineHeight,
    );
    final rawVis = index.visibleAt(t);
    final vis = <DanmakuPlacement>[
      for (final p in rawVis)
        if (_passesVisualFilter(p, layout.lineHeight, maxBottom)) p,
    ];
    if (debugDanmakuProbeEnabled) {
      var activePlaced = 0;
      for (final p in layout.placements) {
        if (_passesVisualFilter(p, layout.lineHeight, maxBottom)) {
          activePlaced++;
        }
      }

      /*
       * ★ 逐帧相交检测（**与单测同一判据**，但这里跑的是真实渲染路径）
       *
       * 单测证明的是"分配器算出来的不重叠"；这里证明的是
       * "渲染层画出来的也不重叠" —— 两者都成立，验收点才算真的成立。
       */
      var overlapPairs = 0;
      final boxes = <DanmakuBox>[];
      for (final p in vis) {
        final b = p.boxAt(t, layout.canvasWidth, layout.lineHeight);
        for (final o in boxes) {
          if (o.overlaps(b)) overlapPairs++;
        }
        boxes.add(b);
      }

      final tracked = trackedProvider();
      double? trackedLeft;
      if (tracked >= 0 && tracked < index.length) {
        final p = index.sorted[tracked];
        if (p.visibleAt(t) &&
            _passesVisualFilter(p, layout.lineHeight, maxBottom)) {
          trackedLeft = p.boxAt(t, layout.canvasWidth, layout.lineHeight).left;
        }
      }

      debugDanmakuPaintedFrames++;
      if (overlapPairs > 0) {
        debugDanmakuOverlapFrames++;
        if (overlapPairs > debugDanmakuMaxOverlapPairs) {
          debugDanmakuMaxOverlapPairs = overlapPairs;
        }
      }
      debugDanmakuLastStats = DanmakuRenderStats(
        laneCount: layout.laneCount,
        placed: activePlaced,
        dropped: layout.dropped,
        visible: vis.length,
        time: t,
        canvasWidth: layout.canvasWidth,
        canvasHeight: layout.canvasHeight,
        fontSize: vis.isEmpty ? 0 : vis.first.fontSize,
        speedPxPerSecond: layout.speed,
      );
      if (debugDanmakuFrames.length < kDanmakuMaxProbeFrames) {
        debugDanmakuFrames.add(
          DanmakuFrameSample(
            time: t,
            trackedLeft: trackedLeft,
            visible: vis.length,
            overlapPairs: overlapPairs,
          ),
        );
      } else {
        debugDanmakuFramesTruncated = true;
      }
    }

    // 先画所有描边、再画所有填充 —— 否则后画的那条描边会压住前一条的字
    if (vis.isEmpty) return;
    final effectiveOpacity = opacityProvider().clamp(0.0, 1.0);
    final useLayer = effectiveOpacity < 0.999;
    if (useLayer) {
      canvas.saveLayer(
        Rect.fromLTWH(0, 0, size.width, size.height),
        Paint()
          ..color = Color.fromARGB((effectiveOpacity * 255).round(), 0, 0, 0),
      );
    }
    for (final p in vis) {
      final left = p.boxAt(t, layout.canvasWidth, layout.lineHeight).left;
      cache
          .get(
            text: p.comment.text,
            fontSize: p.fontSize,
            color: Color(0xFF000000 | p.comment.color),
          )
          .stroke
          .paint(canvas, Offset(left, p.laneTop));
    }
    for (final p in vis) {
      final left = p.boxAt(t, layout.canvasWidth, layout.lineHeight).left;
      cache
          .get(
            text: p.comment.text,
            fontSize: p.fontSize,
            color: Color(0xFF000000 | p.comment.color),
          )
          .fill
          .paint(canvas, Offset(left, p.laneTop));
    }
    if (useLayer) {
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_DanmakuPainter old) => true;
}

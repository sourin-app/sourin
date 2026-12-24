// ═══════════════════════════════════════════════════════════════════════
//  海报卡片 —— 底座级通用组件（对齐原版 PosterCard.vue）
// ═══════════════════════════════════════════════════════════════════════
//
// 只吃领域模型字段，**不认识任何平台**。接入新视频站无需改动。
//
// # ★★ 图片加载策略（避免「白图闪烁」）
//
// 原版三个状态：
// ```text
// 已缓存    → 直接显示，不做淡入（图已在缓存里，再淡入是多余噪声）
// 首次加载  → 先显示占位底色，加载完淡入
// 加载失败  → 显示小型中性图标，不留破图
// ```
//
// # ★ 关于原版的 `referrerpolicy="no-referrer"`
//
// 原版注释（真实 bug，2026-09-20 实测）：
// > 不带 Referer → HTTP 200 ✅
// > 带 http://localhost:1420/ → HTTP 403 ★
// > 带 http://tauri.localhost/ → HTTP 403 ★
//
// 那是 **WebView2 特有的问题** —— 浏览器会自动带上"当前页面地址"作为
// Referer，某视频站 CDN 拒绝 `tauri.localhost` 这类来源。
//
// **Flutter 没有这个问题**：`Image.network` 由 Dart 的 HTTP 客户端直接
// 发起请求，默认**不带 Referer**（没有"页面地址"这个概念）。
// 所以这里不需要对应的处理 —— 行为天然与"加了 no-referrer"一致。
//
// ⚠️ 但**防盗链的源**（需要特定 Referer 才给图）仍然会失败 ——
//    那种由核心层的封面代理解决（`proxy_covers`），
//    核心会把封面换成 `http://127.0.0.1:<port>/s/...` 并附上正确请求头。

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;

import '../../core/device.dart';
import '../tokens.dart';
import 'cover_image.dart';
import 'motion_prefs.dart';
import 'press_feedback.dart';
import '../../design/icons/app_icons.dart';

/// Explicit refresh retries failed posters without discarding decoded images.
class PosterRetryScope extends InheritedWidget {
  const PosterRetryScope({
    super.key,
    required this.token,
    required super.child,
  });

  final Object token;

  static Object? tokenOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<PosterRetryScope>()
      ?.token;

  @override
  bool updateShouldNotify(PosterRetryScope oldWidget) => token != oldWidget.token;
}

/// 海报卡片
///
/// ```dart
/// PosterCard(
///   title: item.title,
///   cover: item.cover,
///   subtitle: item.subtitle,
///   badge: item.badges?.firstOrNull,
///   onTap: () => openDetail(item),
/// )
/// ```
class PosterCard extends StatefulWidget {
  const PosterCard({
    super.key,
    required this.title,
    this.cover,
    this.fallbackCovers = const <String>[],
    this.onCoverFailed,
    this.subtitle,
    this.releaseStatus,
    this.releaseStatusBottomInset = Sp.x2,
    this.showBottomScrim = false,
    this.badge,
    this.unread = 0,
    this.onTap,
    this.width,
    this.focused = false,
    this.titleLines = 1,
    this.showCaption = true,
  }) : assert(titleLines >= 1, 'titleLines 至少 1 行');

  final String title;
  final String? cover;

  /// 主封面为空或加载失败时按顺序尝试的备用封面 URL 列表。
  final List<String> fallbackCovers;

  /// 当全部候选封面均加载失败（或无可用封面）时触发。
  final VoidCallback? onCoverFailed;

  /// 副标题（如「更新至 12 集」）
  final String? subtitle;

  /// Source release state, kept separate from a watched episode or progress.
  final String? releaseStatus;

  /// Bottom inset for [releaseStatus] badge; raised when a floating progress bar sits below it.
  final double releaseStatusBottomInset;

  /// Soft bottom gradient scrim beneath badges/progress so light covers keep contrast.
  final bool showBottomScrim;

  /// 右上角角标（如「1080P」「直播中」）
  final String? badge;

  /// 左上角未读数（追更场景）
  final int unread;

  final VoidCallback? onTap;

  /// 覆盖默认宽度（默认 [AppMetrics.posterWidth]）
  ///
  /// ⚠️ 只有**明确需要不同尺寸**时才传（如搜索结果用更小的卡）。
  ///    随手改会让每行卡片数与原版不一致。
  final double? width;

  /// TV 遥控聚焦态（画聚焦环）
  final bool focused;

  /// 标题最多显示几行（默认 1 —— 与历史行为**逐位相同**）
  ///
  /// ★ 原版 `base.css:844-854` 的 `.poster-meta__title` 是 `-webkit-line-clamp: 2`
  ///   —— **固定两行**，源码注释逐字：
  ///   `/* 固定两行：标题长短不一时卡片仍对齐（大厂列表的通用做法） */`
  ///   即：哪怕标题只有一行，也占两行的高度 ⇒ 一排卡片的底边永远齐。
  ///
  /// ⚠️ 传 2 时**必须同时**把承载高度一起放大，否则标题被裁、或在轨道里
  ///    溢出（`RenderFlex overflowed`）：
  ///   - 横向轨道 ⇒ `SizedBox(height: AppMetrics.railHeight(titleLines: 2))`
  ///   - 网格      ⇒ `childAspectRatio` 的 `+ 44` 换成
  ///     `AppMetrics.posterMetaHeight(titleLines: 2)`（= 65.6）
  ///   ★ 两处必须是**同一个**常量来源，否则会出现"卡片算 1 行、容器按 2 行"。
  final int titleLines;
  final bool showCaption;

  // Paragraph layout rounds line metrics. Reserve whole logical pixels so
  // scaled subtitle text cannot exceed the height promised to a grid or rail.
  static double _captionLineHeightOf(BuildContext context, double fontSize) =>
      (MediaQuery.textScalerOf(context).scale(fontSize) * 1.35).ceilToDouble();

  static double captionHeightOf(
    BuildContext context, {
    bool hasSubtitle = false,
  }) {
    return Sp.x3 / 2 +
        _captionLineHeightOf(context, FontSizes.sm) +
        (hasSubtitle ? 2 + _captionLineHeightOf(context, FontSizes.cap) : 0);
  }

  static double heightOf(
    BuildContext context, {
    double? width,
    bool hasSubtitle = false,
  }) =>
      (width ?? AppMetrics.posterWidth) / AppMetrics.posterAspect +
      captionHeightOf(context, hasSubtitle: hasSubtitle);

  /// Only explicit source episode metadata can establish completion.
  /// A watched episode's `finished` flag and user notes never enter this API.
  static String? releaseStatusFor({String? note, int episodeCount = 0}) {
    final latest = (note ?? '')
        .replaceAllMapped(
          RegExp(r'[０-９]'),
          (m) => String.fromCharCode(m.group(0)!.codeUnitAt(0) - 0xFEE0),
        )
        .replaceAll(RegExp(r'\s+'), '');
    final full = RegExp(r'^全(\d+)[集话話](?:[·・/|｜,，（(]?(?:已)?完结[）)]?)?$')
        .firstMatch(latest);
    final completed = RegExp(r'^(?:已)?完结(?:[·・/|｜,，]?全(\d+)[集话話])?$')
        .firstMatch(latest);
    final lastCompleted = RegExp(r'^第(\d+)[集话話][（(]?(?:已)?完结[）)]?$')
        .firstMatch(latest);
    if (latest == '全剧集' ||
        full != null ||
        completed != null ||
        lastCompleted != null) {
      final count = int.tryParse(
        full?.group(1) ?? completed?.group(1) ?? lastCompleted?.group(1) ?? '',
      );
      final total = count ?? episodeCount;
      return total > 0 ? '已完结·全$total集' : '已完结';
    }
    final ratio = RegExp(
      r'^更新[至到](?:第)?(\d+)(?:/(\d+)[集话話]|[集话話]/全(\d+)[集话話])(?:[,，].*)?$',
    ).firstMatch(latest);
    if (ratio != null) {
      final available = int.tryParse(ratio.group(1)!);
      final total = int.tryParse(ratio.group(2) ?? ratio.group(3)!);
      if (available == null ||
          total == null ||
          available <= 0 ||
          total <= 0 ||
          available > total) {
        return null;
      }
      return '更新至$available/$total集';
    }
    final numbered = RegExp(r'^(?:更新[至到])?(?:第)?(\d+)[集话話]$')
        .firstMatch(latest);
    final count = numbered == null ? null : int.tryParse(numbered.group(1)!);
    final available = count ?? episodeCount;
    return available > 0 ? '更新至$available集' : null;
  }

  @override
  State<PosterCard> createState() => _PosterCardState();
}

class _PosterCardState extends State<PosterCard> {
  /// 图片是否已加载成功
  bool _loaded = false;
  int _coverRevision = 0;
  List<String> _candidates = const <String>[];
  int _candidateIndex = 0;
  bool _failedNotified = false;

  /// 是否所有候选封面均加载失败（显示占位，并有限重试）
  bool _failed = false;
  Timer? _retryTimer;
  int _retryCount = 0;
  Object? _retryToken;

  String? get _activeCover =>
      _candidateIndex < _candidates.length ? _candidates[_candidateIndex] : null;

  static List<String> _buildCandidates(String? primary, List<String> fallbacks) {
    final seen = <String>{};
    final result = <String>[];
    void addIfValid(String? raw) {
      final trimmed = raw?.trim() ?? '';
      if (trimmed.isEmpty || !seen.add(trimmed)) return;
      result.add(trimmed);
    }

    addIfValid(primary);
    for (final url in fallbacks) {
      addIfValid(url);
    }
    return result;
  }

  static bool _sameStringList(List<String> a, List<String> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  void initState() {
    super.initState();
    _candidates = _buildCandidates(widget.cover, widget.fallbackCovers);
  }

  void _imageLoaded(String? cover, int revision) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          revision != _coverRevision ||
          cover != _activeCover ||
          _loaded ||
          _failed) {
        return;
      }
      setState(() => _loaded = true);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final token = PosterRetryScope.tokenOf(context);
    if (token != _retryToken) {
      _retryToken = token;
      if (token != null && _failed) {
        _retryTimer?.cancel();
        _retryCount = 0;
        _candidateIndex = 0;
        _failedNotified = false;
        // Reject callbacks still queued by the previous failed image.
        _coverRevision++;
        _loaded = false;
        _failed = false;
      }
    }
  }

  void _imageFailed(String? cover, int revision) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          revision != _coverRevision ||
          cover != _activeCover ||
          _failed) {
        return;
      }
      if (_candidateIndex + 1 < _candidates.length) {
        _retryTimer?.cancel();
        setState(() {
          _candidateIndex++;
          _coverRevision++;
          _loaded = false;
          _failed = false;
        });
        return;
      }
      setState(() => _failed = true);
      if (!_failedNotified) {
        _failedNotified = true;
        widget.onCoverFailed?.call();
      }
      if (_retryCount >= 2) return;
      _retryCount++;
      final scheduledRevision = _coverRevision;
      _retryTimer = Timer(Duration(seconds: 2 * _retryCount), () {
        if (mounted &&
            scheduledRevision == _coverRevision &&
            _candidates.isNotEmpty) {
          setState(() {
            _candidateIndex = 0;
            _coverRevision++;
            _loaded = false;
            _failed = false;
          });
        }
      });
    });
  }

  // Reuse the exact Image widget across unrelated card-state updates. Image
  // keeps observing its own inherited dependencies; only decode sizing here
  // depends on the current card width and device pixel ratio.
  Image? _coverImage;
  ({String url, int revision, double width, double dpr})? _coverImageKey;

  Image _coverFor(String cover, int coverRevision, double width) {
    final key = (
      url: cover,
      revision: coverRevision,
      width: width,
      dpr: MediaQuery.devicePixelRatioOf(context),
    );
    if (_coverImageKey == key) return _coverImage!;
    final image = coverImage(
      context,
      url: cover,
      // 卡片宽度已知（`w` 就是本卡片的逻辑宽）⇒ 不需要 LayoutBuilder
      layoutWidth: width,
      /*
       * ★★★ 2026-10-01：把**目标框高度**与**源图宽高比**
       * 一起传下去 —— 修 Owner 报的「外部视频源封面糊」
       *
       * # 为什么需要高度
       * 卡片是 **2:3 竖版**（`AppMetrics.posterAspect`），
       * 而 某视频站封面是 **16:9 横版**（实测 API 返回 2560×1440）。
       * `BoxFit.cover` 在"源图比目标框更宽"时**按高度放大**：
       * ```text
       * 目标 148×223、源 2560×1440
       *   scaleH = 223/1440 = 0.1549  ← cover 取这个
       *   ⇒ 实际绘制 396×223
       * ⇒ 需要解码 **396** px 宽，而只给 layoutWidth 只有 148
       *   ⇒ 水平放大 2.68 倍 ⇒ **糊**
       * ```
       * ⇒ 必须把高度告诉 `coverImage`，它才能反推 396。
       *
       * ⚠️ 高度**由宽高比算**（`w / posterAspect`）而不是
       *    另取一个常量：`AspectRatio` 用的就是同一个
       *    `posterAspect`（`:200`）⇒ 两者**同源**，
       *    改了比例不会出现"布局按新比例、解码按旧比例"的错位。
       */
      layoutHeight: width / AppMetrics.posterAspect,
      fit: BoxFit.cover,
      /*
       * `frameBuilder` 实现「首次加载才淡入」：
       * `wasSynchronouslyLoaded` 为 true 说明图已在缓存里
       * → 直接显示（不做淡入动画）。
       *
       * 这正是原版 `isImageReady()` 判定的等价物 ——
       * 原版要自己维护一个"已就绪 URL 集合"，
       * Flutter 的 ImageCache 直接给了这个信息。
       */
      frameBuilder: (context, child, frame, wasSync) {
        if (!_loaded && (wasSync || frame != null)) {
          _imageLoaded(cover, coverRevision);
        }
        if (wasSync) return child;
        return AnimatedOpacity(
          opacity: frame == null ? 0 : 1,
          duration: Motion.base,
          curve: Motion.easeOut,
          child: child,
        );
      },
      loadingBuilder: (context, child, progress) {
        // A null chunk event also occurs before the first
        // frame. Only frameBuilder can confirm decoded pixels.
        if (progress == null) {
          return child;
        }
        return const SizedBox.shrink();
      },
      errorBuilder: (context, error, stack) {
        // 加载失败 → 记下来，显示中性占位
        _imageFailed(cover, coverRevision);
        return const SizedBox.shrink();
      },
    );
    _coverImageKey = key;
    return _coverImage = image;
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    super.dispose();
  }

  /// 鼠标是否**悬停**在本卡片上（task-50 候选 C1）
  ///
  /// ⚠️ 与 `PressFeedback` 的 `_down` 是**两个独立维度**：
  ///   · `_down`  = 指针**按下**（触摸/鼠标都算）⇒ 缩小
  ///   · `_hover` = 指针**停留**在卡片上（只有鼠标/触控板会发）
  ///   ⇒ 桌面用户"移上去"与"按下去"得到两种不同反馈，互不干扰。
  bool _hover = false;
  bool _focused = false;

  @override
  void didUpdateWidget(PosterCard old) {
    super.didUpdateWidget(old);
    final nextCandidates = _buildCandidates(widget.cover, widget.fallbackCovers);
    if (old.cover != widget.cover) {
      _candidates = nextCandidates;
      _candidateIndex = 0;
      _coverRevision++;
      _retryTimer?.cancel();
      _retryCount = 0;
      _failedNotified = false;
      setState(() {
        _loaded = false;
        _failed = false;
      });
      return;
    }
    if (!_sameStringList(_candidates, nextCandidates)) {
      final previous = _candidates;
      final currentUrl = _activeCover;
      _candidates = nextCandidates;
      if (_loaded && currentUrl != null) {
        final kept = _candidates.indexOf(currentUrl);
        if (kept >= 0) {
          _candidateIndex = kept;
          return;
        }
      }
      if (_failed || currentUrl == null) {
        final previousSet = previous.toSet();
        final freshIndex = _candidates.indexWhere(
          (url) => !previousSet.contains(url),
        );
        if (freshIndex >= 0) {
          _retryTimer?.cancel();
          _retryCount = 0;
          _failedNotified = false;
          setState(() {
            _candidateIndex = freshIndex;
            _coverRevision++;
            _loaded = false;
            _failed = false;
          });
          return;
        }
      }
      if (_candidateIndex >= _candidates.length) {
        _candidateIndex = 0;
      }
    }
  }

  /// 祖先是否已提供按下反馈（task-50 候选 A 的**双层守卫**，见 [build] 的说明）
  ///
  /// ⚠️ 为什么不只看 `widget.onTap != null` 就够：
  ///   `lib/ui/home_page.dart:991` **已经**在调用点包了 `PressFeedback`
  ///   ⇒ 这里若再包一层，缩放会**叠乘** `0.97 × 0.97 = 0.9409`
  ///     （按下"缩太狠"），且两层时长各自跑 ⇒ 观感不一致。
  ///   ★ 祖先已有 ⇒ 这里让位（`enabled: false` ⇒ `PressFeedback` 直接返回
  ///     child，**零 `AnimatedScale` 层**）⇒ 全仓恒为**单层**。
  ///
  /// ⚠️ `findAncestorWidgetOfExactType` **不建立依赖**（不因祖先变化而重建）——
  ///   这里可接受：祖先的增删必然伴随本子树的 widget 更新 ⇒ `build` 会重跑。
  bool get _hasPressAncestor =>
      context.findAncestorWidgetOfExactType<PressFeedback>() != null;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final releaseStatus = widget.releaseStatus;
    final subtitle = widget.subtitle;
    final cover = _activeCover;
    final coverRevision = _coverRevision;
    /*
     * ★★ 宽度**不许超过父级给的约束** —— 原版 `.poster { max-width: 100% }`
     *    （`base.css:687-744`，`:704-708` 那段注释就是为这个问题写的）。
     *
     * # 不写这一句会怎样
     * `SizedBox(width: w)` 传下去的是**紧约束**，但当父级给的上限比 `w` 小
     * 时 `BoxConstraints.enforce`（SDK `rendering/box.dart:222`）会把它压到
     * 父级上限 ⇒ 卡片**被压扁**（图与标题一起缩），而 `layoutWidth` 还是
     * `w` ⇒ 按错误的尺寸解码封面（解码出来又被裁 ⇒ 糊）。
     * ```text
     * 原版实测：桌面 1280px → 列宽 161 < 海报 168 → 溢出 7px
     *           手机 412px → 列宽 116 < 海报 168 → 溢出 52px
     * ⇒ 现在网格按 `auto-fill` 分列，列宽一般不会小于 152/112，
     *   但**嵌入用法**（比窗口窄的容器、`_ContinueCard` 那种同族网格）
     *   仍可能出现 ⇒ 显式取一次最小值，让解码尺寸与显示尺寸同源。
     * ```
     */
    final avail = MediaQuery.sizeOf(context).width;
    final want = widget.width ?? AppMetrics.posterWidth;
    final w = want > avail ? avail : want;

    // ★ task-50 候选 C1：先造好卡片本体，最后再套 `MouseRegion`（见方法末尾）
    //   ⚠️ 用 `final card =` 而不是把 `MouseRegion` 直接写在 `return` 上：
    //      后者要让下面 275 行整体多缩进两格 ⇒ 纯噪声 diff。
    final bool ringed = widget.focused || (_focused && Device.needsFocusRing);
    final card = SizedBox(
      width: w,
      /*
       * ★★★ task-50 候选 A：按下反馈（2026-09-29）
       *
       * # 为什么加在**组件级**而不是各调用点
       * ```text
       * `PosterCard` 有 **5 个调用点**（browse / follow / home / search / my_shelf）。
       * 只有 `home_page.dart:991` 在调用点包了 `PressFeedback`
       *   ⇒ 其余 **4 个页面的海报卡片"按下去毫无反应"**（真实功能缺失，不是美化）。
       * ⇒ 放进组件本身：**一处生效、5 页受益**，且不会再有"漏了一页"。
       * ```
       *
       * # 为什么用 `PressFeedback` 而不是 `InkWell` 的水波纹
       * ```text
       * 本卡片内部**已有** `InkWell`（点击行为**一个字节都不动**）。
       * `PressFeedback` 用 `Listener`（**不消费手势**）⇒ 缩放只是**视觉叠加**。
       * ```
       *
       * # 判据映射（Lead 五条）
       * ```text
       * ① 反馈操作      ⇒ 按下 scale 真的变小（读渲染矩阵，不是读参数）
       * ② ≤150ms        ⇒ 按下 90ms（`Motion.press`）/ 回弹 150ms（`Motion.fast`）
       * ③ 可打断        ⇒ 中途抬起/取消都回弹，不卡在按下态
       * ④ Reduce Motion ⇒ 走 `MotionPrefs`（开 ⇒ `Duration.zero`，
       *                   仍保留"按下变小"这个**状态**，只去掉过渡）
       * ⑤ 惯用法        ⇒ `AnimatedScale`（`ImplicitlyAnimatedWidget`）
       * ```
       *
       * # ⚠️ 双层守卫（`_hasPressAncestor`）
       * ```text
       * `home_page.dart:991` 已在调用点包了一层 ⇒ 这里再包会**叠乘**
       *   `0.97 × 0.97 = 0.9409`（按下缩太狠）+ 两层时长各自跑（观感不一致）。
       * ⇒ 祖先已有 `PressFeedback` ⇒ 这里 `enabled: false` 让位（零 `AnimatedScale` 层）。
       * ```
       *
       * # ⚠️ `onTap == null` ⇒ 不包
       * ```text
       * 不可点的卡片"按下去会缩"是**假的可点击暗示**。
       * ⇒ `enabled: widget.onTap != null`（`&&` 短路 ⇒ 连祖先查找都不做）。
       * ```
       */
      child: PressFeedback(
        enabled: widget.onTap != null && !_hasPressAncestor,
        child: _PosterTapSurface(
          onTap: widget.onTap,
          onFocusChange: (f) {
            if (f != _focused) setState(() => _focused = f);
          },
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              // ── 海报本体 ──
              Stack(
                clipBehavior: Clip.none,
                children: [
                  AspectRatio(
                    aspectRatio: AppMetrics.posterAspect,
                    child: ClipRRect(
                      borderRadius: Radii.rMd,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          /*
                           * 占位底色（图未加载或失败时可见）
                           *
                           * ★★★ task-37：从硬编码深色 `#23262E` 改成
                           * **前景色的 5%** —— 照抄原版
                           * `base.css:734` / `theme-light.css:220`
                           * （两处都是 5%，只是叠的基色不同）。
                           *
                           * # 为什么这样就不"割裂"了（用户原话）
                           *
                           * 旧值 `#23262E` 在浅色主题（用户的实际主题）下
                           * 是背景 `#EEF0F6` 上一个**近黑方块**（对比度 ≈12:1），
                           * 所以"深色方块 → 彩色海报"的跳变非常明显。
                           *
                           * 新写法合成后与背景**只差 5%**：
                           * ```text
                           * 浅色：黑 5% 叠 #EEF0F6 → ≈ #E3E5EB
                           * 深色：白 5% 叠 #0A0A0A → ≈ #161616
                           * ```
                           * ⇒ 占位几乎融进背景，图片淡入时看到的是
                           *   「背景 → 图片」，不是「色块 → 图片」。
                           *
                           * ⚠️ 用 `colors.onSurface`（前景色）而不是写死的黑/白：
                           *    前景色天然是"与背景相反"的那个方向，
                           *    所以**一条规则同时管住深浅两个主题**，
                           *    不需要 `if (brightness)` 分支。
                           */
                          Container(
                            color: colors.onSurface.withValues(
                              alpha: AppColors.posterPlaceholderAlpha,
                            ),
                          ),

                          // 图片（切换候选封面或重试时随 coverRevision 换 key，避免复用旧失败 _ImageState 残留异常）
                          if (_activeCover != null &&
                              _activeCover!.isNotEmpty &&
                              !_failed)
                            KeyedSubtree(
                              key: ValueKey<int>(coverRevision),
                              child: _coverFor(cover!, coverRevision, w),
                            ),

                          // 旧 `? '?'` 与大号首字都不再作为封面内容。
                          // 加载中保持轻量图标占位；无图或全部候选失败时渲染柔和渐变海报占位。
                          if (cover == null || _failed)
                            ExcludeSemantics(
                              child: _PosterArtPlaceholder(title: widget.title),
                            )
                          else if (!_loaded)
                            ExcludeSemantics(
                              child: Center(
                                child: Icon(
                                  AppIcons.movie_outlined,
                                  size: Sp.x6,
                                  color: colors.onSurfaceVariant.withValues(
                                    alpha: 0.4,
                                  ),
                                ),
                              ),
                            ),

                          // 评分 / 状态贴在海报角落，未读数保留红底白字。
                          // Row 为未读数留实际宽度，放大文字时也不与评分重叠。
                          if (widget.unread > 0 ||
                              (widget.badge != null &&
                                  widget.badge!.isNotEmpty))
                            Positioned(
                              top: Sp.x2,
                              left: Sp.x2,
                              right: Sp.x2,
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (widget.unread > 0)
                                    _Chip(
                                      text: widget.unread > 99
                                          ? '99+'
                                          : '${widget.unread}',
                                      color: AppColors.badge,
                                      solid: true,
                                    ),
                                  if (widget.unread > 0 &&
                                      widget.badge != null &&
                                      widget.badge!.isNotEmpty)
                                    const SizedBox(width: Sp.x1),
                                  if (widget.badge != null &&
                                      widget.badge!.isNotEmpty)
                                    Expanded(
                                      child: LayoutBuilder(
                                        builder: (context, constraints) =>
                                            Align(
                                              alignment: Alignment.topRight,
                                              child: _Chip(
                                                text: widget.badge!,
                                                maxWidth: constraints.maxWidth,
                                              ),
                                            ),
                                      ),
                                    ),
                                ],
                              ),
                            ),

                          /*
                           * ★★★ task-50 候选 C1：鼠标悬停高亮（2026-09-30）
                           *
                           * # 为什么加在这里（而不是"再包一层 widget"）
                           * ```text
                           * 本组件**已有**一个 `Stack`（海报本体 + 角标 + 未读 + 聚焦环）
                           *   ⇒ 悬停层作为它的**最后一个兄弟**即可：
                           *     `Positioned.fill` **不进布局** ⇒ 卡片几何一个像素都不变。
                           * ★ 这一点是**既有测试**逼出来的（不是我随便选的）：
                           *   `t50a_poster_press_test.dart` C5 断言"加层后 PosterCard 的
                           *   rect 不变"、C1 断言子树里**恰好一层** `Transform`
                           *   ⇒ 悬停**不能**用 `AnimatedScale`（那会再加一层 Transform，
                           *     两条既有断言立刻变红），也不能用 `Container(color:)`
                           *     （`task37_poster_placeholder_test.dart` 的
                           *      `placeholderColorOf` 取"子树里第一个 color != null 的
                           *      Container" ⇒ 会被本层抢先取到，让占位色断言读错对象）。
                           * ```
                           *
                           * # 为什么用 `AnimatedOpacity` 而不是 `AnimatedContainer`
                           * ```text
                           * 判据⑤ 惯用法：`AnimatedOpacity` 是隐式动画（可打断，判据③）。
                           * ★ 它内部是 `FadeTransition` → `RenderOpacity` ——
                           *   **零 `Transform`**（`AnimatedScale` 才会插 Transform）
                           *   ⇒ 与上面那条"恰好一层 Transform"的既有断言**天然不冲突**。
                           * ★ 而且"透明度 0 → 1"这个读数**比颜色插值更好测**：
                           *   直接读 `FadeTransition.opacity.value`，是精确 double。
                           * ```
                           *
                           * # 为什么 `IgnorePointer`
                           * ```text
                           * 本层铺满整张海报 ⇒ 若不忽略指针，它会参与命中测试。
                           * 卡片的点击由 `InkWell`（**祖先**）负责，理论上仍收得到；
                           * 但"多一个可能吃掉事件的层"没有任何好处 ⇒ 显式忽略，
                           * 让命中测试结果与加本层之前**逐字节相同**。
                           * ```
                           *
                           * # 为什么 `onTap == null` 就不画（判据①的边界）
                           * ```text
                           * 不可点的卡片"移上去会亮"是**假的可点击暗示** ——
                           * 与 `PressFeedback` 那条 `enabled: widget.onTap != null`
                           * 是同一个理由（见上面候选 A 的注释）。
                           * ```
                           */
                          if (widget.showBottomScrim)
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: 0,
                              height: 36,
                              child: IgnorePointer(
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: Alignment.topCenter,
                                      end: Alignment.bottomCenter,
                                      stops: const [0.0, 0.45, 1.0],
                                      colors: [
                                        Colors.transparent,
                                        Colors.black.withValues(alpha: 0.16),
                                        Colors.black.withValues(alpha: 0.46),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          if (releaseStatus != null && releaseStatus.isNotEmpty)
                            Positioned(
                              left: Sp.x2,
                              right: Sp.x2,
                              bottom: widget.releaseStatusBottomInset,
                              child: LayoutBuilder(
                                builder: (context, constraints) => Align(
                                  alignment: Alignment.bottomRight,
                                  child: _ReleaseStatusBadge(
                                    text: releaseStatus,
                                    maxWidth: constraints.maxWidth,
                                  ),
                                ),
                              ),
                            ),
                          if (widget.onTap != null)
                            Positioned.fill(
                              child: IgnorePointer(
                                child: AnimatedOpacity(
                                  // ★ 测试用它定位本层（`PosterCard` 里还有**另一个**
                                  //   `AnimatedOpacity` —— 图片首帧淡入，必须区分开）
                                  key: const ValueKey<String>(
                                    'poster-hover-glow',
                                  ),
                                  opacity: _hover ? 1 : 0,
                                  // ★ 判据②：150ms（`Motion.fast`，高频操作走最低档）
                                  //   判据④：`MotionPrefs` ⇒ 系统"减少动态效果"时
                                  //           `Duration.zero`（状态仍在，只是无过渡）
                                  duration: MotionPrefs.duration(
                                    context,
                                    Motion.fast,
                                  ),
                                  curve: MotionPrefs.curve(
                                    context,
                                    Motion.easeOut,
                                  ),
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      // 极淡的品牌色罩（8%）：让"亮起来"有实体感，不画外框
                                      color: colors.primary.withValues(
                                        alpha: 0.08,
                                      ),
                                      borderRadius: Radii.rMd,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  if (ringed)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: Radii.rMd,
                            color: colors.primary.withValues(alpha: 0.14),
                          ),
                        ),
                      ),
                    ),
                ],
              ),

              // Release state stays on the cover; captions describe the item.
              if (widget.showCaption) ...[
                const SizedBox(height: Sp.x3 / 2),
                // 高度继续与轨道 / 网格使用的 AppMetrics 同源。
                if (widget.titleLines > 1)
                  SizedBox(
                    height:
                        AppMetrics.posterTitleLine *
                        widget.titleLines *
                        AppMetrics.cardTextScale,
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: Text(
                        widget.title,
                        maxLines: widget.titleLines,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: FontSizes.sm,
                          fontWeight: FontWeights.regular,
                          color: colors.onSurface,
                          height: AppMetrics.posterTitleLine / FontSizes.sm,
                        ),
                      ),
                    ),
                  ),
                if (widget.titleLines <= 1)
                  SizedBox(
                    height: PosterCard._captionLineHeightOf(
                      context,
                      FontSizes.sm,
                    ),
                    child: Text(
                      widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: FontSizes.sm,
                        height: 1.35,
                        fontWeight: FontWeights.regular,
                        color: colors.onSurface,
                      ),
                    ),
                  ),
                if (subtitle != null && subtitle.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: SizedBox(
                      height: PosterCard._captionLineHeightOf(
                        context,
                        FontSizes.cap,
                      ),
                      child: Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: FontSizes.cap,
                          height: 1.35,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
    );

    /*
     * ★★★ task-50 候选 C1：悬停检测 + 手型光标
     *
     * # 为什么 `MouseRegion` 包在**整张卡片**外面
     * ```text
     * 悬停高亮画在海报区（Stack 里），但"什么算悬停"应当是**整张卡片**：
     * 鼠标移到标题文字上时，用户认为他仍在"这张卡片上"。
     * ⇒ 检测层包最外层（含标题/副标题），高亮层只画在海报区。
     * ```
     *
     * # 为什么 `cursor` 要跟着 `onTap` 变
     * ```text
     * `SystemMouseCursors.click`（手型）= "这里可以点"。
     * `onTap == null` 时卡片不可点 ⇒ 必须退回默认箭头
     *   （否则又是一个"假的可点击暗示"）。
     * ```
     *
     * # ⚠️ `MouseRegion` 对既有行为的影响 = 0
     * ```text
     * · 不进布局（`getRect(PosterCard)` 不变 —— `t50a` C5 断言过）
     * · 不插 `Transform`（`t50a` C1 断言"恰好一层"）
     * · 不改命中测试（它只"听"悬停，点击仍由内层 `InkWell` 处理 —— `t50a` C4）
     * · `flutter test` 里 `tester.tap` **不发**悬停事件 ⇒ 既有测试不受影响
     * ```
     */
    return MouseRegion(
      cursor: widget.onTap != null
          ? SystemMouseCursors.click
          : MouseCursor.defer,
      onEnter: (_) {
        if (!_hover) setState(() => _hover = true);
      },
      onExit: (_) {
        if (_hover) setState(() => _hover = false);
      },
      /*
       * ★★★ 每张卡片一道 RepaintBoundary（Owner「很多地方我感觉都卡卡的」）
       *
       * # 为什么首页滑动会"整片一起重画"
       *
       * 没有 RepaintBoundary 时，Flutter 只在**能证明**某棵子树在滚动中
       * 不会改像素时才保留它的绘制结果。`PosterCard` 里恰好有
       * **AnimatedOpacity**（悬停层与图片首帧淡入）—— 它是**隐式动画**，
       * 框架无法证明"没有新帧到来"，于是每一帧都把整条轨道重画一��：
       *
       * ```text
       * 横向轨道一屏 ≈ 7~12 张卡 ⇒ 每卡 ~8 层（RoundedClip + Image +
       * Badge + HoverGlow + Text …）⇒ 一帧要重画近百个 RenderObject
       * ```
       *
       * # 加了之后
       *
       * 每张卡的绘制结果被缓存进自己的 layer ⇒ 滚动时只有**新进入视口**
       * 的那几张需要真的画，其余直接复用 ⇒ 重画面从"整屏"降到"增量"。
       *
       * ⚠️ **观感逐字不变**：RepaintBoundary 只影响"什么时候重画"，
       *   不改变任何几何、颜色或动画时长。
       * ⚠️ ⚠️ **必须是最外层**：若放在 `MouseRegion` 里面，
       *   悬停高亮（它自己要变像素）就落在边界之外 —— 边界会失效。
       *   放在最外层则是**每张卡各自一层**，互不牵连。
       * ⚠️ 代价：每张卡多一个 layer（约几十字节）。
       *   换来的是"滚动时绘制量与滚动距离**无关**"—— 值这个钱。
       */
      child: RepaintBoundary(child: card),
    );
  }
}

class _PosterArtPlaceholder extends StatelessWidget {
  const _PosterArtPlaceholder({required this.title});

  final String title;

  static const _hues = <double>[
    210, // 雾蓝
    190, // 青灰
    162, // 松石
    252, // 暮紫
    32, // 暖砂
    8, // 赭红
    126, // 苔绿
    228, // 烟靛
  ];

  static int _stableHash(String text) {
    var hash = 2166136261;
    for (final unit in text.codeUnits) {
      hash ^= unit;
      hash = (hash * 16777619) & 0x7fffffff;
    }
    return hash;
  }

  @override
  Widget build(BuildContext context) {
    final brightness = Theme.of(context).brightness;
    final isDark = brightness == Brightness.dark;
    final cleanTitle = title.trim();
    final hue = _hues[_stableHash(cleanTitle.isEmpty ? 'poster' : cleanTitle) %
        _hues.length];
    final nextHue = (hue + 22) % 360;

    final topColor = isDark
        ? HSLColor.fromAHSL(1, hue, 0.24, 0.19).toColor()
        : HSLColor.fromAHSL(1, hue, 0.26, 0.92).toColor();
    final bottomColor = isDark
        ? HSLColor.fromAHSL(1, nextHue, 0.20, 0.13).toColor()
        : HSLColor.fromAHSL(1, nextHue, 0.20, 0.85).toColor();
    final accentColor = isDark
        ? HSLColor.fromAHSL(1, hue, 0.34, 0.76).toColor()
        : HSLColor.fromAHSL(1, hue, 0.32, 0.34).toColor();
    final borderColor = accentColor.withValues(alpha: isDark ? 0.22 : 0.18);
    final badgeBg = accentColor.withValues(alpha: isDark ? 0.16 : 0.10);

    return DecoratedBox(
      key: const ValueKey<String>('poster-art-placeholder'),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [topColor, bottomColor],
        ),
        borderRadius: Radii.rMd,
        border: Border.all(color: borderColor, width: 1),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Sp.x3,
          vertical: Sp.x3,
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                color: badgeBg,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: accentColor.withValues(alpha: isDark ? 0.24 : 0.16),
                  width: 0.8,
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: Icon(
                  AppIcons.movie_outlined,
                  size: Sp.x6,
                  color: accentColor.withValues(alpha: isDark ? 0.85 : 0.78),
                ),
              ),
            ),
            if (cleanTitle.isNotEmpty) ...[
              const SizedBox(height: Sp.x3),
              RichText(
                key: const ValueKey<String>('poster-placeholder-title'),
                textAlign: TextAlign.center,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                text: TextSpan(
                  text: cleanTitle,
                  style: TextStyle(
                    fontSize: FontSizes.cap,
                    fontWeight: FontWeight.w600,
                    height: 1.35,
                    color: accentColor.withValues(alpha: isDark ? 0.90 : 0.88),
                  ),
                ),
              ),
              const SizedBox(height: Sp.x2),
              SizedBox(
                width: 24,
                height: 2,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: accentColor.withValues(alpha: isDark ? 0.35 : 0.28),
                    borderRadius: BorderRadius.circular(1),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _PosterTapSurface extends StatelessWidget {
  const _PosterTapSurface({
    required this.onTap,
    required this.onFocusChange,
    required this.child,
  });

  final VoidCallback? onTap;
  final ValueChanged<bool> onFocusChange;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (onTap == null) return child;
    // Hover and focus visuals live on the rounded cover itself; avoid a
    // full-column rectangular hover overlay or outer clip over the caption.
    return Semantics(
      button: true,
      enabled: true,
      onTap: onTap,
      child: FocusableActionDetector(
        onFocusChange: onFocusChange,
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.select): ActivateIntent(),
        },
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              onTap!();
              return null;
            },
          ),
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: child,
        ),
      ),
    );
  }
}

class _ReleaseStatusBadge extends StatelessWidget {
  const _ReleaseStatusBadge({required this.text, required this.maxWidth});

  final String text;
  final double maxWidth;

  @override
  Widget build(BuildContext context) => miuix.MiuixBadge(
    key: const ValueKey('poster-release-status'),
    containerColor: Colors.black.withValues(alpha: .76),
    contentColor: Colors.white,
    child: ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: (maxWidth - 12).clamp(0.0, double.infinity),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w600,
            height: 1.2,
            color: Colors.white,
          ),
        ),
      ),
    ),
  );
}

/// Actual Miuix badges preserve readable labels over arbitrary poster images.
/// Unread counts keep their explicit solid semantic color.
class _Chip extends StatelessWidget {
  const _Chip({
    required this.text,
    this.color,
    this.solid = false,
    this.maxWidth,
  });
  final String text;
  final Color? color;
  final bool solid;
  final double? maxWidth;

  @override
  Widget build(BuildContext context) => miuix.MiuixBadge(
    containerColor: solid
        ? color ?? Colors.black87
        : Colors.black.withValues(alpha: .72),
    contentColor: solid ? Colors.white : color ?? Colors.white,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
      // MiuixBadge measures its child without horizontal constraints. Keep the
      // bound inside it so a long source label cannot cover the whole poster.
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: maxWidth == null
              ? double.infinity
              : (maxWidth! - Sp.x3).clamp(0.0, double.infinity).toDouble(),
        ),
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: FontSizes.cap,
            fontWeight: FontWeight.w600,
            height: 1.2,
            color: solid ? Colors.white : color ?? Colors.white,
          ),
        ),
      ),
    ),
  );
}

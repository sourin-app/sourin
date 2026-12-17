// ═══════════════════════════════════════════════════════════════════════
//  详情页的线路选择器（支持任意深度嵌套）
// ═══════════════════════════════════════════════════════════════════════
//
// # 本文件的历史（**绕行已撤除，根因已修**）
//
// 这里原本是「原始 JSON 读取层」—— 因为 `models.dart` 的 `PlaySource`
// 三个键名全错、`MediaDetail` 缺 `badges` / `meta`，所以它自己按 Rust
// 真名读原始 JSON，并定义了 `DetailSourceNode` / `DetailRawMeta` /
// `parseDetailSources` / `sourcesFromModels` 一整套**平行的类型**。
//
// 那层绕行**已经撤掉**：`models.dart` 的根因修好了（`PlaySource` 补上
// `title` / `count` / `nested`，`MediaDetail` 补上 `badges` / `meta`）。
//
// ★ 为什么必须撤（不是"能用就行"）：
// ```text
// 留着就是仓库里的**第二份契约** ——
// 以后 Rust 改了字段名，两处都要改，而漏掉哪一处都不报错。
// 那正是这个文件原本要修的那类静默 bug，不能自己再造一个。
// ```
// 前两批（`ProxyCfg` / `_call`）也是这么处理的：**没有留兼容层**。
//
// 现在这里只剩**纯渲染**：`DetailSourcePicker` + `_Level` + `_SourceButton`，
// 数据一律用 `models.dart` 的 `PlaySource`。
//
// # 与原版 `SourcePicker.vue` 的逐条对应
//
// | 原版（SourcePicker.vue） | 这里 |
// |---|---|
// | `:35` `visible = sources.length > 1` 单选项隐藏该层 | [_Level] 的 `_show` |
// | `:38-44` 收集所有子层的 `nested` 平铺成下一层 | [PlaySource.nested] 直接用 |
// | `:49-52` `containsActive` 命中子树即高亮 | [_Level] 的 `_containsActive` |
// | `:60-69` `s.title \|\| s.code` + `v-if="s.count"` 角标 | [PlaySource.label] / `count > 0` |
// | `:74-80` 递归渲染子层 | [_Level] 递归 `_Level` |
//
// ⚠️ 原版把「所有父项的子线路**合并**成一个平铺层」（`:38-44`），
//    而不是"点开某一项才展开它的子层"。这里**照抄合并**——
//    否则交互就与原版不一致了（原版没有"展开/收起"这个概念）。

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models.dart';

import 'package:flutter_miuix/miuix.dart' as miuix;

import 'miuix_controls.dart' as ui;
import 'source_pan_badge.dart';
import '../tokens.dart';

/// 线路选择器（支持任意深度嵌套，单行横向滑动 + 鼠标滚轮横滚 + 自动滚入选中项）
class DetailSourcePicker extends StatelessWidget {
  const DetailSourcePicker({
    super.key,
    required this.sources,
    required this.active,
    required this.onPick,
    this.qualityLabel,
    this.isFailed,
    this.panLabel,
    this.leadingLabel,
  });

  /// 顶层线路
  final List<PlaySource> sources;

  /// 当前选中的 code（任意层级）
  final String active;

  /// 用户点了某一项（可能是嵌套里的）
  final ValueChanged<PlaySource> onPick;
  final String? Function(String)? qualityLabel;
  final bool Function(String)? isFailed;
  final String? Function(PlaySource)? panLabel;
  final String? leadingLabel;

  @override
  Widget build(BuildContext context) {
    return _Level(
      sources: sources,
      active: active,
      depth: 0,
      onPick: onPick,
      qualityLabel: qualityLabel,
      isFailed: isFailed,
      panLabel: panLabel,
      leadingLabel: leadingLabel,
    );
  }
}

/// 一层线路 + 它下面的所有层
class _Level extends StatefulWidget {
  const _Level({
    required this.sources,
    required this.active,
    required this.depth,
    required this.onPick,
    required this.qualityLabel,
    required this.isFailed,
    required this.panLabel,
    required this.leadingLabel,
  });

  final List<PlaySource> sources;
  final String active;
  final int depth;
  final ValueChanged<PlaySource> onPick;
  final String? Function(String)? qualityLabel;
  final bool Function(String)? isFailed;
  final String? Function(PlaySource)? panLabel;
  final String? leadingLabel;

  @override
  State<_Level> createState() => _LevelState();
}

class _LevelState extends State<_Level> {
  final ScrollController _scrollCtrl = ScrollController();
  final Map<String, GlobalKey> _itemKeys = <String, GlobalKey>{};

  /// 单选项的层**不渲染**（原版 `SourcePicker.vue:35`）
  bool get _show => widget.sources.length > 1;

  /// 收集所有子线路，合并成下一层（原版 `:38-44`）
  List<PlaySource> get _children => [
    for (final s in widget.sources) ...s.nested,
  ];

  /// 该项自己或其子树里含选中项（原版 `:49-52`）
  bool _containsActive(PlaySource s) {
    if (s.code == widget.active) return true;
    return s.nested.any(_containsActive);
  }

  GlobalKey _keyFor(String code) =>
      _itemKeys.putIfAbsent(code, () => GlobalKey(debugLabel: 'src:$code'));

  bool _isItemFailed(String code, String? quality) {
    if (widget.isFailed?.call(code) == true) return true;
    return quality == '无效';
  }

  static bool _sourceOrderEqual(List<PlaySource> a, List<PlaySource> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].code != b[i].code) return false;
    }
    return true;
  }

  @override
  void initState() {
    super.initState();
    _scheduleScrollActiveIntoView(animate: false);
  }

  @override
  void didUpdateWidget(covariant _Level oldWidget) {
    super.didUpdateWidget(oldWidget);
    final validCodes = {for (final s in widget.sources) s.code};
    _itemKeys.removeWhere((code, _) => !validCodes.contains(code));
    if (oldWidget.active != widget.active ||
        !_sourceOrderEqual(oldWidget.sources, widget.sources)) {
      _scheduleScrollActiveIntoView(animate: true);
    }
  }

  void _scheduleScrollActiveIntoView({required bool animate}) {
    if (!_show) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      PlaySource? activeSource;
      for (final s in widget.sources) {
        if (_containsActive(s)) {
          activeSource = s;
          break;
        }
      }
      if (activeSource == null) return;
      final ctx = _itemKeys[activeSource.code]?.currentContext;
      if (ctx == null) return;
      Scrollable.ensureVisible(
        ctx,
        alignment: 0.3,
        duration: animate ? const Duration(milliseconds: 220) : Duration.zero,
        curve: Curves.easeOutCubic,
      );
    });
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !_scrollCtrl.hasClients) return;
    final delta = event.scrollDelta.dy != 0
        ? event.scrollDelta.dy
        : event.scrollDelta.dx;
    if (delta == 0) return;
    final max = _scrollCtrl.position.maxScrollExtent;
    if (max <= 0) return;
    final target = (_scrollCtrl.offset + delta).clamp(0.0, max);
    if ((target - _scrollCtrl.offset).abs() >= 0.5) {
      _scrollCtrl.jumpTo(target);
    }
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final children = _children;
    final colors = Theme.of(context).colorScheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_show)
          Padding(
            padding: EdgeInsets.only(
              left: AppMetrics.contentPadding + widget.depth * Sp.x4,
              right: AppMetrics.contentPadding,
              bottom: Sp.x2,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (widget.depth == 0 &&
                    widget.leadingLabel != null &&
                    widget.leadingLabel!.isNotEmpty) ...[
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        widget.leadingLabel!,
                        style: TextStyle(
                          fontSize: FontSizes.sm,
                          fontWeight: FontWeight.w600,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      Text(
                        ' :',
                        style: TextStyle(
                          fontSize: FontSizes.sm,
                          fontWeight: FontWeight.w600,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(width: Sp.x2),
                ],
                Expanded(
                  child: Listener(
                    onPointerSignal: _handlePointerSignal,
                    child: SingleChildScrollView(
                      controller: _scrollCtrl,
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (var i = 0; i < widget.sources.length; i++) ...[
                            if (i > 0) const SizedBox(width: Sp.x2),
                            Builder(
                              builder: (_) {
                                final s = widget.sources[i];
                                final quality = widget.qualityLabel?.call(
                                  s.code,
                                );
                                final failed = _isItemFailed(s.code, quality);
                                final resolvedPan =
                                    widget.panLabel?.call(s) ??
                                    panLabelFromText(s.label) ??
                                    panLabelFromText(s.code);
                                return KeyedSubtree(
                                  key: _keyFor(s.code),
                                  child: _SourceButton(
                                    key: ValueKey(s.code),
                                    label: s.label,
                                    quality: quality,
                                    panLabel: resolvedPan,
                                    failed: failed,
                                    count: s.count,
                                    active: _containsActive(s),
                                    onTap: () => widget.onPick(s),
                                  ),
                                );
                              },
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),

        // 递归：子层
        if (children.isNotEmpty)
          _Level(
            sources: children,
            active: widget.active,
            depth: widget.depth + 1,
            onPick: widget.onPick,
            qualityLabel: widget.qualityLabel,
            isFailed: widget.isFailed,
            panLabel: widget.panLabel,
            leadingLabel: null,
          ),
      ],
    );
  }
}

/// A source option uses the shared Miuix choice control, including TV focus.
class _SourceButton extends StatelessWidget {
  const _SourceButton({
    super.key,
    required this.label,
    required this.quality,
    this.panLabel,
    required this.failed,
    required this.count,
    required this.active,
    required this.onTap,
  });

  final String label;
  final String? quality;
  final String? panLabel;
  final bool failed;
  final int count;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = miuix.MiuixTheme.of(context).colors;
    final scheme = Theme.of(context).colorScheme;
    final selectedText = failed ? scheme.onErrorContainer : colors.onPrimary;
    final badgeText = active ? selectedText : colors.onSurface;
    final button = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 260),
      child: ui.ChoiceChip(
        selected: active,
        selectedColor: failed ? scheme.errorContainer : null,
        labelStyle: active && failed ? TextStyle(color: selectedText) : null,
        onSelected: (_) => onTap(),
        label: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (panLabel != null && panLabel != '网盘') ...[
              PanDriveIcon(
                labelOrKind: panLabel!,
                size: 14,
                bordered: active,
              ),
              const SizedBox(width: 5),
            ],
            Flexible(
              child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
            if (quality != null) ...[
              const SizedBox(width: Sp.x2),
              Text(
                quality!,
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  fontWeight: FontWeight.w600,
                  color: failed
                      ? (active
                            ? selectedText
                            : colors.onSurface.withValues(alpha: 0.6))
                      : null,
                ),
              ),
            ],
            if (count > 0) ...[
              const SizedBox(width: Sp.x2),
              miuix.MiuixBadge(
                containerColor: active
                    ? selectedText.withValues(alpha: 0.18)
                    : colors.surfaceContainer,
                contentColor: badgeText,
                child: Text(
                  '$count',
                  style: TextStyle(
                    fontSize: FontSizes.cap,
                    color: badgeText,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
    if (!failed || active) return button;
    return Opacity(opacity: 0.55, child: button);
  }
}

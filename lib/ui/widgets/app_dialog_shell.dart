/// Shared dialog layout with a real Miuix card and one dismissal contract.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart';

import '../../core/device.dart';
import '../app_scaffold.dart';
import '../app_theme.dart';
import '../spatial_nav.dart' show ensureDialogInitialFocus;
import '../tokens.dart';
import '../../design/icons/app_icons.dart';
import 'app_miuix_dialog_host.dart';
import 'miuix_controls.dart' as ui;
import 'overlay_motion.dart';

class AppDialogShell extends StatelessWidget {
  const AppDialogShell({
    super.key,
    required this.title,
    required this.child,
    this.subtitle,
    this.onClose,
    this.headerAction,
    this.actions,
    this.width = 560,
    this.fill = true,
    this.scrollable = true,
    this.contentPadding,
    this.headerPadding,
    this.motion = false,
    this.margin,
    this.maxHeight,
    this.footer,
    this.icon,
    this.closeEnabled = true,
    this.forceDarkCard = false,
    this.glass = false,
  });

  /// Legacy call-site option. Miuix owns the surface in both modes.
  final bool glass;
  static const double _kMaxHeight = 620;
  final String title;
  final String? subtitle;
  final Widget child;
  final VoidCallback? onClose;
  final Widget? headerAction;
  final Widget? actions;
  final double width;
  final bool fill;
  final bool scrollable;
  final EdgeInsets? contentPadding;
  final EdgeInsets? headerPadding;
  final bool motion;
  final EdgeInsets? margin;
  final double? maxHeight;
  final Widget? footer;
  final IconData? icon;
  final bool closeEnabled;
  final bool forceDarkCard;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final inset = margin ?? EdgeInsets.zero;
    final effectiveWidth = math.min(
      width,
      math.max(0.0, media.size.width - math.max(Sp.x4 * 2, inset.horizontal)),
    );
    final effectiveHeight = math.min(
      maxHeight ?? _kMaxHeight,
      math.max(
        0.0,
        media.size.height -
            media.viewInsets.bottom -
            media.padding.vertical -
            inset.vertical,
      ),
    );
    Widget card = Builder(
      builder: (cardContext) {
        final isDark = Theme.of(cardContext).brightness == Brightness.dark;
        final borderColor = isDark
            ? Colors.white.withValues(alpha: 0.08)
            : Colors.black.withValues(alpha: 0.06);
        return SizedBox(
          width: effectiveWidth,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: effectiveHeight),
            child: DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: ShapeDecoration(
                shape: miuix.MiuixSquircleBorder(
                  cornerRadius: Radii.lg,
                  side: BorderSide(color: borderColor),
                ),
              ),
              child: ClipRRect(
                borderRadius: Radii.rLg,
                child: miuix.MiuixCard(
                  cornerRadius: Radii.lg,
                  child: Material(
                    type: MaterialType.transparency,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _Header(
                          title: title,
                          subtitle: subtitle,
                          onClose: onClose,
                          headerAction: headerAction,
                          padding: headerPadding,
                          icon: icon,
                          closeEnabled: closeEnabled,
                        ),
                        Flexible(
                          child: scrollable
                              ? SingleChildScrollView(
                                  clipBehavior: Clip.antiAlias,
                                  padding:
                                      contentPadding ??
                                      const EdgeInsets.fromLTRB(
                                        Sp.x6,
                                        0,
                                        Sp.x6,
                                        Sp.x2,
                                      ),
                                  child: child,
                                )
                              : child,
                        ),
                        if (footer != null) footer!,
                        if (actions != null) _ActionBar(child: actions!),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
    final ambientTheme = Theme.of(context);
    if (forceDarkCard) {
      card = AppThemeHost(
        data: AppTheme.themeFor(Brightness.dark),
        child: card,
      );
    } else if (miuix.MiuixTheme.maybeOf(context)?.brightness !=
        ambientTheme.brightness) {
      card = AppThemeHost(
        data: ambientTheme,
        child: card,
      );
    }
    final overlay = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: closeEnabled ? onClose : null,
      child: _scrim(
        Center(
          child: Padding(
            padding: inset + EdgeInsets.only(bottom: media.viewInsets.bottom),
            child: GestureDetector(
              onTap: () {},
              child: motion ? OverlayCardMotion(child: card) : card,
            ),
          ),
        ),
      ),
    );
    Widget shell = fill
        ? SizedBox(
            width: media.size.width,
            height: media.size.height,
            child: overlay,
          )
        : overlay;
    shell = Shortcuts(
      shortcuts: const <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
      },
      child: TvDialogFocusGuard(
        preferNonTextInput: true,
        child: FocusTraversalGroup(child: shell),
      ),
    );
    shell = AppMiuixDialogHost(child: shell);
    // Keep the host mounted when a submission temporarily disables dismissal.
    // Removing this wrapper would dispose its popup, draft and focus scope.
    return CallbackShortcuts(
      bindings: {
        if (onClose != null)
          const SingleActivator(LogicalKeyboardKey.escape): () {
            if (closeEnabled) onClose!();
          },
        if (onClose != null)
          const SingleActivator(LogicalKeyboardKey.goBack): () {
            if (closeEnabled) onClose!();
          },
      },
      child: shell,
    );
  }

  Widget _scrim(Widget child) =>
      _AppDialogBackdrop(motion: motion, child: child);
}

class _AppDialogBackdrop extends StatefulWidget {
  const _AppDialogBackdrop({required this.motion, required this.child});
  final bool motion;
  final Widget child;

  @override
  State<_AppDialogBackdrop> createState() => _AppDialogBackdropState();
}

class _AppDialogBackdropState extends State<_AppDialogBackdrop> {
  static int _activeCount = 0;
  late final bool _nested;

  @override
  void initState() {
    super.initState();
    _nested = _activeCount > 0;
    _activeCount++;
  }

  @override
  void dispose() {
    _activeCount = math.max(0, _activeCount - 1);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final inPopupRoute = ModalRoute.of(context) is PopupRoute;
    // 路由层已自带半透明遮罩或已有底层弹窗时不再重复叠加 0.72 黑幕。
    final alpha = _nested ? 0.16 : (inPopupRoute ? 0.32 : 0.72);
    final color = Colors.black.withValues(alpha: alpha);
    return widget.motion
        ? OverlayScrim(color: color, child: widget.child)
        : ColoredBox(color: color, child: widget.child);
  }
}

class _Header extends StatelessWidget {
  const _Header({
    required this.title,
    this.subtitle,
    this.onClose,
    this.headerAction,
    this.padding,
    this.icon,
    this.closeEnabled = true,
  });
  final String title;
  final String? subtitle;
  final VoidCallback? onClose;
  final Widget? headerAction;
  final EdgeInsets? padding;
  final IconData? icon;
  final bool closeEnabled;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: padding ?? const EdgeInsets.fromLTRB(Sp.x6, Sp.x3, Sp.x3, Sp.x2),
      child: Row(
        children: [
          if (icon != null) ...[
            Icon(icon, color: colors.onSurfaceVariant),
            const SizedBox(width: Sp.x2),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    color: colors.onSurface,
                    fontSize: FontSizes.lg,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: Sp.x1),
                  Text(
                    subtitle!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: colors.onSurfaceVariant,
                      fontSize: FontSizes.cap,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (headerAction != null) headerAction!,
          if (onClose != null)
            ui.IconButton(
              onPressed: closeEnabled ? onClose : null,
              icon: Icon(AppIcons.close, color: colors.onSurface),
              tooltip: '关闭',
            )
          else
            // Retain the close control's slot while submission is pending.
            const SizedBox.square(dimension: Sp.x10),
        ],
      ),
    );
  }
}

class _ActionBar extends StatelessWidget {
  const _ActionBar({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      const ui.Divider(height: 1),
      Padding(
        padding: const EdgeInsets.fromLTRB(Sp.x6, Sp.x2, Sp.x6, Sp.x3),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [Flexible(child: child)],
        ),
      ),
    ],
  );
}

/// TV 模式下的弹窗焦点守护：挂载后自动把首焦点落入弹窗内可聚焦控件，
/// 关闭卸载后若触发前的原焦点仍挂载且可聚焦，则自动恢复原焦点。
///
/// 非 TV 模式（`!Device.needsFocusRing`）零额外聚焦干预，保持既有桌面与触屏行为。
class TvDialogFocusGuard extends StatefulWidget {
  const TvDialogFocusGuard({
    super.key,
    required this.child,
    this.preferNonTextInput = false,
  });

  final Widget child;
  final bool preferNonTextInput;

  @override
  State<TvDialogFocusGuard> createState() => _TvDialogFocusGuardState();
}

class _TvDialogFocusGuardState extends State<TvDialogFocusGuard> {
  FocusNode? _previousFocus;
  bool _restoreScheduled = false;

  @override
  void initState() {
    super.initState();
    if (!Device.needsFocusRing) return;
    final current = FocusManager.instance.primaryFocus;
    if (current != null && current is! FocusScopeNode) {
      _previousFocus = current;
    }
    _scheduleInitialFocus(remainingTries: 6);
  }

  void _scheduleInitialFocus({required int remainingTries}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !Device.needsFocusRing) return;
      final scope = FocusScope.of(context);
      final focused = ensureDialogInitialFocus(
        scope: scope,
        preferNonTextInput: widget.preferNonTextInput,
      );
      if (!focused && remainingTries > 1) {
        _scheduleInitialFocus(remainingTries: remainingTries - 1);
      }
    });
  }

  void _restorePreviousFocus() {
    if (_restoreScheduled || !Device.needsFocusRing) return;
    final previous = _previousFocus;
    _previousFocus = null;
    if (previous == null) return;
    _restoreScheduled = true;
    scheduleMicrotask(() {
      if (_canRestore(previous)) {
        previous.requestFocus();
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_canRestore(previous) && !previous.hasPrimaryFocus) {
          final current = FocusManager.instance.primaryFocus;
          final inPopup = _nodeInsidePopupRoute(current);
          if (!inPopup) {
            previous.requestFocus();
          }
        }
      });
    });
  }

  static bool _canRestore(FocusNode node) {
    final ctx = node.context;
    if (ctx == null || !node.canRequestFocus) return false;
    final route = ModalRoute.of(ctx);
    if (route != null && !route.isCurrent) return false;
    return true;
  }

  static bool _nodeInsidePopupRoute(FocusNode? node) {
    final ctx = node?.context;
    if (ctx == null) return false;
    return ModalRoute.of(ctx) is PopupRoute;
  }

  @override
  void dispose() {
    _restorePreviousFocus();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Historical capture probes still assign this flag; Miuix has no glass layer.
@visibleForTesting
bool debugSkipGlassShell = false;
bool skipGlassShellFor(BuildContext context) => true;

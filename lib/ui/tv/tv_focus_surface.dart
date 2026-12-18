import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;

import '../../core/device.dart';
import '../tokens.dart';
import '../widgets/motion_prefs.dart';

class TvFocusSurface extends StatefulWidget {
  const TvFocusSurface({
    super.key,
    required this.child,
    this.focusNode,
    this.autofocus = false,
    this.onActivate,
    this.onFocusChange,
    this.borderRadius = Radii.rMd,
    this.scaleOnFocus = true,
    this.focusScale = 1.04,
    this.borderWidth = 2.5,
    this.enabled = true,
    this.excludeChildFocus = false,
  });

  final Widget child;
  final FocusNode? focusNode;
  final bool autofocus;
  final VoidCallback? onActivate;
  final ValueChanged<bool>? onFocusChange;
  final BorderRadius borderRadius;
  final bool scaleOnFocus;
  final double focusScale;
  final double borderWidth;
  final bool enabled;
  final bool excludeChildFocus;

  @override
  State<TvFocusSurface> createState() => _TvFocusSurfaceState();
}

class _TvFocusSurfaceState extends State<TvFocusSurface> {
  static const _activationShortcuts = <ShortcutActivator, Intent>{
    SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
    SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
    SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
    SingleActivator(LogicalKeyboardKey.select): ActivateIntent(),
    SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
  };

  bool _focused = false;

  void _handleFocusChange(bool focused) {
    if (_focused != focused) {
      setState(() => _focused = focused);
    }
    widget.onFocusChange?.call(focused);
  }

  @override
  Widget build(BuildContext context) {
    final child = widget.excludeChildFocus
        ? ExcludeFocus(child: widget.child)
        : widget.child;

    // Touch and desktop paths avoid focus-ring animation overhead.
    if (!Device.needsFocusRing) {
      if (widget.focusNode == null &&
          !widget.autofocus &&
          widget.onActivate == null &&
          widget.onFocusChange == null) {
        return child;
      }
      return FocusableActionDetector(
        enabled: widget.enabled,
        focusNode: widget.focusNode,
        autofocus: widget.autofocus,
        onFocusChange: widget.onFocusChange,
        shortcuts: widget.onActivate == null ? null : _activationShortcuts,
        actions: widget.onActivate == null
            ? null
            : <Type, Action<Intent>>{
                ActivateIntent: CallbackAction<ActivateIntent>(
                  onInvoke: (_) {
                    widget.onActivate?.call();
                    return null;
                  },
                ),
              },
        child: child,
      );
    }

    final colors = miuix.MiuixTheme.of(context).colors;
    final active = _focused && widget.enabled;
    final duration = MotionPrefs.duration(context, Motion.fast);
    final curve = MotionPrefs.curve(context, Curves.easeOutCubic);
    final borderColor = Color.lerp(
      colors.primary,
      const Color(0xFFFFFFFF),
      0.38,
    )!;
    final glowColor = colors.primary.withValues(alpha: 0.42);

    Widget surface = AnimatedContainer(
      duration: duration,
      curve: curve,
      decoration: BoxDecoration(
        borderRadius: widget.borderRadius,
        boxShadow: active
            ? <BoxShadow>[
                BoxShadow(
                  color: glowColor,
                  blurRadius: 16,
                  spreadRadius: 1,
                ),
              ]
            : const <BoxShadow>[],
      ),
      foregroundDecoration: BoxDecoration(
        borderRadius: widget.borderRadius,
        border: Border.all(
          width: widget.borderWidth,
          color: active ? borderColor : const Color(0x00000000),
        ),
      ),
      child: child,
    );

    if (widget.scaleOnFocus) {
      surface = AnimatedScale(
        scale: active ? widget.focusScale : 1.0,
        duration: duration,
        curve: curve,
        child: surface,
      );
    }

    return FocusableActionDetector(
      enabled: widget.enabled,
      focusNode: widget.focusNode,
      autofocus: widget.autofocus,
      onFocusChange: _handleFocusChange,
      shortcuts: widget.onActivate == null ? null : _activationShortcuts,
      actions: widget.onActivate == null
          ? null
          : <Type, Action<Intent>>{
              ActivateIntent: CallbackAction<ActivateIntent>(
                onInvoke: (_) {
                  widget.onActivate?.call();
                  return null;
                },
              ),
            },
      child: surface,
    );
  }
}

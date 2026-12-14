import 'package:flutter/widgets.dart';

import '../../ui/widgets/miuix_controls.dart' as ui;

/// Shared application action backed by MiuixButton.
class AppTextButton extends StatelessWidget {
  const AppTextButton({
    super.key,
    required this.onPressed,
    required this.child,
    this.foregroundColor,
    this.padding,
    this.minimumSize,
    this.textStyle,
  });
  final VoidCallback? onPressed;
  final Widget child;
  final Color? foregroundColor;
  final EdgeInsetsGeometry? padding;
  final Size? minimumSize;
  final TextStyle? textStyle;
  @override
  Widget build(BuildContext context) => ui.TextButton(
    onPressed: onPressed,
    style: ui.TextButton.styleFrom(
      foregroundColor: foregroundColor,
      padding: padding,
      minimumSize: minimumSize,
      textStyle: textStyle,
    ),
    child: child,
  );
}

import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter/widgets.dart';
import '../../core/device.dart';
import '../app_palette.dart';

/// One palette for framework controls, existing app surfaces and window chrome.
miuix.MiuixThemeData miuixThemeData(Brightness brightness) {
  final theme = miuix.MiuixThemeData.of(brightness);
  final colors = theme.colors;
  final dark = brightness == Brightness.dark;
  final background = Color(dark ? 0xFF101114 : 0xFFF5F6F8);
  final surface = Color(dark ? 0xFF1C1D21 : 0xFFFFFFFF);
  final desktop = Device.isDesktop && !Device.isTv;
  final textStyles = desktop
      ? theme.textStyles.copy(
          main: theme.textStyles.main.copyWith(fontSize: 14.0),
          paragraph: theme.textStyles.paragraph.copyWith(fontSize: 14.0),
          body1: theme.textStyles.body1.copyWith(fontSize: 14.0),
          body2: theme.textStyles.body2.copyWith(fontSize: 12.5),
          button: theme.textStyles.button.copyWith(fontSize: 13.5),
          footnote1: theme.textStyles.footnote1.copyWith(fontSize: 12.0),
          footnote2: theme.textStyles.footnote2.copyWith(fontSize: 11.0),
          headline1: theme.textStyles.headline1.copyWith(fontSize: 14.5),
          headline2: theme.textStyles.headline2.copyWith(fontSize: 14.0),
          subtitle: theme.textStyles.subtitle.copyWith(fontSize: 13.0),
        )
      : theme.textStyles;
  return theme.copyWith(
    textStyles: textStyles,
    colors: colors.copy(
      // Keep small button labels legible in both modes (white/blue >= 4.5:1).
      primary: const Color(0xFF2168D8),
      primaryContainer: dark
          ? const Color(0xFF252B38)
          : const Color(0xFFEBF2FF),
      onPrimaryContainer: dark
          ? const Color(0xFFD8E6FF)
          : const Color(0xFF16439C),
      background: background,
      surface: surface,
      surfaceContainer: surface,
      onSurfaceSecondary: Color.alphaBlend(
        colors.onSurfaceVariantSummary,
        surface,
      ),
      onBackground: Color.alphaBlend(colors.onBackground, background),
    ),
  );
}

AppPalette miuixPalette(Brightness brightness) {
  final colors = miuixThemeData(brightness).colors;
  return AppPalette(
    brightness: brightness,
    barrier: colors.windowDimming,
    background: colors.background,
    foreground: colors.onBackground,
    primary: colors.primary,
    primaryForeground: colors.onPrimary,
    secondary: colors.secondary,
    secondaryForeground: colors.onSecondary,
    muted: colors.surfaceContainerHigh,
    mutedForeground: colors.onSurfaceSecondary,
    error: colors.error,
    card: colors.surfaceContainer,
    border: colors.dividerLine,
  );
}

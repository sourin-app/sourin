import 'package:material_ui/material_ui.dart';

import '../../core/source_origin_display.dart';
import '../../design/icons/app_icons.dart';
import '../tokens.dart';
import 'miuix_controls.dart' as ui;

@immutable
class SourceOriginColorScheme {
  const SourceOriginColorScheme({
    required this.foreground,
    required this.background,
    required this.border,
  });

  final Color foreground;
  final Color background;
  final Color border;
}

const List<SourceOriginColorScheme> _lightPalette = <SourceOriginColorScheme>[
  // 青绿
  SourceOriginColorScheme(
    foreground: Color(0xFF0F6D6B),
    background: Color(0xFFE5F5F4),
    border: Color(0xFFB3DFDC),
  ),
  // 琥珀
  SourceOriginColorScheme(
    foreground: Color(0xFF925305),
    background: Color(0xFFFEF3DC),
    border: Color(0xFFF0CF95),
  ),
  // 钴蓝
  SourceOriginColorScheme(
    foreground: Color(0xFF1B5599),
    background: Color(0xFFE7F0FC),
    border: Color(0xFFB8D2F5),
  ),
  // 翠绿
  SourceOriginColorScheme(
    foreground: Color(0xFF186A3B),
    background: Color(0xFFE6F6EC),
    border: Color(0xFFB4E1C6),
  ),
  // 珊瑚橙
  SourceOriginColorScheme(
    foreground: Color(0xFFA63D22),
    background: Color(0xFFFDECE6),
    border: Color(0xFFF2C0B0),
  ),
  // 靛青
  SourceOriginColorScheme(
    foreground: Color(0xFF2B4B8C),
    background: Color(0xFFE9EEFA),
    border: Color(0xFFBDCBEA),
  ),
  // 橄榄绿
  SourceOriginColorScheme(
    foreground: Color(0xFF546414),
    background: Color(0xFFF1F5DF),
    border: Color(0xFFCED99F),
  ),
  // 深红
  SourceOriginColorScheme(
    foreground: Color(0xFF992638),
    background: Color(0xFFFBE8EB),
    border: Color(0xFFEAB5BE),
  ),
];

const List<SourceOriginColorScheme> _darkPalette = <SourceOriginColorScheme>[
  // 青绿
  SourceOriginColorScheme(
    foreground: Color(0xFF67DFD8),
    background: Color(0xFF143133),
    border: Color(0xFF235558),
  ),
  // 琥珀
  SourceOriginColorScheme(
    foreground: Color(0xFFF7C46C),
    background: Color(0xFF332512),
    border: Color(0xFF5A401B),
  ),
  // 钴蓝
  SourceOriginColorScheme(
    foreground: Color(0xFF82BCFF),
    background: Color(0xFF16283E),
    border: Color(0xFF27466B),
  ),
  // 翠绿
  SourceOriginColorScheme(
    foreground: Color(0xFF6BE09B),
    background: Color(0xFF143020),
    border: Color(0xFF235438),
  ),
  // 珊瑚橙
  SourceOriginColorScheme(
    foreground: Color(0xFFFF9F82),
    background: Color(0xFF381E17),
    border: Color(0xFF613428),
  ),
  // 靛青
  SourceOriginColorScheme(
    foreground: Color(0xFF96B5FF),
    background: Color(0xFF1A253D),
    border: Color(0xFF2E416B),
  ),
  // 橄榄绿
  SourceOriginColorScheme(
    foreground: Color(0xFFC5DA6E),
    background: Color(0xFF262D13),
    border: Color(0xFF445121),
  ),
  // 深红
  SourceOriginColorScheme(
    foreground: Color(0xFFF68D9E),
    background: Color(0xFF36181F),
    border: Color(0xFF5E2A36),
  ),
];

SourceOriginColorScheme sourceOriginColorsFor(
  int paletteIndex,
  Brightness brightness,
) {
  final palette = brightness == Brightness.dark ? _darkPalette : _lightPalette;
  final normalized =
      ((paletteIndex % palette.length) + palette.length) % palette.length;
  return palette[normalized];
}

class SourceOriginBadge extends StatelessWidget {
  const SourceOriginBadge({
    super.key,
    required SourceOriginBadgeInfo this.info,
    this.compact = false,
    this.maxWidth,
    this.showTooltip = true,
    this.extraCount = 0,
  }) : providerId = null;

  const SourceOriginBadge.forProvider(
    this.providerId, {
    super.key,
    this.compact = false,
    this.maxWidth,
    this.showTooltip = true,
  }) : info = null,
       extraCount = 0;

  final SourceOriginBadgeInfo? info;
  final String? providerId;
  final bool compact;
  final double? maxWidth;
  final bool showTooltip;
  final int extraCount;

  @override
  Widget build(BuildContext context) {
    final fixed = info;
    if (fixed != null) {
      return _buildBadge(
        context,
        fixed,
        extra: extraCount,
        tooltipMessage: '来自聚合订阅：${fixed.label}',
      );
    }
    final pid = providerId?.trim() ?? '';
    if (pid.isEmpty) return const SizedBox.shrink();
    return ValueListenableBuilder<int>(
      valueListenable: SourceOriginRegistry.revision,
      builder: (context, _, _) {
        final origins = SourceOriginRegistry.originsOf(pid);
        if (origins.isEmpty) return const SizedBox.shrink();
        final primary = origins.first;
        final names = origins.map((o) => o.label).join('、');
        return _buildBadge(
          context,
          primary,
          extra: origins.length - 1,
          tooltipMessage: '来自聚合订阅：$names',
        );
      },
    );
  }

  Widget _buildBadge(
    BuildContext context,
    SourceOriginBadgeInfo badgeInfo, {
    required int extra,
    required String tooltipMessage,
  }) {
    final brightness = Theme.of(context).colorScheme.brightness;
    final scheme = sourceOriginColorsFor(badgeInfo.paletteIndex, brightness);
    final resolvedMaxWidth = maxWidth ?? (compact ? 88.0 : 140.0);
    final fontSize = compact ? 11.0 : FontSizes.cap;
    final iconSize = compact ? 11.0 : 12.0;
    final radius = compact ? 5.0 : 6.0;
    final textStyle = TextStyle(
      color: scheme.foreground,
      fontSize: fontSize,
      fontWeight: FontWeights.semibold,
      height: 1.2,
      letterSpacing: 0,
    );

    final chip = ConstrainedBox(
      constraints: BoxConstraints(maxWidth: resolvedMaxWidth),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.background,
          borderRadius: BorderRadius.circular(radius),
          border: Border.all(color: scheme.border, width: 0.75),
        ),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 5 : 6,
            vertical: compact ? 1 : 2,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                AppIcons.hub_outlined,
                size: iconSize,
                color: scheme.foreground,
              ),
              SizedBox(width: compact ? 3 : Sp.x1),
              Flexible(
                child: Text(
                  badgeInfo.label,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: textStyle,
                ),
              ),
              if (extra > 0) ...[
                const SizedBox(width: 2),
                Text(
                  '+$extra',
                  maxLines: 1,
                  softWrap: false,
                  style: textStyle,
                ),
              ],
            ],
          ),
        ),
      ),
    );

    final semantic = Semantics(
      label: tooltipMessage,
      excludeSemantics: true,
      child: chip,
    );
    if (!showTooltip) return semantic;
    return ui.Tooltip(message: tooltipMessage, child: semantic);
  }
}

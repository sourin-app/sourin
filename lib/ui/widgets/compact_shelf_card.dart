import 'dart:ui' as ui_fx;

import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart';

import '../tokens.dart';
import 'cover_image.dart';
import 'poster_card.dart';

/// A compact library poster with a single-line title below the cover and a
/// soft cover-derived blurred atmospheric backdrop.
class CompactShelfCard extends StatelessWidget {
  const CompactShelfCard({
    super.key,
    required this.title,
    this.cover,
    this.fallbackCovers = const <String>[],
    this.subtitle,
    this.reserveSubtitleSpace = true,
    this.releaseStatus,
    this.badge,
    this.percent,
    this.unread = 0,
    this.cardWidth,
    required this.onTap,
  });

  final String title;
  final String? cover;
  final List<String> fallbackCovers;
  final String? subtitle;
  final bool reserveSubtitleSpace;
  final String? releaseStatus;
  final String? badge;
  final int? percent;
  final int unread;
  final double? cardWidth;
  final VoidCallback onTap;

  static const double width = 132;
  static const double _lineHeight = 1.35;
  static const double _backdropDecodeLogicalWidth = 48;
  static const double _progressHorizontalInset = Sp.x3;
  static const double _progressBottomInset = 7;
  static const double _progressHeight = 3;
  static const double _releaseStatusBottomWithProgress =
      _progressBottomInset + _progressHeight + 6;

  static double _posterWidthFor(double cardWidth) =>
      (cardWidth - Sp.x2 * 2).clamp(1.0, double.infinity);

  double get _effectivePosterWidth => _posterWidthFor(cardWidth ?? width);

  static double _titleHeightOf(BuildContext context) =>
      (MediaQuery.textScalerOf(context).scale(FontSizes.sm) * _lineHeight)
          .ceilToDouble();

  static double _subtitleHeightOf(BuildContext context) =>
      (MediaQuery.textScalerOf(context).scale(FontSizes.cap) * _lineHeight)
          .ceilToDouble();

  /// Context-free height estimate matching [heightOf] under default text scale.
  static double defaultHeightForWidth(
    double cardWidth, {
    bool reserveSubtitleSpace = true,
  }) =>
      Sp.x2 * 2 +
      _posterWidthFor(cardWidth) / AppMetrics.posterAspect +
      Sp.x2 +
      (FontSizes.sm * AppMetrics.cardTextScale * _lineHeight).ceilToDouble() +
      (reserveSubtitleSpace
          ? Sp.x1 +
                (FontSizes.cap * AppMetrics.cardTextScale * _lineHeight)
                    .ceilToDouble()
          : 0);

  /// A rail may omit the second caption row only when every subtitle is empty.
  /// Pass the same reservation to its cards; a real subtitle still renders even
  /// if a caller passes false, so its parent must reserve that row's height.
  static double heightOf(
    BuildContext context, {
    bool reserveSubtitleSpace = true,
    double? cardWidth,
  }) =>
      Sp.x2 * 2 +
      _posterWidthFor(cardWidth ?? width) / AppMetrics.posterAspect +
      Sp.x2 +
      _titleHeightOf(context) +
      (reserveSubtitleSpace ? Sp.x1 + _subtitleHeightOf(context) : 0);

  String? get _backdropCoverUrl {
    final primary = cover?.trim() ?? '';
    if (primary.isNotEmpty) return primary;
    for (final candidate in fallbackCovers) {
      final trimmed = candidate.trim();
      if (trimmed.isNotEmpty) return trimmed;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark = colors.brightness == Brightness.dark;
    final hasSubtitle = subtitle?.isNotEmpty ?? false;
    final backdropUrl = _backdropCoverUrl;
    final hasBackdrop = backdropUrl != null;

    final titleColor = hasBackdrop
        ? (isDark ? Colors.white : const Color(0xFF10121A))
        : colors.onSurface;
    final subtitleColor = hasBackdrop
        ? (isDark
              ? Colors.white.withValues(alpha: 0.80)
              : const Color(0xFF10121A).withValues(alpha: 0.74))
        : colors.onSurfaceVariant;

    final hasProgress = percent != null && percent! > 0;

    return MergeSemantics(
      child: Shortcuts(
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.select): ActivateIntent(),
        },
        child: miuix.MiuixCard(
        colors: miuix.MiuixCardColors(
          color: colors.surfaceContainer,
          contentColor: colors.onSurface,
        ),
        cornerRadius: Radii.sm,
        onPressed: onTap,
        child: ClipRRect(
          borderRadius: Radii.rSm,
          child: Stack(
            fit: StackFit.passthrough,
            children: [
              // 氛围背景层：低分辨率封面高斯模糊 + 亮/暗色自适应毛玻璃渐变遮罩
              Positioned.fill(
                child: IgnorePointer(
                  child: ExcludeSemantics(
                    child: hasBackdrop
                        ? Stack(
                            key: const ValueKey('compact-shelf-card-backdrop'),
                            fit: StackFit.expand,
                            children: [
                              Transform.scale(
                                scale: 1.24,
                                child: ImageFiltered(
                                  imageFilter: ui_fx.ImageFilter.blur(
                                    sigmaX: 16,
                                    sigmaY: 16,
                                    tileMode: ui_fx.TileMode.clamp,
                                  ),
                                  child: coverImage(
                                    context,
                                    url: backdropUrl,
                                    layoutWidth: _backdropDecodeLogicalWidth,
                                    fit: BoxFit.cover,
                                    errorBuilder: (_, __, ___) =>
                                        const SizedBox.shrink(),
                                  ),
                                ),
                              ),
                              DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    stops: const [0.0, 0.55, 0.76, 1.0],
                                    colors: isDark
                                        ? [
                                            Colors.black.withValues(alpha: 0.22),
                                            Colors.black.withValues(alpha: 0.44),
                                            Colors.black.withValues(alpha: 0.66),
                                            Colors.black.withValues(alpha: 0.76),
                                          ]
                                        : [
                                            Colors.white.withValues(alpha: 0.24),
                                            Colors.white.withValues(alpha: 0.44),
                                            Colors.white.withValues(alpha: 0.64),
                                            Colors.white.withValues(alpha: 0.72),
                                          ],
                                  ),
                                ),
                              ),
                            ],
                          )
                        : DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                                colors: [
                                  colors.primary.withValues(
                                    alpha: isDark ? 0.08 : 0.05,
                                  ),
                                  Colors.transparent,
                                ],
                              ),
                            ),
                          ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(Sp.x2),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: Radii.rMd,
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(
                              alpha: isDark ? 0.34 : 0.16,
                            ),
                            blurRadius: 8,
                            offset: const Offset(0, 3),
                          ),
                        ],
                      ),
                      child: ClipRRect(
                        borderRadius: Radii.rMd,
                        child: Stack(
                          children: [
                            Semantics(
                              label: [
                                if (badge?.isNotEmpty ?? false) badge!,
                                if (unread > 0) '$unread 集待看',
                                if (releaseStatus?.isNotEmpty ?? false)
                                  releaseStatus!,
                              ].join('，'),
                              child: ExcludeSemantics(
                                child: ExcludeFocus(
                                  child: IgnorePointer(
                                    child: PosterCard(
                                      title: title,
                                      cover: cover,
                                      fallbackCovers: fallbackCovers,
                                      width: _effectivePosterWidth,
                                      unread: unread,
                                      badge: badge,
                                      releaseStatus: releaseStatus,
                                      releaseStatusBottomInset: hasProgress
                                          ? _releaseStatusBottomWithProgress
                                          : Sp.x2,
                                      showBottomScrim: hasProgress,
                                      showCaption: false,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            if (hasProgress)
                              Positioned(
                                left: _progressHorizontalInset,
                                right: _progressHorizontalInset,
                                bottom: _progressBottomInset,
                                child: IgnorePointer(
                                  child: Semantics(
                                    label: '观看进度',
                                    value: '${percent!.clamp(0, 100)}%',
                                    child: DecoratedBox(
                                      key: const ValueKey(
                                        'compact-shelf-floating-progress',
                                      ),
                                      decoration: BoxDecoration(
                                        borderRadius: Radii.rFull,
                                        boxShadow: [
                                          BoxShadow(
                                            color: Colors.black.withValues(
                                              alpha: 0.28,
                                            ),
                                            blurRadius: 3,
                                            offset: const Offset(0, 1),
                                          ),
                                        ],
                                      ),
                                      child: miuix.MiuixLinearProgressIndicator(
                                        progress: (percent! / 100).clamp(
                                          0.0,
                                          1.0,
                                        ),
                                        height: _progressHeight,
                                        colors:
                                            miuix.MiuixProgressIndicatorColors(
                                              foregroundColor: Colors.white
                                                  .withValues(alpha: 0.96),
                                              disabledForegroundColor:
                                                  Colors.white.withValues(
                                                    alpha: 0.45,
                                                  ),
                                              backgroundColor: Colors.white
                                                  .withValues(alpha: 0.34),
                                            ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: Sp.x2),
                    SizedBox(
                      height: _titleHeightOf(context),
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: FontSizes.sm,
                          height: _lineHeight,
                          fontWeight: FontWeight.w600,
                          color: titleColor,
                        ),
                      ),
                    ),
                    if (reserveSubtitleSpace || hasSubtitle) ...[
                      const SizedBox(height: Sp.x1),
                      SizedBox(
                        height: _subtitleHeightOf(context),
                        child: hasSubtitle
                            ? Text(
                                subtitle!,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: FontSizes.cap,
                                  height: _lineHeight,
                                  color: subtitleColor,
                                ),
                              )
                            : null,
                      ),
                    ],
                  ],
                ),
              ),
              // 精致内描边，增强磨砂氛围卡片边缘层次
              Positioned.fill(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: Radii.rSm,
                      border: Border.all(
                        color: isDark
                            ? Colors.white.withValues(alpha: 0.14)
                            : (hasBackdrop
                                  ? Colors.white.withValues(alpha: 0.58)
                                  : colors.outlineVariant.withValues(
                                      alpha: 0.38,
                                    )),
                        width: 1,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      ),
    );
  }
}

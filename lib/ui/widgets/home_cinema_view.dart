import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui_fx;

import 'package:material_ui/material_ui.dart';

import '../../core/media_badge_formatter.dart';
import '../../core/models.dart';
import '../../core/provider_display.dart';
import '../../core/source_origin_display.dart';
import '../../design/icons/app_icons.dart';
import '../tokens.dart';
import 'app_inline_spinner.dart';
import 'app_loading.dart';
import 'cover_image.dart';
import 'miuix_controls.dart' as ui;
import 'poster_card.dart';
import 'sourin_scroll_behavior.dart';
import 'source_origin_badge.dart';
import 'source_pan_badge.dart';

const String _kAllCategoryId = '__all__';
const int _kMaxHeroCandidates = 8;
final RegExp _kDigitsOnly = RegExp(r'^\d+$');

final RegExp _kRatingPattern = RegExp(
  r'^(?:评分\s*[:：]\s*)?(10(?:\.0)?|[0-9](?:\.[0-9])?)\s*分?$',
);

typedef _VisibleSectionEntry = ({String provider, Section section});

/// Cinema-first home layout with a full-bleed interactive hero backdrop,
/// source & category filters, hover-linked poster rails, and responsive
/// single-category grids.
class HomeCinemaView extends StatefulWidget {
  const HomeCinemaView({
    super.key,
    required this.enabledSources,
    required this.currentSource,
    required this.groups,
    required this.itemsOf,
    required this.isSectionLoading,
    this.onSelectSource,
    required this.onRefresh,
    required this.onPickSourceAndPlay,
    this.fetchHeroBackdrop,
    this.heroActionLabel = '立即播放',
    this.myShelf,
    this.discoveryNotice,
    this.onBrowse,
    this.modeSwitchButton,
    this.refreshing = false,
    this.loading = false,
    this.errorBanner,
    this.emptyState,
    this.isTv = false,
    this.scrollController,
    this.favoriteIds = const <String>{},
    this.onToggleFavorite,
  });

  final List<ProviderManifest> enabledSources;
  final String currentSource;
  final List<ProviderGroup> groups;
  final List<MediaItem> Function(String provider, String sectionId) itemsOf;
  final bool Function(String provider, String sectionId) isSectionLoading;
  final ValueChanged<String>? onSelectSource;
  final Future<void> Function() onRefresh;
  final void Function(MediaItem item) onPickSourceAndPlay;
  final Future<String?> Function(String subjectId)? fetchHeroBackdrop;
  final String heroActionLabel;
  final Widget? myShelf;
  final Widget? discoveryNotice;
  final void Function(String provider, String sectionTitle, SectionSource src)?
      onBrowse;
  final Widget? modeSwitchButton;
  final bool refreshing;
  final bool loading;
  final Widget? errorBanner;
  final Widget? emptyState;
  final bool isTv;
  final ScrollController? scrollController;
  final Set<String> favoriteIds;
  final void Function(MediaItem item)? onToggleFavorite;

  @override
  State<HomeCinemaView> createState() => _HomeCinemaViewState();
}

class _HomeCinemaViewState extends State<HomeCinemaView> {
  String _selectedCategoryId = _kAllCategoryId;
  String? _activeHeroId;
  final Map<String, String?> _backdropByItemId = <String, String?>{};
  final Set<String> _backdropInFlight = <String>{};

  @override
  void didUpdateWidget(covariant HomeCinemaView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.currentSource != widget.currentSource) {
      _selectedCategoryId = _kAllCategoryId;
      _activeHeroId = null;
    }
  }

  List<_VisibleSectionEntry> _visibleSections() {
    final entries = <_VisibleSectionEntry>[];
    for (final group in widget.groups) {
      if (group.provider != widget.currentSource) continue;
      for (final section in group.sections) {
        if (section.source.type == 'custom') continue;
        entries.add((provider: group.provider, section: section));
      }
    }
    return entries;
  }

  ({List<MediaItem> candidates, Map<String, MediaItem> byId}) _collectHeroPool(
    List<_VisibleSectionEntry> sections,
  ) {
    final candidates = <MediaItem>[];
    final byId = <String, MediaItem>{};
    for (final entry in sections) {
      final items = widget.itemsOf(entry.provider, entry.section.id);
      for (final item in items) {
        if (byId.containsKey(item.id)) continue;
        byId[item.id] = item;
        if (candidates.length < _kMaxHeroCandidates) {
          candidates.add(item);
        }
      }
    }
    return (candidates: candidates, byId: byId);
  }

  void _selectHero(MediaItem item) {
    if (_activeHeroId == item.id) return;
    setState(() => _activeHeroId = item.id);
  }

  String? _extractDoubanSubjectId(MediaItem item) {
    final raw = item.id.trim();
    if (raw.isEmpty) return null;
    final idx = raw.indexOf(':');
    final provider = idx >= 0
        ? raw.substring(0, idx).trim().toLowerCase()
        : (item.provider?.trim().toLowerCase() ?? widget.currentSource.toLowerCase());
    final idPart = idx >= 0 ? raw.substring(idx + 1).trim() : raw;
    if (provider != 'csp-douban' && provider != 'douban') return null;
    if (!_kDigitsOnly.hasMatch(idPart)) return null;
    return idPart;
  }

  void _ensureHeroBackdrop(MediaItem hero) {
    final fetcher = widget.fetchHeroBackdrop;
    if (fetcher == null) return;
    if (_backdropByItemId.containsKey(hero.id) ||
        _backdropInFlight.contains(hero.id)) {
      return;
    }
    final subjectId = _extractDoubanSubjectId(hero);
    if (subjectId == null) return;
    _backdropInFlight.add(hero.id);
    unawaited(() async {
      String? url;
      try {
        url = await fetcher(subjectId);
      } catch (_) {
        url = null;
      } finally {
        _backdropInFlight.remove(hero.id);
      }
      if (!mounted) return;
      setState(() => _backdropByItemId[hero.id] = url?.trim());
    }());
  }

  void _stepHero(List<MediaItem> candidates, MediaItem active, int delta) {
    if (candidates.length <= 1) return;
    final currentIndex = candidates.indexWhere((e) => e.id == active.id);
    final nextIndex = currentIndex < 0
        ? (delta > 0 ? 0 : candidates.length - 1)
        : (currentIndex + delta + candidates.length) % candidates.length;
    _selectHero(candidates[nextIndex]);
  }

  ({String label, bool isCatalogRank}) _resolveSourceBadge() {
    ProviderManifest? manifest;
    for (final source in widget.enabledSources) {
      if (source.id == widget.currentSource) {
        manifest = source;
        break;
      }
    }
    ProviderGroup? group;
    for (final g in widget.groups) {
      if (g.provider == widget.currentSource) {
        group = g;
        break;
      }
    }

    final isDouban = widget.currentSource == 'douban' ||
        (manifest?.name.contains('豆瓣') ?? false) ||
        (group?.providerName.contains('豆瓣') ?? false);
    final isCatalog = manifest?.capabilities.catalogOnly == true || isDouban;

    if (isDouban) {
      return (label: '豆瓣榜单', isCatalogRank: true);
    }
    if (manifest != null && manifest.name.trim().isNotEmpty) {
      return (
        label: formatProviderDisplayName(manifest.name, providerId: manifest.id),
        isCatalogRank: isCatalog,
      );
    }
    if (group != null && group.providerName.trim().isNotEmpty) {
      return (
        label: formatProviderDisplayName(
          group.providerName,
          providerId: group.provider,
        ),
        isCatalogRank: isCatalog,
      );
    }
    return (label: widget.currentSource, isCatalogRank: isCatalog);
  }

  @override
  Widget build(BuildContext context) {
    final sections = _visibleSections();
    final heroPool = _collectHeroPool(sections);
    final candidates = heroPool.candidates;
    final activeHero = (_activeHeroId != null
            ? heroPool.byId[_activeHeroId!]
            : null) ??
        candidates.firstOrNull;

    if (activeHero != null) {
      _ensureHeroBackdrop(activeHero);
    }

    final effectiveCategoryId = sections.any(
      (e) => e.section.id == _selectedCategoryId,
    )
        ? _selectedCategoryId
        : _kAllCategoryId;

    final selectedSection = effectiveCategoryId == _kAllCategoryId
        ? null
        : sections
            .where((e) => e.section.id == effectiveCategoryId)
            .firstOrNull;

    final bandInset = Layout.horizontalInsetOf(context);
    final railPad = Layout.railPaddingOf(context);
    final sectionHorizontal = bandInset.left + railPad;
    final sourceBadge = _resolveSourceBadge();

    final slivers = <Widget>[
      if (activeHero != null)
        SliverToBoxAdapter(
          child: _CinemaHeroStage(
            key: const ValueKey('home-cinema-hero'),
            hero: activeHero,
            backdropUrl: _backdropByItemId[activeHero.id],
            candidates: candidates,
            sourceLabel: sourceBadge.label,
            isCatalogRank: sourceBadge.isCatalogRank,
            actionLabel: widget.heroActionLabel,
            isFavorited: widget.favoriteIds.contains(activeHero.id),
            onPlay: () => widget.onPickSourceAndPlay(activeHero),
            onToggleFavorite: widget.onToggleFavorite == null
                ? null
                : () => widget.onToggleFavorite!(activeHero),
            onPrev: () => _stepHero(candidates, activeHero, -1),
            onNext: () => _stepHero(candidates, activeHero, 1),
          ),
        ),
      SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            bandInset.left,
            activeHero == null ? Sp.x4 : Sp.x3,
            bandInset.right,
            Sp.x2,
          ),
          child: Row(
            children: [
              if (sections.isNotEmpty)
                Expanded(
                  child: _CinemaCategoryBar(
                    key: const ValueKey('home-cinema-cat-bar'),
                    horizontalPadding: 0,
                    sections: sections,
                    selectedId: effectiveCategoryId,
                    onSelect: (id) {
                      if (_selectedCategoryId == id) return;
                      setState(() => _selectedCategoryId = id);
                    },
                  ),
                )
              else
                const Spacer(),
              const SizedBox(width: Sp.x2),
              _CinemaRefreshButton(
                key: const ValueKey('home-cinema-refresh'),
                refreshing: widget.refreshing,
                onTap: widget.refreshing
                    ? null
                    : () => unawaited(widget.onRefresh()),
              ),
              if (widget.modeSwitchButton != null) ...[
                const SizedBox(width: Sp.x2),
                widget.modeSwitchButton!,
              ],
            ],
          ),
        ),
      ),
      if (widget.discoveryNotice != null)
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              bandInset.left,
              0,
              bandInset.right,
              Sp.x3,
            ),
            child: widget.discoveryNotice!,
          ),
        ),
      if (widget.myShelf != null)
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              bandInset.left,
              0,
              bandInset.right,
              Sp.x5,
            ),
            child: widget.myShelf!,
          ),
        ),
      if (widget.errorBanner != null)
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              bandInset.left,
              0,
              bandInset.right,
              Sp.x4,
            ),
            child: widget.errorBanner!,
          ),
        ),
      if (widget.emptyState != null)
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              bandInset.left,
              Sp.x4,
              bandInset.right,
              Sp.x4,
            ),
            child: widget.emptyState!,
          ),
        ),
      if (widget.loading)
        const SliverToBoxAdapter(
          child: SizedBox(
            height: 220,
            child: Center(child: AppLoading()),
          ),
        )
      else if (selectedSection != null)
        ..._buildSingleCategorySlivers(
          context,
          entry: selectedSection,
          activeHeroId: activeHero?.id,
          horizontalPadding: sectionHorizontal,
        )
      else if (sections.isNotEmpty)
        SliverList(
          delegate: SliverChildBuilderDelegate(
            (context, index) {
              final entry = sections[index];
              final items = widget.itemsOf(entry.provider, entry.section.id);
              final loadingSection =
                  widget.isSectionLoading(entry.provider, entry.section.id);
              return Padding(
                padding: const EdgeInsets.only(bottom: Sp.x6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _CinemaSectionHeader(
                      provider: entry.provider,
                      section: entry.section,
                      itemCount: items.length,
                      horizontalPadding: sectionHorizontal,
                      onBrowse: widget.onBrowse == null
                          ? null
                          : () => widget.onBrowse!(
                                entry.provider,
                                entry.section.title,
                                entry.section.source,
                              ),
                    ),
                    const SizedBox(height: Sp.x3),
                    _CinemaPosterRail(
                      sectionId: entry.section.id,
                      sectionTitle: entry.section.title,
                      items: items,
                      loading: loadingSection,
                      activeHeroId: activeHero?.id,
                      horizontalPadding: sectionHorizontal,
                      onHoverItem: _selectHero,
                      onTapItem: widget.onPickSourceAndPlay,
                    ),
                  ],
                ),
              );
            },
            childCount: sections.length,
          ),
        ),
      SliverToBoxAdapter(
        child: SizedBox(height: Sp.bottomBarInset),
      ),
    ];

    return ui.RefreshIndicator(
      onRefresh: widget.onRefresh,
      child: CustomScrollView(
        controller: widget.scrollController,
        slivers: slivers,
      ),
    );
  }

  List<Widget> _buildSingleCategorySlivers(
    BuildContext context, {
    required _VisibleSectionEntry entry,
    required String? activeHeroId,
    required double horizontalPadding,
  }) {
    final items = widget.itemsOf(entry.provider, entry.section.id);
    final loadingSection =
        widget.isSectionLoading(entry.provider, entry.section.id);
    final colors = Theme.of(context).colorScheme;
    final isNarrow =
        MediaQuery.sizeOf(context).width <= Layout.narrowBreakpoint;

    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.only(bottom: Sp.x3),
          child: _CinemaSectionHeader(
            provider: entry.provider,
            section: entry.section,
            itemCount: items.length,
            horizontalPadding: horizontalPadding,
            onBrowse: widget.onBrowse == null
                ? null
                : () => widget.onBrowse!(
                      entry.provider,
                      entry.section.title,
                      entry.section.source,
                    ),
          ),
        ),
      ),
      if (loadingSection && items.isEmpty)
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: horizontalPadding,
              vertical: Sp.x4,
            ),
            child: Row(
              children: [
                const AppInlineSpinner(size: Sp.x4),
                const SizedBox(width: Sp.x2),
                Text(
                  '正在加载',
                  style: TextStyle(color: colors.onSurfaceVariant),
                ),
              ],
            ),
          ),
        )
      else if (items.isEmpty)
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: horizontalPadding,
              vertical: Sp.x4,
            ),
            child: Text(
              '暂无内容',
              style: TextStyle(
                fontSize: FontSizes.sm,
                color: colors.onSurfaceVariant.withValues(alpha: 0.72),
              ),
            ),
          ),
        )
      else
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            horizontalPadding,
            0,
            horizontalPadding,
            Sp.x6,
          ),
          sliver: SliverLayoutBuilder(
            builder: (context, constraints) {
              final available = constraints.crossAxisExtent;
              final gap = widget.isTv
                  ? Layout.gapTv
                  : (isNarrow ? Sp.x3 : Sp.x4);
              final minCell = widget.isTv
                  ? Layout.minCellTv
                  : (isNarrow ? Layout.minCellNarrow : AppMetrics.posterWidth);
              final rawCols = ((available + gap) / (minCell + gap)).floor();
              final columns = rawCols.clamp(
                Layout.minColumns,
                Layout.maxColumns,
              );
              final cellWidth =
                  (available - gap * (columns - 1)) / columns;
              final cardWidth = math.max(60.0, cellWidth - _kCardFrameInset * 2);
              final cellHeight = PosterCard.heightOf(
                    context,
                    width: cardWidth,
                    hasSubtitle: true,
                  ) +
                  _kCardFrameInset * 2 +
                  2;

              return SliverGrid(
                delegate: SliverChildBuilderDelegate(
                  (context, index) {
                    final item = items[index];
                    return _CinemaPosterTile(
                      key: ValueKey(
                        'home-cinema-poster-${entry.section.id}-${item.id}',
                      ),
                      item: item,
                      sectionTitle: entry.section.title,
                      width: cardWidth,
                      featured: item.id == activeHeroId,
                      onHover: () => _selectHero(item),
                      onTap: () => widget.onPickSourceAndPlay(item),
                    );
                  },
                  childCount: items.length,
                ),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  mainAxisSpacing: gap,
                  crossAxisSpacing: gap,
                  mainAxisExtent: cellHeight,
                ),
              );
            },
          ),
        ),
    ];
  }
}

/// Horizontal and vertical allowance per side for the 2px highlight frame + 2px gap.
const double _kCardFrameInset = 4;

class _CinemaHeroStage extends StatelessWidget {
  const _CinemaHeroStage({
    super.key,
    required this.hero,
    this.backdropUrl,
    required this.candidates,
    required this.sourceLabel,
    required this.isCatalogRank,
    this.actionLabel = '立即播放',
    required this.isFavorited,
    required this.onPlay,
    required this.onPrev,
    required this.onNext,
    this.onToggleFavorite,
  });

  final MediaItem hero;
  final String? backdropUrl;
  final List<MediaItem> candidates;
  final String sourceLabel;
  final bool isCatalogRank;
  final String actionLabel;
  final bool isFavorited;
  final VoidCallback onPlay;
  final VoidCallback? onToggleFavorite;
  final VoidCallback onPrev;
  final VoidCallback onNext;

  List<String> _extraBadges() {
    final seen = <String>{
      if (hero.year != null && hero.year!.trim().isNotEmpty) hero.year!.trim(),
      if (hero.note != null && hero.note!.trim().isNotEmpty) hero.note!.trim(),
    };
    final out = <String>[];
    for (final raw in hero.badges) {
      final text = raw.trim();
      if (text.isEmpty || seen.contains(text)) continue;
      seen.add(text);
      out.add(text);
      if (out.length >= 2) break;
    }
    return out;
  }

  String? _auxSubtitle() {
    final parts = <String>[];
    final cat = hero.category?.trim() ?? '';
    final note = hero.note?.trim() ?? '';
    if (cat.isNotEmpty) parts.add(cat);
    if (note.isNotEmpty && note != cat) parts.add(note);
    if (parts.isEmpty) return null;
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final isDark = colors.brightness == Brightness.dark;
    final screenSize = MediaQuery.sizeOf(context);
    final isNarrow = screenSize.width <= Layout.narrowBreakpoint;
    final topSafeInset = MediaQuery.paddingOf(context).top;
    final heroHeight = isNarrow
        ? (screenSize.height * 0.42).clamp(290.0, 400.0)
        : (screenSize.height * 0.48).clamp(380.0, 520.0);
    final bg = theme.scaffoldBackgroundColor;
    final contentInset =
        Layout.horizontalInsetOf(context) + Layout.contentInsetOf(context);
    final coverUrl = hero.cover?.trim();
    final resolvedBackdrop = backdropUrl?.trim();
    final hasWideBackdrop =
        resolvedBackdrop != null && resolvedBackdrop.isNotEmpty;
    final extraBadges = _extraBadges();
    final auxText = _auxSubtitle();
    final activeIdx = candidates.indexWhere((e) => e.id == hero.id);
    final counterText = candidates.length > 1
        ? '${activeIdx >= 0 ? activeIdx + 1 : 1} / ${candidates.length}'
        : null;

    return SizedBox(
      width: double.infinity,
      height: heroHeight,
      child: ClipRect(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final stageWidth = constraints.maxWidth.isFinite &&
                    constraints.maxWidth > 0
                ? constraints.maxWidth
                : screenSize.width;
            final showSidePoster = !hasWideBackdrop &&
                !isNarrow &&
                stageWidth >= 680 &&
                coverUrl != null &&
                coverUrl.isNotEmpty;
            final sidePosterHeight = (heroHeight - topSafeInset - Sp.x5 * 2)
                .clamp(210.0, 340.0)
                .toDouble();
            final sidePosterWidth = sidePosterHeight * (2 / 3);
            return Stack(
              fit: StackFit.expand,
              children: [
                AnimatedSwitcher(
                  duration: Motion.fast,
                  switchInCurve: Motion.easeOut,
                  switchOutCurve: Curves.easeIn,
                  child: SizedBox.expand(
                    key: ValueKey(
                      'hero-cover:${hero.id}:${hasWideBackdrop ? resolvedBackdrop : (coverUrl ?? '')}',
                    ),
                    child: hasWideBackdrop
                        ? coverImage(
                            context,
                            url: resolvedBackdrop,
                            layoutWidth: stageWidth,
                            layoutHeight: heroHeight,
                            fit: BoxFit.cover,
                            alignment: const Alignment(0, -0.25),
                            preferHighRes: true,
                            errorBuilder: (_, __, ___) => _HeroFallbackBackdrop(
                              isDark: isDark,
                              primary: colors.primary,
                            ),
                          )
                        : (coverUrl != null && coverUrl.isNotEmpty)
                        ? ImageFiltered(
                            imageFilter: ui_fx.ImageFilter.blur(
                              sigmaX: 28,
                              sigmaY: 28,
                            ),
                            child: Opacity(
                              opacity: isDark ? 0.46 : 0.36,
                              child: coverImage(
                                context,
                                url: coverUrl,
                                layoutWidth: stageWidth,
                                layoutHeight: heroHeight,
                                fit: BoxFit.cover,
                                errorBuilder: (_, __, ___) =>
                                    _HeroFallbackBackdrop(
                                  isDark: isDark,
                                  primary: colors.primary,
                                ),
                              ),
                            ),
                          )
                        : _HeroFallbackBackdrop(
                            isDark: isDark,
                            primary: colors.primary,
                          ),
                  ),
                ),
                // Left directional scrim for crisp foreground legibility.
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.centerLeft,
                      end: Alignment.centerRight,
                      stops: const [0.0, 0.48, 0.86],
                      colors: [
                        bg.withValues(alpha: isDark ? 0.94 : 0.92),
                        bg.withValues(
                          alpha: hasWideBackdrop
                              ? (isDark ? 0.56 : 0.60)
                              : (isDark ? 0.62 : 0.68),
                        ),
                        bg.withValues(alpha: hasWideBackdrop ? 0.0 : 0.14),
                      ],
                    ),
                  ),
                ),
                // Bottom scrim fusing hero stage into the page background.
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: heroHeight * 0.48,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        stops: const [0.0, 0.58, 1.0],
                        colors: [
                          bg.withValues(alpha: 0.0),
                          bg.withValues(alpha: isDark ? 0.74 : 0.80),
                          bg,
                        ],
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    contentInset.left,
                    topSafeInset + Sp.x4,
                    contentInset.right,
                    Sp.x5,
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: Align(
                          alignment: Alignment.bottomLeft,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 620),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Wrap(
                                  spacing: Sp.x2,
                                  runSpacing: Sp.x1,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    if (sourceLabel.isNotEmpty)
                                      _HeroMetaPill(
                                        text: sourceLabel,
                                        accent: isCatalogRank,
                                        primaryHighlight: !isCatalogRank,
                                      ),
                                    if (hero.year != null &&
                                        hero.year!.trim().isNotEmpty)
                                      _HeroMetaPill(text: hero.year!.trim()),
                                    if (hero.note != null &&
                                        hero.note!.trim().isNotEmpty)
                                      _HeroMetaPill(text: hero.note!.trim()),
                                    for (final badge in extraBadges)
                                      _HeroMetaPill(text: badge),
                                  ],
                                ),
                                const SizedBox(height: Sp.x2),
                                Text(
                                  hero.title,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: isNarrow ? 24 : 30,
                                    fontWeight: FontWeights.semibold,
                                    height: 1.18,
                                    letterSpacing: 0,
                                    color: colors.onSurface,
                                  ),
                                ),
                                if (auxText != null) ...[
                                  const SizedBox(height: Sp.x1 + 2),
                                  Text(
                                    auxText,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: FontSizes.sm,
                                      fontWeight: FontWeights.regular,
                                      letterSpacing: 0,
                                      color: colors.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                                const SizedBox(height: Sp.x3),
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    ui.FilledButton.icon(
                                      key: const ValueKey(
                                        'home-cinema-hero-play',
                                      ),
                                      onPressed: onPlay,
                                      icon: const Icon(
                                        AppIcons.play_arrow,
                                        size: 16,
                                      ),
                                      label: Text(actionLabel),
                                      style: ui.FilledButton.styleFrom(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: Sp.x4,
                                          vertical: 6,
                                        ),
                                        minimumSize: const Size(0, 34),
                                        tapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                        shape: const StadiumBorder(),
                                        textStyle: const TextStyle(
                                          fontSize: FontSizes.cap,
                                          fontWeight: FontWeight.w500,
                                          letterSpacing: 0,
                                        ),
                                      ),
                                    ),
                                    if (onToggleFavorite != null) ...[
                                      const SizedBox(width: Sp.x2),
                                      _HeroCircleIconButton(
                                        key: const ValueKey(
                                          'home-cinema-hero-fav',
                                        ),
                                        icon: isFavorited
                                            ? AppIcons.star
                                            : AppIcons.star_border,
                                        tooltip: isFavorited ? '取消收藏' : '收藏',
                                        size: 32,
                                        iconSize: 17,
                                        active: isFavorited,
                                        activeColor: AppColors.badge,
                                        onTap: onToggleFavorite!,
                                      ),
                                    ],
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      if (showSidePoster) ...[
                        const SizedBox(width: Sp.x6),
                        Container(
                          key: const ValueKey('home-cinema-hero-side-poster'),
                          width: sidePosterWidth,
                          height: sidePosterHeight,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: colors.outlineVariant.withValues(
                                alpha: isDark ? 0.55 : 0.70,
                              ),
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(
                                  alpha: isDark ? 0.45 : 0.20,
                                ),
                                blurRadius: 20,
                                offset: const Offset(0, 8),
                              ),
                            ],
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: coverImage(
                            context,
                            url: coverUrl,
                            layoutWidth: sidePosterWidth,
                            layoutHeight: sidePosterHeight,
                            fit: BoxFit.cover,
                            preferHighRes: true,
                            errorBuilder: (_, __, ___) => _HeroFallbackBackdrop(
                              isDark: isDark,
                              primary: colors.primary,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (counterText != null)
                  Positioned(
                    right: contentInset.right,
                    bottom: Sp.x3,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: (isDark
                                ? const Color(0xFF141519)
                                : const Color(0xFFFFFFFF))
                            .withValues(alpha: isDark ? 0.56 : 0.72),
                        borderRadius: Radii.rFull,
                        border: Border.all(
                          color: colors.outlineVariant.withValues(
                            alpha: isDark ? 0.30 : 0.55,
                          ),
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 2,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _HeroCircleIconButton(
                              key: const ValueKey('home-cinema-hero-prev'),
                              icon: AppIcons.chevron_left,
                              tooltip: '上一部',
                              size: 26,
                              iconSize: 15,
                              subtle: true,
                              onTap: onPrev,
                            ),
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 6),
                              child: Text(
                                counterText,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w500,
                                  letterSpacing: 0,
                                  color: colors.onSurfaceVariant,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                            _HeroCircleIconButton(
                              key: const ValueKey('home-cinema-hero-next'),
                              icon: AppIcons.chevron_right,
                              tooltip: '下一部',
                              size: 26,
                              iconSize: 15,
                              subtle: true,
                              onTap: onNext,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _HeroFallbackBackdrop extends StatelessWidget {
  const _HeroFallbackBackdrop({
    required this.isDark,
    required this.primary,
  });

  final bool isDark;
  final Color primary;

  @override
  Widget build(BuildContext context) {
    final start = isDark ? const Color(0xFF171A21) : const Color(0xFFDCE2EE);
    final mid = Color.alphaBlend(
      primary.withValues(alpha: isDark ? 0.16 : 0.10),
      isDark ? const Color(0xFF1C2029) : const Color(0xFFE4E9F4),
    );
    final end = isDark ? const Color(0xFF101114) : const Color(0xFFEEF0F6);
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topRight,
          end: Alignment.bottomLeft,
          colors: [mid, start, end],
        ),
      ),
    );
  }
}

class _HeroMetaPill extends StatelessWidget {
  const _HeroMetaPill({
    required this.text,
    this.accent = false,
    this.primaryHighlight = false,
  });

  final String text;
  final bool accent;
  final bool primaryHighlight;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark = colors.brightness == Brightness.dark;

    final Color bg;
    final Color fg;
    final Color border;

    if (accent) {
      bg = const Color(0xFFD97706).withValues(alpha: isDark ? 0.22 : 0.14);
      fg = isDark ? const Color(0xFFFBBF24) : const Color(0xFFB45309);
      border = const Color(0xFFD97706).withValues(alpha: 0.34);
    } else if (primaryHighlight) {
      bg = colors.primary.withValues(alpha: isDark ? 0.22 : 0.12);
      fg = isDark ? const Color(0xFF9DBFFF) : colors.primary;
      border = colors.primary.withValues(alpha: 0.34);
    } else {
      bg = (isDark ? const Color(0xFF1C1D21) : const Color(0xFFFFFFFF))
          .withValues(alpha: isDark ? 0.78 : 0.84);
      fg = colors.onSurface;
      border = colors.outlineVariant.withValues(alpha: isDark ? 0.45 : 0.70);
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: Radii.rFull,
        border: Border.all(color: border),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: FontSizes.cap,
          fontWeight: (accent || primaryHighlight)
              ? FontWeights.semibold
              : FontWeights.regular,
          letterSpacing: 0,
          color: fg,
        ),
      ),
    );
  }
}

class _HeroCircleIconButton extends StatelessWidget {
  const _HeroCircleIconButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.size = 40,
    this.iconSize = 20,
    this.active = false,
    this.subtle = false,
    this.activeColor,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final double size;
  final double iconSize;
  final bool active;
  final bool subtle;
  final Color? activeColor;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark = colors.brightness == Brightness.dark;
    final tint = active
        ? (activeColor ?? colors.primary)
        : (subtle ? colors.onSurfaceVariant : colors.onSurface);
    final bg = subtle
        ? Colors.transparent
        : (isDark ? const Color(0xFF1C1D21) : const Color(0xFFFFFFFF))
            .withValues(alpha: isDark ? 0.80 : 0.88);
    final border = subtle
        ? Colors.transparent
        : (active
            ? tint.withValues(alpha: 0.50)
            : colors.outlineVariant.withValues(alpha: isDark ? 0.45 : 0.75));

    return ui.Tooltip(
      message: tooltip,
      child: SizedBox(
        width: size,
        height: size,
        child: Material(
          color: bg,
          shape: CircleBorder(side: BorderSide(color: border)),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            customBorder: const CircleBorder(),
            child: Center(
              child: Icon(icon, size: iconSize, color: tint),
            ),
          ),
        ),
      ),
    );
  }
}

class _CinemaRefreshButton extends StatelessWidget {
  const _CinemaRefreshButton({
    super.key,
    required this.refreshing,
    required this.onTap,
  });

  final bool refreshing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark = colors.brightness == Brightness.dark;
    final bg = (isDark ? const Color(0xFF1C1D21) : const Color(0xFFFFFFFF))
        .withValues(alpha: isDark ? 0.78 : 0.88);
    final border = colors.outlineVariant.withValues(alpha: isDark ? 0.40 : 0.70);

    return ui.Tooltip(
      message: '刷新',
      child: SizedBox(
        width: 36,
        height: 36,
        child: Material(
          color: bg,
          shape: CircleBorder(side: BorderSide(color: border)),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            customBorder: const CircleBorder(),
            child: Center(
              child: refreshing
                  ? const AppInlineSpinner(size: 16)
                  : Icon(
                      AppIcons.refresh,
                      size: 18,
                      color: colors.onSurfaceVariant,
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CinemaCategoryBar extends StatelessWidget {
  const _CinemaCategoryBar({
    super.key,
    required this.horizontalPadding,
    required this.sections,
    required this.selectedId,
    required this.onSelect,
  });

  final double horizontalPadding;
  final List<_VisibleSectionEntry> sections;
  final String selectedId;
  final ValueChanged<String> onSelect;

  @override
  Widget build(BuildContext context) {
    final entries = <({String id, String label})>[
      (id: _kAllCategoryId, label: '全部'),
      for (final entry in sections)
        (id: entry.section.id, label: entry.section.title),
    ];

    return SizedBox(
      height: 36,
      child: SourinHorizontalRail(
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
          itemCount: entries.length,
          separatorBuilder: (_, __) => const SizedBox(width: Sp.x2),
          itemBuilder: (context, index) {
            final item = entries[index];
            final active = item.id == selectedId;
            return _CategoryChip(
              key: ValueKey('home-cinema-cat-${item.id}'),
              label: item.label,
              active: active,
              onTap: () => onSelect(item.id),
            );
          },
        ),
      ),
    );
  }
}

class _CategoryChip extends StatelessWidget {
  const _CategoryChip({
    super.key,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark = colors.brightness == Brightness.dark;
    final bg = active
        ? colors.primary
        : (isDark ? const Color(0xFF1C1D21) : const Color(0xFFFFFFFF))
            .withValues(alpha: isDark ? 0.80 : 0.90);
    final fg = active ? colors.onPrimary : colors.onSurfaceVariant;
    final border = active
        ? colors.primary
        : colors.outlineVariant.withValues(alpha: isDark ? 0.36 : 0.72);

    return Material(
      color: Colors.transparent,
      borderRadius: Radii.rFull,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: Radii.rFull,
        child: AnimatedContainer(
          duration: Motion.fast,
          curve: Motion.easeOut,
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: Sp.x4),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: bg,
            borderRadius: Radii.rFull,
            border: Border.all(color: border),
          ),
          child: Text(
            label,
            maxLines: 1,
            style: TextStyle(
              fontSize: FontSizes.sm,
              fontWeight: active ? FontWeights.semibold : FontWeights.regular,
              letterSpacing: 0,
              color: fg,
            ),
          ),
        ),
      ),
    );
  }
}

class _CinemaSectionHeader extends StatelessWidget {
  const _CinemaSectionHeader({
    required this.provider,
    required this.section,
    required this.itemCount,
    required this.horizontalPadding,
    this.onBrowse,
  });

  final String provider;
  final Section section;
  final int itemCount;
  final double horizontalPadding;
  final VoidCallback? onBrowse;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final panLabel = sourcePanLabel(providerId: provider);

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
      child: Row(
        children: [
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    section.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: FontSizes.lg,
                      fontWeight: FontWeights.semibold,
                      letterSpacing: 0,
                      color: colors.onSurface,
                    ),
                  ),
                ),
                ValueListenableBuilder<int>(
                  valueListenable: SourceOriginRegistry.revision,
                  builder: (context, _, __) {
                    if (SourceOriginRegistry.originsOf(provider).isEmpty) {
                      return const SizedBox.shrink();
                    }
                    return Padding(
                      padding: const EdgeInsets.only(left: Sp.x2),
                      child: SourceOriginBadge.forProvider(
                        provider,
                        compact: true,
                        maxWidth: 96,
                      ),
                    );
                  },
                ),
                if (panLabel != null)
                  Padding(
                    padding: const EdgeInsets.only(left: Sp.x2),
                    child: SourcePanBadge(label: panLabel),
                  ),
                if (itemCount > 0)
                  Padding(
                    padding: const EdgeInsets.only(left: Sp.x2),
                    child: Text(
                      '$itemCount',
                      style: TextStyle(
                        fontSize: FontSizes.cap,
                        letterSpacing: 0,
                        color: colors.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (onBrowse != null) ...[
            const SizedBox(width: Sp.x2),
            Material(
              key: ValueKey('home-cinema-browse-${section.id}'),
              color: Colors.transparent,
              borderRadius: BorderRadius.circular(6),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: onBrowse,
                borderRadius: BorderRadius.circular(6),
                hoverColor: colors.onSurface.withValues(alpha: 0.06),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '查看全部',
                        style: TextStyle(
                          fontSize: 12,
                          letterSpacing: 0,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: 2),
                      Icon(
                        AppIcons.chevron_right,
                        size: 14,
                        color: colors.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _CinemaPosterRail extends StatelessWidget {
  const _CinemaPosterRail({
    required this.sectionId,
    required this.sectionTitle,
    required this.items,
    required this.loading,
    required this.activeHeroId,
    required this.horizontalPadding,
    required this.onHoverItem,
    required this.onTapItem,
  });

  final String sectionId;
  final String sectionTitle;
  final List<MediaItem> items;
  final bool loading;
  final String? activeHeroId;
  final double horizontalPadding;
  final ValueChanged<MediaItem> onHoverItem;
  final ValueChanged<MediaItem> onTapItem;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;

    if (loading && items.isEmpty) {
      return Padding(
        padding: EdgeInsets.symmetric(
          horizontal: horizontalPadding,
          vertical: Sp.x3,
        ),
        child: Row(
          children: [
            const AppInlineSpinner(size: Sp.x4),
            const SizedBox(width: Sp.x2),
            Text(
              '正在加载',
              style: TextStyle(color: colors.onSurfaceVariant),
            ),
          ],
        ),
      );
    }

    if (items.isEmpty) {
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
        child: Text(
          '暂无内容',
          style: TextStyle(
            fontSize: FontSizes.sm,
            color: colors.onSurfaceVariant.withValues(alpha: 0.72),
          ),
        ),
      );
    }

    final railHeight = PosterCard.heightOf(context, hasSubtitle: true) +
        _kCardFrameInset * 2 +
        2;

    return SizedBox(
      height: railHeight,
      child: SourinHorizontalRail(
        child: ListView.separated(
          clipBehavior: Clip.antiAlias,
          scrollDirection: Axis.horizontal,
          padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
          itemCount: items.length,
          separatorBuilder: (_, __) => const SizedBox(width: Sp.x3),
          itemBuilder: (context, index) {
            final item = items[index];
            return _CinemaPosterTile(
              key: ValueKey('home-cinema-poster-$sectionId-${item.id}'),
              item: item,
              sectionTitle: sectionTitle,
              featured: item.id == activeHeroId,
              onHover: () => onHoverItem(item),
              onTap: () => onTapItem(item),
            );
          },
        ),
      ),
    );
  }
}

class _CinemaPosterTile extends StatelessWidget {
  const _CinemaPosterTile({
    super.key,
    required this.item,
    this.sectionTitle,
    required this.featured,
    required this.onHover,
    required this.onTap,
    this.width,
  });

  final MediaItem item;
  final String? sectionTitle;
  final bool featured;
  final VoidCallback onHover;
  final VoidCallback onTap;
  final double? width;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final ratingBadge = item.badges
        .where((badge) => _kRatingPattern.hasMatch(badge.trim()))
        .firstOrNull;
    final noteRating = _kRatingPattern.firstMatch(item.note?.trim() ?? '');
    final releaseStatus = formatMediaStatusBadge(
      item,
      sectionTitle: sectionTitle,
    );
    final rating = ratingBadge == null
        ? noteRating?.group(1)
        : _kRatingPattern.firstMatch(ratingBadge.trim())?.group(1);

    return MouseRegion(
      onEnter: (_) => onHover(),
      child: AnimatedContainer(
        duration: Motion.fast,
        curve: Motion.easeOut,
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(Radii.md + 3),
          border: Border.all(
            color: featured ? colors.primary : Colors.transparent,
            width: 2,
          ),
        ),
        child: PosterCard(
          title: item.title,
          cover: item.cover,
          width: width,
          subtitle: noteRating == null && releaseStatus == null
              ? item.note
              : null,
          releaseStatus: releaseStatus,
          badge: rating,
          titleLines: 1,
          onTap: onTap,
        ),
      ),
    );
  }
}

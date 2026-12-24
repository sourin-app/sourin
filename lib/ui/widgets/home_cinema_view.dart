import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as ui_fx;

import 'package:material_ui/material_ui.dart';

import '../../core/device.dart';
import '../../core/disk_cache.dart';
import '../../core/home_recommendation_rotator.dart';
import '../../core/media_badge_formatter.dart';
import '../../core/models.dart';
import '../../core/provider_display.dart';
import '../../core/source_origin_display.dart';
import '../../core/sourin_api.dart' show WorkCoverCache;
import '../../design/icons/app_icons.dart';
import '../system_ui.dart';
import '../tokens.dart';
import '../tv/tv_focus_surface.dart';
import 'app_inline_spinner.dart';
import 'app_loading.dart';
import 'app_menu.dart';
import 'cover_image.dart';
import 'miuix_controls.dart' as ui;
import 'poster_card.dart';
import 'sourin_scroll_behavior.dart';
import 'source_origin_badge.dart';

const String _kAllCategoryId = '__all__';
const Duration _kDefaultHeroRotateInterval = Duration(seconds: 30);
const Duration _kHeroTransitionDuration = Duration(milliseconds: 480);
const Duration _kTvFocusPreviewDelay = Duration(milliseconds: 350);
const int _kBackdropAttemptsPerStep = 10;
const Duration _kBackdropRetryCooldown = Duration(minutes: 1);
const Duration _kBackdropFetchTimeout = Duration(seconds: 12);
const Duration _kBackdropDecodeTimeout = Duration(seconds: 15);
const int kHomeCinemaBackdropCacheMaxEntries = 128;
const String _kHomeCinemaBackdropCacheFile = 'home-cinema-backdrops.json';
const Duration _kBackdropPersistDebounce = Duration(milliseconds: 600);
final RegExp _kFourDigitYearPattern = RegExp(r'(?:19|20|21)\d{2}');

bool _containsUpcomingSectionToken(String? raw) {
  if (raw == null || raw.isEmpty) return false;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return false;
  if (trimmed.contains('即将上映') || trimmed.contains('未上映')) return true;
  final lower = trimmed.toLowerCase();
  return lower == 'movie_soon' ||
      lower.contains('movie_soon') ||
      lower == 'coming_soon' ||
      lower.contains('coming_soon') ||
      lower == 'upcoming';
}

/// 统一判断首页分区是否属于「即将上映 / 未上映」分区。
bool isUpcomingHomeSection(Section section) {
  return _containsUpcomingSectionToken(section.id) ||
      _containsUpcomingSectionToken(section.title) ||
      _containsUpcomingSectionToken(section.source.categoryId) ||
      _containsUpcomingSectionToken(section.source.rankId) ||
      _containsUpcomingSectionToken(section.source.key);
}

/// 统一过滤首页可见分组中的「即将上映 / 未上映」分区。
///
/// 若某分组原本非空且所有分区均被过滤，则一并剔除该空分组；
/// 原本就没有分区的测试夹具分组保持原样返回。
List<ProviderGroup> filterUpcomingHomeGroups(List<ProviderGroup> groups) {
  final result = <ProviderGroup>[];
  for (final group in groups) {
    if (group.sections.isEmpty) {
      result.add(group);
      continue;
    }
    final kept = group.sections
        .where((s) => !isUpcomingHomeSection(s))
        .toList(growable: false);
    if (kept.isEmpty) continue;
    if (kept.length == group.sections.length) {
      result.add(group);
    } else {
      result.add(
        ProviderGroup(
          provider: group.provider,
          providerName: group.providerName,
          sections: kept,
        ),
      );
    }
  }
  return result;
}

bool _containsUpcomingItemKeyword(String? raw) {
  if (raw == null || raw.isEmpty) return false;
  return raw.contains('即将上映') ||
      raw.contains('未上映') ||
      raw.contains('敬请期待');
}

/// 判断单条作品是否为未上映项（未来年份或元信息标注即将上映/未上映/敬请期待）。
bool isUpcomingMediaItem(MediaItem item, {DateTime? now}) {
  final yearRaw = item.year?.trim() ?? '';
  if (yearRaw.isNotEmpty) {
    final match = _kFourDigitYearPattern.firstMatch(yearRaw);
    final parsedYear = match == null ? null : int.tryParse(match.group(0)!);
    final currentYear = (now ?? DateTime.now()).year;
    if (parsedYear != null && parsedYear > currentYear) {
      return true;
    }
  }
  if (_containsUpcomingItemKeyword(item.note) ||
      _containsUpcomingItemKeyword(item.category)) {
    return true;
  }
  for (final badge in item.badges) {
    if (_containsUpcomingItemKeyword(badge)) return true;
  }
  return false;
}

/// 影院 Hero 背景图进程级静态 LRU 缓存（上限 128）+ 轻量磁盘持久化。
class _HomeCinemaBackdropCache {
  static final LinkedHashMap<String, String> _entries =
      LinkedHashMap<String, String>();
  static int _dataDirGen = -1;
  static int _hydratedGen = -1;
  static Future<int>? _hydrateInFlight;
  static Future<String?> Function(String subjectId)? _boundFetcher;
  static Timer? _persistTimer;
  static Future<void>? _persistInFlight;
  static bool _dirty = false;

  static void _syncDataDirGen() {
    final gen = DiskCache.dataDirGeneration;
    if (_dataDirGen == gen) return;
    _dataDirGen = gen;
    _hydratedGen = -1;
    _hydrateInFlight = null;
    _boundFetcher = null;
    _persistTimer?.cancel();
    _persistTimer = null;
    _dirty = false;
    _entries.clear();
  }

  static void bindForMount(
    Future<String?> Function(String subjectId)? fetcher,
  ) {
    _syncDataDirGen();
    if (DiskCache.dataDir == null && fetcher != null) {
      if (_boundFetcher != null && _boundFetcher != fetcher) {
        _entries.clear();
      }
      _boundFetcher = fetcher;
    }
  }

  static bool get needsHydrate {
    _syncDataDirGen();
    return DiskCache.dataDir != null && _hydratedGen != _dataDirGen;
  }

  static bool contains(String id) {
    _syncDataDirGen();
    return _entries.containsKey(id);
  }

  static String? peek(String id) {
    _syncDataDirGen();
    return _entries[id];
  }

  static String? get(String id) {
    _syncDataDirGen();
    final url = _entries.remove(id);
    if (url == null) return null;
    _entries[id] = url;
    return url;
  }

  static void put(String id, String url) {
    _syncDataDirGen();
    final trimmedId = id.trim();
    final trimmedUrl = url.trim();
    if (trimmedId.isEmpty || trimmedUrl.isEmpty) return;
    final previous = _entries.remove(trimmedId);
    _entries[trimmedId] = trimmedUrl;
    while (_entries.length > kHomeCinemaBackdropCacheMaxEntries) {
      _entries.remove(_entries.keys.first);
    }
    if (previous != trimmedUrl) {
      _schedulePersist();
    }
  }

  static void remove(String id) {
    _syncDataDirGen();
    if (_entries.remove(id) != null) {
      _schedulePersist();
    }
  }

  static int get length {
    _syncDataDirGen();
    return _entries.length;
  }

  static Future<int> hydrate() {
    _syncDataDirGen();
    final dir = DiskCache.dataDir;
    if (dir == null || dir.isEmpty) return Future<int>.value(0);
    if (_hydratedGen == _dataDirGen) {
      return Future<int>.value(_entries.length);
    }
    final existing = _hydrateInFlight;
    if (existing != null) return existing;
    final targetGen = _dataDirGen;
    final future = () async {
      try {
        final entry = await DiskCache.read(_kHomeCinemaBackdropCacheFile);
        if (DiskCache.dataDirGeneration != targetGen) return 0;
        _hydratedGen = targetGen;
        final data = entry?.data;
        if (data is! Map) return 0;
        final rawEntries = data['entries'];
        if (rawEntries is! List) return 0;
        final restored = <MapEntry<String, String>>[];
        for (final item in rawEntries) {
          if (item is! Map) continue;
          final id = item['id']?.toString().trim() ?? '';
          final url = item['url']?.toString().trim() ?? '';
          if (id.isEmpty || url.isEmpty) continue;
          restored.add(MapEntry(id, url));
        }
        if (restored.isEmpty) return 0;
        // 内存中新写入的条目优先级高于磁盘旧值，按 LRU 序合入。
        final live = Map<String, String>.of(_entries);
        _entries.clear();
        for (final pair in restored) {
          if (!live.containsKey(pair.key)) {
            _entries.remove(pair.key);
            _entries[pair.key] = pair.value;
          }
        }
        for (final pair in live.entries) {
          _entries.remove(pair.key);
          _entries[pair.key] = pair.value;
        }
        while (_entries.length > kHomeCinemaBackdropCacheMaxEntries) {
          _entries.remove(_entries.keys.first);
        }
        return restored.length;
      } catch (_) {
        if (DiskCache.dataDirGeneration == targetGen) {
          _hydratedGen = targetGen;
        }
        return 0;
      } finally {
        if (_hydrateInFlight != null &&
            DiskCache.dataDirGeneration == targetGen) {
          _hydrateInFlight = null;
        }
      }
    }();
    _hydrateInFlight = future;
    return future;
  }

  static void _schedulePersist() {
    final dir = DiskCache.dataDir;
    if (dir == null || dir.isEmpty) return;
    _dirty = true;
    _persistTimer?.cancel();
    final targetGen = _dataDirGen;
    _persistTimer = Zone.root.createTimer(_kBackdropPersistDebounce, () {
      _persistTimer = null;
      if (DiskCache.dataDirGeneration != targetGen) return;
      unawaited(flush());
    });
  }

  static Future<void> flush() async {
    _syncDataDirGen();
    _persistTimer?.cancel();
    _persistTimer = null;
    final previous = _persistInFlight;
    if (previous != null) {
      await previous;
    }
    if (!_dirty) return;
    final dir = DiskCache.dataDir;
    if (dir == null || dir.isEmpty) {
      _dirty = false;
      return;
    }
    final targetGen = _dataDirGen;
    _dirty = false;
    final payload = <String, dynamic>{
      'entries': <Map<String, String>>[
        for (final e in _entries.entries)
          <String, String>{'id': e.key, 'url': e.value},
      ],
    };
    final writeFuture = () async {
      if (DiskCache.dataDirGeneration != targetGen) return;
      await DiskCache.write(_kHomeCinemaBackdropCacheFile, payload);
    }();
    _persistInFlight = writeFuture;
    try {
      await writeFuture;
    } finally {
      if (identical(_persistInFlight, writeFuture)) {
        _persistInFlight = null;
      }
    }
  }

  static void clear({bool memoryOnly = false}) {
    _persistTimer?.cancel();
    _persistTimer = null;
    _dirty = false;
    _entries.clear();
    _boundFetcher = null;
    _hydratedGen = -1;
    _hydrateInFlight = null;
    if (!memoryOnly) {
      final dir = DiskCache.dataDir;
      if (dir != null && dir.isNotEmpty) {
        unawaited(DiskCache.remove(_kHomeCinemaBackdropCacheFile));
      }
    }
  }
}
const Alignment _kWideHeroBackdropAlignment = Alignment(0, -0.6);
const Alignment _kPortraitHeroBackdropAlignment = Alignment(0, -0.45);
const List<int> _kHeroDecodeBucketsPx = <int>[960, 1440, 1920, 2560, 3840];
const List<int> _kHeroSidePosterHeightBucketsPx = <int>[480, 780];
const int _kHeroBlurredBackdropDecodePx = 480;

double _effectiveDpr(double dpr) => dpr.isFinite && dpr > 0 ? dpr : 1.0;

double _heroBlurredDecodeLogicalWidth(double dpr) {
  final effectiveDpr = _effectiveDpr(dpr);
  final maxPx = Device.isTv ? kTvCoverDecodeMaxWidthPx : kCoverDecodeMaxPx;
  final targetPx = _kHeroBlurredBackdropDecodePx.clamp(1, maxPx);
  return targetPx / effectiveDpr;
}

double _quantizeHeroSidePosterLogicalHeight(double height, double dpr) {
  final effectiveDpr = _effectiveDpr(dpr);
  final maxPx = Device.isTv ? kTvCoverDecodeMaxHeightPx : kCoverDecodeMaxPx;
  final safeHeight = height.isFinite && height > 0 ? height : 240.0;
  final neededPx = safeHeight * effectiveDpr;
  var bucketPx = _kHeroSidePosterHeightBucketsPx.last;
  for (final candidate in _kHeroSidePosterHeightBucketsPx) {
    if (candidate >= neededPx) {
      bucketPx = candidate;
      break;
    }
  }
  return bucketPx.clamp(1, maxPx) / effectiveDpr;
}

double _heroStageHeight(Size screenSize, {bool isTv = false}) {
  if (isTv) {
    return (screenSize.height * 0.42).clamp(280.0, 420.0);
  }
  final isNarrow = screenSize.width <= Layout.narrowBreakpoint;
  return isNarrow
      ? (screenSize.height * 0.46).clamp(320.0, 440.0)
      : (screenSize.height * 0.56).clamp(440.0, 620.0);
}
final RegExp _kDigitsOnly = RegExp(r'^\d+$');
final RegExp _kTitleNormalizePattern = RegExp(r'[\s·•:：\-—_（）()\[\]【】《》]+');
final RegExp _kEpisodePattern = RegExp(
  r'(第\s*\d+\s*[集话回]|ep\s*\d+|\be\d{1,3}\b|全\s*\d+\s*[集话]|更新至\s*\d+)',
  caseSensitive: false,
);
final RegExp _kVarietyPattern = RegExp(
  r'(第\s*\d+\s*期|综艺|真人秀|脱口秀|晚会|盛典|先导片|加更版)',
  caseSensitive: false,
);
final RegExp _kAnimePattern = RegExp(
  r'(动漫|动画|番剧|国漫|日漫|\bova\b|\boad\b|剧场版|第\s*\d+\s*话)',
  caseSensitive: false,
);
final RegExp _kDocumentaryPattern = RegExp(
  r'(纪录片|纪实|自然|探索|人文|bbc|nhk)',
  caseSensitive: false,
);
final RegExp _kMovieEpisodePattern = RegExp(
  r'(正片|电影|蓝光|超清|高清|国语|粤语|中字|\bhd\b|\b4k\b|1080p|720p)',
  caseSensitive: false,
);

final RegExp _kRatingPattern = RegExp(
  r'^(?:评分\s*[:：]\s*)?(10(?:\.0)?|[0-9](?:\.[0-9])?)\s*分?$',
);

enum _HeroRecommendSource { following, favorite, history, catalog }

typedef _VisibleSectionEntry = ({String provider, Section section});
typedef _HeroCandidate = ({
  MediaItem item,
  String sectionId,
  String sectionTitle,
  _HeroRecommendSource source,
});
typedef _HeroSignalSeed = ({
  String key,
  String provider,
  String nativeId,
  String title,
  String auxText,
  String kind,
});

/// Cinema-first home layout with a full-bleed clickable hero backdrop,
/// multi-category silent auto-rotation, category filters, poster rails,
/// and responsive single-category grids.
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
    this.onOpenHeroDetail,
    this.fetchHeroBackdrop,
    this.followingItems = const <Favorite>[],
    this.favoriteItems = const <Favorite>[],
    this.watchHistory = const <HistoryEntry>[],
    this.autoRotateInterval = _kDefaultHeroRotateInterval,
    this.random,
    this.clock,
    this.refreshEpoch = 0,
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
  });

  final List<ProviderManifest> enabledSources;
  final String currentSource;
  final List<ProviderGroup> groups;
  final List<MediaItem> Function(String provider, String sectionId) itemsOf;
  final bool Function(String provider, String sectionId) isSectionLoading;
  final ValueChanged<String>? onSelectSource;
  final Future<void> Function() onRefresh;
  final void Function(MediaItem item) onPickSourceAndPlay;
  final void Function(MediaItem item)? onOpenHeroDetail;
  final Future<String?> Function(String subjectId)? fetchHeroBackdrop;
  final List<Favorite> followingItems;
  final List<Favorite> favoriteItems;
  final List<HistoryEntry> watchHistory;
  final Duration autoRotateInterval;
  final math.Random? random;
  final DateTime Function()? clock;
  final int refreshEpoch;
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

  /// Quantizes Hero wide-backdrop decode width upward into fixed physical pixel
  /// buckets so window resizing reuses the same [ResizeImage] key within a
  /// bucket and avoids width/height cache axis flips on narrow widths.
  @visibleForTesting
  static double quantizeHeroDecodeLogicalWidth(
    double stageWidth,
    double heroHeight,
    double dpr,
  ) {
    final effectiveDpr = _effectiveDpr(dpr);
    final maxPx = Device.isTv ? kTvCoverDecodeMaxWidthPx : kCoverDecodeMaxPx;
    final safeW = stageWidth.isFinite && stageWidth > 0 ? stageWidth : 0.0;
    final safeH = heroHeight.isFinite && heroHeight > 0 ? heroHeight : 0.0;
    final neededPx = math.max(safeW, safeH * 16.0 / 9.0) * effectiveDpr;
    var bucketPx = _kHeroDecodeBucketsPx.last;
    for (final candidate in _kHeroDecodeBucketsPx) {
      if (candidate >= neededPx) {
        bucketPx = candidate;
        break;
      }
    }
    return bucketPx.clamp(1, maxPx) / effectiveDpr;
  }

  /// 启动或首次挂载时从磁盘预热影院背景图映射缓存。
  static Future<int> hydrateBackdropCache() =>
      _HomeCinemaBackdropCache.hydrate();

  /// 将影院背景图缓存立即刷盘（供应用退后台或测试调用）。
  static Future<void> flushBackdropCache() => _HomeCinemaBackdropCache.flush();

  @visibleForTesting
  static void debugClearBackdropCache({bool memoryOnly = false}) =>
      _HomeCinemaBackdropCache.clear(memoryOnly: memoryOnly);

  @visibleForTesting
  static int get debugBackdropCacheLength => _HomeCinemaBackdropCache.length;

  @visibleForTesting
  static String? debugPeekBackdropCache(String id) =>
      _HomeCinemaBackdropCache.peek(id);

  @visibleForTesting
  static void debugPutBackdropCache(String id, String url) {
    _HomeCinemaBackdropCache._boundFetcher = null;
    _HomeCinemaBackdropCache.put(id, url);
  }

  @override
  State<HomeCinemaView> createState() => _HomeCinemaViewState();
}

class _HomeCinemaViewState extends State<HomeCinemaView> {
  String _selectedCategoryId = _kAllCategoryId;
  late math.Random _random;
  final List<_HeroCandidate> _heroQueue = <_HeroCandidate>[];
  final Set<String> _heroQueueIds = <String>{};
  int _heroQueueIndex = 0;
  int _heroTransitionDirection = 1;
  _HeroRecommendSource _heroRecommendSource = _HeroRecommendSource.catalog;
  Timer? _rotateTimer;
  DateTime _rotateStartedAt = DateTime.now();
  Duration _rotateElapsedBeforePause = Duration.zero;
  bool _heroHovered = false;
  int _rotateEpoch = 0;
  final Map<String, DateTime> _backdropRetryAt = <String, DateTime>{};
  final Set<String> _backdropInFlight = <String>{};
  final Set<VoidCallback> _pendingBackdropCancels = <VoidCallback>{};
  int _backdropEpoch = 0;
  int _backdropAttemptsLeft = _kBackdropAttemptsPerStep;
  bool _awaitingStep = false;
  Timer? _backdropRetryTimer;
  final Map<String, String> _rememberedCovers = <String, String>{};
  Timer? _tvFocusPreviewTimer;
  final ValueNotifier<({MediaItem item, String sectionTitle})?>
      _tvFocusedPreview =
      ValueNotifier<({MediaItem item, String sectionTitle})?>(null);
  final ValueNotifier<bool> _tvHeroScrolledOut = ValueNotifier<bool>(false);
  String? _tvPendingPreviewKey;

  bool get _isTvMode => widget.isTv || Device.isTv;

  DateTime _now() => widget.clock?.call() ?? DateTime.now();

  void _cancelTvFocusPreviewTimer() {
    _tvFocusPreviewTimer?.cancel();
    _tvFocusPreviewTimer = null;
    _tvPendingPreviewKey = null;
  }

  void _handleTvPosterFocusChanged(
    MediaItem item,
    String sectionTitle,
    bool focused,
  ) {
    if (!_isTvMode) return;
    final focusKey = '$sectionTitle::${item.id}';
    if (!focused) {
      if (_tvPendingPreviewKey == focusKey) {
        _cancelTvFocusPreviewTimer();
      }
      return;
    }
    _tvFocusPreviewTimer?.cancel();
    _tvPendingPreviewKey = focusKey;
    _tvFocusPreviewTimer = Timer(_kTvFocusPreviewDelay, () {
      _tvFocusPreviewTimer = null;
      if (!mounted || _tvPendingPreviewKey != focusKey) return;
      _tvPendingPreviewKey = null;
      final current = _tvFocusedPreview.value;
      if (current != null &&
          current.item.id == item.id &&
          current.sectionTitle == sectionTitle) {
        return;
      }
      _rememberItemCover(item);
      _tvFocusedPreview.value = (item: item, sectionTitle: sectionTitle);
    });
  }

  void _cycleNextSource() {
    final onSelect = widget.onSelectSource;
    if (onSelect == null || widget.enabledSources.length <= 1) return;
    final idx = widget.enabledSources.indexWhere(
      (s) => s.id == widget.currentSource,
    );
    final nextIdx = idx < 0 ? 0 : (idx + 1) % widget.enabledSources.length;
    final nextId = widget.enabledSources[nextIdx].id;
    if (nextId != widget.currentSource) {
      onSelect(nextId);
    }
  }

  void _cancelPendingBackdrops() {
    _backdropRetryTimer?.cancel();
    _backdropRetryTimer = null;
    for (final cancel in List<VoidCallback>.of(_pendingBackdropCancels)) {
      cancel();
    }
    _pendingBackdropCancels.clear();
  }

  void _resetBackdropState() {
    _backdropEpoch++;
    _cancelPendingBackdrops();
    _backdropInFlight.clear();
    _backdropRetryAt.clear();
    _awaitingStep = false;
    _backdropAttemptsLeft = _kBackdropAttemptsPerStep;
  }

  void _rememberItemCover(MediaItem item, {String? fallbackProvider}) {
    final cover = item.cover?.trim() ?? '';
    if (cover.isEmpty) return;
    final rawId = item.id.trim();
    final colon = rawId.indexOf(':');
    final provider = colon > 0
        ? rawId.substring(0, colon).trim()
        : (item.provider?.trim().isNotEmpty == true
            ? item.provider!.trim()
            : (fallbackProvider?.trim().isNotEmpty == true
                ? fallbackProvider!.trim()
                : widget.currentSource.trim()));
    final nativeId = colon > 0 ? rawId.substring(colon + 1).trim() : rawId;
    final title = item.title.trim();
    final dedupeKey = '$provider:$nativeId|$title';
    if (_rememberedCovers[dedupeKey] == cover) return;
    _rememberedCovers[dedupeKey] = cover;
    WorkCoverCache.remember(
      provider: provider,
      id: nativeId,
      title: title,
      cover: cover,
    );
  }

  List<MediaItem> _visibleItemsOf(String provider, String sectionId) {
    final raw = widget.itemsOf(provider, sectionId);
    if (raw.isEmpty) return raw;
    final now = _now();
    var hasUpcoming = false;
    for (final item in raw) {
      if (isUpcomingMediaItem(item, now: now)) {
        hasUpcoming = true;
        break;
      }
    }
    if (!hasUpcoming) return raw;
    return raw
        .where((item) => !isUpcomingMediaItem(item, now: now))
        .toList(growable: false);
  }

  void _rememberSectionCovers(List<_VisibleSectionEntry> sections) {
    for (final entry in sections) {
      final items = _visibleItemsOf(entry.provider, entry.section.id);
      for (final item in items) {
        _rememberItemCover(item, fallbackProvider: entry.provider);
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _HomeCinemaBackdropCache.bindForMount(widget.fetchHeroBackdrop);
    if (_HomeCinemaBackdropCache.needsHydrate) {
      unawaited(() async {
        final loaded = await _HomeCinemaBackdropCache.hydrate();
        if (loaded > 0 && mounted) {
          setState(() {});
          _prepareBackdrops();
        }
      }());
    }
    _random = widget.random ?? _seededHeroRandom();
    final sections = _visibleSections();
    _rememberSectionCovers(sections);
    _syncHeroQueue(sections, resetQueue: true);
    _syncRotateTimer();
  }

  math.Random _seededHeroRandom() {
    final now = (widget.clock ?? DateTime.now)();
    final dateKey = formatHomeDateKey(now);
    final seed = stableHomeSeed(
      'hero::${widget.currentSource}::$dateKey::${widget.refreshEpoch}',
    );
    return math.Random(seed);
  }

  @override
  void didUpdateWidget(covariant HomeCinemaView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.random != widget.random && widget.random != null) {
      _random = widget.random!;
    }
    var resetQueue = false;
    var restartTimer = false;
    if (oldWidget.currentSource != widget.currentSource) {
      _selectedCategoryId = _kAllCategoryId;
      _heroQueueIndex = 0;
      _cancelTvFocusPreviewTimer();
      _tvFocusedPreview.value = null;
      // 切源仅重置展示索引与在途任务，保留进程级背景图 LRU 映射。
      _resetBackdropState();
      if (widget.random == null) {
        _random = _seededHeroRandom();
      }
      resetQueue = true;
      restartTimer = true;
    }
    if (oldWidget.refreshEpoch != widget.refreshEpoch) {
      if (widget.random == null) {
        _random = _seededHeroRandom();
      }
      _heroQueueIndex = 0;
      _rotateEpoch++;
      resetQueue = true;
      restartTimer = true;
    }
    final sections = _visibleSections();
    _rememberSectionCovers(sections);
    _syncHeroQueue(sections, resetQueue: resetQueue);
    if (restartTimer ||
        oldWidget.autoRotateInterval != widget.autoRotateInterval) {
      _restartRotateTimer();
    } else {
      _syncRotateTimer();
    }
  }

  @override
  void dispose() {
    _cancelTvFocusPreviewTimer();
    _tvFocusedPreview.dispose();
    _tvHeroScrolledOut.dispose();
    _backdropEpoch++;
    _cancelPendingBackdrops();
    _backdropInFlight.clear();
    _rotateTimer?.cancel();
    _rotateTimer = null;
    super.dispose();
  }

  int? _nextWideHero(int direction) {
    for (var offset = 1; offset < _heroQueue.length; offset++) {
      final index = (_heroQueueIndex + direction * offset) % _heroQueue.length;
      if (_HomeCinemaBackdropCache.contains(_heroQueue[index].item.id)) {
        return index;
      }
    }
    return null;
  }

  void _showHero(int index) {
    _awaitingStep = false;
    _heroQueueIndex = index;
    _rotateEpoch++;
    _restartRotateTimer();
  }

  void _stepHero(int delta) {
    if (_heroQueue.length <= 1) return;
    final direction = delta < 0 ? -1 : 1;
    _heroTransitionDirection = direction;
    _backdropAttemptsLeft = _kBackdropAttemptsPerStep;
    final next = _nextWideHero(direction);
    final activeId = _heroQueue[_heroQueueIndex % _heroQueue.length].item.id;
    if (next == null && _HomeCinemaBackdropCache.contains(activeId)) {
      // Keep the current frame and its tap target together while looking ahead.
      _awaitingStep = true;
      _prepareBackdrops();
      if (_backdropInFlight.isEmpty) {
        _awaitingStep = false;
      }
      return;
    }
    setState(
      () => _showHero(next ?? (_heroQueueIndex + direction) % _heroQueue.length),
    );
  }

  void _restartRotateTimer() {
    _rotateTimer?.cancel();
    _rotateTimer = null;
    _rotateElapsedBeforePause = Duration.zero;
    _rotateStartedAt = DateTime.now();
    _syncRotateTimer();
  }

  void _setHeroHovered(bool hovered) {
    if (_heroHovered == hovered) return;
    _heroHovered = hovered;
    if (hovered) {
      if (widget.autoRotateInterval > Duration.zero && _heroQueue.length > 1) {
        final elapsed = DateTime.now().difference(_rotateStartedAt);
        _rotateElapsedBeforePause = elapsed < Duration.zero
            ? Duration.zero
            : (elapsed > widget.autoRotateInterval
                  ? widget.autoRotateInterval
                  : elapsed);
      }
      _rotateTimer?.cancel();
      _rotateTimer = null;
      return;
    }
    _syncRotateTimer();
  }

  void _syncRotateTimer() {
    if (widget.autoRotateInterval <= Duration.zero || _heroQueue.length <= 1) {
      _rotateTimer?.cancel();
      _rotateTimer = null;
      _rotateElapsedBeforePause = Duration.zero;
      _scheduleBackdropRetryTimer();
      return;
    }
    _backdropRetryTimer?.cancel();
    _backdropRetryTimer = null;
    if (_heroHovered) {
      _rotateTimer?.cancel();
      _rotateTimer = null;
      return;
    }
    if (_rotateTimer != null && _rotateTimer!.isActive) return;
    final remaining = widget.autoRotateInterval - _rotateElapsedBeforePause;
    final delay = remaining < const Duration(milliseconds: 200)
        ? const Duration(milliseconds: 200)
        : remaining;
    _rotateStartedAt = DateTime.now().subtract(_rotateElapsedBeforePause);
    _rotateTimer = Timer(delay, () {
      _rotateTimer = null;
      _rotateElapsedBeforePause = Duration.zero;
      if (!mounted || _heroHovered) return;
      _stepHero(1);
    });
  }

  List<_VisibleSectionEntry> _visibleSections() {
    final entries = <_VisibleSectionEntry>[];
    for (final group in widget.groups) {
      if (group.provider != widget.currentSource) continue;
      for (final section in group.sections) {
        if (section.source.type == 'custom') continue;
        if (isUpcomingHomeSection(section)) continue;
        entries.add((provider: group.provider, section: section));
      }
    }
    return entries;
  }

  static String _normalizeTitle(String raw) =>
      raw.trim().toLowerCase().replaceAll(_kTitleNormalizePattern, '');

  bool _isValidSignalProvider(
    String provider,
    Map<String, ProviderManifest> enabledById,
  ) {
    final manifest = enabledById[provider];
    if (manifest == null) return false;
    return !isCatalogOnlyProvider(manifest);
  }

  Map<String, ProviderManifest> _enabledSourceMap() => <String, ProviderManifest>{
    for (final s in widget.enabledSources) s.id: s,
  };

  List<_HeroSignalSeed> _validFavoriteSeeds(
    List<Favorite> items, {
    required bool requireFollowing,
    required bool requireFavorited,
  }) {
    if (items.isEmpty || widget.enabledSources.isEmpty) {
      return const <_HeroSignalSeed>[];
    }
    final enabledById = _enabledSourceMap();
    final valid = <_HeroSignalSeed>[];
    for (final entry in items) {
      if (entry.deleted) continue;
      if (requireFollowing && !entry.following) continue;
      if (requireFavorited && !entry.favorited) continue;
      final provider = entry.provider.trim();
      final title = entry.title.trim();
      if (provider.isEmpty || title.isEmpty) continue;
      if (!_isValidSignalProvider(provider, enabledById)) continue;
      final aux = [
        entry.lastEpisodeTitle?.trim() ?? '',
        entry.note?.trim() ?? '',
      ].where((s) => s.isNotEmpty).join(' ');
      valid.add((
        key: entry.key.trim(),
        provider: provider,
        nativeId: entry.nativeId.trim(),
        title: title,
        auxText: aux,
        kind: entry.kind.trim(),
      ));
    }
    return valid;
  }

  List<_HeroSignalSeed> _validHistorySeeds() {
    if (widget.watchHistory.isEmpty || widget.enabledSources.isEmpty) {
      return const <_HeroSignalSeed>[];
    }
    final enabledById = _enabledSourceMap();
    final valid = <_HeroSignalSeed>[];
    for (final entry in widget.watchHistory) {
      final provider = entry.provider.trim();
      final title = entry.title.trim();
      if (provider.isEmpty || title.isEmpty) continue;
      if (!_isValidSignalProvider(provider, enabledById)) continue;
      valid.add((
        key: entry.key.trim(),
        provider: provider,
        nativeId: entry.nativeId.trim(),
        title: title,
        auxText: entry.episodeTitle?.trim() ?? '',
        kind: '',
      ));
    }
    return valid;
  }

  Set<String> _inferSeedSectionTags(List<_HeroSignalSeed> seeds) {
    final tags = <String>{};
    for (final seed in seeds) {
      final title = seed.title.trim();
      final aux = seed.auxText.trim();
      final kind = seed.kind.trim().toLowerCase();
      final combined = '$title $aux';
      var matched = false;
      if (kind.contains('variety') ||
          kind.contains('综艺') ||
          _kVarietyPattern.hasMatch(combined)) {
        tags.add('variety');
        matched = true;
      }
      if (kind.contains('anime') ||
          kind.contains('cartoon') ||
          kind.contains('动漫') ||
          kind.contains('动画') ||
          kind.contains('番剧') ||
          _kAnimePattern.hasMatch(combined)) {
        tags.add('anime');
        matched = true;
      }
      if (kind.contains('doc') ||
          kind.contains('纪录') ||
          kind.contains('纪实') ||
          _kDocumentaryPattern.hasMatch(combined)) {
        tags.add('documentary');
        matched = true;
      }
      if (kind.contains('movie') ||
          kind.contains('film') ||
          kind.contains('电影') ||
          (aux.isNotEmpty && _kMovieEpisodePattern.hasMatch(aux))) {
        tags.add('movie');
        matched = true;
      }
      if (_kEpisodePattern.hasMatch(combined) ||
          kind.contains('tv') ||
          kind.contains('drama') ||
          kind.contains('剧')) {
        tags.add('series');
        matched = true;
      }
      if (!matched) {
        if (kind == 'series') {
          tags.add('series');
        } else if (aux.isEmpty || _kMovieEpisodePattern.hasMatch(aux)) {
          tags.add('movie');
        }
      }
    }
    return tags;
  }

  bool _sectionMatchesTag(Section section, String tag) {
    final text = '${section.id} ${section.title}'.toLowerCase();
    return switch (tag) {
      'movie' => text.contains('电影') ||
          text.contains('热映') ||
          text.contains('影片') ||
          text.contains('movie') ||
          text.contains('film'),
      'series' => text.contains('剧') ||
          text.contains('连续剧') ||
          text.contains('series') ||
          text.contains('tv') ||
          text.contains('drama'),
      'anime' => text.contains('动漫') ||
          text.contains('动画') ||
          text.contains('番剧') ||
          text.contains('anime') ||
          text.contains('cartoon'),
      'variety' => text.contains('综艺') ||
          text.contains('真人秀') ||
          text.contains('variety') ||
          text.contains('show'),
      'documentary' => text.contains('纪录') ||
          text.contains('纪实') ||
          text.contains('documentary') ||
          text.contains('doc'),
      _ => false,
    };
  }

  List<_HeroCandidate> _collectCandidatesForSeeds(
    List<_VisibleSectionEntry> sections,
    List<_HeroSignalSeed> seeds,
    _HeroRecommendSource source,
  ) {
    if (seeds.isEmpty) return const <_HeroCandidate>[];
    final seedTitles = <String>{};
    final seedKeys = <String>{};
    for (final seed in seeds) {
      final norm = _normalizeTitle(seed.title);
      if (norm.isNotEmpty) seedTitles.add(norm);
      if (seed.key.isNotEmpty) seedKeys.add(seed.key);
      if (seed.provider.isNotEmpty && seed.nativeId.isNotEmpty) {
        seedKeys.add('${seed.provider}:${seed.nativeId}');
      }
    }

    final inferredTags = _inferSeedSectionTags(seeds);
    final matchedSectionIds = <String>{};
    for (final entry in sections) {
      final items = widget.itemsOf(entry.provider, entry.section.id);
      final hasTitleHit = items.any(
        (item) => seedTitles.contains(_normalizeTitle(item.title)),
      );
      final hasTagHit = inferredTags.any(
        (tag) => _sectionMatchesTag(entry.section, tag),
      );
      if (hasTitleHit || hasTagHit) {
        matchedSectionIds.add(entry.section.id);
      }
    }
    if (matchedSectionIds.isEmpty) return const <_HeroCandidate>[];

    final now = _now();
    final candidates = <_HeroCandidate>[];
    final seenIds = <String>{};
    final seenTitles = <String>{};
    for (final entry in sections) {
      if (isUpcomingHomeSection(entry.section)) continue;
      if (!matchedSectionIds.contains(entry.section.id)) continue;
      final items = widget.itemsOf(entry.provider, entry.section.id);
      for (final item in items) {
        if (item.note?.trim() == '目录') continue;
        if (isUpcomingMediaItem(item, now: now)) continue;
        final normTitle = _normalizeTitle(item.title);
        if (seedKeys.contains(item.id) ||
            (normTitle.isNotEmpty && seedTitles.contains(normTitle))) {
          continue;
        }
        if (!seenIds.add(item.id)) continue;
        if (normTitle.isNotEmpty && !seenTitles.add(normTitle)) continue;
        candidates.add((
          item: item,
          sectionId: entry.section.id,
          sectionTitle: entry.section.title,
          source: source,
        ));
      }
    }
    return candidates;
  }

  ({List<_HeroCandidate> candidates, _HeroRecommendSource source})
      _collectHeroPool(List<_VisibleSectionEntry> sections) {
    if (sections.isEmpty) {
      return (
        candidates: const <_HeroCandidate>[],
        source: _HeroRecommendSource.catalog,
      );
    }

    // 推荐降级优先级：追更 -> 收藏 -> 历史 -> 默认豆瓣全分类随机推荐。
    final followingSeeds = _validFavoriteSeeds(
      widget.followingItems,
      requireFollowing: true,
      requireFavorited: false,
    );
    final followingCandidates = _collectCandidatesForSeeds(
      sections,
      followingSeeds,
      _HeroRecommendSource.following,
    );
    if (followingCandidates.isNotEmpty) {
      return (
        candidates: followingCandidates,
        source: _HeroRecommendSource.following,
      );
    }

    final favoriteSeeds = _validFavoriteSeeds(
      widget.favoriteItems,
      requireFollowing: false,
      requireFavorited: true,
    );
    final favoriteCandidates = _collectCandidatesForSeeds(
      sections,
      favoriteSeeds,
      _HeroRecommendSource.favorite,
    );
    if (favoriteCandidates.isNotEmpty) {
      return (
        candidates: favoriteCandidates,
        source: _HeroRecommendSource.favorite,
      );
    }

    final historySeeds = _validHistorySeeds();
    final historyCandidates = _collectCandidatesForSeeds(
      sections,
      historySeeds,
      _HeroRecommendSource.history,
    );
    if (historyCandidates.isNotEmpty) {
      return (
        candidates: historyCandidates,
        source: _HeroRecommendSource.history,
      );
    }

    final now = _now();
    final fallbackCandidates = <_HeroCandidate>[];
    final seenIds = <String>{};
    for (final entry in sections) {
      if (isUpcomingHomeSection(entry.section)) continue;
      final items = widget.itemsOf(entry.provider, entry.section.id);
      for (final item in items) {
        if (item.note?.trim() == '目录') continue;
        if (isUpcomingMediaItem(item, now: now)) continue;
        if (!seenIds.add(item.id)) continue;
        fallbackCandidates.add((
          item: item,
          sectionId: entry.section.id,
          sectionTitle: entry.section.title,
          source: _HeroRecommendSource.catalog,
        ));
      }
    }
    return (
      candidates: fallbackCandidates,
      source: _HeroRecommendSource.catalog,
    );
  }

  void _syncHeroQueue(
    List<_VisibleSectionEntry> sections, {
    bool resetQueue = false,
  }) {
    final pool = _collectHeroPool(sections);
    final candidates = pool.candidates;
    if (candidates.isEmpty) {
      _awaitingStep = false;
      _backdropAttemptsLeft = _kBackdropAttemptsPerStep;
      _heroQueue.clear();
      _heroQueueIds.clear();
      _heroQueueIndex = 0;
      _heroRecommendSource = _HeroRecommendSource.catalog;
      return;
    }

    if (resetQueue ||
        _heroQueue.isEmpty ||
        _heroRecommendSource != pool.source) {
      final previousHeadId = _heroQueueIndex < _heroQueue.length
          ? _heroQueue[_heroQueueIndex].item.id
          : null;
      _awaitingStep = false;
      _backdropAttemptsLeft = _kBackdropAttemptsPerStep;
      final shuffled = List<_HeroCandidate>.of(candidates)..shuffle(_random);
      if (resetQueue &&
          previousHeadId != null &&
          shuffled.length > 1 &&
          shuffled.first.item.id == previousHeadId) {
        final first = shuffled.removeAt(0);
        shuffled.add(first);
      }
      _heroQueue
        ..clear()
        ..addAll(shuffled);
      _heroQueueIds
        ..clear()
        ..addAll(shuffled.map((e) => e.item.id));
      _heroQueueIndex = 0;
      _heroRecommendSource = pool.source;
      return;
    }

    final latestById = <String, _HeroCandidate>{
      for (final c in candidates) c.item.id: c,
    };
    final currentHeroId = _heroQueueIndex < _heroQueue.length
        ? _heroQueue[_heroQueueIndex].item.id
        : null;

    final retained = <_HeroCandidate>[];
    for (final existing in _heroQueue) {
      final updated = latestById[existing.item.id];
      if (updated != null) {
        retained.add(updated);
      }
    }

    final newcomers = <_HeroCandidate>[];
    for (final c in candidates) {
      if (!_heroQueueIds.contains(c.item.id)) {
        newcomers.add(c);
      }
    }
    if (newcomers.isNotEmpty) {
      newcomers.shuffle(_random);
    }

    if (retained.isEmpty) {
      _awaitingStep = false;
      _backdropAttemptsLeft = _kBackdropAttemptsPerStep;
      final shuffled = List<_HeroCandidate>.of(candidates)..shuffle(_random);
      _heroQueue
        ..clear()
        ..addAll(shuffled);
      _heroQueueIds
        ..clear()
        ..addAll(shuffled.map((e) => e.item.id));
      _heroQueueIndex = 0;
      return;
    }

    final nextIndex = currentHeroId == null
        ? 0
        : retained.indexWhere((e) => e.item.id == currentHeroId);
    final clampedIndex = nextIndex < 0 ? 0 : nextIndex;

    if (newcomers.isNotEmpty) {
      // Merge incrementally loaded items into the remaining unplayed tail.
      final playedHead = retained.sublist(0, clampedIndex + 1);
      final unplayedTail = <_HeroCandidate>[
        ...retained.sublist(clampedIndex + 1),
        ...newcomers,
      ]..shuffle(_random);
      _heroQueue
        ..clear()
        ..addAll(playedHead)
        ..addAll(unplayedTail);
    } else {
      _heroQueue
        ..clear()
        ..addAll(retained);
    }
    _heroQueueIds
      ..clear()
      ..addAll(_heroQueue.map((e) => e.item.id));
    _heroQueueIndex = clampedIndex;
  }

  String? _extractCatalogSubjectId(MediaItem item) {
    final raw = item.id.trim();
    if (raw.isEmpty) return null;
    final idx = raw.indexOf(':');
    final provider = idx >= 0
        ? raw.substring(0, idx).trim().toLowerCase()
        : (item.provider?.trim().toLowerCase() ?? widget.currentSource.toLowerCase());
    final idPart = idx >= 0 ? raw.substring(idx + 1).trim() : raw;
    final manifest = widget.enabledSources
        .where((s) => s.id.trim().toLowerCase() == provider)
        .firstOrNull;
    final isCatalog =
        (manifest != null && isCatalogOnlyProvider(manifest)) ||
        CatalogOnlyProviderStore.contains(provider);
    if (!isCatalog) return null;
    if (!_kDigitsOnly.hasMatch(idPart)) return null;
    return idPart;
  }

  Future<T> _awaitBackdropStep<T>(
    Future<T> future,
    Duration timeout,
    T fallback,
  ) {
    final completer = Completer<T>();
    Timer? timer;
    late final VoidCallback cancel;
    void finish(T value) {
      timer?.cancel();
      _pendingBackdropCancels.remove(cancel);
      if (!completer.isCompleted) {
        completer.complete(value);
      }
    }

    cancel = () => finish(fallback);
    _pendingBackdropCancels.add(cancel);
    timer = Timer(timeout, cancel);
    future.then(
      finish,
      onError: (Object _, StackTrace __) => finish(fallback),
    );
    return completer.future;
  }

  Future<bool> _decodeBackdrop(
    BuildContext context,
    String url,
    int epoch,
  ) {
    final screenSize = MediaQuery.sizeOf(context);
    final renderObject = context.findRenderObject();
    final stageWidth =
        renderObject is RenderBox &&
            renderObject.hasSize &&
            renderObject.size.width > 0
        ? renderObject.size.width
        : screenSize.width;
    final heroHeight = _heroStageHeight(screenSize, isTv: _isTvMode);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final heroDecodeWidth = HomeCinemaView.quantizeHeroDecodeLogicalWidth(
      stageWidth,
      heroHeight,
      dpr,
    );
    final provider = coverImage(
      context,
      url: url,
      layoutWidth: heroDecodeWidth,
      preferHighRes: true,
    ).image;
    final stream = provider.resolve(createLocalImageConfiguration(context));
    final completer = Completer<bool>();
    Timer? timer;
    late final ImageStreamListener listener;
    late final VoidCallback cancel;
    var closed = false;

    void finish(bool result, {bool evict = false}) {
      if (closed) return;
      closed = true;
      timer?.cancel();
      _pendingBackdropCancels.remove(cancel);
      stream.removeListener(listener);
      if (evict) {
        unawaited(provider.evict());
      }
      if (!completer.isCompleted) {
        completer.complete(result);
      }
    }

    cancel = () => finish(false);
    listener = ImageStreamListener(
      (ImageInfo info, bool _) {
        final image = info.image;
        final isWide =
            image.height > 0 &&
            image.width > image.height &&
            image.width * 20 >= image.height * 27;
        info.dispose();
        final keep = isWide && mounted && epoch == _backdropEpoch;
        finish(keep, evict: !isWide);
      },
      onError: (Object _, StackTrace? __) {
        finish(false, evict: true);
      },
      reportErrors: false,
    );
    _pendingBackdropCancels.add(cancel);
    timer = Timer(_kBackdropDecodeTimeout, cancel);
    stream.addListener(listener);
    return completer.future;
  }

  void _prepareBackdrops() {
    if (widget.fetchHeroBackdrop == null || _heroQueue.isEmpty) return;
    final now = _now();
    final epoch = _backdropEpoch;
    var prepared = 0;
    for (var offset = 0; offset < _heroQueue.length; offset++) {
      if (prepared >= 3 ||
          _backdropInFlight.length >= 2 ||
          _backdropAttemptsLeft == 0) {
        break;
      }
      final index =
          (_heroQueueIndex + _heroTransitionDirection * offset) %
          _heroQueue.length;
      final item = _heroQueue[index].item;
      if (_HomeCinemaBackdropCache.contains(item.id) ||
          _backdropInFlight.contains(item.id)) {
        prepared++;
        continue;
      }
      if (_backdropRetryAt[item.id]?.isAfter(now) == true) continue;
      final subject = _extractCatalogSubjectId(item);
      if (subject == null) continue;
      prepared++;
      _backdropAttemptsLeft--;
      _backdropInFlight.add(item.id);
      unawaited(_prepareBackdrop(item.id, subject, epoch));
    }
  }

  Future<void> _prepareBackdrop(String id, String subject, int epoch) async {
    String? ready;
    try {
      final url = (await _awaitBackdropStep<String?>(
        Future<String?>.microtask(() => widget.fetchHeroBackdrop!(subject)),
        _kBackdropFetchTimeout,
        null,
      ))?.trim();
      if (mounted &&
          epoch == _backdropEpoch &&
          url != null &&
          url.isNotEmpty &&
          await _decodeBackdrop(context, url, epoch)) {
        ready = url;
      }
    } on Object {
      ready = null;
    } finally {
      if (epoch == _backdropEpoch) {
        _backdropInFlight.remove(id);
      }
    }
    if (!mounted || epoch != _backdropEpoch) return;
    if (_heroQueueIds.contains(id)) {
      if (ready == null) {
        _deferBackdrop(id);
      } else {
        _backdropRetryAt.remove(id);
        _HomeCinemaBackdropCache.put(id, ready);
        final active = _heroQueue[_heroQueueIndex % _heroQueue.length].item.id;
        final targetIndex = _heroQueue.indexWhere((e) => e.item.id == id);
        if (targetIndex >= 0 &&
            (active == id ||
                _awaitingStep ||
                !_HomeCinemaBackdropCache.contains(active))) {
          setState(() => _showHero(targetIndex));
        }
      }
    }
    _prepareBackdrops();
    if (_awaitingStep && _backdropInFlight.isEmpty) {
      _awaitingStep = false;
    }
  }

  void _deferBackdrop(String id) {
    _HomeCinemaBackdropCache.remove(id);
    _backdropRetryAt[id] = _now().add(_kBackdropRetryCooldown);
    _scheduleBackdropRetryTimer();
  }

  void _scheduleBackdropRetryTimer() {
    if (_rotateTimer != null || _backdropRetryTimer != null) return;
    if (_backdropRetryAt.isEmpty || _heroQueue.isEmpty) return;
    if (widget.fetchHeroBackdrop == null) return;
    final readyCount = _heroQueue
        .where((entry) => _HomeCinemaBackdropCache.contains(entry.item.id))
        .length;
    if (readyCount >= math.min(3, _heroQueue.length)) return;
    final now = _now();
    DateTime? earliest;
    for (final entry in _backdropRetryAt.entries) {
      if (!_heroQueueIds.contains(entry.key)) continue;
      if (!entry.value.isAfter(now)) continue;
      if (earliest == null || entry.value.isBefore(earliest)) {
        earliest = entry.value;
      }
    }
    if (earliest == null) return;
    final delay = earliest.difference(now) + const Duration(milliseconds: 50);
    final epoch = _backdropEpoch;
    _backdropRetryTimer = Timer(delay, () {
      _backdropRetryTimer = null;
      if (!mounted || epoch != _backdropEpoch) return;
      _backdropAttemptsLeft = _kBackdropAttemptsPerStep;
      _prepareBackdrops();
      _scheduleBackdropRetryTimer();
    });
  }

  void _onBackdropFailed(String id, String url) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _HomeCinemaBackdropCache.peek(id) != url) return;
      _deferBackdrop(id);
      _backdropAttemptsLeft = _kBackdropAttemptsPerStep;
      if (_heroQueue.isEmpty ||
          _heroQueue[_heroQueueIndex % _heroQueue.length].item.id != id) {
        return;
      }
      final next = _nextWideHero(_heroTransitionDirection);
      setState(() => _showHero(next ?? _heroQueueIndex));
    });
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

    final isCatalog =
        (manifest != null && isCatalogOnlyProvider(manifest)) ||
        CatalogOnlyProviderStore.contains(widget.currentSource);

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
    _rememberSectionCovers(sections);
    if (_heroQueue.isEmpty && sections.isNotEmpty) {
      _syncHeroQueue(sections, resetQueue: true);
      _syncRotateTimer();
    }
    final activeEntry = _heroQueue.isEmpty
        ? null
        : _heroQueue[_heroQueueIndex % _heroQueue.length];
    final activeHero = activeEntry?.item;

    if (activeHero != null) {
      _rememberItemCover(activeHero);
      _prepareBackdrops();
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
    final sectionHorizontal = Layout.isNarrow(
      Layout.bandFor(MediaQuery.sizeOf(context).width),
    )
        ? bandInset.left
        : bandInset.left + railPad;
    final sourceBadge = _resolveSourceBadge();
    final recommendLabel = activeEntry == null
        ? null
        : switch (activeEntry.source) {
            _HeroRecommendSource.following => '追更推荐 · ${activeEntry.sectionTitle}',
            _HeroRecommendSource.favorite => '收藏推荐 · ${activeEntry.sectionTitle}',
            _HeroRecommendSource.history => '观影推荐 · ${activeEntry.sectionTitle}',
            _HeroRecommendSource.catalog => activeEntry.sectionTitle,
          };

    final isTvMode = _isTvMode;
    final canSwitchSource =
        widget.onSelectSource != null && widget.enabledSources.length > 1;
    final slivers = <Widget>[
      if (activeHero != null)
        SliverToBoxAdapter(
          child: isTvMode
              ? ValueListenableBuilder<({MediaItem item, String sectionTitle})?>(
                  valueListenable: _tvFocusedPreview,
                  builder: (context, focusedPreview, _) {
                    final displayHero = focusedPreview?.item ?? activeHero;
                    final displayRecommendLabel = focusedPreview != null
                        ? '聚焦预览 · ${focusedPreview.sectionTitle}'
                        : recommendLabel;
                    final openDetail =
                        widget.onOpenHeroDetail ?? widget.onPickSourceAndPlay;
                    return _CinemaHeroStage(
                      key: const ValueKey('home-cinema-hero'),
                      sourceKey: widget.currentSource,
                      hero: displayHero,
                      backdropUrl: _HomeCinemaBackdropCache.get(displayHero.id),
                      onBackdropFailed: _onBackdropFailed,
                      sourceLabel: sourceBadge.label,
                      recommendLabel: displayRecommendLabel,
                      isCatalogRank: sourceBadge.isCatalogRank,
                      fromHistory: focusedPreview != null ||
                          activeEntry!.source != _HeroRecommendSource.catalog,
                      onTap: () => widget.onPickSourceAndPlay(displayHero),
                      onOpenDetail: () => openDetail(displayHero),
                      onSwitchSource: canSwitchSource ? _cycleNextSource : null,
                      isTvMode: true,
                      canNavigate: _heroQueue.length > 1,
                      onPrevious: () {
                        _tvFocusedPreview.value = null;
                        _stepHero(-1);
                      },
                      onNext: () {
                        _tvFocusedPreview.value = null;
                        _stepHero(1);
                      },
                      transitionDirection: _heroTransitionDirection,
                      rotateInterval: widget.autoRotateInterval,
                      rotateStartedAt: _rotateStartedAt,
                      rotateEpoch: _rotateEpoch,
                      onHoverChanged: _setHeroHovered,
                    );
                  },
                )
              : _CinemaHeroStage(
                  key: const ValueKey('home-cinema-hero'),
                  sourceKey: widget.currentSource,
                  hero: activeHero,
                  backdropUrl: _HomeCinemaBackdropCache.get(activeHero.id),
                  onBackdropFailed: _onBackdropFailed,
                  sourceLabel: sourceBadge.label,
                  recommendLabel: recommendLabel,
                  isCatalogRank: sourceBadge.isCatalogRank,
                  fromHistory:
                      activeEntry!.source != _HeroRecommendSource.catalog,
                  onTap: () => widget.onPickSourceAndPlay(activeHero),
                  canNavigate: _heroQueue.length > 1,
                  onPrevious: () => _stepHero(-1),
                  onNext: () => _stepHero(1),
                  transitionDirection: _heroTransitionDirection,
                  rotateInterval: widget.autoRotateInterval,
                  rotateStartedAt: _rotateStartedAt,
                  rotateEpoch: _rotateEpoch,
                  onHoverChanged: _setHeroHovered,
                ),
        ),
      SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            bandInset.left,
            activeHero == null ? MediaQuery.paddingOf(context).top + Sp.x4 : Sp.x3,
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
                    isTvMode: isTvMode,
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
                isTvMode: isTvMode,
                onTap: widget.refreshing
                    ? null
                    : () => unawaited(widget.onRefresh()),
              ),
              if (widget.onSelectSource != null &&
                  widget.enabledSources.length > 1) ...[
                const SizedBox(width: Sp.x2),
                _CinemaSourceSwitchButton(
                  key: const ValueKey('home-cinema-source-switch'),
                  sources: widget.enabledSources,
                  currentSource: widget.currentSource,
                  currentLabel: sourceBadge.label,
                  onSelect: widget.onSelectSource!,
                ),
              ],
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
          horizontalPadding: sectionHorizontal,
        )
      else if (sections.isNotEmpty)
        SliverList(
          delegate: SliverChildBuilderDelegate(
            (context, index) {
              final entry = sections[index];
              final items = _visibleItemsOf(entry.provider, entry.section.id);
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
                      isTvMode: isTvMode,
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
                      provider: entry.provider,
                      sectionId: entry.section.id,
                      sectionTitle: entry.section.title,
                      items: items,
                      loading: loadingSection,
                      horizontalPadding: sectionHorizontal,
                      isTv: widget.isTv,
                      isTvMode: isTvMode,
                      onTapItem: widget.onPickSourceAndPlay,
                      onFocusItem: isTvMode
                          ? (item, focused) => _handleTvPosterFocusChanged(
                                item,
                                entry.section.title,
                                focused,
                              )
                          : null,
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

    final scrollView = ui.RefreshIndicator(
      onRefresh: widget.onRefresh,
      child: CustomScrollView(
        controller: widget.scrollController,
        slivers: slivers,
      ),
    );
    if (!isTvMode) return scrollView;
    final heroThreshold =
        _heroStageHeight(MediaQuery.sizeOf(context), isTv: true) * 0.65;
    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (notification.metrics.axis == Axis.vertical) {
          final scrolledOut = notification.metrics.pixels > heroThreshold;
          if (_tvHeroScrolledOut.value != scrolledOut) {
            _tvHeroScrolledOut.value = scrolledOut;
          }
        }
        return false;
      },
      child: Stack(
        children: [
          scrollView,
          Positioned(
            top: Sp.x3,
            left: bandInset.left,
            right: bandInset.right,
            child: IgnorePointer(
              child: ValueListenableBuilder<bool>(
                valueListenable: _tvHeroScrolledOut,
                builder: (context, scrolledOut, _) {
                  if (!scrolledOut) return const SizedBox.shrink();
                  return ValueListenableBuilder<
                      ({MediaItem item, String sectionTitle})?>(
                    valueListenable: _tvFocusedPreview,
                    builder: (context, preview, _) {
                      if (preview == null) return const SizedBox.shrink();
                      return _TvFocusPreviewBanner(
                        key: const ValueKey<String>(
                          'home-cinema-tv-focus-preview-bar',
                        ),
                        item: preview.item,
                        sectionTitle: preview.sectionTitle,
                      );
                    },
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildSingleCategorySlivers(
    BuildContext context, {
    required _VisibleSectionEntry entry,
    required double horizontalPadding,
  }) {
    final items = _visibleItemsOf(entry.provider, entry.section.id);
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
            isTvMode: _isTvMode,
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
              final frameInset = isNarrow ? 0.0 : _kCardFrameInset;
              final cardWidth = math.max(60.0, cellWidth - frameInset * 2);
              final cellHeight = PosterCard.heightOf(
                    context,
                    width: cardWidth,
                    hasSubtitle: true,
                  ) +
                  frameInset * 2 +
                  2;

              return SliverGrid(
                delegate: SliverChildBuilderDelegate(
                  (context, index) {
                    final item = items[index];
                    return _CinemaPosterTile(
                      key: ValueKey(
                        'home-cinema-poster-${entry.section.id}-${item.id}',
                      ),
                      provider: entry.provider,
                      item: item,
                      sectionTitle: entry.section.title,
                      width: cardWidth,
                      frameInset: frameInset,
                      isTvMode: _isTvMode,
                      onTap: () => widget.onPickSourceAndPlay(item),
                      onFocusChange: _isTvMode
                          ? (focused) => _handleTvPosterFocusChanged(
                                item,
                                entry.section.title,
                                focused,
                              )
                          : null,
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

class _CinemaHeroStage extends StatefulWidget {
  const _CinemaHeroStage({
    super.key,
    required this.sourceKey,
    required this.hero,
    this.backdropUrl,
    this.onBackdropFailed,
    required this.sourceLabel,
    this.recommendLabel,
    required this.isCatalogRank,
    required this.fromHistory,
    required this.onTap,
    this.onOpenDetail,
    this.onSwitchSource,
    this.isTvMode = false,
    required this.canNavigate,
    required this.onPrevious,
    required this.onNext,
    required this.transitionDirection,
    required this.rotateInterval,
    required this.rotateStartedAt,
    required this.rotateEpoch,
    this.onHoverChanged,
  });

  final String sourceKey;
  final MediaItem hero;
  final String? backdropUrl;
  final void Function(String id, String url)? onBackdropFailed;
  final String sourceLabel;
  final String? recommendLabel;
  final bool isCatalogRank;
  final bool fromHistory;
  final VoidCallback onTap;
  final VoidCallback? onOpenDetail;
  final VoidCallback? onSwitchSource;
  final bool isTvMode;
  final bool canNavigate;
  final VoidCallback onPrevious;
  final VoidCallback onNext;
  final int transitionDirection;
  final Duration rotateInterval;
  final DateTime rotateStartedAt;
  final int rotateEpoch;
  final ValueChanged<bool>? onHoverChanged;

  @override
  State<_CinemaHeroStage> createState() => _CinemaHeroStageState();
}

class _CinemaHeroStageState extends State<_CinemaHeroStage>
    with SingleTickerProviderStateMixin {
  bool _hovered = false;
  double _dragDeltaX = 0;
  late final AnimationController _hoverProgressController;
  final Set<String> _failedBackdropIds = <String>{};
  String? _lastLoadedBgUrl;
  bool _lastLoadedBgIsWide = false;

  @override
  void initState() {
    super.initState();
    _hoverProgressController = AnimationController(
      vsync: this,
      duration: widget.rotateInterval > Duration.zero
          ? widget.rotateInterval
          : _kDefaultHeroRotateInterval,
    );
  }

  @override
  void didUpdateWidget(covariant _CinemaHeroStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sourceKey != widget.sourceKey) {
      _failedBackdropIds.clear();
      _lastLoadedBgUrl = null;
      _lastLoadedBgIsWide = false;
    }
    if ((oldWidget.backdropUrl != widget.backdropUrl ||
            oldWidget.hero.id != widget.hero.id) &&
        widget.backdropUrl != null &&
        widget.backdropUrl!.trim().isNotEmpty) {
      _failedBackdropIds.remove(widget.hero.id);
    }
    if (_hovered &&
        (oldWidget.rotateEpoch != widget.rotateEpoch ||
            oldWidget.rotateInterval != widget.rotateInterval ||
            oldWidget.rotateStartedAt != widget.rotateStartedAt)) {
      _syncHoverProgress();
    }
  }

  void _recordLoadedBg(String url, {required bool isWide}) {
    final clean = url.trim();
    if (clean.isEmpty) return;
    if (_lastLoadedBgUrl == clean && _lastLoadedBgIsWide == isWide) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_lastLoadedBgUrl == clean && _lastLoadedBgIsWide == isWide) return;
      setState(() {
        _lastLoadedBgUrl = clean;
        _lastLoadedBgIsWide = isWide;
      });
    });
  }

  void _markBackdropFailed(String heroId, String failedUrl) {
    if (_failedBackdropIds.contains(heroId)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _failedBackdropIds.contains(heroId)) return;
      setState(() {
        _failedBackdropIds.add(heroId);
        if (_lastLoadedBgUrl == failedUrl) {
          _lastLoadedBgUrl = null;
          _lastLoadedBgIsWide = false;
        }
      });
    });
  }

  @override
  void dispose() {
    _hoverProgressController.dispose();
    super.dispose();
  }

  void _syncHoverProgress() {
    if (!_hovered || !widget.canNavigate || widget.rotateInterval <= Duration.zero) {
      _hoverProgressController.stop();
      return;
    }
    final totalMs = widget.rotateInterval.inMilliseconds;
    final elapsedMs = DateTime.now().difference(widget.rotateStartedAt).inMilliseconds;
    final initial = (elapsedMs / totalMs).clamp(0.0, 1.0);
    _hoverProgressController.duration = widget.rotateInterval;
    // Pause countdown progress bar in place while hovered; resume only after pointer exits.
    _hoverProgressController.stop();
    _hoverProgressController.value = initial;
  }

  void _setHovered(bool value) {
    if (_hovered == value) return;
    setState(() => _hovered = value);
    widget.onHoverChanged?.call(value);
    _syncHoverProgress();
  }

  Widget _heroSlideFadeTransition(
    Widget child,
    Animation<double> animation,
  ) {
    final curved = CurvedAnimation(
      parent: animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    final isIncoming =
        child.key == ValueKey('hero-cover:${widget.hero.id}') ||
        child.key == ValueKey('hero-meta:${widget.hero.id}') ||
        child.key == ValueKey('home-cinema-hero-side-poster:${widget.hero.id}');
    final beginDx = isIncoming ? 0.035 * widget.transitionDirection : 0.0;
    return FadeTransition(
      opacity: curved,
      child: SlideTransition(
        position: Tween<Offset>(
          begin: Offset(beginDx, 0),
          end: Offset.zero,
        ).animate(curved),
        child: child,
      ),
    );
  }

  void _handleHorizontalDragStart(DragStartDetails _) {
    _dragDeltaX = 0;
  }

  void _handleHorizontalDragUpdate(DragUpdateDetails details) {
    _dragDeltaX += details.delta.dx;
  }

  void _handleHorizontalDragEnd(DragEndDetails details) {
    if (!widget.canNavigate) {
      _dragDeltaX = 0;
      return;
    }
    final velocity = details.primaryVelocity ?? 0;
    if (velocity <= -180 || _dragDeltaX <= -48) {
      widget.onNext();
    } else if (velocity >= 180 || _dragDeltaX >= 48) {
      widget.onPrevious();
    }
    _dragDeltaX = 0;
  }

  List<String> _extraBadges() {
    final hero = widget.hero;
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

  String? _auxSubtitle(Set<String> shownPills) {
    final hero = widget.hero;
    final parts = <String>[];
    final cat = hero.category?.trim() ?? '';
    final note = hero.note?.trim() ?? '';
    if (cat.isNotEmpty && !shownPills.contains(cat)) {
      parts.add(cat);
    }
    if (note.isNotEmpty && note != cat && !shownPills.contains(note)) {
      parts.add(note);
    }
    if (parts.isEmpty) return null;
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final hero = widget.hero;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final isDark = colors.brightness == Brightness.dark;
    final screenSize = MediaQuery.sizeOf(context);
    final isNarrow = screenSize.width <= Layout.narrowBreakpoint;
    final topSafeInset = MediaQuery.paddingOf(context).top;
    final heroHeight = _heroStageHeight(screenSize, isTv: widget.isTvMode);
    final bg = theme.scaffoldBackgroundColor;
    final contentInset =
        Layout.horizontalInsetOf(context) + Layout.contentInsetOf(context);
    final coverUrl = hero.cover?.trim();
    final resolvedBackdrop = widget.backdropUrl?.trim();
    final hasWideBackdrop = resolvedBackdrop != null &&
        resolvedBackdrop.isNotEmpty &&
        !_failedBackdropIds.contains(hero.id);
    final extraBadges = _extraBadges();
    final recommendLabel = widget.recommendLabel?.trim();
    final shownPills = <String>{
      if (widget.sourceLabel.trim().isNotEmpty) widget.sourceLabel.trim(),
      if (recommendLabel != null && recommendLabel.isNotEmpty) recommendLabel,
      if (hero.year != null && hero.year!.trim().isNotEmpty) hero.year!.trim(),
      if (hero.note != null && hero.note!.trim().isNotEmpty) hero.note!.trim(),
      ...extraBadges,
    };
    final auxText = _auxSubtitle(shownPills);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => _setHovered(true),
      onExit: (_) => _setHovered(false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onHorizontalDragStart:
            widget.canNavigate ? _handleHorizontalDragStart : null,
        onHorizontalDragUpdate:
            widget.canNavigate ? _handleHorizontalDragUpdate : null,
        onHorizontalDragEnd:
            widget.canNavigate ? _handleHorizontalDragEnd : null,
        child: SizedBox(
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
                    .clamp(240.0, 390.0)
                    .toDouble();
                final sidePosterWidth = sidePosterHeight * (2 / 3);
                final dpr = MediaQuery.devicePixelRatioOf(context);
                final heroWideDecodeWidth =
                    HomeCinemaView.quantizeHeroDecodeLogicalWidth(
                      stageWidth,
                      heroHeight,
                      dpr,
                    );
                final heroBlurDecodeWidth = _heroBlurredDecodeLogicalWidth(dpr);
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    // Ambient gradient base prevents harsh blank flash while images load or fail.
                    _HeroFallbackBackdrop(
                      isDark: isDark,
                      primary: colors.primary,
                    ),
                    // Retain the last decoded hero visual underneath during transitions.
                    if (_lastLoadedBgUrl != null &&
                        _lastLoadedBgUrl != resolvedBackdrop &&
                        _lastLoadedBgUrl != coverUrl)
                      _lastLoadedBgIsWide
                          ? coverImage(
                              context,
                              url: _lastLoadedBgUrl!,
                              layoutWidth: heroWideDecodeWidth,
                              fit: BoxFit.cover,
                              alignment: _kWideHeroBackdropAlignment,
                              preferHighRes: true,
                              errorBuilder: (_, __, ___) =>
                                  const SizedBox.shrink(),
                            )
                          : ImageFiltered(
                              imageFilter: ui_fx.ImageFilter.blur(
                                sigmaX: 28,
                                sigmaY: 28,
                              ),
                              child: Opacity(
                                opacity: isDark ? 0.46 : 0.34,
                                child: coverImage(
                                  context,
                                  url: _lastLoadedBgUrl!,
                                  layoutWidth: heroBlurDecodeWidth,
                                  fit: BoxFit.cover,
                                  alignment: _kPortraitHeroBackdropAlignment,
                                  errorBuilder: (_, __, ___) =>
                                      const SizedBox.shrink(),
                                ),
                              ),
                            ),
                    AnimatedSwitcher(
                      duration: _kHeroTransitionDuration,
                      transitionBuilder: _heroSlideFadeTransition,
                      layoutBuilder: (currentChild, previousChildren) => Stack(
                        fit: StackFit.expand,
                        children: [
                          ...previousChildren,
                          if (currentChild != null) currentChild,
                        ],
                      ),
                      child: SizedBox.expand(
                        key: ValueKey('hero-cover:${hero.id}'),
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            if (coverUrl != null && coverUrl.isNotEmpty)
                              ImageFiltered(
                                imageFilter: ui_fx.ImageFilter.blur(
                                  sigmaX: 28,
                                  sigmaY: 28,
                                ),
                                child: Opacity(
                                  opacity: isDark ? 0.46 : 0.34,
                                  child: coverImage(
                                    context,
                                    url: coverUrl,
                                    layoutWidth: heroBlurDecodeWidth,
                                    fit: BoxFit.cover,
                                    alignment: _kPortraitHeroBackdropAlignment,
                                    frameBuilder: (
                                      context,
                                      child,
                                      frame,
                                      wasSynchronouslyLoaded,
                                    ) {
                                      if (wasSynchronouslyLoaded ||
                                          frame != null) {
                                        _recordLoadedBg(
                                          coverUrl,
                                          isWide: false,
                                        );
                                      }
                                      return child;
                                    },
                                    errorBuilder: (_, __, ___) =>
                                        const SizedBox.shrink(),
                                  ),
                                ),
                              ),
                            AnimatedOpacity(
                              opacity: hasWideBackdrop ? 1.0 : 0.0,
                              duration: const Duration(milliseconds: 320),
                              curve: Curves.easeOut,
                              child: hasWideBackdrop
                                  ? coverImage(
                                      context,
                                      url: resolvedBackdrop,
                                      layoutWidth: heroWideDecodeWidth,
                                      fit: BoxFit.cover,
                                      alignment: _kWideHeroBackdropAlignment,
                                      preferHighRes: true,
                                      frameBuilder: (
                                        context,
                                        child,
                                        frame,
                                        wasSynchronouslyLoaded,
                                      ) {
                                        if (wasSynchronouslyLoaded ||
                                            frame != null) {
                                          _recordLoadedBg(
                                            resolvedBackdrop,
                                            isWide: true,
                                          );
                                        }
                                        return child;
                                      },
                                      errorBuilder: (_, __, ___) {
                                        _markBackdropFailed(
                                          hero.id,
                                          resolvedBackdrop,
                                        );
                                        widget.onBackdropFailed?.call(
                                          hero.id,
                                          resolvedBackdrop,
                                        );
                                        return const SizedBox.shrink();
                                      },
                                    )
                                  : const SizedBox.shrink(),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (topSafeInset > 0 && Device.isTouchOnly)
                      Positioned.fill(
                        child: IgnorePointer(
                          child: SystemBarRegion(
                            brightness: Brightness.dark,
                            navigationBrightness: colors.brightness,
                            child: Align(
                              alignment: Alignment.topCenter,
                              child: SizedBox(
                                width: double.infinity,
                                height: topSafeInset * 2,
                                child: const DecoratedBox(
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: Alignment.topCenter,
                                      end: Alignment.bottomCenter,
                                      colors: [Color(0x99000000), Colors.transparent],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    // Subtle hover highlight to reinforce full-stage clickability.
                    AnimatedOpacity(
                      opacity: _hovered ? 1.0 : 0.0,
                      duration: Motion.fast,
                      child: ColoredBox(
                        color: (isDark ? Colors.white : Colors.black)
                            .withValues(alpha: 0.04),
                      ),
                    ),
                    // Full-stage bottom-left radial scrim eliminates rectangular clip seams.
                    Positioned.fill(
                      key: const ValueKey('home-cinema-hero-left-scrim'),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: RadialGradient(
                            center: const Alignment(-0.88, 0.96),
                            radius: isDark ? 1.05 : 0.88,
                            stops: const [0.0, 0.38, 0.70, 1.0],
                            colors: isDark
                                ? [
                                    bg.withValues(
                                      alpha: hasWideBackdrop ? 0.68 : 0.74,
                                    ),
                                    bg.withValues(
                                      alpha: hasWideBackdrop ? 0.34 : 0.40,
                                    ),
                                    bg.withValues(alpha: 0.08),
                                    bg.withValues(alpha: 0.0),
                                  ]
                                : [
                                    bg.withValues(
                                      alpha: hasWideBackdrop ? 0.46 : 0.54,
                                    ),
                                    bg.withValues(
                                      alpha: hasWideBackdrop ? 0.22 : 0.28,
                                    ),
                                    bg.withValues(alpha: 0.05),
                                    bg.withValues(alpha: 0.0),
                                  ],
                          ),
                        ),
                      ),
                    ),
                    // Smooth 5-stop bottom seam scrim fusing the hero edge into the page background.
                    Positioned(
                      key: const ValueKey('home-cinema-hero-bottom-scrim'),
                      left: 0,
                      right: 0,
                      bottom: 0,
                      height: heroHeight * (isDark ? 0.36 : 0.32),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            stops: const [0.0, 0.26, 0.56, 0.82, 1.0],
                            colors: isDark
                                ? [
                                    bg.withValues(alpha: 0.0),
                                    bg.withValues(alpha: 0.10),
                                    bg.withValues(alpha: 0.38),
                                    bg.withValues(alpha: 0.82),
                                    bg,
                                  ]
                                : [
                                    bg.withValues(alpha: 0.0),
                                    bg.withValues(alpha: 0.06),
                                    bg.withValues(alpha: 0.26),
                                    bg.withValues(alpha: 0.72),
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
                                constraints:
                                    const BoxConstraints(maxWidth: 620),
                                child: AnimatedSwitcher(
                                  duration: _kHeroTransitionDuration,
                                  transitionBuilder: _heroSlideFadeTransition,
                                  layoutBuilder: (currentChild, previousChildren) =>
                                      Stack(
                                    alignment: Alignment.bottomLeft,
                                    children: [
                                      ...previousChildren,
                                      if (currentChild != null) currentChild,
                                    ],
                                  ),
                                  child: Column(
                                    key: ValueKey('hero-meta:${hero.id}'),
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Wrap(
                                        spacing: Sp.x2,
                                        runSpacing: Sp.x1,
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        children: [
                                          if (widget.sourceLabel.isNotEmpty)
                                            _HeroMetaPill(
                                              text: widget.sourceLabel,
                                              accent: widget.isCatalogRank,
                                              primaryHighlight:
                                                  !widget.isCatalogRank,
                                            ),
                                          if (recommendLabel != null &&
                                              recommendLabel.isNotEmpty)
                                            _HeroMetaPill(
                                              key: const ValueKey(
                                                'home-cinema-hero-recommend-label',
                                              ),
                                              text: recommendLabel,
                                              primaryHighlight:
                                                  widget.fromHistory,
                                            ),
                                          if (hero.year != null &&
                                              hero.year!.trim().isNotEmpty)
                                            _HeroMetaPill(
                                              text: hero.year!.trim(),
                                            ),
                                          if (hero.note != null &&
                                              hero.note!.trim().isNotEmpty)
                                            _HeroMetaPill(
                                              text: hero.note!.trim(),
                                            ),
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
                                          shadows: isDark
                                              ? [
                                                  Shadow(
                                                    color: Colors.black
                                                        .withValues(alpha: 0.45),
                                                    blurRadius: 10,
                                                  ),
                                                ]
                                              : [
                                                  Shadow(
                                                    color: bg.withValues(
                                                      alpha: 0.88,
                                                    ),
                                                    blurRadius: 12,
                                                  ),
                                                  Shadow(
                                                    color: bg.withValues(
                                                      alpha: 0.56,
                                                    ),
                                                    blurRadius: 4,
                                                  ),
                                                ],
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
                                            shadows: isDark
                                                ? [
                                                    Shadow(
                                                      color: Colors.black
                                                          .withValues(
                                                            alpha: 0.40,
                                                          ),
                                                      blurRadius: 8,
                                                    ),
                                                  ]
                                                : [
                                                    Shadow(
                                                      color: bg.withValues(
                                                        alpha: 0.85,
                                                      ),
                                                      blurRadius: 10,
                                                    ),
                                                  ],
                                          ),
                                        ),
                                      ],
                                      if (widget.isTvMode) ...[
                                        const SizedBox(height: Sp.x4),
                                        _TvHeroActionBar(
                                          onPlay: widget.onTap,
                                          onOpenDetail:
                                              widget.onOpenDetail ?? widget.onTap,
                                          onSwitchSource: widget.onSwitchSource,
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                          if (showSidePoster) ...[
                            const SizedBox(width: Sp.x6),
                            AnimatedSwitcher(
                              duration: _kHeroTransitionDuration,
                              transitionBuilder: _heroSlideFadeTransition,
                              child: _HeroSidePoster(
                                key: ValueKey(
                                  'home-cinema-hero-side-poster:${hero.id}',
                                ),
                                url: coverUrl,
                                width: sidePosterWidth,
                                height: sidePosterHeight,
                                isDark: isDark,
                                borderColor: colors.outlineVariant.withValues(
                                  alpha: isDark ? 0.55 : 0.70,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (widget.canNavigate)
                      Positioned(
                        right: contentInset.right,
                        bottom: Sp.x4,
                        child: IgnorePointer(
                          ignoring: !_hovered,
                          child: AnimatedOpacity(
                            key: const ValueKey('home-cinema-hero-hover-controls'),
                            opacity: _hovered ? 1.0 : 0.0,
                            duration: const Duration(milliseconds: 180),
                            curve: Curves.easeOut,
                            child: _HeroHoverControls(
                              isDark: isDark,
                              progressListenable: _hoverProgressController,
                              onPrevious: widget.onPrevious,
                              onNext: widget.onNext,
                            ),
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _HeroSidePoster extends StatefulWidget {
  const _HeroSidePoster({
    super.key,
    required this.url,
    required this.width,
    required this.height,
    required this.isDark,
    required this.borderColor,
  });

  final String url;
  final double width;
  final double height;
  final bool isDark;
  final Color borderColor;

  @override
  State<_HeroSidePoster> createState() => _HeroSidePosterState();
}

class _HeroSidePosterState extends State<_HeroSidePoster> {
  bool _loaded = false;
  bool _failed = false;

  @override
  void didUpdateWidget(covariant _HeroSidePoster oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _loaded = false;
      _failed = false;
    }
  }

  void _markLoaded() {
    if (_loaded) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _loaded) return;
      setState(() => _loaded = true);
    });
  }

  void _markFailed() {
    if (_failed) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _failed) return;
      setState(() {
        _failed = true;
        _loaded = false;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) return const SizedBox.shrink();
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final decodeHeight = _quantizeHeroSidePosterLogicalHeight(
      widget.height,
      dpr,
    );
    final decodeWidth = decodeHeight * (2.0 / 3.0);
    return AnimatedOpacity(
      opacity: _loaded ? 1.0 : 0.0,
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOut,
      child: Container(
        width: widget.width,
        height: widget.height,
        decoration: _loaded
            ? BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: widget.borderColor),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(
                      alpha: widget.isDark ? 0.45 : 0.20,
                    ),
                    blurRadius: 20,
                    offset: const Offset(0, 8),
                  ),
                ],
              )
            : null,
        clipBehavior: _loaded ? Clip.antiAlias : Clip.none,
        child: coverImage(
          context,
          url: widget.url,
          layoutWidth: decodeWidth,
          layoutHeight: decodeHeight,
          fit: BoxFit.cover,
          frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
            if (wasSynchronouslyLoaded || frame != null) {
              if (wasSynchronouslyLoaded && !_loaded) {
                _loaded = true;
              } else {
                _markLoaded();
              }
            }
            return child;
          },
          errorBuilder: (_, __, ___) {
            _markFailed();
            return const SizedBox.shrink();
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
    super.key,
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
      bg = isDark
          ? const Color(0xFFD97706).withValues(alpha: 0.22)
          : Color.alphaBlend(
              const Color(0xFFD97706).withValues(alpha: 0.14),
              const Color(0xFFFFFFFF).withValues(alpha: 0.88),
            );
      fg = isDark ? const Color(0xFFFBBF24) : const Color(0xFFB45309);
      border = const Color(0xFFD97706).withValues(alpha: 0.34);
    } else if (primaryHighlight) {
      bg = isDark
          ? colors.primary.withValues(alpha: 0.22)
          : Color.alphaBlend(
              colors.primary.withValues(alpha: 0.12),
              const Color(0xFFFFFFFF).withValues(alpha: 0.88),
            );
      fg = isDark ? const Color(0xFF9DBFFF) : colors.primary;
      border = colors.primary.withValues(alpha: 0.34);
    } else {
      bg = (isDark ? const Color(0xFF1C1D21) : const Color(0xFFFFFFFF))
          .withValues(alpha: isDark ? 0.78 : 0.88);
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

class _TvFocusPreviewBanner extends StatelessWidget {
  const _TvFocusPreviewBanner({
    super.key,
    required this.item,
    required this.sectionTitle,
  });

  final MediaItem item;
  final String sectionTitle;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark = colors.brightness == Brightness.dark;
    final metaParts = <String>[
      sectionTitle,
      if (item.year != null && item.year!.trim().isNotEmpty) item.year!.trim(),
      if (item.category != null && item.category!.trim().isNotEmpty)
        item.category!.trim(),
      if (item.note != null && item.note!.trim().isNotEmpty) item.note!.trim(),
      ...item.badges.map((b) => b.trim()).where((b) => b.isNotEmpty).take(2),
    ];
    final seen = <String>{};
    final dedupMeta = <String>[
      for (final part in metaParts)
        if (seen.add(part)) part,
    ];
    return AnimatedSwitcher(
      duration: Motion.fast,
      child: Container(
        key: ValueKey<String>('tv-preview-banner-${item.id}'),
        padding: const EdgeInsets.symmetric(
          horizontal: Sp.x4,
          vertical: Sp.x3,
        ),
        decoration: BoxDecoration(
          color: (isDark ? const Color(0xFF14161D) : const Color(0xFFFFFFFF))
              .withValues(alpha: isDark ? 0.90 : 0.94),
          borderRadius: Radii.rMd,
          border: Border.all(
            color: colors.primary.withValues(alpha: 0.45),
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: isDark ? 0.42 : 0.14),
              blurRadius: 16,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(
                horizontal: Sp.x2,
                vertical: 3,
              ),
              decoration: BoxDecoration(
                color: colors.primary.withValues(alpha: 0.18),
                borderRadius: Radii.rFull,
              ),
              child: Text(
                '聚焦预览',
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  fontWeight: FontWeights.semibold,
                  color: colors.primary,
                ),
              ),
            ),
            const SizedBox(width: Sp.x3),
            Expanded(
              child: Text(
                item.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: FontSizes.base,
                  fontWeight: FontWeights.semibold,
                  color: colors.onSurface,
                ),
              ),
            ),
            if (dedupMeta.isNotEmpty) ...[
              const SizedBox(width: Sp.x3),
              Flexible(
                child: Text(
                  dedupMeta.join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: FontSizes.cap,
                    color: colors.onSurfaceVariant,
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

class _TvHeroActionBar extends StatelessWidget {
  const _TvHeroActionBar({
    required this.onPlay,
    required this.onOpenDetail,
    this.onSwitchSource,
  });

  final VoidCallback onPlay;
  final VoidCallback onOpenDetail;
  final VoidCallback? onSwitchSource;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      key: const ValueKey<String>('home-cinema-tv-hero-actions'),
      spacing: Sp.x3,
      runSpacing: Sp.x2,
      children: [
        TvFocusSurface(
          key: const ValueKey<String>('home-cinema-tv-hero-play'),
          autofocus: true,
          borderRadius: Radii.rSm,
          excludeChildFocus: true,
          onActivate: onPlay,
          child: ui.FilledButton.icon(
            onPressed: onPlay,
            icon: const Icon(AppIcons.play_arrow_rounded, size: 18),
            label: const Text('立即播放'),
          ),
        ),
        TvFocusSurface(
          key: const ValueKey<String>('home-cinema-tv-hero-detail'),
          borderRadius: Radii.rSm,
          excludeChildFocus: true,
          onActivate: onOpenDetail,
          child: ui.OutlinedButton.icon(
            onPressed: onOpenDetail,
            icon: const Icon(AppIcons.info_outline, size: 18),
            label: const Text('查看详情'),
          ),
        ),
        if (onSwitchSource != null)
          TvFocusSurface(
            key: const ValueKey<String>('home-cinema-tv-hero-switch-source'),
            borderRadius: Radii.rSm,
            excludeChildFocus: true,
            onActivate: onSwitchSource,
            child: ui.OutlinedButton.icon(
              onPressed: onSwitchSource,
              icon: const Icon(AppIcons.swap_horiz, size: 18),
              label: const Text('换源'),
            ),
          ),
      ],
    );
  }
}

class _CinemaRefreshButton extends StatelessWidget {
  const _CinemaRefreshButton({
    super.key,
    required this.refreshing,
    required this.onTap,
    this.isTvMode = false,
  });

  final bool refreshing;
  final VoidCallback? onTap;
  final bool isTvMode;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark = colors.brightness == Brightness.dark;
    final bg = (isDark ? const Color(0xFF1C1D21) : const Color(0xFFFFFFFF))
        .withValues(alpha: isDark ? 0.72 : 0.86);

    final button = SizedBox(
      width: 36,
      height: 36,
      child: Material(
        color: bg,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          canRequestFocus: !isTvMode,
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
    );

    if (!isTvMode) {
      return ui.Tooltip(message: '刷新', child: button);
    }

    return ui.Tooltip(
      message: '刷新',
      child: TvFocusSurface(
        borderRadius: Radii.rFull,
        focusScale: 1.08,
        excludeChildFocus: true,
        enabled: onTap != null,
        onActivate: onTap,
        child: button,
      ),
    );
  }
}

class _CinemaSourceSwitchButton extends StatelessWidget {
  const _CinemaSourceSwitchButton({
    super.key,
    required this.sources,
    required this.currentSource,
    required this.currentLabel,
    required this.onSelect,
  });

  final List<ProviderManifest> sources;
  final String currentSource;
  final String currentLabel;
  final ValueChanged<String> onSelect;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return AppMenuButton<String>(
      tooltip: '切换首页推荐源：$currentLabel',
      icon: AppIcons.swap_horiz,
      iconSize: 18,
      showFocusBorder: Device.isTv,
      subtleCircle: true,
      items: [
        for (final source in sources)
          AppMenuItem<String>(
            value: source.id,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 18,
                  child: source.id == currentSource
                      ? Icon(AppIcons.check, size: 15, color: colors.primary)
                      : null,
                ),
                const SizedBox(width: Sp.x1),
                Flexible(
                  child: Text(
                    formatProviderDisplayName(
                      source.name,
                      providerId: source.id,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: FontSizes.sm,
                      fontWeight: source.id == currentSource
                          ? FontWeights.semibold
                          : FontWeights.regular,
                      color: source.id == currentSource
                          ? colors.primary
                          : colors.onSurface,
                      letterSpacing: 0,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
      onSelected: onSelect,
    );
  }
}

class _HeroHoverControls extends StatelessWidget {
  const _HeroHoverControls({
    required this.isDark,
    required this.progressListenable,
    required this.onPrevious,
    required this.onNext,
  });

  final bool isDark;
  final Animation<double> progressListenable;
  final VoidCallback onPrevious;
  final VoidCallback onNext;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final surface = (isDark ? const Color(0xFF121318) : const Color(0xFFFFFFFF))
        .withValues(alpha: isDark ? 0.62 : 0.82);
    final trackColor = (isDark ? Colors.white : Colors.black)
        .withValues(alpha: isDark ? 0.22 : 0.14);
    final fillColor =
        isDark ? Colors.white.withValues(alpha: 0.90) : colors.primary;
    final iconColor = colors.onSurface;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 72,
            height: 3,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: AnimatedBuilder(
                animation: progressListenable,
                builder: (context, _) {
                  final value = progressListenable.value.clamp(0.0, 1.0);
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      ColoredBox(color: trackColor),
                      FractionallySizedBox(
                        alignment: Alignment.centerLeft,
                        widthFactor: value,
                        child: ColoredBox(color: fillColor),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
          const SizedBox(width: 8),
          _HeroStepButton(
            key: const ValueKey('home-cinema-hero-prev'),
            tooltip: '上一部',
            icon: AppIcons.chevron_left,
            color: iconColor,
            onTap: onPrevious,
          ),
          const SizedBox(width: 2),
          _HeroStepButton(
            key: const ValueKey('home-cinema-hero-next'),
            tooltip: '下一部',
            icon: AppIcons.chevron_right,
            color: iconColor,
            onTap: onNext,
          ),
        ],
      ),
    );
  }
}

class _HeroStepButton extends StatelessWidget {
  const _HeroStepButton({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.color,
    required this.onTap,
  });

  final String tooltip;
  final IconData icon;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ui.Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.transparent,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          customBorder: const CircleBorder(),
          child: SizedBox(
            width: 26,
            height: 26,
            child: Center(
              child: Icon(icon, size: 17, color: color),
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
    this.isTvMode = false,
  });

  final double horizontalPadding;
  final List<_VisibleSectionEntry> sections;
  final String selectedId;
  final ValueChanged<String> onSelect;
  final bool isTvMode;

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
              isTvMode: isTvMode,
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
    this.isTvMode = false,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;
  final bool isTvMode;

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

    final chip = Material(
      color: Colors.transparent,
      borderRadius: Radii.rFull,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        canRequestFocus: !isTvMode,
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

    if (!isTvMode) return chip;
    return TvFocusSurface(
      borderRadius: Radii.rFull,
      scaleOnFocus: false,
      excludeChildFocus: true,
      onActivate: onTap,
      child: chip,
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
    this.isTvMode = false,
  });

  final String provider;
  final Section section;
  final int itemCount;
  final double horizontalPadding;
  final VoidCallback? onBrowse;
  final bool isTvMode;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;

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
            Builder(
              builder: (_) {
                final browseButton = Material(
                  key: ValueKey('home-cinema-browse-${section.id}'),
                  color: Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    canRequestFocus: !isTvMode,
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
                );
                if (!isTvMode) return browseButton;
                return TvFocusSurface(
                  borderRadius: BorderRadius.circular(6),
                  scaleOnFocus: false,
                  excludeChildFocus: true,
                  onActivate: onBrowse,
                  child: browseButton,
                );
              },
            ),
          ],
        ],
      ),
    );
  }
}

class _CinemaPosterRail extends StatelessWidget {
  const _CinemaPosterRail({
    required this.provider,
    required this.sectionId,
    required this.sectionTitle,
    required this.items,
    required this.loading,
    required this.horizontalPadding,
    required this.isTv,
    required this.onTapItem,
    this.isTvMode = false,
    this.onFocusItem,
  });

  final String provider;
  final String sectionId;
  final String sectionTitle;
  final List<MediaItem> items;
  final bool loading;
  final double horizontalPadding;
  final bool isTv;
  final ValueChanged<MediaItem> onTapItem;
  final bool isTvMode;
  final void Function(MediaItem item, bool focused)? onFocusItem;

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

    final tvActive = isTv || isTvMode || Device.isTv;
    if (tvActive) {
      final railHeight = PosterCard.heightOf(context, hasSubtitle: true) +
          _kCardFrameInset * 2 +
          Sp.x1 * 2;

      return SizedBox(
        height: railHeight,
        child: SourinHorizontalRail(
          child: ListView.separated(
            clipBehavior: Clip.antiAlias,
            scrollDirection: Axis.horizontal,
            padding: EdgeInsets.symmetric(
              horizontal: horizontalPadding,
              vertical: Sp.x1,
            ),
            itemCount: items.length,
            separatorBuilder: (_, __) => const SizedBox(width: Sp.x3),
            itemBuilder: (context, index) {
              final item = items[index];
              return _CinemaPosterTile(
                key: ValueKey('home-cinema-poster-$sectionId-${item.id}'),
                provider: provider,
                item: item,
                sectionTitle: sectionTitle,
                isTvMode: tvActive,
                onTap: () => onTapItem(item),
                onFocusChange: onFocusItem == null
                    ? null
                    : (focused) => onFocusItem!(item, focused),
              );
            },
          ),
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: horizontalPadding,
        vertical: Sp.x1,
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final available = constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : (MediaQuery.sizeOf(context).width - horizontalPadding * 2);
          final band = Layout.bandFor(MediaQuery.sizeOf(context).width);
          final isNarrow = Layout.isNarrow(band);
          final gap = Layout.gapFor(band);
          final minCell = isNarrow ? Layout.minCellNarrow : Layout.minCellWide;
          final rawCols = ((available + gap) / (minCell + gap)).floor();
          final columns = rawCols.clamp(Layout.minColumns, Layout.maxColumns);
          final cellWidth = math.max(
            60.0,
            (available - gap * (columns - 1)) / columns,
          );
          final frameInset = isNarrow ? 0.0 : _kCardFrameInset;
          final cardWidth = math.max(60.0, cellWidth - frameInset * 2);
          final maxRows = isNarrow ? 3 : 2;
          final visibleCount = math.min(items.length, columns * maxRows);
          final rowCount = (visibleCount + columns - 1) ~/ columns;
          final mainAxisGap = isNarrow ? Sp.x3 : Sp.x4;

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var row = 0; row < rowCount; row++) ...[
                if (row > 0) SizedBox(height: mainAxisGap),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (var col = 0; col < columns; col++) ...[
                      if (col > 0) SizedBox(width: gap),
                      Expanded(
                        child: row * columns + col < visibleCount
                            ? _CinemaPosterTile(
                                key: ValueKey(
                                  'home-cinema-poster-$sectionId-${items[row * columns + col].id}',
                                ),
                                provider: provider,
                                item: items[row * columns + col],
                                sectionTitle: sectionTitle,
                                width: cardWidth,
                                frameInset: frameInset,
                                onTap: () =>
                                    onTapItem(items[row * columns + col]),
                              )
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ],
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _CinemaPosterTile extends StatelessWidget {
  const _CinemaPosterTile({
    super.key,
    required this.provider,
    required this.item,
    this.sectionTitle,
    required this.onTap,
    this.width,
    this.frameInset = _kCardFrameInset,
    this.isTvMode = false,
    this.onFocusChange,
  });

  final String provider;
  final MediaItem item;
  final String? sectionTitle;
  final VoidCallback onTap;
  final double? width;
  final double frameInset;
  final bool isTvMode;
  final ValueChanged<bool>? onFocusChange;

  @override
  Widget build(BuildContext context) {
    final cover = item.cover?.trim() ?? '';
    if (cover.isNotEmpty) {
      final rawId = item.id.trim();
      final colon = rawId.indexOf(':');
      final effectiveProvider = colon > 0
          ? rawId.substring(0, colon).trim()
          : (item.provider?.trim().isNotEmpty == true
                ? item.provider!.trim()
                : provider.trim());
      final nativeId = colon > 0 ? rawId.substring(colon + 1).trim() : rawId;
      WorkCoverCache.remember(
        provider: effectiveProvider,
        id: nativeId,
        title: item.title,
        cover: cover,
      );
    }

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

    final card = PosterCard(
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
    );
    if (!isTvMode) {
      if (frameInset <= 0) return card;
      return Padding(
        padding: EdgeInsets.all(frameInset),
        child: card,
      );
    }

    return Padding(
      padding: EdgeInsets.all(frameInset > 0 ? frameInset : _kCardFrameInset),
      child: TvFocusSurface(
        borderRadius: Radii.rMd,
        excludeChildFocus: true,
        onActivate: onTap,
        onFocusChange: onFocusChange,
        child: card,
      ),
    );
  }
}

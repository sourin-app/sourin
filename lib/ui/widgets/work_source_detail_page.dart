import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as dart_ui;

import 'package:flutter/gestures.dart' show PointerScrollEvent, PointerDeviceKind;
import 'package:material_ui/material_ui.dart';

import '../../core/device.dart';
import '../../core/douban_autoplay_resolver.dart';
import '../../core/ffi.dart' show SourinCore;
import '../../core/progress_origin.dart' show kProgressLocalProvider;
import '../../core/provider_display.dart';
import '../../core/source_origin_display.dart';
import '../../core/sourin_api.dart';
import '../../core/title_match.dart';
import '../../core/ui_prefs.dart';
import '../../core/work_search_cache.dart';
import '../player/episode_line_selection.dart';
import '../../design/icons/app_icons.dart';
import '../detail_page.dart' show DetailSynopsis, episodeGridColumns;
import '../search_page.dart' show SearchContentKind, classifySearchEntryKind;
import '../tokens.dart';
import '../tv/tv_focus_surface.dart';
import 'cover_image.dart';
import 'line_quality_builder.dart';
import 'miuix_controls.dart' as ui;
import 'provider_name.dart';
import 'source_origin_badge.dart';

const String _kTvboxAggregateId = 'tvbox_agg';
const int _kTvEpisodeGroupSize = 20;

String? _aggregateChildOf(String id) {
  final i = id.indexOf(':');
  if (i < 0) return null;
  final rest = id.substring(i + 1);
  final j = rest.indexOf('::');
  if (j <= 0) return null;
  return rest.substring(0, j);
}

typedef WorkDetailSearchRunner = Future<void> Function(
  String keyword,
  bool Function(SearchStreamEvent ev) onEvent,
);

typedef SearchHit = ({
  String provider,
  String providerName,
  MediaItem item,
});

typedef WorkDetailFavoritesRunner = Future<List<Favorite>> Function();

typedef WorkDetailSetFavoriteRunner = Future<Favorite> Function(
  String provider,
  String id, {
  required bool on,
  String? title,
  String? cover,
  String? kind,
});

typedef WorkDetailSetFollowingRunner = Future<Favorite?> Function(
  String provider,
  String id, {
  required bool following,
  String? title,
  String? cover,
  String? kind,
});

typedef WorkDetailProviderNameRunner = Future<String> Function(String id);

class _DetailSourceCandidate {
  _DetailSourceCandidate({
    required this.key,
    required this.provider,
    required this.availabilityKey,
    required this.providerName,
    required this.mediaId,
    required this.rawItem,
    required this.title,
    required this.cover,
    required this.note,
    required this.year,
    required this.similarity,
    required this.arrivalOrder,
    required this.isPreferred,
  });

  final String key;
  final String provider;
  final String availabilityKey;
  final String providerName;
  final String mediaId;
  final MediaItem rawItem;
  final String title;
  final String? cover;
  final String? note;
  final String? year;
  final double similarity;
  final int arrivalOrder;
  final bool isPreferred;
  late final int episodeHint = extractEpisodeCountHint(rawItem);
  late final bool videoMusic = classifySearchEntryKind(
    provider: provider,
    sourceName: providerName,
    item: rawItem,
  ) == SearchContentKind.videoMusic;

  _DetailSourceCandidate copyWith({
    String? providerName,
    MediaItem? rawItem,
    String? title,
    String? cover,
    String? note,
    String? year,
    double? similarity,
  }) {
    return _DetailSourceCandidate(
      key: key,
      provider: provider,
      availabilityKey: availabilityKey,
      providerName: providerName ?? this.providerName,
      mediaId: mediaId,
      rawItem: rawItem ?? this.rawItem,
      title: title ?? this.title,
      cover: cover ?? this.cover,
      note: note ?? this.note,
      year: year ?? this.year,
      similarity: similarity ?? this.similarity,
      arrivalOrder: arrivalOrder,
      isPreferred: isPreferred,
    );
  }
}

class _LineOption {
  const _LineOption({
    required this.key,
    required this.label,
    this.sourceCode,
    this.flag,
    this.count = 0,
  });

  final String key;
  final String label;
  final String? sourceCode;
  final String? flag;
  final int count;

  String get lineCode => sourceCode ?? flag ?? '';
}

class WorkSourceDetailPage extends StatefulWidget {
  const WorkSourceDetailPage({
    super.key,
    required this.item,
    required this.onPlayEpisode,
    this.preferProvider,
    this.preferProviderName,
    this.initialHits = const <SearchHit>[],
    this.resolver = const DoubanAutoPlayResolver(),
    this.searchRunner,
    this.historyRunner,
    this.progressRunner,
    this.favoritesRunner,
    this.setFavoriteRunner,
    this.setFollowingRunner,
    this.providerNameRunner,
  });

  @visibleForTesting
  static WorkDetailSearchRunner? debugSearchRunner;

  @visibleForTesting
  static DoubanHistoryRunner? debugHistoryRunner;

  @visibleForTesting
  static DoubanProgressRunner? debugProgressRunner;

  @visibleForTesting
  static WorkDetailFavoritesRunner? debugFavoritesRunner;

  @visibleForTesting
  static WorkDetailSetFavoriteRunner? debugSetFavoriteRunner;

  @visibleForTesting
  static WorkDetailSetFollowingRunner? debugSetFollowingRunner;

  @visibleForTesting
  static WorkDetailProviderNameRunner? debugProviderNameRunner;

  @visibleForTesting
  static void debugResetRunners() {
    debugSearchRunner = null;
    debugHistoryRunner = null;
    debugProgressRunner = null;
    debugFavoritesRunner = null;
    debugSetFavoriteRunner = null;
    debugSetFollowingRunner = null;
    debugProviderNameRunner = null;
    // ignore: invalid_use_of_visible_for_testing_member
    WorkSearchCache.debugReset();
  }

  final MediaItem item;
  final void Function(DoubanAutoPlayMatch match) onPlayEpisode;
  final String? preferProvider;
  final String? preferProviderName;
  final List<SearchHit> initialHits;
  final DoubanAutoPlayResolver resolver;
  final WorkDetailSearchRunner? searchRunner;
  final DoubanHistoryRunner? historyRunner;
  final DoubanProgressRunner? progressRunner;
  final WorkDetailFavoritesRunner? favoritesRunner;
  final WorkDetailSetFavoriteRunner? setFavoriteRunner;
  final WorkDetailSetFollowingRunner? setFollowingRunner;
  final WorkDetailProviderNameRunner? providerNameRunner;

  @override
  State<WorkSourceDetailPage> createState() => _WorkSourceDetailPageState();
}

class _WorkSourceDetailPageState extends State<WorkSourceDetailPage> {
  final Map<String, _DetailSourceCandidate> _candidatesByKey =
      <String, _DetailSourceCandidate>{};
  final Map<String, MediaDetail> _detailCache = <String, MediaDetail>{};
  final _measuredEpisodes = <String, int>{};
  final _pendingDetails = <String, Future<MediaDetail?>>{};
  final _conflictingKeys = <String>{};
  final _pendingEpisodes = <(String, String), Future<List<Episode>>>{};
  final Map<String, List<Episode>> _episodesCache = <String, List<Episode>>{};
  final Map<String, String> _resolvedProviderNames = <String, String>{};
  final Set<String> _invalidatedKeys = <String>{};
  final ScrollController _sourcesScrollController = ScrollController();
  final FocusNode _primaryPlayFocusNode = FocusNode(
    debugLabel: 'work-detail-primary-play',
  );
  int? _manualEpisodeGroupIndex;

  List<String> _frozenCandidateOrder = <String>[];
  bool _orderFrozen = false;
  DateTime? _cachedSearchAt;
  bool _fromSearchCache = false;
  String? _activeSourceFingerprint;
  bool _autoBypassRetried = false;

  bool _searching = true;
  int _searchedSources = 0;
  int _arrivalCounter = 0;
  int _searchEpoch = 0;
  int _detailEpoch = 0;
  int _candidateEpoch = 0;
  int _preprobeEpoch = 0;
  bool _disposed = false;

  String? _selectedKey;
  bool _loadingDetail = false;
  String? _detailError;
  MediaDetail? _selectedDetail;
  List<_LineOption> _lines = const <_LineOption>[];
  String? _selectedLineKey;
  String? _manualLinePickedKey;
  bool _sessionLineOrderFrozen = false;
  LineQualitySnapshot? _latestLineQualitySnapshot;
  List<Episode> _episodes = const <Episode>[];
  Map<String, List<Episode>> _extraLineEpisodes = const <String, List<Episode>>{};

  bool _favorited = false;
  bool _following = false;
  bool _busyFavorite = false;
  bool _busyFollowing = false;

  HistoryEntry? _matchedHistory;
  Progress? _matchedProgress;

  static (String, String) _splitMediaKey(
    String rawId,
    String fallbackProvider,
  ) {
    final trimmed = rawId.trim();
    final fallback = fallbackProvider.trim();
    final idx = trimmed.indexOf(':');
    if (idx <= 0 || idx + 1 >= trimmed.length) {
      return (fallback, trimmed);
    }
    final prefix = trimmed.substring(0, idx).trim();
    final rest = trimmed.substring(idx + 1).trim();
    if (fallback.isNotEmpty &&
        rest.startsWith('//') &&
        (prefix == 'http' || prefix == 'https')) {
      return (fallback, trimmed);
    }
    return (prefix, rest);
  }

  static String _availabilityKeyFor(String provider, String rawItemId) {
    if (provider == _kTvboxAggregateId) {
      final child = _aggregateChildOf(rawItemId);
      if (child != null && child.isNotEmpty) return child;
    }
    return provider;
  }

  static bool _isExcludedProvider(String providerId) {
    final normalized = providerId.trim().toLowerCase();
    if (normalized.isEmpty) return true;
    if (isDemoProvider(normalized)) return true;
    if (CatalogOnlyProviderStore.contains(normalized)) return true;
    final status = SourceAvailabilityStore.of(providerId)?.status;
    return status == SourceAvailabilityStatus.catalogOnly ||
        status == SourceAvailabilityStatus.demoReadonly;
  }

  // 同一集可能在每条线路上都有记录。只取最长单线路的去重正片数。
  void _recordEpisodeCount(
    _DetailSourceCandidate candidate,
    List<Episode> episodes,
  ) {
    if (episodes.isEmpty) return;
    final lines = <String, Set<String>>{};
    var best = _measuredEpisodes[candidate.key] ?? 0;
    for (final episode in episodes) {
      final id = episode.id.trim();
      if (id.isEmpty || isNonFeatureClipTitle(episode.title, target: candidate.title)) {
        continue;
      }
      final line = lines.putIfAbsent(episode.flag?.trim() ?? '', () => <String>{});
      line.add(id);
      best = math.max(best, line.length);
    }
    _measuredEpisodes[candidate.key] = best;
  }

  int _episodeCount(_DetailSourceCandidate candidate) =>
      _measuredEpisodes[candidate.key] ?? candidate.episodeHint;

  int _playabilityRankForCandidate(
    _DetailSourceCandidate candidate,
    String displayName,
    EntryQualityRecord? entryQuality,
  ) {
    if (entryQuality != null && !entryQuality.available) return 4;
    final status = SourceAvailabilityStore.of(candidate.availabilityKey)?.status;
    if (entryQuality == null && status == SourceAvailabilityStatus.unavailable) {
      return 4;
    }
    if (status == SourceAvailabilityStatus.catalogOnly ||
        status == SourceAvailabilityStatus.demoReadonly ||
        hasWebOnlySourceHint([
          displayName,
          candidate.note,
          ...candidate.rawItem.badges,
          candidate.title,
        ])) {
      return 3;
    }
    if (status == SourceAvailabilityStatus.loginRequired) {
      return 2;
    }
    return 0;
  }

  int _compareCandidates(
    _DetailSourceCandidate a,
    _DetailSourceCandidate b, {
    required bool honorPreferred,
    required Map<String, double> scores,
  }) {
    if (a.videoMusic != b.videoMusic) return a.videoMusic ? 1 : -1;

    final sameWorkA = isSameWorkTitleScore(a.similarity);
    final sameWorkB = isSameWorkTitleScore(b.similarity);
    if (sameWorkA != sameWorkB) return sameWorkA ? -1 : 1;

    final nameA = _displayNameFor(a);
    final nameB = _displayNameFor(b);
    final entryA = EntryQualityCache.recordOf(a.provider, a.mediaId);
    final entryB = EntryQualityCache.recordOf(b.provider, b.mediaId);

    final playA = _playabilityRankForCandidate(a, nameA, entryA);
    final playB = _playabilityRankForCandidate(b, nameB, entryB);
    if (playA != playB) {
      return playA.compareTo(playB);
    }

    final scoreCmp = scores[b.key]!.compareTo(scores[a.key]!);
    if (scoreCmp != 0) return scoreCmp;

    final hasMeasuredA =
        entryA != null && entryA.available && entryA.maxHeight > 0;
    final hasMeasuredB =
        entryB != null && entryB.available && entryB.maxHeight > 0;
    if (hasMeasuredA != hasMeasuredB) {
      return hasMeasuredA ? -1 : 1;
    }
    if (hasMeasuredA && hasMeasuredB) {
      final measuredTierCmp = entryB.qualityTier.compareTo(entryA.qualityTier);
      if (measuredTierCmp != 0) return measuredTierCmp;
      final heightCmp = entryB.maxHeight.compareTo(entryA.maxHeight);
      if (heightCmp != 0) return heightCmp;
    } else {
      final hintTierA = qualityTierForHeight(
        parseQualityHeightFromHints([a.note, ...a.rawItem.badges]),
      );
      final hintTierB = qualityTierForHeight(
        parseQualityHeightFromHints([b.note, ...b.rawItem.badges]),
      );
      if (hintTierA != hintTierB) {
        return hintTierB.compareTo(hintTierA);
      }
    }

    if (honorPreferred && a.isPreferred != b.isPreferred) {
      return a.isPreferred ? -1 : 1;
    }

    final availCmp = SourceAvailabilityStore.comparePriority(
      a.availabilityKey,
      b.availabilityKey,
    );
    if (availCmp != 0) return availCmp;

    final srcA = SourceQualityCache.of(a.availabilityKey);
    final srcB = SourceQualityCache.of(b.availabilityKey);
    final latA = entryA?.latencyMs ?? srcA?.latencyMs;
    final latB = entryB?.latencyMs ?? srcB?.latencyMs;
    if (latA != null && latB != null) {
      final latCmp = latA.compareTo(latB);
      if (latCmp != 0) return latCmp;
    }

    final simCmp = b.similarity.compareTo(a.similarity);
    if (simCmp != 0) return simCmp;
    return a.arrivalOrder.compareTo(b.arrivalOrder);
  }

  List<_DetailSourceCandidate> get _sortedCandidates =>
      _rankCandidates(honorPreferred: true);

  List<_DetailSourceCandidate> get _qualitySortedCandidates =>
      _rankCandidates(honorPreferred: false);

  List<_DetailSourceCandidate> _rankCandidates({required bool honorPreferred}) {
    final list = _candidatesByKey.values.toList(growable: false);
    if (list.length < 2) return list;
    final maxEpisodes = list.map(_episodeCount).reduce(math.max);
    final scores = <String, double>{
      for (final c in list)
        c.key: rankedMediaScore(
          widget.item.title,
          c.rawItem,
          maxEpisodes,
          measuredEpisodes: _measuredEpisodes[c.key],
          provider: c.provider,
        ),
    };
    return list..sort((a, b) => _compareCandidates(
      a, b, scores: scores, honorPreferred: honorPreferred,
    ));
  }

  void _freezeCurrentOrder([List<_DetailSourceCandidate>? ordered]) {
    final list = ordered ?? _displayedCandidates;
    _frozenCandidateOrder = <String>[for (final c in list) c.key];
    _orderFrozen = true;
  }

  List<_DetailSourceCandidate> get _displayedCandidates {
    if (!_orderFrozen) {
      final sorted = _sortedCandidates;
      _frozenCandidateOrder = <String>[for (final c in sorted) c.key];
      return sorted;
    }
    final ordered = <_DetailSourceCandidate>[];
    final seen = <String>{};
    for (final key in _frozenCandidateOrder) {
      final candidate = _candidatesByKey[key];
      if (candidate != null && seen.add(key)) {
        ordered.add(candidate);
      }
    }
    if (ordered.length < _candidatesByKey.length) {
      final extras = _candidatesByKey.values
          .where((c) => !seen.contains(c.key))
          .toList(growable: false)
        ..sort((a, b) => a.arrivalOrder.compareTo(b.arrivalOrder));
      for (final extra in extras) {
        ordered.add(extra);
        _frozenCandidateOrder.add(extra.key);
      }
    }
    return ordered;
  }

  bool get _hasBetterLineQualityOrder {
    if (!_sessionLineOrderFrozen || _lines.length < 2 || _lineOrder.isEmpty) {
      return false;
    }
    final candidate = _selectedCandidate;
    final detail = _selectedDetail;
    final rawSnapshot = _latestLineQualitySnapshot;
    if (candidate == null || detail == null || rawSnapshot == null) {
      return false;
    }
    final quality = _lineQuality(candidate, detail, rawSnapshot);
    final hasSignal = quality.hasMeasuredHeight ||
        quality.readings.values.any((r) => r.failed);
    if (!hasSignal) return false;
    final available = {for (final line in _lines) line.lineCode: line};
    final current = <_LineOption>[
      for (final code in _lineOrder)
        if (available.remove(code) case final _LineOption line) line,
      ...available.values,
    ];
    final byQuality = quality.sorted(
      _lines,
      (line) => _probeFlagForLine(candidate, detail, line),
    );
    if (current.length != byQuality.length) return false;
    for (var i = 0; i < current.length; i++) {
      if (current[i].lineCode != byQuality[i].lineCode) return true;
    }
    return false;
  }

  bool get _hasBetterQualityOrder {
    if (_hasBetterLineQualityOrder) return true;
    if (!_orderFrozen) return false;
    if (_candidatesByKey.length < 2) return false;
    final hasAnyEntryReading = _candidatesByKey.values.any(
      (c) => EntryQualityCache.recordOf(c.provider, c.mediaId) != null,
    );
    if (!hasAnyEntryReading) return false;
    final current = _displayedCandidates;
    final byQuality = _qualitySortedCandidates;
    if (current.length != byQuality.length) return false;
    for (var i = 0; i < current.length; i++) {
      if (current[i].key != byQuality[i].key) return true;
    }
    return false;
  }

  void _resortByQuality() {
    final reordered = _qualitySortedCandidates;
    final candidate = _selectedCandidate;
    final detail = _selectedDetail;
    final rawSnapshot = _latestLineQualitySnapshot;
    List<String>? reorderedLineCodes;
    if (candidate != null && detail != null && _lines.length >= 2) {
      if (rawSnapshot != null) {
        final quality = _lineQuality(candidate, detail, rawSnapshot);
        final sortedLines = quality.sorted(
          _lines,
          (line) => _probeFlagForLine(candidate, detail, line),
        );
        reorderedLineCodes = <String>[for (final line in sortedLines) line.lineCode];
      }
    }
    setState(() {
      _frozenCandidateOrder = <String>[for (final c in reordered) c.key];
      _orderFrozen = true;
      _sessionLineOrderFrozen = false;
      if (reorderedLineCodes != null) {
        _lineOrder = reorderedLineCodes;
      }
    });
    UiPrefs.rememberPlaybackOrder(_sourceOrderScope, _frozenCandidateOrder);
    if (candidate != null && _lineOrder.isNotEmpty) {
      UiPrefs.rememberPlaybackOrder('lines:${candidate.key}', _lineOrder);
    }
    if (_sourcesScrollController.hasClients &&
        _sourcesScrollController.offset > 0) {
      unawaited(
        _sourcesScrollController.animateTo(
          0,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        ),
      );
    }
  }

  _DetailSourceCandidate? get _selectedCandidate {
    final key = _selectedKey;
    if (key != null && _candidatesByKey.containsKey(key)) {
      return _candidatesByKey[key];
    }
    final list = _sortedCandidates;
    return list.isEmpty ? null : list.first;
  }

  (String, String) get _activeIdentity {
    final selected = _selectedCandidate;
    if (selected != null) {
      return (selected.provider, selected.mediaId);
    }
    return _splitMediaKey(
      widget.item.id,
      widget.preferProvider ?? widget.item.provider ?? '',
    );
  }

  bool _userSelectedSource = false;
  List<String> _lineOrder = const [];
  String get _workTitle => widget.item.title.trim().isNotEmpty
      ? widget.item.title.trim() : _effectiveTitle;
  String get _sourceOrderScope => 'sources:${UiPrefs.normalizeWorkPrefTitle(_workTitle)}';

  void _restoreSourceOrder() {
    final saved = UiPrefs.playbackOrder(_sourceOrderScope, _candidatesByKey.keys);
    if (saved.isNotEmpty) {
      _orderFrozen = true;
      _frozenCandidateOrder = saved;
    } else {
      _freezeCurrentOrder();
    }
  }

  void _rememberOrder(_DetailSourceCandidate candidate) {
    if (!_orderFrozen) _freezeCurrentOrder();
    UiPrefs.rememberPlaybackOrder(_sourceOrderScope, _frozenCandidateOrder);
    if (candidate.key == _selectedKey && _lineOrder.isNotEmpty) {
      UiPrefs.rememberPlaybackOrder('lines:${candidate.key}', _lineOrder);
    }
  }

  ({String provider, String mediaId, String lineCode})? get _rememberedWorkPref {
    final title = _workTitle;
    if (title.isEmpty) return null;
    return UiPrefs.workSourcePref(title);
  }

  _DetailSourceCandidate? _findRememberedCandidate(
    Iterable<_DetailSourceCandidate> candidates,
  ) {
    final pref = _rememberedWorkPref;
    if (pref == null) return null;
    for (final c in candidates) {
      if (c.provider == pref.provider && c.mediaId == pref.mediaId) {
        return c;
      }
    }
    return null;
  }

  String _rememberedLineCodeForCandidate(_DetailSourceCandidate candidate) {
    final direct = UiPrefs.sourcePref(candidate.provider, candidate.mediaId).trim();
    if (direct.isNotEmpty) return direct;
    final workPref = _rememberedWorkPref;
    if (workPref != null &&
        workPref.provider == candidate.provider &&
        workPref.mediaId == candidate.mediaId &&
        workPref.lineCode.trim().isNotEmpty) {
      return workPref.lineCode.trim();
    }
    return '';
  }

  void _persistSourceAndLineSelection(
    _DetailSourceCandidate candidate, {
    String? lineCode,
  }) {
    final code = (lineCode ?? '').trim();
    final title = _workTitle;
    if (title.isEmpty) {
      if (code.isNotEmpty) UiPrefs.setSourcePref(candidate.provider, candidate.mediaId, code);
      return;
    }
    UiPrefs.setWorkSourcePref(
      title,
      provider: candidate.provider,
      mediaId: candidate.mediaId,
      lineCode: code,
    );
    _rememberOrder(candidate);
  }

  static int? _extractEpisodeOrdinal(String? rawTitle) {
    final text = (rawTitle ?? '').trim();
    if (text.isEmpty) return null;
    final se = RegExp(
      r'S\d{1,2}[\s._-]*E(\d{1,4})(?:$|\b)',
      caseSensitive: false,
    ).firstMatch(text);
    if (se != null) return int.tryParse(se.group(1)!);
    final explicit = RegExp(r'第\s*(\d{1,4})\s*[集话回期]').firstMatch(text);
    if (explicit != null) return int.tryParse(explicit.group(1)!);
    final ep = RegExp(
      r'^(?:EP(?:ISODE)?|E)\s*(\d{1,4})(?:$|\b)',
      caseSensitive: false,
    ).firstMatch(text);
    if (ep != null) return int.tryParse(ep.group(1)!);
    final plain = RegExp(r'^(\d{1,4})(?:\s*集)?$').firstMatch(text);
    if (plain != null) return int.tryParse(plain.group(1)!);
    return null;
  }

  @override
  void initState() {
    super.initState();
    _seedInitialHits();
    final seededFromHits = _candidatesByKey.isNotEmpty;
    if (!seededFromHits) {
      _seedPreferredCandidate();
    } else {
      _searching = false;
      _searchedSources = _candidatesByKey.length;
      final initialSorted = _sortedCandidates;
      final remembered = _findRememberedCandidate(initialSorted);
      final preferred = initialSorted.where((c) => c.isPreferred).firstOrNull;
      if (remembered != null) {
        _selectedKey = remembered.key;
        _userSelectedSource = true;
        _restoreSourceOrder();
      } else {
        _selectedKey = preferred?.key ??
            (initialSorted.isEmpty ? null : initialSorted.first.key);
      }
    }
    unawaited(_loadHistoryAndLibrary());
    if (!seededFromHits) {
      unawaited(_startSearch());
    } else {
      unawaited(_preprobeCandidates());
    }
    final initial = _selectedCandidate;
    if (initial != null) {
      unawaited(_selectCandidate(initial, forceReload: true));
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _searchEpoch++;
    _detailEpoch++;
    _candidateEpoch++;
    _preprobeEpoch++;
    _primaryPlayFocusNode.dispose();
    _sourcesScrollController.dispose();
    super.dispose();
  }

  void _scheduleTvPrimaryFocusIfNeeded() {
    if (!Device.isTv || _disposed) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed || !mounted || !Device.isTv) return;
      if (_episodes.isEmpty) return;
      final primary = FocusManager.instance.primaryFocus;
      final pageScope = FocusScope.of(context, createDependency: false);
      final focusedInsidePage = primary != null &&
          !identical(primary, pageScope) &&
          primary.ancestors.any((node) => identical(node, pageScope));
      if (!focusedInsidePage && _primaryPlayFocusNode.canRequestFocus) {
        _primaryPlayFocusNode.requestFocus();
      }
    });
  }

  int _effectiveEpisodeGroupIndex(int? watchedIdx) {
    final total = _episodes.length;
    if (total <= _kTvEpisodeGroupSize) return 0;
    final groupCount = (total + _kTvEpisodeGroupSize - 1) ~/ _kTvEpisodeGroupSize;
    final manual = _manualEpisodeGroupIndex;
    if (manual != null) {
      return manual.clamp(0, groupCount - 1);
    }
    if (watchedIdx != null && watchedIdx >= 0 && watchedIdx < total) {
      return (watchedIdx ~/ _kTvEpisodeGroupSize).clamp(0, groupCount - 1);
    }
    return 0;
  }

  bool _matchesTitle(MediaItem item, {MediaDetail? detail}) =>
      isExactWorkSwitchMatch(
        widget.item.title,
        item.title,
        targetYear: widget.item.year,
        candidateYear: item.year,
        candidateDetail: detail,
      );

  void _seedInitialHits() {
    if (widget.initialHits.isEmpty) return;
    final keyword = widget.item.title.trim();
    final preferProvider = widget.preferProvider?.trim() ?? '';
    for (final hit in widget.initialHits) {
      if (!_matchesTitle(hit.item)) continue;
      final (provider, mediaId) = _splitMediaKey(hit.item.id, hit.provider);
      if (provider.isEmpty || mediaId.isEmpty) continue;
      if (_isExcludedProvider(provider)) continue;
      final availKey = _availabilityKeyFor(provider, hit.item.id);
      if (_isExcludedProvider(availKey)) continue;
      final key = '$provider|$mediaId';
      final rawName = hit.providerName.trim().isNotEmpty
          ? hit.providerName.trim()
          : provider;
      final displayName = formatProviderDisplayName(
        rawName,
        providerId: availKey,
      );
      final sim = keyword.isEmpty
          ? 1.0
          : searchTitleScore(keyword, hit.item.title);
      final isPreferred = preferProvider.isNotEmpty &&
          (provider == preferProvider || availKey == preferProvider);
      final cover = firstNonEmptyCover([hit.item.cover, widget.item.cover]);
      if (cover != null) {
        WorkCoverCache.remember(
          provider: provider,
          id: mediaId,
          title: hit.item.title.trim().isNotEmpty ? hit.item.title : keyword,
          year: hit.item.year,
          cover: cover,
        );
      }
      final incoming = _DetailSourceCandidate(
        key: key,
        provider: provider,
        availabilityKey: availKey,
        providerName: displayName,
        mediaId: mediaId,
        rawItem: hit.item,
        title: hit.item.title.trim().isNotEmpty
            ? hit.item.title.trim()
            : keyword,
        cover: cover,
        note: hit.item.note,
        year: hit.item.year ?? widget.item.year,
        similarity: sim,
        arrivalOrder: _arrivalCounter++,
        isPreferred: isPreferred,
      );
      _upsertCandidate(incoming);
      if (hit.providerName.trim().isEmpty ||
          hit.providerName.trim() == provider ||
          hit.providerName.trim() == availKey) {
        unawaited(_resolveProviderDisplayName(availKey));
      }
    }
  }

  void _seedPreferredCandidate() {
    final (provider, mediaId) = _splitMediaKey(
      widget.item.id,
      widget.preferProvider ?? widget.item.provider ?? '',
    );
    if (provider.isEmpty || mediaId.isEmpty) return;
    final availKey = _availabilityKeyFor(provider, widget.item.id);
    if (_isExcludedProvider(provider) || _isExcludedProvider(availKey)) return;

    final explicitName = widget.preferProviderName?.trim();
    final displayName = formatProviderDisplayName(
      (explicitName != null && explicitName.isNotEmpty)
          ? explicitName
          : provider,
      providerId: availKey,
    );
    final key = '$provider|$mediaId';
    _candidatesByKey[key] = _DetailSourceCandidate(
      key: key,
      provider: provider,
      availabilityKey: availKey,
      providerName: displayName,
      mediaId: mediaId,
      rawItem: widget.item,
      title: widget.item.title.trim(),
      cover: widget.item.cover,
      note: widget.item.note,
      year: widget.item.year,
      similarity: 1.0,
      arrivalOrder: _arrivalCounter++,
      isPreferred: true,
    );
    _selectedKey = key;
    unawaited(_resolveProviderDisplayName(availKey));
  }

  Future<void> _resolveProviderDisplayName(String providerId) async {
    if (providerId.isEmpty || _resolvedProviderNames.containsKey(providerId)) {
      return;
    }
    final runner = widget.providerNameRunner ??
        WorkSourceDetailPage.debugProviderNameRunner ??
        providerDisplayName;
    try {
      final resolved = (await runner(providerId)).trim();
      if (_disposed || !mounted || resolved.isEmpty) return;
      setState(() {
        _resolvedProviderNames[providerId] = resolved;
      });
    } catch (_) {
      // Keep formatted fallback name.
    }
  }

  static String _normCandidateMeta(String? raw) =>
      (raw ?? '').trim().toLowerCase().replaceAll(RegExp(r'\s+'), '');

  static bool _isSameWorkVersion(
    _DetailSourceCandidate a,
    _DetailSourceCandidate b,
  ) {
    if (_normCandidateMeta(a.title) != _normCandidateMeta(b.title)) {
      return false;
    }
    final yearA = _normCandidateMeta(a.year);
    final yearB = _normCandidateMeta(b.year);
    if (yearA.isNotEmpty && yearB.isNotEmpty && yearA != yearB) {
      return false;
    }
    final noteA = _normCandidateMeta(a.note);
    final noteB = _normCandidateMeta(b.note);
    if (noteA.isNotEmpty && noteB.isNotEmpty && noteA != noteB) {
      return false;
    }
    return true;
  }

  static bool _isBetterSameProviderCandidate(
    _DetailSourceCandidate incoming,
    _DetailSourceCandidate existing,
  ) {
    if (incoming.isPreferred != existing.isPreferred) {
      return incoming.isPreferred;
    }
    if ((incoming.similarity - existing.similarity).abs() > 0.001) {
      return incoming.similarity > existing.similarity;
    }
    return incoming.episodeHint > existing.episodeHint;
  }

  bool _upsertCandidate(_DetailSourceCandidate incoming) {
    if (_conflictingKeys.contains(incoming.key)) return false;
    final existing = _candidatesByKey[incoming.key];
    if (existing != null) {
      if (incoming.similarity > existing.similarity ||
          (incoming.similarity == existing.similarity &&
              incoming.episodeHint > existing.episodeHint)) {
        _candidatesByKey[incoming.key] = existing.copyWith(
          providerName: incoming.providerName,
          rawItem: incoming.rawItem,
          title: incoming.title.trim().isNotEmpty
              ? incoming.title.trim()
              : existing.title,
          cover: firstNonEmptyCover([incoming.cover, existing.cover]),
          note: incoming.note ?? existing.note,
          year: incoming.year ?? existing.year,
          similarity: incoming.similarity,
        );
        return true;
      }
      return false;
    }

    // 同源（同 provider / availabilityKey）命中多条不同 item.id 时：
    // 若为同版本重复条目则按相关性与集数信息收敛去重；若为不同版本则保留并在展示名标注区分。
    _DetailSourceCandidate? duplicate;
    for (final other in _candidatesByKey.values) {
      if (other.provider == incoming.provider &&
          other.availabilityKey == incoming.availabilityKey &&
          _isSameWorkVersion(other, incoming)) {
        duplicate = other;
        break;
      }
    }
    if (duplicate != null) {
      final remembered = _rememberedWorkPref;
      final rememberedId = remembered?.provider == incoming.provider ? remembered?.mediaId : null;
      if (rememberedId == duplicate.mediaId ||
          (_userSelectedSource && _selectedKey == duplicate.key)) {
        return false;
      }
      if (rememberedId == incoming.mediaId || _isBetterSameProviderCandidate(incoming, duplicate)) {
        _candidatesByKey.remove(duplicate.key);
        _candidatesByKey[incoming.key] = incoming.copyWith(
          cover: firstNonEmptyCover([incoming.cover, duplicate.cover]),
          note: incoming.note ?? duplicate.note,
          year: incoming.year ?? duplicate.year,
        );
        if (_selectedKey == duplicate.key) {
          _selectedKey = null;
        }
        return true;
      }
      return false;
    }

    _candidatesByKey[incoming.key] = incoming;
    return true;
  }

  String _displayNameFor(_DetailSourceCandidate candidate) {
    final resolved = _resolvedProviderNames[candidate.availabilityKey];
    final baseName = (resolved != null && resolved.isNotEmpty)
        ? resolved
        : candidate.providerName;
    final siblings = _candidatesByKey.values
        .where(
          (c) =>
              c.provider == candidate.provider &&
              c.availabilityKey == candidate.availabilityKey,
        )
        .toList(growable: false);
    if (siblings.length <= 1) return baseName;

    final mainTitleNorm = _normCandidateMeta(widget.item.title);
    final titleClean = candidate.title.trim();
    final noteClean = candidate.note?.trim() ?? '';
    final yearClean = candidate.year?.trim() ?? '';

    String? qualifier;
    if (titleClean.isNotEmpty &&
        _normCandidateMeta(titleClean) != mainTitleNorm) {
      qualifier = titleClean;
    } else if (noteClean.isNotEmpty &&
        siblings.any((s) => _normCandidateMeta(s.note) != _normCandidateMeta(noteClean))) {
      qualifier = noteClean;
    } else if (yearClean.isNotEmpty &&
        siblings.any((s) => _normCandidateMeta(s.year) != _normCandidateMeta(yearClean))) {
      qualifier = yearClean;
    } else if (noteClean.isNotEmpty) {
      qualifier = noteClean;
    } else if (yearClean.isNotEmpty) {
      qualifier = yearClean;
    }
    if (qualifier == null || qualifier.isEmpty) return baseName;
    return '$baseName ($qualifier)';
  }

  Future<void> _loadHistoryAndLibrary() async {
    final runHistory = widget.historyRunner ??
        WorkSourceDetailPage.debugHistoryRunner ??
        _defaultHistory;
    final runProgress = widget.progressRunner ??
        WorkSourceDetailPage.debugProgressRunner ??
        _defaultProgress;
    final runFavs = widget.favoritesRunner ??
        WorkSourceDetailPage.debugFavoritesRunner ??
        _defaultFavorites;

    final targetTitle = widget.item.title.trim();
    final (itemProvider, itemMediaId) = _splitMediaKey(
      widget.item.id,
      widget.preferProvider ?? widget.item.provider ?? '',
    );

    List<HistoryEntry> history = const <HistoryEntry>[];
    List<Favorite> favorites = const <Favorite>[];
    try {
      history = await runHistory(limit: 100);
    } catch (_) {
      history = const <HistoryEntry>[];
    }
    try {
      favorites = await runFavs();
    } catch (_) {
      favorites = const <Favorite>[];
    }
    if (_disposed || !mounted) return;

    final sortedHistory = List<HistoryEntry>.of(history)
      ..sort((a, b) => b.watchedAt.compareTo(a.watchedAt));
    // 聚合入口可能指向较早观看的源；同名作品按最近观看时间恢复。
    final work = UiPrefs.normalizeWorkPrefTitle(targetTitle);
    final pref = _rememberedWorkPref;
    final matchedHistory = sortedHistory.where((h) {
      if (h.provider == kProgressLocalProvider) return false;
      return (h.provider == itemProvider && h.nativeId == itemMediaId) ||
          (h.provider == pref?.provider && h.nativeId == pref?.mediaId) ||
          (work.isNotEmpty && UiPrefs.normalizeWorkPrefTitle(h.title) == work);
    }).firstOrNull;

    Progress? matchedProgress;
    if (matchedHistory != null) {
      try {
        matchedProgress = await runProgress(
          matchedHistory.provider,
          matchedHistory.nativeId,
        );
      } catch (_) {
        matchedProgress = null;
      }
    } else if (!_isExcludedProvider(pref?.provider ?? itemProvider) &&
        (pref?.mediaId ?? itemMediaId).isNotEmpty) {
      try {
        matchedProgress = await runProgress(pref?.provider ?? itemProvider, pref?.mediaId ?? itemMediaId);
      } catch (_) {
        matchedProgress = null;
      }
    }
    if (_disposed || !mounted) return;

    Favorite? matchedFav;
    for (final fav in favorites) {
      if (fav.deleted) continue;
      if (itemProvider.isNotEmpty &&
          itemMediaId.isNotEmpty &&
          fav.provider == itemProvider &&
          fav.nativeId == itemMediaId) {
        matchedFav = fav;
        break;
      }
      if (matchedHistory != null &&
          fav.provider == matchedHistory.provider &&
          fav.nativeId == matchedHistory.nativeId) {
        matchedFav = fav;
        break;
      }
      if (targetTitle.isNotEmpty &&
          titleSimilarity(targetTitle, fav.title) >= 0.92) {
        matchedFav ??= fav;
      }
    }

    setState(() {
      _matchedHistory = matchedHistory;
      _matchedProgress = matchedProgress;
      if (matchedFav != null) {
        _favorited = matchedFav.favorited;
        _following = matchedFav.following;
      }
    });
    _maybeUpgradeLineForLoadedHistory();
  }

  void _maybeUpgradeLineForLoadedHistory() {
    if (_disposed || !mounted || _loadingDetail) return;
    if (_manualLinePickedKey != null || _lines.length < 2) return;
    final candidate = _selectedCandidate;
    final detail = _selectedDetail;
    if (candidate == null || detail == null) return;
    if (_watchedEpisodeIndex != null) return;
    final better = _findHistoryCoveringLine(candidate, detail, _lines);
    if (better != null && better.key != _selectedLineKey) {
      unawaited(_selectLine(better, userInitiated: false));
    }
  }

  static Future<List<HistoryEntry>> _defaultHistory({int limit = 100}) async {
    try {
      return await SourinApi.listHistory(limit: limit);
    } catch (_) {
      return const <HistoryEntry>[];
    }
  }

  static Future<Progress?> _defaultProgress(String provider, String id) async {
    try {
      return await SourinApi.getProgress(provider, id);
    } catch (_) {
      return null;
    }
  }

  static Future<List<Favorite>> _defaultFavorites() async {
    try {
      return await SourinApi.listFavorites();
    } catch (_) {
      return const <Favorite>[];
    }
  }

  Future<void> _startSearch({
    bool bypassCache = false,
    bool isAutoRetry = false,
  }) async {
    final keyword = widget.item.title.trim();
    if (keyword.isEmpty) {
      if (mounted) {
        setState(() => _searching = false);
      }
      return;
    }
    final epoch = ++_searchEpoch;
    _resetPreprobePool();
    if (bypassCache) {
      _orderFrozen = false;
      _frozenCandidateOrder = <String>[];
      _detailCache.clear();
      _measuredEpisodes.clear();
      _episodesCache.clear();
      _pendingDetails.clear();
      _pendingEpisodes.clear();
      _invalidatedKeys.clear();
      _conflictingKeys.clear();
      _cachedSearchAt = null;
      _fromSearchCache = false;
      if (!isAutoRetry) {
        _autoBypassRetried = false;
      }
      if (isAutoRetry) {
        _candidatesByKey.clear();
        _arrivalCounter = 0;
        _selectedKey = null;
        _selectedDetail = null;
        _detailError = null;
        _lines = const <_LineOption>[];
        _selectedLineKey = null;
        _manualLinePickedKey = null;
        _sessionLineOrderFrozen = false;
        _latestLineQualitySnapshot = null;
        _episodes = const <Episode>[];
        _extraLineEpisodes = const <String, List<Episode>>{};
        _seedPreferredCandidate();
      } else {
        final currentSelected = _selectedCandidate;
        if (currentSelected != null) {
          unawaited(_selectCandidate(currentSelected, forceReload: true));
        }
      }
    } else if (!isAutoRetry) {
      _autoBypassRetried = false;
    }
    if (mounted) {
      setState(() {
        _searching = true;
        _searchedSources = 0;
        if (bypassCache) {
          _cachedSearchAt = null;
          _fromSearchCache = false;
        }
      });
    }

    void handleEvent(SearchStreamEvent ev) {
      if (ev.kind == SearchEventKind.done ||
          ev.kind == SearchEventKind.error) {
        return;
      }
      if (_isExcludedProvider(ev.provider)) return;

      var changed = false;
      _searchedSources++;
      if (ev.kind == SearchEventKind.hit && ev.items.isNotEmpty) {
        final relevantItems = ev.items
            .where(_matchesTitle)
            .toList(growable: false);
        final maxEpisodes = maxEpisodeHint(relevantItems);
        final ranked = stableRankDesc(
          relevantItems,
          (item) => rankedMediaScore(
            keyword,
            item,
            maxEpisodes,
            provider: ev.provider,
          ),
        );
        final remembered = _rememberedWorkPref;
        for (final (index, hit) in ranked.indexed) {
          final (provider, mediaId) = _splitMediaKey(hit.id, ev.provider);
          if (index >= 2 && (provider != remembered?.provider || mediaId != remembered?.mediaId)) continue;
          if (provider.isEmpty || mediaId.isEmpty) continue;
          if (_isExcludedProvider(provider)) continue;
          final availKey = _availabilityKeyFor(provider, hit.id);
          if (_isExcludedProvider(availKey)) continue;
          final key = '$provider|$mediaId';
          final sim = searchTitleScore(keyword, hit.title);
          final rawName =
              ev.providerName.trim().isNotEmpty ? ev.providerName : provider;
          final displayName = formatProviderDisplayName(
            rawName,
            providerId: availKey,
          );
          final incoming = _DetailSourceCandidate(
            key: key,
            provider: provider,
            availabilityKey: availKey,
            providerName: displayName,
            mediaId: mediaId,
            rawItem: hit,
            title: hit.title.trim().isNotEmpty ? hit.title : keyword,
            cover: firstNonEmptyCover([hit.cover, widget.item.cover]),
            note: hit.note,
            year: hit.year ?? widget.item.year,
            similarity: sim,
            arrivalOrder: _arrivalCounter++,
            isPreferred: false,
          );
          if (_upsertCandidate(incoming)) {
            unawaited(_resolveProviderDisplayName(availKey));
            changed = true;
          }
        }
      }

      if (mounted && epoch == _searchEpoch) {
        final remembered = !_userSelectedSource
            ? _findRememberedCandidate(_candidatesByKey.values)
            : null;
        final switchToRemembered =
            remembered != null && _selectedKey != remembered.key;
        final autoSelect =
            !switchToRemembered &&
            _selectedKey == null &&
            _candidatesByKey.isNotEmpty;
        setState(() {
          if (remembered != null) {
            _selectedKey = remembered.key;
            _userSelectedSource = true;
            _restoreSourceOrder();
          } else if (autoSelect) {
            _selectedKey = _sortedCandidates.first.key;
          }
        });
        if (switchToRemembered) {
          unawaited(_selectCandidate(remembered, forceReload: true));
        } else if (autoSelect) {
          final first = _selectedCandidate;
          if (first != null) {
            unawaited(_selectCandidate(first, forceReload: true));
          }
        } else if (changed) {
          setState(() {});
        }
        if (changed) {
          _enqueuePreprobeForCurrentCandidates();
        }
      }
    }

    void finishSearch() {
      setState(() => _searching = false);
      unawaited(_preprobeCandidates());
    }

    final sourceFingerprint = await WorkSearchCache.resolveSourceFingerprint();
    if (_disposed || !mounted || epoch != _searchEpoch) return;
    final sourceRevision = WorkSearchCache.sourceRevision;
    _activeSourceFingerprint = sourceFingerprint;

    if (!bypassCache && sourceFingerprint != null) {
      final cachedSnapshot = await WorkSearchCache.get(
        keyword,
        sourceFingerprint: sourceFingerprint,
      );
      if (_disposed || !mounted || epoch != _searchEpoch) return;
      if (cachedSnapshot != null) {
        _cachedSearchAt = cachedSnapshot.cachedAt;
        _fromSearchCache = true;
        for (final ev in cachedSnapshot.events) {
          if (_disposed || !mounted || epoch != _searchEpoch) return;
          handleEvent(ev);
        }
        if (!_disposed && mounted && epoch == _searchEpoch) {
          finishSearch();
        }
        return;
      }
    }

    final runSearch = widget.searchRunner ??
        WorkSourceDetailPage.debugSearchRunner ??
        widget.resolver.searchRunner ??
        SourinApi.searchAllStream;

    final collector = SearchCacheWriteCollector();
    var aborted = false;
    var completedNormally = false;
    try {
      await runSearch(keyword, (ev) {
        if (_disposed || !mounted || epoch != _searchEpoch) {
          aborted = true;
          return false;
        }
        if (ev.kind == SearchEventKind.done) {
          return true;
        }
        if (ev.kind == SearchEventKind.error) {
          aborted = true;
          return true;
        }
        collector.record(ev);
        handleEvent(ev);
        if (_disposed || !mounted || epoch != _searchEpoch) {
          aborted = true;
          return false;
        }
        return true;
      });
      if (!aborted && !_disposed && mounted && epoch == _searchEpoch) {
        completedNormally = true;
      }
      if (completedNormally &&
          sourceFingerprint != null &&
          collector.shouldCache(cancelled: false)) {
        WorkSearchCache.put(
          keyword,
          collector.hitEvents,
          sourceFingerprint: sourceFingerprint,
          expectedSourceRevision: sourceRevision,
        );
      }
    } catch (_) {
      aborted = true;
    } finally {
      if (!_disposed && mounted && epoch == _searchEpoch) {
        finishSearch();
      }
    }
  }

  static const int _preprobeConcurrency = 6;
  static const int _preprobeMaxCandidates = 48;
  static const int _preprobeLinesPerSource = 4;

  final Queue<String> _preprobeQueue = Queue<String>();
  final Set<String> _preprobeScheduledKeys = <String>{};
  final Set<String> _preprobingKeys = <String>{};
  int _preprobeActiveWorkers = 0;

  void _resetPreprobePool() {
    _preprobeEpoch++;
    _preprobeQueue.clear();
    _preprobeScheduledKeys.clear();
    _preprobingKeys.clear();
  }

  void _enqueuePreprobeForCurrentCandidates() {
    if (_disposed || !mounted || !_canRunBackgroundPreprobe) return;
    final candidates = _qualitySortedCandidates;
    for (final candidate in candidates) {
      if (_preprobeScheduledKeys.length >= _preprobeMaxCandidates) break;
      if (_preprobeScheduledKeys.contains(candidate.key)) continue;
      if (!_canPreprobeCandidate(candidate)) continue;
      _preprobeScheduledKeys.add(candidate.key);
      _preprobeQueue.add(candidate.key);
    }
    _pumpPreprobeWorkers(_preprobeEpoch);
  }

  void _pumpPreprobeWorkers(int epoch) {
    while (!_disposed &&
        mounted &&
        epoch == _preprobeEpoch &&
        _preprobeActiveWorkers < _preprobeConcurrency &&
        _preprobeQueue.isNotEmpty) {
      final key = _preprobeQueue.removeFirst();
      _preprobeActiveWorkers++;
      _preprobingKeys.add(key);
      if (mounted) {
        setState(() {});
      }
      unawaited(
        () async {
          try {
            final candidate = _candidatesByKey[key];
            if (candidate != null) {
              await _preprobeSingleCandidate(candidate, epoch);
            }
          } finally {
            _preprobeActiveWorkers--;
            _preprobingKeys.remove(key);
            if (!_disposed && mounted && epoch == _preprobeEpoch) {
              setState(() {});
              _pumpPreprobeWorkers(epoch);
            }
          }
        }(),
      );
    }
  }

  bool _canPreprobeCandidate(_DetailSourceCandidate candidate) {
    if (EntryQualityCache.recordOf(candidate.provider, candidate.mediaId) !=
        null) {
      return false;
    }
    final displayName = _displayNameFor(candidate);
    final availStatus = SourceAvailabilityStore.of(
      candidate.availabilityKey,
    )?.status;
    if (availStatus == SourceAvailabilityStatus.loginRequired ||
        availStatus == SourceAvailabilityStatus.catalogOnly ||
        availStatus == SourceAvailabilityStatus.demoReadonly ||
        availStatus == SourceAvailabilityStatus.unavailable) {
      return false;
    }
    if (hasWebOnlySourceHint([
      displayName,
      candidate.note,
      ...candidate.rawItem.badges,
      candidate.title,
    ])) {
      return false;
    }
    return true;
  }

  bool get _canRunBackgroundPreprobe {
    final hasProbe =
        // ignore: invalid_use_of_visible_for_testing_member
        LineQualityBuilder.debugProbeRunner != null || SourinCore.isLoaded;
    final hasDetail =
        widget.resolver.detailRunner != null ||
        // ignore: invalid_use_of_visible_for_testing_member
        DoubanAutoPlayResolver.debugDetailRunner != null ||
        SourinCore.isLoaded;
    return hasProbe && hasDetail;
  }

  Future<void> _preprobeCandidates() async {
    if (_disposed || !mounted) return;
    if (!_canRunBackgroundPreprobe) return;
    _enqueuePreprobeForCurrentCandidates();
  }

  Future<MediaDetail?> _fetchCandidateDetail(_DetailSourceCandidate candidate) {
    return _pendingDetails.putIfAbsent(candidate.key, () {
      final epoch = _searchEpoch;
      return widget.resolver
          .fetchDetail(candidate.provider, candidate.mediaId)
          .then((detail) {
            if (_disposed || epoch != _searchEpoch) return null;
            // 搜索条目可能缺年份，详情补全后只从当前作品移除冲突版本。
            final item =
                _candidatesByKey[candidate.key]?.rawItem ?? candidate.rawItem;
            if (!_matchesTitle(item, detail: detail)) {
              _conflictingKeys.add(candidate.key);
              _candidatesByKey.remove(candidate.key);
              return null;
            }
            _recordEpisodeCount(candidate, detail.episodes);
            return detail;
          }).whenComplete(() {
            _pendingDetails.remove(candidate.key);
          });
    });
  }

  Future<List<Episode>> _fetchLineEpisodes(
    _DetailSourceCandidate candidate,
    String code,
  ) {
    final key = (candidate.key, code);
    return _pendingEpisodes.putIfAbsent(key, () async {
      final epoch = _searchEpoch;
      try {
        final fetched = await Future.sync(
          () => widget.resolver.fetchEpisodes(
            candidate.provider,
            candidate.mediaId,
            code,
          ),
        );
        final episodes = fetched
            .where((e) => e.id.trim().isNotEmpty)
            .toList(growable: false);
        if (episodes.isNotEmpty && !_disposed && epoch == _searchEpoch) {
          _recordEpisodeCount(candidate, episodes);
          _episodesCache['${candidate.key}|$code'] = episodes;
        }
        return episodes;
      } finally {
        _pendingEpisodes.remove(key);
      }
    });
  }

  Future<void> _preprobeSingleCandidate(
    _DetailSourceCandidate candidate,
    int epoch,
  ) async {
    if (_disposed || !mounted || epoch != _preprobeEpoch) return;
    if (EntryQualityCache.recordOf(candidate.provider, candidate.mediaId) !=
        null) {
      return;
    }
    try {
      final detail =
          _detailCache[candidate.key] ?? await _fetchCandidateDetail(candidate);
      if (_disposed || !mounted || epoch != _preprobeEpoch || detail == null) {
        return;
      }
      _detailCache[candidate.key] = detail;

      final lines = _buildLines(detail);
      final extraLineEpisodes = <String, List<Episode>>{};
      Episode? anchorEpisode;

      if (lines.isNotEmpty) {
        final targetLines = prioritizeLinesByQualityHint(
          lines,
          labelOf: (line) => '${line.label} ${line.lineCode}',
          codeOf: (line) => line.lineCode,
        ).take(_preprobeLinesPerSource).toList(growable: false);
        final fetchedByLine = await Future.wait<(_LineOption, List<Episode>?)>([
          for (final line in targetLines)
            () async {
              final existing = _resolveInlineOrCachedEpisodes(candidate, detail, line);
              if (existing != null && existing.isNotEmpty) {
                return (line, existing);
              }
              final code = line.sourceCode?.trim() ?? '';
              if (code.isEmpty) return (line, null);
              try {
                final nonEmpty = await _fetchLineEpisodes(candidate, code);
                if (_disposed || !mounted || epoch != _preprobeEpoch) {
                  return (line, null);
                }
                if (nonEmpty.isNotEmpty) {
                  return (line, nonEmpty);
                }
              } catch (_) {
                // Ignore individual line episode fetch error during preprobe.
              }
              return (line, null);
            }(),
        ]);
        if (_disposed || !mounted || epoch != _preprobeEpoch) return;
        for (final (line, eps) in fetchedByLine) {
          if (eps != null && eps.isNotEmpty) {
            final flag = _probeFlagForLine(candidate, detail, line);
            if (flag.isNotEmpty) {
              extraLineEpisodes[flag] = eps;
            }
            anchorEpisode ??= eps.first;
          }
        }
      }

      if (anchorEpisode == null) {
        for (final ep in detail.episodes) {
          if (ep.id.trim().isNotEmpty) {
            anchorEpisode = ep;
            break;
          }
        }
      }
      if (anchorEpisode == null) return;
      if (_disposed || !mounted || epoch != _preprobeEpoch) return;

      final snapshot = await LineQualityBuilder.probeSameEpisode(
        provider: candidate.provider,
        contentId: candidate.mediaId,
        episodes: detail.episodes,
        current: anchorEpisode,
        extraLineEpisodes: extraLineEpisodes.isEmpty ? null : extraLineEpisodes,
        timeout: const Duration(seconds: 13),
      );
      if (_disposed || !mounted || epoch != _preprobeEpoch) return;
      final hasMultiEpisodeLine = _hasMultiEpisodeLine(
        detail,
        lines,
        extraLineEpisodes,
      );
      _recordSnapshotQualityForCandidate(
        candidate,
        snapshot,
        allowRecordFailed: !hasMultiEpisodeLine,
      );
    } catch (_) {
      // Silently ignore preprobe errors.
    }
  }

  bool _hasMultiEpisodeLine(
    MediaDetail detail,
    List<_LineOption> lines,
    Map<String, List<Episode>> extraLineEpisodes, {
    int currentLineEpisodeCount = 0,
  }) {
    if (currentLineEpisodeCount > 1) return true;
    if (lines.any((line) => line.count > 1)) return true;
    if (extraLineEpisodes.values.any((eps) => eps.length > 1)) return true;
    if (detail.episodes.length > math.max(1, lines.length)) return true;
    return false;
  }

  void _recordSnapshotQualityForCandidate(
    _DetailSourceCandidate candidate,
    LineQualitySnapshot snapshot, {
    bool allowRecordFailed = true,
  }) {
    if (snapshot.readings.isEmpty) return;
    var bestMeasuredHeight = 0;
    int? bestLatencyMs;
    String? bestLineCode;
    var hasFailed = false;
    int? failedLatencyMs;
    for (final entry in snapshot.readings.entries) {
      final reading = entry.value;
      if (reading.failed) {
        hasFailed = true;
        if (reading.latencyMs > 0 && reading.latencyMs < 0x7fffffff) {
          failedLatencyMs = failedLatencyMs == null
              ? reading.latencyMs
              : math.min(failedLatencyMs, reading.latencyMs);
        }
        continue;
      }
      if (reading.height <= 0) continue;
      final normalized = normalizeVideoHeight(height: reading.height);
      if (normalized > bestMeasuredHeight ||
          (normalized == bestMeasuredHeight &&
              reading.latencyMs < (bestLatencyMs ?? 0x7fffffff))) {
        bestMeasuredHeight = normalized;
        bestLineCode = entry.key.trim().isEmpty ? null : entry.key.trim();
        if (reading.latencyMs > 0 && reading.latencyMs < 0x7fffffff) {
          bestLatencyMs = reading.latencyMs;
        }
      }
    }

    var changed = false;
    if (bestMeasuredHeight > 0) {
      final entryUpdated = EntryQualityCache.recordMeasured(
        candidate.provider,
        candidate.mediaId,
        height: bestMeasuredHeight,
        latencyMs: bestLatencyMs,
        bestLineCode: bestLineCode,
      );
      final sourceUpdated = SourceQualityCache.recordMeasuredHeight(
        candidate.availabilityKey,
        height: bestMeasuredHeight,
        latencyMs: bestLatencyMs,
      );
      changed = entryUpdated || sourceUpdated;
    } else if (allowRecordFailed &&
        hasFailed &&
        snapshot.readings.values.every((r) => r.failed)) {
      changed = EntryQualityCache.recordFailed(
        candidate.provider,
        candidate.mediaId,
        latencyMs: failedLatencyMs,
      );
    }
    if (changed && !_disposed && mounted) {
      setState(() {});
    }
  }

  _LineOption? _matchRememberedLine(
    _DetailSourceCandidate candidate,
    MediaDetail detail,
    List<_LineOption> lines,
    String rememberedCode,
  ) {
    final want = rememberedCode.trim();
    if (want.isEmpty || lines.isEmpty) return null;
    for (final line in lines) {
      if (line.sourceCode?.trim() == want ||
          line.flag?.trim() == want ||
          line.label.trim() == want ||
          _probeFlagForLine(candidate, detail, line) == want) {
        return line;
      }
    }
    return null;
  }

  _LineOption? _findHistoryCoveringLine(
    _DetailSourceCandidate candidate,
    MediaDetail detail,
    List<_LineOption> lines,
  ) {
    if (lines.length < 2) return null;
    final wantId = _historyIdFor(candidate);
    final wantTitle =
        (_matchedProgress?.episodeTitle ?? _matchedHistory?.episodeTitle ?? '')
            .trim();
    final targetOrdinal = _extractEpisodeOrdinal(wantTitle);

    if (wantId.isNotEmpty) {
      for (final line in lines) {
        final eps = _resolveInlineOrCachedEpisodes(candidate, detail, line);
        if (eps != null && eps.any((e) => e.id.trim() == wantId)) {
          return line;
        }
      }
    }
    if (wantTitle.isNotEmpty) {
      final refEp = Episode(id: wantId, title: wantTitle);
      for (final line in lines) {
        final eps = _resolveInlineOrCachedEpisodes(candidate, detail, line);
        if (eps != null && matchingEpisodeOnLine(refEp, eps) != null) {
          return line;
        }
      }
    }
    if (targetOrdinal != null && targetOrdinal > 1) {
      for (final line in lines) {
        final eps = _resolveInlineOrCachedEpisodes(candidate, detail, line);
        if (eps == null && line.count >= targetOrdinal) {
          return line;
        }
      }
    }
    return null;
  }

  bool _lineCoversHistoryEpisode(
    _DetailSourceCandidate candidate,
    MediaDetail detail,
    _LineOption line,
  ) {
    final wantId = _historyIdFor(candidate);
    final wantTitle =
        (_matchedProgress?.episodeTitle ?? _matchedHistory?.episodeTitle ?? '')
            .trim();
    final targetOrdinal = _extractEpisodeOrdinal(wantTitle);
    if (wantId.isEmpty && wantTitle.isEmpty) return true;

    final eps = _resolveInlineOrCachedEpisodes(candidate, detail, line);
    if (wantId.isNotEmpty && eps != null) {
      if (eps.any((e) => e.id.trim() == wantId)) return true;
    }
    if (wantTitle.isNotEmpty && eps != null) {
      final refEp = Episode(id: wantId, title: wantTitle);
      if (matchingEpisodeOnLine(refEp, eps) != null) return true;
      return false;
    }
    if (targetOrdinal != null && targetOrdinal > 1 && eps == null) {
      return line.count >= targetOrdinal;
    }
    return eps == null;
  }

  ({
    _LineOption? line,
    bool lockedByPref,
  }) _pickInitialLine(
    _DetailSourceCandidate candidate,
    MediaDetail detail,
    List<_LineOption> lines,
  ) {
    if (lines.isEmpty) return (line: null, lockedByPref: false);
    final rememberedCode = _rememberedLineCodeForCandidate(candidate);
    final rememberedLine = _matchRememberedLine(
      candidate,
      detail,
      lines,
      rememberedCode,
    );
    if (rememberedLine != null) {
      return (line: rememberedLine, lockedByPref: true);
    }
    if (_isHistoryLockedOnCandidate(candidate, detail)) {
      final historyLine = _findHistoryCoveringLine(candidate, detail, lines);
      if (historyLine != null) {
        return (line: historyLine, lockedByPref: false);
      }
    }
    final cachedBestCode =
        EntryQualityCache.recordOf(candidate.provider, candidate.mediaId)
            ?.bestLineCode
            ?.trim() ??
        '';
    if (cachedBestCode.isNotEmpty) {
      final cachedBestLine = _matchRememberedLine(
        candidate,
        detail,
        lines,
        cachedBestCode,
      );
      if (cachedBestLine != null &&
          _lineCoversHistoryEpisode(candidate, detail, cachedBestLine)) {
        return (line: cachedBestLine, lockedByPref: false);
      }
    }
    final historyLine = _findHistoryCoveringLine(candidate, detail, lines);
    if (historyLine != null) {
      return (line: historyLine, lockedByPref: false);
    }
    return (line: lines.first, lockedByPref: false);
  }

  Future<void> _selectCandidate(
    _DetailSourceCandidate candidate, {
    bool forceReload = false,
    bool userInitiated = false,
  }) async {
    if (userInitiated) {
      _userSelectedSource = true;
      _persistSourceAndLineSelection(candidate);
    }
    if (!forceReload &&
        _selectedKey == candidate.key &&
        _detailError == null &&
        _selectedDetail != null &&
        !_loadingDetail) {
      return;
    }
    final epoch = ++_detailEpoch;
    final candidateEpoch = ++_candidateEpoch;
    setState(() {
      _selectedKey = candidate.key;
      _selectedDetail = null;
      _loadingDetail = true;
      _detailError = null;
      _lines = const <_LineOption>[];
      _selectedLineKey = null;
      _lineOrder = const [];
      _manualLinePickedKey = null;
      _sessionLineOrderFrozen = false;
      _latestLineQualitySnapshot = null;
      _manualEpisodeGroupIndex = null;
      _episodes = const <Episode>[];
      _extraLineEpisodes = const <String, List<Episode>>{};
    });

    final MediaDetail? detail;
    try {
      detail = await _fetchCandidateDetail(candidate);
    } catch (_) {
      if (_disposed || !mounted || epoch != _detailEpoch) return;
      final recovered = _handleInvalidatedCandidate(candidate);
      if (recovered) return;
      setState(() {
        _loadingDetail = false;
        _detailError = '该播放源详情加载失败，请切换其他可用源';
      });
      return;
    }

    if (_disposed || !mounted || epoch != _detailEpoch) return;
    if (detail == null) {
      setState(() {
        _selectedKey = null;
        _loadingDetail = false;
      });
      final next = _sortedCandidates.firstOrNull;
      if (next != null) unawaited(_selectCandidate(next, forceReload: true));
      return;
    }
    _detailCache[candidate.key] = detail;

    final lines = _buildLines(detail);
    final picked = _pickInitialLine(candidate, detail, lines);
    final initialLine = picked.line;
    if (lines.isEmpty &&
        detail.episodes.every((e) => e.id.trim().isEmpty)) {
      final recovered = _handleInvalidatedCandidate(candidate);
      if (recovered) return;
    }
    setState(() {
      _selectedDetail = detail;
      _lines = lines;
      _selectedLineKey = initialLine?.key;
      _lineOrder = UiPrefs.playbackOrder('lines:${candidate.key}', lines.map((l) => l.lineCode));
      _sessionLineOrderFrozen = false;
      if (picked.lockedByPref && initialLine != null) {
        _manualLinePickedKey = initialLine.key;
      }
    });
    final resolvedEpisodes = await _loadLineEpisodes(
      candidate: candidate,
      detail: detail,
      line: initialLine,
      epoch: epoch,
      bypassEpisodesCache: _fromSearchCache || forceReload,
    );
    if (_disposed || !mounted || epoch != _detailEpoch) return;
    if (resolvedEpisodes.isEmpty) {
      var foundAlternateLine = false;
      for (final altLine in lines.where((l) => l.key != initialLine?.key)) {
        if (_disposed || !mounted || epoch != _detailEpoch) return;
        final altEpisodes = await _loadLineEpisodes(
          candidate: candidate,
          detail: detail,
          line: altLine,
          epoch: epoch,
          bypassEpisodesCache: _fromSearchCache || forceReload,
        );
        if (_disposed || !mounted || epoch != _detailEpoch) return;
        if (altEpisodes.isNotEmpty) {
          setState(() => _selectedLineKey = altLine.key);
          foundAlternateLine = true;
          break;
        }
      }
      if (!foundAlternateLine && _handleInvalidatedCandidate(candidate)) {
        return;
      }
    }
    _maybeUpgradeLineForLoadedHistory();

    if (_disposed || !mounted || candidateEpoch != _candidateEpoch) return;
    if (lines.length >= 2) {
      unawaited(
        _prefetchOtherLinesForProbe(
          candidate: candidate,
          detail: detail,
          lines: lines,
          candidateEpoch: candidateEpoch,
        ),
      );
    }
  }

  bool _handleInvalidatedCandidate(_DetailSourceCandidate candidate) {
    final fp = _activeSourceFingerprint;
    if (fp != null) {
      WorkSearchCache.evictCandidate(
        widget.item.title,
        sourceFingerprint: fp,
        provider: candidate.provider,
        mediaId: candidate.mediaId,
      );
    }
    if (!_fromSearchCache) {
      return false;
    }
    _invalidatedKeys.add(candidate.key);
    EntryQualityCache.recordFailed(candidate.provider, candidate.mediaId);
    final next = _sortedCandidates
        .where((c) => c.key != candidate.key && !_invalidatedKeys.contains(c.key))
        .firstOrNull;
    if (next != null) {
      unawaited(_selectCandidate(next, forceReload: true));
      return true;
    }
    if (!_searching && !_autoBypassRetried) {
      _autoBypassRetried = true;
      unawaited(_startSearch(bypassCache: true, isAutoRetry: true));
      return true;
    }
    return false;
  }

  List<_LineOption> _buildLines(MediaDetail detail) {
    final sourceLines = <_LineOption>[];
    for (final src in detail.sources) {
      for (final flat in src.flattened) {
        final code = flat.code.trim();
        if (code.isEmpty) continue;
        sourceLines.add(
          _LineOption(
            key: 'src:$code',
            label: flat.label.trim().isEmpty ? code : flat.label.trim(),
            sourceCode: code,
            count: flat.count,
          ),
        );
      }
    }
    if (sourceLines.isNotEmpty &&
        (sourceLines.length > 1 || sourceLines.single.sourceCode != 'default')) {
      return sourceLines;
    }

    final flags = <String>[];
    final counts = <String, int>{};
    for (final ep in detail.episodes) {
      final flag = ep.flag?.trim();
      if (flag == null || flag.isEmpty) continue;
      if (!counts.containsKey(flag)) {
        flags.add(flag);
      }
      counts[flag] = (counts[flag] ?? 0) + 1;
    }
    if (sourceLines.isNotEmpty && (flags.length < 2 ||
        detail.episodes.any((e) => e.flag == null || e.flag!.trim().isEmpty))) {
      return sourceLines;
    }
    if (flags.isNotEmpty) {
      return [
        for (final flag in flags)
          _LineOption(
            key: 'flag:$flag',
            label: flag,
            flag: flag,
            count: counts[flag] ?? 0,
          ),
      ];
    }
    return const <_LineOption>[];
  }

  String _probeFlagForLine(
    _DetailSourceCandidate candidate,
    MediaDetail detail,
    _LineOption line,
  ) {
    final explicitFlag = line.flag?.trim() ?? '';
    if (explicitFlag.isNotEmpty) return explicitFlag;
    final code = line.sourceCode?.trim() ?? '';
    final label = line.label.trim();
    if (code.isNotEmpty) {
      var hasCodeMatch = false;
      var hasLabelMatch = false;
      for (final ep in detail.episodes) {
        if (ep.id.trim().isEmpty) continue;
        final epFlag = ep.flag?.trim() ?? '';
        if (epFlag.isEmpty) continue;
        if (epFlag == code) {
          hasCodeMatch = true;
          break;
        }
        if (label.isNotEmpty && epFlag == label) {
          hasLabelMatch = true;
        }
      }
      if (hasCodeMatch) return code;
      if (hasLabelMatch) return label;

      final cached = _episodesCache['${candidate.key}|$code'];
      if (cached != null && cached.isNotEmpty) {
        for (final ep in cached) {
          final epFlag = ep.flag?.trim() ?? '';
          if (epFlag.isNotEmpty) return epFlag;
        }
      }
      return code;
    }
    return label;
  }

  List<Episode>? _resolveInlineOrCachedEpisodes(
    _DetailSourceCandidate candidate,
    MediaDetail detail,
    _LineOption? line, {
    bool bypassEpisodesCache = false,
  }) {
    if (line == null) {
      return detail.episodes
          .where((e) => e.id.trim().isNotEmpty)
          .toList(growable: false);
    }
    if (line.flag != null) {
      final targetFlag = line.flag!.trim();
      return detail.episodes
          .where(
            (e) => e.id.trim().isNotEmpty && e.flag?.trim() == targetFlag,
          )
          .toList(growable: false);
    }
    if (line.sourceCode != null) {
      final code = line.sourceCode!.trim();
      final label = line.label.trim();
      final cacheKey = '${candidate.key}|$code';
      if (!bypassEpisodesCache) {
        final cachedEps = _episodesCache[cacheKey];
        if (cachedEps != null) return cachedEps;
      }
      final inlineMatched = detail.episodes
          .where(
            (e) =>
                e.id.trim().isNotEmpty &&
                (e.flag?.trim() == code ||
                    (label.isNotEmpty && e.flag?.trim() == label)),
          )
          .toList(growable: false);
      if (inlineMatched.isNotEmpty) {
        _episodesCache[cacheKey] = inlineMatched;
        return inlineMatched;
      }
      if (detail.episodes.isNotEmpty && _lines.length == 1) {
        final all = detail.episodes
            .where((e) => e.id.trim().isNotEmpty)
            .toList(growable: false);
        _episodesCache[cacheKey] = all;
        return all;
      }
      return null;
    }
    return detail.episodes
        .where((e) => e.id.trim().isNotEmpty)
        .toList(growable: false);
  }

  Map<String, List<Episode>> _buildExtraLineEpisodes(
    _DetailSourceCandidate candidate,
    MediaDetail detail,
    List<_LineOption> lines,
  ) {
    final merged = <String, List<Episode>>{};
    for (final line in lines.take(6)) {
      final code = line.sourceCode?.trim();
      if (code == null || code.isEmpty) continue;
      final cached = _episodesCache['${candidate.key}|$code'];
      if (cached == null || cached.isEmpty) continue;
      final flag = _probeFlagForLine(candidate, detail, line);
      if (flag.isEmpty) continue;
      merged[flag] = cached;
    }
    return merged.isEmpty ? const <String, List<Episode>>{} : merged;
  }

  Future<void> _prefetchOtherLinesForProbe({
    required _DetailSourceCandidate candidate,
    required MediaDetail detail,
    required List<_LineOption> lines,
    required int candidateEpoch,
  }) async {
    if (lines.length < 2) return;

    final inlineFlags = <String>{};
    for (final ep in detail.episodes) {
      final flag = ep.flag?.trim() ?? '';
      if (flag.isNotEmpty && ep.id.trim().isNotEmpty) {
        inlineFlags.add(flag);
      }
    }
    if (inlineFlags.length >= 2) return;

    final toFetch = <_LineOption>[];
    for (final line in lines.take(6)) {
      final code = line.sourceCode?.trim() ?? '';
      if (code.isEmpty) continue;
      final cacheKey = '${candidate.key}|$code';
      if (_episodesCache.containsKey(cacheKey)) continue;
      final inlineMatched = _resolveInlineOrCachedEpisodes(
        candidate,
        detail,
        line,
      );
      if (inlineMatched != null && inlineMatched.isNotEmpty) continue;
      toFetch.add(line);
    }

    if (toFetch.isNotEmpty) {
      await Future.wait([
        for (final line in toFetch)
          () async {
            final code = line.sourceCode!.trim();
            try {
              await _fetchLineEpisodes(candidate, code);
            } catch (_) {
              // Ignore individual background prefetch failure.
            }
          }(),
      ]);
    }

    if (_disposed || !mounted || candidateEpoch != _candidateEpoch) return;
    _maybeUpgradeLineForLoadedHistory();
    final merged = _buildExtraLineEpisodes(candidate, detail, lines);
    if (merged.length >= 2) {
      setState(() {
        _extraLineEpisodes = merged;
      });
    }
  }

  bool _isHistoryLockedOnCandidate(
    _DetailSourceCandidate candidate,
    MediaDetail detail,
  ) {
    final progress = _matchedProgress;
    if (progress == null) return false;
    final wantId = progress.episodeId?.trim() ?? '';
    if (wantId.isEmpty) return false;
    if (progress.provider.trim() != candidate.provider ||
        progress.nativeId.trim() != candidate.mediaId) {
      return false;
    }
    if (_episodes.any((e) => e.id.trim() == wantId)) return true;
    return detail.episodes.any((e) => e.id.trim() == wantId);
  }

  LineQualitySnapshot _lineQuality(
    _DetailSourceCandidate candidate,
    MediaDetail detail,
    LineQualitySnapshot snapshot,
  ) {
    if (!snapshot.readings.values.any((reading) => reading.failed)) {
      return snapshot;
    }
    final isKnownMultiEpisodeWork = _hasMultiEpisodeLine(
      detail,
      _lines,
      _extraLineEpisodes,
      currentLineEpisodeCount: _episodes.length,
    );
    final readings = Map.of(snapshot.readings);
    for (final line in _lines) {
      final flag = _probeFlagForLine(candidate, detail, line);
      if (!snapshot.isFailed(flag)) continue;
      // 若是播放器实播解码确认的硬失败则保留，仅对后台未解码预探测失败做多集防误判
      if (snapshot.isDecoded(flag)) continue;
      final inlineOrCachedLen =
          _resolveInlineOrCachedEpisodes(candidate, detail, line)?.length;
      final extraLen = _extraLineEpisodes[flag]?.length;
      final unknownCountOnMultiWork =
          isKnownMultiEpisodeWork &&
          line.count == 0 &&
          inlineOrCachedLen == null &&
          extraLen == null &&
          line.key != _selectedLineKey;
      if (line.count > 1 ||
          (line.key == _selectedLineKey && _episodes.length > 1) ||
          (extraLen ?? 0) > 1 ||
          (inlineOrCachedLen ?? 0) > 1 ||
          unknownCountOnMultiWork) {
        readings.remove(flag);
      }
    }
    return LineQualitySnapshot(readings, decodedFlags: snapshot.decodedFlags);
  }

  void _handleLineQualitySnapshot(LineQualitySnapshot snapshot) {
    if (_disposed || !mounted || _loadingDetail) return;
    final candidate = _selectedCandidate;
    final detail = _selectedDetail;
    if (candidate == null || detail == null) return;

    final prevLineResort = _hasBetterLineQualityOrder;
    _latestLineQualitySnapshot = snapshot;
    final nextLineResort = _hasBetterLineQualityOrder;
    if (nextLineResort != prevLineResort && !_disposed && mounted) {
      setState(() {});
    }

    final hasMultiEpisodeLine = _hasMultiEpisodeLine(
      detail,
      _lines,
      _extraLineEpisodes,
      currentLineEpisodeCount: _episodes.length,
    );
    _recordSnapshotQualityForCandidate(
      candidate,
      snapshot,
      allowRecordFailed: !hasMultiEpisodeLine,
    );

    if (_manualLinePickedKey != null) return;
    if (_lines.length < 2) return;
    if (_isHistoryLockedOnCandidate(candidate, detail)) return;

    final quality = _lineQuality(candidate, detail, snapshot);
    final hasCrossSourceHistory =
        (_matchedProgress?.episodeTitle ?? _matchedHistory?.episodeTitle ?? '')
            .trim()
            .isNotEmpty;
    final coveringLines = hasCrossSourceHistory
        ? _lines
              .where((line) => _lineCoversHistoryEpisode(candidate, detail, line))
              .toList(growable: false)
        : _lines;
    final candidateLines = coveringLines.isNotEmpty ? coveringLines : _lines;
    final sorted = quality.sorted(
      candidateLines,
      (line) => _probeFlagForLine(candidate, detail, line),
    );
    if (sorted.isEmpty) return;
    final bestLine = sorted.first;
    if (bestLine.key == _selectedLineKey) return;

    final bestReading = quality.readingOf(
      _probeFlagForLine(candidate, detail, bestLine),
    );
    if (bestReading?.failed == true) return;

    final currentLine = _selectedLine;
    final currentReading = currentLine == null
        ? null
        : quality.readingOf(_probeFlagForLine(candidate, detail, currentLine));
    if (currentReading?.failed != true) {
      if (bestReading == null || bestReading.height <= 0) return;
      if (currentReading != null &&
          bestReading.height == currentReading.height &&
          bestReading.latencyMs >= currentReading.latencyMs) {
        return;
      }
    }

    unawaited(_selectLine(bestLine, userInitiated: false));
  }

  Future<List<Episode>> _loadLineEpisodes({
    required _DetailSourceCandidate candidate,
    required MediaDetail detail,
    required _LineOption? line,
    required int epoch,
    bool bypassEpisodesCache = false,
  }) async {
    final syncResolved = _resolveInlineOrCachedEpisodes(
      candidate,
      detail,
      line,
      bypassEpisodesCache: bypassEpisodesCache,
    );
    List<Episode> resolvedEpisodes;
    if (syncResolved != null) {
      resolvedEpisodes = syncResolved;
    } else if (line?.sourceCode != null) {
      final code = line!.sourceCode!.trim();
      try {
        resolvedEpisodes = await _fetchLineEpisodes(candidate, code);
      } catch (_) {
        resolvedEpisodes = const <Episode>[];
      }
    } else {
      resolvedEpisodes = detail.episodes
          .where((e) => e.id.trim().isNotEmpty)
          .toList(growable: false);
    }

    if (_disposed || !mounted || epoch != _detailEpoch) {
      return resolvedEpisodes;
    }
    final mergedExtra = _buildExtraLineEpisodes(candidate, detail, _lines);
    setState(() {
      _episodes = resolvedEpisodes;
      _manualEpisodeGroupIndex = null;
      if (mergedExtra.isNotEmpty) {
        _extraLineEpisodes = mergedExtra;
      }
      _loadingDetail = false;
      _detailError = resolvedEpisodes.isEmpty ? '当前线路暂无可播剧集' : null;
    });
    _scheduleTvPrimaryFocusIfNeeded();
    return resolvedEpisodes;
  }

  Future<void> _selectLine(
    _LineOption line, {
    bool userInitiated = true,
  }) async {
    final candidate = _selectedCandidate;
    final detail = _selectedDetail;
    if (candidate == null || detail == null) return;
    if (userInitiated) {
      _manualLinePickedKey = line.key;
      _sessionLineOrderFrozen = true;
      _userSelectedSource = true;
      final code = line.lineCode.isNotEmpty
          ? line.lineCode
          : _probeFlagForLine(candidate, detail, line);
      _persistSourceAndLineSelection(candidate, lineCode: code);
    }
    if (_selectedLineKey == line.key) {
      return;
    }
    final syncEpisodes = _resolveInlineOrCachedEpisodes(candidate, detail, line);
    if (syncEpisodes != null) {
      ++_detailEpoch;
      setState(() {
        _selectedLineKey = line.key;
        _episodes = syncEpisodes;
        _manualEpisodeGroupIndex = null;
        _loadingDetail = false;
        _detailError = syncEpisodes.isEmpty ? '当前线路暂无可播剧集' : null;
      });
      _scheduleTvPrimaryFocusIfNeeded();
      return;
    }
    final epoch = ++_detailEpoch;
    setState(() {
      _selectedLineKey = line.key;
      _episodes = const [];
      _loadingDetail = true;
      _detailError = null;
    });
    await _loadLineEpisodes(
      candidate: candidate,
      detail: detail,
      line: line,
      epoch: epoch,
    );
  }

  _LineOption? get _selectedLine {
    final key = _selectedLineKey;
    if (key == null) return null;
    for (final line in _lines) {
      if (line.key == key) return line;
    }
    return _lines.isEmpty ? null : _lines.first;
  }

  String _historyIdFor(_DetailSourceCandidate candidate) {
    final progress = _matchedProgress;
    if (progress == null || progress.provider != candidate.provider ||
        progress.nativeId != candidate.mediaId) {
      return '';
    }
    return progress.episodeId?.trim() ?? '';
  }

  int? get _watchedEpisodeIndex {
    if (_episodes.isEmpty) return null;
    final candidate = _selectedCandidate;
    if (candidate == null) return null;
    final id = _historyIdFor(candidate);
    if (id.isNotEmpty) {
      final exact = _episodes.where((e) => e.id.trim() == id).singleOrNull;
      if (exact != null) return _episodes.indexOf(exact);
    }
    final title = (_matchedProgress?.episodeTitle ?? _matchedHistory?.episodeTitle ?? '').trim();
    if (title.isEmpty) return null;
    final hit = matchingEpisodeOnLine(Episode(id: id, title: title), _episodes);
    return hit == null ? null : _episodes.indexOf(hit);
  }

  String get _primaryPlayLabel {
    final epTitle =
        (_matchedProgress?.episodeTitle ?? _matchedHistory?.episodeTitle ?? '')
            .trim();
    if (_watchedEpisodeIndex != null) {
      if (epTitle.isNotEmpty) return '继续观看 $epTitle';
      final watchedIdx = _watchedEpisodeIndex;
      if (watchedIdx != null && watchedIdx < _episodes.length) {
        final t = _episodes[watchedIdx].title.trim();
        if (t.isNotEmpty) return '继续观看 $t';
      }
      return '继续观看';
    }
    return '立即播放';
  }

  void _playAtIndex(int index) {
    final candidate = _selectedCandidate;
    if (candidate == null || _episodes.isEmpty) return;
    final safeIdx = index.clamp(0, _episodes.length - 1);
    final ep = _episodes[safeIdx];
    final detail = _selectedDetail ??
        MediaDetail(
          id: '${candidate.provider}:${candidate.mediaId}',
          title: candidate.title,
          cover: firstNonEmptyCover([widget.item.cover, candidate.cover]),
          episodes: _episodes,
        );
    final line = _selectedLine;
    final sourceCode = line?.sourceCode ??
        line?.flag ??
        (ep.flag?.trim().isNotEmpty == true ? ep.flag!.trim() : null);
    _userSelectedSource = true;
    _manualLinePickedKey = _selectedLineKey;
    _sessionLineOrderFrozen = true;
    _persistSourceAndLineSelection(candidate, lineCode: sourceCode);
    final isHistoryEp =
        _watchedEpisodeIndex != null && _watchedEpisodeIndex == safeIdx;
    final resolvedCover = firstNonEmptyCover([
      widget.item.cover,
      detail.cover,
      candidate.cover,
      _matchedHistory?.cover,
      _matchedProgress?.cover,
      WorkCoverCache.lookup(
        provider: candidate.provider,
        id: candidate.mediaId,
        title: detail.title.trim().isNotEmpty
            ? detail.title.trim()
            : candidate.title,
      ),
    ]);
    WorkCoverCache.remember(
      provider: candidate.provider,
      id: candidate.mediaId,
      year: detail.year ?? candidate.rawItem.year,
      title: detail.title.trim().isNotEmpty
          ? detail.title.trim()
          : candidate.title,
      cover: resolvedCover,
    );
    final patchedDetail = ensureDetailCover(
      detail,
      resolvedCover,
      preferOverride: true,
    );

    widget.onPlayEpisode(
      DoubanAutoPlayMatch(
        provider: candidate.provider,
        providerName: _displayNameFor(candidate),
        mediaId: candidate.mediaId,
        title: detail.title.trim().isNotEmpty
            ? detail.title.trim()
            : candidate.title,
        cover: resolvedCover,
        detail: patchedDetail,
        episodeId: ep.id,
        episodeTitle: ep.title,
        sourceCode: sourceCode,
        episodes: _episodes,
        episodeIndex: safeIdx,
        fromHistory: isHistoryEp,
        historyEntry: isHistoryEp ? _matchedHistory : null,
        resumePosition: isHistoryEp && _matchedProgress?.finished != true
            ? (_matchedProgress?.position ?? _matchedHistory?.position ?? 0)
            : 0,
      ),
    );
  }

  void _onPrimaryPlayTap() {
    if (_episodes.isEmpty) return;
    final idx = _watchedEpisodeIndex ?? 0;
    _playAtIndex(idx);
  }

  Future<void> _toggleFavorite() async {
    if (_busyFavorite) return;
    final (provider, mediaId) = _activeIdentity;
    if (provider.isEmpty || mediaId.isEmpty) return;
    final next = !_favorited;
    setState(() => _busyFavorite = true);
    final runSetFav = widget.setFavoriteRunner ??
        WorkSourceDetailPage.debugSetFavoriteRunner ??
        SourinApi.setFavorite;
    try {
      final res = await runSetFav(
        provider,
        mediaId,
        on: next,
        title: _effectiveTitle,
        cover: _effectiveCover,
        kind: _selectedDetail?.kind,
      );
      if (!_disposed && mounted) {
        setState(() {
          _favorited = res.favorited;
          _following = res.following;
        });
      }
    } catch (_) {
      // Keep previous state on failure.
    } finally {
      if (!_disposed && mounted) {
        setState(() => _busyFavorite = false);
      }
    }
  }

  Future<void> _toggleFollowing() async {
    if (_busyFollowing) return;
    final (provider, mediaId) = _activeIdentity;
    if (provider.isEmpty || mediaId.isEmpty) return;
    final next = !_following;
    setState(() => _busyFollowing = true);
    final runSetFollowing = widget.setFollowingRunner ??
        WorkSourceDetailPage.debugSetFollowingRunner ??
        SourinApi.setFollowing;
    try {
      final res = await runSetFollowing(
        provider,
        mediaId,
        following: next,
        title: _effectiveTitle,
        cover: _effectiveCover,
        kind: _selectedDetail?.kind,
      );
      if (!_disposed && mounted) {
        setState(() {
          _following = res?.following ?? next;
          if (res != null) {
            _favorited = res.favorited;
          }
        });
      }
    } catch (_) {
      // Keep previous state on failure.
    } finally {
      if (!_disposed && mounted) {
        setState(() => _busyFollowing = false);
      }
    }
  }

  String get _effectiveTitle {
    final detailTitle = _selectedDetail?.title.trim();
    if (detailTitle != null && detailTitle.isNotEmpty) return detailTitle;
    return widget.item.title.trim();
  }

  List<String> get _coverCandidates {
    final seen = <String>{};
    final ordered = <String>[];
    void addCandidate(String? raw) {
      final clean = WorkCoverCache.firstNonEmpty([raw]);
      if (clean != null && seen.add(clean)) {
        ordered.add(clean);
      }
    }

    addCandidate(widget.item.cover);
    addCandidate(_selectedDetail?.cover);
    addCandidate(_selectedCandidate?.cover);
    for (final candidate in _sortedCandidates) {
      addCandidate(candidate.cover);
    }
    addCandidate(_matchedHistory?.cover);
    addCandidate(_matchedProgress?.cover);
    for (final url in WorkCoverCache.lookupAll(
      provider: _selectedCandidate?.provider ?? widget.preferProvider,
      id: _selectedCandidate?.mediaId ?? widget.item.id,
      title: _effectiveTitle,
      year: _selectedDetail?.year ?? widget.item.year,
    )) {
      addCandidate(url);
    }
    return ordered;
  }

  String? get _effectiveCover {
    final candidates = _coverCandidates;
    final resolved = candidates.isEmpty ? null : candidates.first;
    if (resolved != null) {
      WorkCoverCache.remember(
        provider: _selectedCandidate?.provider ?? widget.preferProvider,
        id: _selectedCandidate?.mediaId ?? widget.item.id,
        title: _effectiveTitle,
        year: _selectedDetail?.year ?? widget.item.year,
        cover: resolved,
      );
    }
    return resolved;
  }

  List<String> get _metaTags {
    final out = <String>[];
    final seen = <String>{};
    void addTag(String? value) {
      final t = value?.trim() ?? '';
      if (t.isEmpty || !seen.add(t)) return;
      out.add(t);
    }

    final detail = _selectedDetail;
    final rating = detail?.meta['rating']?.toString().trim() ??
        detail?.meta['score']?.toString().trim();
    if (rating != null && rating.isNotEmpty) {
      addTag(rating.contains('分') ? rating : '$rating 分');
    }
    addTag(detail?.year ?? widget.item.year);
    addTag(detail?.area);
    addTag(detail?.kind ?? widget.item.category);
    for (final badge in detail?.badges ?? widget.item.badges) {
      addTag(badge);
    }
    return out.take(6).toList(growable: false);
  }

  String get _castSummary {
    final detail = _selectedDetail;
    if (detail == null) return '';
    final parts = <String>[];
    if (detail.directors.isNotEmpty) {
      parts.add('导演：${detail.directors.take(3).join(' / ')}');
    }
    if (detail.actors.isNotEmpty) {
      parts.add('主演：${detail.actors.take(6).join(' / ')}');
    }
    return parts.join('   ');
  }

  String get _synopsis => sanitizeWorkSynopsis(_selectedDetail?.description ?? '');

  String _statusSubtitleFor(_DetailSourceCandidate candidate) {
    if (_invalidatedKeys.contains(candidate.key)) {
      return '已失效';
    }
    final entryQuality = EntryQualityCache.recordOf(
      candidate.provider,
      candidate.mediaId,
    );
    if (entryQuality != null && !entryQuality.available) {
      return '无效';
    }
    final qualityBadge = entryQuality?.badgeLabel;
    final avail = SourceAvailabilityStore.of(candidate.availabilityKey);
    final entryLatency = entryQuality?.latencyMs;
    final validEntryLatency =
        (entryLatency != null && entryLatency > 0 && entryLatency < 0x7fffffff)
            ? entryLatency
            : null;
    if (avail != null) {
      if (avail.status == SourceAvailabilityStatus.available) {
        final shownLat = avail.latencyMs ?? validEntryLatency;
        if (qualityBadge != null && shownLat != null) {
          return '$qualityBadge · ${shownLat}ms';
        }
        if (qualityBadge != null) return qualityBadge;
        if (shownLat != null) return '${shownLat}ms';
        return '可用';
      }
      if (avail.status == SourceAvailabilityStatus.loginRequired) {
        return '需登录';
      }
      if (avail.status == SourceAvailabilityStatus.unavailable) {
        return '无效';
      }
    }
    if (qualityBadge != null) {
      if (validEntryLatency != null) {
        return '$qualityBadge · ${validEntryLatency}ms';
      }
      return qualityBadge;
    }
    final note = candidate.note?.trim();
    if (note != null && note.isNotEmpty) return note;
    final count = _episodeCount(candidate);
    if (count > 0) return '$count 集';
    return candidate.isPreferred ? '当前源' : '可切换';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;

    return Scaffold(
      backgroundColor: colors.surface,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final isWide = width >= 820;
          final horizontalPad = isWide ? Sp.x6 : Sp.x4;
          final padding = MediaQuery.paddingOf(context);
          final scale = MediaQuery.textScalerOf(context).scale(FontSizes.base);
          // 系统安全区、放大字体和电视分组也占用选集视口，剩余不足时整页滚动。
          final fixed = constraints.maxHeight - padding.vertical >=
              460 + math.max(0, scale - FontSizes.base) * 12 +
                  (Device.isTv ? 64 : 0);
          final inset = horizontalPad + math.max(0.0, (width - 1200) / 2);
          final header = _buildHeaderSection(
            context,
            colors: colors,
            isDark: isDark,
            isWide: isWide,
            horizontalPad: horizontalPad,
          );
          final section = _buildEpisodesSection(
            context,
            colors: colors,
            availableWidth: width - inset * 2,
            fixed: fixed,
          );
          final controls = Padding(
            padding: EdgeInsets.symmetric(horizontal: inset),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildSourcesRow(context, colors: colors),
                const SizedBox(height: Sp.x2),
                section.controls,
              ],
            ),
          );
          final gridPadding = EdgeInsets.fromLTRB(
            inset, 0, inset, Sp.x2 + padding.bottom,
          );
          if (!fixed) {
            return CustomScrollView(
              slivers: [
                SliverToBoxAdapter(child: header),
                SliverToBoxAdapter(child: controls),
                SliverPadding(padding: gridPadding, sliver: section.body),
              ],
            );
          }
          return Column(
            children: [
              header,
              controls,
              Expanded(child: Padding(padding: gridPadding, child: section.body)),
            ],
          );
        },
      ),
    );
  }

  Widget _buildHeaderSection(
    BuildContext context, {
    required ColorScheme colors,
    required bool isDark,
    required bool isWide,
    required double horizontalPad,
  }) {
    final coverCandidates = _coverCandidates;
    final cover = _effectiveCover ?? '';
    final posterWidth = isWide ? 112.0 : 88.0;
    final posterHeight = posterWidth * 1.5;

    return Stack(
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: KeyedSubtree(
              key: const ValueKey<String>('work-detail-ambient-backdrop'),
              child: ClipRect(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (cover.isNotEmpty)
                      Opacity(
                        opacity: isDark ? 0.46 : 0.44,
                        child: ImageFiltered(
                          imageFilter: dart_ui.ImageFilter.blur(
                            sigmaX: 26,
                            sigmaY: 26,
                          ),
                          child: _buildCoverChain(
                            context,
                            urls: coverCandidates,
                            index: 0,
                            width: 960,
                            height: 360,
                            placeholder: () => const SizedBox.shrink(),
                          ),
                        ),
                      )
                    else
                      DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            stops: const [0.0, 0.55, 1.0],
                            colors: [
                              colors.surfaceContainerHighest.withValues(
                                alpha: isDark ? 0.48 : 0.62,
                              ),
                              colors.surfaceContainerHigh.withValues(
                                alpha: isDark ? 0.20 : 0.30,
                              ),
                              colors.surface,
                            ],
                          ),
                        ),
                      ),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          stops: const [0.0, 0.58, 1.0],
                          colors: [
                            colors.surface.withValues(
                              alpha: isDark ? 0.30 : 0.22,
                            ),
                            colors.surface.withValues(
                              alpha: isDark ? 0.72 : 0.62,
                            ),
                            colors.surface,
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        SafeArea(
          bottom: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1200),
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  horizontalPad,
                  Sp.x1,
                  horizontalPad,
                  Sp.x1,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        ui.IconButton(
                          key: const ValueKey<String>('work-detail-back'),
                          tooltip: '返回',
                          showFocusBorder: Device.isTv,
                          onPressed: () => Navigator.of(context).maybePop(),
                          icon: Icon(
                            AppIcons.arrow_back,
                            color: colors.onSurface,
                            size: 20,
                          ),
                        ),
                        const SizedBox(width: Sp.x2),
                        Expanded(
                          child: Text(
                            '影视详情',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: FontSizes.base,
                              fontWeight: FontWeights.semibold,
                              letterSpacing: 0,
                              color: colors.onSurface,
                            ),
                          ),
                        ),
                        ui.IconButton(
                          key: const ValueKey<String>('work-detail-refresh'),
                          tooltip: '重新检索播放源',
                          showFocusBorder: Device.isTv,
                          onPressed: () =>
                              unawaited(_startSearch(bypassCache: true)),
                          icon: Icon(
                            AppIcons.refresh,
                            color: colors.onSurfaceVariant,
                            size: 18,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: Sp.x1),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _buildPoster(
                          context,
                          coverUrls: coverCandidates,
                          width: posterWidth,
                          height: posterHeight,
                          colors: colors,
                        ),
                        SizedBox(width: isWide ? Sp.x6 : Sp.x3),
                        Expanded(
                          child: _buildHeaderInfo(
                            context,
                            colors: colors,
                            isWide: isWide,
                          ),
                        ),
                      ],
                    ),
                    if (!isWide) ...[
                      const SizedBox(height: Sp.x1),
                      _buildActionButtons(isWide: false),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildCoverChain(
    BuildContext context, {
    required List<String> urls,
    required int index,
    required double width,
    required double height,
    required Widget Function() placeholder,
  }) {
    if (index >= urls.length) return placeholder();
    final url = urls[index];
    return KeyedSubtree(
      key: ValueKey<String>('work-detail-cover-$index-$url'),
      child: coverImage(
        context,
        url: url,
        layoutWidth: width,
        layoutHeight: height,
        fit: BoxFit.cover,
        preferHighRes: true,
        errorBuilder: (_, _, _) => _buildCoverChain(
          context,
          urls: urls,
          index: index + 1,
          width: width,
          height: height,
          placeholder: placeholder,
        ),
      ),
    );
  }

  Widget _buildPoster(
    BuildContext context, {
    required List<String> coverUrls,
    required double width,
    required double height,
    required ColorScheme colors,
  }) {
    Widget placeholder() => ColoredBox(
      color: colors.surfaceContainerHighest,
      child: Icon(
        AppIcons.movie_outlined,
        size: 36,
        color: colors.onSurfaceVariant,
      ),
    );

    final isDark = Theme.of(context).brightness == Brightness.dark;
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.34 : 0.14),
            blurRadius: 16,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: SizedBox(
          key: const ValueKey('work-detail-poster'),
          width: width,
          height: height,
          child: coverUrls.isEmpty
              ? placeholder()
              : _buildCoverChain(
                  context,
                  urls: coverUrls,
                  index: 0,
                  width: width,
                  height: height,
                  placeholder: placeholder,
                ),
        ),
      ),
    );
  }

  Widget _buildHeaderInfo(
    BuildContext context, {
    required ColorScheme colors,
    required bool isWide,
  }) {
    final tags = _metaTags;
    final cast = _castSummary;
    final synopsis = _synopsis;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _effectiveTitle,
          key: const ValueKey<String>('work-detail-title'),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: isWide ? FontSizes.xl : FontSizes.lg,
            fontWeight: FontWeights.semibold,
            height: 1.25,
            letterSpacing: 0,
            color: colors.onSurface,
          ),
        ),
        if (tags.isNotEmpty) ...[
          const SizedBox(height: Sp.x1),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              spacing: Sp.x2,
              children: [
                for (final tag in tags)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Sp.x2,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: colors.surfaceContainerHighest.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      tag,
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: FontSizes.cap,
                        letterSpacing: 0,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
        if (cast.isNotEmpty) ...[
          const SizedBox(height: Sp.x1),
          Text(
            cast,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: FontSizes.sm,
              height: 1.4,
              letterSpacing: 0,
              color: colors.onSurfaceVariant,
            ),
          ),
        ],
        if (synopsis.isNotEmpty) ...[
          const SizedBox(height: Sp.x1),
          DetailSynopsis(
            key: const ValueKey('work-detail-synopsis-toggle'),
            textKey: const ValueKey('work-detail-synopsis'),
            text: synopsis,
            style: TextStyle(
              fontSize: FontSizes.sm,
              height: 1.4,
              letterSpacing: 0,
              color: colors.onSurface.withValues(alpha: 0.86),
            ),
          ),
        ],
        if (isWide) ...[
          const SizedBox(height: Sp.x2),
          _buildActionButtons(isWide: true),
        ],
      ],
    );
  }

  Widget _buildActionButtons({required bool isWide}) {
    final desktop = Device.isDesktop && !Device.isTv;
    final compactStyle = isWide
        ? null
        : ui.OutlinedButton.styleFrom(
            padding: EdgeInsets.symmetric(
              horizontal: Sp.x3,
              vertical: desktop ? 6 : Sp.x2,
            ),
          );
    Widget label(IconData icon, String title, {double size = 17}) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: size),
        const SizedBox(width: Sp.x1),
        Flexible(child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis)),
      ],
    );
    final isTv = Device.isTv;
    Widget wrapTvAction({
      required Widget child,
      required VoidCallback? onActivate,
      FocusNode? focusNode,
      bool autofocus = false,
    }) {
      if (!isTv) return child;
      return TvFocusSurface(
        focusNode: focusNode,
        autofocus: autofocus,
        enabled: onActivate != null,
        borderRadius: Radii.rSm,
        excludeChildFocus: true,
        onActivate: onActivate,
        child: child,
      );
    }

    final play = wrapTvAction(
      focusNode: _primaryPlayFocusNode,
      autofocus: isTv,
      onActivate: _episodes.isEmpty ? null : _onPrimaryPlayTap,
      child: ui.FilledButton(
        key: const ValueKey<String>('work-detail-primary-play'),
        focusNode: isTv ? null : _primaryPlayFocusNode,
        autofocus: false,
        onPressed: _episodes.isEmpty ? null : _onPrimaryPlayTap,
        style: compactStyle,
        child: label(AppIcons.play_arrow_rounded, _primaryPlayLabel, size: 18),
      ),
    );
    final favorite = wrapTvAction(
      onActivate: _busyFavorite ? null : _toggleFavorite,
      child: ui.OutlinedButton(
        key: const ValueKey<String>('work-detail-favorite'),
        onPressed: _busyFavorite ? null : _toggleFavorite,
        style: compactStyle,
        child: label(
          _favorited ? AppIcons.star_rounded : AppIcons.star_border_rounded,
          _favorited ? '已收藏' : '收藏',
        ),
      ),
    );
    final following = wrapTvAction(
      onActivate: _busyFollowing ? null : _toggleFollowing,
      child: ui.OutlinedButton(
        key: const ValueKey<String>('work-detail-following'),
        onPressed: _busyFollowing ? null : _toggleFollowing,
        style: compactStyle,
        child: label(
          _following
              ? AppIcons.notifications_active
              : AppIcons.notifications_none,
          _following ? '已追更' : '追更',
        ),
      ),
    );
    if (isWide) {
      return Wrap(
        spacing: Sp.x2,
        runSpacing: Sp.x2,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [play, favorite, following],
      );
    }
    return Row(
      children: [
        Expanded(flex: 3, child: play),
        const SizedBox(width: Sp.x2),
        Flexible(flex: 2, child: favorite),
        const SizedBox(width: Sp.x2),
        Flexible(flex: 2, child: following),
      ],
    );
  }

  Widget _buildSourcesRow(
    BuildContext context, {
    required ColorScheme colors,
  }) {
    final candidates = _displayedCandidates;
    final selectedKey = _selectedCandidate?.key;
    final showResortButton = !_searching && _hasBetterQualityOrder;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              '可用播放源',
              style: TextStyle(
                fontSize: FontSizes.base,
                fontWeight: FontWeights.semibold,
                letterSpacing: 0,
                color: colors.onSurface,
              ),
            ),
            const SizedBox(width: Sp.x2),
            Flexible(
              flex: 2,
              child: Text(
                _searching
                    ? '已找到 ${candidates.length} 个（检索并测速中…）'
                    : (_preprobeActiveWorkers > 0
                          ? '共 ${candidates.length} 个可用源（测速中…）'
                          : '共 ${candidates.length} 个可用源'),
                key: const ValueKey<String>('work-detail-sources-count'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  letterSpacing: 0,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
            if (!_searching && _cachedSearchAt != null) ...[
              const SizedBox(width: Sp.x2),
              Flexible(
                child: Text(
                  '· ${WorkSearchCache.formatAgeLabel(_cachedSearchAt!)}',
                  key: const ValueKey<String>('work-detail-cache-age'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: FontSizes.cap,
                    letterSpacing: 0,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
            ],
            if (_searching || _preprobeActiveWorkers > 0) ...[
              const SizedBox(width: Sp.x2),
              SizedBox(
                width: 14,
                height: 14,
                child: ui.CircularProgressIndicator(
                  strokeWidth: 2,
                  color: colors.primary,
                ),
              ),
            ],
            if (showResortButton) ...[
              const Spacer(),
              Builder(
                builder: (_) {
                  final resortBtn = ui.TextButton(
                    key: const Key('work-detail-resort-by-quality'),
                    onPressed: _resortByQuality,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          AppIcons.high_quality,
                          size: 15,
                          color: colors.primary,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '按画质排序',
                          style: TextStyle(
                            fontSize: FontSizes.cap,
                            fontWeight: FontWeights.semibold,
                            letterSpacing: 0,
                            color: colors.primary,
                          ),
                        ),
                      ],
                    ),
                  );
                  if (!Device.isTv) return resortBtn;
                  return TvFocusSurface(
                    borderRadius: Radii.rSm,
                    scaleOnFocus: false,
                    excludeChildFocus: true,
                    onActivate: _resortByQuality,
                    child: resortBtn,
                  );
                },
              ),
            ],
          ],
        ),
        const SizedBox(height: Sp.x1),
        if (candidates.isEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(
              horizontal: Sp.x4,
              vertical: Sp.x4,
            ),
            decoration: BoxDecoration(
              color: colors.surfaceContainerLow,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: colors.outlineVariant.withValues(alpha: 0.45),
              ),
            ),
            child: Text(
              _searching
                  ? '正在从已启用内容源检索《$_effectiveTitle》…'
                  : '暂未检索到可用播放源（已检索 $_searchedSources 个源）',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: FontSizes.sm,
                letterSpacing: 0,
                color: colors.onSurfaceVariant,
              ),
            ),
          )
        else
          SizedBox(
            height: (Device.isTv ? 76 : 68) +
                3 * math.max(0.0, MediaQuery.textScalerOf(context).scale(FontSizes.sm) - FontSizes.sm),
            child: Listener(
              onPointerSignal: (event) {
                if (event is! PointerScrollEvent) return;
                if (!_sourcesScrollController.hasClients) return;
                final delta = event.scrollDelta.dx.abs() >=
                        event.scrollDelta.dy.abs()
                    ? event.scrollDelta.dx
                    : event.scrollDelta.dy;
                if (delta == 0) return;
                final pos = _sourcesScrollController.position;
                final target = (pos.pixels + delta).clamp(
                  pos.minScrollExtent,
                  pos.maxScrollExtent,
                );
                if (target != pos.pixels) {
                  _sourcesScrollController.jumpTo(target);
                }
              },
              child: ScrollConfiguration(
                behavior: ScrollConfiguration.of(context).copyWith(
                  dragDevices: const {
                    PointerDeviceKind.touch,
                    PointerDeviceKind.mouse,
                    PointerDeviceKind.trackpad,
                    PointerDeviceKind.stylus,
                    PointerDeviceKind.unknown,
                  },
                ),
                child: ListView.separated(
                  key: const ValueKey<String>('work-detail-sources-list'),
                  controller: _sourcesScrollController,
                  scrollDirection: Axis.horizontal,
                  itemCount: candidates.length,
                  separatorBuilder: (_, _) => const SizedBox(width: Sp.x2),
                  itemBuilder: (context, index) {
                    final candidate = candidates[index];
                    final selected = candidate.key == selectedKey;
                    return _buildSourceChip(
                      context,
                      candidate: candidate,
                      selected: selected,
                      colors: colors,
                    );
                  },
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildSourceChip(
    BuildContext context, {
    required _DetailSourceCandidate candidate,
    required bool selected,
    required ColorScheme colors,
  }) {
    final displayName = _displayNameFor(candidate);
    final hasOrigin =
        SourceOriginRegistry.primaryOriginOf(candidate.availabilityKey) != null;
    final statusText = _statusSubtitleFor(candidate);

    void handleSelectSource() {
      if (!_orderFrozen) {
        _freezeCurrentOrder();
      }
      unawaited(_selectCandidate(candidate, userInitiated: true));
    }

    final isTv = Device.isTv;
    final chip = Material(
      color: Colors.transparent,
      child: InkWell(
        key: ValueKey<String>('work-detail-source-${candidate.availabilityKey}'),
        canRequestFocus: !isTv,
        borderRadius: BorderRadius.circular(8),
        onTap: handleSelectSource,
        child: Container(
          constraints: const BoxConstraints(minWidth: 138, maxWidth: 230),
          padding: const EdgeInsets.symmetric(
            horizontal: Sp.x3,
            vertical: Sp.x1,
          ),
          decoration: BoxDecoration(
            color: selected
                ? colors.primaryContainer.withValues(alpha: 0.72)
                : colors.surfaceContainerLow,
            borderRadius: BorderRadius.circular(8),
            border: selected
                ? null
                : Border.all(
                    color: colors.outlineVariant.withValues(alpha: 0.5),
                    width: 1,
                  ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: FontSizes.sm,
                        fontWeight: selected
                            ? FontWeights.semibold
                            : FontWeights.regular,
                        letterSpacing: 0,
                        color: selected
                            ? colors.onPrimaryContainer
                            : colors.onSurface,
                      ),
                    ),
                  ),
                  if (selected) ...[
                    const SizedBox(width: 4),
                    Icon(
                      AppIcons.check_circle,
                      size: 14,
                      color: colors.primary,
                    ),
                  ] else if (_preprobingKeys.contains(candidate.key)) ...[
                    const SizedBox(width: 4),
                    SizedBox(
                      width: 10,
                      height: 10,
                      child: ui.CircularProgressIndicator(
                        strokeWidth: 1.5,
                        color: colors.primary,
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 5),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (hasOrigin) ...[
                    SourceOriginBadge.forProvider(
                      candidate.availabilityKey,
                      compact: true,
                      maxWidth: 72,
                    ),
                    const SizedBox(width: 4),
                  ],
                  Flexible(
                    child: Text(
                      statusText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: FontSizes.cap,
                        letterSpacing: 0,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    if (!isTv) return chip;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: TvFocusSurface(
        borderRadius: BorderRadius.circular(8),
        scaleOnFocus: false,
        excludeChildFocus: true,
        onActivate: handleSelectSource,
        child: chip,
      ),
    );
  }

  ({Widget controls, Widget body}) _buildEpisodesSection(
    BuildContext context, {
    required ColorScheme colors,
    required double availableWidth,
    required bool fixed,
  }) {
    final isTv = Device.isTv;
    final candidate = _selectedCandidate;
    final detail = _selectedDetail;
    final watchedIdx = _watchedEpisodeIndex;
    final cols = isTv
        ? math.max(4, math.min(5, (availableWidth / 184).floor()))
        : (availableWidth < 600
            ? math.min(4, episodeGridColumns(availableWidth, _episodes))
            : math.min(8, (availableWidth / 128).floor()));
    final useTvGroups = isTv && _episodes.length > _kTvEpisodeGroupSize;
    final groupCount = useTvGroups
        ? (_episodes.length + _kTvEpisodeGroupSize - 1) ~/ _kTvEpisodeGroupSize
        : 1;
    final activeGroup = useTvGroups
        ? _effectiveEpisodeGroupIndex(watchedIdx)
        : 0;
    final sliceStart = useTvGroups ? activeGroup * _kTvEpisodeGroupSize : 0;
    final sliceEnd = useTvGroups
        ? math.min(sliceStart + _kTvEpisodeGroupSize, _episodes.length)
        : _episodes.length;
    final visibleCount = math.max(0, sliceEnd - sliceStart);
    final watchedLabel =
        (isTv && watchedIdx != null && watchedIdx < _episodes.length)
            ? (_episodes[watchedIdx].title.trim().isEmpty
                ? '续看 第 ${watchedIdx + 1} 集'
                : '续看 ${_episodes[watchedIdx].title.trim()}')
            : null;

    Widget buildHeaderRow({
      String? singleQuality,
      bool singleFailed = false,
    }) {
      return Row(
        children: [
          Text(
            '选集',
            style: TextStyle(
              fontSize: FontSizes.base,
              fontWeight: FontWeights.semibold,
              letterSpacing: 0,
              color: colors.onSurface,
            ),
          ),
          if (_episodes.isNotEmpty) ...[
            const SizedBox(width: Sp.x2),
            Text(
              '共 ${_episodes.length} 集',
              style: TextStyle(
                fontSize: FontSizes.cap,
                letterSpacing: 0,
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
          if (singleQuality != null && singleQuality.isNotEmpty) ...[
            const SizedBox(width: Sp.x2),
            _buildSingleLineQualityBadge(
              quality: singleQuality,
              isInvalid: singleFailed || singleQuality == '无效',
              colors: colors,
            ),
          ],
          if (watchedLabel != null) ...[
            const SizedBox(width: Sp.x2),
            Container(
              key: const ValueKey<String>('work-detail-tv-watched-badge'),
              padding: const EdgeInsets.symmetric(
                horizontal: Sp.x2,
                vertical: 2,
              ),
              decoration: BoxDecoration(
                color: colors.primaryContainer.withValues(alpha: 0.75),
                borderRadius: Radii.rFull,
              ),
              child: Text(
                watchedLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: FontSizes.cap,
                  fontWeight: FontWeights.semibold,
                  letterSpacing: 0,
                  color: colors.onPrimaryContainer,
                ),
              ),
            ),
          ],
        ],
      );
    }

    final controls = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_lines.isNotEmpty && candidate != null && detail != null)
          LineQualityBuilder(
            provider: candidate.provider,
            contentId: candidate.mediaId,
            episodes: detail.episodes,
            extraLineEpisodes: _extraLineEpisodes,
            current: _loadingDetail || _episodes.isEmpty
                ? null
                : _episodes[watchedIdx ?? 0],
            onSnapshot: _handleLineQualitySnapshot,
            builder: (context, snapshot) {
              final quality = _lineQuality(candidate, detail, snapshot);
              if (_lines.length == 1) {
                final singleFlag = _probeFlagForLine(
                  candidate,
                  detail,
                  _lines.single,
                );
                return buildHeaderRow(
                  singleQuality: quality.label(singleFlag),
                  singleFailed: quality.isFailed(singleFlag),
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  buildHeaderRow(),
                  const SizedBox(height: Sp.x1),
                  SingleChildScrollView(
                    key: const ValueKey<String>('work-detail-lines-bar'),
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final line in _orderedLines(candidate, detail, quality))
                          Padding(
                            key: ValueKey(line.key),
                            padding: const EdgeInsets.only(right: Sp.x2),
                            child: _buildLinePill(
                              line: line,
                              quality: quality.label(
                                _probeFlagForLine(candidate, detail, line),
                              ),
                              selected: line.key == _selectedLineKey,
                              colors: colors,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              );
            },
          )
        else
          buildHeaderRow(),
        const SizedBox(height: Sp.x1),
        if (useTvGroups) ...[
          SingleChildScrollView(
            key: const ValueKey<String>('work-detail-tv-episode-groups'),
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (var groupIndex = 0;
                    groupIndex < groupCount;
                    groupIndex++) ...[
                  if (groupIndex > 0) const SizedBox(width: Sp.x2),
                  _buildTvEpisodeGroupTab(
                    groupIndex: groupIndex,
                    startEpisode: groupIndex * _kTvEpisodeGroupSize + 1,
                    endEpisode: math.min(
                      (groupIndex + 1) * _kTvEpisodeGroupSize,
                      _episodes.length,
                    ),
                    selected: groupIndex == activeGroup,
                    containsWatched: watchedIdx != null &&
                        watchedIdx >= groupIndex * _kTvEpisodeGroupSize &&
                        watchedIdx < (groupIndex + 1) * _kTvEpisodeGroupSize,
                    colors: colors,
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: Sp.x1),
        ],
      ],
    );
    if (_loadingDetail || _detailError != null || _episodes.isEmpty) {
      final status = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_loadingDetail)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: Sp.x6),
              child: Center(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 18,
                      height: 18,
                      child: ui.CircularProgressIndicator(
                        strokeWidth: 2,
                        color: colors.primary,
                      ),
                    ),
                    const SizedBox(width: Sp.x2),
                    Text(
                      '正在加载剧集列表…',
                      style: TextStyle(
                        fontSize: FontSizes.sm,
                        letterSpacing: 0,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            )
          else if (_detailError != null)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(Sp.x4),
              decoration: BoxDecoration(
                color: colors.surfaceContainerLow,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: colors.outlineVariant.withValues(alpha: 0.45),
                ),
              ),
              child: Text(
                _detailError!,
                style: TextStyle(
                  fontSize: FontSizes.sm,
                  letterSpacing: 0,
                  color: colors.onSurfaceVariant,
                ),
              ),
            )
          else
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(Sp.x4),
              decoration: BoxDecoration(
                color: colors.surfaceContainerLow,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                _searching ? '正在等待可用播放源返回剧集…' : '暂无可播放剧集',
                style: TextStyle(
                  fontSize: FontSizes.sm,
                  letterSpacing: 0,
                  color: colors.onSurfaceVariant,
                ),
              ),
            )
        ],
      );
      return (
        controls: controls,
        body: fixed
            ? SingleChildScrollView(child: status)
            : SliverToBoxAdapter(child: status),
      );
    }

    final gridDelegate = SliverGridDelegateWithFixedCrossAxisCount(
      crossAxisCount: cols,
      mainAxisSpacing: isTv ? Sp.x3 : Sp.x2,
      crossAxisSpacing: isTv ? Sp.x3 : Sp.x2,
      mainAxisExtent: isTv ? 54 : 42,
    );
    final tiles = SliverChildBuilderDelegate(
      (context, localIndex) {
        final index = sliceStart + localIndex;
        final ep = _episodes[index];
        final isWatched = watchedIdx == index;
        final labelWidget = Text(
          ep.title.trim().isEmpty ? '第 ${index + 1} 集' : ep.title.trim(),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: FontSizes.sm,
            fontWeight:
                isWatched ? FontWeights.semibold : FontWeights.regular,
            letterSpacing: 0,
            color: isWatched
                ? colors.onPrimaryContainer
                : colors.onSurface,
          ),
        );
        final tile = Material(
          color: Colors.transparent,
          child: InkWell(
            key: ValueKey<String>('work-detail-ep-${ep.id}'),
            canRequestFocus: !isTv,
            borderRadius: BorderRadius.circular(isTv ? 8 : 6),
            onTap: () => _playAtIndex(index),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: Sp.x2),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: isWatched
                    ? colors.primaryContainer.withValues(alpha: 0.80)
                    : colors.surfaceContainerLow,
                borderRadius: BorderRadius.circular(isTv ? 8 : 6),
                border: isWatched
                    ? null
                    : Border.all(
                        color: colors.outlineVariant.withValues(alpha: 0.45),
                        width: 1,
                      ),
              ),
              child: labelWidget,
            ),
          ),
        );
        if (!isTv) return tile;
        return TvFocusSurface(
          borderRadius: BorderRadius.circular(8),
          scaleOnFocus: false,
          excludeChildFocus: true,
          onActivate: () => _playAtIndex(index),
          child: tile,
        );
      },
      childCount: visibleCount,
    );
    const key = ValueKey('work-detail-episodes-grid');
    return (
      controls: controls,
      body: fixed
          ? KeyedSubtree(
              key: ValueKey((_selectedKey, _selectedLineKey, activeGroup)),
              child: GridView.custom(
                key: key,
                primary: false,
                padding: EdgeInsets.zero,
                gridDelegate: gridDelegate,
                childrenDelegate: tiles,
              ),
            )
          : SliverGrid(key: key, gridDelegate: gridDelegate, delegate: tiles),
    );
  }

  Widget _buildTvEpisodeGroupTab({
    required int groupIndex,
    required int startEpisode,
    required int endEpisode,
    required bool selected,
    required bool containsWatched,
    required ColorScheme colors,
  }) {
    final rangeLabel = '$startEpisode-$endEpisode';
    void selectGroup() {
      if (_manualEpisodeGroupIndex == groupIndex) return;
      setState(() => _manualEpisodeGroupIndex = groupIndex);
    }

    final pill = Material(
      color: Colors.transparent,
      child: InkWell(
        key: ValueKey<String>('work-detail-ep-group-$rangeLabel'),
        canRequestFocus: false,
        borderRadius: Radii.rFull,
        onTap: selectGroup,
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: Sp.x4,
            vertical: Sp.x2,
          ),
          decoration: BoxDecoration(
            color: selected
                ? colors.primary
                : (containsWatched
                    ? colors.primaryContainer.withValues(alpha: 0.55)
                    : colors.surfaceContainerHighest.withValues(alpha: 0.72)),
            borderRadius: Radii.rFull,
            border: (selected || containsWatched)
                ? null
                : Border.all(
                    color: colors.outlineVariant.withValues(alpha: 0.45),
                  ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                rangeLabel,
                style: TextStyle(
                  fontSize: FontSizes.sm,
                  fontWeight:
                      selected ? FontWeights.semibold : FontWeights.regular,
                  letterSpacing: 0,
                  color: selected ? colors.onPrimary : colors.onSurface,
                ),
              ),
              if (containsWatched) ...[
                const SizedBox(width: 6),
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: selected ? colors.onPrimary : colors.primary,
                    shape: BoxShape.circle,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: TvFocusSurface(
        borderRadius: Radii.rFull,
        scaleOnFocus: false,
        excludeChildFocus: true,
        onActivate: selectGroup,
        child: pill,
      ),
    );
  }

  Widget _buildSingleLineQualityBadge({
    required String quality,
    required bool isInvalid,
    required ColorScheme colors,
  }) {
    return Container(
      key: const ValueKey<String>('work-detail-single-line-quality'),
      padding: const EdgeInsets.symmetric(horizontal: Sp.x2, vertical: 2),
      decoration: BoxDecoration(
        color: isInvalid
            ? colors.errorContainer.withValues(alpha: 0.75)
            : colors.primary.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        quality,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: FontSizes.cap,
          fontWeight: FontWeights.semibold,
          letterSpacing: 0,
          color: isInvalid ? colors.onErrorContainer : colors.primary,
        ),
      ),
    );
  }

  List<_LineOption> _orderedLines(_DetailSourceCandidate candidate,
      MediaDetail detail, LineQualitySnapshot quality) {
    final hasQualitySignal = quality.hasMeasuredHeight ||
        quality.readings.values.any((reading) => reading.failed);
    if (!_sessionLineOrderFrozen &&
        (_manualLinePickedKey == null ||
            _lineOrder.isEmpty ||
            hasQualitySignal)) {
      final sorted = quality.sorted(
        _lines,
        (l) => _probeFlagForLine(candidate, detail, l),
      );
      final nextOrder = [for (final line in sorted) line.lineCode];
      final changed = nextOrder.length != _lineOrder.length ||
          [for (var i = 0; i < nextOrder.length; i++) nextOrder[i] != _lineOrder[i]]
              .any((diff) => diff);
      _lineOrder = nextOrder;
      if (hasQualitySignal && changed && _manualLinePickedKey != null) {
        UiPrefs.rememberPlaybackOrder('lines:${candidate.key}', _lineOrder);
      }
      return sorted;
    }
    final available = {for (final line in _lines) line.lineCode: line};
    final ordered = <_LineOption>[
      for (final code in _lineOrder)
        if (available.remove(code) case final _LineOption line) line,
      ...available.values,
    ];
    if (_lineOrder.isEmpty) {
      _lineOrder = [for (final line in ordered) line.lineCode];
    }
    return ordered;
  }

  Widget _buildLinePill({
    required _LineOption line,
    required String? quality,
    required bool selected,
    required ColorScheme colors,
  }) {
    final isInvalid = quality == '无效';
    final label = line.count > 0 ? '${line.label} (${line.count})' : line.label;
    final textWidget = Text(
      quality == null ? label : '$label · $quality',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: FontSizes.cap,
        fontWeight: selected ? FontWeights.semibold : FontWeights.regular,
        letterSpacing: 0,
        color: selected
            ? (isInvalid ? colors.onErrorContainer : colors.onPrimary)
            : colors.onSurfaceVariant.withValues(
                alpha: isInvalid ? 0.55 : 1.0,
              ),
      ),
    );
    final isTv = Device.isTv;
    final pill = Material(
      color: Colors.transparent,
      child: InkWell(
        key: ValueKey<String>('work-detail-line-${line.key}'),
        canRequestFocus: !isTv,
        borderRadius: BorderRadius.circular(999),
        onTap: () => unawaited(_selectLine(line)),
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: Sp.x3,
            vertical: 6,
          ),
          decoration: BoxDecoration(
            color: selected
                ? (isInvalid ? colors.errorContainer : colors.primary)
                : colors.surfaceContainerHighest.withValues(
                    alpha: isInvalid ? 0.35 : 0.65,
                  ),
            borderRadius: BorderRadius.circular(999),
          ),
          child: textWidget,
        ),
      ),
    );
    if (!isTv) return pill;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: TvFocusSurface(
        borderRadius: Radii.rFull,
        scaleOnFocus: false,
        excludeChildFocus: true,
        onActivate: () => unawaited(_selectLine(line)),
        child: pill,
      ),
    );
  }
}

final RegExp _kSynopsisHtmlTagRe = RegExp(r'<[^>]*>');
final RegExp _kSynopsisBrTagRe = RegExp(r'<br\s*/?>', caseSensitive: false);
final RegExp _kSynopsisPCloseTagRe = RegExp(r'</p\s*>', caseSensitive: false);
final RegExp _kSynopsisNumEntityRe = RegExp(r'&#(?:x([0-9a-fA-F]+)|(\d+));');
final RegExp _kSynopsisStrayAmpSemiRe = RegExp(r'^[\s\u3000]*(?:&amp;[\s\u3000]*;?)+[\s\u3000;]*');
final RegExp _kSynopsisLeadingBlankRe = RegExp(r'^[\s\u3000\u00A0\u2002\u2003;]+');
final RegExp _kSynopsisMultiSpaceRe = RegExp(r'[ \t\u00A0\u2002\u2003\u3000]+');
final RegExp _kSynopsisMultiNewlineRe = RegExp(r'\n{3,}');

/// 清洗上游详情简介：剥离 HTML 标签、循环解码多重转义实体并规整空白。
String sanitizeWorkSynopsis(String raw) {
  if (raw.isEmpty) return '';
  var text = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  for (var round = 0; round < 3; round++) {
    final next = _decodeHtmlEntitiesOnce(text);
    if (next == text) break;
    text = next;
  }
  text = text
      .replaceAll(_kSynopsisBrTagRe, '\n')
      .replaceAll(_kSynopsisPCloseTagRe, '\n')
      .replaceAll(_kSynopsisHtmlTagRe, '')
      .replaceAll(_kSynopsisStrayAmpSemiRe, '')
      .replaceAll(_kSynopsisLeadingBlankRe, '');
  final lines = text
      .split('\n')
      .map((line) => line.replaceAll(_kSynopsisMultiSpaceRe, ' ').trim())
      .where((line) => line.isNotEmpty)
      .toList(growable: false);
  return lines.join('\n').replaceAll(_kSynopsisMultiNewlineRe, '\n\n').trim();
}

String _decodeHtmlEntitiesOnce(String input) {
  var out = input
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&emsp;', ' ')
      .replaceAll('&ensp;', ' ')
      .replaceAll('&thinsp;', ' ')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&#39;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&');
  out = out.replaceAllMapped(_kSynopsisNumEntityRe, (match) {
    final hex = match.group(1);
    final dec = match.group(2);
    final code = hex != null ? int.tryParse(hex, radix: 16) : int.tryParse(dec ?? '');
    if (code == null || code <= 0 || code > 0x10FFFF) return match.group(0)!;
    if (code == 0xA0 || code == 0x2002 || code == 0x2003 || code == 0x3000) {
      return ' ';
    }
    return String.fromCharCode(code);
  });
  return out;
}

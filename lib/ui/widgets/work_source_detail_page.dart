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
import '../../core/work_search_cache.dart';
import '../../design/icons/app_icons.dart';
import '../detail_page.dart' show episodeGridColumns;
import '../tokens.dart';
import '../tv/tv_focus_surface.dart';
import 'cover_image.dart';
import 'line_quality_builder.dart';
import 'miuix_controls.dart' as ui;
import 'provider_name.dart';
import 'source_origin_badge.dart';
import 'source_pan_badge.dart';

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
  const _DetailSourceCandidate({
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
    this.panAuthStatusRunner,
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
  static DoubanPanAuthStatusRunner? debugPanAuthStatusRunner;

  @visibleForTesting
  static void debugResetRunners() {
    debugSearchRunner = null;
    debugHistoryRunner = null;
    debugProgressRunner = null;
    debugFavoritesRunner = null;
    debugSetFavoriteRunner = null;
    debugSetFollowingRunner = null;
    debugProviderNameRunner = null;
    debugPanAuthStatusRunner = null;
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
  final DoubanPanAuthStatusRunner? panAuthStatusRunner;

  @override
  State<WorkSourceDetailPage> createState() => _WorkSourceDetailPageState();
}

class _WorkSourceDetailPageState extends State<WorkSourceDetailPage> {
  final Map<String, _DetailSourceCandidate> _candidatesByKey =
      <String, _DetailSourceCandidate>{};
  final Map<String, MediaDetail> _detailCache = <String, MediaDetail>{};
  final _pendingDetails = <String, Future<MediaDetail>>{};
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
  List<Episode> _episodes = const <Episode>[];
  Map<String, List<Episode>> _extraLineEpisodes = const <String, List<Episode>>{};

  bool _synopsisExpanded = false;
  bool _favorited = false;
  bool _following = false;
  bool _busyFavorite = false;
  bool _busyFollowing = false;

  HistoryEntry? _matchedHistory;
  Progress? _matchedProgress;
  Set<String>? _loggedInPanKinds;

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
    if (isDoubanProviderId(normalized)) return true;
    final status = SourceAvailabilityStore.of(providerId)?.status;
    return status == SourceAvailabilityStatus.catalogOnly ||
        status == SourceAvailabilityStatus.demoReadonly;
  }

  static int _similarityTier(double score) {
    if (score >= 0.85) return 3;
    if (score >= 0.55) return 2;
    if (score >= 0.30) return 1;
    return 0;
  }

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
    if (_needsPanLogin(candidate, displayName) ||
        status == SourceAvailabilityStatus.loginRequired) {
      return 2;
    }
    final hasMeasured =
        entryQuality != null && entryQuality.available && entryQuality.maxHeight > 0;
    if (!hasMeasured && _isPanSource(candidate, displayName)) {
      return 1;
    }
    return 0;
  }

  bool _isPanSource(_DetailSourceCandidate candidate, String displayName) {
    if (sourcePanLabel(providerId: candidate.availabilityKey) != null) {
      return true;
    }
    if (detectPanKindForSource(
          candidate.availabilityKey,
          providerName: displayName,
        ) !=
        null) {
      return true;
    }
    if (detectPanKindForSource(candidate.provider, providerName: displayName) !=
        null) {
      return true;
    }
    return false;
  }

  int _compareCandidates(
    _DetailSourceCandidate a,
    _DetailSourceCandidate b, {
    bool honorPreferred = true,
  }) {
    final tierCmp =
        _similarityTier(b.similarity).compareTo(_similarityTier(a.similarity));
    if (tierCmp != 0) return tierCmp;

    final nameA = _displayNameFor(a);
    final nameB = _displayNameFor(b);
    final entryA = EntryQualityCache.recordOf(a.provider, a.mediaId);
    final entryB = EntryQualityCache.recordOf(b.provider, b.mediaId);

    final playA = _playabilityRankForCandidate(a, nameA, entryA);
    final playB = _playabilityRankForCandidate(b, nameB, entryB);
    if (playA != playB) {
      return playA.compareTo(playB);
    }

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

  List<_DetailSourceCandidate> get _sortedCandidates {
    final list = _candidatesByKey.values.toList(growable: false)
      ..sort((a, b) => _compareCandidates(a, b, honorPreferred: true));
    return list;
  }

  List<_DetailSourceCandidate> get _qualitySortedCandidates {
    final list = _candidatesByKey.values.toList(growable: false)
      ..sort((a, b) => _compareCandidates(a, b, honorPreferred: false));
    return list;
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

  bool get _hasBetterQualityOrder {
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
    setState(() {
      _frozenCandidateOrder = <String>[for (final c in reordered) c.key];
      _orderFrozen = true;
    });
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
      final preferred = initialSorted.where((c) => c.isPreferred).firstOrNull;
      _selectedKey = preferred?.key ??
          (initialSorted.isEmpty ? null : initialSorted.first.key);
    }
    unawaited(_loadHistoryAndLibrary());
    unawaited(_loadPanAuthStatus());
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

  Future<void> _loadPanAuthStatus() async {
    final runner = widget.panAuthStatusRunner ??
        WorkSourceDetailPage.debugPanAuthStatusRunner ??
        widget.resolver.panAuthStatusRunner;
    final kinds = await DoubanAutoPlayResolver.loadLoggedInPanKinds(
      runner: runner,
    );
    if (_disposed || !mounted || kinds == null) return;
    setState(() => _loggedInPanKinds = kinds);
  }

  bool _needsPanLogin(_DetailSourceCandidate candidate, String displayName) {
    final logged = _loggedInPanKinds;
    if (logged == null) return false;
    final kind = detectPanKindForSource(
          candidate.availabilityKey,
          providerName: displayName,
        ) ??
        detectPanKindForSource(candidate.provider, providerName: displayName);
    if (kind == null || isAnonymousPlayablePanKind(kind)) return false;
    return !logged.contains(kind);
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

  void _seedInitialHits() {
    if (widget.initialHits.isEmpty) return;
    final keyword = widget.item.title.trim();
    final preferProvider = widget.preferProvider?.trim() ?? '';
    for (final hit in widget.initialHits) {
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
          : titleSimilarity(keyword, hit.item.title);
      final isPreferred = preferProvider.isNotEmpty &&
          (provider == preferProvider || availKey == preferProvider);
      final cover = firstNonEmptyCover([hit.item.cover, widget.item.cover]);
      if (cover != null) {
        WorkCoverCache.remember(
          provider: provider,
          id: mediaId,
          title: hit.item.title.trim().isNotEmpty ? hit.item.title : keyword,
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

  static int _episodeHintScore(String? note) {
    if (note == null || note.trim().isEmpty) return 0;
    final m = RegExp(r'(\d+)').firstMatch(note);
    if (m != null) {
      return int.tryParse(m.group(1) ?? '') ?? 1;
    }
    return 1;
  }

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
    final incomingHint = _episodeHintScore(incoming.note);
    final existingHint = _episodeHintScore(existing.note);
    if (incomingHint != existingHint) {
      return incomingHint > existingHint;
    }
    return false;
  }

  bool _upsertCandidate(_DetailSourceCandidate incoming) {
    final existing = _candidatesByKey[incoming.key];
    if (existing != null) {
      if (incoming.similarity > existing.similarity) {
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
      if (_isBetterSameProviderCandidate(incoming, duplicate)) {
        _candidatesByKey.remove(duplicate.key);
        _candidatesByKey[incoming.key] = incoming.copyWith(
          cover: firstNonEmptyCover([incoming.cover, duplicate.cover]),
          note: incoming.note ?? duplicate.note,
          year: incoming.year ?? duplicate.year,
        );
        if (_selectedKey == duplicate.key) {
          _selectedKey = incoming.key;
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
    HistoryEntry? matchedHistory;
    for (final h in sortedHistory) {
      if (h.provider.trim() == itemProvider &&
          h.nativeId.trim() == itemMediaId &&
          itemProvider.isNotEmpty &&
          itemMediaId.isNotEmpty) {
        matchedHistory = h;
        break;
      }
    }
    if (matchedHistory == null && targetTitle.isNotEmpty) {
      for (final h in sortedHistory) {
        if (h.provider == kProgressLocalProvider) continue;
        if (titleSimilarity(targetTitle, h.title) >= 0.90) {
          matchedHistory = h;
          break;
        }
      }
    }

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
    } else if (itemProvider.isNotEmpty &&
        itemMediaId.isNotEmpty &&
        !_isExcludedProvider(itemProvider)) {
      try {
        matchedProgress = await runProgress(itemProvider, itemMediaId);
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
      _episodesCache.clear();
      _pendingDetails.clear();
      _pendingEpisodes.clear();
      _invalidatedKeys.clear();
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
            .where((item) => isRelevantWorkMatch(keyword, item.title))
            .toList(growable: false);
        final ranked = rankItemsByTitleDesc(keyword, relevantItems);
        for (final hit in ranked.take(2)) {
          final (provider, mediaId) = _splitMediaKey(hit.id, ev.provider);
          if (provider.isEmpty || mediaId.isEmpty) continue;
          if (_isExcludedProvider(provider)) continue;
          final availKey = _availabilityKeyFor(provider, hit.id);
          if (_isExcludedProvider(availKey)) continue;
          final key = '$provider|$mediaId';
          final sim = titleSimilarity(keyword, hit.title);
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
        final autoSelect = _selectedKey == null && _candidatesByKey.isNotEmpty;
        setState(() {
          if (autoSelect) {
            _selectedKey = _sortedCandidates.first.key;
          }
        });
        if (autoSelect) {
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
          setState(() {
            _searching = false;
          });
          unawaited(_preprobeCandidates());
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
        setState(() {
          _searching = false;
        });
        unawaited(_preprobeCandidates());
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
    if (sourcePanLabel(providerId: candidate.availabilityKey) != null ||
        detectPanKindForSource(
              candidate.availabilityKey,
              providerName: displayName,
            ) !=
            null ||
        detectPanKindForSource(candidate.provider, providerName: displayName) !=
            null) {
      return false;
    }
    if (_needsPanLogin(candidate, displayName)) return false;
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

  Future<MediaDetail> _fetchCandidateDetail(_DetailSourceCandidate candidate) {
    return _pendingDetails.putIfAbsent(candidate.key, () {
      return widget.resolver
          .fetchDetail(candidate.provider, candidate.mediaId)
          .whenComplete(() {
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
        if (episodes.isNotEmpty && !_disposed) {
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
      MediaDetail detail;
      final cachedDetail = _detailCache[candidate.key];
      if (cachedDetail != null) {
        detail = cachedDetail;
      } else {
        detail = await _fetchCandidateDetail(candidate);
        if (_disposed || !mounted || epoch != _preprobeEpoch) return;
        _detailCache[candidate.key] = detail;
      }

      final lines = _buildLines(detail);
      final extraLineEpisodes = <String, List<Episode>>{};
      Episode? anchorEpisode;

      if (lines.isNotEmpty) {
        final targetLines = lines.take(_preprobeLinesPerSource).toList(growable: false);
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
        timeout: const Duration(seconds: 7),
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
    if (lines.length <= 1 && detail.episodes.length > 1) return true;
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
    var hasFailed = false;
    int? failedLatencyMs;
    for (final reading in snapshot.readings.values) {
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

  Future<void> _selectCandidate(
    _DetailSourceCandidate candidate, {
    bool forceReload = false,
  }) async {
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
      _manualLinePickedKey = null;
      _manualEpisodeGroupIndex = null;
      _episodes = const <Episode>[];
      _extraLineEpisodes = const <String, List<Episode>>{};
    });

    MediaDetail detail;
    try {
      detail = await _fetchCandidateDetail(candidate);
      _detailCache[candidate.key] = detail;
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

    final lines = _buildLines(detail);
    final firstLine = lines.isEmpty ? null : lines.first;
    if (lines.isEmpty &&
        detail.episodes.every((e) => e.id.trim().isEmpty)) {
      final recovered = _handleInvalidatedCandidate(candidate);
      if (recovered) return;
    }
    setState(() {
      _selectedDetail = detail;
      _lines = lines;
      _selectedLineKey = firstLine?.key;
    });

    final resolvedEpisodes = await _loadLineEpisodes(
      candidate: candidate,
      detail: detail,
      line: firstLine,
      epoch: epoch,
      bypassEpisodesCache: _fromSearchCache || forceReload,
    );
    if (_disposed || !mounted || epoch != _detailEpoch) return;
    if (resolvedEpisodes.isEmpty) {
      var foundAlternateLine = false;
      for (final altLine in lines.skip(1)) {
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
    final readings = Map.of(snapshot.readings);
    for (final line in _lines) {
      final flag = _probeFlagForLine(candidate, detail, line);
      if (!snapshot.isFailed(flag)) continue;
      if (line.count > 1 ||
          (line.key == _selectedLineKey && _episodes.length > 1) ||
          (_extraLineEpisodes[flag]?.length ?? 0) > 1 ||
          (_resolveInlineOrCachedEpisodes(candidate, detail, line)?.length ?? 0) > 1) {
        readings.remove(flag);
      }
    }
    return LineQualitySnapshot(readings);
  }

  void _handleLineQualitySnapshot(LineQualitySnapshot snapshot) {
    if (_disposed || !mounted || _loadingDetail) return;
    final candidate = _selectedCandidate;
    final detail = _selectedDetail;
    if (candidate == null || detail == null) return;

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
    final sorted = quality.sorted(
      _lines,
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

  int? get _watchedEpisodeIndex {
    if (_episodes.isEmpty) return null;
    final wantId = _matchedProgress?.episodeId?.trim() ?? '';
    if (wantId.isNotEmpty) {
      for (var i = 0; i < _episodes.length; i++) {
        if (_episodes[i].id.trim() == wantId) return i;
      }
    }
    final wantTitle =
        (_matchedProgress?.episodeTitle ?? _matchedHistory?.episodeTitle ?? '')
            .trim();
    if (wantTitle.isNotEmpty) {
      final normWant = wantTitle.replaceAll(RegExp(r'\s+'), '').toLowerCase();
      for (var i = 0; i < _episodes.length; i++) {
        final epTitle = _episodes[i].title.trim();
        if (epTitle == wantTitle ||
            epTitle.replaceAll(RegExp(r'\s+'), '').toLowerCase() == normWant) {
          return i;
        }
      }
    }
    return null;
  }

  String get _primaryPlayLabel {
    final epTitle =
        (_matchedProgress?.episodeTitle ?? _matchedHistory?.episodeTitle ?? '')
            .trim();
    if (_matchedHistory != null || _matchedProgress != null) {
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
        resumePosition: isHistoryEp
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
    addCandidate(
      WorkCoverCache.lookup(
        provider: _selectedCandidate?.provider ?? widget.preferProvider,
        id: _selectedCandidate?.mediaId ?? widget.item.id,
        title: _effectiveTitle,
      ),
    );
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
    final cached = _detailCache[candidate.key];
    if (cached != null && cached.episodes.isNotEmpty) {
      return '${cached.episodes.length} 集';
    }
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
          return CustomScrollView(
            slivers: [
              SliverToBoxAdapter(
                child: _buildHeaderSection(
                  context,
                  colors: colors,
                  isDark: isDark,
                  isWide: isWide,
                  horizontalPad: horizontalPad,
                ),
              ),
              SliverToBoxAdapter(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1200),
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(
                        horizontalPad,
                        Sp.x5,
                        horizontalPad,
                        Sp.x8 + MediaQuery.paddingOf(context).bottom,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _buildSourcesRow(context, colors: colors),
                          const SizedBox(height: Sp.x5),
                          _buildEpisodesSection(
                            context,
                            colors: colors,
                            availableWidth:
                                math.min(width, 1200) - horizontalPad * 2,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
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
    final posterWidth = isWide ? 168.0 : 104.0;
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
                  Sp.x2,
                  horizontalPad,
                  Sp.x5,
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
                    const SizedBox(height: Sp.x4),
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
                      const SizedBox(height: Sp.x3),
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
          maxLines: 2,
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
          const SizedBox(height: Sp.x2),
          Wrap(
            spacing: Sp.x2,
            runSpacing: Sp.x2,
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
        if (cast.isNotEmpty) ...[
          const SizedBox(height: Sp.x3),
          Text(
            cast,
            maxLines: 2,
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
          const SizedBox(height: Sp.x2),
          LayoutBuilder(
            builder: (context, constraints) {
              final synopsisStyle = TextStyle(
                fontSize: FontSizes.sm,
                height: 1.5,
                letterSpacing: 0,
                color: colors.onSurface.withValues(alpha: 0.86),
              );
              final maxWidth = constraints.maxWidth.isFinite &&
                      constraints.maxWidth > 0
                  ? constraints.maxWidth
                  : double.infinity;
              final painter = TextPainter(
                text: TextSpan(text: synopsis, style: synopsisStyle),
                maxLines: 3,
                textDirection: Directionality.of(context),
                textScaler: MediaQuery.textScalerOf(context),
              )..layout(maxWidth: maxWidth);
              final canExpand = painter.didExceedMaxLines;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    synopsis,
                    key: const ValueKey<String>('work-detail-synopsis'),
                    maxLines: _synopsisExpanded ? null : 3,
                    overflow: _synopsisExpanded
                        ? TextOverflow.visible
                        : TextOverflow.ellipsis,
                    style: synopsisStyle,
                  ),
                  if (canExpand || _synopsisExpanded) ...[
                    const SizedBox(height: 2),
                    Builder(
                      builder: (_) {
                        final toggle = GestureDetector(
                          key: const ValueKey<String>(
                            'work-detail-synopsis-toggle',
                          ),
                          onTap: () => setState(
                            () => _synopsisExpanded = !_synopsisExpanded,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                _synopsisExpanded ? '收起简介' : '展开简介',
                                style: TextStyle(
                                  fontSize: FontSizes.cap,
                                  fontWeight: FontWeights.semibold,
                                  letterSpacing: 0,
                                  color: colors.primary,
                                ),
                              ),
                              Icon(
                                _synopsisExpanded
                                    ? AppIcons.expand_less
                                    : AppIcons.expand_more,
                                size: 16,
                                color: colors.primary,
                              ),
                            ],
                          ),
                        );
                        if (!Device.isTv) return toggle;
                        return TvFocusSurface(
                          borderRadius: BorderRadius.circular(6),
                          scaleOnFocus: false,
                          onActivate: () => setState(
                            () => _synopsisExpanded = !_synopsisExpanded,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 2,
                            ),
                            child: toggle,
                          ),
                        );
                      },
                    ),
                  ],
                ],
              );
            },
          ),
        ],
        if (isWide) ...[
          const SizedBox(height: Sp.x4),
          _buildActionButtons(isWide: true),
        ],
      ],
    );
  }

  Widget _buildActionButtons({required bool isWide}) {
    final compactStyle = isWide
        ? null
        : ui.OutlinedButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: Sp.x3, vertical: Sp.x2),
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
            Text(
              _searching
                  ? '已找到 ${candidates.length} 个（检索并测速中…）'
                  : (_preprobeActiveWorkers > 0
                        ? '共 ${candidates.length} 个可用源（测速中…）'
                        : '共 ${candidates.length} 个可用源'),
              key: const ValueKey<String>('work-detail-sources-count'),
              style: TextStyle(
                fontSize: FontSizes.cap,
                letterSpacing: 0,
                color: colors.onSurfaceVariant,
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
        const SizedBox(height: Sp.x3),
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
              style: TextStyle(
                fontSize: FontSizes.sm,
                letterSpacing: 0,
                color: colors.onSurfaceVariant,
              ),
            ),
          )
        else
          SizedBox(
            height: Device.isTv ? 86 : 76,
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

  List<String> _detectedPanLabelsForCandidate(
    _DetailSourceCandidate candidate,
  ) {
    final detail = _detailCache[candidate.key];
    if (detail == null) return const <String>[];
    final detected = <String>{};

    void collectEpisode(Episode ep) {
      final label = episodePanLabel(
        providerId: candidate.availabilityKey,
        episode: ep,
      );
      if (label != null && label != '网盘') {
        detected.add(label);
      }
    }

    for (final ep in detail.episodes) {
      collectEpisode(ep);
    }
    for (final src in detail.sources) {
      for (final flat in src.flattened) {
        final code = flat.code.trim();
        if (code.isNotEmpty) {
          final cached = _episodesCache['${candidate.key}|$code'];
          if (cached != null) {
            for (final ep in cached) {
              collectEpisode(ep);
            }
          }
        }
        final fromName =
            panLabelFromText(flat.label) ?? panLabelFromText(flat.code);
        if (fromName != null && fromName != '网盘') {
          detected.add(fromName);
        }
      }
    }
    if (candidate.key == _selectedKey) {
      for (final ep in _episodes) {
        collectEpisode(ep);
      }
    }
    return detected.toList(growable: false);
  }

  String? _linePanLabelFor(
    _DetailSourceCandidate candidate,
    MediaDetail detail,
    _LineOption line,
  ) {
    final eps = _resolveInlineOrCachedEpisodes(candidate, detail, line) ??
        _extraLineEpisodes[_probeFlagForLine(candidate, detail, line)];
    if (eps != null && eps.isNotEmpty) {
      final fromFirst = episodePanLabel(
        providerId: candidate.availabilityKey,
        episode: eps.first,
      );
      if (fromFirst != null && fromFirst != '网盘') return fromFirst;
    }
    final fromLineText = panLabelFromText(line.label) ??
        panLabelFromText(line.flag) ??
        panLabelFromText(line.sourceCode);
    if (fromLineText != null && fromLineText != '网盘') return fromLineText;
    if (eps == null || eps.isEmpty) {
      final sourceLabel = sourcePanLabel(providerId: candidate.availabilityKey);
      if (sourceLabel != null && sourceLabel != '网盘') return sourceLabel;
    }
    return null;
  }

  String? _singleLinePanLabel(
    _DetailSourceCandidate? candidate,
    MediaDetail? detail,
  ) {
    if (candidate == null || _lines.length > 1 || _episodes.isEmpty) {
      return null;
    }
    final detected = <String>{};
    for (final ep in _episodes) {
      final label = episodePanLabel(
        providerId: candidate.availabilityKey,
        episode: ep,
      );
      if (label == null || label == '网盘') {
        detected.clear();
        break;
      }
      detected.add(label);
      if (detected.length > 1) return null;
    }
    if (detected.length == 1) return detected.single;
    if (_lines.length == 1 && detail != null) {
      return panLabelFromText(_lines.single.label) ??
          panLabelFromText(_lines.single.flag);
    }
    return null;
  }

  Widget _buildSourcePanIndicator(
    _DetailSourceCandidate candidate,
    String panLabel,
  ) {
    if (panLabel != '网盘') {
      return SourcePanBadge(label: panLabel);
    }
    final detected = _detectedPanLabelsForCandidate(candidate);
    if (detected.isEmpty) {
      return SourcePanBadge(label: panLabel);
    }
    if (detected.length == 1) {
      return SourcePanBadge(label: detected.single);
    }
    final visible = detected.take(3).toList(growable: false);
    final tooltipText = '包含：${detected.join('、')}';
    return ui.Tooltip(
      message: tooltipText,
      child: Semantics(
        label: tooltipText,
        excludeSemantics: true,
        child: Row(
          key: ValueKey<String>(
            'work-detail-source-pans-${candidate.availabilityKey}',
          ),
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < visible.length; i++) ...[
              if (i > 0) const SizedBox(width: 3),
              PanDriveIcon(labelOrKind: visible[i], size: 14),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSourceChip(
    BuildContext context, {
    required _DetailSourceCandidate candidate,
    required bool selected,
    required ColorScheme colors,
  }) {
    final displayName = _displayNameFor(candidate);
    final panLabel = sourcePanLabel(providerId: candidate.availabilityKey);
    final needsPanLogin = _needsPanLogin(candidate, displayName);
    final hasOrigin =
        SourceOriginRegistry.primaryOriginOf(candidate.availabilityKey) != null;
    final statusText = _statusSubtitleFor(candidate);
    final showStatusText = !(needsPanLogin && statusText == '需登录');

    void handleSelectSource() {
      if (!_orderFrozen) {
        _freezeCurrentOrder();
      }
      unawaited(_selectCandidate(candidate));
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
            vertical: Sp.x2,
          ),
          decoration: BoxDecoration(
            color: selected
                ? colors.primaryContainer.withValues(alpha: 0.72)
                : colors.surfaceContainerLow,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: selected
                  ? colors.primary
                  : colors.outlineVariant.withValues(alpha: 0.5),
              width: selected ? 1.5 : 1,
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
                  if (panLabel != null) ...[
                    _buildSourcePanIndicator(candidate, panLabel),
                    const SizedBox(width: 4),
                  ],
                  if (needsPanLogin) ...[
                    Container(
                      key: ValueKey<String>(
                        'work-detail-pan-login-hint-${candidate.availabilityKey}',
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: colors.surfaceContainerHighest.withValues(
                          alpha: 0.75,
                        ),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        '需登录',
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 10,
                          letterSpacing: 0,
                          color: colors.onSurfaceVariant.withValues(
                            alpha: 0.85,
                          ),
                        ),
                      ),
                    ),
                    if (showStatusText) const SizedBox(width: 4),
                  ],
                  if (showStatusText)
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

  Widget _buildEpisodesSection(
    BuildContext context, {
    required ColorScheme colors,
    required double availableWidth,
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
    final singlePanLabel = _singleLinePanLabel(candidate, detail);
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
      String? panLabel,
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
          if (panLabel != null) ...[
            const SizedBox(width: Sp.x2),
            SourcePanBadge(
              key: const ValueKey<String>('work-detail-single-line-pan'),
              label: panLabel,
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

    return Column(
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
                  panLabel: singlePanLabel,
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  buildHeaderRow(),
                  const SizedBox(height: Sp.x3),
                  SingleChildScrollView(
                    key: const ValueKey<String>('work-detail-lines-bar'),
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final line in quality.sorted(
                          _lines,
                          (l) => _probeFlagForLine(candidate, detail, l),
                        ))
                          Padding(
                            key: ValueKey(line.key),
                            padding: const EdgeInsets.only(right: Sp.x2),
                            child: _buildLinePill(
                              line: line,
                              quality: quality.label(
                                _probeFlagForLine(candidate, detail, line),
                              ),
                              panLabel: _linePanLabelFor(
                                candidate,
                                detail,
                                line,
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
          buildHeaderRow(panLabel: singlePanLabel),
        const SizedBox(height: Sp.x3),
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
        else if (_episodes.isEmpty)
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
        else ...[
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
            const SizedBox(height: Sp.x3),
          ],
          GridView.builder(
            key: const ValueKey<String>('work-detail-episodes-grid'),
            padding: EdgeInsets.zero,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: visibleCount,
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: cols,
              mainAxisSpacing: isTv ? Sp.x3 : Sp.x2,
              crossAxisSpacing: isTv ? Sp.x3 : Sp.x2,
              mainAxisExtent: isTv ? 54 : 42,
            ),
            itemBuilder: (context, localIndex) {
              final index = sliceStart + localIndex;
              final ep = _episodes[index];
              final isWatched = watchedIdx == index;
              final epPanLabel = episodePanLabel(
                providerId: candidate?.availabilityKey ?? '',
                episode: ep,
              );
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
                      border: Border.all(
                        color: isWatched
                            ? colors.primary
                            : colors.outlineVariant.withValues(alpha: 0.45),
                        width: isWatched ? 1.5 : 1,
                      ),
                    ),
                    child: epPanLabel == null
                        ? labelWidget
                        : Row(
                            mainAxisSize: MainAxisSize.min,
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              ui.Tooltip(
                                message: panDisplayTitle(epPanLabel),
                                child: PanDriveIcon(
                                  labelOrKind: epPanLabel,
                                  size: 14,
                                ),
                              ),
                              const SizedBox(width: 5),
                              Flexible(child: labelWidget),
                            ],
                          ),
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
          ),
        ],
      ],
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
                : colors.surfaceContainerHighest.withValues(alpha: 0.72),
            borderRadius: Radii.rFull,
            border: Border.all(
              color: selected
                  ? colors.primary
                  : (containsWatched
                      ? colors.primary.withValues(alpha: 0.65)
                      : colors.outlineVariant.withValues(alpha: 0.45)),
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

  Widget _buildLinePill({
    required _LineOption line,
    required String? quality,
    String? panLabel,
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
          child: panLabel == null
              ? textWidget
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    PanDriveIcon(
                      labelOrKind: panLabel,
                      size: 14,
                      bordered: selected,
                    ),
                    const SizedBox(width: 5),
                    textWidget,
                  ],
                ),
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

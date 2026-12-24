import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../ui/widgets/line_quality_builder.dart';
import 'ffi.dart';
import 'provider_display.dart';
import 'source_origin_display.dart';
import 'sourin_api.dart';
import 'title_match.dart';
import 'work_search_cache.dart';

const String _kTvboxAggregateId = 'tvbox_agg';

String? _aggregateChildOf(String id) {
  final i = id.indexOf(':');
  if (i < 0) return null;
  final rest = id.substring(i + 1);
  final j = rest.indexOf('::');
  if (j <= 0) return null;
  return rest.substring(0, j);
}

typedef DoubanSearchRunner = Future<void> Function(
  String keyword,
  bool Function(SearchStreamEvent event) onEvent,
);

typedef DoubanDetailRunner = Future<MediaDetail> Function(
  String provider,
  String id,
);

typedef DoubanEpisodesRunner = Future<List<Episode>> Function(
  String provider,
  String id,
  String sourceCode,
);

typedef DoubanResolveRunner = Future<List<StreamCandidate>> Function(
  String provider,
  String episodeId, {
  PlayRequest? req,
});

typedef DoubanHistoryRunner = Future<List<HistoryEntry>> Function({int limit});

typedef DoubanProgressRunner = Future<Progress?> Function(
  String provider,
  String id,
);

typedef DoubanEnabledProvidersRunner = Future<Set<String>?> Function();

typedef DoubanProbeLineQualitiesRunner = Future<LineQualitySnapshot> Function({
  required String provider,
  required String contentId,
  required List<Episode> episodes,
  required Episode current,
  Duration? timeout,
});

String? firstNonEmptyCover(Iterable<String?> candidates) {
  for (final raw in candidates) {
    final trimmed = raw?.trim();
    if (trimmed != null && trimmed.isNotEmpty) return trimmed;
  }
  return null;
}

MediaDetail ensureDetailCover(
  MediaDetail detail,
  String? fallbackCover, {
  bool preferOverride = false,
}) {
  final resolved = fallbackCover?.trim();
  if (resolved == null || resolved.isEmpty) return detail;
  final current = detail.cover?.trim();
  if (!preferOverride && current != null && current.isNotEmpty) return detail;
  if (current == resolved) return detail;
  return MediaDetail(
    id: detail.id,
    title: detail.title,
    cover: resolved,
    description: detail.description,
    year: detail.year,
    area: detail.area,
    kind: detail.kind,
    actors: detail.actors,
    directors: detail.directors,
    badges: detail.badges,
    meta: detail.meta,
    episodes: detail.episodes,
    sources: detail.sources,
  );
}

/// Compatibility facade delegating to [WorkSearchCache].
class WorkSearchMemoryCache {
  WorkSearchMemoryCache._();

  static const Duration ttl = WorkSearchCache.ttl;
  static const int maxEntries = WorkSearchCache.maxEntries;

  static String normalizeKey(String keyword) =>
      WorkSearchCache.normalizeKey(keyword);

  static List<SearchStreamEvent>? get(
    String keyword, {
    String sourceFingerprint = WorkSearchCache.legacyDefaultFingerprint,
    DateTime? now,
  }) => WorkSearchCache.getMemory(
    keyword,
    sourceFingerprint: sourceFingerprint,
    now: now,
  )?.events;

  static void put(
    String keyword,
    List<SearchStreamEvent> events, {
    String sourceFingerprint = WorkSearchCache.legacyDefaultFingerprint,
    DateTime? now,
  }) => WorkSearchCache.put(
    keyword,
    events,
    sourceFingerprint: sourceFingerprint,
    now: now,
  );

  static void remove(String keyword, {String? sourceFingerprint}) =>
      WorkSearchCache.invalidateKeyword(
        keyword,
        sourceFingerprint: sourceFingerprint,
      );

  static void clear() => WorkSearchCache.clear(removeDisk: false);
}

enum DoubanAutoPlayStage {
  searching,
  probing,
  resolved,
  failed,
}

class DoubanAutoPlayProgress {
  const DoubanAutoPlayProgress({
    required this.stage,
    required this.message,
    this.searchedSources = 0,
    this.candidateCount = 0,
    this.triedCount = 0,
    this.currentProviderName,
  });

  final DoubanAutoPlayStage stage;
  final String message;
  final int searchedSources;
  final int candidateCount;
  final int triedCount;
  final String? currentProviderName;
}

class DoubanAutoPlayAttempt {
  const DoubanAutoPlayAttempt({
    required this.provider,
    required this.providerName,
    required this.mediaId,
    required this.title,
    required this.similarity,
    required this.reason,
  });

  final String provider;
  final String providerName;
  final String mediaId;
  final String title;
  final double similarity;
  final String reason;
}

class DoubanAutoPlayMatch {
  const DoubanAutoPlayMatch({
    required this.provider,
    required this.providerName,
    required this.mediaId,
    required this.title,
    this.cover,
    required this.detail,
    required this.episodeId,
    this.episodeTitle,
    this.sourceCode,
    this.episodes = const <Episode>[],
    this.episodeIndex = 0,
    this.streamCount = 1,
    this.triedAttempts = const <DoubanAutoPlayAttempt>[],
    this.fromHistory = false,
    this.historyEntry,
    this.resumePosition = 0,
    this.measuredHeight = 0,
    this.measuredLatencyMs,
  });

  final String provider;
  final String providerName;
  final String mediaId;
  final String title;
  final String? cover;
  final MediaDetail detail;
  final String episodeId;
  final String? episodeTitle;
  final String? sourceCode;
  final List<Episode> episodes;
  final int episodeIndex;
  final int streamCount;
  final List<DoubanAutoPlayAttempt> triedAttempts;
  final bool fromHistory;
  final HistoryEntry? historyEntry;
  final int resumePosition;
  final int measuredHeight;
  final int? measuredLatencyMs;
}

class DoubanAutoPlayResult {
  const DoubanAutoPlayResult({
    this.match,
    this.failureReason,
    this.searchedSources = 0,
    this.matchedCandidates = 0,
    this.triedAttempts = const <DoubanAutoPlayAttempt>[],
  });

  final DoubanAutoPlayMatch? match;
  final String? failureReason;
  final int searchedSources;
  final int matchedCandidates;
  final List<DoubanAutoPlayAttempt> triedAttempts;

  bool get isSuccess => match != null;
}

class _RankedCandidate {
  const _RankedCandidate({
    required this.key,
    required this.provider,
    required this.availabilityKey,
    required this.providerName,
    required this.mediaId,
    required this.title,
    required this.year,
    required this.cover,
    required this.similarity,
    required this.arrivalOrder,
  });

  final String key;
  final String provider;
  final String availabilityKey;
  final String providerName;
  final String mediaId;
  final String title;
  final String? year;
  final String? cover;
  final double similarity;
  final int arrivalOrder;
}

class _ProbedCandidateMatch {
  const _ProbedCandidateMatch({
    required this.candidate,
    required this.match,
    required this.probeElapsedMs,
  });

  final _RankedCandidate candidate;
  final DoubanAutoPlayMatch match;
  final int probeElapsedMs;
}

class DoubanAutoPlayResolver {
  const DoubanAutoPlayResolver({
    this.searchRunner,
    this.detailRunner,
    this.episodesRunner,
    this.resolveRunner,
    this.historyRunner,
    this.progressRunner,
    this.enabledProvidersRunner,
    this.probeLineQualitiesRunner,
    this.initialWaitWindow = const Duration(milliseconds: 1200),
    this.probeTimeout = const Duration(seconds: 5),
    this.historyProbeTimeout = const Duration(seconds: 4),
    this.maxSearchWait = const Duration(seconds: 12),
    this.maxProbeAttempts = 12,
    this.maxConcurrency = 4,
    this.minQualityCandidates = 3,
    this.selectionGraceWindow = const Duration(milliseconds: 1500),
    this.useSearchCache = true,
    this.catalogOnlyProviderIds = const <String>{},
  });

  @visibleForTesting
  static DoubanSearchRunner? debugSearchRunner;

  @visibleForTesting
  static DoubanDetailRunner? debugDetailRunner;

  @visibleForTesting
  static DoubanEpisodesRunner? debugEpisodesRunner;

  @visibleForTesting
  static DoubanResolveRunner? debugResolveRunner;

  @visibleForTesting
  static DoubanHistoryRunner? debugHistoryRunner;

  @visibleForTesting
  static DoubanProgressRunner? debugProgressRunner;

  @visibleForTesting
  static DoubanEnabledProvidersRunner? debugEnabledProvidersRunner;

  @visibleForTesting
  static DoubanProbeLineQualitiesRunner? debugProbeLineQualitiesRunner;

  static const Duration _kEnabledProvidersCacheTtl = Duration(seconds: 30);
  static Set<String>? _cachedEnabledProviders;
  static DateTime? _cachedEnabledProvidersAt;

  static void invalidateEnabledProvidersCache() {
    _cachedEnabledProviders = null;
    _cachedEnabledProvidersAt = null;
  }

  @visibleForTesting
  static void debugResetRunners() {
    debugSearchRunner = null;
    debugDetailRunner = null;
    debugEpisodesRunner = null;
    debugResolveRunner = null;
    debugHistoryRunner = null;
    debugProgressRunner = null;
    debugEnabledProvidersRunner = null;
    debugProbeLineQualitiesRunner = null;
    invalidateEnabledProvidersCache();
    // ignore: invalid_use_of_visible_for_testing_member
    WorkSearchCache.debugReset();
  }

  final DoubanSearchRunner? searchRunner;
  final DoubanDetailRunner? detailRunner;
  final DoubanEpisodesRunner? episodesRunner;
  final DoubanResolveRunner? resolveRunner;
  final DoubanHistoryRunner? historyRunner;
  final DoubanProgressRunner? progressRunner;
  final DoubanEnabledProvidersRunner? enabledProvidersRunner;
  final DoubanProbeLineQualitiesRunner? probeLineQualitiesRunner;
  final Duration initialWaitWindow;
  final Duration probeTimeout;
  final Duration historyProbeTimeout;
  final Duration maxSearchWait;
  final int maxProbeAttempts;
  final int maxConcurrency;
  final int minQualityCandidates;
  final Duration selectionGraceWindow;
  final bool useSearchCache;
  final Set<String> catalogOnlyProviderIds;

  bool get _hasRealQualityProbeChannel {
    if (probeLineQualitiesRunner != null ||
        debugProbeLineQualitiesRunner != null) {
      return true;
    }
    if (resolveRunner != null || debugResolveRunner != null) {
      return false;
    }
    // ignore: invalid_use_of_visible_for_testing_member
    return LineQualityBuilder.debugProbeRunner != null || SourinCore.isLoaded;
  }

  static bool _isFast4KMatch(DoubanAutoPlayMatch match) =>
      match.measuredHeight >= 2160 &&
      match.measuredLatencyMs != null &&
      match.measuredLatencyMs! > 0 &&
      match.measuredLatencyMs! <= 1200;

  static int _compareProbedMatches(
    _ProbedCandidateMatch a,
    _ProbedCandidateMatch b,
  ) {
    final hasMeasuredA = a.match.measuredHeight > 0;
    final hasMeasuredB = b.match.measuredHeight > 0;
    if (hasMeasuredA != hasMeasuredB) {
      return hasMeasuredA ? -1 : 1;
    }
    final tierA = qualityTierForHeight(a.match.measuredHeight);
    final tierB = qualityTierForHeight(b.match.measuredHeight);
    if (tierA != tierB) {
      return tierB.compareTo(tierA);
    }
    if (a.match.measuredHeight != b.match.measuredHeight) {
      return b.match.measuredHeight.compareTo(a.match.measuredHeight);
    }
    final latA = a.match.measuredLatencyMs ?? a.probeElapsedMs;
    final latB = b.match.measuredLatencyMs ?? b.probeElapsedMs;
    if (latA != latB) {
      return latA.compareTo(latB);
    }
    final simCmp = b.candidate.similarity.compareTo(a.candidate.similarity);
    if (simCmp != 0) return simCmp;
    return _compareCandidates(a.candidate, b.candidate);
  }

  static void _recordProbeSnapshotToCaches(
    _RankedCandidate candidate,
    LineQualitySnapshot snapshot, {
    required bool allowRecordFailed,
  }) {
    if (snapshot.readings.isEmpty) return;
    var bestHeight = 0;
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
      if (normalized > bestHeight ||
          (normalized == bestHeight &&
              reading.latencyMs < (bestLatencyMs ?? 0x7fffffff))) {
        bestHeight = normalized;
        bestLineCode = entry.key.trim().isEmpty ? null : entry.key.trim();
        if (reading.latencyMs > 0 && reading.latencyMs < 0x7fffffff) {
          bestLatencyMs = reading.latencyMs;
        }
      }
    }
    if (bestHeight > 0) {
      EntryQualityCache.recordMeasured(
        candidate.provider,
        candidate.mediaId,
        height: bestHeight,
        latencyMs: bestLatencyMs,
        bestLineCode: bestLineCode,
      );
      SourceQualityCache.recordMeasuredHeight(
        candidate.availabilityKey,
        height: bestHeight,
        latencyMs: bestLatencyMs,
      );
    } else if (allowRecordFailed &&
        hasFailed &&
        snapshot.readings.values.every((r) => r.failed)) {
      EntryQualityCache.recordFailed(
        candidate.provider,
        candidate.mediaId,
        latencyMs: failedLatencyMs,
      );
    }
  }

  static Future<LineQualitySnapshot> _defaultProbeLineQualitiesRunner({
    required String provider,
    required String contentId,
    required List<Episode> episodes,
    required Episode current,
    Duration? timeout,
  }) => LineQualityBuilder.probeSameEpisode(
    provider: provider,
    contentId: contentId,
    episodes: episodes,
    current: current,
    timeout: timeout,
  );

  static Future<List<HistoryEntry>> _defaultHistoryRunner({
    int limit = 100,
  }) async {
    try {
      return await SourinApi.listHistory(limit: limit);
    } catch (_) {
      return const <HistoryEntry>[];
    }
  }

  static Future<Progress?> _defaultProgressRunner(
    String provider,
    String id,
  ) async {
    try {
      return await SourinApi.getProgress(provider, id);
    } catch (_) {
      return null;
    }
  }

  static Future<Set<String>?> _defaultEnabledProvidersRunner() async {
    final cached = _cachedEnabledProviders;
    final cachedAt = _cachedEnabledProvidersAt;
    if (cached != null &&
        cachedAt != null &&
        DateTime.now().difference(cachedAt) < _kEnabledProvidersCacheTtl) {
      return cached;
    }
    try {
      final providers = await SourinApi.listProviders();
      final enabled = Set<String>.unmodifiable(<String>{
        for (final p in providers)
          if (p.enabled) p.id,
      });
      _cachedEnabledProviders = enabled;
      _cachedEnabledProvidersAt = DateTime.now();
      return enabled;
    } catch (_) {
      return null;
    }
  }

  static String _normEpisodeTitle(String raw) =>
      raw.replaceAll(RegExp(r'\s+'), '').trim().toLowerCase();

  static int _findEpisodeIndex(
    List<Episode> episodes, {
    String? targetEpisodeId,
    String? targetEpisodeTitle,
  }) {
    if (episodes.isEmpty) return 0;
    final wantId = targetEpisodeId?.trim() ?? '';
    if (wantId.isNotEmpty) {
      for (var i = 0; i < episodes.length; i++) {
        if (episodes[i].id.trim() == wantId) return i;
      }
    }
    final wantTitle = targetEpisodeTitle?.trim() ?? '';
    if (wantTitle.isNotEmpty) {
      for (var i = 0; i < episodes.length; i++) {
        if (episodes[i].title.trim() == wantTitle) return i;
      }
      final normWant = _normEpisodeTitle(wantTitle);
      if (normWant.isNotEmpty) {
        for (var i = 0; i < episodes.length; i++) {
          if (_normEpisodeTitle(episodes[i].title) == normWant) return i;
        }
      }
    }
    return 0;
  }

  HistoryEntry? _matchHistoryEntry(
    List<HistoryEntry> history, {
    required String targetTitle,
    required String? targetYear,
    required String itemProvider,
    required String itemMediaId,
    required Set<String>? enabledProviders,
  }) {
    if (history.isEmpty) return null;
    final sorted = List<HistoryEntry>.of(history)
      ..sort((a, b) => b.watchedAt.compareTo(a.watchedAt));

    bool isEligible(HistoryEntry entry) {
      final provider = entry.provider.trim();
      final nativeId = entry.nativeId.trim();
      if (provider.isEmpty || nativeId.isEmpty) return false;
      if (_isExcludedProvider(provider)) return false;
      final availKey = _availabilityKeyFor(provider, '$provider:$nativeId');
      if (_isExcludedProvider(availKey)) return false;
      if (enabledProviders != null &&
          !enabledProviders.contains(provider) &&
          !enabledProviders.contains(availKey)) {
        return false;
      }
      return true;
    }

    HistoryEntry? bestByTitle;
    var bestSim = 0.0;
    for (final entry in sorted) {
      if (!isEligible(entry) ||
          !isExactWorkSwitchMatch(
            targetTitle,
            entry.title,
            targetYear: targetYear,
          )) {
        continue;
      }
      if (entry.provider.trim() == itemProvider &&
          entry.nativeId.trim() == itemMediaId) {
        return entry;
      }
      final sim = titleSimilarity(targetTitle, entry.title);
      if (bestByTitle == null ||
          sim > bestSim + 0.01 ||
          (sim >= bestSim - 0.01 && entry.watchedAt > bestByTitle.watchedAt)) {
        bestByTitle = entry;
        bestSim = sim;
      }
    }
    return bestByTitle;
  }

  Future<MediaDetail> fetchDetail(String provider, String id) {
    final runner = detailRunner ?? debugDetailRunner ?? SourinApi.getDetail;
    return runner(provider, id);
  }

  Future<List<Episode>> fetchEpisodes(
    String provider,
    String id,
    String sourceCode,
  ) {
    final runner =
        episodesRunner ?? debugEpisodesRunner ?? SourinApi.getEpisodes;
    return runner(provider, id, sourceCode);
  }

  bool _isExcludedProvider(String providerId) {
    final normalized = providerId.trim().toLowerCase();
    if (normalized.isEmpty) return true;
    if (isDemoProvider(normalized)) return true;
    if (CatalogOnlyProviderStore.contains(normalized)) return true;
    if (catalogOnlyProviderIds.contains(providerId.trim()) ||
        catalogOnlyProviderIds.contains(normalized)) {
      return true;
    }
    final status = SourceAvailabilityStore.of(providerId)?.status;
    return status == SourceAvailabilityStatus.catalogOnly ||
        status == SourceAvailabilityStatus.demoReadonly;
  }

  static (String, String) _splitMediaKey(String rawId, String fallbackProvider) {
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
      if (child != null && child.isNotEmpty) {
        return child;
      }
    }
    return provider;
  }

  static int _compareCandidates(_RankedCandidate a, _RankedCandidate b) {
    final relevantA = a.similarity >= 0.30 ? 1 : 0;
    final relevantB = b.similarity >= 0.30 ? 1 : 0;
    if (relevantA != relevantB) return relevantB.compareTo(relevantA);
    final availCmp = SourceQualityCache.compareWithAvailability(
      a.availabilityKey,
      b.availabilityKey,
    );
    if (availCmp != 0) return availCmp;
    final exactA = a.similarity >= 0.999 ? 1 : 0;
    final exactB = b.similarity >= 0.999 ? 1 : 0;
    if (exactA != exactB) return exactB.compareTo(exactA);
    final simCmp = b.similarity.compareTo(a.similarity);
    if (simCmp != 0) return simCmp;
    return a.arrivalOrder.compareTo(b.arrivalOrder);
  }

  static bool _isFastHighConfidence(_RankedCandidate candidate) {
    if (candidate.similarity < 0.85) return false;
    final status = SourceAvailabilityStore.of(candidate.availabilityKey)?.status;
    return status == SourceAvailabilityStatus.available;
  }

  static String? _firstSourceCode(MediaDetail detail, Episode firstEpisode) {
    final flag = firstEpisode.flag?.trim();
    if (flag != null && flag.isNotEmpty) return flag;
    for (final source in detail.sources) {
      for (final flat in source.flattened) {
        if (flat.code.trim().isNotEmpty) return flat.code.trim();
      }
    }
    return null;
  }

  /// 手选只验证指定条目，不以历史、偏好或其他搜索命中替代用户选择。
  Future<DoubanAutoPlayResult> resolveSelected(
    MediaItem catalogItem, {
    required MediaItem selection,
    required int episodeNumber,
    required int position,
    required bool Function() isCancelled,
  }) async {
    final (provider, mediaId) = _splitMediaKey(
      selection.id,
      selection.provider ?? '',
    );
    final source = _availabilityKeyFor(provider, selection.id);
    if (isCancelled() ||
        mediaId.isEmpty ||
        _isExcludedProvider(provider) ||
        _isExcludedProvider(source)) {
      return const DoubanAutoPlayResult(failureReason: '所选片源不可用');
    }
    final outcome = await _probeCandidate(
      _RankedCandidate(
        key: '$provider|$mediaId',
        provider: provider,
        availabilityKey: source,
        providerName: formatProviderDisplayName(provider, providerId: source),
        mediaId: mediaId,
        title: selection.title,
        year: workItemYear(selection),
        cover: catalogItem.cover,
        similarity: 1.0,
        arrivalOrder: 0,
      ),
      catalogItem: catalogItem,
      fallbackCover: null,
      isCancelled: isCancelled,
      selectedEpisodeNumber: episodeNumber,
      resumePosition: position,
    );
    return DoubanAutoPlayResult(
      match: outcome.match,
      failureReason: outcome.failureReason,
    );
  }

  Future<DoubanAutoPlayResult> resolve(
    MediaItem catalogItem, {
    void Function(DoubanAutoPlayProgress progress)? onProgress,
    bool Function()? isCancelled,
    bool preferCurrentSource = false,
    String? preferProviderName,
    bool checkHistory = true,
    bool bypassSearchCache = false,
  }) async {
    final targetTitle = catalogItem.title.trim();
    final targetYear = workItemYear(catalogItem);
    if (targetTitle.isEmpty) {
      return const DoubanAutoPlayResult(
        failureReason: '缺少片名，无法自动寻源',
      );
    }

    final runSearch =
        searchRunner ?? debugSearchRunner ?? SourinApi.searchAllStream;
    final runHistory =
        historyRunner ?? debugHistoryRunner ?? _defaultHistoryRunner;
    final runProgress =
        progressRunner ?? debugProgressRunner ?? _defaultProgressRunner;
    final runEnabledProviders = enabledProvidersRunner ??
        debugEnabledProvidersRunner ??
        _defaultEnabledProvidersRunner;

    var stopSearch = false;
    var searchDone = false;
    var searchedSources = 0;
    var arrivalCounter = 0;

    final candidatesByKey = <String, _RankedCandidate>{};
    final probedKeys = <String>{};
    final triedAttempts = <DoubanAutoPlayAttempt>[];
    var preferredFallbackIssued = false;
    String? probedPreferredProvider;

    final readyCompleter = Completer<void>();
    Completer<void>? arrivalWaiter;

    void notifyReady() {
      if (!readyCompleter.isCompleted) {
        readyCompleter.complete();
      }
    }

    void notifyArrival() {
      final waiter = arrivalWaiter;
      if (waiter != null && !waiter.isCompleted) {
        waiter.complete();
      }
      arrivalWaiter = null;
    }

    bool cancelled() => stopSearch || (isCancelled?.call() ?? false);

    final (itemProvider, itemMediaId) = _splitMediaKey(
      catalogItem.id,
      catalogItem.provider ?? '',
    );

    final historyFuture = checkHistory
        ? () async {
            try {
              return await runHistory(limit: 100);
            } catch (_) {
              return const <HistoryEntry>[];
            }
          }()
        : Future<List<HistoryEntry>>.value(const <HistoryEntry>[]);
    final enabledProvidersFuture = checkHistory
        ? () async {
            try {
              return await runEnabledProviders();
            } catch (_) {
              return null;
            }
          }()
        : Future<Set<String>?>.value(null);

    if (cancelled()) {
      return const DoubanAutoPlayResult(failureReason: '已取消自动寻源');
    }

    if (checkHistory) {
      final historyList = await historyFuture;
      if (!cancelled() && historyList.isNotEmpty) {
        final enabledProviders = await enabledProvidersFuture;
        final matchedHistory = _matchHistoryEntry(
          historyList,
          targetTitle: targetTitle,
          targetYear: targetYear,
          itemProvider: itemProvider,
          itemMediaId: itemMediaId,
          enabledProviders: enabledProviders,
        );
        if (matchedHistory != null && !cancelled()) {
          final histProvider = matchedHistory.provider.trim();
          final histMediaId = matchedHistory.nativeId.trim();
          final histAvailKey = _availabilityKeyFor(
            histProvider,
            '$histProvider:$histMediaId',
          );
          final histProviderName = formatProviderDisplayName(
            histProvider,
            providerId: histAvailKey,
          );
          final histCover = firstNonEmptyCover([
            matchedHistory.cover,
            catalogItem.cover,
          ]);
          final histKey = '$histProvider|$histMediaId';
          final histCandidate = _RankedCandidate(
            key: histKey,
            provider: histProvider,
            availabilityKey: histAvailKey,
            providerName: histProviderName,
            mediaId: histMediaId,
            title: matchedHistory.title.trim(),
            year: null,
            cover: histCover,
            similarity: 1.0,
            arrivalOrder: -2,
          );

          probedKeys.add(histKey);
          candidatesByKey[histKey] = histCandidate;
          probedPreferredProvider = histProvider;
          searchedSources++;

          onProgress?.call(
            DoubanAutoPlayProgress(
              stage: DoubanAutoPlayStage.probing,
              message: '正在从观看历史恢复「$histProviderName」续播…',
              searchedSources: searchedSources,
              candidateCount: candidatesByKey.length,
              triedCount: triedAttempts.length,
              currentProviderName: histProviderName,
            ),
          );

          if (!cancelled()) {
            final histDeadline = DateTime.now().add(historyProbeTimeout);
            Duration remainingBudget() {
              final rem = histDeadline.difference(DateTime.now());
              return rem.isNegative ? Duration.zero : rem;
            }

            // Run progress lookup and detail fetch concurrently under one
            // tight timeout so unresponsive history sources fall back quickly.
            final progressFuture = () async {
              try {
                final budget = remainingBudget();
                if (budget <= Duration.zero) return null;
                return await runProgress(histProvider, histMediaId)
                    .timeout(budget);
              } catch (_) {
                return null;
              }
            }();
            final detailFuture = () async {
              final budget = remainingBudget();
              if (budget <= Duration.zero) {
                throw TimeoutException('history detail timeout');
              }
              return await fetchDetail(histProvider, histMediaId).timeout(budget);
            }();
            unawaited(detailFuture.then<void>((_) {}, onError: (_) {}));

            Progress? progress;
            MediaDetail? preloadedDetail;
            String? preloadedError;
            try {
              final pair = await Future.wait<Object?>(<Future<Object?>>[
                progressFuture,
                detailFuture.then<Object?>((d) => d).catchError((Object err) {
                  preloadedError = err is TimeoutException ? '获取详情超时' : '获取详情失败';
                  return null;
                }),
              ]);
              progress = pair[0] as Progress?;
              preloadedDetail = pair[1] as MediaDetail?;
            } catch (_) {
              preloadedError ??= '获取详情失败';
            }

            final ({DoubanAutoPlayMatch? match, String? failureReason})
                histOutcome;
            if (preloadedDetail == null) {
              histOutcome = (
                match: null,
                failureReason: preloadedError ?? '获取详情失败',
              );
            } else {
              if (progress != null &&
                  progress.title.trim().isNotEmpty &&
                  !isExactWorkSwitchMatch(
                    matchedHistory.title,
                    progress.title,
                    targetYear: targetYear,
                    candidateDetail: preloadedDetail,
                  )) {
                progress = null;
              }
              histOutcome = await _probeCandidate(
                histCandidate,
                catalogItem: catalogItem,
                fallbackCover: histCover,
                isCancelled: cancelled,
                preloadedDetail: preloadedDetail,
                stepTimeout: remainingBudget,
                targetEpisodeId: progress?.episodeId,
                targetEpisodeTitle:
                    progress?.episodeTitle ?? matchedHistory.episodeTitle,
                fromHistory: true,
                historyEntry: matchedHistory,
                resumePosition: progress?.position ?? matchedHistory.position,
              );
            }

            if (cancelled()) {
              stopSearch = true;
              return DoubanAutoPlayResult(
                failureReason: '已取消自动寻源',
                searchedSources: searchedSources,
                matchedCandidates: candidatesByKey.length,
                triedAttempts: List<DoubanAutoPlayAttempt>.unmodifiable(
                  triedAttempts,
                ),
              );
            }

            if (histOutcome.match != null) {
              final resolved = histOutcome.match!;
              onProgress?.call(
                DoubanAutoPlayProgress(
                  stage: DoubanAutoPlayStage.resolved,
                  message: '已定位上次观看源「${resolved.providerName}」，正在续播…',
                  searchedSources: searchedSources,
                  candidateCount: candidatesByKey.length,
                  triedCount: triedAttempts.length + 1,
                  currentProviderName: resolved.providerName,
                ),
              );
              return DoubanAutoPlayResult(
                match: resolved,
                searchedSources: searchedSources,
                matchedCandidates: candidatesByKey.length,
                triedAttempts: List<DoubanAutoPlayAttempt>.unmodifiable(
                  triedAttempts,
                ),
              );
            }

            final reason = histOutcome.failureReason ?? '历史源不可用';
            triedAttempts.add(
              DoubanAutoPlayAttempt(
                provider: histCandidate.provider,
                providerName: histCandidate.providerName,
                mediaId: histCandidate.mediaId,
                title: histCandidate.title,
                similarity: histCandidate.similarity,
                reason: reason,
              ),
            );
            preferredFallbackIssued = true;
            onProgress?.call(
              DoubanAutoPlayProgress(
                stage: DoubanAutoPlayStage.searching,
                message: '历史源「$histProviderName」暂不可用（$reason），正在尝试其他可用源…',
                searchedSources: searchedSources,
                candidateCount: candidatesByKey.length,
                triedCount: triedAttempts.length,
                currentProviderName: histProviderName,
              ),
            );
          }
        }
      }
    }

    if (preferCurrentSource) {
      final prefProvider = itemProvider;
      final prefMediaId = itemMediaId;
      final prefAvailKey = _availabilityKeyFor(prefProvider, catalogItem.id);
      final prefKey = '$prefProvider|$prefMediaId';
      if (prefProvider.isNotEmpty &&
          prefMediaId.isNotEmpty &&
          !probedKeys.contains(prefKey) &&
          !_isExcludedProvider(prefProvider) &&
          !_isExcludedProvider(prefAvailKey)) {
        final explicitName = preferProviderName?.trim();
        final providerName = formatProviderDisplayName(
          (explicitName != null && explicitName.isNotEmpty)
              ? explicitName
              : prefProvider,
          providerId: prefAvailKey,
        );
        final prefCandidate = _RankedCandidate(
          key: prefKey,
          provider: prefProvider,
          availabilityKey: prefAvailKey,
          providerName: providerName,
          mediaId: prefMediaId,
          title: targetTitle,
          year: targetYear,
          cover: catalogItem.cover,
          similarity: 1.0,
          arrivalOrder: -1,
        );

        probedKeys.add(prefKey);
        candidatesByKey[prefKey] = prefCandidate;
        probedPreferredProvider = prefProvider;
        searchedSources++;

        onProgress?.call(
          DoubanAutoPlayProgress(
            stage: DoubanAutoPlayStage.probing,
            message: '正在连接「$providerName」直接起播…',
            searchedSources: searchedSources,
            candidateCount: candidatesByKey.length,
            triedCount: triedAttempts.length,
            currentProviderName: providerName,
          ),
        );

        if (cancelled()) {
          stopSearch = true;
          return DoubanAutoPlayResult(
            failureReason: '已取消自动寻源',
            searchedSources: searchedSources,
            matchedCandidates: candidatesByKey.length,
            triedAttempts: List<DoubanAutoPlayAttempt>.unmodifiable(triedAttempts),
          );
        }

        final prefOutcome = await _probeCandidate(
          prefCandidate,
          catalogItem: catalogItem,
          fallbackCover: catalogItem.cover,
          isCancelled: cancelled,
        );

        if (cancelled()) {
          stopSearch = true;
          return DoubanAutoPlayResult(
            failureReason: '已取消自动寻源',
            searchedSources: searchedSources,
            matchedCandidates: candidatesByKey.length,
            triedAttempts: List<DoubanAutoPlayAttempt>.unmodifiable(triedAttempts),
          );
        }

        if (prefOutcome.match != null) {
          final resolved = prefOutcome.match!;
          onProgress?.call(
            DoubanAutoPlayProgress(
              stage: DoubanAutoPlayStage.resolved,
              message: '已定位可播放源「${resolved.providerName}」，正在进入播放…',
              searchedSources: searchedSources,
              candidateCount: candidatesByKey.length,
              triedCount: triedAttempts.length + 1,
              currentProviderName: resolved.providerName,
            ),
          );
          return DoubanAutoPlayResult(
            match: resolved,
            searchedSources: searchedSources,
            matchedCandidates: candidatesByKey.length,
            triedAttempts: List<DoubanAutoPlayAttempt>.unmodifiable(triedAttempts),
          );
        }

        final reason = prefOutcome.failureReason ?? '线路不可用';
        triedAttempts.add(
          DoubanAutoPlayAttempt(
            provider: prefCandidate.provider,
            providerName: prefCandidate.providerName,
            mediaId: prefCandidate.mediaId,
            title: prefCandidate.title,
            similarity: prefCandidate.similarity,
            reason: reason,
          ),
        );
        preferredFallbackIssued = true;
        onProgress?.call(
          DoubanAutoPlayProgress(
            stage: DoubanAutoPlayStage.searching,
            message: '「$providerName」不可用（$reason），正在按可用性检测结果自动回退其他源…',
            searchedSources: searchedSources,
            candidateCount: candidatesByKey.length,
            triedCount: triedAttempts.length,
            currentProviderName: providerName,
          ),
        );
      }
    }

    if (!preferredFallbackIssued) {
      onProgress?.call(
        DoubanAutoPlayProgress(
          stage: DoubanAutoPlayStage.searching,
          message: '正在从已启用源寻找《$targetTitle》可播放线路…',
        ),
      );
    }

    void ingestSearchEvent(SearchStreamEvent ev) {
      if (ev.kind == SearchEventKind.done ||
          ev.kind == SearchEventKind.error) {
        return;
      }
      if (_isExcludedProvider(ev.provider)) {
        return;
      }
      if (ev.provider != probedPreferredProvider) {
        searchedSources++;
      }
      if (ev.kind == SearchEventKind.hit && ev.items.isNotEmpty) {
        final relevantItems = ev.items
            .where(
              (item) => isExactWorkSwitchMatch(
                targetTitle,
                item.title,
                targetYear: targetYear,
                candidateYear: item.year,
              ),
            )
            .toList(growable: false);
        final rankedItems = rankItemsByTitleDesc(targetTitle, relevantItems);
        var addedAny = false;
        for (final item in rankedItems.take(3)) {
          final (provider, mediaId) = _splitMediaKey(item.id, ev.provider);
          if (mediaId.isEmpty || _isExcludedProvider(provider)) continue;
          final availKey = _availabilityKeyFor(provider, item.id);
          if (_isExcludedProvider(availKey)) continue;
          final displayName = formatProviderDisplayName(
            ev.providerName.isNotEmpty ? ev.providerName : provider,
            providerId: availKey,
          );
          final key = '$provider|$mediaId';
          // Skip already-probed candidates (such as a failed preferred source) so
          // they neither re-probe nor end initialWaitWindow prematurely.
          if (probedKeys.contains(key)) continue;
          final sim = titleSimilarity(targetTitle, item.title);
          final existing = candidatesByKey[key];
          if (existing != null && existing.similarity >= sim) continue;
          final cand = _RankedCandidate(
            key: key,
            provider: provider,
            availabilityKey: availKey,
            providerName: displayName,
            mediaId: mediaId,
            title: item.title.trim(),
            year: workItemYear(item),
            cover: firstNonEmptyCover([item.cover, catalogItem.cover]),
            similarity: sim,
            arrivalOrder: arrivalCounter++,
          );
          candidatesByKey[key] = cand;
          addedAny = true;
          if (_isFastHighConfidence(cand)) {
            notifyReady();
          }
        }
        if (addedAny) {
          notifyArrival();
        }
      }
    }

    final sourceFingerprint = useSearchCache
        ? await WorkSearchCache.resolveSourceFingerprint()
        : null;
    final sourceRevision = WorkSearchCache.sourceRevision;
    final cachedSearchSnapshot =
        (useSearchCache && !bypassSearchCache && sourceFingerprint != null)
        ? await WorkSearchCache.get(
            targetTitle,
            sourceFingerprint: sourceFingerprint,
          )
        : null;

    final searchFuture = () async {
      if (cachedSearchSnapshot != null) {
        for (final ev in cachedSearchSnapshot.events) {
          if (cancelled()) break;
          ingestSearchEvent(ev);
        }
        searchDone = true;
        notifyReady();
        notifyArrival();
        return;
      }
      final collector = SearchCacheWriteCollector();
      var aborted = false;
      var completedNormally = false;
      try {
        await runSearch(targetTitle, (ev) {
          if (cancelled() || stopSearch) {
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
          ingestSearchEvent(ev);
          if (cancelled() || stopSearch) {
            aborted = true;
            return false;
          }
          return true;
        });
        if (!aborted && !cancelled() && !stopSearch) {
          completedNormally = true;
        }
        if (useSearchCache &&
            sourceFingerprint != null &&
            completedNormally &&
            collector.shouldCache(cancelled: false)) {
          WorkSearchCache.put(
            targetTitle,
            collector.hitEvents,
            sourceFingerprint: sourceFingerprint,
            expectedSourceRevision: sourceRevision,
          );
        }
      } catch (_) {
        aborted = true;
      } finally {
        searchDone = true;
        notifyReady();
        notifyArrival();
      }
    }();
    unawaited(searchFuture);

    if (!searchDone && !readyCompleter.isCompleted) {
      final waitDone = Completer<void>();
      final timer = Timer(initialWaitWindow, () {
        if (!waitDone.isCompleted) waitDone.complete();
      });
      unawaited(
        readyCompleter.future.then((_) {
          if (!waitDone.isCompleted) waitDone.complete();
        }),
      );
      await waitDone.future;
      timer.cancel();
    }

    final searchDeadline = DateTime.now().add(maxSearchWait);

    final concurrency = maxConcurrency < 1 ? 1 : maxConcurrency;
    final useQualitySelectionWindow = _hasRealQualityProbeChannel &&
        minQualityCandidates > 1 &&
        selectionGraceWindow > Duration.zero;
    final targetCandidateCount =
        useQualitySelectionWindow ? minQualityCandidates : 1;
    var inFlight = 0;
    var launchedCount = triedAttempts.length;
    var selectionClosed = false;
    final validMatches = <_ProbedCandidateMatch>[];
    DateTime? graceDeadline;
    Timer? graceTimer;
    Completer<void>? poolEventWaiter;

    bool probeCancelled() => selectionClosed || cancelled();

    void notifyPool() {
      final waiter = poolEventWaiter;
      if (waiter != null && !waiter.isCompleted) {
        waiter.complete();
      }
      poolEventWaiter = null;
    }

    void closeSelection() {
      if (selectionClosed) return;
      selectionClosed = true;
      stopSearch = true;
      graceTimer?.cancel();
      graceTimer = null;
      notifyPool();
    }

    bool shouldCloseSelectionNow() {
      if (validMatches.isEmpty) return false;
      if (!useQualitySelectionWindow) return true;
      if (validMatches.length >= targetCandidateCount) return true;
      if (validMatches.any((m) => _isFast4KMatch(m.match))) return true;
      if (graceDeadline != null && !DateTime.now().isBefore(graceDeadline!)) {
        return true;
      }
      return false;
    }

    void startGraceWindowIfNeeded() {
      if (!useQualitySelectionWindow || graceDeadline != null) return;
      graceDeadline = DateTime.now().add(selectionGraceWindow);
      graceTimer = Timer(selectionGraceWindow, () {
        if (validMatches.isNotEmpty) {
          closeSelection();
        } else {
          notifyPool();
        }
      });
    }

    void launchProbe(_RankedCandidate candidate) {
      probedKeys.add(candidate.key);
      inFlight++;
      launchedCount++;
      final probeWatch = Stopwatch()..start();
      onProgress?.call(
        DoubanAutoPlayProgress(
          stage: DoubanAutoPlayStage.probing,
          message:
              '正在并发检测「${candidate.providerName}」可播放线路… 已尝试 ${triedAttempts.length} 个源',
          searchedSources: searchedSources,
          candidateCount: candidatesByKey.length,
          triedCount: triedAttempts.length,
          currentProviderName: candidate.providerName,
        ),
      );
      unawaited(
        _probeCandidate(
          candidate,
          catalogItem: catalogItem,
          fallbackCover: catalogItem.cover,
          isCancelled: probeCancelled,
        ).then((attemptOutcome) {
          probeWatch.stop();
          inFlight--;
          if (selectionClosed || cancelled()) {
            notifyPool();
            return;
          }
          if (attemptOutcome.match != null) {
            validMatches.add(
              _ProbedCandidateMatch(
                candidate: candidate,
                match: attemptOutcome.match!,
                probeElapsedMs: probeWatch.elapsedMilliseconds,
              ),
            );
            if (shouldCloseSelectionNow()) {
              closeSelection();
              return;
            }
            startGraceWindowIfNeeded();
            notifyPool();
            return;
          }
          if (cachedSearchSnapshot != null && sourceFingerprint != null) {
            WorkSearchCache.evictCandidate(
              targetTitle,
              sourceFingerprint: sourceFingerprint,
              provider: candidate.provider,
              mediaId: candidate.mediaId,
            );
          }
          triedAttempts.add(
            DoubanAutoPlayAttempt(
              provider: candidate.provider,
              providerName: candidate.providerName,
              mediaId: candidate.mediaId,
              title: candidate.title,
              similarity: candidate.similarity,
              reason: attemptOutcome.failureReason ?? '线路不可用',
            ),
          );
          notifyPool();
        }).catchError((Object _) {
          probeWatch.stop();
          inFlight--;
          if (!selectionClosed && !cancelled()) {
            if (cachedSearchSnapshot != null && sourceFingerprint != null) {
              WorkSearchCache.evictCandidate(
                targetTitle,
                sourceFingerprint: sourceFingerprint,
                provider: candidate.provider,
                mediaId: candidate.mediaId,
              );
            }
            triedAttempts.add(
              DoubanAutoPlayAttempt(
                provider: candidate.provider,
                providerName: candidate.providerName,
                mediaId: candidate.mediaId,
                title: candidate.title,
                similarity: candidate.similarity,
                reason: '探测异常',
              ),
            );
          }
          notifyPool();
        }),
      );
    }

    while (!cancelled() && !selectionClosed) {
      if (shouldCloseSelectionNow()) {
        closeSelection();
        break;
      }

      while (!cancelled() &&
          !selectionClosed &&
          inFlight < concurrency &&
          launchedCount < maxProbeAttempts) {
        final unprobed = candidatesByKey.values
            .where((c) => !probedKeys.contains(c.key))
            .toList(growable: false)
          ..sort(_compareCandidates);
        if (unprobed.isEmpty) break;
        launchProbe(unprobed.first);
      }

      if (selectionClosed || shouldCloseSelectionNow()) {
        closeSelection();
        break;
      }
      if (cancelled()) {
        graceTimer?.cancel();
        stopSearch = true;
        return DoubanAutoPlayResult(
          failureReason: '已取消自动寻源',
          searchedSources: searchedSources,
          matchedCandidates: candidatesByKey.length,
          triedAttempts: List<DoubanAutoPlayAttempt>.unmodifiable(triedAttempts),
        );
      }

      if (inFlight == 0) {
        if (launchedCount >= maxProbeAttempts) break;
        final hasUnprobed =
            candidatesByKey.values.any((c) => !probedKeys.contains(c.key));
        if (hasUnprobed) continue;
        if (searchDone) break;
        final now = DateTime.now();
        var waitUntil = searchDeadline;
        if (graceDeadline != null && graceDeadline!.isBefore(waitUntil)) {
          waitUntil = graceDeadline!;
        }
        final remaining = waitUntil.difference(now);
        if (remaining <= Duration.zero) {
          if (validMatches.isNotEmpty) {
            closeSelection();
          }
          break;
        }
        final waiter = Completer<void>();
        arrivalWaiter = waiter;
        final timer = Timer(remaining, () {
          if (!waiter.isCompleted) waiter.complete();
        });
        await waiter.future;
        timer.cancel();
        continue;
      }

      final waiter = Completer<void>();
      poolEventWaiter = waiter;
      arrivalWaiter = waiter;
      await waiter.future;
      if (identical(poolEventWaiter, waiter)) {
        poolEventWaiter = null;
      }
      if (identical(arrivalWaiter, waiter)) {
        arrivalWaiter = null;
      }
    }

    graceTimer?.cancel();
    graceTimer = null;

    if (validMatches.isNotEmpty) {
      closeSelection();
      validMatches.sort(_compareProbedMatches);
      final m = validMatches.first.match;
      final resolved = DoubanAutoPlayMatch(
        provider: m.provider,
        providerName: m.providerName,
        mediaId: m.mediaId,
        title: m.title,
        cover: m.cover,
        detail: m.detail,
        episodeId: m.episodeId,
        episodeTitle: m.episodeTitle,
        sourceCode: m.sourceCode,
        episodes: m.episodes,
        episodeIndex: m.episodeIndex,
        streamCount: m.streamCount,
        triedAttempts: List<DoubanAutoPlayAttempt>.unmodifiable(triedAttempts),
        measuredHeight: m.measuredHeight,
        measuredLatencyMs: m.measuredLatencyMs,
      );
      onProgress?.call(
        DoubanAutoPlayProgress(
          stage: DoubanAutoPlayStage.resolved,
          message: '已定位可播放源「${resolved.providerName}」，正在进入播放…',
          searchedSources: searchedSources,
          candidateCount: candidatesByKey.length,
          triedCount: triedAttempts.length + 1,
          currentProviderName: resolved.providerName,
        ),
      );
      return DoubanAutoPlayResult(
        match: resolved,
        searchedSources: searchedSources,
        matchedCandidates: candidatesByKey.length,
        triedAttempts: List<DoubanAutoPlayAttempt>.unmodifiable(triedAttempts),
      );
    }

    if (cancelled()) {
      stopSearch = true;
      return DoubanAutoPlayResult(
        failureReason: '已取消自动寻源',
        searchedSources: searchedSources,
        matchedCandidates: candidatesByKey.length,
        triedAttempts: List<DoubanAutoPlayAttempt>.unmodifiable(triedAttempts),
      );
    }

    stopSearch = true;
    if (cachedSearchSnapshot != null && !bypassSearchCache) {
      return resolve(
        catalogItem,
        onProgress: onProgress,
        isCancelled: isCancelled,
        preferCurrentSource: false,
        preferProviderName: preferProviderName,
        checkHistory: false,
        bypassSearchCache: true,
      );
    }
    final failure = _buildFailureReason(
      targetTitle: targetTitle,
      searchedSources: searchedSources,
      matchedCandidates: candidatesByKey.length,
      triedAttempts: triedAttempts,
    );
    onProgress?.call(
      DoubanAutoPlayProgress(
        stage: DoubanAutoPlayStage.failed,
        message: failure,
        searchedSources: searchedSources,
        candidateCount: candidatesByKey.length,
        triedCount: triedAttempts.length,
      ),
    );
    return DoubanAutoPlayResult(
      failureReason: failure,
      searchedSources: searchedSources,
      matchedCandidates: candidatesByKey.length,
      triedAttempts: List<DoubanAutoPlayAttempt>.unmodifiable(triedAttempts),
    );
  }

  Future<({DoubanAutoPlayMatch? match, String? failureReason})> _probeCandidate(
    _RankedCandidate candidate, {
    required MediaItem catalogItem,
    required String? fallbackCover,
    required bool Function() isCancelled,
    int? selectedEpisodeNumber,
    MediaDetail? preloadedDetail,
    Duration Function()? stepTimeout,
    String? targetEpisodeId,
    String? targetEpisodeTitle,
    bool fromHistory = false,
    HistoryEntry? historyEntry,
    int resumePosition = 0,
  }) async {
    Duration nextTimeout() {
      if (stepTimeout == null) return probeTimeout;
      final rem = stepTimeout();
      return rem < probeTimeout ? rem : probeTimeout;
    }

    MediaDetail detail;
    if (preloadedDetail != null) {
      detail = preloadedDetail;
    } else {
      final budget = nextTimeout();
      if (budget <= Duration.zero) {
        return (match: null, failureReason: '获取详情超时');
      }
      try {
        detail = await fetchDetail(candidate.provider, candidate.mediaId)
            .timeout(budget);
      } on TimeoutException {
        return (match: null, failureReason: '获取详情超时');
      } catch (_) {
        return (match: null, failureReason: '获取详情失败');
      }
    }
    if (isCancelled()) return (match: null, failureReason: '已取消');

    // 搜索命中、历史记录和手选结果均不能代替最终详情的作品校验。
    if (!isExactWorkSwitchMatch(
      catalogItem.title,
      candidate.title,
      targetYear: workItemYear(catalogItem),
      candidateYear: candidate.year,
      candidateDetail: detail,
    )) {
      return (match: null, failureReason: '片源与所选作品不符');
    }

    bool isFeature(Episode ep) =>
        ep.id.trim().isNotEmpty &&
        !isNonFeatureClipTitle(ep.title, target: catalogItem.title);
    var episodes = detail.episodes.where(isFeature).toList(growable: false);
    String? sourceCode;

    if (episodes.isEmpty && detail.sources.isNotEmpty) {
      for (final flat in detail.sources.expand((source) => source.flattened)) {
        final code = flat.code.trim();
        if (code.isEmpty) continue;
        if (isCancelled()) return (match: null, failureReason: '已取消');
        final budget = nextTimeout();
        if (budget <= Duration.zero) {
          return (match: null, failureReason: '获取剧集超时');
        }
        sourceCode = code;
        try {
          final fetched = await fetchEpisodes(
            candidate.provider,
            candidate.mediaId,
            code,
          ).timeout(budget);
          episodes = fetched.where(isFeature).toList(growable: false);
        } catch (_) {
          episodes = const <Episode>[];
        }
        if (episodes.isNotEmpty) break;
      }
    }

    if (episodes.isEmpty) {
      return (match: null, failureReason: '未找到可播剧集');
    }
    if (isCancelled()) return (match: null, failureReason: '已取消');

    var targetIndex = _findEpisodeIndex(
      episodes,
      targetEpisodeId: targetEpisodeId,
      targetEpisodeTitle: targetEpisodeTitle,
    );
    if (selectedEpisodeNumber != null && selectedEpisodeNumber > 0) {
      final index = episodes.indexWhere((e) => e.index == selectedEpisodeNumber);
      targetIndex = index >= 0
          ? index
          : (selectedEpisodeNumber - 1).clamp(0, episodes.length - 1);
    }
    var targetEpisode = episodes[targetIndex];
    sourceCode ??= _firstSourceCode(detail, targetEpisode);

    Episode? fallbackEpisode;
    int? fallbackIndex;
    String? fallbackSourceCode;
    var measuredHeight = 0;
    int? measuredLatencyMs;
    var fallbackMeasuredHeight = 0;
    int? fallbackMeasuredLatencyMs;

    final isLockedEpisodeId = targetEpisodeId?.trim().isNotEmpty ?? false;
    final canSwitchLine = selectedEpisodeNumber == null && !isLockedEpisodeId;
    final lineFlags = episodes
        .map((ep) => ep.flag?.trim() ?? '')
        .where((flag) => flag.isNotEmpty)
        .toSet();
    final isMultiLine = lineFlags.length >= 2;
    final hasExplicitProbeRunner = probeLineQualitiesRunner != null ||
        debugProbeLineQualitiesRunner != null;
    final shouldProbeLines = (canSwitchLine && isMultiLine) ||
        (_hasRealQualityProbeChannel &&
            (canSwitchLine || (!fromHistory && selectedEpisodeNumber == null)));

    if (shouldProbeLines) {
      final remainingForProbe = nextTimeout();
      if (remainingForProbe > const Duration(milliseconds: 600)) {
        final effectiveTargetFlag = (targetEpisode.flag?.trim().isNotEmpty == true)
            ? targetEpisode.flag!.trim()
            : (sourceCode?.trim().isNotEmpty == true
                ? sourceCode!.trim()
                : 'default');
        final List<Episode> probeEpisodes;
        final Episode probeCurrent;
        if (targetEpisode.flag?.trim().isNotEmpty == true) {
          probeEpisodes = episodes;
          probeCurrent = targetEpisode;
        } else {
          probeCurrent = Episode(
            id: targetEpisode.id,
            title: targetEpisode.title,
            index: targetEpisode.index,
            flag: effectiveTargetFlag,
          );
          probeEpisodes = [
            for (final ep in episodes)
              ep.flag?.trim().isNotEmpty == true
                  ? ep
                  : Episode(
                      id: ep.id,
                      title: ep.title,
                      index: ep.index,
                      flag: effectiveTargetFlag,
                    ),
          ];
        }

        final sameEpisodeMap = LineQualityBuilder.sameEpisodeByLine(
          episodes: probeEpisodes,
          current: probeCurrent,
        );
        final candidateFlags = sameEpisodeMap.keys.toList(growable: false);
        final enoughFlags = isMultiLine
            ? candidateFlags.length >= 2
            : (candidateFlags.isNotEmpty &&
                (hasExplicitProbeRunner || _hasRealQualityProbeChannel));
        if (enoughFlags) {
          const maxLineProbeTimeout = Duration(seconds: 3);
          final probeCap = stepTimeout != null
              ? remainingForProbe - const Duration(milliseconds: 500)
              : remainingForProbe;
          final probeLimit = probeCap < maxLineProbeTimeout
              ? probeCap
              : maxLineProbeTimeout;
          if (probeLimit > Duration.zero) {
            LineQualitySnapshot? qualitySnapshot;
            try {
              final runProbeLineQualities = probeLineQualitiesRunner ??
                  debugProbeLineQualitiesRunner ??
                  _defaultProbeLineQualitiesRunner;
              qualitySnapshot = await runProbeLineQualities(
                provider: candidate.provider,
                contentId: candidate.mediaId,
                episodes: probeEpisodes,
                current: probeCurrent,
                timeout: probeLimit,
              ).timeout(probeLimit);
            } catch (_) {
              qualitySnapshot = null;
            }
            if (isCancelled()) return (match: null, failureReason: '已取消');
            if (qualitySnapshot != null && qualitySnapshot.readings.isNotEmpty) {
              final allowRecordFailed = episodes.length <= math.max(1, candidateFlags.length);
              _recordProbeSnapshotToCaches(
                candidate,
                qualitySnapshot,
                allowRecordFailed: allowRecordFailed,
              );

              final probedReadings = [
                for (final flag in candidateFlags)
                  if (qualitySnapshot.readingOf(flag) != null)
                    qualitySnapshot.readingOf(flag)!,
              ];
              final allCandidateLinesFailed = probedReadings.isNotEmpty &&
                  probedReadings.length == candidateFlags.length &&
                  probedReadings.every((r) => r.failed);
              final singleLineFailed = !canSwitchLine &&
                  qualitySnapshot.readingOf(effectiveTargetFlag)?.failed == true;
              if (allCandidateLinesFailed || singleLineFailed) {
                return (
                  match: null,
                  failureReason: '线路不可用或源站拒绝访问',
                );
              }

              final origFlag = probeCurrent.flag?.trim() ?? effectiveTargetFlag;
              final origReading = qualitySnapshot.readingOf(origFlag);
              if (origReading != null && !origReading.failed) {
                if (origReading.height > 0) {
                  measuredHeight = normalizeVideoHeight(height: origReading.height);
                }
                if (origReading.latencyMs > 0 &&
                    origReading.latencyMs < 0x7fffffff) {
                  measuredLatencyMs = origReading.latencyMs;
                }
              }

              if (canSwitchLine && candidateFlags.length >= 2) {
                final sortedFlags =
                    qualitySnapshot.sorted(candidateFlags, (f) => f);
                final bestFlag = sortedFlags
                    .where((f) => !qualitySnapshot!.isFailed(f))
                    .firstOrNull;
                final bestReading =
                    bestFlag == null ? null : qualitySnapshot.readingOf(bestFlag);
                if (bestFlag != null &&
                    bestReading != null &&
                    !bestReading.failed &&
                    (bestReading.height > 0 || origReading?.failed == true)) {
                  final bestEpisode = sameEpisodeMap[bestFlag];
                  final isBetter = origReading == null ||
                      origReading.failed ||
                      qualityTierForHeight(bestReading.height) >
                          qualityTierForHeight(origReading.height) ||
                      (qualityTierForHeight(bestReading.height) ==
                              qualityTierForHeight(origReading.height) &&
                          bestReading.height > origReading.height) ||
                      (bestReading.height == origReading.height &&
                          bestReading.latencyMs < origReading.latencyMs);
                  if (bestEpisode != null &&
                      bestEpisode.id != targetEpisode.id &&
                      isBetter) {
                    if (origReading?.failed != true) {
                      fallbackEpisode = targetEpisode;
                      fallbackIndex = targetIndex;
                      fallbackSourceCode = sourceCode;
                      fallbackMeasuredHeight = measuredHeight;
                      fallbackMeasuredLatencyMs = measuredLatencyMs;
                    }
                    final bestIdx =
                        episodes.indexWhere((e) => e.id == bestEpisode.id);
                    if (bestIdx >= 0) {
                      targetEpisode = episodes[bestIdx];
                      targetIndex = bestIdx;
                    } else {
                      targetEpisode = bestEpisode;
                    }
                    sourceCode = bestFlag;
                    measuredHeight = bestReading.height > 0
                        ? normalizeVideoHeight(height: bestReading.height)
                        : 0;
                    measuredLatencyMs = (bestReading.latencyMs > 0 &&
                            bestReading.latencyMs < 0x7fffffff)
                        ? bestReading.latencyMs
                        : null;
                  }
                }
              }
            }
          }
        }
      }
    }

    Future<({List<StreamCandidate> playable, String? failureReason})>
    tryResolveEpisode(Episode ep, String? code) async {
      final resolveBudget = nextTimeout();
      if (resolveBudget <= Duration.zero) {
        return (
          playable: const <StreamCandidate>[],
          failureReason: '解析播放流超时',
        );
      }
      List<StreamCandidate> streams;
      try {
        final runResolve =
            resolveRunner ?? debugResolveRunner ?? SourinApi.resolveStream;
        streams = await runResolve(
          candidate.provider,
          ep.id,
          req: PlayRequest(
            sourceCode: code,
            episodeId: ep.id,
            flag: ep.flag,
            episodeTitle: ep.title,
            episodeOrder: ep.index,
          ),
        ).timeout(resolveBudget);
      } on TimeoutException {
        return (
          playable: const <StreamCandidate>[],
          failureReason: '解析播放流超时',
        );
      } catch (_) {
        return (
          playable: const <StreamCandidate>[],
          failureReason: '解析播放流失败',
        );
      }
      if (isCancelled()) {
        return (playable: const <StreamCandidate>[], failureReason: '已取消');
      }
      final playable = streams
          .where((s) => s.isPlayable && s.url.trim().isNotEmpty)
          .toList(growable: false);
      if (playable.isEmpty) {
        return (
          playable: const <StreamCandidate>[],
          failureReason: '无有效可播放流',
        );
      }
      return (playable: playable, failureReason: null);
    }

    var resolvedOutcome = await tryResolveEpisode(targetEpisode, sourceCode);
    if (isCancelled()) return (match: null, failureReason: '已取消');
    if (resolvedOutcome.playable.isEmpty && fallbackEpisode != null) {
      targetEpisode = fallbackEpisode;
      targetIndex = fallbackIndex!;
      sourceCode = fallbackSourceCode;
      measuredHeight = fallbackMeasuredHeight;
      measuredLatencyMs = fallbackMeasuredLatencyMs;
      resolvedOutcome = await tryResolveEpisode(targetEpisode, sourceCode);
      if (isCancelled()) return (match: null, failureReason: '已取消');
    }
    if (resolvedOutcome.playable.isEmpty) {
      return (
        match: null,
        failureReason: resolvedOutcome.failureReason ?? '无有效可播放流',
      );
    }
    final playable = resolvedOutcome.playable;

    final resolvedTitle =
        detail.title.trim().isNotEmpty ? detail.title.trim() : candidate.title;
    final resolvedCover = firstNonEmptyCover([
      fallbackCover,
      detail.cover,
      candidate.cover,
    ]);
    final patchedDetail = ensureDetailCover(
      detail,
      resolvedCover,
      preferOverride: true,
    );
    return (
      match: DoubanAutoPlayMatch(
        provider: candidate.provider,
        providerName: candidate.providerName,
        mediaId: candidate.mediaId,
        title: resolvedTitle,
        cover: resolvedCover,
        detail: patchedDetail,
        episodeId: targetEpisode.id,
        episodeTitle: targetEpisode.title,
        sourceCode: sourceCode,
        episodes: episodes,
        episodeIndex: targetIndex,
        streamCount: playable.length,
        fromHistory: fromHistory,
        historyEntry: historyEntry,
        resumePosition: resumePosition,
        measuredHeight: measuredHeight,
        measuredLatencyMs: measuredLatencyMs,
      ),
      failureReason: null,
    );
  }

  static String _buildFailureReason({
    required String targetTitle,
    required int searchedSources,
    required int matchedCandidates,
    required List<DoubanAutoPlayAttempt> triedAttempts,
  }) {
    if (searchedSources == 0 && matchedCandidates == 0) {
      return '当前没有可搜索的已启用点播源，请先在设置中启用或导入内容源';
    }
    if (matchedCandidates == 0) {
      return '已搜索 $searchedSources 个源，未找到《$targetTitle》可播放片源';
    }
    return '已搜索 $searchedSources 个源，尝试 ${triedAttempts.length} 条候选线路均无法起播';
  }
}

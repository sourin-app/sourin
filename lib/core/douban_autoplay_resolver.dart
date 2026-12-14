import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'provider_display.dart';
import 'source_origin_display.dart';
import 'sourin_api.dart';
import 'title_match.dart';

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
  final String? cover;
  final double similarity;
  final int arrivalOrder;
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
    this.initialWaitWindow = const Duration(milliseconds: 1200),
    this.probeTimeout = const Duration(seconds: 8),
    this.maxSearchWait = const Duration(seconds: 12),
    this.maxProbeAttempts = 12,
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
  static void debugResetRunners() {
    debugSearchRunner = null;
    debugDetailRunner = null;
    debugEpisodesRunner = null;
    debugResolveRunner = null;
    debugHistoryRunner = null;
    debugProgressRunner = null;
    debugEnabledProvidersRunner = null;
  }

  final DoubanSearchRunner? searchRunner;
  final DoubanDetailRunner? detailRunner;
  final DoubanEpisodesRunner? episodesRunner;
  final DoubanResolveRunner? resolveRunner;
  final DoubanHistoryRunner? historyRunner;
  final DoubanProgressRunner? progressRunner;
  final DoubanEnabledProvidersRunner? enabledProvidersRunner;
  final Duration initialWaitWindow;
  final Duration probeTimeout;
  final Duration maxSearchWait;
  final int maxProbeAttempts;
  final Set<String> catalogOnlyProviderIds;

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
    try {
      final providers = await SourinApi.listProviders();
      return <String>{
        for (final p in providers)
          if (p.enabled) p.id,
      };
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

    if (itemProvider.isNotEmpty &&
        itemMediaId.isNotEmpty &&
        !_isExcludedProvider(itemProvider)) {
      for (final entry in sorted) {
        if (!isEligible(entry)) continue;
        if (entry.provider.trim() == itemProvider &&
            entry.nativeId.trim() == itemMediaId) {
          return entry;
        }
      }
    }

    HistoryEntry? bestByTitle;
    var bestSim = 0.0;
    for (final entry in sorted) {
      if (!isEligible(entry)) continue;
      final sim = titleSimilarity(targetTitle, entry.title);
      if (sim < 0.90) continue;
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

  static int _similarityTier(double score) {
    if (score >= 0.85) return 3;
    if (score >= 0.55) return 2;
    if (score >= 0.30) return 1;
    return 0;
  }

  bool _isExcludedProvider(String providerId) {
    final normalized = providerId.trim().toLowerCase();
    if (normalized.isEmpty) return true;
    if (isDemoProvider(normalized)) return true;
    if (normalized == 'csp-douban') return true;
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
    final tierCmp =
        _similarityTier(b.similarity).compareTo(_similarityTier(a.similarity));
    if (tierCmp != 0) return tierCmp;
    final availCmp = SourceAvailabilityStore.comparePriority(
      a.availabilityKey,
      b.availabilityKey,
    );
    if (availCmp != 0) return availCmp;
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

  Future<DoubanAutoPlayResult> resolve(
    MediaItem catalogItem, {
    void Function(DoubanAutoPlayProgress progress)? onProgress,
    bool Function()? isCancelled,
    bool preferCurrentSource = false,
    String? preferProviderName,
    bool checkHistory = true,
  }) async {
    final targetTitle = catalogItem.title.trim();
    if (targetTitle.isEmpty) {
      return const DoubanAutoPlayResult(
        failureReason: '缺少片名，无法自动寻源',
      );
    }

    final runSearch =
        searchRunner ?? debugSearchRunner ?? SourinApi.searchAllStream;
    final runDetail = detailRunner ?? debugDetailRunner ?? SourinApi.getDetail;
    final runEpisodes =
        episodesRunner ?? debugEpisodesRunner ?? SourinApi.getEpisodes;
    final runResolve =
        resolveRunner ?? debugResolveRunner ?? SourinApi.resolveStream;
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

    if (checkHistory) {
      List<HistoryEntry> historyList;
      try {
        historyList = await runHistory(limit: 100);
      } catch (_) {
        historyList = const <HistoryEntry>[];
      }
      if (!cancelled() && historyList.isNotEmpty) {
        Set<String>? enabledProviders;
        try {
          enabledProviders = await runEnabledProviders();
        } catch (_) {
          enabledProviders = null;
        }
        final matchedHistory = _matchHistoryEntry(
          historyList,
          targetTitle: targetTitle,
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
          final histKey = '$histProvider|$histMediaId';
          final histCandidate = _RankedCandidate(
            key: histKey,
            provider: histProvider,
            availabilityKey: histAvailKey,
            providerName: histProviderName,
            mediaId: histMediaId,
            title: matchedHistory.title.trim().isNotEmpty
                ? matchedHistory.title.trim()
                : targetTitle,
            cover: matchedHistory.cover ?? catalogItem.cover,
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

          Progress? progress;
          try {
            progress = await runProgress(histProvider, histMediaId);
          } catch (_) {
            progress = null;
          }

          if (!cancelled()) {
            final histOutcome = await _probeCandidate(
              histCandidate,
              fallbackCover: catalogItem.cover,
              runDetail: runDetail,
              runEpisodes: runEpisodes,
              runResolve: runResolve,
              isCancelled: cancelled,
              targetEpisodeId: progress?.episodeId,
              targetEpisodeTitle:
                  progress?.episodeTitle ?? matchedHistory.episodeTitle,
              fromHistory: true,
              historyEntry: matchedHistory,
              resumePosition: progress?.position ?? matchedHistory.position,
            );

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
          fallbackCover: catalogItem.cover,
          runDetail: runDetail,
          runEpisodes: runEpisodes,
          runResolve: runResolve,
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

    final searchFuture = () async {
      try {
        await runSearch(targetTitle, (ev) {
          if (cancelled()) return false;
          if (ev.kind == SearchEventKind.done ||
              ev.kind == SearchEventKind.error) {
            return true;
          }
          if (_isExcludedProvider(ev.provider)) {
            return true;
          }
          if (ev.provider != probedPreferredProvider) {
            searchedSources++;
          }
          if (ev.kind == SearchEventKind.hit && ev.items.isNotEmpty) {
            final rankedItems = rankItemsByTitleDesc(targetTitle, ev.items);
            var addedAny = false;
            for (final item in rankedItems.take(3)) {
              final (provider, mediaId) = _splitMediaKey(item.id, ev.provider);
              if (mediaId.isEmpty || _isExcludedProvider(provider)) continue;
              final availKey = _availabilityKeyFor(provider, item.id);
              if (_isExcludedProvider(availKey)) continue;
              final key = '$provider|$mediaId';
              // Skip already-probed candidates (such as a failed preferred source) so
              // they neither re-probe nor end initialWaitWindow prematurely.
              if (probedKeys.contains(key)) continue;
              final sim = titleSimilarity(targetTitle, item.title);
              final existing = candidatesByKey[key];
              if (existing != null && existing.similarity >= sim) continue;
              final displayName = formatProviderDisplayName(
                ev.providerName.isNotEmpty ? ev.providerName : provider,
                providerId: availKey,
              );
              final cand = _RankedCandidate(
                key: key,
                provider: provider,
                availabilityKey: availKey,
                providerName: displayName,
                mediaId: mediaId,
                title: item.title.trim().isNotEmpty ? item.title : targetTitle,
                cover: item.cover ?? catalogItem.cover,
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
          return !cancelled();
        });
      } catch (_) {
        // Ignore stream errors; partial hits can still be probed.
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

    while (!cancelled() && triedAttempts.length < maxProbeAttempts) {
      final unprobed = candidatesByKey.values
          .where((c) => !probedKeys.contains(c.key))
          .toList(growable: false)
        ..sort(_compareCandidates);

      if (unprobed.isEmpty) {
        if (searchDone) break;
        final remaining = searchDeadline.difference(DateTime.now());
        if (remaining <= Duration.zero) break;
        final waiter = Completer<void>();
        arrivalWaiter = waiter;
        final timer = Timer(remaining, () {
          if (!waiter.isCompleted) waiter.complete();
        });
        await waiter.future;
        timer.cancel();
        continue;
      }

      final candidate = unprobed.first;
      probedKeys.add(candidate.key);

      onProgress?.call(
        DoubanAutoPlayProgress(
          stage: DoubanAutoPlayStage.probing,
          message:
              '正在检测「${candidate.providerName}」可播放线路… 已尝试 ${triedAttempts.length} 个源',
          searchedSources: searchedSources,
          candidateCount: candidatesByKey.length,
          triedCount: triedAttempts.length,
          currentProviderName: candidate.providerName,
        ),
      );

      final attemptOutcome = await _probeCandidate(
        candidate,
        fallbackCover: catalogItem.cover,
        runDetail: runDetail,
        runEpisodes: runEpisodes,
        runResolve: runResolve,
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

      if (attemptOutcome.match != null) {
        stopSearch = true;
        final resolved = DoubanAutoPlayMatch(
          provider: attemptOutcome.match!.provider,
          providerName: attemptOutcome.match!.providerName,
          mediaId: attemptOutcome.match!.mediaId,
          title: attemptOutcome.match!.title,
          cover: attemptOutcome.match!.cover,
          detail: attemptOutcome.match!.detail,
          episodeId: attemptOutcome.match!.episodeId,
          episodeTitle: attemptOutcome.match!.episodeTitle,
          sourceCode: attemptOutcome.match!.sourceCode,
          episodes: attemptOutcome.match!.episodes,
          episodeIndex: attemptOutcome.match!.episodeIndex,
          streamCount: attemptOutcome.match!.streamCount,
          triedAttempts: List<DoubanAutoPlayAttempt>.unmodifiable(triedAttempts),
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
    }

    stopSearch = true;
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
    required String? fallbackCover,
    required DoubanDetailRunner runDetail,
    required DoubanEpisodesRunner runEpisodes,
    required DoubanResolveRunner runResolve,
    required bool Function() isCancelled,
    String? targetEpisodeId,
    String? targetEpisodeTitle,
    bool fromHistory = false,
    HistoryEntry? historyEntry,
    int resumePosition = 0,
  }) async {
    MediaDetail detail;
    try {
      detail = await runDetail(candidate.provider, candidate.mediaId)
          .timeout(probeTimeout);
    } on TimeoutException {
      return (match: null, failureReason: '获取详情超时');
    } catch (_) {
      return (match: null, failureReason: '获取详情失败');
    }
    if (isCancelled()) return (match: null, failureReason: '已取消');

    var episodes = detail.episodes
        .where((e) => e.id.trim().isNotEmpty)
        .toList(growable: false);
    String? sourceCode;
    if (episodes.isEmpty && detail.sources.isNotEmpty) {
      for (final source in detail.sources) {
        final flatList = source.flattened;
        if (flatList.isEmpty) continue;
        final code = flatList.first.code.trim();
        if (code.isEmpty) continue;
        sourceCode = code;
        try {
          final fetched = await runEpisodes(
            candidate.provider,
            candidate.mediaId,
            code,
          ).timeout(probeTimeout);
          episodes = fetched
              .where((e) => e.id.trim().isNotEmpty)
              .toList(growable: false);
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

    final targetIndex = _findEpisodeIndex(
      episodes,
      targetEpisodeId: targetEpisodeId,
      targetEpisodeTitle: targetEpisodeTitle,
    );
    final targetEpisode = episodes[targetIndex];
    sourceCode ??= _firstSourceCode(detail, targetEpisode);

    List<StreamCandidate> streams;
    try {
      streams = await runResolve(
        candidate.provider,
        targetEpisode.id,
        req: PlayRequest(
          sourceCode: sourceCode,
          episodeId: targetEpisode.id,
          flag: targetEpisode.flag,
          episodeTitle: targetEpisode.title,
          episodeOrder: targetEpisode.index,
        ),
      ).timeout(probeTimeout);
    } on TimeoutException {
      return (match: null, failureReason: '解析播放流超时');
    } catch (_) {
      return (match: null, failureReason: '解析播放流失败');
    }

    final playable = streams
        .where((s) => s.isPlayable && s.url.trim().isNotEmpty)
        .toList(growable: false);
    if (playable.isEmpty) {
      return (match: null, failureReason: '无有效可播放流');
    }

    final resolvedTitle =
        detail.title.trim().isNotEmpty ? detail.title.trim() : candidate.title;
    return (
      match: DoubanAutoPlayMatch(
        provider: candidate.provider,
        providerName: candidate.providerName,
        mediaId: candidate.mediaId,
        title: resolvedTitle,
        cover: detail.cover ?? candidate.cover ?? fallbackCover,
        detail: detail,
        episodeId: targetEpisode.id,
        episodeTitle: targetEpisode.title,
        sourceCode: sourceCode,
        episodes: episodes,
        episodeIndex: targetIndex,
        streamCount: playable.length,
        fromHistory: fromHistory,
        historyEntry: historyEntry,
        resumePosition: resumePosition,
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

import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../ui/home_page.dart' show kTvboxAggregateId;
import '../ui/search_page.dart' show aggregateChildOf;
import 'provider_display.dart';
import 'source_origin_display.dart';
import 'sourin_api.dart';
import 'title_match.dart';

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
  static void debugResetRunners() {
    debugSearchRunner = null;
    debugDetailRunner = null;
    debugEpisodesRunner = null;
    debugResolveRunner = null;
  }

  final DoubanSearchRunner? searchRunner;
  final DoubanDetailRunner? detailRunner;
  final DoubanEpisodesRunner? episodesRunner;
  final DoubanResolveRunner? resolveRunner;
  final Duration initialWaitWindow;
  final Duration probeTimeout;
  final Duration maxSearchWait;
  final int maxProbeAttempts;
  final Set<String> catalogOnlyProviderIds;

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
    if (provider == kTvboxAggregateId) {
      final child = aggregateChildOf(rawItemId);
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

    if (preferCurrentSource) {
      final (prefProvider, prefMediaId) = _splitMediaKey(
        catalogItem.id,
        catalogItem.provider ?? '',
      );
      final prefAvailKey = _availabilityKeyFor(prefProvider, catalogItem.id);
      if (prefProvider.isNotEmpty &&
          prefMediaId.isNotEmpty &&
          !_isExcludedProvider(prefProvider) &&
          !_isExcludedProvider(prefAvailKey)) {
        final explicitName = preferProviderName?.trim();
        final providerName = formatProviderDisplayName(
          (explicitName != null && explicitName.isNotEmpty)
              ? explicitName
              : prefProvider,
          providerId: prefAvailKey,
        );
        final prefKey = '$prefProvider|$prefMediaId';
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
        searchedSources = 1;

        onProgress?.call(
          DoubanAutoPlayProgress(
            stage: DoubanAutoPlayStage.probing,
            message: '正在连接「$providerName」直接起播…',
            searchedSources: 1,
            candidateCount: 1,
            triedCount: 0,
            currentProviderName: providerName,
          ),
        );

        if (cancelled()) {
          stopSearch = true;
          return const DoubanAutoPlayResult(
            failureReason: '已取消自动寻源',
            searchedSources: 1,
            matchedCandidates: 1,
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
              searchedSources: 1,
              candidateCount: 1,
              triedCount: 1,
              currentProviderName: resolved.providerName,
            ),
          );
          return DoubanAutoPlayResult(
            match: resolved,
            searchedSources: 1,
            matchedCandidates: 1,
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

    final firstEpisode = episodes.first;
    sourceCode ??= _firstSourceCode(detail, firstEpisode);

    List<StreamCandidate> streams;
    try {
      streams = await runResolve(
        candidate.provider,
        firstEpisode.id,
        req: PlayRequest(
          sourceCode: sourceCode,
          episodeId: firstEpisode.id,
          flag: firstEpisode.flag,
          episodeTitle: firstEpisode.title,
          episodeOrder: firstEpisode.index,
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
        episodeId: firstEpisode.id,
        episodeTitle: firstEpisode.title,
        sourceCode: sourceCode,
        episodes: episodes,
        episodeIndex: 0,
        streamCount: playable.length,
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

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../ui/widgets/line_quality_builder.dart';
import 'ffi.dart' show SourinCore;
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

typedef DoubanPanAuthStatusRunner = Future<Set<String>?> Function();

typedef DoubanProbeLineQualitiesRunner = Future<LineQualitySnapshot> Function({
  required String provider,
  required String contentId,
  required List<Episode> episodes,
  required Episode current,
  Duration? timeout,
});

const Map<String, String> _kPanKindAliases = <String, String>{
  'quark': 'quark',
  'panquark': 'quark',
  'pan-quark': 'quark',
  '夸克': 'quark',
  'uc': 'uc',
  'panuc': 'uc',
  'pan-uc': 'uc',
  'baidu': 'baidu',
  'panbaidu': 'baidu',
  'pan-baidu': 'baidu',
  '百度': 'baidu',
  'aliyun': 'aliyun',
  'ali': 'aliyun',
  'alipan': 'aliyun',
  'panali': 'aliyun',
  'pan-ali': 'aliyun',
  '阿里': 'aliyun',
  '115': '115',
  'pan115': '115',
  'pan-115': '115',
  '123': '123',
  'pan123': '123',
  'pan-123': '123',
  'tianyi': 'tianyi',
  'cloud189': 'tianyi',
  '189': 'tianyi',
  'pantianyi': 'tianyi',
  'pan-tianyi': 'tianyi',
  '天翼': 'tianyi',
  'guangya': 'guangya',
  'panguangya': 'guangya',
  'pan-guangya': 'guangya',
  '光鸭': 'guangya',
  'xunlei': 'xunlei',
  'panxunlei': 'xunlei',
  'pan-xunlei': 'xunlei',
  '迅雷': 'xunlei',
  'pikpak': 'pikpak',
  'panpikpak': 'pikpak',
  'pan-pikpak': 'pikpak',
  'caiyun': 'caiyun',
  'yidong': 'caiyun',
  'yidong4k': 'caiyun',
  '139': 'caiyun',
  '移动': 'caiyun',
};

const Map<String, String> _kPanShareHostKinds = <String, String>{
  'pan.quark.cn': 'quark',
  'drive.uc.cn': 'uc',
  'pan.baidu.com': 'baidu',
  'aliyundrive.com': 'aliyun',
  'alipan.com': 'aliyun',
  '123pan.com': '123',
  '123684.com': '123',
  '123pan.cn': '123',
  '115.com': '115',
  '115cdn.com': '115',
  'anxia.com': '115',
  'cloud.189.cn': 'tianyi',
  'guangyapan.com': 'guangya',
  'pan.xunlei.com': 'xunlei',
  'xunlei.com': 'xunlei',
  'mypikpak.com': 'pikpak',
  'yun.139.com': 'caiyun',
  'caiyun.139.com': 'caiyun',
};

const Set<String> kAnonymousPlayablePanKinds = <String>{'caiyun'};

bool isAnonymousPlayablePanKind(String? kind) =>
    kind != null && kAnonymousPlayablePanKinds.contains(kind);

final RegExp _kImportedPanProviderRegex =
    RegExp(r'^csp-([a-z0-9_]+)-[0-9a-f]{8}(?:-[1-9][0-9]*)?$');

String? normalizePanKind(String? raw) {
  final trimmed = raw?.trim().toLowerCase() ?? '';
  if (trimmed.isEmpty) return null;
  return _kPanKindAliases[trimmed];
}

String? _detectPanKindFromFreeText(String? raw) {
  final trimmed = raw?.trim() ?? '';
  if (trimmed.isEmpty) return null;
  final lower = trimmed.toLowerCase();
  final direct = _kPanKindAliases[lower];
  if (direct != null) return direct;

  if (lower.contains('quark') || trimmed.contains('夸克')) return 'quark';
  if (lower.contains('baidu') || trimmed.contains('百度')) return 'baidu';
  if (lower.contains('aliyun') ||
      lower.contains('alipan') ||
      trimmed.contains('阿里')) {
    return 'aliyun';
  }
  if (lower.contains('tianyi') ||
      lower.contains('cloud189') ||
      trimmed.contains('天翼')) {
    return 'tianyi';
  }
  if (lower.contains('guangya') || trimmed.contains('光鸭')) return 'guangya';
  if (lower.contains('xunlei') || trimmed.contains('迅雷')) return 'xunlei';
  if (lower.contains('pikpak')) return 'pikpak';
  if (lower.contains('caiyun') ||
      lower.contains('yidong4k') ||
      trimmed.contains('移动云盘') ||
      trimmed.contains('彩云')) {
    return 'caiyun';
  }
  if (RegExp(r'(^|[^a-z0-9])uc([^a-z0-9]|$)', caseSensitive: false)
          .hasMatch(lower) ||
      trimmed.contains('UC网盘') ||
      trimmed.contains('uc网盘') ||
      trimmed.contains('UC云盘')) {
    return 'uc';
  }
  if (RegExp(r'(^|[^0-9])115([^0-9]|$)').hasMatch(lower) &&
      (lower.contains('pan') ||
          trimmed.contains('盘') ||
          lower == '115')) {
    return '115';
  }
  if (RegExp(r'(^|[^0-9])123([^0-9]|$)').hasMatch(lower) &&
      (lower.contains('pan') || trimmed.contains('盘') || lower == '123')) {
    return '123';
  }
  return null;
}

/// Recognizes a dedicated cloud-drive provider (e.g. `csp-pan-quark`).
/// Multi-drive share aggregators (such as `PanShare` / `Wogg`) return null so
/// they can still be inspected at the episode/line level.
String? detectPanKindForSource(
  String providerId, {
  String? providerName,
}) {
  final pid = providerId.trim().toLowerCase();
  if (pid.isNotEmpty) {
    if (pid.startsWith('csp-')) {
      final rest = pid.substring(4);
      final direct = _kPanKindAliases[rest];
      if (direct != null) return direct;
      final imported = _kImportedPanProviderRegex.firstMatch(pid)?.group(1);
      if (imported != null) {
        final mapped = _kPanKindAliases[imported];
        if (mapped != null) return mapped;
      }
    } else {
      final direct = _kPanKindAliases[pid];
      if (direct != null) return direct;
    }
    if (pid.contains('pan-quark') || pid.contains('pan_quark')) return 'quark';
    if (pid.contains('pan-uc') || pid.contains('pan_uc')) return 'uc';
    if (pid.contains('pan-baidu') || pid.contains('pan_baidu')) return 'baidu';
    if (pid.contains('pan-ali') ||
        pid.contains('pan_ali') ||
        pid.contains('aliyun')) {
      return 'aliyun';
    }
    if (pid.contains('pan-115') || pid.contains('pan_115')) return '115';
    if (pid.contains('pan-123') || pid.contains('pan_123')) return '123';
    if (pid.contains('pan-tianyi') ||
        pid.contains('pan_tianyi') ||
        pid.contains('cloud189')) {
      return 'tianyi';
    }
    if (pid.contains('pan-guangya') || pid.contains('pan_guangya')) {
      return 'guangya';
    }
    if (pid.contains('pan-xunlei') || pid.contains('pan_xunlei')) {
      return 'xunlei';
    }
    if (pid.contains('pikpak')) return 'pikpak';
    if (pid.contains('caiyun') || pid.contains('yidong4k')) return 'caiyun';
  }
  if (providerName != null && providerName.trim().isNotEmpty) {
    final name = providerName.trim();
    if (name.contains('网盘') ||
        name.contains('云盘') ||
        name.toLowerCase().contains('pikpak')) {
      return _detectPanKindFromFreeText(name);
    }
  }
  return null;
}

String? _panKindFromUriString(String raw) {
  var value = raw.trim();
  if (value.isEmpty) return null;
  if (!value.startsWith('tvbox-line:')) {
    value = value.replaceFirst(RegExp(r'^[\w-]+::'), '');
  }
  if (value.startsWith('tvbox-line:')) {
    final match = RegExp(r'^tvbox-line:([1-9][0-9]*):').firstMatch(value);
    if (match != null) {
      value = value.substring(match.end);
    }
  } else if (value.startsWith('pan|') || value.startsWith('res|')) {
    value = value.substring(4);
  } else if (value.contains('\u0001')) {
    value = value.split('\u0001').last;
  }

  if (value.startsWith('bd-file:')) return 'baidu';

  final isPanFile = value.startsWith('panfile:');
  if (isPanFile || value.startsWith('app99:')) {
    if (value.length <= 8192) {
      try {
        final encoded = base64Url.normalize(value.substring(isPanFile ? 8 : 6));
        final data = jsonDecode(utf8.decode(base64Url.decode(encoded)));
        if (data is Map) {
          if (isPanFile) {
            return normalizePanKind(data['kind']?.toString());
          }
          final url = data['url']?.toString();
          if (url != null && url.isNotEmpty) {
            value = url;
          }
        }
      } catch (_) {
        return null;
      }
    }
  }

  final uri = Uri.tryParse(value);
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    return null;
  }
  final host = uri.host.toLowerCase();
  for (final entry in _kPanShareHostKinds.entries) {
    if (host == entry.key || host.endsWith('.${entry.key}')) {
      return entry.value;
    }
  }
  return null;
}

String? detectPanKindForEpisodeOrLine({
  String? flag,
  String? sourceCode,
  String? sourceTitle,
  String? episodeId,
  String? url,
}) {
  if (url != null) {
    final fromUrl = _panKindFromUriString(url);
    if (fromUrl != null) return fromUrl;
  }
  if (episodeId != null) {
    final fromId = _panKindFromUriString(episodeId);
    if (fromId != null) return fromId;
  }
  for (final label in <String?>[flag, sourceCode, sourceTitle]) {
    final fromLabel = _detectPanKindFromFreeText(label);
    if (fromLabel != null) return fromLabel;
  }
  return null;
}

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
    this.isPan = false,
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
  final bool isPan;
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
    this.panAuthStatusRunner,
    this.probeLineQualitiesRunner,
    this.initialWaitWindow = const Duration(milliseconds: 1200),
    this.probeTimeout = const Duration(seconds: 5),
    this.historyProbeTimeout = const Duration(seconds: 4),
    this.maxSearchWait = const Duration(seconds: 12),
    this.maxProbeAttempts = 12,
    this.maxConcurrency = 4,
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
  static DoubanPanAuthStatusRunner? debugPanAuthStatusRunner;

  @visibleForTesting
  static DoubanProbeLineQualitiesRunner? debugProbeLineQualitiesRunner;

  static const Duration _kAuthCacheTtl = Duration(seconds: 30);
  static Set<String>? _cachedPanAuthKinds;
  static DateTime? _cachedPanAuthAt;
  static Set<String>? _cachedEnabledProviders;
  static DateTime? _cachedEnabledProvidersAt;

  static void invalidatePanAuthCache() {
    _cachedPanAuthKinds = null;
    _cachedPanAuthAt = null;
  }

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
    debugPanAuthStatusRunner = null;
    debugProbeLineQualitiesRunner = null;
    invalidatePanAuthCache();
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
  final DoubanPanAuthStatusRunner? panAuthStatusRunner;
  final DoubanProbeLineQualitiesRunner? probeLineQualitiesRunner;
  final Duration initialWaitWindow;
  final Duration probeTimeout;
  final Duration historyProbeTimeout;
  final Duration maxSearchWait;
  final int maxProbeAttempts;
  final int maxConcurrency;
  final bool useSearchCache;
  final Set<String> catalogOnlyProviderIds;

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
        DateTime.now().difference(cachedAt) < _kAuthCacheTtl) {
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

  static Future<Set<String>?> _defaultPanAuthStatusRunner() async {
    final cached = _cachedPanAuthKinds;
    final cachedAt = _cachedPanAuthAt;
    if (cached != null &&
        cachedAt != null &&
        DateTime.now().difference(cachedAt) < _kAuthCacheTtl) {
      return cached;
    }
    try {
      final raw = await SourinCore.callAsync('pan_auth_status', const {});
      if (raw is! Map) return null;
      final accounts = raw['accounts'];
      if (accounts is! List) return null;
      final loggedIn = <String>{};
      for (final row in accounts) {
        if (row is! Map) continue;
        if (row['loggedIn'] == true && row['expired'] != true) {
          final kind = normalizePanKind(row['kind']?.toString());
          if (kind != null) loggedIn.add(kind);
        }
      }
      final frozen = Set<String>.unmodifiable(loggedIn);
      _cachedPanAuthKinds = frozen;
      _cachedPanAuthAt = DateTime.now();
      return frozen;
    } catch (_) {
      return null;
    }
  }

  static Future<Set<String>?> loadLoggedInPanKinds({
    DoubanPanAuthStatusRunner? runner,
    bool forceRefresh = false,
  }) async {
    if (forceRefresh) invalidatePanAuthCache();
    final activeRunner =
        runner ?? debugPanAuthStatusRunner ?? _defaultPanAuthStatusRunner;
    try {
      final raw = await activeRunner();
      if (raw == null) return null;
      return <String>{
        for (final item in raw)
          if (normalizePanKind(item) != null) normalizePanKind(item)!,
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
    required Set<String>? loggedInPanKinds,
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
      if (_isUnloggedPanSource(provider, availKey, loggedInPanKinds)) {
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

  static bool _isUnloggedPanKind(String? kind, Set<String>? loggedInPanKinds) {
    if (kind == null || loggedInPanKinds == null) return false;
    if (isAnonymousPlayablePanKind(kind)) return false;
    return !loggedInPanKinds.contains(kind);
  }

  static bool _isUnloggedPanSource(
    String provider,
    String availabilityKey,
    Set<String>? loggedInPanKinds, {
    String? providerName,
  }) {
    if (loggedInPanKinds == null) return false;
    final kind = detectPanKindForSource(
          availabilityKey,
          providerName: providerName,
        ) ??
        detectPanKindForSource(provider, providerName: providerName);
    return _isUnloggedPanKind(kind, loggedInPanKinds);
  }

  bool _isExcludedProvider(String providerId) {
    final normalized = providerId.trim().toLowerCase();
    if (normalized.isEmpty) return true;
    if (isDemoProvider(normalized)) return true;
    if (isDoubanProviderId(normalized)) return true;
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
    if (a.isPan != b.isPan) {
      return a.isPan ? 1 : -1;
    }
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
    bool bypassSearchCache = false,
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
    final activePanAuthRunner = panAuthStatusRunner ?? debugPanAuthStatusRunner;
    final runProbeLineQualities = probeLineQualitiesRunner ??
        debugProbeLineQualitiesRunner ??
        _defaultProbeLineQualitiesRunner;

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

    // Fetch pan auth status in parallel with history & enabled providers to
    // avoid blocking history resume behind serial listProviders calls.
    final panAuthFuture = loadLoggedInPanKinds(runner: activePanAuthRunner);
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

    final loggedInPanKinds = await panAuthFuture;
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
          itemProvider: itemProvider,
          itemMediaId: itemMediaId,
          enabledProviders: enabledProviders,
          loggedInPanKinds: loggedInPanKinds,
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
            title: matchedHistory.title.trim().isNotEmpty
                ? matchedHistory.title.trim()
                : targetTitle,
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
              return await runDetail(histProvider, histMediaId).timeout(budget);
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
              histOutcome = await _probeCandidate(
                histCandidate,
                fallbackCover: histCover,
                runDetail: runDetail,
                runEpisodes: runEpisodes,
                runResolve: runResolve,
                runProbeLineQualities: runProbeLineQualities,
                isCancelled: cancelled,
                loggedInPanKinds: loggedInPanKinds,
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
          !_isExcludedProvider(prefAvailKey) &&
          !_isUnloggedPanSource(
            prefProvider,
            prefAvailKey,
            loggedInPanKinds,
            providerName: preferProviderName,
          )) {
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
          runProbeLineQualities: runProbeLineQualities,
          isCancelled: cancelled,
          loggedInPanKinds: loggedInPanKinds,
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
      if (_isUnloggedPanSource(
        ev.provider,
        ev.provider,
        loggedInPanKinds,
        providerName: ev.providerName,
      )) {
        return;
      }
      if (ev.provider != probedPreferredProvider) {
        searchedSources++;
      }
      if (ev.kind == SearchEventKind.hit && ev.items.isNotEmpty) {
        final relevantItems = ev.items
            .where((item) => isRelevantWorkMatch(targetTitle, item.title))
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
          if (_isUnloggedPanSource(
            provider,
            availKey,
            loggedInPanKinds,
            providerName: displayName,
          )) {
            continue;
          }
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
            title: item.title.trim().isNotEmpty ? item.title : targetTitle,
            cover: firstNonEmptyCover([item.cover, catalogItem.cover]),
            similarity: sim,
            arrivalOrder: arrivalCounter++,
            isPan:
                detectPanKindForSource(availKey, providerName: displayName) !=
                    null ||
                detectPanKindForSource(provider, providerName: displayName) !=
                    null,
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
    var inFlight = 0;
    var launchedCount = triedAttempts.length;
    var winnerFound = false;
    DoubanAutoPlayMatch? winningMatch;
    Completer<void>? poolEventWaiter;

    bool probeCancelled() => winnerFound || cancelled();

    void notifyPool() {
      final waiter = poolEventWaiter;
      if (waiter != null && !waiter.isCompleted) {
        waiter.complete();
      }
      poolEventWaiter = null;
    }

    void launchProbe(_RankedCandidate candidate) {
      probedKeys.add(candidate.key);
      inFlight++;
      launchedCount++;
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
          fallbackCover: catalogItem.cover,
          runDetail: runDetail,
          runEpisodes: runEpisodes,
          runResolve: runResolve,
          runProbeLineQualities: runProbeLineQualities,
          isCancelled: probeCancelled,
          loggedInPanKinds: loggedInPanKinds,
        ).then((attemptOutcome) {
          inFlight--;
          if (winnerFound || cancelled()) {
            notifyPool();
            return;
          }
          if (attemptOutcome.match != null) {
            winnerFound = true;
            stopSearch = true;
            winningMatch = attemptOutcome.match;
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
          inFlight--;
          if (!winnerFound && !cancelled()) {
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

    while (!cancelled() && !winnerFound) {
      while (!cancelled() &&
          !winnerFound &&
          inFlight < concurrency &&
          launchedCount < maxProbeAttempts) {
        final unprobed = candidatesByKey.values
            .where((c) => !probedKeys.contains(c.key))
            .toList(growable: false)
          ..sort(_compareCandidates);
        if (unprobed.isEmpty) break;
        launchProbe(unprobed.first);
      }

      if (winnerFound) break;
      if (cancelled()) {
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

    if (winnerFound && winningMatch != null) {
      stopSearch = true;
      final m = winningMatch!;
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
    required String? fallbackCover,
    required DoubanDetailRunner runDetail,
    required DoubanEpisodesRunner runEpisodes,
    required DoubanResolveRunner runResolve,
    required DoubanProbeLineQualitiesRunner runProbeLineQualities,
    required bool Function() isCancelled,
    required Set<String>? loggedInPanKinds,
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
        detail = await runDetail(candidate.provider, candidate.mediaId)
            .timeout(budget);
      } on TimeoutException {
        return (match: null, failureReason: '获取详情超时');
      } catch (_) {
        return (match: null, failureReason: '获取详情失败');
      }
    }
    if (isCancelled()) return (match: null, failureReason: '已取消');

    var skippedUnloggedPan = false;
    var episodes = detail.episodes
        .where((e) => e.id.trim().isNotEmpty)
        .toList(growable: false);
    String? sourceCode;
    if (episodes.isNotEmpty) {
      final directEps = <Episode>[];
      final loggedPanEps = <Episode>[];
      for (final ep in episodes) {
        final kind = detectPanKindForEpisodeOrLine(
          flag: ep.flag,
          episodeId: ep.id,
        );
        if (_isUnloggedPanKind(kind, loggedInPanKinds)) {
          skippedUnloggedPan = true;
          continue;
        }
        if (kind == null) {
          directEps.add(ep);
        } else {
          loggedPanEps.add(ep);
        }
      }
      final hasTarget = (targetEpisodeId?.trim().isNotEmpty ?? false) ||
          (targetEpisodeTitle?.trim().isNotEmpty ?? false);
      final targetInLoggedPan = hasTarget &&
          loggedPanEps.any(
            (e) =>
                (targetEpisodeId != null &&
                    e.id.trim() == targetEpisodeId.trim()) ||
                (targetEpisodeTitle != null &&
                    _normEpisodeTitle(e.title) ==
                        _normEpisodeTitle(targetEpisodeTitle)),
          );
      if (targetInLoggedPan &&
          !directEps.any(
            (e) =>
                (targetEpisodeId != null &&
                    e.id.trim() == targetEpisodeId.trim()) ||
                (targetEpisodeTitle != null &&
                    _normEpisodeTitle(e.title) ==
                        _normEpisodeTitle(targetEpisodeTitle)),
          )) {
        episodes = loggedPanEps;
      } else if (directEps.isNotEmpty) {
        episodes = directEps;
      } else if (loggedPanEps.isNotEmpty) {
        episodes = loggedPanEps;
      } else {
        episodes = const <Episode>[];
      }
    }

    if (episodes.isEmpty && detail.sources.isNotEmpty) {
      final directLines = <PlaySource>[];
      final loggedPanLines = <PlaySource>[];
      for (final source in detail.sources) {
        for (final flat in source.flattened) {
          final code = flat.code.trim();
          if (code.isEmpty) continue;
          final lineKind = detectPanKindForEpisodeOrLine(
            sourceCode: code,
            sourceTitle: flat.label,
          );
          if (_isUnloggedPanKind(lineKind, loggedInPanKinds)) {
            skippedUnloggedPan = true;
            continue;
          }
          if (lineKind == null) {
            directLines.add(flat);
          } else {
            loggedPanLines.add(flat);
          }
        }
      }
      final orderedLines = <PlaySource>[...directLines, ...loggedPanLines];
      for (final flat in orderedLines) {
        if (isCancelled()) return (match: null, failureReason: '已取消');
        final budget = nextTimeout();
        if (budget <= Duration.zero) {
          return (match: null, failureReason: '获取剧集超时');
        }
        final code = flat.code.trim();
        sourceCode = code;
        try {
          final fetched = await runEpisodes(
            candidate.provider,
            candidate.mediaId,
            code,
          ).timeout(budget);
          final nonEmpty = fetched
              .where((e) => e.id.trim().isNotEmpty)
              .toList(growable: false);
          final filtered = nonEmpty.where((e) {
            final epKind = detectPanKindForEpisodeOrLine(
              flag: e.flag ?? code,
              sourceCode: code,
              sourceTitle: flat.label,
              episodeId: e.id,
            );
            if (_isUnloggedPanKind(epKind, loggedInPanKinds)) {
              skippedUnloggedPan = true;
              return false;
            }
            return true;
          }).toList(growable: false);
          episodes = filtered;
        } catch (_) {
          episodes = const <Episode>[];
        }
        if (episodes.isNotEmpty) break;
      }
    }

    if (episodes.isEmpty) {
      return (
        match: null,
        failureReason: skippedUnloggedPan ? '需登录对应网盘' : '未找到可播剧集',
      );
    }
    if (isCancelled()) return (match: null, failureReason: '已取消');

    var targetIndex = _findEpisodeIndex(
      episodes,
      targetEpisodeId: targetEpisodeId,
      targetEpisodeTitle: targetEpisodeTitle,
    );
    var targetEpisode = episodes[targetIndex];
    sourceCode ??= _firstSourceCode(detail, targetEpisode);

    Episode? fallbackEpisode;
    int? fallbackIndex;
    String? fallbackSourceCode;

    final isLockedEpisodeId = targetEpisodeId?.trim().isNotEmpty ?? false;
    if (!isLockedEpisodeId) {
      final nonPanFlags = <String>{};
      for (final ep in episodes) {
        final flag = ep.flag?.trim() ?? '';
        if (flag.isEmpty) continue;
        final kind = detectPanKindForEpisodeOrLine(
          flag: flag,
          episodeId: ep.id,
        );
        if (kind == null) {
          nonPanFlags.add(flag);
        }
      }
      final remainingForProbe = nextTimeout();
      if (nonPanFlags.length >= 2 &&
          remainingForProbe > const Duration(milliseconds: 600)) {
        final sameEpisodeMap = LineQualityBuilder.sameEpisodeByLine(
          episodes: episodes,
          current: targetEpisode,
        );
        final candidateFlags = [
          for (final flag in sameEpisodeMap.keys)
            if (nonPanFlags.contains(flag)) flag,
        ];
        if (candidateFlags.length >= 2) {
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
              qualitySnapshot = await runProbeLineQualities(
                provider: candidate.provider,
                contentId: candidate.mediaId,
                episodes: episodes,
                current: targetEpisode,
                timeout: probeLimit,
              ).timeout(probeLimit);
            } catch (_) {
              qualitySnapshot = null;
            }
            if (isCancelled()) return (match: null, failureReason: '已取消');
            if (qualitySnapshot != null && qualitySnapshot.hasMeasuredHeight) {
              final sortedFlags =
                  qualitySnapshot.sorted(candidateFlags, (f) => f);
              final bestFlag = sortedFlags.isEmpty ? null : sortedFlags.first;
              final bestReading =
                  bestFlag == null ? null : qualitySnapshot.readingOf(bestFlag);
              if (bestFlag != null &&
                  bestReading != null &&
                  !bestReading.failed &&
                  bestReading.height > 0) {
                final bestEpisode = sameEpisodeMap[bestFlag];
                final origFlag = targetEpisode.flag?.trim() ?? '';
                final origReading = origFlag.isEmpty
                    ? null
                    : qualitySnapshot.readingOf(origFlag);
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
                  fallbackEpisode = targetEpisode;
                  fallbackIndex = targetIndex;
                  fallbackSourceCode = sourceCode;
                  targetEpisode = bestEpisode;
                  final bestIdx =
                      episodes.indexWhere((e) => e.id == bestEpisode.id);
                  if (bestIdx >= 0) {
                    targetIndex = bestIdx;
                  }
                  sourceCode = bestFlag;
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
      final playable = streams.where((s) {
        if (!s.isPlayable || s.url.trim().isEmpty) return false;
        final urlKind = detectPanKindForEpisodeOrLine(url: s.url);
        if (_isUnloggedPanKind(urlKind, loggedInPanKinds)) {
          skippedUnloggedPan = true;
          return false;
        }
        return true;
      }).toList(growable: false);
      if (playable.isEmpty) {
        return (
          playable: const <StreamCandidate>[],
          failureReason: skippedUnloggedPan ? '需登录对应网盘' : '无有效可播放流',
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

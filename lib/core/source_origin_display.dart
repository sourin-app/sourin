import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show ValueNotifier, immutable, visibleForTesting;

import 'provider_display.dart';
import 'sourin_api.dart';
import 'ui_prefs.dart';

const String kDefaultTvboxOriginName = 'TVBox 订阅';
const int kSourceOriginPaletteSize = 8;

const List<String> _tvboxFileSuffixes = <String>[
  '.json5',
  '.jsonc',
  '.json',
  '.txt',
  '.js',
  '.cfg',
  '.m3u8',
  '.m3u',
];

const Set<String> _genericTvboxSegments = <String>{
  'index',
  'api',
  'config',
  'tvbox',
  'main',
  'master',
  'raw',
  'blob',
  'refs',
  'heads',
  'branch',
  'default',
  'sub',
  'list',
  'online',
  'all',
  'box',
  'tv',
  'v1',
  'v2',
  'v3',
};

bool isDemoProvider(String providerId) => providerId.trim() == 'demo';

/// 判断该源是否为「仅视频信息/目录来源、无播放能力」的只读信息源插件。
bool isCatalogOnlyProvider(ProviderManifest p) => p.isCatalogOnly;

/// 运行期已注册只读信息源（`@type catalog` / `capabilities.catalogOnly`）的 ID 缓存，
/// 供仅持有 `providerId` 的选源、寻源与缓存刷新链路做 O(1) 判断，不依赖任何第三方名称硬编码。
class CatalogOnlyProviderStore {
  static final Set<String> _ids = <String>{};

  static void sync(Iterable<ProviderManifest> providers) {
    _ids
      ..clear()
      ..addAll(
        providers
            .where(isCatalogOnlyProvider)
            .map((p) => p.id.trim().toLowerCase())
            .where((id) => id.isNotEmpty),
      );
  }

  static bool contains(String? providerId) {
    final normalized = providerId?.trim().toLowerCase() ?? '';
    if (normalized.isEmpty) return false;
    return _ids.contains(normalized);
  }

  static void clear() => _ids.clear();
}

bool hasRemoteOriginUrl(SourceOrigin origin) {
  final uri = Uri.tryParse(origin.primaryUrl.trim());
  return uri != null &&
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty;
}

bool isAggregateTvboxOrigin(SourceOrigin origin) =>
    origin.kind == 'tvbox' && hasRemoteOriginUrl(origin);

String _stripTvboxSuffix(String segment) {
  final lower = segment.toLowerCase();
  for (final suffix in _tvboxFileSuffixes) {
    if (lower.endsWith(suffix) && segment.length > suffix.length) {
      return segment.substring(0, segment.length - suffix.length);
    }
  }
  return segment;
}

bool _isGenericTvboxSegment(String segment) {
  final lower = segment.trim().toLowerCase();
  return lower.isEmpty || _genericTvboxSegments.contains(lower);
}

bool _isDefaultPort(Uri uri) =>
    (uri.scheme == 'http' && uri.port == 80) ||
    (uri.scheme == 'https' && uri.port == 443);

String _deriveOriginShortNameFromUrl(String rawUrl) {
  final trimmed = rawUrl.trim();
  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty) {
    return kDefaultTvboxOriginName;
  }

  final host = uri.hasPort && !_isDefaultPort(uri)
      ? '${uri.host}:${uri.port}'
      : uri.host;
  final segments = uri.pathSegments
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList(growable: false);

  String candidate;
  if (segments.isNotEmpty) {
    final last = segments.last;
    final parents = segments.sublist(0, segments.length - 1);
    final stem = _stripTvboxSuffix(last).trim();
    final stemMeaningful =
        !_isGenericTvboxSegment(stem) && stem.runes.length >= 2;
    if (stemMeaningful) {
      candidate = stem;
    } else {
      String? meaningfulParent;
      for (var i = parents.length - 1; i >= 0; i--) {
        final seg = parents[i];
        if (!_isGenericTvboxSegment(seg) && seg.runes.length >= 2) {
          meaningfulParent = seg;
          break;
        }
      }
      if (meaningfulParent != null) {
        candidate = stem.isEmpty ? meaningfulParent : '$meaningfulParent/$stem';
      } else if (stem.isNotEmpty && !_isGenericTvboxSegment(stem)) {
        candidate = '$host/$stem';
      } else {
        candidate = host;
      }
    }
  } else {
    candidate = host;
  }

  final normalized = candidate.trim();
  if (normalized.isEmpty) return kDefaultTvboxOriginName;
  if (normalized.runes.length <= 60) return normalized;
  return String.fromCharCodes(normalized.runes.take(60));
}

String formatOriginShortName(SourceOrigin origin) {
  final trimmedName = origin.name.trim();
  if (trimmedName.isNotEmpty && trimmedName != kDefaultTvboxOriginName) {
    return trimmedName;
  }
  final primary = origin.primaryUrl.trim();
  if (primary.isNotEmpty) {
    final derived = _deriveOriginShortNameFromUrl(primary);
    if (derived != kDefaultTvboxOriginName) return derived;
  }
  final fallback = origin.lastSuccessfulUrl?.trim() ?? '';
  if (fallback.isNotEmpty) {
    return _deriveOriginShortNameFromUrl(fallback);
  }
  return kDefaultTvboxOriginName;
}

String _normalizeUrlForHash(String rawUrl) {
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty) return '';
  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
    return trimmed.toLowerCase();
  }
  final scheme = uri.scheme.toLowerCase();
  final host = uri.host.toLowerCase();
  final portPart = uri.hasPort && !_isDefaultPort(uri) ? ':${uri.port}' : '';
  var path = uri.path;
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  final queryPart = uri.hasQuery ? '?${uri.query}' : '';
  return '$scheme://$host$portPart$path$queryPart';
}

// FNV-1a 32-bit keeps palette assignment deterministic across runs and platforms.
int _stableHash32(String input) {
  var hash = 0x811c9dc5;
  for (final unit in input.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash;
}

int originPaletteIndexFor(
  SourceOrigin origin, {
  int paletteSize = kSourceOriginPaletteSize,
}) {
  if (paletteSize <= 0) return 0;
  final id = origin.id.trim();
  final key = id.isNotEmpty ? id : _normalizeUrlForHash(origin.primaryUrl);
  return _stableHash32(key) % paletteSize;
}

String _originDedupeKey(SourceOrigin origin) {
  final id = origin.id.trim();
  return id.isNotEmpty
      ? 'id:$id'
      : 'url:${_normalizeUrlForHash(origin.primaryUrl)}';
}

@immutable
class SourceOriginBadgeInfo {
  const SourceOriginBadgeInfo({
    required this.originId,
    required this.label,
    required this.paletteIndex,
    this.primaryUrl = '',
    this.isAggregate = true,
  });

  final String originId;
  final String label;
  final int paletteIndex;
  final String primaryUrl;
  final bool isAggregate;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SourceOriginBadgeInfo &&
          originId == other.originId &&
          label == other.label &&
          paletteIndex == other.paletteIndex &&
          primaryUrl == other.primaryUrl &&
          isAggregate == other.isAggregate;

  @override
  int get hashCode =>
      Object.hash(originId, label, paletteIndex, primaryUrl, isAggregate);
}

SourceOriginBadgeInfo badgeInfoForOrigin(SourceOrigin origin) =>
    SourceOriginBadgeInfo(
      originId: origin.id,
      label: formatOriginShortName(origin),
      paletteIndex: originPaletteIndexFor(origin),
      primaryUrl: origin.primaryUrl.trim(),
      isAggregate: isAggregateTvboxOrigin(origin),
    );

String formatProviderOriginsLabel(List<SourceOriginBadgeInfo> origins) {
  if (origins.isEmpty) return '';
  final names = <String>[];
  final seen = <String>{};
  for (final origin in origins) {
    final label = origin.label.trim();
    if (label.isEmpty || !seen.add(label)) continue;
    names.add(label);
  }
  if (names.isEmpty) return '';
  return '来自 ${names.join('、')}';
}

List<SourceOriginBadgeInfo> aggregateOriginsForProvider(
  String providerId,
  List<SourceOrigin> origins,
) {
  final pid = providerId.trim();
  if (pid.isEmpty || origins.isEmpty) {
    return const <SourceOriginBadgeInfo>[];
  }
  final seen = <String>{};
  final matched = <SourceOriginBadgeInfo>[];
  // 主归属排前，共享归属紧随其后，保证同一子源的多订阅来源展示顺序稳定。
  for (final origin in origins) {
    if (!isAggregateTvboxOrigin(origin)) continue;
    if (!origin.providerIds.contains(pid)) continue;
    if (!seen.add(_originDedupeKey(origin))) continue;
    matched.add(badgeInfoForOrigin(origin));
  }
  for (final origin in origins) {
    if (!isAggregateTvboxOrigin(origin)) continue;
    if (!origin.relatedProviderIds.contains(pid)) continue;
    if (!seen.add(_originDedupeKey(origin))) continue;
    matched.add(badgeInfoForOrigin(origin));
  }
  return List<SourceOriginBadgeInfo>.unmodifiable(matched);
}

class SourceOriginRegistry {
  SourceOriginRegistry._();

  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static SourceCatalog? _catalog;
  static Map<String, List<SourceOriginBadgeInfo>> _byProvider =
      const <String, List<SourceOriginBadgeInfo>>{};
  static Future<SourceCatalog?>? _inFlight;
  static int _generation = 0;

  static SourceCatalog? get catalog => _catalog;

  static Future<SourceCatalog?> refresh({bool force = false}) async {
    if (!force && _catalog != null) return _catalog;
    if (!force && _inFlight != null) return _inFlight!;

    final gen = ++_generation;
    final future = () async {
      try {
        final fetched = await SourinApi.getSourceCatalog();
        if (gen == _generation) {
          _applyCatalog(fetched);
        }
        return fetched;
      } catch (_) {
        return gen == _generation ? _catalog : null;
      }
    }();
    _inFlight = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlight, future)) {
        _inFlight = null;
      }
    }
  }

  static void syncCatalog(SourceCatalog catalog) {
    _generation++;
    _inFlight = null;
    _applyCatalog(catalog);
  }

  @visibleForTesting
  static void debugSetCatalog(SourceCatalog? catalog) {
    _generation++;
    _inFlight = null;
    _applyCatalog(catalog);
  }

  @visibleForTesting
  static void debugReset() => debugSetCatalog(null);

  static List<SourceOriginBadgeInfo> originsOf(String providerId) {
    final pid = providerId.trim();
    if (pid.isEmpty) return const <SourceOriginBadgeInfo>[];
    return _byProvider[pid] ?? const <SourceOriginBadgeInfo>[];
  }

  static SourceOriginBadgeInfo? primaryOriginOf(String providerId) {
    final list = originsOf(providerId);
    return list.isEmpty ? null : list.first;
  }

  static void _applyCatalog(SourceCatalog? catalog) {
    _catalog = catalog;
    if (catalog == null) {
      _byProvider = const <String, List<SourceOriginBadgeInfo>>{};
      revision.value++;
      return;
    }
    final index = <String, List<SourceOriginBadgeInfo>>{};
    final seenPerProvider = <String, Set<String>>{};
    for (final origin in catalog.origins) {
      if (!isAggregateTvboxOrigin(origin)) continue;
      final info = badgeInfoForOrigin(origin);
      final dedupeKey = _originDedupeKey(origin);
      for (final rawId in origin.providerIds) {
        final pid = rawId.trim();
        if (pid.isEmpty) continue;
        final seen = seenPerProvider.putIfAbsent(pid, () => <String>{});
        if (!seen.add(dedupeKey)) continue;
        index.putIfAbsent(pid, () => <SourceOriginBadgeInfo>[]).add(info);
      }
    }
    for (final origin in catalog.origins) {
      if (!isAggregateTvboxOrigin(origin)) continue;
      final info = badgeInfoForOrigin(origin);
      final dedupeKey = _originDedupeKey(origin);
      for (final rawId in origin.relatedProviderIds) {
        final pid = rawId.trim();
        if (pid.isEmpty) continue;
        final seen = seenPerProvider.putIfAbsent(pid, () => <String>{});
        if (!seen.add(dedupeKey)) continue;
        index.putIfAbsent(pid, () => <SourceOriginBadgeInfo>[]).add(info);
      }
    }
    _byProvider = Map<String, List<SourceOriginBadgeInfo>>.unmodifiable({
      for (final entry in index.entries)
        entry.key: List<SourceOriginBadgeInfo>.unmodifiable(entry.value),
    });
    revision.value++;
  }
}

class SourceAvailabilityStore {
  SourceAvailabilityStore._();

  static const int _maxAvailableLatency = 59999;
  static const int _availableUnknownLatencyPriority = 60000;
  static const int _uncheckedPriority = 100000;
  static const int _loginRequiredPriority = 200000;
  static const int _nonPlayablePriority = 300000;
  static const int _unavailablePriority = 400000;

  static final ValueNotifier<int> revision = ValueNotifier<int>(0);
  static final Map<String, SourceAvailabilityResult> _results =
      <String, SourceAvailabilityResult>{};

  static void recordAll(
    Iterable<SourceAvailabilityResult> results, {
    bool replace = false,
  }) {
    if (replace) {
      _results.clear();
    }
    for (final item in results) {
      final id = item.id.trim();
      if (id.isEmpty) continue;
      _results[id] = item;
    }
    revision.value++;
  }

  static SourceAvailabilityResult? of(String providerId) {
    final id = providerId.trim();
    if (id.isEmpty) return null;
    return _results[id];
  }

  static Map<String, SourceAvailabilityResult> all() =>
      Map<String, SourceAvailabilityResult>.unmodifiable(_results);

  static void clear() {
    if (_results.isEmpty) return;
    _results.clear();
    revision.value++;
  }

  /// Lower value means higher priority (ascending sort puts best source first).
  static int availabilityPriorityOf(String providerId) {
    final result = of(providerId);
    if (result == null) return _uncheckedPriority;
    return switch (result.status) {
      SourceAvailabilityStatus.available =>
        result.latencyMs == null
            ? _availableUnknownLatencyPriority
            : result.latencyMs!.clamp(0, _maxAvailableLatency),
      SourceAvailabilityStatus.loginRequired => _loginRequiredPriority,
      SourceAvailabilityStatus.catalogOnly ||
      SourceAvailabilityStatus.demoReadonly => _nonPlayablePriority,
      SourceAvailabilityStatus.unavailable => _unavailablePriority,
    };
  }

  static int comparePriority(String a, String b) =>
      availabilityPriorityOf(a).compareTo(availabilityPriorityOf(b));
}

int normalizeVideoHeight({int width = 0, int height = 0}) {
  if (width >= 3800 || height >= 2160) return 2160;
  if (width >= 2500 || height >= 1440) return 1440;
  if (width >= 1900 || height >= 1080) return 1080;
  if (width >= 1200 || height >= 720) return 720;
  return height > 0 ? height : 0;
}

int qualityTierForHeight(int height) {
  if (height >= 2160) return 5;
  if (height >= 1440) return 4;
  if (height >= 1080) return 3;
  if (height >= 720) return 2;
  if (height > 0) return 1;
  return 0;
}

String? qualitySizeLabel(int height) {
  if (height <= 0) return null;
  if (height >= 2160) return '4K';
  if (height >= 1440) return '2K';
  if (height >= 1080) return '1080P';
  if (height >= 720) return '720P';
  return '${height}P';
}

final RegExp _resolutionPairPattern = RegExp(
  r'(\d{3,4})\s*[xX×]\s*(\d{3,4})',
);
final RegExp _qualityTokenPattern = RegExp(
  r'(?:4\s*k|2160\s*p?|(?<![a-z])uhd(?![a-z])|2\s*k|1440\s*p?|1080\s*p?|(?<![a-z])fhd(?![a-z])|蓝光|720\s*p?|(?<![a-z])hd(?![a-z])|480\s*p?|360\s*p?)',
  caseSensitive: false,
);

int parseQualityHeightFromText(String? raw) {
  if (raw == null || raw.trim().isEmpty) return 0;
  var best = 0;
  for (final m in _resolutionPairPattern.allMatches(raw)) {
    final w = int.tryParse(m.group(1) ?? '') ?? 0;
    final h = int.tryParse(m.group(2) ?? '') ?? 0;
    best = math.max(best, normalizeVideoHeight(width: w, height: h));
  }
  for (final m in _qualityTokenPattern.allMatches(raw)) {
    final token = (m.group(0) ?? '').toLowerCase().replaceAll(RegExp(r'\s+'), '');
    final h = switch (token) {
      '4k' || '2160' || '2160p' || 'uhd' => 2160,
      '2k' || '1440' || '1440p' => 1440,
      '1080' || '1080p' || 'fhd' || '蓝光' => 1080,
      '720' || '720p' || 'hd' => 720,
      '480' || '480p' => 480,
      '360' || '360p' => 360,
      _ => 0,
    };
    best = math.max(best, h);
  }
  return best;
}

int parseQualityHeightFromHints(Iterable<String?> hints) {
  var best = 0;
  for (final hint in hints) {
    final h = parseQualityHeightFromText(hint);
    if (h > best) {
      best = h;
      if (best >= 2160) break;
    }
  }
  return best;
}

bool isWebOnlySourceHint(String? raw) {
  if (raw == null || raw.trim().isEmpty) return false;
  final lower = raw.trim().toLowerCase();
  return lower.contains('仅网页浏览') ||
      lower.contains('仅网页') ||
      lower.contains('webonly') ||
      lower.contains('web_only');
}

bool hasWebOnlySourceHint(Iterable<String?> hints) {
  for (final hint in hints) {
    if (isWebOnlySourceHint(hint)) return true;
  }
  return false;
}

@immutable
class SourceQualityRecord {
  const SourceQualityRecord({
    required this.providerId,
    required this.maxHeight,
    required this.available,
    required this.updatedAtMs,
    this.latencyMs,
    this.speedMbPerSec,
  });

  final String providerId;
  final int maxHeight;
  final bool available;
  final int updatedAtMs;
  final int? latencyMs;
  final double? speedMbPerSec;

  bool isExpired(DateTime now, {Duration ttl = SourceQualityCache.defaultTtl}) =>
      now.millisecondsSinceEpoch - updatedAtMs > ttl.inMilliseconds;

  int get qualityTier => available ? qualityTierForHeight(maxHeight) : -1;

  String? get badgeLabel => available ? qualitySizeLabel(maxHeight) : '无效';

  Map<String, dynamic> toJson() => <String, dynamic>{
    'h': maxHeight,
    'ok': available,
    'ts': updatedAtMs,
    if (latencyMs != null) 'lat': latencyMs,
    if (speedMbPerSec != null)
      'spd': double.parse(speedMbPerSec!.toStringAsFixed(2)),
  };

  static SourceQualityRecord? fromJson(String providerId, Object? raw) {
    if (raw is! Map) return null;
    final ok = raw['ok'];
    final ts = raw['ts'];
    if (ok is! bool || ts is! int) return null;
    final h = raw['h'] is num ? (raw['h'] as num).toInt() : 0;
    final lat = raw['lat'] is num ? (raw['lat'] as num).toInt() : null;
    final spd = raw['spd'] is num ? (raw['spd'] as num).toDouble() : null;
    return SourceQualityRecord(
      providerId: providerId,
      maxHeight: h < 0 ? 0 : h,
      available: ok,
      updatedAtMs: ts,
      latencyMs: lat,
      speedMbPerSec: spd,
    );
  }
}

class SourceQualityCache {
  SourceQualityCache._();

  static const String prefsKey = 'dsh.source.quality.v1';
  static const Duration defaultTtl = Duration(hours: 24);
  static const int _maxEntries = 256;

  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static String? _loadedRaw;
  static Map<String, SourceQualityRecord> _cache =
      <String, SourceQualityRecord>{};

  static void _ensureSynced() {
    final raw = UiPrefs.get(prefsKey);
    if (raw == _loadedRaw) return;
    _loadedRaw = raw;
    _cache = <String, SourceQualityRecord>{};
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final now = DateTime.now();
      for (final entry in decoded.entries) {
        final key = entry.key.toString().trim();
        if (key.isEmpty) continue;
        final rec = SourceQualityRecord.fromJson(key, entry.value);
        if (rec != null && !rec.isExpired(now)) {
          _cache[key] = rec;
        }
      }
    } catch (_) {
      _cache = <String, SourceQualityRecord>{};
    }
  }

  static void _persist() {
    if (_cache.length > _maxEntries) {
      final sortedKeys = _cache.entries.toList()
        ..sort((a, b) => b.value.updatedAtMs.compareTo(a.value.updatedAtMs));
      _cache = <String, SourceQualityRecord>{
        for (final e in sortedKeys.take(_maxEntries)) e.key: e.value,
      };
    }
    final encoded = jsonEncode(<String, dynamic>{
      for (final e in _cache.entries) e.key: e.value.toJson(),
    });
    _loadedRaw = encoded;
    UiPrefs.set(prefsKey, encoded);
  }

  static SourceQualityRecord? of(String providerId, {DateTime? now}) {
    final id = providerId.trim();
    if (id.isEmpty) return null;
    _ensureSynced();
    final rec = _cache[id];
    if (rec == null) return null;
    if (rec.isExpired(now ?? DateTime.now())) {
      _cache.remove(id);
      return null;
    }
    return rec;
  }

  static void record(
    String providerId, {
    required int maxHeight,
    required bool available,
    int? latencyMs,
    double? speedMbPerSec,
    DateTime? now,
  }) {
    final id = providerId.trim();
    if (id.isEmpty) return;
    _ensureSynced();
    final normalizedHeight = available
        ? normalizeVideoHeight(height: maxHeight)
        : 0;
    _cache[id] = SourceQualityRecord(
      providerId: id,
      maxHeight: normalizedHeight,
      available: available,
      updatedAtMs: (now ?? DateTime.now()).millisecondsSinceEpoch,
      latencyMs: latencyMs,
      speedMbPerSec: speedMbPerSec,
    );
    _persist();
    revision.value++;
  }

  static String availabilityKeyForProvider(String provider, String rawItemId) {
    final p = provider.trim();
    if (p != 'tvbox_agg') return p;
    var rest = rawItemId.trim();
    if (rest.startsWith('tvbox_agg:')) {
      rest = rest.substring('tvbox_agg:'.length);
    }
    final sep = rest.indexOf('::');
    if (sep > 0) {
      final child = rest.substring(0, sep).trim();
      if (child.isNotEmpty) return child;
    }
    return p;
  }

  static bool recordMeasuredHeight(
    String providerId, {
    required int height,
    int width = 0,
    int? latencyMs,
    DateTime? now,
  }) {
    final id = providerId.trim();
    if (id.isEmpty) return false;
    final normalizedHeight = normalizeVideoHeight(width: width, height: height);
    if (normalizedHeight <= 0) return false;
    _ensureSynced();
    final existing = of(id, now: now);
    final mergedHeight = (existing != null && existing.available)
        ? math.max(existing.maxHeight, normalizedHeight)
        : normalizedHeight;
    final mergedLatency = latencyMs ?? existing?.latencyMs;
    if (existing != null &&
        existing.available &&
        existing.maxHeight == mergedHeight &&
        existing.latencyMs == mergedLatency) {
      return false;
    }
    record(
      id,
      maxHeight: mergedHeight,
      available: true,
      latencyMs: mergedLatency,
      speedMbPerSec: existing?.speedMbPerSec,
      now: now,
    );
    return true;
  }

  static bool isMarkedInvalid(String providerId) {
    final rec = of(providerId);
    if (rec != null && !rec.available) return true;
    final avail = SourceAvailabilityStore.of(providerId);
    return avail?.status == SourceAvailabilityStatus.unavailable;
  }

  /// Unified playability tier:
  /// 0 = direct playable, 1 = unprobed share, 2 = loginRequired,
  /// 3 = webOnly/catalogOnly/demoReadonly, 4 = invalid/unavailable.
  static int playabilityRank(
    String availKey, {
    String? provider,
    String? mediaId,
    EntryQualityRecord? entryRecord,
    Iterable<String?> hints = const <String?>[],
    bool webOnly = false,
    bool needsLogin = false,
    bool unprobedShare = false,
  }) {
    final resolvedEntry =
        entryRecord ?? _lookupEntryRecord(availKey, provider, mediaId);
    return _playabilityRank(
      availKey,
      entryRecord: resolvedEntry,
      hints: hints,
      webOnly: webOnly,
      needsLogin: needsLogin,
      unprobedShare: unprobedShare,
    );
  }

  static int _playabilityRank(
    String providerId, {
    EntryQualityRecord? entryRecord,
    Iterable<String?> hints = const <String?>[],
    bool webOnly = false,
    bool needsLogin = false,
    bool unprobedShare = false,
  }) {
    if (entryRecord != null && !entryRecord.available) return 4;
    if (entryRecord == null && isMarkedInvalid(providerId)) return 4;
    final status = SourceAvailabilityStore.of(providerId)?.status;
    if (webOnly ||
        status == SourceAvailabilityStatus.catalogOnly ||
        status == SourceAvailabilityStatus.demoReadonly ||
        hasWebOnlySourceHint(hints)) {
      return 3;
    }
    if (needsLogin || status == SourceAvailabilityStatus.loginRequired) {
      return 2;
    }
    final hasMeasured =
        entryRecord != null && entryRecord.available && entryRecord.maxHeight > 0;
    if (unprobedShare && !hasMeasured) {
      return 1;
    }
    return 0;
  }

  static EntryQualityRecord? _lookupEntryRecord(
    String availKey,
    String? provider,
    String? mediaId,
  ) {
    if (mediaId == null || mediaId.trim().isEmpty) return null;
    if (provider != null && provider.trim().isNotEmpty) {
      final byProvider = EntryQualityCache.recordOf(provider, mediaId);
      if (byProvider != null) return byProvider;
    }
    return EntryQualityCache.recordOf(availKey, mediaId);
  }

  /// Unified cross-source 4K-first comparator:
  /// 1. Playability: direct playable > unprobed share > loginRequired > webOnly > invalid
  /// 2. Measured quality strictly beats unmeasured candidates
  /// 3. Both measured: quality tier desc -> measured height desc
  /// 4. Both unmeasured: hint quality tier desc (from item note/badges, not source name)
  /// 5. Latency asc (SourceAvailabilityStore priority, then cached latency).
  static int compareRankedSource({
    required String a,
    required String b,
    String? providerA,
    String? providerB,
    String? mediaIdA,
    String? mediaIdB,
    Iterable<String?> hintsA = const <String?>[],
    Iterable<String?> hintsB = const <String?>[],
    bool webOnlyA = false,
    bool webOnlyB = false,
    bool needsLoginA = false,
    bool needsLoginB = false,
    bool unprobedShareA = false,
    bool unprobedShareB = false,
  }) {
    final entryA = _lookupEntryRecord(a, providerA, mediaIdA);
    final entryB = _lookupEntryRecord(b, providerB, mediaIdB);

    final playA = _playabilityRank(
      a,
      entryRecord: entryA,
      hints: hintsA,
      webOnly: webOnlyA,
      needsLogin: needsLoginA,
      unprobedShare: unprobedShareA,
    );
    final playB = _playabilityRank(
      b,
      entryRecord: entryB,
      hints: hintsB,
      webOnly: webOnlyB,
      needsLogin: needsLoginB,
      unprobedShare: unprobedShareB,
    );
    if (playA != playB) {
      return playA.compareTo(playB);
    }

    final measuredA =
        entryA != null && entryA.available && entryA.maxHeight > 0;
    final measuredB =
        entryB != null && entryB.available && entryB.maxHeight > 0;
    if (measuredA != measuredB) {
      return measuredA ? -1 : 1;
    }
    if (measuredA && measuredB) {
      final tierCmp = entryB.qualityTier.compareTo(entryA.qualityTier);
      if (tierCmp != 0) return tierCmp;
      final heightCmp = entryB.maxHeight.compareTo(entryA.maxHeight);
      if (heightCmp != 0) return heightCmp;
    } else {
      final hintTierA = qualityTierForHeight(
        parseQualityHeightFromHints(hintsA),
      );
      final hintTierB = qualityTierForHeight(
        parseQualityHeightFromHints(hintsB),
      );
      if (hintTierA != hintTierB) {
        return hintTierB.compareTo(hintTierA);
      }
    }

    final availCmp = SourceAvailabilityStore.comparePriority(a, b);
    if (availCmp != 0) return availCmp;
    final qa = of(a);
    final qb = of(b);
    final latA = entryA?.latencyMs ?? qa?.latencyMs;
    final latB = entryB?.latencyMs ?? qb?.latencyMs;
    if (latA != null && latB != null) {
      final latCmp = latA.compareTo(latB);
      if (latCmp != 0) return latCmp;
    }
    return 0;
  }

  /// Unified cross-source comparator (backwards-compatible entry point).
  static int compareWithAvailability(String a, String b) =>
      compareRankedSource(a: a, b: b);

  @visibleForTesting
  static void debugReset() {
    _cache.clear();
    _loadedRaw = null;
    UiPrefs.remove(prefsKey);
    revision.value++;
  }
}

/// Stable line ordering that puts [preferredCode] first (when present) and
/// then prioritizes lines whose label/code advertises a higher quality tier
/// (e.g. 4K > 2K > 1080P/Blu-ray > 720P > unspecified), keeping original order
/// within the same tier.
List<T> prioritizeLinesByQualityHint<T>(
  Iterable<T> items, {
  required String Function(T) labelOf,
  String? preferredCode,
  String Function(T)? codeOf,
}) {
  final list = items.toList(growable: false);
  if (list.length < 2) return list;
  final want = preferredCode?.trim() ?? '';
  final indexed = list.indexed.toList(growable: false);
  indexed.sort((left, right) {
    final a = left.$2;
    final b = right.$2;
    if (want.isNotEmpty) {
      final codeA = (codeOf != null ? codeOf(a) : labelOf(a)).trim();
      final codeB = (codeOf != null ? codeOf(b) : labelOf(b)).trim();
      final prefA = codeA == want;
      final prefB = codeB == want;
      if (prefA != prefB) return prefA ? -1 : 1;
    }
    final labelA = labelOf(a);
    final labelB = labelOf(b);
    final tierA = qualityTierForHeight(parseQualityHeightFromText(labelA));
    final tierB = qualityTierForHeight(parseQualityHeightFromText(labelB));
    if (tierA != tierB) return tierB.compareTo(tierA);
    return left.$1.compareTo(right.$1);
  });
  return [for (final entry in indexed) entry.$2];
}

@immutable
class EntryQualityRecord {
  const EntryQualityRecord({
    required this.provider,
    required this.mediaId,
    required this.maxHeight,
    required this.available,
    required this.updatedAtMs,
    this.latencyMs,
    this.bestLineCode,
  });

  final String provider;
  final String mediaId;
  final int maxHeight;
  final bool available;
  final int updatedAtMs;
  final int? latencyMs;
  final String? bestLineCode;

  bool isExpired(DateTime now, {Duration ttl = EntryQualityCache.defaultTtl}) =>
      now.millisecondsSinceEpoch - updatedAtMs > ttl.inMilliseconds;

  int get qualityTier => available ? qualityTierForHeight(maxHeight) : -1;

  String? get badgeLabel => available ? qualitySizeLabel(maxHeight) : '无效';
}

class EntryQualityCache {
  EntryQualityCache._();

  static const Duration defaultTtl = Duration(hours: 6);
  static const int _maxEntries = 512;

  static final ValueNotifier<int> revision = ValueNotifier<int>(0);
  static final Map<String, EntryQualityRecord> _cache =
      <String, EntryQualityRecord>{};

  static (String, String)? _normalizeIdentity(String provider, String mediaId) {
    final p = provider.trim();
    var m = mediaId.trim();
    if (p.isEmpty || m.isEmpty) return null;
    final prefix = '$p:';
    if (m.startsWith(prefix) && m.length > prefix.length) {
      m = m.substring(prefix.length).trim();
    }
    if (m.isEmpty) return null;
    return (p, m);
  }

  static String _cacheKey(String provider, String mediaId) =>
      '$provider|$mediaId';

  static void _put(String key, EntryQualityRecord record) {
    _cache.remove(key);
    while (_cache.length >= _maxEntries) {
      _cache.remove(_cache.keys.first);
    }
    _cache[key] = record;
  }

  static EntryQualityRecord? recordOf(
    String provider,
    String mediaId, {
    DateTime? now,
  }) {
    final identity = _normalizeIdentity(provider, mediaId);
    if (identity == null) return null;
    final key = _cacheKey(identity.$1, identity.$2);
    final rec = _cache[key];
    if (rec == null) return null;
    if (rec.isExpired(now ?? DateTime.now())) {
      _cache.remove(key);
      return null;
    }
    return rec;
  }

  static bool recordMeasured(
    String provider,
    String mediaId, {
    required int height,
    int width = 0,
    int? latencyMs,
    String? bestLineCode,
    DateTime? now,
  }) {
    final identity = _normalizeIdentity(provider, mediaId);
    if (identity == null) return false;
    final normalizedHeight = normalizeVideoHeight(width: width, height: height);
    if (normalizedHeight <= 0) return false;
    final currentTime = now ?? DateTime.now();
    final key = _cacheKey(identity.$1, identity.$2);
    final existing = recordOf(identity.$1, identity.$2, now: currentTime);
    final cleanLineCode = bestLineCode?.trim();
    final incomingLine =
        (cleanLineCode != null && cleanLineCode.isNotEmpty) ? cleanLineCode : null;
    final hasExisting = existing != null && existing.available;
    final mergedHeight = hasExisting
        ? math.max(existing.maxHeight, normalizedHeight)
        : normalizedHeight;
    final mergedLatency = latencyMs ?? existing?.latencyMs;
    String? mergedLineCode;
    if (!hasExisting) {
      mergedLineCode = incomingLine;
    } else if (normalizedHeight > existing.maxHeight) {
      mergedLineCode = incomingLine ?? existing.bestLineCode;
    } else if (normalizedHeight == existing.maxHeight) {
      final faster =
          latencyMs != null &&
          latencyMs > 0 &&
          (existing.latencyMs == null || latencyMs < existing.latencyMs!);
      if (incomingLine != null &&
          (faster || existing.bestLineCode == null || existing.bestLineCode!.isEmpty)) {
        mergedLineCode = incomingLine;
      } else {
        mergedLineCode = existing.bestLineCode ?? incomingLine;
      }
    } else {
      mergedLineCode = existing.bestLineCode ?? incomingLine;
    }
    if (hasExisting &&
        existing.maxHeight == mergedHeight &&
        existing.latencyMs == mergedLatency &&
        existing.bestLineCode == mergedLineCode) {
      return false;
    }
    _put(
      key,
      EntryQualityRecord(
        provider: identity.$1,
        mediaId: identity.$2,
        maxHeight: mergedHeight,
        available: true,
        updatedAtMs: currentTime.millisecondsSinceEpoch,
        latencyMs: mergedLatency,
        bestLineCode: mergedLineCode,
      ),
    );
    revision.value++;
    return true;
  }

  static bool recordFailed(
    String provider,
    String mediaId, {
    int? latencyMs,
    DateTime? now,
  }) {
    final identity = _normalizeIdentity(provider, mediaId);
    if (identity == null) return false;
    final currentTime = now ?? DateTime.now();
    final key = _cacheKey(identity.$1, identity.$2);
    final existing = recordOf(identity.$1, identity.$2, now: currentTime);
    if (existing != null && existing.available && existing.maxHeight > 0) {
      return false;
    }
    final mergedLatency = latencyMs ?? existing?.latencyMs;
    if (existing != null &&
        !existing.available &&
        existing.latencyMs == mergedLatency) {
      return false;
    }
    _put(
      key,
      EntryQualityRecord(
        provider: identity.$1,
        mediaId: identity.$2,
        maxHeight: 0,
        available: false,
        updatedAtMs: currentTime.millisecondsSinceEpoch,
        latencyMs: mergedLatency,
      ),
    );
    revision.value++;
    return true;
  }

  @visibleForTesting
  static void debugReset() {
    if (_cache.isEmpty) return;
    _cache.clear();
    revision.value++;
  }
}

import 'package:flutter/foundation.dart'
    show ValueNotifier, immutable, visibleForTesting;

import 'sourin_api.dart';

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

bool isCatalogOnlyProvider(ProviderManifest p) =>
    p.capabilities.catalogOnly || p.id.trim().toLowerCase() == 'csp-douban';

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
  for (final origin in origins) {
    if (!isAggregateTvboxOrigin(origin)) continue;
    final belongs =
        origin.providerIds.contains(pid) ||
        origin.relatedProviderIds.contains(pid);
    if (!belongs) continue;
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
      final memberIds = <String>{
        ...origin.providerIds,
        ...origin.relatedProviderIds,
      };
      for (final rawId in memberIds) {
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

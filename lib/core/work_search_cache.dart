import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'disk_cache.dart';
import 'ffi.dart' show SourinCore;
import 'source_origin_display.dart' show isCatalogOnlyProvider, isDemoProvider;
import 'sourin_api.dart';

const String _kTvboxAggregateId = 'tvbox_agg';

class CachedSearchSnapshot {
  const CachedSearchSnapshot({
    required this.keyword,
    required this.sourceFingerprint,
    this.sourceRevision = 0,
    required this.events,
    required this.cachedAt,
  });

  final String keyword;
  final String sourceFingerprint;
  final int sourceRevision;
  final List<SearchStreamEvent> events;
  final DateTime cachedAt;

  Duration ageFrom(DateTime now) => now.difference(cachedAt);

  Map<String, dynamic> toJson() => <String, dynamic>{
    'keyword': keyword,
    'sourceFingerprint': sourceFingerprint,
    'sourceRevision': sourceRevision,
    'cachedAt': cachedAt.millisecondsSinceEpoch,
    'events': <Map<String, dynamic>>[
      for (final ev in events) ev.toJson(),
    ],
  };

  static CachedSearchSnapshot? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final keyword = raw['keyword'];
    final fingerprint = raw['sourceFingerprint'];
    final revision = (raw['sourceRevision'] as num?)?.toInt() ?? 0;
    final cachedAtMs = raw['cachedAt'];
    final rawEvents = raw['events'];
    if (keyword is! String ||
        fingerprint is! String ||
        cachedAtMs is! num ||
        rawEvents is! List) {
      return null;
    }
    final parsedEvents = <SearchStreamEvent>[];
    for (final item in rawEvents) {
      if (item is! Map) continue;
      parsedEvents.add(
        SearchStreamEvent.fromJson(Map<String, dynamic>.from(item)),
      );
    }
    if (parsedEvents.isEmpty) return null;
    return CachedSearchSnapshot(
      keyword: keyword,
      sourceFingerprint: fingerprint,
      sourceRevision: revision,
      events: List<SearchStreamEvent>.unmodifiable(parsedEvents),
      cachedAt: DateTime.fromMillisecondsSinceEpoch(cachedAtMs.toInt()),
    );
  }
}

class SearchCacheWriteCollector {
  final List<SearchStreamEvent> _hitEvents = <SearchStreamEvent>[];
  int _hitCount = 0;
  int _emptyMissCount = 0;
  int _errorMissCount = 0;

  List<SearchStreamEvent> get hitEvents =>
      List<SearchStreamEvent>.unmodifiable(_hitEvents);
  int get hitCount => _hitCount;
  int get emptyMissCount => _emptyMissCount;
  int get errorMissCount => _errorMissCount;
  int get totalSettled => _hitCount + _emptyMissCount + _errorMissCount;

  void record(SearchStreamEvent ev) {
    switch (ev.kind) {
      case SearchEventKind.hit:
        if (ev.items.isNotEmpty) {
          _hitEvents.add(ev);
          _hitCount++;
        } else {
          _emptyMissCount++;
        }
      case SearchEventKind.miss:
        if (ev.reason != null && ev.reason!.trim().isNotEmpty) {
          _errorMissCount++;
        } else {
          _emptyMissCount++;
        }
      case SearchEventKind.done:
      case SearchEventKind.error:
        break;
    }
  }

  bool shouldCache({required bool cancelled}) => WorkSearchCache.shouldCache(
    cancelled: cancelled,
    hitEvents: _hitEvents,
    hitCount: _hitCount,
    emptyMissCount: _emptyMissCount,
    errorMissCount: _errorMissCount,
  );
}

class WorkSearchCache {
  WorkSearchCache._();

  static const Duration ttl = Duration(minutes: 30);
  static const int maxEntries = 64;
  static const int maxBytes = 2 * 1024 * 1024;
  static const String fileName = 'search-cache-v1.json';
  static const String legacyDefaultFingerprint = 'default';
  static const double maxErrorMissRatio = 0.8;
  static const Duration _writeDebounce = Duration(milliseconds: 300);
  static const int _payloadVersion = 1;

  static final LinkedHashMap<String, CachedSearchSnapshot> _entries =
      LinkedHashMap<String, CachedSearchSnapshot>();
  static bool _diskLoaded = false;
  static int _loadedGeneration = -1;
  static Future<void>? _loadFuture;
  static Timer? _flushTimer;
  static Future<void> _writeChain = Future<void>.value();

  static String? _cachedSourceFingerprint;
  static Future<String?>? _pendingFingerprint;
  static int _fingerprintEpoch = 0;
  static int _sourceRevision = 0;
  static DateTime? _fingerprintObservedAt;
  static const Duration _fingerprintRefreshInterval = Duration(seconds: 15);

  @visibleForTesting
  static DateTime Function()? debugNow;

  @visibleForTesting
  static Future<List<ProviderManifest>> Function()? debugListProviders;

  static int get sourceRevision => _sourceRevision;

  static String? get cachedSourceFingerprint => _cachedSourceFingerprint;

  static DateTime _now([DateTime? override]) =>
      override ?? debugNow?.call() ?? DateTime.now();

  static String normalizeKey(String keyword) => keyword
      .replaceAll(RegExp(r'[\s\p{P}\p{S}]+', unicode: true), '')
      .trim()
      .toLowerCase();

  static String cacheKey(
    String keyword, {
    required String sourceFingerprint,
    int page = 1,
  }) {
    final norm = normalizeKey(keyword);
    final fp = sourceFingerprint.trim().isEmpty
        ? legacyDefaultFingerprint
        : sourceFingerprint.trim();
    return '$norm|p$page|$fp';
  }

  static String computeSourceFingerprint(
    Iterable<ProviderManifest> providers,
  ) {
    final tokens = <String>[];
    for (final p in providers) {
      if (!p.enabled ||
          !p.capabilities.search ||
          p.id == _kTvboxAggregateId ||
          isDemoProvider(p.id) ||
          isCatalogOnlyProvider(p)) {
        continue;
      }
      final id = p.id.trim();
      if (id.isEmpty) continue;
      final version = p.version.trim();
      final tag = p.healthConfigTag?.trim() ?? '';
      tokens.add('$id|$version|$tag');
    }
    tokens.sort();
    return _fnv1a64Hex(tokens.join('\n'));
  }

  static String _fnv1a64Hex(String input) {
    final mask = BigInt.parse('ffffffffffffffff', radix: 16);
    var hash = BigInt.parse('cbf29ce484222325', radix: 16);
    final prime = BigInt.parse('100000001b3', radix: 16);
    final bytes = utf8.encode(input);
    for (final b in bytes) {
      hash = ((hash ^ BigInt.from(b)) * prime) & mask;
    }
    return hash.toRadixString(16).padLeft(16, '0');
  }

  static bool _canFallbackLegacyFingerprint() =>
      !SourinCore.isLoaded &&
      // ignore: invalid_use_of_visible_for_testing_member
      SourinCore.debugCallAsyncTransport == null &&
      debugListProviders == null;

  static String observeProviders(Iterable<ProviderManifest> providers) {
    final fp = computeSourceFingerprint(providers);
    _applyObservedFingerprint(fp);
    return fp;
  }

  static void _applyObservedFingerprint(String fp) {
    final previous = _cachedSourceFingerprint;
    _cachedSourceFingerprint = fp;
    _fingerprintObservedAt = _now();
    if (previous != null && previous != fp) {
      _sourceRevision++;
    }
    _pruneMismatchedEntries(fp);
  }

  static void _pruneMismatchedEntries(String activeFingerprint) {
    _syncGenerationIfChanged();
    final staleKeys = <String>[
      for (final kv in _entries.entries)
        if (kv.value.sourceFingerprint != activeFingerprint) kv.key,
    ];
    if (staleKeys.isEmpty) return;
    for (final key in staleKeys) {
      _entries.remove(key);
    }
    _scheduleFlush();
  }

  static Future<String?> resolveSourceFingerprint({bool forceRefresh = false}) {
    if (debugListProviders == null &&
        !SourinCore.isLoaded &&
        // ignore: invalid_use_of_visible_for_testing_member
        SourinCore.debugCallAsyncTransport == null) {
      final cached = _cachedSourceFingerprint;
      if (cached != null) return Future<String?>.value(cached);
      return Future<String?>.value(legacyDefaultFingerprint);
    }
    if (!forceRefresh) {
      final cached = _cachedSourceFingerprint;
      final observedAt = _fingerprintObservedAt;
      if (cached != null && observedAt != null) {
        final age = _now().difference(observedAt);
        if (!age.isNegative && age < _fingerprintRefreshInterval) {
          return Future<String?>.value(cached);
        }
      }
    }
    final pending = _pendingFingerprint;
    if (pending != null) return pending;
    final epoch = _fingerprintEpoch;
    final future = () async {
      try {
        final loader = debugListProviders ?? SourinApi.listProviders;
        final providers = await loader();
        final fp = computeSourceFingerprint(providers);
        if (epoch == _fingerprintEpoch) {
          _applyObservedFingerprint(fp);
        }
        return fp;
      } catch (_) {
        if (_canFallbackLegacyFingerprint()) {
          return legacyDefaultFingerprint;
        }
        return null;
      } finally {
        if (epoch == _fingerprintEpoch) {
          _pendingFingerprint = null;
        }
      }
    }();
    _pendingFingerprint = future;
    return future;
  }

  static Future<String> currentSourceFingerprint() async {
    final resolved = await resolveSourceFingerprint();
    return resolved ?? legacyDefaultFingerprint;
  }

  static void invalidateSourceFingerprint() {
    _fingerprintEpoch++;
    _cachedSourceFingerprint = null;
    _fingerprintObservedAt = null;
    _pendingFingerprint = null;
  }

  static void invalidateForProvidersChanged() {
    _sourceRevision++;
    invalidateSourceFingerprint();
    clear(removeDisk: true);
  }

  static bool shouldCache({
    required bool cancelled,
    required List<SearchStreamEvent> hitEvents,
    required int hitCount,
    required int emptyMissCount,
    required int errorMissCount,
  }) {
    if (cancelled) return false;
    if (hitEvents.isEmpty) return false;
    final totalSettled = hitCount + emptyMissCount + errorMissCount;
    if (totalSettled > 0 && errorMissCount / totalSettled >= maxErrorMissRatio) {
      return false;
    }
    return true;
  }

  static String formatAgeLabel(DateTime cachedAt, {DateTime? now}) {
    final diff = _now(now).difference(cachedAt);
    if (diff.inSeconds < 60) {
      return '来自刚刚检索';
    }
    final minutes = diff.inMinutes.clamp(1, 999);
    return '来自 $minutes 分钟前检索';
  }

  static void _syncGenerationIfChanged() {
    final gen = DiskCache.dataDirGeneration;
    if (_loadedGeneration != gen) {
      _flushTimer?.cancel();
      _flushTimer = null;
      _entries.clear();
      _diskLoaded = false;
      _loadFuture = null;
      _loadedGeneration = gen;
    }
  }

  static Future<void> _ensureLoaded({DateTime? now}) {
    _syncGenerationIfChanged();
    if (_diskLoaded) return Future<void>.value();
    final inflight = _loadFuture;
    if (inflight != null) return inflight;
    final gen = _loadedGeneration;
    final future = () async {
      if (!DiskCache.ready) {
        if (_loadedGeneration == gen) {
          _diskLoaded = true;
          _loadFuture = null;
        }
        return;
      }
      try {
        final entry = await DiskCache.read(fileName);
        if (_loadedGeneration != gen) return;
        final data = entry?.data;
        if (data is Map && (data['version'] as num?)?.toInt() == _payloadVersion) {
          final rawEntries = data['entries'];
          if (rawEntries is Map) {
            final clock = _now(now);
            var removedExpired = false;
            final loaded = <String, CachedSearchSnapshot>{};
            rawEntries.forEach((key, value) {
              if (key is! String || key.isEmpty) return;
              final snap = CachedSearchSnapshot.fromJson(value);
              if (snap == null) {
                removedExpired = true;
                return;
              }
              if (_isExpired(snap, clock)) {
                removedExpired = true;
                return;
              }
              loaded[key] = snap;
            });
            // Preserve any in-memory entries written while disk was loading.
            for (final kv in _entries.entries) {
              if (!_isExpired(kv.value, clock)) {
                loaded.remove(kv.key);
                loaded[kv.key] = kv.value;
              }
            }
            _entries
              ..clear()
              ..addAll(loaded);
            _evictOverLimit();
            if (removedExpired) {
              _scheduleFlush();
            }
          }
        }
      } catch (_) {
        // Degrade silently on corrupt or unreadable cache files.
      } finally {
        if (_loadedGeneration == gen) {
          _diskLoaded = true;
          _loadFuture = null;
        }
      }
    }();
    _loadFuture = future;
    return future;
  }

  static bool _isExpired(CachedSearchSnapshot snapshot, DateTime now) =>
      now.difference(snapshot.cachedAt) > ttl;

  static void _evictOverLimit() {
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  static CachedSearchSnapshot? getMemory(
    String keyword, {
    String sourceFingerprint = legacyDefaultFingerprint,
    int page = 1,
    DateTime? now,
  }) {
    if (page != 1) return null;
    _syncGenerationIfChanged();
    final norm = normalizeKey(keyword);
    if (norm.isEmpty) return null;
    final key = cacheKey(
      keyword,
      sourceFingerprint: sourceFingerprint,
      page: page,
    );
    final entry = _entries.remove(key);
    if (entry == null) return null;
    final clock = _now(now);
    if (_isExpired(entry, clock)) {
      _scheduleFlush();
      return null;
    }
    if (entry.sourceFingerprint != sourceFingerprint) {
      _scheduleFlush();
      return null;
    }
    _entries[key] = entry;
    return entry;
  }

  static Future<CachedSearchSnapshot?> get(
    String keyword, {
    String? sourceFingerprint,
    int page = 1,
    DateTime? now,
  }) async {
    if (page != 1) return null;
    final norm = normalizeKey(keyword);
    if (norm.isEmpty) return null;
    await _ensureLoaded(now: now);
    final fp = sourceFingerprint ?? await resolveSourceFingerprint();
    if (fp == null || fp.trim().isEmpty) return null;
    final activeFp = _cachedSourceFingerprint;
    if (activeFp != null && fp != activeFp) {
      _pruneMismatchedEntries(activeFp);
      return null;
    }
    return getMemory(
      keyword,
      sourceFingerprint: fp,
      page: page,
      now: now,
    );
  }

  static void put(
    String keyword,
    List<SearchStreamEvent> events, {
    String sourceFingerprint = legacyDefaultFingerprint,
    int page = 1,
    DateTime? now,
    int? expectedSourceRevision,
  }) {
    if (page != 1) return;
    _syncGenerationIfChanged();
    if (expectedSourceRevision != null &&
        expectedSourceRevision != _sourceRevision) {
      return;
    }
    final norm = normalizeKey(keyword);
    if (norm.isEmpty) return;
    final nonEmptyHits = <SearchStreamEvent>[
      for (final ev in events)
        if (ev.kind == SearchEventKind.hit && ev.items.isNotEmpty) ev,
    ];
    if (nonEmptyHits.isEmpty) return;
    final fp = sourceFingerprint.trim().isEmpty
        ? legacyDefaultFingerprint
        : sourceFingerprint.trim();
    final activeFp = _cachedSourceFingerprint;
    if (activeFp != null && fp != activeFp) {
      return;
    }
    final key = cacheKey(keyword, sourceFingerprint: fp, page: page);
    _entries.remove(key);
    _entries[key] = CachedSearchSnapshot(
      keyword: keyword.trim(),
      sourceFingerprint: fp,
      sourceRevision: _sourceRevision,
      events: List<SearchStreamEvent>.unmodifiable(nonEmptyHits),
      cachedAt: _now(now),
    );
    _evictOverLimit();
    _scheduleFlush();
  }

  static bool evictCandidate(
    String keyword, {
    required String sourceFingerprint,
    required String provider,
    required String mediaId,
    int page = 1,
  }) {
    if (page != 1) return false;
    _syncGenerationIfChanged();
    final norm = normalizeKey(keyword);
    if (norm.isEmpty) return false;
    final key = cacheKey(
      keyword,
      sourceFingerprint: sourceFingerprint,
      page: page,
    );
    final existing = _entries[key];
    if (existing == null) return false;

    final targetProvider = provider.trim();
    final targetMediaId = mediaId.trim();
    var changed = false;
    final nextEvents = <SearchStreamEvent>[];
    for (final ev in existing.events) {
      final remainingItems = <MediaItem>[];
      for (final item in ev.items) {
        if (_matchesCandidate(
          item: item,
          eventProvider: ev.provider,
          targetProvider: targetProvider,
          targetMediaId: targetMediaId,
        )) {
          changed = true;
          continue;
        }
        remainingItems.add(item);
      }
      if (remainingItems.isNotEmpty) {
        nextEvents.add(
          SearchStreamEvent(
            kind: ev.kind,
            provider: ev.provider,
            providerName: ev.providerName,
            items: List<MediaItem>.unmodifiable(remainingItems),
            page: ev.page,
            pageCount: ev.pageCount,
            total: ev.total,
            reason: ev.reason,
            errorKind: ev.errorKind,
            error: ev.error,
          ),
        );
      }
    }

    if (!changed) {
      return existing.events.isNotEmpty;
    }
    if (nextEvents.isEmpty) {
      _entries.remove(key);
      _scheduleFlush();
      return false;
    }
    _entries[key] = CachedSearchSnapshot(
      keyword: existing.keyword,
      sourceFingerprint: existing.sourceFingerprint,
      sourceRevision: existing.sourceRevision,
      events: List<SearchStreamEvent>.unmodifiable(nextEvents),
      cachedAt: existing.cachedAt,
    );
    _scheduleFlush();
    return true;
  }

  static bool _matchesCandidate({
    required MediaItem item,
    required String eventProvider,
    required String targetProvider,
    required String targetMediaId,
  }) {
    final (itemProvider, itemMediaId) = _splitMediaKey(item.id, eventProvider);
    return itemProvider == targetProvider && itemMediaId == targetMediaId;
  }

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

  static void invalidateKeyword(
    String keyword, {
    String? sourceFingerprint,
    int page = 1,
  }) {
    _syncGenerationIfChanged();
    final norm = normalizeKey(keyword);
    if (norm.isEmpty) return;
    var removed = false;
    if (sourceFingerprint != null) {
      final key = cacheKey(
        keyword,
        sourceFingerprint: sourceFingerprint,
        page: page,
      );
      removed = _entries.remove(key) != null;
    } else {
      final prefix = '$norm|p$page|';
      final keys = _entries.keys
          .where((k) => k.startsWith(prefix))
          .toList(growable: false);
      for (final k in keys) {
        _entries.remove(k);
        removed = true;
      }
    }
    if (removed) {
      _scheduleFlush();
    }
  }

  static void clearMemory() {
    clear(removeDisk: false);
  }

  static void clear({bool removeDisk = true}) {
    _syncGenerationIfChanged();
    _flushTimer?.cancel();
    _flushTimer = null;
    _entries.clear();
    _diskLoaded = true;
    _loadFuture = null;
    if (removeDisk && DiskCache.ready) {
      final gen = _loadedGeneration;
      _writeChain = _writeChain.then((_) async {
        if (DiskCache.dataDirGeneration != gen) return;
        await DiskCache.remove(fileName);
      });
    }
  }

  static void _scheduleFlush() {
    if (!DiskCache.ready) return;
    final gen = _loadedGeneration;
    _flushTimer?.cancel();
    _flushTimer = Timer(_writeDebounce, () {
      _flushTimer = null;
      unawaited(_flushNow(expectedGeneration: gen));
    });
  }

  static Map<String, dynamic> _buildBoundedPayload(DateTime now) {
    final expiredKeys = <String>[
      for (final kv in _entries.entries)
        if (_isExpired(kv.value, now)) kv.key,
    ];
    for (final k in expiredKeys) {
      _entries.remove(k);
    }
    _evictOverLimit();

    Map<String, dynamic> buildPayload() => <String, dynamic>{
      'version': _payloadVersion,
      'sourceRevision': _sourceRevision,
      'entries': <String, dynamic>{
        for (final kv in _entries.entries) kv.key: kv.value.toJson(),
      },
    };

    var payload = buildPayload();
    while (_entries.isNotEmpty) {
      final encodedBytes = utf8.encode(jsonEncode(payload)).length;
      if (encodedBytes <= maxBytes) break;
      _entries.remove(_entries.keys.first);
      payload = buildPayload();
    }
    return payload;
  }

  static Future<void> _flushNow({int? expectedGeneration}) {
    final gen = expectedGeneration ?? _loadedGeneration;
    _writeChain = _writeChain.then((_) async {
      if (!DiskCache.ready || DiskCache.dataDirGeneration != gen) return;
      final clock = _now();
      final payload = _buildBoundedPayload(clock);
      if (_entries.isEmpty) {
        await DiskCache.remove(fileName);
        return;
      }
      await DiskCache.write(fileName, payload, at: clock);
    });
    return _writeChain;
  }

  @visibleForTesting
  static Future<void> debugFlush() async {
    _syncGenerationIfChanged();
    _flushTimer?.cancel();
    _flushTimer = null;
    await _flushNow(expectedGeneration: _loadedGeneration);
  }

  @visibleForTesting
  static void debugReset({bool clearDisk = false}) {
    _flushTimer?.cancel();
    _flushTimer = null;
    _writeChain = Future<void>.value();
    _entries.clear();
    _diskLoaded = false;
    _loadFuture = null;
    _loadedGeneration = -1;
    debugNow = null;
    debugListProviders = null;
    _sourceRevision = 0;
    invalidateSourceFingerprint();
    if (clearDisk && DiskCache.ready) {
      unawaited(DiskCache.remove(fileName));
    }
  }

  @visibleForTesting
  static void debugClearMemoryOnlyForRestartTest() {
    _flushTimer?.cancel();
    _flushTimer = null;
    _entries.clear();
    _diskLoaded = false;
    _loadFuture = null;
    invalidateSourceFingerprint();
  }

  @visibleForTesting
  static int get debugEntryCount => _entries.length;
}

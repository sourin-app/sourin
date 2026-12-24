import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

class _CoverCacheEntry {
  _CoverCacheEntry({required this.size, required this.lastAccessedMs});

  int size;
  int lastAccessedMs;
}

/// Disk-backed LRU cache for cover image bytes (`<cache_root>/cover_cache/`).
class CoverDiskCache {
  CoverDiskCache._();

  static final CoverDiskCache instance = CoverDiskCache._();

  static const int defaultMaxBytes = 150 * 1024 * 1024;

  @visibleForTesting
  static Directory? debugOverrideDir;

  @visibleForTesting
  static int? debugMaxBytes;

  final LinkedHashMap<String, _CoverCacheEntry> _index =
      LinkedHashMap<String, _CoverCacheEntry>();
  final LinkedHashSet<String> _pendingEvictions = LinkedHashSet<String>();
  final Set<String> _removedDuringInit = <String>{};
  Directory? _dir;
  bool _initialized = false;
  Future<void>? _initFuture;
  Future<void>? _evictionFuture;
  int _sessionGen = 0;
  int _clearGen = 0;
  int _totalBytes = 0;
  int _tempSeq = 0;

  /// Disabled in `flutter test` unless an explicit isolated directory is provided,
  /// preventing unit tests from polluting user cache directories or leaking state
  /// across test runs.
  bool get isEnabled {
    if (debugOverrideDir != null) return true;
    final env = Platform.environment;
    final overrideEnv =
        (env['SOURIN_DATA_DIR'] ?? env['DATA_DIR_OVERRIDE'] ?? '').trim();
    if (overrideEnv.isNotEmpty) return true;
    final inFlutterTest = (env['FLUTTER_TEST'] ?? '').isNotEmpty;
    return !inFlutterTest;
  }

  int get maxBytes => debugMaxBytes ?? defaultMaxBytes;

  @visibleForTesting
  int get currentBytes => _totalBytes;

  @visibleForTesting
  int get entryCount => _index.length;

  @visibleForTesting
  bool get isInitialized => _initialized;

  @visibleForTesting
  int get pendingEvictionCount => _pendingEvictions.length;

  @visibleForTesting
  static void debugResetForTest({Directory? dir, int? maxBytes}) {
    debugOverrideDir = dir;
    debugMaxBytes = maxBytes;
    instance._sessionGen++;
    instance._clearGen++;
    instance._index.clear();
    instance._pendingEvictions.clear();
    instance._removedDuringInit.clear();
    instance._dir = null;
    instance._initialized = false;
    instance._initFuture = null;
    instance._evictionFuture = null;
    instance._totalBytes = 0;
    instance._tempSeq = 0;
  }

  /// 触发后台异步目录扫描与索引预热（幂等，不阻塞当前帧）。
  Future<void> warmUp() {
    if (!isEnabled) return Future<void>.value();
    return _startBackgroundInit();
  }

  /// 等待在途的异步初始化与异步淘汰队列排空（测试验证磁盘最终态用）。
  @visibleForTesting
  Future<void> flushForTest() async {
    while (true) {
      final init = _initFuture;
      final evict = _evictionFuture;
      if (init == null && evict == null) break;
      if (init != null) await init;
      if (evict != null) await evict;
    }
  }

  static bool _isLoopbackHost(String host) {
    final lower = host.trim().toLowerCase();
    return lower == '127.0.0.1' ||
        lower == 'localhost' ||
        lower == '::1' ||
        (InternetAddress.tryParse(lower)?.isLoopback ?? false);
  }

  static String cacheKeyInputForUrl(String url) {
    final trimmed = url.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        _isLoopbackHost(uri.host) &&
        uri.path.startsWith('/s/')) {
      final k = uri.queryParameters['k']?.trim() ?? '';
      if (k.isNotEmpty) {
        return 'proxy-cover:$k';
      }
    }
    return trimmed;
  }

  static String keyForUrl(String url) =>
      sha256.convert(utf8.encode(cacheKeyInputForUrl(url))).toString();

  static Directory _resolveCacheDir() {
    final override = debugOverrideDir;
    if (override != null) {
      return Directory(
        '${override.path}${Platform.pathSeparator}cover_cache',
      );
    }
    final env = Platform.environment;
    final dataDir = (env['SOURIN_DATA_DIR'] ?? env['DATA_DIR_OVERRIDE'] ?? '')
        .trim();
    if (dataDir.isNotEmpty) {
      return Directory('$dataDir${Platform.pathSeparator}cover_cache');
    }
    if (Platform.isWindows) {
      final localAppData = (env['LOCALAPPDATA'] ?? env['APPDATA'] ?? '').trim();
      if (localAppData.isNotEmpty) {
        return Directory(
          '$localAppData${Platform.pathSeparator}sourin'
          '${Platform.pathSeparator}cover_cache',
        );
      }
    } else if (Platform.isMacOS) {
      final home = (env['HOME'] ?? '').trim();
      if (home.isNotEmpty) {
        return Directory(
          '$home${Platform.pathSeparator}Library'
          '${Platform.pathSeparator}Caches'
          '${Platform.pathSeparator}sourin'
          '${Platform.pathSeparator}cover_cache',
        );
      }
    } else {
      final xdg = (env['XDG_CACHE_HOME'] ?? '').trim();
      if (xdg.isNotEmpty) {
        return Directory(
          '$xdg${Platform.pathSeparator}sourin'
          '${Platform.pathSeparator}cover_cache',
        );
      }
      final home = (env['HOME'] ?? '').trim();
      if (home.isNotEmpty) {
        return Directory(
          '$home${Platform.pathSeparator}.cache'
          '${Platform.pathSeparator}sourin'
          '${Platform.pathSeparator}cover_cache',
        );
      }
    }
    return Directory(
      '${Directory.systemTemp.path}${Platform.pathSeparator}sourin_cover_cache',
    );
  }

  Directory _resolveOrBindDir() => _dir ??= _resolveCacheDir();

  File _fileForKey(Directory dir, String key) =>
      File('${dir.path}${Platform.pathSeparator}$key.img');

  Future<void> _startBackgroundInit() {
    if (_initialized) return Future<void>.value();
    final existing = _initFuture;
    if (existing != null) return existing;
    final sessionGen = _sessionGen;
    final clearGen = _clearGen;
    final dir = _resolveOrBindDir();
    final future = _runAsyncInit(dir, sessionGen, clearGen);
    _initFuture = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_initFuture, future)) _initFuture = null;
      }),
    );
    return future;
  }

  Future<void> _runAsyncInit(
    Directory dir,
    int sessionGen,
    int clearGen,
  ) async {
    try {
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
    } catch (_) {
      return;
    }
    if (sessionGen != _sessionGen || clearGen != _clearGen) return;

    final scanned = <(String key, int size, int mtimeMs)>[];
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (sessionGen != _sessionGen || clearGen != _clearGen) return;
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.isEmpty
            ? ''
            : entity.uri.pathSegments.last;
        if (!name.endsWith('.img')) continue;
        final key = name.substring(0, name.length - 4);
        if (key.isEmpty) continue;
        try {
          final stat = await entity.stat();
          if (sessionGen != _sessionGen || clearGen != _clearGen) return;
          if (stat.size <= 0) {
            try {
              await entity.delete();
            } catch (_) {}
            continue;
          }
          scanned.add((key, stat.size, stat.modified.millisecondsSinceEpoch));
        } catch (_) {}
      }
    } catch (_) {}

    if (sessionGen != _sessionGen || clearGen != _clearGen) return;

    scanned.sort((a, b) => a.$3.compareTo(b.$3));
    final liveEntries = _index.entries.toList(growable: false);
    _index.clear();
    _totalBytes = 0;
    for (final item in scanned) {
      if (_removedDuringInit.contains(item.$1)) continue;
      if (_pendingEvictions.contains(item.$1)) continue;
      _index[item.$1] = _CoverCacheEntry(
        size: item.$2,
        lastAccessedMs: item.$3,
      );
      _totalBytes += item.$2;
    }
    for (final live in liveEntries) {
      final previous = _index.remove(live.key);
      if (previous != null) _totalBytes -= previous.size;
      _index[live.key] = live.value;
      _totalBytes += live.value.size;
    }
    _removedDuringInit.clear();
    _initialized = true;
    _scheduleEviction(sessionGen);
  }

  Future<Uint8List?> get(String url) async {
    if (!isEnabled) return null;
    final trimmed = url.trim();
    if (trimmed.isEmpty) return null;
    final sessionGen = _sessionGen;
    final dir = _resolveOrBindDir();
    if (!_initialized) {
      unawaited(_startBackgroundInit());
    }

    final key = keyForUrl(trimmed);
    if (_pendingEvictions.contains(key)) return null;
    if (_initialized && !_index.containsKey(key)) return null;
    if (!_initialized && _removedDuringInit.contains(key)) return null;

    final file = _fileForKey(dir, key);
    try {
      if (!await file.exists()) {
        if (sessionGen == _sessionGen) {
          final removed = _index.remove(key);
          if (removed != null) {
            _totalBytes -= removed.size;
            if (_totalBytes < 0) _totalBytes = 0;
          }
        }
        return null;
      }
      final bytes = await file.readAsBytes();
      if (sessionGen != _sessionGen) return null;
      if (_pendingEvictions.contains(key)) return null;
      if (bytes.isEmpty) {
        await remove(trimmed);
        return null;
      }
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final existing = _index.remove(key);
      if (existing != null) {
        _totalBytes -= existing.size;
      }
      _index[key] = _CoverCacheEntry(size: bytes.length, lastAccessedMs: nowMs);
      _totalBytes += bytes.length;
      unawaited(
        file
            .setLastModified(DateTime.fromMillisecondsSinceEpoch(nowMs))
            .catchError((_) {}),
      );
      return bytes;
    } catch (_) {
      return null;
    }
  }

  Future<void> put(String url, Uint8List bytes) async {
    if (!isEnabled) return;
    final trimmed = url.trim();
    if (trimmed.isEmpty || bytes.isEmpty) return;
    final sessionGen = _sessionGen;
    final clearGen = _clearGen;
    final dir = _resolveOrBindDir();
    if (!_initialized) {
      unawaited(_startBackgroundInit());
    }

    final limit = maxBytes;
    if (limit <= 0 || bytes.length > limit) return;

    final key = keyForUrl(trimmed);
    final target = _fileForKey(dir, key);
    final temp = File(
      '${dir.path}${Platform.pathSeparator}$key.tmp.$pid.${_tempSeq++}',
    );
    try {
      await dir.create(recursive: true);
      await temp.writeAsBytes(bytes, flush: true);
      if (Platform.isWindows && await target.exists()) {
        await target.delete();
      }
      await temp.rename(target.path);
    } catch (_) {
      try {
        if (await temp.exists()) await temp.delete();
      } catch (_) {}
      return;
    }

    if (sessionGen != _sessionGen || clearGen != _clearGen) return;

    _pendingEvictions.remove(key);
    _removedDuringInit.remove(key);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final previous = _index.remove(key);
    if (previous != null) {
      _totalBytes -= previous.size;
      if (_totalBytes < 0) _totalBytes = 0;
    }
    _index[key] = _CoverCacheEntry(size: bytes.length, lastAccessedMs: nowMs);
    _totalBytes += bytes.length;
    _scheduleEviction(sessionGen);
  }

  Future<void> remove(String url) async {
    if (!isEnabled) return;
    final trimmed = url.trim();
    if (trimmed.isEmpty) return;
    final dir = _resolveOrBindDir();
    final key = keyForUrl(trimmed);
    _pendingEvictions.remove(key);
    if (!_initialized) _removedDuringInit.add(key);
    final removed = _index.remove(key);
    if (removed != null) {
      _totalBytes -= removed.size;
      if (_totalBytes < 0) _totalBytes = 0;
    }
    final file = _fileForKey(dir, key);
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  Future<void> clear() async {
    if (!isEnabled) return;
    _clearGen++;
    _index.clear();
    _pendingEvictions.clear();
    _removedDuringInit.clear();
    _totalBytes = 0;
    _initialized = true;
    final dir = _resolveOrBindDir();
    try {
      if (!await dir.exists()) return;
      await for (final entity in dir.list(followLinks: false)) {
        try {
          await entity.delete(recursive: true);
        } catch (_) {}
      }
    } catch (_) {}
  }

  void _scheduleEviction(int sessionGen) {
    final limit = maxBytes;
    final dir = _dir;
    if (dir == null || limit <= 0 || sessionGen != _sessionGen) return;
    var queued = false;
    while (_totalBytes > limit && _index.isNotEmpty) {
      final oldestKey = _index.keys.first;
      final removed = _index.remove(oldestKey);
      if (removed != null) {
        _totalBytes -= removed.size;
        if (_totalBytes < 0) _totalBytes = 0;
      }
      _pendingEvictions.add(oldestKey);
      queued = true;
    }
    if (!queued || _evictionFuture != null) return;
    final future = _drainEvictionQueue(dir, sessionGen);
    _evictionFuture = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_evictionFuture, future)) _evictionFuture = null;
      }),
    );
  }

  Future<void> _drainEvictionQueue(Directory dir, int sessionGen) async {
    while (_pendingEvictions.isNotEmpty && sessionGen == _sessionGen) {
      final key = _pendingEvictions.first;
      _pendingEvictions.remove(key);
      if (_index.containsKey(key)) continue;
      final file = _fileForKey(dir, key);
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  }
}

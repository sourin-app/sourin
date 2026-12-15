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
  Directory? _dir;
  bool _initialized = false;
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
  static void debugResetForTest({Directory? dir, int? maxBytes}) {
    debugOverrideDir = dir;
    debugMaxBytes = maxBytes;
    instance._index.clear();
    instance._dir = null;
    instance._initialized = false;
    instance._totalBytes = 0;
    instance._tempSeq = 0;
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

  File _fileForKey(Directory dir, String key) =>
      File('${dir.path}${Platform.pathSeparator}$key.img');

  void _ensureInitializedSync() {
    if (_initialized) return;
    final dir = _resolveCacheDir();
    _dir = dir;
    try {
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
    } catch (_) {
      return;
    }

    final scanned = <(String key, int size, int mtimeMs)>[];
    try {
      for (final entity in dir.listSync(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.isEmpty
            ? ''
            : entity.uri.pathSegments.last;
        if (!name.endsWith('.img')) continue;
        final key = name.substring(0, name.length - 4);
        if (key.isEmpty) continue;
        try {
          final stat = entity.statSync();
          if (stat.size <= 0) {
            try {
              entity.deleteSync();
            } catch (_) {}
            continue;
          }
          scanned.add((key, stat.size, stat.modified.millisecondsSinceEpoch));
        } catch (_) {}
      }
    } catch (_) {}

    scanned.sort((a, b) => a.$3.compareTo(b.$3));
    _index.clear();
    _totalBytes = 0;
    for (final item in scanned) {
      _index[item.$1] = _CoverCacheEntry(size: item.$2, lastAccessedMs: item.$3);
      _totalBytes += item.$2;
    }
    _initialized = true;
    _evictIfNeededSync();
  }

  Future<Uint8List?> get(String url) async {
    if (!isEnabled) return null;
    final trimmed = url.trim();
    if (trimmed.isEmpty) return null;
    _ensureInitializedSync();
    final dir = _dir;
    if (dir == null) return null;

    final key = keyForUrl(trimmed);
    if (!_index.containsKey(key)) return null;
    final file = _fileForKey(dir, key);
    try {
      if (!await file.exists()) {
        final removed = _index.remove(key);
        if (removed != null) _totalBytes -= removed.size;
        return null;
      }
      final bytes = await file.readAsBytes();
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
    _ensureInitializedSync();
    final dir = _dir;
    if (dir == null) return;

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

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final previous = _index.remove(key);
    if (previous != null) {
      _totalBytes -= previous.size;
    }
    _index[key] = _CoverCacheEntry(size: bytes.length, lastAccessedMs: nowMs);
    _totalBytes += bytes.length;
    _evictIfNeededSync();
  }

  Future<void> remove(String url) async {
    if (!isEnabled) return;
    final trimmed = url.trim();
    if (trimmed.isEmpty) return;
    _ensureInitializedSync();
    final dir = _dir;
    final key = keyForUrl(trimmed);
    final removed = _index.remove(key);
    if (removed != null) {
      _totalBytes -= removed.size;
      if (_totalBytes < 0) _totalBytes = 0;
    }
    if (dir == null) return;
    final file = _fileForKey(dir, key);
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  Future<void> clear() async {
    if (!isEnabled) return;
    _ensureInitializedSync();
    _index.clear();
    _totalBytes = 0;
    final dir = _dir;
    if (dir == null) return;
    try {
      if (!await dir.exists()) return;
      await for (final entity in dir.list(followLinks: false)) {
        try {
          await entity.delete(recursive: true);
        } catch (_) {}
      }
    } catch (_) {}
  }

  void _evictIfNeededSync() {
    final limit = maxBytes;
    final dir = _dir;
    if (dir == null || limit <= 0) return;
    while (_totalBytes > limit && _index.isNotEmpty) {
      final oldestKey = _index.keys.first;
      final removed = _index.remove(oldestKey);
      if (removed != null) {
        _totalBytes -= removed.size;
        if (_totalBytes < 0) _totalBytes = 0;
      }
      final file = _fileForKey(dir, oldestKey);
      try {
        if (file.existsSync()) file.deleteSync();
      } catch (_) {}
    }
  }
}

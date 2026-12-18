import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'danmaku.dart';
import 'disk_cache.dart';

const int kDanmakuCacheVersion = 1;
const Duration kDanmakuFreshTtl = Duration(hours: 6);
const int _kIsolateCodecThresholdBytes = 64 * 1024;
const List<int> _kRenameBackoffMs = <int>[20, 50, 120, 250];

enum DanmakuCacheChannel {
  danApi('danApi'),
  bili('bili'),
  plugin('plugin'),
  mopen('mopen');

  const DanmakuCacheChannel(this.wire);

  final String wire;

  static DanmakuCacheChannel? fromWire(String? raw) {
    switch (raw) {
      case 'danApi':
        return DanmakuCacheChannel.danApi;
      case 'bili':
        return DanmakuCacheChannel.bili;
      case 'plugin':
        return DanmakuCacheChannel.plugin;
      case 'mopen':
        return DanmakuCacheChannel.mopen;
      default:
        return null;
    }
  }
}

class DanmakuCacheEntry {
  DanmakuCacheEntry({
    required this.key,
    required this.channel,
    required this.savedAt,
    required List<DanmakuComment> comments,
    this.sourceDetail = '',
    Map<String, Object?> meta = const <String, Object?>{},
  }) : comments = List<DanmakuComment>.unmodifiable(comments),
       meta = Map<String, Object?>.unmodifiable(meta);

  final String key;
  final DanmakuCacheChannel channel;
  final DateTime savedAt;
  final String sourceDetail;
  final Map<String, Object?> meta;
  final List<DanmakuComment> comments;

  bool isFresh(Duration ttl, {DateTime? now}) {
    final current = now ?? DateTime.now();
    final age = current.difference(savedAt);
    return !age.isNegative && age < ttl;
  }
}

class _DiskIndexItem {
  _DiskIndexItem({
    required this.fileName,
    required this.size,
    required this.mtimeMs,
  });

  final String fileName;
  int size;
  int mtimeMs;
}

class _SerializedCachePayload {
  const _SerializedCachePayload({
    required this.key,
    required this.channel,
    required this.savedAtMs,
    required this.sourceDetail,
    required this.meta,
    required this.comments,
  });

  final String key;
  final String channel;
  final int savedAtMs;
  final String sourceDetail;
  final Map<String, Object?> meta;
  final List<List<Object>> comments;
}

class _DecodedCachePayload {
  const _DecodedCachePayload({
    required this.key,
    required this.channel,
    required this.savedAtMs,
    required this.sourceDetail,
    required this.meta,
    required this.comments,
  });

  final String key;
  final String channel;
  final int savedAtMs;
  final String sourceDetail;
  final Map<String, Object?> meta;
  final List<DanmakuComment> comments;
}

class DanmakuDiskCache {
  DanmakuDiskCache._();

  static final DanmakuDiskCache instance = DanmakuDiskCache._();

  static const String dirName = 'danmaku-cache';
  static const int defaultMemoryLimit = 16;
  static const int defaultMaxBytes = 64 * 1024 * 1024;
  static const int defaultMaxEntries = 500;

  @visibleForTesting
  static Directory? debugOverrideDir;

  @visibleForTesting
  static int? debugMaxBytes;

  @visibleForTesting
  static int? debugMaxEntries;

  @visibleForTesting
  static int? debugMemoryLimit;

  final LinkedHashMap<String, DanmakuCacheEntry> _memory =
      LinkedHashMap<String, DanmakuCacheEntry>();
  final LinkedHashMap<String, _DiskIndexItem> _diskIndex =
      LinkedHashMap<String, _DiskIndexItem>();
  String? _indexedDirPath;
  int _indexedDataDirGeneration = -1;
  int _totalDiskBytes = 0;
  int _tmpSeq = 0;
  Future<void> _pruneChain = Future<void>.value();

  int get maxBytes => debugMaxBytes ?? defaultMaxBytes;
  int get maxEntries => debugMaxEntries ?? defaultMaxEntries;
  int get memoryLimit => debugMemoryLimit ?? defaultMemoryLimit;

  bool get isEnabled => _resolveCacheDir() != null;

  @visibleForTesting
  int get memoryEntryCount => _memory.length;

  @visibleForTesting
  int get diskEntryCount => _diskIndex.length;

  @visibleForTesting
  int get diskBytes => _totalDiskBytes;

  static void clearMemory() {
    instance._memory.clear();
    instance._diskIndex.clear();
    instance._indexedDirPath = null;
    instance._indexedDataDirGeneration = -1;
    instance._totalDiskBytes = 0;
  }

  @visibleForTesting
  static void debugResetForTest({
    Directory? dir,
    int? maxBytes,
    int? maxEntries,
    int? memoryLimit,
  }) {
    debugOverrideDir = dir;
    debugMaxBytes = maxBytes;
    debugMaxEntries = maxEntries;
    debugMemoryLimit = memoryLimit;
    clearMemory();
    instance._tmpSeq = 0;
  }

  static String normalizeKeyPart(String raw) =>
      raw.trim().replaceAll(RegExp(r'\s+'), ' ');

  static String danApiEpisodeKey({
    required String endpointScope,
    required int episodeId,
    bool withRelated = true,
    int chConvert = 0,
  }) =>
      'v1:danapi:ep:${normalizeKeyPart(endpointScope).toLowerCase()}:'
      '$episodeId:$withRelated:$chConvert';

  static String danApiAutoKey({
    required String provider,
    required String contentId,
    required String episodeKey,
    required String fileName,
  }) =>
      'v1:danapi:auto:${normalizeKeyPart(provider)}:'
      '${normalizeKeyPart(contentId)}:'
      '${normalizeKeyPart(episodeKey)}:'
      '${normalizeKeyPart(fileName)}';

  static String biliCidKey(int cid) => 'v1:bili:cid:$cid';

  static String pluginKey({
    required String pluginId,
    required String contentId,
    required String episodeKey,
  }) =>
      'v1:plugin:${normalizeKeyPart(pluginId)}:'
      '${normalizeKeyPart(contentId)}:'
      '${normalizeKeyPart(episodeKey)}';

  static String mopenKey({required String vid, int mat = 1}) =>
      'v1:mopen:${normalizeKeyPart(vid)}:$mat';

  static String hashForKey(String key) =>
      sha256.convert(utf8.encode(key)).toString();

  static Map<String, Object?> matchToMeta(DanmakuMatch match) =>
      <String, Object?>{
        'episodeId': match.episodeId,
        'animeTitle': match.animeTitle,
        'episodeTitle': match.episodeTitle,
        'shift': match.shift,
        if (match.cover.isNotEmpty) 'cover': match.cover,
      };

  static DanmakuMatch? matchFromMeta(Object? raw) {
    if (raw is! Map) return null;
    final idRaw = raw['episodeId'];
    final id = idRaw is int
        ? idRaw
        : idRaw is num
        ? idRaw.toInt()
        : int.tryParse('${idRaw ?? ''}');
    if (id == null || id <= 0) return null;
    final shiftRaw = raw['shift'];
    final shift = shiftRaw is num
        ? shiftRaw.toDouble()
        : double.tryParse('${shiftRaw ?? ''}') ?? 0.0;
    return DanmakuMatch(
      episodeId: id,
      animeTitle: raw['animeTitle']?.toString() ?? '',
      episodeTitle: raw['episodeTitle']?.toString() ?? '',
      shift: shift,
      cover: raw['cover']?.toString() ?? '',
    );
  }

  Directory? _resolveCacheDir() {
    final override = debugOverrideDir;
    if (override != null) {
      return Directory('${override.path}${Platform.pathSeparator}$dirName');
    }
    final dataDir = DiskCache.dataDir?.trim() ?? '';
    if (dataDir.isEmpty) return null;
    return Directory('$dataDir${Platform.pathSeparator}$dirName');
  }

  File _fileForHash(Directory dir, String hash) =>
      File('${dir.path}${Platform.pathSeparator}$hash.json.gz');

  void _ensureRootFresh(Directory dir) {
    final gen = DiskCache.dataDirGeneration;
    if (_indexedDirPath == dir.path && _indexedDataDirGeneration == gen) {
      return;
    }
    _memory.clear();
    _diskIndex.clear();
    _totalDiskBytes = 0;
    _indexedDirPath = dir.path;
    _indexedDataDirGeneration = gen;
    if (!dir.existsSync()) return;
    final scanned = <(String hash, _DiskIndexItem item)>[];
    try {
      for (final entity in dir.listSync(followLinks: false)) {
        if (entity is! File) continue;
        final name = _baseName(entity.path);
        if (!name.endsWith('.json.gz')) continue;
        final hash = name.substring(0, name.length - '.json.gz'.length);
        if (hash.isEmpty) continue;
        try {
          final st = entity.statSync();
          if (st.size <= 0) {
            _deleteQuietSync(entity);
            continue;
          }
          scanned.add((
            hash,
            _DiskIndexItem(
              fileName: name,
              size: st.size,
              mtimeMs: st.modified.millisecondsSinceEpoch,
            ),
          ));
        } catch (_) {}
      }
    } catch (_) {
      return;
    }
    scanned.sort((a, b) => a.$2.mtimeMs.compareTo(b.$2.mtimeMs));
    for (final entry in scanned) {
      _diskIndex[entry.$1] = entry.$2;
      _totalDiskBytes += entry.$2.size;
    }
  }

  void _putMemory(DanmakuCacheEntry entry) {
    _memory.remove(entry.key);
    _memory[entry.key] = entry;
    final limit = memoryLimit;
    while (_memory.length > limit && _memory.isNotEmpty) {
      _memory.remove(_memory.keys.first);
    }
  }

  DanmakuCacheEntry? _getMemory(
    String key, {
    DanmakuCacheChannel? expectedChannel,
  }) {
    final hit = _memory.remove(key);
    if (hit == null) return null;
    if (expectedChannel != null && hit.channel != expectedChannel) {
      _memory[key] = hit;
      return null;
    }
    _memory[key] = hit;
    return hit;
  }

  Future<DanmakuCacheEntry?> read(
    String key, {
    DanmakuCacheChannel? expectedChannel,
  }) async {
    final dir = _resolveCacheDir();
    if (dir == null) return null;
    _ensureRootFresh(dir);

    final mem = _getMemory(key, expectedChannel: expectedChannel);
    if (mem != null) return mem;

    final hash = hashForKey(key);
    final file = _fileForHash(dir, hash);
    if (!await file.exists()) {
      _removeIndexEntry(hash);
      return null;
    }

    Uint8List rawBytes;
    try {
      rawBytes = await file.readAsBytes();
    } catch (_) {
      return null;
    }
    if (rawBytes.isEmpty) {
      await _deleteBadFile(file, hash);
      return null;
    }

    _DecodedCachePayload? decoded;
    try {
      decoded = rawBytes.length >= _kIsolateCodecThresholdBytes
          ? await Isolate.run(() => _decodeGzipPayload(rawBytes))
          : _decodeGzipPayload(rawBytes);
    } catch (_) {
      decoded = null;
    }
    if (decoded == null ||
        decoded.key != key ||
        decoded.comments.isEmpty) {
      await _deleteBadFile(file, hash);
      return null;
    }
    final channel = DanmakuCacheChannel.fromWire(decoded.channel);
    if (channel == null) {
      await _deleteBadFile(file, hash);
      return null;
    }
    if (expectedChannel != null && channel != expectedChannel) {
      return null;
    }

    final entry = DanmakuCacheEntry(
      key: decoded.key,
      channel: channel,
      savedAt: DateTime.fromMillisecondsSinceEpoch(decoded.savedAtMs),
      sourceDetail: decoded.sourceDetail,
      meta: decoded.meta,
      comments: decoded.comments,
    );
    _putMemory(entry);
    _touchDiskEntry(file, hash, rawBytes.length);
    return entry;
  }

  Future<bool> write({
    required String key,
    required DanmakuCacheChannel channel,
    required List<DanmakuComment> comments,
    String sourceDetail = '',
    Map<String, Object?> meta = const <String, Object?>{},
    DateTime? savedAt,
  }) async {
    // Never overwrite existing cached comments with an empty list.
    if (comments.isEmpty) return false;
    final dir = _resolveCacheDir();
    if (dir == null) return false;
    _ensureRootFresh(dir);

    final at = savedAt ?? DateTime.now();
    final cleanMeta = _copyMeta(meta);
    final entry = DanmakuCacheEntry(
      key: key,
      channel: channel,
      savedAt: at,
      sourceDetail: sourceDetail,
      meta: cleanMeta,
      comments: comments,
    );

    final tuples = <List<Object>>[
      for (final c in entry.comments)
        <Object>[c.cid, c.time, _modeToWire(c.mode), c.color, c.userId, c.text],
    ];
    final payload = _SerializedCachePayload(
      key: key,
      channel: channel.wire,
      savedAtMs: at.millisecondsSinceEpoch,
      sourceDetail: sourceDetail,
      meta: cleanMeta,
      comments: tuples,
    );
    final approxBytes = entry.comments.length * 48;
    Uint8List gzBytes;
    try {
      gzBytes = approxBytes >= _kIsolateCodecThresholdBytes
          ? await Isolate.run(() => _encodeGzipPayload(payload))
          : _encodeGzipPayload(payload);
    } catch (_) {
      return false;
    }

    try {
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
    } catch (_) {
      return false;
    }

    final hash = hashForKey(key);
    final target = _fileForHash(dir, hash);
    final tmp = File('${target.path}.tmp.$pid.${_tmpSeq++}');
    try {
      await tmp.writeAsBytes(gzBytes, flush: true);
      final replaced = await _atomicReplace(tmp, target, gzBytes);
      if (!replaced) return false;
    } catch (_) {
      await _deleteQuiet(tmp);
      return false;
    }

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _recordDiskWrite(hash, _baseName(target.path), gzBytes.length, nowMs);
    _putMemory(entry);
    await _schedulePrune(dir);
    return true;
  }

  Future<void> _schedulePrune(Directory dir) {
    _pruneChain = _pruneChain.then((_) => _pruneIfNeeded(dir)).catchError((_) {});
    return _pruneChain;
  }

  Future<void> _pruneIfNeeded(Directory dir) async {
    if (_indexedDirPath != dir.path) return;
    final byteLimit = maxBytes;
    final entryLimit = maxEntries;
    while ((_totalDiskBytes > byteLimit || _diskIndex.length > entryLimit) &&
        _diskIndex.isNotEmpty) {
      final victimHash = _diskIndex.keys.first;
      final victim = _diskIndex.remove(victimHash);
      if (victim == null) break;
      _totalDiskBytes -= victim.size;
      if (_totalDiskBytes < 0) _totalDiskBytes = 0;
      final file = File('${dir.path}${Platform.pathSeparator}${victim.fileName}');
      await _deleteQuiet(file);
    }
  }

  void _recordDiskWrite(String hash, String fileName, int size, int mtimeMs) {
    final prev = _diskIndex.remove(hash);
    if (prev != null) {
      _totalDiskBytes -= prev.size;
      if (_totalDiskBytes < 0) _totalDiskBytes = 0;
    }
    _diskIndex[hash] = _DiskIndexItem(
      fileName: fileName,
      size: size,
      mtimeMs: mtimeMs,
    );
    _totalDiskBytes += size;
  }

  void _touchDiskEntry(File file, String hash, int size) {
    final now = DateTime.now();
    final nowMs = now.millisecondsSinceEpoch;
    final existing = _diskIndex.remove(hash);
    if (existing != null) {
      _totalDiskBytes -= existing.size;
      if (_totalDiskBytes < 0) _totalDiskBytes = 0;
    }
    _diskIndex[hash] = _DiskIndexItem(
      fileName: _baseName(file.path),
      size: size,
      mtimeMs: nowMs,
    );
    _totalDiskBytes += size;
    unawaited(file.setLastModified(now).catchError((_) {}));
  }

  void _removeIndexEntry(String hash) {
    final prev = _diskIndex.remove(hash);
    if (prev != null) {
      _totalDiskBytes -= prev.size;
      if (_totalDiskBytes < 0) _totalDiskBytes = 0;
    }
  }

  Future<void> _deleteBadFile(File file, String hash) async {
    _removeIndexEntry(hash);
    await _deleteQuiet(file);
  }

  static Future<bool> _atomicReplace(
    File tmp,
    File target,
    Uint8List fallbackBytes,
  ) async {
    for (var attempt = 0; attempt <= _kRenameBackoffMs.length; attempt++) {
      try {
        await tmp.rename(target.path);
        return true;
      } catch (_) {
        if (attempt < _kRenameBackoffMs.length) {
          await Future<void>.delayed(
            Duration(milliseconds: _kRenameBackoffMs[attempt]),
          );
        }
      }
    }
    try {
      await target.writeAsBytes(
        fallbackBytes,
        mode: FileMode.write,
        flush: true,
      );
      await _deleteQuiet(tmp);
      return true;
    } catch (_) {
      await _deleteQuiet(tmp);
      return false;
    }
  }

  static Future<void> _deleteQuiet(File f) async {
    try {
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  static void _deleteQuietSync(File f) {
    try {
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  static String _baseName(String path) {
    final sep = Platform.pathSeparator;
    final idx = path.lastIndexOf(sep);
    if (idx < 0) return path;
    return path.substring(idx + sep.length);
  }

  static Map<String, Object?> _copyMeta(Map<String, Object?> raw) {
    final out = <String, Object?>{};
    raw.forEach((k, v) {
      if (v is Map) {
        out[k] = <String, Object?>{
          for (final entry in v.entries) entry.key.toString(): entry.value,
        };
      } else if (v is List) {
        out[k] = List<Object?>.of(v);
      } else {
        out[k] = v;
      }
    });
    return out;
  }
}

int _modeToWire(DanmakuMode mode) {
  switch (mode) {
    case DanmakuMode.bottom:
      return 4;
    case DanmakuMode.top:
      return 5;
    case DanmakuMode.scroll:
      return 1;
  }
}

Uint8List _encodeGzipPayload(_SerializedCachePayload payload) {
  final jsonMap = <String, Object?>{
    'v': kDanmakuCacheVersion,
    'key': payload.key,
    'channel': payload.channel,
    'savedAtMs': payload.savedAtMs,
    'sourceDetail': payload.sourceDetail,
    'meta': payload.meta,
    'comments': payload.comments,
  };
  final rawBytes = utf8.encode(jsonEncode(jsonMap));
  return Uint8List.fromList(gzip.encode(rawBytes));
}

_DecodedCachePayload? _decodeGzipPayload(Uint8List gzBytes) {
  final rawBytes = gzip.decode(gzBytes);
  final decoded = jsonDecode(utf8.decode(rawBytes));
  if (decoded is! Map<String, dynamic>) return null;
  final version = (decoded['v'] as num?)?.toInt();
  if (version != kDanmakuCacheVersion) return null;
  final key = decoded['key'];
  final channel = decoded['channel'];
  final savedAtMs = (decoded['savedAtMs'] as num?)?.toInt();
  final rawComments = decoded['comments'];
  if (key is! String ||
      key.isEmpty ||
      channel is! String ||
      channel.isEmpty ||
      savedAtMs == null ||
      rawComments is! List) {
    return null;
  }
  final sourceDetail = decoded['sourceDetail']?.toString() ?? '';
  final rawMeta = decoded['meta'];
  final meta = rawMeta is Map
      ? <String, Object?>{
          for (final entry in rawMeta.entries)
            entry.key.toString(): entry.value,
        }
      : const <String, Object?>{};

  final comments = <DanmakuComment>[];
  for (final item in rawComments) {
    if (item is! List || item.length < 6) return null;
    final cidNum = item[0];
    final timeNum = item[1];
    final modeNum = item[2];
    final colorNum = item[3];
    final userIdRaw = item[4];
    final textRaw = item[5];
    if (cidNum is! num ||
        timeNum is! num ||
        modeNum is! num ||
        colorNum is! num ||
        userIdRaw is! String ||
        textRaw is! String) {
      return null;
    }
    comments.add(
      DanmakuComment(
        cid: cidNum.toInt(),
        time: timeNum.toDouble(),
        mode: DanmakuMode.fromWire(modeNum.toInt()),
        color: colorNum.toInt() & 0xFFFFFF,
        userId: userIdRaw,
        text: textRaw,
      ),
    );
  }
  return _DecodedCachePayload(
    key: key,
    channel: channel,
    savedAtMs: savedAtMs,
    sourceDetail: sourceDetail,
    meta: meta,
    comments: comments,
  );
}

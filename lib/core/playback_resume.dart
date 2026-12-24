import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:synchronized/synchronized.dart';

import 'disk_cache.dart';
import 'models.dart';

/// A persisted descriptor joined to local progress, not a native cache hit.
/// Only lookup can construct this bounded root/epoch navigation hint.
class CachedPlaybackIdentity {
  const CachedPlaybackIdentity._({
    required this.sourceId,
    required this.contentId,
    required this.episodeId,
    required this.lineId,
    required this.title,
    required PlaybackResumeMetadataCapture capture,
    this.episodeOrder,
    this.episodeTitle,
  }) : _capture = capture;

  final String sourceId;
  final String contentId;
  final String episodeId;
  final String lineId;
  final int? episodeOrder;
  final String title;
  final String? episodeTitle;
  final PlaybackResumeMetadataCapture _capture;

  bool get isCurrent => PlaybackResumeMetadata._current(_capture) &&
      !PlaybackResumeMetadata._invalidatedRoots.contains(_capture._root);
  bool matches({required String sourceId, required String contentId}) =>
      isCurrent && this.sourceId == sourceId && this.contentId == contentId;
}

/// An opaque dispatch-time ticket. No raw source/content/episode data is held.
class PlaybackResumeMetadataCapture {
  const PlaybackResumeMetadataCapture._(this._root, this._diskGeneration, this._epoch);
  final String _root;
  final int _diskGeneration;
  final int _epoch;
  bool get isCurrent => PlaybackResumeMetadata._current(this);
}

class _ResumeRow {
  const _ResumeRow(this.scopeDigest, this.episodeDigest, this.lineId, this.episodeOrder);
  final String scopeDigest;
  final String episodeDigest;
  final String lineId;
  final int? episodeOrder;
  String get key => jsonEncode([scopeDigest, episodeDigest, lineId]);
  Map<String, Object?> toJson() => {
    'scopeDigest': scopeDigest,
    'episodeDigest': episodeDigest,
    'lineId': lineId,
    if (episodeOrder != null) 'episodeOrder': episodeOrder,
  };
}

/// Advisory metadata only. Native media blocks retain their existing owner.
class PlaybackResumeMetadata {
  PlaybackResumeMetadata._();
  static const fileName = 'playback-resume-metadata.json';
  static const schemaVersion = 1;
  static const maximumRows = 512;
  static const maximumLineLength = 256;
  static final Lock _lock = Lock();
  static Future<void> _pending = Future<void>.value();
  static int _epoch = 0;
  static String? _seenRoot;
  static int _seenDiskGeneration = -1;
  static final Set<String> _disabledRoots = {};
  static final Set<String> _invalidatedRoots = {};

  static bool _validIdentityPart(String value) =>
      value.trim().isNotEmpty && value.length <= 8192 &&
      !value.codeUnits.any((unit) => unit < 32 || unit == 127);

  static bool _validLine(String value) {
    if (value.isEmpty || value != value.trim() || value.length > maximumLineLength ||
        value.codeUnits.any((unit) => unit < 32 || (unit >= 127 && unit <= 159)) ||
        value.contains('/') || value.codeUnits.contains(92) || value.contains('%') ||
        value.contains('?') || value.contains('#')) return false;
    final uri = Uri.tryParse(value);
    return uri != null && !uri.hasScheme && !uri.hasAuthority;
  }

  static bool _validOrder(int? value) => value == null || (value > 0 && value <= 0x7fffffff);
  static String scopeDigestFor(String sourceId, String contentId) =>
      sha256.convert(utf8.encode(jsonEncode([sourceId, contentId]))).toString();
  static String episodeDigestFor(String sourceId, String contentId, String episodeId) =>
      sha256.convert(utf8.encode(jsonEncode([sourceId, contentId, episodeId]))).toString();
  static String lineDigestFor(String lineId) =>
      sha256.convert(utf8.encode(jsonEncode([lineId]))).toString();

  static void _observeRoot() {
    final root = DiskCache.dataDir;
    final diskGeneration = DiskCache.dataDirGeneration;
    if (root != _seenRoot || diskGeneration != _seenDiskGeneration) {
      _seenRoot = root;
      _seenDiskGeneration = diskGeneration;
      _epoch++;
    }
  }

  static PlaybackResumeMetadataCapture? capture() {
    _observeRoot();
    final root = _seenRoot;
    if (root == null || root.isEmpty) return null;
    return PlaybackResumeMetadataCapture._(root, _seenDiskGeneration, _epoch);
  }

  static bool _current(PlaybackResumeMetadataCapture ticket, {bool requireEnabled = true}) {
    _observeRoot();
    return ticket._root == _seenRoot && ticket._diskGeneration == _seenDiskGeneration &&
        ticket._epoch == _epoch && (!requireEnabled || !_disabledRoots.contains(ticket._root));
  }

  static Future<T> _submit<T>(Future<T> Function() operation) {
    final work = _lock.synchronized(operation);
    _pending = work.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return work;
  }

  // Silence this advisory IO zone only. Never suppress other cache owners.
  static Future<T> _quietIO<T>(Future<T> Function() operation) => runZoned<Future<T>>(
    operation,
    zoneSpecification: ZoneSpecification(print: (self, parent, zone, message) {}),
  );

  static File _file(String root) => File(root + Platform.pathSeparator + fileName);
  static Future<bool> _safeTarget(String root) async {
    final type = await FileSystemEntity.type(_file(root).path, followLinks: false);
    return type == FileSystemEntityType.notFound || type == FileSystemEntityType.file;
  }

  static List<_ResumeRow>? _decode(Object? payload) {
    if (payload is! Map || payload.length != 2 || payload['schemaVersion'] != schemaVersion ||
        payload['rows'] is! List) return null;
    final rawRows = payload['rows'] as List;
    if (rawRows.length > maximumRows) return null;
    final result = <_ResumeRow>[];
    final seen = <String>{};
    final digest = RegExp(r'^[0-9a-f]{64}$');
    for (final raw in rawRows) {
      if (raw is! Map || raw.keys.any((key) =>
          !const {'scopeDigest', 'episodeDigest', 'lineId', 'episodeOrder'}.contains(key))) return null;
      final scope = raw['scopeDigest'], episode = raw['episodeDigest'], line = raw['lineId'];
      final order = raw['episodeOrder'];
      if (scope is! String || !digest.hasMatch(scope) || episode is! String ||
          !digest.hasMatch(episode) || line is! String || !_validLine(line) ||
          (order != null && order is! int)) return null;
      final actualOrder = order as int?;
      if (!_validOrder(actualOrder)) return null;
      final row = _ResumeRow(scope, episode, line, actualOrder);
      if (!seen.add(row.key)) return null;
      result.add(row);
    }
    return result;
  }

  static Map<String, Object?> _payload(List<_ResumeRow> rows) => {
    'schemaVersion': schemaVersion,
    'rows': rows.map((row) => row.toJson()).toList(growable: false),
  };

  static Future<List<_ResumeRow>?> _read(
    PlaybackResumeMetadataCapture ticket, {bool readAfterWrite = false}
  ) async {
    if (!_current(ticket) || (!readAfterWrite && _invalidatedRoots.contains(ticket._root))) return null;
    if (!await _safeTarget(ticket._root) || !_current(ticket)) return null;
    final entry = await _quietIO(() => DiskCache.read(fileName));
    if (!_current(ticket) || entry == null) return null;
    return _decode(entry.data);
  }

  static Future<bool> _deleteCaptured(String root) async {
    try {
      // Explicit captured path: stale cleanup never retargets to the new root.
      if (!await _safeTarget(root)) return false;
      final file = _file(root);
      if (await file.exists()) await file.delete();
      return !await file.exists();
    } catch (_) {
      return false;
    }
  }

  /// Call only for an accepted native registration or strictly decoded reopen.
  /// Order is actual source order, never inferred from display text or time.
  static Future<bool> recordIdentity({
    required String sourceId,
    required String contentId,
    required String episodeId,
    required String lineId,
    int? episodeOrder,
    PlaybackResumeMetadataCapture? dispatchCapture,
  }) {
    final ticket = dispatchCapture ?? capture();
    if (ticket == null || !_current(ticket) ||
        ![sourceId, contentId, episodeId].every(_validIdentityPart) ||
        !_validLine(lineId) || !_validOrder(episodeOrder)) return Future<bool>.value(false);
    final row = _ResumeRow(scopeDigestFor(sourceId, contentId),
        episodeDigestFor(sourceId, contentId, episodeId), lineId, episodeOrder);
    return _submit(() async {
      try {
        if (!_current(ticket)) return false;
        final rows = await _read(ticket) ?? <_ResumeRow>[];
        if (!_current(ticket)) return false;
        final index = rows.indexWhere((candidate) => candidate.key == row.key);
        if (index >= 0) {
          final previousOrder = rows[index].episodeOrder;
          rows[index] = _ResumeRow(row.scopeDigest, row.episodeDigest, row.lineId,
              row.episodeOrder ?? previousOrder);
        } else {
          // Refuse overflow rather than evicting evidence of another line/order.
          if (rows.length >= maximumRows) return false;
          rows.add(row);
        }
        if (!await _safeTarget(ticket._root) || !_current(ticket)) return false;
        final expected = _payload(rows);
        await _quietIO(() => DiskCache.write(fileName, expected));
        if (!_current(ticket)) {
          _invalidatedRoots.add(ticket._root);
          if (await _deleteCaptured(ticket._root)) _invalidatedRoots.remove(ticket._root);
          return false;
        }
        final persisted = await _read(ticket, readAfterWrite: true);
        if (!_current(ticket)) {
          _invalidatedRoots.add(ticket._root);
          if (await _deleteCaptured(ticket._root)) _invalidatedRoots.remove(ticket._root);
          return false;
        }
        if (persisted == null || jsonEncode(_payload(persisted)) != jsonEncode(expected)) return false;
        _invalidatedRoots.remove(ticket._root);
        return true; // True requires actual envelope readback, not write(bool).
      } catch (_) {
        return false;
      }
    });
  }

  static Future<CachedPlaybackIdentity?> lookup({
    required String sourceId,
    required String contentId,
    required Iterable<Progress> progress,
    String? selectedEpisodeId,
    String? preferredLineId,
  }) {
    final ticket = capture();
    final trimmedPreferredLine = preferredLineId?.trim();
    final hasPreferredLine = trimmedPreferredLine != null && trimmedPreferredLine.isNotEmpty;
    if (ticket == null || !_current(ticket) ||
        ![sourceId, contentId].every(_validIdentityPart) ||
        (selectedEpisodeId != null && !_validIdentityPart(selectedEpisodeId)) ||
        (hasPreferredLine && !_validIdentityPart(trimmedPreferredLine))) {
      return Future<CachedPlaybackIdentity?>.value(null);
    }
    final local = progress.toList(growable: false);
    return _submit(() async {
      try {
        final rows = await _read(ticket);
        if (rows == null || !_current(ticket)) return null;
        final scope = scopeDigestFor(sourceId, contentId);
        var scoped = rows.where((row) => row.scopeDigest == scope).toList(growable: false);
        if (scoped.isEmpty) return null;
        // When a caller provides an explicit remembered line preference for a
        // work-level entry, narrow to that line instead of falling back to an
        // upstream detail round trip. Without a remembered line, multi-line
        // work-level lookups remain deliberately ambiguous.
        if (selectedEpisodeId == null && hasPreferredLine) {
          scoped = scoped.where((row) => row.lineId == trimmedPreferredLine).toList(growable: false);
          if (scoped.isEmpty) return null;
        }
        // A work-level lookup without an explicit preferred line remains
        // deliberately ambiguous across lines. A clicked history card supplies
        // an exact episode ID; only its unique persisted line may be used,
        // never another row's order or timestamp.
        if (selectedEpisodeId == null &&
            scoped.map((row) => row.lineId).toSet().length != 1) return null;
        final byEpisode = <String, Progress>{};
        for (final item in local) {
          final episodeId = item.episodeId;
          if (item.provider != sourceId || item.nativeId != contentId ||
              episodeId == null || !_validIdentityPart(episodeId)) continue;
          final key = episodeDigestFor(sourceId, contentId, episodeId);
          if (byEpisode.containsKey(key)) return null; // No first-match progress guess.
          byEpisode[key] = item;
        }
        final selectedDigest = selectedEpisodeId == null ? null :
            episodeDigestFor(sourceId, contentId, selectedEpisodeId);
        var candidates = scoped.where((row) =>
            byEpisode.containsKey(row.episodeDigest) &&
            (selectedDigest == null || row.episodeDigest == selectedDigest)).toList();
        if (selectedDigest != null && candidates.length > 1 && hasPreferredLine) {
          candidates = candidates
              .where((row) => row.lineId == trimmedPreferredLine)
              .toList(growable: false);
        }
        if (candidates.isEmpty || (selectedDigest != null && candidates.length != 1)) return null;
        _ResumeRow winner;
        if (candidates.length == 1) {
          winner = candidates.single;
        } else {
          if (candidates.any((row) => row.episodeOrder == null)) return null;
          final highest = candidates.map((row) => row.episodeOrder!).reduce((a, b) => a > b ? a : b);
          final top = candidates.where((row) => row.episodeOrder == highest).toList();
          if (top.length != 1) return null;
          winner = top.single;
        }
        if (!_current(ticket)) return null;
        final matched = byEpisode[winner.episodeDigest]!;
        return CachedPlaybackIdentity._(
          sourceId: sourceId, contentId: contentId, episodeId: matched.episodeId!,
          lineId: winner.lineId, episodeOrder: winner.episodeOrder,
          title: matched.title, episodeTitle: matched.episodeTitle, capture: ticket,
        );
      } catch (_) {
        return null;
      }
    });
  }

  /// Invalidate synchronously before native clear/disable dispatch. Cleanup is
  /// serialized behind already-started writers, never behind merely waiting FFI.
  static Future<void> invalidate({bool disabled = false}) {
    final captured = capture();
    _epoch++;
    if (captured == null) return Future<void>.value();
    _invalidatedRoots.add(captured._root);
    if (disabled) _disabledRoots.add(captured._root);
    return _submit(() async {
      if (await _deleteCaptured(captured._root)) _invalidatedRoots.remove(captured._root);
    });
  }

  static void enableAfterNativeSuccess(PlaybackResumeMetadataCapture? captured) {
    if (captured != null && _current(captured, requireEnabled: false)) {
      _disabledRoots.remove(captured._root);
    }
  }

  static Future<void> flushSubmittedWritesForTest() => _pending;
  static void debugResetForTest() {
    _epoch++;
    _seenRoot = null;
    _seenDiskGeneration = -1;
    // Failed-cleanup and disabled-root guards are not cached descriptors. Keep
    // them fail-closed across a cold reader reset until a fresh accepted write
    // is read back or explicit native configure re-enables the root.
    // Keep Lock/pending queue; already submitted work must still settle.
  }
}

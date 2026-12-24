import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'app_log.dart';
import 'ffi.dart';
import 'models.dart';
import 'playback_resume.dart';

/// Only the dedicated playback cache is managed here. Downloaded files,
/// screenshots, history and mpv's session buffer retain their existing owners.
class PlaybackCacheRange {
  const PlaybackCacheRange({
    required this.kind,
    required this.startBytes,
    required this.endBytesExclusive,
    this.startMs,
    this.endMs,
  });
  final String kind;
  final int startBytes;
  final int endBytesExclusive;
  final int? startMs;
  final int? endMs;

  factory PlaybackCacheRange.fromJson(Map<String, dynamic> value) =>
      PlaybackCacheRange(
        kind: value['kind'] as String,
        startBytes: (value['start_bytes'] as num).toInt(),
        endBytesExclusive: (value['end_bytes_exclusive'] as num).toInt(),
        startMs: (value['start_ms'] as num?)?.toInt(),
        endMs: (value['end_ms'] as num?)?.toInt(),
      );
}

class PlaybackCacheEntry {
  const PlaybackCacheEntry({
    required this.contentKey,
    required this.title,
    required this.episodeTitle,
    required this.bytes,
    required this.blocks,
    required this.ranges,
  });
  final String contentKey;
  final String title;
  final String episodeTitle;
  final int bytes;
  final int blocks;
  final List<PlaybackCacheRange> ranges;

  factory PlaybackCacheEntry.fromJson(Map<String, dynamic> value) =>
      PlaybackCacheEntry(
        contentKey: value['content_key'] as String,
        title: value['title'] as String,
        episodeTitle: value['episode_title'] as String,
        bytes: (value['bytes'] as num).toInt(),
        blocks: (value['blocks'] as num).toInt(),
        ranges: (value['ranges'] as List)
            .map(
              (range) => PlaybackCacheRange.fromJson(
                Map<String, dynamic>.from(range as Map),
              ),
            )
            .toList(growable: false),
      );
}

class PlaybackCacheSnapshot {
  const PlaybackCacheSnapshot({
    required this.enabled,
    required this.limitBytes,
    required this.usedBytes,
    required this.metadataBytes,
    required this.reservedBytes,
    required this.pinnedBlocks,
    required this.prefetchPaused,
    required this.entries,
    this.lastError,
  });
  final bool enabled;
  final int limitBytes;

  /// Complete media payloads only. The index is reported separately.
  final int usedBytes;
  final int metadataBytes;
  final int reservedBytes;
  final int pinnedBlocks;
  final bool prefetchPaused;
  final List<PlaybackCacheEntry> entries;
  final String? lastError;
  int get diskBytes => usedBytes + metadataBytes;

  factory PlaybackCacheSnapshot.fromJson(Map<String, dynamic> value) =>
      PlaybackCacheSnapshot(
        enabled: value['enabled'] as bool,
        limitBytes: (value['limit_bytes'] as num).toInt(),
        usedBytes: (value['used_bytes'] as num).toInt(),
        metadataBytes: (value['metadata_bytes'] as num).toInt(),
        reservedBytes: (value['reserved_bytes'] as num).toInt(),
        pinnedBlocks: (value['pinned_blocks'] as num).toInt(),
        prefetchPaused: value['prefetch_paused'] as bool,
        entries: (value['entries'] as List)
            .map(
              (entry) => PlaybackCacheEntry.fromJson(
                Map<String, dynamic>.from(entry as Map),
              ),
            )
            .toList(growable: false),
        lastError: value['last_error'] as String?,
      );
}

class PlaybackCacheClearResult {
  const PlaybackCacheClearResult(
    this.deletedBlocks,
    this.freedBytes,
    this.skippedPinnedBlocks,
  );
  final int deletedBlocks;
  final int freedBytes;
  final int skippedPinnedBlocks;
}

typedef PlaybackCacheTransport = Future<dynamic> Function(
  String command,
  Map<String, dynamic> args,
);

class CacheReopenResult {
  const CacheReopenResult._({required this.url, required this.kind});

  final String url;
  final String kind;
}

class PlaybackTransferProgress {
  const PlaybackTransferProgress(this.bytes, this.idle);
  final int bytes;
  final Duration idle;
}

class PlaybackDiskCache {
  PlaybackDiskCache._();
  static const int defaultLimitBytes = 5 * 1024 * 1024 * 1024;
  static const List<int> limitGiBOptions = [1, 2, 5, 10, 20, 50];

  /// Optional local registration must not consume the media connection budget.
  /// Expiry only stops waiting; an already-dispatched native operation may finish.
  static const Duration registrationBudget = Duration(seconds: 2);

  /// Test-only transport boundary. Production always uses the ordinary FFI path.
  @visibleForTesting
  static PlaybackCacheTransport? debugTransport;

  /// Only persisted local descriptors joined to existing progress are returned.
  /// This stage is not a native hit; the caller must still strictly reopen bytes.
  static Future<CachedPlaybackIdentity?> lookupResumeIdentity({
    required String sourceId,
    required String contentId,
    required Iterable<Progress> progress,
    String? selectedEpisodeId,
    String? preferredLineId,
  }) async {
    final clock = Stopwatch()..start();
    final value = await PlaybackResumeMetadata.lookup(
      sourceId: sourceId, contentId: contentId, progress: progress,
      selectedEpisodeId: selectedEpisodeId,
      preferredLineId: preferredLineId,
    );
    _routeLog('resume_lookup', value == null ? 'none' : 'descriptor_found',
        sourceId: sourceId, contentId: contentId,
        episodeId: value?.episodeId, lineId: value?.lineId,
        elapsedMs: clock.elapsedMilliseconds);
    return value;
  }

  @visibleForTesting
  static Future<void> flushResumeMetadataWritesForTest() =>
      PlaybackResumeMetadata.flushSubmittedWritesForTest();
  @visibleForTesting
  static void debugResetResumeMetadataForTest() =>
      PlaybackResumeMetadata.debugResetForTest();

  static void _routeLog(String stage, String result, {
    required String sourceId,
    required String contentId,
    String? episodeId,
    String? lineId,
    String? kind,
    bool? recorded,
    required int elapsedMs,
  }) {
    try {
      // Bound diagnostic work and emit only digests, never raw provider values.
      final validScope = sourceId.length <= 8192 && contentId.length <= 8192;
      final fields = <String, Object?>{
        'schemaVersion': PlaybackResumeMetadata.schemaVersion,
        'stage': stage,
        'result': result,
        'elapsedMs': elapsedMs,
        if (validScope) 'scopeSha256': PlaybackResumeMetadata.scopeDigestFor(sourceId, contentId),
        if (validScope && episodeId != null && episodeId.length <= 8192)
          'episodeSha256': PlaybackResumeMetadata.episodeDigestFor(sourceId, contentId, episodeId),
        if (lineId != null && lineId.length <= 8192)
          'lineSha256': PlaybackResumeMetadata.lineDigestFor(lineId),
        if (kind != null && const {'vod_hls', 'range_file'}.contains(kind)) 'kind': kind,
        if (recorded != null) 'recorded': recorded,
      };
      AppLog.write('CACHE', jsonEncode(fields));
    } catch (_) {
      // Optional observability must not change original playback decisions.
    }
  }

  static void _recordAccepted(PlaybackResumeMetadataCapture? captured, {
    required String sourceId,
    required String contentId,
    required String episodeId,
    required String lineId,
    required String kind,
    int? episodeOrder,
  }) {
    if (captured == null) return;
    final clock = Stopwatch()..start();
    unawaited(PlaybackResumeMetadata.recordIdentity(
      sourceId: sourceId, contentId: contentId, episodeId: episodeId,
      lineId: lineId, episodeOrder: episodeOrder, dispatchCapture: captured,
    ).then<void>((recorded) {
      _routeLog('resume_record', recorded ? 'recorded' : 'miss',
          sourceId: sourceId, contentId: contentId, episodeId: episodeId,
          lineId: lineId, kind: kind, recorded: recorded,
          elapsedMs: clock.elapsedMilliseconds);
    }, onError: (Object _, StackTrace __) {
      _routeLog('resume_record', 'miss', sourceId: sourceId, contentId: contentId,
          episodeId: episodeId, lineId: lineId, kind: kind, recorded: false,
          elapsedMs: clock.elapsedMilliseconds);
    }));
  }

  static Future<Map<String, dynamic>> _call(
    String action,
    Map<String, dynamic> args,
  ) async {
    final call = debugTransport;
    final dynamic result = call == null
        ? await SourinCore.callAsync('playback_cache_$action', args)
        : await call('playback_cache_$action', args);
    if (result is! Map) {
      throw const FormatException('播放缓存返回格式不正确');
    }
    return Map<String, dynamic>.from(result);
  }

  static Future<PlaybackCacheSnapshot> stats() async =>
      PlaybackCacheSnapshot.fromJson(await _call('stats', const {}));

  static bool _isProgressHandle(String handle) => RegExp(
    r'^http://127[.]0[.]0[.]1:[1-9][0-9]{0,4}/s/[0-9a-f]+/$',
  ).hasMatch(handle) && handle.length <= 256 && Uri.parse(handle).port <= 65535;

  /// Best-effort cancellation of background lookahead prefetch when leaving or
  /// switching away from a local playback proxy handle.
  static Future<void> releaseHandle(String? handle) async {
    if (handle == null || !_isProgressHandle(handle)) return;
    if (debugTransport != null || !SourinCore.isLoaded) return;
    try {
      await SourinCore.callAsync('playback_cache_release', {'handle': handle});
    } catch (_) {
      // Optional cleanup never affects playback state or teardown.
    }
  }

  /// Native code verifies the exact in-process registration. No URL is fetched.
  static Future<PlaybackTransferProgress?> transferProgress(String handle) async {
    if (!_isProgressHandle(handle)) return null;
    try {
      final result = await _call('progress', {'handle': handle});
      final bytes = result['bytes'];
      final idle = result['idle_ms'];
      if (result['available'] != true || result['handle'] != handle ||
          bytes is! int || bytes < 0 || idle is! int || idle < 0 ||
          idle > const Duration(days: 365).inMilliseconds) {
        return null;
      }
      return PlaybackTransferProgress(bytes, Duration(milliseconds: idle));
    } catch (_) {
      return null; // Optional local observation never changes source health.
    }
  }

  static Future<PlaybackCacheSnapshot> configure({
    bool? enabled,
    int? limitBytes,
  }) async {
    if (limitBytes != null &&
        (limitBytes < 0 || limitBytes > 1024 * 1024 * 1024 * 1024)) {
      throw const FormatException('播放缓存上限超出支持范围');
    }
    final explicitDisable = enabled == false || limitBytes == 0;
    final cleanup = explicitDisable
        ? PlaybackResumeMetadata.invalidate(disabled: true)
        : Future<void>.value();
    final captured = PlaybackResumeMetadata.capture();
    try {
      final snapshot = PlaybackCacheSnapshot.fromJson(
        await _call('configure', {
          if (enabled != null) 'enabled': enabled,
          if (limitBytes != null) 'limit_bytes': limitBytes,
        }),
      );
      if (snapshot.enabled) {
        if (!explicitDisable) PlaybackResumeMetadata.enableAfterNativeSuccess(captured);
      } else if (!explicitDisable && captured != null && captured.isCurrent) {
        // Only this dispatch root/generation/epoch may consume a disabled reply.
        // Explicit disable already owns its queued cleanup; never duplicate it.
        await PlaybackResumeMetadata.invalidate(disabled: true);
      }
      return snapshot;
    } finally {
      await cleanup;
    }
  }

  static Future<PlaybackCacheClearResult> clear({String? contentKey}) async {
    // Conservative descriptor invalidation precedes native dispatch, even when
    // the native byte owner clears only one content key or the request fails.
    final cleanup = PlaybackResumeMetadata.invalidate();
    try {
      final value = await _call('clear', {
        if (contentKey != null) 'content_key': contentKey,
      });
      return PlaybackCacheClearResult(
        (value['deleted_blocks'] as num).toInt(),
        (value['freed_bytes'] as num).toInt(),
        (value['skipped_pinned_blocks'] as num).toInt(),
      );
    } finally {
      await cleanup;
    }
  }

  static const Duration reopenBudget = Duration(milliseconds: 500);

  static Future<CacheReopenResult?> reopen({
    required String sourceId,
    required String contentId,
    required String episodeId,
    required String lineId,
    String? variantId,
    int? episodeOrder,
  }) async {
    final clock = Stopwatch()..start();
    CacheReopenResult? miss() {
      _routeLog('native_reopen', 'miss', sourceId: sourceId, contentId: contentId,
          episodeId: episodeId, lineId: lineId, elapsedMs: clock.elapsedMilliseconds);
      return null;
    }
    if ([sourceId, contentId, episodeId, lineId].any(
          (value) => value.trim().isEmpty || value.length > 8192 ||
              value.codeUnits.any((unit) => unit < 32 || unit == 127),
        ) || (variantId != null && variantId.length > 8192)) return miss();
    // Capture before native dispatch, not after a potentially stale response.
    final captured = PlaybackResumeMetadata.capture();
    try {
      final result = await _call('reopen', {
        'identity': {
          'source_id': sourceId, 'content_id': contentId,
          'episode_id': episodeId, 'line_id': lineId,
          if (variantId != null) 'variant_id': variantId,
        },
      }).timeout(reopenBudget);
      if (result['cache_hit'] != true || result['stage'] != 'cache_only' ||
          result['cache_enabled'] == false ||
          !const {'vod_hls', 'range_file'}.contains(result['kind'])) return miss();
      final url = result['url'];
      if (url is! String || !RegExp(
          r'^http://127[.]0[.]0[.]1:[0-9]{1,5}/b/[0-9a-f]{64}/[0-9a-f]{64}$',
        ).hasMatch(url)) return miss();
      final uri = Uri.tryParse(url);
      if (uri == null || uri.port < 1 || uri.port > 65535 ||
          uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) return miss();
      if (captured != null && !captured.isCurrent) return miss();
      final kind = result['kind'] as String;
      _recordAccepted(captured, sourceId: sourceId, contentId: contentId,
          episodeId: episodeId, lineId: lineId, episodeOrder: episodeOrder, kind: kind);
      _routeLog('native_reopen', 'cache_only', sourceId: sourceId, contentId: contentId,
          episodeId: episodeId, lineId: lineId, kind: kind,
          elapsedMs: clock.elapsedMilliseconds);
      return CacheReopenResult._(url: url, kind: kind);
    } catch (_) {
      return miss(); // Local optimization failure, never provider health failure.
    }
  }

  /// Returns a registered proxy URL, never a claim that bytes were a cache hit.
  /// The native transport revalidates the actual media response before storing.
  /// Cancellation/attempt generation remains owned by the player's open flow.
  static Future<String> wrap({
    required String sourceId,
    required String contentId,
    required String episodeId,
    required String lineId,
    required String url,
    required String kind,
    String variantId = '',
    String title = '',
    String episodeTitle = '',
    Map<String, String> headers = const {},
    bool isLive = false,
    bool drmProtected = false,
    String streamOrigin = 'source',
    int? episodeOrder,
    bool recordResumeIdentity = true,
    void Function(int)? onNetworkTimeout,
    void Function(String)? onTransferHandle,
  }) async {
    if (isLive ||
        drmProtected ||
        !const {'vod_hls', 'range_file'}.contains(kind)) {
      return url;
    }
    if ([
      sourceId,
      contentId,
      episodeId,
      lineId,
    ].any((value) => value.trim().isEmpty)) {
      return url;
    }
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !const {'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty) {
      return url;
    }
    // Root/generation/epoch belong to dispatch, not eventual native completion.
    final captured = PlaybackResumeMetadata.capture();
    try {
      final result = await _call('register', {
        'identity': {
          'source_id': sourceId,
          'content_id': contentId,
          'episode_id': episodeId,
          'line_id': lineId,
          'variant_id': variantId,
        },
        'url': url,
        'headers': headers,
        'kind': kind,
        'is_live': isLive,
        'drm': drmProtected,
        'title': title,
        'episode_title': episodeTitle,
        if (streamOrigin == 'parser' || streamOrigin == 'plugin')
          'stream_origin': streamOrigin,
      }).timeout(registrationBudget);
      final registered = result['url'];
      if (result['cache_enabled'] == true &&
          result['stage'] == 'registered' &&
          registered is String) {
        final local = Uri.tryParse(registered);
        if (local != null &&
            local.scheme == 'http' &&
            local.host == InternetAddress.loopbackIPv4.address &&
            local.path.startsWith('/s/')) {
          if (recordResumeIdentity) {
            _recordAccepted(captured, sourceId: sourceId, contentId: contentId,
                episodeId: episodeId, lineId: lineId, episodeOrder: episodeOrder, kind: kind);
          }
          final timeout = result['network_timeout_seconds'];
          if (timeout is int && timeout > 0 && timeout <= 60) {
            onNetworkTimeout?.call(timeout);
          }
          if (kind == 'range_file' && result['progress_handle'] == registered &&
              _isProgressHandle(registered)) {
            onTransferHandle?.call(registered);
          }
          return registered; // Advisory failure never discards accepted proxy.
        }
      }
    } catch (_) {
      // Do not publish private stream URLs, request headers or raw FFI errors.
      AppLog.write('CACHE', '持久播放缓存暂不可用，保留原播放路径');
    }
    return url;
  }
}

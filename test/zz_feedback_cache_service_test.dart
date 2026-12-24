import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/app_log.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';

Map<String, dynamic> snapshot({
  bool enabled = true,
  int limit = PlaybackDiskCache.defaultLimitBytes,
}) => {
  'enabled': enabled,
  'limit_bytes': limit,
  'used_bytes': 1024,
  'metadata_bytes': 4096,
  'reserved_bytes': 0,
  'pinned_blocks': 1,
  'prefetch_paused': false,
  'last_error': null,
  'entries': <dynamic>[],
};
Future<String> wrap({
  String url = 'https://media.invalid/video.mp4?sig=fixture',
  String kind = 'range_file',
  bool live = false,
  bool drm = false,
  String episode = 'episode-1',
  void Function(int)? onNetworkTimeout,
  void Function(String)? onTransferHandle,
}) => PlaybackDiskCache.wrap(
  sourceId: 'fixture-source',
  contentId: 'content-1',
  episodeId: episode,
  lineId: 'line-a',
  variantId: '720|mp4|video',
  url: url,
  kind: kind,
  isLive: live,
  drmProtected: drm,
  title: 'Fixture video',
  episodeTitle: 'Episode 1',
  headers: const {'Referer': 'https://source.invalid/'},
  onNetworkTimeout: onNetworkTimeout,
  onTransferHandle: onTransferHandle,
);
void main() {
  setUp(() {
    PlaybackDiskCache.debugTransport = null;
    AppLog.debugClear();
    AppLog.debugSetEnabled(false);
  });
  tearDown(() {
    PlaybackDiskCache.debugTransport = null;
    AppLog.debugClear();
    AppLog.debugSetEnabled(true);
  });

  test('transfer handle is accepted only for matching file registration', () async {
    const local = 'http://127.0.0.1:34567/s/abcdef/';
    final handles = <String>[];
    for (final handle in [local, 'https://remote.invalid/file', '$local?x=1']) {
      PlaybackDiskCache.debugTransport = (_, _) async => {
        'cache_enabled':true, 'stage':'registered', 'url':local, 'progress_handle':handle,
      };
      await wrap(onTransferHandle: handles.add);
      await wrap(kind: 'vod_hls', onTransferHandle: handles.add);
    }
    expect(handles, [local]);
  });

  test('transfer reads validate ownership counts and failures without leaking', () async {
    const local = 'http://127.0.0.1:34567/s/abcdef/';
    var calls = 0;
    PlaybackDiskCache.debugTransport = (command, args) async {
      calls++;
      expect(command, 'playback_cache_progress');
      expect(args, {'handle':local});
      return {'available':true, 'handle':local, 'bytes':256, 'idle_ms':10};
    };
    expect(await PlaybackDiskCache.transferProgress('https://private.invalid/file'), isNull);
    expect(calls, 0);
    final fresh = await PlaybackDiskCache.transferProgress(local);
    expect(fresh?.bytes, 256);
    expect(fresh?.idle, const Duration(milliseconds:10));
    for (final changes in [
      {'available':false}, {'handle':'other'}, {'bytes':-1}, {'bytes':1.5}, {'idle_ms':null}, {'idle_ms':-1},
    ]) {
      PlaybackDiskCache.debugTransport = (_, _) async => {
        'available':true, 'handle':local, 'bytes':256, 'idle_ms':10, ...changes,
      };
      expect(await PlaybackDiskCache.transferProgress(local), isNull);
    }
    PlaybackDiskCache.debugTransport = (_, _) async => throw StateError('private-error');
    expect(await PlaybackDiskCache.transferProgress(local), isNull);
    expect(AppLog.lines.map((line) => line.text).join('\n'), isNot(contains('private-error')));
  });

  test('cache registration carries stable episode identity and the complete signed URL separately', () async {
    final seen = <Map<String, dynamic>>[];
    PlaybackDiskCache.debugTransport = (command, args) async {
      expect(command, 'playback_cache_register');
      seen.add(args);
      return {
        'cache_enabled': true,
        'stage': 'registered',
        'url': 'http://127.0.0.1:34567/s/fixture/',
        'cache_hit': false,
      };
    };
    expect(
      await wrap(url: 'https://media.invalid/video.mp4?sig=one'),
      'http://127.0.0.1:34567/s/fixture/',
    );
    expect(
      await wrap(url: 'https://media.invalid/video.mp4?sig=two'),
      'http://127.0.0.1:34567/s/fixture/',
    );
    expect(seen[0]['identity'], seen[1]['identity']);
    expect((seen[0]['identity'] as Map)['episode_id'], 'episode-1');
    expect(seen[0]['url'], 'https://media.invalid/video.mp4?sig=one');
    expect(seen[1]['url'], 'https://media.invalid/video.mp4?sig=two');
    expect(seen[0]['headers'], {'Referer': 'https://source.invalid/'});
    expect(seen[0]['drm'], false);
    expect(seen[0]['is_live'], false);
  });

  test(
    'live DRM unknown media missing identity and local files bypass before FFI',
    () async {
      var calls = 0;
      PlaybackDiskCache.debugTransport = (_, _) async {
        calls++;
        throw StateError('must not reach native');
      };
      const original = 'https://media.invalid/video.mp4?sig=fixture';
      expect(await wrap(live: true), original);
      expect(await wrap(drm: true), original);
      expect(await wrap(kind: 'unknown'), original);
      expect(await wrap(episode: ''), original);
      expect(
        await wrap(url: 'file:///synthetic-only/video.mp4'),
        'file:///synthetic-only/video.mp4',
      );
      expect(calls, 0);
    },
  );

  test('registration failure retains original playback and does not leak raw error URL', () async {
    PlaybackDiskCache.debugTransport = (_, _) async =>
        throw StateError('https://private.invalid/movie?token=not-for-log');
    const original = 'https://media.invalid/video.mp4?sig=fixture';
    expect(await wrap(), original);
    final output = AppLog.lines.map((line) => line.text).join('\n');
    expect(output, isNot(contains('private.invalid')));
    expect(output, isNot(contains('not-for-log')));
  });

  test('bypass or a malformed non-loopback native result never replaces the original source', () async {
    const original = 'https://media.invalid/video.mp4?sig=fixture';
    for (final result in [
      {
        'cache_enabled': false,
        'stage': 'bypassed',
        'url': 'http://127.0.0.1:34567/s/wrong/',
      },
      {
        'cache_enabled': true,
        'stage': 'registered',
        'url': 'https://other.invalid/movie',
      },
      {
        'cache_enabled': true,
        'stage': 'not-a-registration',
        'url': 'http://127.0.0.1:34567/s/wrong/',
      },
    ]) {
      PlaybackDiskCache.debugTransport = (_, _) async => result;
      expect(await wrap(), original);
    }
  });

  test('network policy comes only from a valid registration and a bounded integer', () async {
    final accepted = <int>[];
    final valid = <String, dynamic>{
      'cache_enabled': true, 'stage': 'registered',
      'url': 'http://127.0.0.1:34567/s/fixture/',
    };
    for (final value in <dynamic>[50, null, 0, -1, 61, '50', 50.5]) {
      PlaybackDiskCache.debugTransport = (_, _) async => {
        ...valid, 'network_timeout_seconds': value,
      };
      await wrap(onNetworkTimeout: accepted.add);
    }
    for (final change in [
      {'cache_enabled': false}, {'stage': 'bypassed'},
      {'url': 'https://other.invalid/movie'},
    ]) {
      PlaybackDiskCache.debugTransport = (_, _) async => {
        ...valid, 'network_timeout_seconds': 50, ...change,
      };
      await wrap(onNetworkTimeout: accepted.add);
    }
    expect(accepted, [50]);
  });

  test('snapshot keeps actual payload, index, reservations and range units distinct', () async {
    PlaybackDiskCache.debugTransport = (command, args) async {
      expect(command, 'playback_cache_stats');
      expect(args, isEmpty);
      return {
        ...snapshot(),
        'entries': [
          {
            'content_key': 'a' * 64,
            'title': 'Fixture',
            'episode_title': 'Episode 1',
            'bytes': 1024,
            'blocks': 1,
            'ranges': [
              {
                'kind': 'range',
                'start_bytes': 10,
                'end_bytes_exclusive': 1034,
                'start_ms': null,
                'end_ms': null,
              },
            ],
          },
        ],
      };
    };
    final value = await PlaybackDiskCache.stats();
    expect(value.usedBytes, 1024);
    expect(value.metadataBytes, 4096);
    expect(value.diskBytes, 5120);
    expect(value.limitBytes, 5 * 1024 * 1024 * 1024);
    expect(value.pinnedBlocks, 1);
    expect(value.entries.single.ranges.single.startMs, isNull);
    expect(value.entries.single.ranges.single.startBytes, 10);
  });

  test(
    'invalid stats are errors rather than a fabricated zero-usage success',
    () async {
      PlaybackDiskCache.debugTransport = (_, _) async => <String, dynamic>{};
      await expectLater(PlaybackDiskCache.stats(), throwsA(anything));
    },
  );

  test('capacity and clear commands stay exclusively in the playback cache namespace', () async {
    final calls = <String>[];
    final argsSeen = <Map<String, dynamic>>[];
    PlaybackDiskCache.debugTransport = (command, args) async {
      calls.add(command);
      argsSeen.add(args);
      if (command == 'playback_cache_clear')
        return {
          'deleted_blocks': 2,
          'freed_bytes': 1024,
          'skipped_pinned_blocks': 1,
        };
      return snapshot(enabled: false, limit: 1024 * 1024 * 1024);
    };
    final configured = await PlaybackDiskCache.configure(
      enabled: false,
      limitBytes: 1024 * 1024 * 1024,
    );
    expect(configured.enabled, false);
    final deleted = await PlaybackDiskCache.clear(contentKey: 'a' * 64);
    expect(deleted.deletedBlocks, 2);
    expect(deleted.skippedPinnedBlocks, 1);
    expect(calls, ['playback_cache_configure', 'playback_cache_clear']);
    expect(argsSeen[0], {'enabled': false, 'limit_bytes': 1024 * 1024 * 1024});
    expect(argsSeen[1], {'content_key': 'a' * 64});
    await expectLater(
      PlaybackDiskCache.configure(limitBytes: -1),
      throwsFormatException,
    );
    expect(calls.length, 2);
  });

  for (final lateError in [false, true]) {
    testWidgets(
      'optional register budget returns original URL and ignores late ${lateError ? 'error' : 'success'}',
      (tester) async {
        final native = Completer<dynamic>();
        var calls = 0;
        PlaybackDiskCache.debugTransport = (command, args) {
          expect(command, 'playback_cache_register');
          calls++;
          return native.future;
        };
        String? published;
        var completions = 0;
        final policies = <int>[];
        final pending = wrap(onNetworkTimeout: policies.add).then((value) {
          published = value;
          completions++;
          return value;
        });
        await tester.pump();
        await tester.pump(
          PlaybackDiskCache.registrationBudget -
              const Duration(milliseconds: 1),
        );
        expect(
          published,
          isNull,
          reason:
              'pending local registration is not prematurely called a success',
        );
        expect(native.isCompleted, false);
        await tester.pump(const Duration(milliseconds: 1));
        const original = 'https://media.invalid/video.mp4?sig=fixture';
        expect(await pending, original);
        expect(published, original);
        expect(completions, 1);
        expect(calls, 1);
        expect(
          native.isCompleted,
          false,
          reason: 'the Dart budget is not native cancellation',
        );
        if (lateError) {
          native.completeError(
            StateError('fixture-late-native-register-error'),
          );
        } else {
          native.complete({
            'cache_enabled': true,
            'stage': 'registered',
            'url': 'http://127.0.0.1:34567/s/late-fixture/',
            'cache_hit': false,
            'network_timeout_seconds': 50,
          });
        }
        await tester.pump();
        expect(published, original);
        expect(completions, 1);
        expect(policies, isEmpty);
        expect(tester.takeException(), isNull);
        expect(
          AppLog.lines.map((line) => line.text).join('\n'),
          isNot(contains('fixture-late-native-register-error')),
        );
      },
    );
  }

  final localPath = 'b/${'b' * 64}/${'a' * 64}';
  final localUrl = 'http://127.0.0.1:34567/$localPath';

  Future<CacheReopenResult?> reopen({
    String source = 'fixture-source',
    String content = 'content-1',
    String episode = 'episode-1',
    String line = 'line-a',
    String? variant,
  }) => PlaybackDiskCache.reopen(
    sourceId: source,
    contentId: content,
    episodeId: episode,
    lineId: line,
    variantId: variant,
  );

  Map<String, dynamic> hit(String kind, String url) => {
    'cache_enabled': true,
    'cache_hit': true,
    'stage': 'cache_only',
    'kind': kind,
    'url': url,
  };

  test('reopen sends exact identity only and accepts both cache-only media kinds', () async {
    final seen = <Map<String, dynamic>>[];
    for (final kind in ['vod_hls', 'range_file']) {
      PlaybackDiskCache.debugTransport = (command, args) async {
        expect(command, 'playback_cache_reopen');
        seen.add(args);
        return {
          ...hit(kind, localUrl),
          'upstream_url': 'https://private.invalid/video?fixture=unused',
        };
      };
      final result = await reopen(variant: kind == 'range_file' ? '720|mp4|video' : null);
      expect(result, isNotNull);
      expect(result!.url, localUrl);
      expect(result?.kind, kind);
    }
    expect(seen, [
      {'identity': {
        'source_id': 'fixture-source', 'content_id': 'content-1',
        'episode_id': 'episode-1', 'line_id': 'line-a',
      }},
      {'identity': {
        'source_id': 'fixture-source', 'content_id': 'content-1',
        'episode_id': 'episode-1', 'line_id': 'line-a',
        'variant_id': '720|mp4|video',
      }},
    ]);
  });

  test('reopen rejects incomplete identity before dispatch', () async {
    var calls = 0;
    PlaybackDiskCache.debugTransport = (_, _) async { calls++; return {}; };
    expect(await reopen(source: ' '), isNull);
    expect(await reopen(content: ''), isNull);
    expect(await reopen(episode: '\t'), isNull);
    expect(await reopen(line: ''), isNull);
    expect(calls, 0);
  });

  test('reopen requires a strict hit stage and supported media kind', () async {
    final valid = hit('range_file', localUrl);
    for (final value in <dynamic>[
      null, [], 'unexpected', {},
      {...valid, 'cache_hit': false},
      {...valid, 'cache_hit': 'true'},
      {...valid, 'cache_hit': 1},
      {...valid, 'cache_enabled': false},
      {...valid, 'stage': 'registered'},
      {...valid, 'stage': 'miss'},
      {...valid, 'stage': null},
      {...valid, 'kind': 'live'},
      {...valid, 'kind': 'unknown'},
      {...valid, 'kind': null},
      {...valid, 'url': null},
      {...valid, 'url': null, 'upstream_url': localUrl},
      {...valid, 'url': 1},
    ]) {
      PlaybackDiskCache.debugTransport = (_, _) async => value;
      expect(await reopen(), isNull, reason: 'Malformed or non-hit payload must fall through');
    }
  });

  test('reopen never accepts credentials arbitrary routes or non-loopback URLs', () async {
    for (final url in [
      'https://127.0.0.1:34567/$localPath',
      'http://localhost:34567/$localPath',
      'http://127.0.0.2:34567/$localPath',
      'http://[::1]:34567/$localPath',
      'http://media.invalid:34567/$localPath',
      'http://user:fixture@127.0.0.1:34567/$localPath',
      'http://127.0.0.1/$localPath',
      'http://127.0.0.1:0/$localPath',
      'http://127.0.0.1:65536/$localPath',
      'http://127.0.0.1:34567/s/token/',
      'http://127.0.0.1:34567/p/token/http/remote.invalid/movie',
      'http://127.0.0.1:34567/$localPath?secret=x',
      'http://127.0.0.1:34567/$localPath#fragment',
      'http://127.0.0.1:34567/b/token/not-a-resource',
      'http://127.0.0.1:34567/b/token/../secret',
      'http://127.0.0.1:34567/b/token/%2e%2e/secret',
      'http://127.0.0.1:34567/$localPath/extra',
    ]) {
      PlaybackDiskCache.debugTransport = (_, _) async => hit('range_file', url);
      expect(await reopen(), isNull, reason: 'Untrusted URL must not become playable');
    }
  });

  test('reopen old-core and diagnostic errors quietly preserve network fallback', () async {
    for (final error in [
      StateError('unknown command playback_cache_reopen'),
      StateError('https://private.invalid/?token=not-for-log Referer: private-header'),
    ]) {
      PlaybackDiskCache.debugTransport = (_, _) async => throw error;
      expect(await reopen(), isNull);
    }
    final output = AppLog.lines.map((line) => line.text).join('\n');
    expect(output, isNot(contains('private.invalid')));
    expect(output, isNot(contains('not-for-log')));
    expect(output, isNot(contains('private-header')));
  });

  for (final lateError in [false, true]) {
    testWidgets('reopen local budget falls through and ignores late ${lateError ? 'error' : 'hit'}', (tester) async {
      final native = Completer<dynamic>();
      PlaybackDiskCache.debugTransport = (command, args) {
        expect(command, 'playback_cache_reopen');
        return native.future;
      };
      var completions = 0;
      final pending = reopen().then((value) { completions++; return value; });
      await tester.pump();
      await tester.pump(PlaybackDiskCache.reopenBudget - const Duration(milliseconds: 1));
      expect(completions, 0);
      await tester.pump(const Duration(milliseconds: 1));
      expect(await pending, isNull);
      expect(completions, 1);
      expect(native.isCompleted, isFalse);
      if (lateError) {
        native.completeError(StateError('private-late-reopen-error'));
      } else {
        native.complete(hit('range_file', localUrl));
      }
      await tester.pump();
      expect(completions, 1);
      expect(tester.takeException(), isNull);
      expect(AppLog.lines.map((line) => line.text).join('\n'), isNot(contains('private-late-reopen-error')));
    });
  }
}

@Tags(['native-media'])
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart' show Video;
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

// Run explicitly, serially, with the repository's real libmpv fixture:
// RUN_NATIVE_PLAYER_TESTS=1 flutter test <this file> --run-skipped
//   --tags native-media --concurrency=1 --reporter=expanded
// A skipped native-media file is not a RED or a GREEN result.
const _provider = 'cache-reopen-fixture';
const _contentId = 'series-reopen';
const _line = 'line-a';
const _episodes = [
  Episode(id: 'episode-1', title: 'Episode 1', index: 0, flag: _line),
  Episode(id: 'episode-2', title: 'Episode 2', index: 1, flag: _line),
];
const _upstreamUrl = 'https://media.fixture.invalid/resolved.m3u8';
const _resolved = [
  StreamCandidate(
    url: _upstreamUrl,
    kind: 'hls',
    headers: [('Referer', 'https://source.fixture.invalid/')],
  ),
];
const _cacheUrl =
    'http://127.0.0.1:45831/b/'
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/'
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const _nextCacheUrl =
    'http://127.0.0.1:45831/b/'
    'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc/'
    'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd';
const _miss = <String, dynamic>{'cache_hit': false};
const _videoChannel = MethodChannel('com.alexmercerind/media_kit_video');

typedef _CacheCall = ({String command, Map<String, dynamic> arguments});
typedef _ResolveCall = ({String provider, String id, PlayRequest? request});
typedef _OpenCall = ({String uri, Map<String, String> headers, bool play});

final _createdHandles = <String>[];
final _disposedHandles = <String>[];
final _pushedHandles = <String>{};
final _cacheCalls = <_CacheCall>[];
final _resolveCalls = <_ResolveCall>[];
final _openCalls = <_OpenCall>[];
final _openTimeouts = <String>[];
final _events = <String>[];
final _finishMounted = Expando<Future<void> Function()>();
Future<dynamic> Function(Map<String, dynamic>)? _reopen;
Future<dynamic> Function(Map<String, dynamic>)? _register;
Future<dynamic> Function(Map<String, dynamic>)? _progress;
Future<List<StreamCandidate>> Function(_ResolveCall)? _resolve;

List<_CacheCall> get _reopenCalls => _cacheCalls
    .where((call) => call.command == 'playback_cache_reopen')
    .toList();
List<_CacheCall> get _registerCalls => _cacheCalls
    .where((call) => call.command == 'playback_cache_register')
    .toList();

Map<String, dynamic> _identity(String episodeId) => {
  'source_id': _provider,
  'content_id': _contentId,
  'episode_id': episodeId,
  'line_id': _line,
};

Map<String, dynamic> _hit([String url = _cacheUrl]) => {
  'cache_hit': true,
  'stage': 'cache_only',
  'url': url,
  'kind': 'vod_hls',
};

// Match the existing event-ownership native fixture: only the desktop texture
// adapter is simulated. NativePlayer construction and prepareNativeMediaTransport
// still run; zero texture dimensions do not pretend that a frame was decoded.
Future<void> _pushCreatedTextures() async {
  for (final handle in _createdHandles.toList()) {
    if (!_pushedHandles.add(handle)) continue;
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          _videoChannel.name,
          _videoChannel.codec.encodeMethodCall(
            MethodCall('VideoOutput.Resize', <String, dynamic>{
              'handle': int.parse(handle),
              'id': 7,
              'rect': <String, dynamic>{
                'left': 0.0,
                'top': 0.0,
                'width': 0.0,
                'height': 0.0,
              },
            }),
          ),
          null,
        );
  }
}

Future<void> _waitFor(
  WidgetTester tester,
  bool Function() ready,
  String stage,
) async {
  final elapsed = Stopwatch()..start();
  while (!ready() && elapsed.elapsed < const Duration(seconds: 10)) {
    await tester.pump();
    await tester.runAsync(() async {
      await _pushCreatedTextures();
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
  }
  expect(
    ready(),
    isTrue,
    reason: 'Fixture must finish: $stage; events=$_events',
  );
}

class _Operation {
  _Operation(Future<bool> future) {
    future.then(
      (value) {
        result = value;
        done = true;
      },
      onError: (Object caught, StackTrace stack) {
        error = caught;
        done = true;
      },
    );
  }

  bool done = false;
  bool? result;
  Object? error;

  Future<void> finish(WidgetTester tester) async {
    await _waitFor(tester, () => done, 'production player operation');
    expect(error, isNull);
    expect(result, isTrue, reason: 'The mounted production entry must be used.');
  }
}

Future<bool> _dispatch(String entry) => entry == 'load'
    ? debugPlayerLoadForProbe()
    : debugPlayerReloadForProbe();

Future<void> _mount(WidgetTester tester) async {
  await tester.binding.setSurfaceSize(const Size(1280, 800));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    const MaterialApp(
      home: PlayerPage(
        key: ValueKey('cache-reopen-session'),
        provider: _provider,
        id: _contentId,
        title: 'Cache reopen fixture',
        episodes: _episodes,
        episodeIndex: 0,
        episodeId: 'episode-1',
        episodeTitle: 'Episode 1',
        sourceCode: _line,
      ),
    ),
  );
  await tester.pump();
  expect(debugPlayerSessionKeyForProbe(), '$_provider:$_contentId');
  expect(debugPlayerEpisodeIndexForProbe(), 0);
  final native = tester.widget<Video>(find.byType(Video)).controller.player.platform
      as NativePlayer;
  var finished = false;
  Future<void> finish() async {
    if (finished) return;
    finished = true;
    debugPlayerSetOpenForProbe(null);
    final handle = _createdHandles.single;
    await tester.pumpWidget(const SizedBox.shrink());
    await _waitFor(
      tester,
      () => native.disposed && _disposedHandles.contains(handle),
      'native player and video controller disposal',
    );
    var unlocked = false;
    final barrier = NativePlayer.lock.synchronized(() async {
      unlocked = true;
    });
    await _waitFor(tester, () => unlocked, 'native disposal lock release');
    await barrier;
    // The existing native fixture accounts for delayed mpv destruction and
    // retired production observers; this is teardown, not a playback assertion.
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(seconds: 1));
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      });
      await tester.pump(const Duration(seconds: 1));
    }
  }

  _finishMounted[tester] = finish;
  addTearDown(finish);
  await _waitFor(
    tester,
    () => native.videoControllerCompleter.isCompleted,
    'real native player and video controller initialization',
  );
  // Mount with a genuine cache miss + empty resolve result so no media can open
  // before the final native-open observer is armed. The cases below call the
  // existing production _load/_reload entries, not a copied selection algorithm.
  await _waitFor(
    tester,
    () => debugPlayerErrorForProbe() != null,
    'unarmed initial load to finish',
  );
  expect(debugPlayerLoadCallsForProbe(), 1);
  expect(debugPlayerStartPlaybackCallsForProbe(), 0);
  _cacheCalls.clear();
  _resolveCalls.clear();
  _events.clear();
  expect(
    debugPlayerSetOpenForProbe((media, {required bool play}) async {
      _openTimeouts.add(await native.getProperty('network-timeout'));
      _events.add('open');
      _openCalls.add((
        uri: media.uri,
        headers: Map<String, String>.from(media.httpHeaders ?? const {}),
        play: play,
      ));
    }),
    isTrue,
  );
}

void _expectReopenIdentity(_CacheCall call, String episodeId) {
  expect(call.command, 'playback_cache_reopen');
  expect(call.arguments, {'identity': _identity(episodeId)});
}

void _expectCacheOpen(String url) {
  expect(_openCalls, hasLength(1));
  expect(_openCalls.single.uri, url);
  expect(_openCalls.single.headers, isEmpty);
  expect(_openCalls.single.play, isTrue);
  expect(_registerCalls, isEmpty, reason: 'A cache-only URL must not register.');
}

void main() {
  setUpAll(() {
    expect(
      Platform.environment['RUN_NATIVE_PLAYER_TESTS'],
      '1',
      reason: 'Set RUN_NATIVE_PLAYER_TESTS=1 and run the native-media tag explicitly.',
    );
    final native = File('build/windows/x64/libmpv/libmpv-2.dll');
    expect(native.existsSync(), isTrue, reason: 'Real native fixture is required.');
    MediaKit.ensureInitialized(libmpv: native.absolute.path);
  });

  setUp(() {
    _createdHandles.clear();
    _disposedHandles.clear();
    _pushedHandles.clear();
    _cacheCalls.clear();
    _resolveCalls.clear();
    _openCalls.clear();
    _openTimeouts.clear();
    _events.clear();
    _reopen = null;
    _register = null;
    _progress = null;
    debugPlayerAttemptNowForProbe = null;
    _resolve = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_videoChannel, (call) async {
          if (call.method == 'VideoOutputManager.Create') {
            _createdHandles.add(call.arguments['handle'] as String);
          } else if (call.method == 'VideoOutputManager.Dispose') {
            _disposedHandles.add(call.arguments['handle'] as String);
          }
          return null;
        });
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = true;
    PlaybackDiskCache.debugTransport = (command, args) async {
      _cacheCalls.add((command: command, arguments: args));
      if (command == 'playback_cache_reopen') {
        _events.add('reopen');
        final reopen = _reopen;
        return reopen == null ? _miss : await reopen(args);
      }
      if (command == 'playback_cache_register') {
        _events.add('register');
        return await _register?.call(args) ?? {'cache_enabled': false};
      }
      if (command == 'playback_cache_progress') {
        return await _progress?.call(args) ?? {'available':false};
      }
      throw StateError('Unexpected cache command: $command');
    };
    SourinApi.debugResolveStreamFetcher = (provider, id, {PlayRequest? req}) async {
      final call = (provider: provider, id: id, request: req);
      _resolveCalls.add(call);
      _events.add('resolve');
      final resolve = _resolve;
      return resolve == null ? const <StreamCandidate>[] : await resolve(call);
    };
    SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'get_progress') return null;
      if (command == 'pan_cleanup_temp' || command == 'end_yield_for_seek') {
        return <String, dynamic>{};
      }
      throw SourinCoreException('Isolated player fixture has no data', 'other');
    };
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_videoChannel, null);
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = false;
    PlaybackDiskCache.debugTransport = null;
    SourinApi.debugResolveStreamFetcher = null;
    SourinApi.debugSkipMarkerFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
    _reopen = null;
    _register = null;
    _progress = null;
    debugPlayerAttemptNowForProbe = null;
    _resolve = null;
  });

  for (final entry in ['load', 'reload']) {
    testWidgets('$entry cache hit opens once before any upstream resolve', (tester) async {
      await _mount(tester);
      _reopen = (_) async => _hit();
      _resolve = (_) async => _resolved;
      final before = debugPlayerStartPlaybackCallsForProbe()!;
      await _Operation(_dispatch(entry)).finish(tester);
      expect(debugPlayerSessionKeyForProbe(), '$_provider:$_contentId');
      expect(debugPlayerEpisodeIndexForProbe(), 0);
      expect(_reopenCalls, hasLength(1));
      _expectReopenIdentity(_reopenCalls.single, 'episode-1');
      expect(_resolveCalls, isEmpty, reason: 'A full local hit needs no fresh source URL.');
      _expectCacheOpen(_cacheUrl);
      expect(debugPlayerStartPlaybackCallsForProbe(), before + 1);
      expect(_events, ['reopen', 'open']);
      expect(debugPlayerErrorForProbe(), isNull);
      await tester.pump();
      expect(tester.takeException(), isNull);
      await _finishMounted[tester]!();
    });

    testWidgets('$entry cache miss resolves and registers the original candidate once', (tester) async {
      await _mount(tester);
      _reopen = (_) async => _miss;
      _resolve = (_) async => _resolved;
      final before = debugPlayerStartPlaybackCallsForProbe()!;
      await _Operation(_dispatch(entry)).finish(tester);
      expect(_reopenCalls, hasLength(1));
      _expectReopenIdentity(_reopenCalls.single, 'episode-1');
      expect(_resolveCalls, hasLength(1));
      final request = _resolveCalls.single;
      expect(request.provider, _provider);
      expect(request.id, _contentId);
      expect(request.request?.episodeId, 'episode-1');
      expect(request.request?.flag, _line);
      expect(request.request?.sourceCode, _line);
      expect(_registerCalls, hasLength(1));
      expect(_registerCalls.single.arguments['url'], _upstreamUrl);
      final registeredIdentity = Map<String, dynamic>.from(
        _registerCalls.single.arguments['identity'] as Map,
      );
      for (final field in _identity('episode-1').entries) {
        expect(registeredIdentity[field.key], field.value);
      }
      expect(_openCalls, hasLength(1));
      expect(_openCalls.single.uri, _upstreamUrl);
      expect(_openCalls.single.headers, {'Referer': 'https://source.fixture.invalid/'});
      expect(_openCalls.single.play, isTrue);
      expect(debugPlayerStartPlaybackCallsForProbe(), before + 1);
      expect(_events, ['reopen', 'resolve', 'register', 'open']);
      expect(debugPlayerErrorForProbe(), isNull);
      await tester.pump();
      expect(tester.takeException(), isNull);
      await _finishMounted[tester]!();
    });
  }

  testWidgets('premature cached EOF retry resolves fresh media at the stopped position', (tester) async {
    await _mount(tester);
    _reopen = (_) async => _hit();
    _resolve = (_) async => _resolved;
    await _Operation(debugPlayerLoadForProbe()).finish(tester);
    _expectCacheOpen(_cacheUrl);
    final native = tester.widget<Video>(find.byType(Video)).controller.player.platform as NativePlayer;
    debugPlayerPushDurationForProbe(const Duration(seconds: 64));
    debugPlayerPushWidthForProbe(1920);
    debugPlayerPushPositionForProbe(const Duration(seconds: 23));
    native.state = native.state.copyWith(completed: true, playing: false, position: const Duration(seconds: 23));
    native.playingController.add(false);
    native.completedController.add(true);
    await tester.pump();
    expect(find.text('播放中断了（画面还在，可以重试）'), findsOneWidget);
    final resumes = <Duration>[];
    debugPlayerSetResumeReadForProbe((key) async => key == 'seekable' ? 'yes' : 'no');
    debugPlayerSetResumeSeekForProbe((position) async { resumes.add(position); });
    addTearDown(() {
      debugPlayerSetResumeReadForProbe(null);
      debugPlayerSetResumeSeekForProbe(null);
    });
    debugPlayerSetOpenForProbe((media, {required bool play}) async {
      _openCalls.add((uri: media.uri, headers: const {}, play: play));
      debugPlayerPushDurationForProbe(const Duration(seconds: 64));
    });
    final retry = find.widgetWithText(ui.FilledButton, '重试').hitTestable();
    expect(retry, findsOneWidget);
    tester.widget<ui.FilledButton>(retry).onPressed!();
    await _waitFor(tester, () => _openCalls.length == 2 && resumes.isNotEmpty, 'cached interruption retry');
    expect(_reopenCalls, hasLength(1), reason: 'EARLY_CACHE_END: do not reopen the same incomplete cache');
    expect(_resolveCalls, hasLength(1));
    expect(_openCalls.last.uri, _upstreamUrl);
    expect(_resolveCalls.single.request?.episodeId, 'episode-1');
    expect(resumes, [const Duration(seconds: 23)]);
    expect(tester.takeException(), isNull);
    await _finishMounted[tester]!();
  });

  testWidgets('WebDAV waits 50 seconds and the next ordinary stream restores 5', (tester) async {
    await _mount(tester);
    _resolve = (_) async => const [StreamCandidate(url: 'https://media.fixture.invalid/movie.mp4', kind: 'mp4')];
    _register = (_) async => {
      'cache_enabled': true, 'stage': 'registered',
      'url': 'http://127.0.0.1:45831/s/webdav/',
      'network_timeout_seconds': 50,
    };
    await _Operation(debugPlayerLoadForProbe()).finish(tester);
    expect(_openCalls.single.uri, 'http://127.0.0.1:45831/s/webdav/');
    expect(_openTimeouts.map(double.parse), [50]);
    _register = null;
    await _Operation(debugPlayerGotoEpisodeForProbe(_episodes[1])).finish(tester);
    expect(_openTimeouts.map(double.parse), [50, 5]);
    expect(debugPlayerEpisodeIndexForProbe(), 1);
    await _finishMounted[tester]!();
  });

  testWidgets('WebDAV player consumes new bytes then times out when the count stops', (tester) async {
    await _mount(tester);
    var now = Duration.zero;
    debugPlayerAttemptNowForProbe = () => now;
    const handle = 'http://127.0.0.1:45831/s/abcdef/';
    _resolve = (_) async => const [StreamCandidate(url: 'https://media.fixture.invalid/movie.mp4', kind: 'mp4')];
    _register = (_) async => {'cache_enabled':true, 'stage':'registered', 'url':handle, 'progress_handle':handle};
    var bytes = 0;
    _progress = (_) async => {'available':true, 'handle':handle, 'bytes':bytes, 'idle_ms':0};
    await _Operation(debugPlayerLoadForProbe()).finish(tester);
    for (final t in [50, 100, 150]) {
      now = Duration(seconds:t);
      bytes += 256;
      await tester.pump(const Duration(seconds:1));
      await tester.pump();
      expect(debugPlayerErrorForProbe(), isNull);
      expect(debugPlayerCheckAttemptDeadlineForProbe(), isNull);
    }
    now = const Duration(seconds:209);
    await tester.pump(const Duration(seconds:1));
    await tester.pump();
    expect(debugPlayerErrorForProbe(), isNull);
    now = const Duration(seconds:210);
    await tester.pump(const Duration(seconds:1));
    expect(debugPlayerErrorForProbe(), contains('等待首帧长时间没有进展'));
    final count = _cacheCalls.where((c) => c.command == 'playback_cache_progress').length;
    await tester.pump(const Duration(seconds:3));
    expect(_cacheCalls.where((c) => c.command == 'playback_cache_progress').length, count);
    await _finishMounted[tester]!();
  });

  testWidgets('WebDAV progress requests never overlap and late old episode bytes are ignored', (tester) async {
    await _mount(tester);
    var now = Duration.zero;
    debugPlayerAttemptNowForProbe = () => now;
    final old = Completer<dynamic>();
    const handle = 'http://127.0.0.1:45831/s/abcdef/';
    const next = 'http://127.0.0.1:45831/s/123456/';
    _resolve = (_) async => const [StreamCandidate(url: 'https://media.fixture.invalid/movie.mp4', kind: 'mp4')];
    _register = (_) async => {'cache_enabled':true, 'stage':'registered', 'url':handle, 'progress_handle':handle};
    _progress = (_) => old.future;
    addTearDown(() { if (!old.isCompleted) old.complete({'available':false}); });
    await _Operation(debugPlayerLoadForProbe()).finish(tester);
    await tester.pump(const Duration(seconds:1));
    for (var i = 0; i < 3; i++) { await tester.pump(const Duration(seconds:1)); }
    expect(_cacheCalls.where((c) => c.command == 'playback_cache_progress').length, 1);
    now = const Duration(seconds:10);
    _register = (_) async => {'cache_enabled':true, 'stage':'registered', 'url':next, 'progress_handle':next};
    await _Operation(debugPlayerGotoEpisodeForProbe(_episodes[1])).finish(tester);
    now = const Duration(seconds:50);
    _progress = (_) async => {'available':false};
    old.complete({'available':true, 'handle':handle, 'bytes':999999, 'idle_ms':0});
    await tester.pump();
    now = const Duration(seconds:70);
    await tester.pump(const Duration(seconds:1));
    expect(debugPlayerErrorForProbe(), contains('等待首帧长时间没有进展'));
    expect(debugPlayerEpisodeIndexForProbe(), 1);
    await _finishMounted[tester]!();
  });

  testWidgets('pausing WebDAV first-frame wait retires pending observations and stops polling', (tester) async {
    await _mount(tester);
    var now = Duration.zero;
    debugPlayerAttemptNowForProbe = () => now;
    final pending = Completer<dynamic>();
    const handle = 'http://127.0.0.1:45831/s/abcdef/';
    _resolve = (_) async => const [StreamCandidate(url: 'https://media.fixture.invalid/movie.mp4', kind: 'mp4')];
    _register = (_) async => {'cache_enabled':true, 'stage':'registered', 'url':handle, 'progress_handle':handle};
    _progress = (_) => pending.future;
    addTearDown(() { if (!pending.isCompleted) pending.complete({'available':false}); });
    await _Operation(debugPlayerLoadForProbe()).finish(tester);
    now = const Duration(seconds:1);
    await tester.pump(const Duration(seconds:1));
    expect(_cacheCalls.where((c) => c.command == 'playback_cache_progress').length, 1);
    expect(debugPlayerSetPlayingForProbe(true), isTrue);
    debugPlayerTogglePlaySyncForProbe();
    now = const Duration(seconds:100);
    await tester.pump(const Duration(seconds:3));
    expect(debugPlayerCheckAttemptDeadlineForProbe(), isNull);
    expect(_cacheCalls.where((c) => c.command == 'playback_cache_progress').length, 1);
    await _finishMounted[tester]!();
    pending.complete({'available':true, 'handle':handle, 'bytes':9999, 'idle_ms':0});
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(_cacheCalls.where((c) => c.command == 'playback_cache_progress').length, 1);
  });

  testWidgets('late WebDAV registration cannot change the next stream network policy', (tester) async {
    await _mount(tester);
    final stale = Completer<dynamic>();
    _resolve = (_) async => const [StreamCandidate(url: 'https://media.fixture.invalid/movie.mp4', kind: 'mp4')];
    _register = (_) => stale.future;
    final old = _Operation(debugPlayerLoadForProbe());
    addTearDown(() async {
      if (!stale.isCompleted) stale.complete({'cache_enabled': false});
      await old.finish(tester);
    });
    await _waitFor(tester, () => _registerCalls.isNotEmpty, 'old cache registration');
    _register = null;
    await _Operation(debugPlayerGotoEpisodeForProbe(_episodes[1])).finish(tester);
    expect(_openTimeouts.map(double.parse), [5]);
    stale.complete({
      'cache_enabled': true, 'stage': 'registered',
      'url': 'http://127.0.0.1:45831/s/stale-webdav/',
      'network_timeout_seconds': 50,
    });
    await old.finish(tester);
    await tester.pump();
    expect(_openTimeouts.map(double.parse), [5]);
    final native = tester.widget<Video>(find.byType(Video)).controller.player.platform as NativePlayer;
    final timeout = await tester.runAsync(() => native.getProperty('network-timeout'));
    expect(double.parse(timeout!), 5);
    expect(_openCalls, hasLength(1));
    await _finishMounted[tester]!();
  });

  for (final sample in [
    (
      name: 'Quark HLS labeled mp4',
      url: 'https://video-play-h-zb.drive.quark.cn/qv/owned/media.m3u8?signature=fixture',
      kind: 'mp4',
      cacheKind: 'vod_hls',
    ),
    (
      name: 'HLS MIME with opaque URL',
      url: 'https://media.fixture.invalid/opaque?signature=fixture',
      kind: 'application/vnd.apple.mpegurl',
      cacheKind: 'vod_hls',
    ),
    (
      name: 'MP4 with m3u8 only in query',
      url: 'https://media.fixture.invalid/owned.mp4?return=media.m3u8',
      kind: 'mp4',
      cacheKind: 'range_file',
    ),
  ]) {
    testWidgets('production cache type follows ${sample.name}', (tester) async {
      await _mount(tester);
      _reopen = (_) async => _miss;
      _resolve = (_) async => [
        StreamCandidate(
          url: sample.url,
          kind: sample.kind,
          headers: const [('Referer', 'https://source.fixture.invalid/')],
        ),
      ];
      await _Operation(debugPlayerLoadForProbe()).finish(tester);
      expect(_registerCalls, hasLength(1));
      expect(_registerCalls.single.arguments['kind'], sample.cacheKind);
      expect(_registerCalls.single.arguments['url'], sample.url);
      expect(_openCalls, hasLength(1));
      expect(_openCalls.single.uri, sample.url);
      expect(_openCalls.single.headers, {'Referer': 'https://source.fixture.invalid/'});
      expect(_events, ['reopen', 'resolve', 'register', 'open']);
      expect(debugPlayerErrorForProbe(), isNull);
      expect(tester.takeException(), isNull);
      await _finishMounted[tester]!();
    });
  }

  testWidgets('late cache hit cannot replace a newer resolved playback', (tester) async {
    await _mount(tester);
    final staleHit = Completer<dynamic>();
    final staleResolve = Completer<List<StreamCandidate>>();
    _reopen = (_) => staleHit.future;
    _resolve = (_) => staleResolve.future;
    final old = _Operation(debugPlayerLoadForProbe());
    addTearDown(() async {
      if (!staleHit.isCompleted) staleHit.complete(_miss);
      if (!staleResolve.isCompleted) staleResolve.complete(const []);
      await old.finish(tester);
    });
    await _waitFor(tester, () => _events.isNotEmpty, 'first production request');
    expect(_reopenCalls, hasLength(1));
    _expectReopenIdentity(_reopenCalls.single, 'episode-1');
    expect(_resolveCalls, isEmpty);
    expect(_openCalls, isEmpty);
    expect(old.done, isFalse);
    _reopen = (_) async => _miss;
    _resolve = (_) async => _resolved;
    await _Operation(debugPlayerReloadForProbe()).finish(tester);
    expect(_resolveCalls, hasLength(1));
    expect(_openCalls, hasLength(1));
    expect(_openCalls.single.uri, _upstreamUrl);
    expect(debugPlayerStartPlaybackCallsForProbe(), 1);
    staleHit.complete(_hit());
    await old.finish(tester);
    await tester.pump();
    expect(_reopenCalls, hasLength(2));
    expect(_registerCalls, hasLength(1));
    expect(_resolveCalls, hasLength(1));
    expect(_openCalls, hasLength(1));
    expect(_openCalls.single.uri, _upstreamUrl);
    expect(debugPlayerStartPlaybackCallsForProbe(), 1);
    expect(debugPlayerErrorForProbe(), isNull);
    expect(tester.takeException(), isNull);
    await _finishMounted[tester]!();
  });

  testWidgets('late cache hit cannot open the old episode after a real episode change', (tester) async {
    await _mount(tester);
    final staleHit = Completer<dynamic>();
    final staleResolve = Completer<List<StreamCandidate>>();
    _reopen = (_) => staleHit.future;
    _resolve = (_) => staleResolve.future;
    final old = _Operation(debugPlayerLoadForProbe());
    addTearDown(() async {
      if (!staleHit.isCompleted) staleHit.complete(_miss);
      if (!staleResolve.isCompleted) staleResolve.complete(const []);
      await old.finish(tester);
    });
    await _waitFor(tester, () => _events.isNotEmpty, 'first production request');
    expect(_reopenCalls, hasLength(1));
    _expectReopenIdentity(_reopenCalls.single, 'episode-1');
    expect(_resolveCalls, isEmpty);
    expect(_openCalls, isEmpty);
    expect(old.done, isFalse);
    _reopen = (_) async => _hit(_nextCacheUrl);
    _resolve = (_) async => _resolved;
    await _Operation(debugPlayerGotoEpisodeForProbe(_episodes[1])).finish(tester);
    expect(debugPlayerSessionKeyForProbe(), '$_provider:$_contentId');
    expect(debugPlayerEpisodeIndexForProbe(), 1);
    expect(_reopenCalls, hasLength(2));
    _expectReopenIdentity(_reopenCalls.last, 'episode-2');
    expect(_resolveCalls, isEmpty);
    _expectCacheOpen(_nextCacheUrl);
    staleHit.complete(_hit());
    await old.finish(tester);
    await tester.pump();
    _expectCacheOpen(_nextCacheUrl);
    expect(debugPlayerStartPlaybackCallsForProbe(), 1);
    expect(debugPlayerEpisodeIndexForProbe(), 1);
    expect(debugPlayerErrorForProbe(), isNull);
    expect(tester.takeException(), isNull);
    await _finishMounted[tester]!();
  });

  testWidgets('late cache hit cannot open media after the player page is disposed', (tester) async {
    await _mount(tester);
    final staleHit = Completer<dynamic>();
    final staleResolve = Completer<List<StreamCandidate>>();
    _reopen = (_) => staleHit.future;
    _resolve = (_) => staleResolve.future;
    final old = _Operation(debugPlayerLoadForProbe());
    addTearDown(() async {
      if (!staleHit.isCompleted) staleHit.complete(_miss);
      if (!staleResolve.isCompleted) staleResolve.complete(const []);
      await old.finish(tester);
    });
    await _waitFor(tester, () => _events.isNotEmpty, 'first production request');
    expect(_reopenCalls, hasLength(1));
    _expectReopenIdentity(_reopenCalls.single, 'episode-1');
    expect(_resolveCalls, isEmpty);
    expect(_openCalls, isEmpty);
    expect(old.done, isFalse);
    await _finishMounted[tester]!();
    expect(debugPlayerSessionKeyForProbe(), isNull);
    staleHit.complete(_hit());
    await old.finish(tester);
    await tester.pump();
    expect(_resolveCalls, isEmpty);
    expect(_registerCalls, isEmpty);
    expect(_openCalls, isEmpty);
    expect(find.byType(PlayerPage), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

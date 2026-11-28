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
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';

// Configuration ownership through the real PlayerPage load/reload/source paths.
// This reuses the established native-player fixture: real libmpv construction and
// transport setup, simulated texture adapter, final native open observed only.
// No rendered video/audio or packaged Windows acceptance is claimed here.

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
const _miss = <String, dynamic>{'cache_hit': false};
const _videoChannel = MethodChannel('com.alexmercerind/media_kit_video');

typedef _CacheCall = ({String command, Map<String, dynamic> arguments});
typedef _ResolveCall = ({String provider, String id, Map<String, dynamic> request});
typedef _OpenCall = ({String uri, Map<String, String> headers, bool play});

final _createdHandles = <String>[];
final _disposedHandles = <String>[];
final _pushedHandles = <String>{};
final _cacheCalls = <_CacheCall>[];
final _resolveCalls = <_ResolveCall>[];
final _openCalls = <_OpenCall>[];
final _events = <String>[];
final _finishMounted = Expando<Future<void> Function()>();
Future<dynamic> Function()? _resolve;

List<_CacheCall> get _registerCalls => _cacheCalls
    .where((call) => call.command == 'playback_cache_register')
    .toList();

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
              'rect': const <String, dynamic>{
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
    await tester.pump(const Duration(milliseconds: 20));
    await tester.runAsync(() async {
      await _pushCreatedTextures();
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
  }
  expect(
    ready(),
    isTrue,
    reason: 'Fixture must finish: $stage; events=$_events; '
        'playerError=${debugPlayerErrorForProbe()}; '
        'attempt=${debugPlayerAttemptSnapshotForProbe()}',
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
    expect(
      result,
      isTrue,
      reason: 'The mounted production entry must be used.',
    );
  }
}

Future<bool> _dispatch(String entry) => switch (entry) {
  'load' => debugPlayerLoadForProbe(),
  'reload' => debugPlayerReloadForProbe(),
  'source' => debugPlayerResolveAndPlayForProbe(
    provider: _provider,
    id: _contentId,
    episodeId: 'episode-1',
    sourceCode: _line,
  ),
  _ => throw StateError(entry),
};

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
  final native =
      tester.widget<Video>(find.byType(Video)).controller.player.platform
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

void main() {
  setUpAll(() {
    expect(
      Platform.environment['RUN_NATIVE_PLAYER_TESTS'],
      '1',
      reason: 'Set RUN_NATIVE_PLAYER_TESTS=1 and run the native-media tag explicitly.',
    );
    final native = File('build/windows/x64/libmpv/libmpv-2.dll');
    expect(
      native.existsSync(),
      isTrue,
      reason: 'Real native fixture is required.',
    );
    MediaKit.ensureInitialized(libmpv: native.absolute.path);
  });

  setUp(() async {
    // Each case starts without the previous case's successful health record.
    // Disabled roots keep this configuration test independent of disk IO.
    DiskCache.debugResetForTest('');
    await SourceHealthStore.instance.load();
    DiskCache.debugResetForTest();
    await SourceHealthStore.instance.load();
    _createdHandles.clear();
    _disposedHandles.clear();
    _pushedHandles.clear();
    _cacheCalls.clear();
    _resolveCalls.clear();
    _openCalls.clear();
    _events.clear();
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
        return _miss;
      }
      if (command == 'playback_cache_register') {
        _events.add('register');
        return {'cache_enabled': false};
      }
      throw StateError('Unexpected cache command: $command');
    };
    SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'resolve_stream') {
        // This callback may run in the health observer's zone while pump is
        // active. Its assertion is synchronous, so it must not enter the
        // widget test's asynchronous guard.
        expectSync(args?['with_health_lease'], isTrue);
        _resolveCalls.add((
          provider: args!['provider'] as String,
          id: args['id'] as String,
          request: Map<String, dynamic>.from(args['req'] as Map),
        ));
        _events.add('resolve');
        return _resolve == null ? <Object>[] : await _resolve!();
      }

      if (command == 'get_progress') return null;
      if (command == 'pan_cleanup_temp' || command == 'end_yield_for_seek') {
        return <String, dynamic>{};
      }
      throw SourinCoreException('Isolated player fixture has no data', 'other');
    };
  });

  tearDown(() async {
    await SourceHealthStore.instance.flush();
    DiskCache.debugResetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_videoChannel, null);
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = false;
    PlaybackDiskCache.debugTransport = null;
    SourinApi.debugResolveStreamFetcher = null;
    SourinApi.debugSkipMarkerFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
    _resolve = null;
  });

  final health = SourceHealthStore.instance;
  final tagA = 'tvbox-vod-v1:${'a' * 64}';
  final tagB = 'tvbox-vod-v1:${'b' * 64}';
  void accept(String tag) => health.setCurrentConfigurations(
    [(id: _provider, managed: true, tag: tag)],
    retryAllowed: {_provider: true},
  );
  Map<String, Object?> reply({bool failed = false, bool current = false}) => {
    '_sourin_health': 1,
    'health_lease': {'provider_id': _provider, 'config_tag': tagA},
    if (failed) 'error': 'old HTTP 503',
    if (failed) 'kind': 'network',
    if (!failed)
      'data': [
        {
          'url':
              'https://media.fixture.invalid/${current ? 'current' : 'obsolete'}.mp4',
          'kind': 'mp4',
        },
      ],
  };
  for (final entry in ['load', 'reload', 'source']) {
    for (final failed in [false, true]) {
      testWidgets(
        '$entry rejects replaced resolve ${failed ? 'failure' : 'success'} and original retry opens current media',
        (tester) async {
          await _mount(tester);
          await health.load();
          accept(tagA);
          final held = Completer<dynamic>();
          _resolve = () => held.future;
          final pending = _Operation(_dispatch(entry));
          await _waitFor(
            tester,
            () => _resolveCalls.length == 1,
            'held production resolve',
          );
          expect(_resolveCalls.single.provider, _provider);
          expect(_resolveCalls.single.id, _contentId);
          expect(_resolveCalls.single.request['episode_id'], 'episode-1');
          expect(_resolveCalls.single.request['flag'], _line);
          health.invalidateProvider(_provider);
          accept(tagB);
          health.invalidateProvider(_provider);
          accept(tagA);
          held.complete(reply(failed: failed));
          await pending.finish(tester);
          await tester.pump();
          expect(_openCalls, isEmpty);
          expect(_registerCalls, isEmpty);
          expect(debugPlayerStartPlaybackCallsForProbe(), 0);
          expect(debugPlayerErrorForProbe(), contains('内容源配置已更新，请重试'));
          expect(find.textContaining('内容源配置已更新，请重试'), findsOneWidget);
          expect(find.text('插件侧问题'), findsNothing);
          expect(find.text('内容源配置已更新'), findsOneWidget);
          expect(find.text('内容源配置'), findsOneWidget);
          expect(find.textContaining('HTTP 503'), findsNothing);
          expect(debugPlayerAttemptSnapshotForProbe()!.loading, isFalse);
          expect(health.debugActiveTicketCount, 0);
          expect(health.snapshot(_provider).requests, isEmpty);
          _resolve = () async => reply(current: true);
          await tester.tap(find.widgetWithText(ui.FilledButton, '重试'));
          await _waitFor(
            tester,
            () => _openCalls.length == 1,
            'original retry native open boundary',
          );
          expect(
            _openCalls.single.uri,
            'https://media.fixture.invalid/current.mp4',
          );
          expect(_resolveCalls, hasLength(2));
          expect(_registerCalls, hasLength(1));
          expect(debugPlayerStartPlaybackCallsForProbe(), 1);
          expect(debugPlayerErrorForProbe(), isNull);
          expect(health.snapshot(_provider).requests.single.succeeded, isTrue);
          expect(health.debugActiveTicketCount, 0);
          expect(tester.takeException(), isNull);
          await _finishMounted[tester]!();
        },
      );
    }
  }
}

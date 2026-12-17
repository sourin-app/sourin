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
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/player/playback_attempt_status.dart';
import 'package:sourin_spike/ui/player/player_bottom_bar.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

const _episode = Episode(id: 'episode-1', title: 'Episode 1', flag: 'line-a');
const _url = 'https://media.fixture.invalid/episode.m3u8';
const _videoChannel = MethodChannel('com.alexmercerind/media_kit_video');
const _rateLimitLog = PlayerLog(
  prefix: 'ffmpeg',
  level: 'error',
  text: 'http: HTTP error 429 Too Many Requests',
);
const _dnsLog = PlayerLog(
  prefix: 'ffmpeg',
  level: 'error',
  text: 'tcp: Failed to resolve hostname redirected.fixture.invalid: '
      'The name does not resolve for the supplied parameters',
);
final _createdHandles = <String>[];
final _disposedHandles = <String>[];
final _pushedHandles = <String>{};
final _unexpectedCoreCalls = <String>[];
final _finishMounted = Expando<Future<void> Function()>();

NativePlayer _native(WidgetTester tester) =>
    tester.widget<Video>(find.byType(Video)).controller.player.platform
        as NativePlayer;

// Only the desktop texture adapter is simulated. The real NativePlayer and
// transport property readback initialize before the production start path runs.
// A zero rectangle unblocks controller construction without claiming a frame.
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
  String stage, {
  String Function()? details,
}) async {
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
    reason:
        'Fixture stage must finish: $stage${details == null ? '' : '; ${details()}'}',
  );
}

class _Opening {
  _Opening(Future<bool> future) {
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
    await _waitFor(tester, () => done, 'production playback start');
    expect(error, isNull);
    expect(result, isTrue);
  }
}

Future<void> _mount(
  WidgetTester tester, {
  List<Episode> episodes = const [_episode],
  String? liveChannelId,
}) async {
  await tester.binding.setSurfaceSize(const Size(1280, 800));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      home: PlayerPage(
        provider: 'event-fixture',
        id: 'series',
        title: 'Event ownership fixture',
        episodes: episodes,
        liveChannelId: liveChannelId,
        episodeIndex: 0,
        episodeId: 'episode-1',
        sourceCode: 'line-a',
      ),
    ),
  );
  await tester.pump();
  expect(debugPlayerSessionKeyForProbe(), 'event-fixture:series');
  expect(debugPlayerStartPlaybackCallsForProbe(), 0);
  final native =
      tester.widget<Video>(find.byType(Video)).controller.player.platform
          as NativePlayer;
  var finished = false;
  Future<void> finish() async {
    if (finished) return;
    finished = true;
    debugPlayerSetOpenForProbe(null);
    debugPlayerSetUserSeekForProbe(null);
    debugPlayerSetResumeSeekForProbe(null);
    debugPlayerSetResumeReadForProbe(null);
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
    // NativePlayer delays mpv_terminate_destroy by five seconds.
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(seconds: 1));
    // A native read may finish during the real disposal wait and schedule its
    // final polling delay afterward. Alternate real completions and fake time
    // until those retired production observers have seen the disposed page.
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
  await tester.pump();
}

Future<void> mountOpenedPlaybackFixture(WidgetTester tester) async {
  await _mount(tester);
  expect(debugPlayerSetOpenForProbe((_, {required bool play}) async {}), isTrue);
  await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
  debugPlayerPushWidthForProbe(1920);
  await tester.pump();
  expect(debugPlayerAttemptSnapshotForProbe()!.sawFirstFrame, isTrue);
}

Future<void> disposePlaybackFixture(WidgetTester tester) =>
    _finishMounted[tester]!();

void registerPlaybackFixture() {
  setUpAll(() {
    final native = File(
      Platform.environment['SOURIN_TEST_MPV'] ?? 'build/windows/x64/libmpv/libmpv-2.dll',
    );
    expect(native.existsSync(), isTrue, reason: 'Native fixture is required.');
    MediaKit.ensureInitialized(libmpv: native.absolute.path);
  });

  setUp(() {
    UiPrefs.debugResetForTest();
    _createdHandles.clear();
    _disposedHandles.clear();
    _pushedHandles.clear();
    _unexpectedCoreCalls.clear();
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
    SourinApi.debugResolveStreamFetcher = (_, __, {PlayRequest? req}) async =>
        [];
    SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
    SourinCore.debugCallAsyncTransport = (command, arguments) async {
      if (command == 'get_progress') return null;
      if (command == 'pan_cleanup_temp' || command == 'end_yield_for_seek') {
        return <String, dynamic>{};
      }
      _unexpectedCoreCalls.add(command);
      throw SourinCoreException('Unarmed event fixture has no data', 'other');
    };
  });

  tearDown(() {
    UiPrefs.debugResetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_videoChannel, null);
    RemoteBridge.instance.stop();
    debugPlayerAttemptNowForProbe = null;
    debugPlayerSkipOpenForProbe = false;
    PlaybackDiskCache.debugTransport = null;
    SourinApi.debugResolveStreamFetcher = null;
    SourinApi.debugSkipMarkerFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
  });
}

void _completeNative(NativePlayer native, Duration position) {
  // media_kit updates its state before publishing these two stream events.
  native.state = native.state.copyWith(
    position: position,
    playing: false,
    completed: true,
  );
  native.playingController.add(false);
  native.completedController.add(true);
}

void main() {
  registerPlaybackFixture();

  const otherLine = Episode(id: 'bad-1', title: '第1集', flag: 'line-b');
  const second = Episode(id: 'episode-2', title: '第2集', flag: 'line-a');

  for (final countdown in ['0', '1']) {
    testWidgets('线路内导航：末集片尾和播完均不跨线，倒计时 $countdown', (tester) async {
      UiPrefs.debugResetForTest({
        'dsh.playprefs.endAction': 'autoNext',
        'dsh.playprefs.countdownBeforeNext': countdown,
      });
      await mountOpenedPlaybackFixture(tester);
      debugPlayerSetEpisodesForProbe(const [_episode, second, otherLine], index: 1);
      const duration = Duration(seconds: 64);
      debugPlayerPushDurationForProbe(duration);
      debugPlayerSetAutoSkipForProbe(true);
      debugPlayerSetSkipMarkerForProbe(outroStart: 60, outroEnd: 64);
      debugPlayerMaybeSkipForProbe(const Duration(seconds: 61));
      expect(debugPlayerNextCountdownForProbe(), 0);
      _completeNative(_native(tester), duration);
      await tester.pump();
      expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.ended);
      expect(debugPlayerTipForProbe(), '已是最后一集');
      expect(debugPlayerNextCountdownForProbe(), 0);
      await tester.pump(const Duration(seconds: 6));
      expect(debugPlayerGotoEpisodeCalls(), 0);
      expect(debugPlayerEpisodeIndexForProbe(), 1);
      await disposePlaybackFixture(tester);
    });
  }

  testWidgets('线路内导航：交错线路只连播同线路下一集', (tester) async {
    await mountOpenedPlaybackFixture(tester);
    debugPlayerSetEpisodesForProbe(const [_episode, otherLine, second]);
    debugPlayerSetAutoSkipForProbe(true);
    debugPlayerSetSkipMarkerForProbe(outroStart: 60, outroEnd: 64);
    debugPlayerMaybeSkipForProbe(const Duration(seconds: 61));
    expect(debugPlayerNextCountdownForProbe(), 5);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(debugPlayerGotoEpisodeCalls(), 1);
    expect(debugPlayerEpisodeIndexForProbe(), 2);
    await disposePlaybackFixture(tester);
  });

  testWidgets('线路内导航：手动切集不越过首末集或已移除的当前集', (tester) async {
    await mountOpenedPlaybackFixture(tester);
    final bar = tester.widget<PlayerBottomBar>(find.byType(PlayerBottomBar));
    debugPlayerSetEpisodesForProbe(const [otherLine, _episode], index: 1);
    bar.onPrev();
    debugPlayerSetEpisodesForProbe(const [_episode, otherLine]);
    bar.onNext();
    debugPlayerSetEpisodesForProbe(const [_episode, second], index: 2);
    bar.onPrev();
    bar.onNext();
    expect(debugPlayerBlockedNavCalls(), 4);
    expect(debugPlayerGotoEpisodeCalls(), 0);
    await disposePlaybackFixture(tester);
  });

  testWidgets('线路内导航：手动上一集跳过交错排列的其他线路', (tester) async {
    await mountOpenedPlaybackFixture(tester);
    debugPlayerSetEpisodesForProbe(const [_episode, otherLine, second], index: 2);
    tester.widget<PlayerBottomBar>(find.byType(PlayerBottomBar)).onPrev();
    await tester.pump();
    expect(debugPlayerGotoEpisodeCalls(), 1);
    expect(debugPlayerEpisodeIndexForProbe(), 0);
    await disposePlaybackFixture(tester);
  });

  testWidgets('线路内导航：无线路合集依原顺序提供上下集', (tester) async {
    await _mount(tester, episodes: const [
      Episode(id: 'episode-1', title: '序章'),
      Episode(id: 'episode-2', title: '正片'),
      Episode(id: 'episode-3', title: '花絮'),
    ]);
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    debugPlayerPushWidthForProbe(1920);
    await tester.pump();
    final bar = tester.widget<PlayerBottomBar>(find.byType(PlayerBottomBar));
    expect(bar.hasPrev, isFalse);
    expect(bar.hasNext, isTrue);
    await disposePlaybackFixture(tester);
  });

  for (final action in ['autoNext', 'singleLoop', 'stop']) {
    testWidgets('premature completion preserves the episode for $action', (tester) async {
      UiPrefs.debugResetForTest({'dsh.playprefs.endAction': action});
      await _mount(tester, episodes: const [
        _episode,
        Episode(id: 'episode-2', title: 'Episode 2', flag: 'line-a'),
      ]);
      final native = _native(tester);
      final saves = <Map<String, dynamic>>[];
      final resumed = <Duration>[];
      final resolvedEpisodes = <String?>[];
      final resolvedIds = <String>[];
      var opens = 0;
      var resolves = 0;
      SourinCore.debugCallAsyncTransport = (command, args) async {
        if (command == 'save_progress') saves.add(Map.of(args!));
        return null;
      };
      debugPlayerSetResumeReadForProbe((key) async => key == 'seekable' ? 'yes' : 'no');
      debugPlayerSetOpenForProbe((_, {required bool play}) async {
        opens++;
        native.state = native.state.copyWith(completed: false, position: Duration.zero);
        debugPlayerPushDurationForProbe(const Duration(seconds: 64));
      });
      debugPlayerSetResumeSeekForProbe((position) async {
        resumed.add(position);
        debugPlayerPushPositionForProbe(position);
      });
      await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
      debugPlayerPushWidthForProbe(1920);
      debugPlayerPushPositionForProbe(const Duration(seconds: 23));
      const stopped = Duration(milliseconds: 23542);
      _completeNative(native, stopped);
      await tester.pump();
      expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.failed,
          reason: 'EARLY_END: a 23/64s completion must not execute the end action');
      final banner = find.text('播放中断了（画面还在，可以重试）');
      expect(banner, findsOneWidget);
      expect(debugPlayerErrorForProbe(), isNull);
      expect(debugPlayerNextCountdownForProbe(), 0);
      expect(debugPlayerEpisodeIndexForProbe(), 0);
      expect(opens, 1);
      expect(debugPlayerPositionSeconds(), closeTo(23.542, 0.001));

      // Terminal broadcasts cannot hide the prompt or write a false EOF position.
      debugPlayerPushWidthForProbe(1920);
      debugPlayerSetPlayingForProbe(true);
      for (var second = 24; second <= 28; second++) {
        debugPlayerPushPositionForProbe(Duration(seconds: second));
      }
      debugPlayerPushDurationForProbe(Duration.zero);
      native.errorController.add('HTTP 404');
      _completeNative(native, const Duration(seconds: 64));
      await tester.pump(const Duration(seconds: 6));
      expect(banner, findsOneWidget);
      expect(debugPlayerPlaybackFailureState(), isNot(contains('HTTP 404')));
      expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.failed);
      expect(debugPlayerNextCountdownForProbe(), 0);
      expect(debugPlayerEpisodeIndexForProbe(), 0);
      await debugPlayerSaveProgressForProbe();
      expect(saves, isNotEmpty);
      expect(saves.every((row) => row['position'] == 23 && row['duration'] == 64), isTrue);

      SourinApi.debugResolveStreamFetcher = (_, id, {PlayRequest? req}) async {
        resolves++;
        resolvedIds.add(id);
        resolvedEpisodes.add(req?.episodeId);
        return [const StreamCandidate(url: _url, kind: 'hls')];
      };
      final retry = find.widgetWithText(ui.FilledButton, '重试').hitTestable();
      expect(retry, findsOneWidget);
      tester.widget<ui.FilledButton>(retry).onPressed!();
      await _waitFor(tester, () => opens == 2 && resumed.isNotEmpty, 'explicit early-end retry',
        details: () => 'opens=$opens resolves=$resolves resumed=$resumed error=${debugPlayerErrorForProbe()}');
      expect(resolves, 1);
      expect(resolvedIds, ['series']);
      expect(resolvedEpisodes, ['episode-1']);
      expect(resumed, [stopped]);
      debugPlayerPushWidthForProbe(1920);
      debugPlayerPushBufferingForProbe(false);
      debugPlayerPushPositionForProbe(stopped);
      debugPlayerPushPositionForProbe(stopped + const Duration(milliseconds: 500));
      debugPlayerPushPositionForProbe(stopped + const Duration(seconds: 1));
      await tester.pump();
      expect(banner, findsNothing);
      expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.playing);
      await debugPlayerSaveProgressForProbe();
      expect(saves.last['position'], 24);
      expect(tester.takeException(), isNull);
      await _finishMounted[tester]!();
    });
  }

  for (final boundary in ['natural', 'tail tolerance', 'outside tolerance',
    'unknown duration', 'revoked duration', 'discontinuous', 'user seek', 'live']) {
    testWidgets('completion boundary: $boundary', (tester) async {
      UiPrefs.debugResetForTest({'dsh.playprefs.endAction': 'stop'});
      await _mount(tester, liveChannelId: boundary == 'live' ? 'channel' : null);
      final native = _native(tester);
      debugPlayerSetOpenForProbe((_, {required bool play}) async {
        if (boundary != 'unknown duration') {
          debugPlayerPushDurationForProbe(const Duration(seconds: 64));
        }
      });
      SourinCore.debugCallAsyncTransport = (_, __) async => null;
      SourinApi.debugResolveStreamFetcher = (_, __, {PlayRequest? req}) async => [
        StreamCandidate(url: _url, kind: 'hls', playlistTotalMs: 900000,
          playlistDiscontinuous: boundary == 'discontinuous'),
      ];
      if (boundary == 'live') {
        await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
      } else {
        await _Opening(debugPlayerLoadForProbe()).finish(tester);
      }
      debugPlayerPushWidthForProbe(1920);
      debugPlayerPushPositionForProbe(const Duration(seconds: 23));
      if (boundary == 'revoked duration') debugPlayerPushDurationForProbe(Duration.zero);
      final position = switch (boundary) {
        'natural' => const Duration(seconds: 64),
        'tail tolerance' => const Duration(seconds: 62),
        'outside tolerance' => const Duration(milliseconds: 61999),
        'user seek' => const Duration(seconds: 63),
        _ => const Duration(seconds: 23),
      };
      if (boundary == 'user seek') {
        debugPlayerSetUserSeekForProbe((target) async {
          expect(target, position);
          debugPlayerPushPositionForProbe(target);
        });
        expect(debugPlayerUserSeekForProbe(position), isTrue);
        await tester.pump();
      }
      _completeNative(native, position);
      await tester.pump();
      final early = boundary == 'outside tolerance';
      expect(debugPlayerAttemptSnapshotForProbe()!.phase,
        boundary == 'live' ? PlaybackAttemptPhase.playing :
          early ? PlaybackAttemptPhase.failed : PlaybackAttemptPhase.ended);
      expect(find.text('播放中断了（画面还在，可以重试）'), early ? findsOneWidget : findsNothing);
      expect(debugPlayerTipForProbe(), boundary == 'live' || early ? isNot('已播放完毕') : '已播放完毕');
      expect(tester.takeException(), isNull);
      await _finishMounted[tester]!();
    });
  }

  testWidgets('completion cannot retire an opening or a newer playing file', (tester) async {
    await mountOpenedPlaybackFixture(tester);
    final native = _native(tester);
    final entered = Completer<void>();
    final opened = Completer<void>();
    debugPlayerSetOpenForProbe((_, {required bool play}) async {
      entered.complete();
      await opened.future;
      native.state = native.state.copyWith(completed: false, playing: true);
      native.completedController.add(false);
    });
    final replacement = _Opening(debugPlayerStartPlaybackForProbe('https://media.fixture.invalid/new.mp4'));
    addTearDown(() { if (!opened.isCompleted) opened.complete(); });
    await _waitFor(tester, () => entered.isCompleted, 'replacement native open');
    debugPlayerPushDurationForProbe(const Duration(seconds: 64));
    _completeNative(native, const Duration(seconds: 23));
    await tester.pump();
    expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.connecting);
    expect(debugPlayerTipForProbe(), isNot('已是最后一集'));
    opened.complete();
    await replacement.finish(tester);
    debugPlayerPushWidthForProbe(1920);
    native.completedController.add(true);
    await tester.pump();
    expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.playing);
    expect(debugPlayerTipForProbe(), isNot('已是最后一集'));
    native.completedController.add(false);
    await tester.pump();
    _completeNative(native, const Duration(seconds: 64));
    await tester.pump();
    expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.ended);
    expect(debugPlayerTipForProbe(), '已是最后一集');
    expect(tester.takeException(), isNull);
    await _finishMounted[tester]!();
  });

  testWidgets('completion cannot replace a failed native open', (tester) async {
    await _mount(tester);
    debugPlayerSetOpenForProbe((_, {required bool play}) async {});
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    final native = _native(tester);
    native.errorController.add('HTTP 429');
    await tester.pump();
    _completeNative(native, Duration.zero);
    await tester.pump();
    expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.failed);
    expect(debugPlayerErrorForProbe(), 'HTTP 429');
    expect(debugPlayerTipForProbe(), isNot('已是最后一集'));
    await _finishMounted[tester]!();
  });

  testWidgets('real native HTTP 429 reaches playback error UI', (tester) async {
    await _mount(tester);
    final native = _native(tester);
    final server = (await tester.runAsync(
      () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    ))!;
    addTearDown(() async => server.close(force: true));
    var requests = 0;
    server.listen((request) async {
      requests++;
      request.response.statusCode = HttpStatus.tooManyRequests;
      request.response.contentLength = 0;
      await request.response.close();
    });
    final url = 'http://127.0.0.1:${server.port}/fixture.mkv?token=fixture';
    debugPlayerSetOpenForProbe((media, {required bool play}) async {
      await native.open(media, play: play);
    });
    await _Opening(debugPlayerStartPlaybackForProbe(url)).finish(tester);
    await _waitFor(
      tester,
      () => debugPlayerErrorForProbe() != null,
      'native open failure',
    );
    await tester.pump();
    expect(requests, greaterThanOrEqualTo(1));
    expect(debugPlayerErrorForProbe(), 'HTTP 429');
    expect(debugPlayerFailureAttributionForProbe(), startsWith('kind=network'));
    expect(find.text('源站限制了请求频率'), findsOneWidget);
    expect(find.textContaining('token=fixture'), findsNothing);
    await _finishMounted[tester]!();
  });

  testWidgets('real native failed redirect is diagnosed as DNS', (tester) async {
    await _mount(tester);
    final native = _native(tester);
    final server = (await tester.runAsync(
      () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    ))!;
    addTearDown(() async => server.close(force: true));
    var requests = 0;
    const redirectHost = 'sourin-dns-fixture.invalid';
    server.listen((request) async {
      requests++;
      await request.response.redirect(Uri.http(redirectHost, '/fixture.mkv'));
    });
    final url = 'http://127.0.0.1:${server.port}/fixture.mkv';
    debugPlayerSetOpenForProbe((media, {required bool play}) async {
      await native.open(media, play: play);
    });
    await _Opening(debugPlayerStartPlaybackForProbe(url)).finish(tester);
    await _waitFor(
      tester,
      () => debugPlayerErrorForProbe() != null,
      'native redirected open failure',
    );
    await tester.pump();
    expect(requests, greaterThanOrEqualTo(1));
    expect(debugPlayerErrorForProbe(), PlaybackErrorText.mediaDnsMessage);
    expect(debugPlayerFailureAttributionForProbe(), startsWith('kind=mediaDns'));
    expect(find.text('说不清是哪一侧'), findsOneWidget);
    expect(find.text('无法解析播放地址的域名'), findsOneWidget);
    expect(find.textContaining(redirectHost), findsNothing);
    await _finishMounted[tester]!();
  });

  testWidgets('DNS diagnosis survives the native open error without leaking host', (tester) async {
    await _mount(tester);
    final native = _native(tester);
    debugPlayerSetOpenForProbe((_, {required bool play}) async {});
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    native.logController.add(_dnsLog);
    native.errorController.add(_dnsLog.text);
    await tester.pump();
    expect(debugPlayerErrorForProbe(), isNull);

    native.errorController.add('Failed to open $_url.');
    await tester.pump();
    expect(debugPlayerFailureAttributionForProbe(), startsWith('kind=mediaDns'));
    expect(find.text('无法解析播放地址的域名'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.textContaining('redirected.fixture.invalid'), findsNothing);
    await _finishMounted[tester]!();
  });

  testWidgets('late DNS and open failure from the previous URL are discarded', (tester) async {
    await _mount(tester);
    final native = _native(tester);
    const next = 'https://media.fixture.invalid/next.mkv';
    debugPlayerSetOpenForProbe((_, {required bool play}) async {});
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    await _Opening(debugPlayerStartPlaybackForProbe(next)).finish(tester);
    native.logController.add(_dnsLog);
    native.errorController.add(_dnsLog.text);
    native.errorController.add('Failed to open $_url.');
    await tester.pump();
    expect(debugPlayerErrorForProbe(), isNull);

    native.errorController.add('Failed to open $next.');
    await tester.pump();
    expect(debugPlayerErrorForProbe(), 'Failed to open $next.');
    await _finishMounted[tester]!();
  });

  testWidgets('DNS interruption leaves the frame and clears on recovery', (tester) async {
    await _mount(tester);
    final native = _native(tester);
    debugPlayerSetOpenForProbe((_, {required bool play}) async {});
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    debugPlayerPushWidthForProbe(1920);
    debugPlayerForceBarsForShot();
    await tester.pump();

    native.logController.add(_dnsLog);
    native.errorController.add(_dnsLog.text);
    await tester.pump();
    final banner = find.text('播放中断了（画面还在，可以重试）');
    expect(banner, findsNothing);

    native.errorController.add('Failed to open $_url.');
    await tester.pump();
    expect(debugPlayerPlaybackFailureState(), contains(PlaybackErrorText.mediaDnsMessage));
    expect(debugPlayerErrorForProbe(), isNull);
    await tester.pump();
    expect(banner, findsOneWidget);
    expect(find.textContaining(PlaybackErrorText.mediaDnsMessage), findsOneWidget);
    expect(find.textContaining('redirected.fixture.invalid'), findsNothing);
    debugPlayerPushWidthForProbe(1920);
    await tester.pump();
    expect(banner, findsNothing);
    await _finishMounted[tester]!();
  });

  testWidgets('late HTTP from old open does not attribute replacement', (tester) async {
    await _mount(tester);
    final native = _native(tester);
    const next = 'https://media.fixture.invalid/next.mkv';
    debugPlayerSetOpenForProbe((_, {required bool play}) async {});
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    native.logController.add(_rateLimitLog);
    await tester.pump();
    expect(debugPlayerErrorForProbe(), isNull);
    await _Opening(debugPlayerStartPlaybackForProbe(next)).finish(tester);
    native.logController.add(_rateLimitLog);
    native.errorController.add('Failed to open $_url.');
    await tester.pump();
    expect(debugPlayerErrorForProbe(), isNull);
    expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.firstFrame);
    debugPlayerPushWidthForProbe(1920);
    await tester.pump();
    expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.playing);
    native.errorController.add('Failed to open $next.');
    await tester.pump();
    expect(debugPlayerPlaybackFailureState(), contains('failure=Failed to open $next.'));
    await _finishMounted[tester]!();
  });

  testWidgets('retrying the same address can still report failure', (tester) async {
    await _mount(tester);
    final native = _native(tester);
    debugPlayerSetOpenForProbe((_, {required bool play}) async {});
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    native.logController.add(_rateLimitLog);
    native.errorController.add('Failed to open $_url.');
    await tester.pump();
    expect(debugPlayerErrorForProbe(), 'HTTP 429');
    await _finishMounted[tester]!();
  });

  testWidgets('HTTP interruption keeps the frame and offers a working retry', (tester) async {
    await _mount(tester);
    final native = _native(tester);
    var opens = 0;
    debugPlayerSetOpenForProbe((_, {required bool play}) async { opens++; });
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    debugPlayerPushWidthForProbe(1920);
    debugPlayerForceBarsForShot();
    await tester.pump();
    expect(find.byType(PlayerBottomBar), findsOneWidget);

    Future<void> interrupt() async {
      native.logController.add(_rateLimitLog);
      native.errorController.add('Failed to open $_url.');
      await tester.pump();
    }

    await interrupt();
    final banner = find.text('播放中断了（画面还在，可以重试）');
    expect(banner, findsOneWidget);
    expect(debugPlayerPlaybackFailureState(), contains('failure=HTTP 429'));
    expect(debugPlayerErrorForProbe(), isNull);
    expect(find.byType(PlayerBottomBar), findsNothing);
    debugPlayerPushWidthForProbe(1920);
    await tester.pump();
    expect(banner, findsNothing);

    await interrupt();
    final button = find.widgetWithText(ui.FilledButton, '重试').hitTestable();
    expect(button, findsOneWidget);
    var resolves = 0;
    SourinApi.debugResolveStreamFetcher = (_, __, {PlayRequest? req}) async {
      resolves++;
      return [const StreamCandidate(url: _url, kind: 'hls')];
    };
    tester.widget<ui.FilledButton>(button).onPressed!();
    await _waitFor(tester, () => opens == 2, 'retry opens the resolved media');
    expect(resolves, 1);
    expect(banner, findsNothing);
    await _finishMounted[tester]!();
  });

  for (final clearBy in ['frame', 'expiry', 'decode', 'HLS EOF', 'exit']) {
    testWidgets('$clearBy does not leak the last HTTP status', (tester) async {
      await _mount(tester);
      final native = _native(tester);
      var now = Duration.zero;
      debugPlayerAttemptNowForProbe = () => now;
      debugPlayerSetOpenForProbe((_, {required bool play}) async {});
      await _Opening(debugPlayerStartPlaybackForProbe(_url, kind: 'hls'))
          .finish(tester);
      if (clearBy == 'HLS EOF') debugPlayerPushWidthForProbe(1920);
      native.logController.add(_rateLimitLog);
      await tester.pump();
      expect(debugPlayerErrorForProbe(), isNull);
      switch (clearBy) {
        case 'frame':
          debugPlayerPushWidthForProbe(1920);
        case 'expiry':
          now = const Duration(seconds: 3);
        case 'decode':
          native.errorController.add('Could not open codec.');
          await tester.pump();
          expect(debugPlayerFailureAttributionForProbe(), startsWith('kind=decode'));
        case 'HLS EOF':
          native.errorController.add('ffurl_read returned 0xdfb9b0bb');
          await tester.pump();
          expect(find.text('源站暂时连不上'), findsNothing);
          expect(find.text('源站限制了请求频率'), findsNothing);
        case 'exit':
          await _finishMounted[tester]!();
          expect(debugPlayerErrorForProbe(), isNull);
          return;
      }
      native.errorController.add('Failed to open $_url.');
      await tester.pump();
      expect(find.text('源站暂时连不上'), findsNothing);
      expect(find.text('源站限制了请求频率'), findsNothing);
      expect(debugPlayerErrorForProbe(), isNot('HTTP 429'));
      await _finishMounted[tester]!();
    });
  }

  testWidgets(
    'width before the new native open cannot acknowledge its first frame',
    (tester) async {
      await _mount(tester);
      final registrationEntered = Completer<void>();
      final registration = Completer<dynamic>();
      final registrationCalls = <String>[];
      var opens = 0;
      Future<dynamic> registrationTransport(
        String command,
        Map<String, dynamic> args,
      ) {
        registrationCalls.add(command);
        registrationEntered.complete();
        return registration.future;
      }

      PlaybackDiskCache.debugTransport = registrationTransport;
      expect(
        debugPlayerSetOpenForProbe((_, {required bool play}) async {
          opens++;
          throw StateError('fixture native open failed');
        }),
        isTrue,
      );

      final opening = _Opening(
        debugPlayerStartPlaybackForProbe(_url, kind: 'hls'),
      );
      addTearDown(() async {
        if (!registration.isCompleted) {
          registration.complete({'cache_enabled': false});
        }
        await opening.finish(tester);
      });
      await _waitFor(
        tester,
        () => registrationEntered.isCompleted,
        'cache registration before native open',
        details: () =>
            'callbacks=$registrationCalls ffi=$_unexpectedCoreCalls '
            'transportIdentical=${identical(PlaybackDiskCache.debugTransport, registrationTransport)}',
      );
      expect(registrationCalls, ['playback_cache_register']);
      final before = debugPlayerAttemptSnapshotForProbe()!;
      expect(before.phase, PlaybackAttemptPhase.connecting);
      expect(before.loading, isTrue);
      expect(before.sawFirstFrame, isFalse);
      expect(opens, 0);

      // The new candidate has not reached Player.open. Any native width at
      // this boundary belongs to an earlier open, regardless of its value.
      debugPlayerPushWidthForProbe(1920);
      final after = debugPlayerAttemptSnapshotForProbe()!;
      expect(after.token, before.token);
      expect(after.hasFrame, isFalse);
      expect(
        after.sawFirstFrame,
        isFalse,
        reason: 'Rejected frame observations must have no page side effects.',
      );
      expect(after.loading, isTrue);
      registration.complete({'cache_enabled': false});
      await opening.finish(tester);
      expect(opens, 1);
      expect(debugPlayerAttemptSnapshotForProbe()!.sawFirstFrame, isFalse);
      expect(
        debugPlayerInjectStreamErrorForProbe('fixture decoder open failed'),
        isFalse,
        reason: 'An unopened candidate still reports a startup failure.',
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      await _finishMounted[tester]!();
    },
  );

  testWidgets('a current width arriving during native open is retained', (
    tester,
  ) async {
    await _mount(tester);
    final entered = Completer<void>();
    final nativeOpen = Completer<void>();
    expect(
      debugPlayerSetOpenForProbe((_, {required bool play}) {
        entered.complete();
        return nativeOpen.future;
      }),
      isTrue,
    );
    final opening = _Opening(debugPlayerStartPlaybackForProbe(_url));
    addTearDown(() async {
      if (!nativeOpen.isCompleted) nativeOpen.complete();
      await opening.finish(tester);
    });
    await _waitFor(tester, () => entered.isCompleted, 'current native open');
    expect(
      debugPlayerAttemptSnapshotForProbe()!.phase,
      PlaybackAttemptPhase.connecting,
    );
    debugPlayerPushWidthForProbe(1920);
    nativeOpen.complete();
    await opening.finish(tester);
    final after = debugPlayerAttemptSnapshotForProbe()!;
    expect(after.sawFirstFrame, isTrue);
    expect(after.hasFrame, isTrue);
    expect(after.phase, PlaybackAttemptPhase.playing);
    await tester.pump();
    expect(tester.takeException(), isNull);
    await _finishMounted[tester]!();
  });

  for (final finishSeek in ['early', 'late', 'rejected']) {
    testWidgets('first-frame timeout retains its resume seek ($finishSeek)', (
      tester,
    ) async {
      var now = Duration.zero;
      debugPlayerAttemptNowForProbe = () => now;
      await _mount(tester);
      final seek = Completer<void>();
      final saves = <int>[];
      final seeks = <Duration>[];
      SourinCore.debugCallAsyncTransport = (command, args) async {
        if (command == 'save_progress') saves.add(args!['position'] as int);
        return null;
      };
      debugPlayerSetOpenForProbe((_, {required bool play}) async {
        debugPlayerPushDurationForProbe(const Duration(seconds: 600));
      });
      debugPlayerSetResumeSeekForProbe((position) {
        seeks.add(position);
        return seek.future;
      });
      const target = Duration(seconds: 42);
      debugPlayerSetPendingSeekForProbe(target);
      await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
      expect(seeks, [target]);
      if (finishSeek == 'early') seek.complete();
      await tester.pump();
      final token = debugPlayerAttemptSnapshotForProbe()!.token;
      now = const Duration(seconds: 61);
      await tester.pump(const Duration(seconds: 1));
      final deadline = find.text('等待首帧长时间没有进展');
      expect(deadline, findsOneWidget);
      if (!seek.isCompleted) {
        if (finishSeek == 'rejected') {
          seek.completeError(StateError('controlled seek rejection'));
        } else {
          seek.complete();
        }
        await tester.pump();
      }
      debugPlayerPushWidthForProbe(1920);
      await tester.pump();
      expect(deadline, findsNothing);
      expect(debugPlayerAttemptSnapshotForProbe()!.token, token);
      if (finishSeek == 'rejected') {
        expect(find.textContaining('恢复播放位置失败'), findsOneWidget);
        expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.failed);
        await _finishMounted[tester]!();
        expect(saves, isEmpty);
        return;
      }
      // The video can advance at the beginning or echo EOF before it ever
      // plays the old resume target. Neither may replace progress in history.
      for (final seconds in [1, 2, 3, 600]) {
        debugPlayerPushPositionForProbe(Duration(seconds: seconds));
      }
      await debugPlayerSaveProgressForProbe();
      expect(saves, isEmpty);
      expect(find.text('正在恢复播放位置…'), findsOneWidget);
      debugPlayerPushPositionForProbe(target);
      debugPlayerPushPositionForProbe(const Duration(milliseconds: 42500));
      debugPlayerPushPositionForProbe(const Duration(seconds: 43));
      await tester.pump();
      expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.playing);
      expect(find.text('正在恢复播放位置…'), findsNothing);
      await debugPlayerSaveProgressForProbe();
      expect(saves.single, 43);
      expect(seeks, [target]);
      await _finishMounted[tester]!();
    });
  }

  testWidgets('first-frame timeout ignores old events during a replacement', (
    tester,
  ) async {
    var now = Duration.zero;
    debugPlayerAttemptNowForProbe = () => now;
    await _mount(tester);
    debugPlayerSetOpenForProbe((_, {required bool play}) async {});
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    now = const Duration(seconds: 61);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('等待首帧长时间没有进展'), findsOneWidget);
    final resolve = Completer<List<StreamCandidate>>();
    var resolving = false;
    SourinApi.debugResolveStreamFetcher = (_, __, {PlayRequest? req}) {
      resolving = true;
      return resolve.future;
    };
    final retry = _Opening(debugPlayerLoadForProbe());
    await _waitFor(tester, () => resolving, 'replacement resolving');
    debugPlayerPushWidthForProbe(1920);
    debugPlayerPushPositionForProbe(const Duration(seconds: 9));
    expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.resolving);
    expect(debugPlayerAttemptSnapshotForProbe()!.sawFirstFrame, isFalse);
    resolve.complete([const StreamCandidate(url: '$_url?new', kind: 'mp4')]);
    await retry.finish(tester);
    expect(debugPlayerAttemptSnapshotForProbe()!.hasFrame, isFalse);
    debugPlayerPushWidthForProbe(640);
    expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.playing);
    await _finishMounted[tester]!();
  });

  testWidgets('first-frame timeout clears when its open finally produces video', (
    tester,
  ) async {
    var now = Duration.zero;
    debugPlayerAttemptNowForProbe = () => now;
    await _mount(tester);
    final native = tester.widget<Video>(find.byType(Video)).controller.player.platform
        as NativePlayer;
    var opens = 0;
    debugPlayerSetOpenForProbe((_, {required bool play}) async { opens++; });
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    final deadlineText = find.text('等待首帧长时间没有进展');
    now = const Duration(seconds: 61);
    await tester.pump(const Duration(seconds: 1));
    expect(deadlineText, findsOneWidget);
    // A buffered timestamp, a playing flag or a decoder log alone is not video.
    // ignore: invalid_use_of_protected_member
    native.playingController.add(true);
    // ignore: invalid_use_of_protected_member
    native.positionController.add(const Duration(seconds: 4));
    // ignore: invalid_use_of_protected_member
    native.widthController.add(0);
    // ignore: invalid_use_of_protected_member
    native.errorController.add('late demux warning');
    await tester.pump();
    expect(deadlineText, findsOneWidget);
    expect(debugPlayerAttemptSnapshotForProbe()!.hasFrame, isFalse);

    // ignore: invalid_use_of_protected_member
    native.widthController.add(1920);
    // ignore: invalid_use_of_protected_member
    native.positionController.add(const Duration(seconds: 5));
    await tester.pump(); // Deliver asynchronous native streams.
    await tester.pump();
    expect(deadlineText, findsNothing,
        reason: 'The first decoded video of this open must dismiss its timeout.');
    expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.playing);
    expect(debugPlayerAttemptSnapshotForProbe()!.sawFirstFrame, isTrue);
    expect(opens, 1, reason: 'Recovery must keep the playing native file.');
    // ignore: invalid_use_of_protected_member
    native.errorController.add('late demux warning');
    await tester.pump();
    await tester.pump();
    expect(debugPlayerErrorForProbe(), isNull);
    expect(deadlineText, findsNothing);
    await _finishMounted[tester]!();
  });

  for (final delta in [
    const Duration(milliseconds: 250),
    const Duration(seconds: 1),
    const Duration(seconds: 2),
  ]) {
    testWidgets('user seek of $delta does not renew a stalled media deadline', (
      tester,
    ) async {
      var now = Duration.zero;
      debugPlayerAttemptNowForProbe = () => now;
      await _mount(tester);
      expect(
        debugPlayerSetOpenForProbe((_, {required bool play}) async {}),
        isTrue,
      );
      final target = const Duration(seconds: 20) + delta;
      final seeks = <Duration>[];
      expect(
        debugPlayerSetUserSeekForProbe((position) async {
          seeks.add(position);
          // A real seek can echo position synchronously, before its Future
          // completes. This enters the actual native-position callback.
          debugPlayerPushPositionForProbe(position);
        }),
        isTrue,
      );
      await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
      debugPlayerPushWidthForProbe(1920);
      debugPlayerPushPositionForProbe(const Duration(seconds: 20));
      debugPlayerPushBufferingForProbe(true);
      expect(
        debugPlayerAttemptSnapshotForProbe()!.phase,
        PlaybackAttemptPhase.buffering,
      );
      now = const Duration(seconds: 59);
      expect(debugPlayerUserSeekForProbe(target), isTrue);
      await tester.pump();
      expect(seeks, [target]);
      expect(debugPlayerPositionSeconds(), target.inMilliseconds / 1000);
      now = const Duration(seconds: 61);
      expect(
        debugPlayerCheckAttemptDeadlineForProbe()?.phase,
        PlaybackAttemptPhase.buffering,
        reason: 'A requested position is not newly decoded media or data.',
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      await _finishMounted[tester]!();
    });
  }

  testWidgets('ordinary continuous playback still renews the media deadline', (
    tester,
  ) async {
    var now = Duration.zero;
    debugPlayerAttemptNowForProbe = () => now;
    await _mount(tester);
    expect(
      debugPlayerSetOpenForProbe((_, {required bool play}) async {}),
      isTrue,
    );
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    debugPlayerPushWidthForProbe(1920);
    debugPlayerPushPositionForProbe(const Duration(seconds: 20));
    debugPlayerPushBufferingForProbe(true);
    now = const Duration(seconds: 59);
    debugPlayerPushPositionForProbe(const Duration(seconds: 21));
    now = const Duration(seconds: 61);
    expect(debugPlayerCheckAttemptDeadlineForProbe(), isNull);
    await tester.pump();
    expect(tester.takeException(), isNull);
    await _finishMounted[tester]!();
  });

  testWidgets('buffering overlay follows playback instead of cache percentage', (
    tester,
  ) async {
    await _mount(tester);
    expect(
      debugPlayerSetOpenForProbe((_, {required bool play}) async {}),
      isTrue,
    );
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    debugPlayerPushWidthForProbe(1920);
    debugPlayerPushPositionForProbe(const Duration(seconds: 20));
    debugPlayerPushBufferingForProbe(true);
    debugPlayerPushBufferRangeObservationForProbe(
      const Duration(seconds: 21),
      percent: 100,
      span: 1,
    );
    await tester.pump();
    expect(find.text('正在缓冲…'), findsOneWidget);
    expect(find.textContaining('缓冲读数'), findsNothing);

    debugPlayerPushBufferingForProbe(false);
    debugPlayerPushPositionForProbe(const Duration(seconds: 21));
    await tester.pump();
    expect(find.text('正在缓冲…'), findsNothing);
    await _finishMounted[tester]!();
  });

  for (final mode in ['plain', 'playlist', 'no-reset']) {
    final playlistTotalMs = mode == 'playlist' ? 120000 : null;
    testWidgets('resume waits for the new native duration ($mode)', (
      tester,
    ) async {
      await _mount(tester);
      final seeks = <Duration>[];
      var opens = 0;
      var candidateInstalled = false;
      expect(
        debugPlayerSetResumeSeekForProbe((target) async {
          seeks.add(target);
        }),
        isTrue,
      );
      expect(
        debugPlayerSetOpenForProbe((media, {required bool play}) async {
          opens++;
          if (opens == 1) {
            debugPlayerPushDurationForProbe(const Duration(seconds: 180));
          } else {
            candidateInstalled = debugPlayerSetAggregateTitleForProbe(
              current: StreamCandidate(
                url: media.uri,
                playlistTotalMs: playlistTotalMs,
              ),
            );
            // NativePlayer.open resets duration to zero before loading the file.
            // The playlist total remains useful display metadata, not readiness.
            if (mode != 'no-reset')
              debugPlayerPushDurationForProbe(Duration.zero);
          }
        }),
        isTrue,
      );
      await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
      expect(debugPlayerErrorForProbe(), isNull);
      expect(
        debugPlayerSetPendingSeekForProbe(const Duration(seconds: 42)),
        isTrue,
      );
      await _Opening(debugPlayerStartPlaybackForProbe('$_url?line=b'))
          .finish(tester);
      expect(debugPlayerErrorForProbe(), isNull);
      await tester.pump(const Duration(milliseconds: 250));
      expect(opens, 2);
      expect(candidateInstalled, isTrue);
      expect(
        seeks,
        isEmpty,
        reason: 'Neither the previous file nor playlist metadata is native readiness.',
      );
      expect(debugPlayerPendingSeekForProbe(), const Duration(seconds: 42));
      if (playlistTotalMs != null) {
        expect(debugPlayerDurationSeconds(), 120);
      }
      // A discontinuous HLS segment can report only 3 seconds. Its positive
      // raw observation releases waiting, while the authoritative total clamps.
      debugPlayerPushDurationForProbe(
        Duration(seconds: playlistTotalMs == null ? 120 : 3),
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(seeks, [const Duration(seconds: 42)]);
      expect(debugPlayerPendingSeekForProbe(), isNull);
      await tester.pump(const Duration(milliseconds: 500));
      expect(seeks, hasLength(1));
      expect(tester.takeException(), isNull);
      await _finishMounted[tester]!();
    });
  }

  for (final userSeek in [false, true]) {
    testWidgets(
      'resume requires completed open and respects user seek $userSeek',
      (tester) async {
        await _mount(tester);
        final entered = Completer<void>();
        final nativeOpen = Completer<void>();
        final resumes = <Duration>[];
        final userSeeks = <Duration>[];
        expect(
          debugPlayerSetResumeSeekForProbe((target) async {
            resumes.add(target);
          }),
          isTrue,
        );
        expect(
          debugPlayerSetUserSeekForProbe((target) async {
            userSeeks.add(target);
          }),
          isTrue,
        );
        expect(
          debugPlayerSetPendingSeekForProbe(const Duration(seconds: 42)),
          isTrue,
        );
        expect(
          debugPlayerSetOpenForProbe((_, {required bool play}) {
            entered.complete();
            return nativeOpen.future;
          }),
          isTrue,
        );
        final opening = _Opening(debugPlayerStartPlaybackForProbe(_url));
        addTearDown(() async {
          if (!nativeOpen.isCompleted) nativeOpen.complete();
          await opening.finish(tester);
        });
        await _waitFor(tester, () => entered.isCompleted, 'held native open');
        debugPlayerPushDurationForProbe(const Duration(seconds: 120));
        await tester.pump(const Duration(milliseconds: 250));
        expect(resumes, isEmpty);
        // The native stop reset must revoke a previously positive observation.
        debugPlayerPushDurationForProbe(Duration.zero);
        nativeOpen.complete();
        await opening.finish(tester);
        await tester.pump(const Duration(milliseconds: 250));
        expect(resumes, isEmpty);
        if (userSeek) {
          expect(
            debugPlayerUserSeekForProbe(const Duration(seconds: 15)),
            isTrue,
          );
          await tester.pump();
          expect(userSeeks, [const Duration(seconds: 15)]);
        }
        debugPlayerPushDurationForProbe(const Duration(seconds: 120));
        await tester.pump(const Duration(milliseconds: 250));
        expect(
          resumes,
          userSeek ? isEmpty : equals([const Duration(seconds: 42)]),
        );
        expect(debugPlayerPendingSeekForProbe(), isNull);
        expect(debugPlayerErrorForProbe(), isNull);
        expect(tester.takeException(), isNull);
        await _finishMounted[tester]!();
      },
    );
  }

  testWidgets(
    'new candidate retires the prior resume waiter before native open',
    (tester) async {
      await _mount(tester);
      final seeks = <Duration>[];
      expect(
        debugPlayerSetResumeSeekForProbe((target) async {
          seeks.add(target);
        }),
        isTrue,
      );
      final oldWaiter = _Opening(
        debugPlayerStartResumeWaitForProbe(const Duration(seconds: 42)),
      );
      final entered = Completer<void>();
      final nativeOpen = Completer<void>();
      expect(
        debugPlayerSetOpenForProbe((_, {required bool play}) {
          entered.complete();
          return nativeOpen.future;
        }),
        isTrue,
      );
      final opening = _Opening(debugPlayerStartPlaybackForProbe(_url));
      addTearDown(() async {
        if (!nativeOpen.isCompleted) nativeOpen.complete();
        await opening.finish(tester);
      });
      await _waitFor(
        tester,
        () => entered.isCompleted,
        'new candidate native open',
      );
      debugPlayerPushDurationForProbe(const Duration(seconds: 120));
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        oldWaiter.done,
        isTrue,
        reason: 'The old waiter must retire at the new candidate boundary.',
      );
      expect(oldWaiter.error, isNull);
      expect(seeks, isEmpty);
      expect(debugPlayerPendingSeekForProbe(), const Duration(seconds: 42));
      nativeOpen.complete();
      await opening.finish(tester);
      await tester.pump(const Duration(milliseconds: 250));
      expect(seeks, [const Duration(seconds: 42)]);
      expect(debugPlayerPendingSeekForProbe(), isNull);
      expect(debugPlayerErrorForProbe(), isNull);
      expect(tester.takeException(), isNull);
      await _finishMounted[tester]!();
    },
  );

  for (final raw in [const Duration(seconds: 10), Duration.zero]) {
    testWidgets(
      'native duration $raw only records line metadata without replay',
      (tester) async {
        await _mount(tester);
        final candidate = StreamCandidate(
          url: 'https://media.fixture.invalid/duration-${raw.inSeconds}.m3u8',
          label: 'duration-${raw.inSeconds}',
        );
        expect(debugPlayerSetStreamsForProbe([candidate]), isTrue);
        expect(
          debugPlayerSetAggregateTitleForProbe(current: candidate),
          isTrue,
        );
        final calls = debugPlayerStartPlaybackCallsForProbe();
        final episodeIndex = debugPlayerEpisodeIndexForProbe();
        final key = lineDurationKey(
          provider: 'event-fixture',
          contentId: 'series',
          s: candidate,
        );
        expect(debugPlayerLineDurationForProbe(key), isNull);
        debugPlayerPushDurationForProbe(raw);
        await tester.pump(const Duration(milliseconds: 400));
        expect(debugPlayerStartPlaybackCallsForProbe(), calls);
        expect(debugPlayerEpisodeIndexForProbe(), episodeIndex);
        expect(
          debugPlayerLineDurationForProbe(key),
          raw > Duration.zero ? 10 : isNull,
        );
        expect(tester.takeException(), isNull);
        await _finishMounted[tester]!();
      },
    );
  }

  testWidgets(
    'resume waiting remains visible after width and native seek echo',
    (tester) async {
      await _mount(tester);
      final resumes = <Duration>[];
      expect(
        debugPlayerSetResumeSeekForProbe((target) async {
          resumes.add(target);
          // The native seek callback may publish its requested position before
          // any rendered frame has reached it. This is a boundary, not decoding.
          debugPlayerPushPositionForProbe(target);
        }),
        isTrue,
      );
      expect(
        debugPlayerSetOpenForProbe((_, {required bool play}) async {
          debugPlayerPushDurationForProbe(const Duration(seconds: 120));
        }),
        isTrue,
      );
      expect(
        debugPlayerSetPendingSeekForProbe(const Duration(seconds: 34)),
        isTrue,
      );
      await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
      debugPlayerPushWidthForProbe(1920);
      debugPlayerPushBufferingForProbe(false);
      await tester.pump();
      expect(resumes, [const Duration(seconds: 34)]);
      expect(debugPlayerPendingSeekForProbe(), isNull);
      expect(
        debugPlayerAttemptSnapshotForProbe()!.phase,
        PlaybackAttemptPhase.buffering,
      );
      expect(find.text('正在恢复播放位置…'), findsOneWidget);
      debugPlayerPushPositionForProbe(const Duration(seconds: 34));
      debugPlayerPushWidthForProbe(1920);
      await tester.pump();
      expect(find.text('正在恢复播放位置…'), findsOneWidget);
      debugPlayerPushPositionForProbe(const Duration(milliseconds: 34500));
      await tester.pump();
      expect(find.text('正在恢复播放位置…'), findsOneWidget);
      debugPlayerPushPositionForProbe(const Duration(seconds: 35));
      await tester.pump();
      expect(find.text('正在恢复播放位置…'), findsNothing);
      expect(
        debugPlayerAttemptSnapshotForProbe()!.phase,
        PlaybackAttemptPhase.playing,
      );
      expect(tester.takeException(), isNull);
      await _finishMounted[tester]!();
    },
  );

  for (final terminal in ['dispose', 'timeout', 'eof']) {
    testWidgets('unconfirmed resume keeps history after $terminal', (tester) async {
      var now = Duration.zero;
      debugPlayerAttemptNowForProbe = () => now;
      await _mount(tester);
      final native = tester.widget<Video>(find.byType(Video)).controller.player.platform
          as NativePlayer;
      final saves = <Map<String, dynamic>>[];
      SourinCore.debugCallAsyncTransport = (command, args) async {
        if (command == 'save_progress') saves.add(Map.of(args!));
        return null;
      };
      debugPlayerSetResumeReadForProbe((key) async => key == 'seekable' ? 'yes' : 'no');
      debugPlayerSetOpenForProbe((_, {required bool play}) async {
        debugPlayerPushDurationForProbe(const Duration(seconds: 600));
      });
      debugPlayerSetResumeSeekForProbe((target) async {
        debugPlayerPushPositionForProbe(target);
      });
      debugPlayerSetPendingSeekForProbe(const Duration(seconds: 300));
      await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
      debugPlayerPushWidthForProbe(960);
      debugPlayerPushBufferingForProbe(false);
      await tester.pump();
      expect(find.text('正在恢复播放位置…'), findsOneWidget);
      // Native seeks can echo their target or EOF without playing that data.
      debugPlayerPushPositionForProbe(const Duration(seconds: 600));
      if (terminal == 'timeout') {
        now = const Duration(seconds: 61);
        await tester.pump(const Duration(seconds: 1));
        expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.failed);
      } else if (terminal == 'eof') {
        _completeNative(native, const Duration(seconds: 600));
        await tester.pump();
      }
      await tester.pump(const Duration(seconds: 6));
      await _finishMounted[tester]!();
      expect(saves, isEmpty,
          reason: 'BUSINESS_RED_RESUME_EXIT: unconfirmed position must never replace the saved300s');
    });
  }

  testWidgets('replay after clamped resume retires the old resume wait', (
    tester,
  ) async {
    await _mount(tester);
    final native = tester.widget<Video>(find.byType(Video)).controller.player.platform
        as NativePlayer;
    final requests = <Duration>[];
    final saves = <Map<String, dynamic>>[];
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'save_progress') saves.add(Map.of(args!));
      return null;
    };
    expect(debugPlayerSetOpenForProbe((_, {required bool play}) async {
      debugPlayerPushDurationForProbe(const Duration(seconds: 600));
    }), isTrue);
    expect(debugPlayerSetResumeSeekForProbe((target) async {
      requests.add(target);
      debugPlayerPushPositionForProbe(target);
    }), isTrue);
    expect(debugPlayerSetPendingSeekForProbe(const Duration(seconds: 800)), isTrue);
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    debugPlayerPushWidthForProbe(1920);
    debugPlayerPushBufferingForProbe(false);
    debugPlayerPushPositionForProbe(const Duration(seconds: 599));
    await tester.pump();
    expect(requests, [const Duration(seconds: 599)]);
    expect(find.text('正在恢复播放位置…'), findsOneWidget);

    // Drive the actual subscribed completion/playing streams. At EOF there
    // cannot be a full second of post-seek progress before the file ends.
    _completeNative(native, const Duration(seconds: 599));
    await tester.pump();
    await debugPlayerSaveProgressForProbe();
    expect(saves, isEmpty, reason: 'EOF alone does not confirm the resumed position');
    native.state = native.state.copyWith(completed: false, playing: true);
    native.completedController.add(false);
    native.playingController.add(true);
    await tester.pump();
    debugPlayerPushPositionForProbe(Duration.zero);
    debugPlayerPushPositionForProbe(const Duration(milliseconds: 500));
    debugPlayerPushPositionForProbe(const Duration(seconds: 1));
    await tester.pump();
    expect(find.text('正在恢复播放位置…'), findsNothing,
        reason: 'BUSINESS_RED_EOF_RESUME: replay must not wait for the previous 599s target');
    expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.playing);
    await debugPlayerSaveProgressForProbe();
    expect(saves.single['position'], 1, reason: 'Actual replay progress is saved normally');
    expect(tester.takeException(), isNull);
    await _finishMounted[tester]!();
  });

  for (final frameBeforeFailure in [false, true]) {
    testWidgets(
      'failed resume stays terminal after late native events ($frameBeforeFailure)',
      (tester) async {
        await _mount(tester);
        final seek = Completer<void>();
        final requested = <Duration>[];
        expect(debugPlayerSetResumeSeekForProbe((target) {
          requested.add(target);
          return seek.future;
        }), isTrue);
        expect(debugPlayerSetOpenForProbe((_, {required bool play}) async {
          debugPlayerPushDurationForProbe(const Duration(seconds: 120));
        }), isTrue);
        expect(debugPlayerSetPendingSeekForProbe(const Duration(seconds: 42)), isTrue);
        await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
        expect(requested, [const Duration(seconds: 42)]);
        if (frameBeforeFailure) debugPlayerPushWidthForProbe(1920);
        await tester.pump();
        seek.completeError(StateError('controlled resume rejection'));
        await _waitFor(tester,
            () => debugPlayerAttemptSnapshotForProbe()!.phase == PlaybackAttemptPhase.failed,
            'production resume failure');
        await tester.pump();
        expect(find.textContaining('恢复播放位置失败'), findsOneWidget);
        debugPlayerPushWidthForProbe(1920);
        debugPlayerPushBufferingForProbe(false);
        debugPlayerSetPlayingForProbe(true);
        for (var seconds = 42; seconds <= 46; seconds++) {
          debugPlayerPushPositionForProbe(Duration(seconds: seconds));
        }
        await tester.pump();
        expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.failed,
            reason: 'BUSINESS_RED_RESUME_FAILURE: native events cannot acknowledge a rejected resume request');
        expect(find.textContaining('恢复播放位置失败'), findsOneWidget);
        expect(find.text('正在恢复播放位置…'), findsNothing);
        // An explicit new open must remain usable after this terminal failure.
        expect(debugPlayerSetResumeSeekForProbe((target) async {
          requested.add(target);
        }), isTrue);
        await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
        debugPlayerPushWidthForProbe(1920);
        debugPlayerPushBufferingForProbe(false);
        debugPlayerPushPositionForProbe(const Duration(seconds: 42));
        debugPlayerPushPositionForProbe(const Duration(milliseconds: 42500));
        debugPlayerPushPositionForProbe(const Duration(seconds: 43));
        await tester.pump();
        expect(requested, [const Duration(seconds: 42), const Duration(seconds: 42)]);
        expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.playing);
        expect(find.textContaining('恢复播放位置失败'), findsNothing);
        expect(tester.takeException(), isNull);
        await _finishMounted[tester]!();
      },
    );
  }

  for (final partial in [false, true]) {
    testWidgets('unsupported resume preserves history beyond growing duration ($partial)', (tester) async {
      await _mount(tester);
      final seeks = <Duration>[];
      final saves = <Map<String, dynamic>>[];
      SourinCore.debugCallAsyncTransport = (command, args) async {
        if (command == 'save_progress') saves.add(Map.of(args!));
        return null;
      };
      expect(debugPlayerSetResumeReadForProbe((key) async => switch (key) {
        'seekable' => partial ? 'yes' : 'no',
        'partially-seekable' => partial ? 'yes' : 'no',
        'demuxer-cache-state' => '{"seekable-ranges":[{"start":0,"end":22}],"bof-cached":true,"eof-cached":false}',
        _ => throw StateError('Unexpected property $key'),
      }), isTrue);
      debugPlayerSetResumeSeekForProbe((target) async { seeks.add(target); });
      debugPlayerSetOpenForProbe((_, {required bool play}) async {
        debugPlayerPushDurationForProbe(const Duration(seconds: 23));
      });
      debugPlayerSetPendingSeekForProbe(const Duration(seconds: 300));
      await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
      await tester.pump();
      expect(seeks, isEmpty, reason: 'BUSINESS_RED_UNSEEKABLE: growing duration must not clamp300s to22s');
      expect(find.textContaining('当前视频暂不支持恢复到上次位置'), findsOneWidget);
      expect(find.text('正在恢复播放位置…'), findsNothing);
      expect(debugPlayerPendingSeekForProbe(), const Duration(seconds: 300));
      debugPlayerPushWidthForProbe(960);
      debugPlayerPushPositionForProbe(const Duration(seconds: 8));
      await tester.pump(const Duration(seconds: 6));
      expect(saves, isEmpty, reason: 'Rejected resume must not replace old history with beginning of stream');
      expect(find.textContaining('当前视频暂不支持恢复到上次位置'), findsOneWidget);
      await _finishMounted[tester]!();
      expect(saves, isEmpty, reason: 'Exit must also preserve original history');
    });
  }

  testWidgets('partial cache resume uses original target without duration clamping', (tester) async {
    await _mount(tester);
    final seeks = <Duration>[];
    debugPlayerSetResumeReadForProbe((key) async => switch (key) {
      'seekable' || 'partially-seekable' => 'yes',
      'demuxer-cache-state' => '{"seekable-ranges":[{"start":0,"end":300}]}',
      _ => throw StateError(key),
    });
    debugPlayerSetResumeSeekForProbe((target) async { seeks.add(target); });
    debugPlayerSetOpenForProbe((_, {required bool play}) async {
      debugPlayerPushDurationForProbe(const Duration(seconds: 23));
    });
    debugPlayerSetPendingSeekForProbe(const Duration(seconds: 120));
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    await tester.pump();
    expect(seeks, [const Duration(seconds: 120)]);
    debugPlayerPushWidthForProbe(960);
    debugPlayerPushPositionForProbe(const Duration(seconds: 120));
    debugPlayerPushPositionForProbe(const Duration(milliseconds: 120500));
    debugPlayerPushPositionForProbe(const Duration(seconds: 121));
    await tester.pump();
    expect(find.text('正在恢复播放位置…'), findsNothing);
    await _finishMounted[tester]!();
  });

  testWidgets('late rejected capability cannot fail a replacement open', (tester) async {
    await _mount(tester);
    final capability = Completer<String>();
    final seeks = <Duration>[];
    debugPlayerSetResumeReadForProbe((key) => capability.future);
    debugPlayerSetResumeSeekForProbe((target) async { seeks.add(target); });
    debugPlayerSetOpenForProbe((_, {required bool play}) async {
      debugPlayerPushDurationForProbe(const Duration(seconds: 600));
    });
    debugPlayerSetPendingSeekForProbe(const Duration(seconds: 300));
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    debugPlayerSetResumeReadForProbe((key) async => key=='seekable' ? 'yes' : 'no');
    debugPlayerSetPendingSeekForProbe(const Duration(seconds: 42));
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    capability.complete('no');
    await tester.pump();
    expect(seeks, [const Duration(seconds: 42)]);
    expect(find.textContaining('当前视频暂不支持恢复'), findsNothing);
    expect(debugPlayerAttemptSnapshotForProbe()!.phase, isNot(PlaybackAttemptPhase.failed));
    await _finishMounted[tester]!();
  });

  testWidgets('ordinary retry after rejected resume retains requested history', (tester) async {
    await _mount(tester);
    final seeks = <Duration>[];
    var permitted = false;
    debugPlayerSetResumeReadForProbe((key) async => switch (key) {
      'seekable' => permitted ? 'yes' : 'no',
      'partially-seekable' => 'no',
      _ => '{}',
    });
    debugPlayerSetResumeSeekForProbe((target) async { seeks.add(target); });
    debugPlayerSetOpenForProbe((_, {required bool play}) async {
      debugPlayerPushDurationForProbe(Duration(seconds: permitted ? 600 : 23));
    });
    debugPlayerSetPendingSeekForProbe(const Duration(seconds: 300));
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    await tester.pump();
    expect(seeks, isEmpty);
    debugPlayerPushPositionForProbe(const Duration(seconds: 8));
    permitted = true;
    SourinApi.debugResolveStreamFetcher = (_, __, {PlayRequest? req}) async => [
      const StreamCandidate(url: _url, kind: 'mp4'),
    ];
    await _Opening(debugPlayerLoadForProbe()).finish(tester);
    await tester.pump();
    expect(seeks, [const Duration(seconds: 300)]);
    expect(find.textContaining('当前视频暂不支持恢复'), findsNothing);
    await _finishMounted[tester]!();
  });

  testWidgets('timeout retry keeps original resume instead of native EOF echo', (tester) async {
    var now = Duration.zero;
    debugPlayerAttemptNowForProbe = () => now;
    await _mount(tester);
    final seeks = <Duration>[];
    final saves = <Map<String, dynamic>>[];
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'save_progress') saves.add(Map.of(args!));
      return null;
    };
    debugPlayerSetResumeReadForProbe((key) async => key == 'seekable' ? 'yes' : 'no');
    debugPlayerSetResumeSeekForProbe((target) async {
      seeks.add(target);
      debugPlayerPushPositionForProbe(target);
    });
    debugPlayerSetOpenForProbe((_, {required bool play}) async {
      debugPlayerPushDurationForProbe(const Duration(seconds: 600));
    });
    debugPlayerSetPendingSeekForProbe(const Duration(seconds: 300));
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    debugPlayerPushWidthForProbe(960);
    debugPlayerPushPositionForProbe(const Duration(seconds: 600));
    now = const Duration(seconds: 61);
    await tester.pump(const Duration(seconds: 1));
    expect(debugPlayerAttemptSnapshotForProbe()!.phase, PlaybackAttemptPhase.failed);
    debugPlayerPushBufferingForProbe(false);
    debugPlayerSetPlayingForProbe(true);
    for (var second = 0; second <= 5; second++) {
      debugPlayerPushPositionForProbe(Duration(seconds: second));
    }
    await debugPlayerSaveProgressForProbe();
    expect(saves, isEmpty, reason: '片头重新推进时仍须保护未确认的续播目标');
    final resolve = Completer<List<StreamCandidate>>();
    var resolving = false;
    SourinApi.debugResolveStreamFetcher = (_, __, {PlayRequest? req}) {
      resolving = true;
      return resolve.future;
    };
    final retry = _Opening(debugPlayerLoadForProbe());
    await _waitFor(tester, () => resolving, 'original retry resolving');
    await debugPlayerSaveProgressForProbe();
    expect(saves, isEmpty, reason: 'Retry metadata waiting must retain the same history guard');
    resolve.complete([const StreamCandidate(url: _url, kind: 'mp4')]);
    await retry.finish(tester);
    expect(seeks, [const Duration(seconds: 300), const Duration(seconds: 300)]);
    await _finishMounted[tester]!();
  });

  testWidgets('resume reads real data progress without drawing a false range', (
    tester,
  ) async {
    var now = Duration.zero;
    debugPlayerAttemptNowForProbe = () => now;
    await _mount(tester);
    expect(
      debugPlayerSetResumeSeekForProbe((target) async {
        debugPlayerPushPositionForProbe(target);
      }),
      isTrue,
    );
    expect(
      debugPlayerSetOpenForProbe((_, {required bool play}) async {
        debugPlayerPushDurationForProbe(const Duration(seconds: 300));
      }),
      isTrue,
    );
    expect(
      debugPlayerSetPendingSeekForProbe(const Duration(seconds: 120)),
      isTrue,
    );
    await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
    debugPlayerPushWidthForProbe(1920);
    debugPlayerPushBufferingForProbe(false);
    debugPlayerPushPositionForProbe(const Duration(seconds: 120));
    final dynamic state = tester.state(find.byType(PlayerPage));
    now = const Duration(seconds: 59);
    debugPlayerPushBufferRangeObservationForProbe(
      const Duration(seconds: 20),
      percent: 30,
      span: 0,
    );
    await tester.pump();
    expect(
      state.debugPlayerBufferedRangeForProbe(),
      isNull,
      reason: 'The range still fails the original position/span validation.',
    );
    expect(find.text('正在恢复播放位置…'), findsOneWidget);
    expect(find.textContaining('缓冲读数'), findsNothing);
    now = const Duration(seconds: 100);
    expect(debugPlayerCheckAttemptDeadlineForProbe(), isNull);
    now = const Duration(seconds: 119);
    expect(
      debugPlayerCheckAttemptDeadlineForProbe()?.phase,
      PlaybackAttemptPhase.buffering,
    );
    expect(tester.takeException(), isNull);
    await _finishMounted[tester]!();
  });

  testWidgets(
    'user seek removes resume waiting and retires its delayed request',
    (tester) async {
      await _mount(tester);
      final resumes = <Duration>[];
      final userSeeks = <Duration>[];
      expect(
        debugPlayerSetResumeSeekForProbe((target) async {
          resumes.add(target);
        }),
        isTrue,
      );
      expect(
        debugPlayerSetUserSeekForProbe((target) async {
          userSeeks.add(target);
        }),
        isTrue,
      );
      expect(
        debugPlayerSetOpenForProbe((_, {required bool play}) async {}),
        isTrue,
      );
      expect(
        debugPlayerSetPendingSeekForProbe(const Duration(seconds: 42)),
        isTrue,
      );
      await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
      debugPlayerPushWidthForProbe(1920);
      debugPlayerPushBufferingForProbe(false);
      await tester.pump();
      expect(find.text('正在恢复播放位置…'), findsOneWidget);
      expect(debugPlayerUserSeekForProbe(const Duration(seconds: 15)), isTrue);
      await tester.pump();
      expect(find.text('正在恢复播放位置…'), findsNothing);
      expect(userSeeks, [const Duration(seconds: 15)]);
      debugPlayerPushDurationForProbe(const Duration(seconds: 120));
      await tester.pump(const Duration(milliseconds: 250));
      expect(resumes, isEmpty);
      expect(debugPlayerPendingSeekForProbe(), isNull);
      expect(tester.takeException(), isNull);
      await _finishMounted[tester]!();
    },
  );
  testWidgets(
    'unsupported resume clears and resumes saving once playback passes rejected target',
    (tester) async {
      await _mount(tester);
      final seeks = <Duration>[];
      final saves = <Map<String, dynamic>>[];
      SourinCore.debugCallAsyncTransport = (command, args) async {
        if (command == 'save_progress') saves.add(Map.of(args!));
        return null;
      };
      expect(
        debugPlayerSetResumeReadForProbe((key) async => switch (key) {
          'seekable' => 'no',
          'partially-seekable' => 'no',
          _ => '{}',
        }),
        isTrue,
      );
      debugPlayerSetResumeSeekForProbe((target) async {
        seeks.add(target);
      });
      debugPlayerSetOpenForProbe((_, {required bool play}) async {
        debugPlayerPushDurationForProbe(const Duration(seconds: 600));
        debugPlayerPushWidthForProbe(960);
      });
      debugPlayerSetPendingSeekForProbe(const Duration(seconds: 23));
      await _Opening(debugPlayerStartPlaybackForProbe(_url)).finish(tester);
      debugPlayerPushBufferingForProbe(false);
      debugPlayerSetPlayingForProbe(true);
      await tester.pump();
      expect(seeks, isEmpty);
      expect(find.textContaining('当前视频暂不支持恢复到上次位置'), findsOneWidget);
      expect(
        debugPlayerAttemptSnapshotForProbe()!.phase,
        PlaybackAttemptPhase.failed,
      );

      // Playing up to and through 23s must still keep the banner and guard.
      for (var s = 20; s <= 23; s++) {
        debugPlayerPushPositionForProbe(Duration(seconds: s));
      }
      await tester.pump();
      await debugPlayerSaveProgressForProbe();
      expect(saves, isEmpty);
      expect(find.textContaining('当前视频暂不支持恢复到上次位置'), findsOneWidget);

      // Once continuous playback moves past 23s for 3s, the banner clears
      // and progress saving resumes without losing duration or native open.
      for (var s = 24; s <= 27; s++) {
        debugPlayerPushPositionForProbe(Duration(seconds: s));
      }
      await tester.pump();
      expect(find.textContaining('当前视频暂不支持恢复到上次位置'), findsNothing);
      expect(
        debugPlayerAttemptSnapshotForProbe()!.phase,
        PlaybackAttemptPhase.playing,
      );
      await debugPlayerSaveProgressForProbe(
        duration: const Duration(seconds: 600),
      );
      expect(saves, hasLength(1));
      expect(saves.single['position'], 27);
      expect(tester.takeException(), isNull);
      await _finishMounted[tester]!();
    },
  );

}

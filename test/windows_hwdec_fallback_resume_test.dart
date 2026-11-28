@Tags(['native-media'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/ui/player/playback_attempt_status.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/media_session.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';

const _episode = Episode(id: 'episode-1', title: 'Episode 1', index: 0);
const _target = Duration(seconds: 42);
const _duration = Duration(seconds: 180);

Future<MediaSession> _mountInactivePlayer(WidgetTester tester) async {
  await tester.binding.setSurfaceSize(const Size(1280, 800));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  addTearDown(() async {
    debugPlayerSetResumeSeekForProbe(null);
    await tester.pumpWidget(const SizedBox.shrink());
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(seconds: 3));
    }
  });
  await tester.pumpWidget(
    const MaterialApp(
      home: PlayerPage(
        provider: 'retry-fixture',
        id: 'series',
        title: 'Retry epoch fixture',
        episodes: [_episode],
        episodeIndex: 0,
        episodeId: 'episode-1',
      ),
    ),
  );
  await tester.pump();
  expect(debugPlayerSessionKeyForProbe(), 'retry-fixture:series');
  expect(debugPlayerLoadCallsForProbe(), 1);
  expect(debugPlayerStartPlaybackCallsForProbe(), 0);
  final state = tester.state(find.byType(PlayerPage));
  expect(state, isA<MediaSession>());
  final session = state as MediaSession;
  expect(session.currentEpisodeId, _episode.id);
  return session;
}

void main() {
  setUpAll(() {
    final native = File('build/windows/x64/libmpv/libmpv-2.dll');
    expect(native.existsSync(), isTrue, reason: 'Native fixture is required.');
    MediaKit.ensureInitialized(libmpv: native.absolute.path);
  });

  setUp(() {
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = true;
    SourinApi.debugResolveStreamFetcher = (_, __, {PlayRequest? req}) async =>
        [];
    SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
    SourinCore.debugCallAsyncTransport = (command, arguments) async {
      if (command == 'get_progress') return null;
      if (command == 'pan_cleanup_temp') return <String, dynamic>{};
      throw SourinCoreException('Unarmed fixture has no data', 'other');
    };
  });

  tearDown(() {
    RemoteBridge.instance.stop();
    debugPlayerSetResumeSeekForProbe(null);
    debugPlayerSkipOpenForProbe = false;
    debugPlayerAttemptNowForProbe = null;
    SourinApi.debugResolveStreamFetcher = null;
    SourinApi.debugSkipMarkerFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
  });

  testWidgets('hardware probe failure preserves the original resume attempt', (
    tester,
  ) async {
    await _mountInactivePlayer(tester);
    final seeks = <Duration>[];
    debugPlayerSetResumeSeekForProbe((target) async => seeks.add(target));
    final waiter = debugPlayerStartResumeWaitForProbe(_target);
    final original = debugPlayerAttemptSnapshotForProbe()!;
    try {
      debugPlayerInjectStreamErrorForProbe(
        'Failed to allocate AVHWDeviceContext.',
      );
      expect(debugPlayerAttemptSnapshotForProbe()!.phase, original.phase);
      expect(debugPlayerAttemptSnapshotForProbe()!.token, original.token);
      debugPlayerPushDurationForProbe(_duration);
      await tester.pump(const Duration(milliseconds: 250));
      expect(await waiter, isTrue);
      expect(seeks, [_target]);
      expect(debugPlayerPendingSeekForProbe(), isNull);
    } finally {
      debugPlayerPushDurationForProbe(_duration);
      await tester.pump(const Duration(milliseconds: 250));
      await waiter;
    }
  });

  testWidgets(
    'repeated hardware warnings do not extend the first-frame deadline',
    (tester) async {
      await _mountInactivePlayer(tester);
      var now = Duration.zero;
      debugPlayerAttemptNowForProbe = () => now;
      final waiter = debugPlayerStartResumeWaitForProbe(_target);
      try {
        for (final second in [1, 20, 40, 59]) {
          now = Duration(seconds: second);
          debugPlayerInjectStreamErrorForProbe(
            'Failed to allocate AVHWDeviceContext.',
          );
        }
        now = const Duration(seconds: 60);
        expect(
          debugPlayerCheckAttemptDeadlineForProbe()?.phase,
          PlaybackAttemptPhase.firstFrame,
        );
      } finally {
        debugPlayerPushDurationForProbe(_duration);
        await tester.pump(const Duration(milliseconds: 250));
        await waiter;
      }
    },
  );

  testWidgets('a real media failure still cancels the resume waiter', (
    tester,
  ) async {
    await _mountInactivePlayer(tester);
    final seeks = <Duration>[];
    debugPlayerSetResumeSeekForProbe((target) async => seeks.add(target));
    final waiter = debugPlayerStartResumeWaitForProbe(_target);
    debugPlayerInjectStreamErrorForProbe(
      'Failed to open media: HTTP 403 Forbidden',
    );
    expect(
      debugPlayerAttemptSnapshotForProbe()!.phase,
      PlaybackAttemptPhase.failed,
    );
    debugPlayerPushDurationForProbe(_duration);
    await tester.pump(const Duration(milliseconds: 250));
    await waiter;
    expect(seeks, isEmpty);
  });

  testWidgets('hardware warning cannot revive an already failed attempt', (
    tester,
  ) async {
    await _mountInactivePlayer(tester);
    final waiter = debugPlayerStartResumeWaitForProbe(_target);
    debugPlayerInjectStreamErrorForProbe('Failed to open media');
    final failed = debugPlayerAttemptSnapshotForProbe()!;
    debugPlayerInjectStreamErrorForProbe(
      'Failed to allocate AVHWDeviceContext.',
    );
    expect(
      debugPlayerAttemptSnapshotForProbe()!.phase,
      PlaybackAttemptPhase.failed,
    );
    expect(debugPlayerAttemptSnapshotForProbe()!.token, failed.token);
    debugPlayerPushDurationForProbe(_duration);
    await tester.pump(const Duration(milliseconds: 250));
    await waiter;
  });
}

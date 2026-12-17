@Tags(['native-media'])
library;

import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';

Future<void> _waitForFixtureError(WidgetTester tester) async {
  final elapsed = Stopwatch()..start();
  while (debugPlayerErrorForProbe() == null &&
      elapsed.elapsed < const Duration(seconds: 5)) {
    await tester.runAsync(() => Future<void>(() {}));
    await tester.pump();
  }
  expect(debugPlayerErrorForProbe(), isNotNull);
}

void main() {
  setUpAll(() {
    final dll = File(Platform.environment['SOURIN_TEST_LIBMPV'] ??
        'build/windows/x64/libmpv/libmpv-2.dll');
    if (dll.existsSync()) {
      MediaKit.ensureInitialized(libmpv: dll.absolute.path);
    }
  });
  setUp(() => RemoteBridge.instance.stop());
  tearDown(() => RemoteBridge.instance.stop());

  for (final (platform, tv, viaKey) in [
    (TargetPlatform.android, false, false),
    (TargetPlatform.android, false, true),
    (TargetPlatform.android, true, false),
    (TargetPlatform.iOS, false, false),
  ]) {
    testWidgets('failed line ${viaKey ? "goBack key" : "system back"}: $platform tv=$tv', (t) async {
      final navigator = GlobalKey<NavigatorState>();
      await t.pumpWidget(MaterialApp(
        navigatorKey: navigator,
        home: const SizedBox.shrink(),
      ));
      final route = MaterialPageRoute<bool>(
        builder: (_) => PlayerPage(
          provider: 'fixture',
          id: 'film',
          title: '故障线路返回',
          sourceCode: 'original',
          episodeId: 'ep1',
          isTv: tv,
          isTouchOnly: !tv,
        ),
      );
      navigator.currentState!.push<bool>(route);
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      await _waitForFixtureError(t);
      expect(debugPlayerMarkFirstFrameForProbe(), isTrue);
      await t.pump();
      expect(route.popDisposition, RoutePopDisposition.pop);
      await t.runAsync(() => debugPlayerResolveAndPlayForProbe(
        provider: 'fixture',
        id: 'film',
        episodeId: 'ep1',
        sourceCode: 'broken',
      ));
      await t.pump();
      expect(debugPlayerErrorForProbe(), isNotNull);
      if (platform == TargetPlatform.android && !tv) {
        expect(route.popDisposition, RoutePopDisposition.doNotPop);
        final failedAttempt = debugPlayerAttemptSnapshotForProbe()!.token;
        if (viaKey) {
          await t.sendKeyEvent(
            LogicalKeyboardKey.goBack,
            physicalKey: PhysicalKeyboardKey.escape,
          );
        } else {
          await t.binding.handlePopRoute();
        }
        expect(route.isCurrent, isTrue);
        final recovery = debugPlayerAttemptSnapshotForProbe()!.token;
        expect(recovery, greaterThan(failedAttempt));
        await t.binding.handlePopRoute();
        await _waitForFixtureError(t);
        await t.pump();
        expect(debugPlayerAttemptSnapshotForProbe()!.token, recovery);
        expect(route.isCurrent, isTrue);
        expect(debugPlayerErrorForProbe(), isNotNull);
        expect(route.popDisposition, RoutePopDisposition.pop);
      }
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.byType(PlayerPage), findsNothing);
      await t.pump(const Duration(seconds: 10));
    }, variant: TargetPlatformVariant.only(platform));
  }

  testWidgets('direct disposal reports snapshot exactly once without pop', (t) async {
    final events = <String>[];
    await t.pumpWidget(MaterialApp(
      home: PlayerPage(
        provider: 'fixture',
        id: 'live-dispose-only',
        title: '直播直接销毁夹具',
        liveChannelId: 'fixture-channel',
        onLivePlaybackExit: (_) => events.add('snapshot'),
        isTv: false,
        isTouchOnly: false,
      ),
    ));
    await t.pump();
    expect(find.byType(PlayerPage), findsOneWidget);
    expect(events, isEmpty);

    // Replace the entire tree, without active exit or any Navigator pop.
    await t.pumpWidget(const SizedBox.shrink());
    expect(find.byType(PlayerPage), findsNothing);
    expect(events, ['snapshot'],
        reason: 'Direct disposal must report through the fallback.');
    for (var i = 0; i < 60; i++) {
      await t.pump(const Duration(seconds: 3));
    }
    expect(events, ['snapshot'],
        reason: 'Disposal and later cleanup must report exactly once.');
  });

  for (final systemBack in [false, true]) {
    testWidgets('${systemBack ? "system back" : "active exit"} reports snapshot before route future', (t) async {
      final navigator = GlobalKey<NavigatorState>();
      final events = <String>[];
      await t.pumpWidget(MaterialApp(
        navigatorKey: navigator,
        home: const SizedBox.shrink(),
      ));
      final route = navigator.currentState!.push<bool>(MaterialPageRoute<bool>(
        builder: (_) => PlayerPage(
          provider: 'fixture',
          id: 'live-exit-order',
          title: '直播返回顺序夹具',
          liveChannelId: 'fixture-channel',
          onLivePlaybackExit: (_) => events.add('snapshot'),
          isTv: false,
          isTouchOnly: false,
        ),
      ));
      route.then((_) => events.add('route-future'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      if (systemBack) {
        await t.binding.handlePopRoute();
      } else {
        expect(debugPlayerBackForProbe(), isTrue);
      }
      await t.pump();
      debugPrint('EXIT_ORDER systemBack=$systemBack events=$events '
          'canPop=${navigator.currentState!.canPop()} '
          'playerWidgets=${find.byType(PlayerPage).evaluate().length}');
      expect(events, ['snapshot', 'route-future'],
          reason: 'Snapshot must precede route completion, not wait for dispose.');
      await t.pump(const Duration(milliseconds: 350));
      for (var i = 0; i < 60; i++) {
        await t.pump(const Duration(seconds: 3));
      }
      expect(events.where((e) => e == 'snapshot'), hasLength(1),
          reason: 'dispose fallback must not report twice.');
    });
  }
}

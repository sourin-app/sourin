@Tags(['native-media'])
library;

import 'dart:io';

import 'package:flutter/services.dart' show MissingPluginException;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart' show Video;
import 'package:sourin_spike/core/app_log.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';

void main() {
  setUpAll(() {
    final path = File(Platform.environment['SOURIN_TEST_LIBMPV'] ??
        'build/windows/x64/libmpv/libmpv-2.dll');
    MediaKit.ensureInitialized(libmpv: path.existsSync() ? path.absolute.path : null);
  });

  testWidgets('直播全屏首帧前逐条打开，耗尽后可换线、切台并重新取址', (tester) async {
    final seen = <String>{};
    final server = (await tester.runAsync(() async {
      final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      http.listen((request) async {
        seen.add(request.uri.path);
        request.response.statusCode = HttpStatus.serviceUnavailable;
        await request.response.close();
      });
      return http;
    }))!;
    addTearDown(() async {
      await server.close(force: true);
      RemoteBridge.instance.stop();
    });
    const provider = 'fixture';
    const id = 'channel';
    final lines = [
      for (var i = 1; i <= 3; i++)
        StreamCandidate(
          url: 'http://127.0.0.1:${server.port}/live-$i.mp4?ticket=fixture-$i',
          label: '测试线路$i',
          kind: 'mp4',
        ),
    ];
    Future<void> waitUntil(bool Function() condition) async {
      final clock = Stopwatch()..start();
      while (!condition() && clock.elapsed < const Duration(seconds: 30)) {
        await tester.runAsync(() => Future<void>(() {}));
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(condition(), isTrue);
    }

    Future<void> closePanel() async {
      await tester.tapAt(const Offset(10, 10));
      await waitUntil(() => debugPlayerAnySheetOpen() == false);
      await tester.pumpAndSettle();
    }

    await tester.binding.setSurfaceSize(const Size(900, 430));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    // Listen before media_kit_video's post-frame texture request can fail.
    var textureResolved = false;
    tester.binding.addPostFrameCallback((_) {
      final video = tester.widget<Video>(find.byType(Video));
      video.controller.platform.future.then<void>(
        (_) => textureResolved = true,
        onError: (Object error) {
          expect(error, isA<MissingPluginException>());
          expect(error.toString(), contains('VideoOutputManager.Create'));
          expect(error.toString(), contains('com.alexmercerind/media_kit_video'));
          textureResolved = true;
        },
      );
    });
    await tester.pumpWidget(MaterialApp(
      home: PlayerPage(
        provider: provider,
        id: id,
        title: '测试直播',
        liveChannelId: id,
        onLiveChannels: () => (
          channels: const [LiveChannel(id: id, name: '测试频道')],
          index: 0,
        ),
      ),
    ));
    await waitUntil(() => textureResolved && debugPlayerErrorForProbe() != null);
    expect(debugPlayerSetStreamsForProbe(lines), isTrue);
    final before = SourinApi.debugLiveStreamGen(provider, id);
    final open = debugPlayerStartPlaybackForProbe(lines.first.url, kind: 'mp4');
    await waitUntil(() => debugPlayerErrorForProbe() != null);
    expect(await open, isTrue);
    expect(seen.toList(), ['/live-1.mp4', '/live-2.mp4', '/live-3.mp4']);
    expect(debugPlayerStartPlaybackCallsForProbe(), 3);
    expect(SourinApi.debugLiveStreamGen(provider, id), before + 1);
    expect(AppLog.exportText(), isNot(contains('/live-')));
    expect(AppLog.exportText(), isNot(contains('ticket=fixture')));
    expect(find.text('换源').hitTestable(), findsNothing);
    expect(find.text('所有直播').hitTestable(), findsOneWidget);
    await tester.tap(find.text('线路').hitTestable());
    await waitUntil(() => debugPlayerAnySheetOpen() == true);
    await tester.pumpAndSettle();
    expect(debugPlayerAnySheetOpen(), isTrue);
    expect(find.text('线路 / 清晰度'), findsOneWidget);
    expect(find.textContaining('测试线路2').hitTestable(), findsOneWidget);
    await closePanel();
    await tester.tap(find.text('所有直播').hitTestable());
    await waitUntil(() => debugPlayerAnySheetOpen() == true);
    await tester.pumpAndSettle();
    expect(find.text('测试频道').hitTestable(), findsOneWidget);
    await closePanel();
    final loads = debugPlayerLoadCallsForProbe()!;
    await tester.tap(find.text('重试').hitTestable());
    await waitUntil(() => debugPlayerLoadCallsForProbe() == loads + 1);
    expect(SourinApi.debugLiveStreamGen(provider, id), before + 2);
    expect(debugPlayerStreamUrlsForProbe(), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    RemoteBridge.instance.stop();
    await tester.pump(const Duration(seconds: 10));
  });
}

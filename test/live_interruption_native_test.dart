@Tags(['native-media'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/app_player.dart';
import 'package:sourin_spike/ui/widgets/live_embedded_player.dart';

import 'support/live_selection_fixture.dart';

String _digest(File file) =>
    sha256.convert(file.readAsBytesSync()).toString().toUpperCase();

Future<void> _observe(
  WidgetTester tester,
  bool Function() observed,
  String label,
) async {
  final elapsed = Stopwatch()..start();
  while (!observed()) {
    if (elapsed.elapsed > const Duration(seconds: 18)) fail(label);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
  }
}

void main() {
  testWidgets('real mpv fails over, reports interruption, and reopens on retry', (
    tester,
  ) async {
    final directory = Directory(Platform.environment['SOURIN_LIVE_TEST_DIR']!);
    final dll = File(Platform.environment['SOURIN_PLAYBACK_TEST_DLL']!);
    final initial = File('${directory.path}/interrupt.ts');
    final recovery = File('${directory.path}/recovery.ts');
    final reportFile = File(Platform.environment['SOURIN_LIVE_TEST_REPORT']!);
    final report = <String, Object?>{
      'passed': false,
      'fullWindow': false,
      'hostAudio': false,
      'libmpvSHA256': _digest(dll),
      'fixtureSHA256': [_digest(initial), _digest(recovery)],
    };
    expect(
      report['libmpvSHA256'],
      'D5F0694B08C124E785D858D00082F3E3B158DD9138BFC48C0382BF1EB443A5FC',
    );
    expect(reportFile.existsSync(), isFalse);

    final transfers = <Map<String, Object?>>[];
    report['httpRequests'] = transfers;
    var recover = false;
    HttpServer? server;
    AppPlayer? player;
    final scene = LiveSelectionScene();
    try {
      final port = (await tester.runAsync(() async {
        final endpoint = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server = endpoint;
        endpoint.listen((request) async {
          final asset = recover ? recovery : initial;
          transfers.add({
            'method': request.method,
            'path': request.uri.path,
            'asset': recover ? 'recovery' : 'interrupt',
          });
          if (request.uri.path != '/live.ts') {
            request.response.statusCode = HttpStatus.notFound;
            await request.response.close();
            return;
          }
          request.response.headers.contentType = ContentType('video', 'mp2t');
          request.response.headers.set('accept-ranges', 'none');
          if (request.method == 'GET') {
            await request.response.addStream(asset.openRead());
          }
          await request.response.close();
        });
        return endpoint.port;
      }))!;
      final url = 'http://127.0.0.1:$port/live.ts';
      final unavailable = 'http://127.0.0.1:$port/unavailable.ts';
      final stream = [
        {'url': url, 'kind': 'unknown', 'label': 'Loopback stream'},
      ];
      final first = scene.holdStream(selectionProvider, selectionA);
      await scene.mount(tester, initialStreamHeld: true);
      await scene.complete(tester, first, [
        {'url': unavailable, 'kind': 'unknown', 'label': 'Missing stream'},
        ...stream,
      ]);
      expect(scene.streamUrl(tester), unavailable);

      final embed = tester.state<LiveEmbeddedPlayerState>(
        find.byType(LiveEmbeddedPlayer),
      );
      final native = (await tester.runAsync(() async {
        MediaKit.ensureInitialized(libmpv: dll.path);
        final playback = AppPlayer(
          configuration: const PlayerConfiguration(
            vo: 'null',
            muted: true,
            protocolWhitelist: ['http', 'https', 'tcp', 'tls', 'file'],
          ),
        );
        player = playback;
        final backend = playback.platform as NativePlayer;
        await backend.setProperty('ao', 'null');
        await backend.setProperty('vid', 'auto');
        embed.attachPlayerForTest(playback, observeErrors: true);
        await embed.retry();
        return backend;
      }))!;

      await _observe(
        tester,
        () => player!.state.position.inMilliseconds > 400,
        'The backup stream did not advance after the first line returned 404',
      );
      expect(scene.streamUrl(tester), url);
      expect(scene.streamRequests, hasLength(1));
      expect(
        transfers.map((row) => row['path']).toList(),
        containsAllInOrder(['/unavailable.ts', '/live.ts']),
      );
      report['startupFailover'] = true;
      report['beforeInterruptMs'] = player!.state.position.inMilliseconds;
      await _observe(
        tester,
        () => find.text('直播线路已中断').evaluate().isNotEmpty,
        'The live page did not show the completion message',
      );
      expect(player!.state.completed, isTrue);
      expect(
        await tester.runAsync(() => native.getProperty('eof-reached')),
        'yes',
      );
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('正在加载直播画面…'), findsNothing);
      report['eofPositionMs'] = player!.state.position.inMilliseconds;
      report['interruptionMessage'] = true;

      recover = true;
      final refreshed = scene.holdStream(selectionProvider, selectionA);
      await tester.tap(find.text('重试'));
      await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 1));
      await scene.drain(tester);
      await scene.complete(tester, refreshed, stream);
      await _observe(
        tester,
        () => transfers.any(
          (row) => row['method'] == 'GET' && row['asset'] == 'recovery',
        ),
        'The native player did not open the refreshed URL',
      );
      await _observe(
        tester,
        () =>
            !player!.state.completed &&
            player!.state.position.inMilliseconds > 1500,
        'The refreshed stream did not resume playback',
      );
      expect(scene.streamRequests, hasLength(2));
      expect(scene.streamUrl(tester), url);
      expect(find.text('直播线路已中断'), findsNothing);
      expect(find.text('重试'), findsNothing);
      report['sourceRequests'] = scene.streamRequests.length;
      report['sameAddress'] = true;
      report['recoveredPositionMs'] = player!.state.position.inMilliseconds;
      report['playbackPassed'] = true;
    } catch (error) {
      report['failure'] = error.toString();
      rethrow;
    } finally {
      try {
        // Start native disposal in a real async zone so its delayed callbacks
        // can still run while the test waits for cleanup.
        await tester.runAsync(() async {
          await server?.close(force: true);
          final playback = player;
          if (playback == null) return;
          await playback.dispose().timeout(const Duration(seconds: 10));
          report['nativeDisposed'] =
              (playback.platform as NativePlayer).disposed;
          await Future<void>.delayed(const Duration(seconds: 6));
        });
        await scene.finish(tester);
        // Retry starts in the widget clock. Drain media_kit's delayed playlist
        // cleanup there as well before the framework checks for pending timers.
        await tester.pump(const Duration(seconds: 6));
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        report['passed'] =
            report['playbackPassed'] == true &&
            report['nativeDisposed'] == true;
      } finally {
        reportFile.writeAsStringSync(
          const JsonEncoder.withIndent('  ').convert(report),
        );
      }
    }
  }, timeout: const Timeout(Duration(seconds: 70)));
}

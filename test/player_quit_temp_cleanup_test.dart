@Tags(['native-media'])
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/app_log.dart';
import 'package:sourin_spike/core/app_player.dart';
import 'package:sourin_spike/core/app_tray.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';

Future<void> _advance(WidgetTester tester, int count) async {
  for (var i = 0; i < count; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  testWidgets(
    'quit closes the core after departed and active players release',
    (tester) async {
      MediaKit.ensureInitialized(
        libmpv: File('build/windows/x64/libmpv/libmpv-2.dll').absolute.path,
      );
      final directory = Directory.systemTemp.createTempSync('quit-cleanup-');
      final requests = <String>[];
      final gates = [Completer<void>(), Completer<void>()];
      final owners = [Object(), Object()];
      final released = <int>[];
      for (final i in [0, 1]) {
        AppPlayer.lifecycle.register(owners[i], () {
          released.add(i);
          return gates[i].future;
        });
      }
      final windows = <String>[];
      var videoOutputs = 0;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const videoChannel = MethodChannel('com.alexmercerind/media_kit_video');
      // No actual window/texture is available in flutter_tester. A zero-size
      // adapter completes controller creation without claiming a rendered frame.
      messenger.setMockMethodCallHandler(videoChannel, (call) async {
        if (call.method == 'VideoOutputManager.Create') {
          final replied = Completer<void>();
          messenger.handlePlatformMessage(
            videoChannel.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('VideoOutput.Resize', {
                'handle': int.parse(
                  (call.arguments as Map)['handle'] as String,
                ),
                'id': 19001 + videoOutputs++,
                'rect': const {'left': 0, 'top': 0, 'width': 0, 'height': 0},
              }),
            ),
            (_) => replied.complete(),
          );
          await replied.future;
        } else if (call.method != 'VideoOutputManager.Dispose' &&
            call.method != 'VideoOutputManager.SetSize') {
          throw StateError('Unexpected video adapter call: ${call.method}');
        }
        return null;
      });
      messenger.setMockMethodCallHandler(
        const MethodChannel('window_manager'),
        (call) async {
          windows.add(call.method);
          return null;
        },
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel('tray_manager'),
        (_) async => null,
      );
      AppLog.debugSetEnabled(false);
      RemoteBridge.instance.stop();
      debugPlayerSkipOpenForProbe = true;
      SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
      SourinCore.debugCallAsyncTransport = (command, args) async {
        if (command == 'resolve_stream') {
          requests.add(args!['id'] as String);
          return [];
        }
        throw SourinCoreException('isolated test has no remote data', 'other');
      };
      Future<void>? quitting;
      var exited = false;
      try {
        await tester.runAsync(() async {
          UiPrefs.debugResetForTest();
          await UiPrefs.load(directory.path);
        });
        await tester.binding.setSurfaceSize(const Size(1280, 800));
        for (final work in ['departed', 'active']) {
          await tester.pumpWidget(
            MaterialApp(
              home: PlayerPage(
                key: ValueKey(work),
                provider: 'cleanup-fixture',
                id: work,
                title: work,
              ),
            ),
          );
          final expectedOutputs = work == 'departed' ? 1 : 2;
          for (
            var wait = 0;
            videoOutputs < expectedOutputs && wait < 150;
            wait++
          ) {
            await _advance(tester, 1);
          }
          expect(videoOutputs, expectedOutputs);
          await _advance(tester, 8);
          if (work == 'departed') {
            unawaited(AppPlayer.lifecycle.dispose(owners.first));
            await tester.pumpWidget(const SizedBox.shrink());
            await _advance(tester, 8);
            expect(released, [0]);
            expect(windows, isNot(contains('close')));
          }
        }
        expect(requests, ['departed', 'active']);
        quitting = AppTray.instance.quitNow().then((_) => exited = true);
        await _advance(tester, 15);
        expect(released, [0, 1]);
        expect(exited, isFalse);
        expect(windows, isNot(contains('close')));
        gates.last.complete();
        await _advance(tester, 15);
        expect(exited, isFalse);
        expect(windows, isNot(contains('close')));
        gates.first.complete();
        await _advance(tester, 30);
        expect(exited, isTrue, reason: 'Disposal must not trap the app.');
        expect(windows, contains('close'));
        await tester.pumpWidget(const SizedBox.shrink());
        await _advance(tester, 10);
        expect(released, [0, 1]);
        expect(tester.takeException(), isNull);
      } finally {
        for (final gate in gates) {
          if (!gate.isCompleted) gate.complete();
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await _advance(tester, 40);
        if (quitting != null) await quitting;
        await tester.runAsync(UiPrefs.flush);
        await tester.binding.setSurfaceSize(null);
        RemoteBridge.instance.stop();
        debugPlayerSkipOpenForProbe = false;
        SourinApi.debugSkipMarkerFetcher = null;
        SourinCore.debugCallAsyncTransport = null;
        messenger.setMockMethodCallHandler(
          const MethodChannel('window_manager'),
          null,
        );
        messenger.setMockMethodCallHandler(
          const MethodChannel('tray_manager'),
          null,
        );
        messenger.setMockMethodCallHandler(videoChannel, null);
        AppLog.debugClear();
        AppLog.debugSetEnabled(true);
        directory.deleteSync(recursive: true);
      }
    },
  );
}

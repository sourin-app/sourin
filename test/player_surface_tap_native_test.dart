@Tags(['native-media'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/player_gestures.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';

void main() {
  setUpAll(() {
    final dll = File(Platform.environment['SOURIN_TEST_LIBMPV'] ??
        'build/windows/x64/libmpv/libmpv-2.dll');
    MediaKit.ensureInitialized(libmpv: dll.existsSync() ? dll.absolute.path : null);
  });
  setUp(() {
    UiPrefs.debugResetForTest();
    RemoteBridge.instance.stop();
  });
  tearDown(() {
    UiPrefs.debugResetForTest();
    RemoteBridge.instance.stop();
  });

  for (final mode in TouchPauseGesture.values) {
    for (final seek in [true, false]) {
      testWidgets('触摸画面 ${mode.label}，双击快进 $seek', (t) async {
        if (mode == TouchPauseGesture.singleTap) {
          PlayerGestures.setTouchPauseGesture(mode);
        }
        PlayerGestures.setDoubleTapEnabled(seek);
        await t.pumpWidget(const MaterialApp(
          home: PlayerPage(
            provider: 'fixture',
            id: 'film',
            title: '触摸手势',
            sourceCode: 'original',
            episodeId: 'ep1',
            isTv: false,
            isTouchOnly: true,
          ),
        ));
        final elapsed = Stopwatch()..start();
        while (debugPlayerErrorForProbe() == null &&
            elapsed.elapsed < const Duration(seconds: 5)) {
          await t.runAsync(() => Future<void>(() {}));
          await t.pump();
        }
        expect(debugPlayerErrorForProbe(), isNotNull);
        expect(debugPlayerMarkFirstFrameForProbe(), isTrue);
        await t.pump();
        final center = t.getCenter(find.byType(TouchVideoGestures));
        final doublePause = mode == TouchPauseGesture.doubleTap;
        expect(debugPlayerOwnGestureState(),
            contains('doubleTap=${seek || doublePause}'));
        expect(debugPlayerControlsVisible(), isTrue);
        expect(debugPlayerTogglePlayCalls(), 0);
        await t.tapAt(center);
        if (seek || doublePause) {
          await t.pump(const Duration(milliseconds: 350));
        }
        expect(debugPlayerTogglePlayCalls(), doublePause ? 0 : 1);
        expect(debugPlayerControlsVisible(), !doublePause);
        if (doublePause) {
          await t.tapAt(center);
          await t.pump(const Duration(milliseconds: 350));
          expect(debugPlayerControlsVisible(), isTrue);
          expect(debugPlayerTogglePlayCalls(), 0);
        }
        if (seek || doublePause) {
          await t.tapAt(center);
          await t.pump(const Duration(milliseconds: 80));
          await t.tapAt(center);
          await t.pump(const Duration(milliseconds: 350));
          expect(debugPlayerTogglePlayCalls(), 1);
        }
        await t.pumpWidget(const SizedBox.shrink());
        await t.pump(const Duration(seconds: 10));
      }, variant: const TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.iOS,
      }));
    }
  }
}

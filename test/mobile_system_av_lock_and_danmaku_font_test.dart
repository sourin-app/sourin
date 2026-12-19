import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/system_av.dart';
import 'package:sourin_spike/ui/player/player_bottom_bar.dart';
import 'package:sourin_spike/ui/player/player_popover.dart';
import 'package:sourin_spike/ui/player_page.dart' show TouchVideoGestures;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemAv.channel, null);
  });

  group('SystemAv channel', () {
    test('未注册原生通道时静默回退且不抛异常', () async {
      expect(await SystemAv.getBrightness(), isNull);
      expect(await SystemAv.setBrightness(0.5), isFalse);
      await SystemAv.resetBrightness();
      expect(await SystemAv.getVolume(), isNull);
      expect(await SystemAv.setVolume(0.5), isFalse);
    });

    test('原生通道可用时正确读写并夹取 0..1 范围', () async {
      double brightness = 0.6;
      double volume = 0.4;
      var resetCount = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemAv.channel, (call) async {
        switch (call.method) {
          case 'getBrightness':
            return brightness;
          case 'setBrightness':
            brightness = (call.arguments as Map)['value'] as double;
            return true;
          case 'resetBrightness':
            resetCount++;
            return true;
          case 'getVolume':
            return volume;
          case 'setVolume':
            volume = (call.arguments as Map)['value'] as double;
            return true;
        }
        return null;
      });

      expect(await SystemAv.getBrightness(), closeTo(0.6, 1e-6));
      expect(await SystemAv.setBrightness(1.5), isTrue);
      expect(brightness, closeTo(1.0, 1e-6));
      expect(await SystemAv.setBrightness(-0.3), isTrue);
      expect(brightness, closeTo(0.0, 1e-6));
      await SystemAv.resetBrightness();
      expect(resetCount, 1);

      expect(await SystemAv.getVolume(), closeTo(0.4, 1e-6));
      expect(await SystemAv.setVolume(0.75), isTrue);
      expect(volume, closeTo(0.75, 1e-6));
    });
  });

  group('TouchVideoGestures system AV integration', () {
    testWidgets('左滑调系统亮度无假黑屏遮罩，右滑调系统音量实时生效', (t) async {
      final setBrightnessCalls = <double>[];
      final setVolumeCalls = <double>[];
      final fallbackVolumes = <double>[];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemAv.channel, (call) async {
        switch (call.method) {
          case 'getBrightness':
            return 0.8;
          case 'setBrightness':
            setBrightnessCalls.add((call.arguments as Map)['value'] as double);
            return true;
          case 'getVolume':
            return 0.5;
          case 'setVolume':
            setVolumeCalls.add((call.arguments as Map)['value'] as double);
            return true;
        }
        return null;
      });

      await t.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: SizedBox(
            width: 400,
            height: 200,
            child: TouchVideoGestures(
              enabled: true,
              canSeek: true,
              longPressEnabled: false,
              volume: 30,
              zoom: 100,
              onSeek: (_) {},
              onVolume: fallbackVolumes.add,
              onZoom: (_, {required save}) {},
              onLongPressStart: (_) {},
              onLongPressEnd: () {},
              onMultiTouchStart: () {},
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ));

      final center = t.getCenter(find.byType(TouchVideoGestures));
      final left = center - const Offset(100, 0);
      final right = center + const Offset(100, 0);

      final brightDrag = await t.startGesture(left);
      await t.pump();
      await brightDrag.moveBy(const Offset(0, 60)); // -30% from 80% => 50%
      await t.pump();
      expect(find.text('亮度 50%'), findsOneWidget);
      expect(find.byType(ColoredBox), findsNothing);
      expect(setBrightnessCalls, isNotEmpty);
      expect(setBrightnessCalls.last, closeTo(0.5, 0.02));
      await brightDrag.up();
      await t.pump(const Duration(milliseconds: 50));

      final volDrag = await t.startGesture(right);
      await t.pump();
      await volDrag.moveBy(const Offset(0, -60)); // +30% from 50% => 80%
      await t.pump();
      expect(find.text('音量 80%'), findsOneWidget);
      expect(setVolumeCalls, isNotEmpty);
      expect(setVolumeCalls.last, closeTo(0.8, 0.02));
      await volDrag.up();
      await t.pump(const Duration(milliseconds: 50));
      expect(fallbackVolumes, isEmpty);
    });
  });

  group('DanmakuConfig fontScaleMin', () {
    test('支持下调至 40%（0.4）并正确夹取下限', () {
      expect(DanmakuConfig.fontScaleMin, 0.4);
      DanmakuConfig.setFontScale(0.4);
      expect(DanmakuConfig.fontScale, closeTo(0.4, 1e-6));
      DanmakuConfig.setFontScale(0.2);
      expect(DanmakuConfig.fontScale, closeTo(0.4, 1e-6));
    });
  });

  group('PlayerBottomBar touch lock button', () {
    testWidgets('仅在触屏模式且提供 onLockControls 时显示锁屏按钮', (t) async {
      var locked = 0;
      final pos = ValueNotifier<Duration>(Duration.zero);
      final pop = PopoverController();
      addTearDown(() {
        pos.dispose();
        pop.dispose();
      });

      Widget buildBar({required bool touchOnly}) => MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              PlayerBottomBar(
              touchOnly: touchOnly,
              controller: pop,
              playing: true,
              positionListenable: pos,
              duration: const Duration(minutes: 10),
              isLive: false,
              rate: 1.0,
              volume: 50,
              muted: false,
              fullscreen: true,
              onTogglePlay: () {},
              onSeek: (_) {},
              onVolume: (_) {},
              onToggleMute: () {},
              onRate: (_) {},
              onToggleFullscreen: () {},
              hasEpisodes: false,
              onEpisodes: () {},
              showEpisodeNav: false,
              hasNext: false,
              onNext: () {},
              more: const PlayerMoreMenuData(groups: []),
              onLockControls: touchOnly ? () => locked++ : null,
            ),
            ],
          ),
        ),
      );

      await t.pumpWidget(buildBar(touchOnly: true));
      final lockBtn = find.byKey(PlayerBottomBar.lockControlsKey);
      expect(lockBtn, findsOneWidget);
      await t.tap(lockBtn);
      await t.pump();
      expect(locked, 1);

      await t.pumpWidget(buildBar(touchOnly: false));
      expect(find.byKey(PlayerBottomBar.lockControlsKey), findsNothing);
    });
  });
}

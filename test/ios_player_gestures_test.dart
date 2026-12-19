import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/player_gestures.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/player_page.dart'
    show TouchPlayerDoubleTap, TouchVideoGestures;
import 'package:sourin_spike/ui/settings/touch_gestures_page.dart';

void main() {
  const phones = TargetPlatformVariant({
    TargetPlatform.android,
    TargetPlatform.iOS,
  });
  setUp(UiPrefs.debugResetForTest);
  tearDown(UiPrefs.debugResetForTest);

  testWidgets('触摸手势页可独立设置单击暂停与双击快进', (t) async {
    Device.overrideKind(DeviceKind.touchOnly);
    addTearDown(() => Device.overrideKind(null));
    await t.pumpWidget(const MaterialApp(home: TouchGesturesSettingsPage()));
    expect(find.textContaining('双击画面中央'), findsOneWidget);
    await t.tap(find.text('单击暂停'));
    await t.pump();
    expect(PlayerGestures.touchPauseGesture, TouchPauseGesture.singleTap);
    expect(PlayerGestures.doubleTapEnabled, isTrue);
    expect(find.textContaining('单击画面播放或暂停'), findsOneWidget);
    await t.tap(find.text('双击暂停'));
    await t.pump();
    expect(PlayerGestures.touchPauseGesture, TouchPauseGesture.doubleTap);
  }, variant: phones);

  testWidgets(
    '第二指在长按开始后加入时取消长按并继续缩放',
    (t) async {
      final zooms = <(double, bool)>[];
      var holds = 0;
      var pinchCancels = 0;
      var toggles = 0;
      await t.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: SizedBox(
            width: 800,
            height: 450,
            child: GestureDetector(
              onTap: () => toggles++,
              onDoubleTap: () => toggles++,
              child: TouchVideoGestures(
                enabled: true,
                canSeek: true,
                longPressEnabled: true,
                volume: 50,
                zoom: 100,
                onSeek: (_) => fail('双指误触跳转'),
                onVolume: (_) => fail('双指误触音量'),
                onZoom: (value, {required save}) => zooms.add((value, save)),
                onLongPressStart: (_) => holds++,
                onLongPressEnd: () => holds--,
                onMultiTouchStart: () {
                  holds = 0;
                  pinchCancels++;
                },
                child: const SizedBox.expand(),
              ),
            ),
          ),
        ),
      ));
      final center = t.getCenter(find.byType(TouchVideoGestures));
      final first = await t.startGesture(center - const Offset(80, 0), pointer: 31);
      await t.pump(const Duration(milliseconds: 600));
      expect(holds, 1);
      final second = await t.startGesture(center + const Offset(80, 0), pointer: 32);
      await first.moveBy(const Offset(-40, 0));
      await second.moveBy(const Offset(40, 0));
      await t.pump();
      expect(zooms.last, (150.0, false));
      expect(holds, 0);
      expect(pinchCancels, 1);
      await second.up();
      await first.up();
      await t.pump(const Duration(milliseconds: 350));
      expect(zooms.where((item) => item.$2), [(150.0, true)]);
      expect(toggles, 0);
      expect(find.text('缩放 150%'), findsNothing);
      zooms.clear();
      final a = await t.startGesture(center - const Offset(20, 0), pointer: 33);
      final b = await t.startGesture(center + const Offset(20, 0), pointer: 34);
      await t.pump(const Duration(milliseconds: 600));
      expect(holds, 0);
      await a.moveBy(const Offset(-10, 0));
      await b.moveBy(const Offset(10, 0));
      await t.pump();
      expect(find.text('缩放 150%'), findsOneWidget);
      await a.up();
      await b.up();
      await t.pump(const Duration(milliseconds: 350));
      expect(toggles, 0);
      expect(zooms.where((item) => item.$2), [(150.0, true)]);
      final hold = await t.startGesture(center);
      await t.pump(const Duration(milliseconds: 600));
      await hold.moveBy(const Offset(-110, 0));
      await hold.up();
      await t.longPressAt(center);
      await t.pump(const Duration(milliseconds: 350));
      expect(toggles, 0);
      expect(holds, 0);
      await t.tapAt(center);
      await t.pump(const Duration(milliseconds: 350));
      expect(toggles, 1);
      final drag = await t.startGesture(center - const Offset(140, 0));
      await drag.moveBy(const Offset(60, 0));
      await t.pump();
      final extra = await t.startGesture(center + const Offset(80, 0));
      await drag.moveBy(const Offset(-40, 0));
      await extra.moveBy(const Offset(40, 0));
      await t.pump();
      expect(find.text('缩放 150%'), findsOneWidget);
      await extra.up();
      await drag.moveBy(const Offset(-80, 0));
      await drag.up();
      await t.pump(const Duration(milliseconds: 350));
      expect(zooms.where((item) => item.$2), [(150.0, true), (150.0, true)]);
      expect(toggles, 1);
    },
    variant: phones,
  );

  testWidgets(
    '画面拖动只在松手跳转，左侧亮度与右侧应用音量分离',
    (t) async {
      const systemAvChannel = MethodChannel('sourin/system_av');
      final brightnessCalls = <double>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(systemAvChannel, (call) async {
        switch (call.method) {
          case 'getBrightness':
            return 1.0;
          case 'setBrightness':
            final v = (call.arguments as Map)['value'] as num;
            brightnessCalls.add(v.toDouble());
            return true;
          case 'resetBrightness':
            return true;
          case 'getVolume':
            return null;
          case 'setVolume':
            return false;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(systemAvChannel, null);
      });
      final seeks = <int>[];
      final volumes = <double>[];
      final zooms = <(double, bool)>[];
      var doubleTaps = 0;
      var holds = 0;
      var endedHolds = 0;
      var endedByDisabledWidget = 0;
      PlayerGestures.setDoubleTapSeconds(15);
      Future<void> mount({
        bool enabled = true,
        bool canSeek = true,
        bool longPressEnabled = true,
      }) =>
          t.pumpWidget(Directionality(
            textDirection: TextDirection.ltr,
            child: Center(
              child: SizedBox(
                width: 402,
                height: 226,
                child: GestureDetector(
                  onDoubleTap: () => doubleTaps++,
                  child: TouchVideoGestures(
                    enabled: enabled,
                    canSeek: canSeek,
                    longPressEnabled: longPressEnabled,
                    volume: 60,
                    zoom: 100,
                    onSeek: seeks.add,
                    onVolume: volumes.add,
                    onZoom: (value, {required save}) => zooms.add((value, save)),
                    onLongPressStart: (_) => holds++,
                    onLongPressEnd: () {
                      if (!enabled || !longPressEnabled) endedByDisabledWidget++;
                      endedHolds++;
                    },
                    onMultiTouchStart: () => holds = 0,
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
            ),
          ));
      await mount();
      final center = t.getCenter(find.byType(TouchVideoGestures));
      final left = center - const Offset(100, 0);
      final right = center + const Offset(100, 0);
      final drag = await t.startGesture(left);
      await drag.moveBy(const Offset(201, 5));
      await t.pump();
      expect(find.text('快进 75s'), findsOneWidget);
      expect(seeks, isEmpty);
      await drag.up();
      await t.pump();
      expect(seeks, [75]);
      await t.dragFrom(right, const Offset(-201, 0));
      expect(seeks, [75, -75]);
      final dim = await t.startGesture(left);
      await dim.moveBy(const Offset(0, 113));
      await t.pump();
      expect(find.text('亮度 50%'), findsOneWidget);
      await dim.up();
      await t.pump();
      expect(find.byType(ColoredBox), findsNothing);
      expect(brightnessCalls, isNotEmpty);
      expect(brightnessCalls.last, closeTo(0.5, 0.02));
      expect(volumes, isEmpty);
      final volume = await t.startGesture(right);
      await volume.moveBy(const Offset(0, -113));
      await t.pump();
      expect(find.text('音量 100%'), findsOneWidget);
      expect(volumes, isEmpty);
      await volume.up();
      expect(volumes, [100]);
      final cancelled = await t.startGesture(right);
      await cancelled.moveBy(const Offset(5, 90));
      await cancelled.cancel();
      expect(volumes, [100]);
      final a = await t.startGesture(left, pointer: 21);
      final b = await t.startGesture(right, pointer: 22);
      await a.moveBy(const Offset(-50, 0));
      await b.moveBy(const Offset(50, 0));
      await t.pump();
      expect(zooms.last, (150.0, false));
      await b.up();
      await a.moveBy(const Offset(70, 0));
      await a.up();
      await t.pump();
      expect(zooms.where((e) => e.$2), [(150.0, true)]);
      await t.tapAt(center);
      await t.pump(const Duration(milliseconds: 80));
      await t.tapAt(center);
      await t.pump(const Duration(milliseconds: 350));
      await t.longPressAt(right);
      expect(doubleTaps, 1);
      expect(holds, 1);
      expect(endedHolds, 1);
      for (final disableAll in [true, false]) {
        await mount();
        final hold = await t.startGesture(right);
        await t.pump(const Duration(milliseconds: 600));
        final active = holds;
        expect(active, endedHolds + 1);
        await mount(enabled: !disableAll, longPressEnabled: disableAll);
        expect(endedHolds, active);
        await hold.up();
        expect(endedHolds, active);
      }
      expect(endedByDisabledWidget, 2);
      await mount();
      final interrupted = await t.startGesture(right);
      await t.pump(const Duration(milliseconds: 600));
      await interrupted.cancel();
      expect(endedHolds, 4);
      final listener = t.widget<Listener>(find.descendant(
        of: find.byType(TouchVideoGestures),
        matching: find.byType(Listener),
      ).first);
      listener.onPointerCancel!(const PointerCancelEvent(pointer: 998));
      listener.onPointerUp!(const PointerUpEvent(pointer: 999));
      await t.longPressAt(right);
      expect(holds, 5);
      expect(endedHolds, 5);
      await mount(longPressEnabled: false);
      final disabledHold = await t.startGesture(right);
      await t.pump(const Duration(milliseconds: 600));
      expect(holds, 5);
      await disabledHold.up();
      await mount(canSeek: false);
      await t.dragFrom(left, const Offset(160, 0));
      await mount(enabled: false);
      await t.dragFrom(left, const Offset(160, 0));
      await t.dragFrom(right, const Offset(0, 100));
      await t.pump(const Duration(milliseconds: 350));
      expect(seeks, [75, -75]);
      expect(volumes, [100]);
    },
    variant: phones,
  );

  testWidgets(
    '触屏双击按播放器实际宽度分三区并采用配置步长',
    (t) async {
      PlayerGestures.setDoubleTapEnabled(true);
      PlayerGestures.setDoubleTapSeconds(15);
      final action = TouchPlayerDoubleTap();
      final seeks = <int>[];
      var toggles = 0;
      final key = GlobalKey();
      final surface = Center(
        child: GestureDetector(
          key: key,
          behavior: HitTestBehavior.opaque,
          onDoubleTapDown: (d) => action.down(
            d.localPosition,
            key.currentContext!.size!.width,
          ),
          onDoubleTapCancel: action.cancel,
          onDoubleTap: () => action.confirm(
            toggle: () => toggles++,
            seek: seeks.add,
          ),
          child: SizedBox(
            width: 402,
            height: 226,
            child: TouchVideoGestures(
              enabled: true,
              canSeek: true,
              longPressEnabled: true,
              volume: 60,
              zoom: 100,
              onSeek: seeks.add,
              onVolume: (_) => fail('横滑触发音量'),
              onZoom: (_, {required save}) => fail('横滑触发缩放'),
              onLongPressStart: (_) => fail('横滑触发长按'),
              onLongPressEnd: () => fail('横滑触发长按结束'),
              onMultiTouchStart: () => fail('单指触发双指缩放'),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      );
      await t.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: surface,
      ));
      final origin = t.getTopLeft(find.byKey(key));
      Future<void> twice(double x) async {
        final point = origin + Offset(x, 100);
        await t.tapAt(point);
        await t.pump(const Duration(milliseconds: 80));
        await t.tapAt(point);
        await t.pump(const Duration(milliseconds: 350));
      }

      await twice(133);
      expect(seeks, [-15]);
      await twice(134);
      await twice(201);
      await twice(267);
      expect(toggles, 3);
      expect(seeks, [-15]);
      await twice(268);
      expect(seeks, [-15, 15]);
      final left = origin + const Offset(80, 100);
      await t.tapAt(left);
      await t.pump(const Duration(milliseconds: 80));
      final drag = await t.startGesture(left);
      expect(seeks, [-15, 15]);
      await drag.moveBy(const Offset(201, 0));
      await t.pump();
      expect(find.text('快进 75s'), findsOneWidget);
      expect(seeks, [-15, 15]);
      await drag.up();
      await t.pump(const Duration(milliseconds: 350));
      expect(toggles, 3);
      expect(seeks, [-15, 15, 75]);
      PlayerGestures.setDoubleTapEnabled(false);
      await twice(201);
      await twice(340);
      expect(toggles, 5);
      expect(seeks, [-15, 15, 75]);
      PlayerGestures.setTouchPauseGesture(TouchPauseGesture.singleTap);
      await twice(50);
      await twice(201);
      expect(toggles, 5);
      expect(seeks, [-15, 15, 75]);
      PlayerGestures.setDoubleTapEnabled(true);
      await twice(50);
      await twice(201);
      await twice(340);
      expect(toggles, 5);
      expect(seeks, [-15, 15, 75, -15, 15]);
    },
    variant: phones,
  );

  test('cancelled or already consumed gestures cannot act twice', () {
    final action = TouchPlayerDoubleTap();
    final seeks = <int>[];
    void confirm() => action.confirm(toggle: () => fail('toggle'), seek: seeks.add);
    action.down(const Offset(20, 20), 402);
    action.cancel();
    confirm();
    expect(seeks, isEmpty);
    action.down(const Offset(20, 20), 402);
    confirm();
    confirm();
    expect(seeks, [-PlayerGestures.defaultDoubleTapSeconds]);
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/player_gestures.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/player_page.dart' show IosPlayerDoubleTap;

void main() {
  setUp(UiPrefs.debugResetForTest);
  tearDown(UiPrefs.debugResetForTest);

  testWidgets(
    'iOS double tap uses thirds of the local video surface and configured step',
    (t) async {
      PlayerGestures.setDoubleTapEnabled(true);
      PlayerGestures.setDoubleTapSeconds(15);
      final action = IosPlayerDoubleTap();
      final seeks = <int>[];
      var toggles = 0;
      final key = GlobalKey();
      await t.pumpWidget(Center(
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
          child: const SizedBox(width: 402, height: 226),
        ),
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
      final center = origin + const Offset(201, 100);
      await t.tapAt(center);
      await t.pump(const Duration(milliseconds: 80));
      final drag = await t.startGesture(center);
      await drag.moveBy(const Offset(100, 0));
      await drag.up();
      await t.pump(const Duration(milliseconds: 350));
      expect(toggles, 3);
      expect(seeks, [-15, 15]);
      PlayerGestures.setDoubleTapEnabled(false);
      await twice(201);
      await twice(340);
      expect(toggles, 3);
      expect(seeks, [-15, 15]);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  test('cancelled or already consumed gestures cannot act twice', () {
    final action = IosPlayerDoubleTap();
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

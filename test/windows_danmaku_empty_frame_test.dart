import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/widgets/danmaku_overlay.dart';

void main() {
  setUp(() => UiPrefs.debugResetForTest(<String, String>{}));
  tearDown(() => UiPrefs.debugResetForTest(<String, String>{}));

  for (final playing in [false, true]) {
    testWidgets('empty comments clear painted pixels while playing=$playing', (
      tester,
    ) async {
      final frame = GlobalKey();
      const comments = [
        DanmakuComment(
          cid: 1,
          time: 0,
          text: 'Removed feed',
          mode: DanmakuMode.top,
        ),
      ];
      Future<void> show(List<DanmakuComment> values) => tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: SizedBox(
              width: 320,
              height: 180,
              child: RepaintBoundary(
                key: frame,
                child: ColoredBox(
                  color: const Color(0xff000000),
                  child: DanmakuOverlay(
                    aspect: 16 / 9,
                    comments: values,
                    position: const Duration(seconds: 1),
                    playing: playing,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      Future<int> paintedPixels() async {
        final boundary = frame.currentContext!.findRenderObject()!
            as RenderRepaintBoundary;
        final image = await boundary.toImage();
        try {
          final bytes = (await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!;
          var count = 0;
          for (var i = 0; i < bytes.lengthInBytes; i += 4) {
            if (bytes.getUint8(i) != 0 ||
                bytes.getUint8(i + 1) != 0 ||
                bytes.getUint8(i + 2) != 0) {
              count++;
            }
          }
          return count;
        } finally {
          image.dispose();
        }
      }

      await show(comments);
      final originalState = tester.state(find.byType(DanmakuOverlay));
      expect(await tester.runAsync(paintedPixels), greaterThan(0));
      await show(const []);
      expect(tester.state(find.byType(DanmakuOverlay)), same(originalState));
      expect(await tester.runAsync(paintedPixels), 0,
          reason: 'Removing the last feed must clear its pixels immediately');
      await tester.pump(const Duration(milliseconds: 200));
      expect(await tester.runAsync(paintedPixels), 0);
      await show(comments);
      expect(await tester.runAsync(paintedPixels), greaterThan(0),
          reason: 'Binding again must rebuild a visible layout');
      await tester.pumpWidget(const SizedBox());
    });
  }
}

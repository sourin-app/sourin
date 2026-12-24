import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/ui/widgets/window_frame.dart';

void main() {
  for (final ratio in [1.0, 1.25, 1.5, 1.75, 2.0]) {
    testWidgets('原生圆角在 $ratio 倍缩放下不重复裁剪，区域回退绘制一个物理像素',
        (tester) async {
      const content = SizedBox.expand(key: ValueKey('content'));
      Future<BoxDecoration> render(bool region, bool filled) async {
        await tester.pumpWidget(MediaQuery(
          data: MediaQueryData(devicePixelRatio: ratio),
          child: NativeWindowSurface(
            region: region,
            fullscreen: filled,
            child: content,
          ),
        ));
        expect(find.byType(ClipRRect), findsNothing);
        expect(find.byType(ColoredBox), findsNothing);
        final box = tester.widget<DecoratedBox>(find.byType(DecoratedBox));
        expect(box.position, DecorationPosition.foreground);
        return box.decoration as BoxDecoration;
      }

      expect((await render(false, false)).border, isNull);
      final child = find.byWidget(content);
      final element = tester.element(child);
      final size = tester.getSize(child);
      final outline = (await render(true, false)).border! as Border;
      expect(outline.isUniform, isTrue);
      expect(outline.top.width * ratio, closeTo(1, 1e-9));
      expect(outline.top.color.a, closeTo(0.35, 1e-6));
      expect(tester.getSize(child), size);
      expect((await render(true, true)).border, isNull);
      expect((await render(false, true)).border, isNull);
      expect(tester.element(child), same(element));
    });
  }
}

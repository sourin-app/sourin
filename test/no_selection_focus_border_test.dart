import 'package:flutter/material.dart' as material;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

Widget _host(Widget child, {Brightness brightness = Brightness.dark}) {
  final theme = brightness == Brightness.dark
      ? miuix.MiuixThemeData.dark()
      : miuix.MiuixThemeData.light();
  return miuix.MiuixTheme(
    data: theme,
    child: material.MaterialApp(
      theme: material.ThemeData(brightness: brightness),
      home: material.Scaffold(body: Center(child: child)),
    ),
  );
}

bool _hasPrimaryBorder(WidgetTester tester, Color primary) {
  for (final box in tester.renderObjectList<RenderDecoratedBox>(
    find.byType(DecoratedBox),
  )) {
    final d = box.decoration;
    if (d is BoxDecoration && d.border is Border) {
      final b = d.border! as Border;
      for (final side in [b.top, b.right, b.bottom, b.left]) {
        if (side.style != BorderStyle.none &&
            side.width > 0 &&
            side.color.toARGB32() == primary.toARGB32()) {
          return true;
        }
      }
    } else if (d is ShapeDecoration) {
      final shape = d.shape;
      BorderSide? side;
      if (shape is OutlinedBorder) {
        side = shape.side;
      }
      if (side != null &&
          side.style != BorderStyle.none &&
          side.width > 0 &&
          side.color.toARGB32() == primary.toARGB32()) {
        return true;
      }
    }
  }
  return false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets(
      '选中与聚焦控件均不绘制主色蓝色外框 ($brightness)',
      (tester) async {
        final prevStrategy = FocusManager.instance.highlightStrategy;
        FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.alwaysTraditional;
        addTearDown(
          () => FocusManager.instance.highlightStrategy = prevStrategy,
        );

        final btnFocus = FocusNode();
        final fieldFocus = FocusNode();
        final controller = TextEditingController();
        addTearDown(btnFocus.dispose);
        addTearDown(fieldFocus.dispose);
        addTearDown(controller.dispose);

        var selectedTab = 0;
        var selectedSeg = 1;

        await tester.pumpWidget(
          _host(
            StatefulBuilder(
              builder: (context, setState) => Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  miuix.MiuixGlassTabRow(
                    tabs: const ['综合', '电影', '剧集'],
                    selectedIndex: selectedTab,
                    onSelect: (i) => setState(() => selectedTab = i),
                  ),
                  const SizedBox(height: 12),
                  miuix.MiuixGlassSegmentedTabRow(
                    tabs: const ['正序', '倒序'],
                    selectedIndex: selectedSeg,
                    onSelect: (i) => setState(() => selectedSeg = i),
                  ),
                  const SizedBox(height: 12),
                  ui.FilledButton(
                    focusNode: btnFocus,
                    onPressed: () {},
                    child: const Text('确认'),
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: 240,
                    child: ui.TextField(
                      controller: controller,
                      focusNode: fieldFocus,
                      decoration: const InputDecoration(hintText: '搜索'),
                    ),
                  ),
                ],
              ),
            ),
            brightness: brightness,
          ),
        );
        await tester.pumpAndSettle();

        final primary = miuix.MiuixTheme.of(
          tester.element(find.byType(miuix.MiuixGlassTabRow)),
        ).colors.primary;

        // 初始选中态无主色边框
        expect(_hasPrimaryBorder(tester, primary), isFalse);

        // 切换分段项并验证无主色边框
        await tester.tap(find.text('电影'));
        await tester.pumpAndSettle();
        expect(selectedTab, 1);
        expect(_hasPrimaryBorder(tester, primary), isFalse);

        // 聚焦按钮（键盘高亮模式）并验证无主色边框
        btnFocus.requestFocus();
        await tester.pumpAndSettle();
        expect(btnFocus.hasPrimaryFocus, isTrue);
        expect(_hasPrimaryBorder(tester, primary), isFalse);

        // 聚焦输入框并验证无主色边框
        fieldFocus.requestFocus();
        await tester.pumpAndSettle();
        expect(fieldFocus.hasFocus, isTrue);
        expect(_hasPrimaryBorder(tester, primary), isFalse);

        // 键盘 Tab 导航仍正常
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(_hasPrimaryBorder(tester, primary), isFalse);
      },
    );
  }
}

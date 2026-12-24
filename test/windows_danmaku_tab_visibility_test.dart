import 'dart:ui' as pixels;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/widgets/danmaku_settings_dialog.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/page_transition.dart';

import 'support/miuix_dialog_host.dart';

const _state = DanmakuSettingsState(
  enabled: true,
  appId: '',
  appSecret: '',
  fontScale: 1,
  opacity: 1,
  speed: 1,
  area: 1,
);

Widget _dialog({VoidCallback? onReload}) => DanmakuSettingsDialog(
  state: _state,
  fill: false,
  onSetEnabled: (_) {},
  onSetFontScale: (_) {},
  onSetOpacity: (_) {},
  onSetSpeed: (_) {},
  onSetArea: (_) {},
  onReload: onReload ?? () {},
  onClose: () {},
);

Future<List<int>> _contentPixels(WidgetTester tester, GlobalKey frame) async {
  final boundary =
      frame.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final area = tester.getRect(
    find.byKey(const ValueKey('danmaku-settings-scroll')),
  );
  final local = area.shift(-boundary.localToGlobal(Offset.zero)).deflate(8);
  final image = await boundary.toImage();
  try {
    final bytes = (await image.toByteData(
      format: pixels.ImageByteFormat.rawRgba,
    ))!;
    final values = <int>[];
    for (var y = local.top.ceil(); y < local.bottom.floor(); y++) {
      for (var x = local.left.ceil(); x < local.right.floor(); x++) {
        values.add(bytes.getUint32((y * image.width + x) * 4));
      }
    }
    return values;
  } finally {
    image.dispose();
  }
}

void main() {
  late PageTransitionStyle oldStyle;
  setUp(() {
    oldStyle = PageTransitionStyleStore.current.value;
    PageTransitionStyleStore.current.value = PageTransitionStyle.fade;
    UiPrefs.debugResetForTest();
  });
  tearDown(() {
    PageTransitionStyleStore.current.value = oldStyle;
    UiPrefs.debugResetForTest();
  });

  testWidgets('advanced service editors expose distinct accessible names', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      await pumpMiuixDialog(tester, _dialog());
      await tester.tap(find.text('高级'));
      await tester.pumpAndSettle();
      for (final label in ['弹幕服务地址', '弹幕服务 Token']) {
        expect(find.bySemanticsLabel(label), findsOneWidget);
      }
    } finally {
      semantics.dispose();
    }
  });

  for (final brightness in Brightness.values) {
    testWidgets('tab content never paints an empty frame in $brightness', (
      tester,
    ) async {
      final frame = GlobalKey();
      await pumpMiuixDialog(
        tester,
        RepaintBoundary(key: frame, child: _dialog()),
        brightness: brightness,
      );
      for (final tab in ['高级', '弹幕来源', '显示', '高级']) {
        await tester.tap(find.text(tab).first);
        await tester.pump();
        final first = await tester.runAsync(
          () => _contentPixels(tester, frame),
        );
        expect(
          first!.toSet().length,
          greaterThan(20),
          reason: '$tab must paint its contents on the first switch frame',
        );
        await tester.pump(const Duration(milliseconds: 16));
        final next = await tester.runAsync(() => _contentPixels(tester, frame));
        expect(next!.toSet().length, greaterThan(20));
      }
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  for (final systemPreference in [false, true]) {
    testWidgets('reduced tab motion is immediate: system=$systemPreference', (
      tester,
    ) async {
      final frame = GlobalKey();
      if (!systemPreference) {
        PageTransitionStyleStore.current.value = PageTransitionStyle.none;
      }
      await pumpMiuixDialog(
        tester,
        Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(disableAnimations: systemPreference),
            child: RepaintBoundary(key: frame, child: _dialog()),
          ),
        ),
      );
      await tester.tap(find.text('高级'));
      await tester.pump();
      final first = await tester.runAsync(() => _contentPixels(tester, frame));
      await tester.pump(const Duration(milliseconds: 250));
      final settled = await tester.runAsync(
        () => _contentPixels(tester, frame),
      );
      expect(first!.toSet().length, greaterThan(20));
      expect(first, orderedEquals(settled!));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'quick tab changes keep an unsaved endpoint and scroll without reload',
    (tester) async {
      var reloads = 0;
      await pumpMiuixDialog(tester, _dialog(onReload: () => reloads++));
      await tester.tap(find.text('高级'));
      await tester.pumpAndSettle();
      final field = find.byWidgetPredicate(
        (w) => w is ui.TextField && w.decoration?.labelText == '服务地址',
      );
      final input = find.descendant(
        of: field,
        matching: find.byType(EditableText),
      );
      await tester.ensureVisible(input);
      await tester.enterText(input, 'http://127.0.0.1:55273/unsaved');
      await tester.pumpAndSettle();
      final editor = tester.widget<EditableText>(input).controller;
      final scroll = find.byKey(
        const ValueKey('danmaku-settings-scroll-advanced'),
      );
      final offset = tester
          .widget<SingleChildScrollView>(scroll)
          .controller!
          .offset;
      expect(offset, greaterThan(0));
      for (final tab in ['显示', '弹幕来源', '高级']) {
        await tester.tap(find.text(tab).first);
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pumpAndSettle();
      expect(tester.widget<EditableText>(input).controller, same(editor));
      expect(editor.text, 'http://127.0.0.1:55273/unsaved');
      expect(
        tester.widget<SingleChildScrollView>(scroll).controller!.offset,
        closeTo(offset, 1),
      );
      expect(UiPrefs.get('dsh.danmaku.endpoint'), isNull);
      expect(reloads, 0);
      expect(tester.takeException(), isNull);
    },
  );
}

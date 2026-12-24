import 'dart:ui' as semantics_ui;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart' as sdk;
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/ui/theme/miuix_palette.dart';
import 'package:sourin_spike/ui/theme/miuix_framework_bridge.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/settings_kit.dart';

Widget host(Widget child, {Brightness brightness = Brightness.light}) =>
    MaterialApp(
      theme: ThemeData(brightness: brightness),
      home: miuix.MiuixTheme(
        data: miuixThemeData(brightness),
        child: Scaffold(
          body: Center(child: SizedBox(width: 320, child: child)),
        ),
      ),
    );

void main() {
  testWidgets('无边框输入保留光标，错误边框优先于无边框配置', (t) async {
    for (final decoration in const [
      InputDecoration(border: InputBorder.none),
      InputDecoration(focusedBorder: InputBorder.none),
      InputDecoration(border: InputBorder.none, errorText: '输入有误'),
    ]) {
      await t.pumpWidget(host(ui.TextField(decoration: decoration)));
      await t.tap(find.byType(EditableText));
      await t.pumpAndSettle();
      final finder = find.byType(miuix.MiuixTextField);
      final field = t.widget<miuix.MiuixTextField>(finder);
      expect(field.colors!.borderColor, decoration.errorText == null
          ? Colors.transparent
          : Theme.of(t.element(find.byType(ui.TextField))).colorScheme.error);
      expect(t.widget<EditableText>(find.byType(EditableText)).cursorColor.a,
          greaterThan(0));
    }
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets(
      'Tab paints a visible focus border on a filled text button in $brightness',
      (tester) async {
        const captureKey = ValueKey('focus-border');
        final focus = FocusNode();
        addTearDown(focus.dispose);
        await tester.pumpWidget(
          host(
            Center(
              child: RepaintBoundary(
                key: captureKey,
                child: ui.TextButton(
                  focusNode: focus,
                  onPressed: () {},
                  child: const Text('更多'),
                ),
              ),
            ),
            brightness: brightness,
          ),
        );

        final capture = find.byKey(captureKey);
        final boundary = tester.renderObject<RenderRepaintBoundary>(capture);
        final primary = miuix.MiuixTheme.of(tester.element(capture))
            .colors
            .primary
            .toARGB32();

        Future<int?> leftEdge() => tester.runAsync(() async {
          final image = await boundary.toImage();
          try {
            final pixels = (await image.toByteData(
              format: semantics_ui.ImageByteFormat.rawStraightRgba,
            ))!;
            final offset = (image.height ~/ 2 * image.width + 1) * 4;
            final rgba = pixels.getUint32(offset);
            return ((rgba & 0xff) << 24) | (rgba >> 8);
          } finally {
            image.dispose();
          }
        });

        final before = await leftEdge();
        expect(before, isNot(primary));
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(focus.hasPrimaryFocus, isTrue);
        final after = await leftEdge();
        // 聚焦态使用柔和前景高亮，不绘制蓝色主色边框
        expect(after, isNot(primary));
        expect(after, isNot(before));
      },
    );
  }

  for (final selected in [false, true]) {
    for (final enabled in [false, true]) {
      testWidgets(
        'list row exposes selected=$selected and enabled=$enabled on its named action',
        (tester) async {
          final semantics = tester.ensureSemantics();
          try {
            var current = selected;
            var calls = 0;
            late StateSetter update;
            await tester.pumpWidget(
              host(
                StatefulBuilder(
                  builder: (_, setState) {
                    update = setState;
                    // The player's stream and live drawers use this same public
                    // adapter, with composed titles, subtitles and selected state.
                    // This test covers the adapter, without loading native media.
                    return ui.ListTile(
                      dense: true,
                      selected: current,
                      enabled: enabled,
                      title: const Row(
                        children: [Text('线路甲'), SizedBox(width: 8), Text('高清')],
                      ),
                      subtitle: const Text('来源说明'),
                      onTap: () => calls++,
                    );
                  },
                ),
              ),
            );
            await tester.pumpAndSettle();

            SemanticsNode expectRow(bool value) {
              final root = tester
                  .binding
                  .renderViews
                  .single
                  .owner!
                  .semanticsOwner!
                  .rootSemanticsNode!;
              final nodes = <SemanticsNode>[];
              bool visit(SemanticsNode node) {
                if (!node.isMergedIntoParent) nodes.add(node);
                node.visitChildren(visit);
                return true;
              }

              visit(root);
              final named = nodes.where(
                (node) => node.getSemanticsData().label.contains('线路甲'),
              );
              expect(named, hasLength(1), reason: root.toStringDeep());
              final node = named.single;
              final data = node.getSemanticsData();
              expect(data.label, contains('高清'));
              expect(data.label, contains('来源说明'));
              expect(
                data.flagsCollection.isSelected,
                value
                    ? semantics_ui.Tristate.isTrue
                    : semantics_ui.Tristate.isFalse,
                reason: root.toStringDeep(),
              );
              expect(
                data.flagsCollection.isEnabled,
                enabled
                    ? semantics_ui.Tristate.isTrue
                    : semantics_ui.Tristate.isFalse,
              );
              expect(data.hasAction(semantics_ui.SemanticsAction.tap), enabled);
              final actions = nodes.where(
                (node) => node.getSemanticsData().hasAction(
                  semantics_ui.SemanticsAction.tap,
                ),
              );
              expect(
                actions.map((node) => node.id),
                enabled ? [node.id] : <int>[],
              );
              return node;
            }

            final node = expectRow(selected);
            if (enabled) {
              node.owner!.performAction(
                node.id,
                semantics_ui.SemanticsAction.tap,
              );
              await tester.pump();
              expect(calls, 1);
            } else {
              await tester.tap(find.text('线路甲'));
              expect(calls, 0);
            }
            update(() => current = !current);
            await tester.pump();
            expectRow(!selected);
            expect(calls, enabled ? 1 : 0);
            expect(tester.takeException(), isNull);
          } finally {
            await tester.pumpWidget(const SizedBox.shrink());
            semantics.dispose();
          }
        },
      );
    }
  }

  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets(
      'list typography and disabled colors follow Miuix in $brightness',
      (tester) async {
        addTearDown(() => Device.overrideKind(null));
        for (final (kind, expectedTitleSize, expectedSummarySize) in const [
          (DeviceKind.touchOnly, 17.0, 14.0),
          (DeviceKind.desktop, 14.5, 12.5),
        ]) {
          Device.overrideKind(kind);
          var activations = 0;
          await tester.pumpWidget(
            host(
              DefaultTextStyle(
                style: const TextStyle(fontSize: 11, color: Colors.red),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ui.ListTile(
                      title: const Text('可用标题'),
                      subtitle: const Text('可用说明'),
                      leading: const Text('1'),
                      onTap: () => activations++,
                    ),
                    ui.ListTile(
                      title: const Text('禁用标题'),
                      subtitle: const Text('禁用说明'),
                      leading: const Text('2'),
                      enabled: false,
                      onTap: () => activations++,
                    ),
                    const ui.ListTile(
                      title: Text(
                        '定制标题',
                        style: TextStyle(fontSize: 20, color: Colors.green),
                      ),
                    ),
                  ],
                ),
              ),
              brightness: brightness,
            ),
          );
          await tester.pumpAndSettle();
          TextStyle rendered(String text) =>
              tester.renderObject<RenderParagraph>(find.text(text)).text.style!;
          expect(find.byType(miuix.MiuixBasicComponent), findsNWidgets(3));
          expect(rendered('可用标题').fontSize, expectedTitleSize);
          expect(rendered('可用标题').fontWeight, FontWeight.w500);
          expect(rendered('可用说明').fontSize, expectedSummarySize);
          expect(rendered('禁用标题').fontSize, expectedTitleSize);
          expect(rendered('可用标题').color, isNot(Colors.red));
          expect(rendered('禁用标题').color, isNot(rendered('可用标题').color));
          expect(rendered('禁用说明').color, rendered('禁用标题').color);
          expect(rendered('1').color, rendered('可用标题').color);
          expect(rendered('2').color, rendered('禁用标题').color);
          expect(rendered('定制标题').color, Colors.green);
          expect(rendered('定制标题').fontSize, 20);
          await tester.tap(find.text('可用标题'));
          await tester.tap(find.text('禁用标题'));
          expect(activations, 1);
          expect(tester.takeException(), isNull);
        }
      },
    );
  }

  testWidgets(
    'selected disabled row leaves its trailing action separately named and enabled',
    (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        var rowCalls = 0;
        var trailingCalls = 0;
        await tester.pumpWidget(
          host(
            ui.ListTile(
              selected: true,
              enabled: false,
              title: const Text('当前线路'),
              onTap: () => rowCalls++,
              trailing: ui.IconButton(
                icon: const Icon(Icons.info, semanticLabel: '线路详情'),
                onPressed: () => trailingCalls++,
              ),
            ),
          ),
        );
        final root = tester
            .binding
            .renderViews
            .single
            .owner!
            .semanticsOwner!
            .rootSemanticsNode!;
        final nodes = <SemanticsNode>[];
        bool visit(SemanticsNode node) {
          if (!node.isMergedIntoParent) nodes.add(node);
          node.visitChildren(visit);
          return true;
        }

        visit(root);
        final row = nodes.singleWhere(
          (node) => node.getSemanticsData().label == '当前线路',
        );
        final trailing = nodes.singleWhere(
          (node) => node.getSemanticsData().label == '线路详情',
        );
        expect(
          row.getSemanticsData().flagsCollection.isSelected,
          semantics_ui.Tristate.isTrue,
        );
        expect(
          row.getSemanticsData().flagsCollection.isEnabled,
          semantics_ui.Tristate.isFalse,
        );
        expect(
          row.getSemanticsData().hasAction(semantics_ui.SemanticsAction.tap),
          isFalse,
        );
        expect(
          trailing.getSemanticsData().flagsCollection.isSelected,
          semantics_ui.Tristate.none,
        );
        expect(
          trailing.getSemanticsData().flagsCollection.isEnabled,
          semantics_ui.Tristate.isTrue,
        );
        expect(
          trailing.getSemanticsData().hasAction(
            semantics_ui.SemanticsAction.tap,
          ),
          isTrue,
        );
        final actions = nodes.where(
          (node) => node.getSemanticsData().hasAction(
            semantics_ui.SemanticsAction.tap,
          ),
        );
        expect(actions.map((node) => node.id), [trailing.id]);
        trailing.owner!.performAction(
          trailing.id,
          semantics_ui.SemanticsAction.tap,
        );
        await tester.pump();
        expect(rowCalls, 0);
        expect(trailingCalls, 1);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        semantics.dispose();
      }
    },
  );

  testWidgets(
    'nested dark input uses its local palette and keeps separate label and hint',
    (tester) async {
      await tester.pumpWidget(
        host(
          MiuixFrameworkBridge(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const ui.TextField(key: ValueKey('light-editor')),
                miuix.MiuixTheme(
                  data: miuixThemeData(Brightness.dark),
                  child: const ui.TextField(
                    key: ValueKey('dark-editor'),
                    decoration: InputDecoration(
                      labelText: '服务器地址',
                      hintText: 'https://example.test',
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final dark = find.descendant(
        of: find.byKey(const ValueKey('dark-editor')),
        matching: find.byType(EditableText),
      );
      final light = find.descendant(
        of: find.byKey(const ValueKey('light-editor')),
        matching: find.byType(EditableText),
      );
      expect(sdk.Theme.of(tester.element(dark)).brightness, Brightness.dark);
      expect(sdk.Theme.of(tester.element(light)).brightness, Brightness.light);
      expect(find.text('服务器地址'), findsOneWidget);
      expect(find.text('https://example.test'), findsOneWidget);
      await tester.enterText(dark, 'https://local.test');
      await tester.pumpAndSettle();
      expect(find.text('服务器地址'), findsOneWidget);
      expect(
        tester.widget<EditableText>(dark).controller.text,
        'https://local.test',
      );
    },
  );

  testWidgets(
    'button retains selected border, disabled icon color and compact icon geometry',
    (tester) async {
      await tester.pumpWidget(
        host(
          Center(
            child: ui.OutlinedButton.icon(
              onPressed: null,
              icon: const Icon(Icons.check),
              label: const Text('已选'),
              style: ui.OutlinedButton.styleFrom(
                disabledForegroundColor: Colors.grey,
                minimumSize: const Size(80, 32),
                padding: EdgeInsets.zero,
                side: const BorderSide(color: Colors.blue, width: 2),
                shape: const RoundedRectangleBorder(
                  borderRadius: BorderRadius.all(Radius.circular(12)),
                ),
              ),
            ),
          ),
        ),
      );
      final paintedBorders = tester
          .widgetList<DecoratedBox>(find.byType(DecoratedBox))
          .where(
            (w) =>
                w.position == DecorationPosition.foreground &&
                w.decoration is ShapeDecoration &&
                (w.decoration as ShapeDecoration).shape
                    is miuix.MiuixSquircleBorder,
          );
      expect(paintedBorders, hasLength(1));
      final border =
          (paintedBorders.single.decoration as ShapeDecoration).shape
              as miuix.MiuixSquircleBorder;
      expect(border.side.color, Colors.blue);
      expect(border.side.width, 2);
      expect(border.cornerRadius, 12);
      expect(
        IconTheme.of(tester.element(find.byIcon(Icons.check))).color,
        Colors.grey,
      );
      await tester.pumpWidget(
        host(
          Center(
            child: ui.IconButton(
              onPressed: () {},
              icon: const Icon(Icons.add),
              iconSize: 16,
              style: ui.IconButton.styleFrom(
                minimumSize: const Size(28, 28),
                padding: EdgeInsets.zero,
              ),
            ),
          ),
        ),
      );
      expect(
        tester.getSize(find.byType(miuix.MiuixIconButton)),
        const Size(28, 28),
      );
    },
  );

  testWidgets(
    'clickable row keeps independent trailing actions in keyboard traversal',
    (tester) async {
      final row = FocusNode(debugLabel: 'row');
      final edit = FocusNode(debugLabel: 'edit');
      final remove = FocusNode(debugLabel: 'remove');
      addTearDown(() {
        row.dispose();
        edit.dispose();
        remove.dispose();
      });
      final calls = <String>[];
      await tester.pumpWidget(
        host(
          ui.ListTile(
            focusNode: row,
            selected: true,
            title: const Text('模板'),
            onTap: () => calls.add('row'),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ui.IconButton(
                  focusNode: edit,
                  icon: const Icon(Icons.edit),
                  onPressed: () => calls.add('edit'),
                ),
                ui.IconButton(
                  focusNode: remove,
                  icon: const Icon(Icons.delete),
                  onPressed: () => calls.add('remove'),
                ),
              ],
            ),
          ),
        ),
      );
      row.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(edit.hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(remove.hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      expect(calls, ['row', 'edit', 'remove']);
    },
  );

  for (final cancelSecondary in [false, true]) {
    testWidgets(
      'secondary pointer ${cancelSecondary ? 'cancel' : 'up'} cannot finish an active slider drag',
      (tester) async {
        var value = .2;
        var cancels = 0;
        final ends = <double>[];
        await tester.pumpWidget(
          host(
            StatefulBuilder(
              builder: (context, setState) => ui.Slider(
                value: value,
                onChanged: (v) => setState(() => value = v),
                onChangeEnd: ends.add,
                onChangeCancel: () => cancels++,
              ),
            ),
          ),
        );
        final rect = tester.getRect(find.byType(miuix.MiuixSlider));
        final primary = await tester.startGesture(
          Offset(rect.left + 60, rect.center.dy),
          pointer: 11,
        );
        await primary.moveBy(const Offset(50, 0));
        await tester.pump();
        final secondary = await tester.startGesture(rect.center, pointer: 12);
        if (cancelSecondary) {
          await secondary.cancel();
        } else {
          await secondary.up();
        }
        await tester.pump();
        expect(
          ends,
          isEmpty,
          reason: 'Only the initiating pointer can commit a seek',
        );
        expect(cancels, 0);
        await primary.moveBy(const Offset(70, 0));
        await tester.pump();
        final finalValue = value;
        await primary.up();
        await tester.pumpAndSettle();
        expect(ends, [finalValue]);
        expect(cancels, 0);
      },
    );
  }

  testWidgets('Miuix input edits Chinese text and submits through SDK bridge', (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    String? changed;
    String? submitted;
    await tester.pumpWidget(
      host(
        ui.TextField(
          controller: controller,
          decoration: const InputDecoration(hintText: '搜索片名'),
          textInputAction: TextInputAction.search,
          onChanged: (v) => changed = v,
          onSubmitted: (v) => submitted = v,
        ),
        brightness: Brightness.dark,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(miuix.MiuixTextField), findsOneWidget);
    final editor = find.byType(EditableText);
    expect(sdk.Theme.of(tester.element(editor)).brightness, Brightness.dark);
    expect(sdk.MaterialLocalizations.of(tester.element(editor)), isNotNull);
    await tester.enterText(editor, '星夜 02');
    expect(controller.text, '星夜 02');
    expect(changed, '星夜 02');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    expect(submitted, '星夜 02');
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Form initializes, validates and resets the actual Miuix editor',
    (tester) async {
      final form = GlobalKey<FormState>();
      await tester.pumpWidget(
        host(
          Form(
            key: form,
            child: ui.TextFormField(
              initialValue: '原值',
              validator: (v) => v!.isEmpty ? '不能为空' : null,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        '原值',
      );
      await tester.enterText(find.byType(EditableText), '');
      expect(form.currentState!.validate(), isFalse);
      await tester.pump();
      expect(find.text('不能为空'), findsOneWidget);
      form.currentState!.reset();
      await tester.pump();
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        '原值',
      );
      expect(find.text('不能为空'), findsNothing);
    },
  );

  testWidgets(
    'Miuix button responds once to pointer and remote Select; disabled stays inert',
    (tester) async {
      var calls = 0;
      final focus = FocusNode();
      addTearDown(focus.dispose);
      await tester.pumpWidget(
        host(
          ui.FilledButton(
            focusNode: focus,
            onPressed: () => calls++,
            child: const Text('启用'),
          ),
        ),
      );
      expect(find.byType(miuix.MiuixButton), findsOneWidget);
      await tester.tap(find.text('启用'));
      expect(calls, 1);
      focus.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      expect(calls, 2);
      await tester.pumpWidget(
        host(const ui.FilledButton(onPressed: null, child: Text('禁用'))),
      );
      await tester.tap(find.text('禁用'));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(calls, 2);
    },
  );

  testWidgets('slider tap, drag and keyboard each commit once', (tester) async {
    var value = .2;
    final ends = <double>[];
    final focus = FocusNode();
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      host(
        StatefulBuilder(
          builder: (context, setState) => ui.Slider(
            value: value,
            divisions: 10,
            focusNode: focus,
            onChanged: (v) => setState(() => value = v),
            onChangeEnd: ends.add,
          ),
        ),
      ),
    );
    expect(find.byType(miuix.MiuixSlider), findsOneWidget);
    final rect = tester.getRect(find.byType(miuix.MiuixSlider));
    await tester.tapAt(Offset(rect.left + rect.width * .7, rect.center.dy));
    await tester.pumpAndSettle();
    expect(ends, hasLength(1));
    expect(ends.last, closeTo(.7, .11));
    final drag = await tester.startGesture(
      Offset(rect.left + rect.width * .3, rect.center.dy),
    );
    await drag.moveBy(const Offset(40, 0));
    await drag.moveBy(const Offset(40, 0));
    await drag.up();
    await tester.pumpAndSettle();
    expect(ends, hasLength(2));
    focus.requestFocus();
    await tester.pump();
    final before = value;
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(ends, hasLength(3));
    expect(value, closeTo(before + .1, .001));
  });

  testWidgets('desktop mouse click on slider commits exactly once', (
    tester,
  ) async {
    var value = .2;
    final ends = <double>[];
    await tester.pumpWidget(
      host(
        StatefulBuilder(
          builder: (context, setState) => ui.Slider(
            value: value,
            onChanged: (v) => setState(() => value = v),
            onChangeEnd: ends.add,
          ),
        ),
      ),
    );

    final rect = tester.getRect(find.byType(miuix.MiuixSlider));
    final mouse = await tester.startGesture(
      Offset(rect.left + rect.width * .75, rect.center.dy),
      kind: PointerDeviceKind.mouse,
    );
    await mouse.up();
    await tester.pump();

    expect(value, closeTo(.75, .03));
    expect(ends, [value]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ordinary slider tap does not wait for the player commit delay', (
    tester,
  ) async {
    final ends = <double>[];
    await tester.pumpWidget(
      host(ui.Slider(value: .2, onChanged: (_) {}, onChangeEnd: ends.add)),
    );

    final rect = tester.getRect(find.byType(miuix.MiuixSlider));
    await tester.tapAt(Offset(rect.left + rect.width * .75, rect.center.dy));
    await tester.pump();

    expect(ends, hasLength(1));
    expect(ends.single, closeTo(.75, .03));
    expect(tester.takeException(), isNull);
  });

  testWidgets('tap held by a parent double-tap commits when resolved', (
    tester,
  ) async {
    final ends = <double>[];
    var doubleTaps = 0;
    await tester.pumpWidget(
      host(
        StatefulBuilder(
          builder: (context, setState) => GestureDetector(
            onDoubleTap: () => doubleTaps++,
            child: ui.Slider(
              value: .2,
              onChanged: (_) {},
              onChangeEnd: ends.add,
            ),
          ),
        ),
      ),
    );

    final rect = tester.getRect(find.byType(miuix.MiuixSlider));
    final tap = await tester.startGesture(
      Offset(rect.left + rect.width * .75, rect.center.dy),
    );
    await tap.up();
    await tester.pump(const Duration(milliseconds: 299));
    expect(ends, isEmpty);
    await tester.pump(const Duration(milliseconds: 2));
    expect(ends, hasLength(1));
    expect(ends.single, closeTo(.75, .03));
    expect(doubleTaps, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('drag commits immediately before the double-tap threshold', (
    tester,
  ) async {
    var value = .2;
    final ends = <double>[];
    await tester.pumpWidget(
      host(
        StatefulBuilder(
          builder: (context, setState) => GestureDetector(
            onDoubleTap: () {},
            child: ui.Slider(
              value: value,
              onChanged: (v) => setState(() => value = v),
              onChangeEnd: ends.add,
            ),
          ),
        ),
      ),
    );

    final rect = tester.getRect(find.byType(miuix.MiuixSlider));
    final drag = await tester.startGesture(
      Offset(rect.left + rect.width * .2, rect.center.dy),
    );
    await drag.moveBy(const Offset(45, 0));
    await tester.pump();
    await drag.up();
    expect(ends, hasLength(1));
    expect(value, greaterThan(.2));
    await tester.pump(const Duration(milliseconds: 400));
    expect(ends, hasLength(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'cancelled slider drag does not seek and accepts subsequent external progress',
    (tester) async {
      var value = .2;
      var cancels = 0;
      var commits = 0;
      late StateSetter update;
      await tester.pumpWidget(
        host(
          StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return ui.Slider(
                value: value,
                onChanged: (v) => setState(() => value = v),
                onChangeEnd: (_) => commits++,
                onChangeCancel: () => cancels++,
              );
            },
          ),
        ),
      );
      final rect = tester.getRect(find.byType(miuix.MiuixSlider));
      final drag = await tester.startGesture(rect.center);
      await drag.moveBy(const Offset(70, 0));
      await drag.cancel();
      await tester.pumpAndSettle();
      expect(commits, 0);
      expect(cancels, 1);
      update(() => value = .1);
      await tester.pumpAndSettle();
      expect(
        tester.widget<miuix.MiuixSlider>(find.byType(miuix.MiuixSlider)).value,
        .1,
      );
      await tester.tapAt(Offset(rect.left + rect.width * .8, rect.center.dy));
      await tester.pumpAndSettle();
      expect(commits, 1);
      expect(value, greaterThan(.7));
    },
  );

  testWidgets('zero-range and disabled sliders cannot commit', (tester) async {
    var commits = 0;
    await tester.pumpWidget(
      host(
        ui.Slider(
          value: 0,
          min: 0,
          max: 0,
          onChanged: (_) => commits++,
          onChangeEnd: (_) => commits++,
        ),
      ),
    );
    await tester.tap(find.byType(miuix.MiuixSlider));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(commits, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'MiuixPressable wrapping TextField yields Enter/NumpadEnter/Space to EditableText while keeping own activation',
    (tester) async {
      var cardActivations = 0;
      final cardFocus = FocusNode();
      final fieldFocus = FocusNode();
      final controller = TextEditingController();
      addTearDown(cardFocus.dispose);
      addTearDown(fieldFocus.dispose);
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        host(
          miuix.MiuixPressable(
            focusNode: cardFocus,
            onPressed: () => cardActivations++,
            child: ui.TextField(
              controller: controller,
              focusNode: fieldFocus,
            ),
          ),
        ),
      );

      // 外层 MiuixPressable 自身获焦时，Enter/NumpadEnter/Space 仍正常触发 onPressed
      cardFocus.requestFocus();
      await tester.pump();
      expect(cardFocus.hasPrimaryFocus, isTrue);
      for (final key in const [
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.numpadEnter,
        LogicalKeyboardKey.space,
      ]) {
        await tester.sendKeyEvent(key);
        await tester.pump();
      }
      expect(cardActivations, 3);

      // 后代 EditableText 获焦时，MiuixPressable 不触发 onPressed 且不消费按键
      fieldFocus.requestFocus();
      await tester.pump();
      expect(fieldFocus.hasPrimaryFocus, isTrue);
      for (final (logical, physical) in const [
        (LogicalKeyboardKey.enter, PhysicalKeyboardKey.enter),
        (LogicalKeyboardKey.numpadEnter, PhysicalKeyboardKey.numpadEnter),
        (LogicalKeyboardKey.space, PhysicalKeyboardKey.space),
      ]) {
        final handled = HardwareKeyboard.instance.handleKeyEvent(
          KeyDownEvent(
            physicalKey: physical,
            logicalKey: logical,
            timeStamp: Duration.zero,
          ),
        );
        expect(handled, isFalse, reason: '$logical 不应被外层 MiuixPressable 吞掉');
        HardwareKeyboard.instance.handleKeyEvent(
          KeyUpEvent(
            physicalKey: physical,
            logicalKey: logical,
            timeStamp: const Duration(milliseconds: 10),
          ),
        );
      }
      expect(cardActivations, 3);
      expect(tester.takeException(), isNull);
    },
  );

  group('桌面端非 TV 控件与排版比例', () {
    tearDown(() => Device.overrideKind(null));

    test('miuixThemeData 桌面端收敛至标准桌面字号，触屏与 TV 保留原始字号体系', () {
      Device.overrideKind(DeviceKind.desktop);
      for (final brightness in Brightness.values) {
        final s = miuixThemeData(brightness).textStyles;
        expect(s.button.fontSize, 13.5);
        expect(s.headline1.fontSize, 14.5);
        expect(s.headline2.fontSize, 14.0);
        expect(s.main.fontSize, 14.0);
        expect(s.paragraph.fontSize, 14.0);
        expect(s.body1.fontSize, 14.0);
        expect(s.body2.fontSize, 12.5);
        expect(s.subtitle.fontSize, 13.0);
        expect(s.footnote1.fontSize, 12.0);
        expect(s.footnote2.fontSize, 11.0);
      }
      for (final kind in [DeviceKind.touchOnly, DeviceKind.tv]) {
        Device.overrideKind(kind);
        final s = miuixThemeData(Brightness.light).textStyles;
        expect(s.button.fontSize, 17);
        expect(s.headline1.fontSize, 17);
        expect(s.body2.fontSize, 14);
      }
    });

    testWidgets('桌面端默认按钮、开关、列表行、SwitchListTile 与设置胶囊采用紧凑桌面尺寸', (
      tester,
    ) async {
      Device.overrideKind(DeviceKind.desktop);
      await tester.pumpWidget(
        host(
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ui.FilledButton(onPressed: () {}, child: const Text('确定')),
              ui.OutlinedButton.icon(
                onPressed: () {},
                icon: const Icon(Icons.refresh, size: 16),
                label: const Text('刷新'),
              ),
              ui.Switch(value: true, onChanged: (_) {}),
              ui.ListTile(
                title: const Text('普通列表项'),
                subtitle: const Text('列表副标题说明'),
                onTap: () {},
              ),
              ui.ListTile(
                dense: true,
                title: const Text('紧凑列表项'),
                onTap: () {},
              ),
              ui.SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: false,
                onChanged: (_) {},
                title: const Text('开机自动开启'),
                subtitle: const Text('开启后自动挂载遥控'),
              ),
              SettingsGesturePill(
                text: '浅色',
                selected: true,
                onTap: () {},
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. 桌面默认 FilledButton: minWidth 44 / minHeight 32 / cornerRadius 8 / padding (12, 6)
      final filledBtn = tester.widget<miuix.MiuixButton>(
        find.ancestor(
          of: find.text('确定'),
          matching: find.byType(miuix.MiuixButton),
        ),
      );
      expect(filledBtn.minWidth, 44);
      expect(filledBtn.minHeight, 32);
      expect(filledBtn.cornerRadius, 8.0);
      expect(
        filledBtn.insideMargin,
        const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      );

      // 2. 桌面默认图标按钮间距 6px
      final iconRect = tester.getRect(find.byIcon(Icons.refresh));
      final labelRect = tester.getRect(find.text('刷新'));
      expect(labelRect.left - iconRect.right, closeTo(6.0, 0.5));

      // 3. 桌面开关 38x22 / thumb 16
      final swWidget = tester.widget<miuix.MiuixSwitch>(
        find.byType(miuix.MiuixSwitch).first,
      );
      expect(swWidget.trackWidth, 38);
      expect(swWidget.trackHeight, 22);
      expect(swWidget.thumbSize, 16);
      expect(
        tester.getSize(find.byType(miuix.MiuixSwitch).first),
        const Size(38, 22),
      );

      // 4. 桌面 ListTile minHeight 44 (普通) / 38 (dense)，标题与副标题之间存在 2px 间距
      final normalTile = tester.widget<miuix.MiuixBasicComponent>(
        find.ancestor(
          of: find.text('普通列表项'),
          matching: find.byType(miuix.MiuixBasicComponent),
        ),
      );
      expect(normalTile.minHeight, 44);
      final denseTile = tester.widget<miuix.MiuixBasicComponent>(
        find.ancestor(
          of: find.text('紧凑列表项'),
          matching: find.byType(miuix.MiuixBasicComponent),
        ),
      );
      expect(denseTile.minHeight, 38);

      // 5. SwitchListTile 标题与说明之间留白 >= 2px，且抑制非选中态灰底遮罩
      final swTitleRect = tester.getRect(find.text('开机自动开启'));
      final swSubRect = tester.getRect(find.text('开启后自动挂载遥控'));
      expect(swSubRect.top - swTitleRect.bottom, greaterThanOrEqualTo(2.0));
      final swBasic = tester.widget<miuix.MiuixBasicComponent>(
        find.ancestor(
          of: find.text('开机自动开启'),
          matching: find.byType(miuix.MiuixBasicComponent),
        ),
      );
      expect(swBasic.overlayColor, Colors.transparent);

      // 6. SettingsGesturePill 桌面端 30px 高 / 8px 圆角 / 13px 字号
      final pillBtn = tester.widget<miuix.MiuixButton>(
        find.ancestor(
          of: find.text('浅色'),
          matching: find.byType(miuix.MiuixButton),
        ),
      );
      expect(pillBtn.minHeight, 30);
      expect(pillBtn.cornerRadius, 8.0);
      expect(tester.widget<Text>(find.text('浅色')).style?.fontSize, 13.0);

      // 7. 切回 touchOnly 时保持原移动端比例（49x28 开关、40px 按钮、56px 列表行、36px 胶囊）
      Device.overrideKind(DeviceKind.touchOnly);
      await tester.pumpWidget(
        host(
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ui.FilledButton(onPressed: () {}, child: const Text('确定')),
              ui.Switch(value: true, onChanged: (_) {}),
              ui.ListTile(title: const Text('移动列表项'), onTap: () {}),
              SettingsGesturePill(text: '浅色', selected: false, onTap: () {}),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      final mobileBtn = tester.widget<miuix.MiuixButton>(
        find.ancestor(
          of: find.text('确定'),
          matching: find.byType(miuix.MiuixButton),
        ),
      );
      expect(mobileBtn.minWidth, 58);
      expect(mobileBtn.minHeight, 40);
      expect(mobileBtn.cornerRadius, miuix.MiuixButtonDefaults.cornerRadius);
      expect(
        tester.getSize(find.byType(miuix.MiuixSwitch)),
        const Size(49, 28),
      );
      final mobileTile = tester.widget<miuix.MiuixBasicComponent>(
        find.ancestor(
          of: find.text('移动列表项'),
          matching: find.byType(miuix.MiuixBasicComponent),
        ),
      );
      expect(mobileTile.minHeight, 56);
      final mobilePill = tester.widget<miuix.MiuixButton>(
        find.ancestor(
          of: find.text('浅色'),
          matching: find.byType(miuix.MiuixButton),
        ),
      );
      expect(mobilePill.minHeight, 36);
      expect(tester.takeException(), isNull);
    });
  });
}

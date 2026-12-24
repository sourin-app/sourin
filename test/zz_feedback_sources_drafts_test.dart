import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/source_manager_page.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/overlay_motion.dart';
import 'package:sourin_spike/ui/widgets/plugin_edit_dialog.dart';

const _source = '// @id feedback-js\nexport default { name: "fixture" };';
const _url = 'https://fixture.invalid/plugin.js';
const _entry = PluginEntry(file: 'fixture.js', id: 'feedback-js', name: '示例脚本');
Widget _host(Widget child) {
  final theme = AppTheme.themeFor(Brightness.light);
  return MaterialApp(
    theme: theme,
    builder: (_, child) => AppThemeHost(data: theme, child: child!),
    home: AppScaffold(child: child),
  );
}

Finder _editor(PluginInputKind kind) => find.descendant(
  of: find.byKey(ValueKey('plugin-edit-' + kind.name)),
  matching: find.byType(EditableText),
);
Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label).hitTestable().last;
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _plugin(
  WidgetTester tester, {
  PluginEntry? existing,
  void Function(PluginEditResult?)? onResult,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1024, 900);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    _host(
      Builder(
        builder: (context) => ui.TextButton(
          onPressed: () async {
            final result = await showPluginEditDialog(
              context: context,
              existing: existing,
            );
            onResult?.call(result);
          },
          child: const Text('打开编辑'),
        ),
      ),
    ),
  );
  await _tap(tester, '打开编辑');
  expect(find.byType(PluginEditDialogBody), findsOneWidget);
}

void main() {
  final writes = <String>[];
  setUp(() {
    writes.clear();
    SourinCore.debugCallAsyncTransport = (command, _) async {
      if (command == 'read_plugin_editor') {
        return {'kind': 'link', 'link': _url, 'source': _source};
      }
      if (command == 'read_plugin') return _source;
      if (command == 'list_plugin_sources')
        return {
          'sources': {'feedback-js': _url},
        };
      writes.add(command);
      throw StateError('Unexpected mutation: $command');
    };
  });
  tearDown(() => SourinCore.debugCallAsyncTransport = null);
  testWidgets('source save preserves full text including boundary whitespace', (
    tester,
  ) async {
    PluginEditResult? saved;
    await _plugin(
      tester,
      existing: _entry,
      onResult: (result) => saved = result,
    );
    await _tap(tester, '源码');
    final source =
        '  \n$_source\n${List.filled(360, '// 中文🙂 完整源码\n').join()}\n';
    expect(source.length, greaterThan(4096));
    await tester.enterText(_editor(PluginInputKind.source), source);
    await _tap(tester, '保存');
    expect(saved?.kind, PluginInputKind.source);
    expect(saved?.text, source);
    expect(saved?.source, source);
    expect(saved?.link, _url);
    expect(writes, isEmpty);
  });
  testWidgets('link save still removes surrounding paste whitespace', (
    tester,
  ) async {
    PluginEditResult? saved;
    await _plugin(tester, onResult: (result) => saved = result);
    await _tap(tester, '链接');
    await tester.enterText(_editor(PluginInputKind.link), '  $_url \n');
    await tester.pumpAndSettle();
    await _tap(tester, '安装');
    expect(saved?.kind, PluginInputKind.link);
    expect(saved?.text, _url);
    expect(writes, isEmpty);
  });
  testWidgets('source URL source keeps both drafts and source selection', (
    tester,
  ) async {
    PluginEditResult? saved;
    await _plugin(tester, onResult: (result) => saved = result);
    await tester.enterText(_editor(PluginInputKind.source), _source);
    final controller = tester
        .widget<EditableText>(_editor(PluginInputKind.source))
        .controller;
    const selection = TextSelection(baseOffset: 3, extentOffset: 10);
    controller.selection = selection;
    await _tap(tester, '链接');
    await tester.enterText(_editor(PluginInputKind.link), _url);
    await _tap(tester, '源码');
    expect(
      tester.widget<EditableText>(_editor(PluginInputKind.source)).controller,
      same(controller),
    );
    expect(controller.text, _source);
    expect(controller.selection, selection);
    await _tap(tester, '链接');
    expect(
      tester
          .widget<EditableText>(_editor(PluginInputKind.link))
          .controller
          .text,
      _url,
    );
    await _tap(tester, '源码');
    await _tap(tester, '安装');
    expect(saved?.kind, PluginInputKind.source);
    expect(saved?.text, _source);
    expect(writes, isEmpty);
  });
  testWidgets(
    'typing never changes the explicit mode or copies into the other field',
    (tester) async {
      PluginEditResult? saved;
      await _plugin(tester, onResult: (result) => saved = result);
      await tester.enterText(_editor(PluginInputKind.source), _url);
      await tester.pumpAndSettle();
      expect(_editor(PluginInputKind.link), findsOneWidget);
      expect(
        tester
            .widget<ui.ChoiceChip>(find.widgetWithText(ui.ChoiceChip, '源码'))
            .selected,
        isTrue,
      );
      expect(
        tester
            .widget<EditableText>(_editor(PluginInputKind.link))
            .controller
            .text,
        isEmpty,
      );
      await tester.enterText(_editor(PluginInputKind.link), _url);
      await tester.enterText(_editor(PluginInputKind.source), _source);
      await _tap(tester, '链接');
      expect(
        tester
            .widget<EditableText>(_editor(PluginInputKind.link))
            .controller
            .text,
        _url,
      );
      await _tap(tester, '安装');
      expect(saved?.kind, PluginInputKind.link);
      expect(saved?.text, _url);
      expect(writes, isEmpty);
    },
  );
  testWidgets(
    'existing URL source mode is unlocked and both original drafts load',
    (tester) async {
      PluginEditResult? saved;
      await _plugin(
        tester,
        existing: _entry,
        onResult: (result) => saved = result,
      );
      expect(
        tester
            .widget<EditableText>(_editor(PluginInputKind.link))
            .controller
            .text,
        _url,
      );
      await _tap(tester, '源码');
      expect(
        tester
            .widget<EditableText>(_editor(PluginInputKind.source))
            .controller
            .text,
        _source,
      );
      await tester.enterText(
        _editor(PluginInputKind.source),
        '$_source\n// changed',
      );
      await _tap(tester, '链接');
      expect(
        tester
            .widget<EditableText>(_editor(PluginInputKind.link))
            .controller
            .text,
        _url,
      );
      await _tap(tester, '源码');
      await _tap(tester, '保存');
      expect(saved?.kind, PluginInputKind.source);
      expect(saved?.text, '$_source\n// changed');
      expect(writes, isEmpty);
    },
  );
  testWidgets(
    'cancel continues same draft or discards without write and reopen is original',
    (tester) async {
      var closed = false;
      PluginEditResult? result;
      await _plugin(
        tester,
        existing: _entry,
        onResult: (value) {
          closed = true;
          result = value;
        },
      );
      await tester.enterText(
        _editor(PluginInputKind.link),
        'https://fixture.invalid/new.js',
      );
      await _tap(tester, '取消');
      expect(find.text('放弃未保存的修改？'), findsOneWidget);
      expect(closed, isFalse);
      await _tap(tester, '继续编辑');
      expect(
        tester
            .widget<EditableText>(_editor(PluginInputKind.link))
            .controller
            .text,
        'https://fixture.invalid/new.js',
      );
      await _tap(tester, '取消');
      await _tap(tester, '放弃修改');
      expect(closed, isTrue);
      expect(result, isNull);
      expect(writes, isEmpty);
      await _tap(tester, '打开编辑');
      expect(
        tester
            .widget<EditableText>(_editor(PluginInputKind.link))
            .controller
            .text,
        _url,
      );
      await _tap(tester, '取消');
      expect(find.byType(PluginEditDialogBody), findsNothing);
    },
  );
  testWidgets(
    'changing only the selected mode is an unsaved change',
    (tester) async {
      await _plugin(tester, existing: _entry);
      await _tap(tester, '源码');
      await _tap(tester, '取消');
      expect(find.text('放弃未保存的修改？'), findsOneWidget);
      expect(writes, isEmpty);
      await _tap(tester, '继续编辑');
      expect(tester.widget<ui.ChoiceChip>(find.widgetWithText(ui.ChoiceChip, '源码')).selected, isTrue);
      await _tap(tester, '取消');
      await _tap(tester, '放弃修改');
      expect(find.byType(PluginEditDialogBody), findsNothing);
      expect(writes, isEmpty);
    },
  );
  testWidgets(
    'Escape in dirty editor offers discard instead of losing drafts',
    (tester) async {
      await _plugin(tester);
      await tester.enterText(_editor(PluginInputKind.source), _source);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('放弃未保存的修改？'), findsOneWidget);
      await _tap(tester, '继续编辑');
      expect(
        tester
            .widget<EditableText>(_editor(PluginInputKind.source))
            .controller
            .text,
        _source,
      );
      expect(writes, isEmpty);
    },
  );
  testWidgets(
    'address pending save blocks Escape and failed save retains same draft',
    (tester) async {
      final pending = Completer<void>();
      var calls = 0;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (context) => ui.TextButton(
              onPressed: () => showAppDialog<bool>(
                context: context,
                builder: (_) => SourceAddressDialog(
                  origin: const SourceOrigin(
                    id: 'fixture-origin',
                    kind: 'tvbox',
                    primaryUrl: 'https://fixture.invalid/old',
                  ),
                  onSave: (name, primary, backups) async {
                    calls++;
                    expect(primary, 'https://fixture.invalid/new');
                    expect(backups, ['https://fixture.invalid/backup']);
                    await pending.future;
                  },
                ),
              ),
              child: const Text('打开地址'),
            ),
          ),
        ),
      );
      await _tap(tester, '打开地址');
      final primary = find.descendant(
        of: find.byKey(const ValueKey('source-address-primary')),
        matching: find.byType(EditableText),
      );
      final backups = find.descendant(
        of: find.byKey(const ValueKey('source-address-backups')),
        matching: find.byType(EditableText),
      );
      await tester.enterText(primary, 'https://fixture.invalid/new');
      await tester.enterText(
        backups,
        'https://fixture.invalid/backup\nhttps://fixture.invalid/backup',
      );
      await _tap(tester, '保存');
      expect(calls, 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byType(SourceAddressDialog), findsOneWidget);
      expect(find.text('放弃未保存的修改？'), findsNothing);
      pending.completeError(StateError('fixture save failed'));
      await tester.pumpAndSettle();
      expect(find.byType(SourceAddressDialog), findsOneWidget);
      expect(
        tester.widget<EditableText>(primary).controller.text,
        'https://fixture.invalid/new',
      );
      await _tap(tester, '取消');
      await _tap(tester, '放弃修改');
      expect(find.byType(SourceAddressDialog), findsNothing);
      expect(calls, 1);
      expect(writes, isEmpty);
    },
  );
}

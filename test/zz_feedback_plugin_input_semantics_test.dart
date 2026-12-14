import 'dart:ui' as semantics_ui;

import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/source_manager_page.dart';
import 'package:sourin_spike/ui/settings_page.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/plugin_edit_dialog.dart';

const _id = 'named-input';
const _file = 'named-input.js';
const _url = 'https://fixture.invalid/named-input.js';
const _source = '''/**
 * @id named-input
 * @name Named input fixture
 * @version 1.0.0
 */
globalThis.plugin = {
  id: 'named-input',
  capabilities: { vod: true },
  async resolve() { return []; },
};''';
const _changedSource = '$_source\n// NAMED_INPUT_CHANGED';

// Transport fixture only. The actual Settings -> dialog -> adapter -> Miuix ->
// EditableText and SourinApi dispatch paths are rendered/exercised unchanged.
// This fixture neither supplies Semantics nor replicates native JS validation.
// Captured host writes are not native persistence or Win32 acceptance evidence.
class _Backend {
  _Backend({this.hasLink = false});

  bool hasLink;
  bool failSourceSave = false;
  int notifications = 0;
  String source = _source;
  String url = _url;
  final writes = <Map<String, dynamic>>[];
  final unexpected = <String>[];

  Future<dynamic> call(String command, Map<String, dynamic>? args) async {
    switch (command) {
      case 'list_providers':
        return [
          {
            'id': _id,
            'name': 'Named input fixture',
            'kind': 'js',
            'enabled': true,
            'capabilities': {'vod': true, 'search': true},
          },
        ];
      case 'source_catalog_get':
        return {'origins': <dynamic>[], 'groups': <dynamic>[]};
      case 'list_plugins':
        return {
          'plugins': [
            {
              'id': _id,
              'name': 'Named input fixture',
              'file': _file,
              'loaded': true,
            },
          ],
          'failed': <dynamic>[],
        };
      case 'list_tvbox_sources':
        return {'sources': <dynamic>[]};
      case 'read_plugin_editor':
        expect(args!['file'], _file);
        expect(args['id'], _id);
        return {
          'kind': hasLink ? 'link' : 'source',
          'link': hasLink || writes.isNotEmpty ? url : '',
          'source': source,
        };
      case 'read_plugin':
        expect(args!['file'], _file);
        return source;
      case 'list_plugin_sources':
        return {
          'sources': <String, String>{if (hasLink) _id: url},
        };
      case 'global_proxy_migration_choices':
      case 'list_skip_markers':
      case 'restore_failures':
        return <dynamic>[];
      case 'remote_auto_start':
      case 'has_proxy_password':
        return false;
      case 'remote_status_cmd':
      case 'list_proxy_configs':
      case 'source_discovery_status':
      case 'tvbox_update_schedule_get':
      case 'system_proxy_hint':
        return <String, dynamic>{};
      case 'save_plugin_editor':
        writes.add({'command': command, ...?args});
        if (failSourceSave) {
          throw SourinCoreException(
            'Owned host transport save failure',
            'network',
          );
        }
        source = args!['source'] as String;
        url = args['link'] as String;
        hasLink = args['kind'] == 'link';
        return {'id': _id, 'name': 'Named input fixture', 'version': '2.0.0'};
      default:
        unexpected.add(command);
        throw StateError('Unexpected input-host command: $command');
    }
  }
}

Widget _host(_Backend backend) {
  final theme = AppTheme.themeFor(Brightness.light);
  return MaterialApp(
    theme: theme,
    builder: (_, child) => AppThemeHost(data: theme, child: child!),
    home: AppScaffold(
      child: SettingsPage(onProvidersChanged: () => backend.notifications++),
    ),
  );
}

Future<void> _mount(WidgetTester tester, _Backend backend) async {
  DiskCache.debugResetForTest();
  UiPrefs.debugResetForTest();
  ProxyCache.invalidate();
  SourceDiscoveryService.current.value = null;
  Device.overrideKind(DeviceKind.desktop);
  SourinCore.debugCallAsyncTransport = backend.call;
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 1100);
  addTearDown(() {
    SourinCore.debugCallAsyncTransport = null;
    Device.overrideKind(null);
    DiskCache.debugResetForTest();
    UiPrefs.debugResetForTest();
    ProxyCache.invalidate();
    SourceDiscoveryService.current.value = null;
    tester.view.reset();
  });
  await tester.pumpWidget(_host(backend));
  await tester.pumpAndSettle();
  await tester.ensureVisible(find.text('源'));
  await tester.tap(find.text('源'));
  await tester.pumpAndSettle();
  expect(find.byType(SourceManagerPage), findsOneWidget);
  await _open(tester);
}

Future<void> _open(WidgetTester tester) async {
  final more = find.byKey(const ValueKey('source-more-$_id'));
  expect(more, findsOneWidget);
  await tester.ensureVisible(more);
  await tester.tap(more);
  await tester.pumpAndSettle();
  final edit = find.text('编辑 JS');
  expect(edit, findsOneWidget);
  await tester.ensureVisible(edit);
  await tester.tap(edit);
  await tester.pumpAndSettle();
  expect(find.byType(PluginEditDialogBody), findsOneWidget);
}

Finder _editor(PluginInputKind kind) => find.descendant(
  of: find.byKey(ValueKey('plugin-edit-${kind.name}')),
  matching: find.byType(EditableText),
);

List<SemanticsNode> _nodes(WidgetTester tester) {
  final result = <SemanticsNode>[];
  final seen = <int>{};
  void visit(SemanticsNode node) {
    expect(
      seen.add(node.id),
      isTrue,
      reason: 'A live semantic node has one parent',
    );
    if (!node.isMergedIntoParent) result.add(node);
    node.visitChildren((child) {
      expect(child.parent, same(node));
      visit(child);
      return true;
    });
  }

  visit(
    tester.binding.renderViews.single.owner!.semanticsOwner!.rootSemanticsNode!,
  );
  return result;
}

String _tree(WidgetTester tester) => tester
    .binding
    .renderViews
    .single
    .owner!
    .semanticsOwner!
    .rootSemanticsNode!
    .toStringDeep();

SemanticsNode _input(
  WidgetTester tester,
  PluginInputKind kind,
  String expectedValue,
) {
  final label = kind == PluginInputKind.link ? '插件链接' : '插件 JS 源码';
  expect(
    _editor(kind),
    findsOneWidget,
    reason: 'The actual editor must finish loading',
  );
  final adapter = tester.widget<ui.TextField>(
    find.byKey(ValueKey('plugin-edit-${kind.name}')),
  );
  expect(
    adapter.decoration!.labelText,
    label,
    reason: 'Keep the original persistent visual label',
  );
  expect(find.text(label), findsOneWidget);
  final leaves = _nodes(tester).where((node) {
    final data = node.getSemanticsData();
    return data.flagsCollection.isTextField && data.label == label;
  }).toList();
  expect(
    leaves,
    hasLength(1),
    reason:
        'NAMED_EDITABLE_LEAF_REQUIRED: label must belong to the real text field, '
        'not merely its static-text sibling or a group.\n${_tree(tester)}',
  );
  final leaf = leaves.single;
  final data = leaf.getSemanticsData();
  expect(data.value, expectedValue);
  expect(data.flagsCollection.isEnabled, semantics_ui.Tristate.isTrue);
  expect(data.hasAction(semantics_ui.SemanticsAction.setText), isTrue);
  expect(data.hasAction(semantics_ui.SemanticsAction.tap), isTrue);
  expect(
    tester.widget<EditableText>(_editor(kind)).controller.text,
    expectedValue,
  );
  return leaf;
}

SemanticsNode _button(
  WidgetTester tester,
  String label, {
  bool enabled = true,
}) {
  final controls = _nodes(tester).where((node) {
    final data = node.getSemanticsData();
    return data.label == label && data.flagsCollection.isButton;
  }).toList();
  expect(controls, hasLength(1), reason: _tree(tester));
  final node = controls.single;
  expect(
    node.getSemanticsData().flagsCollection.isEnabled,
    enabled ? semantics_ui.Tristate.isTrue : semantics_ui.Tristate.isFalse,
  );
  expect(
    node.getSemanticsData().hasAction(semantics_ui.SemanticsAction.tap),
    enabled,
  );
  return node;
}

Future<void> _press(WidgetTester tester, String label) async {
  final node = _button(tester, label);
  node.owner!.performAction(node.id, semantics_ui.SemanticsAction.tap);
  await tester.pumpAndSettle();
}

Future<void> _setText(
  WidgetTester tester,
  PluginInputKind kind,
  String previous,
  String next,
) async {
  final before = _input(tester, kind, previous);
  final id = before.id;
  final parent = before.parent!.id;
  before.owner!.performAction(id, semantics_ui.SemanticsAction.setText, next);
  await tester.pumpAndSettle();
  final after = _input(tester, kind, next);
  expect(
    after.id,
    id,
    reason: 'Editing must retain the actual accessible input node',
  );
  expect(
    after.parent!.id,
    parent,
    reason: 'A value change must not reparent the editor',
  );
}

Future<void> _unmount(WidgetTester tester, _Backend backend) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
  expect(backend.unexpected, isEmpty);
  expect(tester.takeException(), isNull);
}

void main() {
  testWidgets(
    'named source leaf invokes real onChanged and Save empty-to-nonempty',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final backend = _Backend();
      try {
        await _mount(tester, backend);
        _input(tester, PluginInputKind.source, _source);
        _button(tester, '保存');
        await _setText(tester, PluginInputKind.source, _source, ' \n ');
        _button(tester, '保存', enabled: false);
        final save = tester.widget<ui.FilledButton>(
          find.descendant(
            of: find.byType(PluginEditDialogBody),
            matching: find.byType(ui.FilledButton),
          ),
        );
        expect(
          save.onPressed,
          isNull,
          reason: 'The parent dialog, not only the leaf, must rebuild',
        );
        expect(backend.writes, isEmpty);
        await _setText(tester, PluginInputKind.source, ' \n ', _changedSource);
        _button(tester, '保存');
        expect(
          tester
              .widget<ui.FilledButton>(
                find.descendant(
                  of: find.byType(PluginEditDialogBody),
                  matching: find.byType(ui.FilledButton),
                ),
              )
              .onPressed,
          isNotNull,
        );
        await _press(tester, '保存');
        expect(find.byType(PluginEditDialogBody), findsNothing);
        expect(backend.writes, [
          {
            'command': 'save_plugin_editor',
            'kind': 'source',
            'link': '',
            'source': _changedSource,
            'expectedId': _id,
            'expectedFile': _file,
          },
        ]);
        expect(backend.notifications, 1);
        expect(backend.source, _changedSource);
        await _open(tester);
        _input(tester, PluginInputKind.source, _changedSource);
      } finally {
        await _unmount(tester, backend);
        semantics.dispose();
      }
    },
  );

  testWidgets(
    'named link-source-link preserves drafts and sends original target identity',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final backend = _Backend(hasLink: true);
      const changedUrl = 'https://fixture.invalid/replacement.js';
      try {
        await _mount(tester, backend);
        _input(tester, PluginInputKind.link, _url);
        await _setText(tester, PluginInputKind.link, _url, changedUrl);
        await _press(tester, '源码');
        _input(tester, PluginInputKind.source, _source);
        final sourceController = tester
            .widget<EditableText>(_editor(PluginInputKind.source))
            .controller;
        await _setText(tester, PluginInputKind.source, _source, _changedSource);
        await _press(tester, '链接');
        _input(tester, PluginInputKind.link, changedUrl);
        await _press(tester, '源码');
        expect(
          tester
              .widget<EditableText>(_editor(PluginInputKind.source))
              .controller,
          same(sourceController),
        );
        _input(tester, PluginInputKind.source, _changedSource);
        await _press(tester, '链接');
        await _press(tester, '保存');
        expect(backend.writes, [
          {
            'command': 'save_plugin_editor',
            'kind': 'link',
            'link': changedUrl,
            'source': _changedSource,
            'expectedId': _id,
            'expectedFile': _file,
          },
        ]);
        expect(
          backend.source,
          _changedSource,
          reason: 'Inactive draft is saved independently',
        );
        await _open(tester);
        await tester.tap(_editor(PluginInputKind.source));
        await tester.pumpAndSettle();
        _input(tester, PluginInputKind.source, _changedSource);
        await tester.tap(_editor(PluginInputKind.link));
        await tester.pumpAndSettle();
        _input(tester, PluginInputKind.link, changedUrl);
        expect(backend.notifications, 1);
      } finally {
        await _unmount(tester, backend);
        semantics.dispose();
      }
    },
  );

  testWidgets(
    'named source-link-source saves both fields with source selected and preserves source id',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final backend = _Backend();
      try {
        await _mount(tester, backend);
        await _setText(tester, PluginInputKind.source, _source, _changedSource);
        await _press(tester, '链接');
        _input(tester, PluginInputKind.link, '');
        _button(tester, '保存', enabled: false);
        await _setText(tester, PluginInputKind.link, '', _url);
        await _press(tester, '源码');
        _input(tester, PluginInputKind.source, _changedSource);
        await _press(tester, '保存');
        expect(backend.writes, [
          {
            'command': 'save_plugin_editor',
            'kind': 'source',
            'link': _url,
            'source': _changedSource,
            'expectedId': _id,
            'expectedFile': _file,
          },
        ]);
        expect(backend.source, contains('@id named-input'));
        expect(backend.hasLink, isFalse);
        expect(backend.notifications, 1);
      } finally {
        await _unmount(tester, backend);
        semantics.dispose();
      }
    },
  );

  testWidgets(
    'named input host failed Save does not announce success or replace the loaded source',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final backend = _Backend()..failSourceSave = true;
      try {
        await _mount(tester, backend);
        await _setText(tester, PluginInputKind.source, _source, _changedSource);
        await _press(tester, '保存');
        expect(backend.writes, [
          {
            'command': 'save_plugin_editor',
            'kind': 'source',
            'link': '',
            'source': _changedSource,
            'expectedId': _id,
            'expectedFile': _file,
          },
        ]);
        expect(
          backend.notifications,
          0,
          reason: 'The real Settings error branch must run',
        );
        expect(backend.source, _source);
        expect(
          find.byType(PluginEditDialogBody),
          findsNothing,
          reason: 'Modal disappearance alone is not successful persistence',
        );
        await _open(tester);
        _input(tester, PluginInputKind.source, _source);
        expect(backend.writes, hasLength(1));
      } finally {
        await _unmount(tester, backend);
        semantics.dispose();
      }
    },
  );
}

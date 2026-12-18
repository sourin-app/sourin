import 'dart:ui' as semantics_ui;
import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/source_manager_page.dart';
import 'package:sourin_spike/ui/settings_page.dart';
import 'package:sourin_spike/ui/widgets/app_dialog_shell.dart';
import 'package:sourin_spike/ui/widgets/plugin_edit_dialog.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/settings_sub_page.dart';
import 'package:sourin_spike/ui/widgets/tvbox_source_panel.dart';

const _probe = 'csp_PanWebShare 探测失败：试了 1 个镜像都没打开。前 1 条失败：';
const _base = 'https://mirror.invalid/retry';
const _legacy = '$_probe$_base：HTTP 502（$_base/index.php/vod/show/id/1.html）';
const _fallback = '本次请求未完成，可重试或查看源配置';

Map<String, dynamic> _failedSource(String error) => {
  'id': 'feedback-card-0',
  'name': '网盘测试',
  'api': 'csp_PanWebShare',
  'sourceUrl': 'https://subscription.invalid/config',
  'needsSource': false,
  'lastUpdateAt': 1800000000,
  'lastUpdateOk': false,
  'lastUpdateError': error,
};

class _Backend {
  final writes = <Map<String, dynamic>>[];
  final enabled = <String, bool>{};
  int count = 4;
  int notifications = 0;
  String? tvboxError;
  Future<dynamic> call(String command, Map<String, dynamic>? args) async {
    switch (command) {
      case 'list_providers':
        return [
          for (var i = 0; i < count; i++)
            {
              'id': 'feedback-card-$i',
              'name': i == 0 ? '完整的较长来源名称用于检查紧凑卡片仍然可辨认' : '来源 $i',
              'kind': tvboxError == null ? 'js' : 'tvbox',
              'enabled': enabled['feedback-card-$i'] ?? i.isEven,
              'capabilities': {'vod': true, 'search': true},
            },
        ];
      case 'source_catalog_get':
        return {'origins': <dynamic>[], 'groups': <dynamic>[]};
      case 'list_plugins':
        return {
          'plugins': [
            if (tvboxError == null)
              for (var i = 0; i < count; i++)
                {
                  'id': 'feedback-card-$i',
                  'name': '来源 $i',
                  'file': 'fixture-$i.js',
                  'loaded': true,
                },
          ],
          'failed': <dynamic>[],
        };
      case 'list_tvbox_sources':
        return {'sources': [if (tvboxError != null) _failedSource(tvboxError!)]};
      case 'read_plugin':
        return '// @id feedback-card-0\nexport default {}';
      case 'read_plugin_editor':
        return {'kind': 'link', 'link': 'https://fixture.invalid/original.js', 'source': '// @id feedback-card-0\nexport default {}'};
      case 'list_plugin_sources':
        return {
          'sources': {'feedback-card-0': 'https://fixture.invalid/original.js'},
        };
      case 'list_skip_markers':
      case 'restore_failures':
      case 'global_proxy_migration_choices':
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
      case 'install_plugin':
        writes.add({'command': command, ...?args});
        return {'id': 'feedback-card-0', 'name': '来源 0', 'version': '2'};
      case 'save_plugin_source':
        writes.add({'command': command, ...?args});
        return 1;
      case 'set_provider_enabled':
        writes.add({'command': command, ...?args});
        enabled[args!['id'] as String] = args['enabled'] as bool;
        return true;
      default:
        throw StateError('Unexpected core command: $command');
    }
  }
}

Widget _host(Widget child, Brightness brightness) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    theme: theme,
    builder: (_, child) => AppThemeHost(data: theme, child: child!),
    home: AppScaffold(child: child),
  );
}

Future<_Backend> _mount(
  WidgetTester tester, {
  Size size = const Size(1280, 1100),
  bool settings = false,
  int count = 4,
  String? tvboxError,
  Brightness brightness = Brightness.light,
}) async {
  DiskCache.debugResetForTest();
  UiPrefs.debugResetForTest();
  ProxyCache.invalidate();
  SourceDiscoveryService.current.value = null;
  Device.overrideKind(
    size.width < 640 ? DeviceKind.touchOnly : DeviceKind.desktop,
  );
  final b = _Backend()
    ..count = count
    ..tvboxError = tvboxError;
  SourinCore.debugCallAsyncTransport = b.call;
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  addTearDown(() {
    SourinCore.debugCallAsyncTransport = null;
    Device.overrideKind(null);
    DiskCache.debugResetForTest();
    UiPrefs.debugResetForTest();
    ProxyCache.invalidate();
    SourceDiscoveryService.current.value = null;
  });
  final child = settings
      ? SettingsPage(onProvidersChanged: () => b.notifications++)
      : SourceManagerPage(
          onSourcesChanged: () => b.notifications++,
          onImportTvbox: () async {},
          onPasteJs: () async {},
          onEditProvider: (_) async {},
          onConfigureProvider: (_) async {},
          onRemoveProvider: (_) async {},
        );
  await tester.pumpWidget(_host(child, brightness));
  await tester.pumpAndSettle();
  if (settings) {
    await tester.ensureVisible(find.text('源'));
    await tester.tap(find.text('源'));
    await tester.pumpAndSettle();
  }
  return b;
}

Finder _card(int i) => find.byKey(ValueKey('managed-source-feedback-card-$i'));
Future<void> _finish(WidgetTester tester) async {
  expect(tester.takeException(), isNull);
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
}

void main() {
  void expectFailureHint(WidgetTester tester, String key, String summary, {Finder? within}) {
    final byKey = find.byKey(ValueKey(key));
    final line = within == null ? byKey : find.descendant(of: within, matching: byKey);
    expect(tester.widget<Text>(line).data, '上次订阅更新失败 ${tvboxShortTime(1800000000)}');
    final tooltip = find.ancestor(of: line, matching: find.byType(ui.Tooltip));
    final expected = '订阅更新失败：$summary';
    expect(tester.widget<ui.Tooltip>(tooltip).message, expected);
    final semantic = find.ancestor(
      of: line,
      matching: find.byWidgetPredicate(
        (widget) => widget is Semantics && widget.properties.tooltip != null,
      ),
    );
    expect(tester.widget<Semantics>(semantic.first).properties.tooltip, expected);
  }

  testWidgets('TVBox failure hint in settings hides old mirror addresses', (tester) async {
    final backend = await _mount(tester, settings: true, count: 1, tvboxError: _legacy);
    await tester.tap(find.byKey(const ValueKey('source-configure-feedback-card-0')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('source-settings-modal-feedback-card-0')), findsOneWidget);
    expectFailureHint(tester, 'tvbox-updated-line', '源请求返回 HTTP 502');
    expect(backend.writes, isEmpty);
    await _finish(tester);
  });

  testWidgets('siblings show the shared subscription failure, not individual health', (tester) async {
    const error = '${_probe}镜像 1：HTTP 567';
    final siblings = [
      for (final (id, api) in [('pan', 'csp_PanWebShare'), ('cms', 'https://cms.invalid/api')])
        TvboxSourceInfo.fromJson({..._failedSource(error), 'id': id, 'api': api}),
    ];
    await tester.pumpWidget(_host(SingleChildScrollView(
      child: Column(children: [
        for (final info in siblings)
          TvboxSourceManagePanel(
            key: ValueKey(info.id),
            id: info.id,
            name: info.name,
            sourceUrl: info.sourceUrl,
            info: info,
          ),
      ]),
    ), Brightness.light));
    await tester.pumpAndSettle();
    for (final info in siblings) {
      expectFailureHint(tester, 'tvbox-manage-last-update', '源请求返回 HTTP 567',
          within: find.byKey(ValueKey(info.id)));
    }
    final aggregate = TvboxSourceInfo.fromJson({
      ..._failedSource(error), 'id': kTvboxAggregateId, 'api': '', 'sourceUrl': null,
    });
    expect(tvboxLastUpdateText(aggregate), '上次更新失败 ${tvboxShortTime(1800000000)}');
    expect(tvboxLastUpdateFailureHint(aggregate), '失败原因：源请求返回 HTTP 567');
    await _finish(tester);
  });

  testWidgets('TVBox failure hint in management reports only safe response facts', (tester) async {
    for (final (error, summary) in [
      (_legacy, '源请求返回 HTTP 502'),
      ('${_probe}镜像 1：HTTP 503', '源请求返回 HTTP 503'),
      ('分类接口 HTTP 429\nCookie: fake HTTP 401', '源请求返回 HTTP 429'),
      ('$_probe$_base?q=HTTP:403', _fallback),
      ('`$_base?q=test HTTP 403`', _fallback),
      ('$_probe$_base?q=test：HTTP 403（$_base?q=test/index.php/vod/show/id/1.html）', _fallback),
      ('$_probe$_base?status=：HTTP 403（$_base/index.php/vod/show/id/1.html）', _fallback),
      ('$_probe$_base：HTTP 401（https://other.invalid/index.php/vod/show/id/1.html）', _fallback),
      ('Authorization: Bearer fake HTTP 403', _fallback),
      ('Cookie: $_legacy', _fallback),
      ('X-Api-Key: csp_Example 探测失败：签名密钥未取证', _fallback),
      ('下载配置失败：连接被拒 secret=hidden', _fallback),
      ('下载配置失败：连接被拒', '下载配置失败：连接被拒'),
      ('csp_PanTianyi 探测失败：还未登录天翼账号,请前往【账号中心】登录', '请先在账号中心登录账号'),
      ('csp_PanTianyi 探测失败：还未登录天翼账号,请前往【配置中心】登录', '请先在账号中心登录账号'),
    ]) {
      final info = TvboxSourceInfo.fromJson(_failedSource(error));
      await tester.pumpWidget(_host(SingleChildScrollView(
        child: TvboxSourceManagePanel(
          id: info.id,
          name: info.name,
          sourceUrl: info.sourceUrl,
          info: info,
        ),
      ), Brightness.light));
      await tester.pumpAndSettle();
      expectFailureHint(tester, 'tvbox-manage-last-update', summary);
      expect(info.lastUpdateError, error);
    }
    await _finish(tester);
  });

  testWidgets('source filter and switches expose named original semantic actions', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      final b = await _mount(tester);
      final input = tester.getSemantics(find.bySemanticsLabel('搜索源名称'));
      expect(input.getSemanticsData().hasAction(semantics_ui.SemanticsAction.tap), isTrue);
      input.owner!.performAction(input.id, semantics_ui.SemanticsAction.tap);
      await tester.pumpAndSettle();
      final focusedInput = tester.getSemantics(find.bySemanticsLabel('搜索源名称'));
      expect(focusedInput.getSemanticsData().hasAction(semantics_ui.SemanticsAction.setText), isTrue);
      focusedInput.owner!.performAction(focusedInput.id, semantics_ui.SemanticsAction.setText, '来源 1');
      await tester.pumpAndSettle();
      expect(_card(0), findsNothing);
      expect(_card(1), findsOneWidget);
      final toggle = tester.getSemantics(find.bySemanticsLabel('启用 来源 1'));
      expect(toggle.getSemanticsData().flagsCollection.isToggled, semantics_ui.Tristate.isFalse);
      expect(toggle.getSemanticsData().hasAction(semantics_ui.SemanticsAction.tap), isTrue);
      toggle.owner!.performAction(toggle.id, semantics_ui.SemanticsAction.tap);
      await tester.pumpAndSettle();
      expect(b.writes, hasLength(1));
      expect(b.writes.single['command'], 'set_provider_enabled');
      expect(b.writes.single['id'], 'feedback-card-1');
      expect(b.writes.single['enabled'], true);
      expect(tester.getSemantics(find.bySemanticsLabel('启用 来源 1')).getSemanticsData().flagsCollection.isToggled, semantics_ui.Tristate.isTrue);
      expect(b.notifications, 1);
      await _finish(tester);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets(
    'wide cards use actual available width in source order without writes',
    (tester) async {
      final b = await _mount(tester);
      final first = tester.getRect(_card(0));
      final second = tester.getRect(_card(1));
      expect(first.top, second.top);
      expect(first.bottom, second.bottom);
      expect(second.left, greaterThan(first.right));
      expect(first.width, lessThan(450));
      expect(find.byType(miuix.MiuixCard), findsWidgets);
      expect(
        find.byKey(const ValueKey('source-configure-feedback-card-0')),
        findsOneWidget,
      );
      expect(b.writes, isEmpty);
      await _finish(tester);
    },
  );
  testWidgets(
    'narrow dark cards remain single-column and long names do not overflow',
    (tester) async {
      final b = await _mount(
        tester,
        size: const Size(360, 900),
        brightness: Brightness.dark,
      );
      final first = tester.getRect(_card(0));
      await tester.ensureVisible(_card(1));
      await tester.pumpAndSettle();
      final second = tester.getRect(_card(1));
      expect(second.left, first.left);
      expect(second.width, first.width);
      expect(second.right, lessThanOrEqualTo(360));
      expect(b.writes, isEmpty);
      await _finish(tester);
    },
  );
  testWidgets('many cards stay lazy and exact provider ID owns the switch', (
    tester,
  ) async {
    final b = await _mount(tester, count: 120);
    expect(
      find
          .byWidgetPredicate(
            (w) =>
                w.key is ValueKey<String> &&
                (w.key as ValueKey<String>).value.startsWith(
                  'managed-source-feedback-card-',
                ),
          )
          .evaluate()
          .length,
      lessThan(120),
    );
    final target = find.byKey(const ValueKey('source-enabled-feedback-card-0'));
    await tester.tap(target);
    await tester.pumpAndSettle();
    expect(b.writes.single['id'], 'feedback-card-0');
    expect(b.writes.single['enabled'], false);
    expect(tester.widget<ui.Switch>(target).value, isFalse);
    expect(b.notifications, 1);
    await _finish(tester);
  });
  testWidgets(
    'last failed operation is visible and a different resource success cannot hide it',
    (tester) async {
      final b = await _mount(tester);
      await tester.runAsync(() async {
        // This test observes the UI projection only. Clear the directory rather
        // than borrowing any other test's cache, and drive real async work here.
        DiskCache.debugResetForTest();
        await SourceHealthStore.instance.load();
        try {
          await SourceHealthStore.instance.track<void>(
            'feedback-card-0',
            SourceOperation.categories,
            () async {
              throw SourinCoreException(
                'HTTP 403 https://fixture.invalid/private?token=fixture-secret',
                'other',
              );
            },
            resource: 'failed-category',
          );
        } catch (_) {}
        await SourceHealthStore.instance.flush();
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('HTTP 403'), findsWidgets);
      expect(find.textContaining('fixture-secret'), findsNothing);
      expect(tester.getRect(_card(0)).bottom, tester.getRect(_card(1)).bottom);
      await tester.runAsync(() async {
        await SourceHealthStore.instance.track<void>(
          'feedback-card-0',
          SourceOperation.categories,
          () async {},
          resource: 'other-category',
        );
        await SourceHealthStore.instance.flush();
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('HTTP 403'), findsWidgets);
      expect(tester.getRect(_card(0)).bottom, tester.getRect(_card(1)).bottom);
      expect(b.writes, isEmpty);
      await _finish(tester);
    },
  );
  testWidgets(
    'real Settings configure entry mounts a Modal rather than a second subpage',
    (tester) async {
      final b = await _mount(tester, settings: true, count: 1);
      final pages = find.byType(SettingsSubPage).evaluate().length;
      await tester.tap(
        find.byKey(const ValueKey('source-configure-feedback-card-0')),
      );
      await tester.pumpAndSettle();
      final modal = find.byKey(
        const ValueKey('source-settings-modal-feedback-card-0'),
      );
      expect(modal, findsOneWidget);
      expect(tester.widget(modal), isA<AppDialogShell>());
      expect(find.byType(SettingsSubPage).evaluate().length, pages);
      expect(
        find.descendant(of: modal, matching: find.byType(miuix.MiuixCard)),
        findsWidgets,
      );
      expect(b.writes, isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(modal, findsNothing);
      expect(b.notifications, 0);
      await _finish(tester);
    },
  );
  testWidgets(
    'source manager install uses the same independent link and JS form',
    (tester) async {
      final b = await _mount(tester, settings: true, count: 1);
      await tester.ensureVisible(find.text('安装 JS'));
      await tester.tap(find.text('安装 JS'));
      await tester.pumpAndSettle();
      expect(find.byType(PluginEditDialogBody), findsOneWidget);
      final link = find.descendant(of: find.byKey(const ValueKey('plugin-edit-link')), matching: find.byType(EditableText));
      final source = find.descendant(of: find.byKey(const ValueKey('plugin-edit-source')), matching: find.byType(EditableText));
      expect(link, findsOneWidget);
      expect(source, findsOneWidget);
      await tester.enterText(link, 'https://fixture.invalid/new.js');
      await tester.enterText(source, '// independent local draft');
      await tester.tap(find.text('链接'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('安装'));
      await tester.pumpAndSettle();
      expect(b.writes.single, {'command': 'save_plugin_editor', 'kind': 'link', 'link': 'https://fixture.invalid/new.js', 'source': '// independent local draft'});
      expect(b.notifications, 1);
      await _finish(tester);
    },
  );
  testWidgets(
    'existing URL save sends expected ID and both independent fields',
    (tester) async {
      final b = await _mount(tester, settings: true, count: 1);
      await tester.tap(find.byKey(const ValueKey('source-more-feedback-card-0')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('编辑 JS'));
      await tester.pumpAndSettle();
      expect(find.byType(PluginEditDialogBody), findsOneWidget);
      final editor = find.descendant(
        of: find.byKey(const ValueKey('plugin-edit-link')),
        matching: find.byType(EditableText),
      );
      await tester.enterText(editor, 'https://fixture.invalid/replacement.js');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      final write = b.writes.single;
      expect(write['command'], 'save_plugin_editor');
      expect(write['kind'], 'link');
      expect(write['link'], 'https://fixture.invalid/replacement.js');
      expect(write['expectedId'], 'feedback-card-0');
      expect(write['expectedFile'], 'fixture-0.js');
      expect(write['source'], '// @id feedback-card-0\nexport default {}');
      expect(b.notifications, 1);
      await _finish(tester);
    },
  );
}

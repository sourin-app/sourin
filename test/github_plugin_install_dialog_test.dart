import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/plugin_marketplace.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/app_dialog_shell.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';
import 'package:sourin_spike/ui/widgets/overlay_motion.dart';
import 'package:sourin_spike/ui/widgets/github_plugin_install_dialog.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

String _url(String id) => 'https://fixture.invalid/$id.js';

Map<String, String> _entry(String id, {bool withId = true}) => {
  if (withId) 'id': id,
  'name': '插件$id',
  'path': '$id.js',
  'url': _url(id),
};

Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label);
  await tester.ensureVisible(target.first);
  await tester.pumpAndSettle();
  await tester.tap(target.first);
  await tester.pumpAndSettle();
}

Map<String, Object> _registry(String id) => {
  'id': id,
  'name': '仓库$id',
  'input': 'owner/$id',
  'enabled': true,
};

Map<String, Object> _market(String id, String registry) => {
  ..._entry(id),
  'registry_id': registry,
  'registry_name': '仓库$registry',
};

Future<void> _tapKey(WidgetTester tester, String key) async {
  final target = find.byKey(ValueKey(key));
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _open(
  WidgetTester tester, {
  ValueChanged<bool?>? onClose,
  bool market = false,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = market
      ? const Size(1180, 900)
      : const Size(380, 720);
  addTearDown(tester.view.reset);
  final theme = AppTheme.themeFor(Brightness.light);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      builder: (_, child) => AppThemeHost(
        data: theme,
        child: ToastHost(child: child!),
      ),
      home: Scaffold(
        body: Builder(
          builder: (context) => GestureDetector(
            onTap: () async {
              final changed = await showGithubPluginInstallDialog(context);
              onClose?.call(changed);
            },
            child: const Text('打开'),
          ),
        ),
      ),
    ),
  );
  await _tap(tester, '打开');
  if (market) return;
  await tester.enterText(
    find.byKey(const ValueKey('github-plugin-repo')),
    'owner/repo',
  );
  await tester.pump();
}

ui.Checkbox _check(WidgetTester tester, String id) => tester.widget<ui.Checkbox>(
  find.byKey(ValueKey('plugin-check:${_url(id)}')),
);

void main() {
  tearDown(() => SourinCore.debugCallAsyncTransport = null);

  test('插件版本按语义化规则比较，构建信息、无效版本与降级不触发更新', () {
    expect(isNewerPluginVersion('1.10.0', 'v1.9.0'), isTrue);
    expect(isNewerPluginVersion('1.0.0', '1.0.0-rc.2'), isTrue);
    expect(isNewerPluginVersion('1.0.0-alpha.10', '1.0.0-alpha.2'), isTrue);
    expect(isNewerPluginVersion('1.0.0-alpha10', '1.0.0-alpha2'), isFalse);
    expect(isNewerPluginVersion('1.0.0+build.2', '1.0.0+build.1'), isFalse);
    expect(isNewerPluginVersion('2.0.0-rc.1', '2.0.0'), isFalse);
    expect(isNewerPluginVersion('invalid', '1.0.0'), isFalse);
    expect(isNewerPluginVersion('2.0.0', ''), isFalse);
  });

  testWidgets('多仓聚合：同来源按版本更新，异源同 ID 与示例禁装，默认按可更新优先排序', (tester) async {
    final versions = {'one': '1.9.0', 'two': '2.0.0-rc.2', 'three': '1.0.0'};
    final writes = <Map<String, dynamic>>[];
    final mutations = <String>[];
    final sources = {
      for (final id in versions.keys) id: _url(id),
      'demo': _url('demo'),
    };
    var reject = true;
    bool? changed;
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      switch (cmd) {
        case 'plugin_registries_list':
          return [_registry('A'), _registry('B')];
        case 'plugin_marketplace_index':
          return {
            'plugins': [
              {..._market('demo', 'A'), 'version': '3.0.0'},
              {..._market('three', 'A'), 'version': '1.0.0+build.1'},
              {
                ..._market('one', 'A'),
                'version': '1.10.0',
                'description': '聚合公开内容',
                'type': 'pan',
                'csp': ['csp_Alpha'],
              },
              {..._market('other', 'B'), 'id': 'one', 'version': '9.0.0'},
              {..._market('two', 'B'), 'version': '2.0.0'},
            ],
            'failures': [
              {
                'id': 'C',
                'name': '离线仓库',
                'message': 'HTTP 403 internal detail',
              },
            ],
          };
        case 'list_plugins':
          return {
            'plugins': [
              for (final e in versions.entries)
                {'id': e.key, 'version': e.value},
              {'id': 'demo', 'version': '1.0.0'},
            ],
          };
        case 'list_plugin_sources':
          return {'sources': sources};
        case 'plugin_marketplace_mirror_get':
          return {'mirrorPrefix': ''};
        case 'source_catalog_get':
          return {'version': 1, 'origins': [], 'groups': []};
        case 'update_plugin_from_source':
          writes.add(args!);
          if (args['id'] == 'two' && reject) {
            throw StateError('unexpected source');
          }
          versions[args['id'] as String] = args['expected_version'] as String;
          return {'updated': true, 'version': args['expected_version']};
        default:
          mutations.add(cmd);
          throw StateError(cmd);
      }
    };
    await _open(tester, market: true, onClose: (v) => changed = v);
    expect(find.text('扩展市场'), findsOneWidget);
    expect(find.textContaining('离线仓库'), findsOneWidget);
    expect(find.textContaining('internal detail'), findsNothing);
    expect(find.text('聚合公开内容'), findsOneWidget);
    expect(find.text('可更新 v1.9.0 → v1.10.0'), findsOneWidget);
    expect(find.text('已在其他仓库安装（来源：仓库A）'), findsOneWidget);
    expect(find.text('示例 · 仅查看'), findsOneWidget);

    // 排序校验：可更新项 one 排在示例项 demo 之前
    final oneY = tester.getTopLeft(find.byKey(ValueKey('plugin:${_url('one')}'))).dy;
    final demoY = tester.getTopLeft(find.byKey(ValueKey('plugin:${_url('demo')}'))).dy;
    expect(oneY, lessThan(demoY));

    // 异源与示例均无安装或更新按钮
    expect(find.byKey(ValueKey('plugin-install:${_url('other')}')), findsNothing);
    expect(find.byKey(ValueKey('plugin-install:${_url('demo')}')), findsNothing);
    expect(find.byKey(ValueKey('plugin-update:${_url('demo')}')), findsNothing);

    await _tapKey(tester, 'marketplace-update-all');
    expect(writes, [
      {
        'id': 'one',
        'expected_source_url': _url('one'),
        'expected_version': '1.10.0',
      },
      {
        'id': 'two',
        'expected_source_url': _url('two'),
        'expected_version': '2.0.0',
      },
    ]);
    expect(find.text('已安装 v1.10.0'), findsOneWidget);
    expect(find.text('可更新 v2.0.0-rc.2 → v2.0.0'), findsOneWidget);

    reject = false;
    await _tapKey(tester, 'plugin-update:${_url('two')}');
    expect(find.text('已安装 v2.0.0'), findsOneWidget);
    expect(find.byKey(const ValueKey('marketplace-update-all')), findsNothing);
    expect(writes.map((v) => v['id']), ['one', 'two', 'two']);
    expect(mutations, isEmpty, reason: '不得卸载、重装、改写配置或清空登录态');

    await _tap(tester, '完成');
    expect(changed, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('单卡直装留在市场，点击卡片可查看完整详情与 CSP 能力，支持状态筛选', (tester) async {
    final installs = <Map<String, dynamic>>[];
    bool? changed;
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      switch (cmd) {
        case 'plugin_registries_list':
          return [_registry('A')];
        case 'plugin_marketplace_index':
          return {
            'plugins': [
              {
                ..._market('alpha', 'A'),
                'name': '扩展甲',
                'version': '1.2.0',
                'description': '提供完整多能力支持的扩展组件',
                'type': 'vod',
                'csp': ['AlphaOne', 'AlphaTwo', 'AlphaThree'],
                'sha256': 'a' * 64,
              },
              {
                ..._market('beta', 'A'),
                'name': '扩展乙',
                'version': '1.0.0',
                'description': '已安装的扩展',
                'type': 'pan',
              },
            ],
            'failures': [],
          };
        case 'list_plugins':
          return {
            'plugins': [
              {'id': 'beta', 'version': '1.0.0'},
            ],
          };
        case 'list_plugin_sources':
          return {
            'sources': {'beta': _url('beta')},
          };
        case 'plugin_marketplace_mirror_get':
          return {'mirrorPrefix': ''};
        case 'source_catalog_get':
          return {'version': 1, 'origins': [], 'groups': []};
        case 'install_plugin':
          installs.add(args!);
          return {'id': 'alpha', 'version': '1.2.0'};
        default:
          throw StateError(cmd);
      }
    };

    await _open(tester, market: true, onClose: (v) => changed = v);
    expect(find.text('扩展甲'), findsOneWidget);
    expect(find.text('扩展乙'), findsOneWidget);

    // 状态筛选：仅看未安装
    await _tapKey(tester, 'market-status-installable');
    expect(find.text('扩展甲'), findsOneWidget);
    expect(find.text('扩展乙'), findsNothing);

    // 状态筛选：仅看已安装
    await _tapKey(tester, 'market-status-installed');
    expect(find.text('扩展甲'), findsNothing);
    expect(find.text('扩展乙'), findsOneWidget);

    // 切回全部状态，点击卡片打开详情弹窗
    await _tapKey(tester, 'market-status-all');
    await _tap(tester, '扩展甲');
    expect(find.text('支持的站点能力（3）'), findsOneWidget);
    expect(find.text('@csp AlphaThree'), findsOneWidget);
    expect(find.text('SHA-256 已校验'), findsOneWidget);
    await _tap(tester, '关闭');

    // 单卡直装（留在市场内不关闭，按钮自动变为已安装态）
    await _tapKey(tester, 'plugin-install:${_url('alpha')}');
    expect(installs.length, 1);
    expect(installs.single['manifestId'], 'alpha');
    expect(find.text('扩展市场'), findsOneWidget);
    expect(find.byKey(ValueKey('plugin-install:${_url('alpha')}')), findsNothing);
    expect(find.text('完成'), findsOneWidget);

    await _tap(tester, '完成');
    expect(changed, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('来源、关键词、类别筛选生效，刷新不复用过时结果', (tester) async {
    final pending = Completer<Object>();
    var refreshes = 0;
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      if (cmd == 'plugin_registries_list') {
        return [_registry('A'), _registry('B')];
      }
      if (cmd == 'list_plugins') return {'plugins': []};
      if (cmd == 'list_plugin_sources') return {'sources': {}};
      if (cmd == 'plugin_marketplace_mirror_get') return {'mirrorPrefix': ''};
      if (cmd == 'source_catalog_get') {
        return {'version': 1, 'origins': [], 'groups': []};
      }
      if (cmd != 'plugin_marketplace_index') throw StateError(cmd);
      if (args?['refresh'] == true && ++refreshes == 1) return pending.future;
      return {
        'plugins': [
          {..._market('one', 'A'), 'type': 'pan', 'description': '支持登录与浏览'},
          {..._market('two', 'B'), 'login_required': true},
          {..._market('three', 'A'), 'description': '公开条目'},
        ],
        'failures': [],
      };
    };
    await _open(tester, market: true);
    await _tapKey(tester, 'registry:B');
    expect(find.text('插件one'), findsNothing);
    expect(find.text('插件two'), findsOneWidget);
    await _tapKey(tester, 'registry:B');

    await _tap(tester, '需登录');
    expect(find.text('插件one'), findsNothing);
    expect(find.text('插件two'), findsOneWidget);

    await _tap(tester, '通用源');
    expect(find.text('插件three'), findsOneWidget);
    expect(find.text('插件two'), findsNothing);

    await _tap(tester, '全部');
    await tester.enterText(
      find.byKey(const ValueKey('github-plugin-repo')),
      '公开',
    );
    await tester.pumpAndSettle();
    expect(find.text('插件three'), findsOneWidget);
    expect(find.text('插件one'), findsNothing);

    await tester.enterText(
      find.byKey(const ValueKey('github-plugin-repo')),
      '',
    );
    await tester.pumpAndSettle();

    await _tapKey(tester, 'marketplace-refresh');
    await _tapKey(tester, 'marketplace-refresh');
    pending.complete({
      'plugins': [_market('stale', 'A')],
      'failures': [],
    });
    await tester.pumpAndSettle();
    expect(refreshes, 2);
    expect(find.text('插件stale'), findsNothing);
    expect(find.text('插件one'), findsOneWidget);
    await _tap(tester, '取消');
  });

  testWidgets('GitHub 发现分页与预览不保存；加入市场源后可在市场源管理中启停与移除', (tester) async {
    final queries = <Map<String, dynamic>>[];
    final registries = <Map<String, Object>>[];
    final old = Completer<Object>();
    final changes = <Map<String, dynamic>>[];
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      switch (cmd) {
        case 'plugin_registries_list':
          return registries;
        case 'plugin_marketplace_mirror_get':
          return {'mirrorPrefix': ''};
        case 'source_catalog_get':
          return {'version': 1, 'origins': [], 'groups': []};
        case 'plugin_marketplace_search_github':
          queries.add(args!);
          if (args['query'] == 'topic:sourin-plugin') return old.future;
          return {
            'items': [
              {
                'full_name': 'owner/repo${args['page']}',
                'description': '公开仓库',
                'stargazers_count': 7,
                'default_branch': 'main',
                'updated_at': '2026-01-01T00:00:00Z',
              },
            ],
            'total_count': 2,
          };
        case 'list_github_repo_plugins':
          return [_entry('one')];
        case 'list_plugins':
          return {'plugins': []};
        case 'list_plugin_sources':
          return {'sources': {}};
        case 'plugin_registries_add':
          changes.add(args!);
          registries.add(_registry('A'));
          return registries.single;
        case 'plugin_marketplace_index':
          return {
            'plugins': [_market('one', 'A')],
            'failures': [],
          };
        case 'plugin_registries_set_enabled':
          changes.add(args!);
          registries.single['enabled'] = args['enabled'] as bool;
          return true;
        case 'plugin_registries_remove':
          changes.add(args!);
          registries.clear();
          return true;
        default:
          throw StateError(cmd);
      }
    };
    await _open(tester, market: true);
    await _tapKey(tester, 'market-tab-search');
    await tester.enterText(
      find.byKey(const ValueKey('github-plugin-repo')),
      'plugin',
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    old.complete({
      'items': [
        {'full_name': 'owner/stale'},
      ],
      'total_count': 1,
    });
    await tester.pumpAndSettle();
    expect(find.text('owner/stale'), findsNothing);
    expect(find.text('★ 7 · main · 2026-01-01'), findsOneWidget);

    await _tap(tester, '加载更多');
    expect(queries, [
      {'query': 'topic:sourin-plugin', 'page': 1},
      {'query': 'plugin', 'page': 1},
      {'query': 'plugin', 'page': 2},
    ]);
    expect(find.text('owner/repo2'), findsOneWidget);

    await tester.tap(find.text('查看插件').last);
    await tester.pumpAndSettle();
    expect(find.text('安装 (1)'), findsOneWidget);
    expect(registries, isEmpty);

    await _tap(tester, '加入市场源');
    expect(find.text('插件one'), findsOneWidget);

    // 打开市场源与加速设置弹窗执行停用、启用、移除
    await _tapKey(tester, 'marketplace-manage-registries');
    await _tapKey(tester, 'registry-toggle:A');
    expect(find.text('已停用'), findsOneWidget);
    await _tapKey(tester, 'registry-toggle:A');
    await _tapKey(tester, 'registry-remove:A');
    await _tap(tester, '确认移除');
    await _tap(tester, '完成');

    expect(find.text('插件one'), findsNothing);
    expect(changes, [
      {'input': 'owner/repo2'},
      {'id': 'A', 'enabled': false},
      {'id': 'A', 'enabled': true},
      {'id': 'A'},
    ]);
    await _tap(tester, '取消');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('批量选择模式：同 ID 未安装插件不隐式全选，手动切换冲突仓库后顺序安装', (tester) async {
    final installs = <String>[];
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      switch (cmd) {
        case 'plugin_registries_list':
          return [_registry('A'), _registry('B')];
        case 'plugin_marketplace_index':
          return {
            'plugins': [
              _market('one', 'A'),
              {..._market('other', 'B'), 'id': 'one'},
              _market('two', 'B'),
            ],
            'failures': [],
          };
        case 'list_plugins':
          return {'plugins': []};
        case 'list_plugin_sources':
          return {'sources': {}};
        case 'plugin_marketplace_mirror_get':
          return {'mirrorPrefix': ''};
        case 'source_catalog_get':
          return {'version': 1, 'origins': [], 'groups': []};
        case 'install_plugin':
          expect(args?['newOnly'], true);
          installs.add(args!['url'] as String);
          return {'id': args['manifestId']};
        default:
          throw StateError(cmd);
      }
    };
    await _open(tester, market: true);
    await _tapKey(tester, 'market-batch-toggle');
    await _tap(tester, '全选');
    expect(find.text('安装 (1)'), findsOneWidget);
    await _tap(tester, '插件one');
    await _tap(tester, '插件other');
    expect(_check(tester, 'one').value, isFalse);
    expect(_check(tester, 'other').value, isTrue);
    await _tap(tester, '安装 (2)');
    expect(installs, [_url('other'), _url('two')]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('TV 按键操作市场分区入口，离开后忽略迟到的远端响应', (tester) async {
    Device.overrideKind(DeviceKind.tv);
    addTearDown(() => Device.overrideKind(null));
    final pending = Completer<Object>();
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      if (cmd == 'plugin_registries_list') return [];
      if (cmd == 'plugin_marketplace_index') {
        return {'plugins': [], 'failures': []};
      }
      if (cmd == 'plugin_marketplace_mirror_get') return {'mirrorPrefix': ''};
      if (cmd == 'source_catalog_get') {
        return {'version': 1, 'origins': [], 'groups': []};
      }
      if (cmd == 'plugin_marketplace_search_github') return pending.future;
      throw StateError(cmd);
    };
    await _open(tester, market: true);
    FocusNode labelNode(String label) {
      final node = Focus.of(tester.element(find.text(label)));
      return [
        node,
        ...node.ancestors,
      ].firstWhere((n) => n.canRequestFocus && !n.skipTraversal);
    }

    labelNode('插件').requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(labelNode('GitHub 发现').hasPrimaryFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('正在读取扩展市场…'), findsOneWidget);
    await _tap(tester, '取消');
    pending.completeError(StateError('late'));
    await tester.pumpAndSettle();
    expect(find.textContaining('未能搜索'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('回车仅预览，按本机 ID 和安装链接识别已装，只默认勾选唯一可装项', (tester) async {
    final requests = <Map<String, dynamic>>[];
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      switch (cmd) {
        case 'plugin_registries_list':
          return [];
        case 'list_github_repo_plugins':
          expect(args?['repo'], 'owner/repo');
          return [_entry('one'), _entry('two', withId: false), _entry('three')];
        case 'list_plugins':
          return {
            'plugins': [
              {'id': 'one', 'upstream': _url('three')},
              {'id': 'old'},
            ],
          };
        case 'list_plugin_sources':
          return {
            'sources': {'old': _url('two')},
          };
        case 'plugin_marketplace_mirror_get':
          return {'mirrorPrefix': ''};
        case 'source_catalog_get':
          return {'version': 1, 'origins': [], 'groups': []};
        case 'install_plugin':
          requests.add(args!);
          return {'id': 'three'};
        default:
          throw StateError(cmd);
      }
    };
    await _open(tester);
    expect(find.textContaining('本机运行'), findsOneWidget);
    expect(find.textContaining('信任'), findsOneWidget);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
    expect(find.text('已安装'), findsNWidgets(2));
    expect(_check(tester, 'three').value, isTrue);
    await _tap(tester, '安装 (1)');
    expect(requests, [
      {'url': _url('three'), 'newOnly': true, 'manifestId': 'three'},
    ]);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('批量安装遇到冲突仍顺序继续，保留失败项且重试不重装成功项', (tester) async {
    final pending = <String>[];
    final installed = <String>[];
    final requests = <Map<String, dynamic>>[];
    var conflict = true;
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      if (cmd == 'plugin_registries_list') return [];
      if (cmd == 'plugin_marketplace_mirror_get') return {'mirrorPrefix': ''};
      if (cmd == 'source_catalog_get') {
        return {'version': 1, 'origins': [], 'groups': []};
      }
      if (cmd == 'list_github_repo_plugins') {
        return [_entry('one'), _entry('two', withId: false)];
      }
      if (cmd == 'list_plugins') return {'plugins': []};
      if (cmd == 'list_plugin_sources') return {'sources': {}};
      if (cmd != 'install_plugin') throw StateError(cmd);
      requests.add(args!);
      final id = args['url'] == _url('one') ? 'one' : 'two';
      expect(pending, isEmpty);
      pending.add(id);
      await Future<void>.value();
      pending.remove(id);
      if (id == 'one' && conflict) {
        throw SourinCoreException('conflict: internal detail', 'other');
      }
      installed.add(id);
      return {'id': id, 'name': '插件$id'};
    };
    bool? changed;
    await _open(tester, onClose: (value) => changed = value);
    await _tap(tester, '查看插件');
    expect(installed, isEmpty);
    await _tapKey(tester, 'market-batch-toggle');
    await _tap(tester, '全选');
    await _tap(tester, '安装 (2)');
    expect(installed, ['two']);
    expect(
      find.descendant(
        of: find.byKey(ValueKey('plugin:${_url('two')}')),
        matching: find.text('已安装'),
      ),
      findsOneWidget,
    );
    expect(_check(tester, 'one').value, isTrue);
    expect(find.textContaining('重试'), findsOneWidget);
    expect(find.textContaining('internal detail'), findsNothing);
    conflict = false;
    await _tap(tester, '安装 (1)');
    expect(installed, ['two', 'one']);
    final one = {'url': _url('one'), 'newOnly': true, 'manifestId': 'one'};
    expect(requests, [
      one,
      {'url': _url('two'), 'newOnly': true},
      one,
    ]);
    expect(changed, isTrue);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  test('单文件预览保留有效 HTTPS 地址并丢弃非安全地址和重复项', () async {
    const url = 'https://fixture.invalid/file.js';
    SourinCore.debugCallAsyncTransport = (cmd, args) async => [
      {'name': '文件', 'url': url},
      {'name': '文件', 'url': url},
      {'url': 'file:///invalid.js'},
    ];
    final entries = await SourinApi.listGithubRepoPlugins(url);
    expect(entries.single.url, url);
    expect(entries.single.id, isNull);
  });

  testWidgets('零配置打开默认展示社区插件，搜索框默认仅筛选不发起远端搜索', (tester) async {
    final githubSearches = <String>[];
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      switch (cmd) {
        case 'plugin_registries_list':
          return [];
        case 'plugin_marketplace_mirror_get':
          return {'mirrorPrefix': ''};
        case 'source_catalog_get':
          return {'version': 1, 'origins': [], 'groups': []};
        case 'plugin_marketplace_index':
          return {
            'plugins': [
              {
                ..._entry('cloud-alpha'),
                'name': '云盘组件甲',
                'type': 'pan',
                'description': '扫码与个人空间浏览',
                'registry_id': 'community:demo/pan-kit',
                'registry_name': 'demo/pan-kit',
                'community': true,
              },
              {
                ..._entry('media-beta'),
                'name': '通用媒体组件乙',
                'type': 'vod',
                'description': '公开条目检索',
                'registry_id': 'community:demo/vod-kit',
                'registry_name': 'demo/vod-kit',
                'community': true,
              },
            ],
            'failures': [],
          };
        case 'plugin_marketplace_search_github':
          githubSearches.add(args?['query'] as String? ?? '');
          return {'items': [], 'total_count': 0};
        case 'list_plugins':
          return {'plugins': []};
        case 'list_plugin_sources':
          return {'sources': {}};
        default:
          throw StateError(cmd);
      }
    };
    await _open(tester, market: true);
    expect(find.byKey(const ValueKey('market-tab-plugins')), findsOneWidget);
    expect(find.text('云盘组件甲'), findsOneWidget);
    expect(find.text('通用媒体组件乙'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('github-plugin-repo')),
      '云盘',
    );
    await tester.pumpAndSettle();
    expect(find.text('云盘组件甲'), findsOneWidget);
    expect(find.text('通用媒体组件乙'), findsNothing);
    expect(githubSearches, isEmpty);
    await _tap(tester, '取消');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('支持按 CSP 能力筛选，单卡安装失败时给出网络原因而非误报同名冲突', (tester) async {
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      switch (cmd) {
        case 'plugin_registries_list':
          return [];
        case 'plugin_marketplace_mirror_get':
          return {'mirrorPrefix': ''};
        case 'source_catalog_get':
          return {'version': 1, 'origins': [], 'groups': []};
        case 'plugin_marketplace_index':
          return {
            'plugins': [
              {
                ..._entry('csp-alpha'),
                'name': '能力插件甲',
                'type': 'vod',
                'csp': ['csp_DemoSite'],
                'registry_id': 'community:demo/csp-kit',
                'registry_name': 'demo/csp-kit',
                'community': true,
              },
              {
                ..._entry('plain-beta'),
                'name': '普通插件乙',
                'type': 'vod',
                'registry_id': 'community:demo/vod-kit',
                'registry_name': 'demo/vod-kit',
                'community': true,
              },
            ],
            'failures': [],
          };
        case 'list_plugins':
          return {'plugins': []};
        case 'list_plugin_sources':
          return {'sources': {}};
        case 'install_plugin':
          throw SourinCoreException('无法连接插件仓库，请检查网络或代理', 'other');
        default:
          throw StateError(cmd);
      }
    };
    await _open(tester, market: true);
    await _tap(tester, 'CSP 能力');
    expect(find.text('能力插件甲'), findsOneWidget);
    expect(find.text('普通插件乙'), findsNothing);
    expect(find.text('@csp DemoSite'), findsOneWidget);
    await _tapKey(tester, 'plugin-install:${_url('csp-alpha')}');
    expect(find.textContaining('无法连接插件仓库'), findsOneWidget);
    expect(find.textContaining('同名冲突'), findsNothing);
    await _tap(tester, '取消');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('大量缺失 CSP 折叠为摘要条支持一键补齐与查看全部', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(980, 760);
    addTearDown(tester.view.reset);
    final installed = <String>[];
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      switch (cmd) {
        case 'plugin_registries_list':
          return [];
        case 'plugin_marketplace_mirror_get':
          return {'mirrorPrefix': ''};
        case 'source_catalog_get':
          return {'version': 1, 'origins': [], 'groups': []};
        case 'plugin_marketplace_index':
          return {
            'plugins': [
              {
                ..._entry('csp-hit'),
                'name': '网盘扩展甲',
                'type': 'vod',
                'description': '解析分享链接并联动网盘插件播放',
                'csp': ['AlphaSite', 'BetaSite'],
                'registry_id': 'community:demo/csp-kit',
                'registry_name': 'demo/csp-kit',
                'community': true,
              },
              {
                ..._entry('other-plugin'),
                'name': '其他通用插件',
                'type': 'vod',
                'description': '普通视频扩展',
                'registry_id': 'community:demo/csp-kit',
                'registry_name': 'demo/csp-kit',
                'community': true,
              },
            ],
            'failures': [],
          };
        case 'list_plugins':
          return {'plugins': []};
        case 'list_plugin_sources':
          return {'sources': {}};
        case 'install_plugin':
          installed.add(args!['manifestId'] as String);
          return {'id': args['manifestId'], 'version': '1.0.0'};
        default:
          throw StateError(cmd);
      }
    };
    final missing = {
      'AlphaSite',
      'BetaSite',
      for (var i = 0; i < 40; i++) 'MissingSite$i',
    };
    final theme = AppTheme.themeFor(Brightness.dark);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (_, child) => AppThemeHost(
          data: theme,
          child: ToastHost(child: child!),
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => GestureDetector(
              onTap: () => showGithubPluginInstallDialog(
                context,
                missingCsp: missing,
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await _tap(tester, '打开');
    expect(
      find.byKey(const ValueKey('github-plugin-missing-banner')),
      findsOneWidget,
    );
    expect(find.textContaining('市场可补齐 2 类'), findsOneWidget);
    expect(find.textContaining('其余 40 类暂不支持'), findsOneWidget);
    expect(find.text('网盘扩展甲'), findsOneWidget);
    expect(find.text('其他通用插件'), findsNothing);

    await _tapKey(tester, 'github-plugin-install-missing');
    expect(installed, ['csp-hit']);

    await _tapKey(tester, 'github-plugin-clear-missing');
    expect(find.text('其他通用插件'), findsOneWidget);
    await _tap(tester, '完成');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('重叠打开二级扩展市场弹窗时不会重复叠加深黑遮罩', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(960, 760);
    addTearDown(tester.view.reset);
    SourinCore.debugCallAsyncTransport = (cmd, args) async => switch (cmd) {
      'plugin_registries_list' => [],
      'plugin_marketplace_index' => {'plugins': [], 'failures': []},
      'list_plugins' => {'plugins': []},
      'list_plugin_sources' => {'sources': {}},
      'plugin_marketplace_mirror_get' => {'mirrorPrefix': ''},
      'source_catalog_get' => {'version': 1, 'origins': [], 'groups': []},
      _ => throw StateError(cmd),
    };
    final theme = AppTheme.themeFor(Brightness.dark);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (_, child) => AppThemeHost(
          data: theme,
          child: ToastHost(child: child!),
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => GestureDetector(
              onTap: () => showAppDialog<void>(
                context: context,
                builder: (outerCtx) => AppDialogShell(
                  title: '外层弹窗',
                  onClose: () => Navigator.of(outerCtx).pop(),
                  child: ui.TextButton(
                    onPressed: () => showGithubPluginInstallDialog(outerCtx),
                    child: const Text('打开市场'),
                  ),
                ),
              ),
              child: const Text('打开外层'),
            ),
          ),
        ),
      ),
    );
    await _tap(tester, '打开外层');
    await _tap(tester, '打开市场');
    final scrimAlphas = tester
        .widgetList<ColoredBox>(find.byType(ColoredBox))
        .where(
          (b) => b.color.r == 0 && b.color.g == 0 && b.color.b == 0 && b.color.a > 0,
        )
        .map((b) => b.color.a)
        .toList();
    expect(
      scrimAlphas.any((a) => a < 0.25),
      isTrue,
      reason: '嵌套弹窗应使用轻薄遮罩，不再叠加 0.72 黑幕',
    );
    expect(
      scrimAlphas.where((a) => a >= 0.70),
      isEmpty,
      reason: 'PopupRoute 内的弹窗不应再铺 0.72 黑幕',
    );
    await _tap(tester, '取消');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('统一清单：本地已导入源同步、聚合源联动装插件、直播源导入、推荐分仓、私有源与加速镜像状态', (tester) async {
    final calls = <(String, Map<String, dynamic>?)>[];
    final installedIds = <String>{};
    var mirror = '';
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      calls.add((cmd, args));
      switch (cmd) {
        case 'plugin_registries_list':
          return [
            {..._registry('Hub'), 'private': true, 'auth_kind': 'github_pat'},
          ];
        case 'source_catalog_get':
          return {
            'version': 1,
            'origins': [
              {
                'id': 'existing-src',
                'name': '旧聚合源',
                'kind': 'tvbox',
                'primaryUrl': 'https://fixture.invalid/sources/existing.json/',
              },
              {
                'id': 'existing-live',
                'name': '旧直播源',
                'kind': 'm3u_live',
                'primaryUrl': 'https://fixture.invalid/lives/existing.m3u',
              },
            ],
            'groups': [],
          };
        case 'plugin_marketplace_index':
          return {
            'plugins': [
              {
                ..._market('dep-alpha', 'Hub'),
                'name': '配套插件甲',
                'sha256': 'a' * 64,
                'csp': ['AlphaCsp'],
                'private': true,
              },
            ],
            'sources': [
              {
                'id': 'vod-hub',
                'name': '综合点播主线',
                'kind': 'tvbox',
                'path': 'sources/vod.json',
                'url': 'https://fixture.invalid/sources/vod.json',
                'description': '免登录高清主线',
                'sha256': 'b' * 64,
                'requires_plugins': ['dep-alpha'],
                'requires_csp': ['AlphaCsp'],
                'registry_id': 'Hub',
                'registry_name': '仓库Hub',
                'private': true,
              },
              {
                'id': 'vod-existing',
                'name': '已存在订阅源',
                'kind': 'tvbox',
                'path': 'sources/existing.json',
                'url': 'https://fixture.invalid/sources/existing.json',
                'registry_id': 'Hub',
                'registry_name': '仓库Hub',
              },
            ],
            'lives': [
              {
                'id': 'live-hub',
                'name': '常用直播清单',
                'kind': 'm3u',
                'path': 'lives/main.m3u',
                'url': 'https://fixture.invalid/lives/main.m3u',
                'sha256': 'c' * 64,
                'registry_id': 'Hub',
                'registry_name': '仓库Hub',
              },
              {
                'id': 'live-existing',
                'name': '已存在直播源',
                'kind': 'm3u',
                'path': 'lives/existing.m3u',
                'url': 'https://fixture.invalid/lives/existing.m3u',
                'registry_id': 'Hub',
                'registry_name': '仓库Hub',
              },
            ],
            'registries': [
              {
                'name': '社区精选分仓',
                'input': 'community/curated-hub',
                'from_registry_id': 'Hub',
                'from_registry_name': '仓库Hub',
              },
            ],
            'failures': [],
          };
        case 'list_plugins':
          return {
            'plugins': [
              for (final id in installedIds) {'id': id, 'version': '1.0.0'},
            ],
          };
        case 'list_plugin_sources':
          return {'sources': {}};
        case 'install_plugin':
          installedIds.add(args!['manifestId'] as String);
          return {'id': args['manifestId'], 'version': '1.0.0'};
        case 'plugin_marketplace_install_source':
          return {'imported': ['s1']};
        case 'plugin_marketplace_install_live':
          return {'id': 'm3ulive-1'};
        case 'plugin_registries_add':
          return {
            'id': 'new-reg',
            'name': args?['name'] ?? '新仓库',
            'input': args?['input'] ?? '',
            'enabled': true,
            'private': args?['private'] == true,
            'auth_kind': args?['authKind'] ?? 'none',
          };
        case 'plugin_marketplace_mirror_get':
          return {'mirrorPrefix': mirror};
        case 'plugin_marketplace_mirror_set':
          mirror = (args?['mirrorPrefix'] as String? ?? '').trim();
          return {'mirrorPrefix': mirror};
        default:
          throw StateError(cmd);
      }
    };

    await _open(tester, market: true);
    expect(find.byKey(const ValueKey('market-tab-sources')), findsOneWidget);
    expect(find.byKey(const ValueKey('market-tab-lives')), findsOneWidget);
    expect(find.byKey(const ValueKey('market-tab-linked')), findsOneWidget);

    // 1. 聚合源：本机已存在源自动显示「已导入」，新源联动安装配套插件
    await _tapKey(tester, 'market-tab-sources');
    expect(find.text('已存在订阅源'), findsOneWidget);
    expect(
      find.byKey(
        const ValueKey(
          'market-source-install:https://fixture.invalid/sources/existing.json',
        ),
      ),
      findsNothing,
    );
    expect(find.text('已导入'), findsNWidgets(2));
    expect(find.text('综合点播主线'), findsOneWidget);
    expect(find.text('含 1 个配套插件'), findsOneWidget);

    await _tapKey(
      tester,
      'market-source-install:https://fixture.invalid/sources/vod.json',
    );
    expect(find.text('检测到配套插件'), findsOneWidget);
    await _tapKey(tester, 'source-install-with-plugins');
    expect(
      calls.any(
        (c) =>
            c.$1 == 'install_plugin' &&
            c.$2?['manifestId'] == 'dep-alpha' &&
            c.$2?['sha256'] == 'a' * 64 &&
            c.$2?['registryId'] == 'Hub',
      ),
      isTrue,
    );
    expect(
      calls.any(
        (c) =>
            c.$1 == 'plugin_marketplace_install_source' &&
            c.$2?['sha256'] == 'b' * 64 &&
            c.$2?['registryId'] == 'Hub',
      ),
      isTrue,
    );

    // 2. 直播源：已存在直播源同步为「已导入」，新直播源可导入
    await _tapKey(tester, 'market-tab-lives');
    expect(
      find.byKey(
        const ValueKey(
          'market-live-install:https://fixture.invalid/lives/existing.m3u',
        ),
      ),
      findsNothing,
    );
    await _tapKey(
      tester,
      'market-live-install:https://fixture.invalid/lives/main.m3u',
    );
    expect(
      calls.any(
        (c) =>
            c.$1 == 'plugin_marketplace_install_live' &&
            c.$2?['sha256'] == 'c' * 64,
      ),
      isTrue,
    );

    // 3. 推荐分仓一键加入
    await _tapKey(tester, 'market-tab-linked');
    await _tapKey(tester, 'linked-registry-add:community/curated-hub');
    expect(
      calls.any(
        (c) =>
            c.$1 == 'plugin_registries_add' &&
            c.$2?['input'] == 'community/curated-hub',
      ),
      isTrue,
    );

    // 4. 打开市场源与加速设置弹窗：添加私有源 + 配置加速镜像并校验可见状态
    await _tapKey(tester, 'marketplace-manage-registries');
    expect(find.text('直连模式'), findsOneWidget);

    await _tapKey(tester, 'marketplace-add-private');
    await tester.enterText(
      find.byKey(const ValueKey('private-registry-input')),
      'owner/private-vault',
    );
    await tester.enterText(
      find.byKey(const ValueKey('private-registry-token')),
      'fixture_pat_value_999',
    );
    await _tapKey(tester, 'private-registry-submit');
    expect(
      calls.any(
        (c) =>
            c.$1 == 'plugin_registries_add' &&
            c.$2?['input'] == 'owner/private-vault' &&
            c.$2?['private'] == true &&
            c.$2?['authKind'] == 'github_pat' &&
            c.$2?['token'] == 'fixture_pat_value_999',
      ),
      isTrue,
    );

    await _tapKey(tester, 'marketplace-mirror-btn');
    await tester.enterText(
      find.byKey(const ValueKey('marketplace-mirror-input')),
      'https://mirror.example.org',
    );
    await _tapKey(tester, 'marketplace-mirror-save');
    expect(
      calls.any(
        (c) =>
            c.$1 == 'plugin_marketplace_mirror_set' &&
            c.$2?['mirrorPrefix'] == 'https://mirror.example.org',
      ),
      isTrue,
    );
    expect(find.text('已启用'), findsOneWidget);
    expect(find.text('https://mirror.example.org'), findsOneWidget);

    await _tapKey(tester, 'marketplace-registries-done');
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('marketplace-manage-registries')),
        matching: find.textContaining('镜像'),
      ),
      findsOneWidget,
    );

    await _tap(tester, '完成');
    await tester.pumpWidget(const SizedBox());
  });
}

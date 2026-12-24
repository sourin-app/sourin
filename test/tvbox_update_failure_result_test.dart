import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart' show AppThemeHost;
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/tvbox_source_panel.dart';

Future<void> _showResult(
  WidgetTester tester,
  Map<String, dynamic> response,
) async {
  final theme = AppTheme.themeFor(Brightness.light);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: Scaffold(
        body: SingleChildScrollView(
          child: TvboxUpdateResultView(
            result: TvboxSourceUpdate.fromJson(response),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

// Shape and HTTP failure from the packaged Windows Apply-update receipt.
Map<String, dynamic> _failure({required bool added}) => {
  'updated': added,
  'added': [
    if (added) {'id': 'beta-2', 'name': 'Beta新增源', 'persisted': true},
  ],
  'failed': [
    {
      'name': 'Beta内容源',
      'api': 'https://private.invalid/path?token=do-not-display',
      'reason': '分类接口 HTTP 404\nAuthorization: Bearer do-not-display',
    },
  ],
};

void main() {
  test('导入、检测与更新仅保留可执行的推送工具', () {
    const response = {
      'tools': [
        {'action': 'retired', 'name': '旧工具'},
        {'action': 'pushLink', 'name': '用户推送'},
      ],
    };
    for (final tools in [
      TvboxImportResult.fromJson(response).tools,
      TvboxUpdateItem.fromJson(response).tools,
      TvboxSourceUpdate.fromJson(response).tools,
    ]) {
      expect(tools.single.opensPushLink, isTrue);
      expect(tools.single.name, '用户推送');
    }
  });

  testWidgets('未变更和部分更新结果都能按缺失类名精确匹配市场源并安装，空结果提示可添加仓库', (tester) async {
    addTearDown(() => SourinCore.debugCallAsyncTransport = null);
    var available = false;
    final installs = <Map<String, dynamic>>[];
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      switch (cmd) {
        case 'plugin_registries_list':
          return [
            {'id': 'one', 'name': '仓库甲', 'input': 'owner/a', 'enabled': true},
            {'id': 'two', 'name': '仓库乙', 'input': 'owner/b', 'enabled': true},
          ];
        case 'plugin_marketplace_index':
          return {
            'plugins': [
              for (final id in ['missing', 'MissingExtra', if (available) 'Missing'])
                {
                  'id': id,
                  'name': '能力$id',
                  'url': 'https://fixture.invalid/$id.js',
                  'csp': ['csp_$id'],
                  'registry_id': id == 'Missing' ? 'two' : 'one',
                  'registry_name': id == 'Missing' ? '仓库乙' : '仓库甲',
                },
            ],
            'failures': [],
          };
        case 'list_plugins': return {'plugins': []};
        case 'list_plugin_sources': return {'sources': {}};
        case 'install_plugin':
          installs.add(args!);
          return {'id': 'Missing'};
        default: throw StateError(cmd);
      }
    };
    for (final updated in [false, true]) {
      available = updated;
      await _showResult(tester, {
        'updated': updated,
        'skippedByType': 2,
        'unsupported': [
          {'api': 'csp_Missing'},
          {'reason': 'csp_Missing 尚未实现'},
        ],
      });
      await tester.tap(find.text('去扩展市场查找'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('github-plugin-missing-banner')), findsOneWidget);
      expect(find.text('能力missing'), findsNothing);
      expect(find.text('能力MissingExtra'), findsNothing);
      if (available) {
        await tester.tap(find.byKey(const ValueKey('plugin-install:https://fixture.invalid/Missing.js')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('完成'));
      } else {
        expect(find.textContaining('可添加新的插件仓库源'), findsOneWidget);
        await tester.tap(find.text('取消'));
      }
      await tester.pumpAndSettle();
    }
    expect(installs, [
      {'url': 'https://fixture.invalid/Missing.js', 'newOnly': true, 'manifestId': 'Missing'},
    ]);
    await _showResult(tester, {
      'updated': false,
      'failed': [{'api': 'csp_AlreadySupported', 'reason': 'HTTP 404'}],
      'unsupported': [{'reason': '其他类型'}],
    });
    expect(find.text('去扩展市场查找'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄屏更新结果保留同名源的失败原因、待配置和兼容性信息', (tester) async {
    await tester.binding.setSurfaceSize(const Size(240, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await _showResult(tester, {
      'updated': true,
      'failed': [
        {'name': '同名', 'api': 'csp_Custom', 'reason': 'HTTP 502'},
        {'name': '同名', 'api': 'https://example.org/api.php', 'reason': 'HTTP 500'},
      ],
      'changed': [
        {'name': '已保存', 'id': 'csp-custom-12345678', 'probeFailed': 'HTTP 503'},
      ],
      'needsConfiguration': [
        {'name': '待配置', 'api': 'csp_Custom'},
        {'name': '自定义片源', 'key': 'csp-custom-deadbeef'},
      ],
      'skippedByType': 2,
      'unsupported': [
        {'name': '未支持', 'api': 'csp_CustomB'},
        {'name': '仅原因', 'reason': 'csp_CustomB 未支持'},
      ],
    });
    for (final text in [
      '同名：源请求返回 HTTP 502',
      '已保存：源请求返回 HTTP 503',
      '待配置：缺少源配置',
      '未支持：此订阅类型尚未支持',
    ]) {
      expect(find.text(text), findsOneWidget);
    }
    expect(find.text('同名：源请求返回 HTTP 500'), findsOneWidget);
    expect(find.text('自定义片源：缺少源配置'), findsOneWidget);
    expect(find.text('仅原因：csp_CustomB 插件尚未支持'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('更新订阅镜像保留真实 HTTP 状态，不把网址和请求头当响应', (tester) async {
    const prefix = 'csp_Custom 探测失败：试了 1 个镜像都没打开。前 1 条失败：镜像 1：';
    await _showResult(tester, {
      'updated': true,
      'changed': [
        {
          'name': '镜像源',
          'api': 'csp_Custom',
          'persisted': true,
          'probeFailed': '${prefix}HTTP 502',
        },
      ],
      'failed': [
        for (final (name, reason) in [
          ('地址源', 'https://example.invalid/?status=HTTP:401'),
          ('请求头源', 'Cookie: hidden HTTP 403'),
        ])
          {'name': name, 'api': 'csp_Custom', 'reason': '$prefix$reason'},
      ],
    });
    expect(find.text('部分更新失败'), findsOneWidget);
    expect(find.textContaining('已保存配置，但可用性检查失败'), findsOneWidget);
    for (final text in [
      '镜像源：源请求返回 HTTP 502',
      '地址源：本次请求未完成，可重试或查看源配置',
      '请求头源：本次请求未完成，可重试或查看源配置',
    ]) {
      expect(find.text(text), findsOneWidget);
    }
    for (final unsafe in ['HTTP 401', 'HTTP 403', 'example.invalid', 'Cookie', 'hidden']) {
      expect(find.textContaining(unsafe), findsNothing);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('远端已消失的本地站按原身份标记，检测时不提交更新', (tester) async {
    final previous = SourinCore.debugCallAsyncTransport;
    addTearDown(() => SourinCore.debugCallAsyncTransport = previous);
    final calls = <String>[];
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'restore_failures') return {'count': 0, 'items': <Object>[]};
      calls.add(command);
      return {
        'items': [
          {
            'originId': 'test-origin',
            'ok': true,
            'removed': [
              {'name': '同名', 'id': 'csp-custom-deadbeef'},
              {'name': '同名', 'id': 'cms'},
            ],
          },
        ],
      };
    };
    final theme = AppTheme.themeFor(Brightness.light);
    await tester.pumpWidget(MaterialApp(
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => TvboxUpdateDialog.show(
              context,
              id: 'test-origin',
              name: '测试订阅',
              sourceUrl: 'https://example.org/sub.json',
              readOnlySourceUrl: true,
            ),
            child: const Text('订阅更新'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('订阅更新'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('检测更新'));
    await tester.pumpAndSettle();
    expect(calls, ['check_tvbox_updates']);
    expect(find.text('· 同名'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('pending configuration shows the reason for each source', (tester) async {
    await _showResult(tester, {
      'updated': false,
      'needsConfiguration': [
        {'name': '本机文件', 'reason': '请在源管理中选择本机目录'},
        {'name': '北斗', 'reason': '需要在 ext 中配置有效的站点地址'},
      ],
    });
    expect(find.text('2 个站点待配置'), findsOneWidget);
    expect(find.text('本机文件：请在源管理中选择本机目录'), findsOneWidget);
    expect(find.text('北斗：需要在 ext 中配置有效的站点地址'), findsOneWidget);
    expect(find.textContaining('北斗：请在源管理中选择'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('update lists incompatible subscription entries without claiming they were removed', (tester) async {
    await _showResult(tester, {
      'updated': false, 'skippedByType': 2,
      'unsupported': [
        {'name': '脚本条目', 'reason': '该脚本类型尚未实现'},
        {'name': '插件条目', 'reason': 'csp_Fixture 尚未实现'},
      ],
    });
    expect(find.text('2 个订阅条目尚不兼容，未加入源列表'), findsOneWidget);
    expect(find.textContaining('脚本条目'), findsOneWidget);
    expect(find.textContaining('csp_Fixture'), findsOneWidget);
    expect(find.textContaining('已按你的选择删除'), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets('failed existing source update is not reported as unchanged', (
    tester,
  ) async {
    await _showResult(tester, _failure(added: false));
    expect(find.text('更新失败'), findsOneWidget);
    expect(find.text('1 个源更新失败，本次变更未应用；已有配置保留'), findsOneWidget);
    expect(find.text('远端与本地一致，没有改动'), findsNothing);
    expect(find.textContaining('Beta内容源'), findsOneWidget);
    expect(find.textContaining('HTTP 404'), findsOneWidget);
    expect(find.textContaining('do-not-display'), findsNothing);
    expect(find.textContaining('新站探测失败'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'successful addition with failed old source reports partial failure',
    (tester) async {
      await _showResult(tester, _failure(added: true));
      expect(find.text('部分更新失败'), findsOneWidget);
      expect(find.text('已更新'), findsNothing);
      expect(find.text('新增 1 · 变更 0 · 删除 0'), findsOneWidget);
      expect(find.text('1 个源更新失败，失败项未应用'), findsOneWidget);
      expect(find.textContaining('本次变更未应用'), findsNothing);
      expect(find.textContaining('Beta内容源'), findsOneWidget);
      expect(find.textContaining('HTTP 404'), findsOneWidget);
      expect(find.textContaining('do-not-display'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'known verification failure shows a fixed hint for the affected source',
    (tester) async {
      const reason = 'csp_Kanya 探测失败：network: 看鸭要求人机验证，当前未取得内容';
      await _showResult(tester, {
        'updated': true,
        'failed': [
          {'name': '看鸭', 'api': 'csp_Kanya', 'reason': reason},
          {'name': '其他源', 'api': 'csp_Other', 'reason': reason},
          {
            'name': '附加文本',
            'api': 'csp_Kanya',
            'reason': '$reason\nAuthorization: Bearer do-not-display',
          },
        ],
      });
      expect(find.text('看鸭：站点要求人机验证，当前无法读取内容'), findsOneWidget);
      expect(find.text('其他源：本次请求未完成，可重试或查看源配置'), findsOneWidget);
      expect(find.text('附加文本：本次请求未完成，可重试或查看源配置'), findsOneWidget);
      expect(find.textContaining('do-not-display'), findsNothing);
    },
  );

  testWidgets('diagnostic markers inside URLs and headers are not failure reasons', (tester) async {
    await _showResult(tester, {
      'updated': false,
      'failed': [
        {'name': '地址', 'reason': 'csp_Example 探测失败：HTTP 503 https://example.invalid/?q=签名密钥未取证'},
        {'name': '凭据头', 'reason': 'csp_Example 探测失败：HTTP 403\nAuthorization: Bearer 握手「未取证」'},
        {'name': '会话头', 'reason': 'csp_Example 探测失败：HTTP 502\nCookie: 还未登录,请前往【账号中心】登录'},
      ],
    });
    for (final expected in ['地址：源请求返回 HTTP 503', '凭据头：源请求返回 HTTP 403', '会话头：源请求返回 HTTP 502']) {
      expect(find.text(expected), findsOneWidget);
    }
    expect(find.textContaining('example.invalid'), findsNothing);
  });

  testWidgets('known aggregate failures keep actionable safe summaries', (
    tester,
  ) async {
    await _showResult(tester, {
      'updated': false,
      'failed': [
        {
          'name': '签名源',
          'api': 'csp_SouJu',
          'reason': 'csp_SouJu 探测失败：HmacSHA256 签名密钥未取证。secret=private-key-value',
        },
        {
          'name': '握手源',
          'api': 'csp_Gulu',
          'reason': 'csp_Gulu 探测失败：握手「未取证」：ECDH secret=private-key-value',
        },
        {
          'name': '登录源',
          'api': 'csp_Login',
          'reason': 'csp_Login 探测失败：还未登录站点账号,请前往【账号中心】登录',
        },
        {
          'name': '旧文案登录源',
          'api': 'csp_Login',
          'reason': 'csp_Login 探测失败：还未登录站点账号,请前往【配置中心】登录',
        },
      ],
    });
    expect(find.text('签名源：缺少请求签名配置'), findsOneWidget);
    expect(find.text('握手源：当前版本尚未支持此源的握手协议'), findsOneWidget);
    expect(find.text('登录源：请先登录该内容源'), findsOneWidget);
    expect(find.text('旧文案登录源：请先登录该内容源'), findsOneWidget);
    expect(find.textContaining('private-key-value'), findsNothing);
    expect(find.textContaining('HmacSHA256'), findsNothing);
    expect(find.textContaining('ECDH'), findsNothing);
    expect(find.textContaining('还未登录站点账号'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'accepted configuration still reports failed availability probe',
    (tester) async {
      await _showResult(tester, {
        'updated': true,
        'changed': [
          {
            'id': 'configured',
            'name': '配置型源',
            'persisted': true,
            'probeFailed': '分类接口 HTTP 503',
          },
        ],
        'failed': <Object>[],
      });
      expect(find.text('部分更新失败'), findsOneWidget);
      expect(find.text('已更新'), findsNothing);
      expect(find.textContaining('已保存配置，但可用性检查失败'), findsOneWidget);
      expect(find.textContaining('配置型源'), findsOneWidget);
      expect(find.textContaining('HTTP 503'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}

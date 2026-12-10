import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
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
        {'name': '会话头', 'reason': 'csp_Example 探测失败：HTTP 502\nCookie: 还未登录,请前往【配置中心】登录'},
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
          'api': 'csp_PanTianyi',
          'reason': 'csp_PanTianyi 探测失败：还未登录天翼账号,请前往【配置中心】登录',
        },
      ],
    });
    expect(find.text('签名源：缺少请求签名配置'), findsOneWidget);
    expect(find.text('握手源：当前版本尚未支持此源的握手协议'), findsOneWidget);
    expect(find.text('登录源：请先在配置中心登录账号'), findsOneWidget);
    expect(find.textContaining('private-key-value'), findsNothing);
    expect(find.textContaining('HmacSHA256'), findsNothing);
    expect(find.textContaining('ECDH'), findsNothing);
    expect(find.textContaining('还未登录天翼账号'), findsNothing);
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

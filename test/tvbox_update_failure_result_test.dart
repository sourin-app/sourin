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
  testWidgets('failed existing source update is not reported as unchanged', (
    tester,
  ) async {
    await _showResult(tester, _failure(added: false));
    expect(find.text('更新失败'), findsOneWidget);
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
      expect(find.textContaining('Beta内容源'), findsOneWidget);
      expect(find.textContaining('HTTP 404'), findsOneWidget);
      expect(find.textContaining('do-not-display'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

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

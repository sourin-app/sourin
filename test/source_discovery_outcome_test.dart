import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/ui/settings/source_discovery_page.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/settings_kit.dart';

void main() {
  test('candidate counts distinguish unavailable automatic checks from failed checks', () {
    final snapshot = DiscoverySnapshot({
      'candidates': [
        {'id': 'a', 'status': 'ready'},
        {'id': 'b', 'status': 'unsupported'},
        {'id': 'c', 'status': 'failed'},
        {'id': 'd', 'status': 'manualAuthorization'},
        {'id': 'e', 'status': 'needsConfiguration'},
        {'id': 'f', 'status': 'deferred'},
      ],
    });
    expect(snapshot.readyCount, 1);
    expect(snapshot.unsupportedCount, 1);
    expect(snapshot.failedCount, 1);
    expect(snapshot.deferredCount, 1);
    expect(snapshot.authorizationCount, 1);
    expect(snapshot.configurationCount, 1);
    expect(snapshot.candidates.map((c) => c.statusLabel), [
      '启用', '暂不支持自动校验', '校验失败', '校验并启用', '待配置', '本轮未校验',
    ]);
    expect(snapshot.candidates.where((c) => c.canEnable).length, 2);
  });

  testWidgets('deferred rules have no check time or enable action', (tester) async {
    tester.view.physicalSize = const Size(1280, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SourceDiscoveryService.current.value = null;
    addTearDown(() {
      SourinCore.debugCallAsyncTransport = null;
      SourceDiscoveryService.current.value = null;
    });
    SourinCore.debugCallAsyncTransport = (command, args) async {
      expect(command, 'source_discovery_status');
      return {
        'candidates': [
          {
            'id': 'queued',
            'name': '规则源',
            'status': 'deferred',
            'message': '下次发现时继续校验',
            'checkedAt': 100,
          },
          {
            'id': 'timeout',
            'name': '超时源',
            'status': 'failed',
            'message': '本轮规则文件请求超时，请重新发现',
            'checkedAt': 200,
          },
        ],
      };
    };
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: SourceDiscoveryPage())),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('校验失败 1 · 本轮未校验 1'), findsOneWidget);
    expect(find.text('下次发现时继续校验'), findsOneWidget);
    final rule = find.widgetWithText(SettingsBlock, '规则源');
    final timeout = find.widgetWithText(SettingsBlock, '超时源');
    expect(rule, findsOneWidget);
    expect(timeout, findsOneWidget);
    final timestamp = find.textContaining('校验时间：');
    expect(find.descendant(of: rule, matching: timestamp), findsNothing);
    expect(find.descendant(of: timeout, matching: timestamp), findsOneWidget);
    final deferred = find.widgetWithText(ui.FilledButton, '本轮未校验');
    expect(tester.widget<ui.FilledButton>(deferred).onPressed, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

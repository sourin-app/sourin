import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/ui/settings/pan_settings_page.dart';
import 'package:sourin_spike/ui/settings/source_discovery_page.dart';
import 'package:sourin_spike/ui/widgets/provider_import_dialog.dart';
import 'package:sourin_spike/ui/widgets/pan_share_dialog.dart';
import 'package:sourin_spike/ui/widgets/tvbox_source_panel.dart';

const _name = '网盘丨配置中心';
const _tools = [
  {'name': _name, 'stage': 'tool', 'action': 'panAccounts'},
];

Widget _host(Widget child) => MaterialApp(home: Scaffold(body: child));

Future<void> _openAccounts(WidgetTester tester, String label) async {
  final button = find.text(label);
  await tester.ensureVisible(button);
  await tester.tap(button);
  await tester.pumpAndSettle();
  expect(find.byType(PanSettingsPage), findsOneWidget);
  expect(find.text('网盘账号'), findsOneWidget);
  Navigator.of(tester.element(find.byType(PanSettingsPage))).pop();
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    debugPanCredentialStatusFetcher = () async => const [];
  });

  tearDown(() {
    debugPanCredentialStatusFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
    SourceDiscoveryService.current.value = null;
  });

  testWidgets('Baidu Open Platform authorization is masked and removable', (tester) async {
    debugPanCredentialStatusFetcher = () async => const [
      PanAccountStatus(kind: 'baidu', kindName: '百度网盘', loggedIn: false,
          expired: false, keyringAvailable: true),
    ];
    final calls = <String>[];
    SourinCore.debugCallAsyncTransport = (command, args) async {
      calls.add(command);
      if (command == 'pan_baidu_open_save') expect(args, {'token': 'fixture-token'});
      return {'configured': command == 'pan_baidu_open_save'};
    };
    await tester.pumpWidget(_host(const PanSettingsBody()));
    await tester.pumpAndSettle();
    final token = find.byKey(const ValueKey('pan-baidu-open-token'));
    final editable = find.descendant(of: token, matching: find.byType(EditableText));
    expect(tester.widget<EditableText>(editable).obscureText, isTrue);
    await tester.ensureVisible(token);
    await tester.enterText(token, 'fixture-token');
    final save = find.byKey(const ValueKey('pan-baidu-open-save'));
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(editable).controller.text, isEmpty);
    expect(find.text('已保存百度开放平台授权'), findsOneWidget);
    final clear = find.byKey(const ValueKey('pan-baidu-open-clear'));
    await tester.ensureVisible(clear);
    await tester.tap(clear);
    await tester.pumpAndSettle();
    expect(clear, findsNothing);
    expect(calls, ['pan_baidu_open_save', 'pan_baidu_open_clear']);
  });

  testWidgets('a config-only import opens the real account page', (
    tester,
  ) async {
    final result = TvboxImportResult.fromJson({
      'totalSites': 1,
      'tools': _tools,
    });
    await tester.pumpWidget(_host(TvboxImportResultView(result: result)));
    expect(result.imported, isEmpty);
    expect(result.skipped, isEmpty);
    await _openAccounts(tester, _name);
    expect(find.byType(TvboxImportResultView), findsOneWidget);
  });

  testWidgets('a parent check shows the account tool without source changes', (
    tester,
  ) async {
    final commands = <String>[];
    SourinCore.debugCallAsyncTransport = (command, args) async {
      commands.add(command);
      expect(command, 'check_tvbox_updates');
      expect(args, {'id': 'fixture-origin'});
      return {
        'items': [
          {'originId': 'fixture-origin', 'ok': true, 'tools': _tools},
        ],
        'checked': 1,
      };
    };
    await tester.pumpWidget(
      _host(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => TvboxUpdateDialog.show(
              context,
              id: 'fixture-origin',
              name: '测试订阅',
              sourceUrl: 'https://fixture.invalid/sub.json',
              readOnlySourceUrl: true,
            ),
            child: const Text('订阅更新'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('订阅更新'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('检测更新'));
    await tester.pumpAndSettle();
    await _openAccounts(tester, _name);
    expect(commands, ['check_tvbox_updates']);
  });

  testWidgets(
    'an update result includes the tool even when no source changed',
    (tester) async {
      final result = TvboxSourceUpdate.fromJson({'tools': _tools});
      await tester.pumpWidget(_host(TvboxUpdateResultView(result: result)));
      await _openAccounts(tester, _name);
    },
  );

  testWidgets('a discovered tool opens settings without enabling a source', (
    tester,
  ) async {
    final commands = <String>[];
    SourinCore.debugCallAsyncTransport = (command, args) async {
      commands.add(command);
      expect(command, 'source_discovery_status');
      return {
        'candidates': [
          {
            'id': 'tool',
            'name': _name,
            'status': 'panAccounts',
            'repository': 'fixture/config',
          },
        ],
      };
    };
    await tester.pumpWidget(_host(const SourceDiscoveryPage()));
    await tester.pumpAndSettle();
    await _openAccounts(tester, '网盘账号设置');
    expect(commands, ['source_discovery_status']);
    final snapshot = SourceDiscoveryService.current.value!;
    expect(snapshot.toolCount, 1);
    expect(snapshot.readyCount, 0);
    expect(snapshot.unsupportedCount, 0);
    expect(snapshot.candidates.single.canEnable, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a discovered push tool validates input and hands off shares', (
    tester,
  ) async {
    SourinCore.debugCallAsyncTransport = (command, args) async {
      expect(command, 'source_discovery_status');
      return {
        'candidates': [
          {'id': 'push', 'name': '手机推送', 'status': 'pushLink'},
        ],
      };
    };
    await tester.pumpWidget(_host(const SourceDiscoveryPage()));
    await tester.pumpAndSettle();
    expect(SourceDiscoveryService.current.value?.toolCount, 1);
    await tester.tap(find.text('打开推送链接'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(EditableText), 'file://other-pc/a.mp4');
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text('请使用 HTTP、HTTPS 或本机文件链接'), findsOneWidget);

    const share = 'https://pan.quark.cn/s/test';
    await tester.enterText(find.byType(EditableText), share);
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.byType(PanShareDialog), findsOneWidget);
    expect(
      tester.widget<EditableText>(find.byType(EditableText)).controller.text,
      share,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

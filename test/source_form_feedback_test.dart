import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/provider_import_dialog.dart';
import 'package:sourin_spike/ui/widgets/source_address_fields.dart';

Widget _host(Widget child) {
  final theme = AppTheme.themeFor(Brightness.light);
  return MaterialApp(
    theme: theme,
    builder: (_, child) => AppThemeHost(data: theme, child: child!),
    home: Scaffold(body: child),
  );
}

List<SemanticsNode> _inputs(WidgetTester tester) {
  final result = <SemanticsNode>[];
  void visit(SemanticsNode node) {
    if (!node.isMergedIntoParent &&
        node.getSemanticsData().flagsCollection.isTextField) {
      result.add(node);
    }
    node.visitChildren((child) {
      visit(child);
      return true;
    });
  }

  visit(
    tester.binding.renderViews.single.owner!.semanticsOwner!.rootSemanticsNode!,
  );
  return result;
}

Future<void> _openHttp(WidgetTester tester, {bool http = true}) async {
  tester.view.physicalSize = const Size(1200, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    _host(
      Builder(
        builder: (context) => ui.TextButton(
          onPressed: () => http
              ? ProviderImportDialog.showEdit(
                  context,
                  name: 'HTTP 示例',
                  seed: const ProviderImportSeed(
                    kind: 'http',
                    id: 'owned-http',
                    baseUrl: 'http://config.invalid/a',
                    headers: {'X-Owned-Config': 'initial'},
                  ),
                )
              : ProviderImportDialog.showAdd(context),
          child: const Text('OPEN'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('OPEN'));
  await tester.pumpAndSettle();
}

void main() {
  tearDown(() => SourinCore.debugCallAsyncTransport = null);
  for (final acceptJson in [false, true]) {
    for (final populated in [false, true]) {
      testWidgets(
        'address field names stay distinct json=$acceptJson populated=$populated',
        (tester) async {
          final semantics = tester.ensureSemantics();
          try {
            final name = TextEditingController(text: populated ? '来源示例' : '');
            final primary = TextEditingController(
              text: populated ? 'https://source.invalid/a' : '',
            );
            final backups = TextEditingController(
              text: populated ? 'https://source.invalid/b' : '',
            );
            addTearDown(name.dispose);
            addTearDown(primary.dispose);
            addTearDown(backups.dispose);
            await tester.pumpWidget(
              _host(
                SourceAddressFields(
                  name: name,
                  primary: primary,
                  backups: backups,
                  acceptConfiguration: acceptJson,
                ),
              ),
            );
            await tester.pumpAndSettle();
            final nodes = _inputs(tester);
            expect(nodes, hasLength(3));
            expect(nodes.map((n) => n.getSemanticsData().label), [
              '来源名称',
              acceptJson ? '主地址或配置 JSON' : '主地址',
              '备用地址',
            ]);
            expect(nodes.map((n) => n.getSemanticsData().value), [
              name.text,
              primary.text,
              backups.text,
            ]);
          } finally {
            semantics.dispose();
          }
        },
      );
    }
  }
  for (final status in [401, 403]) {
    testWidgets(
      'HTTP $status gives actionable text without internal wrappers or body',
      (tester) async {
        var calls = 0;
        SourinCore.debugCallAsyncTransport = (_, __) async {
          calls++;
          throw SourinCoreException(
            'Network: manifest 返回 HTTP $status: {"error":"owned-body-marker"}',
            'network',
          );
        };
        await _openHttp(tester);
        await tester.tap(find.text('保存'));
        await tester.pumpAndSettle();
        expect(calls, 1);
        expect(find.text('源服务拒绝访问（HTTP $status），请检查自定义请求头'), findsOneWidget);
        expect(find.textContaining('SourinCoreException'), findsNothing);
        expect(find.textContaining('owned-body-marker'), findsNothing);
        expect(
          tester
              .widget<ui.FilledButton>(
                find.widgetWithText(ui.FilledButton, '保存'),
              )
              .onPressed,
          isNotNull,
        );
      },
    );
  }
  testWidgets('HTTP transport failure has a short reason', (tester) async {
    SourinCore.debugCallAsyncTransport = (_, __) async =>
        throw SourinCoreException('opaque-native-diagnostic-marker', 'network');
    await _openHttp(tester);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('本次网络请求未完成'), findsOneWidget);
    expect(
      find.textContaining('opaque-native-diagnostic-marker'),
      findsNothing,
    );
  });
  testWidgets('subscription refusal directs users to address and permissions', (
    tester,
  ) async {
    SourinCore.debugCallAsyncTransport = (_, __) async =>
        throw SourinCoreException(
          'HTTP 403: {"error":"owned-body-marker"}',
          'network',
        );
    await _openHttp(tester, http: false);
    final address = find
        .descendant(
          of: find.byType(ProviderImportDialog),
          matching: find.byType(EditableText),
        )
        .at(1);
    await tester.enterText(address, 'http://config.invalid/subscription.json');
    await tester.pump();
    await tester.tap(find.text('导入并探测'));
    await tester.pumpAndSettle();
    expect(find.text('源服务拒绝访问（HTTP 403），请检查源地址和访问权限'), findsOneWidget);
    expect(find.textContaining('owned-body-marker'), findsNothing);
    expect(
      tester.widget<EditableText>(address).controller.text,
      'http://config.invalid/subscription.json',
    );
  });
  testWidgets(
    'invalid header JSON keeps the local explanation and sends no request',
    (tester) async {
      var calls = 0;
      SourinCore.debugCallAsyncTransport = (_, __) async {
        calls++;
        return {};
      };
      await _openHttp(tester);
      final headers = find
          .descendant(
            of: find.byType(ProviderImportDialog),
            matching: find.byType(EditableText),
          )
          .at(1);
      await tester.enterText(headers, '{bad');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(find.text('自定义头不是合法 JSON'), findsOneWidget);
      expect(calls, 0);
      expect(tester.widget<EditableText>(headers).controller.text, '{bad');
    },
  );
}

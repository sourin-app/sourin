import 'dart:async';
import 'dart:convert';

import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/source_manager_page.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/provider_import_dialog.dart';

const _seed = ProviderImportSeed(
  kind: 'http',
  id: 'owned-http',
  baseUrl: 'http://config.invalid/a',
  headers: {'X-Owned-Config': 'initial'},
);
const _edited = 'http://config.invalid/b';

Future<void> _open(
  WidgetTester tester, {
  bool http = true,
  ValueChanged<ProviderImportResult>? onResult,
}) async {
  tester.view.physicalSize = const Size(1200, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final theme = AppTheme.themeFor(Brightness.light);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: Scaffold(
        body: Builder(
          builder: (context) => ui.TextButton(
            onPressed: () async {
              final result = http
                  ? await ProviderImportDialog.showEdit(
                      context,
                      seed: _seed,
                      name: 'HTTP 示例',
                    )
                  : await ProviderImportDialog.showAdd(context);
              onResult?.call(result);
            },
            child: const Text('OPEN'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('OPEN'));
  await tester.pumpAndSettle();
}

Finder _input(int index) => find
    .descendant(
      of: find.byType(ProviderImportDialog),
      matching: find.byType(EditableText),
    )
    .at(index);

List<SemanticsNode> _editableNodes(WidgetTester tester) {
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

void main() {
  late List<Map<String, dynamic>> calls;
  setUp(() {
    calls = [];
    SourinCore.debugCallAsyncTransport = (command, args) async {
      calls.add({'command': command, 'args': args});
      throw StateError('Unexpected native call: $command');
    };
  });
  tearDown(() => SourinCore.debugCallAsyncTransport = null);

  test('HTTP source description identifies its real provider type', () {
    expect(
      sourceOriginDescription(
        null,
        const ProviderManifest(id: 'owned-http', name: 'HTTP 示例', kind: 'http'),
      ),
      'HTTP 源',
    );
  });

  testWidgets('HTTP editors expose distinct names with original values', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await _open(tester);
    final nodes = _editableNodes(tester);
    expect(nodes, hasLength(2));
    expect(nodes.map((n) => n.getSemanticsData().label), [
      'HTTP 服务地址',
      '自定义请求头',
    ]);
    expect(nodes[0].getSemanticsData().value, _seed.baseUrl);
    expect(jsonDecode(nodes[1].getSemanticsData().value), _seed.headers);
    expect(calls, isEmpty);
    semantics.dispose();
  });

  for (final exit in ['取消', '关闭', 'Escape', 'back']) {
    testWidgets('HTTP $exit keeps dirty draft until explicit discard', (
      tester,
    ) async {
      ProviderImportResult? result;
      await _open(tester, onResult: (r) => result = r);
      await tester.enterText(_input(0), _edited);
      await tester.enterText(_input(1), '{"X-Owned-Config":"edited"}');
      await tester.pump();
      if (exit == 'Escape') {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      } else if (exit == 'back') {
        final context = tester.element(find.byType(ProviderImportDialog));
        await Navigator.of(context).maybePop();
      } else if (exit == '关闭') {
        await tester.tap(
          find.byWidgetPredicate(
            (w) => w is ui.IconButton && w.tooltip == '关闭',
          ),
        );
      } else {
        await tester.tap(find.text(exit));
      }
      await tester.pumpAndSettle();
      expect(find.text('放弃未保存的修改？'), findsOneWidget);
      expect(result, isNull);
      expect(calls, isEmpty);
      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      expect(tester.widget<EditableText>(_input(0)).controller.text, _edited);
      expect(
        jsonDecode(tester.widget<EditableText>(_input(1)).controller.text),
        {'X-Owned-Config': 'edited'},
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('放弃修改'));
      await tester.pumpAndSettle();
      expect(find.byType(ProviderImportDialog), findsNothing);
      expect(result, isA<ProviderImportCancelled>());
      expect(calls, isEmpty);
      await tester.tap(find.text('OPEN'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<EditableText>(_input(0)).controller.text,
        _seed.baseUrl,
      );
      expect(
        jsonDecode(tester.widget<EditableText>(_input(1)).controller.text),
        _seed.headers,
      );
    });
  }

  testWidgets('HTTP unchanged cancel does not ask to discard', (tester) async {
    await _open(tester);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(ProviderImportDialog), findsNothing);
    expect(find.text('放弃未保存的修改？'), findsNothing);
    expect(calls, isEmpty);
  });

  testWidgets('HTTP changing only headers protects back navigation', (
    tester,
  ) async {
    await _open(tester);
    await tester.enterText(_input(1), '{"X-Owned-Config":"headers-only"}');
    await tester.pump();
    await Navigator.of(tester.element(find.byType(ProviderImportDialog)))
        .maybePop();
    await tester.pumpAndSettle();
    expect(find.text('放弃未保存的修改？'), findsOneWidget);
    await tester.tap(find.text('继续编辑'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<EditableText>(_input(0)).controller.text,
      _seed.baseUrl,
    );
    expect(jsonDecode(tester.widget<EditableText>(_input(1)).controller.text), {
      'X-Owned-Config': 'headers-only',
    });
    expect(calls, isEmpty);
  });

  testWidgets(
    'TVBox applied result shows probe failures before unsupported entries',
    (tester) async {
      SourinCore.debugCallAsyncTransport = (command, args) async {
        calls.add({'command': command, 'args': args});
        return {
          'totalSites': 23,
          'imported': [
            {
              'id': 'owned',
              'name': '示例',
              'api': 'http://config.invalid/api',
              'categories': 0,
              'total': 0,
            },
          ],
          'skipped': [
            for (var i = 0; i < 20; i++)
              {'name': '外部脚本 $i', 'stage': 'type', 'reason': '类型未接入'},
            {'name': '延迟源', 'stage': 'probe', 'reason': '分类接口 请求超时'},
            {'name': '拒绝源', 'stage': 'probe', 'reason': '列表接口 HTTP 403'},
          ],
          'lives': [],
        };
      };
      ProviderImportResult? result;
      await _open(tester, http: false, onResult: (r) => result = r);
      tester.view.physicalSize = const Size(1280, 800);
      await tester.pumpAndSettle();
      await tester.enterText(
        _input(1),
        'http://config.invalid/subscription.json',
      );
      await tester.pump();
      await tester.tap(find.text('导入并探测'));
      await tester.pumpAndSettle();
      expect(calls.map((call) => call['command']), ['import_tvbox_config']);
      final timeout = find.text('· 延迟源：分类接口 请求超时');
      final forbidden = find.text('· 拒绝源：列表接口 HTTP 403');
      expect(timeout.hitTestable(), findsOneWidget);
      expect(forbidden.hitTestable(), findsOneWidget);
      expect(
        tester.getTopLeft(timeout).dy,
        lessThan(tester.getTopLeft(forbidden).dy),
      );
      expect(find.text('另有 2 个跳过项未列出'), findsOneWidget);
      expect(find.byType(EditableText), findsNothing);
      expect(find.text('完成'), findsOneWidget);
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      expect(find.byType(ProviderImportDialog), findsNothing);
      expect(find.text('放弃未保存的修改？'), findsNothing);
      expect((result as ProviderImportCancelled).done!.importedCount, 1);
      expect((result as ProviderImportCancelled).done!.skippedCount, 22);
      expect(calls, hasLength(1));
    },
  );

  testWidgets('HTTP pending save rejects duplicate original callbacks', (
    tester,
  ) async {
    final pending = Completer<dynamic>();
    SourinCore.debugCallAsyncTransport = (command, args) {
      calls.add({'command': command, 'args': args});
      return pending.future;
    };
    await _open(tester);
    final submit = tester
        .widget<ui.FilledButton>(find.widgetWithText(ui.FilledButton, '保存'))
        .onPressed!;
    submit();
    submit();
    await tester.pump();
    final count = calls.length;
    pending.completeError(SourinCoreException('HTTP 503', 'network'));
    await tester.pumpAndSettle();
    expect(count, 1);
  });

  testWidgets('HTTP pending save blocks back then retries unchanged draft', (
    tester,
  ) async {
    var pending = Completer<dynamic>();
    SourinCore.debugCallAsyncTransport = (command, args) {
      calls.add({'command': command, 'args': args});
      return pending.future;
    };
    ProviderImportResult? result;
    await _open(tester, onResult: (r) => result = r);
    await tester.enterText(_input(0), _edited);
    await tester.enterText(_input(1), '{"X-Owned-Config":"edited"}');
    await tester.pump();
    final submit = tester
        .widget<ui.FilledButton>(find.widgetWithText(ui.FilledButton, '保存'))
        .onPressed!;
    submit();
    await tester.pump();
    expect(calls, hasLength(1));
    final context = tester.element(find.byType(ProviderImportDialog));
    await Navigator.of(context).maybePop();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(ProviderImportDialog), findsOneWidget);
    expect(find.text('放弃未保存的修改？'), findsNothing);
    expect(result, isNull);
    pending.completeError(SourinCoreException('HTTP 503', 'network'));
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(_input(0)).controller.text, _edited);
    pending = Completer<dynamic>();
    await tester.tap(find.text('保存'));
    await tester.pump();
    expect(calls, hasLength(2));
    expect(calls[0], calls[1]);
    expect(calls[1]['args'], {
      'base_url': _edited,
      'headers': {'X-Owned-Config': 'edited'},
    });
    pending.complete({
      'id': 'owned-http',
      'name': 'HTTP 示例',
      'kind': 'http',
      'version': '1',
      'api_version': 1,
    });
    await tester.pumpAndSettle();
    expect(find.byType(ProviderImportDialog), findsNothing);
    expect(result, isA<ProviderImportDone>());
    expect(find.text('放弃未保存的修改？'), findsNothing);
  });

  testWidgets('TVBox unfinished address draft also asks before discard', (
    tester,
  ) async {
    await _open(tester, http: false);
    await tester.enterText(
      _input(1),
      'http://config.invalid/subscription.json',
    );
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('放弃未保存的修改？'), findsOneWidget);
    await tester.tap(find.text('放弃修改'));
    await tester.pumpAndSettle();
    expect(find.byType(ProviderImportDialog), findsNothing);
    expect(calls, isEmpty);
  });
}

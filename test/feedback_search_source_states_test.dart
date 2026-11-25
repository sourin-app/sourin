import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/search_page.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

Map<String, dynamic> source(String id, {bool enabled = true, bool search = true,
  bool hidden = false, String kind = 'js'}) => {
  'id': id, 'name': id, 'enabled': enabled, 'hidden': hidden, 'kind': kind,
  'capabilities': {'vod': true, 'search': search},
};

Future<GlobalKey<SearchPageState>> mount(WidgetTester tester,
    Future<dynamic> Function() providers, {Brightness brightness = Brightness.light}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(900, 600);
  addTearDown(tester.view.reset);
  SourinCore.debugCallAsyncTransport = (command, _) {
    if (command == 'list_providers') return providers();
    throw StateError(command);
  };
  SearchPageState.debugAggChannelNamesFetcher = () async => {};
  final key = GlobalKey<SearchPageState>();
  final theme = AppTheme.themeFor(brightness);
  await tester.pumpWidget(MaterialApp(
    theme: theme,
    builder: (_, child) => AppThemeHost(data: theme, child: child!),
    home: Scaffold(body: SearchPage(key: key)),
  ));
  await tester.pumpAndSettle();
  return key;
}

Future<void> finish(WidgetTester tester) async {
  expect(tester.takeException(), isNull);
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
}

void main() {
  tearDown(() {
    SourinCore.debugCallAsyncTransport = null;
    SearchPageState.debugAggChannelNamesFetcher = null;
    SearchPageState.debugSearchStreamRunner = null;
  });

  testWidgets('all disabled reports enable guidance and does not start search', (tester) async {
    var searches = 0;
    SearchPageState.debugSearchStreamRunner = (_, __) async { searches++; };
    await mount(tester, () async => [source('自有源', enabled: false)]);
    expect(find.text('尚未启用内容源'), findsOneWidget);
    expect(find.text('在设置中启用或导入支持搜索的内容源'), findsOneWidget);
    expect(find.textContaining('电视台'), findsNothing);
    await tester.enterText(find.byType(EditableText), '保留关键词');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(searches, 0);
    await finish(tester);
  });

  testWidgets('enabled nonsearch sources explain capability without starting stream', (tester) async {
    var searches = 0;
    SearchPageState.debugSearchStreamRunner = (_, __) async { searches++; };
    await mount(tester, () async => [source('任意直播源', search: false)], brightness: Brightness.dark);
    expect(find.text('已启用的内容源暂不支持搜索'), findsOneWidget);
    expect(find.text('可在设置中启用其他支持搜索的内容源'), findsOneWidget);
    await tester.enterText(find.byType(EditableText), '测试');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(searches, 0);
    await finish(tester);
  });

  testWidgets('metadata loading and failure are separate and original retry keeps input', (tester) async {
    final pending = Completer<dynamic>();
    var reads = 0;
    var searches = 0;
    SearchPageState.debugSearchStreamRunner = (_, __) async { searches++; };
    await mount(tester, () {
      if (++reads == 1) return pending.future;
      return Future.value([source('新源')]);
    });
    expect(find.text('正在读取内容源'), findsOneWidget);
    expect(find.text('尚未启用内容源'), findsNothing);
    await tester.enterText(find.byType(EditableText), '保留关键词');
    await tester.pump();
    pending.completeError(StateError('owned metadata failure'));
    await tester.pumpAndSettle();
    expect(find.text('内容源读取失败'), findsOneWidget);
    expect(find.textContaining('owned metadata failure'), findsNothing);
    await tester.tap(find.text('重新读取内容源'));
    await tester.pumpAndSettle();
    expect(reads, 2);
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, '保留关键词');
    expect(find.text('内容源读取失败'), findsNothing);
    await tester.tap(find.byType(ui.FilledButton));
    await tester.pumpAndSettle();
    expect(searches, 1);
    await finish(tester);
  });

  for (final kind in ['js', 'declarative', 'tvbox']) {
    testWidgets('$kind searchable source survives capability refresh and empty result', (tester) async {
      var rows = [source('当前源', search: false, kind: kind)];
      var searches = 0;
      SearchPageState.debugSearchStreamRunner = (_, onEvent) async {
        searches++;
        onEvent(const SearchStreamEvent(kind: SearchEventKind.hit,
          provider: '当前源', providerName: '当前源', items: []));
      };
      final key = await mount(tester, () async => rows);
      expect(find.text('已启用的内容源暂不支持搜索'), findsOneWidget);
      rows = [source('当前源', kind: kind)];
      await key.currentState!.providersChanged();
      await tester.pumpAndSettle();
      expect(find.text('搜索全部内容源'), findsOneWidget);
      await tester.enterText(find.byType(EditableText), '空结果');
      await tester.pump();
      await tester.tap(find.byType(ui.FilledButton));
      await tester.pumpAndSettle();
      expect(searches, 1);
      expect(find.text('没有找到相关内容'), findsOneWidget);
      expect(find.text('尚未启用内容源'), findsNothing);
      expect(find.text('已启用的内容源暂不支持搜索'), findsNothing);
      await finish(tester);
    });
  }
}

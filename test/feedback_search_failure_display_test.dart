import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/ui/search_page.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

import 'feedback_search_source_states_test.dart' as harness;

void main() {
  tearDown(() {
    SourinCore.debugCallAsyncTransport = null;
    SearchPageState.debugAggChannelNamesFetcher = null;
    SearchPageState.debugSearchStreamRunner = null;
  });

  for (final brightness in Brightness.values) {
    testWidgets('typed search failure reaches safe display in $brightness', (tester) async {
      var kind = 'parse';
      SearchPageState.debugSearchStreamRunner = (_, onEvent) async {
        onEvent(SearchStreamEvent.fromJson({
          'kind': 'miss', 'provider': 'typed-source', 'error_kind': kind,
          'reason': '上游返回了错误结构 private-response Cookie: private-token',
        }));
      };
      await harness.mount(tester, () async => [
        {...harness.source('typed-source'), 'name': '类型验收源'},
      ], brightness: brightness);
      await tester.enterText(find.byType(EditableText), '测试');
      await tester.pump();
      for (final expected in {
        'parse': '源返回的数据格式无法解析，可重试或更新源配置',
        'network': '本次网络请求未完成',
        'unknown-private-kind': '本次请求未完成，可重试或查看源配置',
      }.entries) {
        kind = expected.key;
        await tester.tap(find.byType(ui.FilledButton));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('1 个源未能返回结果'));
        await tester.pumpAndSettle();
        expect(find.text('类型验收源'), findsOneWidget);
        expect(find.text('· ${expected.value}'), findsOneWidget);
        expect(find.textContaining('private-response'), findsNothing);
        expect(find.textContaining('private-token'), findsNothing);
        expect(find.textContaining('unknown-private-kind'), findsNothing);
      }
      await harness.finish(tester);
    });

    testWidgets('declared unavailable source is distinct from a request failure in $brightness', (tester) async {
      var working = false;
      SearchPageState.debugSearchStreamRunner = (_, onEvent) async {
        onEvent(const SearchStreamEvent(
          kind: SearchEventKind.miss,
          provider: 'declared-source',
          reason: '站点停止服务 private-response Cookie: private-token',
        ));
      };
      final key = await harness.mount(tester, () async => [
        {
          ...harness.source('declared-source', kind: 'http'),
          'name': '上游状态源',
          'working': working,
          'broken_reason': '站点停止服务 private-response Cookie: private-token',
        },
      ], brightness: brightness);
      await tester.enterText(find.byType(EditableText), '测试');
      await tester.pump();
      await tester.tap(find.byType(ui.FilledButton));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('1 个源未能返回结果'));
      await tester.pumpAndSettle();
      expect(find.text('上游状态源'), findsOneWidget);
      expect(find.textContaining('源已声明不可用，可在设置中查看原因或更新配置'), findsOneWidget);
      expect(find.textContaining('本次请求未完成，可重试或查看源配置'), findsNothing);
      expect(find.textContaining('private-response'), findsNothing);
      expect(find.textContaining('private-token'), findsNothing);
      working = true;
      await key.currentState!.providersChanged();
      await tester.pumpAndSettle();
      await tester.tap(find.byType(ui.FilledButton));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('1 个源未能返回结果'));
      await tester.pumpAndSettle();
      expect(find.textContaining('源已声明不可用'), findsNothing,
        reason: 'Raw failure wording must not override current manifest status');
      expect(find.textContaining('本次请求未完成，可重试或查看源配置'), findsOneWidget);
      await harness.finish(tester);
    });

    testWidgets('search failure uses current name and safe reason in $brightness', (tester) async {
      var fail = true;
      SearchPageState.debugSearchStreamRunner = (_, onEvent) async {
        onEvent(SearchStreamEvent(
          kind: fail ? SearchEventKind.miss : SearchEventKind.hit,
          provider: 'owned-id',
          reason: fail
              ? 'network: HTTP 503 Service Unavailable: {"secret":"private-response", "url":"https://peer.invalid/?token=private-token"}'
              : null,
        ));
      };
      await harness.mount(tester, () async => [
        {...harness.source('owned-id'), 'name': '当前源名称'},
      ], brightness: brightness);
      await tester.enterText(find.byType(EditableText), '测试');
      await tester.pump();
      await tester.tap(find.byType(ui.FilledButton));
      await tester.pumpAndSettle();
      final failed = find.text('1 个源未能返回结果');
      await tester.ensureVisible(failed);
      await tester.pumpAndSettle();
      expect(failed, findsOneWidget);
      expect(find.text('当前源名称'), findsOneWidget);
      expect(find.textContaining('源请求返回 HTTP 503'), findsOneWidget);
      expect(find.textContaining('owned-id'), findsNothing);
      expect(find.textContaining('private-response'), findsNothing);
      expect(find.textContaining('private-token'), findsNothing);
      fail = false;
      await tester.tap(find.byType(ui.FilledButton));
      await tester.pumpAndSettle();
      expect(find.text('没有找到相关内容'), findsOneWidget);
      expect(find.textContaining('个源未能返回结果'), findsNothing);
      await harness.finish(tester);
    });
  }

  testWidgets('failure list wraps long names and never paints raw unknown failures', (tester) async {
    final longName = List.filled(18, '很长的源名称').join();
    SearchPageState.debugSearchStreamRunner = (_, onEvent) async {
      onEvent(SearchStreamEvent(kind: SearchEventKind.miss,
        provider: 'long-id', providerName: longName,
        reason: 'unknown private-response Cookie: private-token'));
    };
    await harness.mount(tester, () async => [harness.source('long-id')]);
    tester.view.physicalSize = const Size(600, 600);
    await tester.pump();
    await tester.enterText(find.byType(EditableText), '测试');
    await tester.pump();
    await tester.tap(find.byType(ui.FilledButton));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('1 个源未能返回结果'));
    await tester.pumpAndSettle();
    expect(find.text(longName), findsOneWidget);
    expect(find.textContaining('本次请求未完成，可重试或查看源配置'), findsOneWidget);
    expect(find.textContaining('private-response'), findsNothing);
    expect(find.textContaining('private-token'), findsNothing);
    await harness.finish(tester);
  });
}

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/browse_page.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

Map<String, dynamic> page(String title, {int page = 1, int pageCount = 1}) => {
  'items': title.isEmpty
      ? []
      : [
          {'id': title, 'title': title},
        ],
  'page': page,
  'page_count': pageCount,
};

Future<void> mount(
  WidgetTester tester,
  Future<dynamic> Function(String, Map<String, dynamic>) call, {
  Brightness brightness = Brightness.light,
}) async {
  tester.view.physicalSize = const Size(900, 600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  DiskCache.debugResetForTest();
  SourinCore.debugCallAsyncTransport = (command, args) =>
      call(command, args ?? <String, dynamic>{});
  final theme = AppTheme.themeFor(brightness);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: const Scaffold(
        body: BrowsePage(
          provider: 'browse-owned',
          categoryId: 'a',
          title: '分类甲',
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> finish(WidgetTester tester) async {
  expect(tester.takeException(), isNull);
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
}

const categories = [
  {'id': 'a', 'name': '分类甲'},
  {'id': 'b', 'name': '分类乙'},
];

void main() {
  tearDown(() async {
    SourinCore.debugCallAsyncTransport = null;
    await SourceHealthStore.instance.flush();
    DiskCache.debugResetForTest();
  });

  for (final brightness in Brightness.values) {
    testWidgets(
      'browse failure is not empty and original retry recovers in $brightness',
      (tester) async {
        var fail = true;
        final pages = <int>[];
        await mount(tester, (command, args) async {
          if (command == 'get_categories') return categories;
          expect(command, 'get_list');
          pages.add(args['page'] as int);
          if (fail) {
            throw SourinCoreException(
              'HTTP 503 private-response Cookie: private-token',
              'network',
            );
          }
          return page('');
        }, brightness: brightness);
        expect(find.text('分类内容加载失败'), findsOneWidget);
        expect(find.text('源请求返回 HTTP 503'), findsOneWidget);
        expect(find.text('这个分类暂无内容'), findsNothing);
        expect(find.textContaining('private-token'), findsNothing);
        fail = false;
        await tester.tap(find.widgetWithText(ui.TextButton, '重试'));
        await tester.pumpAndSettle();
        expect(find.text('分类内容加载失败'), findsNothing);
        expect(find.text('这个分类暂无内容'), findsOneWidget);
        expect(pages, [1, 1]);
        await finish(tester);
      },
    );
  }

  testWidgets('failed category switch cannot display previous category items', (
    tester,
  ) async {
    final late = Completer<dynamic>();
    var attemptsB = 0;
    await mount(tester, (command, args) async {
      if (command == 'get_categories') return categories;
      if (args['category_id'] == 'a') return page('甲作品');
      if (++attemptsB == 1) throw SourinCoreException('bad response', 'parse');
      return late.future;
    });
    expect(find.text('甲作品'), findsOneWidget);
    await tester.tap(find.widgetWithText(ui.FilterChip, '分类乙'));
    await tester.pumpAndSettle();
    expect(find.text('甲作品'), findsNothing);
    expect(find.text('分类内容加载失败'), findsOneWidget);
    expect(find.textContaining('格式无法解析'), findsOneWidget);
    await tester.tap(find.widgetWithText(ui.TextButton, '重试'));
    await tester.pump();
    await tester.tap(find.widgetWithText(ui.FilterChip, '分类甲'));
    await tester.pumpAndSettle();
    late.completeError(SourinCoreException('HTTP 502', 'network'));
    await tester.pumpAndSettle();
    expect(find.text('甲作品'), findsOneWidget);
    expect(find.text('分类内容加载失败'), findsNothing);
    expect(find.textContaining('HTTP 502'), findsNothing);
    await finish(tester);
  });

  testWidgets(
    'category directory failure remains visible while current content works',
    (tester) async {
      var fail = true;
      final ids = <String>[];
      await mount(tester, (command, args) async {
        if (command == 'get_categories') {
          if (fail) {
            throw SourinCoreException(
              'bad directory private-response',
              'parse',
            );
          }
          return [
            {'id': 'c', 'name': '当前分类丙'},
          ];
        }
        ids.add(args['category_id'] as String);
        return page(args['category_id'] == 'c' ? '丙作品' : '甲作品');
      });
      expect(find.text('分类目录加载失败'), findsOneWidget);
      expect(find.text('甲作品'), findsOneWidget);
      fail = false;
      await tester.tap(find.widgetWithText(ui.TextButton, '重试分类'));
      await tester.pumpAndSettle();
      expect(find.text('分类目录加载失败'), findsNothing);
      expect(find.text('甲作品'), findsNothing);
      expect(find.text('丙作品'), findsOneWidget);
      expect(ids, ['a', 'c']);
      await finish(tester);
    },
  );

  testWidgets(
    'failed next page retains content and retry requests the same page',
    (tester) async {
      final requests = <int>[];
      var fail = true;
      await mount(tester, (command, args) async {
        if (command == 'get_categories') return categories;
        final p = args['page'] as int;
        requests.add(p);
        if (p == 2 && fail) throw SourinCoreException('HTTP 503', 'network');
        return page(p == 1 ? '第一页作品' : '第二页作品', page: p, pageCount: 2);
      });
      expect(requests, [1, 2]);
      expect(find.text('下一页加载失败'), findsOneWidget);
      expect(find.text('第一页作品'), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      expect(requests, [
        1,
        2,
      ], reason: 'A failed page must not trigger an automatic request loop');
      fail = false;
      await tester.ensureVisible(find.widgetWithText(ui.TextButton, '重试'));
      await tester.tap(find.widgetWithText(ui.TextButton, '重试'));
      await tester.pumpAndSettle();
      expect(requests, [1, 2, 2]);
      expect(find.text('第一页作品'), findsOneWidget);
      expect(find.text('第二页作品'), findsOneWidget);
      expect(find.text('下一页加载失败'), findsNothing);
      await finish(tester);
    },
  );

  testWidgets(
    'successful empty directory does not request a removed category',
    (tester) async {
      final commands = <String>[];
      await mount(tester, (command, args) async {
        commands.add(command);
        if (command == 'get_categories') return [];
        return page('过期分类作品');
      });
      expect(commands, ['get_categories']);
      expect(find.text('当前源暂时没有分类'), findsOneWidget);
      expect(find.text('过期分类作品'), findsNothing);
      expect(find.widgetWithText(ui.FilterChip, '分类甲'), findsNothing);
      await finish(tester);
    },
  );

  testWidgets(
    'repeated retry during loading sends one request and late success is discarded',
    (tester) async {
      final pending = Completer<dynamic>();
      var aCalls = 0;
      await mount(tester, (command, args) async {
        if (command == 'get_categories') return categories;
        if (args['category_id'] == 'b') return page('乙作品');
        if (++aCalls == 1) throw SourinCoreException('HTTP 503', 'network');
        return pending.future;
      });
      final retry = tester
          .widget<ui.TextButton>(find.widgetWithText(ui.TextButton, '重试'))
          .onPressed!;
      retry();
      retry();
      await tester.pump();
      expect(aCalls, 2);
      await tester.tap(find.widgetWithText(ui.FilterChip, '分类乙'));
      await tester.pumpAndSettle();
      pending.complete(page('旧甲迟到作品'));
      await tester.pumpAndSettle();
      expect(find.text('乙作品'), findsOneWidget);
      expect(find.text('旧甲迟到作品'), findsNothing);
      expect(find.text('分类内容加载失败'), findsNothing);
      await finish(tester);
    },
  );

  testWidgets(
    'directory retry supersedes an in-flight page for the same category',
    (tester) async {
      final pending = Completer<dynamic>();
      var directoryCalls = 0;
      var listCalls = 0;
      await mount(tester, (command, args) async {
        if (command == 'get_categories') {
          if (++directoryCalls == 1) {
            throw SourinCoreException('HTTP 503', 'network');
          }
          return categories;
        }
        if (++listCalls == 1) throw SourinCoreException('HTTP 503', 'network');
        if (listCalls == 2) return pending.future;
        return page('最新甲作品');
      });
      await tester.tap(find.widgetWithText(ui.TextButton, '重试'));
      await tester.pump();
      await tester.tap(find.widgetWithText(ui.TextButton, '重试分类'));
      await tester.pumpAndSettle();
      expect(find.text('最新甲作品'), findsOneWidget);
      pending.complete(page('旧甲迟到作品'));
      await tester.pumpAndSettle();
      expect(find.text('最新甲作品'), findsOneWidget);
      expect(find.text('旧甲迟到作品'), findsNothing);
      expect(listCalls, 3);
      await finish(tester);
    },
  );
}

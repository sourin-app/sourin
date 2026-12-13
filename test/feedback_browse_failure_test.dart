import 'dart:async';

import 'package:flutter/gestures.dart';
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

  testWidgets('a current category 502 retries only its original request', (
    tester,
  ) async {
    final requests = <(String, Object?, Object?, Object?)>[];
    var listCalls = 0;
    await mount(tester, (command, args) async {
      requests.add((command, args['provider'], args['category_id'], args['page']));
      if (command == 'get_categories') return categories;
      expect(command, 'get_list');
      if (++listCalls == 1) {
        throw SourinCoreException('AppGet 分类请求返回 HTTP 502', 'network');
      }
      return page('重试后的作品');
    });
    expect(find.text('源请求返回 HTTP 502'), findsOneWidget);
    expect(find.text('这个分类暂无内容'), findsNothing);
    const original = ('get_list', 'browse-owned', 'a', 1);
    expect(requests.where((r) => r.$1 == 'get_list'), [original]);
    final beforeRetry = requests.length;
    await tester.tap(find.widgetWithText(ui.TextButton, '重试'));
    await tester.pumpAndSettle();
    expect(requests.skip(beforeRetry), [original]);
    expect(find.text('重试后的作品'), findsOneWidget);
    expect(find.text('源请求返回 HTTP 502'), findsNothing);
    await finish(tester);
  });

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
    'CMS directory business code allows retry without treating it as HTTP or empty',
    (tester) async {
      var attempts = 0;
      final ids = <String>[];
      await mount(tester, (command, args) async {
        if (command == 'get_categories') {
          if (++attempts == 1) {
            throw SourinCoreException(
              '分类接口返回失败状态（code=500） private-response',
              'parse',
            );
          }
          return [categories.last];
        }
        expect(command, 'get_list');
        ids.add(args['category_id'] as String);
        return page(ids.last == 'b' ? '乙作品' : '甲作品');
      });
      expect(find.text('分类目录加载失败'), findsOneWidget);
      expect(find.text('源返回错误码 500'), findsOneWidget);
      expect(find.textContaining('HTTP 500'), findsNothing);
      expect(find.textContaining('private-response'), findsNothing);
      expect(find.text('当前源暂时没有分类'), findsNothing);
      expect(find.text('甲作品'), findsOneWidget);
      await tester.tap(find.widgetWithText(ui.TextButton, '重试分类'));
      await tester.pumpAndSettle();
      expect(attempts, 2);
      expect(ids, ['a', 'b']);
      expect(find.text('源返回错误码 500'), findsNothing);
      expect(find.text('甲作品'), findsNothing);
      expect(find.text('乙作品'), findsOneWidget);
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
    'wheel pagination retries a 502 at the grid footer and stops after an empty page',
    (tester) async {
      final requests = <int>[];
      const firstTitle = '第一页作品 1';
      const recoveredTitle = '重试后作品';
      await mount(tester, (command, args) async {
        if (command == 'get_categories') return categories;
        expect(command, 'get_list');
        final requested = args['page'] as int;
        final firstPageTwoAttempt = requested == 2 && !requests.contains(2);
        requests.add(requested);
        if (firstPageTwoAttempt) {
          throw SourinCoreException('HTTP 502', 'network');
        }
        return {
          'page': requested,
          'items': [
            if (requested == 1)
              for (var i = 1; i <= 48; i++)
                {'id': 'first-$i', 'title': '第一页作品 $i'},
            if (requested == 2) {'id': 'recovered', 'title': recoveredTitle},
          ],
        };
      });
      final browse = find.byType(BrowsePage);
      final scroller = find.descendant(
        of: browse,
        matching: find.byType(CustomScrollView),
      );
      final state = tester.state<BrowsePageState>(browse);
      final scroll = state.debugScrollController.position;
      final firstIds = state.debugItems.map((item) => item.id).toList();
      expect(firstIds, hasLength(48));
      Future<void> wheel(double delta) async {
        await tester.sendEventToBinding(
          PointerScrollEvent(
            kind: PointerDeviceKind.mouse,
            position: tester.getCenter(scroller),
            scrollDelta: Offset(0, delta),
          ),
        );
        await tester.pumpAndSettle();
      }

      expect(requests, [1]);
      expect(find.text(firstTitle).hitTestable(), findsOneWidget);
      final toBottom = scroll.maxScrollExtent;
      expect(toBottom, greaterThan(0));
      await wheel(toBottom);
      expect(requests, [1, 2]);
      await wheel(scroll.extentAfter);
      expect(scroll.pixels, greaterThan(0));
      expect(state.debugItems.map((item) => item.id), firstIds);
      expect(find.text('第一页作品 48').hitTestable(), findsOneWidget);
      expect(find.text('下一页加载失败').hitTestable(), findsOneWidget);
      expect(find.text('源请求返回 HTTP 502').hitTestable(), findsOneWidget);
      expect(find.text('已经到底了'), findsNothing);
      final retry = find.widgetWithText(ui.TextButton, '重试');
      expect(retry.hitTestable(), findsOneWidget);
      expect(requests, [1, 2]);

      await tester.tap(retry, kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(requests, [1, 2, 2]);
      expect(state.debugItems, hasLength(49));
      expect(state.debugItems.take(48).map((item) => item.id), firstIds);
      expect(state.debugItems.last.title, recoveredTitle);
      expect(find.text('下一页加载失败'), findsNothing);

      // The new item may fit in the last row without extending the grid.
      await wheel(-scroll.viewportDimension);
      await wheel(scroll.extentAfter);
      expect(requests, [1, 2, 2, 3]);
      expect(state.debugHasMore, isFalse);
      expect(state.debugItems, hasLength(49));
      // The terminal footer can change the scroll extent when page 3 arrives.
      await wheel(scroll.extentAfter);
      expect(find.text(recoveredTitle).hitTestable(), findsOneWidget);
      expect(find.text('已经到底了').hitTestable(), findsOneWidget);
      expect(find.text('这个分类暂无内容'), findsNothing);

      await wheel(-scroll.viewportDimension);
      expect(scroll.pixels, lessThan(scroll.maxScrollExtent));
      await wheel(scroll.extentAfter);
      expect(scroll.pixels, scroll.maxScrollExtent);
      expect(requests, [1, 2, 2, 3]);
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

  for (final (firstPageCount, total, expectedPages) in [
    (2, 1, [1, 2]),
    (1, 5, [1]),
    (null, 2, [1, 2]),
    (0, 1, [1]),
    (null, 0, [1, 2]),
  ]) {
    testWidgets('pagination limits: count=$firstPageCount total=$total', (
      tester,
    ) async {
      final requests = <int>[];
      await mount(tester, (command, args) async {
        if (command == 'get_categories') return categories;
        final p = args['page'] as int;
        requests.add(p);
        return {
          'items': [
            {'id': '$p', 'title': '作品$p'},
          ],
          'page': p,
          'page_count': p == 1
              ? firstPageCount
              : (firstPageCount == 2 || total == 0 ? 2 : null),
          'total': total,
        };
      });
      final state = tester.state<BrowsePageState>(find.byType(BrowsePage));
      await state.debugLoadMore();
      await tester.pumpAndSettle();
      expect(requests, expectedPages);
      expect(state.debugItemCount, expectedPages.length);
      expect(state.debugHasMore, isFalse);
      await finish(tester);
    });
  }

  testWidgets('successful empty page ends all pagination until category switch', (
    tester,
  ) async {
    final requests = <(String, int)>[];
    await mount(tester, (command, args) async {
      if (command == 'get_categories') return categories;
      final cat = args['category_id'] as String;
      final p = args['page'] as int;
      requests.add((cat, p));
      return page(
        cat == 'a' && p == 2 ? '' : '作品$p',
        page: p,
        pageCount: cat == 'a' ? 3 : 2,
      );
    });
    final state = tester.state<BrowsePageState>(find.byType(BrowsePage));
    expect(requests, [('a', 1), ('a', 2)]);
    expect(state.debugHasMore, isFalse);
    expect(find.text('已经到底了'), findsOneWidget);
    await state.debugLoadMore();
    await tester.pumpAndSettle();
    expect(requests, [('a', 1), ('a', 2)]);

    await tester.tap(find.widgetWithText(ui.FilterChip, '分类乙'));
    await tester.pumpAndSettle();
    expect(requests, [('a', 1), ('a', 2), ('b', 1), ('b', 2)]);
    expect(state.debugItemCount, 2);
    expect(find.text('作品1'), findsOneWidget);
    expect(find.text('作品2'), findsOneWidget);
    await finish(tester);
  });

  for (final wrongPage in [false, true]) {
    testWidgets('retry repeated results or a mismatched page ($wrongPage)', (
      tester,
    ) async {
      final requests = <int>[];
      var retry = false;
      await mount(tester, (command, args) async {
        if (command == 'get_categories') return categories;
        final p = args['page'] as int;
        requests.add(p);
        return {
          'items': [
            {'id': 'first', 'title': '第一页作品'},
            {'id': 'first', 'title': '重复作品'},
            if (p == 2 && (retry || wrongPage))
              {'id': 'second', 'title': '第二页作品'},
          ],
          'page': p == 2 && wrongPage && !retry ? 1 : p,
          'page_count': 2,
          'total': 2,
        };
      });
      final state = tester.state<BrowsePageState>(find.byType(BrowsePage));
      expect(requests, [1, 2]);
      expect(state.debugPage, 1);
      expect(state.debugItemCount, 1);
      expect(find.text('下一页加载失败'), findsOneWidget);
      expect(
        find.textContaining(wrongPage ? '页码与请求不符' : '全部重复'),
        findsOneWidget,
      );
      expect(find.text('第二页作品'), findsNothing);
      await state.debugLoadMore();
      await tester.pumpAndSettle();
      expect(requests, [1, 2]);

      retry = true;
      final button = find.widgetWithText(ui.TextButton, '重试');
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(requests, [1, 2, 2]);
      expect(state.debugPage, 2);
      expect(state.debugItemCount, 2);
      expect(find.text('第一页作品'), findsOneWidget);
      expect(find.text('第二页作品'), findsOneWidget);
      expect(find.text('重复作品'), findsNothing);
      expect(find.text('下一页加载失败'), findsNothing);
      await finish(tester);
    });
  }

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

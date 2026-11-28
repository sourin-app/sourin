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

// Keep the real BrowsePage, APIs and lease parsing. The transport holds only
// the first request while the same configuration notifications go A -> B -> A.
void main() {
  const provider = 'owned-browse-roundtrip';
  final tagA = 'tvbox-vod-v1:${'a' * 64}';
  final tagB = 'tvbox-vod-v1:${'b' * 64}';
  final health = SourceHealthStore.instance;
  void accept(String tag) => health.setCurrentConfigurations(
    [(id: provider, managed: true, tag: tag)],
    retryAllowed: {provider: true},
  );
  Map<String, Object?> reply(Object data) => {
    '_sourin_health': 1,
    'health_lease': {'provider_id': provider, 'config_tag': tagA},
    'data': data,
  };
  Object payload(String command, {required bool current}) =>
      command == 'get_categories'
      ? [
          {
            'id': current ? 'new-category' : 'old-category',
            'name': current ? '当前动态分类' : '过期动态分类',
          },
        ]
      : {
          'items': [
            {
              'id': current ? 'new-item' : 'old-item',
              'title': current ? '当前作品' : '过期作品',
            },
          ],
          'page': 1,
          'page_count': 1,
        };
  setUp(() async {
    // These page tests need configuration ownership, not disk persistence.
    // Reset between two disabled roots so no IO is scheduled in fake time.
    DiskCache.debugResetForTest('');
    await health.load();
    DiskCache.debugResetForTest();
    await health.load();
    accept(tagA);
  });
  tearDown(() async {
    SourinCore.debugCallAsyncTransport = null;
    await health.flush();
    DiskCache.debugResetForTest();
  });
  Future<void> advance(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  for (final command in ['get_categories', 'get_list', 'get_rank']) {
    for (final failed in [false, true]) {
      testWidgets(
        'browse $command rejects old ${failed ? 'failure' : 'success'} after A B A and retries current directory',
        (tester) async {
          final held = Completer<dynamic>();
          var entered = false;
          var replaced = false;
          final requests = <Map<String, dynamic>>[];
          SourinCore.debugCallAsyncTransport = (actual, args) async {
            expect(args?['with_health_lease'], isTrue);
            requests.add({'command': actual, ...args!});
            if (actual == command && !entered) {
              entered = true;
              return held.future;
            }
            expect([
              'get_categories',
              'get_list',
              'get_rank',
            ], contains(actual));
            return reply(payload(actual, current: replaced));
          };
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = const Size(900, 600);
          final theme = AppTheme.themeFor(Brightness.light);
          try {
            await tester.pumpWidget(
              MaterialApp(
                theme: theme,
                builder: (_, child) => AppThemeHost(data: theme, child: child!),
                home: Scaffold(
                  body: BrowsePage(
                    provider: provider,
                    categoryId: command == 'get_rank' ? '' : 'old-category',
                    rankId: command == 'get_rank' ? 'owned-rank' : '',
                    title: '浏览测试',
                  ),
                ),
              ),
            );
            await advance(tester);
            expect(entered, isTrue);
            final initialRequests = requests.length;
            health.invalidateProvider(provider);
            accept(tagB);
            health.invalidateProvider(provider);
            accept(tagA);
            replaced = true;
            held.complete(
              failed
                  ? {
                      '_sourin_health': 1,
                      'health_lease': {
                        'provider_id': provider,
                        'config_tag': tagA,
                      },
                      'error': 'old HTTP 503',
                      'kind': 'network',
                    }
                  : reply(payload(command, current: false)),
            );
            await advance(tester);
            expect(find.text('过期作品'), findsNothing);
            expect(find.widgetWithText(ui.FilterChip, '过期动态分类'), findsNothing);
            expect(find.textContaining('HTTP 503'), findsNothing);
            expect(find.text('内容源配置已更新，请重试'), findsOneWidget);
            expect(
              requests,
              hasLength(initialRequests),
              reason: 'A replaced directory must not automatically request its old category.',
            );
            final retry = find.widgetWithText(
              ui.TextButton,
              command == 'get_categories' ? '重试分类' : '重试',
            );
            await tester.ensureVisible(retry);
            await tester.tap(retry);
            await advance(tester);
            expect(find.text('当前作品'), findsOneWidget);
            expect(find.text('内容源配置已更新，请重试'), findsNothing);
            if (command != 'get_rank') {
              expect(requests.last['category_id'], 'new-category');
              expect(
                find.widgetWithText(ui.FilterChip, '当前动态分类'),
                findsOneWidget,
              );
            }
            expect(health.debugActiveTicketCount, 0);
            expect(
              health.snapshot(provider).requests.every((row) => row.succeeded),
              isTrue,
            );
            expect(tester.takeException(), isNull);
          } finally {
            if (!held.isCompleted) {
              held.complete(reply(payload(command, current: true)));
            }
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(seconds: 2));
            tester.view.reset();
          }
        },
      );
    }
  }

  for (final failed in [false, true]) {
    testWidgets(
      'replaced next page clears old content and recovers through a failed then empty directory ($failed)',
      (tester) async {
        final held = Completer<dynamic>();
        var replaced = false;
        var directoryAttempts = 0;
        final requests = <Map<String, dynamic>>[];
        SourinCore.debugCallAsyncTransport = (command, args) async {
          requests.add({'command': command, ...args!});
          if (command == 'get_categories') {
            if (replaced) {
              if (++directoryAttempts == 1) {
                throw SourinCoreException('HTTP 502', 'network');
              }
              return reply(<Object>[]);
            }
            return reply(payload(command, current: false));
          }
          expect(command, 'get_list');
          if (args['page'] == 2) return held.future;
          return reply({
            'items': [
              {'id': 'before', 'title': '原配置第一页'},
            ],
            'page': 1,
            'page_count': 2,
          });
        };
        final theme = AppTheme.themeFor(Brightness.light);
        try {
          await tester.pumpWidget(
            MaterialApp(
              theme: theme,
              builder: (_, child) => AppThemeHost(data: theme, child: child!),
              home: const Scaffold(
                body: BrowsePage(
                  provider: provider,
                  categoryId: 'old-category',
                ),
              ),
            ),
          );
          await advance(tester);
          expect(find.text('原配置第一页'), findsOneWidget);
          expect(requests.last['page'], 2);
          final oldChip = tester
              .widget<ui.FilterChip>(
                find.widgetWithText(ui.FilterChip, '过期动态分类'),
              )
              .onSelected!;
          health.invalidateProvider(provider);
          accept(tagB);
          health.invalidateProvider(provider);
          accept(tagA);
          replaced = true;
          held.complete(
            failed
                ? {
                    '_sourin_health': 1,
                    'health_lease': {
                      'provider_id': provider,
                      'config_tag': tagA,
                    },
                    'error': 'old HTTP 503',
                    'kind': 'network',
                  }
                : reply(payload('get_list', current: false)),
          );
          await advance(tester);
          expect(find.text('原配置第一页'), findsNothing);
          expect(find.text('过期作品'), findsNothing);
          expect(find.textContaining('HTTP 503'), findsNothing);
          expect(find.text('内容源配置已更新，请重试'), findsOneWidget);
          expect(find.byType(ui.CircularProgressIndicator), findsNothing);
          final oldCount = requests.length;
          oldChip(true);
          await advance(tester);
          expect(
            requests,
            hasLength(oldCount),
            reason: 'An obsolete callback cannot request its removed category.',
          );
          await tester.tap(find.widgetWithText(ui.TextButton, '重试'));
          await advance(tester);
          expect(find.text('源请求返回 HTTP 502'), findsOneWidget);
          expect(requests, hasLength(oldCount + 1));
          await tester.tap(find.widgetWithText(ui.TextButton, '重试分类'));
          await advance(tester);
          expect(find.text('当前源暂时没有分类'), findsOneWidget);
          expect(requests, hasLength(oldCount + 2));
          expect(requests.last['command'], 'get_categories');
          expect(health.debugActiveTicketCount, 0);
          expect(tester.takeException(), isNull);
        } finally {
          if (!held.isCompleted) {
            held.complete(reply(payload('get_list', current: true)));
          }
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 2));
        }
      },
    );
  }
}

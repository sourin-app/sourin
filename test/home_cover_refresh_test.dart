import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide Page;
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/home_mode.dart';
import 'package:sourin_spike/ui/widgets/my_shelf.dart';
import 'package:sourin_spike/ui/widgets/poster_card.dart';

import 'zz_feedback_home_loading_test.dart' as fixture;

class _RealHttp extends HttpOverrides {}

void main() {
  setUp(() => HomeModeStore.resetForTest(HomeLayoutMode.classic));
  tearDown(HomeModeStore.resetForTest);

  for (final recoverOnRefresh in [true, false]) {
    testWidgets(
      'home refresh retries failed covers and keeps successful images (recover=$recoverOnRefresh)',
      (tester) async {
        final previous = HttpOverrides.current;
        HttpOverrides.global = _RealHttp();
        addTearDown(() => HttpOverrides.global = previous);
        final calls = <String, int>{};
        var recovered = false;
        late HttpServer server;
        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          server.listen((request) async {
            request.response.persistentConnection = false;
            final path = request.uri.path;
            calls.update(path, (v) => v + 1, ifAbsent: () => 1);
            if (path == '/failed' && !recovered) {
              request.response.statusCode = 503;
            } else {
              request.response.headers.contentType = ContentType(
                'image',
                'png',
              );
              request.response.add(
                base64Decode(
                  'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAD0lEQVR4nGNg+M8AQhAKABvyA/1tVLjHAAAAAElFTkSuQmCC',
                ),
              );
            }
            await request.response.close();
          });
        });
        addTearDown(() => server.close(force: true));
        SourinApi.debugSetListFetchers(
          getList: (_, __, {int page = 1}) async => Page(
            items: [
              MediaItem(
                id: 'good',
                title: '有效封面',
                cover: 'http://127.0.0.1:${server.port}/good',
              ),
              MediaItem(
                id: 'failed',
                title: '失败封面',
                cover: 'http://127.0.0.1:${server.port}/failed',
              ),
            ],
          ),
        );
        const groups = [
          ProviderGroup(
            provider: 'fixture',
            providerName: '测试源',
            sections: [
              Section(
                id: 'recent',
                title: '当前分区',
                source: SectionSource(type: 'category', categoryId: 'recent'),
              ),
            ],
          ),
        ];
        var homeReads = 0;
        final pending = Completer<List<ProviderGroup>>();
        await fixture.home(
          tester,
          () => ++homeReads == 1 ? Future.value(groups) : pending.future,
        );
        addTearDown(() {
          if (!pending.isCompleted) pending.complete(groups);
        });
        Finder card(String title) =>
            find.byWidgetPredicate((w) => w is PosterCard && w.title == title);
        Finder images(String title) =>
            find.descendant(of: card(title), matching: find.byType(Image));
        bool decoded(String title) => tester
            .renderObjectList<RenderImage>(
              find.descendant(of: card(title), matching: find.byType(RawImage)),
            )
            .any((r) => r.image != null);
        Future<void> until(bool Function() ready, String reason) async {
          final watch = Stopwatch()..start();
          while (!ready() && watch.elapsed < const Duration(seconds: 9)) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 30)),
            );
            await tester.pump(const Duration(milliseconds: 30));
          }
          expect(ready(), isTrue, reason: reason);
        }

        await until(
          () =>
              calls['/failed'] == 1 &&
              images('失败封面').evaluate().isEmpty &&
              decoded('有效封面'),
          'Initial image state',
        );
        await tester.pump(const Duration(seconds: 3));
        await until(
          () => calls['/failed'] == 2 && images('失败封面').evaluate().isEmpty,
          'First automatic retry',
        );
        await tester.pump(const Duration(seconds: 5));
        await until(
          () => calls['/failed'] == 3 && images('失败封面').evaluate().isEmpty,
          'Second automatic retry',
        );
        final goodImage = tester.widget<Image>(images('有效封面'));
        recovered = recoverOnRefresh;
        await tester.tap(
          find.byKey(const ValueKey('home-refresh-current-source')),
        );
        await tester.pump();
        await until(
          () =>
              calls['/failed'] == 4 &&
              (recoverOnRefresh
                  ? decoded('失败封面')
                  : images('失败封面').evaluate().isEmpty),
          'Original home refresh must retry the image even while metadata is pending',
        );
        expect(tester.widget<Image>(images('有效封面')), same(goodImage));
        expect(calls['/good'], 1);
        await tester.tap(
          find.byKey(const ValueKey('home-refresh-current-source')),
          warnIfMissed: false,
        );
        await fixture.frames(tester);
        expect(homeReads, 2);
        expect(calls['/failed'], 4);
        if (!recoverOnRefresh) {
          await tester.pump(const Duration(seconds: 3));
          await until(
            () => calls['/failed'] == 5 && images('失败封面').evaluate().isEmpty,
            'First refreshed automatic retry',
          );
          await tester.pump(const Duration(seconds: 5));
          await until(
            () => calls['/failed'] == 6 && images('失败封面').evaluate().isEmpty,
            'Second refreshed automatic retry',
          );
          await tester.pump(const Duration(seconds: 20));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 100)),
          );
          await tester.pump();
          expect(
            calls['/failed'],
            6,
            reason:
                'Manual refresh must retain the two automatic retries bound',
          );
        }
        pending.complete(groups);
        await fixture.frames(tester);
        expect(decoded('失败封面'), recoverOnRefresh);
        expect(tester.takeException(), isNull);
      },
      timeout: const Timeout(Duration(seconds: 50)),
    );
  }

  for (final mode in const [HomeLayoutMode.classic, HomeLayoutMode.cinema]) {
    testWidgets(
      'MyShelf is wrapped in PosterRetryScope and home items populate WorkCoverCache (${mode.name})',
      (tester) async {
        WorkCoverCache.debugClear();
        addTearDown(WorkCoverCache.debugClear);
        HomeModeStore.resetForTest(mode);

        const coverUrl = 'https://img9.doubanio.com/view/photo/s_ratio_poster/public/p12345.jpg';
        SourinApi.debugSetListFetchers(
          getList: (_, __, {int page = 1}) async => const Page(
            items: [
              MediaItem(
                id: 'fixture:m99',
                title: '测试海报同步',
                cover: coverUrl,
              ),
            ],
          ),
        );
        const groups = [
          ProviderGroup(
            provider: 'fixture',
            providerName: '测试源',
            sections: [
              Section(
                id: 'recent',
                title: '当前分区',
                source: SectionSource(type: 'category', categoryId: 'recent'),
              ),
            ],
          ),
        ];

        await fixture.home(tester, () async => groups);
        await fixture.frames(tester);

        expect(find.byType(MyShelf), findsOneWidget);
        expect(
          find.ancestor(
            of: find.byType(MyShelf),
            matching: find.byType(PosterRetryScope),
          ),
          findsOneWidget,
        );
        expect(
          WorkCoverCache.lookup(
            provider: 'fixture',
            id: 'm99',
            title: '测试海报同步',
          ),
          coverUrl,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }
}

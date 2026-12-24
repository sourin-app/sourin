import 'dart:convert';
import 'dart:io';

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/sourin_api.dart' show WorkCoverCache;
import 'package:sourin_spike/design/icons/app_icons.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/search_page.dart';
import 'package:sourin_spike/ui/widgets/poster_card.dart';

const _pngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAD0lEQVR4nGNg+M8AQhAKABvyA/1tVLjHAAAAAElFTkSuQmCC';

class _RealHttp extends HttpOverrides {}

Widget _host(Widget child, {Brightness brightness = Brightness.light}) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    builder: (_, c) => AppThemeHost(data: theme, child: c ?? const SizedBox()),
    home: Scaffold(body: child),
  );
}

SearchStreamEvent _hit(String provider, String name, List<MediaItem> items) =>
    SearchStreamEvent(
      kind: SearchEventKind.hit,
      provider: provider,
      providerName: name,
      items: items,
    );

void main() {
  test('聚合视图中重制年份冲突时不合并、不向无年份结果传图', () {
    WorkCoverCache.debugClear();
    addTearDown(WorkCoverCache.debugClear);
    final works = aggregateSearchHits('同名作品', [
      (provider: 'a', name: '来源甲', items: const [
        MediaItem(id: 'a:1', title: '同名作品', year: '1998', cover: 'https://images.example/old.jpg'),
        MediaItem(id: 'a:2', title: '同名作品', year: '2024'),
        MediaItem(id: 'a:3', title: '同名作品'),
      ]),
    ]);
    expect(works, hasLength(3));
    expect(works.where((w) => w.cover != null).single.primaryItem.id, 'a:1');
  });
  setUp(WorkCoverCache.debugClear);
  tearDown(WorkCoverCache.debugClear);

  group('PosterCard 备用封面链与渐变占位海报', () {
    testWidgets('主封面失败时自动切换到 fallbackCovers 且不触发 onCoverFailed', (
      tester,
    ) async {
      final previous = HttpOverrides.current;
      HttpOverrides.global = _RealHttp();
      addTearDown(() => HttpOverrides.global = previous);

      final hits = <String>[];
      late HttpServer server;
      await tester.runAsync(() async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          hits.add(request.uri.path);
          if (request.uri.path == '/good.png') {
            request.response.headers.contentType = ContentType('image', 'png');
            request.response.add(base64Decode(_pngBase64));
          } else {
            request.response.statusCode = HttpStatus.notFound;
          }
          await request.response.close();
        });
      });
      addTearDown(() => server.close(force: true));

      var failedCalls = 0;
      await tester.pumpWidget(
        _host(
          Center(
            child: PosterCard(
              title: '三体',
              width: 140,
              cover: 'http://127.0.0.1:${server.port}/broken-1.png',
              fallbackCovers: [
                'http://127.0.0.1:${server.port}/broken-2.png',
                'http://127.0.0.1:${server.port}/good.png',
              ],
              onCoverFailed: () => failedCalls++,
            ),
          ),
        ),
      );

      await tester.runAsync(() async {
        for (var i = 0; i < 30; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await tester.pump();
          final decoded = tester
              .renderObjectList<RenderImage>(find.byType(RawImage))
              .any((r) => r.image != null);
          if (decoded) break;
        }
      });
      await tester.pump();

      expect(hits, ['/broken-1.png', '/broken-2.png', '/good.png']);
      expect(failedCalls, 0);
      final images = tester.renderObjectList<RenderImage>(
        find.byType(RawImage),
      );
      expect(images.any((image) => image.image != null), isTrue);
      expect(
        find.byKey(const ValueKey<String>('poster-art-placeholder')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('全部候选封面失败时渲染渐变占位海报并触发 onCoverFailed', (
      tester,
    ) async {
      final previous = HttpOverrides.current;
      HttpOverrides.global = _RealHttp();
      addTearDown(() => HttpOverrides.global = previous);

      late HttpServer server;
      await tester.runAsync(() async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        });
      });
      addTearDown(() => server.close(force: true));

      var failedCalls = 0;
      await tester.pumpWidget(
        _host(
          Center(
            child: PosterCard(
              title: '星际穿越',
              width: 140,
              cover: 'http://127.0.0.1:${server.port}/bad-a.png',
              fallbackCovers: ['http://127.0.0.1:${server.port}/bad-b.png'],
              onCoverFailed: () => failedCalls++,
            ),
          ),
          brightness: Brightness.dark,
        ),
      );

      await tester.runAsync(() async {
        for (var i = 0; i < 30; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await tester.pump();
          if (failedCalls > 0) break;
        }
      });
      await tester.pump();

      expect(failedCalls, 1);
      expect(
        find.byKey(const ValueKey<String>('poster-art-placeholder')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('poster-placeholder-title')),
        findsOneWidget,
      );
      expect(find.byIcon(AppIcons.movie_outlined), findsOneWidget);
      // 语义与常规 find.text 只命中下方唯一 caption，不重复。
      expect(find.text('星际穿越'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('SearchPage 方案 A：按作品聚合、跨源封面共享与原生 Sliver 懒加载', () {
    testWidgets('默认按作品聚合、支持切换按源、单源享跨源兜底封面并写入 WorkCoverCache', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      (String, String)? opened;
      await tester.pumpWidget(
        _host(SearchPage(onOpenDetail: (p, id) => opened = (p, id))),
      );
      await tester.pump();

      final st = tester.state<SearchPageState>(find.byType(SearchPage));
      st.debugSetProviderCount(3);
      st.debugBeginSearch('三体');
      await tester.pump();

      st.debugFeedHit(
        _hit('src-a', '电影天堂', const [
          MediaItem(
            id: 'src-a:101',
            title: '三体',
            cover: 'https://a.example/santi.jpg',
            badges: ['1080P'],
            note: '全30集',
          ),
        ]),
      );
      st.debugFeedHit(
        _hit('src-b', '极速影院', const [
          MediaItem(
            id: 'src-b:202',
            title: '《三体》(2023) [1080P]',
            cover: 'https://b.example/santi.jpg',
          ),
          MediaItem(
            id: 'src-b:203',
            title: '三体动画',
            cover: 'https://b.example/anime.jpg',
          ),
        ]),
      );
      st.debugFeedHit(
        _hit('src-c', '蓝光影库', const [
          MediaItem(id: 'src-c:303', title: '三体', cover: ''),
        ]),
      );
      st.debugEndSearch();
      await tester.pumpAndSettle();

      // 摘要栏统计：3 个源 · 2 部作品（4 条结果）
      expect(find.text('共 3 个源 · 2 部作品（4 条结果）'), findsOneWidget);

      // 结果区全部采用原生 SliverGrid（不存在 shrinkWrap GridView）
      final resultsScroll = find.byKey(
        const ValueKey<String>('search-results-scroll'),
      );
      expect(
        find.descendant(of: resultsScroll, matching: find.byType(SliverGrid)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: resultsScroll, matching: find.byType(GridView)),
        findsNothing,
      );

      // 聚合作品卡片：「三体」显示 3 源角标、主封面 + 跨源 fallbackCovers
      final santiCardFinder = find.byWidgetPredicate(
        (w) => w is PosterCard && w.title == '三体',
      );
      expect(santiCardFinder, findsOneWidget);
      final santiCard = tester.widget<PosterCard>(santiCardFinder);
      expect(santiCard.badge, '3 源');
      expect(santiCard.cover, 'https://a.example/santi.jpg');
      expect(santiCard.fallbackCovers, ['https://b.example/santi.jpg']);
      expect(santiCard.subtitle, '电影天堂等 · 1080P');
      expect(santiCard.releaseStatus, '已完结 · 全30集');

      // 点击聚合卡片：写入 WorkCoverCache 并打开主命中条目
      await tester.tap(santiCardFinder);
      await tester.pump();
      expect(opened, ('src-a', '101'));
      expect(
        WorkCoverCache.lookup(provider: 'src-a', id: '101', title: '三体'),
        'https://a.example/santi.jpg',
      );

      // 切换到「按源」分组视图：使用原生 SliverGrid（视口级懒加载，不存在 shrinkWrap GridView）
      await tester.tap(
        find.byKey(const ValueKey<String>('search-view-mode-source')),
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: resultsScroll, matching: find.byType(SliverGrid)),
        findsAtLeastNWidgets(2),
      );
      expect(
        find.descendant(of: resultsScroll, matching: find.byType(GridView)),
        findsNothing,
      );

      // 切回「按作品」视图
      await tester.tap(
        find.byKey(const ValueKey<String>('search-view-mode-work')),
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: resultsScroll, matching: find.byType(SliverGrid)),
        findsOneWidget,
      );

      // 点击左侧无封面的单源「蓝光影库」：依然通过跨源封面池获得有效封面与备用封面链
      await tester.tap(
        find.byKey(const ValueKey<String>('search-source-row-蓝光影库')),
      );
      await tester.pumpAndSettle();
      final singleSourceCard = tester.widget<PosterCard>(
        find.byWidgetPredicate((w) => w is PosterCard && w.title == '三体'),
      );
      expect(singleSourceCard.cover, 'https://a.example/santi.jpg');
      expect(singleSourceCard.fallbackCovers, ['https://b.example/santi.jpg']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('点击按作品聚合卡片通过 onOpenAggregatedWork 传入代表作品与全部已命中聚合源', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      (String, String)? detailOpened;
      MediaItem? openedWork;
      List<SearchHit>? openedHits;

      await tester.pumpWidget(
        _host(
          SearchPage(
            onOpenDetail: (p, id) => detailOpened = (p, id),
            onOpenAggregatedWork: (item, hits) {
              openedWork = item;
              openedHits = hits;
            },
          ),
        ),
      );
      await tester.pump();

      final st = tester.state<SearchPageState>(find.byType(SearchPage));
      st.debugSetProviderCount(3);
      st.debugBeginSearch('三体');
      await tester.pump();

      st.debugFeedHit(
        _hit('src-a', '电影天堂', const [
          MediaItem(
            id: 'src-a:101',
            title: '三体',
            cover: 'https://a.example/santi.jpg',
          ),
        ]),
      );
      st.debugFeedHit(
        _hit('src-b', '极速影院', const [
          MediaItem(
            id: 'src-b:202',
            title: '《三体》(2023) [1080P]',
            cover: 'https://b.example/santi.jpg',
          ),
        ]),
      );
      st.debugFeedHit(
        _hit('src-c', '蓝光影库', const [
          MediaItem(id: 'src-c:303', title: '三体', cover: ''),
        ]),
      );
      st.debugEndSearch();
      await tester.pumpAndSettle();

      await tester.tap(
        find.byWidgetPredicate((w) => w is PosterCard && w.title == '《三体》(2023) [1080P]'),
      );
      await tester.pump();

      expect(detailOpened, isNull);
      expect(openedWork, isNotNull);
      expect(openedWork!.id, 'src-b:202');
      expect(openedHits, isNotNull);
      expect(openedHits!.length, 3);
      expect(
        openedHits!.map((h) => h.provider).toList(),
        // 同名条目中画质高的优先，其余同分仍按到达顺序。
        ['src-b', 'src-a', 'src-c'],
      );
      expect(
        WorkCoverCache.lookup(provider: 'src-c', id: '303', title: '三体'),
        'https://b.example/santi.jpg',
      );
      expect(tester.takeException(), isNull);
    });
  });
}

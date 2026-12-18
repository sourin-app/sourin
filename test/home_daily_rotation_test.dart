import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide Page;
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/home_mode.dart';
import 'package:sourin_spike/core/home_recommendation_rotator.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/home_page.dart';
import 'package:sourin_spike/ui/widgets/my_shelf.dart';

List<MediaItem> _sampleItems(int count, {String prefix = 'douban'}) => [
  for (var i = 1; i <= count; i++)
    MediaItem(id: '$prefix:$i', title: '作品$i'),
];

ProviderGroup _doubanGroup({
  String sectionId = 'movie_hot',
  String categoryId = 'movie_hot',
  String title = '热门电影',
}) => ProviderGroup(
  provider: 'csp-douban',
  providerName: '豆瓣推荐',
  sections: [
    Section(
      id: sectionId,
      title: title,
      source: SectionSource(type: 'category', categoryId: categoryId),
    ),
  ],
);

Future<void> _pumpBounded(WidgetTester tester, {int steps = 10}) async {
  for (var i = 0; i < steps; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  group('HomeSnapshot cacheDate 与跨自然日判定', () {
    test('toJson/fromJson 保留 cacheDate，并兼容缺失 cacheDate 的旧缓存', () {
      final cachedAt = DateTime(2026, 12, 17, 23, 55);
      final snap = HomeSnapshot(
        fingerprint: 'csp-douban:movie_hot',
        groups: [_doubanGroup()],
        items: {
          'csp-douban::movie_hot': _sampleItems(2),
        },
        at: cachedAt,
      );
      final json = snap.toJson();
      expect(json['cacheDate'], '2026-12-17');

      final restored = HomeSnapshot.fromJson(json);
      expect(restored, isNotNull);
      expect(restored!.cacheDate, '2026-12-17');
      expect(restored.explicitCacheDate, isTrue);
      expect(restored.isCrossDay(DateTime(2026, 12, 17, 23, 59)), isFalse);
      expect(restored.isCrossDay(DateTime(2026, 12, 18, 0, 1)), isTrue);

      // 模拟旧版本磁盘缓存 JSON（没有 cacheDate 字段）
      final legacyJson = Map<String, dynamic>.of(json)..remove('cacheDate');
      final legacy = HomeSnapshot.fromJson(legacyJson);
      expect(legacy, isNotNull);
      expect(legacy!.cacheDate, '2026-12-17');
      expect(legacy.explicitCacheDate, isFalse);
      expect(legacy.isCrossDay(DateTime(2026, 12, 17, 23, 58)), isFalse);
      expect(legacy.isCrossDay(DateTime(2026, 12, 18, 0, 5)), isTrue);
    });
  });

  group('确定性每日轮换与手动换批算法', () {
    test('同日同 epoch 稳定一致，跨自然日与递增 epoch 均产生不同顺序', () {
      final items = _sampleItems(12);
      final day1A = rotateHomeSectionItems(
        items,
        dateKey: '2026-12-18',
        sectionId: 'csp-douban::movie_hot',
        refreshEpoch: 0,
      );
      final day1B = rotateHomeSectionItems(
        items,
        dateKey: '2026-12-18',
        sectionId: 'csp-douban::movie_hot',
        refreshEpoch: 0,
      );
      expect(
        day1A.map((e) => e.id).toList(),
        day1B.map((e) => e.id).toList(),
      );

      final day2 = rotateHomeSectionItems(
        items,
        dateKey: '2026-12-19',
        sectionId: 'csp-douban::movie_hot',
        refreshEpoch: 0,
      );
      expect(
        day2.map((e) => e.id).toList(),
        isNot(day1A.map((e) => e.id).toList()),
      );

      final epoch1 = rotateHomeSectionItems(
        items,
        dateKey: '2026-12-18',
        sectionId: 'csp-douban::movie_hot',
        refreshEpoch: 1,
      );
      expect(
        epoch1.map((e) => e.id).toList(),
        isNot(day1A.map((e) => e.id).toList()),
      );
      expect(epoch1.map((e) => e.id).toSet(), items.map((e) => e.id).toSet());
    });

    test('近期观看历史轻度降权到本组后段且不删除条目', () {
      final items = _sampleItems(8);
      final rotated = rotateHomeSectionItems(
        items,
        dateKey: '2026-12-18',
        sectionId: 'csp-douban::movie_hot',
        refreshEpoch: 0,
        watchedIds: const {'douban:2', '5'},
        watchedTitles: const {'作品7'},
      );

      expect(rotated.length, items.length);
      final tailIds = rotated.sublist(rotated.length - 3).map((e) => e.id).toSet();
      expect(tailIds, {'douban:2', 'douban:5', 'douban:7'});
      final headIds = rotated.sublist(0, rotated.length - 3).map((e) => e.id).toSet();
      expect(headIds.intersection({'douban:2', 'douban:5', 'douban:7'}), isEmpty);
    });

    test('分页窗口在 epoch==0 固定第 1 页，epoch>0 覆盖 1..3 页', () {
      expect(
        homeSectionPageForEpoch(
          dateKey: '2026-12-18',
          sectionId: 'csp-douban::movie_hot',
          refreshEpoch: 0,
        ),
        1,
      );
      final pages = <int>{
        for (var epoch = 1; epoch <= 3; epoch++)
          homeSectionPageForEpoch(
            dateKey: '2026-12-18',
            sectionId: 'csp-douban::movie_hot',
            refreshEpoch: epoch,
          ),
      };
      expect(pages, {1, 2, 3});
    });
  });

  group('HomePage 跨自然日刷新、手动换批与分页空结果回退', () {
    setUp(() {
      UiPrefs.debugResetForTest({UiPrefs.homeSourceKey: 'csp-douban'});
      HomeModeStore.resetForTest(HomeLayoutMode.classic);
      homeListCache.clear();
      SourinApi.debugClearDoubanCache = null;
    });

    tearDown(() {
      SourinApi.debugSetHomeFetcher(null);
      SourinApi.debugSetListFetchers();
      SourinApi.debugClearDoubanCache = null;
      SourinCore.debugCallAsyncTransport = null;
      debugShelfLoadOverride = null;
      homeListCache.clear();
      HomeModeStore.resetForTest();
      UiPrefs.debugResetForTest();
    });

    testWidgets('跨自然日冷启动先显示缓存秒开，再跳过冷却触发后台刷新并轮换 Hero 轮次', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      // 缓存写入时间仅距今 5 分钟（仍在 30 分钟软刷新窗口内），但自然日已跨天
      final clockNow = DateTime(2026, 12, 18, 0, 2);
      final yesterdayCachedAt = DateTime.now().subtract(
        const Duration(minutes: 5),
      );
      homeListCache.put(
        'csp-douban',
        HomeSnapshot(
          fingerprint: 'csp-douban:movie_hot',
          groups: [_doubanGroup()],
          items: const {
            'csp-douban::movie_hot': [
              MediaItem(id: 'douban:old1', title: '昨日缓存电影'),
            ],
          },
          at: yesterdayCachedAt,
          cacheDate: '2026-12-17',
        ),
      );

      var clearCacheCalls = 0;
      SourinApi.debugClearDoubanCache = () async {
        clearCacheCalls++;
      };
      final bgListCompleter = Completer<Page<MediaItem>>();
      final listPages = <int>[];
      SourinApi.debugSetListFetchers(
        getList: (provider, categoryId, {int page = 1}) {
          listPages.add(page);
          return bgListCompleter.future;
        },
      );
      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'list_providers':
            return [
              {
                'id': 'csp-douban',
                'name': '豆瓣推荐',
                'kind': 'csp',
                'enabled': true,
                'capabilities': {'vod': true, 'catalogOnly': true},
              },
            ];
          case 'get_provider_home':
            return [_doubanGroup().toJson()];
          case 'list_all_progress':
            return <dynamic>[];
          case 'repair_library_covers':
            return 0;
          default:
            return <dynamic>[];
        }
      };
      debugShelfLoadOverride = () async =>
          (<Favorite>[], <Favorite>[], <Progress>[]);

      final key = GlobalKey<HomePageState>();
      final theme = AppTheme.themeFor(Brightness.light);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: Scaffold(
            body: HomePage(key: key, catalogClock: () => clockNow),
          ),
        ),
      );
      await _pumpBounded(tester, steps: 3);

      // 切到 loadAll(force: false) 模拟跨自然日返回首页：先保留昨日缓存可见，同时发后台刷新
      bgListCompleter.complete(
        const Page(
          items: [MediaItem(id: 'douban:today1', title: '今日首刷电影')],
        ),
      );
      await _pumpBounded(tester);

      // 重新种入跨自然日缓存（at 仍在 5 分钟内，确保不是因为 TTL 超时，而是跨自然日触发）
      homeListCache.put(
        'csp-douban',
        HomeSnapshot(
          fingerprint: 'csp-douban:movie_hot',
          groups: [_doubanGroup()],
          items: const {
            'csp-douban::movie_hot': [
              MediaItem(id: 'douban:old2', title: '昨日缓存电影2'),
            ],
          },
          at: DateTime.now().subtract(const Duration(minutes: 5)),
          cacheDate: '2026-12-17',
        ),
      );
      final secondBgCompleter = Completer<Page<MediaItem>>();
      SourinApi.debugSetListFetchers(
        getList: (provider, categoryId, {int page = 1}) {
          listPages.add(page);
          return secondBgCompleter.future;
        },
      );
      final heroBefore = key.currentState!.debugHeroRotationEpoch;
      await key.currentState!.loadAll(force: false, reason: 'tab-switch');
      await _pumpBounded(tester, steps: 2);

      expect(clearCacheCalls, 1);
      expect(listPages.length, 2);
      secondBgCompleter.complete(
        const Page(
          items: [MediaItem(id: 'douban:today2', title: '跨日后台新电影')],
        ),
      );
      await _pumpBounded(tester);

      expect(find.text('跨日后台新电影'), findsOneWidget);
      expect(key.currentState!.debugHeroRotationEpoch, heroBefore + 1);
      final updatedSnap = homeListCache.peek('csp-douban');
      expect(updatedSnap?.cacheDate, '2026-12-18');
    });

    testWidgets('手动刷新触发 clearDoubanCache、递增 refreshEpoch，且分页空结果平滑回退第 1 页', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      final clockNow = DateTime(2026, 12, 18, 12, 0);
      var clearCacheCalls = 0;
      SourinApi.debugClearDoubanCache = () async {
        clearCacheCalls++;
      };

      final requestedPages = <int>[];
      final page1Items = _sampleItems(6, prefix: 'showing');
      SourinApi.debugSetListFetchers(
        getList: (provider, categoryId, {int page = 1}) async {
          requestedPages.add(page);
          // 模拟正在热映（movie_showing）只有第 1 页数据：第 2/3 页返回空或抛错
          if (page == 2) return const Page<MediaItem>(items: []);
          if (page == 3) throw StateError('解析出 0 条');
          return Page<MediaItem>(items: page1Items);
        },
      );
      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'list_providers':
            return [
              {
                'id': 'csp-douban',
                'name': '豆瓣推荐',
                'kind': 'csp',
                'enabled': true,
                'capabilities': {'vod': true, 'catalogOnly': true},
              },
            ];
          case 'get_provider_home':
            return [
              _doubanGroup(
                sectionId: 'movie_showing',
                categoryId: 'movie_showing',
                title: '正在热映',
              ).toJson(),
            ];
          case 'list_all_progress':
            return <dynamic>[];
          case 'repair_library_covers':
            return 0;
          default:
            return <dynamic>[];
        }
      };
      debugShelfLoadOverride = () async =>
          (<Favorite>[], <Favorite>[], <Progress>[]);

      final key = GlobalKey<HomePageState>();
      final theme = AppTheme.themeFor(Brightness.light);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: Scaffold(
            body: HomePage(key: key, catalogClock: () => clockNow),
          ),
        ),
      );
      await _pumpBounded(tester);

      expect(clearCacheCalls, 0);
      expect(requestedPages, [1]);
      expect(key.currentState!.debugRefreshEpoch, 0);

      // 连续手动刷新 3 次，必会命中 page=2（空列表）与 page=3（异常），都应平滑回退第 1 页且保留 6 张卡片
      for (var i = 1; i <= 3; i++) {
        final heroBefore = key.currentState!.debugHeroRotationEpoch;
        await key.currentState!.loadAll(force: true, reason: 'user-refresh');
        await _pumpBounded(tester);
        expect(clearCacheCalls, i);
        expect(key.currentState!.debugRefreshEpoch, i);
        expect(key.currentState!.debugHeroRotationEpoch, heroBefore + 1);
        expect(key.currentState!.debugHomeReadout.cards, page1Items.length);
      }

      expect(requestedPages, contains(2));
      expect(requestedPages, contains(3));
      // 回退第 1 页后请求序列末尾为 1（最后一次无论命中哪页都能拿到内容）
      expect(tester.takeException(), isNull);
    });
  });
}

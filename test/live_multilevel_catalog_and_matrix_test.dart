import 'package:flutter/material.dart' hide Page;
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/live_quality.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/live_page.dart';

void main() {
  group('1. 线路与清晰度二维矩阵（LiveStreamMatrix）', () {
    test('显式 line/quality 字段按二维独立拆解，支持交叉切换与容灾排序', () {
      const s1 = StreamCandidate(
        url: 'https://stream.example.invalid/a-uhd.m3u8',
        label: '线路A 原画',
        quality: '原画',
        qualityId: 'q_uhd',
        line: '主线路',
        lineId: 'l_main',
      );
      const s2 = StreamCandidate(
        url: 'https://stream.example.invalid/b-uhd.m3u8',
        label: '线路B 原画',
        quality: '原画',
        qualityId: 'q_uhd',
        line: '备用线路',
        lineId: 'l_bak',
      );
      const s3 = StreamCandidate(
        url: 'https://stream.example.invalid/a-hd.m3u8',
        label: '线路A 高清',
        quality: '高清',
        qualityId: 'q_hd',
        line: '主线路',
        lineId: 'l_main',
      );

      final matrix = LiveStreamMatrix.fromStreams([s1, s2, s3]);
      expect(matrix.hasMultipleLines, isTrue);
      expect(matrix.hasMultipleQualities, isTrue);
      expect(matrix.lines.map((l) => l.id).toList(), ['l_main', 'l_bak']);
      expect(matrix.qualities.map((q) => q.id).toList(), ['q_uhd', 'q_hd']);

      // 在主线路+原画下切到高清 -> 保留主线路
      final pickHd = matrix.selectQuality('q_hd', current: s1);
      expect(pickHd?.stream.url, s3.url);
      expect(pickHd?.lineFallback, isFalse);

      // 在备用线路+原画下切到高清 -> 备用线路无高清，回落到主线路并标记 lineFallback
      final pickHdFallback = matrix.selectQuality('q_hd', current: s2);
      expect(pickHdFallback?.stream.url, s3.url);
      expect(pickHdFallback?.lineFallback, isTrue);

      // 在主线路+高清下切到备用线路 -> 备用线路无高清，回落到原画并标记 qualityFallback
      final pickBakFallback = matrix.selectLine('l_bak', current: s3);
      expect(pickBakFallback?.stream.url, s2.url);
      expect(pickBakFallback?.qualityFallback, isTrue);

      // 容灾顺序：s1 失败后应先尝试同清晰度的 s2，再降画质到 s3
      final firstFallback = matrix.pickNextFallback(s1, {s1.url});
      expect(firstFallback?.url, s2.url);
      final secondFallback = matrix.pickNextFallback(s1, {s1.url, s2.url});
      expect(secondFallback?.url, s3.url);
    });

    test('单线路多清晰度只显示清晰度维度，单清晰度多线路只显示线路维度', () {
      const singleLine = [
        StreamCandidate(
          url: 'https://stream.example.invalid/1080.m3u8',
          quality: '1080P',
          line: '默认线路',
        ),
        StreamCandidate(
          url: 'https://stream.example.invalid/720.m3u8',
          quality: '720P',
          line: '默认线路',
        ),
      ];
      final m1 = LiveStreamMatrix.fromStreams(singleLine);
      expect(m1.hasMultipleLines, isFalse);
      expect(m1.hasMultipleQualities, isTrue);

      const singleQualityLegacy = [
        StreamCandidate(
          url: 'https://stream.example.invalid/c1.m3u8',
          quality: '超清',
        ),
        StreamCandidate(
          url: 'https://stream.example.invalid/c2.m3u8',
          quality: '超清',
        ),
      ];
      final m2 = LiveStreamMatrix.fromStreams(singleQualityLegacy);
      expect(m2.hasMultipleLines, isTrue);
      expect(m2.hasMultipleQualities, isFalse);
    });
  });

  group('2. 无分类默认排在有分类下方与分区拆分', () {
    test('sortLiveProvidersByCategorization 将无分类源排在有分类源之后', () {
      const uncatGroup = LiveGroup(
        provider: 'p_uncat',
        providerName: '无分类源',
        channels: [
          LiveChannel(id: 'c1', name: '频道甲'),
        ],
      );
      const catGroup = LiveGroup(
        provider: 'p_cat',
        providerName: '有分类源',
        channels: [
          LiveChannel(id: 'c2', name: '频道乙', category: '综合'),
        ],
      );
      const dynamicCatalogGroup = LiveGroup(
        provider: 'p_dyn',
        providerName: '动态目录源',
        hasCatalog: true,
        channels: [],
      );

      final sorted = sortLiveProvidersByCategorization(
        [uncatGroup, catGroup, dynamicCatalogGroup],
      );
      expect(
        sorted.map((g) => g.provider).toList(),
        ['p_cat', 'p_dyn', 'p_uncat'],
      );
    });

    test('partitionLiveChannelsByCategory 拆分已分类与未分类频道', () {
      final items = <LiveFlatEntry>[
        (
          provider: 'p1',
          tag: '源一',
          channel: const LiveChannel(id: 'u1', name: '未分类一'),
        ),
        (
          provider: 'p1',
          tag: '源一',
          channel: const LiveChannel(id: 'c1', name: '已分类一', category: '新闻'),
        ),
        (
          provider: 'p1',
          tag: '源一',
          channel: const LiveChannel(id: 'u2', name: '未分类二', group: '   '),
        ),
      ];
      final part = partitionLiveChannelsByCategory(items);
      expect(part.categorized.map((e) => e.channel.id).toList(), ['c1']);
      expect(part.uncategorized.map((e) => e.channel.id).toList(), ['u1', 'u2']);
    });

    testWidgets('LiveChannelList 混合展示时渲染「已分类频道」在上、「未提供分类」在下',
        (tester) async {
      final providers = [
        const LiveGroup(
          provider: 'p1',
          providerName: '测试源',
          channels: [
            LiveChannel(id: 'u1', name: '无分类频道A'),
            LiveChannel(id: 'c1', name: '已分类频道B', category: '体育'),
          ],
        ),
      ];
      final channels = <LiveFlatEntry>[
        for (final ch in providers.first.channels)
          (provider: 'p1', tag: '测试源', channel: ch),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LiveChannelList(
              providers: providers,
              channels: channels,
              enabledProviders: const {'p1'},
              selectedId: null,
              onPickChannel: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final catHeader = find.byKey(const ValueKey('live-section-categorized'));
      final uncatHeader =
          find.byKey(const ValueKey('live-section-uncategorized'));
      expect(catHeader, findsOneWidget);
      expect(uncatHeader, findsOneWidget);
      expect(
        tester.getTopLeft(catHeader).dy,
        lessThan(tester.getTopLeft(uncatHeader).dy),
      );
    });
  });

  group('3. 自定义分组支持平台与分类规则（UiPrefs + liveGroupAllowsChannel）', () {
    test('LiveCatalogGroupRule 序列化往返与平台/分类匹配逻辑', () {
      const platformRule = LiveCatalogGroupRule(
        provider: 'agg_plugin',
        platformId: 'plat_a',
        platformName: '平台甲',
      );
      const categoryRule = LiveCatalogGroupRule(
        provider: 'agg_plugin',
        platformId: 'plat_b',
        platformName: '平台乙',
        categoryId: 'cat_game',
        categoryName: '竞技',
      );

      final parsedPlat = LiveCatalogGroupRule.tryParse(platformRule.toJson());
      final parsedCat = LiveCatalogGroupRule.tryParse(categoryRule.toJson());
      expect(parsedPlat, platformRule);
      expect(parsedCat, categoryRule);
      expect(parsedPlat?.displayLabel, '平台 · 平台甲');
      expect(parsedCat?.displayLabel, '平台乙 / 竞技');

      final rulesMap = <String, List<LiveCatalogGroupRule>>{
        '我的分组': [parsedPlat!, parsedCat!],
      };

      const chInPlatA = LiveChannel(
        id: 'r1',
        name: '房间1',
        platformId: 'plat_a',
        platform: '平台甲',
        category: '任意分类',
      );
      const chInPlatBGame = LiveChannel(
        id: 'r2',
        name: '房间2',
        platformId: 'plat_b',
        platform: '平台乙',
        categoryId: 'cat_game',
        category: '竞技',
      );
      const chInPlatBOther = LiveChannel(
        id: 'r3',
        name: '房间3',
        platformId: 'plat_b',
        platform: '平台乙',
        categoryId: 'cat_music',
        category: '音乐',
      );

      expect(
        liveGroupAllowsChannel(
          const {},
          const {},
          '我的分组',
          'agg_plugin',
          chInPlatA.id,
          catalogRules: rulesMap,
          channel: chInPlatA,
        ),
        isTrue,
      );
      expect(
        liveGroupAllowsChannel(
          const {},
          const {},
          '我的分组',
          'agg_plugin',
          chInPlatBGame.id,
          catalogRules: rulesMap,
          channel: chInPlatBGame,
        ),
        isTrue,
      );
      expect(
        liveGroupAllowsChannel(
          const {},
          const {},
          '我的分组',
          'agg_plugin',
          chInPlatBOther.id,
          catalogRules: rulesMap,
          channel: chInPlatBOther,
        ),
        isFalse,
      );
    });
  });

  group('4. 动态多级直播目录（插件 → 平台 → 分类 → 分页直播间 + 缓存）', () {
    tearDown(() {
      SourinApi.debugLiveCatalogFetcher = null;
      SourinApi.debugLiveCategoryChannelsFetcher = null;
      SourinApi.debugClearLiveCatalogCache();
    });

    test('SourinApi 目录与分页接口命中内存缓存，forceRefresh 可刷新', () async {
      var catalogCalls = 0;
      var pageCalls = 0;
      SourinApi.debugLiveCatalogFetcher = (provider, parentId) async {
        catalogCalls += 1;
        return [
          LiveCatalogNode(
            id: parentId == null ? 'plat_1' : 'cat_1',
            name: parentId == null ? '平台一' : '分区一',
            kind: parentId == null
                ? LiveCatalogNodeKind.platform
                : LiveCatalogNodeKind.category,
            lazy: parentId == null,
          ),
        ];
      };
      SourinApi.debugLiveCategoryChannelsFetcher =
          (provider, nodeId, page) async {
        pageCalls += 1;
        return Page<LiveChannel>(
          page: page,
          pageCount: 2,
          total: 2,
          items: [
            LiveChannel(id: 'room_$page', name: '直播间 $page', category: '分区一'),
          ],
        );
      };

      final first = await SourinApi.getLiveCatalog('dyn_src');
      final second = await SourinApi.getLiveCatalog('dyn_src');
      expect(first.length, 1);
      expect(second.length, 1);
      expect(catalogCalls, 1);

      await SourinApi.getLiveCatalog('dyn_src', forceRefresh: true);
      expect(catalogCalls, 2);

      final p1a = await SourinApi.getLiveCategoryChannels('dyn_src', 'cat_1',
          page: 1);
      final p1b = await SourinApi.getLiveCategoryChannels('dyn_src', 'cat_1',
          page: 1);
      expect(p1a.items.single.id, 'room_1');
      expect(p1b.items.single.id, 'room_1');
      expect(pageCalls, 1);
    });

    testWidgets('LiveChannelList 选中动态目录源后可逐级下钻并分页加载更多',
        (tester) async {
      SourinApi.debugClearLiveCatalogCache();
      SourinApi.debugLiveCatalogFetcher = (provider, parentId) async {
        if (parentId == null) {
          return const [
            LiveCatalogNode(
              id: 'plat_alpha',
              name: '平台甲',
              kind: LiveCatalogNodeKind.platform,
              lazy: true,
            ),
          ];
        }
        return const [
          LiveCatalogNode(
            id: 'cat_esports',
            name: '赛事区',
            kind: LiveCatalogNodeKind.category,
            lazy: false,
          ),
        ];
      };
      SourinApi.debugLiveCategoryChannelsFetcher =
          (provider, nodeId, page) async {
        if (page == 1) {
          return const Page<LiveChannel>(
            page: 1,
            pageCount: 2,
            total: 2,
            items: [
              LiveChannel(id: 'rm_1', name: '一号直播间', category: '赛事区'),
            ],
          );
        }
        return const Page<LiveChannel>(
          page: 2,
          pageCount: 2,
          total: 2,
          items: [
            LiveChannel(id: 'rm_2', name: '二号直播间', category: '赛事区'),
          ],
        );
      };

      const providers = [
        LiveGroup(
          provider: 'dyn_src',
          providerName: '聚合动态源',
          hasCatalog: true,
          channels: [],
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LiveChannelList(
              providers: providers,
              channels: const [],
              enabledProviders: const {'dyn_src'},
              selectedId: null,
              onPickChannel: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 选中动态目录源
      await tester.tap(find.byKey(const ValueKey('live-bar-source')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('live-bar-opt-dyn_src')));
      await tester.pumpAndSettle();

      // 第一层：平台甲
      expect(find.byKey(const ValueKey('live-catalog-node-plat_alpha')),
          findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('live-catalog-node-plat_alpha')));
      await tester.pumpAndSettle();

      // 第二层：赛事区
      expect(find.byKey(const ValueKey('live-catalog-node-cat_esports')),
          findsOneWidget);
      await tester
          .tap(find.byKey(const ValueKey('live-catalog-node-cat_esports')));
      await tester.pumpAndSettle();

      // 第三层：分页直播间 + 加载更多
      expect(find.text('一号直播间'), findsOneWidget);
      expect(find.byKey(const ValueKey('live-catalog-load-more')),
          findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('live-catalog-load-more')));
      await tester.pumpAndSettle();

      expect(find.text('二号直播间'), findsOneWidget);
      expect(find.byKey(const ValueKey('live-catalog-load-more')), findsNothing);
    });
  });
}

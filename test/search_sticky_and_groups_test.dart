import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/shell.dart' show AppTab;
import 'package:sourin_spike/ui/home_page.dart' show kTvboxAggregateId;
import 'package:sourin_spike/ui/scroll_to_top.dart';
import 'package:sourin_spike/ui/search_page.dart';
import 'package:sourin_spike/ui/widgets/poster_card.dart';

import 'support/app_test_host.dart';

const _keyword = '凡人修仙传';
const _scrollKey = Key('search-results-scroll');

SearchStreamEvent _hit(String provider, List<MediaItem> items) =>
    SearchStreamEvent(
      kind: SearchEventKind.hit,
      provider: provider,
      providerName: provider,
      items: items,
    );

Future<SearchPageState> _mount(
  WidgetTester tester,
  Size size, {
  bool tv = false,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  SearchPageState.debugAggChannelNamesFetcher = () async => const {
    'good': '影视甲',
    'bad': '影视乙',
  };
  addTearDown(() => SearchPageState.debugAggChannelNamesFetcher = null);
  await tester.pumpWidget(AppTestHost(child: SearchPage(isTv: tv)));
  await tester.pump();
  return tester.state<SearchPageState>(find.byType(SearchPage))
    ..debugSetProviderCount(4)
    ..debugBeginSearch(_keyword);
}

void main() {
  test('组间、组内、作品及作品内候选共用符合度和集数排序，同分比较画质', () {
    final groups = <SearchHitGroup>[
      for (final (id, note) in [
        ('music', '全205集 4K'),
        ('part', '全12集 4K'),
        ('full', '全205集 1080P'),
        ('best', '全205集 4K'),
      ])
        (
          provider: id,
          name: id,
          items: [
            if (id == 'best') ...[
              const MediaItem(id: 'best:noise', title: '凡人歌', note: '全888集'),
              const MediaItem(id: 'best:part', title: '凡人修仙传剧版', note: '全12集'),
              const MediaItem(
                id: 'best:extra',
                title: '凡人修仙传年番',
                note: '全205集',
              ),
            ],
            MediaItem(id: '$id:1', title: _keyword, note: note),
          ],
        ),
      (provider: 'empty', name: '空', items: const []),
    ];
    final ranked = rankHitGroups(_keyword, groups);
    expect(ranked.map((g) => g.provider), ['best', 'full', 'part', 'music']);
    expect(ranked.first.items.map((i) => i.id), [
      'best:1',
      'best:extra',
      'best:part',
    ]);
    final works = aggregateSearchHits(_keyword, groups);
    expect(works.map((w) => w.primaryItem.id), [
      'best:1',
      'best:extra',
      'best:part',
    ]);
    expect(works.first.hits.map((e) => e.provider), [
      'best',
      'full',
      'part',
      'music',
    ]);
    expect(groups[3].items.first.title, '凡人歌');
  });

  test('普通搜索保留其他季和同名旧版，但不能凭高画质长集数超过指定季和年份', () {
    const season = '$_keyword 第二季';
    final groups = <SearchHitGroup>[
      (
        provider: 'series',
        name: '剧集',
        items: const [
          MediaItem(id: 'series:old', title: season, year: '1999', note: '全999集 4K'),
          MediaItem(id: 'series:first', title: '$_keyword 第一季', note: '全999集 4K'),
          MediaItem(id: 'series:noise', title: '凡人歌', note: '全999集 4K'),
          MediaItem(id: 'series:exact', title: season, year: '2025', note: '全2集'),
        ],
      ),
    ];
    final works = aggregateSearchHits('$season 2025', groups);
    expect(works.first.primaryItem.id, 'series:exact');
    expect(works.map((work) => work.primaryItem.id), unorderedEquals([
      'series:old', 'series:first', 'series:exact',
    ]));
    expect(works.first.hits.single.item.year, '2025');
  });

  test('数字片名不是年份：仅一方标注发行年时聚合为同一作品', () {
    final works = aggregateSearchHits('2012', [
      (
        provider: 'film',
        name: '电影',
        items: const [
          MediaItem(id: 'film:1', title: '2012'),
          MediaItem(id: 'film:2', title: '2012', year: '2009'),
          MediaItem(id: 'film:3', title: '2012（2009）'),
        ],
      ),
    ]);
    expect(works.single.hits, hasLength(3));
  });

  test('较完整的年番优先于多源但全为残缺的同名作品，短视频不抢占正片', () {
    final groups = <SearchHitGroup>[
      for (final id in ['a', 'b'])
        (
          provider: id,
          name: id,
          items: [MediaItem(id: '$id:1', title: _keyword, note: '全12集')],
        ),
      (
        provider: 'full',
        name: '影视',
        items: const [MediaItem(id: 'full:1', title: '凡人修仙传年番', note: '全205集')],
      ),
      (
        provider: 'ugc',
        name: '短视频',
        items: const [MediaItem(id: 'ugc:1', title: '凡人修仙传混剪', note: '全205集')],
      ),
    ];
    final works = aggregateSearchHits(_keyword, groups);
    expect(works.map((w) => w.primaryItem.id), ['full:1', 'a:1', 'ugc:1']);
    expect(rankHitGroups(_keyword, groups).map((g) => g.provider), [
      'full',
      'a',
      'b',
      'ugc',
    ]);
  });

  testWidgets('中文误命中不兜底，聚合子源过滤后摘要与作品、按源视图一致', (tester) async {
    final state = await _mount(tester, const Size(1080, 740));
    state
      ..debugFeedHit(_hit('误命中源', const [MediaItem(id: 'x:1', title: '凡人歌')]))
      ..debugEndSearch();
    await tester.pumpAndSettle();
    expect(find.text('没有找到相关内容'), findsOneWidget);
    expect(find.byType(PosterCard), findsNothing);
    expect(find.byKey(const Key('search-source-rail')), findsNothing);
    state
      ..debugBeginSearch(_keyword)
      ..debugFeedHit(
        _hit(kTvboxAggregateId, const [
          MediaItem(id: '$kTvboxAggregateId:bad::1', title: '凡人歌'),
          MediaItem(id: '$kTvboxAggregateId:good::2', title: '凡人歌'),
          MediaItem(id: '$kTvboxAggregateId:good::3', title: _keyword),
        ]),
      )
      ..debugEndSearch();
    await tester.pumpAndSettle();
    expect(find.text('共 1 个源 · 1 部作品（1 条结果）'), findsOneWidget);
    expect(find.byKey(const Key('search-source-row-影视乙')), findsNothing);
    expect(find.byKey(const Key('search-source-row-影视甲')), findsOneWidget);
    await tester.tap(find.byKey(const Key('search-view-mode-source')));
    await tester.pumpAndSettle();
    expect(find.text('凡人歌'), findsNothing);
    expect(find.text(_keyword), findsOneWidget);
  });

  testWidgets('拼音全空保留中文别名，后到有效命中时清除旧分组和失效选中项', (tester) async {
    final state = await _mount(tester, const Size(1080, 740));
    state
      ..debugBeginSearch('frxxz')
      ..debugFeedHit(
        _hit('旧源', const [MediaItem(id: 'old:1', title: _keyword)]),
      );
    await tester.pump();
    expect(find.text(_keyword), findsOneWidget);
    await tester.tap(find.byKey(const Key('search-source-row-旧源')));
    await tester.pump();
    expect(find.byKey(const Key('search-view-mode-switch')), findsNothing);
    state
      ..debugFeedHit(_hit('新源', const [MediaItem(id: 'new:1', title: 'FRXXZ')]))
      ..debugFeedHit(_hit('晚到源', const [MediaItem(id: 'late:1', title: '凡人歌')]))
      ..debugEndSearch();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('search-source-row-旧源')), findsNothing);
    expect(find.byKey(const Key('search-source-row-晚到源')), findsNothing);
    expect(find.byKey(const Key('search-view-mode-switch')), findsOneWidget);
    expect(find.text('FRXXZ'), findsOneWidget);
    expect(find.text(_keyword), findsNothing);
  });

  for (final (size, tv) in [
    (const Size(390, 760), false),
    (const Size(320, 240), false),
    (const Size(1200, 700), true),
    (const Size(640, 320), true),
    (const Size(390, 400), true),
  ]) {
    testWidgets('搜索与筛选固定，结果可独立滚动并重按回顶 $size TV=$tv', (tester) async {
      final state = await _mount(tester, size, tv: tv);
      state
        ..debugFeedHit(
          _hit('影片', [
            for (var i = 0; i < 70; i++)
              MediaItem(id: 'film:$i', title: '凡人修仙传番外篇$i'),
          ]),
        )
        ..debugFeedHit(
          _hit('音乐', const [MediaItem(id: 'music:1', title: '凡人修仙传主题曲')]),
        )
        ..debugEndSearch();
      await tester.pumpAndSettle();
      final viewport = find.byKey(_scrollKey);
      final position = tester
          .widget<CustomScrollView>(viewport)
          .controller!
          .position;
      expect(position.viewportDimension, greaterThan(0));
      expect(position.maxScrollExtent, greaterThan(400));
      final fixed = [
        if (!tv) find.byType(EditableText),
        find.byKey(Key(tv ? 'tv-search-page-title' : 'search-page-title')),
        for (final key in [
          'search-source-chips',
          'search-summary-bar',
          'search-content-kind-switch',
          'search-view-mode-switch',
        ])
          find.byKey(Key(key)),
      ];
      final before = fixed.map(tester.getRect).toList();
      await tester.drag(viewport, const Offset(0, -220));
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(0));
      expect(fixed.map(tester.getRect), before);
      TabScrollToTopRegistry.dispatch(AppTab.search);
      await tester.pumpAndSettle();
      expect(position.pixels, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      TabScrollToTopRegistry.dispatch(AppTab.search);
      expect(tester.takeException(), isNull);
    });
  }
}

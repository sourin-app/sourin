import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide Page;
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/douban_autoplay_resolver.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/widgets/line_quality_builder.dart';
import 'package:sourin_spike/ui/widgets/source_switch_dialog.dart';
import 'package:sourin_spike/ui/widgets/work_source_detail_page.dart';

const _title = '凡人修仙传';
final _description = '这是一段需要完整展开才能阅读的剧情简介。' * 45;

Widget _host(Widget page) {
  final theme = AppTheme.themeFor(Brightness.dark);
  return MaterialApp(
    theme: theme,
    builder: (_, child) => AppThemeHost(data: theme, child: child!),
    home: page,
  );
}

List<Episode> _line(String flag, int count) => [
  for (var n = 1; n <= count; n++)
    Episode(id: '$flag-$n', title: '第$n集', flag: flag, index: n),
];

MediaDetail _catalogue(String id) => MediaDetail(
  id: id,
  title: _title,
  year: '2025',
  area: '中国大陆',
  actors: const ['演员甲', '演员乙'],
  directors: const ['导演甲'],
  badges: const ['动画', '连载中', '高清', '更新至205集'],
  description: _description,
  episodes: [..._line('A', 205), ..._line('B', 12)],
);

SearchHit _hit(String provider, String title, String note, {String? year}) => (
  provider: provider,
  providerName: provider,
  item: MediaItem(id: '$provider:1', title: title, note: note, year: year),
);

Widget _page({
  String title = _title,
  String? year,
  List<SearchHit> hits = const [],
  WorkDetailSearchRunner? search,
  DoubanDetailRunner? details,
  void Function(DoubanAutoPlayMatch)? onPlay,
}) => _host(
  WorkSourceDetailPage(
    item: MediaItem(id: 'csp-douban:1', title: title, year: year),
    initialHits: hits,
    searchRunner: search,
    providerNameRunner: (id) async => id,
    resolver: DoubanAutoPlayResolver(
      detailRunner:
          details ?? (provider, id) async => _catalogue('$provider:$id'),
    ),
    historyRunner: ({limit = 100}) async => const [],
    progressRunner: (_, _) async => null,
    favoritesRunner: () async => const [],
    onPlayEpisode: onPlay ?? (_) {},
  ),
);

Finder _key(String value) => find.byKey(ValueKey(value));

void main() {
  setUp(() {
    UiPrefs.debugResetForTest();
    WorkSourceDetailPage.debugResetRunners();
    LineQualityBuilder.debugClearCache();
    EntryQualityCache.debugReset();
  });
  tearDown(() {
    Device.debugSetDetectedKindForTest(null);
    LineQualityBuilder.debugProbeRunner = null;
    LineQualityBuilder.debugClearCache();
    EntryQualityCache.debugReset();
    WorkSourceDetailPage.debugResetRunners();
    UiPrefs.debugResetForTest();
  });

  for (final size in const [Size(360, 460), Size(390, 780), Size(1080, 640)]) {
    testWidgets('聚合详情 $size：滚动选集不移动海报、播放源、线路与选集标题', (tester) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final played = <DoubanAutoPlayMatch>[];
      await tester.pumpWidget(
        _page(hits: [_hit('vod-a', _title, '205集')], onPlay: played.add),
      );
      await tester.pumpAndSettle();
      final grid = _key('work-detail-episodes-grid');
      final poster = _key('work-detail-poster');
      if (size.width < 600) {
        expect(tester.getSize(poster), const Size(88, 132));
      }
      expect(tester.getSize(grid).height, greaterThanOrEqualTo(42));
      final anchors = [
        poster,
        _key('work-detail-title'),
        _key('work-detail-sources-list'),
        _key('work-detail-lines-bar'),
        find.text('选集'),
      ];
      final before = anchors.map(tester.getTopLeft).toList();
      final first = _key('work-detail-ep-A-1');
      expect(first.hitTestable(), findsOneWidget);
      expect(_key('work-detail-ep-A-205'), findsNothing);
      await tester.drag(grid, const Offset(0, -250));
      await tester.pumpAndSettle();
      expect(first.hitTestable(), findsNothing);
      expect(anchors.map(tester.getTopLeft), before);
      await tester.tap(_key('work-detail-synopsis'));
      await tester.pumpAndSettle();
      expect(find.text('剧情简介'), findsOneWidget);
      expect(
        tester.widget<Text>(find.text(_description).last).maxLines,
        isNull,
      );
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(anchors.map(tester.getTopLeft), before);
      await tester.tap(_key('work-detail-line-flag:B'));
      await tester.pumpAndSettle();
      await tester.tap(_key('work-detail-ep-B-1'));
      await tester.pump();
      expect(played.single.episodeId, 'B-1');
      expect(played.single.sourceCode, 'B');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('矮窗整页滚动，长目录可达且无布局溢出', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 300));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_page(hits: [_hit('vod-a', _title, '205集')]));
    await tester.pumpAndSettle();
    final page = find.byType(CustomScrollView);
    expect(page, findsOneWidget);
    final title = _key('work-detail-title');
    final y = tester.getTopLeft(title).dy;
    await tester.drag(page, const Offset(0, -220));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(title).dy, lessThan(y));
    expect(_key('work-detail-ep-A-1').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('电视分组在网格上方固定，切换分组后保持真实选集索引', (tester) async {
    Device.debugSetDetectedKindForTest(DeviceKind.tv);
    await tester.binding.setSurfaceSize(const Size(960, 560));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final played = <DoubanAutoPlayMatch>[];
    await tester.pumpWidget(
      _page(hits: [_hit('vod-a', _title, '205集')], onPlay: played.add),
    );
    await tester.pumpAndSettle();
    final groups = _key('work-detail-tv-episode-groups');
    final before = tester.getTopLeft(groups);
    await tester.drag(_key('work-detail-episodes-grid'), const Offset(0, -140));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(groups), before);
    expect(_key('work-detail-ep-A-1').hitTestable(), findsNothing);
    await tester.tap(_key('work-detail-ep-group-21-40'));
    await tester.pumpAndSettle();
    await tester.tap(_key('work-detail-ep-A-21'));
    await tester.pump();
    expect(played.single.episodeIndex, 20);
    expect(tester.takeException(), isNull);
  });

  testWidgets('嵌入播放页封面收紧、简介可展开、单行续播标签与普通标签同高', (tester) async {
    await tester.binding.setSurfaceSize(const Size(460, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final key = GlobalKey<State<DetailPage>>();
    await tester.pumpWidget(
      _host(
        Scaffold(
          body: DetailPage(
            key: key,
            provider: 'vod-a',
            id: '1',
            embedded: true,
            compactHeader: true,
          ),
        ),
      ),
    );
    await tester.pump();
    final state = key.currentState! as dynamic;
    final detail = MediaDetail(
      id: 'vod-a:1',
      title: _title,
      episodes: _line('A', 205),
      description: _description,
    );
    state.debugSetDetail(detail, episodes: detail.episodes);
    state.debugSetResume(
      const Progress(
        key: 'vod-a:1',
        provider: 'vod-a',
        nativeId: '1',
        title: _title,
        episodeId: 'A-2',
        episodeTitle: '第2集',
        position: 15,
        duration: 113,
      ),
    );
    await tester.pumpAndSettle();
    final resume = _key('detail-info-resume');
    expect(
      tester.getSize(resume).height,
      tester.getSize(_key('detail-info-episodes')).height,
    );
    expect(
      tester
          .widget<Icon>(
            find.descendant(of: resume, matching: find.byType(Icon)),
          )
          .size,
      12,
    );
    expect(find.text(' · 剩 1 分钟'), findsOneWidget);
    final synopsis = find.text(_description);
    expect(tester.widget<Text>(synopsis).maxLines, 2);
    final y = tester.getTopLeft(resume);
    await tester.tap(synopsis);
    await tester.pumpAndSettle();
    expect(find.text('剧情简介'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(GridView), const Offset(0, -250));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(resume), y);
    expect(tester.takeException(), isNull);
  });

  testWidgets('详情换源从 meta 读取发行年份，过滤片名未注明年份的同名旧版', (tester) async {
    debugSetSwitchSearchRunner((_, emit) async {
      emit(
        const SearchStreamEvent(
          kind: SearchEventKind.hit,
          provider: 'other',
          items: [
            MediaItem(id: 'other:old', title: _title, year: '1990'),
            MediaItem(id: 'other:new', title: _title, year: '2025'),
          ],
        ),
      );
    });
    addTearDown(() => debugSetSwitchSearchRunner(null));
    final key = GlobalKey<State<DetailPage>>();
    await tester.pumpWidget(
      _host(DetailPage(key: key, provider: 'vod-a', id: '1')),
    );
    await tester.pump();
    final state = key.currentState! as dynamic;
    final detail = MediaDetail(
      id: 'vod-a:1',
      title: _title,
      meta: const {'year': '2025'},
      episodes: _line('A', 1),
    );
    state.debugSetDetail(detail, episodes: detail.episodes);
    await tester.pumpAndSettle();
    await tester.tap(_key('detail-action-switch-source'));
    await tester.pumpAndSettle();
    expect(_key('other:old'), findsNothing);
    expect(_key('other:new'), findsOneWidget);
  });

  testWidgets('聚合详情初始候选只接受同季同年，季号兼容中英文写法', (tester) async {
    const season = '$_title 第二季';
    await tester.pumpWidget(
      _page(
        title: season,
        year: '2025',
        hits: [
          _hit('old', season, '全205集 4K', year: '2021'),
          _hit('first', '$_title S01', '全205集 4K', year: '2025'),
          _hit('other', _title, '全205集 4K'),
          _hit('exact', '$_title S02', '全12集', year: '2025'),
        ],
        details: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: season,
          episodes: _line('正片', 12),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('共 1 个可用源'), findsOneWidget);
    expect(_key('work-detail-source-exact'), findsOneWidget);
    expect(find.text('共 12 集'), findsOneWidget);
  });

  testWidgets('加载详情才得知同名旧版年份时，不展示该版选集，改用同年候选', (tester) async {
    await tester.pumpWidget(
      _page(
        year: '2025',
        hits: [_hit('old', _title, '全24集'), _hit('real', _title, '全12集')],
        details: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: _title,
          meta: {'year': provider == 'old' ? '1999' : '2025'},
          episodes: _line(provider, 12),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(_key('work-detail-source-old'), findsNothing);
    expect(_key('work-detail-ep-old-1'), findsNothing);
    expect(_key('work-detail-ep-real-1'), findsOneWidget);
    expect(EntryQualityCache.recordOf('old', '1'), isNull);
  });

  testWidgets('初始命中过滤无关片名和片段，完整年番排在同名残缺源前', (tester) async {
    await tester.pumpWidget(
      _page(
        hits: [
          _hit('partial', _title, '全12集'),
          _hit('wrong', '凡人歌', '更新至500集'),
          _hit('clip', '$_title 预告', '更新至500集'),
          _hit('full', '$_title（年番）', '更新至205集'),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('共 2 个可用源'), findsOneWidget);
    expect(_key('work-detail-source-wrong'), findsNothing);
    expect(_key('work-detail-source-clip'), findsNothing);
    expect(
      tester.getTopLeft(_key('work-detail-source-full')).dx,
      lessThan(tester.getTopLeft(_key('work-detail-source-partial')).dx),
    );
    expect(find.text('共 205 集'), findsOneWidget);
  });

  testWidgets('实测单线正片数优先于声明，忽略重复线路及预告，不打断当前选集', (tester) async {
    final delayed = Completer<MediaDetail>();
    LineQualityBuilder.debugProbeRunner = (_, _, _) async => const {};
    await tester.pumpWidget(
      _page(
        hits: [_hit('a', _title, '更新至205集'), _hit('b', _title, '全1集')],
        details: (provider, id) async => provider == 'a'
            ? MediaDetail(
                id: 'a:1',
                title: _title,
                episodes: [
                  ..._line('first', 5),
                  ..._line('other', 5),
                  const Episode(id: 'trailer', title: '第6集预告', flag: 'first'),
                ],
              )
            : delayed.future,
      ),
    );
    await tester.pump();
    double left(String id) =>
        tester.getTopLeft(_key('work-detail-source-$id')).dx;
    expect(left('a'), lessThan(left('b')));
    delayed.complete(
      MediaDetail(id: 'b:1', title: _title, episodes: _line('full', 6)),
    );
    await tester.pumpAndSettle();
    expect(left('b'), lessThan(left('a')));
    expect(_key('work-detail-ep-first-1'), findsOneWidget);
    expect(_key('work-detail-ep-full-1'), findsNothing);
  });

  testWidgets('聚合详情实测集数覆盖备注后，画质仍参与综合排序', (tester) async {
    LineQualityBuilder.debugProbeRunner = (_, _, _) async => const {};
    await tester.pumpWidget(
      _page(
        hits: [_hit('a', _title, '全205集 720P'), _hit('b', _title, '全1集 4K')],
        details: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: _title,
          episodes: _line(provider, provider == 'a' ? 20 : 19),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(_key('work-detail-source-b')).dx,
      lessThan(tester.getTopLeft(_key('work-detail-source-a')).dx),
    );
    expect(_key('work-detail-ep-a-1'), findsOneWidget);
  });

  for (final hasMatch in [false, true]) {
    testWidgets('英文作品初始和流式候选都不回退到其他剧，后续同名命中：$hasMatch', (tester) async {
      final requested = <String>[];
      await tester.pumpWidget(
        _page(
          title: 'Dune',
          year: '2021',
          hits: [_hit('initial', 'Other', '全200集')],
          search: (_, emit) async {
            emit(
              const SearchStreamEvent(
                kind: SearchEventKind.hit,
                provider: 'alias',
                items: [
                  MediaItem(id: 'alias:1', title: _title),
                  MediaItem(id: 'alias:2', title: 'Dune', year: '1984'),
                  MediaItem(id: 'alias:3', title: 'Dune S02'),
                ],
              ),
            );
            if (hasMatch) {
              emit(
                const SearchStreamEvent(
                  kind: SearchEventKind.hit,
                  provider: 'real',
                  items: [MediaItem(id: 'real:1', title: 'Dune', year: '2021')],
                ),
              );
            }
          },
          details: (provider, id) async {
            requested.add(provider);
            return MediaDetail(
              id: '$provider:$id',
              title: 'Dune',
              episodes: _line('正片', 1),
            );
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(requested, [if (hasMatch) 'real']);
      expect(_key('work-detail-source-alias'), findsNothing);
      expect(_key('work-detail-source-initial'), findsNothing);
      if (hasMatch) {
        expect(find.text('共 1 个可用源'), findsOneWidget);
        expect(_key('work-detail-source-real'), findsOneWidget);
      } else {
        expect(find.textContaining('暂未检索到可用播放源'), findsOneWidget);
      }
    });
  }
}

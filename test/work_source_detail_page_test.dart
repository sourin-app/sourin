import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide Page;

import 'package:sourin_spike/core/douban_autoplay_resolver.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/source_origin_badge.dart';
import 'package:sourin_spike/ui/widgets/source_pan_badge.dart';
import 'package:sourin_spike/ui/widgets/work_source_detail_page.dart';

Widget _host(
  Widget child, {
  Brightness brightness = Brightness.dark,
  Size size = const Size(1080, 800),
}) {
  final theme = AppTheme.themeFor(brightness);
  return MediaQuery(
    data: MediaQueryData(size: size),
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      builder: (_, c) => AppThemeHost(data: theme, child: c ?? const SizedBox()),
      home: child,
    ),
  );
}

void main() {
  setUp(() {
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    DoubanAutoPlayResolver.debugResetRunners();
    WorkSourceDetailPage.debugResetRunners();
  });

  tearDown(() {
    WorkSourceDetailPage.debugResetRunners();
    DoubanAutoPlayResolver.debugResetRunners();
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
  });

  testWidgets('1. 完整展示信息头、简介展开收起、横向可用源排序与徽章，点击集数直达播放', (
    tester,
  ) async {
    SourceOriginRegistry.syncCatalog(
      const SourceCatalog(
        origins: [
          SourceOrigin(
            id: 'tvbox-agg',
            kind: 'tvbox',
            name: '聚合源A',
            primaryUrl: 'https://example.com/tvbox.json',
            providerIds: ['csp-pan-quark'],
          ),
        ],
      ),
    );
    SourceAvailabilityStore.recordAll(const [
      SourceAvailabilityResult(
        id: 'csp-alpha',
        name: '首选影视源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 120,
      ),
      SourceAvailabilityResult(
        id: 'csp-pan-quark',
        name: '夸克片库',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 65,
      ),
      SourceAvailabilityResult(
        id: 'csp-slow',
        name: '慢速源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 480,
      ),
    ]);

    final played = <DoubanAutoPlayMatch>[];
    const longSynopsis = '这是一段足够长的剧集简介文本，用来验证超过三行时展示展开与收起交互，'
        '并且完整描述故事背景、人物关系、悬疑线索以及时代风貌，确保用户可以在详情页阅读完整介绍。';

    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async {
        if (provider == 'csp-alpha') {
          return MediaDetail(
            id: '$provider:$id',
            title: '三体',
            year: '2023',
            area: '中国大陆',
            kind: '科幻',
            directors: const ['杨磊'],
            actors: const ['张鲁一', '于和伟'],
            description: longSynopsis,
            meta: const {'rating': '8.7'},
            episodes: const [
              Episode(id: 'a-1', title: '第1集', index: 1),
              Episode(id: 'a-2', title: '第2集', index: 2),
            ],
          );
        }
        return MediaDetail(
          id: '$provider:$id',
          title: '三体',
          sources: const [
            PlaySource(code: 'line1', title: '蓝光线路', count: 2),
            PlaySource(code: 'line2', title: '备用线路', count: 2),
          ],
        );
      },
      episodesRunner: (provider, id, code) async {
        if (code == 'line1') {
          return const [
            Episode(id: 'q-1', title: '第1集 4K', index: 1, flag: 'line1'),
            Episode(id: 'q-2', title: '第2集 4K', index: 2, flag: 'line1'),
          ];
        }
        return const [
          Episode(id: 'q-b1', title: '备用第1集', index: 1, flag: 'line2'),
          Episode(id: 'q-b2', title: '备用第2集', index: 2, flag: 'line2'),
        ];
      },
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: const MediaItem(
            id: 'csp-alpha:101',
            provider: 'csp-alpha',
            title: '三体',
            year: '2023',
          ),
          preferProvider: 'csp-alpha',
          preferProviderName: '首选影视源',
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [],
          favoritesRunner: () async => const [],
          providerNameRunner: (id) async => switch (id) {
            'csp-alpha' => '首选影视源',
            'csp-pan-quark' => '夸克片库',
            'csp-slow' => '慢速源',
            _ => id,
          },
          searchRunner: (keyword, onEvent) async {
            onEvent(
              const SearchStreamEvent(
                kind: SearchEventKind.hit,
                provider: 'csp-slow',
                providerName: '慢速源',
                items: [MediaItem(id: 'csp-slow:303', title: '三体')],
              ),
            );
            onEvent(
              const SearchStreamEvent(
                kind: SearchEventKind.hit,
                provider: 'csp-pan-quark',
                providerName: '夸克片库',
                items: [MediaItem(id: 'csp-pan-quark:202', title: '三体')],
              ),
            );
            onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
          },
          onPlayEpisode: played.add,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('三体'), findsOneWidget);
    expect(find.text('8.7 分'), findsOneWidget);
    expect(find.text('2023'), findsOneWidget);
    expect(find.text('中国大陆'), findsOneWidget);
    expect(find.text('立即播放'), findsOneWidget);
    expect(find.text('展开简介'), findsOneWidget);

    // 展开与收起简介
    await tester.tap(find.byKey(const ValueKey<String>('work-detail-synopsis-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('收起简介'), findsOneWidget);

    // 单线路时自动隐藏线路栏
    expect(find.byKey(const ValueKey<String>('work-detail-lines-bar')), findsNothing);

    // 聚合归属徽章与网盘徽章渲染
    expect(find.byType(SourceOriginBadge), findsOneWidget);
    expect(find.byType(SourcePanBadge), findsOneWidget);

    // 排序：首选源置顶 -> 低延迟源(65ms) -> 慢速源(480ms)
    final alphaLeft = tester.getTopLeft(
      find.byKey(const ValueKey<String>('work-detail-source-csp-alpha')),
    ).dx;
    final quarkLeft = tester.getTopLeft(
      find.byKey(const ValueKey<String>('work-detail-source-csp-pan-quark')),
    ).dx;
    final slowLeft = tester.getTopLeft(
      find.byKey(const ValueKey<String>('work-detail-source-csp-slow')),
    ).dx;
    expect(alphaLeft, lessThan(quarkLeft));
    expect(quarkLeft, lessThan(slowLeft));

    // 切换到夸克片库，显示多线路并可切换线路
    await tester.tap(
      find.byKey(const ValueKey<String>('work-detail-source-csp-pan-quark')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('work-detail-lines-bar')), findsOneWidget);
    expect(find.text('第1集 4K'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('work-detail-line-src:line2')));
    await tester.pumpAndSettle();
    expect(find.text('备用第2集'), findsOneWidget);

    // 点击第 2 集直达播放
    await tester.tap(find.byKey(const ValueKey<String>('work-detail-ep-q-b2')));
    await tester.pumpAndSettle();
    expect(played.length, 1);
    expect(played.single.provider, 'csp-pan-quark');
    expect(played.single.mediaId, '202');
    expect(played.single.episodeId, 'q-b2');
    expect(played.single.episodeIndex, 1);
    expect(played.single.sourceCode, 'line2');
    expect(tester.takeException(), isNull);
  });

  testWidgets('2. 命中观看历史时主按钮展示继续观看且支持独立收藏与追更切换', (
    tester,
  ) async {
    final played = <DoubanAutoPlayMatch>[];
    var favorited = false;
    var followingState = false;

    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '繁花',
        episodes: const [
          Episode(id: 'ep-1', title: '第1集', index: 1),
          Episode(id: 'ep-2', title: '第2集', index: 2),
          Episode(id: 'ep-3', title: '第3集', index: 3),
        ],
      ),
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: const MediaItem(
            id: 'csp-alpha:500',
            provider: 'csp-alpha',
            title: '繁花',
          ),
          preferProvider: 'csp-alpha',
          resolver: resolver,
          providerNameRunner: (id) async => '测试源',
          historyRunner: ({limit = 100}) async => const [
            HistoryEntry(
              key: 'csp-alpha:500',
              provider: 'csp-alpha',
              nativeId: '500',
              title: '繁花',
              episodeTitle: '第2集',
              position: 610,
              duration: 2700,
              watchedAt: 5000,
            ),
          ],
          progressRunner: (provider, id) async => const Progress(
            key: 'csp-alpha:500:ep-2',
            provider: 'csp-alpha',
            nativeId: '500',
            title: '繁花',
            episodeId: 'ep-2',
            episodeTitle: '第2集',
            position: 615,
            duration: 2700,
          ),
          favoritesRunner: () async => const [],
          setFavoriteRunner: (provider, id, {required on, title, cover, kind}) async {
            favorited = on;
            return Favorite(
              key: '$provider:$id',
              provider: provider,
              nativeId: id,
              title: title ?? '繁花',
              favorited: favorited,
              following: followingState,
            );
          },
          setFollowingRunner: (
            provider,
            id, {
            required bool following,
            String? title,
            String? cover,
            String? kind,
          }) async {
            followingState = following;
            return Favorite(
              key: '$provider:$id',
              provider: provider,
              nativeId: id,
              title: title ?? '繁花',
              favorited: favorited,
              following: followingState,
            );
          },
          searchRunner: (_, onEvent) async {
            onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
          },
          onPlayEpisode: played.add,
        ),
        brightness: Brightness.light,
        size: const Size(420, 820),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('继续观看 第2集'), findsOneWidget);

    // 独立追更（不自动打开收藏）
    await tester.tap(find.byKey(const ValueKey<String>('work-detail-following')));
    await tester.pumpAndSettle();
    expect(followingState, isTrue);
    expect(favorited, isFalse);
    expect(find.text('已追更'), findsOneWidget);
    expect(find.text('收藏'), findsOneWidget);

    // 独立收藏
    await tester.tap(find.byKey(const ValueKey<String>('work-detail-favorite')));
    await tester.pumpAndSettle();
    expect(favorited, isTrue);
    expect(followingState, isTrue);
    expect(find.text('已收藏'), findsOneWidget);

    // 点击主按钮续播第2集
    await tester.tap(find.byKey(const ValueKey<String>('work-detail-primary-play')));
    await tester.pumpAndSettle();
    expect(played.length, 1);
    expect(played.single.episodeId, 'ep-2');
    expect(played.single.episodeIndex, 1);
    expect(played.single.fromHistory, isTrue);
    expect(played.single.resumePosition, 615);
    expect(tester.takeException(), isNull);
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide Page;

import 'package:sourin_spike/core/douban_autoplay_resolver.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/line_quality_builder.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/source_origin_badge.dart';
import 'package:sourin_spike/ui/widgets/work_source_detail_page.dart';

class _TestRealHttp extends HttpOverrides {}

const _testPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAD0lEQVR4nGNg+M8AQhAKABvyA/1tVLjHAAAAAElFTkSuQmCC';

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
    WorkCoverCache.debugClear();
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    UiPrefs.debugResetForTest();
    SourceQualityCache.debugReset();
    EntryQualityCache.debugReset();
    DoubanAutoPlayResolver.debugResetRunners();
    WorkSourceDetailPage.debugResetRunners();
    LineQualityBuilder.debugProbeRunner = null;
    LineQualityBuilder.debugClearCache();
  });

  tearDown(() {
    WorkCoverCache.debugClear();
    LineQualityBuilder.debugProbeRunner = null;
    LineQualityBuilder.debugClearCache();
    WorkSourceDetailPage.debugResetRunners();
    DoubanAutoPlayResolver.debugResetRunners();
    EntryQualityCache.debugReset();
    SourceQualityCache.debugReset();
    UiPrefs.debugResetForTest();
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
  });

  testWidgets('1. 完整展示信息头、简介弹窗、横向可用源排序与徽章，点击集数直达播放', (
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
            providerIds: ['src-custom'],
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
        id: 'src-custom',
        name: '自定义片库',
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
    const longSynopsis = '这是一段足够长的剧集简介文本，用来验证超过两行时展示完整简介弹窗，'
        '并且完整描述故事背景、人物关系、悬疑线索以及时代风貌，确保用户可以在详情页阅读完整介绍。'
        '随着纳米材料科学家汪淼逐步接触到科学边界组织，一系列反常物理现象和神秘倒计时接连浮现，'
        '他与刑警史强联手追查真相，最终揭开跨越数十年与外星文明接触的宏大秘密，'
        '在人类文明面临前所未有危机的关键时刻展开了一场关于理性、信念与生存的漫长博弈。';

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
            'src-custom' => '自定义片库',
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
                provider: 'src-custom',
                providerName: '自定义片库',
                items: [MediaItem(id: 'src-custom:202', title: '三体')],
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
    final summary = find.byKey(const ValueKey('work-detail-synopsis'));
    expect(tester.widget<Text>(summary).maxLines, 2);
    await tester.tap(find.byKey(const ValueKey('work-detail-synopsis-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('剧情简介'), findsOneWidget);
    expect(tester.widget<Text>(find.text(longSynopsis).last).maxLines, isNull);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('剧情简介'), findsNothing);

    // 单线路时自动隐藏线路栏
    expect(find.byKey(const ValueKey<String>('work-detail-lines-bar')), findsNothing);

    // 聚合归属徽章渲染
    expect(find.byType(SourceOriginBadge), findsOneWidget);

    // 首选源置顶，其余可用源按延迟排列。
    final alphaLeft = tester.getTopLeft(
      find.byKey(const ValueKey<String>('work-detail-source-csp-alpha')),
    ).dx;
    final altLeft = tester.getTopLeft(
      find.byKey(const ValueKey<String>('work-detail-source-src-custom')),
    ).dx;
    final slowLeft = tester.getTopLeft(
      find.byKey(const ValueKey<String>('work-detail-source-csp-slow')),
    ).dx;
    expect(alphaLeft, lessThan(slowLeft));
    expect(altLeft, lessThan(slowLeft));

    // 切换到自定义片库，显示多线路并可切换线路
    await tester.tap(
      find.byKey(const ValueKey<String>('work-detail-source-src-custom')),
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
    expect(played.single.provider, 'src-custom');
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

  testWidgets('3. 需登录源保留展示并标注需登录，复用搜索缓存且支持刷新绕过，播放时封面兜底回退入口海报', (
    tester,
  ) async {
    SourceAvailabilityStore.recordAll(const [
      SourceAvailabilityResult(
        id: 'src-login',
        name: '登录片库',
        status: SourceAvailabilityStatus.loginRequired,
        reachable: true,
      ),
    ]);
    const entryCover = 'https://img.example.com/entry-cover.jpg';
    var searchCalls = 0;
    final played = <DoubanAutoPlayMatch>[];

    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '热辣滚烫',
        cover: '   ',
        episodes: [Episode(id: 'ep-$provider-1', title: '正片', index: 1)],
      ),
    );

    Widget buildPage({Key? key}) => _host(
      WorkSourceDetailPage(
        key: key,
        item: const MediaItem(
          id: 'csp-douban:700',
          provider: 'csp-douban',
          title: '热辣滚烫',
          cover: entryCover,
        ),
        resolver: resolver,
        historyRunner: ({limit = 100}) async => const [],
        favoritesRunner: () async => const [],
        providerNameRunner: (id) async => switch (id) {
          'csp-direct' => '直链影视',
          'src-custom' => '自定义片库',
          'src-login' => '登录片库',
          _ => id,
        },
        searchRunner: (keyword, onEvent) async {
          searchCalls++;
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'csp-direct',
              providerName: '直链影视',
              items: [MediaItem(id: 'csp-direct:1', title: '热辣滚烫')],
            ),
          );
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'src-custom',
              providerName: '自定义片库',
              items: [MediaItem(id: 'src-custom:2', title: '热辣滚烫')],
            ),
          );
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'src-login',
              providerName: '登录片库',
              items: [MediaItem(id: 'src-login:3', title: '热辣滚烫')],
            ),
          );
          onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
        },
        onPlayEpisode: played.add,
      ),
    );

    await tester.pumpWidget(buildPage(key: const ValueKey<String>('page-1')));
    await tester.pumpAndSettle();

    expect(searchCalls, 1);
    expect(
      find.byKey(const ValueKey<String>('work-detail-source-csp-direct')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('work-detail-source-src-custom')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('work-detail-source-src-login')),
      findsOneWidget,
    );

    expect(find.text('需登录'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('work-detail-source-src-login')),
        matching: find.text('需登录'),
      ),
      findsOneWidget,
    );

    // 目标源详情封面为空白时，点击播放自动回退入口封面并补齐 detail.cover
    await tester.tap(
      find.byKey(const ValueKey<String>('work-detail-primary-play')),
    );
    await tester.pumpAndSettle();
    expect(played.length, 1);
    expect(played.single.cover, entryCover);
    expect(played.single.detail.cover, entryCover);

    // 重新进入同片名详情页直接复用内存搜索缓存，不重复扇出搜索
    await tester.pumpWidget(buildPage(key: const ValueKey<String>('page-2')));
    await tester.pumpAndSettle();
    expect(searchCalls, 1);
    expect(
      find.byKey(const ValueKey<String>('work-detail-source-src-login')),
      findsOneWidget,
    );

    // 点击刷新按钮强制绕过缓存重新检索
    await tester.tap(find.byKey(const ValueKey<String>('work-detail-refresh')));
    await tester.pumpAndSettle();
    expect(searchCalls, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('4. 透传 initialHits 立即填充全部聚合源并优选加载选集，不自动重搜；支持焦点无蓝框、强化氛围背景与多封面回退', (
    tester,
  ) async {
    final previousHttp = HttpOverrides.current;
    HttpOverrides.global = _TestRealHttp();
    addTearDown(() => HttpOverrides.global = previousHttp);

    late HttpServer server;
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.persistentConnection = false;
        if (request.uri.path == '/ok.png') {
          request.response.headers.contentType = ContentType('image', 'png');
          request.response.add(base64Decode(_testPngBase64));
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      });
    });
    addTearDown(() => server.close(force: true));

    final badCover = 'http://127.0.0.1:${server.port}/dead.png';
    final okCover = 'http://127.0.0.1:${server.port}/ok.png';

    SourceAvailabilityStore.recordAll(const [
      SourceAvailabilityResult(
        id: 'src-slow',
        name: '慢速源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 520,
      ),
      SourceAvailabilityResult(
        id: 'src-fast',
        name: '极速源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 45,
      ),
    ]);

    var searchCalls = 0;
    final detailRequested = <String>[];
    LineQualityBuilder.debugProbeRunner = (_, __, ___) async => const {};
    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async {
        detailRequested.add('$provider:$id');
        return MediaDetail(
          id: '$provider:$id',
          title: '三体',
          episodes: [
            Episode(
              id: 'ep-$provider-1',
              title: provider == 'src-fast' ? '极速第1集' : '慢速第1集',
              index: 1,
            ),
          ],
        );
      },
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: MediaItem(
            id: 'src-slow:1',
            provider: 'src-slow',
            title: '三体',
            cover: badCover,
          ),
          initialHits: [
            (
              provider: 'src-slow',
              providerName: '慢速源',
              item: MediaItem(
                id: 'src-slow:1',
                title: '三体',
                cover: badCover,
              ),
            ),
            (
              provider: 'src-fast',
              providerName: '极速源',
              item: MediaItem(
                id: 'src-fast:2',
                title: '三体',
                cover: okCover,
              ),
            ),
          ],
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [],
          favoritesRunner: () async => const [],
          searchRunner: (keyword, onEvent) async {
            searchCalls++;
            onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
          },
          onPlayEpisode: (_) {},
        ),
        brightness: Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    // 不自动触发全网重搜，立即展示 2 个预加载源并优先选中低延迟的极速源加载选集
    expect(searchCalls, 0);
    expect(find.text('共 2 个可用源'), findsOneWidget);
    expect(detailRequested, unorderedEquals(['src-fast:2', 'src-slow:1']));
    expect(find.text('极速第1集'), findsOneWidget);
    expect(find.text('慢速第1集'), findsNothing);

    // 返回与刷新按钮禁用蓝色焦点边框
    final backBtn = tester.widget<ui.IconButton>(
      find.byKey(const ValueKey<String>('work-detail-back')),
    );
    final refreshBtn = tester.widget<ui.IconButton>(
      find.byKey(const ValueKey<String>('work-detail-refresh')),
    );
    expect(backBtn.showFocusBorder, isFalse);
    expect(refreshBtn.showFocusBorder, isFalse);

    // 浅色模式氛围背景透明度强化为 0.44，蒙层 gradient 透明度 [0.22, 0.62, 1.0]
    final ambientFinder = find.byKey(
      const ValueKey<String>('work-detail-ambient-backdrop'),
    );
    final ambientOpacity = tester.widget<Opacity>(
      find.descendant(of: ambientFinder, matching: find.byType(Opacity)),
    );
    expect(ambientOpacity.opacity, closeTo(0.44, 0.001));
    final overlayBox = tester.widget<DecoratedBox>(
      find.descendant(of: ambientFinder, matching: find.byType(DecoratedBox)),
    );
    final overlayGradient =
        (overlayBox.decoration as BoxDecoration).gradient! as LinearGradient;
    expect(overlayGradient.colors[0].a, closeTo(0.22, 0.01));
    expect(overlayGradient.colors[1].a, closeTo(0.62, 0.01));
    expect(overlayGradient.colors[2].a, closeTo(1.0, 0.01));

    // 多候选封面回退：dead.png 失败后自动加载 ok.png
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
    expect(
      tester
          .renderObjectList<RenderImage>(find.byType(RawImage))
          .any((r) => r.image != null),
      isTrue,
    );

    // 点击刷新仍可触发全网重搜
    await tester.tap(find.byKey(const ValueKey<String>('work-detail-refresh')));
    await tester.pumpAndSettle();
    expect(searchCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('选源复用进行中的预探测详情，失败后再次点击可重试', (tester) async {
    LineQualityBuilder.debugProbeRunner = (_, __, ___) async => const {};
    final pending = Completer<MediaDetail>();
    var attempts = 0;
    const item = MediaItem(id: 'src-first:1', provider: 'src-first', title: '三体');
    await tester.pumpWidget(_host(WorkSourceDetailPage(
      item: item,
      preferProvider: 'src-first',
      initialHits: const [
        (provider: 'src-first', providerName: '一号源', item: item),
        (
          provider: 'src-second',
          providerName: '二号源',
          item: MediaItem(id: 'src-second:2', title: '三体'),
        ),
      ],
      resolver: DoubanAutoPlayResolver(detailRunner: (provider, id) async {
        if (provider == 'src-second' && ++attempts == 1) return pending.future;
        return MediaDetail(
          id: '$provider:$id',
          title: '三体',
          description: provider == 'src-first' ? '原来源专属简介' : '新来源专属简介',
          episodes: [Episode(id: 'ep-$provider', title: provider == 'src-first' ? '原集' : '重试集')],
        );
      }),
      historyRunner: ({limit = 100}) async => const [],
      favoritesRunner: () async => const [],
      providerNameRunner: (id) async => id,
      onPlayEpisode: (_) {},
    )));
    await tester.pump();
    expect(find.text('原集'), findsOneWidget);
    expect(find.textContaining('原来源专属简介'), findsOneWidget);
    expect(attempts, 1);
    final second = find.byKey(const ValueKey<String>('work-detail-source-src-second'));
    await tester.ensureVisible(second);
    await tester.tap(second);
    await tester.pump();
    expect(attempts, 1);
    pending.completeError(StateError('详情加载失败'));
    await tester.pumpAndSettle();
    expect(find.text('该播放源详情加载失败，请切换其他可用源'), findsOneWidget);
    expect(find.textContaining('原来源专属简介'), findsNothing);
    expect(find.text('原集'), findsNothing);
    await tester.tap(second);
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(find.text('重试集'), findsOneWidget);
  });

  testWidgets('预探测和选源共用进行中的同一线路剧集请求', (tester) async {
    LineQualityBuilder.debugProbeRunner = (_, __, ___) async => const {};
    final pending = Completer<List<Episode>>();
    var attempts = 0;
    const item = MediaItem(id: 'src-first:1', provider: 'src-first', title: '测试作品');
    await tester.pumpWidget(_host(WorkSourceDetailPage(
      item: item,
      preferProvider: 'src-first',
      initialHits: const [
        (provider: 'src-first', providerName: '一号源', item: item),
        (
          provider: 'src-second',
          providerName: '二号源',
          item: MediaItem(id: 'src-second:2', title: '测试作品'),
        ),
      ],
      resolver: DoubanAutoPlayResolver(
        detailRunner: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: '测试作品',
          sources: const [PlaySource(code: 'line', title: '主线')],
          episodes: provider == 'src-first'
              ? const [Episode(id: 'first', title: '原集', flag: 'line')]
              : const [],
        ),
        episodesRunner: (provider, id, code) async {
          expect((provider, id, code), ('src-second', '2', 'line'));
          attempts++;
          return pending.future;
        },
      ),
      historyRunner: ({limit = 100}) async => const [],
      favoritesRunner: () async => const [],
      providerNameRunner: (id) async => id,
      onPlayEpisode: (_) {},
    )));
    await tester.pump();
    expect(attempts, 1);
    final second = find.byKey(const ValueKey<String>('work-detail-source-src-second'));
    await tester.ensureVisible(second);
    await tester.tap(second);
    await tester.pump();
    expect(attempts, 1);
    pending.complete(const [Episode(id: 'second', title: '新集')]);
    await tester.pumpAndSettle();
    expect(find.text('新集'), findsOneWidget);
    expect(attempts, 1);
  });

  testWidgets('5. 详情页流式检索过滤非正片删减片段与无关泛词噪声，仅保留相关正片候选', (
    tester,
  ) async {
    CatalogOnlyProviderStore.sync(const [
      ProviderManifest(
        id: 'csp-douban',
        name: '豆瓣推荐',
        capabilities: Capabilities(vod: false, catalogOnly: true),
      ),
    ]);
    addTearDown(CatalogOnlyProviderStore.clear);
    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '颂乐人偶 剧场版',
        episodes: const [Episode(id: 'ep-ok', title: '正片', index: 1)],
      ),
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: const MediaItem(
            id: 'csp-douban:1001',
            provider: 'csp-douban',
            title: '颂乐人偶 剧场版',
          ),
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [],
          favoritesRunner: () async => const [],
          providerNameRunner: (id) async => switch (id) {
            'bili-noise' => '哔哩噪声源',
            'real-vod' => '正片源',
            _ => id,
          },
          searchRunner: (keyword, onEvent) async {
            onEvent(
              const SearchStreamEvent(
                kind: SearchEventKind.hit,
                provider: 'bili-noise',
                providerName: '哔哩噪声源',
                items: [
                  MediaItem(
                    id: 'bili-noise:1',
                    title: 'mujica剧场版删减片段（）',
                  ),
                  MediaItem(
                    id: 'bili-noise:2',
                    title: '颂乐人偶 剧场版 精彩片段',
                  ),
                ],
              ),
            );
            onEvent(
              const SearchStreamEvent(
                kind: SearchEventKind.hit,
                provider: 'real-vod',
                providerName: '正片源',
                items: [
                  MediaItem(
                    id: 'real-vod:9',
                    title: '颂乐人偶 剧场版 2025 1080P',
                  ),
                ],
              ),
            );
            onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
          },
          onPlayEpisode: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('work-detail-source-bili-noise')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('work-detail-source-real-vod')),
      findsOneWidget,
    );
    expect(find.text('共 1 个可用源'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('6. 多线路源详情页自动探测画质（兼容 label/flag 映射）、自动切换最高 4K 线路并直播 4K', (
    tester,
  ) async {
    LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) async {
      expect(provider, 'csp-multi');
      expect(contentId, '901');
      expect(lines, {'R蓝光': 'ep-r-1', 'B超高清': 'ep-b-1', '高清4k': 'ep-4k-1'});
      return const {
        'R蓝光': (height: 720, declared: false, latencyMs: 60, failed: false),
        'B超高清': (height: 1080, declared: false, latencyMs: 90, failed: false),
        '高清4k': (height: 2160, declared: false, latencyMs: 110, failed: false),
      };
    };

    final played = <DoubanAutoPlayMatch>[];
    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '沙丘2',
        sources: const [
          PlaySource(code: 'src_r', title: 'R蓝光'),
          PlaySource(code: 'src_b', title: 'B超高清'),
          PlaySource(code: 'src_4k', title: '高清4k'),
        ],
        episodes: const [
          Episode(id: 'ep-r-1', title: '第1集', index: 1, flag: 'R蓝光'),
          Episode(id: 'ep-b-1', title: '第1集', index: 1, flag: 'B超高清'),
          Episode(id: 'ep-4k-1', title: '第1集', index: 1, flag: '高清4k'),
        ],
      ),
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: const MediaItem(
            id: 'csp-multi:901',
            provider: 'csp-multi',
            title: '沙丘2',
          ),
          preferProvider: 'csp-multi',
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [],
          favoritesRunner: () async => const [],
          providerNameRunner: (id) async => '多线影视源',
          searchRunner: (_, onEvent) async {
            onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
          },
          onPlayEpisode: played.add,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 线路 pill 展示探测清晰度并按分辨率排序（4K 在最前）
    expect(find.text('高清4k · 4K'), findsOneWidget);
    expect(find.text('B超高清 · 1080P'), findsOneWidget);
    expect(find.text('R蓝光 · 720P'), findsOneWidget);

    final k4Left = tester.getTopLeft(
      find.byKey(const ValueKey<String>('work-detail-line-src:src_4k')),
    ).dx;
    final bLeft = tester.getTopLeft(
      find.byKey(const ValueKey<String>('work-detail-line-src:src_b')),
    ).dx;
    final rLeft = tester.getTopLeft(
      find.byKey(const ValueKey<String>('work-detail-line-src:src_r')),
    ).dx;
    expect(k4Left, lessThan(bLeft));
    expect(bLeft, lessThan(rLeft));

    // 自动选中 4K 线路，点击立即播放直播 4K 条目
    await tester.tap(
      find.byKey(const ValueKey<String>('work-detail-primary-play')),
    );
    await tester.pumpAndSettle();
    expect(played.length, 1);
    expect(played.single.episodeId, 'ep-4k-1');
    expect(played.single.sourceCode, 'src_4k');
    expect(tester.takeException(), isNull);
  });

  testWidgets('7. 按需拉取线路剧集的多线路源在后台预取其余线路并触发探测与自动优选 4K', (
    tester,
  ) async {
    final fetchedCodes = <String>[];
    LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) async {
      expect(lines.keys.toSet(), {'line1', 'line2', 'line3'});
      return const {
        'line1': (height: 720, declared: false, latencyMs: 70, failed: false),
        'line2': (height: 1080, declared: false, latencyMs: 90, failed: false),
        'line3': (height: 2160, declared: false, latencyMs: 120, failed: false),
      };
    };

    final played = <DoubanAutoPlayMatch>[];
    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '三体动画',
        sources: const [
          PlaySource(code: 'line1', title: '默认线路', count: 2),
          PlaySource(code: 'line2', title: '高清线路', count: 2),
          PlaySource(code: 'line3', title: '4K臻彩', count: 2),
        ],
      ),
      episodesRunner: (provider, id, code) async {
        fetchedCodes.add(code);
        return [
          Episode(id: '$code-ep1', title: '第1集', index: 1, flag: code),
          Episode(id: '$code-ep2', title: '第2集', index: 2, flag: code),
        ];
      },
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: const MediaItem(
            id: 'csp-lazy:404',
            provider: 'csp-lazy',
            title: '三体动画',
          ),
          preferProvider: 'csp-lazy',
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [],
          favoritesRunner: () async => const [],
          providerNameRunner: (id) async => '分页多线源',
          searchRunner: (_, onEvent) async {
            onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
          },
          onPlayEpisode: played.add,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(fetchedCodes.toSet(), {'line1', 'line2', 'line3'});
    expect(find.text('4K臻彩 (2) · 4K'), findsOneWidget);
    expect(find.text('高清线路 (2) · 1080P'), findsOneWidget);
    expect(find.text('默认线路 (2) · 720P'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('work-detail-primary-play')),
    );
    await tester.pumpAndSettle();
    expect(played.length, 1);
    expect(played.single.episodeId, 'line3-ep1');
    expect(played.single.sourceCode, 'line3');
    expect(tester.takeException(), isNull);
  });

  testWidgets('8. 用户手动切换线路后不被后续探测结果覆盖', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 800);
    addTearDown(tester.view.reset);
    final probeCompleter = Completer<Map<String, LineQualityReading>>();
    LineQualityBuilder.debugProbeRunner = (_, _, _) => probeCompleter.future;

    final played = <DoubanAutoPlayMatch>[];
    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '流浪地球',
        episodes: const [
          Episode(id: 'ep-a-1', title: '正片', index: 1, flag: 'lineA'),
          Episode(id: 'ep-a-2', title: '国语', index: 2, flag: 'lineA'),
          Episode(id: 'ep-b-1', title: '正片', index: 1, flag: 'lineB'),
          Episode(id: 'ep-c-1', title: '正片', index: 1, flag: 'lineC'),
        ],
      ),
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: const MediaItem(
            id: 'csp-manual:77',
            provider: 'csp-manual',
            title: '流浪地球',
          ),
          preferProvider: 'csp-manual',
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [],
          favoritesRunner: () async => const [],
          providerNameRunner: (id) async => '测试源',
          searchRunner: (_, onEvent) async {
            onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
          },
          onPlayEpisode: played.add,
        ),
      ),
    );
    await tester.pumpAndSettle();

    Finder control(String id) => find.byKey(ValueKey('work-detail-$id'));
    final top = tester.getTopLeft(control('primary-play')).dy;
    expect(tester.getTopLeft(control('favorite')).dy, top);
    expect(tester.getTopLeft(control('following')).dy, top);
    final grid = tester.widget<GridView>(control('episodes-grid'));
    final layout = grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
    expect(layout.crossAxisCount, inInclusiveRange(3, 4));

    // 用户在探测返回前手动点击 lineB
    await tester.tap(
      find.byKey(const ValueKey<String>('work-detail-line-flag:lineB')),
    );
    await tester.pumpAndSettle();

    // 探测结果返回 lineC 为 4K，不应抢走用户手动选中的 lineB
    probeCompleter.complete(const {
      'lineA': (height: 0, declared: false, latencyMs: 80, failed: true),
      'lineB': (height: 0, declared: false, latencyMs: 100, failed: true),
      'lineC': (height: 2160, declared: false, latencyMs: 60, failed: false),
    });
    await tester.pumpAndSettle();

    expect(find.text('lineC (1) · 4K'), findsOneWidget);
    expect(find.text('lineA (2)'), findsOneWidget);
    expect(find.text('lineB (1) · 无效'), findsOneWidget);
    final line = control('line-flag:lineB');
    final pill = tester.widget<Container>(
      find.descendant(of: line, matching: find.byType(Container)).first,
    );
    final colors = Theme.of(tester.element(line)).colorScheme;
    expect((pill.decoration as BoxDecoration).color, colors.errorContainer);
    await tester.tap(
      find.byKey(const ValueKey<String>('work-detail-primary-play')),
    );
    await tester.pumpAndSettle();
    expect(played.length, 1);
    expect(played.single.episodeId, 'ep-b-1');
    expect(played.single.sourceCode, 'lineB');
    expect(tester.takeException(), isNull);
  });

  testWidgets('9. 历史记录明确绑定当前源 episodeId 时不因探测结果自动切换线路', (
    tester,
  ) async {
    LineQualityBuilder.debugProbeRunner = (_, _, _) async => const {
      'lineA': (height: 720, declared: false, latencyMs: 90, failed: false),
      'lineB': (height: 2160, declared: false, latencyMs: 50, failed: false),
    };

    final played = <DoubanAutoPlayMatch>[];
    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '漫长的季节',
        episodes: const [
          Episode(id: 'hist-a-1', title: '第1集', index: 1, flag: 'lineA'),
          Episode(id: 'hist-a-2', title: '第2集', index: 2, flag: 'lineA'),
          Episode(id: 'hist-b-1', title: '第1集', index: 1, flag: 'lineB'),
          Episode(id: 'hist-b-2', title: '第2集', index: 2, flag: 'lineB'),
        ],
      ),
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: const MediaItem(
            id: 'csp-hist:55',
            provider: 'csp-hist',
            title: '漫长的季节',
          ),
          preferProvider: 'csp-hist',
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [
            HistoryEntry(
              key: 'csp-hist:55',
              provider: 'csp-hist',
              nativeId: '55',
              title: '漫长的季节',
              episodeTitle: '第2集',
              position: 320,
              duration: 3600,
              watchedAt: 9000,
            ),
          ],
          progressRunner: (provider, id) async => const Progress(
            key: 'csp-hist:55:hist-a-2',
            provider: 'csp-hist',
            nativeId: '55',
            title: '漫长的季节',
            episodeId: 'hist-a-2',
            episodeTitle: '第2集',
            position: 325,
            duration: 3600,
          ),
          favoritesRunner: () async => const [],
          providerNameRunner: (id) async => '历史源',
          searchRunner: (_, onEvent) async {
            onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
          },
          onPlayEpisode: played.add,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('work-detail-primary-play')),
    );
    await tester.pumpAndSettle();
    expect(played.length, 1);
    expect(played.single.episodeId, 'hist-a-2');
    expect(played.single.sourceCode, 'lineA');
    expect(played.single.fromHistory, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('10. 单线路源触发清晰度探测并在选集行展示清晰度徽章且不展示多线路条', (
    tester,
  ) async {
    var probedCount = 0;
    LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) async {
      probedCount++;
      expect(provider, 'csp-single');
      expect(contentId, '808');
      expect(lines.keys.toSet(), {'秒播'});
      return const {
        '秒播': (height: 1080, declared: false, latencyMs: 65, failed: false),
      };
    };

    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '小苹果单线电影',
        sources: const [PlaySource(code: 'miaobo', title: '秒播', count: 1)],
        episodes: const [
          Episode(id: 'ep-tc-1', title: 'TC超清版', index: 1, flag: '秒播'),
        ],
      ),
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: const MediaItem(
            id: 'csp-single:808',
            provider: 'csp-single',
            title: '小苹果单线电影',
          ),
          preferProvider: 'csp-single',
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [],
          favoritesRunner: () async => const [],
          providerNameRunner: (id) async => '小苹果',
          searchRunner: (_, onEvent) async {
            onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
          },
          onPlayEpisode: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(probedCount, 1);
    expect(
      find.byKey(const ValueKey<String>('work-detail-lines-bar')),
      findsNothing,
    );
    final badge = find.byKey(
      const ValueKey<String>('work-detail-single-line-quality'),
    );
    expect(badge, findsOneWidget);
    expect(find.descendant(of: badge, matching: find.text('1080P')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('11. 单线路源探测失败时展示无效徽章', (tester) async {
    LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) async {
      expect(lines.keys.toSet(), {'miaobo'});
      return const {
        'miaobo': (height: 0, declared: false, latencyMs: 120, failed: true),
      };
    };

    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '失效单线片',
        sources: const [PlaySource(code: 'miaobo', title: '秒播', count: 1)],
      ),
      episodesRunner: (provider, id, code) async => const [
        Episode(id: 'ep-bad-1', title: 'TC超清版', index: 1),
      ],
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: const MediaItem(
            id: 'csp-single-bad:909',
            provider: 'csp-single-bad',
            title: '失效单线片',
          ),
          preferProvider: 'csp-single-bad',
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [],
          favoritesRunner: () async => const [],
          providerNameRunner: (id) async => '失效单线源',
          searchRunner: (_, onEvent) async {
            onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
          },
          onPlayEpisode: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('work-detail-lines-bar')),
      findsNothing,
    );
    final badge = find.byKey(
      const ValueKey<String>('work-detail-single-line-quality'),
    );
    expect(badge, findsOneWidget);
    expect(find.descendant(of: badge, matching: find.text('无效')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('12. 源级 4K 缓存不会跨影片误标当前卡片，未测出时展示条目原有备注', (
    tester,
  ) async {
    // 源 A 在电影 1（id=movie-1）测出 4K，并写入源级与条目级缓存
    SourceQualityCache.recordMeasuredHeight(
      'csp-pangniu',
      width: 3840,
      height: 2160,
    );
    EntryQualityCache.recordMeasured(
      'csp-pangniu',
      'movie-1',
      width: 3840,
      height: 2160,
    );

    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '哈尔的移动城堡',
        episodes: const [Episode(id: 'ep-1', title: '正片', index: 1, flag: 'hd')],
      ),
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: const MediaItem(
            id: 'csp-douban:howl',
            provider: 'csp-douban',
            title: '哈尔的移动城堡',
          ),
          initialHits: const [
            (
              provider: 'csp-pangniu',
              providerName: '胖妞影视',
              item: MediaItem(
                id: 'csp-pangniu:movie-2',
                title: '哈尔的移动城堡',
                note: 'HD中字',
              ),
            ),
          ],
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [],
          favoritesRunner: () async => const [],
          providerNameRunner: (id) async => '胖妞影视',
          onPlayEpisode: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    final card = find.byKey(
      const ValueKey<String>('work-detail-source-csp-pangniu'),
    );
    expect(card, findsOneWidget);
    // 电影 2 尚未实测，应展示条目原备注 HD中字，绝不误标为 4K
    expect(find.descendant(of: card, matching: find.text('HD中字')), findsOneWidget);
    expect(find.descendant(of: card, matching: find.text('4K')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('13. 进入详情页自动后台并发预探测非选中源，未手动点选时自动重排且不切换当前选中源，手动点选后冻结顺序', (
    tester,
  ) async {
    SourceAvailabilityStore.recordAll(const [
      SourceAvailabilityResult(
        id: 'src-first',
        name: '一号源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 30,
      ),
      SourceAvailabilityResult(
        id: 'src-second',
        name: '二号源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 60,
      ),
      SourceAvailabilityResult(
        id: 'src-third',
        name: '三号源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 90,
      ),
    ]);

    final probedProviders = <String>[];
    final secondCompleter = Completer<Map<String, LineQualityReading>>();
    final thirdCompleter = Completer<Map<String, LineQualityReading>>();

    LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) {
      probedProviders.add('$provider:$contentId');
      if (provider == 'src-first') {
        return Future.value(const {
          'main': (height: 720, declared: false, latencyMs: 40, failed: false),
        });
      }
      if (provider == 'src-second') {
        return secondCompleter.future;
      }
      if (provider == 'src-third') {
        return thirdCompleter.future;
      }
      return Future.value(const {});
    };

    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '星际穿越',
        episodes: [
          Episode(
            id: 'ep-$provider-1',
            title: provider == 'src-first' ? '一号源正片' : '其他源正片',
            index: 1,
            flag: 'main',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: const MediaItem(
            id: 'csp-douban:interstellar',
            provider: 'csp-douban',
            title: '星际穿越',
          ),
          initialHits: const [
            (
              provider: 'src-first',
              providerName: '一号源',
              item: MediaItem(id: 'src-first:1', title: '星际穿越', note: 'HD'),
            ),
            (
              provider: 'src-second',
              providerName: '二号源',
              item: MediaItem(id: 'src-second:2', title: '星际穿越', note: 'HD'),
            ),
            (
              provider: 'src-third',
              providerName: '三号源',
              item: MediaItem(id: 'src-third:3', title: '星际穿越', note: 'HD'),
            ),
          ],
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [],
          favoritesRunner: () async => const [],
          providerNameRunner: (id) async => id,
          onPlayEpisode: (_) {},
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // 自动预探测已覆盖非选中源 src-second 与 src-third
    expect(probedProviders, contains('src-second:2'));
    expect(probedProviders, contains('src-third:3'));

    double leftOf(String id) => tester
        .getTopLeft(find.byKey(ValueKey<String>('work-detail-source-$id')))
        .dx;

    // 初始顺序：src-first -> src-second -> src-third
    expect(leftOf('src-first'), lessThan(leftOf('src-second')));
    expect(leftOf('src-second'), lessThan(leftOf('src-third')));

    // 后台预探测完成：src-second 实测 4K，src-third 实测无效
    secondCompleter.complete(const {
      'main': (height: 2160, declared: false, latencyMs: 55, failed: false),
    });
    thirdCompleter.complete(const {
      'main': (height: 0, declared: false, latencyMs: 120, failed: true),
    });
    await tester.pumpAndSettle();

    // 原位刷新卡片徽章（720P / 4K / 无效）
    final firstCard = find.byKey(
      const ValueKey<String>('work-detail-source-src-first'),
    );
    final secondCard = find.byKey(
      const ValueKey<String>('work-detail-source-src-second'),
    );
    final thirdCard = find.byKey(
      const ValueKey<String>('work-detail-source-src-third'),
    );
    expect(
      find.descendant(of: firstCard, matching: find.text('720P · 30ms')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: secondCard, matching: find.text('4K · 60ms')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: thirdCard, matching: find.text('无效')),
      findsOneWidget,
    );

    // 用户尚未手动选源，预探测完成后自动按实测画质重排：src-second(4K) > src-first(720P) > src-third(无效)
    expect(leftOf('src-second'), lessThan(leftOf('src-first')));
    expect(leftOf('src-first'), lessThan(leftOf('src-third')));
    // 自动重排不打断当前正在浏览的选集详情（仍停留在 src-first）
    expect(find.text('一号源正片'), findsOneWidget);
    final resortBtn = find.byKey(const Key('work-detail-resort-by-quality'));
    expect(resortBtn, findsNothing);

    // 用户主动点选 src-first 后，顺序冻结
    await tester.tap(firstCard);
    await tester.pumpAndSettle();
    expect(leftOf('src-second'), lessThan(leftOf('src-first')));
    expect(leftOf('src-first'), lessThan(leftOf('src-third')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('14. 源 A 在电影 1 实测 4K 后不跨影片串味，电影 2 实测 720P 优先于未实测的 4K 备注源，双方实测后按 4K > 720P 排序', (
    tester,
  ) async {
    SourceAvailabilityStore.recordAll(const [
      SourceAvailabilityResult(
        id: 'csp-pangniu',
        name: '胖妞 · 蓝光秒播',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 20,
      ),
      SourceAvailabilityResult(
        id: 'csp-duoduo',
        name: '多多 · 4K臻享',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 70,
      ),
    ]);

    // 胖妞在电影 1 实测过 4K，但在电影 2 实测只有 720P
    SourceQualityCache.recordMeasuredHeight(
      'csp-pangniu',
      width: 3840,
      height: 2160,
    );
    EntryQualityCache.recordMeasured(
      'csp-pangniu',
      'coco-old',
      width: 3840,
      height: 2160,
    );
    EntryQualityCache.recordMeasured(
      'csp-pangniu',
      'coco-2',
      width: 1280,
      height: 720,
    );

    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '寻梦环游记',
        episodes: const [Episode(id: 'ep-1', title: '正片', index: 1, flag: 'hd')],
      ),
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: const MediaItem(
            id: 'csp-pangniu:coco-2',
            provider: 'csp-pangniu',
            title: '寻梦环游记',
            note: 'HD中字',
          ),
          preferProvider: 'csp-pangniu',
          preferProviderName: '胖妞 · 蓝光秒播',
          initialHits: const [
            (
              provider: 'csp-pangniu',
              providerName: '胖妞 · 蓝光秒播',
              item: MediaItem(
                id: 'csp-pangniu:coco-2',
                title: '寻梦环游记',
                note: 'HD中字',
              ),
            ),
            (
              provider: 'csp-duoduo',
              providerName: '多多 · 4K臻享',
              item: MediaItem(
                id: 'csp-duoduo:coco-4k',
                title: '寻梦环游记',
                note: '4K蓝光原盘',
              ),
            ),
          ],
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [],
          favoritesRunner: () async => const [],
          providerNameRunner: (id) async => switch (id) {
            'csp-pangniu' => '胖妞 · 蓝光秒播',
            'csp-duoduo' => '多多 · 4K臻享',
            _ => id,
          },
          onPlayEpisode: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    double leftOf(String id) => tester
        .getTopLeft(find.byKey(ValueKey<String>('work-detail-source-$id')))
        .dx;

    // 胖妞在电影 2 已有实测 720P，多多仅备注 4K 未实测 -> 胖妞优先
    expect(leftOf('csp-pangniu'), lessThan(leftOf('csp-duoduo')));

    // 当多多也在电影 2 实测出 4K 后（且用户未手动点选冻结）自动重排到胖妞之前
    EntryQualityCache.recordMeasured(
      'csp-duoduo',
      'coco-4k',
      width: 3840,
      height: 2160,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('work-detail-refresh')),
    );
    await tester.pumpAndSettle();
    expect(leftOf('csp-duoduo'), lessThan(leftOf('csp-pangniu')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('15. 单线路包含多集（原版/中文/正片）时第 1 集探测失败不标无效且不写入条目无效缓存', (
    tester,
  ) async {
    LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) async {
      return const {
        'miaobo': (height: 0, declared: false, latencyMs: 120, failed: true),
      };
    };

    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '寻梦环游记',
        sources: const [PlaySource(code: 'miaobo', title: '秒播', count: 3)],
      ),
      episodesRunner: (provider, id, code) async => const [
        Episode(id: 'ep-orig', title: '原版', index: 1),
        Episode(id: 'ep-cn', title: '中文', index: 2),
        Episode(id: 'ep-main', title: '正片', index: 3),
      ],
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: const MediaItem(
            id: 'csp-multi-ver:707',
            provider: 'csp-multi-ver',
            title: '寻梦环游记',
          ),
          preferProvider: 'csp-multi-ver',
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [],
          favoritesRunner: () async => const [],
          providerNameRunner: (id) async => '多版本单线源',
          searchRunner: (_, onEvent) async {
            onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
          },
          onPlayEpisode: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('共 3 集'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('work-detail-single-line-quality')),
      findsNothing,
    );
    expect(find.text('无效'), findsNothing);
    expect(EntryQualityCache.recordOf('csp-multi-ver', '707'), isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    '16. 详情保留用户自定义线路和剧集标识，切换单线路后清除原线路栏',
    (tester) async {
      final resolver = DoubanAutoPlayResolver(
        detailRunner: (provider, id) async {
          if (provider == 'src-multiple') {
            return MediaDetail(
              id: '$provider:$id',
              title: '黑神话',
              sources: const [
                PlaySource(code: 'line_q', title: '自定义线路一', count: 2),
                PlaySource(code: 'line_b', title: '自定义线路二', count: 1),
                PlaySource(code: 'line_a', title: '自定义线路三', count: 1),
              ],
              episodes: const [
                Episode(
                  id: 'q1',
                  title: '第1集 4K',
                  index: 1,
                  flag: 'line_q',
                ),
                Episode(
                  id: 'q2',
                  title: '第2集 4K',
                  index: 2,
                  flag: 'line_q',
                ),
                Episode(
                  id: 'b1',
                  title: '第1集 蓝光',
                  index: 1,
                  flag: 'line_b',
                ),
                Episode(
                  id: 'a1',
                  title: '第1集 原画',
                  index: 1,
                  flag: 'line_a',
                ),
              ],
            );
          }
          return MediaDetail(
            id: '$provider:$id',
            title: '黑神话',
            episodes: const [
              Episode(
                id: 'u1',
                title: '第1集',
                index: 1,
              ),
              Episode(
                id: 'u2',
                title: '第2集',
                index: 2,
              ),
            ],
          );
        },
      );

      await tester.pumpWidget(
        _host(
          WorkSourceDetailPage(
            item: const MediaItem(
              id: 'src-multiple:100',
              provider: 'src-multiple',
              title: '黑神话',
            ),
            preferProvider: 'src-multiple',
            preferProviderName: '多线路源',
            initialHits: const [
              (
                provider: 'src-multiple',
                providerName: '多线路源',
                item: MediaItem(id: 'src-multiple:100', title: '黑神话'),
              ),
              (
                provider: 'src-single',
                providerName: '单线路源',
                item: MediaItem(id: 'src-single:200', title: '黑神话'),
              ),
            ],
            resolver: resolver,
            historyRunner: ({limit = 100}) async => const [],
            favoritesRunner: () async => const [],
            providerNameRunner: (id) async => switch (id) {
              'src-multiple' => '多线路源',
              'src-single' => '单线路源',
              _ => id,
            },
            onPlayEpisode: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('work-detail-lines-bar')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-detail-ep-q1')), findsOneWidget);
      for (final code in ['line_q', 'line_b', 'line_a']) {
        expect(find.byKey(ValueKey('work-detail-line-src:$code')), findsOneWidget);
      }
      await tester.tap(find.byKey(const ValueKey('work-detail-source-src-single')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('work-detail-lines-bar')), findsNothing);
      expect(find.byKey(const ValueKey('work-detail-ep-u1')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('17. 实测 720P 直连源排在名称含 4K 的未实测源和备注 4K 源之前，且 isPreferred 无实测不再硬抬档', (
    tester,
  ) async {
    SourceAvailabilityStore.recordAll(const [
      SourceAvailabilityResult(
        id: 'csp-pref-unmeasured',
        name: '入口推荐 4K 蓝光源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 20,
      ),
      SourceAvailabilityResult(
        id: 'src-note-4k',
        name: '备注画质源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 25,
      ),
      SourceAvailabilityResult(
        id: 'csp-name-4k',
        name: '蜗牛 4K 蓝光原盘',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 30,
      ),
      SourceAvailabilityResult(
        id: 'csp-note-1080',
        name: '普通线路A',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 40,
      ),
      SourceAvailabilityResult(
        id: 'csp-measured-720',
        name: '普通直连源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 120,
      ),
    ]);

    EntryQualityCache.recordMeasured(
      'csp-measured-720',
      'm-720',
      width: 1280,
      height: 720,
      latencyMs: 120,
    );

    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '沙丘',
        episodes: [
          Episode(
            id: 'ep-$provider-1',
            title: provider == 'csp-pref-unmeasured' ? '入口源剧集' : '其他源剧集',
            index: 1,
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: const MediaItem(
            id: 'csp-pref-unmeasured:m-pref',
            provider: 'csp-pref-unmeasured',
            title: '沙丘',
          ),
          preferProvider: 'csp-pref-unmeasured',
          preferProviderName: '入口推荐 4K 蓝光源',
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [],
          favoritesRunner: () async => const [],
          providerNameRunner: (id) async => switch (id) {
            'csp-pref-unmeasured' => '入口推荐 4K 蓝光源',
            'src-note-4k' => '备注画质源',
            'csp-name-4k' => '蜗牛 4K 蓝光原盘',
            'csp-note-1080' => '普通线路A',
            'csp-measured-720' => '普通直连源',
            _ => id,
          },
          searchRunner: (keyword, onEvent) async {
            onEvent(
              const SearchStreamEvent(
                kind: SearchEventKind.hit,
                provider: 'src-note-4k',
                providerName: '备注画质源',
                items: [
                  MediaItem(id: 'src-note-4k:m-hint', title: '沙丘', note: '4K'),
                ],
              ),
            );
            onEvent(
              const SearchStreamEvent(
                kind: SearchEventKind.hit,
                provider: 'csp-name-4k',
                providerName: '蜗牛 4K 蓝光原盘',
                items: [
                  MediaItem(id: 'csp-name-4k:m-name', title: '沙丘'),
                ],
              ),
            );
            onEvent(
              const SearchStreamEvent(
                kind: SearchEventKind.hit,
                provider: 'csp-note-1080',
                providerName: '普通线路A',
                items: [
                  MediaItem(
                    id: 'csp-note-1080:m-note',
                    title: '沙丘',
                    note: '1080P',
                  ),
                ],
              ),
            );
            onEvent(
              const SearchStreamEvent(
                kind: SearchEventKind.hit,
                provider: 'csp-measured-720',
                providerName: '普通直连源',
                items: [
                  MediaItem(id: 'csp-measured-720:m-720', title: '沙丘'),
                ],
              ),
            );
            onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
          },
          onPlayEpisode: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    double leftOf(String id) => tester
        .getTopLeft(find.byKey(ValueKey<String>('work-detail-source-$id')))
        .dx;

    // 实测优先，未实测时比较条目画质提示，不按来源名称推断。
    expect(leftOf('csp-measured-720'), lessThan(leftOf('src-note-4k')));
    expect(leftOf('src-note-4k'), lessThan(leftOf('csp-note-1080')));
    expect(leftOf('csp-note-1080'), lessThan(leftOf('csp-pref-unmeasured')));
    expect(leftOf('csp-pref-unmeasured'), lessThan(leftOf('csp-name-4k')));

    // 默认选中态仍停留在入口指定的 preferProvider（不丢选中态）
    expect(find.text('入口源剧集'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('18. 搜索结束后不自动冻结，用户手动点选源后才冻结，后续预探测不改变卡片顺序', (
    tester,
  ) async {
    SourceAvailabilityStore.recordAll(const [
      SourceAvailabilityResult(
        id: 'src-a',
        name: '甲源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 30,
      ),
      SourceAvailabilityResult(
        id: 'src-b',
        name: '乙源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 60,
      ),
    ]);

    final probeB = Completer<Map<String, LineQualityReading>>();
    LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) {
      if (provider == 'src-a') {
        return Future.value(const {
          'main': (height: 720, declared: false, latencyMs: 30, failed: false),
        });
      }
      if (provider == 'src-b') {
        return probeB.future;
      }
      return Future.value(const {});
    };

    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '盗梦空间',
        episodes: [
          Episode(
            id: 'ep-$provider-1',
            title: provider == 'src-a' ? '甲正片' : '乙正片',
            index: 1,
            flag: 'main',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: const MediaItem(
            id: 'csp-douban:inception',
            provider: 'csp-douban',
            title: '盗梦空间',
          ),
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [],
          favoritesRunner: () async => const [],
          providerNameRunner: (id) async => id == 'src-a' ? '甲源' : '乙源',
          searchRunner: (keyword, onEvent) async {
            onEvent(
              const SearchStreamEvent(
                kind: SearchEventKind.hit,
                provider: 'src-a',
                providerName: '甲源',
                items: [MediaItem(id: 'src-a:1', title: '盗梦空间')],
              ),
            );
            onEvent(
              const SearchStreamEvent(
                kind: SearchEventKind.hit,
                provider: 'src-b',
                providerName: '乙源',
                items: [MediaItem(id: 'src-b:2', title: '盗梦空间')],
              ),
            );
            onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
          },
          onPlayEpisode: (_) {},
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    double leftOf(String id) => tester
        .getTopLeft(find.byKey(ValueKey<String>('work-detail-source-$id')))
        .dx;

    expect(leftOf('src-a'), lessThan(leftOf('src-b')));

    // 用户在 src-b 探测完成前主动点选 src-b -> 冻结当前顺序（src-a 在前，src-b 在后）
    await tester.tap(
      find.byKey(const ValueKey<String>('work-detail-source-src-b')),
    );
    await tester.pump();
    expect(find.text('乙正片'), findsOneWidget);

    // src-b 探测返回 4K，因用户已手动点选冻结，列表不自动跳动，改为出现「按画质排序」按钮
    probeB.complete(const {
      'main': (height: 2160, declared: false, latencyMs: 50, failed: false),
    });
    await tester.pumpAndSettle();

    expect(leftOf('src-a'), lessThan(leftOf('src-b')));
    final resortBtn = find.byKey(const Key('work-detail-resort-by-quality'));
    expect(resortBtn, findsOneWidget);

    // 点击「按画质排序」后重排且仍保持用户选中的乙正片
    await tester.tap(resortBtn);
    await tester.pumpAndSettle();
    expect(leftOf('src-b'), lessThan(leftOf('src-a')));
    expect(find.text('乙正片'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('19. 预探测覆盖上限提升至 48 且外层超时大于 6s（使用 7s）', (tester) async {
    final probedProviders = <String>[];
    Duration? capturedTimeout;
    LineQualityBuilder.debugProbeRunner =
        (provider, mediaId, lineCandidates, {timeout = const Duration(seconds: 7)}) async {
          probedProviders.add(provider);
          capturedTimeout ??= timeout;
          return const {
            'main': (height: 1080, declared: false, latencyMs: 40, failed: false),
          };
        };
    addTearDown(() => LineQualityBuilder.debugProbeRunner = null);

    final initialHits = <({String provider, String providerName, MediaItem item})>[
      for (var i = 0; i < 52; i++)
        (
          provider: 'src-cap-$i',
          providerName: '直连源 $i',
          item: MediaItem(id: 'src-cap-$i:vid', title: '沙丘'),
        ),
    ];
    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '沙丘',
        episodes: [
          Episode(
            id: 'ep-$provider',
            title: '正片',
            index: 1,
            flag: 'main',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      _host(
        WorkSourceDetailPage(
          item: const MediaItem(
            id: 'csp-douban:dune',
            provider: 'csp-douban',
            title: '沙丘',
          ),
          initialHits: initialHits,
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [],
          favoritesRunner: () async => const [],
          providerNameRunner: (id) async => id,
          onPlayEpisode: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(probedProviders.length, 48);
    expect(capturedTimeout, const Duration(seconds: 7));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    '20. 偏好锁定选中 720P 线路时，实测出 4K 后内部线路把 4K 排到最前且选中项不乱跳；本页手动冻结后点按「按画质排序」同步更新内外顺序',
    (tester) async {
      // (A) 模拟上次选中了 720P 线路，且持久化了探测前的旧线路顺序（720P/1080P 在 4K 前面）
      UiPrefs.setWorkSourcePref(
        '流浪地球3',
        provider: 'src-a',
        mediaId: '100',
        lineCode: 'line_720',
      );
      UiPrefs.rememberPlaybackOrder('lines:src-a|100', [
        'line_720',
        'line_1080',
        'line_4k',
      ]);

      final probeA = Completer<Map<String, LineQualityReading>>();
      final probeB = Completer<Map<String, LineQualityReading>>();

      LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) {
        if (provider == 'src-a') return probeA.future;
        if (provider == 'src-b') return probeB.future;
        return Future.value(const {});
      };

      final played = <DoubanAutoPlayMatch>[];
      final resolver = DoubanAutoPlayResolver(
        detailRunner: (provider, id) async {
          if (provider == 'src-a') {
            return MediaDetail(
              id: '$provider:$id',
              title: '流浪地球3',
              sources: const [
                PlaySource(code: 'line_720', title: '超级无敌4k', count: 1),
                PlaySource(code: 'line_1080', title: '独家4k', count: 1),
                PlaySource(code: 'line_4k', title: '真蓝光4K', count: 1),
              ],
              episodes: const [
                Episode(id: 'a-720', title: '正片', index: 1, flag: 'line_720'),
                Episode(id: 'a-1080', title: '正片', index: 1, flag: 'line_1080'),
                Episode(id: 'a-4k', title: '正片', index: 1, flag: 'line_4k'),
              ],
            );
          }
          return MediaDetail(
            id: '$provider:$id',
            title: '流浪地球3',
            sources: const [
              PlaySource(code: 'b_720', title: '普通线路', count: 1),
              PlaySource(code: 'b_4k', title: '极速4K', count: 1),
            ],
            episodes: const [
              Episode(id: 'b-720', title: '乙正片', index: 1, flag: 'b_720'),
              Episode(id: 'b-4k', title: '乙正片', index: 1, flag: 'b_4k'),
            ],
          );
        },
      );

      const hits = <SearchHit>[
        (
          provider: 'src-a',
          providerName: '甲源',
          item: MediaItem(id: 'src-a:100', title: '流浪地球3'),
        ),
        (
          provider: 'src-b',
          providerName: '乙源',
          item: MediaItem(id: 'src-b:200', title: '流浪地球3'),
        ),
      ];

      await tester.pumpWidget(
        _host(
          WorkSourceDetailPage(
            item: const MediaItem(
              id: 'csp-douban:earth3',
              provider: 'csp-douban',
              title: '流浪地球3',
            ),
            initialHits: hits,
            resolver: resolver,
            historyRunner: ({limit = 100}) async => const [],
            favoritesRunner: () async => const [],
            providerNameRunner: (id) async => id == 'src-a' ? '甲源' : '乙源',
            onPlayEpisode: played.add,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      double lineLeft(String code) => tester
          .getTopLeft(find.byKey(ValueKey<String>('work-detail-line-src:$code')))
          .dx;
      double sourceLeft(String id) => tester
          .getTopLeft(find.byKey(ValueKey<String>('work-detail-source-$id')))
          .dx;

      // 探测完成前，遵循旧顺序 line_720 < line_1080 < line_4k
      expect(lineLeft('line_720'), lessThan(lineLeft('line_1080')));
      expect(lineLeft('line_1080'), lessThan(lineLeft('line_4k')));

      // 实测结果回来：真蓝光4K=4K、独家4k=1080P、超级无敌4k=720P
      probeA.complete(const {
        'line_720': (height: 720, declared: false, latencyMs: 50, failed: false),
        'line_1080': (height: 1080, declared: false, latencyMs: 70, failed: false),
        'line_4k': (height: 2160, declared: false, latencyMs: 90, failed: false),
      });
      await tester.pumpAndSettle();

      // 展示顺序自动按清晰度重排：4K > 1080P > 720P
      expect(lineLeft('line_4k'), lessThan(lineLeft('line_1080')));
      expect(lineLeft('line_1080'), lessThan(lineLeft('line_720')));
      expect(
        UiPrefs.playbackOrder('lines:src-a|100', ['line_720', 'line_1080', 'line_4k']),
        ['line_4k', 'line_1080', 'line_720'],
      );

      // 当前选中项仍保持偏好记忆的 720P 线路（点击立即播放命中 a-720）
      await tester.tap(
        find.byKey(const ValueKey<String>('work-detail-primary-play')),
      );
      await tester.pumpAndSettle();
      expect(played.length, 1);
      expect(played.single.episodeId, 'a-720');
      expect(played.single.sourceCode, 'line_720');

      // (B) 切换到乙源并在探测返回前手动点选 b_720（本页会话冻结内层线路顺序，且外层 src-a 在 src-b 之前）
      await tester.tap(
        find.byKey(const ValueKey<String>('work-detail-source-src-b')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(
        find.byKey(const ValueKey<String>('work-detail-line-src:b_720')),
      );
      await tester.pump();

      expect(lineLeft('b_720'), lessThan(lineLeft('b_4k')));
      expect(sourceLeft('src-a'), lessThan(sourceLeft('src-b')));

      // 乙源探测完成：b_4k 实测 4K 且延迟更低（30ms < 90ms），内外均存在更优画质顺序
      probeB.complete(const {
        'b_720': (height: 720, declared: false, latencyMs: 80, failed: false),
        'b_4k': (height: 2160, declared: false, latencyMs: 30, failed: false),
      });
      await tester.pumpAndSettle();

      // 因本页手动点选冻结，当前按钮不自动跳动，顶部出现「按画质排序」按钮
      expect(lineLeft('b_720'), lessThan(lineLeft('b_4k')));
      expect(sourceLeft('src-a'), lessThan(sourceLeft('src-b')));
      final resortBtn = find.byKey(const Key('work-detail-resort-by-quality'));
      expect(resortBtn, findsOneWidget);

      // 点击「按画质排序」后，同步重排外层播放源与内部线路，且选中线路仍保持 b_720
      await tester.tap(resortBtn);
      await tester.pumpAndSettle();

      expect(sourceLeft('src-b'), lessThan(sourceLeft('src-a')));
      expect(lineLeft('b_4k'), lessThan(lineLeft('b_720')));
      expect(
        UiPrefs.playbackOrder('lines:src-b|200', ['b_720', 'b_4k']),
        ['b_4k', 'b_720'],
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('work-detail-primary-play')),
      );
      await tester.pumpAndSettle();
      expect(played.length, 2);
      expect(played.last.episodeId, 'b-720');
      expect(played.last.sourceCode, 'b_720');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '跨源已有观看记录时，首次切入多线路新源仍自动选中最高画质（4K）且覆盖目标集的线路',
    (tester) async {
      final played = <DoubanAutoPlayMatch>[];
      final probeB = Completer<Map<String, LineQualityReading>>();

      LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) async {
        if (provider == 'src-a') {
          return const {
            'a_1080': (height: 1080, declared: false, latencyMs: 50, failed: false),
          };
        }
        return probeB.future;
      };

      final resolver = DoubanAutoPlayResolver(
        detailRunner: (provider, id) async {
          if (provider == 'src-a') {
            return const MediaDetail(
              id: 'src-a:100',
              title: '星际远航',
              sources: [
                PlaySource(code: 'a_1080', title: '普通线路', count: 2),
              ],
              episodes: [
                Episode(id: 'a-ep-1', title: '第1集', index: 1, flag: 'a_1080'),
                Episode(id: 'a-ep-2', title: '第2集', index: 2, flag: 'a_1080'),
              ],
            );
          }
          return const MediaDetail(
            id: 'src-b:200',
            title: '星际远航',
            sources: [
              PlaySource(code: 'b_720', title: '普通线路', count: 2),
              PlaySource(code: 'b_4k', title: '蓝光4K', count: 2),
            ],
            episodes: [
              Episode(id: 'b-720-1', title: '第1集', index: 1, flag: 'b_720'),
              Episode(id: 'b-720-2', title: '第2集', index: 2, flag: 'b_720'),
              Episode(id: 'b-4k-1', title: '第1集', index: 1, flag: 'b_4k'),
              Episode(id: 'b-4k-2', title: '第2集', index: 2, flag: 'b_4k'),
            ],
          );
        },
      );

      const hits = <SearchHit>[
        (
          provider: 'src-a',
          providerName: '甲源',
          item: MediaItem(id: 'src-a:100', title: '星际远航'),
        ),
        (
          provider: 'src-b',
          providerName: '乙源',
          item: MediaItem(id: 'src-b:200', title: '星际远航'),
        ),
      ];

      await tester.pumpWidget(
        _host(
          WorkSourceDetailPage(
            item: const MediaItem(
              id: 'csp-douban:voyage',
              provider: 'csp-douban',
              title: '星际远航',
            ),
            initialHits: hits,
            resolver: resolver,
            historyRunner: ({limit = 100}) async => const [
              HistoryEntry(
                key: 'src-a:100',
                provider: 'src-a',
                nativeId: '100',
                title: '星际远航',
                episodeTitle: '第2集',
                position: 300,
                duration: 2400,
                watchedAt: 1700000000,
              ),
            ],
            progressRunner: (provider, id) async => provider == 'src-a'
                ? const Progress(
                    key: 'src-a:100:a-ep-2',
                    provider: 'src-a',
                    nativeId: '100',
                    title: '星际远航',
                    episodeId: 'a-ep-2',
                    episodeTitle: '第2集',
                    position: 300,
                    duration: 2400,
                  )
                : null,
            favoritesRunner: () async => const [],
            providerNameRunner: (id) async => id == 'src-a' ? '甲源' : '乙源',
            onPlayEpisode: played.add,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      // 用户首次切到多线路新源 src-b
      await tester.tap(
        find.byKey(const ValueKey<String>('work-detail-source-src-b')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      // 实测返回：b_4k 为 4K、b_720 为 720P
      probeB.complete(const {
        'b_720': (height: 720, declared: false, latencyMs: 40, failed: false),
        'b_4k': (height: 2160, declared: false, latencyMs: 70, failed: false),
      });
      await tester.pumpAndSettle();

      // 应自动选中 4K 线路并定位到第2集，且记录 EntryQualityCache.bestLineCode
      expect(EntryQualityCache.recordOf('src-b', '200')?.bestLineCode, 'b_4k');
      await tester.tap(
        find.byKey(const ValueKey<String>('work-detail-primary-play')),
      );
      await tester.pumpAndSettle();
      expect(played.length, 1);
      expect(played.single.sourceCode, 'b_4k');
      expect(played.single.episodeId, 'b-4k-2');
      expect(tester.takeException(), isNull);
    },
  );
}

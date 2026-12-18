import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide Page;
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/douban_autoplay_resolver.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/home_mode.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/home_page.dart';
import 'package:sourin_spike/ui/tv/tv_empty_source_guide.dart';
import 'package:sourin_spike/ui/tv/tv_focus_surface.dart';
import 'package:sourin_spike/ui/widgets/home_cinema_view.dart';
import 'package:sourin_spike/ui/widgets/line_quality_builder.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/my_shelf.dart';
import 'package:sourin_spike/ui/widgets/qr_view.dart';
import 'package:sourin_spike/ui/widgets/work_source_detail_page.dart';

const String _kQrSvgFixture =
    '<svg viewBox="0 0 21 21"><rect width="21" height="21" fill="#ffffff"/>'
    '<path fill="#0b0d12" d="M0 0h1v1H0V0M2 0h1v1H2V0M4 2h1v1H4V2"/></svg>';

const _tvSources = <ProviderManifest>[
  ProviderManifest(
    id: 'douban',
    name: '豆瓣推荐',
    capabilities: Capabilities(catalogOnly: true),
  ),
  ProviderManifest(
    id: 'srca',
    name: '星辰影视',
    capabilities: Capabilities(vod: true),
  ),
];

const _secMovies = Section(
  id: 'hot-movies',
  title: '热门电影',
  source: SectionSource(type: 'rank', rankId: 'movie_hot'),
);

const _secSeries = Section(
  id: 'hot-series',
  title: '热播剧集',
  source: SectionSource(type: 'category', categoryId: 'series'),
);

const _tvGroups = <ProviderGroup>[
  ProviderGroup(
    provider: 'douban',
    providerName: '豆瓣推荐',
    sections: [_secMovies, _secSeries],
  ),
];

const _movieA = MediaItem(
  id: 'douban:1001',
  title: '星际穿越',
  year: '2014',
  note: '9.4 分',
  category: '科幻',
  badges: ['9.4 分', '4K HDR'],
);

const _movieB = MediaItem(
  id: 'douban:1002',
  title: '盗梦空间',
  year: '2010',
  note: '9.3 分',
  category: '悬疑',
  badges: ['9.3 分', '杜比视界'],
);

const _seriesA = MediaItem(
  id: 'douban:2001',
  title: '漫长的季节',
  year: '2023',
  note: '全 12 集',
  category: '悬疑',
  badges: ['9.4 分'],
);

Widget _host(
  Widget child, {
  Brightness brightness = Brightness.dark,
  Size size = const Size(1280, 720),
}) {
  final theme = AppTheme.themeFor(brightness);
  return MediaQuery(
    data: MediaQueryData(size: size),
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      builder: (_, body) =>
          AppThemeHost(data: theme, child: body ?? const SizedBox()),
      home: Scaffold(body: child),
    ),
  );
}

Future<void> _pumpSteps(WidgetTester tester, {int steps = 8}) async {
  for (var i = 0; i < steps; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

FocusNode _focusNodeOfSurface(WidgetTester tester, Finder surfaceFinder) {
  final target = find.descendant(
    of: surfaceFinder,
    matching: find.byType(AnimatedContainer),
  );
  return Focus.of(tester.element(target.first));
}

void main() {
  setUp(() {
    Device.overrideKind(DeviceKind.tv);
    WorkCoverCache.debugClear();
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    SourceQualityCache.debugReset();
    EntryQualityCache.debugReset();
    DoubanAutoPlayResolver.debugResetRunners();
    WorkSourceDetailPage.debugResetRunners();
    LineQualityBuilder.debugProbeRunner = null;
    LineQualityBuilder.debugClearCache();
    UiPrefs.debugResetForTest();
    HomeModeStore.resetForTest();
    homeListCache.clear();
  });

  tearDown(() {
    Device.overrideKind(null);
    WorkCoverCache.debugClear();
    LineQualityBuilder.debugProbeRunner = null;
    LineQualityBuilder.debugClearCache();
    WorkSourceDetailPage.debugResetRunners();
    DoubanAutoPlayResolver.debugResetRunners();
    EntryQualityCache.debugReset();
    SourceQualityCache.debugReset();
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    SourinApi.debugSetHomeFetcher(null);
    SourinApi.debugSetListFetchers();
    SourinCore.debugCallAsyncTransport = null;
    debugShelfLoadOverride = null;
    homeListCache.clear();
    HomeModeStore.resetForTest();
    UiPrefs.debugResetForTest();
  });

  group('TV 影院首页焦点联动、操作按钮与默认模式', () {
    testWidgets(
      'TV 模式下海报焦点停留 350ms 联动更新顶部预览，未满 350ms 离焦不误更新，且焦点环与 Hero 按钮可用',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1920, 1080);
        addTearDown(tester.view.reset);

        final itemsByKey = <String, List<MediaItem>>{
          'douban::hot-movies': const [_movieA, _movieB],
          'douban::hot-series': const [_seriesA],
        };
        final played = <MediaItem>[];
        final openedDetail = <MediaItem>[];
        final switchedSources = <String>[];

        await tester.pumpWidget(
          _host(
            HomeCinemaView(
              enabledSources: _tvSources,
              currentSource: 'douban',
              groups: _tvGroups,
              itemsOf: (p, s) => itemsByKey['$p::$s'] ?? const <MediaItem>[],
              isSectionLoading: (_, __) => false,
              onSelectSource: switchedSources.add,
              onRefresh: () async {},
              onPickSourceAndPlay: played.add,
              onOpenHeroDetail: openedDetail.add,
              autoRotateInterval: Duration.zero,
              random: math.Random(1),
              isTv: true,
            ),
            size: const Size(1920, 1080),
          ),
        );
        await tester.pumpAndSettle();

        final heroFinder = find.byKey(const ValueKey('home-cinema-hero'));
        expect(heroFinder, findsOneWidget);

        // Hero 主操作按钮均存在并可遥控聚焦确认
        final playBtnFinder = find.byKey(
          const ValueKey<String>('home-cinema-tv-hero-play'),
        );
        final detailBtnFinder = find.byKey(
          const ValueKey<String>('home-cinema-tv-hero-detail'),
        );
        final switchBtnFinder = find.byKey(
          const ValueKey<String>('home-cinema-tv-hero-switch-source'),
        );
        expect(playBtnFinder, findsOneWidget);
        expect(detailBtnFinder, findsOneWidget);
        expect(switchBtnFinder, findsOneWidget);

        // 分类栏与刷新按钮在 TV 模式下包裹 TvFocusSurface
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('home-cinema-cat-__all__')),
            matching: find.byType(TvFocusSurface),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('home-cinema-refresh')),
            matching: find.byType(TvFocusSurface),
          ),
          findsOneWidget,
        );

        // 找出当前 Hero 展示的作品，并选择另一张不同海报做焦点防抖验证
        final initialHeroTitle =
            [_movieA.title, _movieB.title, _seriesA.title].firstWhere(
          (title) => find
              .descendant(of: heroFinder, matching: find.text(title))
              .evaluate()
              .isNotEmpty,
        );
        final otherMovie = initialHeroTitle == _movieA.title ? _movieB : _movieA;
        final otherPosterFinder = find.byKey(
          ValueKey('home-cinema-poster-hot-movies-${otherMovie.id}'),
        );
        expect(otherPosterFinder, findsOneWidget);

        final otherSurface = find.descendant(
          of: otherPosterFinder,
          matching: find.byType(TvFocusSurface),
        );
        expect(otherSurface, findsOneWidget);

        // 获取海报卡对应的 Focus 节点，验证未满 350ms 离焦不会误更新 Hero
        final posterFocusNode = _focusNodeOfSurface(tester, otherSurface);
        expect(posterFocusNode.canRequestFocus, isTrue);

        posterFocusNode.requestFocus();
        await tester.pump(const Duration(milliseconds: 200));

        // 200ms 时尚未达到 350ms 阈值，Hero 保持原标题
        expect(
          find.descendant(of: heroFinder, matching: find.text(initialHeroTitle)),
          findsOneWidget,
        );
        // 离开焦点并再等待 300ms：计时器已取消，不得误切换为 otherMovie
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pump(const Duration(milliseconds: 300));
        expect(
          find.descendant(of: heroFinder, matching: find.text(initialHeroTitle)),
          findsOneWidget,
        );

        // 再次聚焦并停留超过 350ms：Hero 平滑切换为聚焦海报的预览
        posterFocusNode.requestFocus();
        await tester.pump(const Duration(milliseconds: 360));
        await tester.pumpAndSettle();

        expect(
          find.descendant(of: heroFinder, matching: find.text(otherMovie.title)),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: heroFinder,
            matching: find.text('聚焦预览 · 热门电影'),
          ),
          findsOneWidget,
        );

        // 验证 TV 焦点环在聚焦海报时已渲染非透明边框
        final animatedContainer = tester.widget<AnimatedContainer>(
          find.descendant(
            of: otherSurface,
            matching: find.byType(AnimatedContainer),
          ),
        );
        final fg = animatedContainer.foregroundDecoration! as BoxDecoration;
        final border = fg.border! as Border;
        expect(border.top.color.a, greaterThan(0));

        // 验证 Hero 主按钮的键盘 Enter 激活
        await tester.ensureVisible(playBtnFinder);
        await tester.pumpAndSettle();
        _focusNodeOfSurface(tester, playBtnFinder).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(played.length, 1);
        expect(played.single.id, otherMovie.id);

        _focusNodeOfSurface(tester, detailBtnFinder).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await tester.pump();
        expect(openedDetail.length, 1);
        expect(openedDetail.single.id, otherMovie.id);

        _focusNodeOfSurface(tester, switchBtnFinder).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(switchedSources, ['srca']);
      },
    );

    testWidgets(
      'TV 模式下向下滚动越过 Hero 后聚焦海报停留 350ms 展示顶部预览条且不抢回滚动位置',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 720);
        addTearDown(tester.view.reset);

        final controller = ScrollController();
        addTearDown(controller.dispose);
        final itemsByKey = <String, List<MediaItem>>{
          'douban::hot-movies': const [_movieA, _movieB],
          'douban::hot-series': const [_seriesA],
        };

        await tester.pumpWidget(
          _host(
            HomeCinemaView(
              enabledSources: _tvSources,
              currentSource: 'douban',
              groups: _tvGroups,
              itemsOf: (p, s) => itemsByKey['$p::$s'] ?? const <MediaItem>[],
              isSectionLoading: (_, __) => false,
              onRefresh: () async {},
              onPickSourceAndPlay: (_) {},
              autoRotateInterval: Duration.zero,
              random: math.Random(1),
              isTv: true,
              scrollController: controller,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 向下滚动越过 Hero 舞台（不回弹到顶）
        controller.jumpTo(320);
        await tester.pumpAndSettle();
        final scrollBefore = controller.offset;
        expect(scrollBefore, greaterThanOrEqualTo(300));

        final seriesPoster = find.byKey(
          const ValueKey('home-cinema-poster-hot-series-douban:2001'),
        );
        expect(seriesPoster, findsOneWidget);
        final seriesSurface = find.descendant(
          of: seriesPoster,
          matching: find.byType(TvFocusSurface),
        );
        _focusNodeOfSurface(tester, seriesSurface).requestFocus();
        await tester.pump(const Duration(milliseconds: 360));
        await tester.pumpAndSettle();

        final previewBar = find.byKey(
          const ValueKey<String>('home-cinema-tv-focus-preview-bar'),
        );
        expect(previewBar, findsOneWidget);
        expect(
          find.descendant(of: previewBar, matching: find.text(_seriesA.title)),
          findsOneWidget,
        );
        // 聚焦联动预览不强制抢回顶部滚动位置
        expect(controller.offset, greaterThanOrEqualTo(scrollBefore - 10));
      },
    );

    testWidgets(
      'TV 端 HomePage 未显式设置 homeMode 时默认影院模式，无可用源时展示 TvEmptySourceGuide',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 720);
        addTearDown(tester.view.reset);

        // 模拟 HomeModeStore 停在 classic，但 UiPrefs 未显式写入 homeModeKey
        HomeModeStore.current.value = HomeLayoutMode.classic;
        UiPrefs.debugResetForTest();

        SourinCore.debugCallAsyncTransport = (command, args) async {
          switch (command) {
            case 'list_providers':
              return <dynamic>[];
            case 'remote_status_cmd':
              return {
                'running': true,
                'url': 'http://192.168.1.88:8642',
                'port': 8642,
                'pin': '482910',
                'lanIp': '192.168.1.88',
                'reachable': true,
                'qrSvg': _kQrSvgFixture,
              };
            default:
              return <dynamic>[];
          }
        };
        debugShelfLoadOverride = () async =>
            (<Favorite>[], <Favorite>[], <Progress>[]);

        var managed = 0;
        await tester.pumpWidget(
          _host(
            HomePage(
              isTv: true,
              onManageSources: () => managed++,
            ),
          ),
        );
        await _pumpSteps(tester, steps: 12);

        expect(find.byType(HomeCinemaView), findsOneWidget);
        expect(find.byType(TvEmptySourceGuide), findsOneWidget);
        expect(find.byType(QrView), findsOneWidget);
        expect(find.text('http://192.168.1.88:8642'), findsOneWidget);
        expect(find.text('482 910'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('tv-empty-guide-manage')),
        );
        await tester.pump();
        expect(managed, 1);
      },
    );
  });

  group('TV 详情与选源页 10-foot 焦点与分组选集', () {
    testWidgets(
      'TV 模式下 45 集渲染 1-20 / 21-40 / 41-45 分组，默认定位续看集所在分组并支持切换，且首焦点与焦点边框生效',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 720);
        addTearDown(tester.view.reset);

        final episodes = List<Episode>.generate(
          45,
          (i) => Episode(
            id: 'ep-${i + 1}',
            title: '第${i + 1}集',
            index: i + 1,
            flag: 'line1',
          ),
        );

        SourceAvailabilityStore.recordAll(const [
          SourceAvailabilityResult(
            id: 'csp-pan-quark',
            name: '夸克片库',
            status: SourceAvailabilityStatus.available,
            reachable: true,
            latencyMs: 80,
          ),
        ]);
        LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) async =>
            <String, LineQualityReading>{
              for (final flag in lines.keys)
                flag: (
                  height: 2160,
                  declared: false,
                  latencyMs: 65,
                  failed: false,
                ),
            };

        final played = <DoubanAutoPlayMatch>[];
        final resolver = DoubanAutoPlayResolver(
          detailRunner: (provider, id) async => MediaDetail(
            id: '$provider:$id',
            title: '庆余年',
            year: '2024',
            description: '这是一部包含 45 集的长篇古装剧集，用于验证 TV 端 20 集分组网格与续看定位。',
            episodes: episodes,
          ),
        );

        await tester.pumpWidget(
          _host(
            WorkSourceDetailPage(
              item: const MediaItem(
                id: 'csp-pan-quark:501',
                provider: 'csp-pan-quark',
                title: '庆余年',
                year: '2024',
              ),
              preferProvider: 'csp-pan-quark',
              preferProviderName: '夸克片库',
              resolver: resolver,
              historyRunner: ({limit = 100}) async => const [
                HistoryEntry(
                  key: 'csp-pan-quark:501',
                  provider: 'csp-pan-quark',
                  nativeId: '501',
                  title: '庆余年',
                  episodeTitle: '第25集',
                  position: 600,
                  duration: 2700,
                ),
              ],
              progressRunner: (provider, id) async => const Progress(
                key: 'csp-pan-quark:501',
                provider: 'csp-pan-quark',
                nativeId: '501',
                title: '庆余年',
                episodeId: 'ep-25',
                episodeTitle: '第25集',
                position: 600,
                duration: 2700,
              ),
              favoritesRunner: () async => const [],
              providerNameRunner: (_) async => '夸克片库',
              searchRunner: (keyword, onEvent) async {
                onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
              },
              onPlayEpisode: played.add,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 返回与刷新按钮在 TV 模式下启用焦点边框
        final backBtn = tester.widget<ui.IconButton>(
          find.byKey(const ValueKey<String>('work-detail-back')),
        );
        final refreshBtn = tester.widget<ui.IconButton>(
          find.byKey(const ValueKey<String>('work-detail-refresh')),
        );
        expect(backBtn.showFocusBorder, isTrue);
        expect(refreshBtn.showFocusBorder, isTrue);

        // 首枚主操作按钮获得首焦点，可直接按 Enter 播放续看集
        final primaryFocus = FocusManager.instance.primaryFocus;
        expect(primaryFocus, isNotNull);
        expect(primaryFocus!.debugLabel, 'work-detail-primary-play');

        // 清晰度实测标签、网盘徽章与续看集数静态可见（不依赖悬停态）
        expect(
          find.byKey(const ValueKey<String>('work-detail-single-line-quality')),
          findsOneWidget,
        );
        expect(find.text('4K'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('work-detail-tv-watched-badge')),
          findsOneWidget,
        );
        expect(find.text('续看 第25集'), findsOneWidget);

        // 分组 Tab 渲染为 1-20 / 21-40 / 41-45，并默认自动定位到续看第 25 集所在的 21-40 组
        expect(
          find.byKey(const ValueKey<String>('work-detail-tv-episode-groups')),
          findsOneWidget,
        );
        expect(find.text('1-20'), findsOneWidget);
        expect(find.text('21-40'), findsOneWidget);
        expect(find.text('41-45'), findsOneWidget);

        expect(find.byKey(const ValueKey<String>('work-detail-ep-ep-25')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('work-detail-ep-ep-1')), findsNothing);
        expect(find.byKey(const ValueKey<String>('work-detail-ep-ep-45')), findsNothing);

        // 切换到 41-45 分组：只渲染 41..45 共 5 集
        final lastGroupFinder = find.byKey(
          const ValueKey<String>('work-detail-ep-group-41-45'),
        );
        await tester.ensureVisible(lastGroupFinder);
        await tester.tap(lastGroupFinder);
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey<String>('work-detail-ep-ep-41')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('work-detail-ep-ep-45')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('work-detail-ep-ep-25')), findsNothing);

        // 点击第 45 集触发对应真实索引播放（44）
        final ep45Finder = find.byKey(const ValueKey<String>('work-detail-ep-ep-45'));
        await tester.ensureVisible(ep45Finder);
        await tester.tap(ep45Finder);
        await tester.pumpAndSettle();
        expect(played.length, 1);
        expect(played.single.episodeId, 'ep-45');
        expect(played.single.episodeIndex, 44);
      },
    );
  });

  group('TvEmptySourceGuide 无源扫码导入引导组件', () {
    testWidgets(
      '遥控未运行时自动启动并渲染二维码、局域网地址、6 位配对码与可聚焦操作按钮',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 720);
        addTearDown(tester.view.reset);

        var statusCalls = 0;
        var startCalls = 0;
        var refreshCalls = 0;
        var manageCalls = 0;

        await tester.pumpWidget(
          _host(
            TvEmptySourceGuide(
              remoteStatusLoader: () async {
                statusCalls++;
                return const RemoteStatus(running: false);
              },
              remoteStarter: () async {
                startCalls++;
                return const RemoteStatus(
                  running: true,
                  url: 'http://192.168.31.102:8642',
                  port: 8642,
                  pin: '654321',
                  lanIp: '192.168.31.102',
                  reachable: true,
                  qrSvg: _kQrSvgFixture,
                );
              },
              onRefreshSources: () async => refreshCalls++,
              onManageSources: () => manageCalls++,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(statusCalls, 1);
        expect(startCalls, 1);
        expect(find.text('手机连接同一 Wi-Fi'), findsOneWidget);
        expect(find.text('扫码打开遥控页 → 推送源'), findsOneWidget);
        expect(find.text('粘贴 TVBox 或直播链接一键导入'), findsOneWidget);
        expect(find.byType(QrView), findsOneWidget);
        expect(find.text('http://192.168.31.102:8642'), findsOneWidget);
        expect(find.text('654 321'), findsOneWidget);

        // 默认聚焦在「刷新状态」按钮，按 Enter 激活刷新回调
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(refreshCalls, 1);
        expect(statusCalls, 2);

        // 「手动管理源」按钮包裹 TvFocusSurface 且可键盘激活
        final manageFinder = find.byKey(
          const ValueKey<String>('tv-empty-guide-manage'),
        );
        expect(manageFinder, findsOneWidget);
        _focusNodeOfSurface(tester, manageFinder).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await tester.pump();
        expect(manageCalls, 1);
      },
    );

    testWidgets('遥控服务调用失败时容错降级且不抛出异常', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 720);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _host(
          TvEmptySourceGuide(
            remoteStatusLoader: () async => throw StateError('offline'),
            remoteStarter: () async => throw StateError('bind failed'),
            onManageSources: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const ValueKey<String>('tv-empty-guide-hint')),
        findsOneWidget,
      );
      expect(find.text('刷新状态'), findsOneWidget);
      expect(find.text('手动管理源'), findsOneWidget);
    });
  });
}

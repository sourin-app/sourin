import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide Page;

import 'package:sourin_spike/core/douban_autoplay_resolver.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/home_mode.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/home_page.dart';
import 'package:sourin_spike/ui/search_page.dart';
import 'package:sourin_spike/ui/widgets/douban_direct_play_page.dart';
import 'package:sourin_spike/ui/widgets/home_cinema_view.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/my_shelf.dart';
import 'package:sourin_spike/ui/widgets/source_bar.dart';
import 'package:sourin_spike/ui/widgets/source_origin_badge.dart';
import 'package:sourin_spike/ui/widgets/source_switch_dialog.dart';

Widget _host(Widget child, {Brightness brightness = Brightness.light}) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    builder: (_, c) => AppThemeHost(data: theme, child: c ?? const SizedBox()),
    home: Scaffold(body: child),
  );
}

SourceCatalog _sampleCatalog() => const SourceCatalog(
  origins: [
    SourceOrigin(
      id: 'origin-fty',
      kind: 'tvbox',
      name: '饭太硬',
      primaryUrl: 'https://fty.example.com/tv.json',
      providerIds: ['csp-alpha', 'src-custom'],
    ),
    SourceOrigin(
      id: 'origin-moyu',
      kind: 'tvbox',
      name: '摸鱼线路',
      primaryUrl: 'https://moyu.example.com/box.json',
      providerIds: ['csp-beta'],
    ),
    SourceOrigin(
      id: 'origin-standalone',
      kind: 'plugin',
      name: '内置插件',
      primaryUrl: '',
      providerIds: ['solo-vod'],
    ),
  ],
);

Future<void> _boundedPump(WidgetTester tester, {int frames = 6}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 80));
  }
}

void main() {
  setUp(() {
    UiPrefs.debugResetForTest();
    HomeModeStore.resetForTest(HomeLayoutMode.classic);
    homeListCache.clear();
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    CatalogOnlyProviderStore.clear();
    DoubanAutoPlayResolver.debugResetRunners();
    debugSetSwitchSearchRunner(null);
  });

  tearDown(() {
    HomeModeStore.resetForTest();
    SourinCore.debugCallAsyncTransport = null;
    SourinApi.debugHomeFetcher = null;
    SourinApi.debugSetListFetchers();
    debugShelfLoadOverride = null;
    SearchPageState.debugAggChannelNamesFetcher = null;
    SearchPageState.debugSearchStreamRunner = null;
    DoubanAutoPlayResolver.debugResetRunners();
    debugSetSwitchSearchRunner(null);
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    CatalogOnlyProviderStore.clear();
    homeListCache.clear();
    UiPrefs.debugResetForTest();
  });

  group('1. 豆瓣源首页首位展示与 demo 排除', () {
    test('providesHomeContent 放行 catalogOnly，homeSourceList 与 visibleSourceList 排除 demo', () {
      const douban = ProviderManifest(
        id: 'csp-douban',
        name: '豆瓣推荐',
        capabilities: Capabilities(vod: false, catalogOnly: true),
      );
      const customCatalog = ProviderManifest(
        id: 'custom-rank',
        name: '自定义榜单',
        capabilities: Capabilities(vod: false, catalogOnly: true),
      );
      const demo = ProviderManifest(
        id: 'demo',
        name: '示例源',
        capabilities: Capabilities(vod: true),
      );
      const liveOnly = ProviderManifest(
        id: 'iptv',
        name: '直播',
        capabilities: Capabilities(vod: false, live: true),
      );
      const vod = ProviderManifest(
        id: 'csp-alpha',
        name: '影视甲',
        capabilities: Capabilities(vod: true),
      );

      expect(providesHomeContent(douban), isTrue);
      expect(providesHomeContent(customCatalog), isTrue);
      expect(providesHomeContent(liveOnly), isFalse);

      final all = [douban, demo, liveOnly, vod, customCatalog];
      expect(
        homeSourceList(all).map((p) => p.id).toList(),
        ['csp-douban', 'custom-rank', 'csp-alpha'],
      );
      expect(
        visibleSourceList(all).map((p) => p.id).toList(),
        ['csp-douban', 'iptv', 'csp-alpha', 'custom-rank'],
      );
    });

    test('homeSourceList 将所有已启用只读信息源（catalogOnly）置顶并保持其余顺序', () {
      const catalogA = ProviderManifest(
        id: 'catalog-a',
        name: '推荐榜单 A',
        capabilities: Capabilities(vod: false, catalogOnly: true),
      );
      const catalogB = ProviderManifest(
        id: 'catalog-b',
        name: '推荐榜单 B',
        sourceType: 'catalog',
      );
      const vodA = ProviderManifest(
        id: 'csp-alpha',
        name: '影视甲',
        capabilities: Capabilities(vod: true),
      );
      const vodB = ProviderManifest(
        id: 'csp-beta',
        name: '影视乙',
        capabilities: Capabilities(vod: true),
      );

      expect(
        homeSourceList([
          vodA,
          catalogA,
          vodB,
          catalogB,
        ]).map((p) => p.id).toList(),
        ['catalog-a', 'catalog-b', 'csp-alpha', 'csp-beta'],
      );

      const disabledCatalog = ProviderManifest(
        id: 'catalog-a',
        name: '推荐榜单 A',
        enabled: false,
        capabilities: Capabilities(vod: false, catalogOnly: true),
      );
      expect(
        homeSourceList([
          disabledCatalog,
          vodA,
          catalogB,
          vodB,
        ]).map((p) => p.id).toList(),
        ['catalog-b', 'csp-alpha', 'csp-beta'],
      );
    });

    testWidgets('HomePage 默认选中首位豆瓣源、过滤 demo，点击豆瓣卡片直达寻源而不调详情', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      final detailCalls = <(String, String)>[];
      final directPlayItems = <MediaItem>[];
      final homeKey = GlobalKey<HomePageState>();

      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'list_providers':
            return [
              {
                'id': 'csp-douban',
                'name': '豆瓣推荐',
                'kind': 'csp',
                'enabled': true,
                'working': true,
                'capabilities': {'vod': true, 'catalog_only': true},
              },
              {
                'id': 'demo',
                'name': '示例源',
                'kind': 'builtin',
                'enabled': true,
                'working': true,
                'capabilities': {'vod': true},
              },
              {
                'id': 'csp-alpha',
                'name': '影视甲',
                'kind': 'tvbox',
                'enabled': true,
                'working': true,
                'capabilities': {'vod': true},
              },
            ];
          case 'get_provider_home':
            final pid = args!['provider'] as String;
            return [
              {
                'provider': pid,
                'providerName': pid == 'csp-douban' ? '豆瓣推荐' : '影视甲',
                'sections': [
                  {
                    'id': 'hot',
                    'title': pid == 'csp-douban' ? '豆瓣热门' : '影视热门',
                    'source': {'type': 'category', 'category_id': 'hot'},
                  },
                ],
              },
            ];
          case 'source_catalog_get':
            return {'origins': <dynamic>[], 'groups': <dynamic>[]};
          case 'list_all_progress':
            return <dynamic>[];
          case 'repair_library_covers':
            return 0;
          default:
            throw StateError('unexpected command: $command');
        }
      };

      SourinApi.debugSetListFetchers(
        getList: (provider, section, {int page = 1}) async => Page(
          items: [
            MediaItem(
              id: '$provider:m1',
              provider: provider,
              title: provider == 'csp-douban' ? '流浪地球2' : '普通影片',
            ),
          ],
        ),
      );
      debugShelfLoadOverride = () async =>
          (<Favorite>[], <Favorite>[], <Progress>[]);

      await tester.pumpWidget(
        _host(
          HomePage(
            key: homeKey,
            onOpenDetail: (p, id) => detailCalls.add((p, id)),
            onDirectPlayCatalogItem: directPlayItems.add,
          ),
        ),
      );
      await _boundedPump(tester);

      // 经典模式恢复全源切换条：豆瓣推荐固定首位且默认激活，demo 被排除
      final barFinder = find.byType(SourceBar);
      expect(barFinder, findsOneWidget);
      final bar = tester.widget<SourceBar>(barFinder);
      expect(bar.sources.map((s) => s.id).toList(), [
        'csp-douban',
        'csp-alpha',
      ]);
      expect(bar.current, 'csp-douban');
      expect(find.text('示例源'), findsNothing);

      // 点击豆瓣推荐卡片 -> 只触发 onDirectPlayCatalogItem，不触发 onOpenDetail
      expect(find.text('流浪地球2'), findsOneWidget);
      await tester.tap(find.text('流浪地球2'));
      await tester.pump();

      expect(directPlayItems.length, 1);
      expect(directPlayItems.single.id, 'csp-douban:m1');
      expect(directPlayItems.single.title, '流浪地球2');
      expect(detailCalls, isEmpty);

      // 切到普通点播源后点击卡片 -> 正常走 onOpenDetail
      homeKey.currentState!.debugSwitchSource('csp-alpha');
      await _boundedPump(tester);
      expect(find.text('普通影片'), findsOneWidget);
      await tester.tap(find.text('普通影片'));
      await tester.pump();

      expect(detailCalls, [('csp-alpha', 'm1')]);
      expect(directPlayItems.length, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('影院模式优先绑定已启用豆瓣源（忽略粘滞普通 VOD），手动切源后保持选择', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      HomeModeStore.resetForTest(HomeLayoutMode.cinema);
      UiPrefs.setHomeSource('csp-alpha');
      final fetchedProviders = <String>[];
      final homeKey = GlobalKey<HomePageState>();

      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'list_providers':
            return [
              {
                'id': 'csp-alpha',
                'name': '影视甲',
                'kind': 'tvbox',
                'enabled': true,
                'working': true,
                'capabilities': {'vod': true},
              },
              {
                'id': 'csp-douban-legacy',
                'name': '豆瓣榜单',
                'kind': 'tvbox',
                'enabled': true,
                'working': true,
                'capabilities': {'vod': true, 'catalog_only': true},
              },
            ];
          case 'get_provider_home':
            final pid = args!['provider'] as String;
            fetchedProviders.add(pid);
            return [
              {
                'provider': pid,
                'providerName': pid == 'csp-douban-legacy' ? '豆瓣榜单' : '影视甲',
                'sections': [
                  {
                    'id': 'hot',
                    'title': pid == 'csp-douban-legacy' ? '豆瓣热门' : '影视甲热门',
                    'source': {'type': 'category', 'category_id': 'hot'},
                  },
                ],
              },
            ];
          case 'source_catalog_get':
            return {'origins': <dynamic>[], 'groups': <dynamic>[]};
          case 'list_all_progress':
          case 'list_favorites':
          case 'list_history':
            return <dynamic>[];
          case 'repair_library_covers':
            return 0;
          default:
            throw StateError('unexpected command: $command');
        }
      };

      SourinApi.debugSetListFetchers(
        getList: (provider, section, {int page = 1}) async => Page(
          items: [
            MediaItem(
              id: '$provider:123456',
              provider: provider,
              title: provider == 'csp-douban-legacy' ? '豆瓣推荐片' : '影视甲片单',
            ),
          ],
        ),
      );
      debugShelfLoadOverride = () async =>
          (<Favorite>[], <Favorite>[], <Progress>[]);

      await tester.pumpWidget(
        _host(
          HomePage(
            key: homeKey,
            onOpenDetail: (_, __) {},
            onDirectPlayCatalogItem: (_) {},
          ),
        ),
      );
      await _boundedPump(tester);

      expect(fetchedProviders, contains('csp-douban-legacy'));
      expect(UiPrefs.homeSource, 'csp-alpha');
      final cinema = tester.widget<HomeCinemaView>(find.byType(HomeCinemaView));
      expect(cinema.currentSource, 'csp-douban-legacy');

      // 用户显式手动切换为普通 VOD 源后，本次会话不再自动抢回豆瓣
      homeKey.currentState!.debugSwitchSource('csp-alpha');
      await _boundedPump(tester);
      final cinemaAfterSwitch =
          tester.widget<HomeCinemaView>(find.byType(HomeCinemaView));
      expect(cinemaAfterSwitch.currentSource, 'csp-alpha');
      expect(UiPrefs.homeSource, 'csp-alpha');

      await homeKey.currentState!.loadAll(force: true, reason: 'manual-refresh');
      await _boundedPump(tester);
      final cinemaAfterRefresh =
          tester.widget<HomeCinemaView>(find.byType(HomeCinemaView));
      expect(cinemaAfterRefresh.currentSource, 'csp-alpha');
      expect(tester.takeException(), isNull);
    });

    testWidgets('豆瓣临时加载失败仅会话内降级，不永久禁用豆瓣也不覆写 UiPrefs.homeSource', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      UiPrefs.setHomeSource('csp-douban');
      final enabledMutations = <Map<String, dynamic>>[];
      final homeKey = GlobalKey<HomePageState>();

      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'list_providers':
            return [
              {
                'id': 'csp-douban',
                'name': '豆瓣推荐',
                'kind': 'csp',
                'enabled': true,
                'working': true,
                'capabilities': {'vod': true, 'catalog_only': true},
              },
              {
                'id': 'csp-alpha',
                'name': '影视甲',
                'kind': 'tvbox',
                'enabled': true,
                'working': true,
                'capabilities': {'vod': true},
              },
            ];
          case 'get_provider_home':
            final pid = args!['provider'] as String;
            if (pid == 'csp-douban') {
              throw StateError('douban temporary timeout');
            }
            return [
              {
                'provider': pid,
                'providerName': '影视甲',
                'sections': [
                  {
                    'id': 'hot',
                    'title': '影视甲热门',
                    'source': {'type': 'category', 'category_id': 'hot'},
                  },
                ],
              },
            ];
          case 'set_provider_enabled':
            enabledMutations.add({...args!});
            return true;
          case 'source_catalog_get':
            return {'origins': <dynamic>[], 'groups': <dynamic>[]};
          case 'list_all_progress':
            return <dynamic>[];
          case 'repair_library_covers':
            return 0;
          default:
            throw StateError('unexpected command: $command');
        }
      };

      SourinApi.debugSetListFetchers(
        getList: (provider, section, {int page = 1}) async => Page(
          items: [
            MediaItem(
              id: '$provider:m1',
              provider: provider,
              title: '兜底影片',
            ),
          ],
        ),
      );
      debugShelfLoadOverride = () async =>
          (<Favorite>[], <Favorite>[], <Progress>[]);

      await tester.pumpWidget(
        _host(
          HomePage(
            key: homeKey,
            onOpenDetail: (_, __) {},
            onDirectPlayCatalogItem: (_) {},
          ),
        ),
      );
      await _boundedPump(tester, frames: 10);

      expect(enabledMutations, isEmpty);
      expect(UiPrefs.homeSource, 'csp-douban');
      final bar = tester.widget<SourceBar>(find.byType(SourceBar));
      expect(bar.current, 'csp-alpha');
      expect(bar.sources.map((s) => s.id), contains('csp-douban'));
      expect(find.text('兜底影片'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('HomeCinemaView 兼容 csp-douban-* 横图提取并支持顶栏切换推荐源', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      final backdropIds = <String>[];
      final selectedSources = <String>[];
      const doubanVariant = ProviderManifest(
        id: 'csp-douban-abc123',
        name: '聚合推荐',
        capabilities: Capabilities(catalogOnly: true),
      );
      const vodSource = ProviderManifest(
        id: 'csp-alpha',
        name: '影视甲',
      );
      const hotSection = Section(
        id: 'hot',
        title: '热门电影',
        source: SectionSource(type: 'category', categoryId: 'hot'),
      );

      await tester.pumpWidget(
        _host(
          HomeCinemaView(
            enabledSources: const [doubanVariant, vodSource],
            currentSource: 'csp-douban-abc123',
            groups: const [
              ProviderGroup(
                provider: 'csp-douban-abc123',
                providerName: '聚合推荐',
                sections: [hotSection],
              ),
            ],
            itemsOf: (_, __) => const [
              MediaItem(
                id: 'csp-douban-abc123:26387939',
                provider: 'csp-douban-abc123',
                title: '星际穿越',
              ),
            ],
            isSectionLoading: (_, __) => false,
            onRefresh: () async {},
            onPickSourceAndPlay: (_) {},
            onSelectSource: selectedSources.add,
            fetchHeroBackdrop: (subjectId) async {
              backdropIds.add(subjectId);
              return null;
            },
          ),
          brightness: Brightness.dark,
        ),
      );
      await _boundedPump(tester);

      expect(backdropIds, contains('26387939'));
      expect(find.text('聚合推荐'), findsAtLeastNWidgets(1));

      final switcher = find.byKey(const ValueKey('home-cinema-source-switch'));
      expect(switcher, findsOneWidget);
      await tester.tap(switcher);
      await tester.pumpAndSettle();
      await tester.tap(find.text('影视甲').last);
      await tester.pumpAndSettle();

      expect(selectedSources, ['csp-alpha']);
      expect(tester.takeException(), isNull);
    });
  });

  group('2. DoubanAutoPlayResolver 自动寻源与回退', () {
    test('排除 demo 与 catalogOnly 信息源、优先可用低延迟源，首个候选流失败自动回退并取消剩余搜索', () async {
      CatalogOnlyProviderStore.sync(const [
        ProviderManifest(
          id: 'csp-douban',
          name: '豆瓣推荐',
          capabilities: Capabilities(vod: false, catalogOnly: true),
        ),
      ]);
      SourceAvailabilityStore.recordAll([
        const SourceAvailabilityResult(
          id: 'fast-bad',
          name: '高速但无流源',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 80,
        ),
        const SourceAvailabilityResult(
          id: 'good-src',
          name: '稳定可用源',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 240,
        ),
        const SourceAvailabilityResult(
          id: 'slow-src',
          name: '慢速源',
          status: SourceAvailabilityStatus.unavailable,
          reachable: false,
        ),
      ]);

      final probedProviders = <String>[];
      var cancelledTail = false;

      final resolver = DoubanAutoPlayResolver(
        initialWaitWindow: const Duration(milliseconds: 60),
        searchRunner: (keyword, onEvent) async {
          // 刻意塞入 demo 和 csp-douban，验证绝不被探测
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'demo',
              providerName: '示例源',
              items: [MediaItem(id: 'demo:1', title: '三体')],
            ),
          );
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'csp-douban',
              providerName: '豆瓣推荐',
              items: [MediaItem(id: 'csp-douban:1', title: '三体')],
            ),
          );
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'slow-src',
              providerName: '慢速源',
              items: [MediaItem(id: 'slow-src:9', title: '三体')],
            ),
          );
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'good-src',
              providerName: '稳定可用源',
              items: [MediaItem(id: 'good-src:2', title: '三体')],
            ),
          );
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'fast-bad',
              providerName: '高速但无流源',
              items: [MediaItem(id: 'fast-bad:1', title: '三体')],
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 50));
          final keepGoing = onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'late-src',
              providerName: '迟到源',
              items: [MediaItem(id: 'late-src:3', title: '三体')],
            ),
          );
          if (!keepGoing) {
            cancelledTail = true;
          }
        },
        detailRunner: (provider, id) async {
          probedProviders.add(provider);
          if (provider == 'fast-bad') {
            return MediaDetail(
              id: '$provider:$id',
              title: '三体',
              episodes: const [Episode(id: 'ep-bad', title: '第1集', index: 1)],
            );
          }
          if (provider == 'slow-src') {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          } else if (provider == 'good-src') {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          // 模拟无直接 episodes，需要经 sources + getEpisodes 拉取
          return MediaDetail(
            id: '$provider:$id',
            title: '三体',
            sources: const [
              PlaySource(code: 'line-a', title: '主线路'),
            ],
          );
        },
        episodesRunner: (provider, id, sourceCode) async => const [
          Episode(id: 'ep-good-1', title: '第1集', index: 1, flag: 'line-a'),
        ],
        resolveRunner: (provider, episodeId, {req}) async {
          if (provider == 'fast-bad') {
            return const [StreamCandidate(url: '')];
          }
          return const [
            StreamCandidate(
              url: 'https://cdn.example.com/santi-1.m3u8',
            ),
          ];
        },
      );

      final result = await resolver.resolve(
        const MediaItem(id: 'csp-douban:100', title: '三体'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(result.isSuccess, isTrue);
      expect(probedProviders.take(2).toList(), ['fast-bad', 'good-src']);
      if (probedProviders.contains('slow-src')) {
        expect(
          probedProviders.indexOf('good-src'),
          lessThan(probedProviders.indexOf('slow-src')),
        );
      }
      expect(probedProviders, isNot(contains('demo')));
      expect(probedProviders, isNot(contains('csp-douban')));
      expect(result.match!.provider, 'good-src');
      expect(result.match!.episodeId, 'ep-good-1');
      expect(result.match!.sourceCode, 'line-a');
      expect(result.triedAttempts.length, 1);
      expect(result.triedAttempts.single.provider, 'fast-bad');
      expect(cancelledTail, isTrue);
    });

    test('全部候选失败时返回明确中文原因与尝试记录', () async {
      final resolver = DoubanAutoPlayResolver(
        initialWaitWindow: const Duration(milliseconds: 20),
        searchRunner: (keyword, onEvent) async {
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'src-a',
              providerName: '源甲',
              items: [MediaItem(id: 'src-a:1', title: '星际穿越')],
            ),
          );
          onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
        },
        detailRunner: (_, _) async => throw Exception('network error'),
      );

      final result = await resolver.resolve(
        const MediaItem(id: 'csp-douban:200', title: '星际穿越'),
      );

      expect(result.isSuccess, isFalse);
      expect(result.failureReason, contains('尝试 1 条候选线路均无法起播'));
      expect(result.triedAttempts.length, 1);
      expect(result.triedAttempts.single.reason, '获取详情失败');
    });

    test('自动寻源严格过滤非正片删减片段与无关泛词候选（颂乐人偶 剧场版 vs mujica剧场版删减片段（））', () async {
      final probed = <String>[];
      final resolver = DoubanAutoPlayResolver(
        initialWaitWindow: const Duration(milliseconds: 20),
        searchRunner: (keyword, onEvent) async {
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'bili-src',
              providerName: '哔哩影视',
              items: [
                MediaItem(
                  id: 'bili-src:clip1',
                  title: 'mujica剧场版删减片段（）',
                ),
                MediaItem(
                  id: 'bili-src:clip2',
                  title: '颂乐人偶 剧场版 终极预告',
                ),
                MediaItem(
                  id: 'bili-src:other',
                  title: 'mujica剧场版',
                ),
              ],
            ),
          );
          onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
        },
        detailRunner: (provider, id) async {
          probed.add('$provider:$id');
          return MediaDetail(
            id: '$provider:$id',
            title: '意外命中',
            episodes: const [Episode(id: 'ep1', title: '第1集', index: 1)],
          );
        },
        resolveRunner: (_, _, {req}) async => const [
          StreamCandidate(url: 'https://cdn.example.com/clip.m3u8'),
        ],
      );

      final result = await resolver.resolve(
        const MediaItem(id: 'csp-douban:999', title: '颂乐人偶 剧场版'),
      );

      expect(result.isSuccess, isFalse);
      expect(result.matchedCandidates, 0);
      expect(probed, isEmpty);
    });
  });

  group('3. DoubanDirectPlayPage 寻源加载、成功替换与失败恢复', () {
    testWidgets('寻源成功后通过 pushReplacement 直接进入播放器并通知路由回调', (
      tester,
    ) async {
      Future<void>? pushedPopped;
      final resolver = DoubanAutoPlayResolver(
        initialWaitWindow: const Duration(milliseconds: 10),
        searchRunner: (kw, onEvent) async {
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'csp-alpha',
              providerName: '影视甲',
              items: [MediaItem(id: 'csp-alpha:7', title: '漫长的季节')],
            ),
          );
          onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
        },
        detailRunner: (p, id) async => MediaDetail(
          id: '$p:$id',
          title: '漫长的季节',
          episodes: const [Episode(id: 'ep1', title: '第1集', index: 1)],
        ),
        resolveRunner: (_, _, {req}) async => const [
          StreamCandidate(url: 'https://cdn.example.com/1.m3u8'),
        ],
      );

      late BuildContext rootContext;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (ctx) {
              rootContext = ctx;
              return const Text('首页占位');
            },
          ),
        ),
      );

      unawaited(
        Navigator.of(rootContext).push(
          MaterialPageRoute<void>(
            builder: (_) => DoubanDirectPlayPage(
              item: const MediaItem(id: 'csp-douban:7', title: '漫长的季节'),
              resolver: resolver,
              onPlayerRoutePushed: (popped) => pushedPopped = popped,
              playerBuilder: (match) => Scaffold(
                body: Text('已进入播放器:${match.provider}:${match.mediaId}'),
              ),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      expect(find.text('已进入播放器:csp-alpha:7'), findsOneWidget);
      expect(find.byType(DoubanDirectPlayPage), findsNothing);
      expect(pushedPopped, isNotNull);

      // 返回一次直接回到首页（说明是 pushReplacement，不残留加载页）
      Navigator.of(rootContext).pop();
      await tester.pumpAndSettle();
      expect(find.text('首页占位'), findsOneWidget);
    });

    testWidgets('寻源失败后可重搜或手动选源进入播放器，加载中点击返回可取消', (
      tester,
    ) async {
      var attempts = 0;
      final resolver = DoubanAutoPlayResolver(
        initialWaitWindow: const Duration(milliseconds: 10),
        searchRunner: (kw, onEvent) async {
          attempts++;
          if (attempts == 1) {
            onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
            return;
          }
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'csp-beta',
              providerName: '影视乙',
              items: [MediaItem(id: 'csp-beta:9', title: '繁花')],
            ),
          );
          onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
        },
        detailRunner: (p, id) async => MediaDetail(
          id: '$p:$id',
          title: '繁花',
          episodes: const [Episode(id: 'ep-fh-1', title: '第1集', index: 1)],
        ),
        resolveRunner: (_, _, {req}) async => const [
          StreamCandidate(url: 'https://cdn.example.com/fh.m3u8'),
        ],
      );

      await tester.pumpWidget(
        _host(
          DoubanDirectPlayPage(
            item: const MediaItem(id: 'csp-douban:9', title: '繁花'),
            resolver: resolver,
            playerBuilder: (match) =>
                Scaffold(body: Text('重搜成功:${match.provider}:${match.mediaId}')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('《繁花》未找到可播放线路'), findsOneWidget);
      expect(find.text('重新寻源'), findsOneWidget);
      expect(find.text('手动选源'), findsOneWidget);
      expect(find.text('返回'), findsOneWidget);

      // 点击「重新寻源」后第二次成功并替换进入播放器
      await tester.tap(find.text('重新寻源'));
      await tester.pumpAndSettle();
      expect(find.text('重搜成功:csp-beta:9'), findsOneWidget);
    });

    testWidgets('失败后点击手动选源打开换源弹层并可挑选来源进入播放', (tester) async {
      SourceOriginRegistry.debugSetCatalog(_sampleCatalog());
      debugSetSwitchSearchRunner((kw, onEvent) async {
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'demo',
            providerName: '示例源',
            items: [MediaItem(id: 'demo:1', title: '繁花')],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'csp-alpha',
            providerName: '影视甲',
            items: [MediaItem(id: 'csp-alpha:42', title: '繁花')],
          ),
        );
        onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
      });

      final resolver = DoubanAutoPlayResolver(
        initialWaitWindow: const Duration(milliseconds: 10),
        searchRunner: (_, onEvent) async {
          onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
        },
        detailRunner: (p, id) async => MediaDetail(
          id: '$p:$id',
          title: '繁花',
          episodes: const [Episode(id: 'ep-42', title: '第1集', index: 1)],
        ),
        resolveRunner: (provider, episode, {req}) async {
          expect((provider, episode, req?.episodeId), ('csp-alpha', 'ep-42', 'ep-42'));
          return const [StreamCandidate(url: 'https://media.invalid/42.m3u8')];
        },
      );

      await tester.pumpWidget(
        _host(
          DoubanDirectPlayPage(
            item: const MediaItem(id: 'csp-douban:42', title: '繁花'),
            resolver: resolver,
            playerBuilder: (match) =>
                Scaffold(body: Text('手动进入:${match.provider}:${match.episodeId}')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('手动选源'));
      await tester.pumpAndSettle();

      // 换源弹层排除 demo，并显示聚合订阅归属徽章
      expect(find.text('示例源'), findsNothing);
      expect(find.text('影视甲'), findsOneWidget);
      expect(find.text('饭太硬'), findsOneWidget);

      await tester.tap(find.text('影视甲'));
      await tester.pumpAndSettle();

      expect(find.text('手动进入:csp-alpha:ep-42'), findsOneWidget);
    });

    testWidgets('加载中点击左上角返回按钮可取消寻源并返回上一页', (tester) async {
      final gate = Completer<void>();
      var cancelledObserved = false;
      final resolver = DoubanAutoPlayResolver(
        initialWaitWindow: const Duration(milliseconds: 500),
        searchRunner: (_, onEvent) async {
          await gate.future;
          final keep = onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'csp-alpha',
              providerName: '影视甲',
              items: [MediaItem(id: 'csp-alpha:1', title: '狂飙')],
            ),
          );
          cancelledObserved = !keep;
        },
      );

      late BuildContext rootContext;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (ctx) {
              rootContext = ctx;
              return const Text('返回后的首页');
            },
          ),
        ),
      );

      unawaited(
        Navigator.of(rootContext).push(
          MaterialPageRoute<void>(
            builder: (_) => DoubanDirectPlayPage(
              item: const MediaItem(id: 'csp-douban:88', title: '狂飙'),
              resolver: resolver,
              playerBuilder: (_) => const SizedBox.shrink(),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('狂飙'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey<String>('douban-direct-play-back')));
      await tester.pumpAndSettle();

      expect(find.text('返回后的首页'), findsOneWidget);
      expect(find.byType(DoubanDirectPlayPage), findsNothing);
      gate.complete();
      await tester.pump(const Duration(milliseconds: 50));
      expect(cancelledObserved, isTrue);
    });
  });

  group('4. 全应用聚合源归属徽章（SourceBar / SearchPage / SourceSwitchDialog）', () {
    testWidgets('SourceBar 按聚合订阅展示不同归属徽章且独立源不展示，高度稳定不溢出', (
      tester,
    ) async {
      SourceOriginRegistry.debugSetCatalog(_sampleCatalog());
      const sources = [
        ProviderManifest(
          id: 'csp-douban',
          name: '豆瓣推荐',
          capabilities: Capabilities(vod: true, catalogOnly: true),
        ),
        ProviderManifest(
          id: 'csp-alpha',
          name: '影视甲',
          capabilities: Capabilities(vod: true),
        ),
        ProviderManifest(
          id: 'csp-beta',
          name: '影视乙',
          capabilities: Capabilities(vod: true),
        ),
        ProviderManifest(
          id: 'solo-vod',
          name: '独立源',
          capabilities: Capabilities(vod: true),
        ),
        ProviderManifest(
          id: 'demo',
          name: '示例源',
          capabilities: Capabilities(vod: true),
        ),
      ];

      await tester.pumpWidget(
        _host(
          Center(
            child: SizedBox(
              width: 900,
              child: SourceBar(
                sources: sources,
                current: 'csp-douban',
                onSelect: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('示例源'), findsNothing);
      expect(find.text('榜单'), findsOneWidget);
      expect(find.text('饭太硬'), findsOneWidget);
      expect(find.text('摸鱼线路'), findsOneWidget);
      expect(find.byType(SourceOriginBadge), findsNWidgets(2));

      // 独立源药丸内部不含 SourceOriginBadge
      final soloPill = find.widgetWithText(SourcePill, '独立源');
      expect(soloPill, findsOneWidget);
      expect(
        find.descendant(of: soloPill, matching: find.byType(SourceOriginBadge)),
        findsNothing,
      );

      // 豆瓣药丸 tooltip 含提示语，聚合源药丸 tooltip 含聚合订阅名
      final doubanPill = find.widgetWithText(SourcePill, '豆瓣推荐');
      final doubanTooltip = tester.widget<ui.Tooltip>(
        find.descendant(of: doubanPill, matching: find.byType(ui.Tooltip)),
      );
      expect(doubanTooltip.message, contains('仅视频信息来源（无播放能力）· 点击自动寻源播放'));

      final alphaPill = find.widgetWithText(SourcePill, '影视甲');
      final alphaTooltip = tester.widget<ui.Tooltip>(
        find.descendant(of: alphaPill, matching: find.byType(ui.Tooltip)),
      );
      expect(alphaTooltip.message, contains('来自聚合订阅：饭太硬'));

      // SourceBar 内部列表保持 44px 稳定高度，所有药丸不超出 44px
      final barList = find.descendant(
        of: find.byType(SourceBar),
        matching: find.byType(ListView),
      );
      expect(tester.getSize(barList).height, closeTo(44, 0.5));
      for (final pill in tester.widgetList<SourcePill>(find.byType(SourcePill))) {
        final size = tester.getSize(find.byWidget(pill));
        expect(size.height, lessThanOrEqualTo(44));
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('SearchPage 组标题与宽屏左栏对聚合子源（含 tvbox_agg 解包）响应式展示归属徽章', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      SourinCore.debugCallAsyncTransport = (command, _) async =>
          switch (command) {
            'list_providers' => [
              {'id': kTvboxAggregateId, 'name': '聚合', 'enabled': true},
              {'id': 'csp-beta', 'name': '影视乙', 'enabled': true},
              {'id': 'solo-vod', 'name': '独立源', 'enabled': true},
            ],
            'source_catalog_get' => {'origins': <dynamic>[], 'groups': <dynamic>[]},
            _ => throw UnsupportedError(command),
          };
      SearchPageState.debugAggChannelNamesFetcher = () async => {
        'csp-alpha': '影视甲',
      };
      SearchPageState.debugSearchStreamRunner = (_, _) async {};

      await tester.pumpWidget(_host(const SearchPage()));
      await tester.pump();

      tester.state<SearchPageState>(find.byType(SearchPage))
        ..debugSetProviderCount(3)
        ..debugBeginSearch('沙丘')
        ..debugFeedHit(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: kTvboxAggregateId,
            providerName: '聚合',
            items: [
              MediaItem(id: '$kTvboxAggregateId:csp-alpha::1', title: '沙丘2'),
            ],
          ),
        )
        ..debugFeedHit(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'csp-beta',
            providerName: '影视乙',
            items: [MediaItem(id: 'csp-beta:2', title: '沙丘')],
          ),
        )
        ..debugFeedHit(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'solo-vod',
            providerName: '独立源',
            items: [MediaItem(id: 'solo-vod:3', title: '沙丘前传')],
          ),
        )
        ..debugEndSearch();
      await tester.pumpAndSettle();

      // 尚未注入聚合目录时无徽章
      expect(find.byType(SourceOriginBadge), findsNothing);

      // 异步写入目录后，结果组标题与宽屏左栏均响应式出现归属徽章
      SourceOriginRegistry.debugSetCatalog(_sampleCatalog());
      await tester.pumpAndSettle();

      expect(find.text('饭太硬'), findsAtLeastNWidgets(1));
      expect(find.text('摸鱼线路'), findsAtLeastNWidgets(1));

      // 独立源在左侧源栏中不含 SourceOriginBadge
      final soloRailRow = find.byKey(const ValueKey<String>('search-source-row-独立源'));
      expect(soloRailRow, findsOneWidget);
      expect(
        find.descendant(of: soloRailRow, matching: find.byType(SourceOriginBadge)),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('SourceSwitchDialog 显示聚合归属徽章并，同时排除 demo 与 catalogOnly 信息源', (
      tester,
    ) async {
      SourceOriginRegistry.debugSetCatalog(_sampleCatalog());
      CatalogOnlyProviderStore.sync(const [
        ProviderManifest(
          id: 'csp-douban',
          name: '豆瓣推荐',
          capabilities: Capabilities(vod: false, catalogOnly: true),
        ),
      ]);
      debugSetSwitchSearchRunner((kw, onEvent) async {
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'demo',
            providerName: '示例源',
            items: [MediaItem(id: 'demo:1', title: '奥本海默')],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'csp-douban',
            providerName: '豆瓣推荐',
            items: [MediaItem(id: 'csp-douban:1', title: '奥本海默')],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-custom',
            providerName: '自定义来源',
            items: [MediaItem(id: 'src-custom:10', title: '奥本海默 4K')],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'csp-beta',
            providerName: '影视乙',
            items: [MediaItem(id: 'csp-beta:20', title: '奥本海默')],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'solo-vod',
            providerName: '独立源',
            items: [MediaItem(id: 'solo-vod:30', title: '奥本海默')],
          ),
        );
        onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
      });

      late BuildContext ctx;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (c) {
              ctx = c;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      unawaited(
        showSourceSwitchDialog(
          ctx,
          title: '奥本海默',
          currentProvider: 'current-src',
          currentProviderName: '当前源',
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('示例源'), findsNothing);
      expect(find.text('豆瓣推荐'), findsNothing);
      expect(find.byType(SourceOriginBadge), findsNWidgets(2));
      expect(find.text('饭太硬'), findsOneWidget);
      expect(find.text('摸鱼线路'), findsOneWidget);
      expect(find.text('独立源'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}

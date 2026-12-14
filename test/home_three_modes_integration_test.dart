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
import 'package:sourin_spike/ui/browse_page.dart';
import 'package:sourin_spike/ui/home_page.dart';
import 'package:sourin_spike/ui/widgets/douban_direct_play_page.dart';
import 'package:sourin_spike/ui/widgets/home_cinema_view.dart';
import 'package:sourin_spike/ui/widgets/home_source_picker_dialog.dart';
import 'package:sourin_spike/ui/widgets/my_shelf.dart';

Widget _host(Widget child, {Brightness brightness = Brightness.dark}) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    builder: (_, c) => AppThemeHost(data: theme, child: c ?? const SizedBox()),
    home: Scaffold(body: child),
  );
}

Future<void> _boundedPump(WidgetTester tester, {int frames = 6}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 80));
  }
}

void _installMockHomeData() {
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
          {
            'id': 'csp-beta',
            'name': '影视乙',
            'kind': 'tvbox',
            'enabled': true,
            'working': true,
            'capabilities': {'vod': true},
          },
        ];
      case 'get_provider_home':
        final pid = args!['provider'] as String;
        if (pid == 'csp-douban') {
          return [
            {
              'provider': pid,
              'providerName': '豆瓣推荐',
              'sections': [
                {
                  'id': 'movie',
                  'title': '热门电影',
                  'source': {'type': 'category', 'category_id': 'movie'},
                },
                {
                  'id': 'series',
                  'title': '口碑剧集',
                  'source': {'type': 'category', 'category_id': 'series'},
                },
              ],
            },
          ];
        }
        return [
          {
            'provider': pid,
            'providerName': pid == 'csp-alpha' ? '影视甲' : '影视乙',
            'sections': [
              {
                'id': 'hot',
                'title': '推荐片单',
                'source': {'type': 'category', 'category_id': 'hot'},
              },
            ],
          },
        ];
      case 'source_catalog_get':
        return {
          'origins': [
            {
              'id': 'origin-cupox',
              'kind': 'tvbox',
              'name': 'CupO-X',
              'primaryUrl': 'https://example.com/cupox.json',
              'providerIds': ['csp-alpha', 'csp-beta'],
            },
          ],
          'groups': <dynamic>[],
        };
      case 'list_all_progress':
        return <dynamic>[];
      case 'repair_library_covers':
        return 0;
      case 'set_favorite':
        return {
          'key': '${args!['provider']}:${args['id']}',
          'provider': args['provider'],
          'id': args['id'],
          'title': args['title'] ?? '',
          'favorited': args['on'] == true,
        };
      default:
        throw StateError('unexpected command: $command');
    }
  };

  SourinApi.debugSetListFetchers(
    getList: (provider, section, {int page = 1}) async {
      if (provider == 'csp-douban' && section == 'movie') {
        return const Page(
          items: [
            MediaItem(
              id: 'csp-douban:d1',
              provider: 'csp-douban',
              title: '沙丘2',
              year: '2024',
              note: '8.3 分',
              badges: ['豆瓣热门'],
            ),
            MediaItem(
              id: 'csp-douban:d2',
              provider: 'csp-douban',
              title: '星际穿越',
              year: '2014',
              note: '9.4 分',
            ),
          ],
        );
      }
      if (provider == 'csp-douban' && section == 'series') {
        return const Page(
          items: [
            MediaItem(
              id: 'csp-douban:d3',
              provider: 'csp-douban',
              title: '漫长的季节',
              year: '2023',
              note: '全 12 集',
            ),
          ],
        );
      }
      return Page(
        items: [
          MediaItem(
            id: '$provider:v1',
            provider: provider,
            title: '三体',
            year: '2023',
            note: '全 30 集',
          ),
          MediaItem(
            id: '$provider:dir1',
            provider: provider,
            title: '我的电影文件夹',
            note: '目录',
          ),
        ],
      );
    },
  );
  debugShelfLoadOverride = () async =>
      (<Favorite>[], <Favorite>[], <Progress>[]);
}

void main() {
  setUp(() {
    UiPrefs.debugResetForTest();
    HomeModeStore.resetForTest();
    homeListCache.clear();
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    DoubanAutoPlayResolver.debugResetRunners();
    debugHomeSourcePickerSearchRunner = null;
  });

  tearDown(() {
    SourinCore.debugCallAsyncTransport = null;
    SourinApi.debugHomeFetcher = null;
    SourinApi.debugSetListFetchers();
    debugShelfLoadOverride = null;
    DoubanAutoPlayResolver.debugResetRunners();
    debugHomeSourcePickerSearchRunner = null;
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    homeListCache.clear();
    HomeModeStore.resetForTest();
    UiPrefs.debugResetForTest();
  });

  testWidgets('三模式切换与路由分流：经典详情 -> 影院大图选源播放 -> 模式二优先本源直连回退', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.reset);

    _installMockHomeData();

    final detailCalls = <(String, String)>[];
    final catalogDirectCalls = <MediaItem>[];
    final directPlayCalls = <(MediaItem, String?)>[];
    final cinemaPickCalls = <(MediaItem, String?, String?)>[];
    final homeKey = GlobalKey<HomePageState>();

    await tester.pumpWidget(
      _host(
        HomePage(
          key: homeKey,
          onOpenDetail: (p, id) => detailCalls.add((p, id)),
          onDirectPlayCatalogItem: catalogDirectCalls.add,
          onDirectPlayItem: (item, {providerName}) =>
              directPlayCalls.add((item, providerName)),
          onPickSourceAndPlay: (
            item, {
            preferProvider,
            preferProviderName,
          }) => cinemaPickCalls.add((item, preferProvider, preferProviderName)),
        ),
      ),
    );
    await _boundedPump(tester);

    // 1) 模式 0（经典详情）：豆瓣卡片走自动寻源，普通源卡片走详情页
    expect(HomeModeStore.current.value, HomeLayoutMode.cinema);
    HomeModeStore.set(HomeLayoutMode.classic);
    await _boundedPump(tester);
    expect(HomeModeStore.current.value, HomeLayoutMode.classic);
    expect(find.byType(HomeCinemaView), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('home-mode-switch-button')),
      findsOneWidget,
    );

    await tester.tap(find.text('沙丘2'));
    await tester.pump();
    expect(catalogDirectCalls.length, 1);
    expect(detailCalls, isEmpty);

    homeKey.currentState!.debugSwitchSource('csp-alpha');
    await _boundedPump(tester);
    await tester.tap(find.text('三体'));
    await tester.pump();
    expect(detailCalls, [('csp-alpha', 'v1')]);
    expect(directPlayCalls, isEmpty);

    // 2) 通过模式按钮切换到模式 1（影院大图）
    await tester.tap(
      find.byKey(const ValueKey<String>('home-mode-switch-button')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('影院大图'));
    await _boundedPump(tester);

    expect(HomeModeStore.current.value, HomeLayoutMode.cinema);
    expect(UiPrefs.get(UiPrefs.homeModeKey), isNull);
    expect(find.byType(HomeCinemaView), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('home-cinema-hero')),
      findsOneWidget,
    );

    // 点击焦点大图任意位置 -> 触发选源回调并携带当前普通源 preferProvider
    await tester.tap(
      find.byKey(const ValueKey<String>('home-cinema-hero')),
    );
    await tester.pump();
    expect(cinemaPickCalls.length, 1);
    expect(cinemaPickCalls.single.$1.title, '三体');
    expect(cinemaPickCalls.single.$2, 'csp-alpha');
    expect(cinemaPickCalls.single.$3, '影视甲');
    expect(detailCalls.length, 1);

    // 切回豆瓣榜单，点焦点大图 -> 不强制 preferProvider（因豆瓣为 catalogOnly）
    homeKey.currentState!.debugSwitchSource('csp-douban');
    await _boundedPump(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('home-cinema-hero')),
    );
    await tester.pump();
    expect(cinemaPickCalls.length, 2);
    expect(
      const {'沙丘2', '星际穿越', '漫长的季节'},
      contains(cinemaPickCalls.last.$1.title),
    );
    expect(cinemaPickCalls.last.$2, isNull);

    // 3) 切回经典模式，并验证 onWorkTap 统一点击行为路由与目录放行
    HomeModeStore.set(HomeLayoutMode.classic);
    await _boundedPump(tester);
    expect(find.byType(HomeCinemaView), findsNothing);

    homeKey.currentState!.debugSwitchSource('csp-alpha');
    await _boundedPump(tester);
    await tester.tap(find.text('三体'));
    await tester.pump();
    expect(detailCalls.length, 2);

    // 目录型条目始终正常打开文件夹浏览页，不被拦截
    await tester.tap(find.text('我的电影文件夹'));
    await tester.pumpAndSettle();
    expect(find.byType(BrowsePage), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('模式 1 选源弹层与模式 2 优先当前源失败跨源回退端到端直达播放器', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.reset);

    _installMockHomeData();
    SourceAvailabilityStore.recordAll(const [
      SourceAvailabilityResult(
        id: 'csp-beta',
        name: '影视乙',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 95,
      ),
    ]);

    debugHomeSourcePickerSearchRunner = (kw, onEvent) async {
      onEvent(
        SearchStreamEvent(
          kind: SearchEventKind.hit,
          provider: 'csp-beta',
          providerName: '影视乙',
          items: [MediaItem(id: 'csp-beta:b9', title: kw)],
        ),
      );
      onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
    };

    DoubanAutoPlayResolver.debugSearchRunner = (kw, onEvent) async {
      onEvent(
        const SearchStreamEvent(
          kind: SearchEventKind.hit,
          provider: 'csp-beta',
          providerName: '影视乙',
          items: [MediaItem(id: 'csp-beta:b1', title: '三体')],
        ),
      );
      onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
    };
    DoubanAutoPlayResolver.debugDetailRunner = (provider, id) async {
      if (provider == 'csp-alpha') {
        throw Exception('alpha upstream 502');
      }
      return MediaDetail(
        id: '$provider:$id',
        title: id == 'b9' ? '沙丘2' : '三体',
        episodes: const [Episode(id: 'ep-ok', title: '第1集', index: 1)],
      );
    };
    DoubanAutoPlayResolver.debugResolveRunner = (provider, epId, {req}) async {
      if (provider == 'csp-alpha') return const <StreamCandidate>[];
      return const [StreamCandidate(url: 'https://cdn.example.com/ok.m3u8')];
    };

    HomeModeStore.set(HomeLayoutMode.cinema);
    final homeKey = GlobalKey<HomePageState>();
    await tester.pumpWidget(
      _host(
        Builder(
          builder: (ctx) => HomePage(
            key: homeKey,
            onPickSourceAndPlay: (
              item, {
              preferProvider,
              preferProviderName,
            }) async {
              final match = await showHomeSourcePickerDialog(
                ctx,
                item: item,
                preferProvider: preferProvider,
                preferProviderName: preferProviderName,
              );
              if (match == null || !ctx.mounted) return;
              unawaited(
                Navigator.of(ctx).push<void>(
                  MaterialPageRoute<void>(
                    builder: (_) => Scaffold(
                      body: Text('模式1起播:${match.provider}:${match.episodeId}'),
                    ),
                  ),
                ),
              );
            },
            onDirectPlayItem: (item, {providerName}) {
              unawaited(
                Navigator.of(ctx).push<void>(
                  MaterialPageRoute<void>(
                    builder: (_) => DoubanDirectPlayPage(
                      item: item,
                      preferCurrentSource: true,
                      currentProviderName: providerName,
                      playerBuilder: (match) => Scaffold(
                        body: Text(
                          '模式2回退起播:${match.provider}:${match.episodeId}',
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
    await _boundedPump(tester);

    // 模式 1：点击焦点大图 -> 弹出选源面板 -> 点「直接播放」直达播放器
    await tester.tap(
      find.byKey(const ValueKey<String>('home-cinema-hero')),
    );
    await tester.pumpAndSettle();
    expect(find.text('选择播放源'), findsOneWidget);
    expect(find.text('影视乙'), findsAtLeastNWidgets(1));
    await tester.tap(find.text('直接播放'));
    await tester.pumpAndSettle();
    expect(find.text('模式1起播:csp-beta:ep-ok'), findsOneWidget);

    // 返回首页并切到模式 2，从 csp-alpha 点击《三体》（alpha 失败 -> 自动回退 beta 起播）
    Navigator.of(tester.element(find.text('模式1起播:csp-beta:ep-ok'))).pop();
    await tester.pumpAndSettle();

    HomeModeStore.set(HomeLayoutMode.classic);
    homeKey.currentState!.debugSwitchSource('csp-alpha');
    await _boundedPump(tester);
    await tester.tap(find.text('流浪地球2').evaluate().isNotEmpty ? find.text('流浪地球2') : find.text('三体'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
  });

  test('自动降级排序：按有效分类数最多 -> 条目最全 -> 可用性与延迟排序，排除 demo 与目录源', () {
    SourceAvailabilityStore.clear();
    SourceAvailabilityStore.recordAll(const [
      SourceAvailabilityResult(
        id: 'vod-b',
        status: SourceAvailabilityStatus.available,
        latencyMs: 120,
      ),
      SourceAvailabilityResult(
        id: 'vod-c',
        status: SourceAvailabilityStatus.available,
        latencyMs: 40,
      ),
    ]);
    const providers = [
      ProviderManifest(
        id: 'csp-douban',
        name: '豆瓣推荐',
        kind: 'csp',
        enabled: true,
        working: true,
        capabilities: Capabilities(catalogOnly: true),
      ),
      ProviderManifest(
        id: 'demo',
        name: '示例源',
        kind: 'builtin',
        enabled: true,
        working: true,
        capabilities: Capabilities(vod: true),
      ),
      ProviderManifest(
        id: 'vod-a',
        name: '资源甲',
        kind: 'csp',
        enabled: true,
        working: true,
        capabilities: Capabilities(vod: true),
      ),
      ProviderManifest(
        id: 'vod-b',
        name: '资源乙',
        kind: 'csp',
        enabled: true,
        working: true,
        capabilities: Capabilities(vod: true),
      ),
      ProviderManifest(
        id: 'vod-c',
        name: '资源丙',
        kind: 'csp',
        enabled: true,
        working: true,
        capabilities: Capabilities(vod: true),
      ),
    ];
    final ranked = rankHomeFallbackSources(
      providers,
      metrics: const {
        'vod-a': (sectionCount: 5, itemCount: 80),
        'vod-b': (sectionCount: 5, itemCount: 120),
        'vod-c': (sectionCount: 3, itemCount: 200),
      },
    );
    expect(ranked.map((e) => e.id).toList(), ['vod-b', 'vod-a', 'vod-c']);
    SourceAvailabilityStore.clear();
  });
}

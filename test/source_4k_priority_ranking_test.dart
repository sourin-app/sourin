import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide Page;
import 'package:sourin_spike/core/douban_autoplay_resolver.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/search_page.dart';
import 'package:sourin_spike/ui/tokens.dart';
import 'package:sourin_spike/ui/widgets/line_quality_builder.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/source_switch_dialog.dart';
import 'package:sourin_spike/ui/widgets/work_source_detail_page.dart';

Widget _host(
  Widget child, {
  Brightness brightness = Brightness.dark,
  Size size = const Size(1200, 800),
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
    UiPrefs.debugResetForTest();
    SourceQualityCache.debugReset();
    EntryQualityCache.debugReset();
    SourceAvailabilityStore.clear();
    SourceOriginRegistry.debugReset();
    WorkCoverCache.debugClear();
    DoubanAutoPlayResolver.debugResetRunners();
    WorkSourceDetailPage.debugResetRunners();
    LineQualityBuilder.debugProbeRunner = null;
    LineQualityBuilder.debugClearCache();
    debugSetSwitchSearchRunner(null);
  });

  tearDown(() {
    debugSetSwitchSearchRunner(null);
    LineQualityBuilder.debugProbeRunner = null;
    LineQualityBuilder.debugClearCache();
    WorkSourceDetailPage.debugResetRunners();
    DoubanAutoPlayResolver.debugResetRunners();
    WorkCoverCache.debugClear();
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    EntryQualityCache.debugReset();
    SourceQualityCache.debugReset();
    UiPrefs.debugResetForTest();
  });

  group('parseQualityHeightFromText 与 SourceQualityCache.compareRankedSource', () {
    test('正确解析 4K/2K/1080P/蓝光/720P/HD 且不误伤普通英文单词', () {
      expect(parseQualityHeightFromText('超清4K'), 2160);
      expect(parseQualityHeightFromText('臻享4K'), 2160);
      expect(parseQualityHeightFromText('搜 4K 片库'), 2160);
      expect(parseQualityHeightFromText('立播 · 4K片库'), 2160);
      expect(parseQualityHeightFromText('2160P'), 2160);
      expect(parseQualityHeightFromText('2K 极清'), 1440);
      expect(parseQualityHeightFromText('1440P'), 1440);
      expect(parseQualityHeightFromText('蓝光秒播'), 1080);
      expect(parseQualityHeightFromText('FHD 1080P'), 1080);
      expect(parseQualityHeightFromText('720P'), 720);
      expect(parseQualityHeightFromText('HD中字'), 720);
      expect(parseQualityHeightFromText('SeedHub shadow github'), 0);
    });

    test('名称/备注带 4K 优先于普通与仅网页浏览源，实测 4K 优先于仅名称声明 4K', () {
      SourceAvailabilityStore.recordAll(const [
        SourceAvailabilityResult(
          id: 'src-webonly',
          name: '仅网页源',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 20,
        ),
        SourceAvailabilityResult(
          id: 'src-login',
          name: '需登录 4K 片库',
          status: SourceAvailabilityStatus.loginRequired,
          reachable: true,
          latencyMs: 30,
        ),
        SourceAvailabilityResult(
          id: 'src-normal',
          name: '普通极速源',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 40,
        ),
        SourceAvailabilityResult(
          id: 'src-bluray',
          name: '蓝光秒播',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 50,
        ),
        SourceAvailabilityResult(
          id: 'src-4k-hint',
          name: '搜 4K 片库',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 60,
        ),
        SourceAvailabilityResult(
          id: 'src-4k-measured',
          name: '普通名但实测4K',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 120,
        ),
        SourceAvailabilityResult(
          id: 'src-dead',
          name: '失效 4K 源',
          status: SourceAvailabilityStatus.unavailable,
          reachable: false,
          latencyMs: 10,
        ),
      ]);

      // 宽银幕 4K（3840x1888 -> 2160）写入条目级实测缓存；同源另一部影片不得被串味
      expect(
        SourceQualityCache.recordMeasuredHeight(
          'src-4k-measured',
          width: 3840,
          height: 1888,
        ),
        isTrue,
      );
      expect(
        SourceQualityCache.recordMeasuredHeight(
          'src-4k-measured',
          width: 1920,
          height: 1080,
        ),
        isFalse,
      );
      expect(SourceQualityCache.of('src-4k-measured')?.maxHeight, 2160);

      expect(
        EntryQualityCache.recordMeasured(
          'src-4k-measured',
          'movie-1',
          width: 3840,
          height: 1888,
        ),
        isTrue,
      );

      final items = <({String id, String mediaId, List<String?> hints})>[
        (id: 'src-dead', mediaId: 'dead-1', hints: ['失效 4K 源', '4K']),
        (id: 'src-webonly', mediaId: 'web-1', hints: ['极速影院', '仅网页浏览']),
        (id: 'src-login', mediaId: 'login-1', hints: ['需登录 4K 片库', '4K']),
        (id: 'src-normal', mediaId: 'norm-1', hints: ['普通极速源']),
        (id: 'src-bluray', mediaId: 'br-1', hints: ['蓝光秒播']),
        (id: 'src-4k-hint', mediaId: 'hint-1', hints: ['搜 4K 片库']),
        (id: 'src-4k-measured', mediaId: 'movie-1', hints: ['普通源']),
      ];

      items.sort(
        (a, b) => SourceQualityCache.compareRankedSource(
          a: a.id,
          b: b.id,
          mediaIdA: a.mediaId,
          mediaIdB: b.mediaId,
          hintsA: a.hints,
          hintsB: b.hints,
        ),
      );

      expect(
        items.map((e) => e.id).toList(),
        [
          'src-4k-measured',
          'src-4k-hint',
          'src-bluray',
          'src-normal',
          'src-login',
          'src-webonly',
          'src-dead',
        ],
      );
    });

    test('源在电影 1 测出 4K 后不跨影片串味，但电影 2 实测 720P 严格优先于仅备注 4K 的未实测源', () {
      SourceAvailabilityStore.recordAll(const [
        SourceAvailabilityResult(
          id: 'src-pangniu',
          name: '胖妞 · 蓝光秒播',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 25,
        ),
        SourceAvailabilityResult(
          id: 'src-duoduo',
          name: '多多 · 4K臻享',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 80,
        ),
      ]);

      // 电影 1 在胖妞测出 4K，写入源级与电影 1 条目级缓存
      SourceQualityCache.recordMeasuredHeight(
        'src-pangniu',
        width: 3840,
        height: 2160,
      );
      EntryQualityCache.recordMeasured(
        'src-pangniu',
        'movie-1',
        width: 3840,
        height: 2160,
      );

      // 电影 2 双方均尚未实测：胖妞备注 HD中字，多多备注 4K -> 多多按备注排在前面（电影 1 的 4K 不串味）
      final unmeasuredOrder = [
        (id: 'src-pangniu', mediaId: 'movie-2', hints: ['HD中字']),
        (id: 'src-duoduo', mediaId: 'movie-2', hints: ['4K']),
      ]..sort(
          (a, b) => SourceQualityCache.compareRankedSource(
            a: a.id,
            b: b.id,
            mediaIdA: a.mediaId,
            mediaIdB: b.mediaId,
            hintsA: a.hints,
            hintsB: b.hints,
          ),
        );
      expect(
        unmeasuredOrder.map((e) => e.id).toList(),
        ['src-duoduo', 'src-pangniu'],
      );

      // 电影 2 胖妞实测 720P 后，已实测源严格优先于仅备注 4K 的未实测源
      EntryQualityCache.recordMeasured(
        'src-pangniu',
        'movie-2',
        width: 1280,
        height: 720,
      );
      final measuredOrder = [
        (id: 'src-pangniu', mediaId: 'movie-2', hints: ['HD中字']),
        (id: 'src-duoduo', mediaId: 'movie-2', hints: ['4K']),
      ]..sort(
          (a, b) => SourceQualityCache.compareRankedSource(
            a: a.id,
            b: b.id,
            mediaIdA: a.mediaId,
            mediaIdB: b.mediaId,
            hintsA: a.hints,
            hintsB: b.hints,
          ),
        );
      expect(
        measuredOrder.map((e) => e.id).toList(),
        ['src-pangniu', 'src-duoduo'],
      );

      // 当多多也在电影 2 实测 4K 后，双方均有实测则按实测画质 4K > 720P 排序
      EntryQualityCache.recordMeasured(
        'src-duoduo',
        'movie-2',
        width: 3840,
        height: 2160,
      );
      final bothMeasuredOrder = [
        (id: 'src-pangniu', mediaId: 'movie-2', hints: ['HD中字']),
        (id: 'src-duoduo', mediaId: 'movie-2', hints: ['4K']),
      ]..sort(
          (a, b) => SourceQualityCache.compareRankedSource(
            a: a.id,
            b: b.id,
            mediaIdA: a.mediaId,
            mediaIdB: b.mediaId,
            hintsA: a.hints,
            hintsB: b.hints,
          ),
        );
      expect(
        bothMeasuredOrder.map((e) => e.id).toList(),
        ['src-duoduo', 'src-pangniu'],
      );
    });

    test('未解析直链的分享源排在直连可播之后、需登录源之前，实测直链后不降权', () {
      final items = <({
        String id,
        String mediaId,
        bool share,
        bool needsLogin,
        List<String?> hints,
      })>[
        (
          id: 'src-login',
          mediaId: 'm1',
          share: true,
          needsLogin: true,
          hints: const ['4K'],
        ),
        (
          id: 'src-share',
          mediaId: 'm1',
          share: true,
          needsLogin: false,
          hints: const ['4K'],
        ),
        (
          id: 'src-direct',
          mediaId: 'm1',
          share: false,
          needsLogin: false,
          hints: const [],
        ),
      ];
      items.sort(
        (a, b) => SourceQualityCache.compareRankedSource(
          a: a.id,
          b: b.id,
          mediaIdA: a.mediaId,
          mediaIdB: b.mediaId,
          hintsA: a.hints,
          hintsB: b.hints,
          needsLoginA: a.needsLogin,
          needsLoginB: b.needsLogin,
          unprobedShareA: a.share,
          unprobedShareB: b.share,
        ),
      );
      expect(
        items.map((e) => e.id).toList(),
        ['src-direct', 'src-share', 'src-login'],
      );

      // 分享源若已有实测直链画质，不再按未解析链接降权
      EntryQualityCache.recordMeasured(
        'src-share',
        'm1',
        width: 3840,
        height: 2160,
      );
      items.sort(
        (a, b) => SourceQualityCache.compareRankedSource(
          a: a.id,
          b: b.id,
          mediaIdA: a.mediaId,
          mediaIdB: b.mediaId,
          hintsA: a.hints,
          hintsB: b.hints,
          needsLoginA: a.needsLogin,
          needsLoginB: b.needsLogin,
          unprobedShareA: a.share,
          unprobedShareB: b.share,
        ),
      );
      expect(
        items.map((e) => e.id).toList(),
        ['src-share', 'src-direct', 'src-login'],
      );
    });
  });

  group('影视详情页 4K 优先排序与探测反哺', () {
    testWidgets('直连实测源排在未实测/需登录/仅网页之前，且名称含 4K 不再虚标抬档', (
      tester,
    ) async {
      SourceAvailabilityStore.recordAll(const [
        SourceAvailabilityResult(
          id: 'csp-webonly',
          name: '低延迟网页源',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 25,
        ),
        SourceAvailabilityResult(
          id: 'src-login',
          name: '登录 4K 源',
          status: SourceAvailabilityStatus.loginRequired,
          reachable: true,
          latencyMs: 30,
        ),
        SourceAvailabilityResult(
          id: 'csp-normal',
          name: '普通影视源',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 35,
        ),
        SourceAvailabilityResult(
          id: 'csp-sou4k',
          name: '搜 4K 片库',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 90,
        ),
        SourceAvailabilityResult(
          id: 'csp-pangniu',
          name: '胖妞 · 4K',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 120,
        ),
      ]);

      // 胖妞在当前影片（id=5）实测过 4K -> 应排在仅名称声明的「搜 4K 片库」之前
      EntryQualityCache.recordMeasured(
        'csp-pangniu',
        '5',
        width: 3840,
        height: 2160,
      );

      LineQualityBuilder.debugProbeRunner = (
        String provider,
        String contentId,
        Map<String, String> flagEpisodes,
      ) async => <String, LineQualityReading>{
        for (final flag in flagEpisodes.keys)
          if (provider != 'csp-sou4k')
            flag: (
              height: provider == 'csp-normal' ? 1080 : 2160,
              declared: false,
              latencyMs: 55,
              failed: false,
            ),
      };

      final resolver = DoubanAutoPlayResolver(
        detailRunner: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: '触不可及',
          episodes: const [
            Episode(id: 'ep-1', title: '正片', index: 1, flag: 'main'),
          ],
        ),
      );

      await tester.pumpWidget(
        _host(
          WorkSourceDetailPage(
            item: const MediaItem(
              id: 'csp-douban:100',
              provider: 'csp-douban',
              title: '触不可及',
            ),
            resolver: resolver,
            historyRunner: ({limit = 100}) async => const [],
            favoritesRunner: () async => const [],
            providerNameRunner: (id) async => switch (id) {
              'csp-webonly' => '低延迟网页源',
              'src-login' => '登录 4K 源',
              'csp-normal' => '普通影视源',
              'csp-sou4k' => '搜 4K 片库',
              'csp-pangniu' => '胖妞 · 4K',
              _ => id,
            },
            searchRunner: (keyword, onEvent) async {
              onEvent(
                const SearchStreamEvent(
                  kind: SearchEventKind.hit,
                  provider: 'csp-webonly',
                  providerName: '低延迟网页源',
                  items: [
                    MediaItem(
                      id: 'csp-webonly:1',
                      title: '触不可及',
                      note: '仅网页浏览',
                    ),
                  ],
                ),
              );
              onEvent(
                const SearchStreamEvent(
                  kind: SearchEventKind.hit,
                  provider: 'src-login',
                  providerName: '登录 4K 源',
                  items: [MediaItem(id: 'src-login:2', title: '触不可及')],
                ),
              );
              onEvent(
                const SearchStreamEvent(
                  kind: SearchEventKind.hit,
                  provider: 'csp-normal',
                  providerName: '普通影视源',
                  items: [MediaItem(id: 'csp-normal:3', title: '触不可及')],
                ),
              );
              onEvent(
                const SearchStreamEvent(
                  kind: SearchEventKind.hit,
                  provider: 'csp-sou4k',
                  providerName: '搜 4K 片库',
                  items: [MediaItem(id: 'csp-sou4k:4', title: '触不可及')],
                ),
              );
              onEvent(
                const SearchStreamEvent(
                  kind: SearchEventKind.hit,
                  provider: 'csp-pangniu',
                  providerName: '胖妞 · 4K',
                  items: [MediaItem(id: 'csp-pangniu:5', title: '触不可及')],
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

      // 胖妞实测 4K > 普通源预探测实测 1080P > 搜 4K 片库（未实测且无备注画质） > 需登录源 > 仅网页
      expect(leftOf('csp-pangniu'), lessThan(leftOf('csp-normal')));
      expect(leftOf('csp-normal'), lessThan(leftOf('csp-sou4k')));
      expect(leftOf('csp-sou4k'), lessThan(leftOf('src-login')));
      expect(leftOf('src-login'), lessThan(leftOf('csp-webonly')));

      // 实测结果同步写入条目级与源级缓存
      await tester.tap(
        find.byKey(const ValueKey<String>('work-detail-source-csp-normal')),
      );
      await tester.pumpAndSettle();
      expect(SourceQualityCache.of('csp-normal')?.maxHeight, 1080);
      expect(EntryQualityCache.recordOf('csp-normal', '3')?.maxHeight, 1080);
      expect(tester.takeException(), isNull);
    });
  });

  group('播放页换源弹窗 4K 优先排序', () {
    testWidgets('换源弹窗中实测 4K 与备注 4K 源排在普通源与仅网页浏览源前面', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(tester.view.reset);

      SourceAvailabilityStore.recordAll(const [
        SourceAvailabilityResult(
          id: 'src-web',
          name: '仅网页源',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 20,
        ),
        SourceAvailabilityResult(
          id: 'src-std',
          name: '极速影院',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 30,
        ),
        SourceAvailabilityResult(
          id: 'src-4k-hint',
          name: '立播 · 4K片库',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 80,
        ),
        SourceAvailabilityResult(
          id: 'src-4k-measured',
          name: '实测4K源',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 110,
        ),
      ]);
      EntryQualityCache.recordMeasured(
        'src-4k-measured',
        '4',
        width: 3840,
        height: 2160,
      );

      debugSetSwitchSearchRunner((kw, onEvent) async {
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-web',
            providerName: '仅网页源',
            items: [
              MediaItem(id: 'src-web:1', title: '触不可及', note: '仅网页浏览'),
            ],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-std',
            providerName: '极速影院',
            items: [MediaItem(id: 'src-std:2', title: '触不可及')],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-4k-hint',
            providerName: '立播 · 4K片库',
            items: [MediaItem(id: 'src-4k-hint:3', title: '触不可及', note: '4K')],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-4k-measured',
            providerName: '实测4K源',
            items: [MediaItem(id: 'src-4k-measured:4', title: '触不可及')],
          ),
        );
        onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
      });

      final theme = AppTheme.themeFor(Brightness.light);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: Scaffold(
            body: Builder(
              builder: (context) => ui.TextButton(
                onPressed: () {
                  showSourceSwitchDialog(
                    context,
                    title: '触不可及',
                    currentProvider: 'current-src',
                    currentProviderName: '当前源',
                  );
                },
                child: const Text('打开换源'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开换源'));
      await tester.pump();
      await tester.pump(Motion.base);
      await tester.pumpAndSettle();

      double topOf(String text) => tester.getTopLeft(find.text(text)).dy;
      expect(topOf('实测4K源'), lessThan(topOf('立播 · 4K片库')));
      expect(topOf('立播 · 4K片库'), lessThan(topOf('极速影院')));
      expect(topOf('极速影院'), lessThan(topOf('仅网页源')));
      expect(tester.takeException(), isNull);
    });
  });

  group('搜索页 rankHitGroups 与 aggregateSearchHits 4K 优先', () {
    test('同分搜索结果组按 实测4K > 先验4K > 普通 > 仅网页 排序，且聚合主源优选 4K', () {
      EntryQualityCache.recordMeasured(
        'src-measured-4k',
        '4',
        width: 3840,
        height: 2160,
      );
      final groups = <SearchHitGroup>[
        (
          provider: 'src-web',
          name: '网页源',
          items: const [
            MediaItem(id: 'src-web:1', title: '触不可及', note: '仅网页浏览'),
          ],
        ),
        (
          provider: 'src-normal',
          name: '普通影院',
          items: const [
            MediaItem(
              id: 'src-normal:2',
              title: '触不可及',
              cover: 'https://example.com/normal.jpg',
            ),
          ],
        ),
        (
          provider: 'src-hint-4k',
          name: '蜗牛 · 4K片库',
          items: const [
            MediaItem(id: 'src-hint-4k:3', title: '触不可及', note: '超清4K'),
          ],
        ),
        (
          provider: 'src-measured-4k',
          name: '实测源',
          items: const [MediaItem(id: 'src-measured-4k:4', title: '触不可及')],
        ),
      ];

      final ranked = rankHitGroups('触不可及', groups);
      expect(
        ranked.map((g) => g.provider).toList(),
        ['src-measured-4k', 'src-hint-4k', 'src-normal', 'src-web'],
      );

      final works = aggregateSearchHits('触不可及', groups);
      expect(works, hasLength(1));
      expect(works.single.primaryProvider, 'src-measured-4k');
      expect(
        works.single.hits.map((h) => h.provider).toList(),
        ['src-measured-4k', 'src-hint-4k', 'src-normal', 'src-web'],
      );
    });
  });

  group('EntryQualityCache 条目级缓存隔离', () {
    test('同源不同影片独立存储实测画质与无效态，不串台', () {
      expect(
        EntryQualityCache.recordMeasured(
          'csp-pangniu',
          'movie-1',
          width: 3840,
          height: 2160,
          latencyMs: 50,
        ),
        isTrue,
      );
      expect(
        EntryQualityCache.recordMeasured(
          'csp-pangniu',
          'movie-2',
          width: 1280,
          height: 720,
          latencyMs: 80,
        ),
        isTrue,
      );
      expect(
        EntryQualityCache.recordFailed(
          'csp-pangniu',
          'movie-3',
          latencyMs: 120,
        ),
        isTrue,
      );

      expect(EntryQualityCache.recordOf('csp-pangniu', 'movie-1')?.badgeLabel, '4K');
      expect(EntryQualityCache.recordOf('csp-pangniu', 'movie-2')?.badgeLabel, '720P');
      expect(EntryQualityCache.recordOf('csp-pangniu', 'movie-3')?.badgeLabel, '无效');
      expect(EntryQualityCache.recordOf('csp-pangniu', 'movie-4'), isNull);
    });
  });

  group('清晰度优先于集数三端一致性与高画质线路优先探测', () {
    testWidgets('搜索页、换源弹窗、影视详情页在清晰度 > 集数规则下排序完全一致', (tester) async {
      SourceAvailabilityStore.recordAll(const [
        SourceAvailabilityResult(
          id: 'src-4k-few',
          name: '极清少集源',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 90,
        ),
        SourceAvailabilityResult(
          id: 'src-4k-long',
          name: '极清长源',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 110,
        ),
        SourceAvailabilityResult(
          id: 'src-1080-long',
          name: '蓝光全集源',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 40,
        ),
        SourceAvailabilityResult(
          id: 'src-plain-huge',
          name: '普通超长源',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 20,
        ),
        SourceAvailabilityResult(
          id: 'src-login-4k',
          name: '登录4K源',
          status: SourceAvailabilityStatus.loginRequired,
          reachable: true,
          latencyMs: 15,
        ),
      ]);

      EntryQualityCache.recordMeasured('src-4k-few', '1', height: 2160);
      EntryQualityCache.recordMeasured('src-4k-long', '1', height: 2160);
      EntryQualityCache.recordMeasured('src-1080-long', '1', height: 1080);
      EntryQualityCache.recordMeasured('src-login-4k', '1', height: 2160);

      final rawGroups = <SearchHitGroup>[
        (
          provider: 'src-plain-huge',
          name: '普通超长源',
          items: const [
            MediaItem(id: 'src-plain-huge:1', title: '沧元图', note: '全200集'),
          ],
        ),
        (
          provider: 'src-login-4k',
          name: '登录4K源',
          items: const [
            MediaItem(id: 'src-login-4k:1', title: '沧元图', note: '全200集'),
          ],
        ),
        (
          provider: 'src-1080-long',
          name: '蓝光全集源',
          items: const [
            MediaItem(id: 'src-1080-long:1', title: '沧元图', note: '全50集'),
          ],
        ),
        (
          provider: 'src-4k-few',
          name: '极清少集源',
          items: const [
            MediaItem(id: 'src-4k-few:1', title: '沧元图', note: '全3集'),
          ],
        ),
        (
          provider: 'src-4k-long',
          name: '极清长源',
          items: const [
            MediaItem(id: 'src-4k-long:1', title: '沧元图', note: '全19集'),
          ],
        ),
      ];

      const expectedOrder = [
        'src-4k-long',
        'src-4k-few',
        'src-1080-long',
        'src-plain-huge',
        'src-login-4k',
      ];

      // 1. 搜索页排序
      final searchRanked = rankHitGroups('沧元图', rawGroups);
      expect(searchRanked.map((g) => g.provider).toList(), expectedOrder);

      final works = aggregateSearchHits('沧元图', rawGroups);
      expect(works, hasLength(1));
      expect(works.single.hits.map((h) => h.provider).toList(), expectedOrder);

      // 2. 换源弹窗排序
      final switchCandidates = [
        for (final g in rawGroups)
          SwitchCandidate(
            provider: g.provider,
            providerName: g.name,
            items: g.items,
            score: rankedMediaScore(
              '沧元图',
              g.items.single,
              200,
              provider: g.provider,
            ),
            needsLogin: g.provider == 'src-login-4k',
          ),
      ];
      final switchRanked = rankSwitchCandidates(switchCandidates, keyword: '沧元图');
      expect(switchRanked.map((c) => c.provider).toList(), expectedOrder);

      // 3. 影视详情页候选源排序（与搜索页/换源弹窗完全一致）
      final resolver = DoubanAutoPlayResolver(
        detailRunner: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: '沧元图',
          sources: const [PlaySource(code: 'L1', title: '默认线路')],
          episodes: const [Episode(id: 'ep1', flag: 'L1', title: '第1集')],
        ),
      );
      await tester.pumpWidget(
        _host(
          WorkSourceDetailPage(
            item: const MediaItem(
              id: 'csp-douban:200',
              provider: 'csp-douban',
              title: '沧元图',
            ),
            resolver: resolver,
            historyRunner: ({limit = 100}) async => const [],
            favoritesRunner: () async => const [],
            providerNameRunner: (id) async => switch (id) {
              'src-4k-few' => '极清少集源',
              'src-4k-long' => '极清长源',
              'src-1080-long' => '蓝光全集源',
              'src-plain-huge' => '普通超长源',
              'src-login-4k' => '登录4K源',
              _ => id,
            },
            searchRunner: (keyword, onEvent) async {
              for (final g in rawGroups) {
                onEvent(
                  SearchStreamEvent(
                    kind: SearchEventKind.hit,
                    provider: g.provider,
                    providerName: g.name,
                    items: g.items,
                  ),
                );
              }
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
      expect(leftOf('src-4k-long'), lessThan(leftOf('src-4k-few')));
      expect(leftOf('src-4k-few'), lessThan(leftOf('src-1080-long')));
      expect(leftOf('src-1080-long'), lessThan(leftOf('src-plain-huge')));
      expect(leftOf('src-plain-huge'), lessThan(leftOf('src-login-4k')));
    });

    test('prioritizeLinesByQualityHint 将排在后面的自建4K/蓝光线路置顶，并尊重 preferredCode', () {
      final lines = [
        for (var i = 1; i <= 8; i++) PlaySource(code: 'line-$i', title: '极速线路$i'),
        const PlaySource(code: 'line-1080', title: '蓝光1080P'),
        const PlaySource(code: 'line-4k', title: '自建4K'),
        const PlaySource(code: 'line-720', title: '高清720P'),
      ];

      final byHint = prioritizeLinesByQualityHint<PlaySource>(
        lines,
        codeOf: (s) => s.code,
        labelOf: (s) => s.title,
      );
      expect(
        byHint.take(4).map((s) => s.code).toList(),
        ['line-4k', 'line-1080', 'line-720', 'line-1'],
      );
      // 截断前 6 条时，原排在第 10 位的自建4K 不会被截断漏掉
      expect(byHint.take(6).map((s) => s.code), contains('line-4k'));

      // 显式 preferredCode 置顶优先于其余画质提示排序
      final withPreferred = prioritizeLinesByQualityHint<PlaySource>(
        lines,
        codeOf: (s) => s.code,
        labelOf: (s) => s.title,
        preferredCode: 'line-3',
      );
      expect(
        withPreferred.take(4).map((s) => s.code).toList(),
        ['line-3', 'line-4k', 'line-1080', 'line-720'],
      );
    });

    testWidgets('换源弹窗探测 11 条线路时优先覆盖排在后面的自建4K 并回传 preferredSourceCode', (tester) async {
      debugSetSwitchSearchRunner((_, emit) async {
        emit(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'multi-line-src',
            providerName: '多线路源',
            items: [
              MediaItem(id: 'multi-line-src:164329', title: '测试剧集', note: '更新至10集'),
            ],
          ),
        );
      });

      final elevenSources = [
        for (var i = 1; i <= 9; i++) PlaySource(code: 'l$i', title: '普通线路$i'),
        const PlaySource(code: 'l4k', title: '自建4K'),
        const PlaySource(code: 'l10', title: '备用线路10'),
      ];
      DoubanAutoPlayResolver.debugDetailRunner = (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '测试剧集',
        sources: elevenSources,
      );
      DoubanAutoPlayResolver.debugEpisodesRunner = (provider, id, code) async => [
        Episode(id: '$code-ep1', flag: code, title: '第1集'),
      ];

      final probedCodes = <String>[];
      LineQualityBuilder.debugProbeRunner = (provider, id, lines) async {
        probedCodes.addAll(lines.keys);
        return {
          for (final code in lines.keys)
            code: (
              height: code == 'l4k' ? 2160 : 720,
              declared: false,
              latencyMs: code == 'l4k' ? 60 : 30,
              failed: false,
            ),
        };
      };

      SwitchPick? picked;
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (ctx) => TextButton(
              onPressed: () async {
                picked = await showSourceSwitchDialog(
                  ctx,
                  title: '测试剧集',
                  currentProvider: 'other-src',
                  episodeIndex: 0,
                );
              },
              child: const Text('打开换源'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开换源'));
      await tester.pumpAndSettle();

      // 原排在第 10 位的自建4K 线路必须被优先置顶纳入前 6 条探测，而不是被截断
      expect(probedCodes, contains('l4k'));
      expect(EntryQualityCache.recordOf('multi-line-src', '164329')?.maxHeight, 2160);
      expect(EntryQualityCache.recordOf('multi-line-src', '164329')?.bestLineCode, 'l4k');

      await tester.tap(find.text('多线路源'));
      await tester.pumpAndSettle();
      expect(picked, isNotNull);
      expect(picked!.provider, 'multi-line-src');
      expect(picked!.preferredSourceCode, 'l4k');
    });
  });
}

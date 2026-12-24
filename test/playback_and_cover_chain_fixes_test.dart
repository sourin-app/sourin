import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide Page;
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/douban_autoplay_resolver.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/browse_page.dart';
import 'package:sourin_spike/ui/player/nonmedia_guard.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/widgets/my_shelf.dart';
import 'package:sourin_spike/ui/widgets/poster_card.dart';
import 'package:sourin_spike/ui/widgets/work_source_detail_page.dart';

class _AllowLocalHttpOverrides extends HttpOverrides {}

Widget _themedHost(Widget child, {Size size = const Size(1080, 800)}) {
  final theme = AppTheme.themeFor(Brightness.dark);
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
  group('Player non-media automatic line fallback', () {
    const episodes = <Episode>[
      Episode(id: 'o1', title: '第1集', index: 0, flag: '官链A'),
      Episode(id: 'o2', title: '第2集', index: 1, flag: '官链A'),
      Episode(id: 'd1', title: '第1集', index: 2, flag: '直链B'),
      Episode(id: 'd2', title: '第2集', index: 3, flag: '直链B'),
      Episode(id: 'c1', title: 'SP特别篇', index: 4, flag: '备用C'),
    ];

    test('skips failed non-media lines in order and stops once all lines are tried', () {
      final skipped = <String>{};

      final firstFallback = pickNextNonMediaFallbackFlag(
        episodes: episodes,
        currentFlag: '官链A',
        skippedFlags: skipped,
        explicitUserFlagPick: false,
      );
      expect(firstFallback, '直链B');
      expect(skipped, {'官链A'});

      final epOnB = pickEpisodeForLineSwitch(
        currentEpisode: episodes[1], // 第2集 on 官链A
        episodes: episodes,
        targetFlag: firstFallback!,
        fallbackToFirst: true,
      );
      expect(epOnB?.id, 'd2');

      final secondFallback = pickNextNonMediaFallbackFlag(
        episodes: episodes,
        currentFlag: '直链B',
        skippedFlags: skipped,
        explicitUserFlagPick: false,
      );
      expect(secondFallback, '备用C');
      expect(skipped, {'官链A', '直链B'});

      // When target line has no matching index/season episode, auto-fallback picks first episode.
      final epOnC = pickEpisodeForLineSwitch(
        currentEpisode: const Episode(id: 's1', title: 'S01E02', flag: '直链B'),
        episodes: const [
          Episode(id: 's1', title: 'S01E02', flag: '直链B'),
          Episode(id: 's2', title: 'S02E01', flag: '备用C'),
        ],
        targetFlag: '备用C',
        fallbackToFirst: true,
      );
      expect(epOnC?.id, 's2');

      final thirdFallback = pickNextNonMediaFallbackFlag(
        episodes: episodes,
        currentFlag: '备用C',
        skippedFlags: skipped,
        explicitUserFlagPick: false,
      );
      expect(thirdFallback, isNull);
      expect(skipped, {'官链A', '直链B', '备用C'});
    });

    test('does not auto-skip when user explicitly selected the line', () {
      final skipped = <String>{};
      final fallback = pickNextNonMediaFallbackFlag(
        episodes: episodes,
        currentFlag: '官链A',
        skippedFlags: skipped,
        explicitUserFlagPick: true,
      );
      expect(fallback, isNull);
      expect(skipped, isEmpty);
    });

    test('integrates with precheckNonMedia HTML rejection to advance to playable m3u8 line', () async {
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = _AllowLocalHttpOverrides();
      addTearDown(() => HttpOverrides.global = previousOverrides);

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.html;
        req.response.write('<html><body>watch page without stream</body></html>');
        await req.response.close();
      });

      final htmlCheck = await precheckNonMedia(
        'http://127.0.0.1:${server.port}/watch.html',
        const {},
      );
      expect(htmlCheck.error, isNotNull);

      final skipped = <String>{};
      final nextFlag = pickNextNonMediaFallbackFlag(
        episodes: episodes,
        currentFlag: '官链A',
        skippedFlags: skipped,
        explicitUserFlagPick: false,
      );
      expect(nextFlag, '直链B');

      final hlsCheck = await precheckNonMedia(
        'http://127.0.0.1:${server.port}/stream.m3u8',
        const {},
      );
      expect(hlsCheck.error, isNull);
    });
  });

  group('Douban cover priority & BrowsePage WorkCoverCache persistence', () {
    setUp(() {
      SourceOriginRegistry.debugReset();
      SourceAvailabilityStore.clear();
      DoubanAutoPlayResolver.debugResetRunners();
      WorkSourceDetailPage.debugResetRunners();
      WorkCoverCache.debugClear();
    });

    tearDown(() {
      WorkSourceDetailPage.debugResetRunners();
      DoubanAutoPlayResolver.debugResetRunners();
      SourceOriginRegistry.debugReset();
      SourceAvailabilityStore.clear();
      WorkCoverCache.debugClear();
    });

    test('DoubanAutoPlayResolver preserves Douban fallbackCover over third-party cover and falls back when empty', () async {
      const doubanCover = 'https://img9.doubanio.com/view/photo/l_ratio_poster/p_douban.jpg';
      const deadThirdPartyCover = 'https://dead-cdn.invalid/yunduo.jpg';

      DoubanAutoPlayResolver makeResolver() => DoubanAutoPlayResolver(
        searchRunner: (keyword, onEvent) async {
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'csp-third',
              providerName: '第三方源',
              items: [
                MediaItem(
                  id: 'csp-third:42',
                  title: '流浪地球',
                  cover: deadThirdPartyCover,
                ),
              ],
            ),
          );
          onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
        },
        detailRunner: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: '流浪地球',
          cover: deadThirdPartyCover,
          episodes: const [Episode(id: 'ep1', title: '正片', index: 1)],
        ),
        resolveRunner: (provider, id, {req}) async => const [
          StreamCandidate(url: 'https://cdn.example.com/movie.m3u8', kind: 'hls'),
        ],
        historyRunner: ({limit = 100}) async => const [],
        enabledProvidersRunner: () async => const <String>{'csp-third'},
      );

      final withDouban = await makeResolver().resolve(
        const MediaItem(
          id: 'douban:1',
          provider: 'csp-douban',
          title: '流浪地球',
          cover: doubanCover,
        ),
      );
      expect(withDouban.match, isNotNull);
      expect(withDouban.match!.cover, doubanCover);
      expect(withDouban.match!.detail.cover, doubanCover);

      final withoutDouban = await makeResolver().resolve(
        const MediaItem(
          id: 'douban:2',
          provider: 'csp-douban',
          title: '流浪地球',
          cover: '',
        ),
      );
      expect(withoutDouban.match, isNotNull);
      expect(withoutDouban.match!.cover, deadThirdPartyCover);
      expect(withoutDouban.match!.detail.cover, deadThirdPartyCover);
    });

    testWidgets('WorkSourceDetailPage preserves widget.item.cover over third-party cover when playing', (tester) async {
      const doubanCover = 'https://img9.doubanio.com/view/photo/l_ratio_poster/p_detail.jpg';
      const thirdPartyCover = 'https://dead-cdn.invalid/source_cover.jpg';
      final played = <DoubanAutoPlayMatch>[];

      final resolver = DoubanAutoPlayResolver(
        detailRunner: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: '三体',
          cover: thirdPartyCover,
          episodes: const [Episode(id: 'e1', title: '第1集', index: 1)],
        ),
      );

      await tester.pumpWidget(
        _themedHost(
          WorkSourceDetailPage(
            item: const MediaItem(
              id: 'csp-alpha:101',
              provider: 'csp-alpha',
              title: '三体',
              cover: doubanCover,
            ),
            preferProvider: 'csp-alpha',
            preferProviderName: '第三方源',
            resolver: resolver,
            historyRunner: ({limit = 100}) async => const [],
            favoritesRunner: () async => const [],
            providerNameRunner: (id) async => '第三方源',
            searchRunner: (keyword, onEvent) async {
              onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
            },
            onPlayEpisode: played.add,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('立即播放'));
      await tester.pumpAndSettle();

      expect(played, hasLength(1));
      expect(played.single.cover, doubanCover);
      expect(played.single.detail.cover, doubanCover);
      expect(
        WorkCoverCache.lookup(provider: 'csp-alpha', id: '101', title: '三体'),
        doubanCover,
      );
    });

    testWidgets('BrowsePage writes item.cover to WorkCoverCache before calling onOpenDetail', (tester) async {
      const browseCover = 'https://img2.doubanio.com/view/photo/l_ratio_poster/p_browse.jpg';
      String? observedCoverInsideCallback;
      final opened = <String>[];

      await tester.pumpWidget(
        _themedHost(
          BrowsePage(
            provider: 'csp-alpha',
            categoryId: 'movie',
            title: '电影',
            pageLoaderForTest: (page) async => const Page<MediaItem>(
              items: [
                MediaItem(
                  id: 'csp-alpha:9001',
                  provider: 'csp-alpha',
                  title: '星际穿越',
                  cover: browseCover,
                ),
              ],
              page: 1,
              pageCount: 1,
            ),
            onOpenDetail: (provider, id) {
              opened.add('$provider:$id');
              observedCoverInsideCallback = WorkCoverCache.lookup(
                provider: provider,
                id: id,
                title: '星际穿越',
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('星际穿越'));
      await tester.pump();

      expect(opened, ['csp-alpha:9001']);
      expect(observedCoverInsideCallback, browseCover);
    });
  });

  group('MyShelf non-current tab cover sync & WorkCoverCache fallback', () {
    late Directory scratch;

    setUp(() async {
      scratch = await Directory.systemTemp.createTemp('my-shelf-cover-sync-');
      DiskCache.debugResetForTest(scratch.path);
      UiPrefs.debugResetForTest(<String, String>{});
      WorkCoverCache.debugClear();
      SourinCore.debugCallAsyncTransport = (command, args) async =>
          switch (command) {
            'list_all_progress' => <dynamic>[],
            'repair_library_covers' => 0,
            'covers_to_durable' || 'covers_to_display' => {
              'items': args!['items'],
            },
            _ => throw UnsupportedError('Unexpected command: $command'),
          };
      debugShelfPreloadOverride = null;
      debugShelfLoadOverride = null;
    });

    tearDown(() async {
      SourinCore.debugCallAsyncTransport = null;
      debugShelfLoadOverride = null;
      debugShelfPreloadOverride = null;
      DiskCache.debugResetForTest();
      UiPrefs.debugResetForTest(<String, String>{});
      WorkCoverCache.debugClear();
      if (await scratch.exists()) {
        await scratch.delete(recursive: true);
      }
    });

    testWidgets('updates non-current history covers in memory and disk while staying on following tab', (tester) async {
      const repairedCover = 'https://img9.doubanio.com/view/photo/l_ratio_poster/p_repaired.jpg';
      const following = [
        Favorite(
          key: 'fixture:follow1',
          provider: 'fixture',
          nativeId: 'follow1',
          title: '追更剧',
          cover: 'https://img9.doubanio.com/view/photo/l_ratio_poster/p_follow.jpg',
          following: true,
        ),
      ];
      const historyWithoutCover = [
        Progress(
          key: 'fixture:hist1:e1',
          provider: 'fixture',
          nativeId: 'hist1',
          title: '历史剧',
          cover: null,
          episodeId: 'e1',
          episodeTitle: '第1集',
          position: 30,
          duration: 100,
        ),
      ];
      const historyWithCover = [
        Progress(
          key: 'fixture:hist1:e1',
          provider: 'fixture',
          nativeId: 'hist1',
          title: '历史剧',
          cover: repairedCover,
          episodeId: 'e1',
          episodeTitle: '第1集',
          position: 30,
          duration: 100,
        ),
      ];

      debugShelfLoadOverride = () async =>
          (const <Favorite>[], following, historyWithoutCover);

      final key = GlobalKey<MyShelfState>();
      await tester.pumpWidget(
        _themedHost(
          AppScaffold(
            child: SingleChildScrollView(
              child: MyShelf(key: key, compact: true),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      expect(find.text('追更剧'), findsOneWidget);

      // While still on ShelfTab.following, history returns same length (1) with repaired cover.
      debugShelfLoadOverride = () async =>
          (const <Favorite>[], following, historyWithCover);
      await tester.runAsync(() => key.currentState!.load());
      await tester.pump();

      // Verify shelf-cache.json on disk persisted the updated cover (not old null cover).
      Map<String, dynamic>? persisted;
      for (var attempt = 0; attempt < 30 && persisted == null; attempt++) {
        await tester.runAsync(() async {
          final entry = await DiskCache.read(kShelfCacheFile);
          final data = entry?.data;
          if (data is Map) {
            final map = Map<String, dynamic>.from(data);
            final histList = map['history'] as List?;
            if (histList != null &&
                histList.isNotEmpty &&
                (histList.first as Map)['cover'] == repairedCover) {
              persisted = map;
              return;
            }
          }
          await Future<void>.delayed(const Duration(milliseconds: 25));
        });
        await tester.pump();
      }
      expect(persisted, isNotNull);
      expect(((persisted!['history'] as List).first as Map)['cover'], repairedCover);

      // Even if a subsequent refresh on tab switch fails, switching to history shows the synced cover.
      debugShelfLoadOverride = () async => (null, null, null);
      await tester.tap(find.text('历史 1'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('历史剧'), findsOneWidget);
      expect(tester.widget<PosterCard>(find.byType(PosterCard)).cover, repairedCover);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('falls back to WorkCoverCache when shelf cover is empty or invalid non-http string', (tester) async {
      const cachedCover = 'https://img9.doubanio.com/view/photo/l_ratio_poster/p_cached.jpg';
      WorkCoverCache.remember(
        provider: 'fixture',
        id: 'hist-invalid',
        title: '无图历史剧',
        cover: cachedCover,
      );

      const history = [
        Progress(
          key: 'fixture:hist-invalid:e1',
          provider: 'fixture',
          nativeId: 'hist-invalid',
          title: '无图历史剧',
          cover: 'not-a-valid-http-url',
          episodeId: 'e1',
          episodeTitle: '第1集',
          position: 50,
          duration: 100,
        ),
      ];
      debugShelfLoadOverride = () async =>
          (const <Favorite>[], const <Favorite>[], history);

      final key = GlobalKey<MyShelfState>();
      await tester.pumpWidget(
        _themedHost(
          AppScaffold(
            child: SingleChildScrollView(
              child: MyShelf(key: key, compact: true),
            ),
          ),
        ),
      );
      await tester.pump();
      key.currentState!.debugSetData(
        following: const [],
        favorites: const [],
        history: history,
        tab: ShelfTab.history,
      );
      await tester.pump();

      expect(find.text('无图历史剧'), findsOneWidget);
      expect(tester.widget<PosterCard>(find.byType(PosterCard)).cover, cachedCover);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 5));
    });
  });
}

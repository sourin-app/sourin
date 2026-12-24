import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/follow_page.dart';
import 'package:sourin_spike/ui/widgets/compact_shelf_card.dart';
import 'package:sourin_spike/ui/widgets/my_shelf.dart';
import 'package:sourin_spike/ui/widgets/poster_card.dart';
import 'package:sourin_spike/ui/widgets/watch_history.dart';

Widget _wrap(Widget child, {Brightness brightness = Brightness.light}) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    builder: (_, c) => AppThemeHost(data: theme, child: c ?? const SizedBox()),
    home: Scaffold(body: child),
  );
}

void main() {
  group('watch_history 追更/收藏进度匹配与格式化', () {
    test('watchProgressSubtitle 与 favoriteProgressSubtitle 保持与历史统一格式', () {
      const pWatching = Progress(
        key: 'provA:w1:e3',
        provider: 'provA',
        nativeId: 'w1',
        title: '星海漫游',
        episodeId: 'e3',
        episodeTitle: '第 3 集',
        position: 900,
        duration: 1800,
        updatedAt: 200,
      );
      const pFinished = Progress(
        key: 'provA:w1:e4',
        provider: 'provA',
        nativeId: 'w1',
        title: '星海漫游',
        episodeId: 'e4',
        episodeTitle: '第 4 集',
        position: 1800,
        duration: 1800,
        finished: true,
        updatedAt: 300,
      );
      const fav = Favorite(
        key: 'provA:w1',
        provider: 'provA',
        nativeId: 'w1',
        title: '星海漫游',
        following: true,
        lastEpisodeTitle: '第 10 集',
      );

      expect(watchProgressSubtitle(pWatching), '第 3 集 · 剩 15 分钟');
      expect(watchProgressSubtitle(pFinished), '第 4 集 · 已看完');
      expect(
        favoriteProgressSubtitle(
          fav,
          progress: pWatching,
          fallbackSubtitle: '第 10 集',
        ),
        '第 3 集 · 剩 15 分钟',
      );
      expect(
        favoriteProgressSubtitle(
          fav,
          progress: null,
          fallbackSubtitle: '剧集',
        ),
        '剧集',
      );
    });

    test('精确匹配优先于跨源同名，在线跨源同名可兜底，本地记录不跨源合并', () {
      const exactFav = Favorite(
        key: 'provA:w1',
        provider: 'provA',
        nativeId: 'w1',
        title: '雾都迷案',
        following: true,
      );
      const crossSourceFav = Favorite(
        key: 'provB:w2',
        provider: 'provB',
        nativeId: 'w2',
        title: '苍穹之下',
        following: false,
      );
      const localFav = Favorite(
        key: 'local:/movies/苍穹之下.mp4',
        provider: 'local',
        nativeId: '/movies/苍穹之下.mp4',
        title: '苍穹之下',
      );

      const pOldExact = Progress(
        key: 'provA:w1:e1',
        provider: 'provA',
        nativeId: 'w1',
        title: '雾都迷案',
        episodeTitle: '第 1 集',
        position: 120,
        duration: 1200,
        updatedAt: 100,
      );
      const pNewExact = Progress(
        key: 'provA:w1:e5',
        provider: 'provA',
        nativeId: 'w1',
        title: '雾都迷案',
        episodeTitle: '第 5 集',
        position: 600,
        duration: 1200,
        updatedAt: 500,
      );
      const pOtherSourceSameTitle = Progress(
        key: 'provC:w9:e2',
        provider: 'provC',
        nativeId: 'w9',
        title: '苍穹之下 (2025) 4K',
        episodeTitle: '第 2 集',
        position: 300,
        duration: 1200,
        updatedAt: 400,
      );

      final matched = latestProgressByFavoriteKey(
        favorites: const [exactFav, crossSourceFav, localFav],
        allProgress: const [pOldExact, pNewExact],
        fallbackHistory: const [pOtherSourceSameTitle],
      );

      expect(matched[exactFav.key]?.episodeTitle, '第 5 集');
      expect(matched[crossSourceFav.key]?.episodeTitle, '第 2 集');
      expect(matched[localFav.key], isNull);

      final same = Map<String, Progress>.from(matched);
      expect(sameProgressMap(matched, same), isTrue);
      same[exactFav.key] = pOldExact;
      expect(sameProgressMap(matched, same), isFalse);
    });
  });

  group('MyShelf 追更/收藏进度统一展示', () {
    testWidgets('首页追更与收藏卡片展示集数+剩余时长与底部进度条，且不出现追更中', (t) async {
      UiPrefs.debugResetForTest();
      debugShelfLoadOverride = () async =>
          (<Favorite>[], <Favorite>[], <Progress>[]);
      addTearDown(() {
        debugShelfLoadOverride = null;
        UiPrefs.debugResetForTest();
      });
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 800);
      addTearDown(t.view.reset);

      final openedDetails = <String>[];
      final key = GlobalKey<MyShelfState>();

      await t.pumpWidget(
        _wrap(
          SingleChildScrollView(
            child: MyShelf(
              key: key,
              compact: true,
              onOpenDetail: (p, id) => openedDetails.add('$p:$id'),
            ),
          ),
        ),
      );
      await t.pump();

      const followingWatched = Favorite(
        key: 'provA:f1',
        provider: 'provA',
        nativeId: 'f1',
        title: '云端行者',
        following: true,
        lastEpisodeTitle: '更新至12集',
      );
      const followingUnwatched = Favorite(
        key: 'provA:f2',
        provider: 'provA',
        nativeId: 'f2',
        title: '未看追更剧',
        following: true,
      );
      const favWatched = Favorite(
        key: 'provB:c1',
        provider: 'provB',
        nativeId: 'c1',
        title: '深海回响',
        kind: 'series',
        following: false,
      );
      const favUnwatched = Favorite(
        key: 'provB:c2',
        provider: 'provB',
        nativeId: 'c2',
        title: '静谧森林',
        kind: 'movie',
        following: false,
      );

      key.currentState!.debugSetData(
        following: const [followingWatched, followingUnwatched],
        favorites: const [favWatched, favUnwatched],
        remaining: const {'provA:f1': 4},
        allProgress: const [
          Progress(
            key: 'provA:f1:e8',
            provider: 'provA',
            nativeId: 'f1',
            title: '云端行者',
            episodeTitle: '第 8 集',
            position: 600,
            duration: 1800,
            updatedAt: 900,
          ),
          Progress(
            key: 'provX:alt:e2',
            provider: 'provX',
            nativeId: 'alt',
            title: '深海回响 1080P',
            episodeTitle: '第 2 集',
            position: 1800,
            duration: 1800,
            finished: true,
            updatedAt: 800,
          ),
        ],
      );
      await t.pump();

      // 追更 tab：有进度的卡片展示集数 + 剩余时长 + 进度条；无进度的不显示「追更中」
      expect(find.text('第 8 集 · 剩 20 分钟'), findsOneWidget);
      expect(find.text('追更中'), findsNothing);
      expect(find.byType(miuix.MiuixLinearProgressIndicator), findsOneWidget);

      await t.tap(find.text('云端行者'));
      await t.pump();
      expect(openedDetails, ['provA:f1']);

      // 切换到收藏 tab：跨源同名收藏命中进度并展示已看完 + 进度条，无记录保持「影片」兜底
      key.currentState!.debugSetData(tab: ShelfTab.favorites);
      await t.pump();
      expect(find.text('第 2 集 · 已看完'), findsOneWidget);
      expect(find.text('影片'), findsOneWidget);
      expect(find.byType(miuix.MiuixLinearProgressIndicator), findsOneWidget);

      // 指纹会随观看进度变化而刷新
      final sigBefore = key.currentState!.debugSignatureForTest();
      key.currentState!.debugSetData(
        allProgress: const [
          Progress(
            key: 'provX:alt:e3',
            provider: 'provX',
            nativeId: 'alt',
            title: '深海回响 1080P',
            episodeTitle: '第 3 集',
            position: 300,
            duration: 1800,
            updatedAt: 1000,
          ),
        ],
      );
      await t.pump();
      expect(key.currentState!.debugSignatureForTest(), isNot(sigBefore));
      expect(find.text('第 3 集 · 剩 25 分钟'), findsOneWidget);

      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 5));
    });
  });

  group('FollowPage 追更/收藏网格进度统一展示', () {
    testWidgets('独立追更页的追更与收藏 tab 展示集数+剩余时长及底部进度条', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);

      final prevTransport = SourinCore.debugCallAsyncTransport;
      addTearDown(() => SourinCore.debugCallAsyncTransport = prevTransport);

      const followingItem = Favorite(
        key: 'fixture:s1',
        provider: 'fixture',
        nativeId: 's1',
        title: '极光纪元',
        following: true,
        lastEpisodeTitle: '更新至10集',
      );
      const favItem = Favorite(
        key: 'fixture:s2',
        provider: 'fixture',
        nativeId: 's2',
        title: '荒野来信',
        following: false,
      );
      const p1 = Progress(
        key: 'fixture:s1:e3',
        provider: 'fixture',
        nativeId: 's1',
        title: '极光纪元',
        episodeId: 'e3',
        episodeTitle: '第 3 集',
        position: 900,
        duration: 1800,
        updatedAt: 500,
      );
      const p2 = Progress(
        key: 'fixture:s2:e1',
        provider: 'fixture',
        nativeId: 's2',
        title: '荒野来信',
        episodeId: 'e1',
        episodeTitle: '第 1 集',
        position: 600,
        duration: 2400,
        updatedAt: 400,
      );

      SourinCore.debugCallAsyncTransport = (command, args) async =>
          switch (command) {
            'list_following_for_ui' => [followingItem.toJson()],
            'list_favorites' => [followingItem.toJson(), favItem.toJson()],
            'list_history' || 'list_all_progress' => [p1.toJson(), p2.toJson()],
            'list_providers' || 'check_updates' => <dynamic>[],
            'total_unread' || 'repair_library_covers' => 0,
            'continue_watching_count' => 2,
            _ => throw UnsupportedError('Unexpected command: $command'),
          };

      await t.pumpWidget(
        _wrap(
          FollowPage(
            onOpenDetail: (_, __) {},
            initialTab: 'following',
          ),
        ),
      );
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));

      // 追更 tab：使用与首页一致的 CompactShelfCard，显示进度副标题与进度条语义节点
      expect(find.text('极光纪元'), findsOneWidget);
      expect(
        find.ancestor(
          of: find.text('极光纪元'),
          matching: find.byType(CompactShelfCard),
        ),
        findsOneWidget,
      );
      expect(find.text('第 3 集 · 剩 15 分钟'), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('观看进度')), findsWidgets);

      // 切到收藏 tab：同样使用 CompactShelfCard 并展示对应观看进度
      t.state<FollowPageState>(find.byType(FollowPage)).showTab('all');
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      expect(find.text('荒野来信'), findsOneWidget);
      expect(
        find.ancestor(
          of: find.text('荒野来信'),
          matching: find.byType(CompactShelfCard),
        ),
        findsOneWidget,
      );
      expect(find.text('第 1 集 · 剩 30 分钟'), findsOneWidget);

      // 切到历史 tab：同样使用 CompactShelfCard
      t.state<FollowPageState>(find.byType(FollowPage)).showTab('continue');
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      expect(find.text('极光纪元'), findsOneWidget);
      expect(
        find.ancestor(
          of: find.text('极光纪元'),
          matching: find.byType(CompactShelfCard),
        ),
        findsOneWidget,
      );

      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 5));
    });
  });

  group('CompactShelfCard 氛围模糊背景', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      testWidgets('有封面时在 ${brightness.name} 主题渲染模糊背景层与可读文本', (t) async {
        await t.pumpWidget(
          _wrap(
            Center(
              child: SizedBox(
                width: CompactShelfCard.width,
                child: CompactShelfCard(
                  title: '星际远航',
                  cover: 'https://example.invalid/poster.jpg',
                  subtitle: '第 6 集 · 剩 18 分钟',
                  percent: 62,
                  unread: 2,
                  onTap: () {},
                ),
              ),
            ),
            brightness: brightness,
          ),
        );
        await t.pump();

        expect(
          find.byKey(const ValueKey('compact-shelf-card-backdrop')),
          findsOneWidget,
        );
        expect(find.byType(ImageFiltered), findsOneWidget);
        expect(find.text('星际远航'), findsOneWidget);
        expect(find.text('第 6 集 · 剩 18 分钟'), findsOneWidget);
        expect(find.byType(miuix.MiuixLinearProgressIndicator), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    }

    testWidgets('无封面时走轻主题渐变兜底，不挂载模糊封面层', (t) async {
      await t.pumpWidget(
        _wrap(
          Center(
            child: SizedBox(
              width: CompactShelfCard.width,
              child: CompactShelfCard(
                title: '无封面作品',
                subtitle: '影片',
                onTap: () {},
              ),
            ),
          ),
        ),
      );
      await t.pump();

      expect(
        find.byKey(const ValueKey('compact-shelf-card-backdrop')),
        findsNothing,
      );
      expect(find.byType(ImageFiltered), findsNothing);
      expect(find.text('无封面作品'), findsOneWidget);
      expect(find.text('影片'), findsOneWidget);
      expect(t.takeException(), isNull);
    });

    testWidgets('悬浮进度条内缩避开海报圆角，并自动抬高右下角更新状态角标防重叠', (t) async {
      await t.pumpWidget(
        _wrap(
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox(
                width: CompactShelfCard.width,
                child: CompactShelfCard(
                  key: const ValueKey('card-with-progress'),
                  title: '带进度作品',
                  releaseStatus: '更新至206集',
                  subtitle: '11 · 剩 17 分钟',
                  percent: 18,
                  onTap: () {},
                ),
              ),
              const SizedBox(width: 16),
              SizedBox(
                width: CompactShelfCard.width,
                child: CompactShelfCard(
                  key: const ValueKey('card-without-progress'),
                  title: '无进度作品',
                  releaseStatus: '更新至206集',
                  subtitle: '剧集',
                  onTap: () {},
                ),
              ),
            ],
          ),
        ),
      );
      await t.pump();

      final withCard = find.byKey(const ValueKey('card-with-progress'));
      final withoutCard = find.byKey(const ValueKey('card-without-progress'));
      final progressBar = find.descendant(
        of: withCard,
        matching: find.byKey(const ValueKey('compact-shelf-floating-progress')),
      );
      final badgeWithProgress = find.descendant(
        of: withCard,
        matching: find.byKey(const ValueKey('poster-release-status')),
      );
      final badgeWithoutProgress = find.descendant(
        of: withoutCard,
        matching: find.byKey(const ValueKey('poster-release-status')),
      );
      final posterClip = find.descendant(
        of: withCard,
        matching: find.byType(PosterCard),
      );

      expect(progressBar, findsOneWidget);
      expect(badgeWithProgress, findsOneWidget);
      expect(badgeWithoutProgress, findsOneWidget);

      final posterRect = t.getRect(posterClip);
      final progressRect = t.getRect(progressBar);
      final badgeWithRect = t.getRect(badgeWithProgress);
      final badgeWithoutRect = t.getRect(badgeWithoutProgress);

      // 悬浮进度条内缩于海报内部，不被海报底边和圆角裁切
      expect(progressRect.left, greaterThan(posterRect.left));
      expect(progressRect.right, lessThan(posterRect.right));
      expect(progressRect.bottom, lessThan(posterRect.bottom));
      // 有进度条时角标位于进度条上方且不重叠，且高于无进度条卡片的角标
      expect(badgeWithRect.bottom, lessThan(progressRect.top));
      expect(badgeWithRect.bottom, lessThan(badgeWithoutRect.bottom));
      expect(t.takeException(), isNull);
    });
  });
}

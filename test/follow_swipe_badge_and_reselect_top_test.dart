import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/shell.dart';
import 'package:sourin_spike/ui/follow_page.dart';
import 'package:sourin_spike/ui/live_page.dart';
import 'package:sourin_spike/ui/scroll_to_top.dart';
import 'package:sourin_spike/ui/tokens.dart';
import 'package:sourin_spike/ui/widgets/episode_strip.dart';
import 'package:sourin_spike/ui/widgets/live_embedded_player.dart';
import 'package:sourin_spike/ui/widgets/poster_card.dart';
import 'package:sourin_spike/ui/widgets/shelf_tabs.dart';

import 'support/library_load_fixture.dart';
import 'support/miuix_finders.dart';

Favorite _series(int i) => Favorite(
  key: 'fixture:show$i',
  provider: 'fixture',
  nativeId: 'show$i',
  title: '追更作品$i',
  following: true,
  lastEpisodeCount: 205,
  lastEpisodeTitle: '第205集',
  unreadCount: 12,
);

Progress _progress(String episode, {bool finished = false}) => Progress(
  key: 'fixture:show0:$episode',
  provider: 'fixture',
  nativeId: 'show0',
  title: '观看记录',
  episodeId: 'opaque-$episode',
  episodeTitle: episode,
  position: 100,
  duration: 100,
  finished: finished,
);

void main() {
  late LibraryReadFixture reads;
  setUp(() {
    Device.overrideKind(DeviceKind.touchOnly);
    DiskCache.debugResetForTest(null);
    UiPrefs.debugResetForTest(<String, String>{});
    reads = LibraryReadFixture(LibraryReadData.named('test'));
    SourinCore.debugCallAsyncTransport = reads.call;
  });
  tearDown(() {
    Device.overrideKind(null);
    DiskCache.debugResetForTest(null);
    UiPrefs.debugResetForTest(<String, String>{});
    SourinCore.debugCallAsyncTransport = null;
  });

  Future<void> mount(WidgetTester tester, Widget page) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 880);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(libraryLoadHost(page));
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
    await pumpLibrary(tester);
  }

  testWidgets('分集记录按最高正片扣减，忽略预告与回看，看完角标清零', (tester) async {
    LibraryReadData data(List<Progress> history) => LibraryReadData(
      favorites: const [],
      following: [_series(0)],
      history: history,
      historyCount: 1,
    );
    reads.use(
      data([_progress('EP203'), _progress('第206集预告'), _progress('第1集')]),
    );
    final key = GlobalKey<FollowPageState>();
    int? total;
    await mount(
      tester,
      FollowPage(key: key, onUnreadChanged: (n) => total = n),
    );
    final badge = find.text('2集未看');
    final status = find.text('更新至205集');
    expect(badge, findsOneWidget);
    expect(status, findsOneWidget);
    expect(total, 2);
    expect(find.textContaining('部有更新'), findsNothing);
    final poster = tester.getRect(find.byType(PosterCard));
    expect(tester.getCenter(badge).dx, greaterThan(poster.center.dx));
    expect(tester.getCenter(badge).dy, lessThan(poster.center.dy));
    expect(tester.getCenter(status).dy, greaterThan(poster.center.dy));
    reads.use(data([_progress('第205集', finished: true), _progress('第2集')]));
    await key.currentState!.loadAll();
    await pumpLibrary(tester);
    expect(total, 0);
    expect(find.textContaining('集未看'), findsNothing);
    expect(status, findsOneWidget);
  });

  testWidgets('左右滑动与点击标签同步切换追更、收藏、历史及实际卡片', (tester) async {
    await mount(tester, const FollowPage());
    final pages = find.byType(PageView);
    void check(int index, String title) {
      expect(tester.widget<ShelfTabs>(find.byType(ShelfTabs)).selected, index);
      expect(find.text(title).hitTestable(), findsOneWidget);
    }

    check(0, 'test following title');
    await tester.drag(pages, const Offset(-320, 0));
    await tester.pumpAndSettle();
    check(1, 'test favorites title');
    await tester.drag(pages, const Offset(-320, 0));
    await tester.pumpAndSettle();
    check(2, 'test history title');
    await tester.drag(pages, const Offset(320, 0));
    await tester.pumpAndSettle();
    check(1, 'test favorites title');
    await tester.tap(find.text('追更 1'));
    await tester.pumpAndSettle();
    check(0, 'test following title');
    await tester.tap(find.text('历史 1'));
    await tester.pumpAndSettle();
    check(2, 'test history title');
  });

  testWidgets('加载未完成时切到历史，数据返回后内容和标签保持一致', (tester) async {
    final held = reads.hold();
    final key = GlobalKey<FollowPageState>();
    await mount(tester, FollowPage(key: key));
    expect(find.byType(PageView), findsNothing);
    expect(key.currentState!.showTab('continue'), isTrue);
    held.complete(reads.current);
    await pumpLibrary(tester);
    expect(tester.widget<ShelfTabs>(find.byType(ShelfTabs)).selected, 2);
    expect(find.text('test history title').hitTestable(), findsOneWidget);
  });

  testWidgets('关闭动画时重按立即回顶，离开页面后注销回调', (tester) async {
    reads.use(
      LibraryReadData(
        favorites: const [],
        following: List.generate(40, _series),
        history: const [],
        historyCount: 0,
      ),
    );
    await mount(
      tester,
      const MediaQuery(
        data: MediaQueryData(size: Size(400, 880), disableAnimations: true),
        child: FollowPage(),
      ),
    );
    final state = tester.state<FollowPageState>(find.byType(FollowPage));
    state.activeScrollController.jumpTo(360);
    expect(state.activeScrollController.offset, 360);
    TabScrollToTopRegistry.dispatch(AppTab.follow);
    expect(state.activeScrollController.offset, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    TabScrollToTopRegistry.dispatch(AppTab.follow);
    expect(tester.takeException(), isNull);
  });

  testWidgets('实际底栏切换不回顶，重按追更仅平滑回顶当前子页', (tester) async {
    reads.use(
      LibraryReadData(
        favorites: List.generate(40, _series),
        following: List.generate(40, _series),
        history: const [],
        historyCount: 0,
      ),
    );
    final oldSkip = debugSkipPlayerCreation;
    debugSkipPlayerCreation = true;
    addTearDown(() => debugSkipPlayerCreation = oldSkip);
    await mount(tester, ShellPage(key: debugShellKey));
    final item = miuixNavigationItem(AppTab.follow.label);
    var count = 0;
    addTearDown(TabScrollToTopRegistry.register(AppTab.follow, () => count++));
    await tester.tap(item);
    await pumpLibrary(tester);
    expect(debugShellKey.currentState!.debugCurrentTab, AppTab.follow);
    expect(count, 0);
    final state = tester.state<FollowPageState>(find.byType(FollowPage));
    await tester.drag(find.byType(GridView).first, const Offset(0, -460));
    await tester.pumpAndSettle();
    final before = state.activeScrollController.offset;
    expect(before, greaterThan(200));
    await tester.tap(find.text('收藏 40'));
    await tester.pumpAndSettle();
    expect(state.activeScrollController.offset, 0);
    await tester.drag(find.byType(GridView).first, const Offset(0, -380));
    await tester.pumpAndSettle();
    final start = state.activeScrollController.offset;
    expect(start, greaterThan(200));
    await tester.drag(item, const Offset(0, -65));
    await tester.pumpAndSettle();
    expect(count, 0);
    expect(state.activeScrollController.offset, start);
    await tester.tap(item);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(count, 1);
    expect(state.activeScrollController.offset, inExclusiveRange(0, start));
    await tester.pumpAndSettle();
    expect(state.activeScrollController.offset, 0);
    await tester.tap(find.text('追更 40'));
    await tester.pumpAndSettle();
    expect(state.activeScrollController.offset, closeTo(before, 1));
  });

  testWidgets('手机点击直播全部直开完整网格，避开底栏，点频道后关闭', (tester) async {
    final oldSkip = debugSkipPlayerCreation;
    final oldGroups = LivePageState.debugLiveGroupsFetcher;
    debugSkipPlayerCreation = true;
    LivePageState.debugLiveGroupsFetcher = () async => [
      const LiveGroup(
        provider: 'other',
        providerName: '另一来源',
        channels: [LiveChannel(id: 'ch1', name: '同编号另一台')],
      ),
      LiveGroup(
        provider: 'fixture',
        providerName: '测试源',
        channels: [
          for (var i = 0; i < 35; i++) LiveChannel(id: 'ch$i', name: '频道$i'),
        ],
      ),
    ];
    addTearDown(() {
      debugSkipPlayerCreation = oldSkip;
      LivePageState.debugLiveGroupsFetcher = oldGroups;
    });
    SourinCore.debugCallAsyncTransport = (command, args) async =>
        switch (command) {
          'source_catalog_get' => {'origins': [], 'groups': []},
          'get_live_stream' => [
            {
              'url': 'https://example.test/live.m3u8',
              'kind': 'hls',
              'is_playable': true,
            },
          ],
          _ => <dynamic>[],
        };
    final key = GlobalKey<LivePageState>();
    await mount(tester, LivePage(key: key));
    await tester.tap(find.text('全部'));
    await pumpLibrary(tester);
    final sheet = find.byType(EpisodeSheet);
    expect(sheet, findsOneWidget);
    expect(tester.widget<EpisodeSheet>(sheet).episodes, hasLength(36));
    expect(
      tester.getRect(sheet).bottom,
      lessThanOrEqualTo(880 - Sp.bottomBarInset),
    );
    final selected = key.currentState!.debugSelectedChannel?.id;
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(key.currentState!.debugSelectedChannel?.id, selected);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await pumpLibrary(tester);
    expect(key.currentState!.debugAllChannelsOpen, isFalse);
    await tester.tap(find.text('全部'));
    await pumpLibrary(tester);
    expect(sheet, findsOneWidget);
    final channel = find.descendant(
      of: sheet,
      matching: find.textContaining('频道1 '),
    );
    await tester.tap(channel);
    await pumpLibrary(tester);
    expect(key.currentState!.debugSelectedChannel?.id, 'ch1');
    expect(key.currentState!.debugSelectedChannel?.name, '频道1');
    expect(key.currentState!.debugAllChannelsOpen, isFalse);
  });
}

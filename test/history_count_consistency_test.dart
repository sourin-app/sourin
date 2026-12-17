import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/progress_origin.dart' show kProgressLocalProvider;
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/follow_page.dart';
import 'package:sourin_spike/ui/widgets/my_shelf.dart';
import 'package:sourin_spike/ui/widgets/poster_card.dart';
import 'package:sourin_spike/ui/widgets/shelf_tabs.dart';
import 'package:sourin_spike/ui/widgets/watch_history.dart';

Progress _history(int index) => Progress(
  key: 'fixture:series-$index:e1',
  provider: 'fixture',
  nativeId: 'series-$index',
  title: 'Series $index',
  episodeId: 'e1',
  episodeTitle: 'Episode 1',
  position: 40,
  duration: 100,
);

class _HistoryFixture {
  int total = 25;
  bool failCount = false;
  final limits = <int>[];
  final rows = List.generate(25, _history);

  Future<dynamic> call(String command, Map<String, dynamic>? args) async {
    switch (command) {
      case 'list_history':
        final limit = args!['limit'] as int;
        limits.add(limit);
        return rows.take(limit).map((row) => row.toJson()).toList();
      case 'list_all_progress':
        if (failCount) throw StateError('Synthetic count failure');
        return List.generate(total, (i) => _history(i).toJson());
      case 'list_favorites':
      case 'list_following_for_ui':
      case 'list_providers':
      case 'check_updates':
        return <dynamic>[];
      case 'total_unread':
      case 'repair_library_covers':
        return 0;
      default:
        throw UnsupportedError('Unexpected history command: $command');
    }
  }
}

Future<void> _mount(
  WidgetTester tester,
  GlobalKey<MyShelfState> shelfKey,
  GlobalKey<FollowPageState> followKey, {
  bool compact = true,
  void Function(String, String, String)? onOpenProgressDetail,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 900);
  addTearDown(tester.view.reset);
  final theme = AppTheme.themeFor(Brightness.light);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: Scaffold(
        body: Row(
          children: [
            Expanded(
              child: SingleChildScrollView(
                child: MyShelf(
                  key: shelfKey,
                  compact: compact,
                  onOpenProgressDetail: onOpenProgressDetail,
                ),
              ),
            ),
            Expanded(child: FollowPage(
              key: followKey,
              onOpenProgressDetail: onOpenProgressDetail,
            )),
          ],
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  });
}

void _expectBothCounts(WidgetTester tester, int count) {
  final tabs = tester.widgetList<ShelfTabs>(find.byType(ShelfTabs)).toList();
  expect(tabs, hasLength(2));
  expect(tabs.map((tab) => tab.counts[2]), [count, count]);
  expect(find.text('历史 $count'), findsNWidgets(2));
}

void main() {
  test('旧下载历史显示站点集号，保留原文件名、进度键和续播位置', () {
    const path = '/downloads/花园/第05集 第2集.mp4';
    const row = Progress(
      key: 'local-history', provider: 'local', nativeId: path, title: '花园',
      episodeId: '第05集 第2集.mp4', episodeTitle: '第05集 第2集',
      position: 15, duration: 96,
    );
    final preview = watchHistoryPreview(history: [], progress: [row], limit: 1);
    final item = preview.rows.single;
    expect(progressDisplayEpisode(item), '第2集');
    expect(item, same(row));
    expect(item.episodeTitle, '第05集 第2集');
    expect(item.episodeId, '第05集 第2集.mp4');
    expect(item.position, 15);
    final historyOnly = watchHistoryPreview(history: const [
      HistoryEntry(key: 'history', provider: 'local', nativeId: path, title: ''),
    ], progress: [], limit: 1).rows.single;
    expect(progressDisplayTitle(historyOnly), '第2集');
    expect(progressDisplayEpisode(historyOnly), '单集');
  });

  test('线上双集号、文件名冲突与不明确的标题均保持原值', () {
    const row = Progress(
      key: 'history', provider: 'local', nativeId: '/shows/第05集 第2集.mp4',
      title: '花园', episodeId: '第05集 第2集.mp4', episodeTitle: '第05集 第2集',
    );
    for (final change in [
      {'provider': 'cms'},
      {'native_id': '/shows/第05集 第3集.mp4'},
      {'episode_id': '第05集 第3集.mp4'},
      {'episode_title': '第05集 第2集 预告'},
    ]) {
      final other = Progress.fromJson({...row.toJson(), ...change});
      expect(progressDisplayEpisode(other), other.episodeTitle);
    }
  });

  test('历史保留完成项和短时观看，跨设备进度按来源与作品去重并保留原集', () {
    final preview = watchHistoryPreview(
      limit: 3,
      history: const [
        HistoryEntry(key: 'a:1', provider: 'a', nativeId: '1', title: '已播完',
          position: 100, duration: 100, watchedAt: 30),
        HistoryEntry(key: 'b:1', provider: 'b', nativeId: '1', title: '短时观看',
          position: 2, duration: 100, watchedAt: 20),
      ],
      progress: const [
        Progress(key: 'a:1:e2', provider: 'a', nativeId: '1', title: '已播完',
          position: 100, duration: 100, finished: true, episodeId: 'e2', updatedAt: 30),
        Progress(key: 'a:1:e1', provider: 'a', nativeId: '1', title: '已播完',
          position: 10, duration: 100, episodeId: 'e1', updatedAt: 15),
        Progress(key: 'a:2:e1', provider: 'a', nativeId: '2', title: '同步记录',
          position: 10, duration: 100, episodeId: 'e1', updatedAt: 10),
      ],
    );
    expect(preview.count, 3);
    expect(preview.rows.map((p) => p.title), ['已播完', '短时观看', '同步记录']);
    expect(preview.rows.first.finished, isTrue);
    expect(preview.rows.first.episodeId, 'e2');
    expect(preview.rows[1].position, 2);
  });

  setUp(() {
    final previousTransport = SourinCore.debugCallAsyncTransport;
    final previousLoad = debugShelfLoadOverride;
    final previousPreload = debugShelfPreloadOverride;
    final previousCacheDir = DiskCache.dataDir;
    UiPrefs.debugResetForTest();
    DiskCache.debugResetForTest(null);
    debugShelfLoadOverride = null;
    debugShelfPreloadOverride = () async => null;
    addTearDown(() {
      SourinCore.debugCallAsyncTransport = previousTransport;
      debugShelfLoadOverride = previousLoad;
      debugShelfPreloadOverride = previousPreload;
      DiskCache.debugResetForTest(previousCacheDir);
      UiPrefs.debugResetForTest();
    });
  });

  for (final compact in [true, false]) {
    testWidgets('首页和追更页只标识本地历史，点击保留原分集身份 compact=$compact', (tester) async {
      const path = '/downloads/花园/第05集 第2集.mp4';
      const file = '第05集 第2集.mp4';
      const rows = [
        Progress(
          key: 'local-history', provider: kProgressLocalProvider, nativeId: path,
          title: '花园', episodeId: file, episodeTitle: '第05集 第2集',
          position: 15, duration: 96,
        ),
        Progress(
          key: 'cms-history', provider: 'cms', nativeId: '201',
          title: '花园', episodeId: 'e2', episodeTitle: '第2集',
          position: 15, duration: 96,
        ),
      ];
      final opened = <(String, String, String)>[];
      final shelf = GlobalKey<MyShelfState>();
      final follow = GlobalKey<FollowPageState>();
      await _mount(tester, shelf, follow, compact: compact,
          onOpenProgressDetail: (provider, id, ep) => opened.add((provider, id, ep)));
      shelf.currentState!.debugSetData(history: rows, tab: ShelfTab.history);
      follow.currentState!.debugSetContinueList(rows);
      follow.currentState!.showTab('continue');
      await tester.pump();
      for (final page in [find.byType(MyShelf), find.byType(FollowPage)]) {
        final posters = find.descendant(of: page, matching: find.byType(PosterCard));
        expect(tester.widgetList<PosterCard>(posters).map((p) => p.badge), ['本地', null]);
        expect(find.descendant(of: page, matching: find.text('本地')), findsOneWidget);
        final titles = find.descendant(of: page, matching: find.text('花园'));
        await tester.tap(titles.first);
        await tester.pump();
        expect(opened.last, (kProgressLocalProvider, path, file));
        await tester.tap(titles.last);
        await tester.pump();
        expect(opened.last, ('cms', '201', 'e2'));
      }
      expect(opened, hasLength(4));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('both history badges use total while previews stay bounded', (
    tester,
  ) async {
    final fixture = _HistoryFixture();
    SourinCore.debugCallAsyncTransport = fixture.call;
    final shelfKey = GlobalKey<MyShelfState>();
    final followKey = GlobalKey<FollowPageState>();
    await _mount(tester, shelfKey, followKey);
    _expectBothCounts(tester, 25);
    // FollowPage reloads after its initial update sweep; each refresh must
    // still use the bounded preview request for its own page.
    expect(fixture.limits.toSet(), {12, 20});
    expect(fixture.limits, everyElement(anyOf(12, 20)));
    expect(followKey.currentState!.debugContinueList, hasLength(20));

    // An older item changes the total without changing either preview.
    fixture.total = 26;
    await shelfKey.currentState!.load();
    await followKey.currentState!.loadAll();
    await tester.pump();
    _expectBothCounts(tester, 26);

    // A transient count failure must not shrink the badge to the preview.
    fixture.failCount = true;
    await shelfKey.currentState!.load();
    await followKey.currentState!.loadAll();
    await tester.pump();
    _expectBothCounts(tester, 26);
    expect(fixture.limits, everyElement(anyOf(12, 20)));
    expect(tester.takeException(), isNull);
  });

  testWidgets('late disk count cannot replace a fresh core total', (
    tester,
  ) async {
    final fixture = _HistoryFixture();
    SourinCore.debugCallAsyncTransport = fixture.call;
    final preload = Completer<CacheEntry?>();
    debugShelfPreloadOverride = () => preload.future;
    await _mount(
      tester,
      GlobalKey<MyShelfState>(),
      GlobalKey<FollowPageState>(),
    );
    _expectBothCounts(tester, 25);
    preload.complete(
      CacheEntry(
        at: DateTime(2026, 11, 7),
        data: {
          'favorites': <dynamic>[],
          'following': <dynamic>[],
          'history': [_history(0).toJson()],
          'historyCount': 99,
        },
      ),
    );
    await tester.pump();
    await tester.pump();
    _expectBothCounts(tester, 25);
    expect(tester.takeException(), isNull);
  });
}

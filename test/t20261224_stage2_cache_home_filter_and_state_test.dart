import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide Page;
import 'package:sourin_spike/core/assrt/assrt_api.dart';
import 'package:sourin_spike/core/cover_disk_cache.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/home_mode.dart';
import 'package:sourin_spike/core/live_stream_loader.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/core/work_search_cache.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/browse_page.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/follow_page.dart';
import 'package:sourin_spike/ui/home_page.dart';
import 'package:sourin_spike/ui/live_availability.dart';
import 'package:sourin_spike/ui/live_page.dart';
import 'package:sourin_spike/ui/search_page.dart';
import 'package:sourin_spike/ui/webhome/webhome_store.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';
import 'package:sourin_spike/ui/widgets/home_cinema_view.dart';
import 'package:sourin_spike/ui/widgets/live_embedded_player.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

class _FakeAssrtTransport implements AssrtTransport {
  _FakeAssrtTransport(this.handler);

  final Future<AssrtHttpResponse> Function(Uri uri, Map<String, String> headers)
  handler;
  int calls = 0;

  @override
  Future<AssrtHttpResponse> get(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
  }) {
    calls++;
    return handler(uri, headers);
  }

  @override
  void close() {}
}

class _ManualTimer implements Timer {
  _ManualTimer(this._callback);

  final void Function() _callback;
  bool _active = true;

  @override
  void cancel() {
    _active = false;
  }

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;

  void fire() {
    if (!_active) return;
    _active = false;
    _callback();
  }
}

Widget _appHost(Widget child, {Brightness brightness = Brightness.light}) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    theme: theme,
    builder: (_, inner) =>
        AppThemeHost(data: theme, child: ToastHost(child: inner!)),
    home: Scaffold(body: child),
  );
}

Future<void> _pumpTurns(WidgetTester tester, {int turns = 12}) async {
  for (var i = 0; i < turns; i++) {
    await tester.pump();
    await tester.runAsync(() async => Future<void>.delayed(Duration.zero));
  }
  await tester.pump();
}

String _stripDartComments(String source) {
  final withoutBlock = source.replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '');
  return withoutBlock.replaceAll(RegExp(r'//[^\n]*'), '');
}

String _assrtSearchHtml(String id, String title) =>
    '''
<html><body>
<div class="subitem">
  <a class="introtitle" title="$title" href="/xml/sub/123/$id.xml">$title</a>
  <div id="sublist_div">
    <span>格式：Subrip(srt)</span>
    <span>语言：简 繁</span>
    <span>日期：2026-10-01</span>
    <a id="downsubbtn" onclick="javascript:location.href='/download/$id/sub_$id.srt';return false;">下载</a>
  </div>
</div>
</body></html>
''';

void main() {
  group('需求 B：首页全面过滤「即将上映/未上映」', () {
    tearDown(() {
      SourinCore.debugCallAsyncTransport = null;
      SourinApi.debugHomeFetcher = null;
      SourinApi.debugSetListFetchers();
      HomeModeStore.resetForTest(HomeLayoutMode.cinema);
      HomeCinemaView.debugClearBackdropCache(memoryOnly: true);
      DiskCache.debugResetForTest();
      UiPrefs.debugResetForTest(<String, String>{});
      homeListCache.clear();
      homeListCache.enabled = true;
      Device.overrideKind(null);
      SourceDiscoveryService.current.value = null;
    });

    test('isUpcomingHomeSection / filterUpcomingHomeGroups / isUpcomingMediaItem 精确判定', () {
      const normalSec = Section(
        id: 'movie_hot',
        title: '热门电影',
        source: SectionSource(type: 'category', categoryId: 'movie_hot'),
      );
      const soonByTitle = Section(
        id: 'sec_2',
        title: '即将上映',
        source: SectionSource(type: 'category', categoryId: 'sec_2'),
      );
      const soonById = Section(
        id: 'movie_soon',
        title: '新片预告',
        source: SectionSource(type: 'category', categoryId: 'movie_soon'),
      );
      const soonByRank = Section(
        id: 'rank_x',
        title: '新片榜',
        source: SectionSource(type: 'rank', rankId: 'coming_soon_weekly'),
      );
      const soonByKey = Section(
        id: 'custom_x',
        title: '推荐',
        source: SectionSource(type: 'custom', key: 'upcoming'),
      );
      const unreleasedByTitle = Section(
        id: 'sec_u',
        title: '未上映片单',
        source: SectionSource(type: 'category', categoryId: 'sec_u'),
      );

      expect(isUpcomingHomeSection(normalSec), isFalse);
      expect(isUpcomingHomeSection(soonByTitle), isTrue);
      expect(isUpcomingHomeSection(soonById), isTrue);
      expect(isUpcomingHomeSection(soonByRank), isTrue);
      expect(isUpcomingHomeSection(soonByKey), isTrue);
      expect(isUpcomingHomeSection(unreleasedByTitle), isTrue);

      final filtered = filterUpcomingHomeGroups(<ProviderGroup>[
        const ProviderGroup(
          provider: 'p1',
          providerName: '源一',
          sections: <Section>[normalSec, soonByTitle, soonById],
        ),
        const ProviderGroup(
          provider: 'p2',
          providerName: '仅未上映源',
          sections: <Section>[soonByRank, unreleasedByTitle],
        ),
        const ProviderGroup(
          provider: 'p_empty',
          providerName: '空夹具源',
          sections: <Section>[],
        ),
      ]);
      expect(filtered.map((g) => g.provider).toList(), <String>['p1', 'p_empty']);
      expect(filtered.first.sections.map((s) => s.id).toList(), <String>[
        'movie_hot',
      ]);

      final now = DateTime(2026, 12, 24);
      expect(
        isUpcomingMediaItem(
          const MediaItem(id: '1', title: '已上映大片', year: '2026', note: 'HD'),
          now: now,
        ),
        isFalse,
      );
      expect(
        isUpcomingMediaItem(
          const MediaItem(id: '2', title: '未来科幻', year: '2027'),
          now: now,
        ),
        isTrue,
      );
      expect(
        isUpcomingMediaItem(
          const MediaItem(id: '3', title: '即将上线剧', year: '2026', note: '即将上映'),
          now: now,
        ),
        isTrue,
      );
      expect(
        isUpcomingMediaItem(
          const MediaItem(id: '4', title: '未播新剧', category: '未上映电影'),
          now: now,
        ),
        isTrue,
      );
      expect(
        isUpcomingMediaItem(
          const MediaItem(
            id: '5',
            title: '待定影片',
            badges: <String>['敬请期待'],
          ),
          now: now,
        ),
        isTrue,
      );
    });

    test('HomeSnapshot.fromJson 自动过滤旧磁盘快照中的未上映分区与对应条目', () {
      final raw = <String, dynamic>{
        'fingerprint': 'p1:v1',
        'at': DateTime(2026, 12, 24, 10, 0).millisecondsSinceEpoch,
        'groups': <Map<String, dynamic>>[
          <String, dynamic>{
            'provider': 'p1',
            'providerName': '影库源',
            'sections': <Map<String, dynamic>>[
              <String, dynamic>{
                'id': 'hot',
                'title': '热门电影',
                'source': <String, dynamic>{
                  'type': 'category',
                  'categoryId': 'hot',
                },
              },
              <String, dynamic>{
                'id': 'movie_soon',
                'title': '即将上映',
                'source': <String, dynamic>{
                  'type': 'category',
                  'categoryId': 'movie_soon',
                },
              },
            ],
          },
        ],
        'items': <String, dynamic>{
          'p1::hot': <Map<String, dynamic>>[
            <String, dynamic>{'id': 'm1', 'title': '正常热映片', 'year': '2026'},
          ],
          'p1::movie_soon': <Map<String, dynamic>>[
            <String, dynamic>{'id': 'm2', 'title': '未上映旧快照片', 'year': '2027'},
          ],
        },
      };

      final snap = HomeSnapshot.fromJson(raw);
      expect(snap, isNotNull);
      expect(snap!.groups, hasLength(1));
      expect(snap.groups.single.sections.map((s) => s.id).toList(), <String>[
        'hot',
      ]);
      expect(snap.items.containsKey('p1::hot'), isTrue);
      expect(snap.items.containsKey('p1::movie_soon'), isFalse);
    });

    testWidgets('HomeCinemaView 同时过滤未上映分区与单条未来年份/即将上映作品（Hero、轨道、单分类网格）', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      HomeCinemaView.debugClearBackdropCache(memoryOnly: true);
      final fixedNow = DateTime(2026, 12, 24);
      final groups = <ProviderGroup>[
        const ProviderGroup(
          provider: 'cat_src',
          providerName: '片单源',
          sections: <Section>[
            Section(
              id: 'movie_hot',
              title: '热门电影',
              source: SectionSource(type: 'category', categoryId: 'movie_hot'),
            ),
            Section(
              id: 'movie_soon',
              title: '即将上映',
              source: SectionSource(type: 'category', categoryId: 'movie_soon'),
            ),
          ],
        ),
      ];
      final sectionItems = <String, List<MediaItem>>{
        'cat_src::movie_hot': const <MediaItem>[
          MediaItem(
            id: 'cat_src:released',
            title: '正常上映动作片',
            year: '2025',
            note: '8.8分',
          ),
          MediaItem(
            id: 'cat_src:future_year',
            title: '未来年份待映片',
            year: '2028',
          ),
          MediaItem(
            id: 'cat_src:upcoming_note',
            title: '标注即将上映片',
            year: '2026',
            note: '即将上映',
          ),
        ],
        'cat_src::movie_soon': const <MediaItem>[
          MediaItem(
            id: 'cat_src:soon_sec_item',
            title: '未上映分区里的影片',
            year: '2026',
          ),
        ],
      };

      await tester.pumpWidget(
        _appHost(
          HomeCinemaView(
            enabledSources: const <ProviderManifest>[],
            currentSource: 'cat_src',
            groups: groups,
            itemsOf: (p, s) => sectionItems['$p::$s'] ?? const <MediaItem>[],
            isSectionLoading: (_, _) => false,
            onRefresh: () async {},
            onPickSourceAndPlay: (_) {},
            clock: () => fixedNow,
            random: math.Random(1),
            autoRotateInterval: const Duration(hours: 1),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('正常上映动作片'), findsWidgets);
      expect(find.text('即将上映'), findsNothing);
      expect(find.text('未上映分区里的影片'), findsNothing);
      expect(find.text('未来年份待映片'), findsNothing);
      expect(find.text('标注即将上映片'), findsNothing);

      // 切到单分类网格视图，确认网格分支同样不展示未上映条目。
      await tester.tap(find.text('热门电影').first);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('正常上映动作片'), findsWidgets);
      expect(find.text('未来年份待映片'), findsNothing);
      expect(find.text('标注即将上映片'), findsNothing);
    });

    testWidgets('HomePage 经典模式同步过滤未上映分区与单条未上映作品', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory scratch;
      await tester.runAsync(() async {
        scratch = await Directory.systemTemp.createTemp('stage2-home-classic-');
        WebHomeController.debugSetDataDir(scratch.path);
        await WebHomeController.instance.reload();
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          WebHomeController.debugSetDataDir(null);
          if (await scratch.exists()) await scratch.delete(recursive: true);
        });
      });

      Device.overrideKind(DeviceKind.desktop);
      UiPrefs.debugResetForTest(<String, String>{UiPrefs.homeSourceKey: 'src_a'});
      DiskCache.debugResetForTest();
      homeListCache.clear();
      HomeModeStore.resetForTest(HomeLayoutMode.classic);
      SourceDiscoveryService.current.value = null;

      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'source_catalog_get':
            return <String, dynamic>{'origins': <dynamic>[], 'groups': <dynamic>[]};
          case 'list_providers':
            return <Map<String, dynamic>>[
              <String, dynamic>{
                'id': 'src_a',
                'name': '甲影视源',
                'kind': 'tvbox',
                'enabled': true,
                'capabilities': <String, dynamic>{'vod': true},
              },
            ];
          case 'list_all_progress':
          case 'list_favorites':
          case 'list_following_for_ui':
          case 'list_progress':
            return <dynamic>[];
          case 'count_progress':
          case 'repair_library_covers':
            return 0;
          case 'source_discovery_status':
            return <String, dynamic>{
              'proxyUrl': '',
              'automatic': false,
              'running': false,
              'lastError': '',
              'lastScan': 0,
              'candidates': <dynamic>[],
              'notices': <dynamic>[],
            };
          default:
            return <dynamic>[];
        }
      };

      SourinApi.debugHomeFetcher = () async => const <ProviderGroup>[
        ProviderGroup(
          provider: 'src_a',
          providerName: '甲影视源',
          sections: <Section>[
            Section(
              id: 'hot_movies',
              title: '热播影视',
              source: SectionSource(type: 'category', categoryId: 'hot_movies'),
            ),
            Section(
              id: 'coming_soon',
              title: '即将上映',
              source: SectionSource(type: 'category', categoryId: 'coming_soon'),
            ),
          ],
        ),
      ];
      SourinApi.debugSetListFetchers(
        getList: (provider, categoryId, {page = 1}) async {
          return const Page<MediaItem>(
            items: <MediaItem>[
              MediaItem(id: 'src_a:ok', title: '经典模式已上映片', year: '2025'),
              MediaItem(id: 'src_a:future', title: '经典模式未来片', year: '2029'),
              MediaItem(
                id: 'src_a:soon',
                title: '经典模式即将上映片',
                note: '即将上映',
              ),
            ],
            page: 1,
            pageCount: 1,
          );
        },
      );

      await tester.pumpWidget(
        _appHost(
          HomePage(
            catalogClock: () => DateTime(2026, 12, 24),
          ),
        ),
      );
      await _pumpTurns(tester);

      expect(find.text('热播影视'), findsOneWidget);
      expect(find.text('经典模式已上映片'), findsOneWidget);
      expect(find.text('即将上映'), findsNothing);
      expect(find.text('经典模式未来片'), findsNothing);
      expect(find.text('经典模式即将上映片'), findsNothing);
    });
  });

  group('P1-7：HomePage 冷启动 initState 复用新鲜磁盘缓存不击穿', () {
    tearDown(() {
      SourinCore.debugCallAsyncTransport = null;
      SourinApi.debugHomeFetcher = null;
      SourinApi.debugSetListFetchers();
      HomeModeStore.resetForTest(HomeLayoutMode.cinema);
      DiskCache.debugResetForTest();
      UiPrefs.debugResetForTest(<String, String>{});
      homeListCache.clear();
      homeListCache.enabled = true;
      Device.overrideKind(null);
      SourceDiscoveryService.current.value = null;
    });

    testWidgets('冷启动命中新鲜预热快照时 0 次重复拉列表，显式 force: true 时正常刷新', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory scratch;
      await tester.runAsync(() async {
        scratch = await Directory.systemTemp.createTemp('stage2-p1-7-');
        WebHomeController.debugSetDataDir(scratch.path);
        await WebHomeController.instance.reload();
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          WebHomeController.debugSetDataDir(null);
          if (await scratch.exists()) await scratch.delete(recursive: true);
        });
      });

      Device.overrideKind(DeviceKind.desktop);
      DiskCache.init(scratch.path);
      UiPrefs.debugResetForTest(<String, String>{UiPrefs.homeSourceKey: 'src_fresh'});
      homeListCache.clear();
      homeListCache.enabled = true;
      HomeModeStore.resetForTest(HomeLayoutMode.classic);
      SourceDiscoveryService.current.value = null;

      var homeCalls = 0;
      var listCalls = 0;
      var currentTitle = '首轮落盘电影';

      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'source_catalog_get':
            return <String, dynamic>{'origins': <dynamic>[], 'groups': <dynamic>[]};
          case 'list_providers':
            return <Map<String, dynamic>>[
              <String, dynamic>{
                'id': 'src_fresh',
                'name': '新鲜源',
                'kind': 'tvbox',
                'enabled': true,
                'capabilities': <String, dynamic>{'vod': true},
              },
            ];
          case 'list_all_progress':
          case 'list_favorites':
          case 'list_following_for_ui':
          case 'list_progress':
            return <dynamic>[];
          case 'count_progress':
          case 'repair_library_covers':
            return 0;
          case 'source_discovery_status':
            return <String, dynamic>{
              'proxyUrl': '',
              'automatic': false,
              'running': false,
              'lastError': '',
              'lastScan': 0,
              'candidates': <dynamic>[],
              'notices': <dynamic>[],
            };
          default:
            return <dynamic>[];
        }
      };

      SourinApi.debugHomeFetcher = () async {
        homeCalls++;
        return const <ProviderGroup>[
          ProviderGroup(
            provider: 'src_fresh',
            providerName: '新鲜源',
            sections: <Section>[
              Section(
                id: 'sec_movie',
                title: '精选影片',
                source: SectionSource(type: 'category', categoryId: 'sec_movie'),
              ),
            ],
          ),
        ];
      };
      SourinApi.debugSetListFetchers(
        getList: (provider, categoryId, {page = 1}) async {
          listCalls++;
          return Page<MediaItem>(
            items: <MediaItem>[
              MediaItem(id: '$provider:1', title: currentTitle, year: '2025'),
            ],
            page: 1,
            pageCount: 1,
          );
        },
      );

      // 第 1 次挂载：生成真实快照并落盘。
      await tester.pumpWidget(_appHost(const HomePage()));
      await _pumpTurns(tester);
      expect(find.text('首轮落盘电影'), findsOneWidget);
      expect(listCalls, 1);

      // 卸载模拟重启：清内存并从磁盘预热。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      homeListCache.clear();
      final preloaded = await tester.runAsync(() => homeListCache.preload());
      expect(preloaded, 1);

      final callsBeforeColdStart = listCalls;
      final homeCallsBeforeColdStart = homeCalls;
      currentTitle = '二轮最新电影';

      // 第 2 次挂载：initState 走 loadAll(force: false, reason: 'initState')，
      // 命中新鲜缓存应直接展示且不再击穿重拉列表。
      final secondKey = GlobalKey<HomePageState>();
      await tester.pumpWidget(_appHost(HomePage(key: secondKey)));
      await _pumpTurns(tester);

      expect(find.text('首轮落盘电影'), findsOneWidget);
      expect(
        listCalls,
        callsBeforeColdStart,
        reason: '冷启动命中新鲜磁盘缓存不应重新拉取列表',
      );
      expect(
        homeCalls,
        lessThanOrEqualTo(homeCallsBeforeColdStart + 1),
      );

      // 手动强制刷新：应突破新鲜窗重拉并展示最新内容。
      await tester.runAsync(
        () => secondKey.currentState!.loadAll(force: true, reason: 'user-refresh'),
      );
      await _pumpTurns(tester);
      expect(listCalls, callsBeforeColdStart + 1);
      expect(find.text('二轮最新电影'), findsOneWidget);
    });
  });

  group('P1-6：孤儿缓存清理、防抖原子写与上限裁剪', () {
    late Directory tmpDir;

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('stage2-p1-6-');
      DiskCache.init(tmpDir.path);
      UiPrefs.debugResetForTest(<String, String>{});
      LiveHealthCache.debugResetPendingSaveForTest();
    });

    tearDown(() async {
      LiveHealthCache.debugResetPendingSaveForTest();
      await UiPrefs.flush();
      UiPrefs.debugResetForTest(<String, String>{});
      DiskCache.debugResetForTest();
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    test('HomeListCache.pruneOrphanDiskFiles 仅清理孤儿文件且空白名单默认保护', () async {
      final cache = HomeListCache();
      await File('${tmpDir.path}/home-cache-prov_a.json').writeAsString('{}');
      await File('${tmpDir.path}/home-cache-prov_b.json').writeAsString('{}');
      await File('${tmpDir.path}/home-cache-prov_c.json').writeAsString('{}');
      await File('${tmpDir.path}/other-cache.json').writeAsString('{}');

      // 空白名单默认保护不误删。
      expect(await cache.pruneOrphanDiskFiles(const <String>[]), 0);
      expect(await File('${tmpDir.path}/home-cache-prov_a.json').exists(), isTrue);

      // 保留 prov_a，清理 prov_b / prov_c。
      final removed = await cache.pruneOrphanDiskFiles(const <String>['prov_a']);
      expect(removed, 2);
      expect(await File('${tmpDir.path}/home-cache-prov_a.json').exists(), isTrue);
      expect(await File('${tmpDir.path}/home-cache-prov_b.json').exists(), isFalse);
      expect(await File('${tmpDir.path}/home-cache-prov_c.json').exists(), isFalse);
      expect(await File('${tmpDir.path}/other-cache.json').exists(), isTrue);

      // 显式 allowEmptyWhitelist 允许清理剩余全部首页快照。
      final removedAll = await cache.pruneOrphanDiskFiles(
        const <String>[],
        allowEmptyWhitelist: true,
      );
      expect(removedAll, 1);
      expect(await File('${tmpDir.path}/home-cache-prov_a.json').exists(), isFalse);
    });

    test('SourceHealthStore 2.5s 防抖合并多次写并支持 flush 立即落盘', () async {
      expect(
        SourceHealthStore.defaultPersistDebounce,
        const Duration(milliseconds: 2500),
      );

      final timers = <_ManualTimer>[];
      var now = DateTime(2026, 12, 24, 12, 0);
      final store = SourceHealthStore(
        clock: () => now,
        persistDebounce: SourceHealthStore.defaultPersistDebounce,
        timerFactory: (duration, callback) {
          expect(duration, const Duration(milliseconds: 2500));
          final t = _ManualTimer(callback);
          timers.add(t);
          return t;
        },
      );
      addTearDown(store.dispose);

      await store.track('prov_1', SourceOperation.home, () async => 'ok');
      now = now.add(const Duration(milliseconds: 200));
      await store.track('prov_1', SourceOperation.list, () async => 'ok');
      now = now.add(const Duration(milliseconds: 200));
      await store.track('prov_2', SourceOperation.detail, () async => 'ok');

      expect(timers, hasLength(1));
      expect(store.debugHasPendingPersist, isTrue);
      expect(store.debugPersistWriteCount, 0);

      // 防抖触发合并为单次写盘。
      timers.single.fire();
      await store.flush();
      expect(store.debugHasPendingPersist, isFalse);
      expect(store.debugPersistWriteCount, 1);

      // 再次记录后调用 flush() 立即取消定时器并写盘。
      now = now.add(const Duration(seconds: 5));
      await store.track('prov_2', SourceOperation.search, () async => 'ok');
      expect(store.debugHasPendingPersist, isTrue);
      await store.flush();
      expect(store.debugHasPendingPersist, isFalse);
      expect(store.debugPersistWriteCount, 2);

      // 新实例可从磁盘恢复全部记录。
      final reloaded = SourceHealthStore(clock: () => now);
      addTearDown(reloaded.dispose);
      await reloaded.load();
      expect(reloaded.snapshot('prov_1').requests, hasLength(2));
      expect(reloaded.snapshot('prov_2').requests, hasLength(2));
    });

    test('UiPrefs 每前缀 200 条独立 LRU 淘汰与无残留 .tmp 原子落盘', () async {
      await UiPrefs.load(tmpDir.path);
      UiPrefs.set('dsh.homeSource', 'keep_home');

      for (var i = 0; i < 200; i++) {
        UiPrefs.set('dsh.srcpref.p:$i', 'line_$i');
      }
      // 读取 p:0 刷新其 LRU 热度，随后继续写入 10 条触发淘汰。
      expect(UiPrefs.get('dsh.srcpref.p:0'), 'line_0');
      for (var i = 200; i < 210; i++) {
        UiPrefs.set('dsh.srcpref.p:$i', 'line_$i');
      }

      // 另两前缀独立计数，不应互相挤压。
      for (var i = 0; i < 205; i++) {
        UiPrefs.set('dsh.workpref.w$i', '{"p":"a","m":"$i","l":"L1"}');
        UiPrefs.set('dsh.order.scope$i', '["a","b"]');
      }

      expect(UiPrefs.get('dsh.homeSource'), 'keep_home');
      expect(UiPrefs.get('dsh.srcpref.p:0'), 'line_0', reason: 'LRU 读命中项应保留');
      for (var i = 1; i <= 10; i++) {
        expect(UiPrefs.get('dsh.srcpref.p:$i'), isNull);
      }
      expect(UiPrefs.get('dsh.srcpref.p:209'), 'line_209');

      expect(UiPrefs.get('dsh.workpref.w0'), isNull);
      expect(UiPrefs.get('dsh.workpref.w4'), isNull);
      expect(UiPrefs.get('dsh.workpref.w5'), isNotNull);
      expect(UiPrefs.get('dsh.order.scope4'), isNull);
      expect(UiPrefs.get('dsh.order.scope5'), isNotNull);

      await UiPrefs.flush();
      final files = tmpDir
          .listSync()
          .whereType<File>()
          .map((f) => f.uri.pathSegments.last)
          .toList();
      expect(files.where((name) => name.contains('.tmp')), isEmpty);
      expect(files, contains('ui-prefs.json'));

      // 重新从磁盘加载，条数与内容完整一致。
      UiPrefs.debugResetForTest(<String, String>{});
      await UiPrefs.load(tmpDir.path);
      expect(UiPrefs.get('dsh.homeSource'), 'keep_home');
      expect(UiPrefs.get('dsh.srcpref.p:0'), 'line_0');
      expect(UiPrefs.get('dsh.srcpref.p:209'), 'line_209');
      expect(UiPrefs.get('dsh.srcpref.p:1'), isNull);
    });

    test('LiveHealthCache / LivePlaybackHealthStore 14天硬过期、1000条LRU、活跃源裁剪与防抖落盘', () async {
      expect(kLiveHealthHardMaxAge, const Duration(days: 14));
      expect(kLiveHealthCacheMaxEntries, 1000);

      final now = DateTime(2026, 12, 24, 12, 0);
      final entries = <String, LivePlaybackHealthEntry>{};
      // 写入 1020 条活跃源新鲜记录（时间递增，0 最旧、1019 最新）
      for (var i = 0; i < 1020; i++) {
        entries[liveHealthCacheKey('live_ok', 'ch_$i')] = LivePlaybackHealthEntry(
          health: LivePlaybackHealth.playable,
          at: now.subtract(Duration(minutes: 1020 - i)),
        );
      }
      // 1 条超过 14 天硬过期的记录
      entries[liveHealthCacheKey('live_ok', 'expired_ch')] =
          LivePlaybackHealthEntry(
            health: LivePlaybackHealth.broken,
            at: now.subtract(const Duration(days: 15)),
            detail: 'old error',
          );
      // 1 条已移除非活跃源记录
      entries[liveHealthCacheKey('live_removed', 'zombie_ch')] =
          LivePlaybackHealthEntry(
            health: LivePlaybackHealth.playable,
            at: now.subtract(const Duration(minutes: 1)),
          );

      final store = LivePlaybackHealthStore(now: () => now);
      store.restore(entries);
      final prunedCount = store.prune(
        now: now,
        maxAge: kLiveHealthHardMaxAge,
        maxEntries: kLiveHealthCacheMaxEntries,
        activeProviders: const <String>{'live_ok'},
      );
      expect(prunedCount, greaterThan(0));
      expect(store.snapshot().length, 1000);
      expect(store.entryOf('live_ok', 'expired_ch'), isNull);
      expect(store.entryOf('live_removed', 'zombie_ch'), isNull);
      expect(store.entryOf('live_ok', 'ch_0'), isNull);
      expect(store.entryOf('live_ok', 'ch_1019'), isNotNull);

      // 防抖合并与 flush 落盘
      LiveHealthCache.debugSetPersistDebounceForTest(const Duration(seconds: 10));
      LiveHealthCache.scheduleSave(
        store.snapshot(),
        now: now,
        activeProviders: const <String>{'live_ok'},
      );
      LiveHealthCache.scheduleSave(
        store.snapshot(),
        now: now,
        activeProviders: const <String>{'live_ok'},
      );
      expect(LiveHealthCache.hasPendingSave, isTrue);
      await LiveHealthCache.flush();
      expect(LiveHealthCache.hasPendingSave, isFalse);

      final loaded = await LiveHealthCache.load(
        pruneExpired: true,
        now: now,
        activeProviders: const <String>{'live_ok'},
      );
      expect(loaded.length, 1000);
      expect(loaded.containsKey(liveHealthCacheKey('live_ok', 'ch_1019')), isTrue);
      expect(
        loaded.containsKey(liveHealthCacheKey('live_removed', 'zombie_ch')),
        isFalse,
      );
    });
  });

  group('P1-8：CoverDiskCache 全异步化与 DiskCache >64 KiB Isolate 编解码', () {
    late Directory tmpDir;

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('stage2-p1-8-');
      DiskCache.debugResetForTest(tmpDir.path);
    });

    tearDown(() async {
      CoverDiskCache.debugResetForTest();
      DiskCache.debugResetForTest();
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    test('CoverDiskCache 异步预热、非阻塞读写与异步淘汰队列', () async {
      final cacheDir = Directory('${tmpDir.path}/cover_cache');
      await cacheDir.create(recursive: true);
      const oldUrl = 'https://covers.example.test/old.jpg';
      final oldKey = CoverDiskCache.keyForUrl(oldUrl);
      final oldFile = File('${cacheDir.path}/$oldKey.img');
      await oldFile.writeAsBytes(Uint8List.fromList(List<int>.filled(100, 7)));

      CoverDiskCache.debugResetForTest(dir: tmpDir, maxBytes: 150);
      expect(CoverDiskCache.instance.isInitialized, isFalse);

      final warmFuture = CoverDiskCache.instance.warmUp();
      const newUrl = 'https://covers.example.test/new.jpg';
      final newBytes = Uint8List.fromList(List<int>.filled(90, 9));
      await CoverDiskCache.instance.put(newUrl, newBytes);
      await warmFuture;
      await CoverDiskCache.instance.flushForTest();

      expect(CoverDiskCache.instance.isInitialized, isTrue);
      expect(CoverDiskCache.instance.pendingEvictionCount, 0);
      expect(CoverDiskCache.instance.currentBytes, lessThanOrEqualTo(150));
      expect(await oldFile.exists(), isFalse, reason: '超限时最旧封面应经异步淘汰队列移除');
      final hit = await CoverDiskCache.instance.get(newUrl);
      expect(hit, isNotNull);
      expect(hit!.length, 90);
    });

    test('DiskCache 小载荷走主线程、>64 KiB 载荷切入 Isolate.run 编解码', () async {
      expect(kDiskCacheIsolateThresholdBytes, 64 * 1024);

      await DiskCache.write('small.json', <String, dynamic>{'k': 'hello'});
      final smallRead = await DiskCache.read('small.json');
      expect((smallRead?.data as Map?)?['k'], 'hello');
      expect(DiskCache.debugIsolateEncodeCount, 0);
      expect(DiskCache.debugIsolateDecodeCount, 0);

      final largePayload = <String, dynamic>{
        'items': List<Map<String, String>>.generate(
          600,
          (i) => <String, String>{
            'id': 'item_$i',
            'title': '大载荷测试片名_${i}_${'A' * 120}',
          },
        ),
      };
      await DiskCache.write('large.json', largePayload);
      expect(DiskCache.debugIsolateEncodeCount, 1);

      final largeRead = await DiskCache.read('large.json');
      expect(DiskCache.debugIsolateDecodeCount, 1);
      final restoredItems = (largeRead?.data as Map?)?['items'] as List?;
      expect(restoredItems, hasLength(600));
      expect((restoredItems!.last as Map)['id'], 'item_599');
    });
  });

  group('P1-10：高频查询链路缓存（Assrt / 影院背景图 / Browse / Detail / Follow）', () {
    late Directory tmpDir;

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('stage2-p1-10-');
      DiskCache.debugResetForTest(tmpDir.path);
      UiPrefs.debugResetForTest(<String, String>{});
      AssrtClient.clearSearchCache();
      AssrtClient.debugSetClockForTest(null);
      HomeCinemaView.debugClearBackdropCache(memoryOnly: true);
      BrowsePageState.debugClearCacheForTest();
      DetailPage.debugClearHotCacheForTest();
    });

    tearDown(() async {
      SourinCore.debugCallAsyncTransport = null;
      AssrtClient.clearSearchCache();
      AssrtClient.debugSetClockForTest(null);
      HomeCinemaView.debugClearBackdropCache(memoryOnly: true);
      BrowsePageState.debugClearCacheForTest();
      DetailPage.debugClearHotCacheForTest();
      Device.overrideKind(null);
      await UiPrefs.flush();
      UiPrefs.debugResetForTest(<String, String>{});
      DiskCache.debugResetForTest();
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    test('AssrtClient.search 10m TTL、32 条 LRU 淘汰且失败结果不缓存', () async {
      expect(kAssrtSearchCacheTtl, const Duration(minutes: 10));
      expect(kAssrtSearchCacheMaxEntries, 32);

      var now = DateTime(2026, 12, 24, 12, 0);
      AssrtClient.debugSetClockForTest(() => now);

      var failNext = false;
      final transport = _FakeAssrtTransport((uri, _) async {
        final q = uri.queryParameters['searchword'] ?? '';
        if (failNext) {
          return const AssrtHttpResponse(
            statusCode: 500,
            bytes: <int>[],
            headers: <String, String>{'content-type': 'text/plain'},
          );
        }
        final html = _assrtSearchHtml('9001', '字幕-$q');
        return AssrtHttpResponse(
          statusCode: 200,
          bytes: utf8.encode(html),
          headers: const <String, String>{'content-type': 'text/html'},
        );
      });
      final client = AssrtClient(transport: transport);

      final r1 = await client.search('Dune');
      expect(r1.single.title, '字幕-Dune');
      expect(transport.calls, 1);

      // 9 分钟内大小写等价命中缓存。
      now = now.add(const Duration(minutes: 9));
      final r2 = await client.search('dune');
      expect(r2.single.title, '字幕-Dune');
      expect(transport.calls, 1);

      // 超过 10 分钟后 TTL 失效重打网络。
      now = now.add(const Duration(minutes: 2));
      await client.search('Dune');
      expect(transport.calls, 2);

      // 失败请求不缓存，后续重试打网成功。
      failNext = true;
      await expectLater(client.search('FailingWord'), throwsA(isA<AssrtException>()));
      expect(transport.calls, 3);
      failNext = false;
      final recovered = await client.search('FailingWord');
      expect(recovered.single.title, '字幕-FailingWord');
      expect(transport.calls, 4);

      // 写入超过 32 个关键词触发 LRU 上限 32。
      for (var i = 0; i < 35; i++) {
        await client.search('movie_$i');
      }
      expect(AssrtClient.searchCacheLength, 32);
    });

    test('HomeCinemaView 影院背景图进程级静态 LRU（128）+ 磁盘持久化还原', () async {
      expect(kHomeCinemaBackdropCacheMaxEntries, 128);
      for (var i = 0; i < 135; i++) {
        HomeCinemaView.debugPutBackdropCache(
          'subj_$i',
          'https://img.example.test/bg_$i.jpg',
        );
      }
      expect(HomeCinemaView.debugBackdropCacheLength, 128);
      expect(HomeCinemaView.debugPeekBackdropCache('subj_0'), isNull);
      expect(HomeCinemaView.debugPeekBackdropCache('subj_6'), isNull);
      expect(
        HomeCinemaView.debugPeekBackdropCache('subj_134'),
        'https://img.example.test/bg_134.jpg',
      );

      await HomeCinemaView.flushBackdropCache();
      HomeCinemaView.debugClearBackdropCache(memoryOnly: true);
      expect(HomeCinemaView.debugBackdropCacheLength, 0);

      final restored = await HomeCinemaView.hydrateBackdropCache();
      expect(restored, 128);
      expect(
        HomeCinemaView.debugPeekBackdropCache('subj_134'),
        'https://img.example.test/bg_134.jpg',
      );
    });

    testWidgets('BrowsePage 分类/分页内存 LRU+TTL、磁盘 SWR 快照与 source_changed 失效', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(960, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var now = DateTime(2026, 12, 24, 12, 0);
      BrowsePageState.debugSetClockForTest(() => now);

      var catCalls = 0;
      var listCalls = 0;
      var catName = '科幻电影';
      var itemTitle = '浏览缓存测试片';
      Completer<List<Map<String, dynamic>>>? heldCategories;

      Future<dynamic> transport(String command, Map<String, dynamic>? args) async {
        if (command == 'get_categories') {
          catCalls++;
          if (heldCategories != null) {
            final pending = heldCategories!;
            heldCategories = null;
            return pending.future;
          }
          return <Map<String, dynamic>>[
            <String, dynamic>{'id': 'sci', 'name': catName},
            <String, dynamic>{'id': 'doc', 'name': '纪录片'},
          ];
        }
        if (command == 'get_list') {
          listCalls++;
          return <String, dynamic>{
            'items': <Map<String, dynamic>>[
              <String, dynamic>{'id': 'sci:1', 'title': itemTitle},
            ],
            'page': args?['page'] ?? 1,
            'page_count': 1,
          };
        }
        return <dynamic>[];
      }

      SourinCore.debugCallAsyncTransport = transport;
      BrowsePageState.debugClearCacheForTest(resetClock: false);

      // 首次挂载：打网并填充分类与第 1 页内存缓存 + 磁盘快照。
      await tester.pumpWidget(
        _appHost(
          const BrowsePage(provider: 'browse_p1', categoryId: 'sci', title: '科幻'),
        ),
      );
      await _pumpTurns(tester);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('浏览缓存测试片'), findsOneWidget);
      expect(catCalls, 1);
      expect(listCalls, 1);
      expect(BrowsePageState.debugCategoryCacheLength, 1);
      expect(BrowsePageState.debugPageCacheLength, 1);

      // 卸载后在 TTL 内二次挂载（保持同一 transport）：0 次新增请求即展示缓存。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pumpWidget(
        _appHost(
          const BrowsePage(provider: 'browse_p1', categoryId: 'sci', title: '科幻'),
        ),
      );
      await _pumpTurns(tester);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('浏览缓存测试片'), findsOneWidget);
      expect(catCalls, 1);
      expect(listCalls, 1);

      // 等待首轮异步写盘（含 fsync）完成，再清空内存缓存验证磁盘 SWR 首帧先展示旧分类名。
      await tester.runAsync(() async {
        final f = File('${tmpDir.path}/browse-categories-browse_p1.json');
        for (var i = 0; i < 40 && !await f.exists(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      BrowsePageState.debugClearCacheForTest(resetClock: false);
      catName = '最新科幻分类';
      final catCompleter = Completer<List<Map<String, dynamic>>>();
      heldCategories = catCompleter;
      await tester.pumpWidget(
        _appHost(
          const BrowsePage(provider: 'browse_p1', categoryId: 'sci', title: '科幻'),
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await _pumpTurns(tester, turns: 10);
      expect(find.text('科幻电影'), findsWidgets, reason: '磁盘 SWR 快照应先画出旧分类标签');
      catCompleter.complete(<Map<String, dynamic>>[
        <String, dynamic>{'id': 'sci', 'name': catName},
        <String, dynamic>{'id': 'doc', 'name': '纪录片'},
      ]);
      await _pumpTurns(tester);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('最新科幻分类'), findsWidgets);

      // 调用 invalidateProviderCache 后应彻底失效并重拉。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      BrowsePageState.invalidateProviderCache('browse_p1');
      expect(BrowsePageState.debugCategoryCacheLength, 0);
      expect(BrowsePageState.debugPageCacheLength, 0);
      itemTitle = '失效后新片';
      final beforeListCalls = listCalls;
      await tester.pumpWidget(
        _appHost(
          const BrowsePage(provider: 'browse_p1', categoryId: 'sci', title: '科幻'),
        ),
      );
      await _pumpTurns(tester);
      await tester.pump(const Duration(milliseconds: 250));
      expect(listCalls, greaterThan(beforeListCalls));
      expect(find.text('失效后新片'), findsOneWidget);
    });

    testWidgets('DetailPage 32 部热缓存秒出 + 静默后台刷新', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var detailTitle = '热缓存初版剧名';
      Completer<Map<String, Object?>>? heldDetail;
      var detailCalls = 0;

      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'get_detail':
            detailCalls++;
            final pending = heldDetail;
            if (pending != null) {
              return pending.future;
            }
            return <String, Object?>{
              'id': 'mock_d:42',
              'title': detailTitle,
              'description': '用于验证详情页热缓存秒出与静默刷新',
              'kind': 'series',
              'sources': <Map<String, Object?>>[
                <String, Object?>{'code': 'line_a', 'title': '线路甲', 'count': 2},
              ],
              'episodes': <Map<String, Object?>>[
                <String, Object?>{'id': 'ep1', 'title': '第1集', 'flag': 'line_a'},
                <String, Object?>{'id': 'ep2', 'title': '第2集', 'flag': 'line_a'},
              ],
            };
          case 'get_sources':
            return <Map<String, Object?>>[
              <String, Object?>{'code': 'line_a', 'title': '线路甲', 'count': 2},
            ];
          case 'get_episodes':
            return <Map<String, Object?>>[
              <String, Object?>{'id': 'ep1', 'title': '第1集', 'flag': 'line_a'},
              <String, Object?>{'id': 'ep2', 'title': '第2集', 'flag': 'line_a'},
            ];
          case 'get_progress':
            return null;
          case 'list_favorites':
          case 'list_providers':
            return const <Object?>[];
          case 'probe_line_qualities':
            return const <String, Object?>{};
          default:
            return const <Object?>[];
        }
      };

      // 第 1 次进入写入热缓存。
      await tester.pumpWidget(
        _appHost(const DetailPage(provider: 'mock_d', id: '42')),
      );
      await tester.pumpAndSettle();
      expect(find.text('热缓存初版剧名'), findsWidgets);
      expect(DetailPage.debugHotCacheLength, 1);
      expect(detailCalls, 1);

      // 卸载后二次进入，刻意挂起 get_detail：界面应秒出旧缓存标题，待返回后静默刷新为新版标题。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      detailTitle = '静默刷新新版剧名';
      heldDetail = Completer<Map<String, Object?>>();

      await tester.pumpWidget(
        _appHost(const DetailPage(provider: 'mock_d', id: '42')),
      );
      await _pumpTurns(tester, turns: 4);
      expect(
        find.text('热缓存初版剧名'),
        findsWidgets,
        reason: 'get_detail 尚未返回时应秒出热缓存标题',
      );
      expect(find.text('第1集'), findsWidgets);

      heldDetail.complete(<String, Object?>{
        'id': 'mock_d:42',
        'title': detailTitle,
        'description': '静默刷新后的简介',
        'kind': 'series',
        'sources': <Map<String, Object?>>[
          <String, Object?>{'code': 'line_a', 'title': '线路甲', 'count': 2},
        ],
        'episodes': <Map<String, Object?>>[
          <String, Object?>{'id': 'ep1', 'title': '第1集', 'flag': 'line_a'},
          <String, Object?>{'id': 'ep2', 'title': '第2集', 'flag': 'line_a'},
        ],
      });
      await tester.pumpAndSettle();
      expect(find.text('静默刷新新版剧名'), findsWidgets);
      expect(detailCalls, 2);
    });

    testWidgets('FollowPage 10 分钟巡检冷却与单作品时间戳持久化至 UiPrefs', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(480, 840);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      Device.overrideKind(DeviceKind.touchOnly);
      await tester.runAsync(() => UiPrefs.load(tmpDir.path));

      var checkUpdatesCalls = 0;
      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'list_following_for_ui':
            return <Map<String, dynamic>>[
              <String, dynamic>{
                'key': 'p_follow:show0',
                'provider': 'p_follow',
                'native_id': 'show0',
                'title': '追更剧集零',
                'following': true,
                'favorited': false,
                'last_episode_count': 12,
                'last_episode_title': '第12集',
                'unread_count': 1,
              },
            ];
          case 'list_favorites':
          case 'list_progress':
          case 'list_all_progress':
            return const <dynamic>[];
          case 'count_progress':
            return 0;
          case 'check_updates':
            checkUpdatesCalls++;
            return <Map<String, dynamic>>[
              <String, dynamic>{
                'key': 'p_follow:show0',
                'provider': 'p_follow',
                'native_id': 'show0',
                'title': '追更剧集零',
                'new_episodes': 1,
                'latest_episode_title': '第12集',
              },
            ];
          default:
            return const <dynamic>[];
        }
      };

      final key1 = GlobalKey<FollowPageState>();
      await tester.pumpWidget(_appHost(FollowPage(key: key1)));
      await _pumpTurns(tester);

      expect(checkUpdatesCalls, 1);
      final now = DateTime.now();
      expect(key1.currentState!.shouldSweep(now.add(const Duration(minutes: 5))), isFalse);
      expect(key1.currentState!.shouldSweep(now.add(const Duration(minutes: 11))), isTrue);
      expect(key1.currentState!.lastItemSweepAt('p_follow:show0'), isNotNull);
      expect(UiPrefs.get('follow.sweep.last_at'), isNotNull);
      expect(UiPrefs.get('follow.sweep.items'), contains('p_follow:show0'));

      // 卸载后重新挂载（同 UiPrefs 持久态），仍在 10m 冷却窗内不应重复发 check_updates。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      final key2 = GlobalKey<FollowPageState>();
      await tester.pumpWidget(_appHost(FollowPage(key: key2)));
      await _pumpTurns(tester);

      expect(checkUpdatesCalls, 1, reason: '持久化的冷却时间戳应在重挂载后拦截重复巡检');
      expect(key2.currentState!.lastItemSweepAt('p_follow:show0'), isNotNull);
      await tester.runAsync(() => UiPrefs.flush());
    });
  });

  group('P1-16：DetailPage 换源失败回滚 & LivePage 后台刷新剔除已移除源', () {
    tearDown(() {
      SourinCore.debugCallAsyncTransport = null;
      LiveStreamLoader.debugStreamLoader = null;
      LivePageState.debugLiveGroupsFetcher = null;
      SourinApi.debugLiveStreamFetcher = null;
      SourinApi.debugClearLiveStreamCache();
      DetailPage.debugClearHotCacheForTest();
      UiPrefs.debugResetForTest(<String, String>{});
      DiskCache.debugResetForTest();
      debugSkipPlayerCreation = false;
      debugForcePlaying = null;
    });

    testWidgets('DetailPage._pickSource 失败时回滚原线路与剧集、不落盘偏好并弹提示，成功后落盘', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      UiPrefs.debugResetForTest(<String, String>{});
      DetailPage.debugClearHotCacheForTest();
      var failLineB = true;

      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'get_detail':
            return <String, Object?>{
              'id': 'mock_s:99',
              'title': '换源回滚测试剧',
              'description': '验证失败不落盘且回滚原线路',
              'kind': 'series',
              'sources': <Map<String, Object?>>[
                <String, Object?>{'code': 'line_a', 'title': '主线路甲', 'count': 2},
                <String, Object?>{'code': 'line_b', 'title': '备用线路乙', 'count': 2},
              ],
              // 故意只预装 line_a，让切到 line_b 时走真实 get_episodes 失败路径。
              'episodes': <Map<String, Object?>>[
                <String, Object?>{'id': 'a_1', 'title': '甲线第1集', 'flag': 'line_a'},
                <String, Object?>{'id': 'a_2', 'title': '甲线第2集', 'flag': 'line_a'},
              ],
            };
          case 'get_sources':
            return <Map<String, Object?>>[
              <String, Object?>{'code': 'line_a', 'title': '主线路甲', 'count': 2},
              <String, Object?>{'code': 'line_b', 'title': '备用线路乙', 'count': 2},
            ];
          case 'get_episodes':
            final code =
                (args?['sourceCode'] ?? args?['source_code'] ?? '').toString();
            if (code == 'line_b') {
              if (failLineB) {
                throw SourinCoreException('HTTP 502 bad gateway', 'network');
              }
              return <Map<String, Object?>>[
                <String, Object?>{'id': 'b_1', 'title': '乙线第1集', 'flag': 'line_b'},
              ];
            }
            return <Map<String, Object?>>[
              <String, Object?>{'id': 'a_1', 'title': '甲线第1集', 'flag': 'line_a'},
              <String, Object?>{'id': 'a_2', 'title': '甲线第2集', 'flag': 'line_a'},
            ];
          case 'get_progress':
            return null;
          case 'list_favorites':
          case 'list_providers':
            return const <Object?>[];
          case 'probe_line_qualities':
            return const <String, Object?>{};
          default:
            return const <Object?>[];
        }
      };

      await tester.pumpWidget(
        _appHost(const DetailPage(provider: 'mock_s', id: '99')),
      );
      await tester.pumpAndSettle();
      expect(find.text('甲线第1集'), findsOneWidget);

      // 点击失败线路「备用线路乙」：应回滚为甲线剧集、弹出提示、且不把 line_b 写入偏好。
      await tester.tap(find.text('备用线路乙'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('这条线路的剧集加载失败，已保留原线路'), findsOneWidget);
      expect(find.text('甲线第1集'), findsOneWidget);
      expect(UiPrefs.sourcePref('mock_s', '99'), isNot('line_b'));

      // 恢复 line_b 后再次点击：切换成功且偏好持久化为 line_b。
      failLineB = false;
      await tester.tap(find.text('备用线路乙'));
      await tester.pump(const Duration(milliseconds: 100));
      await _pumpTurns(tester);
      await tester.pump(const Duration(seconds: 4));
      expect(find.text('乙线第1集'), findsOneWidget);
      expect(UiPrefs.sourcePref('mock_s', '99'), 'line_b');
    });

    testWidgets('LivePage 后台刷新将 Empty/Error 事件并入 observedLiveProviders 剔除已移除僵尸源', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      debugSkipPlayerCreation = true;
      debugForcePlaying = null;
      DiskCache.debugResetForTest();
      UiPrefs.debugResetForTest(<String, String>{});
      SourinApi.debugClearLiveStreamCache();

      SourinCore.debugCallAsyncTransport = (command, args) async {
        if (command == 'source_catalog_get') {
          return <String, dynamic>{'origins': <dynamic>[], 'groups': <dynamic>[]};
        }
        if (command == 'get_live_stream') {
          final p = args?['provider'] ?? 'p';
          final ch = args?['channel_id'] ?? 'c';
          return <Map<String, dynamic>>[
            <String, dynamic>{
              'url': 'https://live.example.test/$p/$ch.m3u8',
              'kind': 'hls',
            },
          ];
        }
        return const <dynamic>[];
      };

      var round = 0;
      LiveStreamLoader.debugStreamLoader = (onEvent) async {
        round++;
        if (round == 1) {
          onEvent(const LiveStreamInitEvent(total: 3));
          onEvent(
            const LiveStreamGroupEvent(
              group: LiveGroup(
                provider: 'keep_err',
                providerName: '保留报错源',
                channels: <LiveChannel>[
                  LiveChannel(id: 'c1', name: '频道一'),
                ],
              ),
              done: 1,
              total: 3,
            ),
          );
          onEvent(
            const LiveStreamGroupEvent(
              group: LiveGroup(
                provider: 'keep_empty',
                providerName: '保留空源',
                channels: <LiveChannel>[
                  LiveChannel(id: 'c2', name: '频道二'),
                ],
              ),
              done: 2,
              total: 3,
            ),
          );
          onEvent(
            const LiveStreamGroupEvent(
              group: LiveGroup(
                provider: 'removed_zombie',
                providerName: '已删僵尸源',
                channels: <LiveChannel>[
                  LiveChannel(id: 'c3', name: '僵尸频道'),
                ],
              ),
              done: 3,
              total: 3,
            ),
          );
          onEvent(const LiveStreamDoneEvent(done: 3, total: 3));
        } else {
          // 第 2 轮后台刷新：仅返回 keep_empty（空）与 keep_err（报错），
          // removed_zombie 已不存在于后端事件中，应被精准裁剪。
          onEvent(const LiveStreamInitEvent(total: 2));
          onEvent(
            const LiveStreamProviderEmptyEvent(
              provider: 'keep_empty',
              providerName: '保留空源',
              done: 1,
              total: 2,
            ),
          );
          onEvent(
            const LiveStreamProviderErrorEvent(
              provider: 'keep_err',
              providerName: '保留报错源',
              error: 'HTTP 503',
              done: 2,
              total: 2,
            ),
          );
          onEvent(const LiveStreamDoneEvent(done: 2, total: 2));
        }
      };

      final liveKey = GlobalKey<LivePageState>();
      await tester.pumpWidget(_appHost(LivePage(key: liveKey)));
      await _pumpTurns(tester);

      expect(find.byKey(liveChannelTileKey('keep_err', 'c1')), findsOneWidget);
      expect(find.byKey(liveChannelTileKey('keep_empty', 'c2')), findsOneWidget);
      expect(
        find.byKey(liveChannelTileKey('removed_zombie', 'c3')),
        findsOneWidget,
      );

      // 触发后台刷新：removed_zombie 必须被剔除，keep_err 与 keep_empty 仍受 observedLiveProviders 保护。
      await liveKey.currentState!.loadAll(keepSelection: true);
      await _pumpTurns(tester);

      expect(find.byKey(liveChannelTileKey('keep_err', 'c1')), findsOneWidget);
      expect(find.byKey(liveChannelTileKey('keep_empty', 'c2')), findsOneWidget);
      expect(
        find.byKey(liveChannelTileKey('removed_zombie', 'c3')),
        findsNothing,
      );
    });
  });

  group('P2-1 & P2-3：shell 并行预热接线、搜索合帧节流与 _forceRefreshNext 竞态', () {
    tearDown(() {
      SourinCore.debugCallAsyncTransport = null;
      SearchPageState.debugSearchStreamRunner = null;
      SearchPageState.debugAggChannelNamesFetcher = null;
      WorkSearchCache.clear(removeDisk: false);
      DiskCache.debugResetForTest();
      UiPrefs.debugResetForTest(<String, String>{});
    });

    test('shell.dart 冷启动与 _retry 均并行预热缓存并在生命周期退后台统一刷盘', () {
      final code = _stripDartComments(File('lib/shell.dart').readAsStringSync());
      final waitMatches = RegExp(
        r'await\s+Future\.wait<void>\(\[[\s\S]*?WorkCoverCache\.hydrate\(\)[\s\S]*?homeListCache\.preload\(\)[\s\S]*?HomeCinemaView\.hydrateBackdropCache\(\)[\s\S]*?\]\)',
      ).allMatches(code).length;
      expect(
        waitMatches,
        greaterThanOrEqualTo(2),
        reason: '冷启动与 _retry() 两处启动链路都必须并行预热三类磁盘快照',
      );
      expect(
        RegExp(r'CoverDiskCache\.instance\.warmUp\(\)').allMatches(code).length,
        greaterThanOrEqualTo(2),
      );
      expect(code.contains('SourceHealthStore.instance.flush()'), isTrue);
      expect(code.contains('HomeCinemaView.flushBackdropCache()'), isTrue);
      expect(code.contains('LiveHealthCache.flush()'), isTrue);
    });

    testWidgets('SearchPage 流式首包即出 + 80ms 节流合帧 & 缓存命中单次合帧排序', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      WorkSearchCache.clear(removeDisk: false);
      DiskCache.debugResetForTest();
      UiPrefs.debugResetForTest(<String, String>{});
      SearchPageState.debugAggChannelNamesFetcher = () async => const <String, String>{};

      SourinCore.debugCallAsyncTransport = (command, args) async {
        if (command == 'list_providers') {
          return <Map<String, dynamic>>[
            for (final id in <String>['s1', 's2', 's3', 's4'])
              <String, dynamic>{
                'id': id,
                'name': '源$id',
                'kind': 'tvbox',
                'enabled': true,
                'capabilities': <String, dynamic>{'vod': true, 'search': true},
              },
          ];
        }
        return const <dynamic>[];
      };

      final streamGate = Completer<void>();
      var runnerCalls = 0;
      SearchPageState.debugSearchStreamRunner = (keyword, onEvent) async {
        runnerCalls++;
        onEvent(
          SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 's1',
            providerName: '源s1',
            items: <MediaItem>[MediaItem(id: 's1:1', title: '$keyword 第一部')],
          ),
        );
        // 紧接着同步连发 3 个源命中，应在 80ms 节流窗内合并为一次批次提交。
        onEvent(
          SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 's2',
            providerName: '源s2',
            items: <MediaItem>[MediaItem(id: 's2:1', title: '$keyword 第二部')],
          ),
        );
        onEvent(
          SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 's3',
            providerName: '源s3',
            items: <MediaItem>[MediaItem(id: 's3:1', title: '$keyword 第三部')],
          ),
        );
        onEvent(
          SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 's4',
            providerName: '源s4',
            items: <MediaItem>[MediaItem(id: 's4:1', title: '$keyword 第四部')],
          ),
        );
        await streamGate.future;
        onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
      };

      final searchKey = GlobalKey<SearchPageState>();
      await tester.pumpWidget(_appHost(SearchPage(key: searchKey)));
      await _pumpTurns(tester);

      final field = find.byType(EditableText);
      await tester.enterText(field, '星际穿越');
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pump();

      // 首包即时渲染（无需等 80ms 节流窗），此时后续 3 个事件仍在节流队列中。
      expect(find.text('星际穿越 第一部'), findsOneWidget);
      final countAfterFirstHit = searchKey.currentState!.debugBatchFlushCount;
      expect(countAfterFirstHit, 0);

      // 推进 100ms 触发节流合帧：3 个后续事件应合并为 1 次批处理提交。
      await tester.pump(const Duration(milliseconds: 100));
      expect(searchKey.currentState!.debugBatchFlushCount, 1);
      expect(find.text('星际穿越 第四部'), findsOneWidget);

      streamGate.complete();
      await _pumpTurns(tester);
      expect(runnerCalls, 1);

      // 卸载后重挂载以命中 WorkSearchCache：缓存命中应 0 次打流且仅 1 次合帧。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      final searchKey2 = GlobalKey<SearchPageState>();
      await tester.pumpWidget(_appHost(SearchPage(key: searchKey2)));
      await _pumpTurns(tester);

      await tester.enterText(find.byType(EditableText), '星际穿越');
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await _pumpTurns(tester);

      expect(runnerCalls, 1, reason: '应命中 WorkSearchCache 不再重新发流式搜索');
      expect(
        searchKey2.currentState!.debugBatchFlushCount,
        1,
        reason: '缓存命中应一次性排序合帧，而非逐条 setState',
      );
      expect(find.text('星际穿越 第一部'), findsOneWidget);
      expect(find.text('星际穿越 第四部'), findsOneWidget);
    });

    testWidgets('SearchPage _forceRefreshNext 在等待 _providerLoad 且源变更重跑期间不丢失', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      WorkSearchCache.clear(removeDisk: false);
      DiskCache.debugResetForTest();
      UiPrefs.debugResetForTest(<String, String>{});
      SearchPageState.debugAggChannelNamesFetcher = () async => const <String, String>{};

      Completer<List<Map<String, dynamic>>>? heldProviderLoad;
      final defaultProviders = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 's1',
          'name': '源s1',
          'kind': 'tvbox',
          'enabled': true,
          'capabilities': <String, dynamic>{'vod': true, 'search': true},
        },
      ];
      SourinCore.debugCallAsyncTransport = (command, args) async {
        if (command == 'list_providers') {
          if (heldProviderLoad != null) {
            final pending = heldProviderLoad!;
            heldProviderLoad = null;
            return pending.future;
          }
          return defaultProviders;
        }
        return const <dynamic>[];
      };

      var runnerCalls = 0;
      SearchPageState.debugSearchStreamRunner = (keyword, onEvent) async {
        runnerCalls++;
        onEvent(
          SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 's1',
            providerName: '源s1',
            items: <MediaItem>[
              MediaItem(id: 's1:$runnerCalls', title: '$keyword 第$runnerCalls版'),
            ],
          ),
        );
        onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
      };

      // 先跑一次写入缓存。
      final key1 = GlobalKey<SearchPageState>();
      await tester.pumpWidget(_appHost(SearchPage(key: key1)));
      await _pumpTurns(tester);
      await tester.enterText(find.byType(EditableText), '流浪地球');
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await _pumpTurns(tester);
      expect(runnerCalls, 1);

      // 重挂载命中缓存（呈现 search-cache-refresh 刷新按钮）。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      final key2 = GlobalKey<SearchPageState>();
      await tester.pumpWidget(_appHost(SearchPage(key: key2)));
      await _pumpTurns(tester);
      await tester.enterText(find.byType(EditableText), '流浪地球');
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await _pumpTurns(tester);
      expect(runnerCalls, 1);
      final refreshBtn = find.byKey(const ValueKey<String>('search-cache-refresh'));
      expect(refreshBtn, findsOneWidget);

      // 同一同步回合先触发 _refreshSearch()（置 _forceRefreshNext=true 并进入 await _providerLoad），
      // 随即在微任务恢复前调用 providersChanged() 使 _providerEpoch 递增，迫使 _doSearch 循环重试并挂起在 loadB 上。
      final btnWidget = tester.widget<ui.IconButton>(refreshBtn);
      expect(btnWidget.onPressed, isNotNull);
      final loadB = Completer<List<Map<String, dynamic>>>();
      heldProviderLoad = loadB;
      btnWidget.onPressed!();
      final changeFuture = key2.currentState!.providersChanged();
      await tester.pump();
      expect(
        runnerCalls,
        1,
        reason: '等待新 _providerLoad 期间不应提前发起第 2 轮搜索',
      );

      // 即使在重跑前重新写入了匹配新 sourceRevision 的缓存条目，被保留的 _forceRefreshNext 仍应强制击穿并重搜。
      final fp = WorkSearchCache.computeSourceFingerprint(
        <ProviderManifest>[
          ProviderManifest.fromJson(defaultProviders.single),
        ],
      );
      WorkSearchCache.put(
        '流浪地球',
        const <SearchStreamEvent>[
          SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 's1',
            providerName: '源s1',
            items: <MediaItem>[MediaItem(id: 's1:stale', title: '流浪地球 缓存陷阱版')],
          ),
        ],
        sourceFingerprint: fp,
        expectedSourceRevision: WorkSearchCache.sourceRevision,
      );
      loadB.complete(defaultProviders);
      await _pumpTurns(tester);
      await changeFuture;
      await _pumpTurns(tester);

      expect(
        runnerCalls,
        2,
        reason: '等待 _providerLoad 期间发生源变更重跑后，_forceRefreshNext 不应提前清零导致回落命中缓存',
      );
      expect(find.text('流浪地球 第2版'), findsOneWidget);
      expect(find.text('流浪地球 缓存陷阱版'), findsNothing);
    });
  });
}

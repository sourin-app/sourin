import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide Page;

import 'package:sourin_spike/core/douban_autoplay_resolver.dart';
import 'package:sourin_spike/core/home_click_action.dart';
import 'package:sourin_spike/core/home_mode.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/douban_direct_play_page.dart';
import 'package:sourin_spike/ui/widgets/settings_home_mode_panel.dart';
import 'package:sourin_spike/ui/widgets/settings_kit.dart';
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

void main() {
  setUp(() {
    UiPrefs.debugResetForTest();
    HomeModeStore.resetForTest();
    HomeClickActionStore.resetForTest();
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    DoubanAutoPlayResolver.debugResetRunners();
    debugSetSwitchSearchRunner(null);
  });

  tearDown(() {
    DoubanAutoPlayResolver.debugResetRunners();
    debugSetSwitchSearchRunner(null);
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    UiPrefs.debugResetForTest();
    HomeModeStore.resetForTest();
    HomeClickActionStore.resetForTest();
  });

  group('1. UiPrefs.homeMode / homeClickAction 与 Store 持久化', () {
    test('首页布局仅两档、兼容旧 direct 映射与默认不落盘垃圾键', () {
      expect(UiPrefs.homeMode, 'classic');
      expect(UiPrefs.get(UiPrefs.homeModeKey), isNull);
      expect(HomeModeStore.current.value, HomeLayoutMode.classic);
      expect(HomeLayoutMode.values, const [
        HomeLayoutMode.classic,
        HomeLayoutMode.cinema,
      ]);

      expect(HomeLayoutMode.classic.label, '经典');
      expect(HomeLayoutMode.classic.shortLabel, '经典');
      expect(HomeLayoutMode.cinema.label, '影院大图');
      expect(HomeLayoutMode.cinema.shortLabel, '影院');

      expect(HomeLayoutMode.parse('classic'), HomeLayoutMode.classic);
      expect(HomeLayoutMode.parse('cinema'), HomeLayoutMode.cinema);
      // 旧值 'direct' 平滑兼容映射为 classic
      expect(HomeLayoutMode.parse('direct'), HomeLayoutMode.classic);
      expect(HomeLayoutMode.parse('  direct  '), HomeLayoutMode.classic);
      expect(HomeLayoutMode.fromName('direct'), HomeLayoutMode.classic);
      expect(HomeLayoutMode.parse(''), HomeLayoutMode.classic);
      expect(HomeLayoutMode.parse(null), HomeLayoutMode.classic);
      expect(HomeLayoutMode.parse('unknown_mode'), HomeLayoutMode.classic);

      var notifications = 0;
      void listener() => notifications++;
      HomeModeStore.current.addListener(listener);
      addTearDown(() => HomeModeStore.current.removeListener(listener));

      HomeModeStore.set(HomeLayoutMode.cinema);
      expect(HomeModeStore.current.value, HomeLayoutMode.cinema);
      expect(UiPrefs.homeMode, 'cinema');
      expect(UiPrefs.get(UiPrefs.homeModeKey), 'cinema');
      expect(notifications, 1);

      // 重复设置同一模式保持幂等，不重复通知
      HomeModeStore.set(HomeLayoutMode.cinema);
      expect(notifications, 1);

      // 切回 classic 清除存储键，不留默认垃圾键
      HomeModeStore.set(HomeLayoutMode.classic);
      expect(HomeModeStore.current.value, HomeLayoutMode.classic);
      expect(UiPrefs.homeMode, 'classic');
      expect(UiPrefs.get(UiPrefs.homeModeKey), isNull);
      expect(notifications, 2);

      UiPrefs.setHomeMode('   ');
      expect(UiPrefs.get(UiPrefs.homeModeKey), isNull);
    });

    test('HomeClickActionStore 持久化与默认值清理', () async {
      expect(UiPrefs.homeClickAction, 'autoPlay');
      expect(UiPrefs.get(UiPrefs.homeClickActionKey), isNull);
      expect(HomeClickActionStore.current.value, HomeClickAction.autoPlay);

      expect(HomeClickAction.parse('autoPlay'), HomeClickAction.autoPlay);
      expect(HomeClickAction.parse('detail'), HomeClickAction.detail);
      expect(HomeClickAction.parse('unknown'), HomeClickAction.autoPlay);

      var notifications = 0;
      void listener() => notifications++;
      HomeClickActionStore.current.addListener(listener);
      addTearDown(() => HomeClickActionStore.current.removeListener(listener));

      HomeClickActionStore.set(HomeClickAction.detail);
      expect(HomeClickActionStore.current.value, HomeClickAction.detail);
      expect(UiPrefs.homeClickAction, 'detail');
      expect(UiPrefs.get(UiPrefs.homeClickActionKey), 'detail');
      expect(notifications, 1);

      HomeClickActionStore.set(HomeClickAction.detail);
      expect(notifications, 1);

      HomeClickActionStore.set(HomeClickAction.autoPlay);
      expect(HomeClickActionStore.current.value, HomeClickAction.autoPlay);
      expect(UiPrefs.get(UiPrefs.homeClickActionKey), isNull);
      expect(notifications, 2);
    });

    test('syncFromPrefs 同步持久化值并兼容旧 direct 配置', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'sourin_home_mode_test_',
      );
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      await UiPrefs.load(tempDir.path);
      HomeModeStore.set(HomeLayoutMode.cinema);
      HomeClickActionStore.set(HomeClickAction.detail);
      await UiPrefs.flush();

      UiPrefs.debugResetForTest();
      HomeModeStore.resetForTest(HomeLayoutMode.classic);
      HomeClickActionStore.resetForTest(HomeClickAction.autoPlay);

      await UiPrefs.load(tempDir.path);
      HomeModeStore.syncFromPrefs();
      HomeClickActionStore.syncFromPrefs();
      expect(HomeModeStore.current.value, HomeLayoutMode.cinema);
      expect(HomeClickActionStore.current.value, HomeClickAction.detail);

      // 历史旧值 'direct' 映射到 classic + autoPlay
      UiPrefs.set(UiPrefs.homeModeKey, 'direct');
      UiPrefs.remove(UiPrefs.homeClickActionKey);
      HomeModeStore.syncFromPrefs();
      HomeClickActionStore.syncFromPrefs();
      expect(HomeModeStore.current.value, HomeLayoutMode.classic);
      expect(HomeClickActionStore.current.value, HomeClickAction.autoPlay);

      // 写入未知值时回退到 classic
      UiPrefs.set(UiPrefs.homeModeKey, 'corrupted-layout');
      HomeModeStore.syncFromPrefs();
      expect(HomeModeStore.current.value, HomeLayoutMode.classic);
    });
  });

  group('2. DoubanAutoPlayResolver preferCurrentSource', () {
    test('a) 当前源可直接起播时零跨源搜索并直接返回当前源', () async {
      var searchCalls = 0;
      final progresses = <DoubanAutoPlayProgress>[];

      final resolver = DoubanAutoPlayResolver(
        searchRunner: (_, _) async {
          searchCalls++;
        },
        detailRunner: (provider, id) async {
          expect(provider, 'csp-alpha');
          expect(id, '101');
          return MediaDetail(
            id: '$provider:$id',
            title: '流浪地球2',
            episodes: const [
              Episode(id: 'ep-direct-1', title: '正片', index: 1, flag: 'hd'),
            ],
          );
        },
        resolveRunner: (provider, episodeId, {req}) async {
          expect(provider, 'csp-alpha');
          expect(episodeId, 'ep-direct-1');
          return const [
            StreamCandidate(url: 'https://cdn.example.com/earth2.m3u8'),
          ];
        },
      );

      final result = await resolver.resolve(
        const MediaItem(
          id: 'csp-alpha:101',
          provider: 'csp-alpha',
          title: '流浪地球2',
        ),
        preferCurrentSource: true,
        preferProviderName: '影视甲',
        onProgress: progresses.add,
      );

      expect(searchCalls, 0);
      expect(result.isSuccess, isTrue);
      expect(result.searchedSources, 1);
      expect(result.matchedCandidates, 1);
      expect(result.triedAttempts, isEmpty);
      expect(result.match!.provider, 'csp-alpha');
      expect(result.match!.providerName, '影视甲');
      expect(result.match!.mediaId, '101');
      expect(result.match!.episodeId, 'ep-direct-1');
      expect(result.match!.sourceCode, 'hd');
      expect(
        progresses.any(
          (p) =>
              p.stage == DoubanAutoPlayStage.probing &&
              p.message == '正在连接「影视甲」直接起播…',
        ),
        isTrue,
      );
      expect(progresses.last.stage, DoubanAutoPlayStage.resolved);
    });

    test(
      'b) 当前源解析流失败时自动跨源按可用性优先回退低延迟源，不重复探测当前源与 demo/csp-douban',
      () async {
        SourceAvailabilityStore.recordAll([
          const SourceAvailabilityResult(
            id: 'csp-alpha',
            name: '影视甲',
            status: SourceAvailabilityStatus.available,
            reachable: true,
            latencyMs: 50,
          ),
          const SourceAvailabilityResult(
            id: 'slow-src',
            name: '不可用源',
            status: SourceAvailabilityStatus.unavailable,
            reachable: false,
          ),
          const SourceAvailabilityResult(
            id: 'mid-src',
            name: '中速可用源',
            status: SourceAvailabilityStatus.available,
            reachable: true,
            latencyMs: 320,
          ),
          const SourceAvailabilityResult(
            id: 'fast-src',
            name: '低延迟可用源',
            status: SourceAvailabilityStatus.available,
            reachable: true,
            latencyMs: 90,
          ),
        ]);

        final probedKeys = <String>[];
        final progresses = <DoubanAutoPlayProgress>[];

        final resolver = DoubanAutoPlayResolver(
          initialWaitWindow: const Duration(milliseconds: 60),
          searchRunner: (keyword, onEvent) async {
            expect(keyword, '三体');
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
            // 与当前源同一源同一片，必须被 probedKeys 去重跳过
            onEvent(
              const SearchStreamEvent(
                kind: SearchEventKind.hit,
                provider: 'csp-alpha',
                providerName: '影视甲',
                items: [MediaItem(id: 'csp-alpha:101', title: '三体')],
              ),
            );
            onEvent(
              const SearchStreamEvent(
                kind: SearchEventKind.hit,
                provider: 'slow-src',
                providerName: '不可用源',
                items: [MediaItem(id: 'slow-src:9', title: '三体')],
              ),
            );
            onEvent(
              const SearchStreamEvent(
                kind: SearchEventKind.hit,
                provider: 'mid-src',
                providerName: '中速可用源',
                items: [MediaItem(id: 'mid-src:8', title: '三体')],
              ),
            );
            onEvent(
              const SearchStreamEvent(
                kind: SearchEventKind.hit,
                provider: 'fast-src',
                providerName: '低延迟可用源',
                items: [MediaItem(id: 'fast-src:202', title: '三体')],
              ),
            );
            onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
          },
          detailRunner: (provider, id) async {
            probedKeys.add('$provider:$id');
            return MediaDetail(
              id: '$provider:$id',
              title: '三体',
              episodes: [
                Episode(id: 'ep-$provider', title: '第1集', index: 1),
              ],
            );
          },
          resolveRunner: (provider, episodeId, {req}) async {
            if (provider == 'csp-alpha') {
              return const [StreamCandidate(url: '')];
            }
            return [
              StreamCandidate(url: 'https://cdn.example.com/$provider.m3u8'),
            ];
          },
        );

        final result = await resolver.resolve(
          const MediaItem(
            id: 'csp-alpha:101',
            provider: 'csp-alpha',
            title: '三体',
          ),
          preferCurrentSource: true,
          preferProviderName: '影视甲',
          onProgress: progresses.add,
        );

        expect(result.isSuccess, isTrue);
        expect(probedKeys, ['csp-alpha:101', 'fast-src:202']);
        expect(probedKeys.where((k) => k == 'csp-alpha:101').length, 1);
        expect(probedKeys.any((k) => k.startsWith('demo:')), isFalse);
        expect(probedKeys.any((k) => k.startsWith('csp-douban:')), isFalse);
        expect(result.match!.provider, 'fast-src');
        expect(result.triedAttempts.length, 1);
        expect(result.triedAttempts.single.provider, 'csp-alpha');
        expect(result.triedAttempts.single.reason, '无有效可播放流');
        expect(
          progresses.any(
            (p) =>
                p.message == '「影视甲」不可用（无有效可播放流），正在按可用性检测结果自动回退其他源…',
          ),
          isTrue,
        );
      },
    );

    test('b2) 当前源与全部回退源均失败时汇总全部 triedAttempts 及失败原因', () async {
      final resolver = DoubanAutoPlayResolver(
        initialWaitWindow: const Duration(milliseconds: 20),
        searchRunner: (_, onEvent) async {
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'backup-src',
              providerName: '备用源',
              items: [MediaItem(id: 'backup-src:2', title: '沙丘')],
            ),
          );
          onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
        },
        detailRunner: (provider, id) async {
          if (provider == 'csp-alpha') {
            throw Exception('detail failed');
          }
          return MediaDetail(
            id: '$provider:$id',
            title: '沙丘',
            episodes: const [Episode(id: 'ep-b', title: '正片', index: 1)],
          );
        },
        resolveRunner: (_, _, {req}) async => const <StreamCandidate>[],
      );

      final result = await resolver.resolve(
        const MediaItem(
          id: 'csp-alpha:1',
          provider: 'csp-alpha',
          title: '沙丘',
        ),
        preferCurrentSource: true,
        preferProviderName: '影视甲',
      );

      expect(result.isSuccess, isFalse);
      expect(result.triedAttempts.length, 2);
      expect(result.triedAttempts[0].provider, 'csp-alpha');
      expect(result.triedAttempts[0].reason, '获取详情失败');
      expect(result.triedAttempts[1].provider, 'backup-src');
      expect(result.triedAttempts[1].reason, '无有效可播放流');
      expect(result.failureReason, contains('尝试 2 条候选线路均无法起播'));
    });

    test('c) 豆瓣与 catalogOnly 卡片即便开启 preferCurrentSource 也跳过直连并跨源寻源', () async {
      final probedProviders = <String>[];
      var searchCalls = 0;

      final resolver = DoubanAutoPlayResolver(
        initialWaitWindow: const Duration(milliseconds: 20),
        catalogOnlyProviderIds: const <String>{'custom-rank'},
        searchRunner: (keyword, onEvent) async {
          searchCalls++;
          onEvent(
            SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'vod-ok',
              providerName: '可用点播源',
              items: [MediaItem(id: 'vod-ok:7', title: keyword)],
            ),
          );
          onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
        },
        detailRunner: (provider, id) async {
          probedProviders.add(provider);
          return MediaDetail(
            id: '$provider:$id',
            title: '繁花',
            episodes: const [Episode(id: 'ep-1', title: '第1集', index: 1)],
          );
        },
        resolveRunner: (_, _, {req}) async => const [
          StreamCandidate(url: 'https://cdn.example.com/ok.m3u8'),
        ],
      );

      final doubanRes = await resolver.resolve(
        const MediaItem(
          id: 'csp-douban:300',
          provider: 'csp-douban',
          title: '繁花',
        ),
        preferCurrentSource: true,
        preferProviderName: '豆瓣推荐',
      );
      expect(doubanRes.isSuccess, isTrue);
      expect(doubanRes.match!.provider, 'vod-ok');
      expect(doubanRes.triedAttempts, isEmpty);

      final rankRes = await resolver.resolve(
        const MediaItem(
          id: 'custom-rank:400',
          provider: 'custom-rank',
          title: '繁花',
        ),
        preferCurrentSource: true,
        preferProviderName: '热播榜',
      );
      expect(rankRes.isSuccess, isTrue);
      expect(rankRes.match!.provider, 'vod-ok');
      expect(rankRes.triedAttempts, isEmpty);

      expect(searchCalls, 2);
      expect(probedProviders, ['vod-ok', 'vod-ok']);
      expect(probedProviders, isNot(contains('csp-douban')));
      expect(probedProviders, isNot(contains('custom-rank')));
    });

    test('d) 命中本地观看历史时优先按历史源与历史剧集续播（支持精确 ID 与片名匹配）', () async {
      var searchCalls = 0;
      final resolvedReqEpIds = <String>[];

      final resolver = DoubanAutoPlayResolver(
        historyRunner: ({limit = 100}) async => const [
          HistoryEntry(
            key: 'csp-hist:777',
            provider: 'csp-hist',
            nativeId: '777',
            title: '漫长的季节',
            episodeTitle: '第6集',
            position: 420,
            duration: 3600,
            watchedAt: 2000,
          ),
        ],
        progressRunner: (provider, id) async => Progress(
          key: '$provider:$id:ep-6',
          provider: provider,
          nativeId: id,
          title: '漫长的季节',
          episodeId: 'ep-6',
          episodeTitle: '第6集',
          position: 435,
          duration: 3600,
        ),
        enabledProvidersRunner: () async => const <String>{'csp-hist'},
        searchRunner: (_, _) async => searchCalls++,
        detailRunner: (provider, id) async {
          expect(provider, 'csp-hist');
          expect(id, '777');
          return MediaDetail(
            id: '$provider:$id',
            title: '漫长的季节',
            episodes: const [
              Episode(id: 'ep-1', title: '第1集', index: 1),
              Episode(id: 'ep-6', title: '第6集', index: 6),
              Episode(id: 'ep-7', title: '第7集', index: 7),
            ],
          );
        },
        resolveRunner: (provider, episodeId, {req}) async {
          resolvedReqEpIds.add(episodeId);
          return const [
            StreamCandidate(url: 'https://cdn.example.com/season-ep6.m3u8'),
          ];
        },
      );

      // 从豆瓣目录卡片进入，凭片名命中历史源 csp-hist 第6集续播
      final result = await resolver.resolve(
        const MediaItem(
          id: 'csp-douban:999',
          provider: 'csp-douban',
          title: '漫长的季节',
        ),
      );

      expect(searchCalls, 0);
      expect(result.isSuccess, isTrue);
      expect(result.match!.fromHistory, isTrue);
      expect(result.match!.provider, 'csp-hist');
      expect(result.match!.mediaId, '777');
      expect(result.match!.episodeId, 'ep-6');
      expect(result.match!.episodeIndex, 1);
      expect(result.match!.resumePosition, 435);
      expect(result.match!.historyEntry?.key, 'csp-hist:777');
      expect(resolvedReqEpIds, ['ep-6']);
    });

    test('e) 历史源已被禁用时跳过历史并正常走当前源或跨源回退', () async {
      final resolver = DoubanAutoPlayResolver(
        historyRunner: ({limit = 100}) async => const [
          HistoryEntry(
            key: 'csp-disabled:1',
            provider: 'csp-disabled',
            nativeId: '1',
            title: '庆余年',
            episodeTitle: '第3集',
            watchedAt: 3000,
          ),
        ],
        enabledProvidersRunner: () async => const <String>{'csp-alpha'},
        searchRunner: (_, _) async {},
        detailRunner: (provider, id) async {
          expect(provider, 'csp-alpha');
          return MediaDetail(
            id: '$provider:$id',
            title: '庆余年',
            episodes: const [Episode(id: 'ep-1', title: '第1集', index: 1)],
          );
        },
        resolveRunner: (_, _, {req}) async => const [
          StreamCandidate(url: 'https://cdn.example.com/qyn.m3u8'),
        ],
      );

      final result = await resolver.resolve(
        const MediaItem(
          id: 'csp-alpha:2',
          provider: 'csp-alpha',
          title: '庆余年',
        ),
        preferCurrentSource: true,
      );

      expect(result.isSuccess, isTrue);
      expect(result.match!.fromHistory, isFalse);
      expect(result.match!.provider, 'csp-alpha');
    });
  });

  group('3. DoubanDirectPlayPage preferCurrentSource', () {
    testWidgets('首帧展示当前源直连文案并在解析后直接进入播放器（零跨源搜索）', (tester) async {
      final initialGate = Completer<MediaDetail>();
      await tester.pumpWidget(
        _host(
          DoubanDirectPlayPage(
            item: const MediaItem(
              id: 'csp-alpha:55',
              provider: 'csp-alpha',
              title: '奥本海默',
            ),
            preferCurrentSource: true,
            currentProviderName: '影视甲',
            resolver: DoubanAutoPlayResolver(
              searchRunner: (_, _) async => fail('不应触发跨源搜索'),
              detailRunner: (_, _) => initialGate.future,
              resolveRunner: (_, _, {req}) async => const [
                StreamCandidate(url: 'https://cdn.example.com/direct.m3u8'),
              ],
            ),
            playerBuilder: (match) =>
                Scaffold(body: Text('首帧直播进入:${match.provider}:${match.mediaId}')),
          ),
        ),
      );
      expect(find.text('正在连接当前源播放《奥本海默》…'), findsOneWidget);

      await tester.pump();
      expect(find.text('正在连接「影视甲」直接起播…'), findsOneWidget);

      initialGate.complete(
        const MediaDetail(
          id: 'csp-alpha:55',
          title: '奥本海默',
          episodes: [Episode(id: 'ep-55', title: '正片', index: 1)],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('首帧直播进入:csp-alpha:55'), findsOneWidget);
    });

    testWidgets('通过 Navigator.push 进入后起播成功以 pushReplacement 替换加载页', (
      tester,
    ) async {
      final detailGate = Completer<MediaDetail>();
      var searchCalls = 0;

      final resolver = DoubanAutoPlayResolver(
        searchRunner: (_, _) async => searchCalls++,
        detailRunner: (_, _) => detailGate.future,
        resolveRunner: (_, _, {req}) async => const [
          StreamCandidate(url: 'https://cdn.example.com/direct.m3u8'),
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
              item: const MediaItem(
                id: 'csp-alpha:55',
                provider: 'csp-alpha',
                title: '奥本海默',
              ),
              preferCurrentSource: true,
              currentProviderName: '影视甲',
              resolver: resolver,
              playerBuilder: (match) => Scaffold(
                body: Text('直播进入:${match.provider}:${match.mediaId}'),
              ),
            ),
          ),
        ),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('正在连接「影视甲」直接起播…'), findsOneWidget);

      detailGate.complete(
        const MediaDetail(
          id: 'csp-alpha:55',
          title: '奥本海默',
          episodes: [Episode(id: 'ep-55', title: '正片', index: 1)],
        ),
      );
      await tester.pumpAndSettle();

      expect(searchCalls, 0);
      expect(find.text('直播进入:csp-alpha:55'), findsOneWidget);
      expect(find.byType(DoubanDirectPlayPage), findsNothing);

      Navigator.of(rootContext).pop();
      await tester.pumpAndSettle();
      expect(find.text('首页占位'), findsOneWidget);
    });

    testWidgets('当前源失败后可重新寻源成功，也可打开手动选源并传入当前源名称', (tester) async {
      var detailAttempts = 0;
      final resolver = DoubanAutoPlayResolver(
        initialWaitWindow: const Duration(milliseconds: 10),
        searchRunner: (_, onEvent) async {
          onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
        },
        detailRunner: (provider, id) async {
          detailAttempts++;
          if (detailAttempts == 1) {
            throw Exception('temporarily down');
          }
          return MediaDetail(
            id: '$provider:$id',
            title: '长安三万里',
            episodes: const [Episode(id: 'ep-retry', title: '正片', index: 1)],
          );
        },
        resolveRunner: (_, _, {req}) async => const [
          StreamCandidate(url: 'https://cdn.example.com/retry.m3u8'),
        ],
      );

      debugSetSwitchSearchRunner((kw, onEvent) async {
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'csp-alpha',
            providerName: '影视甲',
            items: [MediaItem(id: 'csp-alpha:66', title: '长安三万里')],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'csp-beta',
            providerName: '影视乙',
            items: [MediaItem(id: 'csp-beta:77', title: '长安三万里')],
          ),
        );
        onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
      });

      await tester.pumpWidget(
        _host(
          DoubanDirectPlayPage(
            item: const MediaItem(
              id: 'csp-alpha:66',
              provider: 'csp-alpha',
              title: '长安三万里',
            ),
            preferCurrentSource: true,
            currentProviderName: '影视甲',
            resolver: resolver,
            playerBuilder: (match) => Scaffold(
              body: Text('恢复播放:${match.provider}:${match.episodeId}'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('《长安三万里》未找到可播放线路'), findsOneWidget);
      expect(find.text('影视甲：获取详情失败'), findsOneWidget);

      // 打开手动选源：验证弹窗展示当前源名称并排除当前源，再关闭测试重试流程
      await tester.tap(find.text('手动选源'));
      await tester.pumpAndSettle();
      expect(find.textContaining('影视甲'), findsAtLeastNWidgets(1));
      expect(find.text('影视乙'), findsOneWidget);

      await tester.tap(find.text('长安三万里').last);
      await tester.pumpAndSettle();
      expect(find.text('恢复播放:csp-beta:ep-retry'), findsOneWidget);
    });

    testWidgets('失败后点击重新寻源可重新起播当前源', (tester) async {
      var tries = 0;
      final resolver = DoubanAutoPlayResolver(
        initialWaitWindow: const Duration(milliseconds: 10),
        searchRunner: (_, onEvent) async {
          onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
        },
        detailRunner: (provider, id) async {
          tries++;
          if (tries == 1) {
            throw Exception('timeout');
          }
          return MediaDetail(
            id: '$provider:$id',
            title: '封神第一部',
            episodes: const [Episode(id: 'ep-fs', title: '正片', index: 1)],
          );
        },
        resolveRunner: (_, _, {req}) async => const [
          StreamCandidate(url: 'https://cdn.example.com/fs.m3u8'),
        ],
      );

      await tester.pumpWidget(
        _host(
          DoubanDirectPlayPage(
            item: const MediaItem(
              id: 'csp-alpha:88',
              provider: 'csp-alpha',
              title: '封神第一部',
            ),
            preferCurrentSource: true,
            resolver: resolver,
            playerBuilder: (match) =>
                Scaffold(body: Text('重试成功:${match.provider}:${match.mediaId}')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('重新寻源'), findsOneWidget);
      await tester.tap(find.text('重新寻源'));
      await tester.pumpAndSettle();

      expect(find.text('重试成功:csp-alpha:88'), findsOneWidget);
    });
  });

  group('4. SettingsHomeModePanel', () {
    testWidgets('展示并切换两档首页布局与两档点击作品行为，实时更新 Store 与 UiPrefs', (
      tester,
    ) async {
      await tester.pumpWidget(
        _host(const SingleChildScrollView(child: SettingsHomeModePanel())),
      );
      await tester.pumpAndSettle();

      expect(find.text('首页与点击行为'), findsOneWidget);
      expect(find.text('首页布局'), findsOneWidget);
      expect(find.text('点击作品行为'), findsOneWidget);
      expect(find.text(HomeLayoutMode.classic.label), findsOneWidget);
      expect(find.text(HomeLayoutMode.cinema.label), findsOneWidget);
      expect(find.text(HomeLayoutMode.classic.description), findsOneWidget);
      expect(find.text(HomeClickAction.autoPlay.label), findsOneWidget);
      expect(find.text(HomeClickAction.detail.label), findsOneWidget);
      expect(find.text(HomeClickAction.autoPlay.description), findsOneWidget);

      final descText = tester.widget<Text>(
        find.byKey(const ValueKey<String>('settings-home-mode-description')),
      );
      expect(descText.style?.letterSpacing, 0);

      expect(
        tester
            .widget<SettingsGesturePill>(
              find.widgetWithText(
                SettingsGesturePill,
                HomeLayoutMode.classic.label,
              ),
            )
            .selected,
        isTrue,
      );
      expect(
        tester
            .widget<SettingsGesturePill>(
              find.widgetWithText(
                SettingsGesturePill,
                HomeClickAction.autoPlay.label,
              ),
            )
            .selected,
        isTrue,
      );

      // 切换到影院大图
      await tester.tap(find.text(HomeLayoutMode.cinema.label));
      await tester.pumpAndSettle();
      expect(HomeModeStore.current.value, HomeLayoutMode.cinema);
      expect(UiPrefs.homeMode, 'cinema');
      expect(find.text(HomeLayoutMode.cinema.description), findsOneWidget);

      // 切换点击作品行为为进入影视详情页
      await tester.tap(find.text(HomeClickAction.detail.label));
      await tester.pumpAndSettle();
      expect(HomeClickActionStore.current.value, HomeClickAction.detail);
      expect(UiPrefs.homeClickAction, 'detail');
      expect(find.text(HomeClickAction.detail.description), findsOneWidget);
      expect(
        tester
            .widget<SettingsGesturePill>(
              find.widgetWithText(
                SettingsGesturePill,
                HomeClickAction.detail.label,
              ),
            )
            .selected,
        isTrue,
      );

      // 切回经典布局与直接进入播放页
      await tester.tap(find.text(HomeLayoutMode.classic.label));
      await tester.pumpAndSettle();
      await tester.tap(find.text(HomeClickAction.autoPlay.label));
      await tester.pumpAndSettle();
      expect(HomeModeStore.current.value, HomeLayoutMode.classic);
      expect(UiPrefs.homeMode, 'classic');
      expect(UiPrefs.get(UiPrefs.homeModeKey), isNull);
      expect(HomeClickActionStore.current.value, HomeClickAction.autoPlay);
      expect(UiPrefs.get(UiPrefs.homeClickActionKey), isNull);

      // 外部修改 Store 时面板实时同步
      HomeModeStore.set(HomeLayoutMode.cinema);
      HomeClickActionStore.set(HomeClickAction.detail);
      await tester.pumpAndSettle();
      expect(find.text(HomeLayoutMode.cinema.description), findsOneWidget);
      expect(find.text(HomeClickAction.detail.description), findsOneWidget);
      // 冲刷 UiPrefs 300ms 延迟落盘定时器，避免遗留 pending timer
      await tester.pump(const Duration(milliseconds: 350));
      expect(tester.takeException(), isNull);
    });
  });
}

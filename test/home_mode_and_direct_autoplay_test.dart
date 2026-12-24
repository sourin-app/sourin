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
      expect(UiPrefs.get(UiPrefs.homeModeKey), isNull);
      expect(HomeModeStore.defaultMode, HomeLayoutMode.cinema);
      expect(HomeModeStore.current.value, HomeLayoutMode.cinema);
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
      expect(HomeLayoutMode.parse(''), HomeLayoutMode.cinema);
      expect(HomeLayoutMode.parse(null), HomeLayoutMode.cinema);
      expect(HomeLayoutMode.parse('unknown_mode'), HomeLayoutMode.cinema);

      var notifications = 0;
      void listener() => notifications++;
      HomeModeStore.current.addListener(listener);
      addTearDown(() => HomeModeStore.current.removeListener(listener));

      HomeModeStore.set(HomeLayoutMode.classic);
      expect(HomeModeStore.current.value, HomeLayoutMode.classic);
      expect(UiPrefs.get(UiPrefs.homeModeKey), 'classic');
      expect(notifications, 1);

      // 重复设置同一模式保持幂等，不重复通知
      HomeModeStore.set(HomeLayoutMode.classic);
      expect(notifications, 1);

      // 切回默认 cinema 清除存储键，不留默认垃圾键
      HomeModeStore.set(HomeLayoutMode.cinema);
      expect(HomeModeStore.current.value, HomeLayoutMode.cinema);
      expect(UiPrefs.get(UiPrefs.homeModeKey), isNull);
      expect(notifications, 2);
    });

    test('HomeClickActionStore 持久化与默认值清理', () async {
      expect(UiPrefs.get(UiPrefs.homeClickActionKey), isNull);
      expect(HomeClickActionStore.defaultAction, HomeClickAction.detail);
      expect(HomeClickActionStore.current.value, HomeClickAction.detail);

      expect(HomeClickAction.parse('autoPlay'), HomeClickAction.autoPlay);
      expect(HomeClickAction.parse('detail'), HomeClickAction.detail);
      expect(HomeClickAction.parse(''), HomeClickAction.detail);
      expect(HomeClickAction.parse(null), HomeClickAction.detail);
      expect(HomeClickAction.parse('unknown'), HomeClickAction.detail);

      var notifications = 0;
      void listener() => notifications++;
      HomeClickActionStore.current.addListener(listener);
      addTearDown(() => HomeClickActionStore.current.removeListener(listener));

      HomeClickActionStore.set(HomeClickAction.autoPlay);
      expect(HomeClickActionStore.current.value, HomeClickAction.autoPlay);
      expect(UiPrefs.get(UiPrefs.homeClickActionKey), 'autoPlay');
      expect(notifications, 1);

      HomeClickActionStore.set(HomeClickAction.autoPlay);
      expect(notifications, 1);

      HomeClickActionStore.set(HomeClickAction.detail);
      expect(HomeClickActionStore.current.value, HomeClickAction.detail);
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
      HomeModeStore.set(HomeLayoutMode.classic);
      HomeClickActionStore.set(HomeClickAction.autoPlay);
      await UiPrefs.flush();

      UiPrefs.debugResetForTest();
      HomeModeStore.resetForTest(HomeLayoutMode.cinema);
      HomeClickActionStore.resetForTest(HomeClickAction.detail);

      await UiPrefs.load(tempDir.path);
      HomeModeStore.syncFromPrefs();
      HomeClickActionStore.syncFromPrefs();
      expect(HomeModeStore.current.value, HomeLayoutMode.classic);
      expect(HomeClickActionStore.current.value, HomeClickAction.autoPlay);

      // 历史旧值 'direct' 映射到 classic + autoPlay
      UiPrefs.set(UiPrefs.homeModeKey, 'direct');
      UiPrefs.remove(UiPrefs.homeClickActionKey);
      HomeModeStore.syncFromPrefs();
      HomeClickActionStore.syncFromPrefs();
      expect(HomeModeStore.current.value, HomeLayoutMode.classic);
      expect(HomeClickActionStore.current.value, HomeClickAction.autoPlay);

      // 写入未知值时回退到默认 cinema
      UiPrefs.set(UiPrefs.homeModeKey, 'corrupted-layout');
      HomeModeStore.syncFromPrefs();
      expect(HomeModeStore.current.value, HomeLayoutMode.cinema);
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
      'b) 当前源解析流失败时自动跨源按可用性优先回退低延迟源，不重复探测当前源与 demo/catalogOnly',
      () async {
        CatalogOnlyProviderStore.sync(const [
          ProviderManifest(
            id: 'csp-douban',
            name: '豆瓣推荐',
            capabilities: Capabilities(vod: false, catalogOnly: true),
          ),
        ]);
        addTearDown(CatalogOnlyProviderStore.clear);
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
            if (provider == 'mid-src') {
              await Future<void>.delayed(const Duration(milliseconds: 40));
            } else if (provider == 'slow-src') {
              await Future<void>.delayed(const Duration(milliseconds: 80));
            }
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
        expect(probedKeys.take(2).toList(), ['csp-alpha:101', 'fast-src:202']);
        if (probedKeys.contains('mid-src:8') &&
            probedKeys.contains('slow-src:9')) {
          expect(
            probedKeys.indexOf('mid-src:8'),
            lessThan(probedKeys.indexOf('slow-src:9')),
          );
        }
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
        catalogOnlyProviderIds: const <String>{'csp-douban', 'custom-rank'},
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

      // 第二次同片名解析命中 3 分钟内存搜索缓存，不重复扇出搜索
      expect(searchCalls, 1);
      expect(probedProviders, ['vod-ok', 'vod-ok']);
      expect(probedProviders, isNot(contains('csp-douban')));
      expect(probedProviders, isNot(contains('custom-rank')));

      // 显式绕过缓存时重新触发全源搜索
      final bypassRes = await resolver.resolve(
        const MediaItem(
          id: 'csp-douban:300',
          provider: 'csp-douban',
          title: '繁花',
        ),
        bypassSearchCache: true,
      );
      expect(bypassRes.isSuccess, isTrue);
      expect(searchCalls, 2);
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

    test('f) 自动寻源保留自定义线路，空剧集回退到可用源', () async {
      SourceAvailabilityStore.recordAll(const [
        SourceAvailabilityResult(
          id: 'src-empty',
          name: '空线路源',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 40,
        ),
        SourceAvailabilityResult(
          id: 'mixed-vod',
          name: '混合影视源',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 120,
        ),
      ]);

      final detailProviders = <String>[];
      final resolvedEpisodes = <String>[];

      final resolver = DoubanAutoPlayResolver(
        initialWaitWindow: const Duration(milliseconds: 30),
        maxConcurrency: 1,
        searchRunner: (keyword, onEvent) async {
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'src-empty',
              providerName: '空线路源',
              items: [MediaItem(id: 'src-empty:2', title: '黑神话')],
            ),
          );
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'mixed-vod',
              providerName: '混合影视源',
              items: [MediaItem(id: 'mixed-vod:3', title: '黑神话')],
            ),
          );
          onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
        },
        detailRunner: (provider, id) async {
          detailProviders.add(provider);
          if (provider == 'src-empty') {
            return const MediaDetail(
              id: 'src-empty:2',
              title: '黑神话',
              sources: [
                PlaySource(code: 'custom-a', title: '自定义甲'),
                PlaySource(code: 'custom-b', title: '自定义乙'),
              ],
            );
          }
          return const MediaDetail(
            id: 'mixed-vod:3',
            title: '黑神话',
            episodes: [
              Episode(id: '', title: '无效剧集', index: 1),
              Episode(
                id: 'ep-direct-1',
                title: '第1集',
                index: 1,
                flag: '高清直链',
              ),
            ],
          );
        },
        episodesRunner: (_, _, _) async => const [],
        resolveRunner: (provider, episodeId, {req}) async {
          resolvedEpisodes.add('$provider:$episodeId');
          return const [
            StreamCandidate(url: 'https://cdn.example.com/direct.m3u8'),
          ];
        },
      );

      final res = await resolver.resolve(
        const MediaItem(id: 'csp-douban:801', title: '黑神话'),
      );

      expect(res.isSuccess, isTrue);
      expect(detailProviders, ['src-empty', 'mixed-vod']);
      expect(resolvedEpisodes, ['mixed-vod:ep-direct-1']);
      expect(res.match!.provider, 'mixed-vod');
      expect(res.match!.episodeId, 'ep-direct-1');
      expect(
        res.triedAttempts.any(
          (a) => a.provider == 'src-empty' && a.reason == '未找到可播剧集',
        ),
        isTrue,
      );
    });

    test('g) 有界并发竞速上限为 4 路，快速候选率先胜出并取消其余在途探测', () async {
      final gates = <String, Completer<MediaDetail>>{
        'src-1': Completer<MediaDetail>(),
        'src-2': Completer<MediaDetail>(),
        'src-3': Completer<MediaDetail>(),
      };
      final started = <String>[];
      final resolvedProviders = <String>[];
      var inFlight = 0;
      var maxObservedInFlight = 0;

      final resolver = DoubanAutoPlayResolver(
        initialWaitWindow: const Duration(milliseconds: 20),
        maxConcurrency: 4,
        searchRunner: (_, onEvent) async {
          for (var i = 1; i <= 6; i++) {
            onEvent(
              SearchStreamEvent(
                kind: SearchEventKind.hit,
                provider: 'src-$i',
                providerName: '源$i',
                items: [MediaItem(id: 'src-$i:$i', title: '盗梦空间')],
              ),
            );
          }
          onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
        },
        detailRunner: (provider, id) async {
          started.add(provider);
          inFlight++;
          if (inFlight > maxObservedInFlight) {
            maxObservedInFlight = inFlight;
          }
          try {
            if (gates.containsKey(provider)) {
              return await gates[provider]!.future;
            }
            await Future<void>.delayed(const Duration(milliseconds: 15));
            return MediaDetail(
              id: '$provider:$id',
              title: '盗梦空间',
              episodes: [Episode(id: 'ep-$provider', title: '正片', index: 1)],
            );
          } finally {
            inFlight--;
          }
        },
        resolveRunner: (provider, episodeId, {req}) async {
          resolvedProviders.add(provider);
          return [
            StreamCandidate(url: 'https://cdn.example.com/$provider.m3u8'),
          ];
        },
      );

      final res = await resolver.resolve(
        const MediaItem(id: 'csp-douban:803', title: '盗梦空间'),
      );

      expect(res.isSuccess, isTrue);
      expect(res.match!.provider, 'src-4');
      expect(maxObservedInFlight, 4);
      expect(started, ['src-1', 'src-2', 'src-3', 'src-4']);
      expect(started, isNot(contains('src-5')));
      expect(started, isNot(contains('src-6')));
      expect(resolvedProviders, ['src-4']);

      // 释放仍在途的慢探测，确认取消后不会触发后续 resolveRunner
      for (final entry in gates.entries) {
        entry.value.complete(
          MediaDetail(
            id: '${entry.key}:late',
            title: '盗梦空间',
            episodes: const [Episode(id: 'ep-late', title: '正片', index: 1)],
          ),
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(resolvedProviders, ['src-4']);
    });

    test('h) 历史续播快路径并行拉取进度与详情、跳过已停用源历史并在超时后迅速回退寻源', () async {
      // 1) 验证 progress 与 detail 并发启动（互等屏障）
      final progressStarted = Completer<void>();
      final detailStarted = Completer<void>();
      final fastResolver = DoubanAutoPlayResolver(
        enabledProvidersRunner: () async => const <String>{'csp-hist'},
        historyRunner: ({limit = 100}) async => const [
          HistoryEntry(
            key: 'csp-hist:10',
            provider: 'csp-hist',
            nativeId: '10',
            title: '隐秘的角落',
            episodeTitle: '第4集',
            position: 300,
            duration: 2400,
            watchedAt: 9000,
          ),
        ],
        progressRunner: (provider, id) async {
          progressStarted.complete();
          await detailStarted.future.timeout(const Duration(milliseconds: 200));
          return Progress(
            key: '$provider:$id:ep-4',
            provider: provider,
            nativeId: id,
            title: '隐秘的角落',
            episodeId: 'ep-4',
            episodeTitle: '第4集',
            position: 320,
            duration: 2400,
          );
        },
        detailRunner: (provider, id) async {
          detailStarted.complete();
          await progressStarted.future.timeout(const Duration(milliseconds: 200));
          return MediaDetail(
            id: '$provider:$id',
            title: '隐秘的角落',
            episodes: const [
              Episode(id: 'ep-1', title: '第1集', index: 1),
              Episode(id: 'ep-4', title: '第4集', index: 4),
            ],
          );
        },
        resolveRunner: (_, _, {req}) async => const [
          StreamCandidate(url: 'https://cdn.example.com/corner-4.m3u8'),
        ],
      );
      final fastRes = await fastResolver.resolve(
        const MediaItem(id: 'csp-douban:804', title: '隐秘的角落'),
      );
      expect(fastRes.isSuccess, isTrue);
      expect(fastRes.match!.fromHistory, isTrue);
      expect(fastRes.match!.episodeId, 'ep-4');
      expect(fastRes.match!.resumePosition, 320);

      // 2) 已停用源历史被直接跳过并回退寻源
      final fallbackProbes = <String>[];
      final disabledHistoryResolver = DoubanAutoPlayResolver(
        initialWaitWindow: const Duration(milliseconds: 20),
        enabledProvidersRunner: () async => const <String>{
          'vod-backup',
        },
        historyRunner: ({limit = 100}) async => const [
          HistoryEntry(
              key: 'disabled:20',
            provider: 'disabled',
            nativeId: '20',
            title: '白夜追凶',
            episodeTitle: '第2集',
            watchedAt: 9500,
          ),
        ],
        searchRunner: (_, onEvent) async {
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'vod-backup',
              providerName: '备用直链源',
              items: [MediaItem(id: 'vod-backup:21', title: '白夜追凶')],
            ),
          );
          onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
        },
        detailRunner: (provider, id) async {
          fallbackProbes.add(provider);
          return MediaDetail(
            id: '$provider:$id',
            title: '白夜追凶',
            episodes: const [Episode(id: 'ep-b1', title: '第1集', index: 1)],
          );
        },
        resolveRunner: (_, _, {req}) async => const [
          StreamCandidate(url: 'https://cdn.example.com/byzx.m3u8'),
        ],
      );
      final fallbackRes = await disabledHistoryResolver.resolve(
        const MediaItem(id: 'csp-douban:805', title: '白夜追凶'),
      );
      expect(fallbackRes.isSuccess, isTrue);
      expect(fallbackRes.match!.fromHistory, isFalse);
      expect(fallbackRes.match!.provider, 'vod-backup');
      expect(fallbackProbes, ['vod-backup']);

      // 3) 历史源超过 historyProbeTimeout 快速超时回退至并发寻源
      final slowDetailGate = Completer<MediaDetail>();
      final timeoutResolver = DoubanAutoPlayResolver(
        initialWaitWindow: const Duration(milliseconds: 20),
        historyProbeTimeout: const Duration(milliseconds: 60),
        enabledProvidersRunner: () async => const <String>{
          'csp-hist-slow',
          'vod-fast',
        },
        historyRunner: ({limit = 100}) async => const [
          HistoryEntry(
            key: 'csp-hist-slow:30',
            provider: 'csp-hist-slow',
            nativeId: '30',
            title: '沉默的真相',
            episodeTitle: '第3集',
            watchedAt: 9900,
          ),
        ],
        progressRunner: (_, _) async => null,
        searchRunner: (_, onEvent) async {
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'vod-fast',
              providerName: '快速备用源',
              items: [MediaItem(id: 'vod-fast:31', title: '沉默的真相')],
            ),
          );
          onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
        },
        detailRunner: (provider, id) async {
          if (provider == 'csp-hist-slow') {
            return slowDetailGate.future;
          }
          return MediaDetail(
            id: '$provider:$id',
            title: '沉默的真相',
            episodes: const [Episode(id: 'ep-f1', title: '第1集', index: 1)],
          );
        },
        resolveRunner: (_, _, {req}) async => const [
          StreamCandidate(url: 'https://cdn.example.com/truth.m3u8'),
        ],
      );
      final timeoutRes = await timeoutResolver.resolve(
        const MediaItem(id: 'csp-douban:806', title: '沉默的真相'),
      );
      expect(timeoutRes.isSuccess, isTrue);
      expect(timeoutRes.match!.provider, 'vod-fast');
      expect(
        timeoutRes.triedAttempts.any(
          (a) => a.provider == 'csp-hist-slow' && a.reason == '获取详情超时',
        ),
        isTrue,
      );
    });

    test('i) 目标源详情封面缺失或为空白时回退入口海报或历史封面并补齐 detail.cover', () async {
      const entryCover = 'https://img.example.com/douban-entry.jpg';
      const historyCover = 'https://img.example.com/history-poster.jpg';

      final fallbackResolver = DoubanAutoPlayResolver(
        initialWaitWindow: const Duration(milliseconds: 20),
        searchRunner: (_, onEvent) async {
          onEvent(
            const SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'vod-no-cover',
              providerName: '缺图源',
              items: [
                MediaItem(id: 'vod-no-cover:1', title: '哪吒', cover: '   '),
              ],
            ),
          );
          onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
        },
        detailRunner: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: '哪吒',
          cover: '   ',
          episodes: const [Episode(id: 'ep-1', title: '正片', index: 1)],
        ),
        resolveRunner: (_, _, {req}) async => const [
          StreamCandidate(url: 'https://cdn.example.com/nezha.m3u8'),
        ],
      );

      final res1 = await fallbackResolver.resolve(
        const MediaItem(
          id: 'csp-douban:901',
          title: '哪吒',
          cover: entryCover,
        ),
      );
      expect(res1.isSuccess, isTrue);
      expect(res1.match!.cover, entryCover);
      expect(res1.match!.detail.cover, entryCover);

      final historyCoverResolver = DoubanAutoPlayResolver(
        enabledProvidersRunner: () async => const <String>{'csp-hist'},
        historyRunner: ({limit = 100}) async => const [
          HistoryEntry(
            key: 'csp-hist:902',
            provider: 'csp-hist',
            nativeId: '902',
            title: '长安十二时辰',
            cover: historyCover,
            episodeTitle: '第1集',
            watchedAt: 5000,
          ),
        ],
        progressRunner: (_, _) async => null,
        detailRunner: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: '长安十二时辰',
          episodes: const [Episode(id: 'ep-1', title: '第1集', index: 1)],
        ),
        resolveRunner: (_, _, {req}) async => const [
          StreamCandidate(url: 'https://cdn.example.com/ca.m3u8'),
        ],
      );

      final res2 = await historyCoverResolver.resolve(
        const MediaItem(
          id: 'csp-douban:902',
          title: '长安十二时辰',
          cover: entryCover,
        ),
      );
      expect(res2.isSuccess, isTrue);
      expect(res2.match!.cover, historyCover);
      expect(res2.match!.detail.cover, historyCover);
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

      await tester.tap(find.text('影视乙'));
      await tester.pumpAndSettle();
      expect(find.text('恢复播放:csp-beta:ep-retry'), findsOneWidget);
    });

    testWidgets('手动选源按目录年份过滤，预检未完成也不能跳过最终详情和可播流校验', (tester) async {
      final preflight = Completer<MediaDetail>();
      final preflightProviders = <String>{};
      DoubanAutoPlayResolver.debugDetailRunner = (provider, _) {
        preflightProviders.add(provider);
        return preflight.future;
      };
      debugSetSwitchSearchRunner((_, emit) async {
        for (final (provider, name, year) in const [
          ('old', '旧版本源', '2020'),
          ('chosen', '手选源', null),
        ]) {
          emit(
            SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: provider,
              providerName: name,
              items: [MediaItem(id: '$provider:1', title: '星海 S02', year: year)],
            ),
          );
        }
      });
      var searches = 0;
      final details = <String>[];
      final streams = <String>[];
      final resolver = DoubanAutoPlayResolver(
        historyRunner: ({limit = 100}) async => const [],
        enabledProvidersRunner: () async => const {'chosen', 'old'},
        searchRunner: (_, _) async => searches++,
        detailRunner: (provider, id) async {
          details.add('$provider:$id');
          if (details.length == 1) throw StateError('无详情');
          return MediaDetail(
            id: '$provider:$id',
            title: details.length == 2 ? '星海 第二季 解读' : '星海 第二季',
            meta: {'year': details.length == 3 ? 2020 : 2025},
            episodes: details.length == 4
                ? const []
                : const [Episode(id: 'feature', title: '第1集')],
          );
        },
        resolveRunner: (provider, id, {req}) async {
          streams.add('$provider:$id');
          if (streams.length == 1) {
            return const [
              StreamCandidate(url: ' '),
              StreamCandidate(url: 'pending', needsHostResolve: true),
            ];
          }
          return const [StreamCandidate(url: 'https://example.invalid/1.m3u8')];
        },
      );
      await tester.pumpWidget(
        _host(
          DoubanDirectPlayPage(
            item: const MediaItem(
              id: 'catalog:1',
              title: '星海 第二季',
              year: '2025',
            ),
            resolver: resolver,
            playerBuilder: (m) => Text('播放:${m.provider}:${m.episodeId}'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      for (var attempt = 1; attempt <= 6; attempt++) {
        await tester.tap(find.text('手动选源'));
        await tester.pumpAndSettle();
        expect(find.textContaining('旧版本源'), findsNothing);
        expect(preflightProviders, {'chosen'});
        await tester.tap(find.text('手选源'));
        await tester.pumpAndSettle();
        if (attempt < 6) {
          expect(find.text('手动选源'), findsOneWidget, reason: '第 $attempt 次');
          expect(find.textContaining('播放:'), findsNothing);
        }
      }
      preflight.complete(const MediaDetail(id: 'chosen:1', title: '星海 第一季'));
      await tester.pumpAndSettle();
      expect(searches, 1);
      expect(details, List.filled(6, 'chosen:1'));
      expect(streams, ['chosen:feature', 'chosen:feature']);
      expect(find.text('播放:chosen:feature'), findsOneWidget);
      expect(tester.takeException(), isNull);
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
      expect(find.text(HomeLayoutMode.cinema.description), findsOneWidget);
      expect(find.text(HomeClickAction.autoPlay.label), findsOneWidget);
      expect(find.text(HomeClickAction.detail.label), findsOneWidget);
      expect(find.text(HomeClickAction.detail.description), findsOneWidget);

      final descText = tester.widget<Text>(
        find.byKey(const ValueKey<String>('settings-home-mode-description')),
      );
      expect(descText.style?.letterSpacing, 0);

      expect(
        tester
            .widget<SettingsGesturePill>(
              find.widgetWithText(
                SettingsGesturePill,
                HomeLayoutMode.cinema.label,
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
                HomeClickAction.detail.label,
              ),
            )
            .selected,
        isTrue,
      );

      // 切换到经典布局
      await tester.tap(find.text(HomeLayoutMode.classic.label));
      await tester.pumpAndSettle();
      expect(HomeModeStore.current.value, HomeLayoutMode.classic);
      expect(UiPrefs.get(UiPrefs.homeModeKey), 'classic');
      expect(find.text(HomeLayoutMode.classic.description), findsOneWidget);

      // 切换点击作品行为为直接进入播放页
      await tester.tap(find.text(HomeClickAction.autoPlay.label));
      await tester.pumpAndSettle();
      expect(HomeClickActionStore.current.value, HomeClickAction.autoPlay);
      expect(UiPrefs.get(UiPrefs.homeClickActionKey), 'autoPlay');
      expect(find.text(HomeClickAction.autoPlay.description), findsOneWidget);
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

      // 切回默认影院大图与进入影视详情页
      await tester.tap(find.text(HomeLayoutMode.cinema.label));
      await tester.pumpAndSettle();
      await tester.tap(find.text(HomeClickAction.detail.label));
      await tester.pumpAndSettle();
      expect(HomeModeStore.current.value, HomeLayoutMode.cinema);
      expect(UiPrefs.get(UiPrefs.homeModeKey), isNull);
      expect(HomeClickActionStore.current.value, HomeClickAction.detail);
      expect(UiPrefs.get(UiPrefs.homeClickActionKey), isNull);

      // 外部修改 Store 时面板实时同步
      HomeModeStore.set(HomeLayoutMode.classic);
      HomeClickActionStore.set(HomeClickAction.autoPlay);
      await tester.pumpAndSettle();
      expect(find.text(HomeLayoutMode.classic.description), findsOneWidget);
      expect(find.text(HomeClickAction.autoPlay.description), findsOneWidget);
      // 冲刷 UiPrefs 300ms 延迟落盘定时器，避免遗留 pending timer
      await tester.pump(const Duration(milliseconds: 350));
      expect(tester.takeException(), isNull);
    });
  });
}

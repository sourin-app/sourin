import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/douban_autoplay_resolver.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/work_search_cache.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/search_page.dart';
import 'package:sourin_spike/ui/widgets/home_source_picker_dialog.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/source_switch_dialog.dart';
import 'package:sourin_spike/ui/widgets/work_source_detail_page.dart';

Widget _host(Widget child, {Key? key, Size size = const Size(1280, 860)}) {
  final theme = AppTheme.themeFor(Brightness.light);
  return MaterialApp(
    key: key,
    theme: theme,
    builder: (_, c) => AppThemeHost(data: theme, child: c!),
    home: Scaffold(
      body: SizedBox(width: size.width, height: size.height, child: child),
    ),
  );
}

ProviderManifest _provider(
  String id, {
  String name = '',
  String kind = 'tvbox',
  String version = '1.0.0',
  bool enabled = true,
  bool search = true,
  String? healthConfigTag,
}) => ProviderManifest(
  id: id,
  name: name.isEmpty ? id : name,
  kind: kind,
  version: version,
  enabled: enabled,
  capabilities: Capabilities(search: search),
  healthConfigTag: healthConfigTag,
);

SearchStreamEvent _hit(
  String provider,
  String providerName,
  String nativeId,
  String title, {
  String? note,
  String? cover,
  String? year,
  List<String> badges = const <String>[],
}) => SearchStreamEvent(
  kind: SearchEventKind.hit,
  provider: provider,
  providerName: providerName,
  items: <MediaItem>[
    MediaItem(
      id: '$provider:$nativeId',
      title: title,
      cover: cover,
      note: note,
      year: year,
      provider: provider,
      badges: badges,
    ),
  ],
);

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('sourin_search_cache_');
    DiskCache.debugResetForTest(tempDir.path);
    WorkSearchCache.debugReset();
    DoubanAutoPlayResolver.debugResetRunners();
    WorkSourceDetailPage.debugResetRunners();
    SourceAvailabilityStore.clear();
    SourceOriginRegistry.debugReset();
    EntryQualityCache.debugReset();
    SourceQualityCache.debugReset();
    SourinCore.debugCallAsyncTransport = null;
    SearchPageState.debugSearchStreamRunner = null;
    SearchPageState.debugAggChannelNamesFetcher = null;
    debugHomeSourcePickerSearchRunner = null;
    debugSetSwitchSearchRunner(null);
  });

  tearDown(() async {
    SourinCore.debugCallAsyncTransport = null;
    SearchPageState.debugSearchStreamRunner = null;
    SearchPageState.debugAggChannelNamesFetcher = null;
    debugHomeSourcePickerSearchRunner = null;
    debugSetSwitchSearchRunner(null);
    DoubanAutoPlayResolver.debugResetRunners();
    WorkSourceDetailPage.debugResetRunners();
    WorkSearchCache.debugReset();
    DiskCache.debugResetForTest(null);
    SourceAvailabilityStore.clear();
    SourceOriginRegistry.debugReset();
    EntryQualityCache.debugReset();
    SourceQualityCache.debugReset();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('1. 模型序列化与 WorkSearchCache 核心机制', () {
    test('MediaItem 与 SearchStreamEvent toJson/fromJson 字段完全对称往返', () {
      const originalItem = MediaItem(
        id: 'csp-alpha:101',
        title: '三体',
        cover: 'https://img.example.com/santi.jpg',
        note: '全30集',
        year: '2023',
        category: '科幻',
        provider: 'csp-alpha',
        badges: <String>['4K', '杜比'],
      );
      final restoredItem = MediaItem.fromJson(originalItem.toJson());
      expect(restoredItem.id, originalItem.id);
      expect(restoredItem.title, originalItem.title);
      expect(restoredItem.cover, originalItem.cover);
      expect(restoredItem.note, originalItem.note);
      expect(restoredItem.year, originalItem.year);
      expect(restoredItem.category, originalItem.category);
      expect(restoredItem.provider, originalItem.provider);
      expect(restoredItem.badges, originalItem.badges);

      const originalHit = SearchStreamEvent(
        kind: SearchEventKind.hit,
        provider: 'csp-alpha',
        providerName: '阿尔法影视',
        items: <MediaItem>[originalItem],
        page: 1,
        pageCount: 5,
        total: 88,
      );
      final restoredHit = SearchStreamEvent.fromJson(originalHit.toJson());
      expect(restoredHit.kind, SearchEventKind.hit);
      expect(restoredHit.provider, 'csp-alpha');
      expect(restoredHit.providerName, '阿尔法影视');
      expect(restoredHit.page, 1);
      expect(restoredHit.pageCount, 5);
      expect(restoredHit.total, 88);
      expect(restoredHit.items, hasLength(1));
      expect(restoredHit.items.single.note, '全30集');
      expect(restoredHit.items.single.badges, const <String>['4K', '杜比']);

      const originalMiss = SearchStreamEvent(
        kind: SearchEventKind.miss,
        provider: 'csp-beta',
        providerName: '贝塔源',
        reason: 'timeout',
        errorKind: 'timeout',
        error: 'upstream deadline exceeded',
      );
      final restoredMiss = SearchStreamEvent.fromJson(originalMiss.toJson());
      expect(restoredMiss.kind, SearchEventKind.miss);
      expect(restoredMiss.provider, 'csp-beta');
      expect(restoredMiss.providerName, '贝塔源');
      expect(restoredMiss.reason, 'timeout');
      expect(restoredMiss.errorKind, 'timeout');
      expect(restoredMiss.error, 'upstream deadline exceeded');
    });

    test('真实临时目录落盘、重启恢复、30 分钟过期与仅缓存第 1 页', () async {
      var clock = DateTime(2026, 12, 18, 12, 0, 0);
      WorkSearchCache.debugNow = () => clock;
      final fp = WorkSearchCache.computeSourceFingerprint([
        _provider('csp-alpha', name: '阿尔法'),
      ]);

      WorkSearchCache.put(
        '流浪地球 2',
        [_hit('csp-alpha', '阿尔法', '1', '流浪地球2', note: '4K')],
        sourceFingerprint: fp,
      );
      // 第 2 页不写入缓存
      WorkSearchCache.put(
        '流浪地球 2',
        [_hit('csp-alpha', '阿尔法', '2', '流浪地球2 第2页')],
        sourceFingerprint: fp,
        page: 2,
      );
      await WorkSearchCache.debugFlush();

      final cacheFile = File(
        '${tempDir.path}${Platform.pathSeparator}${WorkSearchCache.fileName}',
      );
      expect(await cacheFile.exists(), isTrue);
      expect(
        await WorkSearchCache.get('流浪地球2', sourceFingerprint: fp, page: 2),
        isNull,
      );

      // 模拟重启：仅清内存，从真实磁盘恢复
      WorkSearchCache.debugClearMemoryOnlyForRestartTest();
      clock = clock.add(const Duration(minutes: 15));
      final restored = await WorkSearchCache.get(
        '  流浪地球：2！ ',
        sourceFingerprint: fp,
      );
      expect(restored, isNotNull);
      expect(restored!.events.single.items.single.id, 'csp-alpha:1');
      expect(WorkSearchCache.formatAgeLabel(restored.cachedAt), '来自 15 分钟前检索');

      // 超过 30 分钟自动过期
      clock = DateTime(2026, 12, 18, 12, 30, 1);
      final expired = await WorkSearchCache.get(
        '流浪地球2',
        sourceFingerprint: fp,
      );
      expect(expired, isNull);
    });

    test('64 条 LRU 淘汰、2 MB 限额裁剪与坏 JSON 静默降级', () async {
      var clock = DateTime(2026, 12, 18, 12, 0, 0);
      WorkSearchCache.debugNow = () => clock;
      const fp = 'fp-lru';

      for (var i = 0; i < 64; i++) {
        WorkSearchCache.put(
          'movie$i',
          [_hit('src', '源', '$i', '影片$i')],
          sourceFingerprint: fp,
        );
      }
      // 访问第 0 条将其提升为最近使用，再写入第 65 条时淘汰目标应顺移为 movie1
      expect(
        WorkSearchCache.getMemory('movie0', sourceFingerprint: fp),
        isNotNull,
      );
      WorkSearchCache.put(
        'movie64',
        [_hit('src', '源', '64', '影片64')],
        sourceFingerprint: fp,
      );
      expect(WorkSearchCache.debugEntryCount, WorkSearchCache.maxEntries);
      expect(
        WorkSearchCache.getMemory('movie0', sourceFingerprint: fp),
        isNotNull,
      );
      expect(WorkSearchCache.getMemory('movie1', sourceFingerprint: fp), isNull);

      // 2 MB 限额裁剪：写入多条超大结果，落盘时自动裁剪最旧条目直到 <= 2 MB
      WorkSearchCache.clear(removeDisk: true);
      final hugeNote = 'X' * (300 * 1024);
      for (var i = 0; i < 10; i++) {
        WorkSearchCache.put(
          'big$i',
          [_hit('src', '源', '$i', '大条目$i', note: hugeNote)],
          sourceFingerprint: fp,
        );
      }
      await WorkSearchCache.debugFlush();
      final cacheFile = File(
        '${tempDir.path}${Platform.pathSeparator}${WorkSearchCache.fileName}',
      );
      final diskBytes = await cacheFile.length();
      expect(diskBytes, lessThanOrEqualTo(WorkSearchCache.maxBytes + 1024));
      expect(WorkSearchCache.debugEntryCount, lessThan(10));
      expect(WorkSearchCache.getMemory('big9', sourceFingerprint: fp), isNotNull);
      expect(WorkSearchCache.getMemory('big0', sourceFingerprint: fp), isNull);

      // 坏 JSON 静默降级
      await cacheFile.writeAsString('{broken-json');
      WorkSearchCache.debugClearMemoryOnlyForRestartTest();
      expect(
        await WorkSearchCache.get('big9', sourceFingerprint: fp),
        isNull,
      );
    });

    test('写入门槛：0 命中与错误率 >= 80% 拒绝写入，空 miss 不计入错误率', () {
      final hit = _hit('src-a', '源A', '1', '繁花');
      expect(
        WorkSearchCache.shouldCache(
          cancelled: true,
          hitEvents: [hit],
          hitCount: 1,
          emptyMissCount: 0,
          errorMissCount: 0,
        ),
        isFalse,
      );
      expect(
        WorkSearchCache.shouldCache(
          cancelled: false,
          hitEvents: const [],
          hitCount: 0,
          emptyMissCount: 3,
          errorMissCount: 0,
        ),
        isFalse,
      );
      // 1 命中 + 4 错误 miss => 4 / 5 = 0.8 >= 0.8，拒绝写入
      expect(
        WorkSearchCache.shouldCache(
          cancelled: false,
          hitEvents: [hit],
          hitCount: 1,
          emptyMissCount: 0,
          errorMissCount: 4,
        ),
        isFalse,
      );
      // 1 命中 + 4 空 miss => 0 / 5 = 0，允许写入
      expect(
        WorkSearchCache.shouldCache(
          cancelled: false,
          hitEvents: [hit],
          hitCount: 1,
          emptyMissCount: 4,
          errorMissCount: 0,
        ),
        isTrue,
      );
      // 1 命中 + 1 空 miss + 3 错误 miss => 3 / 5 = 0.6 < 0.8，允许写入
      expect(
        WorkSearchCache.shouldCache(
          cancelled: false,
          hitEvents: [hit],
          hitCount: 1,
          emptyMissCount: 1,
          errorMissCount: 3,
        ),
        isTrue,
      );
    });

    test('源指纹过滤规则、隔离性与 observeProviders 感知后台静默更新', () async {
      final base = <ProviderManifest>[
        _provider('csp-alpha', version: '1.0'),
        _provider('csp-beta', version: '1.0'),
        _provider('disabled-src', enabled: false),
        _provider('no-search', search: false),
        _provider('tvbox_agg'),
        _provider('demo'),
        _provider('csp-douban'),
      ];
      final fp1 = WorkSearchCache.computeSourceFingerprint(base);
      final fpSame = WorkSearchCache.computeSourceFingerprint([
        _provider('csp-beta', version: '1.0'),
        _provider('csp-alpha', version: '1.0'),
        _provider('disabled-other', enabled: false),
      ]);
      expect(fp1, fpSame);

      final fpVersionChanged = WorkSearchCache.computeSourceFingerprint([
        _provider('csp-alpha', version: '2.0'),
        _provider('csp-beta', version: '1.0'),
      ]);
      expect(fpVersionChanged, isNot(fp1));

      WorkSearchCache.observeProviders(base);
      WorkSearchCache.put(
        '庆余年',
        [_hit('csp-alpha', '阿尔法', '9', '庆余年')],
        sourceFingerprint: fp1,
      );
      expect(
        await WorkSearchCache.get('庆余年', sourceFingerprint: fp1),
        isNotNull,
      );

      // 模拟 Rust 后台定时更新静默新增或更新了源
      final nextProviders = <ProviderManifest>[
        _provider('csp-alpha', version: '1.0'),
        _provider('csp-beta', version: '1.0'),
        _provider('csp-gamma', version: '1.0'),
      ];
      final fp2 = WorkSearchCache.observeProviders(nextProviders);
      expect(fp2, isNot(fp1));
      expect(
        await WorkSearchCache.get('庆余年', sourceFingerprint: fp1),
        isNull,
      );
      expect(
        await WorkSearchCache.get('庆余年', sourceFingerprint: fp2),
        isNull,
      );
    });

    test('evictCandidate 局部剔除失效候选并在全部剔除后删除缓存条目', () async {
      const fp = 'fp-evict';
      WorkSearchCache.put(
        '沙丘',
        [
          _hit('csp-a', '源A', '10', '沙丘'),
          _hit('csp-b', '源B', '20', '沙丘'),
        ],
        sourceFingerprint: fp,
      );
      final hasRemaining = WorkSearchCache.evictCandidate(
        '沙丘',
        sourceFingerprint: fp,
        provider: 'csp-a',
        mediaId: '10',
      );
      expect(hasRemaining, isTrue);
      final afterOne = await WorkSearchCache.get('沙丘', sourceFingerprint: fp);
      expect(afterOne, isNotNull);
      expect(afterOne!.events, hasLength(1));
      expect(afterOne.events.single.provider, 'csp-b');

      final afterAll = WorkSearchCache.evictCandidate(
        '沙丘',
        sourceFingerprint: fp,
        provider: 'csp-b',
        mediaId: '20',
      );
      expect(afterAll, isFalse);
      expect(await WorkSearchCache.get('沙丘', sourceFingerprint: fp), isNull);
    });
  });

  group('2. 闭环：源变更主动失效覆盖 SourinApi 与 SourceDiscovery', () {
    test('SourinApi 源写操作与 SourceDiscovery.enable 均立刻清空内存与磁盘搜索缓存', () async {
      final cacheFile = File(
        '${tempDir.path}${Platform.pathSeparator}${WorkSearchCache.fileName}',
      );
      var activeProviders = <Map<String, dynamic>>[
        {
          'id': 'csp-alpha',
          'name': '阿尔法',
          'kind': 'tvbox',
          'version': '1.0.0',
          'enabled': true,
          'capabilities': {'search': true},
        },
      ];

      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'list_providers':
            return activeProviders;
          case 'set_provider_enabled':
            return true;
          case 'remove_provider':
            return true;
          case 'import_tvbox_config':
            return {
              'imported': [
                {'id': 'tvbox-new', 'name': '新源', 'kind': 'tvbox'},
              ],
              'skipped': [],
            };
          case 'update_tvbox_source':
            return {
              'updated': true,
              'added': [
                {'id': 'tvbox-added', 'name': '新增源'},
              ],
              'changed': [],
              'deleted': [],
            };
          case 'backup_import':
            return {'imported': 1};
          case 'sync_now':
            return <dynamic>[];
          case 'source_discovery_enable':
            return <String, dynamic>{'candidates': <dynamic>[]};
          default:
            throw UnsupportedError(command);
        }
      };

      Future<void> seedCache() async {
        final fp = await WorkSearchCache.resolveSourceFingerprint();
        expect(fp, isNotNull);
        WorkSearchCache.put(
          '繁花',
          [_hit('csp-alpha', '阿尔法', '1', '繁花')],
          sourceFingerprint: fp!,
        );
        await WorkSearchCache.debugFlush();
        expect(await cacheFile.exists(), isTrue);
        expect(WorkSearchCache.debugEntryCount, 1);
      }

      Future<void> expectCleared() async {
        await WorkSearchCache.debugFlush();
        expect(WorkSearchCache.debugEntryCount, 0);
        expect(await cacheFile.exists(), isFalse);
      }

      await seedCache();
      await SourinApi.setProviderEnabled('csp-alpha', false);
      await expectCleared();

      await seedCache();
      await SourinApi.removeProvider('csp-alpha');
      await expectCleared();

      await seedCache();
      await SourinApi.importTvboxConfig('https://example.com/tvbox.json');
      await expectCleared();

      await seedCache();
      await SourinApi.updateTvboxSource('sub-1');
      await expectCleared();

      await seedCache();
      await SourinApi.backupImport('${tempDir.path}/backup.json');
      await expectCleared();

      await seedCache();
      await SourinApi.syncNow();
      await expectCleared();

      await seedCache();
      await SourceDiscoveryService.enable('disc-1');
      await expectCleared();

      // 模拟后台静默加源后通过 listProviders 感知并清旧缓存
      await seedCache();
      activeProviders = [
        ...activeProviders,
        {
          'id': 'csp-beta',
          'name': '贝塔',
          'kind': 'tvbox',
          'version': '1.0.0',
          'enabled': true,
          'capabilities': {'search': true},
        },
      ];
      await SourinApi.listProviders();
      await expectCleared();
    });
  });

  group('3. DoubanAutoPlayResolver 修复 sawDone 与打断即废弃', () {
    test('不发 SearchEventKind.done 的流式搜索正常写入缓存并在二次解析命中', () async {
      var searchCalls = 0;
      final resolver = DoubanAutoPlayResolver(
        searchRunner: (keyword, onEvent) async {
          searchCalls++;
          onEvent(_hit('csp-a', '源A', '1', keyword));
          // 模拟真实 FFI 吞掉 done 事件：只发 hit 后直接返回 Future
        },
        detailRunner: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: '封神',
          episodes: const [Episode(id: 'ep-1', title: '正片', index: 1)],
        ),
        resolveRunner: (provider, episodeId, {req}) async =>
            const [StreamCandidate(url: 'https://cdn.example.com/1.m3u8')],
      );
      const item = MediaItem(
        id: 'csp-douban:1',
        provider: 'csp-douban',
        title: '封神',
      );

      final first = await resolver.resolve(item);
      expect(first.isSuccess, isTrue);
      expect(searchCalls, 1);
      expect(WorkSearchCache.debugEntryCount, 1);

      final second = await resolver.resolve(item);
      expect(second.isSuccess, isTrue);
      expect(searchCalls, 1);
    });

    test('搜索中途提前中止、取消或抛异常时彻底废弃，绝不写缓存', () async {
      // 情形 A：中途触发取消，已有部分命中但后续未完成
      var cancelled = false;
      final resolverCancelled = DoubanAutoPlayResolver(
        searchRunner: (keyword, onEvent) async {
          onEvent(_hit('csp-a', '源A', '1', keyword));
          cancelled = true;
          onEvent(_hit('csp-b', '源B', '2', keyword));
        },
        detailRunner: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: '中断片',
          episodes: const [Episode(id: 'ep-1', title: '正片', index: 1)],
        ),
        resolveRunner: (provider, episodeId, {req}) async =>
            const [StreamCandidate(url: 'https://cdn.example.com/1.m3u8')],
      );
      await resolverCancelled.resolve(
        const MediaItem(
          id: 'csp-douban:2',
          provider: 'csp-douban',
          title: '中断片',
        ),
        isCancelled: () => cancelled,
      );
      await WorkSearchCache.debugFlush();
      expect(WorkSearchCache.debugEntryCount, 0);

      // 情形 B：流式搜索发出部分命中后抛异常
      final resolverError = DoubanAutoPlayResolver(
        searchRunner: (keyword, onEvent) async {
          onEvent(_hit('csp-a', '源A', '1', keyword));
          throw StateError('stream crashed');
        },
        detailRunner: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: '异常片',
          episodes: const [Episode(id: 'ep-1', title: '正片', index: 1)],
        ),
        resolveRunner: (provider, episodeId, {req}) async =>
            const [StreamCandidate(url: 'https://cdn.example.com/1.m3u8')],
      );
      await resolverError.resolve(
        const MediaItem(
          id: 'csp-douban:3',
          provider: 'csp-douban',
          title: '异常片',
        ),
      );
      await WorkSearchCache.debugFlush();
      expect(WorkSearchCache.debugEntryCount, 0);
    });

    test('自动寻源命中缓存候选全部失效时逐个剔除并自动穿透重搜一次', () async {
      const fp = WorkSearchCache.legacyDefaultFingerprint;
      WorkSearchCache.put(
        '哪吒',
        [_hit('csp-stale', '旧源', '1', '哪吒')],
        sourceFingerprint: fp,
      );
      var searchCalls = 0;
      final resolver = DoubanAutoPlayResolver(
        searchRunner: (keyword, onEvent) async {
          searchCalls++;
          onEvent(_hit('csp-fresh', '新源', '2', keyword));
        },
        detailRunner: (provider, id) async {
          if (provider == 'csp-stale') {
            throw StateError('404');
          }
          return MediaDetail(
            id: '$provider:$id',
            title: '哪吒',
            episodes: const [Episode(id: 'ep-fresh', title: '正片', index: 1)],
          );
        },
        resolveRunner: (provider, episodeId, {req}) async =>
            const [StreamCandidate(url: 'https://cdn.example.com/fresh.m3u8')],
      );

      final result = await resolver.resolve(
        const MediaItem(
          id: 'csp-douban:9',
          provider: 'csp-douban',
          title: '哪吒',
        ),
      );
      expect(result.isSuccess, isTrue);
      expect(result.match!.provider, 'csp-fresh');
      expect(searchCalls, 1);
      final cached = await WorkSearchCache.get('哪吒', sourceFingerprint: fp);
      expect(cached, isNotNull);
      expect(cached!.events.map((e) => e.provider), ['csp-fresh']);
    });

    test('需求 5：caiyun.139.com 域名识别及移动云盘免登放行（不提前拦截、其它网盘仍拦截）', () async {
      expect(
        detectPanKindForEpisodeOrLine(
          url: 'https://caiyun.139.com/w/i/abc123',
        ),
        'caiyun',
      );
      expect(
        detectPanKindForEpisodeOrLine(
          url: 'https://yun.139.com/shareweb/#/w/i/abc123',
        ),
        'caiyun',
      );
      expect(isAnonymousPlayablePanKind('caiyun'), isTrue);
      expect(isAnonymousPlayablePanKind('quark'), isFalse);
      expect(isAnonymousPlayablePanKind(null), isFalse);

      final detailCalls = <String>[];
      final resolver = DoubanAutoPlayResolver(
        panAuthStatusRunner: () async => const <String>{},
        searchRunner: (keyword, onEvent) async {
          onEvent(_hit('csp-pan-quark', '夸克网盘', 'q1', keyword));
          onEvent(_hit('csp-yidong4k', '移动4K', 'c1', keyword));
        },
        detailRunner: (provider, id) async {
          detailCalls.add(provider);
          return MediaDetail(
            id: '$provider:$id',
            title: '测试移动云盘',
            episodes: const [
              Episode(
                id: 'https://caiyun.139.com/w/i/demo001',
                title: '正片',
                index: 1,
                flag: '移动云盘',
              ),
            ],
          );
        },
        resolveRunner: (provider, episodeId, {req}) async => const [
          StreamCandidate(url: 'https://caiyun.139.com/stream/demo001.m3u8'),
        ],
      );

      final result = await resolver.resolve(
        const MediaItem(
          id: 'csp-douban:139',
          provider: 'csp-douban',
          title: '测试移动云盘',
        ),
      );
      expect(result.isSuccess, isTrue);
      expect(result.match!.provider, 'csp-yidong4k');
      expect(detailCalls, ['csp-yidong4k']);
    });

    test('补充需求 1 & 2：聚合豆瓣 csp-douban-* 被自动寻源排除；Tvbox 模型兼容解析 reusedExisting 与 detached', () async {
      final detailCalls = <String>[];
      final resolver = DoubanAutoPlayResolver(
        searchRunner: (keyword, onEvent) async {
          onEvent(_hit('csp-douban-b5973ee2', '聚合豆瓣', 'd1', keyword));
          onEvent(_hit('csp-real', '可用源', 'r1', keyword));
        },
        detailRunner: (provider, id) async {
          detailCalls.add(provider);
          return MediaDetail(
            id: '$provider:$id',
            title: '测试排除豆瓣',
            episodes: const [Episode(id: 'ep-1', title: '正片', index: 1)],
          );
        },
        resolveRunner: (provider, episodeId, {req}) async => const [
          StreamCandidate(url: 'https://cdn.example.com/ok.m3u8'),
        ],
      );

      final result = await resolver.resolve(
        const MediaItem(
          id: 'csp-douban-b5973ee2:1',
          provider: 'csp-douban-b5973ee2',
          title: '测试排除豆瓣',
        ),
      );
      expect(result.isSuccess, isTrue);
      expect(result.match!.provider, 'csp-real');
      expect(detailCalls, ['csp-real']);

      // TvboxImportedSource.reusedExisting 兼容默认值与显式 true
      final importedDefault = TvboxImportedSource.fromJson(const {
        'id': 's1',
        'name': '站1',
        'api': 'https://a.example/vod',
      });
      expect(importedDefault.reusedExisting, isFalse);
      final importedReused = TvboxImportedSource.fromJson(const {
        'id': 's1',
        'name': '站1',
        'api': 'https://a.example/vod',
        'reusedExisting': true,
      });
      expect(importedReused.reusedExisting, isTrue);

      // TvboxSourceUpdate.detached 兼容缺省、字符串列表与 {id, name} 对象列表
      final updateDefault = TvboxSourceUpdate.fromJson(const {'updated': true});
      expect(updateDefault.detached, isEmpty);
      final updateWithDetached = TvboxSourceUpdate.fromJson(const {
        'updated': true,
        'added': [
          {'id': 's2', 'name': '站2', 'reusedExisting': true},
        ],
        'detached': [
          {'id': 'shared-1', 'name': '共享站1'},
          'shared-2',
        ],
      });
      expect(updateWithDetached.added.single.reusedExisting, isTrue);
      expect(updateWithDetached.detached, const ['shared-1', 'shared-2']);
    });
  });

  group('4. WorkSourceDetailPage 缓存命中、实时校验失效切换与自动重搜', () {
    setUp(() {
      DiskCache.debugResetForTest(null);
      WorkSearchCache.debugReset();
    });
    testWidgets('不发 done 正常写缓存，重进秒开展示缓存时间，刷新穿透并清空页内缓存', (
      tester,
    ) async {
      var clock = DateTime(2026, 12, 18, 15, 0, 0);
      WorkSearchCache.debugNow = () => clock;
      var searchCalls = 0;
      var detailCalls = 0;

      final resolver = DoubanAutoPlayResolver(
        detailRunner: (provider, id) async {
          detailCalls++;
          return MediaDetail(
            id: '$provider:$id',
            title: '长安三万里',
            episodes: [Episode(id: 'ep-$detailCalls', title: '正片', index: 1)],
          );
        },
      );

      Widget buildPage(Key key) => _host(
        WorkSourceDetailPage(
          key: key,
          item: const MediaItem(
            id: 'csp-douban:100',
            provider: 'csp-douban',
            title: '长安三万里',
          ),
          resolver: resolver,
          historyRunner: ({limit = 100}) async => const [],
          favoritesRunner: () async => const [],
          providerNameRunner: (id) async => '直链影视',
          searchRunner: (keyword, onEvent) async {
            searchCalls++;
            onEvent(_hit('csp-direct', '直链影视', '10', keyword));
            // 不发 SearchEventKind.done
          },
          onPlayEpisode: (_) {},
        ),
      );

      await tester.pumpWidget(buildPage(const ValueKey<String>('d1')));
      await tester.pumpAndSettle();
      expect(searchCalls, 1);
      expect(detailCalls, 1);
      expect(
        find.byKey(const ValueKey<String>('work-detail-cache-age')),
        findsNothing,
      );

      clock = clock.add(const Duration(minutes: 6));
      await tester.pumpWidget(buildPage(const ValueKey<String>('d2')));
      await tester.pumpAndSettle();
      expect(searchCalls, 1);
      // 命中搜索缓存后，点开候选仍实时请求详情
      expect(detailCalls, 2);
      expect(
        find.byKey(const ValueKey<String>('work-detail-cache-age')),
        findsOneWidget,
      );
      expect(find.textContaining('来自 6 分钟前检索'), findsOneWidget);

      // 点击刷新按钮穿透缓存并重新拉取
      await tester.tap(
        find.byKey(const ValueKey<String>('work-detail-refresh')),
      );
      await tester.pumpAndSettle();
      expect(searchCalls, 2);
      expect(detailCalls, 3);
      expect(
        find.byKey(const ValueKey<String>('work-detail-cache-age')),
        findsNothing,
      );
    });

    testWidgets('缓存候选校验失效时局部剔除并自动切下一源，全部失效则自动穿透重搜一次', (
      tester,
    ) async {
      const fp = WorkSearchCache.legacyDefaultFingerprint;
      WorkSearchCache.put(
        '流浪地球',
        [
          _hit('csp-a', '源A', '1', '流浪地球'),
          _hit('csp-b', '源B', '2', '流浪地球'),
        ],
        sourceFingerprint: fp,
      );

      // 场景 1：源A 详情 404，源B 正常 => 局部剔除源A并自动切换到源B
      var searchCalls = 0;
      final resolverPartial = DoubanAutoPlayResolver(
        detailRunner: (provider, id) async {
          if (provider == 'csp-a') {
            throw StateError('404 NotFound');
          }
          return MediaDetail(
            id: '$provider:$id',
            title: '流浪地球',
            episodes: const [Episode(id: 'ep-b-1', title: '第1集', index: 1)],
          );
        },
      );

      await tester.pumpWidget(
        _host(
          WorkSourceDetailPage(
            key: const ValueKey<String>('partial-fail'),
            item: const MediaItem(
              id: 'csp-douban:200',
              provider: 'csp-douban',
              title: '流浪地球',
            ),
            resolver: resolverPartial,
            historyRunner: ({limit = 100}) async => const [],
            favoritesRunner: () async => const [],
            providerNameRunner: (id) async => id,
            searchRunner: (keyword, onEvent) async {
              searchCalls++;
            },
            onPlayEpisode: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(searchCalls, 0);
      expect(find.text('已失效'), findsOneWidget);
      expect(find.text('第1集'), findsOneWidget);
      final remaining = await WorkSearchCache.get('流浪地球', sourceFingerprint: fp);
      expect(remaining, isNotNull);
      expect(remaining!.events.map((e) => e.provider), ['csp-b']);

      // 场景 2：所有缓存候选均返回空剧集 => 全部剔除后自动穿透重搜且最多一次
      WorkSearchCache.clear(removeDisk: true);
      WorkSearchCache.put(
        '流浪地球',
        [_hit('csp-stale', '旧源', '99', '流浪地球')],
        sourceFingerprint: fp,
      );
      var retrySearchCalls = 0;
      final resolverAllFail = DoubanAutoPlayResolver(
        detailRunner: (provider, id) async {
          if (provider == 'csp-stale') {
            return MediaDetail(
              id: '$provider:$id',
              title: '流浪地球',
              episodes: const [],
            );
          }
          return MediaDetail(
            id: '$provider:$id',
            title: '流浪地球',
            episodes: const [Episode(id: 'ep-fresh', title: '新正片', index: 1)],
          );
        },
      );

      await tester.pumpWidget(
        _host(
          WorkSourceDetailPage(
            key: const ValueKey<String>('all-fail'),
            item: const MediaItem(
              id: 'csp-douban:201',
              provider: 'csp-douban',
              title: '流浪地球',
            ),
            resolver: resolverAllFail,
            historyRunner: ({limit = 100}) async => const [],
            favoritesRunner: () async => const [],
            providerNameRunner: (id) async => id,
            searchRunner: (keyword, onEvent) async {
              retrySearchCalls++;
              onEvent(_hit('csp-fresh', '新源', '100', keyword));
            },
            onPlayEpisode: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(retrySearchCalls, 1);
      expect(find.text('新正片'), findsOneWidget);
    });

    testWidgets('需求 5：详情页未登录时移动云盘不标需登录可直接加载，同时仍跳过网盘后台预探测', (
      tester,
    ) async {
      var detailCalls = 0;
      final resolver = DoubanAutoPlayResolver(
        detailRunner: (provider, id) async {
          detailCalls++;
          return MediaDetail(
            id: '$provider:$id',
            title: '移动免登片',
            episodes: const [
              Episode(id: 'ep-caiyun-1', title: '4K 正片', index: 1, flag: '移动云盘'),
            ],
          );
        },
      );

      await tester.pumpWidget(
        _host(
          WorkSourceDetailPage(
            item: const MediaItem(
              id: 'csp-douban:1390',
              provider: 'csp-douban',
              title: '移动免登片',
            ),
            resolver: resolver,
            historyRunner: ({limit = 100}) async => const [],
            favoritesRunner: () async => const [],
            panAuthStatusRunner: () async => const <String>{},
            providerNameRunner: (id) async =>
                id == 'csp-yidong4k' ? '移动4K' : '夸克4K',
            searchRunner: (keyword, onEvent) async {
              onEvent(_hit('csp-yidong4k', '移动4K', 'c1', keyword));
              onEvent(_hit('csp-pan-quark', '夸克4K', 'q1', keyword));
            },
            onPlayEpisode: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(detailCalls, 1);
      expect(find.text('4K 正片'), findsOneWidget);
      // 仅夸克标「需登录」，移动云盘免登放行不标「需登录」
      expect(find.text('需登录'), findsOneWidget);
    });

    testWidgets('详情页搜索中途离开销毁页面时废弃不完整结果，绝不写缓存', (tester) async {
      final completer = Completer<void>();
      var searchCalls = 0;
      final resolver = DoubanAutoPlayResolver(
        detailRunner: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: '中途关闭',
          episodes: const [Episode(id: 'ep-1', title: '正片', index: 1)],
        ),
      );

      await tester.pumpWidget(
        _host(
          WorkSourceDetailPage(
            item: const MediaItem(
              id: 'csp-douban:300',
              provider: 'csp-douban',
              title: '中途关闭',
            ),
            resolver: resolver,
            historyRunner: ({limit = 100}) async => const [],
            favoritesRunner: () async => const [],
            providerNameRunner: (id) async => id,
            searchRunner: (keyword, onEvent) async {
              searchCalls++;
              onEvent(_hit('csp-a', '源A', '1', keyword));
              await completer.future;
            },
            onPlayEpisode: (_) {},
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(searchCalls, 1);

      // 在流完成前卸载页面
      await tester.pumpWidget(const SizedBox.shrink());
      completer.complete();
      await tester.pumpAndSettle();
      expect(WorkSearchCache.debugEntryCount, 0);
    });
  });

  group('5. SearchPage / HomeSourcePickerDialog / SourceSwitchDialog 缓存与闭环', () {
    setUp(() {
      DiskCache.debugResetForTest(null);
      WorkSearchCache.debugReset();
    });
    testWidgets(
      'SearchPage 命中缓存、展示时间与刷新按钮、同词重搜穿透、打断切词绝不写缓存、源变更后重搜最新源',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 900);
        addTearDown(tester.view.reset);

        var clock = DateTime(2026, 12, 18, 16, 0, 0);
        WorkSearchCache.debugNow = () => clock;
        var providerVersion = '1.0.0';
        SourinCore.debugCallAsyncTransport = (command, _) async {
          if (command == 'list_providers') {
            return [
              {
                'id': 'csp-alpha',
                'name': '阿尔法',
                'kind': 'tvbox',
                'version': providerVersion,
                'enabled': true,
                'capabilities': {'search': true},
              },
            ];
          }
          throw UnsupportedError(command);
        };
        SearchPageState.debugAggChannelNamesFetcher = () async => const {};

        final queries = <String>[];
        Completer<void>? slowFirstCompleter;
        SearchPageState.debugSearchStreamRunner = (keyword, onEvent) async {
          queries.add(keyword);
          if (keyword == '中断词' && slowFirstCompleter != null) {
            final accepted = onEvent(_hit('csp-alpha', '阿尔法', '1', '中断词'));
            expect(accepted, isTrue);
            await slowFirstCompleter.future;
            // 切词后再发事件应返回 false
            expect(
              onEvent(_hit('csp-alpha', '阿尔法', '2', '中断词补发')),
              isFalse,
            );
            return;
          }
          onEvent(_hit('csp-alpha', '阿尔法', '10', '$keyword-$providerVersion'));
        };

        final pageKey = GlobalKey<SearchPageState>();
        await tester.pumpWidget(_host(SearchPage(key: pageKey)));
        await tester.pumpAndSettle();

        Future<void> submitKeyword(
          String text, {
          bool viaKeyboard = false,
        }) async {
          await tester.enterText(find.byType(EditableText), text);
          await tester.pump();
          if (viaKeyboard) {
            await tester.testTextInput.receiveAction(TextInputAction.search);
          } else {
            await tester.tap(find.byType(ui.FilledButton));
          }
          await tester.pump();
        }

        // 1) 中途切词打断：搜索中按钮禁用，通过键盘回车切词打断，绝不写入缓存
        slowFirstCompleter = Completer<void>();
        await submitKeyword('中断词');
        await tester.pump(const Duration(milliseconds: 50));
        await submitKeyword('正常词', viaKeyboard: true);
        slowFirstCompleter.complete();
        await tester.pumpAndSettle();
        expect(queries, ['中断词', '正常词']);
        final fp = WorkSearchCache.cachedSourceFingerprint!;
        expect(
          await WorkSearchCache.get('中断词', sourceFingerprint: fp),
          isNull,
        );
        expect(
          await WorkSearchCache.get('正常词', sourceFingerprint: fp),
          isNotNull,
        );

        // 2) 切去再切回「正常词」：直接命中缓存，展示缓存时间与刷新按钮
        clock = clock.add(const Duration(minutes: 4));
        slowFirstCompleter = null;
        await submitKeyword('中断词');
        await tester.pumpAndSettle();
        expect(queries, ['中断词', '正常词', '中断词']);

        await submitKeyword('正常词');
        await tester.pumpAndSettle();
        expect(queries, ['中断词', '正常词', '中断词']);
        expect(
          find.byKey(const ValueKey<String>('search-cache-age')),
          findsOneWidget,
        );
        expect(find.text('来自 4 分钟前检索'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('search-cache-refresh')),
          findsOneWidget,
        );

        // 3) 对已命中缓存的相同关键词再次点击「搜索」：直接穿透重搜
        await tester.tap(find.byType(ui.FilledButton));
        await tester.pumpAndSettle();
        expect(queries, ['中断词', '正常词', '中断词', '正常词']);
        expect(
          find.byKey(const ValueKey<String>('search-cache-age')),
          findsNothing,
        );

        // 4) 再次命中缓存后点击刷新图标按钮：穿透重搜
        await submitKeyword('中断词');
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('search-cache-refresh')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('search-cache-refresh')),
        );
        await tester.pumpAndSettle();
        expect(queries, ['中断词', '正常词', '中断词', '正常词', '中断词']);

        // 5) 源变更触发 providersChanged：缓存立即清空，下次搜索拉取新源结果
        providerVersion = '2.0.0';
        await pageKey.currentState!.providersChanged();
        await tester.pumpAndSettle();
        expect(WorkSearchCache.debugEntryCount, 0);

        await submitKeyword('中断词');
        await tester.pumpAndSettle();
        expect(queries.last, '中断词');
        expect(find.text('中断词-2.0.0'), findsOneWidget);
      },
    );

    testWidgets('HomeSourcePickerDialog 共享缓存秒开、刷新穿透与关闭打断废弃', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      var searchCalls = 0;
      Completer<void>? pendingClose;
      debugHomeSourcePickerSearchRunner = (keyword, onEvent) async {
        searchCalls++;
        onEvent(_hit('csp-a', '源A', '1', keyword));
        if (pendingClose != null) {
          await pendingClose.future;
        }
      };

      Future<void> openPicker(String title) async {
        await tester.pumpWidget(
          _host(
            key: UniqueKey(),
            Builder(
              builder: (context) => ui.FilledButton(
                onPressed: () {
                  unawaited(
                    showHomeSourcePickerDialog(
                      context,
                      item: MediaItem(
                        id: 'csp-douban:$title',
                        provider: 'csp-douban',
                        title: title,
                      ),
                    ),
                  );
                },
                child: const Text('打开选源'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开选源'));
        await tester.pumpAndSettle();
      }

      // 首次打开并完成搜索 -> 写入缓存
      await openPicker('沙丘2');
      expect(searchCalls, 1);
      expect(WorkSearchCache.debugEntryCount, 1);

      // 点击标题栏刷新按钮 -> 穿透重搜
      await tester.tap(
        find.byKey(const ValueKey<String>('home-source-picker-refresh')),
      );
      await tester.pumpAndSettle();
      expect(searchCalls, 2);

      // 再次打开同片名 -> 命中共享缓存，不重搜，展示缓存时间
      await openPicker('沙丘2');
      expect(searchCalls, 2);
      expect(
        find.byKey(const ValueKey<String>('home-source-picker-cache-age')),
        findsOneWidget,
      );

      // 关闭打断未完成搜索 -> 绝不写缓存
      pendingClose = Completer<void>();
      await tester.pumpWidget(
        _host(
          key: UniqueKey(),
          Builder(
            builder: (context) => ui.FilledButton(
              onPressed: () {
                unawaited(
                  showHomeSourcePickerDialog(
                    context,
                    item: const MediaItem(
                      id: 'csp-douban:abort',
                      provider: 'csp-douban',
                      title: '关闭打断片',
                    ),
                  ),
                );
              },
              child: const Text('打开选源'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开选源'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpWidget(const SizedBox.shrink());
      pendingClose.complete();
      await tester.pump();
      expect(
        WorkSearchCache.getMemory('关闭打断片'),
        isNull,
      );
    });

    testWidgets('SourceSwitchDialog 命中共享缓存、标题栏刷新穿透与关闭打断废弃', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      var searchCalls = 0;
      Completer<void>? pendingClose;
      debugSetSwitchSearchRunner((keyword, onEvent) async {
        searchCalls++;
        onEvent(_hit('other-src', '备用源', '9', keyword));
        if (pendingClose != null) {
          await pendingClose.future;
        }
      });

      Future<void> openSwitch(String title) async {
        await tester.pumpWidget(
          _host(
            key: UniqueKey(),
            Builder(
              builder: (context) => ui.FilledButton(
                onPressed: () {
                  unawaited(
                    showSourceSwitchDialog(
                      context,
                      title: title,
                      currentProvider: 'curr-src',
                      currentProviderName: '当前源',
                    ),
                  );
                },
                child: const Text('打开换源'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开换源'));
        await tester.pumpAndSettle();
      }

      await openSwitch('黑神话');
      expect(searchCalls, 1);
      expect(WorkSearchCache.debugEntryCount, 1);

      // 再次打开命中共享缓存
      await openSwitch('黑神话');
      expect(searchCalls, 1);
      expect(
        find.byKey(const ValueKey<String>('source-switch-cache-age')),
        findsOneWidget,
      );

      // 点击标题栏刷新穿透重搜
      await tester.tap(
        find.byKey(const ValueKey<String>('source-switch-refresh')),
      );
      await tester.pumpAndSettle();
      expect(searchCalls, 2);

      // 关闭打断未完成搜索不写缓存
      pendingClose = Completer<void>();
      await tester.pumpWidget(
        _host(
          key: UniqueKey(),
          Builder(
            builder: (context) => ui.FilledButton(
              onPressed: () {
                unawaited(
                  showSourceSwitchDialog(
                    context,
                    title: '换源打断片',
                    currentProvider: 'curr-src',
                  ),
                );
              },
              child: const Text('打开换源'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开换源'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpWidget(const SizedBox.shrink());
      pendingClose.complete();
      await tester.pump();
      expect(WorkSearchCache.getMemory('换源打断片'), isNull);
    });
  });
}

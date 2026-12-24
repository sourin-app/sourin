import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/batch_bind.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/danmaku_binding_controls.dart';
import 'package:sourin_spike/core/danmaku_cache.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/ui_prefs.dart';

List<DanmakuComment> _sampleComments(int count) => List<DanmakuComment>.generate(
  count,
  (i) => DanmakuComment(
    cid: 100 + i,
    time: (i + 1) * 1.5,
    mode: DanmakuMode.scroll,
    color: 0xFFFFFF,
    userId: 'u$i',
    text: '测试弹幕 $i',
  ),
);

void main() {
  late Directory tempDir;

  setUp(() async {
    UiPrefs.debugResetForTest();
    DiskCache.debugResetForTest();
    tempDir = await Directory.systemTemp.createTemp('sourin_dmk_b1_test_');
    DanmakuDiskCache.debugResetForTest(dir: tempDir);
  });

  tearDown(() async {
    DanmakuDiskCache.debugResetForTest();
    DiskCache.debugResetForTest();
    UiPrefs.debugResetForTest();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('1. 弹幕防错绑：205 集动漫《凡人修仙传》与 2025 电视剧隔离', () {
    const liveActionTvCandidate = DanmakuMatch(
      episodeId: 2025001,
      animeId: 202500,
      animeTitle: '凡人修仙传(2025)【电视剧】from 360',
      episodeTitle: '第1集',
      type: 'tvseries',
      typeDescription: '电视剧',
      year: 2025,
      episodeCount: 30,
      sourceTag: 'from 360',
    );

    const animeCandidate = DanmakuMatch(
      episodeId: 1000001,
      animeId: 100000,
      animeTitle: '凡人修仙传',
      episodeTitle: '第1集',
      type: 'tvseries',
      typeDescription: 'TV动画',
      year: 2020,
      episodeCount: 205,
    );

    test('仅存在 2025 电视剧候选时，即使未传分类（仅凭 205 集规模）也绝不自动匹配', () {
      final picked = danmakuPickVerifiedMatch(
        const <DanmakuMatch>[liveActionTvCandidate],
        expectedTitle: '凡人修仙传',
        expectedEpisode: 1,
        expectedEpisodeTitle: '第1集',
        expectedEpisodeCount: 205,
      );
      expect(picked, isNull);
    });

    test('传入动漫分类时，对 2025 电视剧候选直接拒绝（无视集数）', () {
      final picked = danmakuPickVerifiedMatch(
        const <DanmakuMatch>[liveActionTvCandidate],
        expectedTitle: '凡人修仙传',
        expectedEpisode: 1,
        expectedEpisodeTitle: '第1集',
        expectedMediaType: '动漫',
      );
      expect(picked, isNull);
    });

    test('候选同时存在 205 集动漫与 2025 电视剧时精准命中动漫', () {
      final pickedNoType = danmakuPickVerifiedMatch(
        const <DanmakuMatch>[liveActionTvCandidate, animeCandidate],
        expectedTitle: '凡人修仙传',
        expectedEpisode: 1,
        expectedEpisodeTitle: '第1集',
        expectedEpisodeCount: 205,
      );
      expect(pickedNoType?.episodeId, animeCandidate.episodeId);

      final pickedWithType = danmakuPickVerifiedMatch(
        const <DanmakuMatch>[liveActionTvCandidate, animeCandidate],
        expectedTitle: '凡人修仙传',
        expectedEpisode: 1,
        expectedEpisodeTitle: '第1集',
        expectedMediaType: '国漫',
        expectedEpisodeCount: 205,
      );
      expect(pickedWithType?.episodeId, animeCandidate.episodeId);
    });

    test('DanmakuMatch.fromJson 自动从标题提取年份、类型提示与来源标签', () {
      final parsed = DanmakuMatch.fromJson(<String, dynamic>{
        'episodeId': 8801,
        'animeId': 880,
        'animeTitle': '凡人修仙传(2025)【电视剧】from 360',
        'episodeTitle': '第1集',
        'shift': 0,
      });
      expect(parsed, isNotNull);
      expect(parsed!.animeId, 880);
      expect(parsed.year, 2025);
      expect(parsed.typeDescription, '电视剧');
      expect(parsed.sourceTag, 'from 360');
      expect(
        danmakuInferMediaKind(
          mediaType: parsed.type,
          typeDescription: parsed.typeDescription,
          title: parsed.animeTitle,
        ),
        DanmakuMediaKind.tv,
      );
    });
  });

  group('2. 跨媒体类型硬隔离（电影 / 动漫 / 电视剧 / 综艺）', () {
    const movieCand = DanmakuMatch(
      episodeId: 3001,
      animeTitle: '星海旅人【电影】',
      episodeTitle: '第1集',
      type: 'movie',
      typeDescription: '电影',
    );
    const animeCand = DanmakuMatch(
      episodeId: 3002,
      animeTitle: '星海旅人',
      episodeTitle: '第1集',
      type: 'tvanimation',
      typeDescription: 'TV动画',
    );
    const tvCand = DanmakuMatch(
      episodeId: 3003,
      animeTitle: '星海旅人【电视剧】',
      episodeTitle: '第1集',
      type: 'tv',
      typeDescription: '电视剧',
    );
    const varietyCand = DanmakuMatch(
      episodeId: 3004,
      animeTitle: '星海旅人【综艺】',
      episodeTitle: '第1集',
      type: 'variety',
      typeDescription: '综艺',
    );

    test('电影 vs 动漫互相隔离', () {
      expect(
        danmakuPickVerifiedMatch(
          const <DanmakuMatch>[animeCand],
          expectedTitle: '星海旅人',
          expectedEpisode: 1,
          expectedMediaType: 'movie',
        ),
        isNull,
      );
      expect(
        danmakuPickVerifiedMatch(
          const <DanmakuMatch>[movieCand],
          expectedTitle: '星海旅人',
          expectedEpisode: 1,
          expectedMediaType: 'anime',
        ),
        isNull,
      );
    });

    test('电视剧 vs 动漫互相隔离', () {
      expect(
        danmakuPickVerifiedMatch(
          const <DanmakuMatch>[animeCand],
          expectedTitle: '星海旅人',
          expectedEpisode: 1,
          expectedMediaType: '电视剧',
        ),
        isNull,
      );
      expect(
        danmakuPickVerifiedMatch(
          const <DanmakuMatch>[tvCand],
          expectedTitle: '星海旅人',
          expectedEpisode: 1,
          expectedMediaType: '番剧',
        ),
        isNull,
      );
    });

    test('综艺 vs 电视剧互相隔离', () {
      expect(
        danmakuPickVerifiedMatch(
          const <DanmakuMatch>[tvCand],
          expectedTitle: '星海旅人',
          expectedEpisode: 1,
          expectedMediaType: '综艺',
        ),
        isNull,
      );
      expect(
        danmakuPickVerifiedMatch(
          const <DanmakuMatch>[varietyCand],
          expectedTitle: '星海旅人',
          expectedEpisode: 1,
          expectedMediaType: '国产剧',
        ),
        isNull,
      );
    });
  });

  group('3. 集数越界与集数规模冲突拦截', () {
    test('期望第 11 集而候选总集数仅 8 集时被拒绝', () {
      const shortCand = DanmakuMatch(
        episodeId: 4011,
        animeTitle: '测试番剧',
        episodeTitle: '第11集',
        typeDescription: 'TV动画',
        episodeCount: 8,
      );
      final picked = danmakuPickVerifiedMatch(
        const <DanmakuMatch>[shortCand],
        expectedTitle: '测试番剧',
        expectedEpisode: 11,
        expectedEpisodeTitle: '第11集',
      );
      expect(picked, isNull);
    });

    test('本地 205 集而候选仅 30 集（同季未标注季号差异）时拒绝自动匹配', () {
      const smallCand = DanmakuMatch(
        episodeId: 4030,
        animeTitle: '长篇作品',
        episodeTitle: '第5集',
        type: 'tvseries',
        episodeCount: 30,
      );
      final picked = danmakuPickVerifiedMatch(
        const <DanmakuMatch>[smallCand],
        expectedTitle: '长篇作品',
        expectedEpisode: 5,
        expectedEpisodeTitle: '第5集',
        expectedEpisodeCount: 205,
      );
      expect(picked, isNull);
    });
  });

  group('4. 解绑持久化记录与拉黑过滤', () {
    const wrongCand = DanmakuMatch(
      episodeId: 5001,
      animeTitle: '同名作品(2025)',
      episodeTitle: '第1集',
      typeDescription: 'TV动画',
      year: 2025,
    );
    const rightCand = DanmakuMatch(
      episodeId: 5002,
      animeTitle: '同名作品(2020)',
      episodeTitle: '第1集',
      typeDescription: 'TV动画',
      year: 2020,
    );

    test('recordDanmakuUnbind 持久化抑制标记与拒绝集，clearDanmakuUnbindSuppression 解除抑制', () {
      expect(isDanmakuAutoMatchSuppressed('demo', 'work-1'), isFalse);

      final workKey = danmakuCandidateWorkKey(wrongCand);
      recordDanmakuUnbind(
        'demo',
        'work-1',
        rejectedEpisodeId: wrongCand.episodeId,
        rejectedWorkKey: workKey,
      );

      expect(isDanmakuAutoMatchSuppressed('demo', 'work-1'), isTrue);
      final rec = loadDanmakuUnbindRecord('demo', 'work-1');
      expect(rec, isNotNull);
      expect(rec!.rejectedEpisodeIds, contains(wrongCand.episodeId));
      expect(rec.rejectedWorkKeys, contains(workKey));

      // 再次自动匹配时跳过被解绑的错误候选，命中正确候选。
      final picked = danmakuPickVerifiedMatch(
        const <DanmakuMatch>[wrongCand, rightCand],
        expectedTitle: '同名作品',
        expectedEpisode: 1,
        rejectedEpisodeIds: rec.rejectedEpisodeIds,
        rejectedWorkKeys: rec.rejectedWorkKeys,
      );
      expect(picked?.episodeId, rightCand.episodeId);

      // 仅解除抑制（保留历史黑名单）。
      clearDanmakuUnbindSuppression('demo', 'work-1');
      expect(isDanmakuAutoMatchSuppressed('demo', 'work-1'), isFalse);
      expect(
        loadDanmakuUnbindRecord('demo', 'work-1')!.rejectedWorkKeys,
        contains(workKey),
      );

      // 连带清空黑名单。
      clearDanmakuUnbindSuppression('demo', 'work-1', clearRejected: true);
      expect(loadDanmakuUnbindRecord('demo', 'work-1'), isNull);
    });
  });

  group('5. DanmakuDiskCache.remove 与扩展元数据往返', () {
    test('write 后 remove 同时清理内存与磁盘；matchToMeta/matchFromMeta 保留完整字段', () async {
      final key = DanmakuDiskCache.danApiAutoKey(
        provider: 'demo',
        contentId: 'w1',
        episodeKey: 'ep1',
        fileName: '测试 S01E01',
      );
      const match = DanmakuMatch(
        episodeId: 7771,
        animeId: 777,
        animeTitle: '测试番剧',
        episodeTitle: '第1话',
        shift: 2.0,
        cover: 'https://example.invalid/cover.jpg',
        type: 'tvanimation',
        typeDescription: 'TV动画',
        year: 2024,
        episodeCount: 24,
        sourceTag: 'from demo',
      );
      final wrote = await DanmakuDiskCache.instance.write(
        key: key,
        channel: DanmakuCacheChannel.danApi,
        comments: _sampleComments(3),
        meta: <String, Object?>{'match': DanmakuDiskCache.matchToMeta(match)},
      );
      expect(wrote, isTrue);

      DanmakuDiskCache.clearMemory();
      final hit = await DanmakuDiskCache.instance.read(
        key,
        expectedChannel: DanmakuCacheChannel.danApi,
      );
      expect(hit, isNotNull);
      final restored = DanmakuDiskCache.matchFromMeta(hit!.meta['match']);
      expect(restored, isNotNull);
      expect(restored!.animeId, 777);
      expect(restored.type, 'tvanimation');
      expect(restored.typeDescription, 'TV动画');
      expect(restored.year, 2024);
      expect(restored.episodeCount, 24);
      expect(restored.sourceTag, 'from demo');

      await DanmakuDiskCache.instance.remove(key);
      DanmakuDiskCache.clearMemory();
      expect(
        await DanmakuDiskCache.instance.read(
          key,
          expectedChannel: DanmakuCacheChannel.danApi,
        ),
        isNull,
      );
    });
  });

  group('6. purgeLegacyExternalVideoDanmakuData 静默清理遗留数据', () {
    test('清理旧绑定键、旧渠道控制项、迁移 feeds.enabled，并清除旧磁盘缓存文件', () async {
      final legacyEncoded = base64Url.encode(
        utf8.encode(jsonEncode(['demo', 'w1', 0, 'bili', 999])),
      );
      final legacyControlKey = 'dsh.danmaku.binding.control.v1.$legacyEncoded';
      final normalControlKey = const DanmakuBindingIdentity(
        provider: 'demo',
        contentId: 'w1',
        episodeIndex: 0,
        channel: DanmakuBindChannel.danApi,
        bindId: 1234,
      ).preferenceKey;

      UiPrefs.set('dsh.bili.bind.demo:w1', '{"b":"BV1"}');
      UiPrefs.set('dsh.bili.manual.demo:w1', '1');
      UiPrefs.set('dsh.danmaku.mopen.enabled', '1');
      UiPrefs.set('dsh.danmaku.mopen.vid', 'XTestVid');
      UiPrefs.set('dsh.bili.autoupdate', '1');
      UiPrefs.set('dsh.danmaku.bili.legacy', '1');
      UiPrefs.set(legacyControlKey, '{"v":1,"enabled":true,"offset":0}');
      UiPrefs.set(normalControlKey, '{"v":1,"enabled":true,"offset":1.5}');
      UiPrefs.set('danmaku.feeds.enabled', 'biliSource,danApi,biliExternal,localService');

      // 构造一份旧渠道的磁盘缓存文件（wire channel = 'bili'）。
      final cacheDir = Directory(
        '${tempDir.path}${Platform.pathSeparator}${DanmakuDiskCache.dirName}',
      );
      await cacheDir.create(recursive: true);
      const legacyCacheKey = 'v1:bili:cid:555';
      final legacyFile = File(
        '${cacheDir.path}${Platform.pathSeparator}${DanmakuDiskCache.hashForKey(legacyCacheKey)}.json.gz',
      );
      final payload = jsonEncode(<String, Object?>{
        'v': kDanmakuCacheVersion,
        'key': legacyCacheKey,
        'channel': 'bili',
        'savedAtMs': DateTime.now().millisecondsSinceEpoch,
        'sourceDetail': 'legacy',
        'meta': const <String, Object?>{},
        'comments': <List<Object>>[
          <Object>[1, 1.0, 1, 0xFFFFFF, 'u', '旧弹幕'],
        ],
      });
      await legacyFile.writeAsBytes(gzip.encode(utf8.encode(payload)), flush: true);

      const legacyMopenKey = 'v1:mopen:XLegacyVid:1';
      final legacyMopenFile = File(
        '${cacheDir.path}${Platform.pathSeparator}${DanmakuDiskCache.hashForKey(legacyMopenKey)}.json.gz',
      );
      final mopenPayload = jsonEncode(<String, Object?>{
        'v': kDanmakuCacheVersion,
        'key': legacyMopenKey,
        'channel': 'mopen',
        'savedAtMs': DateTime.now().millisecondsSinceEpoch,
        'sourceDetail': 'legacy',
        'meta': const <String, Object?>{},
        'comments': <List<Object>>[
          <Object>[2, 2.0, 1, 0xFFFFFF, 'u', '旧站源弹幕'],
        ],
      });
      await legacyMopenFile.writeAsBytes(gzip.encode(utf8.encode(mopenPayload)), flush: true);

      final cleanedFirst = await purgeLegacyExternalVideoDanmakuData();
      expect(cleanedFirst, greaterThanOrEqualTo(7));
      expect(UiPrefs.get('dsh.bili.bind.demo:w1'), isNull);
      expect(UiPrefs.get('dsh.bili.manual.demo:w1'), isNull);
      expect(UiPrefs.get('dsh.bili.autoupdate'), isNull);
      expect(UiPrefs.get('dsh.danmaku.bili.legacy'), isNull);
      expect(UiPrefs.get('dsh.danmaku.mopen.enabled'), isNull);
      expect(UiPrefs.get('dsh.danmaku.mopen.vid'), isNull);
      expect(UiPrefs.get(legacyControlKey), isNull);
      expect(UiPrefs.get(normalControlKey), isNotNull);
      expect(
        UiPrefs.get('danmaku.feeds.enabled'),
        'sourceNative,danApi,localService',
      );
      expect(await legacyFile.exists(), isFalse);
      expect(await legacyMopenFile.exists(), isFalse);

      // 幂等性验证：二次调用返回 0 且不报错。
      final cleanedSecond = await purgeLegacyExternalVideoDanmakuData();
      expect(cleanedSecond, 0);
    });
  });

  group('7. 模型层：Capabilities.shortDrama、ProviderManifest 判定与 PluginDanmakuCandidate', () {
    test('Capabilities.fromJson 解析 short_drama 与 shortDrama', () {
      final capSnake = Capabilities.fromJson(<String, dynamic>{
        'vod': true,
        'short_drama': true,
      });
      expect(capSnake.shortDrama, isTrue);

      final capCamel = Capabilities.fromJson(<String, dynamic>{
        'shortDrama': true,
      });
      expect(capCamel.shortDrama, isTrue);

      final capDefault = Capabilities.fromJson(const <String, dynamic>{});
      expect(capDefault.shortDrama, isFalse);
    });

    test('ProviderManifest.isStandaloneDanmaku 与 isShortDrama 判定准确', () {
      const bySourceType = ProviderManifest(
        id: 'dm-ext',
        name: '独立弹幕源',
        sourceType: 'danmaku',
        capabilities: Capabilities(danmaku: true),
      );
      expect(bySourceType.isStandaloneDanmaku, isTrue);
      expect(bySourceType.isShortDrama, isFalse);

      const byCapOnly = ProviderManifest(
        id: 'dm-cap',
        name: '纯弹幕能力源',
        capabilities: Capabilities(danmaku: true, vod: false, live: false),
      );
      expect(byCapOnly.isStandaloneDanmaku, isTrue);

      const vodWithDanmaku = ProviderManifest(
        id: 'vod-dm',
        name: '点播带弹幕',
        sourceType: 'video-site',
        capabilities: Capabilities(vod: true, danmaku: true),
      );
      expect(vodWithDanmaku.isStandaloneDanmaku, isFalse);

      const shortDramaByType = ProviderManifest(
        id: 'sd-1',
        name: '短剧源',
        sourceType: 'short-drama',
      );
      expect(shortDramaByType.isShortDrama, isTrue);

      const shortDramaByCap = ProviderManifest(
        id: 'sd-2',
        name: '短剧能力源',
        capabilities: Capabilities(vod: true, shortDrama: true),
      );
      expect(shortDramaByCap.isShortDrama, isTrue);
    });

    test('PluginDanmakuCandidate / PluginDanmakuSearchResult 完整解析', () {
      final res = PluginDanmakuSearchResult.fromJson(<String, dynamic>{
        'source': 'ext-dm-plugin',
        'items': <Map<String, dynamic>>[
          <String, dynamic>{
            'work_id': 'w-100',
            'work_title': '测试动漫',
            'episode_id': 'ep-01',
            'episode_title': '第1话',
            'episode_number': 1,
            'episode_count': 24,
            'media_type': 'anime',
            'type_description': 'TV动画',
            'year': 2024,
            'cover': 'https://example.invalid/p.jpg',
            'shift': -1.5,
            'source': 'ext-dm-plugin',
          },
        ],
      });
      expect(res.isEmpty, isFalse);
      expect(res.source, 'ext-dm-plugin');
      expect(res.items.length, 1);
      final c = res.items.first;
      expect(c.workId, 'w-100');
      expect(c.workTitle, '测试动漫');
      expect(c.episodeId, 'ep-01');
      expect(c.episodeTitle, '第1话');
      expect(c.episodeNumber, 1);
      expect(c.episodeCount, 24);
      expect(c.mediaType, 'anime');
      expect(c.typeDescription, 'TV动画');
      expect(c.year, 2024);
      expect(c.cover, 'https://example.invalid/p.jpg');
      expect(c.shift, -1.5);
      expect(c.source, 'ext-dm-plugin');
    });
  });

  group('8. 独立弹幕插件逐集绑定存储与渠道控制', () {
    test('DanmakuPluginBindStore 读写、upsert 与清除', () {
      expect(loadPluginDanmakuBind('dm1', 'srcA', 'work1'), isNull);

      final updated = upsertPluginDanmakuEpisodeBind(
        'dm1',
        'srcA',
        'work1',
        episodeIndex: 0,
        bind: const DanmakuPluginEpisodeBind(
          workId: 'w-9',
          workTitle: '测试番',
          episodeId: 'ep-str-01',
          episodeTitle: '第1集',
          shift: 0.5,
          source: 'dm1',
          mediaType: 'anime',
        ),
      );
      expect(updated.pluginId, 'dm1');
      expect(updated.workTitle, '测试番');
      expect(updated.episodes[0]?.episodeId, 'ep-str-01');

      final loaded = loadPluginDanmakuBind('dm1', 'srcA', 'work1');
      expect(loaded, isNotNull);
      expect(loaded!.workId, 'w-9');
      expect(loaded.episodes[0]?.shift, 0.5);

      clearPluginDanmakuBind('dm1', 'srcA', 'work1');
      expect(loadPluginDanmakuBind('dm1', 'srcA', 'work1'), isNull);
    });

    test('DanmakuBindChannel 可解绑边界、pluginId 控制键隔离与插件全局开关', () {
      expect(danmakuChannelUnbindable(DanmakuBindChannel.danApi), isTrue);
      expect(danmakuChannelUnbindable(DanmakuBindChannel.plugin), isTrue);
      expect(danmakuChannelUnbindable(DanmakuBindChannel.sourceNative), isFalse);
      expect(danmakuChannelUnbindable(DanmakuBindChannel.localExternal), isFalse);

      const idPluginA = DanmakuBindingIdentity(
        provider: 'srcA',
        contentId: 'work1',
        episodeIndex: 0,
        channel: DanmakuBindChannel.plugin,
        pluginId: 'dmA',
        bindKey: 'ep-01',
      );
      const idPluginB = DanmakuBindingIdentity(
        provider: 'srcA',
        contentId: 'work1',
        episodeIndex: 0,
        channel: DanmakuBindChannel.plugin,
        pluginId: 'dmB',
        bindKey: 'ep-01',
      );
      expect(idPluginA.isValid, isTrue);
      expect(idPluginA.preferenceKey, isNot(idPluginB.preferenceKey));

      saveDanmakuBindingControl(
        idPluginA,
        const DanmakuBindingControl(enabled: false, offsetSeconds: 2.5),
      );
      final ctrlA = loadDanmakuBindingControl(idPluginA);
      final ctrlB = loadDanmakuBindingControl(idPluginB);
      expect(ctrlA.enabled, isFalse);
      expect(ctrlA.offsetSeconds, 2.5);
      expect(ctrlB.enabled, isTrue);
      expect(ctrlB.offsetSeconds, 0);

      expect(loadDanmakuGlobalFeedAllowed('sourceNative'), isTrue);
      expect(loadDanmakuGlobalFeedAllowed('biliExternal'), isFalse);
      expect(loadDanmakuGlobalFeedAllowed('plugin:dmA'), isTrue);
      setDanmakuPluginFeedAllowed('dmA', false);
      expect(loadDanmakuGlobalFeedAllowed('plugin:dmA'), isFalse);
      expect(loadDanmakuGlobalFeedAllowed('plugin:dmB'), isTrue);
      setDanmakuPluginFeedAllowed('dmA', true);
      expect(loadDanmakuGlobalFeedAllowed('plugin:dmA'), isTrue);
    });
  });
}

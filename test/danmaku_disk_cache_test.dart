import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/danmaku_cache.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ui_prefs.dart';

List<DanmakuComment> _sampleComments(int count, {int startCid = 1, String prefix = '弹幕'}) =>
    List<DanmakuComment>.generate(
      count,
      (i) => DanmakuComment(
        cid: startCid + i,
        time: (i + 1) * 0.5,
        mode: i % 3 == 0
            ? DanmakuMode.scroll
            : i % 3 == 1
            ? DanmakuMode.top
            : DanmakuMode.bottom,
        color: (0x102030 + i * 7) & 0xFFFFFF,
        userId: 'u$i',
        text: '$prefix-$i',
      ),
    );

String _pluginSampleKey(int id) => DanmakuDiskCache.pluginKey(
      pluginId: 'demo-danmaku',
      contentId: 'work-1',
      episodeKey: 'ep-$id',
    );

void main() {
  late Directory tempDir;

  setUp(() async {
    UiPrefs.debugResetForTest();
    DiskCache.debugResetForTest();
    tempDir = await Directory.systemTemp.createTemp('sourin_danmaku_cache_test_');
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

  group('DanmakuDiskCache 存储与淘汰', () {
    test('未配置数据目录时默认禁用，不读写磁盘', () async {
      DanmakuDiskCache.debugResetForTest();
      DiskCache.debugResetForTest();
      expect(DanmakuDiskCache.instance.isEnabled, isFalse);
      final wrote = await DanmakuDiskCache.instance.write(
        key: _pluginSampleKey(1),
        channel: DanmakuCacheChannel.plugin,
        comments: _sampleComments(2),
      );
      expect(wrote, isFalse);
      expect(await DanmakuDiskCache.instance.read(_pluginSampleKey(1)), isNull);
    });

    test('序列化往返保留所有字段、meta、sourceDetail、savedAt 且支持 >64KB Isolate 编解码', () async {
      final key = DanmakuDiskCache.danApiEpisodeKey(
        endpointScope: 'builtin-public',
        episodeId: 9001,
      );
      final savedAt = DateTime.fromMillisecondsSinceEpoch(1760000000123);
      final large = List<DanmakuComment>.generate(
        2400,
        (i) => DanmakuComment(
          cid: 10000 + i,
          time: i * 0.25,
          mode: i % 3 == 0
              ? DanmakuMode.scroll
              : i % 3 == 1
              ? DanmakuMode.top
              : DanmakuMode.bottom,
          color: (0xABCDEF - i) & 0xFFFFFF,
          userId: 'user_$i',
          text: '高能弹幕内容-$i-${'哈' * 30}',
        ),
      );
      const match = DanmakuMatch(
        episodeId: 9001,
        animeTitle: '测试番剧',
        episodeTitle: '第 1 话',
        shift: 1.5,
        cover: 'https://example.invalid/c.jpg',
        animeId: 42,
        type: 'tvseries',
        typeDescription: '动画',
        year: 2024,
        episodeCount: 24,
        sourceTag: 'demo',
      );
      final wrote = await DanmakuDiskCache.instance.write(
        key: key,
        channel: DanmakuCacheChannel.danApi,
        comments: large,
        sourceDetail: 'dan-api',
        meta: <String, Object?>{
          'endpointScope': 'builtin-public',
          'matchedBy': 'match',
          'match': DanmakuDiskCache.matchToMeta(match),
        },
        savedAt: savedAt,
      );
      expect(wrote, isTrue);

      DanmakuDiskCache.clearMemory();
      expect(DanmakuDiskCache.instance.memoryEntryCount, 0);

      final hit = await DanmakuDiskCache.instance.read(
        key,
        expectedChannel: DanmakuCacheChannel.danApi,
      );
      expect(hit, isNotNull);
      expect(hit!.key, key);
      expect(hit.channel, DanmakuCacheChannel.danApi);
      expect(hit.savedAt.millisecondsSinceEpoch, savedAt.millisecondsSinceEpoch);
      expect(hit.sourceDetail, 'dan-api');
      expect(hit.comments.length, large.length);
      for (final idx in <int>[0, 1, 2, 1234, large.length - 1]) {
        final a = hit.comments[idx];
        final b = large[idx];
        expect(a.cid, b.cid);
        expect(a.time, b.time);
        expect(a.mode, b.mode);
        expect(a.color, b.color);
        expect(a.userId, b.userId);
        expect(a.text, b.text);
      }
      final restoredMatch = DanmakuDiskCache.matchFromMeta(hit.meta['match']);
      expect(restoredMatch, isNotNull);
      expect(restoredMatch!.episodeId, 9001);
      expect(restoredMatch.animeTitle, '测试番剧');
      expect(restoredMatch.episodeTitle, '第 1 话');
      expect(restoredMatch.shift, 1.5);
      expect(restoredMatch.cover, 'https://example.invalid/c.jpg');
      expect(restoredMatch.animeId, 42);
      expect(restoredMatch.type, 'tvseries');
      expect(restoredMatch.typeDescription, '动画');
      expect(restoredMatch.year, 2024);
      expect(restoredMatch.episodeCount, 24);
      expect(restoredMatch.sourceTag, 'demo');
    });

    test('空列表严禁覆盖已有非空缓存', () async {
      final key = DanmakuDiskCache.pluginKey(
        pluginId: 'demo',
        contentId: 'work1',
        episodeKey: 'ep1',
      );
      final comments = _sampleComments(3);
      expect(
        await DanmakuDiskCache.instance.write(
          key: key,
          channel: DanmakuCacheChannel.plugin,
          comments: comments,
        ),
        isTrue,
      );
      expect(
        await DanmakuDiskCache.instance.write(
          key: key,
          channel: DanmakuCacheChannel.plugin,
          comments: const <DanmakuComment>[],
        ),
        isFalse,
      );
      DanmakuDiskCache.clearMemory();
      final hit = await DanmakuDiskCache.instance.read(
        key,
        expectedChannel: DanmakuCacheChannel.plugin,
      );
      expect(hit, isNotNull);
      expect(hit!.comments.length, 3);
    });

    test('L1 内存 LRU 限制 16 条，clearMemory 后可回读磁盘；L2 磁盘按条数与字节上限淘汰最久未用', () async {
      DanmakuDiskCache.debugResetForTest(
        dir: tempDir,
        memoryLimit: 16,
        maxEntries: 20,
      );
      for (var i = 0; i < 18; i++) {
        await DanmakuDiskCache.instance.write(
          key: _pluginSampleKey(100 + i),
          channel: DanmakuCacheChannel.plugin,
          comments: _sampleComments(2, startCid: i * 10 + 1),
        );
      }
      expect(DanmakuDiskCache.instance.memoryEntryCount, 16);

      DanmakuDiskCache.clearMemory();
      expect(DanmakuDiskCache.instance.memoryEntryCount, 0);
      final reloaded = await DanmakuDiskCache.instance.read(
        _pluginSampleKey(100),
      );
      expect(reloaded, isNotNull);
      expect(reloaded!.comments.first.cid, 1);

      final limitDir = await Directory.systemTemp.createTemp('sourin_dmk_lru_');
      addTearDown(() async {
        if (await limitDir.exists()) await limitDir.delete(recursive: true);
      });
      DanmakuDiskCache.debugResetForTest(
        dir: limitDir,
        maxEntries: 3,
        maxBytes: 1024 * 1024,
      );
      for (var i = 1; i <= 3; i++) {
        await DanmakuDiskCache.instance.write(
          key: _pluginSampleKey(i),
          channel: DanmakuCacheChannel.plugin,
          comments: _sampleComments(2, startCid: i * 10),
        );
      }
      DanmakuDiskCache.clearMemory();
      // 读 ep-1 使其成为最近使用，淘汰时应优先删 ep-2。
      expect(await DanmakuDiskCache.instance.read(_pluginSampleKey(1)), isNotNull);
      await DanmakuDiskCache.instance.write(
        key: _pluginSampleKey(4),
        channel: DanmakuCacheChannel.plugin,
        comments: _sampleComments(2, startCid: 40),
      );
      DanmakuDiskCache.clearMemory();
      expect(DanmakuDiskCache.instance.diskEntryCount, lessThanOrEqualTo(3));
      expect(await DanmakuDiskCache.instance.read(_pluginSampleKey(2)), isNull);
      expect(await DanmakuDiskCache.instance.read(_pluginSampleKey(1)), isNotNull);
      expect(await DanmakuDiskCache.instance.read(_pluginSampleKey(4)), isNotNull);

      // 字节上限淘汰：仅能容下最新 1 条。
      final byteDir = await Directory.systemTemp.createTemp('sourin_dmk_bytes_');
      addTearDown(() async {
        if (await byteDir.exists()) await byteDir.delete(recursive: true);
      });
      DanmakuDiskCache.debugResetForTest(
        dir: byteDir,
        maxEntries: 50,
        maxBytes: 700,
      );
      for (var i = 1; i <= 3; i++) {
        await DanmakuDiskCache.instance.write(
          key: _pluginSampleKey(500 + i),
          channel: DanmakuCacheChannel.plugin,
          comments: _sampleComments(40, startCid: i * 100, prefix: '长弹幕内容$i'),
        );
      }
      expect(DanmakuDiskCache.instance.diskBytes, lessThanOrEqualTo(700));
      DanmakuDiskCache.clearMemory();
      expect(await DanmakuDiskCache.instance.read(_pluginSampleKey(501)), isNull);
      expect(await DanmakuDiskCache.instance.read(_pluginSampleKey(503)), isNotNull);
    });

    test('损坏/截断 gzip、非法 JSON、版本不符时返回 null 并静默删除坏文件', () async {
      final cacheDir = Directory('${tempDir.path}${Platform.pathSeparator}${DanmakuDiskCache.dirName}');
      await cacheDir.create(recursive: true);

      Future<void> writeRaw(String key, List<int> bytes) async {
        final f = File(
          '${cacheDir.path}${Platform.pathSeparator}${DanmakuDiskCache.hashForKey(key)}.json.gz',
        );
        await f.writeAsBytes(bytes, flush: true);
        expect(await f.exists(), isTrue);
        DanmakuDiskCache.clearMemory();
        expect(await DanmakuDiskCache.instance.read(key), isNull);
        expect(await f.exists(), isFalse);
      }

      await writeRaw('v1:plugin:demo:w:701', Uint8List.fromList(<int>[0x1f, 0x8b, 0x08, 0x00, 0x99]));
      await writeRaw('v1:plugin:demo:w:702', gzip.encode(utf8.encode('{bad-json')));
      await writeRaw(
        'v1:plugin:demo:w:703',
        gzip.encode(
          utf8.encode(
            jsonEncode(<String, Object?>{
              'v': 999,
              'key': 'v1:plugin:demo:w:703',
              'channel': 'plugin',
              'savedAtMs': 1760000000000,
              'comments': <Object>[
                <Object>[1, 1.0, 1, 16777215, 'u', 'hi'],
              ],
            }),
          ),
        ),
      );
    });

    test('并发原子写入同一键与不同键无坏文件且无 .tmp 残留', () async {
      final sameKey = _pluginSampleKey(888);
      await Future.wait(<Future<bool>>[
        for (var i = 0; i < 12; i++)
          DanmakuDiskCache.instance.write(
            key: sameKey,
            channel: DanmakuCacheChannel.plugin,
            comments: _sampleComments(5, startCid: i * 10 + 1, prefix: '并发$i'),
          ),
        for (var i = 0; i < 8; i++)
          DanmakuDiskCache.instance.write(
            key: _pluginSampleKey(900 + i),
            channel: DanmakuCacheChannel.plugin,
            comments: _sampleComments(3, startCid: i + 1),
          ),
      ]);

      final cacheDir = Directory('${tempDir.path}${Platform.pathSeparator}${DanmakuDiskCache.dirName}');
      final files = cacheDir.listSync().whereType<File>().toList();
      expect(files.where((f) => f.path.contains('.tmp.')), isEmpty);

      DanmakuDiskCache.clearMemory();
      final hit = await DanmakuDiskCache.instance.read(sameKey);
      expect(hit, isNotNull);
      expect(hit!.comments.length, 5);
    });

    test('键规范化、通道隔离与 endpointScope 不含 token', () async {
      expect(
        DanmakuDiskCache.danApiAutoKey(
          provider: '  demo ',
          contentId: ' id-1 ',
          episodeKey: ' ep\t 01 ',
          fileName: '  某番   第1集  ',
        ),
        DanmakuDiskCache.danApiAutoKey(
          provider: 'demo',
          contentId: 'id-1',
          episodeKey: 'ep 01',
          fileName: '某番 第1集',
        ),
      );
      expect(
        danmakuEndpointScope(usingBuiltinPublic: true),
        'builtin-public',
      );
      expect(
        danmakuEndpointScope(unsignedLocal: true),
        'local-2080',
      );
      expect(danmakuEndpointScope(), 'official');
      final epWithToken = DanmakuEndpoint.tryParse(
        'https://dm.example.com:8443',
        token: 'secret-token-xyz',
      );
      expect(epWithToken, isNotNull);
      final scope = danmakuEndpointScope(endpoint: epWithToken);
      expect(scope, 'dm.example.com:8443');
      expect(scope.contains('secret-token'), isFalse);

      final pluginKey = DanmakuDiskCache.pluginKey(
        pluginId: 'p1',
        contentId: 'c1',
        episodeKey: 'e1',
      );
      await DanmakuDiskCache.instance.write(
        key: pluginKey,
        channel: DanmakuCacheChannel.plugin,
        comments: _sampleComments(2),
      );
      expect(
        await DanmakuDiskCache.instance.read(
          pluginKey,
          expectedChannel: DanmakuCacheChannel.danApi,
        ),
        isNull,
      );
      expect(
        await DanmakuDiskCache.instance.read(
          pluginKey,
          expectedChannel: DanmakuCacheChannel.plugin,
        ),
        isNotNull,
      );
    });

    test('remove 与 removeByChannelWire 可精准清除单键和历史遗留通道文件', () async {
      final keepKey = _pluginSampleKey(11);
      final dropKey = _pluginSampleKey(12);
      await DanmakuDiskCache.instance.write(
        key: keepKey,
        channel: DanmakuCacheChannel.plugin,
        comments: _sampleComments(2),
      );
      await DanmakuDiskCache.instance.write(
        key: dropKey,
        channel: DanmakuCacheChannel.plugin,
        comments: _sampleComments(2),
      );
      await DanmakuDiskCache.instance.remove(dropKey);
      expect(await DanmakuDiskCache.instance.read(dropKey), isNull);
      expect(await DanmakuDiskCache.instance.read(keepKey), isNotNull);

      final cacheDir = Directory('${tempDir.path}${Platform.pathSeparator}${DanmakuDiskCache.dirName}');
      final legacyFile = File(
        '${cacheDir.path}${Platform.pathSeparator}${DanmakuDiskCache.hashForKey('v1:legacy:cid:42')}.json.gz',
      );
      await legacyFile.writeAsBytes(
        gzip.encode(
          utf8.encode(
            jsonEncode(<String, Object?>{
              'v': 1,
              'key': 'v1:legacy:cid:42',
              'channel': 'legacy_removed',
              'savedAtMs': 1760000000000,
              'comments': <Object>[
                <Object>[1, 1.0, 1, 16777215, 'u', 'old'],
              ],
            }),
          ),
        ),
        flush: true,
      );
      // 模拟应用重启：重建目录索引后再按遗留 wire 清理。
      DanmakuDiskCache.debugResetForTest(dir: tempDir);
      final removed = await DanmakuDiskCache.instance.removeByChannelWire('legacy_removed');
      expect(removed, 1);
      expect(await legacyFile.exists(), isFalse);
      expect(await DanmakuDiskCache.instance.read(keepKey), isNotNull);
    });
  });

}

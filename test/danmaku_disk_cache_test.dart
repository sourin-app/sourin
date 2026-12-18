import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/bili/bili_api.dart';
import 'package:sourin_spike/core/bili/bili_auto_update.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/danmaku_cache.dart';
import 'package:sourin_spike/core/danmaku_mopen.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ui_prefs.dart';

class _HttpDanmakuTransport implements DanmakuTransport {
  _HttpDanmakuTransport(this.baseUri) : _client = HttpClient();

  final Uri baseUri;
  final HttpClient _client;
  int callCount = 0;

  @override
  Future<DanmakuHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    callCount++;
    final target = baseUri.resolveUri(
      Uri(path: uri.path, query: uri.hasQuery ? uri.query : null),
    );
    final req = await _client.openUrl(method, target);
    headers.forEach((k, v) => req.headers.set(k, v));
    if (body != null && body.isNotEmpty) {
      req.write(body);
    }
    final resp = await req.close();
    final respBody = await utf8.decoder.bind(resp).join();
    final outHeaders = <String, String>{};
    resp.headers.forEach((name, values) {
      outHeaders[name.toLowerCase()] = values.join('; ');
    });
    return DanmakuHttpResponse(
      statusCode: resp.statusCode,
      body: respBody,
      headers: outHeaders,
    );
  }

  @override
  void close() {
    _client.close(force: true);
  }
}

class _LocalServerBiliApi extends BiliApi {
  _LocalServerBiliApi(this.baseUri) : _http = HttpClient();

  final Uri baseUri;
  final HttpClient _http;
  int calls = 0;

  @override
  Future<List<DanmakuComment>> danmaku(int cid) async {
    calls++;
    final req = await _http.getUrl(baseUri.resolve('/$cid.xml'));
    final resp = await req.close();
    final text = await utf8.decoder.bind(resp).join();
    if (resp.statusCode != 200) {
      throw DanmakuException(
        'HTTP ${resp.statusCode}',
        statusCode: resp.statusCode,
      );
    }
    return parseBiliDanmakuXml(text);
  }

  @override
  void close() {
    _http.close(force: true);
    super.close();
  }
}

String _biliXml(List<(int cid, double time, String text)> rows) {
  final b = StringBuffer('<?xml version="1.0" encoding="UTF-8"?><i>');
  for (final r in rows) {
    b.write('<d p="${r.$2},1,25,16777215,1700000000,0,hash,${r.$1},10">${r.$3}</d>');
  }
  b.write('</i>');
  return b.toString();
}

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

void main() {
  late Directory tempDir;

  setUp(() async {
    UiPrefs.debugResetForTest();
    DiskCache.debugResetForTest();
    tempDir = await Directory.systemTemp.createTemp('sourin_danmaku_cache_test_');
    DanmakuDiskCache.debugResetForTest(dir: tempDir);
    BiliDanmakuStore.debugResetForTest();
    MopenDanmuClient.debugResetRateLimitState();
  });

  tearDown(() async {
    DanmakuDiskCache.debugResetForTest();
    BiliDanmakuStore.debugResetForTest();
    MopenDanmuClient.debugResetRateLimitState();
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
        key: DanmakuDiskCache.biliCidKey(1),
        channel: DanmakuCacheChannel.bili,
        comments: _sampleComments(2),
      );
      expect(wrote, isFalse);
      expect(await DanmakuDiskCache.instance.read(DanmakuDiskCache.biliCidKey(1)), isNull);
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
          key: DanmakuDiskCache.biliCidKey(100 + i),
          channel: DanmakuCacheChannel.bili,
          comments: _sampleComments(2, startCid: i * 10 + 1),
        );
      }
      expect(DanmakuDiskCache.instance.memoryEntryCount, 16);

      DanmakuDiskCache.clearMemory();
      expect(DanmakuDiskCache.instance.memoryEntryCount, 0);
      final reloaded = await DanmakuDiskCache.instance.read(
        DanmakuDiskCache.biliCidKey(100),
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
          key: DanmakuDiskCache.biliCidKey(i),
          channel: DanmakuCacheChannel.bili,
          comments: _sampleComments(2, startCid: i * 10),
        );
      }
      DanmakuDiskCache.clearMemory();
      // 读 cid=1 使其成为最近使用，淘汰时应优先删 cid=2。
      expect(await DanmakuDiskCache.instance.read(DanmakuDiskCache.biliCidKey(1)), isNotNull);
      await DanmakuDiskCache.instance.write(
        key: DanmakuDiskCache.biliCidKey(4),
        channel: DanmakuCacheChannel.bili,
        comments: _sampleComments(2, startCid: 40),
      );
      DanmakuDiskCache.clearMemory();
      expect(DanmakuDiskCache.instance.diskEntryCount, lessThanOrEqualTo(3));
      expect(await DanmakuDiskCache.instance.read(DanmakuDiskCache.biliCidKey(2)), isNull);
      expect(await DanmakuDiskCache.instance.read(DanmakuDiskCache.biliCidKey(1)), isNotNull);
      expect(await DanmakuDiskCache.instance.read(DanmakuDiskCache.biliCidKey(4)), isNotNull);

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
          key: DanmakuDiskCache.biliCidKey(500 + i),
          channel: DanmakuCacheChannel.bili,
          comments: _sampleComments(40, startCid: i * 100, prefix: '长弹幕内容$i'),
        );
      }
      expect(DanmakuDiskCache.instance.diskBytes, lessThanOrEqualTo(700));
      DanmakuDiskCache.clearMemory();
      expect(await DanmakuDiskCache.instance.read(DanmakuDiskCache.biliCidKey(501)), isNull);
      expect(await DanmakuDiskCache.instance.read(DanmakuDiskCache.biliCidKey(503)), isNotNull);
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

      await writeRaw('v1:bili:cid:701', Uint8List.fromList(<int>[0x1f, 0x8b, 0x08, 0x00, 0x99]));
      await writeRaw('v1:bili:cid:702', gzip.encode(utf8.encode('{bad-json')));
      await writeRaw(
        'v1:bili:cid:703',
        gzip.encode(
          utf8.encode(
            jsonEncode(<String, Object?>{
              'v': 999,
              'key': 'v1:bili:cid:703',
              'channel': 'bili',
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
      final sameKey = DanmakuDiskCache.biliCidKey(888);
      await Future.wait(<Future<bool>>[
        for (var i = 0; i < 12; i++)
          DanmakuDiskCache.instance.write(
            key: sameKey,
            channel: DanmakuCacheChannel.bili,
            comments: _sampleComments(5, startCid: i * 10 + 1, prefix: '并发$i'),
          ),
        for (var i = 0; i < 8; i++)
          DanmakuDiskCache.instance.write(
            key: DanmakuDiskCache.biliCidKey(900 + i),
            channel: DanmakuCacheChannel.bili,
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
  });

  group('BiliDanmakuStore + updateDanmaku 磁盘持久化与异常回退', () {
    test('真实本地 HTTP 服务：落盘、清空内存后从磁盘回填、接口 503 与空结果回退旧缓存且不覆盖', () async {
      var mode = 'ok';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        if (mode == 'ok') {
          req.response.statusCode = 200;
          req.response.write(
            _biliXml(<(int, double, String)>[
              (101, 1.2, '第一条'),
              (102, 2.4, '第二条'),
            ]),
          );
        } else if (mode == 'empty') {
          req.response.statusCode = 200;
          req.response.write(_biliXml(const <(int, double, String)>[]));
        } else {
          req.response.statusCode = 503;
          req.response.write('service unavailable');
        }
        await req.response.close();
      });

      final api = _LocalServerBiliApi(Uri.http(server.address.address, '', null).replace(port: server.port));
      addTearDown(api.close);

      const cid = 42001;
      final first = await updateDanmaku(api: api, cid: cid, force: true);
      expect(first.ok, isTrue);
      expect(first.comments.length, 2);
      expect(api.calls, 1);

      // 等待异步落盘完成并验证从磁盘回填。
      DanmakuCacheEntry? persisted;
      for (var i = 0; i < 40; i++) {
        persisted = await DanmakuDiskCache.instance.read(
          DanmakuDiskCache.biliCidKey(cid),
          expectedChannel: DanmakuCacheChannel.bili,
        );
        if (persisted != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(persisted, isNotNull);
      expect(persisted!.comments.length, 2);

      BiliDanmakuStore.debugResetForTest();
      DanmakuDiskCache.clearMemory();

      // 时效内直接命中磁盘回填，不再发 HTTP 请求。
      final fromDisk = await updateDanmaku(api: api, cid: cid, force: false);
      expect(fromDisk.ok, isTrue);
      expect(fromDisk.fromCache, isTrue);
      expect(fromDisk.comments.length, 2);
      expect(api.calls, 1);

      // 上游返回空列表时保留旧缓存且不覆盖磁盘。
      mode = 'empty';
      final emptyFallback = await updateDanmaku(api: api, cid: cid, force: true);
      expect(emptyFallback.ok, isTrue);
      expect(emptyFallback.fromCache, isTrue);
      expect(emptyFallback.comments.length, 2);
      expect(api.calls, 2);

      // 清空内存，上游 503 时仍从磁盘回退旧缓存并标记 fromCache。
      BiliDanmakuStore.debugResetForTest();
      DanmakuDiskCache.clearMemory();
      mode = 'fail';
      final errFallback = await updateDanmaku(api: api, cid: cid, force: true);
      expect(errFallback.ok, isFalse);
      expect(errFallback.fromCache, isTrue);
      expect(errFallback.comments.length, 2);
      expect(errFallback.error, contains('503'));
    });
  });

  group('MopenDanmuClient 磁盘缓存与冷却/异常回退', () {
    test('真实本地 HTTP 服务：成功落盘、新实例跨进程回读、异常/空列表/冷却期回退旧缓存，无缓存仍抛原异常', () async {
      var mode = 'ok';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final hasCookie = (req.headers.value('cookie') ?? '').contains('_m_h5_tk=');
        if (!hasCookie) {
          req.response.statusCode = 200;
          req.response.headers.add(
            'set-cookie',
            '_m_h5_tk=deadbeef1234567890abcdef12345678_1793497040000; Path=/',
          );
          req.response.write(
            jsonEncode(<String, Object?>{
              'api': MopenDanmuClient.apiName,
              'data': const <String, Object?>{},
              'ret': const <String>['FAIL_SYS_TOKEN_EMPTY::令牌为空'],
              'v': '1.0',
            }),
          );
          await req.response.close();
          return;
        }
        if (mode == 'ok') {
          final inner = jsonEncode(<String, Object?>{
            'code': 1,
            'data': <String, Object?>{
              'count': 2,
              'result': <Map<String, Object?>>[
                <String, Object?>{'id': 1, 'time': 1.2, 'text': '站源第一条'},
                <String, Object?>{'id': 2, 'time': 2.4, 'text': '站源第二条'},
              ],
            },
          });
          req.response.statusCode = 200;
          req.response.write(
            jsonEncode(<String, Object?>{
              'api': MopenDanmuClient.apiName,
              'data': <String, Object?>{'result': inner},
              'ret': const <String>['SUCCESS::调用成功'],
              'v': '1.0',
            }),
          );
        } else if (mode == 'empty') {
          final inner = jsonEncode(<String, Object?>{
            'code': 1,
            'data': const <String, Object?>{'count': 0, 'result': <Object>[]},
          });
          req.response.statusCode = 200;
          req.response.write(
            jsonEncode(<String, Object?>{
              'api': MopenDanmuClient.apiName,
              'data': <String, Object?>{'result': inner},
              'ret': const <String>['SUCCESS::调用成功'],
              'v': '1.0',
            }),
          );
        } else {
          req.response.statusCode = 200;
          req.response.write(
            jsonEncode(<String, Object?>{
              'api': MopenDanmuClient.apiName,
              'data': const <String, Object?>{},
              'ret': const <String>['FAIL_SYS_ILLEGAL_ACCESS::风控限流'],
              'v': '1.0',
            }),
          );
        }
        await req.response.close();
      });

      var nowMs = 1793497040000;
      DateTime clock() => DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true);
      final transport = _HttpDanmakuTransport(
        Uri.http(server.address.address, '', null).replace(port: server.port),
      );
      addTearDown(transport.close);

      final client1 = MopenDanmuClient(transport: transport, clock: clock);
      final first = await client1.fetch(vid: 'XTestVid001');
      expect(first.length, 2);
      expect(transport.callCount, 2);

      // 清空内存状态模拟重启，新实例在新鲜窗口内命中磁盘，0 次出网。
      MopenDanmuClient.debugResetRateLimitState();
      DanmakuDiskCache.clearMemory();
      final client2 = MopenDanmuClient(transport: transport, clock: clock);
      final fromDisk = await client2.fetch(vid: 'XTestVid001');
      expect(fromDisk.length, 2);
      expect(transport.callCount, 2);

      // 超过 TTL 且返回空列表 ⇒ 回退上次磁盘缓存。
      nowMs += const Duration(minutes: 20).inMilliseconds;
      mode = 'empty';
      final emptyFallback = await client2.fetch(vid: 'XTestVid001');
      expect(emptyFallback.length, 2);

      // 强制刷新遇网关报错 ⇒ 进入冷却并回退旧缓存。
      mode = 'fail';
      final errFallback = await client2.fetch(vid: 'XTestVid001', forceRefresh: true);
      expect(errFallback.length, 2);
      final callsBeforeCooldown = transport.callCount;

      // 冷却期内有缓存的 vid 仍直接回退缓存（0 网络）；无缓存的新 vid 抛冷却异常。
      final cooldownHit = await client2.fetch(vid: 'XTestVid001');
      expect(cooldownHit.length, 2);
      expect(transport.callCount, callsBeforeCooldown);
      await expectLater(
        client2.fetch(vid: 'XNoCacheVid999'),
        throwsA(isA<DanmakuException>().having((e) => e.message, 'message', contains('冷却'))),
      );
    });
  });
}

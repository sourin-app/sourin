import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/app_log.dart';
import 'package:sourin_spike/core/batch_bind.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/danmaku_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/player/nonmedia_guard.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/widgets/danmaku_info_panel.dart';

class _RealLocalHttpOverrides extends HttpOverrides {}

class _StubDanmakuTransport implements DanmakuTransport {
  _StubDanmakuTransport({
    this.probeOnline = true,
    this.errorResponse,
  });

  static const List<Map<String, Object>> _defaultComments = <Map<String, Object>>[
    {'cid': 1, 'p': '1.0,1,25,16777215,1700000000,0,u1,1', 'm': '第一条测试弹幕'},
    {'cid': 2, 'p': '2.0,1,25,16777215,1700000001,0,u2,2', 'm': '第二条测试弹幕'},
  ];

  final bool probeOnline;
  final DanmakuHttpResponse? errorResponse;

  List<Map<String, Object>> get comments => _defaultComments;

  int probeCalls = 0;
  int commentCalls = 0;
  int searchCalls = 0;

  @override
  Future<DanmakuHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    if (uri.path.endsWith('/version') || uri.path.endsWith('/config')) {
      probeCalls++;
      if (!probeOnline) {
        return const DanmakuHttpResponse(statusCode: 503, body: '{}');
      }
      return const DanmakuHttpResponse(
        statusCode: 200,
        body: '{"version":"1.0.0-fixture"}',
      );
    }
    if (errorResponse != null) {
      if (uri.path.contains('/search/')) searchCalls++;
      return errorResponse!;
    }
    if (uri.path.endsWith('/match')) {
      return const DanmakuHttpResponse(
        statusCode: 200,
        body:
            '{"isMatched":true,"matches":['
            '{"episodeId":8801,"animeTitle":"阶段一测试番","episodeTitle":"第1集"}]}',
      );
    }
    if (uri.path.contains('/search/episodes')) {
      searchCalls++;
      return const DanmakuHttpResponse(
        statusCode: 200,
        body:
            '{"animes":[{"animeTitle":"阶段一测试番","episodes":['
            '{"episodeId":8801,"episodeTitle":"第1集"}]}]}',
      );
    }
    if (uri.path.contains('/comment/')) {
      commentCalls++;
      final encoded = comments
          .map(
            (c) =>
                '{"cid":${c['cid']},"p":"${c['p']}","m":"${c['m']}"}',
          )
          .join(',');
      return DanmakuHttpResponse(
        statusCode: 200,
        body: '{"count":${comments.length},"comments":[$encoded]}',
      );
    }
    return const DanmakuHttpResponse(statusCode: 404, body: '{}');
  }

  @override
  void close() {}
}

class _PinnedRaceDanmakuTransport implements DanmakuTransport {
  _PinnedRaceDanmakuTransport({
    required this.fetchedIds,
    required this.pendingByEpisodeId,
  });

  final List<int> fetchedIds;
  final Map<int, Completer<DanmakuHttpResponse>> pendingByEpisodeId;

  @override
  Future<DanmakuHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    if (uri.path.contains('/comment/')) {
      final epId = int.tryParse(uri.pathSegments.last) ?? 0;
      fetchedIds.add(epId);
      final pending = pendingByEpisodeId.remove(epId);
      if (pending != null) return pending.future;
      return DanmakuHttpResponse(
        statusCode: 200,
        body:
            '{"count":2,"comments":['
            '{"cid":${epId * 10 + 1},"p":"1.5,1,25,16777215,1700000000,0,u1,1","m":"弹幕 $epId-A"},'
            '{"cid":${epId * 10 + 2},"p":"3.0,1,25,16777215,1700000001,0,u2,2","m":"弹幕 $epId-B"}]}',
      );
    }
    return const DanmakuHttpResponse(statusCode: 404, body: '{}');
  }

  @override
  void close() {}
}

void _playerWidgetTest(String description, WidgetTesterCallback body) {
  testWidgets(description, (tester) async {
    try {
      await body(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
    }
  });
}

Future<void> _mountPlayer(
  WidgetTester tester, {
  String provider = 'fixture',
  String id = 'stage1-work',
  String title = '阶段一测试影片',
  String? episodeId = 'ep1',
  String? episodeTitle = '第1集',
  List<Episode> episodes = const <Episode>[
    Episode(id: 'ep1', title: '第1集'),
    Episode(id: 'ep2', title: '第2集'),
  ],
  int? episodeIndex = 0,
}) async {
  await tester.binding.setSurfaceSize(const Size(1280, 800));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      home: PlayerPage(
        provider: provider,
        id: id,
        title: title,
        episodeId: episodeId,
        episodeTitle: episodeTitle,
        episodes: episodes,
        episodeIndex: episodeIndex,
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 80));
}

void main() {
  setUp(() {
    RemoteBridge.instance.stop();
    UiPrefs.debugResetForTest();
    DanmakuDiskCache.debugResetForTest();
    AppLog.debugSetEnabled(false);
    AppLog.debugClear();
    clearNonMediaPrecheckCache();
    nonMediaPrecheckClock = DateTime.now;
    debugShortCircuitNonMediaPrecheck = false;
    debugPlayerSkipOpenForProbe = true;
    debugSetDanmakuTransportForTest(null);
    debugPlayerDanmakuLocalProbeTransportForTest = null;
    debugDanmakuLocalProbeClockForTest = null;
    debugResetDanmakuLocalProbeCacheForTest();
    PlaybackDiskCache.debugTransport = (_, _) async => null;
    SourinApi.debugSkipMarkerFetcher = (_, _) async => null;
    SourinApi.debugResolveStreamFetcher = (_, _, {PlayRequest? req}) async =>
        const <StreamCandidate>[
          StreamCandidate(
            url: 'https://media.invalid/default-stage1.m3u8',
            kind: 'hls',
          ),
        ];
    SourinCore.debugCallAsyncTransport = (command, args) async => null;
  });

  tearDown(() {
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = false;
    debugShortCircuitNonMediaPrecheck = false;
    nonMediaPrecheckClock = DateTime.now;
    clearNonMediaPrecheckCache();
    debugSetDanmakuTransportForTest(null);
    debugPlayerDanmakuLocalProbeTransportForTest = null;
    debugDanmakuLocalProbeClockForTest = null;
    debugResetDanmakuLocalProbeCacheForTest();
    PlaybackDiskCache.debugTransport = null;
    SourinApi.debugSkipMarkerFetcher = null;
    SourinApi.debugResolveStreamFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
    DanmakuDiskCache.debugResetForTest();
    UiPrefs.debugResetForTest();
    AppLog.debugClear();
    AppLog.debugSetEnabled(true);
  });

  group('P0-1a 起播失败终态拦截与耗时起点清零', () {
    _playerWidgetTest(
      '单候选起播失败落入终态后，晚到 Failed to recognize file format. 不重入、不覆盖原错误与耗时且清零 _loadStartedAt',
      (tester) async {
        await _mountPlayer(tester);
        expect(
          debugPlayerCurrentStreamUrlForProbe(),
          'https://media.invalid/default-stage1.m3u8',
        );
        expect(debugPlayerHasLoadStartedAtForProbe(), isTrue);

        expect(
          debugPlayerAgeLoadStartForProbe(const Duration(milliseconds: 5100)),
          isTrue,
        );

        final firstHadFrame = debugPlayerInjectStreamErrorForProbe(
          'Failed to open http://127.0.0.1:52199/s/18e1104af5b563881108bfdbd0/.',
        );
        await tester.pump();

        expect(firstHadFrame, isFalse);
        final firstError = debugPlayerErrorForProbe();
        final firstElapsed = debugPlayerStartFailureElapsedForProbe();
        final firstAttribution = debugPlayerFailureAttributionForProbe();
        expect(firstError, isNotNull);
        expect(firstElapsed, isNotNull);
        expect(firstElapsed!.inMilliseconds, greaterThanOrEqualTo(5000));
        expect(firstAttribution, contains('kind=timeout'));
        expect(debugPlayerHasLoadStartedAtForProbe(), isFalse);

        final lateHadFrame = debugPlayerInjectStreamErrorForProbe(
          'Failed to recognize file format.',
        );
        await tester.pump();

        expect(lateHadFrame, isFalse);
        expect(debugPlayerErrorForProbe(), firstError);
        expect(debugPlayerStartFailureElapsedForProbe(), firstElapsed);
        expect(debugPlayerFailureAttributionForProbe(), firstAttribution);
        expect(debugPlayerHasLoadStartedAtForProbe(), isFalse);

        final startupFailureLogs = AppLog.lines
            .where((l) => l.tag == 'PLAY' && l.message.startsWith('起播失败：'))
            .toList();
        expect(startupFailureLogs, hasLength(1));
        expect(
          AppLog.lines.any(
            (l) => l.message.contains('Failed to recognize file format.'),
          ),
          isFalse,
        );
      },
    );
  });

  group('P0-1b nonmedia_guard 非媒体预检加固', () {
    test('decideFromFetch 拦截 4xx/5xx、错误 JSON 信封与纯文本，保留明确边界例外', () {
      final http404 = decideFromFetch(
        status: 404,
        contentType: 'TEXT/HTML; charset=utf-8',
        body: '<html>not found</html>',
      );
      expect(http404.error, contains('HTTP 404'));

      final http502 = decideFromFetch(
        status: 502,
        contentType: 'text/plain',
        body: 'bad gateway',
      );
      expect(http502.error, contains('HTTP 502'));

      final http403Video = decideFromFetch(
        status: 403,
        contentType: 'VIDEO/MP4',
        body: null,
      );
      expect(http403Video.isKeep, isTrue);

      for (final payload in const <String>[
        '{"success":false}',
        '{"ok":false}',
        '{"code":403,"msg":"denied"}',
        '{"status":"500"}',
        '{"code":200,"url":""}',
        '{"data":{"url":"invalid-scheme"}}',
      ]) {
        final r = decideFromFetch(
          status: 200,
          contentType: 'APPLICATION/JSON; charset=utf-8',
          body: payload,
        );
        expect(r.error, isNotNull, reason: 'payload=$payload 应判定为非媒体失败');
      }

      final ambiguousJson = decideFromFetch(
        status: 200,
        contentType: 'application/json',
        body: '{"code":1}',
      );
      expect(ambiguousJson.isKeep, isTrue);

      final plainTextErr = decideFromFetch(
        status: 200,
        contentType: 'text/plain; charset=utf-8',
        body: 'upstream quota exceeded',
      );
      expect(plainTextErr.error, isNotNull);

      final plainTextQuotedM3u8 = decideFromFetch(
        status: 200,
        contentType: 'text/plain',
        body: 'stream="/hls/live.m3u8"',
        pageUrl: 'https://cdn.example.invalid/api/play',
      );
      expect(
        plainTextQuotedM3u8.url,
        'https://cdn.example.invalid/hls/live.m3u8',
      );

      final plainTextHls = decideFromFetch(
        status: 200,
        contentType: 'text/plain',
        body: '\uFEFF#EXTM3U\n#EXTINF:6,\nseg0.ts\n',
      );
      expect(plainTextHls.isKeep, isTrue);

      final oversizedText = decideFromFetch(
        status: 200,
        contentType: 'text/plain',
        body: null,
      );
      expect(oversizedText.isKeep, isTrue);
    });

    test('precheckNonMedia 在本地 HttpServer 上验证错误 JSON/纯文本/5xx/403视频不缓存/#EXTM3U缓存', () async {
      final prevHttp = HttpOverrides.current;
      HttpOverrides.global = _RealLocalHttpOverrides();
      addTearDown(() => HttpOverrides.global = prevHttp);

      final hits = <String, int>{};
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final path = req.uri.path;
        hits[path] = (hits[path] ?? 0) + 1;
        switch (path) {
          case '/err-json':
            req.response.statusCode = 200;
            req.response.headers.contentType = ContentType.json;
            req.response.write('{"code":500,"message":"upstream failed"}');
          case '/plain-text':
            req.response.statusCode = 200;
            req.response.headers.contentType = ContentType.text;
            req.response.write('service unavailable');
          case '/hls-as-text':
            req.response.statusCode = 200;
            req.response.headers.contentType = ContentType.text;
            req.response.write('#EXTM3U\n#EXTINF:5,\nseg.ts\n');
          case '/forbid-video':
            req.response.statusCode = 403;
            req.response.headers.contentType = ContentType('video', 'mp4');
            req.response.add(const <int>[0, 0, 0, 1]);
          case '/http-502':
            req.response.statusCode = 502;
            req.response.headers.contentType = ContentType.text;
            req.response.write('bad gateway');
          default:
            req.response.statusCode = 404;
        }
        await req.response.close();
      });

      final base = 'http://127.0.0.1:${server.port}';

      final errJson = await precheckNonMedia('$base/err-json', const {});
      expect(errJson.error, isNotNull);

      final plainText = await precheckNonMedia('$base/plain-text', const {});
      expect(plainText.error, isNotNull);

      final http502 = await precheckNonMedia('$base/http-502', const {});
      expect(http502.error, contains('HTTP 502'));

      final hls1 = await precheckNonMedia('$base/hls-as-text', const {});
      final hls2 = await precheckNonMedia('$base/hls-as-text', const {});
      expect(hls1.isKeep, isTrue);
      expect(hls2.isKeep, isTrue);
      expect(hits['/hls-as-text'], 1);

      final v1 = await precheckNonMedia('$base/forbid-video', const {});
      final v2 = await precheckNonMedia('$base/forbid-video', const {});
      expect(v1.isKeep, isTrue);
      expect(v2.isKeep, isTrue);
      expect(hits['/forbid-video'], 2);
    });
  });

  group('P0-1c 点播多候选自动降级 _advanceVodStartup 与耗尽终态', () {
    _playerWidgetTest(
      '点播首个候选在真实非媒体预检失败时自动降级到下一条可播候选',
      (tester) async {
        final prevHttp = HttpOverrides.current;
        HttpOverrides.global = _RealLocalHttpOverrides();
        addTearDown(() => HttpOverrides.global = prevHttp);

        var badLineHits = 0;
        late HttpServer server;
        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          server.listen((req) async {
            badLineHits++;
            req.response.statusCode = 200;
            req.response.headers.contentType = ContentType.text;
            req.response.write('not a playable stream');
            await req.response.close();
          });
        });
        addTearDown(() => tester.runAsync(() => server.close(force: true)));

        final badUrl = 'http://127.0.0.1:${server.port}/bad-line';
        const goodUrl = 'https://media.invalid/fallback-ok.m3u8';
        SourinApi.debugResolveStreamFetcher = (_, _, {PlayRequest? req}) async =>
            <StreamCandidate>[
              StreamCandidate(url: badUrl, kind: 'hls'),
              const StreamCandidate(url: goodUrl, kind: 'hls'),
            ];

        await _mountPlayer(tester);
        final watch = Stopwatch()..start();
        while ((badLineHits == 0 ||
                debugPlayerCurrentStreamUrlForProbe() != goodUrl) &&
            watch.elapsed < const Duration(seconds: 4)) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }

        expect(badLineHits, 1, reason: '首个候选必须真正打到本地预检服务并被纯文本拦截');
        expect(debugPlayerCurrentStreamUrlForProbe(), goodUrl);
        expect(debugPlayerErrorForProbe(), isNull);
        expect(
          AppLog.lines.any(
            (l) =>
                l.tag == 'PLAY' &&
                l.message.contains('点播首帧前打开失败，自动降级至备选流，已跳过 1 条'),
          ),
          isTrue,
        );
      },
    );

    _playerWidgetTest(
      '点播首帧前 stream.error 依次自动降级，耗尽全部候选后落入终态并清零 _loadStartedAt',
      (tester) async {
        const cand1 = 'https://media.invalid/vod-cand-1.m3u8';
        const cand2 = 'https://media.invalid/vod-cand-2.m3u8';
        SourinApi.debugResolveStreamFetcher = (_, _, {PlayRequest? req}) async =>
            const <StreamCandidate>[
              StreamCandidate(url: cand1, kind: 'hls'),
              StreamCandidate(url: cand2, kind: 'hls'),
            ];

        await _mountPlayer(tester);
        expect(debugPlayerCurrentStreamUrlForProbe(), cand1);
        expect(debugPlayerHasLoadStartedAtForProbe(), isTrue);

        debugPlayerInjectStreamErrorForProbe('Failed to open $cand1');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));

        expect(debugPlayerCurrentStreamUrlForProbe(), cand2);
        expect(debugPlayerErrorForProbe(), isNull);
        expect(debugPlayerHasLoadStartedAtForProbe(), isTrue);

        debugPlayerInjectStreamErrorForProbe('Failed to open $cand2');
        await tester.pump();

        final terminalError = debugPlayerErrorForProbe();
        expect(terminalError, isNotNull);
        expect(debugPlayerHasLoadStartedAtForProbe(), isFalse);

        debugPlayerInjectStreamErrorForProbe('Failed to recognize file format.');
        await tester.pump();
        expect(debugPlayerErrorForProbe(), terminalError);
      },
    );
  });

  group('P1-1 弹幕关键路径日志脱敏 & P1-2 首次拉取 savedAt 与来源时间隔离', () {
    _playerWidgetTest(
      '首次联网拉取写入 DMK 日志、回传 savedAt（不误标缓存），且非外部站不串味外部站全局同步时间',
      (tester) async {
        DanmakuConfig.setEnabled(true);

        final transport = _StubDanmakuTransport(probeOnline: true);
        debugPlayerDanmakuLocalProbeTransportForTest = transport;
        debugSetDanmakuTransportForTest(transport);

        final beforeFetch = DateTime.now();
        await _mountPlayer(tester);
        await tester.pump(const Duration(milliseconds: 120));

        expect(debugPlayerDanmakuCount(), 2);
        final status = debugPlayerDanmakuStatus() ?? '';
        expect(status, isNot(contains('（缓存）')));

        final info = debugPlayerDanmakuInfoForTest();
        expect(info, isNotNull);
        expect(info!.source, DanmakuInfoSource.localDanmaku);
        expect(info.updatedAt, isNotNull);
        expect(
          info.updatedAt!.isAfter(
            beforeFetch.subtract(const Duration(seconds: 2)),
          ),
          isTrue,
        );

        final dmkMessages = AppLog.lines
            .where((l) => l.tag == 'DMK')
            .map((l) => l.message)
            .toList();
        expect(dmkMessages.any((m) => m.startsWith('探活完成：')), isTrue);
        expect(dmkMessages.any((m) => m.startsWith('选路：')), isTrue);
        expect(
          dmkMessages.any((m) => m.startsWith('dan-api 自动匹配拉取并写回缓存：')),
          isTrue,
        );
      },
    );

    _playerWidgetTest(
      '非外部站失败态 updatedAt 为 null（不串味外部站时间），且弹幕加载与搜索异常日志脱敏不泄露敏感原文',
      (tester) async {
        DanmakuConfig.setEnabled(true);

        const secretXToken = 'SECRET_X_TOKEN_999';
        const secretBody = 'SECRET_RESP_BODY_888';
        const secretSearchKeyword = 'SECRET_USER_QUERY_777';

        final probeTransport = _StubDanmakuTransport(probeOnline: true);
        final failingTransport = _StubDanmakuTransport(
          probeOnline: true,
          errorResponse: const DanmakuHttpResponse(
            statusCode: 403,
            body: '{"errorMessage":"$secretBody","token":"tok_abc"}',
            headers: <String, String>{
              'x-error-message': 'Missing auth token=$secretXToken',
            },
          ),
        );
        debugPlayerDanmakuLocalProbeTransportForTest = probeTransport;
        debugSetDanmakuTransportForTest(failingTransport);

        await _mountPlayer(tester);
        await tester.pump(const Duration(milliseconds: 120));

        final info = debugPlayerDanmakuInfoForTest();
        expect(info, isNotNull);
        expect(info!.source, isNot(DanmakuInfoSource.plugin));
        expect(info.updatedAt, isNull);

        await debugPlayerDanmakuSearchForProbe(secretSearchKeyword);
        await tester.pump();

        final dmkLogs = AppLog.lines
            .where((l) => l.tag == 'DMK')
            .map((l) => l.message)
            .toList();
        expect(
          dmkLogs.any((m) => m.startsWith('弹幕服务异常：') && m.contains('HTTP 403')),
          isTrue,
        );
        expect(
          dmkLogs.any((m) => m.startsWith('弹幕搜索失败：') && m.contains('HTTP 403')),
          isTrue,
        );
        final joined = dmkLogs.join('\n');
        expect(joined, isNot(contains(secretXToken)));
        expect(joined, isNot(contains(secretBody)));
        expect(joined, isNot(contains(secretSearchKeyword)));
        expect(joined, isNot(contains('tok_abc')));
      },
    );
  });

  group('P1-4 切集弹幕手绑刷新走单一路径，消除 _danmakuFetchToken 竞态', () {
    _playerWidgetTest(
      '手动绑定 dan-api 剧集时，切集仅单次拉取目标集弹幕且不并发重复请求',
      (tester) async {
        const provider = 'fixture';
        const workId = 'stage1-danapi-race';
        saveDanmakuBind(
          provider,
          workId,
          const DanmakuBindStore(
            workTitle: '阶段一弹幕手绑夹具',
            episodes: <int, int>{0: 1001, 1: 2002},
            updatedAt: 1,
          ),
        );
        DanmakuConfig.setEnabled(true);

        final fetchedIds = <int>[];
        final ep2Pending = Completer<DanmakuHttpResponse>();
        final transport = _StubDanmakuTransport(probeOnline: true);
        debugPlayerDanmakuLocalProbeTransportForTest = transport;
        debugSetDanmakuTransportForTest(
          _PinnedRaceDanmakuTransport(
            fetchedIds: fetchedIds,
            pendingByEpisodeId: <int, Completer<DanmakuHttpResponse>>{
              2002: ep2Pending,
            },
          ),
        );

        final firstResolve = Completer<List<StreamCandidate>>();
        SourinApi.debugResolveStreamFetcher = (_, _, {PlayRequest? req}) {
          if (req?.episodeId == 'ep1') return firstResolve.future;
          return Future<List<StreamCandidate>>.value(
            const <StreamCandidate>[
              StreamCandidate(
                url: 'https://media.invalid/ep2.m3u8',
                kind: 'hls',
              ),
            ],
          );
        };

        const eps = <Episode>[
          Episode(id: 'ep1', title: '第1集'),
          Episode(id: 'ep2', title: '第2集'),
        ];

        await _mountPlayer(
          tester,
          provider: provider,
          id: workId,
          episodeId: 'ep1',
          episodeTitle: '第1集',
          episodes: eps,
          episodeIndex: 0,
        );

        firstResolve.complete(
          const <StreamCandidate>[
            StreamCandidate(
              url: 'https://media.invalid/ep1.m3u8',
              kind: 'hls',
            ),
          ],
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(fetchedIds, <int>[1001]);
        expect(debugPlayerDanmakuCount(), 2);

        final gotoFuture = debugPlayerGotoEpisodeForProbe(eps[1]);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));

        expect(
          fetchedIds.where((id) => id == 2002).length,
          1,
          reason: '切集期间不得并发双触发目标集弹幕刷新',
        );

        ep2Pending.complete(
          const DanmakuHttpResponse(
            statusCode: 200,
            body:
                '{"count":2,"comments":['
                '{"cid":20021,"p":"2.0,1,25,16777215,1700000000,0,u1,1","m":"第二集弹幕1"},'
                '{"cid":20022,"p":"4.0,1,25,16777215,1700000001,0,u2,2","m":"第二集弹幕2"}]}',
          ),
        );
        expect(await gotoFuture, isTrue);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));

        expect(fetchedIds.where((id) => id == 2002).length, 1);
        expect(debugPlayerDanmakuCount(), 2);
      },
    );
  });

  group('P1-10 弹幕服务探活进程级缓存（跨页复用 / 5 分钟 TTL / 配置变更失效）', () {
    _playerWidgetTest(
      '探活结果跨 PlayerPage 实例复用，超过 5 分钟 TTL 后重探，修改自建 endpoint 配置后立即失效重探',
      (tester) async {
        var fakeNow = DateTime(2026, 12, 24, 12, 0, 0);
        debugDanmakuLocalProbeClockForTest = () => fakeNow;
        DanmakuConfig.setEnabled(true);

        final transport = _StubDanmakuTransport(probeOnline: true);
        debugPlayerDanmakuLocalProbeTransportForTest = transport;
        debugSetDanmakuTransportForTest(transport);

        // 实例 1：冷探活
        await _mountPlayer(tester, id: 'probe-1');
        await tester.pump(const Duration(milliseconds: 100));
        expect(transport.probeCalls, 1);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));

        // 推进 4 分钟（仍在 5 分钟 TTL 内）→ 实例 2 命中进程缓存
        fakeNow = fakeNow.add(const Duration(minutes: 4));
        await _mountPlayer(tester, id: 'probe-2');
        await tester.pump(const Duration(milliseconds: 100));
        expect(transport.probeCalls, 1);
        expect(
          AppLog.lines.any(
            (l) => l.tag == 'DMK' && l.message.startsWith('探活命中进程缓存：'),
          ),
          isTrue,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));

        // 再推进 2 分钟（总计 6 分钟 > 5 分钟 TTL）→ 实例 3 重新探活
        fakeNow = fakeNow.add(const Duration(minutes: 2));
        await _mountPlayer(tester, id: 'probe-3');
        await tester.pump(const Duration(milliseconds: 100));
        expect(transport.probeCalls, 2);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));

        // 不推进时间，仅修改弹幕 endpoint 配置 → revision/configSig 变化触发立即失效重探
        UiPrefs.setDanmakuEndpoint('http://127.0.0.1:29999');
        await _mountPlayer(tester, id: 'probe-4');
        await tester.pump(const Duration(milliseconds: 100));
        expect(transport.probeCalls, 3);
      },
    );
  });

  group('P2-2 播放器流订阅完整回收', () {
    _playerWidgetTest(
      'PlayerPage 挂载时管理全部 13 个 _player.stream 订阅，dispose 后清零且无异常',
      (tester) async {
        await _mountPlayer(tester, id: 'subs-check');
        final state = tester.state(find.byType(PlayerPage));
        expect(debugPlayerStreamSubCountForStateForTest(state), 13);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));

        expect(debugPlayerStreamSubCountForStateForTest(state), 0);
        expect(tester.takeException(), isNull);
      },
    );
  });
}

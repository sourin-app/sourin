import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/player/nonmedia_guard.dart';
import 'package:sourin_spike/ui/player_page.dart';

class _DirectHttpOverrides extends HttpOverrides {}

Widget _wrapApp(Widget child, {Size size = const Size(874, 480)}) {
  final theme = AppTheme.themeFor(Brightness.dark);
  return MaterialApp(
    theme: theme,
    builder: (_, c) => AppThemeHost(data: theme, child: c!),
    home: Scaffold(
      body: SizedBox.fromSize(size: size, child: child),
    ),
  );
}

void main() {
  group('1. StreamProxyFailure 新旧 JSON 解析与非法 host 过滤', () {
    test('兼容旧 JSON（无 reason_code / upstream_hint / upstream_host）', () {
      final parsed = StreamProxyFailure.fromJson({
        'status': 403,
        'stage': 'manifest',
        'redirected_cross_host': false,
        'origin': 'source',
        'recorded_ms': 1700000000000,
      });
      expect(parsed, isNotNull);
      expect(parsed!.status, 403);
      expect(parsed.stage, 'manifest');
      expect(parsed.origin, 'source');
      expect(parsed.reasonCode, isNull);
      expect(parsed.upstreamHint, isNull);
      expect(parsed.upstreamHost, isNull);
    });

    test('完整新 JSON 解析且对 upstream_hint 脱敏', () {
      final parsed = StreamProxyFailure.fromJson({
        'status': 451,
        'stage': 'segment',
        'redirected_cross_host': true,
        'origin': 'source',
        'reason_code': 'geo_blocked',
        'upstream_hint':
            '<h1>Region Restricted</h1> token=secret_abc https://cdn.example.com/private/a.m3u8?auth=1',
        'upstream_host': 'CDN.Example.COM',
        'recorded_ms': 1700000000123,
      });
      expect(parsed, isNotNull);
      expect(parsed!.reasonCode, 'geo_blocked');
      expect(parsed.upstreamHost, 'cdn.example.com');
      expect(parsed.upstreamHint, isNotNull);
      expect(parsed.upstreamHint!, contains('Region Restricted'));
      expect(parsed.upstreamHint!, isNot(contains('<h1>')));
      expect(parsed.upstreamHint!, isNot(contains('secret_abc')));
      expect(parsed.upstreamHint!, isNot(contains('auth=1')));
    });

    test('sanitizePublicHost 拒绝 IP / localhost / 端口 / 路径 / query / 内网域名', () {
      expect(StreamProxyFailure.sanitizePublicHost('cdn.example.com'),
          'cdn.example.com');
      expect(StreamProxyFailure.sanitizePublicHost('  EDGE-01.Media.Invalid '),
          'edge-01.media.invalid');

      const rejected = <String>[
        '',
        'localhost',
        'sub.localhost',
        '127.0.0.1',
        '10.0.0.8',
        '192.168.1.5',
        '[::1]',
        '::1',
        'cdn.example.com:443',
        'https://cdn.example.com/live.m3u8',
        'cdn.example.com/path/a.m3u8',
        'cdn.example.com?token=1',
        'router.local',
        'svc.internal',
        'box.lan',
        'singlelabel',
        '-bad.example.com',
        'bad..example.com',
      ];
      for (final item in rejected) {
        expect(
          StreamProxyFailure.sanitizePublicHost(item),
          isNull,
          reason: '应拒绝非法 host: $item',
        );
      }
    });
  });

  group('2. fromStreamProxyFailure 兼容与 geo_blocked / 原因码映射', () {
    test('无扩展字段时与改造前完全一致且不建议代理绕过', () {
      final f = PlaybackErrorText.fromStreamProxyFailure(
        const StreamProxyFailure(
          status: 403,
          stage: 'manifest',
          origin: 'source',
        ),
      );
      expect(f, isNotNull);
      expect(f!.kind, PlaybackFailureKind.remoteMediaFailure);
      expect(f.detail, '源站拒绝访问播放地址（HTTP 403）');
      expect(f.canRetry, isTrue);
      expect(f.specificReason, isNull);
      expect(f.upstreamHost, isNull);
      expect(f.proxyBypassSuggested, isFalse);
    });

    test('source + 403/451 + geo_blocked 保持源站归属并提示直连与具体原因', () {
      final f = PlaybackErrorText.fromStreamProxyFailure(
        const StreamProxyFailure(
          status: 403,
          stage: 'manifest',
          origin: 'source',
          reasonCode: 'geo_blocked',
          upstreamHint: '该视频仅限中国大陆地区播放',
          upstreamHost: 'cdn.example.com',
        ),
      );
      expect(f, isNotNull);
      expect(f!.kind, PlaybackFailureKind.remoteMediaFailure);
      expect(f.owner, PlaybackFailureOwner.remote);
      expect(f.canRetry, isTrue);
      expect(f.stageLabel, '播放列表');
      expect(f.httpStatus, 403);
      expect(f.reasonCode, 'geo_blocked');
      expect(f.upstreamHost, 'cdn.example.com');
      expect(f.specificReason, '该视频仅限中国大陆地区播放');
      expect(f.proxyBypassSuggested, isTrue);
    });

    test('无 status / transport 但有 reasonCode 时兜底正确映射', () {
      final f = PlaybackErrorText.fromStreamProxyFailure(
        const StreamProxyFailure(
          stage: 'segment',
          origin: 'source',
          reasonCode: 'hotlink_blocked',
          upstreamHost: 'media.invalid',
        ),
      );
      expect(f, isNotNull);
      expect(f!.kind, PlaybackFailureKind.remoteMediaFailure);
      expect(f.canRetry, isTrue);
      expect(f.stageLabel, '视频分片');
      expect(f.specificReason, '上游触发防盗链拦截');
      expect(f.proxyBypassSuggested, isTrue);
    });
  });

  group('3. timeout 档严格禁止出现代理字样且 proxyBypassSuggested 恒为 false', () {
    test('fromStreamProxyFailure(timeout) 无代理文案且不提示代理绕过', () {
      final f = PlaybackErrorText.fromStreamProxyFailure(
        const StreamProxyFailure(
          stage: 'manifest',
          origin: 'source',
          transport: 'timeout',
          reasonCode: 'upstream_timeout',
          upstreamHint: '内置代理连接上游超时',
          upstreamHost: 'cdn.example.com',
        ),
      );
      expect(f, isNotNull);
      expect(f!.kind, PlaybackFailureKind.timeout);
      expect(f.proxyBypassSuggested, isFalse);
      expect(f.headline, isNot(contains('代理')));
      expect(f.detail, isNot(contains('代理')));
      expect(f.nextStep, isNot(contains('代理')));
      expect(f.specificReason, isNot(contains('代理')));

      final summary = f.buildFeedbackSummary(sourceName: '测试源');
      expect(summary, isNot(contains('代理')));
    });

    test('classify(HTTP 504) 归 timeout 且摘要不含代理', () {
      final f = PlaybackErrorText.classify('HTTP 504 Gateway Timeout');
      expect(f.kind, PlaybackFailureKind.timeout);
      expect(f.proxyBypassSuggested, isFalse);
      expect(f.headline, isNot(contains('代理')));
      expect(f.nextStep, isNot(contains('代理')));
      expect(f.specificReason ?? '', isNot(contains('代理')));
      expect(f.buildFeedbackSummary(), isNot(contains('代理')));
    });
  });

  group('4. 插件/解析器与播放器内核具体原因透出与脱敏', () {
    test('插件异常剥离宿主前缀、凭据与完整 URL，标明插件取址阶段', () {
      final f = PlaybackErrorText.classify(
        SourinCoreException(
          '插件报错: 线路地址解析为空 https://cdn.example.com/a?token=tok12345',
          'other',
        ),
        hadCandidates: false,
      );
      expect(f.kind, PlaybackFailureKind.source);
      expect(f.stageLabel, '插件取址');
      expect(f.specificReason, isNotNull);
      expect(f.specificReason!, isNot(contains('SourinCoreException')));
      expect(f.specificReason!, isNot(contains('tok12345')));
      expect(f.specificReason!, isNot(contains('cdn.example.com')));
      expect(f.upstreamHost, isNull);
    });

    test('解析器错误归属 parserFailure 并标明解析器阶段', () {
      final f = PlaybackErrorText.classify(
        '解析器返回空播放地址（Authorization: Bearer eyJhbGciOiJIUzI1NiJ9）',
      );
      expect(f.kind, PlaybackFailureKind.parserFailure);
      expect(f.stageLabel, '解析器');
      expect(f.specificReason, isNotNull);
      expect(f.specificReason!, isNot(contains('eyJhbGci')));
    });

    test('播放器内核格式识别失败与编解码失败透出清晰原因且不反向抓 URL 域名', () {
      final unreadable = PlaybackErrorText.classify(
        'Failed to recognize file format: https://secret.example.com/x.m3u8?sign=abc',
      );
      expect(unreadable.kind, PlaybackFailureKind.unreadableMedia);
      expect(unreadable.stageLabel, '播放器内核');
      expect(unreadable.specificReason, contains('未能识别返回的数据格式'));
      expect(unreadable.upstreamHost, isNull);
      expect(unreadable.specificReason!, isNot(contains('secret.example.com')));

      final decode = PlaybackErrorText.classify(
        'Could not open codec hevc for http://127.0.0.1:54321/s/abc/',
      );
      expect(decode.kind, PlaybackFailureKind.decode);
      expect(decode.stageLabel, '播放器内核');
      expect(decode.specificReason, contains('音视频解码失败'));
      expect(decode.specificReason!, isNot(contains('127.0.0.1')));
      expect(decode.specificReason!, isNot(contains('54321')));
      expect(decode.upstreamHost, isNull);
    });
  });

  group('5. nonmedia_guard 四类非媒体预检结构化原因提取', () {
    test('1) HTML 播放页无直链提取页面标题与域名', () {
      final out = decideDetailFromFetch(
        status: 200,
        contentType: 'text/html; charset=utf-8',
        body: '<html><head><title>访问受限 - 请切换线路</title></head><body>no video</body></html>',
        pageUrl: 'https://play.example.com/watch/123?token=abc',
      );
      expect(out.error, isNotNull);
      expect(out.httpStatus, 200);
      expect(out.host, 'play.example.com');
      expect(out.specificReason, contains('访问受限 - 请切换线路'));
      expect(out.specificReason!, isNot(contains('token=abc')));
    });

    test('2) JSON 错误信封提取错误码与脱敏消息', () {
      final out = decideDetailFromFetch(
        status: 200,
        contentType: 'application/json',
        body: '{"code":403,"msg":"签名校验失败 token=secret999"}',
        pageUrl: 'https://api.example.com/parse?id=1',
      );
      expect(out.error, isNotNull);
      expect(out.host, 'api.example.com');
      expect(out.specificReason, contains('403'));
      expect(out.specificReason, contains('签名校验失败'));
      expect(out.specificReason!, isNot(contains('secret999')));
    });

    test('3) 纯文本非 M3U8 提取纯文本摘要', () {
      final out = decideDetailFromFetch(
        status: 200,
        contentType: 'text/plain; charset=utf-8',
        body: 'Access denied from current region',
        pageUrl: 'https://edge.example.com/live/stream',
      );
      expect(out.error, isNotNull);
      expect(out.specificReason, contains('Access denied from current region'));
      expect(out.host, 'edge.example.com');
    });

    test('4) HTTP >= 400 文本响应读取有限错误正文提取原因，且回环测试服务不泄露 IP host', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) {
          req.response
            ..statusCode = 403
            ..headers.contentType = ContentType.json
            ..write('{"code":403,"message":"上游鉴权已失效"}')
            ..close();
        });

        final outcome = await precheckNonMediaDetailed(
          'http://127.0.0.1:${server.port}/parse/live',
          const {},
        );
        expect(outcome.error, isNotNull);
        expect(outcome.httpStatus, 403);
        expect(outcome.specificReason, contains('HTTP 403'));
        expect(outcome.specificReason, contains('上游鉴权已失效'));
        expect(outcome.host, isNull);
      }, _DirectHttpOverrides());
    });
  });

  group('6. buildFeedbackSummary 结构化脱敏反馈摘要', () {
    test('包含归属/标题/来源/线路/剧集/阶段/域名/具体原因/直连建议，且绝不泄露敏感信息', () {
      final failure = PlaybackErrorText.fromStreamProxyFailure(
        const StreamProxyFailure(
          status: 403,
          stage: 'manifest',
          origin: 'source',
          reasonCode: 'geo_blocked',
          upstreamHint:
              'SourinCoreException(other): 仅限大陆播放 http://127.0.0.1:8899/s/1 cookie=abc123 192.168.1.9',
          upstreamHost: 'cdn.example.com',
        ),
      )!;
      final summary = failure.buildFeedbackSummary(
        sourceName: '标准源',
        lineName: '高速线路',
        episodeTitle: '第01集',
      );
      expect(summary, contains('归属：源站问题'));
      expect(summary, contains('标题：源站视频流不可用'));
      expect(summary, contains('来源：标准源'));
      expect(summary, contains('线路：高速线路'));
      expect(summary, contains('剧集：第01集'));
      expect(summary, contains('阶段：播放列表 · HTTP 403 · geo_blocked'));
      expect(summary, contains('目标域名：cdn.example.com'));
      expect(summary, contains('具体原因：仅限大陆播放'));
      expect(summary, contains('加入直连/绕过规则后重试'));

      expect(summary, isNot(contains('SourinCoreException')));
      expect(summary, isNot(contains('127.0.0.1')));
      expect(summary, isNot(contains('8899')));
      expect(summary, isNot(contains('abc123')));
      expect(summary, isNot(contains('192.168.1.9')));
    });
  });

  group('7. UI 渲染与按钮交互（_ErrorOverlay 与 _PlaybackFailureBanner）', () {
    testWidgets('_ErrorOverlay 展示具体原因、纯域名、直连提示，复制域名只复制纯域名且保持顺序', (tester) async {
      String? copiedHost;
      var copiedDiag = 0;
      final failure = PlaybackErrorText.fromStreamProxyFailure(
        const StreamProxyFailure(
          status: 403,
          stage: 'manifest',
          origin: 'source',
          reasonCode: 'geo_blocked',
          upstreamHint: '该片仅限大陆地区观看',
          upstreamHost: 'cdn.example.com',
        ),
      )!;

      await tester.pumpWidget(
        _wrapApp(
          PlayerErrorCardForProbe(
            failure: failure,
            onRetry: () {},
            onBack: () {},
            onCopyDiagnostics: () => copiedDiag++,
            onCopyHost: (h) => copiedHost = h,
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      expect(find.text('源站视频流不可用'), findsOneWidget);
      expect(find.text('源站问题'), findsOneWidget);
      expect(find.text(failure.detail), findsOneWidget);
      expect(find.textContaining('阶段：播放列表 · HTTP 403'), findsOneWidget);
      expect(find.text('具体原因：该片仅限大陆地区观看'), findsOneWidget);
      expect(find.text('cdn.example.com'), findsOneWidget);
      expect(find.textContaining('本机开启了系统代理/VPN'), findsOneWidget);
      expect(find.textContaining('加入大陆直连/绕过规则后重试'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);

      final headlineY = tester.getTopLeft(find.text('源站视频流不可用')).dy;
      final badgeY = tester.getTopLeft(find.text('源站问题')).dy;
      final bodyY = tester.getTopLeft(find.text(failure.detail)).dy;
      expect(headlineY, lessThan(badgeY));
      expect(badgeY, lessThan(bodyY));

      await tester.tap(find.text('复制域名'));
      await tester.pump();
      expect(copiedHost, 'cdn.example.com');

      await tester.tap(find.text('复制诊断日志'));
      await tester.pump();
      expect(copiedDiag, 1);
    });

    testWidgets('_ErrorOverlay 默认剪贴板复制域名仅写入纯域名，timeout 不显示代理直连提示', (tester) async {
      String? clipboardText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboardText = (call.arguments as Map?)?['text'] as String?;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final timeoutFailure = PlaybackErrorText.fromStreamProxyFailure(
        const StreamProxyFailure(
          stage: 'manifest',
          origin: 'source',
          transport: 'timeout',
          reasonCode: 'upstream_timeout',
          upstreamHost: 'media.invalid',
        ),
      )!;

      await tester.pumpWidget(
        _wrapApp(
          PlayerErrorCardForProbe(
            failure: timeoutFailure,
            onRetry: () {},
            onBack: () {},
          ),
        ),
      );
      await tester.pump();
      expect(find.textContaining('代理'), findsNothing);
      expect(find.text('复制域名'), findsOneWidget);

      await tester.tap(find.text('复制域名'));
      await tester.pump();
      expect(clipboardText, 'media.invalid');
    });

    testWidgets('_PlaybackFailureBanner 展示播中具体原因与代理直连提示并可触发复制域名', (tester) async {
      String? copiedHost;
      final failure = PlaybackErrorText.fromStreamProxyFailure(
        const StreamProxyFailure(
          status: 403,
          stage: 'segment',
          origin: 'source',
          reasonCode: 'hotlink_blocked',
          upstreamHint: '防盗链校验未通过',
          upstreamHost: 'seg.example.com',
        ),
      )!;

      await tester.pumpWidget(
        _wrapApp(
          Stack(
            children: [
              playerPlaybackFailureBannerForProbe(
                message: 'Failed to open http://127.0.0.1:54321/s/abc/',
                onRetry: () {},
                onCopyDiagnostics: () {},
                failure: failure,
                onCopyHost: (h) => copiedHost = h,
              ),
            ],
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('127.0.0.1'), findsNothing);
      expect(find.textContaining('视频分片 · HTTP 403 · 防盗链校验未通过 · 域名 seg.example.com'),
          findsOneWidget);
      expect(find.textContaining('加入大陆直连/绕过规则后重试'), findsOneWidget);

      await tester.tap(find.text('复制域名'));
      await tester.pump();
      expect(copiedHost, 'seg.example.com');
    });
  });
}

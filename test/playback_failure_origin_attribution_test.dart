import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/player_page.dart';

const _loopbackOpenError =
    'Failed to open http://127.0.0.1:58123/s/abcdef123456/.';

void main() {
  tearDown(() {
    SourinApi.debugStreamProxyFailureFetcher = null;
    PlaybackDiskCache.debugTransport = null;
    PlaybackDiskCache.debugResetResumeMetadataForTest();
  });

  group('StreamProxyFailure parsing and classification', () {
    test('parses valid redacted payloads and ignores invalid shapes', () {
      final parsed = StreamProxyFailure.fromJson({
        'status': 404,
        'stage': 'segment',
        'redirected_cross_host': true,
        'origin': 'parser',
        'recorded_ms': 1760000000123,
      });
      expect(parsed, isNotNull);
      expect(parsed!.status, 404);
      expect(parsed.stage, 'segment');
      expect(parsed.redirectedCrossHost, isTrue);
      expect(parsed.origin, 'parser');
      expect(parsed.transport, isNull);
      expect(parsed.recordedMs, 1760000000123);

      expect(StreamProxyFailure.fromJson(null), isNull);
      expect(StreamProxyFailure.fromJson(const {'stage': 'segment'}), isNull);
      expect(StreamProxyFailure.fromJson(const {'origin': 'parser'}), isNull);
    });

    test('distinguishes parser, source, plugin, and proxy failures', () {
      final parser404 = PlaybackErrorText.classify(
        _loopbackOpenError,
        hadCandidates: true,
        streamOrigin: 'parser',
        proxyFailure: const StreamProxyFailure(
          status: 404,
          stage: 'segment',
          redirectedCrossHost: true,
          origin: 'parser',
        ),
      );
      expect(parser404.kind, PlaybackFailureKind.parserFailure);
      expect(parser404.owner, PlaybackFailureOwner.parser);
      expect(parser404.owner.label, '解析器问题');
      expect(parser404.headline, '解析器未能返回有效播放流');
      expect(parser404.detail, '解析器返回的跳转分片不存在（HTTP 404）');
      expect(parser404.detail, isNot(contains('内置代理')));
      expect(parser404.detail, isNot(contains('127.0.0.1')));

      final parser503 = PlaybackErrorText.classify(
        _loopbackOpenError,
        hadCandidates: true,
        proxyFailure: const StreamProxyFailure(
          status: 503,
          stage: 'manifest',
          origin: 'parser',
        ),
      );
      expect(parser503.kind, PlaybackFailureKind.parserFailure);
      expect(parser503.owner, PlaybackFailureOwner.parser);
      expect(parser503.detail, '解析器服务异常（HTTP 503）');

      final parserTimeout = PlaybackErrorText.classify(
        _loopbackOpenError,
        hadCandidates: true,
        proxyFailure: const StreamProxyFailure(
          stage: 'manifest',
          origin: 'parser',
          transport: 'timeout',
        ),
      );
      expect(parserTimeout.kind, PlaybackFailureKind.parserFailure);
      expect(parserTimeout.detail, '请求解析器返回的播放流超时');

      final source404 = PlaybackErrorText.classify(
        _loopbackOpenError,
        hadCandidates: true,
        streamOrigin: 'source',
        proxyFailure: const StreamProxyFailure(
          status: 404,
          stage: 'segment',
          origin: 'source',
        ),
      );
      expect(source404.kind, PlaybackFailureKind.remoteMediaFailure);
      expect(source404.owner, PlaybackFailureOwner.remote);
      expect(source404.owner.label, '源站问题');
      expect(source404.headline, '源站视频流不可用');
      expect(source404.detail, '源站视频分片不存在（HTTP 404）');

      final source403 = PlaybackErrorText.classify(
        _loopbackOpenError,
        hadCandidates: true,
        proxyFailure: const StreamProxyFailure(
          status: 403,
          stage: 'media',
          origin: 'source',
        ),
      );
      expect(source403.kind, PlaybackFailureKind.remoteMediaFailure);
      expect(source403.owner, PlaybackFailureOwner.remote);
      expect(source403.canRetry, isFalse);

      final source502 = PlaybackErrorText.classify(
        _loopbackOpenError,
        hadCandidates: true,
        proxyFailure: const StreamProxyFailure(
          status: 502,
          stage: 'segment',
          origin: 'source',
        ),
      );
      expect(source502.kind, PlaybackFailureKind.network);
      expect(source502.owner, PlaybackFailureOwner.remote);

      final plugin404 = PlaybackErrorText.classify(
        _loopbackOpenError,
        hadCandidates: true,
        proxyFailure: const StreamProxyFailure(
          status: 404,
          stage: 'media',
          origin: 'plugin',
        ),
      );
      expect(plugin404.kind, PlaybackFailureKind.source);
      expect(plugin404.owner, PlaybackFailureOwner.plugin);
      expect(plugin404.owner.label, '插件侧问题');

      final parserResolveErr = PlaybackErrorText.classify(
        '播放地址解析失败（code=500）',
        hadCandidates: false,
      );
      expect(parserResolveErr.kind, PlaybackFailureKind.parserFailure);
      expect(parserResolveErr.owner, PlaybackFailureOwner.parser);

      // Parser fallback without proxy diagnostic must not blame local proxy.
      final parserFallback = PlaybackErrorText.classify(
        _loopbackOpenError,
        hadCandidates: true,
        streamOrigin: 'parser',
      );
      expect(parserFallback.kind, PlaybackFailureKind.parserFailure);
      expect(parserFallback.detail, '解析器返回的播放地址无法打开');
      expect(parserFallback.detail, isNot(contains('内置代理')));

      final parserFallbackTimeout = PlaybackErrorText.classify(
        _loopbackOpenError,
        hadCandidates: true,
        streamOrigin: 'parser',
        elapsed: const Duration(milliseconds: 5100),
      );
      expect(parserFallbackTimeout.kind, PlaybackFailureKind.parserFailure);
      expect(parserFallbackTimeout.detail, '请求解析器返回的播放流超时');

      // Genuine local proxy refusal stays proxy even on parser streams.
      final refused = PlaybackErrorText.classify(
        'Failed to connect: Connection refused',
        hadCandidates: true,
        streamOrigin: 'parser',
        proxyFailure: const StreamProxyFailure(
          status: 404,
          stage: 'segment',
          origin: 'parser',
        ),
      );
      expect(refused.kind, PlaybackFailureKind.proxy);
      expect(refused.owner, PlaybackFailureOwner.service);
    });

    test('PlaybackDiskCache.wrap passes stream_origin only for non-default origins', () async {
      final calls = <Map<String, dynamic>>[];
      PlaybackDiskCache.debugTransport = (command, args) async {
        calls.add(Map<String, dynamic>.from(args));
        return {'cache_enabled': false, 'url': args['url']};
      };

      await PlaybackDiskCache.wrap(
        sourceId: 'csp-yun-duo',
        contentId: '86421',
        episodeId: 'NBY|正片|abc',
        lineId: 'NBY',
        variantId: 'v1',
        url: 'https://parser.example.invalid/m3u8',
        kind: 'vod_hls',
        streamOrigin: 'parser',
        recordResumeIdentity: false,
      );
      await PlaybackDiskCache.wrap(
        sourceId: 'cms-site',
        contentId: '1',
        episodeId: 'ep1',
        lineId: 'default',
        variantId: 'v1',
        url: 'https://origin.example.invalid/video.m3u8',
        kind: 'vod_hls',
        streamOrigin: 'source',
        recordResumeIdentity: false,
      );

      expect(calls, hasLength(2));
      expect(calls[0]['stream_origin'], 'parser');
      expect(calls[1].containsKey('stream_origin'), isFalse);
    });

    test('SourinApi.streamProxyLastFailure gates non-loopback and non-stream URLs', () async {
      final queried = <String>[];
      SourinApi.debugStreamProxyFailureFetcher = (url) async {
        queried.add(url);
        return const StreamProxyFailure(
          status: 404,
          stage: 'segment',
          redirectedCrossHost: true,
          origin: 'parser',
        );
      };

      expect(await SourinApi.streamProxyLastFailure('https://example.com/a.m3u8'), isNull);
      expect(await SourinApi.streamProxyLastFailure('http://127.0.0.1:58123/other/x'), isNull);
      expect(queried, isEmpty);

      final hit = await SourinApi.streamProxyLastFailure(
        'http://127.0.0.1:58123/s/abcdef123456/',
      );
      expect(hit, isNotNull);
      expect(hit!.status, 404);
      expect(hit.origin, 'parser');
      expect(queried, ['http://127.0.0.1:58123/s/abcdef123456/']);
    });

    test('mergeAttemptContextLabel removes redundant line display names', () {
      expect(
        mergeAttemptContextLabel(
          baseContext: '疯狂动物城2 · 云朵影视 · NBY',
          displayName: 'NBY',
          selectedFlag: 'NBY',
        ),
        '疯狂动物城2 · 云朵影视 · NBY',
      );
      expect(
        mergeAttemptContextLabel(
          baseContext: '疯狂动物城2 · 云朵影视 · NBY',
          displayName: '超清',
          selectedFlag: 'NBY',
        ),
        '疯狂动物城2 · 云朵影视 · NBY · 超清',
      );
    });
  });

  group('Error overlay rendering', () {
    testWidgets('PlayerErrorCardForProbe renders parser, source, and plugin owner badges', (tester) async {
      for (final item in [
        (
          PlaybackErrorText.classify(
            _loopbackOpenError,
            hadCandidates: true,
            proxyFailure: const StreamProxyFailure(
              status: 404,
              stage: 'segment',
              redirectedCrossHost: true,
              origin: 'parser',
            ),
          ),
          '解析器问题',
          '解析器未能返回有效播放流',
          '解析器返回的跳转分片不存在（HTTP 404）',
        ),
        (
          PlaybackErrorText.classify(
            _loopbackOpenError,
            hadCandidates: true,
            proxyFailure: const StreamProxyFailure(
              status: 404,
              stage: 'segment',
              origin: 'source',
            ),
          ),
          '源站问题',
          '源站视频流不可用',
          '源站视频分片不存在（HTTP 404）',
        ),
        (
          PlaybackErrorText.classify('该内容没有可播放的地址', hadCandidates: false),
          '插件侧问题',
          '这个源没有返回可播放地址',
          '该内容没有可播放的地址',
        ),
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: PlayerErrorCardForProbe(
                failure: item.$1,
                onRetry: () {},
                onBack: () {},
              ),
            ),
          ),
        );
        final badge = find.byKey(const ValueKey<String>('playback-owner-badge'));
        expect(badge, findsOneWidget);
        expect(find.descendant(of: badge, matching: find.text(item.$2)), findsOneWidget);
        expect(find.text(item.$3), findsOneWidget);
        expect(find.textContaining(item.$4), findsOneWidget);
        expect(find.textContaining('127.0.0.1'), findsNothing);
        expect(find.textContaining('内置代理'), findsNothing);

        final headlineY = tester.getTopLeft(find.text(item.$3)).dy;
        final badgeY = tester.getTopLeft(badge).dy;
        final bodyY = tester.getTopLeft(find.textContaining(item.$4)).dy;
        expect(badgeY, greaterThan(headlineY));
        expect(bodyY, greaterThan(badgeY));
      }
    });
  });
}

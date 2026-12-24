import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/app_log.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/player/playback_attempt_status.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/widgets/detail_raw_meta.dart';
import 'package:sourin_spike/ui/widgets/line_quality_builder.dart';
import 'package:sourin_spike/ui/widgets/plugin_speedtest.dart';

class _RealHttpOverrides extends HttpOverrides {}

Future<void> _advance(WidgetTester tester) async {
  for (var i = 0; i < 15; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  group('1. 详情页「播放源」与「播放线路」重叠防重', () {
    final previousTransport = SourinCore.debugCallAsyncTransport;

    setUp(() {
      LineQualityBuilder.debugProbeRunner = null;
      LineQualityBuilder.debugClearCache();
      UiPrefs.debugResetForTest();
    });

    tearDown(() {
      SourinCore.debugCallAsyncTransport = previousTransport;
      LineQualityBuilder.debugProbeRunner = null;
      LineQualityBuilder.debugClearCache();
      UiPrefs.debugResetForTest();
    });

    Future<void> mountDetail(WidgetTester tester, String provider) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(900, 900);
      addTearDown(tester.view.reset);
      final theme = AppTheme.themeFor(Brightness.light);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: Scaffold(
            body: DetailPage(
              key: ValueKey('detail-dedup:$provider'),
              provider: provider,
              id: 'work-dedup',
              embedded: true,
              compactHeader: true,
            ),
          ),
        ),
      );
      await _advance(tester);
    }

    testWidgets('多源且 _episodes.flag 与 _sourceNodes.code 完全一致时，只画「播放源」隐藏「播放线路」', (tester) async {
      const provider = 'dedup-same-flags';
      final allEpisodes = <Map<String, dynamic>>[
        {'id': 'ep-a-1', 'title': '第1集', 'flag': 'src-a'},
        {'id': 'ep-a-2', 'title': '第2集', 'flag': 'src-a'},
        {'id': 'ep-b-1', 'title': '第1集', 'flag': 'src-b'},
        {'id': 'ep-b-2', 'title': '第2集', 'flag': 'src-b'},
      ];
      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'get_detail':
            return {
              'id': '$provider:work-dedup',
              'title': '测试重名多源',
              'sources': [
                {'code': 'src-a', 'title': '线路甲', 'count': 2},
                {'code': 'src-b', 'title': '线路乙', 'count': 2},
              ],
              'episodes': allEpisodes,
            };
          case 'get_episodes':
            // 后端把全部多源 flag 的剧集都返了回来（典型重叠场景）
            return allEpisodes;
          case 'get_progress':
            return null;
          case 'list_favorites':
          case 'list_providers':
            return <Object>[];
          default:
            return null;
        }
      };

      await mountDetail(tester, provider);
      expect(find.text('播放源'), findsOneWidget);
      expect(
        find.text('播放线路'),
        findsNothing,
        reason: '_episodes 的非空 flag 集合是 _sourceNodes.code 的子集，第二行「播放线路」必须隐藏',
      );
      expect(find.byType(DetailSourcePicker), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await _advance(tester);
    });

    testWidgets('多源下存在独立于 sources[].code 的二层子线路 flag 时，两行正常保留', (tester) async {
      const provider = 'dedup-nested-subflags';
      final subLineEpisodes = <Map<String, dynamic>>[
        {'id': 'ep-sub1-1', 'title': '第1集', 'flag': 'sub-cdn-1'},
        {'id': 'ep-sub1-2', 'title': '第2集', 'flag': 'sub-cdn-1'},
        {'id': 'ep-sub2-1', 'title': '第1集', 'flag': 'sub-cdn-2'},
        {'id': 'ep-sub2-2', 'title': '第2集', 'flag': 'sub-cdn-2'},
      ];
      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'get_detail':
            return {
              'id': '$provider:work-dedup',
              'title': '测试双层线路',
              'sources': [
                {'code': 'src-a', 'title': '站点源A', 'count': 4},
                {'code': 'src-b', 'title': '站点源B', 'count': 4},
              ],
              'episodes': subLineEpisodes,
            };
          case 'get_episodes':
            return subLineEpisodes;
          case 'get_progress':
            return null;
          case 'list_favorites':
          case 'list_providers':
            return <Object>[];
          default:
            return null;
        }
      };

      await mountDetail(tester, provider);
      expect(find.text('播放源'), findsOneWidget);
      expect(
        find.text('播放线路'),
        findsOneWidget,
        reason: 'sub-cdn-1/sub-cdn-2 独立于 sources[].code，第二行「播放线路」不得被误隐藏',
      );
      expect(find.byType(DetailSourcePicker), findsNWidgets(2));
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await _advance(tester);
    });
  });

  group('2. 续播关键帧前向容差与防伪进度边界', () {
    Duration sec(int n) => Duration(seconds: n);

    PlaybackAttemptStatus startResume(Duration target) {
      final a = PlaybackAttemptStatus()
        ..begin(
          phase: PlaybackAttemptPhase.firstFrame,
          now: Duration.zero,
          contextLabel: '作品 · 第1集',
        );
      final token = a.token;
      a.firstFrame(token, sec(1));
      final seek = a.beginResumeSeek(token, sec(2), originalTarget: target);
      expect(seek, isNotNull);
      expect(a.prepareResumeSeek(token, seek, target, sec(3)), isTrue);
      expect(a.completeResumeSeek(token, seek), isTrue);
      return a;
    }

    test('target=12s 时落到 8s/10s（>= floor=6s）并推进 1 秒即可撤除遮罩并确认位置', () {
      for (final landed in [8, 10]) {
        final a = startResume(sec(12));
        final token = a.token;
        // post-command baseline
        a.observePosition(token, sec(landed), sec(4), playing: true);
        expect(a.waitingForResume, isTrue);
        a.observePosition(
          token,
          Duration(seconds: landed, milliseconds: 500),
          sec(5),
          playing: true,
        );
        expect(a.waitingForResume, isTrue);
        a.observePosition(token, sec(landed + 1), sec(6), playing: true);
        expect(a.waitingForResume, isFalse);
        expect(a.phase, PlaybackAttemptPhase.playing);
        expect(a.resumePositionUnconfirmed, isFalse);
      }
    });

    test('target=12s 时落到 4s（< floor=6s）：仅推进 1s 维持遮罩，满 2s 撤罩但保护历史进度不覆写', () {
      final a = startResume(sec(12));
      final token = a.token;
      a.observePosition(token, sec(4), sec(4), playing: true);
      a.observePosition(token, sec(5), sec(5), playing: true);
      expect(a.waitingForResume, isTrue);
      expect(a.resumePositionUnconfirmed, isTrue);

      // 重复样本既不累加也不清零
      a.observePosition(token, sec(5), sec(6), playing: true);
      expect(a.waitingForResume, isTrue);

      // 连续正常播放满 2s -> 撤除遮罩并进入 playing，但保持 resumePositionUnconfirmed == true
      a.observePosition(token, sec(6), sec(7), playing: true);
      expect(a.waitingForResume, isFalse);
      expect(a.phase, PlaybackAttemptPhase.playing);
      expect(a.resumePositionUnconfirmed, isTrue);

      // 仍早于原目标 12s 继续播放时，历史保护必须保持，防止 7s..11s 覆写 12s
      for (var s = 7; s <= 11; s++) {
        a.observePosition(token, sec(s), sec(s + 1), playing: true);
      }
      expect(a.resumePositionUnconfirmed, isTrue);

      // 推进到达并越过原目标 12s 满 1s 后，历史保护解除
      a.observePosition(token, sec(12), sec(13), playing: true);
      expect(a.resumePositionUnconfirmed, isTrue);
      a.observePosition(token, sec(13), sec(14), playing: true);
      expect(a.resumePositionUnconfirmed, isFalse);
    });

    test(
      'target=42s：目标容差内 1s 撤罩且确认位置；早期落点 1s 抖动仍维持遮罩，已出首帧连续播满 2s 撤罩并保持历史保护',
      () {
        // ③ 目标容差内（floor=32s）推进 1s 即撤罩且确认位置
        final okAttempt = startResume(sec(42));
        okAttempt.observePosition(okAttempt.token, sec(34), sec(4), playing: true);
        okAttempt.observePosition(okAttempt.token, sec(35), sec(5), playing: true);
        expect(okAttempt.waitingForResume, isFalse);
        expect(okAttempt.phase, PlaybackAttemptPhase.playing);
        expect(okAttempt.resumePositionUnconfirmed, isFalse);

        // ① 早期落点仅 1s 短暂推进或中间回跳/大跳变 -> 仍维持遮罩
        final jitterAttempt = startResume(sec(42));
        jitterAttempt.observePosition(jitterAttempt.token, sec(0), sec(4), playing: true);
        jitterAttempt.observePosition(jitterAttempt.token, sec(1), sec(5), playing: true);
        expect(jitterAttempt.waitingForResume, isTrue);
        expect(jitterAttempt.resumePositionUnconfirmed, isTrue);
        // 回跳清零计数
        jitterAttempt.observePosition(jitterAttempt.token, sec(0), sec(6), playing: true);
        jitterAttempt.observePosition(jitterAttempt.token, sec(1), sec(7), playing: true);
        expect(jitterAttempt.waitingForResume, isTrue);
        expect(jitterAttempt.resumePositionUnconfirmed, isTrue);

        // 缓冲期间即使位置推进也不应触发早期撤罩
        final bufferingAttempt = startResume(sec(42));
        bufferingAttempt.buffering(bufferingAttempt.token, true, sec(4));
        bufferingAttempt.observePosition(bufferingAttempt.token, sec(0), sec(5), playing: true);
        bufferingAttempt.observePosition(bufferingAttempt.token, sec(1), sec(6), playing: true);
        bufferingAttempt.observePosition(bufferingAttempt.token, sec(2), sec(7), playing: true);
        expect(bufferingAttempt.waitingForResume, isTrue);
        expect(bufferingAttempt.resumePositionUnconfirmed, isTrue);

        // ② 已出首帧未缓冲、从 0s 连续播放满 2s -> 撤除遮罩进入 playing，但保持历史记录保护直至超过 42s 或用户主动 seek
        final headAttempt = startResume(sec(42));
        headAttempt.observePosition(headAttempt.token, sec(0), sec(4), playing: true);
        headAttempt.observePosition(headAttempt.token, sec(1), sec(5), playing: true);
        expect(headAttempt.waitingForResume, isTrue);
        headAttempt.observePosition(headAttempt.token, sec(2), sec(6), playing: true);
        expect(headAttempt.waitingForResume, isFalse);
        expect(headAttempt.phase, PlaybackAttemptPhase.playing);
        expect(headAttempt.resumePositionUnconfirmed, isTrue);
        for (var n = 3; n < 12; n++) {
          headAttempt.observePosition(headAttempt.token, sec(n), sec(n + 4), playing: true);
          expect(headAttempt.waitingForResume, isFalse);
          expect(headAttempt.phase, PlaybackAttemptPhase.playing);
          expect(headAttempt.resumePositionUnconfirmed, isTrue);
        }
        // 用户主动 seek 后接管位置所有权，解除历史保护
        headAttempt.beginUserSeek(headAttempt.token);
        expect(headAttempt.resumePositionUnconfirmed, isFalse);
      },
    );
  });

  group('3. 源测速适配独立 JS 插件、直链 MP4、相对路径与加密 HLS', () {
    final previousTransport = SourinCore.debugCallAsyncTransport;

    tearDown(() {
      SourinCore.debugCallAsyncTransport = previousTransport;
    });

    test('_Playlist.parse 用 baseUrl 补全相对路径并保持绝对路径不变', () {
      const masterText = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1920x1080
sub/index.m3u8
''';
      final master = PluginSpeedTestRunner.debugParsePlaylistForTest(
        masterText,
        baseUrl: 'https://cdn.example.invalid/vod/123/master.m3u8',
      );
      expect(master.variants, ['https://cdn.example.invalid/vod/123/sub/index.m3u8']);
      expect(master.maxHeight, 1080);

      const mediaText = '''
#EXTM3U
#EXT-X-KEY:METHOD=AES-128,URI="enc.key"
#EXTINF:4.0,
seg001.ts
#EXTINF:4.0,
/abs/seg002.ts
#EXTINF:4.0,
http://127.0.0.1:9999/p/token/seg003.ts
''';
      final media = PluginSpeedTestRunner.debugParsePlaylistForTest(
        mediaText,
        baseUrl: 'https://cdn.example.invalid/vod/123/sub/index.m3u8',
      );
      expect(media.encrypted, isTrue);
      expect(media.segments, [
        'https://cdn.example.invalid/vod/123/sub/seg001.ts',
        'https://cdn.example.invalid/abs/seg002.ts',
        'http://127.0.0.1:9999/p/token/seg003.ts',
      ]);
    });

    test('本地回环真实 HTTP：支持直链 MP4、无 kind 但返回 video/mp4 的直链、相对路径+AES-128 加密 HLS 与独立 JS 插件 getDetail->resolveStream', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final chunk256k = Uint8List(256 * 1024)..fillRange(0, 256 * 1024, 0x5A);
        final seg512k = Uint8List(512 * 1024)..fillRange(0, 512 * 1024, 0x3C);

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        server.listen((req) async {
          final path = req.uri.path;
          if (path == '/video.mp4' || path == '/untyped-stream') {
            req.response.statusCode = 200;
            req.response.headers.contentType = path == '/video.mp4'
                ? ContentType('video', 'mp4')
                : ContentType('application', 'octet-stream');
            // 输出 3 MiB（> 1 MiB 预热），每个块间隔 2ms 保证计时窗口 ms > 0
            for (var i = 0; i < 12; i++) {
              req.response.add(chunk256k);
              await req.response.flush();
              await Future<void>.delayed(const Duration(milliseconds: 2));
            }
            await req.response.close();
            return;
          }
          if (path == '/hls/master.m3u8' || path == '/hls/octet-master.m3u8') {
            req.response.statusCode = 200;
            req.response.headers.contentType = path == '/hls/octet-master.m3u8'
                ? ContentType('application', 'octet-stream')
                : ContentType('application', 'vnd.apple.mpegurl');
            req.response.write(
              '#EXTM3U\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1920x1080\n'
              'nested/media.m3u8\n',
            );
            await req.response.close();
            return;
          }
          if (path == '/hls/nested/media.m3u8') {
            req.response.statusCode = 200;
            req.response.headers.contentType =
                ContentType('application', 'vnd.apple.mpegurl');
            final buf = StringBuffer()
              ..writeln('#EXTM3U')
              ..writeln('#EXT-X-TARGETDURATION:4')
              ..writeln('#EXT-X-KEY:METHOD=AES-128,URI="key.bin"');
            for (var i = 1; i <= 6; i++) {
              buf.writeln('#EXTINF:4.0,');
              buf.writeln('seg-$i.ts');
            }
            buf.writeln('#EXT-X-ENDLIST');
            req.response.write(buf.toString());
            await req.response.close();
            return;
          }
          if (path.startsWith('/hls/nested/seg-')) {
            req.response.statusCode = 200;
            req.response.headers.contentType =
                ContentType('application', 'octet-stream');
            req.response.add(seg512k);
            await Future<void>.delayed(const Duration(milliseconds: 5));
            await req.response.close();
            return;
          }
          req.response.statusCode = 404;
          await req.response.close();
        });

        final base = 'http://127.0.0.1:${server.port}';

        // 1) 直链 kind == 'mp4'
        final mp4Run = await PluginSpeedTestRunner.debugMeasureCandidateForTest(
          StreamCandidate(url: '$base/video.mp4', kind: 'mp4'),
          title: '直链MP4测试',
        );
        expect(mp4Run.ok, isTrue, reason: 'mp4Run error: ${mp4Run.error}');
        expect(mp4Run.mbPerSec, greaterThan(0));
        expect(mp4Run.bytes, greaterThan(0));

        // 2) 未标 kind='mp4' 但响应头是 application/octet-stream → 平滑降级直链计速
        final fallbackRun =
            await PluginSpeedTestRunner.debugMeasureCandidateForTest(
          StreamCandidate(url: '$base/untyped-stream', kind: 'hls'),
          title: '未知类型直链测试',
        );
        expect(fallbackRun.ok, isTrue, reason: 'fallbackRun error: ${fallbackRun.error}');
        expect(fallbackRun.mbPerSec, greaterThan(0));

        // 3) 相对路径 + AES-128 加密 HLS → 正常下钻与下载密文分片计速
        final hlsRun = await PluginSpeedTestRunner.debugMeasureCandidateForTest(
          StreamCandidate(url: '$base/hls/master.m3u8', kind: 'hls'),
          title: '加密HLS测试',
        );
        expect(hlsRun.ok, isTrue, reason: 'hlsRun error: ${hlsRun.error}');
        expect(hlsRun.mbPerSec, greaterThan(0));
        expect(hlsRun.maxHeight, 1080);
        expect(hlsRun.segments, greaterThanOrEqualTo(3));

        // 3b) Content-Type 为 application/octet-stream 但正文是合法 #EXTM3U → 仍按 HLS 正常下钻计速
        final octetHlsRun =
            await PluginSpeedTestRunner.debugMeasureCandidateForTest(
          StreamCandidate(url: '$base/hls/octet-master.m3u8', kind: 'hls'),
          title: 'octet-stream HLS 测试',
        );
        expect(
          octetHlsRun.ok,
          isTrue,
          reason: 'octetHlsRun error: ${octetHlsRun.error}',
        );
        expect(octetHlsRun.maxHeight, 1080);
        expect(octetHlsRun.segments, greaterThanOrEqualTo(3));

        // 4) 端到端 PluginSpeedTestRunner.run：独立 JS 插件必须先经 get_detail 取首集 episodeId + flag 才解析成功
        final seenCalls = <String>[];
        String? receivedEpisodeId;
        String? receivedFlag;
        SourinCore.debugCallAsyncTransport = (command, args) async {
          seenCalls.add(command);
          switch (command) {
            case 'get_categories':
              return [
                {'id': 'cat-1', 'name': '电影'},
              ];
            case 'get_list':
              return {
                'items': [
                  {
                    'id': 'js-plugin:work-42',
                    'provider': 'js-plugin',
                    'title': '独立JS插件测试片',
                    'note': '1080P',
                  },
                ],
                'has_more': false,
              };
            case 'get_detail':
              return {
                'id': 'js-plugin:work-42',
                'title': '独立JS插件测试片',
                'sources': [
                  {'code': 'line-main', 'title': '主线', 'count': 1},
                ],
                'episodes': [
                  {
                    'id': 'ep-js-001',
                    'title': '第1集',
                    'flag': 'line-main',
                    'index': 1,
                  },
                ],
              };
            case 'resolve_stream':
              final req = args?['req'] as Map?;
              if (req == null || req['episode_id'] != 'ep-js-001') {
                throw SourinCoreException('not_found: need episode_id', 'not_found');
              }
              receivedEpisodeId = req['episode_id']?.toString();
              receivedFlag = req['flag']?.toString();
              return [
                {
                  'url': '$base/hls/master.m3u8',
                  'kind': 'hls',
                  'quality': '1080P',
                },
              ];
            default:
              return null;
          }
        };

        final fullRun = await PluginSpeedTestRunner.run('js-plugin');
        expect(fullRun.ok, isTrue, reason: 'fullRun error: ${fullRun.error}');
        expect(seenCalls, containsAllInOrder(['get_categories', 'get_list', 'get_detail', 'resolve_stream']));
        expect(receivedEpisodeId, 'ep-js-001');
        expect(receivedFlag, 'line-main');
        expect(fullRun.mbPerSec, greaterThan(0));
      }, _RealHttpOverrides());
    });
  });

  group('4. AppLog 跨天落盘文件名轮转', () {
    late Directory tempDir;
    String? previousDirOverride;

    setUp(() async {
      previousDirOverride = AppLog.debugLogDirOverride;
      tempDir = await Directory.systemTemp.createTemp('sourin-applog-rollover-');
      AppLog.debugClear();
      AppLog.debugLogDirOverride = tempDir.path;
      AppLog.debugSetEnabled(true);
    });

    tearDown(() async {
      await AppLog.debugFlushNow();
      AppLog.debugClear();
      AppLog.debugLogDirOverride = previousDirOverride;
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('前一天冲盘清空 _bufOldest 后，第二天日志仍切换到新日期文件', () async {
      var clock = DateTime(2026, 12, 21, 23, 59, 58);
      AppLog.debugNowOverride = () => clock;

      AppLog.write('DAY1', 'yesterday-line-1');
      await AppLog.debugFlushNow();

      // 此时前一天已完全冲盘，_bufOldest 已置为 null，但 _file 仍缓存昨天句柄
      clock = DateTime(2026, 12, 22, 0, 0, 5);
      AppLog.write('DAY2', 'today-line-1');
      await AppLog.debugFlushNow();

      final day1File = File('${tempDir.path}${Platform.pathSeparator}sourin-2026-12-21.log');
      final day2File = File('${tempDir.path}${Platform.pathSeparator}sourin-2026-12-22.log');

      expect(await day1File.exists(), isTrue);
      expect(await day2File.exists(), isTrue, reason: '跨天后必须切到新日期日志文件');

      final day1Text = await day1File.readAsString();
      final day2Text = await day2File.readAsString();

      expect(day1Text, contains('yesterday-line-1'));
      expect(day1Text, isNot(contains('today-line-1')));
      expect(day2Text, contains('today-line-1'));
      expect(day2Text, isNot(contains('yesterday-line-1')));
    });

    test('未冲盘直接跨天时，旧缓冲写进昨天文件，新日志写进今天文件', () async {
      var clock = DateTime(2026, 12, 21, 23, 59, 59);
      AppLog.debugNowOverride = () => clock;

      AppLog.write('DAY1', 'pending-yesterday');
      // 不手动 flush，直接推进时钟跨天
      clock = DateTime(2026, 12, 22, 0, 0, 1);
      AppLog.write('DAY2', 'fresh-today');
      await AppLog.debugFlushNow();

      final day1File = File('${tempDir.path}${Platform.pathSeparator}sourin-2026-12-21.log');
      final day2File = File('${tempDir.path}${Platform.pathSeparator}sourin-2026-12-22.log');

      expect(await day1File.exists(), isTrue);
      expect(await day2File.exists(), isTrue);

      final day1Text = await day1File.readAsString();
      final day2Text = await day2File.readAsString();

      expect(day1Text, contains('pending-yesterday'));
      expect(day1Text, isNot(contains('fresh-today')));
      expect(day2Text, contains('fresh-today'));
      expect(day2Text, isNot(contains('pending-yesterday')));
    });
  });

  group('5. 单集/无集号电影跨源换源匹配与多集防串集', () {
    final previousTransport = SourinCore.debugCallAsyncTransport;
    final previousResolveFetcher = SourinApi.debugResolveStreamFetcher;
    final previousSkipMarkerFetcher = SourinApi.debugSkipMarkerFetcher;
    final previousCacheTransport = PlaybackDiskCache.debugTransport;

    setUp(() {
      RemoteBridge.instance.stop();
      UiPrefs.debugResetForTest();
      debugPlayerSkipOpenForProbe = true;
      PlaybackDiskCache.debugTransport = (_, _) async => null;
      SourinApi.debugSkipMarkerFetcher = (_, _) async => null;
    });

    tearDown(() {
      RemoteBridge.instance.stop();
      debugPlayerSkipOpenForProbe = false;
      PlaybackDiskCache.debugTransport = previousCacheTransport;
      SourinApi.debugSkipMarkerFetcher = previousSkipMarkerFetcher;
      SourinApi.debugResolveStreamFetcher = previousResolveFetcher;
      SourinCore.debugCallAsyncTransport = previousTransport;
      UiPrefs.debugResetForTest();
    });

    Future<MediaSession> mountPlayer(
      WidgetTester tester, {
      required String title,
      required List<Episode> episodes,
      int episodeIndex = 0,
    }) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: PlayerPage(
            provider: 'origin-src',
            id: 'movie-1',
            title: title,
            episodeId: episodes[episodeIndex].id,
            episodeTitle: episodes[episodeIndex].title,
            episodeIndex: episodeIndex,
            episodes: episodes,
            sourceCode: episodes[episodeIndex].flag,
          ),
        ),
      );
      await tester.pump();
      return tester.state(find.byType(PlayerPage)) as MediaSession;
    }

    Future<void> unmountPlayer(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
    }

    testWidgets(
      '单集电影（标题如「蓝光」）跨源换源且 episodeIndex=1 时，单条目与多无集号版本（跳过预告片）均可成功切换',
      (tester) async {
        final requests = <PlayRequest>[];
        SourinCore.debugCallAsyncTransport = (command, args) async {
          if (command == 'get_progress') return null;
          return null;
        };
        SourinApi.debugResolveStreamFetcher = (_, _, {PlayRequest? req}) async {
          if (req != null) requests.add(req);
          return const [
            StreamCandidate(
              url: 'https://media.example.invalid/movie.m3u8',
              kind: 'hls',
            ),
          ];
        };

        try {
          final session = await mountPlayer(
            tester,
            title: '测试电影',
            episodes: const [
              Episode(id: 'ep-orig-bd', title: '蓝光', flag: 'line-a'),
            ],
          );
          expect(session.currentEpisodeId, 'ep-orig-bd');

          // 1) 新源单条线路只有 1 条不同标题的无集号正片（如「HD中字」），debugPlayerApplySwitchForProbe 传 episodeIndex=1
          expect(
            await debugPlayerApplySwitchForProbe(
              provider: 'alt-src-single',
              id: 'movie-alt-1',
              detail: const MediaDetail(
                id: 'movie-alt-1',
                title: '测试电影 [HD]',
                episodes: [
                  Episode(id: 'ep-alt-hd', title: 'HD中字', flag: 'line-1'),
                ],
              ),
            ),
            isTrue,
          );
          await tester.pump();
          expect(debugPlayerErrorForProbe(), isNull);
          expect(debugPlayerSessionKeyForProbe(), 'alt-src-single:movie-alt-1');
          expect(session.currentEpisodeId, 'ep-alt-hd');
          expect(requests.last.episodeId, 'ep-alt-hd');

          // 2) 新源单条线路下有预告片 + 多个无集号画质版本（优先选首个非预告片版本「1080P」）
          expect(
            await debugPlayerApplySwitchForProbe(
              provider: 'alt-src-multi',
              id: 'movie-alt-2',
              detail: const MediaDetail(
                id: 'movie-alt-2',
                title: '测试电影',
                episodes: [
                  Episode(id: 'ep-trailer', title: '终极预告', flag: 'line-2'),
                  Episode(id: 'ep-1080p', title: '1080P', flag: 'line-2'),
                  Episode(id: 'ep-4k', title: '4K超清', flag: 'line-2'),
                ],
              ),
            ),
            isTrue,
          );
          await tester.pump();
          expect(debugPlayerErrorForProbe(), isNull);
          expect(debugPlayerSessionKeyForProbe(), 'alt-src-multi:movie-alt-2');
          expect(session.currentEpisodeId, 'ep-1080p');
          expect(requests.last.episodeId, 'ep-1080p');
        } finally {
          await unmountPlayer(tester);
        }
      },
    );

    testWidgets(
      '单集电影换源若新源是带集号的多集目录，或原作品是多集剧集找不到对应集，仍严格报 missing_episode 不串集',
      (tester) async {
        final requests = <PlayRequest>[];
        SourinCore.debugCallAsyncTransport = (command, args) async {
          if (command == 'get_progress') return null;
          return null;
        };
        SourinApi.debugResolveStreamFetcher = (_, _, {PlayRequest? req}) async {
          if (req != null) requests.add(req);
          return const [
            StreamCandidate(
              url: 'https://media.example.invalid/series.m3u8',
              kind: 'hls',
            ),
          ];
        };

        try {
          // A) 多集剧集（当前第2集）换到只有第3集的新源 -> 必须严格报 missing_episode，不切走原会话
          final session = await mountPlayer(
            tester,
            title: '多集剧集',
            episodes: const [
              Episode(id: 's-1', title: '第1集', flag: 'line-a'),
              Episode(id: 's-2', title: '第2集', flag: 'line-a'),
            ],
            episodeIndex: 1,
          );
          final before = requests.length;
          await debugPlayerApplySwitchForProbe(
            provider: 'alt-series',
            id: 'series-alt',
            detail: const MediaDetail(
              id: 'series-alt',
              title: '多集剧集',
              episodes: [
                Episode(id: 'alt-3', title: '第3集', flag: 'line-b'),
              ],
            ),
          );
          await tester.pump();
          expect(requests, hasLength(before));
          expect(debugPlayerSessionKeyForProbe(), 'origin-src:movie-1');
          expect(session.currentEpisodeId, 's-2');
          expect(debugPlayerErrorForProbe(), contains('新源没有可对应的剧集'));
        } finally {
          await unmountPlayer(tester);
        }

        // B) 单集无集号电影换到带集号的多集新源 -> 也不得乱选第1集，严格报 missing_episode
        try {
          final movieSession = await mountPlayer(
            tester,
            title: '同名作品',
            episodes: const [
              Episode(id: 'm-bd', title: '蓝光', flag: 'line-a'),
            ],
          );
          final before = requests.length;
          await debugPlayerApplySwitchForProbe(
            provider: 'alt-numbered',
            id: 'numbered-alt',
            detail: const MediaDetail(
              id: 'numbered-alt',
              title: '同名作品',
              episodes: [
                Episode(id: 'n-1', title: '第1集', flag: 'line-n'),
                Episode(id: 'n-2', title: '第2集', flag: 'line-n'),
              ],
            ),
          );
          await tester.pump();
          expect(requests, hasLength(before));
          expect(debugPlayerSessionKeyForProbe(), 'origin-src:movie-1');
          expect(movieSession.currentEpisodeId, 'm-bd');
          expect(debugPlayerErrorForProbe(), contains('新源没有可对应的剧集'));
        } finally {
          await unmountPlayer(tester);
        }
      },
    );

    testWidgets(
      '播放器跨源换源命中 preferredSourceCode 与无缓存时实时探测最高画质（2K）线路而非首条 720P 线路',
      (tester) async {
        final requests = <PlayRequest>[];
        SourinCore.debugCallAsyncTransport = (command, args) async {
          if (command == 'get_progress') return null;
          return null;
        };
        SourinApi.debugResolveStreamFetcher = (_, _, {PlayRequest? req}) async {
          if (req != null) requests.add(req);
          return const [
            StreamCandidate(
              url: 'https://media.example.invalid/stream.m3u8',
              kind: 'hls',
            ),
          ];
        };
        LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) async {
          return {
            if (lines.containsKey('line-720'))
              'line-720': (height: 720, declared: false, latencyMs: 30, failed: false),
            if (lines.containsKey('line-2k'))
              'line-2k': (height: 1440, declared: false, latencyMs: 60, failed: false),
          };
        };

        try {
          final session = await mountPlayer(
            tester,
            title: '多线路换源影片',
            episodes: const [
              Episode(id: 'orig-1', title: '第1集', flag: 'orig-line'),
            ],
          );
          expect(session.currentEpisodeId, 'orig-1');

          const targetDetail = MediaDetail(
            id: 'multi-1',
            title: '多线路换源影片',
            sources: [
              PlaySource(code: 'line-720', title: '普清线', count: 1),
              PlaySource(code: 'line-2k', title: '高码2K', count: 1),
            ],
            episodes: [
              Episode(id: 'ep-720-1', title: '第1集', flag: 'line-720'),
              Episode(id: 'ep-2k-1', title: '第1集', flag: 'line-2k'),
            ],
          );

          // 1) 换源弹窗透传 preferredSourceCode = line-2k -> 直接命中 2K 线路
          expect(
            await debugPlayerApplySwitchForProbe(
              provider: 'alt-pref',
              id: 'multi-1',
              detail: targetDetail,
              preferredSourceCode: 'line-2k',
            ),
            isTrue,
          );
          await tester.pump();
          expect(debugPlayerErrorForProbe(), isNull);
          expect(session.currentEpisodeId, 'ep-2k-1');
          expect(requests.last.episodeId, 'ep-2k-1');
          expect(requests.last.sourceCode, 'line-2k');

          // 2) 未透传 preferredSourceCode 且无缓存时，实时探测两条线路后选中 2K 线路而非首条 720P 线路
          expect(
            await debugPlayerApplySwitchForProbe(
              provider: 'alt-probe',
              id: 'multi-2',
              detail: targetDetail,
            ),
            isTrue,
          );
          await tester.pump();
          expect(debugPlayerErrorForProbe(), isNull);
          expect(session.currentEpisodeId, 'ep-2k-1');
          expect(requests.last.episodeId, 'ep-2k-1');
          expect(requests.last.sourceCode, 'line-2k');
        } finally {
          await unmountPlayer(tester);
        }
      },
    );

    testWidgets(
      'PlayerPage 端到端：续播落到目标前（00:00）但已出首帧播放满 2s 时立刻撤除遮罩并保护原历史不覆写',
      (tester) async {
        final saves = <Map<String, dynamic>>[];
        final seeks = <Duration>[];
        SourinCore.debugCallAsyncTransport = (command, args) async {
          if (command == 'get_progress') return null;
          if (command == 'save_progress' && args != null) {
            saves.add(Map<String, dynamic>.from(args));
          }
          return null;
        };
        SourinApi.debugResolveStreamFetcher = (_, _, {PlayRequest? req}) async =>
            const [
              StreamCandidate(
                url: 'https://media.example.invalid/4k-hls.m3u8',
                kind: 'hls',
              ),
            ];
        addTearDown(() => debugPlayerSetResumeSeekForProbe(null));

        try {
          await mountPlayer(
            tester,
            title: '4K长分片续播测试',
            episodes: const [
              Episode(id: 'ep-4k', title: '蓝光', flag: 'line-4k'),
            ],
          );
          expect(
            debugPlayerSetResumeSeekForProbe((target) async {
              seeks.add(target);
            }),
            isTrue,
          );
          final waitResume = debugPlayerStartResumeWaitForProbe(
            const Duration(seconds: 22),
          );
          await tester.pump();
          expect(find.text('正在恢复播放位置…'), findsOneWidget);

          debugPlayerPushDurationForProbe(const Duration(seconds: 600));
          await tester.pump(const Duration(milliseconds: 260));
          expect(await waitResume, isTrue);
          expect(seeks, [const Duration(seconds: 22)]);

          // 已出首帧且正在播放，但 4K HLS 关键帧对齐落到 00:00
          debugPlayerPushWidthForProbe(3840);
          debugPlayerPushBufferingForProbe(false);
          debugPlayerSetPlayingForProbe(true);
          await tester.pump();
          expect(find.text('正在恢复播放位置…'), findsOneWidget);

          // baseline=0s + 仅推进 1s -> 仍维持遮罩
          debugPlayerPushPositionForProbe(Duration.zero);
          debugPlayerPushPositionForProbe(const Duration(seconds: 1));
          await tester.pump();
          expect(find.text('正在恢复播放位置…'), findsOneWidget);

          // 推进满 2s -> 遮罩立即撤除、进入 playing，但历史进度受保护不覆写 22s
          debugPlayerPushPositionForProbe(const Duration(seconds: 2));
          await tester.pump();
          expect(find.text('正在恢复播放位置…'), findsNothing);
          expect(
            debugPlayerAttemptSnapshotForProbe()!.phase,
            PlaybackAttemptPhase.playing,
          );
          for (var s = 3; s <= 12; s++) {
            debugPlayerPushPositionForProbe(Duration(seconds: s));
          }
          await tester.pump();
          await debugPlayerSaveProgressForProbe(
            duration: const Duration(seconds: 600),
          );
          expect(saves, isEmpty, reason: '播到 00:12 仍早于原续播目标 22s，不得覆写原历史进度');

          // 继续正常播放越过原续播目标 22s 满 1s 后，历史保护解除，允许写入新进度
          for (var s = 13; s <= 23; s++) {
            debugPlayerPushPositionForProbe(Duration(seconds: s));
          }
          await tester.pump();
          await debugPlayerSaveProgressForProbe(
            duration: const Duration(seconds: 600),
          );
          expect(saves, isNotEmpty, reason: '越过原续播目标 22s 后应解除保护并恢复保存进度');
          expect(saves.last['position'], 23);
        } finally {
          await unmountPlayer(tester);
        }
      },
    );
  });
}

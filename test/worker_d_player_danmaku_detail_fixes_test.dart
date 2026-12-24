import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' as mui;

import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/live_quality.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart' show AppThemeHost;
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/widgets/danmaku_settings_dialog.dart';

void _claim(WidgetTester tester) {
  while (tester.takeException() != null) {}
}

Widget _host(
  Widget child, {
  Brightness brightness = Brightness.light,
  Size size = const Size(440, 820),
}) {
  final theme = AppTheme.themeFor(brightness);
  return MediaQuery(
    data: MediaQueryData(size: size),
    child: mui.MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      builder: (_, c) => AppThemeHost(data: theme, child: c ?? const SizedBox()),
      home: mui.Scaffold(body: mui.Material(child: child)),
    ),
  );
}

class _ScriptedTransport implements DanmakuTransport {
  _ScriptedTransport(this.handler);

  final Future<DanmakuHttpResponse> Function(Uri uri, String method) handler;
  final List<Uri> calls = <Uri>[];

  @override
  Future<DanmakuHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    calls.add(uri);
    return handler(uri, method);
  }

  @override
  void close() {}
}

void main() {
  setUp(() {
    UiPrefs.debugResetForTest();
    DanmakuConfig.debugSetPublicInstances(null);
    DanmakuConfig.debugResetPublicInstanceMemory();
    WorkCoverCache.debugClear();
    SourinCore.debugCallAsyncTransport = null;
  });

  tearDown(() {
    SourinCore.debugCallAsyncTransport = null;
    WorkCoverCache.debugClear();
    DanmakuConfig.debugSetPublicInstances(null);
    DanmakuConfig.debugResetPublicInstanceMemory();
    UiPrefs.debugResetForTest();
  });

  group('弹幕超时覆盖、Core 异常翻译与公共实例故障转移', () {
    test('CoreDanmakuTransport.send 支持单次请求覆盖 timeoutMs（match 15s / fetchComments 28s）', () async {
      final recordedTimeouts = <String, int>{};
      SourinCore.debugCallAsyncTransport = (command, args) async {
        expect(command, 'global_proxy_text_request');
        final map = args!;
        final url = map['url'] as String;
        final timeoutMs = map['timeoutMs'] as int;
        if (url.contains('/api/v2/match')) {
          recordedTimeouts['match'] = timeoutMs;
          return {
            'statusCode': 200,
            'body': jsonEncode({
              'isMatched': true,
              'matches': [
                {'episodeId': 12345, 'animeTitle': '测试番', 'episodeTitle': '第1话'},
              ],
            }),
            'headers': <String, String>{},
          };
        }
        if (url.contains('/api/v2/comment/12345')) {
          recordedTimeouts['comment'] = timeoutMs;
          return {
            'statusCode': 200,
            'body': jsonEncode({'comments': []}),
            'headers': <String, String>{},
          };
        }
        return {'statusCode': 200, 'body': '{}', 'headers': <String, String>{}};
      };

      final client = ExternalDanmakuClient(
        transport: CoreDanmakuTransport(),
        endpoint: const DanmakuEndpoint(baseUrl: 'https://danmu.example', token: 'secret123'),
      );
      await client.loadFor(fileName: '测试番 第1话', anime: '测试番');

      expect(recordedTimeouts['match'], 15000);
      expect(recordedTimeouts['comment'], 28000);
    });

    test('ExternalDanmakuClient._send 翻译 SourinCoreException 且脱敏 token 不泄漏类名', () async {
      SourinCore.debugCallAsyncTransport = (command, args) async {
        throw SourinCoreException('请求超时: timed out after 15s', 'other');
      };

      final client = ExternalDanmakuClient(
        transport: CoreDanmakuTransport(),
        endpoint: const DanmakuEndpoint(
          baseUrl: 'https://danmu.example',
          token: 'super-secret-token',
        ),
      );

      DanmakuException? caught;
      try {
        await client.fetchComments(9527);
      } on DanmakuException catch (e) {
        caught = e;
      }

      expect(caught, isNotNull);
      expect(caught!.failureKind, DanmakuFailureKind.timeout);
      expect(caught.message, isNot(contains('SourinCoreException')));
      expect(caught.uri, isNot(contains('super-secret-token')));
      expect(caught.uri, contains('/***/api/v2/comment/9527'));
    });

    test('DanmakuProbeReport.fromError 友好识别 SourinCoreException 超时与 DNS 错误', () {
      final timeoutReport = DanmakuProbeReport.fromError(
        SourinCoreException('超时', 'other'),
        url: 'https://danmu-api-delta.vercel.app',
      );
      expect(timeoutReport.failure, DanmakuProbeFailure.connectionTimeout);
      expect(timeoutReport.detail, isNot(contains('SourinCoreException')));

      final dnsReport = DanmakuProbeReport.fromError(
        SourinCoreException('dns error: failed to lookup address information', 'network'),
        url: 'https://danmu-api-delta.vercel.app',
      );
      expect(dnsReport.failure, DanmakuProbeFailure.dnsFailed);
      expect(dnsReport.detail, isNot(contains('SourinCoreException')));
    });

    test('内置公共实例 delta 超时自动切换到 kappa 并进程内短时记忆可用实例', () async {
      final transport = _ScriptedTransport((uri, method) async {
        if (uri.host == 'danmu-api-delta.vercel.app') {
          throw TimeoutException('delta timeout', const Duration(seconds: 15));
        }
        return DanmakuHttpResponse(
          statusCode: 200,
          body: jsonEncode({
            'comments': [
              {'cid': 1, 'p': '1.0,1,16777215,u1', 'm': 'kappa ok'},
            ],
          }),
        );
      });

      final client = ExternalDanmakuClient(transport: transport);
      final first = await client.fetchComments(10001);
      expect(first, hasLength(1));
      expect(first.single.text, 'kappa ok');
      expect(
        transport.calls.map((u) => u.host).toList(),
        ['danmu-api-delta.vercel.app', 'danmu-api-kappa.vercel.app'],
      );

      // 第二次请求应直接优先命记忆中的 kappa，不再先撞 delta。
      transport.calls.clear();
      final second = await client.fetchComments(10002);
      expect(second, hasLength(1));
      expect(
        transport.calls.map((u) => u.host).toList(),
        ['danmu-api-kappa.vercel.app'],
      );
    });

    test('loadFor 自动匹配传 fetchCovers: false 跳过 N+1 bangumi 请求，且 searchEpisodesSmart 首词超时立即短路', () async {
      final searchTransport = _ScriptedTransport((uri, method) async {
        if (uri.path.endsWith('/api/v2/match')) {
          return DanmakuHttpResponse(
            statusCode: 200,
            body: jsonEncode({'isMatched': false, 'matches': []}),
          );
        }
        if (uri.path.endsWith('/api/v2/search/episodes')) {
          return DanmakuHttpResponse(
            statusCode: 200,
            body: jsonEncode({
              'animes': [
                {
                  'animeId': 777,
                  'animeTitle': '进击的巨人',
                  'episodes': [
                    {'episodeId': 77701, 'episodeTitle': '第1话'},
                  ],
                },
              ],
            }),
          );
        }
        if (uri.path.contains('/api/v2/comment/77701')) {
          return DanmakuHttpResponse(
            statusCode: 200,
            body: jsonEncode({
              'comments': [
                {'cid': 1, 'p': '2.0,1,16777215,u1', 'm': 'ok'},
              ],
            }),
          );
        }
        return const DanmakuHttpResponse(statusCode: 200, body: '{}');
      });

      final client = ExternalDanmakuClient(
        transport: searchTransport,
        endpoint: const DanmakuEndpoint(baseUrl: 'https://danmu.example', token: 't'),
      );
      final res = await client.loadFor(
        fileName: '进击的巨人 第1话',
        anime: '进击的巨人 第1话',
      );
      expect(res.comments, hasLength(1));
      expect(
        searchTransport.calls.where((u) => u.path.contains('/api/v2/bangumi/')),
        isEmpty,
        reason: 'loadFor 自动匹配不得触发冗余 N+1 bangumi 封面请求',
      );

      // 首词超时立即短路，不再串行死等后续关键词。
      final timeoutTransport = _ScriptedTransport((uri, method) async {
        throw TimeoutException('slow', const Duration(seconds: 15));
      });
      final timeoutClient = ExternalDanmakuClient(
        transport: timeoutTransport,
        endpoint: const DanmakuEndpoint(baseUrl: 'https://danmu.example', token: 't'),
      );
      await expectLater(
        () => timeoutClient.searchEpisodesSmart('无职转生Ⅲ ～到了异世界就拿出真本事～ 第1话'),
        throwsA(
          isA<DanmakuException>().having(
            (e) => e.failureKind,
            'failureKind',
            DanmakuFailureKind.timeout,
          ),
        ),
      );
      expect(
        timeoutTransport.calls.length,
        1,
        reason: '首个关键词遇到网络/超时错误应立即短路抛错，不继续死等剩余关键词',
      );
    });
  });

  group('WorkCoverCache 多候选保留与 DetailPage 封面回退 / 氛围背景', () {
    test('WorkCoverCache.lookupAll 保留多候选去重（最多 4 个）且不被后来的死链抹掉旧封面', () {
      WorkCoverCache.remember(
        provider: 'douban',
        id: 'd1',
        title: '黑袍纠察队 第四季',
        cover: 'https://img.douban.example/good-poster.jpg',
      );
      WorkCoverCache.remember(
        provider: 'yunduo',
        id: 'y1',
        title: '《黑袍纠察队》：第四季',
        cover: 'https://dead.yunduo.example/broken.jpg',
      );

      final all = WorkCoverCache.lookupAll(
        provider: 'yunduo',
        id: 'y1',
        title: '黑袍纠察队 第四季',
      );
      expect(
        all,
        [
          'https://dead.yunduo.example/broken.jpg',
          'https://img.douban.example/good-poster.jpg',
        ],
      );

      for (var i = 0; i < 10; i++) {
        WorkCoverCache.remember(
          title: '黑袍纠察队 第四季',
          cover: 'https://cdn.example/c$i.jpg',
        );
      }
      final bounded = WorkCoverCache.lookupAll(title: '黑袍纠察队 第四季');
      expect(bounded.length, 4);
      expect(bounded.last, 'https://cdn.example/c6.jpg');
      expect(bounded.first, 'https://cdn.example/c9.jpg');
    });

    testWidgets('DetailPage 主封面失效时自动回退到缓存中的有效本地封面，并同步更新氛围背景', (
      tester,
    ) async {
      final tmp = Directory.systemTemp.createTempSync('sourin_worker_d_cover');
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });
      const pngBase64 =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
      final goodFile = File('${tmp.path}${Platform.pathSeparator}good.png');
      goodFile.writeAsBytesSync(base64Decode(pngBase64));
      final deadFile = '${tmp.path}${Platform.pathSeparator}missing_dead_cover.png';

      WorkCoverCache.remember(
        provider: 'douban',
        id: 'd-good',
        title: '黑袍纠察队',
        cover: goodFile.path,
      );

      final key = GlobalKey<State<DetailPage>>();
      await tester.pumpWidget(
        _host(
          DetailPage(
            key: key,
            provider: 'yunduo',
            id: 'y-dead',
            embedded: true,
          ),
          brightness: Brightness.light,
        ),
      );
      _claim(tester);

      // ignore: avoid_dynamic_calls
      (key.currentState! as dynamic).debugSetDetail(
        MediaDetail(id: 'y-dead', title: '黑袍纠察队', cover: deadFile),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 60)),
      );
      await tester.pump();
      await tester.pump();
      _claim(tester);

      // 坏封面触发 errorBuilder 后，封面卡片与氛围背景应同步切到 goodFile.path。
      expect(find.byKey(ValueKey<String>('ambient:${goodFile.path}')), findsOneWidget);
      expect(find.byKey(ValueKey<String>('cover-slot:${goodFile.path}')), findsOneWidget);

      // 验证浅色模式氛围背景 Opacity 提升至 0.56。
      final backdropFinder = find.byKey(
        const ValueKey<String>('detail-ambient-backdrop'),
      );
      final opacityWidget = tester.widget<Opacity>(
        find.descendant(of: backdropFinder, matching: find.byType(Opacity)).first,
      );
      expect(opacityWidget.opacity, closeTo(0.56, 0.001));
    });
  });

  group('播放页返回按钮去蓝框、直播清晰度统一与选台入口恢复', () {
    test('buildLiveQualityEntries 统一生成可读直播清晰度与线路序号', () {
      final entries = buildLiveQualityEntries([
        const StreamCandidate(
          url: 'https://live.example/a.m3u8',
          format: 'hls',
          label: 'hls-AL（8000kbps）',
        ),
        const StreamCandidate(
          url: 'https://live.example/b.m3u8',
          format: 'hls',
          label: '蓝光8M · 8000kbps',
        ),
        const StreamCandidate(
          url: '',
          format: 'hls',
          label: '无效流',
        ),
      ]);
      expect(entries.map((e) => e.label).toList(), [
        '1080P 原画 · 线路 1',
        '1080P 原画 · 线路 2',
      ]);
    });

    test('player_page 顶栏返回/快捷键按钮显式禁用焦点蓝框且直播更多菜单独立包含「所有直播」', () {
      final src = File('lib/ui/player_page.dart').readAsStringSync();

      // 返回按钮显式传 showFocusBorder: false
      final backIdx = src.indexOf('key: backArrowKey,');
      expect(backIdx, greaterThan(0));
      final backBlock = src.substring(backIdx, backIdx + 220);
      expect(backBlock, contains('showFocusBorder: false'));

      // 快捷键按钮显式传 showFocusBorder: false
      final hintsIdx = src.indexOf("tooltip: '快捷键'");
      expect(hintsIdx, greaterThan(0));
      final hintsBlock = src.substring(hintsIdx - 220, hintsIdx + 40);
      expect(hintsBlock, contains('showFocusBorder: false'));

      // 直播分组不再嵌套在 if (!_isLive) 死代码里
      final moreStart = src.indexOf('List<MoreMenuGroup> _moreMenuGroups(');
      final moreEnd = src.indexOf('String? _trackHint(', moreStart);
      final moreBody = src.substring(moreStart, moreEnd);
      expect(moreBody, contains("MoreMenuGroup('直播', ["));
      expect(moreBody, contains("label: '所有直播'"));
      expect(
        moreBody.indexOf("MoreMenuGroup('直播', ["),
        greaterThan(moreBody.indexOf("MoreMenuGroup('剧集', [")),
      );
    });
  });
}

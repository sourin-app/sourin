import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/app_log.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/danmaku_cache.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/danmaku_info_panel.dart';
import 'package:sourin_spike/ui/widgets/danmaku_overlay.dart';

class _ScriptedDanmakuTransport implements DanmakuTransport {
  _ScriptedDanmakuTransport(this._handler);

  final Future<DanmakuHttpResponse> Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) _handler;

  final List<Uri> requests = <Uri>[];

  @override
  Future<DanmakuHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    requests.add(uri);
    return _handler(method, uri, headers, body);
  }

  @override
  void close() {}
}

DanmakuHttpResponse _jsonResp(Object payload, {int statusCode = 200}) =>
    DanmakuHttpResponse(statusCode: statusCode, body: jsonEncode(payload));

Widget _panelHost(Widget child, {double width = 300}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: AppTheme.themeFor(Brightness.dark),
  home: Scaffold(
    backgroundColor: const Color(0xFF0A0B0D),
    body: Align(
      alignment: Alignment.topRight,
      child: SizedBox(width: width, child: child),
    ),
  ),
);

List<DanmakuComment> _comments(int count, {String prefix = '测试弹幕'}) =>
    List<DanmakuComment>.generate(
      count,
      (i) => DanmakuComment(
        cid: i + 1,
        time: i * 0.25,
        mode: i % 3 == 0 ? DanmakuMode.top : DanmakuMode.scroll,
        color: 0xFFFFFF,
        text: '$prefix-$i',
      ),
    );

void main() {
  group('P0-2 · 弹幕逐帧探针默认关闭与显式开启', () {
    setUp(() {
      UiPrefs.debugResetForTest();
      DanmakuConfig.clearPreview(areaGuide: false);
    });

    tearDown(() {
      debugDanmakuResetProbeStats(enable: false);
      DanmakuConfig.clearPreview(areaGuide: false);
    });

    testWidgets('默认关闭态不执行逐帧统计与采样，调用 reset 后按需开启', (tester) async {
      // 首次进入应为默认关闭状态
      expect(debugDanmakuProbeEnabled, isFalse);

      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final list = _comments(12);
      final tick = ValueNotifier<int>(0);
      addTearDown(tick.dispose);

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: ValueListenableBuilder<int>(
            valueListenable: tick,
            builder: (context, n, _) => SizedBox(
              width: 1280,
              height: 720,
              child: DanmakuOverlay(
                aspect: 16 / 9,
                comments: list,
                position: Duration(milliseconds: n * 120),
                playing: true,
              ),
            ),
          ),
        ),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));

      expect(debugDanmakuLayoutBuilds, greaterThanOrEqualTo(1));
      expect(debugDanmakuPaintedFrames, 0);
      expect(debugDanmakuLastStats, isNull);
      expect(debugDanmakuFrames, isEmpty);

      // 显式调用 debugDanmakuResetProbeStats() 后恢复探针采样
      debugDanmakuResetProbeStats();
      expect(debugDanmakuProbeEnabled, isTrue);

      tick.value++;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(debugDanmakuPaintedFrames, greaterThan(0));
      expect(debugDanmakuLastStats, isNotNull);
      expect(debugDanmakuLastStats!.placed, list.length);
      expect(debugDanmakuFrames, isNotEmpty);

      // 再次显式关闭，不应继续累加帧读数
      debugDanmakuResetProbeStats(enable: false);
      expect(debugDanmakuProbeEnabled, isFalse);
      tick.value++;
      await tester.pump();
      expect(debugDanmakuPaintedFrames, 0);
      expect(debugDanmakuLastStats, isNull);
      expect(debugDanmakuFrames, isEmpty);
    });
  });

  group('P1-2 · 弹幕信息面板文案与 300px 绑定行防截断', () {
    testWidgets('空更新时间文案为「暂未记录」，不暴露内部开发术语', (tester) async {
      await tester.pumpWidget(
        _panelHost(
          const DanmakuInfoPanel(
            initiallyExpanded: true,
            data: DanmakuInfoData(
              source: DanmakuFeedKind.service,
              match: DanmakuPairKind.autoSearch,
              count: 320,
              enabled: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('暂未记录'), findsOneWidget);
      expect(find.textContaining('未记录'), findsOneWidget);
      expect(find.textContaining('宿主'), findsNothing);
      expect(find.textContaining('没提供这个时间'), findsNothing);
    });

    testWidgets('300px 面板内长绑定标题与供弹中徽标并排支持 2 行折行且无溢出', (tester) async {
      const longTitle = '星海旅人远征编年史特别加长副标题第二季完整版';
      const data = DanmakuInfoData(
        source: DanmakuFeedKind.plugin,
        match: DanmakuPairKind.manual,
        count: 1880,
        cid: 99887766,
        enabled: true,
        bindings: <DanmakuBindRouteView>[
          DanmakuBindRouteView(
            route: DanmakuBindRoute.plugin,
            pluginId: 'plugin-ext-1',
            label: '独立弹幕插件',
            workTitle: longTitle,
            episodeNo: 12,
            episodeTitle: '第12集 终点星门开启之夜',
            bindId: 99887766,
            bound: true,
            active: true,
            unbindable: true,
          ),
        ],
      );

      await tester.pumpWidget(
        _panelHost(
          DanmakuInfoPanel(
            initiallyExpanded: true,
            data: data,
            onUnbindRoute: (_) {},
          ),
          width: 300,
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('供弹中'), findsOneWidget);

      const expectedLine = '独立弹幕插件：$longTitle';
      final titleFinder = find.text(expectedLine);
      expect(titleFinder, findsOneWidget);

      final textWidget = tester.widget<Text>(titleFinder);
      expect(textWidget.maxLines, 2);
      expect(textWidget.softWrap, isTrue);
      expect(textWidget.overflow, TextOverflow.ellipsis);

      final rowWidget = tester.widget<Row>(
        find.ancestor(of: titleFinder, matching: find.byType(Row)).first,
      );
      expect(rowWidget.crossAxisAlignment, CrossAxisAlignment.start);

      final titleBox = tester.getSize(titleFinder);
      expect(
        titleBox.height,
        greaterThan(20),
        reason: '长标题在 300px 面板中应折行到第 2 行而非单行截断',
      );
    });
  });

  group('P1-3 · 弹幕自动匹配四类边界防护', () {
    test('季号提取支持 ASCII 罗马数字 / Part / 第N部 / 上下篇且不误伤英文词', () {
      expect(danmakuExtractSeasonNumber('星海旅人 II'), 2);
      expect(danmakuExtractSeasonNumber('星海旅人III'), 3);
      expect(danmakuExtractSeasonNumber('星海旅人 IV (2026)'), 4);
      expect(danmakuExtractSeasonNumber('星海旅人 VI'), 6);
      expect(danmakuExtractSeasonNumber('星海旅人II（2026）'), 2);
      expect(danmakuExtractSeasonNumber('星海旅人 Part 2'), 2);
      expect(danmakuExtractSeasonNumber('星海旅人Part2'), 2);
      expect(danmakuExtractSeasonNumber('星海旅人 Part III'), 3);
      expect(danmakuExtractSeasonNumber('星海旅人 第2部'), 2);
      expect(danmakuExtractSeasonNumber('星海旅人 第二部'), 2);
      expect(danmakuExtractSeasonNumber('星海旅人 下篇'), 2);
      expect(danmakuExtractSeasonNumber('星海旅人 上篇'), 1);

      // 不应误伤常规英文单词或第一季默认无季号
      expect(danmakuExtractSeasonNumber('Apartment Story'), isNull);
      expect(danmakuExtractSeasonNumber('Departure Day'), isNull);
      expect(danmakuExtractSeasonNumber('星海旅人'), isNull);
    });

    test('单边季号拒绝错季匹配，显式第 1 季与无季号放行，同季不同写法匹配', () {
      // 单边季号 > 1 必须拒绝
      expect(danmakuIsTitleRelevant('星海旅人 第二季', '星海旅人'), isFalse);
      expect(danmakuIsTitleRelevant('星海旅人', '星海旅人 第二季'), isFalse);
      expect(danmakuIsTitleRelevant('星海旅人 S02E05', '星海旅人'), isFalse);
      expect(danmakuIsTitleRelevant('星海旅人 II', '星海旅人'), isFalse);
      expect(danmakuIsTitleRelevant('星海旅人 Part 2', '星海旅人'), isFalse);
      expect(danmakuIsTitleRelevant('星海旅人 第2部', '星海旅人'), isFalse);
      expect(danmakuIsTitleRelevant('星海旅人 下篇', '星海旅人'), isFalse);

      // 显式第 1 季与无季号视作同季
      expect(danmakuIsTitleRelevant('星海旅人 第一季', '星海旅人'), isTrue);
      expect(danmakuIsTitleRelevant('星海旅人', '星海旅人 第一季'), isTrue);
      expect(danmakuIsTitleRelevant('星海旅人 S01E05', '星海旅人'), isTrue);
      expect(danmakuIsTitleRelevant('星海旅人 上篇', '星海旅人'), isTrue);

      // 同季不同季号写法应匹配成功
      expect(danmakuIsTitleRelevant('星海旅人 II', '星海旅人 第二季'), isTrue);
      expect(danmakuIsTitleRelevant('星海旅人 Part 2', '星海旅人 S02'), isTrue);
      expect(danmakuIsTitleRelevant('星海旅人 S02E05', '星海旅人 第2部'), isTrue);
    });

    test('OVA / SP / 番外 / 剧场版 / 总集篇 / 预告 / PV 与正片严格隔离', () {
      expect(danmakuDetectSpecialKind('星海旅人 OVA1'), 'ova');
      expect(danmakuDetectSpecialKind('星海旅人 OAD'), 'ova');
      expect(danmakuDetectSpecialKind('星海旅人 剧场版'), 'movie');
      expect(danmakuDetectSpecialKind('星海旅人 总集篇'), 'recap');
      expect(danmakuDetectSpecialKind('星海旅人 番外篇'), 'sp');
      expect(danmakuDetectSpecialKind('SP2 幕后'), 'sp');
      expect(danmakuDetectSpecialKind('先导预告1'), 'preview');
      expect(danmakuDetectSpecialKind('PV2'), 'preview');

      // 避免英文普通单词误判
      expect(danmakuDetectSpecialKind('SPACE Odyssey'), isNull);
      expect(danmakuDetectSpecialKind('NOVA Chronicles'), isNull);
      expect(danmakuDetectSpecialKind('DOWNLOAD Manager'), isNull);

      // 标题级特殊篇隔离
      expect(danmakuIsTitleRelevant('星海旅人', '星海旅人 OVA'), isFalse);
      expect(danmakuIsTitleRelevant('星海旅人', '星海旅人 剧场版'), isFalse);
      expect(danmakuIsTitleRelevant('星海旅人', '星海旅人 总集篇'), isFalse);
      expect(danmakuIsTitleRelevant('星海旅人', '星海旅人 特别篇'), isFalse);
      expect(danmakuIsTitleRelevant('星海旅人 剧场版', '星海旅人 剧场版'), isTrue);

      // 综合筛选：正片不误匹特殊篇，特殊篇可匹配同类特殊篇
      const candidates = <DanmakuMatch>[
        DanmakuMatch(
          episodeId: 2001,
          animeTitle: '星海旅人 OVA',
          episodeTitle: '第1集',
        ),
        DanmakuMatch(
          episodeId: 2002,
          animeTitle: '星海旅人',
          episodeTitle: 'SP1 特别回',
        ),
        DanmakuMatch(
          episodeId: 2003,
          animeTitle: '星海旅人 剧场版',
          episodeTitle: '正片',
        ),
        DanmakuMatch(
          episodeId: 2004,
          animeTitle: '星海旅人',
          episodeTitle: '预告1',
        ),
        DanmakuMatch(
          episodeId: 2010,
          animeTitle: '星海旅人',
          episodeTitle: '第1集 启程',
        ),
      ];

      final mainPicked = danmakuPickVerifiedMatch(
        candidates,
        expectedTitle: '星海旅人',
        expectedEpisode: 1,
        expectedEpisodeTitle: '第1集',
      );
      expect(mainPicked?.episodeId, 2010);

      // 若候选中全是特殊篇，正片必须返回 null
      final mainRejected = danmakuPickVerifiedMatch(
        candidates.sublist(0, 4),
        expectedTitle: '星海旅人',
        expectedEpisode: 1,
        expectedEpisodeTitle: '第1集',
      );
      expect(mainRejected, isNull);

      // 期望看 OVA1 时，可匹配到独立的「星海旅人 OVA / 第1集」而不误选正片
      final ovaPicked = danmakuPickVerifiedMatch(
        candidates,
        expectedTitle: '星海旅人',
        expectedEpisodeTitle: 'OVA1',
      );
      expect(ovaPicked?.episodeId, 2001);

      // 期望第 2 季第 5 集时，即使 fileName 形式为 S02E05 也不误匹第 1 季
      final seasonPicked = danmakuPickVerifiedMatch(
        const <DanmakuMatch>[
          DanmakuMatch(
            episodeId: 3001,
            animeTitle: '星海旅人',
            episodeTitle: '第5集',
          ),
          DanmakuMatch(
            episodeId: 3002,
            animeTitle: '星海旅人 第二季',
            episodeTitle: '第五话',
          ),
        ],
        expectedTitle: '星海旅人 S02E05',
        expectedEpisode: 5,
      );
      expect(seasonPicked?.episodeId, 3002);
    });

    test('支持中文集号解析、后缀剥离与规范文件名构造', () {
      expect(danmakuExtractEpisodeNumber('第三话', allowBareNumber: true), 3);
      expect(danmakuExtractEpisodeNumber('第十二集', allowBareNumber: true), 12);
      expect(danmakuExtractEpisodeNumber('第二十四集', allowBareNumber: true), 24);
      expect(
        danmakuExtractEpisodeNumber('第一百零五话', allowBareNumber: true),
        105,
      );
      expect(
        danmakuExtractEpisodeNumber('星海旅人 第十二集', allowBareNumber: false),
        12,
      );
      expect(danmakuStripEpisodeSuffix('星海旅人 第十二集'), '星海旅人');
      expect(
        danmakuBuildMatchFileName(
          title: '星海旅人',
          episodeTitle: '第十二集',
          episodeIndex: 11,
          episodeCount: 24,
        ),
        '星海旅人 S01E12',
      );
      expect(
        danmakuIsEpisodeMatch(
          const DanmakuMatch(
            episodeId: 12,
            animeTitle: '星海旅人',
            episodeTitle: '第十二话 归途',
          ),
          12,
        ),
        isTrue,
      );
    });

    test('倒序列表、前置预告/偏移列表与首项大结局禁止误推集号', () {
      // 倒序列表
      const reversed = <String>['第12集', '未编号剧集', '第10集'];
      expect(danmakuCanInferEpisodeIndex(reversed, 1), isFalse);
      expect(
        danmakuBuildMatchFileName(
          title: '星海旅人',
          episodeTitle: '未编号剧集',
          episodeIndex: 1,
          episodeCount: reversed.length,
          episodeTitles: reversed,
        ),
        '星海旅人',
      );

      // 前置预告导致索引错位
      const leadingPreview = <String>['先导预告', '启程之日', '星门开启'];
      expect(danmakuCanInferEpisodeIndex(leadingPreview, 1), isFalse);
      expect(
        danmakuBuildMatchFileName(
          title: '星海旅人',
          episodeTitle: '启程之日',
          episodeIndex: 1,
          episodeCount: leadingPreview.length,
          episodeTitles: leadingPreview,
        ),
        '星海旅人',
      );

      // 起始偏移（如列表从第 13 集开始）
      const shifted = <String>['第13集', '无编号集'];
      expect(danmakuCanInferEpisodeIndex(shifted, 1), isFalse);

      // 首项即为「大结局」属于倒序特征
      expect(
        danmakuBuildMatchFileName(
          title: '星海旅人',
          episodeTitle: '大结局',
          episodeIndex: 0,
          episodeCount: 12,
        ),
        '星海旅人',
      );

      // 正常升序且无前置预告时允许安全回退
      const normal = <String>['序章', '旅途'];
      expect(danmakuCanInferEpisodeIndex(normal, 1), isTrue);
      expect(
        danmakuBuildMatchFileName(
          title: '星海旅人',
          episodeTitle: '旅途',
          episodeIndex: 1,
          episodeCount: normal.length,
          episodeTitles: normal,
        ),
        '星海旅人 S01E02',
      );
    });
  });

  group('P1-1 · DMK 诊断日志落盘与脱敏', () {
    setUp(() {
      UiPrefs.debugResetForTest();
      ExternalDanmakuClient.clearCoverCache();
      AppLog.debugClear();
      AppLog.debugSetEnabled(false);
    });

    tearDown(() {
      AppLog.debugClear();
      AppLog.debugSetEnabled(true);
      ExternalDanmakuClient.clearCoverCache();
    });

    test('ExternalDanmakuClient 写入 DMK 日志且不泄露端点 token', () async {
      const secretToken = 'top-secret-token-987654';
      final transport = _ScriptedDanmakuTransport((method, uri, headers, body) async {
        if (uri.path.endsWith('/match')) {
          return _jsonResp(<String, Object?>{
            'isMatched': true,
            'matches': <Map<String, Object?>>[
              <String, Object?>{
                'episodeId': 101,
                'animeTitle': '星海旅人',
                'episodeTitle': '第1集',
              },
            ],
          });
        }
        if (uri.path.endsWith('/search/episodes')) {
          return _jsonResp(
            <String, Object?>{'errorMessage': 'denied'},
            statusCode: 403,
          );
        }
        return _jsonResp(<String, Object?>{'comments': <Object?>[]});
      });

      final client = ExternalDanmakuClient(
        transport: transport,
        endpoint: const DanmakuEndpoint(
          baseUrl: 'https://danmu.example',
          token: secretToken,
        ),
      );
      addTearDown(client.close);

      await expectLater(
        () => client.loadFor(
          fileName: '星海旅人 S02E05',
          anime: '星海旅人 第二季',
          episode: '第5集',
          verifyMatch: true,
        ),
        throwsA(isA<DanmakuException>()),
      );

      final dmkLogs = AppLog.lines.where((l) => l.tag == 'DMK').toList();
      expect(dmkLogs, isNotEmpty);
      final joined = dmkLogs.map((e) => e.text).join('\n');
      expect(joined, contains('season_mismatch(2!=1)'));
      expect(joined, contains('auth_error'));
      expect(joined, isNot(contains(secretToken)));
    });

  });

  group('P1-10 · 封面 LRU/限并发去重缓存', () {
    setUp(() {
      UiPrefs.debugResetForTest();
      ExternalDanmakuClient.clearCoverCache();
    });

    tearDown(() {
      ExternalDanmakuClient.clearCoverCache();
    });

    test('ExternalDanmakuClient 封面按 animeId 去重、并发上限 <=4、跨实例命中缓存且失败不缓存', () async {
      var activeCoverRequests = 0;
      var maxConcurrentCoverRequests = 0;
      var totalCoverRequests = 0;
      var failAnime99 = true;

      final transport = _ScriptedDanmakuTransport((method, uri, headers, body) async {
        if (uri.path.endsWith('/search/episodes')) {
          return _jsonResp(<String, Object?>{
            'animes': <Map<String, Object?>>[
              for (var i = 1; i <= 10; i++)
                <String, Object?>{
                  'animeId': i,
                  'animeTitle': '测试番剧 $i',
                  'episodes': <Map<String, Object?>>[
                    <String, Object?>{
                      'episodeId': i * 100 + 1,
                      'episodeTitle': '第1集',
                    },
                    <String, Object?>{
                      'episodeId': i * 100 + 2,
                      'episodeTitle': '第2集',
                    },
                  ],
                },
              // 故意重复同一个 animeId，验证去重
              <String, Object?>{
                'animeId': 1,
                'animeTitle': '测试番剧 1',
                'episodes': <Map<String, Object?>>[
                  <String, Object?>{'episodeId': 103, 'episodeTitle': '第3集'},
                ],
              },
              // 首次封面请求失败的条目
              <String, Object?>{
                'animeId': 99,
                'animeTitle': '测试番剧 99',
                'episodes': <Map<String, Object?>>[
                  <String, Object?>{'episodeId': 9901, 'episodeTitle': '第1集'},
                ],
              },
            ],
          });
        }
        if (uri.path.contains('/api/v2/bangumi/')) {
          final id = int.parse(uri.pathSegments.last);
          totalCoverRequests++;
          activeCoverRequests++;
          if (activeCoverRequests > maxConcurrentCoverRequests) {
            maxConcurrentCoverRequests = activeCoverRequests;
          }
          await Future<void>.delayed(const Duration(milliseconds: 12));
          activeCoverRequests--;

          if (id == 99 && failAnime99) {
            return _jsonResp(<String, Object?>{'error': 'boom'}, statusCode: 500);
          }
          return _jsonResp(<String, Object?>{
            'bangumi': <String, Object?>{
              'imageUrl': 'https://example.invalid/cover/$id.jpg',
            },
          });
        }
        return _jsonResp(<String, Object?>{});
      });

      const endpoint = DanmakuEndpoint(baseUrl: 'https://danmu.example');
      final client1 = ExternalDanmakuClient(
        transport: transport,
        endpoint: endpoint,
      );
      addTearDown(client1.close);

      final first = await client1.searchEpisodes(anime: '测试番剧');
      expect(first.length, 22);
      // 11 个唯一 animeId（1..10 + 99），绝不对 22 集发 22 次请求
      expect(totalCoverRequests, 11);
      expect(
        maxConcurrentCoverRequests,
        lessThanOrEqualTo(ExternalDanmakuClient.coverFetchConcurrency),
      );
      expect(maxConcurrentCoverRequests, greaterThanOrEqualTo(2));
      expect(first.first.cover, 'https://example.invalid/cover/1.jpg');
      expect(
        first.firstWhere((e) => e.episodeId == 9901).cover,
        '',
        reason: '封面失败不得中断搜索，且返回空串',
      );
      // 失败的 animeId=99 不得进入缓存
      expect(ExternalDanmakuClient.debugCoverCacheLength, 10);

      // 恢复 99 正常返回，使用同端点的新客户端再次搜索：1..10 命中缓存，只补拉 99
      failAnime99 = false;
      totalCoverRequests = 0;
      final client2 = ExternalDanmakuClient(
        transport: transport,
        endpoint: endpoint,
      );
      addTearDown(client2.close);

      final second = await client2.searchEpisodes(anime: '测试番剧');
      expect(totalCoverRequests, 1);
      expect(
        second.firstWhere((e) => e.episodeId == 9901).cover,
        'https://example.invalid/cover/99.jpg',
      );
      expect(ExternalDanmakuClient.debugCoverCacheLength, 11);

      // clearCoverCache 后会重新拉取
      ExternalDanmakuClient.clearCoverCache();
      expect(ExternalDanmakuClient.debugCoverCacheLength, 0);
      totalCoverRequests = 0;
      await client2.searchEpisodes(anime: '测试番剧');
      expect(totalCoverRequests, 11);
    });

    test('searchEpisodesSmart 多关键词合并后按 animeId 统一去重拉取封面', () async {
      final coverHits = <int>[];
      final transport = _ScriptedDanmakuTransport((method, uri, headers, body) async {
        if (uri.path.endsWith('/search/episodes')) {
          return _jsonResp(<String, Object?>{
            'animes': <Map<String, Object?>>[
              <String, Object?>{
                'animeId': 701,
                'animeTitle': '星海旅人 远征篇',
                'episodes': <Map<String, Object?>>[
                  <String, Object?>{'episodeId': 70101, 'episodeTitle': '第1集'},
                  <String, Object?>{'episodeId': 70102, 'episodeTitle': '第2集'},
                ],
              },
            ],
          });
        }
        if (uri.path.contains('/api/v2/bangumi/')) {
          final id = int.parse(uri.pathSegments.last);
          coverHits.add(id);
          return _jsonResp(<String, Object?>{
            'bangumi': <String, Object?>{
              'imageUrl': 'https://example.invalid/smart/$id.jpg',
            },
          });
        }
        return _jsonResp(<String, Object?>{});
      });

      final client = ExternalDanmakuClient(
        transport: transport,
        endpoint: const DanmakuEndpoint(baseUrl: 'https://smart.example'),
      );
      addTearDown(client.close);

      final res = await client.searchEpisodesSmart('星海旅人 远征篇 第1集 启程');
      expect(res.length, 2);
      expect(coverHits, <int>[701]);
      expect(res.every((m) => m.cover == 'https://example.invalid/smart/701.jpg'), isTrue);
    });

    test('ExternalDanmakuClient 封面缓存遵循 512 上限 LRU 淘汰', () async {
      final fetchedIds = <int>[];
      final transport = _ScriptedDanmakuTransport((method, uri, headers, body) async {
        if (uri.path.endsWith('/search/episodes')) {
          final start = int.parse(uri.queryParameters['anime'] ?? '1');
          final end = start == 1 ? 520 : 1;
          return _jsonResp(<String, Object?>{
            'animes': <Map<String, Object?>>[
              for (var id = start; id <= end; id++)
                <String, Object?>{
                  'animeId': id,
                  'animeTitle': '作品 $id',
                  'episodes': <Map<String, Object?>>[
                    <String, Object?>{
                      'episodeId': id * 10,
                      'episodeTitle': '第1集',
                    },
                  ],
                },
            ],
          });
        }
        if (uri.path.contains('/api/v2/bangumi/')) {
          final id = int.parse(uri.pathSegments.last);
          fetchedIds.add(id);
          return _jsonResp(<String, Object?>{
            'bangumi': <String, Object?>{
              'imageUrl': 'https://example.invalid/lru/$id.jpg',
            },
          });
        }
        return _jsonResp(<String, Object?>{});
      });

      final client = ExternalDanmakuClient(
        transport: transport,
        endpoint: const DanmakuEndpoint(baseUrl: 'https://lru.example'),
      );
      addTearDown(client.close);

      await client.searchEpisodes(anime: '1');
      expect(
        ExternalDanmakuClient.debugCoverCacheLength,
        ExternalDanmakuClient.coverCacheMaxEntries,
      );

      // 最早写入的 id=1 已被淘汰，再次查询会重新触发请求
      fetchedIds.clear();
      await client.searchEpisodes(anime: '1000'); // empty range -> no fetch
      expect(fetchedIds, isEmpty);

      final recheckTransport = _ScriptedDanmakuTransport(
        (method, uri, headers, body) async {
          if (uri.path.endsWith('/search/episodes')) {
            return _jsonResp(<String, Object?>{
              'animes': <Map<String, Object?>>[
                <String, Object?>{
                  'animeId': 1,
                  'animeTitle': '作品 1',
                  'episodes': <Map<String, Object?>>[
                    <String, Object?>{'episodeId': 10, 'episodeTitle': '第1集'},
                  ],
                },
                <String, Object?>{
                  'animeId': 520,
                  'animeTitle': '作品 520',
                  'episodes': <Map<String, Object?>>[
                    <String, Object?>{'episodeId': 5200, 'episodeTitle': '第1集'},
                  ],
                },
              ],
            });
          }
          final id = int.parse(uri.pathSegments.last);
          fetchedIds.add(id);
          return _jsonResp(<String, Object?>{
            'bangumi': <String, Object?>{
              'imageUrl': 'https://example.invalid/lru/$id.jpg',
            },
          });
        },
      );
      final client2 = ExternalDanmakuClient(
        transport: recheckTransport,
        endpoint: const DanmakuEndpoint(baseUrl: 'https://lru.example'),
      );
      addTearDown(client2.close);

      await client2.searchEpisodes(anime: 'recheck');
      expect(fetchedIds, <int>[1], reason: 'id=520 仍在缓存，id=1 已被 LRU 淘汰');
    });

  });

  group('P2-2 · DanmakuDiskCache 异步索引与并发写按 savedAt 防倒退', () {
    late Directory tempDir;

    setUp(() async {
      UiPrefs.debugResetForTest();
      DiskCache.debugResetForTest();
      tempDir = await Directory.systemTemp.createTemp(
        'sourin_stage1_dmk_cache_test_',
      );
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

    test('异步索引清理 0 字节坏文件并支持并发初始化与读写', () async {
      final cacheDir = Directory(
        '${tempDir.path}${Platform.pathSeparator}${DanmakuDiskCache.dirName}',
      );
      await cacheDir.create(recursive: true);
      final zeroFile = File(
        '${cacheDir.path}${Platform.pathSeparator}deadbeef.json.gz',
      );
      await zeroFile.writeAsBytes(const <int>[]);
      expect(await zeroFile.exists(), isTrue);

      final keyA = DanmakuDiskCache.pluginKey(
        pluginId: 'plugin-ext-1',
        contentId: 'work-a',
        episodeKey: 'ep1',
      );
      final keyB = DanmakuDiskCache.pluginKey(
        pluginId: 'plugin-ext-1',
        contentId: 'work-b',
        episodeKey: 'ep2',
      );

      // 并发首次读写触发 singleflight 异步初始化
      final results = await Future.wait<Object?>([
        DanmakuDiskCache.instance.read(keyA),
        DanmakuDiskCache.instance.write(
          key: keyA,
          channel: DanmakuCacheChannel.plugin,
          comments: _comments(4, prefix: 'A'),
        ),
        DanmakuDiskCache.instance.write(
          key: keyB,
          channel: DanmakuCacheChannel.plugin,
          comments: _comments(3, prefix: 'B'),
        ),
      ]);

      expect(results[1], isTrue);
      expect(results[2], isTrue);
      expect(await zeroFile.exists(), isFalse, reason: '0 字节坏文件应被异步索引删除');

      DanmakuDiskCache.clearMemory();
      final gotA = await DanmakuDiskCache.instance.read(keyA);
      final gotB = await DanmakuDiskCache.instance.read(keyB);
      expect(gotA?.comments.length, 4);
      expect(gotB?.comments.length, 3);
    });

    test('同 key 并发写串行化且旧 savedAt 绝不覆盖新快照（含冷内存回读磁盘守卫）', () async {
      final key = DanmakuDiskCache.danApiEpisodeKey(
        endpointScope: 'builtin-public',
        episodeId: 778899,
      );
      final t1 = DateTime.fromMillisecondsSinceEpoch(1760000100000);
      final t2 = DateTime.fromMillisecondsSinceEpoch(1760000200000);
      final t3 = DateTime.fromMillisecondsSinceEpoch(1760000300000);

      // 同时并发提交：t2（新，大包走 Isolate）、t1（旧，小包不走 Isolate）、t3（最新）
      // 由于按 key 串行化 + savedAt 守卫，最终必须稳定落在 t3 且不会出现 tmp 残留
      final wNew = DanmakuDiskCache.instance.write(
        key: key,
        channel: DanmakuCacheChannel.danApi,
        comments: _comments(1600, prefix: 't2'),
        sourceDetail: 'snap-t2',
        savedAt: t2,
      );
      final wOld = DanmakuDiskCache.instance.write(
        key: key,
        channel: DanmakuCacheChannel.danApi,
        comments: _comments(2, prefix: 't1'),
        sourceDetail: 'snap-t1',
        savedAt: t1,
      );
      final wNewest = DanmakuDiskCache.instance.write(
        key: key,
        channel: DanmakuCacheChannel.danApi,
        comments: _comments(5, prefix: 't3'),
        sourceDetail: 'snap-t3',
        savedAt: t3,
      );

      final outcomes = await Future.wait<bool>([wNew, wOld, wNewest]);
      expect(outcomes[2], isTrue);

      // 内存中与磁盘重读均必须为 t3
      final memHit = await DanmakuDiskCache.instance.read(key);
      expect(memHit?.sourceDetail, 'snap-t3');
      expect(memHit?.savedAt, t3);

      // 清空内存后再次尝试写入更旧的 t1：必须通过磁盘 savedAtMs 守卫拒绝
      DanmakuDiskCache.clearMemory();
      final staleAfterClear = await DanmakuDiskCache.instance.write(
        key: key,
        channel: DanmakuCacheChannel.danApi,
        comments: _comments(3, prefix: 'stale'),
        sourceDetail: 'snap-stale',
        savedAt: t1,
      );
      expect(staleAfterClear, isFalse);

      DanmakuDiskCache.clearMemory();
      final diskHit = await DanmakuDiskCache.instance.read(key);
      expect(diskHit?.sourceDetail, 'snap-t3');
      expect(diskHit?.savedAt, t3);
      expect(diskHit?.comments.length, 5);

      // 验证缓存目录中无 .tmp. 残留文件
      final cacheDir = Directory(
        '${tempDir.path}${Platform.pathSeparator}${DanmakuDiskCache.dirName}',
      );
      final files = await cacheDir.list().toList();
      expect(
        files.where((e) => e.path.contains('.tmp.')),
        isEmpty,
        reason: '原子替换后不应遗留临时文件',
      );
    });
  });
}

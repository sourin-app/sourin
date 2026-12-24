import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/danmaku_binding_controls.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/widgets/danmaku_overlay.dart';
import 'package:sourin_spike/ui/widgets/danmaku_settings_dialog.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

class _FakeTransport implements DanmakuTransport {
  _FakeTransport(this.responder);

  final DanmakuHttpResponse Function(Uri uri) responder;

  @override
  Future<DanmakuHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    return responder(uri);
  }

  @override
  void close() {}
}

List<DanmakuComment> _buildLargeComments(int count, {double durationSec = 2700}) {
  return List<DanmakuComment>.generate(count, (i) {
    final t = (i / count) * durationSec;
    final mode = i % 25 == 0
        ? DanmakuMode.top
        : (i % 40 == 0 ? DanmakuMode.bottom : DanmakuMode.scroll);
    final color = i % 3 == 0 ? 0xFF4466 : 0xFFFFFF;
    return DanmakuComment(
      cid: i + 1,
      time: t,
      mode: mode,
      color: color,
      text: '弹幕内容_${i % 120}',
    );
  }, growable: false);
}

void main() {
  setUp(() {
    UiPrefs.debugResetForTest();
    DanmakuConfig.clearPreview(areaGuide: false);
    debugDanmakuResetProbeStats();
  });

  tearDown(() {
    DanmakuConfig.clearPreview(areaGuide: false);
  });

  group('Stage D · 万级弹幕后台解析、聚合与窗口化排布', () {
    test('16000 条弹幕 JSON 走后台 Isolate 解析并按时间升序返回', () async {
      const count = 16000;
      final items = List<Map<String, Object>>.generate(count, (i) {
        // 故意倒序构造，验证后台 Isolate 内完成排序
        final t = ((count - 1 - i) * 0.15).toStringAsFixed(2);
        return <String, Object>{
          'cid': i + 1,
          'p': '$t,1,16777215,u$i',
          'm': '测试弹幕_$i',
        };
      }, growable: false);
      final payload = jsonEncode(<String, Object>{'comments': items});
      expect(payload.length, greaterThan(64 * 1024));

      final client = ExternalDanmakuClient(
        appId: 'test-app',
        appSecret: 'test-secret',
        transport: _FakeTransport(
          (_) => DanmakuHttpResponse(statusCode: 200, body: payload),
        ),
      );
      addTearDown(client.close);

      final parsed = await client.fetchComments(10001);
      expect(parsed.length, count);
      for (var i = 1; i < parsed.length; i++) {
        expect(parsed[i].time, greaterThanOrEqualTo(parsed[i - 1].time));
      }
    });

    test('大体积异常 JSON 与业务失败在 Isolate 路径抛出一致的 DanmakuException', () async {
      final badPayload = 'x' * (70 * 1024);
      final clientBad = ExternalDanmakuClient(
        appId: 'test-app',
        appSecret: 'test-secret',
        transport: _FakeTransport(
          (_) => DanmakuHttpResponse(statusCode: 200, body: badPayload),
        ),
      );
      addTearDown(clientBad.close);
      await expectLater(
        () => clientBad.fetchComments(10002),
        throwsA(
          isA<DanmakuException>().having(
            (e) => e.message,
            'message',
            contains('不是 JSON'),
          ),
        ),
      );

      final failPayload = jsonEncode(<String, Object>{
        'success': false,
        'errorCode': 42,
        'errorMessage': 'rate limited',
        'pad': 'a' * (70 * 1024),
      });
      final clientFail = ExternalDanmakuClient(
        appId: 'test-app',
        appSecret: 'test-secret',
        transport: _FakeTransport(
          (_) => DanmakuHttpResponse(statusCode: 200, body: failPayload),
        ),
      );
      addTearDown(clientFail.close);
      await expectLater(
        () => clientFail.fetchComments(10003),
        throwsA(
          isA<DanmakuException>().having((e) => e.errorCode, 'errorCode', 42),
        ),
      );
    });

    test('16000 条多路聚合 mergeAsync 正确去重、保持有序且单路快路径零误删', () async {
      final feedA = List<DanmakuComment>.generate(
        8000,
        (i) => DanmakuComment(cid: i, time: i * 0.2, text: 'A_$i'),
        growable: false,
      );
      final feedB = List<DanmakuComment>.generate(
        8000,
        (i) => DanmakuComment(
          cid: 100000 + i,
          time: i * 0.2,
          // 前 500 条与 feedA 同时间同正文（跨源重复）
          text: i < 500 ? 'A_$i' : 'B_$i',
        ),
        growable: false,
      );

      final agg = await DanmakuAggregator.mergeAsync(<DanmakuFeedInput>[
        DanmakuFeedInput(kind: DanmakuSourceChannel.plugin, comments: feedA),
        DanmakuFeedInput(kind: DanmakuSourceChannel.imported, comments: feedB),
      ]);
      expect(agg.comments.length, 15500);
      expect(agg.deduped, 500);
      for (var i = 1; i < agg.comments.length; i++) {
        expect(
          agg.comments[i].time,
          greaterThanOrEqualTo(agg.comments[i - 1].time),
        );
      }

      // 单路快路径：同源内部重复文案必须全部保留
      final singleWithDup = <DanmakuComment>[
        const DanmakuComment(cid: 1, time: 1.0, text: '哈哈'),
        const DanmakuComment(cid: 2, time: 1.0, text: '哈哈'),
        const DanmakuComment(cid: 3, time: 2.0, text: '前排'),
      ];
      final singleAgg = await DanmakuAggregator.mergeAsync(<DanmakuFeedInput>[
        DanmakuFeedInput(
          kind: DanmakuSourceChannel.imported,
          comments: singleWithDup,
        ),
      ]);
      expect(singleAgg.comments.length, 3);
      expect(singleAgg.deduped, 0);
    });

    test('16000 条弹幕窗口化排布零重叠且显著少于全量排布条数', () {
      final all = _buildLargeComments(16000, durationSec: 2700);
      final sw = Stopwatch()..start();
      final win = DanmakuTrackAllocator.layoutWindow(
        comments: all,
        windowStart: 585.0,
        windowEnd: 645.0,
        canvasWidth: 1280,
        canvasHeight: 720,
        fontSize: 24,
        speed: 160,
        area: 0.5,
      );
      sw.stop();

      expect(win.length, greaterThan(0));
      expect(win.length, lessThan(600));
      expect(sw.elapsedMilliseconds, lessThan(50));

      // 窗口内逐帧检测零相交
      for (var t = 600.0; t <= 630.0; t += 0.2) {
        final boxes = win.boxesAt(t);
        for (var i = 0; i < boxes.length; i++) {
          for (var j = i + 1; j < boxes.length; j++) {
            expect(boxes[i].overlaps(boxes[j]), isFalse);
          }
        }
      }
    });
  });

  group('Stage D · DanmakuOverlay 局部重绘与零缓存清空', () {
    testWidgets('视觉参数变更零轨道重排、零清 TextPainter 缓存，排版参数仅窗口重排', (t) async {
      t.view.physicalSize = const Size(1280, 800);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);

      final all = _buildLargeComments(16000, durationSec: 2700);
      await t.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: SizedBox(
              width: 1280,
              height: 720,
              child: DanmakuOverlay(
                aspect: 16 / 9,
                comments: all,
                position: const Duration(seconds: 600),
                playing: false,
                enabled: true,
              ),
            ),
          ),
        ),
      );
      await t.pump();

      expect(debugDanmakuLayoutBuilds, 1);
      expect(debugDanmakuTextCacheClears, 0);
      expect(debugDanmakuLastStats, isNotNull);
      expect(debugDanmakuLastStats!.placed, lessThan(600));
      final framesBefore = debugDanmakuPaintedFrames;

      // 连续视觉预览变更：透明度、显示区域、类型显隐、彩色过滤
      DanmakuConfig.setVisualPreview(opacity: 0.55);
      await t.pump();
      DanmakuConfig.setVisualPreview(area: 0.35, areaGuide: true);
      await t.pump();
      DanmakuConfig.setShowTop(false);
      await t.pump();
      DanmakuConfig.setColorOnly(true);
      await t.pump();

      expect(
        debugDanmakuLayoutBuilds,
        1,
        reason: '视觉参数变更不得触发轨道重排',
      );
      expect(
        debugDanmakuTextCacheClears,
        0,
        reason: '视觉参数变更不得清空 TextPainter 缓存',
      );
      expect(debugDanmakuPaintedFrames, greaterThan(framesBefore));

      // 排版参数预览变更：仅触发一次窗口重排且不清空 TextPainter 缓存
      DanmakuConfig.setLayoutPreview(fontScale: 1.35);
      await t.pump();
      expect(debugDanmakuLayoutBuilds, 2);
      expect(debugDanmakuTextCacheClears, 0);
    });
  });

  group('Stage D · 弹窗滑块解耦与全量偏好持久化往返', () {
    testWidgets('弹窗拖动透明度滑块期间不逐帧回调宿主，松手一次性提交并写偏好', (t) async {
      t.view.physicalSize = const Size(1280, 900);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);

      final committedOpacity = <double>[];
      await t.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          home: Scaffold(
            body: Stack(
              children: <Widget>[
                DanmakuSettingsDialog(
                  state: const DanmakuSettingsState(
                    enabled: true,
                    appId: '',
                    appSecret: '',
                    fontScale: 1.0,
                    opacity: 1.0,
                    speed: 8.0,
                    area: 0.5,
                  ),
                  onSetEnabled: (_) {},
                  onSetFontScale: (_) {},
                  onSetOpacity: committedOpacity.add,
                  onSetSpeed: (_) {},
                  onSetArea: (_) {},
                  onReload: () {},
                  onClose: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await t.pump();

      // 显示页签第 2 根滑块是透明度（顺序：字号、透明度、速度、显示区域）
      final opacitySlider = find.byType(ui.Slider).at(1);
      final center = t.getCenter(opacitySlider);
      final gesture = await t.startGesture(center);
      await t.pump();
      await gesture.moveBy(const Offset(-40, 0));
      await t.pump();
      await gesture.moveBy(const Offset(-40, 0));
      await t.pump();

      // 拖动中：仅更新局部预览值，不触发宿主 onSetOpacity
      expect(committedOpacity, isEmpty);
      expect(DanmakuConfig.previewOpacity, isNotNull);

      // 松手：一次性提交宿主回调并落入 DanmakuConfig
      await gesture.up();
      await t.pump();
      expect(committedOpacity, hasLength(1));
      expect(DanmakuConfig.opacity, closeTo(committedOpacity.single, 0.02));
      expect(DanmakuConfig.previewOpacity, isNull);
    });

    test('全部弹幕偏好项写入后 flush -> 清空内存 -> 重载完整还原', () async {
      final dir = await Directory.systemTemp.createTemp('danmaku_prefs_roundtrip_');
      addTearDown(() async {
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      await UiPrefs.load(dir.path);

      DanmakuConfig.setEnabled(true);
      DanmakuConfig.setAppId('my-app-id');
      DanmakuConfig.setAppSecret('my-app-secret');
      DanmakuConfig.setFontScale(1.35);
      DanmakuConfig.setOpacity(0.72);
      DanmakuConfig.setSpeed(11.5);
      DanmakuConfig.setArea(0.65);
      DanmakuConfig.setShowScroll(false);
      DanmakuConfig.setShowTop(false);
      DanmakuConfig.setShowBottom(false);
      DanmakuConfig.setBlockWords('剧透\n广告');
      DanmakuConfig.setBlockRegex(true);
      DanmakuConfig.setBlockScroll(true);
      DanmakuConfig.setBlockTop(true);
      DanmakuConfig.setBlockBottom(true);
      DanmakuConfig.setColorOnly(true);
      UiPrefs.setDanmakuEndpoint('https://danmu.example.com/api');
      UiPrefs.setDanmakuToken('secret-token');
      UiPrefs.setDanmakuProxy(mode: 'custom', url: 'http://127.0.0.1:7890');
      UiPrefs.set('danmaku.feeds.enabled', 'sourceNative,danApi');
      setDanmakuPluginFeedAllowed('demo', false);

      await DanmakuConfig.flush();

      // 模拟应用重启：彻底清空内存状态后从磁盘重载
      UiPrefs.debugResetForTest();
      await UiPrefs.load(dir.path);

      expect(DanmakuConfig.enabled, isTrue);
      expect(DanmakuConfig.appId, 'my-app-id');
      expect(DanmakuConfig.appSecret, 'my-app-secret');
      expect(DanmakuConfig.fontScale, closeTo(1.35, 0.01));
      expect(DanmakuConfig.opacity, closeTo(0.72, 0.01));
      expect(DanmakuConfig.speed, closeTo(11.5, 0.01));
      expect(DanmakuConfig.area, closeTo(0.65, 0.01));
      expect(DanmakuConfig.showScroll, isFalse);
      expect(DanmakuConfig.showTop, isFalse);
      expect(DanmakuConfig.showBottom, isFalse);
      expect(DanmakuConfig.blockWords, orderedEquals(<String>['剧透', '广告']));
      expect(DanmakuConfig.blockRegex, isTrue);
      expect(DanmakuConfig.blockScroll, isTrue);
      expect(DanmakuConfig.blockTop, isTrue);
      expect(DanmakuConfig.blockBottom, isTrue);
      expect(DanmakuConfig.colorOnly, isTrue);
      expect(UiPrefs.danmakuEndpoint, 'https://danmu.example.com/api');
      expect(UiPrefs.danmakuToken, 'secret-token');
      expect(UiPrefs.danmakuProxyMode, 'custom');
      expect(UiPrefs.danmakuProxyUrl, 'http://127.0.0.1:7890');
      expect(loadDanmakuGlobalFeedAllowed('sourceNative'), isTrue);
      expect(loadDanmakuGlobalFeedAllowed('danApi'), isTrue);
      expect(loadDanmakuGlobalFeedAllowed('localService'), isFalse);
      expect(loadDanmakuGlobalFeedAllowed('plugin:demo'), isFalse);
    });
  });
}

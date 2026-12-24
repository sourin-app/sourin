// ═══════════════════════════════════════════════════════════════════════
//  阶段 2B：片头片尾弹窗与时间轴精细打磨 + 移动端竖屏/横屏适配专项测试
// ═══════════════════════════════════════════════════════════════════════
//
// 覆盖 4 项核心交付：
//   1. 幽灵箭头尖端对齐 00:00 / 总时长、成对紧凑间距与全宽度零重叠
//   2. 时间轴拖拽悬浮气泡重绘 + 预览拖动/定位加载指示（含超时自动收起与无流阴性对照）
//   3. 手机竖屏（390x844）吸顶预览与时间轴 + 下方独立可滚卡片 + 四标签零截断
//   4. 手机横屏（844x390）左右双栏 + 横向 SafeArea 适配 + 桌面（1280x800）首屏露出自动跳过

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/design/icons/app_icons.dart';
import 'package:sourin_spike/ui/widgets/app_loading.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/skip_marker_dialog.dart';
import 'package:sourin_spike/ui/widgets/skip_timeline.dart';

const _labels = ['片头开始', '片头结束', '片尾开始', '片尾结束'];

Widget _host(
  Widget child, {
  Brightness brightness = Brightness.light,
  EdgeInsets mediaPadding = EdgeInsets.zero,
}) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    theme: theme,
    builder: (context, c) {
      final mq = MediaQuery.of(context);
      return MediaQuery(
        data: mq.copyWith(padding: mediaPadding),
        child: AppThemeHost(data: theme, child: c ?? const SizedBox()),
      );
    },
    home: Scaffold(body: child),
  );
}

Future<void> _guardErrors(
  List<String> sink,
  Future<void> Function() body,
) async {
  final prev = FlutterError.onError;
  FlutterError.onError = (details) {
    sink.add(details.exceptionAsString().split('\n').first);
    prev?.call(details);
  };
  try {
    await body();
  } finally {
    FlutterError.onError = prev;
  }
}

Future<void> _pumpFrames(
  WidgetTester tester,
  int count,
  List<String> sink, {
  Duration step = const Duration(milliseconds: 50),
}) =>
    _guardErrors(sink, () async {
      for (var i = 0; i < count; i++) {
        await tester.pump(step);
        while (tester.takeException() != null) {}
      }
    });

Future<void> _openDialog(
  WidgetTester tester, {
  required Size size,
  required List<String> errors,
  EdgeInsets mediaPadding = EdgeInsets.zero,
  Brightness brightness = Brightness.light,
  String streamUrl = '',
  bool debugSimulatePreviewStream = false,
  Duration duration = const Duration(minutes: 20),
}) async {
  SourinApi.debugSkipMarkerFetcher = (provider, id) async => null;
  addTearDown(() => SourinApi.debugSkipMarkerFetcher = null);

  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await _guardErrors(errors, () async {
    await tester.pumpWidget(
      _host(
        Builder(
          builder: (ctx) => ElevatedButton(
            onPressed: () => showDialog<SkipMarkerResult>(
              context: ctx,
              barrierDismissible: false,
              builder: (_) => SkipMarkerDialog(
                provider: 'demo',
                id: 'stage2b',
                title: '阶段 2B 片头片尾测试剧集',
                streamUrl: streamUrl,
                duration: duration,
                debugSimulatePreviewStream: debugSimulatePreviewStream,
              ),
            ),
            child: const Text('open-dialog'),
          ),
        ),
        brightness: brightness,
        mediaPadding: mediaPadding,
      ),
    );
  });
  await _guardErrors(errors, () => tester.tap(find.text('open-dialog')));
  await _pumpFrames(tester, 4, errors);
}

void main() {
  group('1. 幽灵箭头对齐轨道起终点、成对间距与零重叠', () {
    test('宽轴与窄轴下均对齐 00:00 / 总时长，且箭身零重叠、命中中心可分辨', () {
      const total = 1200.0;
      for (final width in [96.0, 200.0, 300.0, 420.0, 800.0]) {
        final tips = <SkipEdge, double>{
          for (final e in SkipEdge.values)
            e: ghostTipFor(
              edge: e,
              width: width,
              inset: kArrowInset,
              arrowW: kArrowW,
            ),
        };

        final startX = xOfTip(width: width, total: total, sec: 0);
        final endX = xOfTip(width: width, total: total, sec: total);
        expect(
          tips[SkipEdge.introStart],
          closeTo(startX, 0.01),
          reason: '轴宽 $width 时片头开始幽灵尖端必须精确对齐 00:00',
        );
        expect(
          tips[SkipEdge.outroEnd],
          closeTo(endX, 0.01),
          reason: '轴宽 $width 时片尾结束幽灵尖端必须精确对齐总时长',
        );

        final introGap =
            tips[SkipEdge.introEnd]! - tips[SkipEdge.introStart]!;
        final outroGap =
            tips[SkipEdge.outroEnd]! - tips[SkipEdge.outroStart]!;
        expect(introGap, greaterThanOrEqualTo(0.0));
        expect(outroGap, greaterThanOrEqualTo(0.0));
        expect(introGap, closeTo(outroGap, 0.01));
        if (width >= 200.0) {
          expect(introGap, closeTo(kGhostPairGap, 0.01));
        }

        // 所有箭身落在 [0, width] 内且两两零重叠，命中中心间距 >= kArrowW
        const edges = SkipEdge.values;
        for (var i = 0; i < edges.length; i++) {
          final ei = edges[i];
          final ti = tips[ei]!;
          final li = skipEdgePointsRight(ei) ? ti - kArrowW : ti;
          final ri = skipEdgePointsRight(ei) ? ti : ti + kArrowW;
          final ci = skipEdgeBodyCenter(ei, ti)!;
          expect(li, greaterThanOrEqualTo(-0.01));
          expect(ri, lessThanOrEqualTo(width + 0.01));

          for (var j = i + 1; j < edges.length; j++) {
            final ej = edges[j];
            final tj = tips[ej]!;
            final lj = skipEdgePointsRight(ej) ? tj - kArrowW : tj;
            final rj = skipEdgePointsRight(ej) ? tj : tj + kArrowW;
            final cj = skipEdgeBodyCenter(ej, tj)!;
            final overlap = (ri < rj ? ri : rj) - (li > lj ? li : lj);
            expect(
              overlap,
              lessThanOrEqualTo(0.01),
              reason: '轴宽 $width 下 ${ei.name} 与 ${ej.name} 箭身重叠',
            );
            expect(
              (ci - cj).abs(),
              greaterThanOrEqualTo(kArrowW - 0.01),
              reason: '轴宽 $width 下 ${ei.name} 与 ${ej.name} 命中中心间距不足',
            );
          }
        }
      }
    });
  });

  group('2. 时间轴拖拽气泡与预览拖动/跳转 Loading 指示', () {
    testWidgets('SkipTimeline 拖拽起止触发 onDragStateChanged 且浅/深主题均无异常',
        (tester) async {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        final dragStates = <SkipEdge?>[];
        final changed = <(SkipEdge, int)>[];

        await tester.pumpWidget(
          _host(
            Center(
              child: SizedBox(
                width: 640,
                child: SkipTimeline(
                  total: 1200,
                  position: 180,
                  introStart: 30,
                  introEnd: 120,
                  outroStart: 1050,
                  outroEnd: 1170,
                  onDragStateChanged: dragStates.add,
                  onChanged: (e, v) => changed.add((e, v)),
                  onSeek: (_) {},
                ),
              ),
            ),
            brightness: brightness,
          ),
        );
        await tester.pump();

        final tlRect = tester.getRect(find.byType(SkipTimeline));
        final tipX = xOfTip(width: tlRect.width, total: 1200, sec: 120);
        final startCenter = skipEdgeBodyCenter(SkipEdge.introEnd, tipX)!;
        final startOffset = Offset(tlRect.left + startCenter, tlRect.center.dy);

        final pointer = 5100 + brightness.index;
        GestureBinding.instance.handlePointerEvent(
          PointerDownEvent(
            pointer: pointer,
            position: startOffset,
            kind: PointerDeviceKind.mouse,
          ),
        );
        await tester.pump(const Duration(milliseconds: 30));

        for (var i = 1; i <= 6; i++) {
          GestureBinding.instance.handlePointerEvent(
            PointerMoveEvent(
              pointer: pointer,
              position: Offset(startOffset.dx + i * 16.0, startOffset.dy),
              kind: PointerDeviceKind.mouse,
            ),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }

        expect(dragStates, contains(SkipEdge.introEnd));
        expect(changed.isNotEmpty, isTrue);

        GestureBinding.instance.handlePointerEvent(
          PointerUpEvent(
            pointer: pointer,
            position: Offset(startOffset.dx + 96.0, startOffset.dy),
            kind: PointerDeviceKind.mouse,
          ),
        );
        await tester.pump(const Duration(milliseconds: 30));

        expect(dragStates.last, isNull);
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets('模拟预览流下：首帧静默、拖拽中与点击跳转显示 Loading 胶囊、3.5s 兜底自动收起',
        (tester) async {
      final errors = <String>[];
      await _openDialog(
        tester,
        size: const Size(1280, 800),
        errors: errors,
        streamUrl: '',
        debugSimulatePreviewStream: true,
      );

      final loadingFinder =
          find.byKey(const ValueKey('skip-preview-seek-loading'));

      // 初始未拖拽/未 seek 时不常驻加载胶囊
      expect(loadingFinder, findsNothing);

      // 拖出片头开始幽灵箭头并保持按下：显示「松手定位预览帧」
      final tlRect = tester.getRect(find.byType(SkipTimeline));
      final ghostTip = ghostTipFor(
        edge: SkipEdge.introStart,
        width: tlRect.width,
        inset: kArrowInset,
        arrowW: kArrowW,
      );
      final bodyX = skipEdgeBodyCenter(SkipEdge.introStart, ghostTip)!;
      final downPos = Offset(tlRect.left + bodyX, tlRect.center.dy);

      const pointer = 6101;
      GestureBinding.instance.handlePointerEvent(
        PointerDownEvent(
          pointer: pointer,
          position: downPos,
          kind: PointerDeviceKind.mouse,
        ),
      );
      await _pumpFrames(tester, 2, errors);

      GestureBinding.instance.handlePointerEvent(
        PointerMoveEvent(
          pointer: pointer,
          position: Offset(downPos.dx + 48, downPos.dy),
          kind: PointerDeviceKind.mouse,
        ),
      );
      await _pumpFrames(tester, 4, errors);

      expect(loadingFinder, findsOneWidget);
      expect(find.text('松手定位预览帧'), findsOneWidget);
      expect(
        find.descendant(of: loadingFinder, matching: find.byType(AppLoading)),
        findsOneWidget,
      );

      // 松手：结束拖拽；点击轨道中段触发 _previewSeek -> 显示「正在定位 ...」
      GestureBinding.instance.handlePointerEvent(
        PointerUpEvent(
          pointer: pointer,
          position: Offset(downPos.dx + 48, downPos.dy),
          kind: PointerDeviceKind.mouse,
        ),
      );
      await _pumpFrames(tester, 4, errors);

      await _guardErrors(
        errors,
        () => tester.tapAt(Offset(tlRect.center.dx, tlRect.center.dy)),
      );
      await _pumpFrames(tester, 4, errors);

      expect(loadingFinder, findsOneWidget);
      expect(find.textContaining('正在定位 '), findsOneWidget);

      // 推进超过 3.5s 兜底计时器：加载胶囊自动收起
      await _guardErrors(
        errors,
        () => tester.pump(const Duration(milliseconds: 3600)),
      );
      await _pumpFrames(tester, 5, errors);
      expect(loadingFinder, findsNothing);

      // 卸载弹窗，验证无残留 Timer 或异常
      await _guardErrors(
        errors,
        () => tester.pumpWidget(const SizedBox.shrink()),
      );
      await _pumpFrames(tester, 2, errors);
      expect(errors, isEmpty);
    });

    testWidgets('无真实预览流（streamUrl 为空且未模拟）时：不显示加载胶囊且无残留 Timer',
        (tester) async {
      final errors = <String>[];
      await _openDialog(
        tester,
        size: const Size(1280, 800),
        errors: errors,
        streamUrl: '',
        debugSimulatePreviewStream: false,
      );

      final loadingFinder =
          find.byKey(const ValueKey('skip-preview-seek-loading'));
      expect(loadingFinder, findsNothing);

      // 点击时间轴轨道与点击 + 按钮均不应出现加载胶囊
      final tlRect = tester.getRect(find.byType(SkipTimeline));
      await _guardErrors(
        errors,
        () => tester.tapAt(Offset(tlRect.center.dx, tlRect.center.dy)),
      );
      await _pumpFrames(tester, 4, errors);
      expect(loadingFinder, findsNothing);

      final plusBtns = find.byIcon(AppIcons.add);
      expect(plusBtns, findsNWidgets(4));
      await _guardErrors(errors, () => tester.tap(plusBtns.first));
      await _pumpFrames(tester, 4, errors);
      expect(loadingFinder, findsNothing);

      await _guardErrors(
        errors,
        () => tester.pumpWidget(const SizedBox.shrink()),
      );
      await _pumpFrames(tester, 2, errors);
      expect(errors, isEmpty);
    });
  });

  group('3. 手机竖屏（390x844）吸顶预览与无截断卡片适配', () {
    testWidgets('零溢出、四标签设满值零截断、预览与时间轴吸顶固定、按钮可点', (tester) async {
      final errors = <String>[];
      await _openDialog(
        tester,
        size: const Size(390, 844),
        errors: errors,
      );

      // 设满四个端点（含下方可能需要滚动可见的按钮）
      final plusFinder = find.byIcon(AppIcons.add);
      expect(plusFinder, findsNWidgets(4));
      for (var i = 0; i < 4; i++) {
        await _guardErrors(
          errors,
          () => tester.ensureVisible(plusFinder.at(i)),
        );
        await _pumpFrames(tester, 1, errors);
        await _guardErrors(errors, () => tester.tap(plusFinder.at(i)));
        await _pumpFrames(tester, 2, errors);
      }

      // 四个标签全部无 didExceedMaxLines 截断
      for (final label in _labels) {
        final f = find.text(label);
        expect(f, findsOneWidget);
        final ro = tester.renderObject<RenderParagraph>(f);
        expect(
          ro.didExceedMaxLines,
          isFalse,
          reason: '手机竖屏 390x844 下「$label」不该被截断省略',
        );
      }

      // SkipTimeline 位于 SingleChildScrollView 之外（吸顶固定）
      final scrollFinder = find.byType(SingleChildScrollView);
      expect(scrollFinder, findsOneWidget);
      expect(
        find.descendant(
          of: scrollFinder,
          matching: find.byType(SkipTimeline),
        ),
        findsNothing,
      );

      final scrollable = tester.state<ScrollableState>(
        find.descendant(of: scrollFinder, matching: find.byType(Scrollable)),
      );
      if (scrollable.position.maxScrollExtent > 0) {
        scrollable.position.jumpTo(0);
        await _pumpFrames(tester, 2, errors);
        final tlBefore = tester.getRect(find.byType(SkipTimeline));
        final rowBefore = tester.getRect(find.text('片头开始'));
        scrollable.position.jumpTo(
          scrollable.position.maxScrollExtent.clamp(0.0, 120.0),
        );
        await _pumpFrames(tester, 2, errors);
        final tlAfter = tester.getRect(find.byType(SkipTimeline));
        final rowAfter = tester.getRect(find.text('片头开始'));
        expect(tlAfter.top, closeTo(tlBefore.top, 0.5));
        expect(rowAfter.top, lessThan(rowBefore.top));
      }

      // 移动端粗调按钮（-5s）和底部「确认设置」均可见
      expect(find.text('-5s'), findsNWidgets(4));
      expect(find.text('确认设置'), findsOneWidget);
      expect(
        errors.where((e) => e.contains('overflowed')),
        isEmpty,
        reason: '390x844 手机竖屏存在布局溢出：$errors',
      );
      expect(errors, isEmpty);
    });
  });

  group('4. 手机横屏（844x390）左右双栏 + 横向 SafeArea 适配', () {
    testWidgets('零溢出、左右双栏分明、尊重横向刘海 SafeArea、右栏独立滚动且确认按钮可见',
        (tester) async {
      final errors = <String>[];
      const safeLeft = 44.0;
      const safeRight = 44.0;
      await _openDialog(
        tester,
        size: const Size(844, 390),
        mediaPadding: const EdgeInsets.only(left: safeLeft, right: safeRight),
        errors: errors,
      );

      final tlRect = tester.getRect(find.byType(SkipTimeline));
      final scrollFinder = find.byType(SingleChildScrollView);
      expect(scrollFinder, findsOneWidget);
      final scrollRect = tester.getRect(scrollFinder);

      // 左右双栏：左侧时间轴完全在右侧滚动列表左边
      expect(
        tlRect.right,
        lessThanOrEqualTo(scrollRect.left + 2.0),
        reason: '横屏应为左右双栏：时间轴(${tlRect.right}) 应在右侧表单(${scrollRect.left}) 左边',
      );

      // 尊重横向 SafeArea：左栏内容左边界 >= safeLeft，右栏右边界 <= 844 - safeRight
      expect(tlRect.left, greaterThanOrEqualTo(safeLeft));
      expect(scrollRect.right, lessThanOrEqualTo(844.0 - safeRight));

      // 右栏独立滚动时，左侧时间轴不动
      final scrollable = tester.state<ScrollableState>(
        find.descendant(of: scrollFinder, matching: find.byType(Scrollable)),
      );
      expect(scrollable.position.maxScrollExtent, greaterThan(0));
      final firstLabelBefore = tester.getRect(find.text('片头开始'));
      scrollable.position.jumpTo(80.0);
      await _pumpFrames(tester, 2, errors);

      final tlAfter = tester.getRect(find.byType(SkipTimeline));
      final firstLabelAfter = tester.getRect(find.text('片头开始'));
      expect(tlAfter.top, closeTo(tlRect.top, 0.5));
      expect(firstLabelAfter.top, lessThan(firstLabelBefore.top));

      // 底部「确认设置」按钮始终在 390px 屏幕内可见
      final confirmRect = tester.getRect(find.text('确认设置'));
      expect(confirmRect.bottom, lessThanOrEqualTo(390.0));
      expect(errors, isEmpty);
    });
  });

  group('5. 桌面（1280x800）首屏完整露出自动跳过开关', () {
    testWidgets('四行、整段预览与自动跳过开关行全部在首屏滚动视口内且零溢出', (tester) async {
      final errors = <String>[];
      await _openDialog(
        tester,
        size: const Size(1280, 800),
        errors: errors,
      );

      final viewport = tester.getRect(find.byType(SingleChildScrollView));

      for (final label in _labels) {
        final r = tester.getRect(find.text(label));
        expect(
          r.bottom,
          lessThanOrEqualTo(viewport.bottom + 0.5),
          reason: '桌面 1280x800 首屏「$label」不应掉出滚动视口',
        );
      }

      final switchFinder = find.byType(ui.SwitchListTile);
      expect(switchFinder, findsOneWidget);
      expect(
        find.descendant(
          of: switchFinder,
          matching: find.textContaining('自动跳过'),
        ),
        findsOneWidget,
      );
      final switchRect = tester.getRect(switchFinder);
      expect(
        switchRect.bottom,
        lessThanOrEqualTo(viewport.bottom + 0.5),
        reason: '桌面 1280x800 首屏「自动跳过」开关(bottom=${switchRect.bottom})'
            ' 应完整露出于视口(bottom=${viewport.bottom})内',
      );
      expect(errors, isEmpty);
    });
  });
}

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/design/widgets/app_glass_dialog.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/spatial_nav.dart';
import 'package:sourin_spike/ui/widgets/app_dialog_shell.dart';
import 'package:sourin_spike/ui/widgets/home_source_picker_dialog.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/overlay_motion.dart';
import 'package:sourin_spike/ui/widgets/pan_qr_login_dialog.dart';
import 'package:sourin_spike/ui/widgets/source_switch_dialog.dart';

void _setTvViewport(WidgetTester tester) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(960, 540);
  addTearDown(tester.view.reset);
}

Widget _tvApp({required Widget home, GlobalKey<NavigatorState>? navKey}) {
  final theme = AppTheme.themeFor(Brightness.dark);
  return MaterialApp(
    navigatorKey: navKey,
    theme: theme,
    builder: (_, child) => AppThemeHost(data: theme, child: child!),
    home: home,
  );
}

class _FocusTile extends StatelessWidget {
  const _FocusTile({
    required this.node,
    required this.label,
    this.width = 160,
    this.height = 90,
  });

  final FocusNode node;
  final String label;
  final double width;
  final double height;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: width,
    height: height,
    child: Focus(
      focusNode: node,
      child: Center(child: Text(label)),
    ),
  );
}

bool _isFocusInsideWidget<T extends Widget>(FocusNode? node) {
  var inside = false;
  node?.context?.visitAncestorElements((el) {
    if (el.widget is T) {
      inside = true;
      return false;
    }
    return true;
  });
  return inside;
}

void main() {
  setUp(() {
    Device.overrideKind(DeviceKind.tv);
    onLeftEdgeFallback = null;
    onLeftBoundaryHit = null;
    onRightBoundaryFromRail = null;
    debugHomeSourcePickerSearchRunner = null;
    debugSwitchSearchRunner = null;
  });

  tearDown(() {
    Device.overrideKind(null);
    onLeftEdgeFallback = null;
    onLeftBoundaryHit = null;
    onRightBoundaryFromRail = null;
    debugHomeSourcePickerSearchRunner = null;
    debugSwitchSearchRunner = null;
  });

  group('moveFocusWithResult 边界回调与横向轨道滚动', () {
    testWidgets('最左列按 ← 返回 hitBoundary，注册左边界回调后交接给侧栏，右边界回调可返回内容区', (
      tester,
    ) async {
      _setTvViewport(tester);
      final railNode = FocusNode(debugLabel: 'rail-home');
      final col0 = FocusNode(debugLabel: 'col-0');
      final col1 = FocusNode(debugLabel: 'col-1');
      addTearDown(railNode.dispose);
      addTearDown(col0.dispose);
      addTearDown(col1.dispose);

      await tester.pumpWidget(
        _tvApp(
          home: Scaffold(
            body: Stack(
              children: [
                // 侧栏位于上方偏移位置，确保不会因同行几何直接命中
                Positioned(
                  left: 0,
                  top: 10,
                  child: _FocusTile(
                    node: railNode,
                    label: 'Rail',
                    width: 64,
                    height: 44,
                  ),
                ),
                Positioned(
                  left: 120,
                  top: 220,
                  child: Row(
                    children: [
                      _FocusTile(node: col0, label: 'C0'),
                      const SizedBox(width: 20),
                      _FocusTile(node: col1, label: 'C1'),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      col0.requestFocus();
      await tester.pump();
      expect(col0.hasPrimaryFocus, isTrue);

      // 未注册左边界回调时：最左列按 ← 返回 hitBoundary 且焦点不动
      final hit = moveFocusWithResult(NavDir.left);
      await tester.pump();
      expect(hit, SpatialNavMoveResult.hitBoundary);
      expect(col0.hasPrimaryFocus, isTrue);

      // 注册边界回调：最左列按 ← 交接给侧栏，从侧栏按 → 交接回内容区
      var leftHits = 0;
      var rightExits = 0;
      final disposeHooks = registerSpatialNavBoundaryHooks(
        onLeftEdgeFallbackHook: (current) {
          if (identical(current, col0)) {
            leftHits++;
            railNode.requestFocus();
            return true;
          }
          return false;
        },
        onRightBoundaryFromRailHook: (current) {
          if (identical(current, railNode)) {
            rightExits++;
            col0.requestFocus();
            return true;
          }
          return false;
        },
      );
      addTearDown(disposeHooks);

      expect(moveFocusWithResult(NavDir.left), SpatialNavMoveResult.moved);
      await tester.pump();
      expect(leftHits, 1);
      expect(railNode.hasPrimaryFocus, isTrue);

      expect(moveFocusWithResult(NavDir.right), SpatialNavMoveResult.moved);
      await tester.pump();
      expect(rightExits, 1);
      expect(col0.hasPrimaryFocus, isTrue);
    });

    testWidgets('横向海报轨中间卡片按 ← 正常左移，且滚出视口时先回滚横轨不误触发左边界', (
      tester,
    ) async {
      _setTvViewport(tester);
      final scrollController = ScrollController();
      final cards = List.generate(8, (i) => FocusNode(debugLabel: 'card-$i'));
      addTearDown(scrollController.dispose);
      for (final node in cards) {
        addTearDown(node.dispose);
      }

      var leftBoundaryCalled = 0;
      final disposeHooks = registerSpatialNavBoundaryHooks(
        onLeftEdgeFallbackHook: (_) {
          leftBoundaryCalled++;
          return true;
        },
      );
      addTearDown(disposeHooks);

      await tester.pumpWidget(
        _tvApp(
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.only(left: 100, top: 180),
              child: SizedBox(
                width: 640,
                height: 180,
                child: ListView.separated(
                  controller: scrollController,
                  scrollDirection: Axis.horizontal,
                  itemCount: cards.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 16),
                  itemBuilder: (_, index) => _FocusTile(
                    node: cards[index],
                    label: 'Card $index',
                    width: 180,
                    height: 160,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 第 3 张（索引 2）按 ←：应左移至第 2 张（索引 1），不触发左边界
      cards[2].requestFocus();
      await tester.pump();
      expect(cards[2].hasPrimaryFocus, isTrue);

      final movedLeft = moveFocusWithResult(NavDir.left);
      await tester.pumpAndSettle();
      expect(movedLeft, SpatialNavMoveResult.moved);
      expect(cards[1].hasPrimaryFocus, isTrue);
      expect(leftBoundaryCalled, 0);

      // 连续按 → 移动到右侧视口外卡片，横轨应自然向右滑动
      for (var step = 0; step < 4; step++) {
        expect(moveFocusWithResult(NavDir.right), SpatialNavMoveResult.moved);
        await tester.pumpAndSettle();
      }
      expect(scrollController.offset, greaterThan(0));
      expect(cards[5].hasPrimaryFocus, isTrue);

      // 在深处按 ← 返回，全程不得误触发左边界回退
      for (var step = 0; step < 5; step++) {
        expect(moveFocusWithResult(NavDir.left), SpatialNavMoveResult.moved);
        await tester.pumpAndSettle();
      }
      expect(cards[0].hasPrimaryFocus, isTrue);
      expect(leftBoundaryCalled, 0);

      // 回到第 1 张（轨道最左端）后再按 ←，才会触发左边界回调
      expect(moveFocusWithResult(NavDir.left), SpatialNavMoveResult.moved);
      await tester.pump();
      expect(leftBoundaryCalled, 1);
    });

    testWidgets('弹窗路由内最左控件按 ← 不触发一级页左边界回退', (tester) async {
      _setTvViewport(tester);
      final triggerNode = FocusNode(debugLabel: 'trigger-btn');
      addTearDown(triggerNode.dispose);

      var leftBoundaryCalled = 0;
      final disposeHooks = registerSpatialNavBoundaryHooks(
        onLeftEdgeFallbackHook: (_) {
          leftBoundaryCalled++;
          return true;
        },
      );
      addTearDown(disposeHooks);

      await tester.pumpWidget(
        _tvApp(
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (context) => ui.FilledButton(
                  focusNode: triggerNode,
                  onPressed: () => showAppDialog<void>(
                    context: context,
                    builder: (dialogContext) => AppGlassDialog(
                      title: '弹窗左边界隔离',
                      content: const Text('确认操作'),
                      actions: AppGlassDialogActions(
                        onCancel: () => Navigator.of(dialogContext).pop(),
                        onConfirm: () => Navigator.of(dialogContext).pop(),
                        confirmLabel: '确定',
                      ),
                    ),
                  ),
                  child: const Text('打开弹窗'),
                ),
              ),
            ),
          ),
        ),
      );

      triggerNode.requestFocus();
      await tester.pump();
      await tester.tap(find.text('打开弹窗'));
      await tester.pumpAndSettle();

      expect(_isFocusInsideWidget<AppGlassDialog>(FocusManager.instance.primaryFocus), isTrue);

      // 在弹窗最左侧按钮上连续按 ←，绝不可触发一级页的左边界回调
      moveFocusWithResult(NavDir.left);
      await tester.pump();
      final edge = moveFocusWithResult(NavDir.left);
      await tester.pump();
      expect(edge, SpatialNavMoveResult.hitBoundary);
      expect(leftBoundaryCalled, 0);
    });
  });

  group('primeFocusInScope 与 TV 弹窗首焦点及关闭恢复', () {
    testWidgets('primeFocusInScope 在作用域无叶子焦点时落焦，已有叶子焦点时不抢占', (
      tester,
    ) async {
      _setTvViewport(tester);
      final scope = FocusScopeNode(debugLabel: 'test-scope');
      final first = FocusNode(debugLabel: 'scope-first');
      final second = FocusNode(debugLabel: 'scope-second');
      addTearDown(scope.dispose);
      addTearDown(first.dispose);
      addTearDown(second.dispose);

      await tester.pumpWidget(
        _tvApp(
          home: Scaffold(
            body: FocusScope(
              node: scope,
              child: Column(
                children: [
                  _FocusTile(node: first, label: 'First'),
                  _FocusTile(node: second, label: 'Second'),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      scope.requestFocus();
      await tester.pump();
      expect(FocusManager.instance.primaryFocus, same(scope));

      expect(primeFocusInScope(scope), isTrue);
      await tester.pump();
      expect(first.hasPrimaryFocus, isTrue);

      second.requestFocus();
      await tester.pump();
      expect(primeFocusInScope(scope), isFalse);
      expect(second.hasPrimaryFocus, isTrue);
    });

    testWidgets('showAppDialog + AppDialogShell 在 TV 模式下自动落首焦点，goBack 关闭后恢复原焦点', (
      tester,
    ) async {
      _setTvViewport(tester);
      final triggerNode = FocusNode(debugLabel: 'shell-trigger');
      addTearDown(triggerNode.dispose);

      await tester.pumpWidget(
        _tvApp(
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (context) => ui.FilledButton(
                  focusNode: triggerNode,
                  onPressed: () => showAppDialog<void>(
                    context: context,
                    builder: (dialogContext) => AppDialogShell(
                      title: 'TV 外壳弹窗',
                      onClose: () => Navigator.of(dialogContext).pop(),
                      actions: ui.FilledButton(
                        onPressed: () => Navigator.of(dialogContext).pop(),
                        child: const Text('好的'),
                      ),
                      child: const Text('测试首焦点与关闭恢复'),
                    ),
                  ),
                  child: const Text('打开外壳弹窗'),
                ),
              ),
            ),
          ),
        ),
      );

      triggerNode.requestFocus();
      await tester.pump();
      expect(triggerNode.hasPrimaryFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();

      expect(find.byType(AppDialogShell), findsOneWidget);
      final dialogFocus = FocusManager.instance.primaryFocus;
      expect(dialogFocus, isNotNull);
      expect(dialogFocus, isNot(isA<FocusScopeNode>()));
      expect(_isFocusInsideWidget<AppDialogShell>(dialogFocus), isTrue);

      // 使用 TV 返回键 goBack 关闭，原触发按钮应自动恢复主焦点
      await tester.sendKeyEvent(LogicalKeyboardKey.goBack, physicalKey: PhysicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      expect(find.byType(AppDialogShell), findsNothing);
      expect(triggerNode.hasPrimaryFocus, isTrue);
    });

    testWidgets('showAppDialog + AppGlassDialog 首焦点可达、支持方向键 + Select 激活并恢复原焦点', (
      tester,
    ) async {
      _setTvViewport(tester);
      final triggerNode = FocusNode(debugLabel: 'glass-trigger');
      addTearDown(triggerNode.dispose);
      bool? confirmed;

      await tester.pumpWidget(
        _tvApp(
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (context) => ui.FilledButton(
                  focusNode: triggerNode,
                  onPressed: () async {
                    confirmed = await showAppDialog<bool>(
                      context: context,
                      builder: (dialogContext) => AppGlassDialog(
                        title: '删除确认',
                        content: const Text('确定删除这项缓存吗？'),
                        actions: AppGlassDialogActions(
                          onCancel: () => Navigator.of(dialogContext).pop(false),
                          onConfirm: () => Navigator.of(dialogContext).pop(true),
                          confirmLabel: '确认删除',
                        ),
                      ),
                    );
                  },
                  child: const Text('打开玻璃弹窗'),
                ),
              ),
            ),
          ),
        ),
      );

      triggerNode.requestFocus();
      await tester.pump();
      expect(triggerNode.hasPrimaryFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(find.byType(AppGlassDialog), findsOneWidget);
      expect(FocusManager.instance.primaryFocus, isNot(isA<FocusScopeNode>()));
      expect(
        _isFocusInsideWidget<AppGlassDialog>(FocusManager.instance.primaryFocus),
        isTrue,
      );

      // 焦点初始落在左按钮「取消」，按 → 移动到「确认删除」后按 Select 确认
      expect(moveFocusWithResult(NavDir.right), SpatialNavMoveResult.moved);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();

      expect(confirmed, isTrue);
      expect(find.byType(AppGlassDialog), findsNothing);
      expect(triggerNode.hasPrimaryFocus, isTrue);
    });

    testWidgets('PanQrLoginDialog 首焦点可达弹窗内操作按钮，关闭后恢复触发焦点', (
      tester,
    ) async {
      _setTvViewport(tester);
      final triggerNode = FocusNode(debugLabel: 'pan-trigger');
      addTearDown(triggerNode.dispose);
      final qrStartGate = Completer<dynamic>();
      bool? loginResult;

      await tester.pumpWidget(
        _tvApp(
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (context) => ui.FilledButton(
                  focusNode: triggerNode,
                  onPressed: () async {
                    loginResult = await showPanQrLoginDialog(
                      context,
                      kind: 'quark',
                      commandCaller: (command, _) async {
                        if (command == 'pan_qr_login_start') {
                          return qrStartGate.future;
                        }
                        return <String, Object?>{};
                      },
                    );
                  },
                  child: const Text('扫码登录'),
                ),
              ),
            ),
          ),
        ),
      );

      triggerNode.requestFocus();
      await tester.pump();
      expect(triggerNode.hasPrimaryFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();

      expect(find.byType(PanQrLoginDialog), findsOneWidget);
      final focus = FocusManager.instance.primaryFocus;
      expect(focus, isNotNull);
      expect(focus, isNot(isA<FocusScopeNode>()));
      expect(_isFocusInsideWidget<PanQrLoginDialog>(focus), isTrue);

      // 加载期间「关闭」按钮可聚焦，直接按 goBack 关闭并恢复原焦点
      await tester.sendKeyEvent(LogicalKeyboardKey.goBack, physicalKey: PhysicalKeyboardKey.escape);
      if (!qrStartGate.isCompleted) {
        qrStartGate.complete(const <String, Object?>{});
      }
      await tester.pumpAndSettle();

      expect(loginResult, isFalse);
      expect(find.byType(PanQrLoginDialog), findsNothing);
      expect(triggerNode.hasPrimaryFocus, isTrue);
    });

    testWidgets('HomeSourcePickerDialog 与 SourceSwitchDialog 在 TV 模式下首焦点落入弹窗且关闭后恢复原焦点', (
      tester,
    ) async {
      _setTvViewport(tester);
      debugHomeSourcePickerSearchRunner = (keyword, onEvent) async {
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-a',
            providerName: '演示源A',
            items: [MediaItem(id: 'src-a:1', title: '繁花')],
          ),
        );
        onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
      };
      debugSwitchSearchRunner = (keyword, onEvent) async {
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-b',
            providerName: '演示源B',
            items: [MediaItem(id: 'src-b:1', title: '繁花')],
          ),
        );
        onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
      };

      final pickerTrigger = FocusNode(debugLabel: 'picker-trigger');
      final switchTrigger = FocusNode(debugLabel: 'switch-trigger');
      addTearDown(pickerTrigger.dispose);
      addTearDown(switchTrigger.dispose);

      await tester.pumpWidget(
        _tvApp(
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (context) => Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ui.FilledButton(
                      focusNode: pickerTrigger,
                      onPressed: () => showHomeSourcePickerDialog(
                        context,
                        item: const MediaItem(id: 'csp-douban:1', title: '繁花'),
                      ),
                      child: const Text('选源'),
                    ),
                    const SizedBox(width: 24),
                    ui.FilledButton(
                      focusNode: switchTrigger,
                      onPressed: () => showSourceSwitchDialog(
                        context,
                        title: '繁花',
                        currentProvider: 'src-a',
                        episodeIndex: 0,
                        position: 0,
                      ),
                      child: const Text('换源'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      // ① HomeSourcePickerDialog
      pickerTrigger.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();

      expect(find.text('选择播放源'), findsOneWidget);
      expect(
        _isFocusInsideWidget<AppDialogShell>(FocusManager.instance.primaryFocus),
        isTrue,
      );
      expect(FocusManager.instance.primaryFocus, isNot(isA<FocusScopeNode>()));
      // 方向键可在弹窗内下移到达候选条目，Esc 关闭并恢复焦点
      expect(moveFocusWithResult(NavDir.down), SpatialNavMoveResult.moved);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('选择播放源'), findsNothing);
      expect(pickerTrigger.hasPrimaryFocus, isTrue);

      // ② SourceSwitchDialog
      switchTrigger.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();

      expect(find.text('换源'), findsNWidgets(2));
      expect(
        _isFocusInsideWidget<AppDialogShell>(FocusManager.instance.primaryFocus),
        isTrue,
      );
      expect(FocusManager.instance.primaryFocus, isNot(isA<FocusScopeNode>()));
      await tester.sendKeyEvent(LogicalKeyboardKey.goBack, physicalKey: PhysicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(switchTrigger.hasPrimaryFocus, isTrue);
    });
  });
}

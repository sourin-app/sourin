import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/shell.dart' show AppTab;
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/shell_layouts/tv_side_rail_layout.dart';
import 'package:sourin_spike/ui/tokens.dart';
import 'package:sourin_spike/ui/tv/tv_focus_surface.dart';
import 'package:sourin_spike/ui/tv/tv_rail_controller.dart';

Widget _host(Widget child) {
  final theme = AppTheme.themeFor(Brightness.dark);
  return MaterialApp(
    theme: theme,
    builder: (_, inner) => AppThemeHost(data: theme, child: inner!),
    home: AppScaffold(child: child),
  );
}

class _KeepAliveTabBody extends StatefulWidget {
  const _KeepAliveTabBody({
    super.key,
    required this.activeTab,
    required this.scrollController,
    required this.itemFocusNodes,
  });

  final AppTab activeTab;
  final ScrollController scrollController;
  final Map<AppTab, FocusNode> itemFocusNodes;

  @override
  State<_KeepAliveTabBody> createState() => _KeepAliveTabBodyState();
}

class _KeepAliveTabBodyState extends State<_KeepAliveTabBody> {
  int _counter = 0;

  @override
  Widget build(BuildContext context) {
    final tab = widget.activeTab;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Text('tab:${tab.name}'),
              const SizedBox(width: 12),
              Text('counter:$_counter'),
              const SizedBox(width: 12),
              TvFocusSurface(
                focusNode: widget.itemFocusNodes[AppTab.home],
                onActivate: () => setState(() => _counter++),
                child: GestureDetector(
                  onTap: () => setState(() => _counter++),
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: Text('自增按钮'),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              TvFocusSurface(
                focusNode: widget.itemFocusNodes[AppTab.live],
                child: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: Text('次要按钮'),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            controller: widget.scrollController,
            itemCount: 30,
            itemBuilder: (_, index) => SizedBox(
              height: 56,
              child: Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Text('列表项 $index'),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

void main() {
  tearDown(() => Device.overrideKind(null));

  testWidgets('侧栏收起态 76dp、焦点入栏自动展开至 212dp 且内容区宽度不抖动、离栏自动收起', (
    tester,
  ) async {
    Device.overrideKind(DeviceKind.tv);
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 720);
    addTearDown(tester.view.reset);

    final controller = TvRailController();
    final contentNode = FocusNode(debugLabel: 'content-item');
    try {
      final layout = TvSideRailShellLayout(
        controller: controller,
        unread: 5,
      );
      expect(layout.id, 'tvSideRail');
      expect(layout.label, 'TV 侧边导航栏');

      await tester.pumpWidget(
        _host(
          Builder(
            builder: (context) => layout.build(
              context: context,
              current: AppTab.home,
              onSelect: (_) {},
              tabs: AppTab.values,
              body: Center(
                child: Focus(
                  focusNode: contentNode,
                  child: const SizedBox(
                    key: ValueKey('content-box'),
                    width: 200,
                    height: 60,
                    child: Text('内容焦点项'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final contentRectCollapsed = tester.getRect(
        find.byKey(const ValueKey('content-box')),
      );
      final railRectCollapsed = tester.getRect(
        find.byKey(TvSideRailShellLayout.railContainerKey),
      );
      expect(controller.expanded.value, isFalse);
      expect(controller.isFocusInRail, isFalse);
      expect(
        railRectCollapsed.width,
        closeTo(TvSideRailShellLayout.collapsedWidth, 0.1),
      );
      expect(find.text('源影'), findsNothing);
      expect(find.byType(miuix.MiuixBadge), findsOneWidget);

      contentNode.requestFocus();
      await tester.pump();
      expect(contentNode.hasPrimaryFocus, isTrue);
      expect(controller.expanded.value, isFalse);

      expect(controller.enterRail(AppTab.home), isTrue);
      // 逐帧推进动画，验证展开过程中间宽度无 RenderFlex 溢出
      await tester.pump(const Duration(milliseconds: 30));
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(milliseconds: 60));
      expect(tester.takeException(), isNull);
      await tester.pumpAndSettle();

      final railRectExpanded = tester.getRect(
        find.byKey(TvSideRailShellLayout.railContainerKey),
      );
      final contentRectExpanded = tester.getRect(
        find.byKey(const ValueKey('content-box')),
      );
      expect(controller.expanded.value, isTrue);
      expect(controller.isFocusInRail, isTrue);
      expect(controller.tabNodeFor(AppTab.home)!.hasPrimaryFocus, isTrue);
      expect(
        railRectExpanded.width,
        closeTo(TvSideRailShellLayout.expandedWidth, 0.1),
      );
      expect(find.text('源影'), findsOneWidget);
      expect(find.text('发现'), findsOneWidget);
      expect(contentRectExpanded, contentRectCollapsed);

      contentNode.requestFocus();
      await tester.pump(const Duration(milliseconds: 40));
      expect(tester.takeException(), isNull);
      await tester.pumpAndSettle();

      final railRectAfterLeave = tester.getRect(
        find.byKey(TvSideRailShellLayout.railContainerKey),
      );
      expect(controller.expanded.value, isFalse);
      expect(controller.isFocusInRail, isFalse);
      expect(
        railRectAfterLeave.width,
        closeTo(TvSideRailShellLayout.collapsedWidth, 0.1),
      );
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      contentNode.dispose();
      controller.dispose();
    }
  });

  testWidgets('侧栏上下键仅移动焦点不自动切页，按 Enter 或 Select 才触发 onSelect', (
    tester,
  ) async {
    Device.overrideKind(DeviceKind.tv);
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 720);
    addTearDown(tester.view.reset);

    final controller = TvRailController();
    var current = AppTab.home;
    final selectedHistory = <AppTab>[];

    try {
      await tester.pumpWidget(
        _host(
          StatefulBuilder(
            builder: (context, setState) => TvSideRailShellLayout(
              controller: controller,
              unread: 2,
            ).build(
              context: context,
              current: current,
              onSelect: (tab) => setState(() {
                current = tab;
                selectedHistory.add(tab);
              }),
              tabs: AppTab.values,
              body: const Center(child: Text('主内容区')),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      controller.enterRail(current);
      await tester.pumpAndSettle();
      expect(controller.tabNodeFor(AppTab.home)!.hasPrimaryFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(controller.tabNodeFor(AppTab.live)!.hasPrimaryFocus, isTrue);
      expect(current, AppTab.home);
      expect(selectedHistory, isEmpty);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(controller.tabNodeFor(AppTab.follow)!.hasPrimaryFocus, isTrue);
      expect(current, AppTab.home);
      expect(selectedHistory, isEmpty);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(current, AppTab.follow);
      expect(selectedHistory, [AppTab.follow]);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(controller.tabNodeFor(AppTab.live)!.hasPrimaryFocus, isTrue);
      expect(current, AppTab.follow);
      expect(selectedHistory, [AppTab.follow]);

      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(current, AppTab.live);
      expect(selectedHistory, [AppTab.follow, AppTab.live]);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    }
  });

  testWidgets('侧栏按右键恢复内容区上次记忆的焦点节点并自动收起，支持 fallbackPrime', (
    tester,
  ) async {
    Device.overrideKind(DeviceKind.tv);
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 720);
    addTearDown(tester.view.reset);

    final controller = TvRailController();
    final nodeA = FocusNode(debugLabel: 'content-a');
    final nodeB = FocusNode(debugLabel: 'content-b');

    var current = AppTab.home;
    var fallbackCalls = 0;

    try {
      await tester.pumpWidget(
        _host(
          StatefulBuilder(
            builder: (context, setState) => TvSideRailShellLayout(
              controller: controller,
              unread: 0,
              onExitToContent: () {
                fallbackCalls++;
                nodeA.requestFocus();
              },
            ).build(
              context: context,
              current: current,
              onSelect: (tab) => setState(() => current = tab),
              tabs: AppTab.values,
              body: Row(
                children: [
                  Focus(focusNode: nodeA, child: const Text('卡片 A')),
                  Focus(focusNode: nodeB, child: const Text('卡片 B')),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      nodeB.requestFocus();
      await tester.pump();
      expect(nodeB.hasPrimaryFocus, isTrue);

      controller.enterRail(current);
      await tester.pumpAndSettle();
      expect(controller.expanded.value, isTrue);
      expect(controller.rememberedContentFocus(AppTab.home), same(nodeB));

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();

      expect(nodeB.hasPrimaryFocus, isTrue);
      expect(controller.expanded.value, isFalse);
      expect(controller.isFocusInRail, isFalse);
      expect(fallbackCalls, 0);

      // 切换到没有记忆焦点的 Tab，按 → 触发 fallbackPrime
      controller.enterRail(current);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(current, AppTab.live);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(fallbackCalls, 1);
      expect(nodeA.hasPrimaryFocus, isTrue);
      expect(controller.expanded.value, isFalse);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      nodeA.dispose();
      nodeB.dispose();
      controller.dispose();
    }
  });

  testWidgets('切页不重建 body 状态，保留计数器与滚动偏移', (tester) async {
    Device.overrideKind(DeviceKind.tv);
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 720);
    addTearDown(tester.view.reset);

    final controller = TvRailController();
    final scrollController = ScrollController();
    final homeNode = FocusNode(debugLabel: 'keepalive-home');
    final liveNode = FocusNode(debugLabel: 'keepalive-live');

    final bodyKey = GlobalKey<_KeepAliveTabBodyState>();
    var current = AppTab.home;

    try {
      await tester.pumpWidget(
        _host(
          StatefulBuilder(
            builder: (context, setState) {
              final body = _KeepAliveTabBody(
                key: bodyKey,
                activeTab: current,
                scrollController: scrollController,
                itemFocusNodes: {
                  AppTab.home: homeNode,
                  AppTab.live: liveNode,
                },
              );
              return TvSideRailShellLayout(
                controller: controller,
                unread: 0,
              ).build(
                context: context,
                current: current,
                onSelect: (tab) => setState(() => current = tab),
                tabs: AppTab.values,
                body: body,
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      final initialState = bodyKey.currentState!;
      await tester.tap(find.text('自增按钮'));
      await tester.pump();
      expect(find.text('counter:1'), findsOneWidget);

      scrollController.jumpTo(320);
      await tester.pump();
      expect(scrollController.offset, closeTo(320, 0.1));

      controller.enterRail(current);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(current, AppTab.live);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(current, AppTab.home);

      expect(identical(bodyKey.currentState, initialState), isTrue);
      expect(find.text('counter:1'), findsOneWidget);
      expect(scrollController.offset, closeTo(320, 0.1));
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      scrollController.dispose();
      homeNode.dispose();
      liveNode.dispose();
      controller.dispose();
    }
  });

  testWidgets('TvFocusSurface 在 TV 模式聚焦时放大至 1.04x、渲染亮边并支持键盘激活，非 TV 零装饰开销', (
    tester,
  ) async {
    Device.overrideKind(DeviceKind.tv);
    final focusNode = FocusNode(debugLabel: 'tv-surface');
    var activations = 0;

    try {
      await tester.pumpWidget(
        _host(
          Center(
            child: TvFocusSurface(
              focusNode: focusNode,
              onActivate: () => activations++,
              child: const SizedBox(
                width: 140,
                height: 48,
                child: Center(child: Text('焦点卡片')),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      var scaleWidget = tester.widget<AnimatedScale>(
        find.byType(AnimatedScale),
      );
      expect(scaleWidget.scale, 1.0);

      focusNode.requestFocus();
      await tester.pumpAndSettle();

      scaleWidget = tester.widget<AnimatedScale>(find.byType(AnimatedScale));
      expect(scaleWidget.scale, closeTo(1.04, 1e-6));

      final container = tester.widget<AnimatedContainer>(
        find.byType(AnimatedContainer),
      );
      final fg = container.foregroundDecoration! as BoxDecoration;
      expect((fg.border! as Border).top.width, 2.5);
      expect((fg.border! as Border).top.color.a, greaterThan(0.9));
      final bg = container.decoration! as BoxDecoration;
      expect(bg.boxShadow, isNotEmpty);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(activations, 2);

      focusNode.unfocus();
      await tester.pumpAndSettle();
      scaleWidget = tester.widget<AnimatedScale>(find.byType(AnimatedScale));
      expect(scaleWidget.scale, 1.0);

      // 切换为桌面模式时，不渲染 AnimatedScale 焦点环装饰
      Device.overrideKind(DeviceKind.desktop);
      await tester.pumpWidget(
        _host(
          const Center(
            child: TvFocusSurface(
              child: SizedBox(
                width: 140,
                height: 48,
                child: Center(child: Text('桌面卡片')),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AnimatedScale), findsNothing);
      expect(find.text('桌面卡片'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      focusNode.dispose();
    }
  });

  test('Sp.bottomBarInset 在 TV 上收缩为 Sp.x6（24dp），非 TV 保持 72dp', () {
    Device.overrideKind(DeviceKind.tv);
    expect(Sp.bottomBarInset, Sp.x6);

    Device.overrideKind(DeviceKind.desktop);
    expect(Sp.bottomBarInset, 72);

    Device.overrideKind(DeviceKind.touchOnly);
    expect(Sp.bottomBarInset, 72);
  });
}

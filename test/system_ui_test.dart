import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/system_ui.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';

const int kBlack = 0xFF000000;
const int kTransparent = 0x00000000;

void main() {
  group('systemUiOverlayStyleFor —— 纯函数', () {
    test('浅色：两条栏都等于 透明色，都不是黑', () {
      final s = systemUiOverlayStyleFor(Brightness.light);
      const floor = Colors.transparent;

      expect(floor, const Color(kTransparent));
      expect(s.systemNavigationBarColor, floor);
      expect(s.systemNavigationBarColor, isNot(const Color(kBlack)));
      expect(s.systemNavigationBarDividerColor, floor);
      expect(s.statusBarColor, floor);
      expect(s.statusBarIconBrightness, Brightness.dark);
      expect(s.systemNavigationBarIconBrightness, Brightness.dark);
      expect(s.statusBarBrightness, Brightness.light);
      expect(s.systemNavigationBarContrastEnforced, isFalse);
      expect(s.systemStatusBarContrastEnforced, isFalse);
    });

    test('深色：两条栏都等于 透明色，也不是黑', () {
      final s = systemUiOverlayStyleFor(Brightness.dark);
      const floor = Colors.transparent;

      expect(s.systemNavigationBarColor, floor);
      expect(s.systemNavigationBarColor, isNot(const Color(kBlack)));
      expect(s.statusBarColor, floor);
      expect(s.systemNavigationBarDividerColor, floor);
      expect(s.statusBarIconBrightness, Brightness.light);
      expect(s.systemNavigationBarIconBrightness, Brightness.light);
      expect(s.statusBarBrightness, Brightness.dark);
    });

    test('内置常量确实把导航栏写成纯黑（前提断言，SDK 改了就该红）', () {
      expect(SystemUiOverlayStyle.dark.systemNavigationBarColor, const Color(kBlack));
      expect(SystemUiOverlayStyle.light.systemNavigationBarColor, const Color(kBlack));
    });
  });

  group('SystemUiHost —— 平台通道上不许再出现黑色导航栏', () {
    late List<int?> navCalls;
    late List<String> modeCalls;

    void installRecorder(WidgetTester tester) {
      navCalls = <int?>[];
      modeCalls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (MethodCall call) async {
          if (call.method == 'SystemChrome.setEnabledSystemUIMode') {
            modeCalls.add(call.arguments as String);
          } else if (call.method == 'SystemChrome.restoreSystemUIOverlays') {
            modeCalls.add('restore');
          }
          if (call.method == 'SystemChrome.setSystemUIOverlayStyle') {
            final m = (call.arguments as Map).cast<Object?, Object?>();
            final v = m['systemNavigationBarColor'];
            navCalls.add(v is int ? v : null);
          }
          return null;
        },
      );
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
    }

    // SystemChrome 的去重状态是**进程级**的，会跨测试残留：
    // 若 _latestStyle 已经是透明色，我们的下一次发送会被去重掉、
    // 通道上一条记录都没有。先打脏再清账，用例才确定。
    Future<void> dirty(WidgetTester tester) async {
      SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
        systemNavigationBarColor: Color(0xFF123456),
      ));
      await tester.pump();
      navCalls.clear();
    }

    Widget tree({int homeKey = 1, Brightness brightness = Brightness.light}) =>
        MaterialApp(
          theme: brightness == Brightness.light ? ThemeData.light() : ThemeData.dark(),
          builder: (context, child) => SystemUiHost(
            brightness: brightness,
            child: child ?? const SizedBox.shrink(),
          ),
          home: SizedBox(key: ValueKey<int>(homeKey)),
        );

    testWidgets('全屏播放返回前台时恢复当前模式，不强制退出全屏', (tester) async {
      installRecorder(tester);
      await tester.pumpWidget(tree());
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(modeCalls, [
        SystemUiMode.edgeToEdge.toString(),
        SystemUiMode.immersiveSticky.toString(),
        'restore',
      ]);
    });

    testWidgets('首帧发送透明导航栏样式', (tester) async {
      installRecorder(tester);
      await dirty(tester);
      await tester.pumpWidget(tree());
      await tester.pump();

      expect(navCalls, isNotEmpty, reason: '首帧必须至少发过一次导航栏颜色');
      expect(navCalls, isNot(contains(kBlack)));
      expect(navCalls.last, kTransparent);
    });

    testWidgets('★ 重 build（换 home key）之后，平台侧收到的是 透明色', (tester) async {
      installRecorder(tester);
      await dirty(tester);
      await tester.pumpWidget(tree());
      await tester.pump();
      expect(navCalls.last, kTransparent);

      navCalls.clear();
      await tester.pumpWidget(tree(homeKey: 2));
      await tester.pump();

      expect(navCalls, isNot(contains(kBlack)),
          reason: '平台通道上出现了黑色导航栏 —— 这就是用户看到的底部黑条');
      expect(SystemChrome.latestStyle!.systemNavigationBarColor, const Color(kTransparent),
          reason: 'rebuild 后最终生效的样式必须透明；变回 0xFF000000 就是那条黑底栏');
    });

    testWidgets('★ 媒体查询变化（重 build）之后，平台侧收到的是 透明色', (tester) async {
      installRecorder(tester);
      await dirty(tester);
      await tester.pumpWidget(tree());
      await tester.pump();

      navCalls.clear();
      tester.view.physicalSize = const Size(1200, 2000);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);
      await tester.pumpAndSettle();

      expect(navCalls, isNot(contains(kBlack)),
          reason: '媒体查询变化会逼 MaterialApp 重发 dark；补发必须赢');
      expect(SystemChrome.latestStyle!.systemNavigationBarColor, const Color(kTransparent));
    });

    testWidgets('深色主题下也不发黑', (tester) async {
      installRecorder(tester);
      await dirty(tester);
      await tester.pumpWidget(tree(brightness: Brightness.dark));
      await tester.pump();

      expect(navCalls, isNot(contains(kBlack)));
      expect(navCalls.last, kTransparent);
    });

    testWidgets('亮度切换会重新发对应颜色', (tester) async {
      installRecorder(tester);
      await dirty(tester);
      await tester.pumpWidget(tree(brightness: Brightness.light));
      await tester.pump();
      expect(navCalls.last, kTransparent);

      navCalls.clear();
      await tester.pumpWidget(tree(brightness: Brightness.dark));
      await tester.pump();

      expect(navCalls, isNot(contains(kBlack)));
      expect(navCalls.last, kTransparent);
    });
  });

  // ═══════════════════════════════════════════════════════════════════
  //  ★★ 决定性用例：空闲帧（没有任何 widget rebuild）
  // ═══════════════════════════════════════════════════════════════════
  //
  // 前面 5 条用例只覆盖了 **build 阶段**的发送者（MaterialApp._themeBuilder）。
  // 但真机上底栏纹丝不动的那个发送者在 **compositeFrame 阶段**：
  //
  //   RenderView.compositeFrame()            rendering/view.dart:347
  //     → if (automaticSystemUiAdjustment) _updateSystemChrome()   :357-359
  //     → layer!.find<SystemUiOverlayStyle>(...)                    :429/:434
  //
  // 而 FScaffold 挂了一个 AnnotatedRegion<SystemUiOverlayStyle>，浅色下值为 dark
  // （scaffold.dart:109-110 + theme/colors.dart:146）—— 它的导航栏是纯黑。
  //
  // 所以「空闲帧」才是正确的测试形状：树是干净的，没有任何 widget 需要 rebuild，
  // 但 compositeFrame() 照样执行。修复前这一帧会把导航栏刷回 0xFF000000。
  group('★ 空闲帧 —— compositeFrame 的层通道不得再刷黑导航栏', () {
    late List<int?> navCalls;

    void installRecorder(WidgetTester tester) {
      navCalls = <int?>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (MethodCall call) async {
          if (call.method == 'SystemChrome.setSystemUIOverlayStyle') {
            final m = (call.arguments as Map).cast<Object?, Object?>();
            final v = m['systemNavigationBarColor'];
            navCalls.add(v is int ? v : null);
          }
          return null;
        },
      );
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
    }

    Future<void> dirty(WidgetTester tester) async {
      SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
        systemNavigationBarColor: Color(0xFF123456),
      ));
      await tester.pump();
      navCalls.clear();
    }

    /// 与生产同形：`SystemUiHost` 在 `MaterialApp.builder` 里（shell.dart:1881-1885），
    /// `FScaffold` 在它下面的页面里（shell.dart:3330）。
    Widget scaffoldTree({int homeKey = 1}) {
      final theme = AppTheme.themeFor(Brightness.light);
      return MaterialApp(
        theme: ThemeData.light(),
        builder: (context, child) => SystemUiHost(
          brightness: Brightness.light,
          child: child ?? const SizedBox.shrink(),
        ),
        home: AppThemeHost(
          data: theme,
          child: AppScaffold(
            key: ValueKey<int>(homeKey),
            child: const SizedBox.expand(),
          ),
        ),
      );
    }

    /*
     * ★ 这条的前提在移除 forui 之后**反转**了
     *
     * 原来这里断言"外壳（forui 的 FScaffold）挂了 `systemNavigationBarColor: 黑`
     * 的 region" —— 因为只有存在这个**竞争者**，下面那几条才能测出
     * 「我们的最后一刀有没有赢」。
     *
     * 现在那层 region 随 forui 一起没了：`AppScaffold` 刻意**不**发
     * `AnnotatedRegion<SystemUiOverlayStyle>` —— 系统 UI 的唯一真相来源
     * 是 `SystemUiHost`，多一个 region 就是多一个静默抢写的可能。
     *
     * ⚠️ 所以判据从「必须有竞争的 region」翻成「**绝不能**有」：
     *    在旧的 forui 外壳下这条会红（那里确实挂了一个），因此它测得出反面。
     */
    testWidgets('★ 外壳不再挂自己的 SystemUiOverlayStyle region（唯一的真相来源是 SystemUiHost）',
        (tester) async {
      await tester.pumpWidget(scaffoldTree());
      await tester.pump();

      final regions = tester
          .widgetList<AnnotatedRegion<SystemUiOverlayStyle>>(
              find.byType(AnnotatedRegion<SystemUiOverlayStyle>))
          .toList();
      expect(
        regions.where((r) =>
            r.value.systemNavigationBarColor == const Color(kBlack)),
        isEmpty,
        reason: '外壳里出现了一条把导航栏按黑的 region —— 系统 UI 必须只有'
            'SystemUiHost 一个真相来源，多写者会在每帧的层通道上互相抢写',
      );
    });

    testWidgets('空闲帧不会重复向平台发送系统栏样式', (tester) async {
      installRecorder(tester);
      await dirty(tester);
      await tester.pumpWidget(scaffoldTree());
      await tester.pump();
      expect(navCalls.last, kTransparent);
      navCalls.clear();
      tester.binding.scheduleFrame();
      await tester.pump();
      expect(navCalls, isEmpty);
      expect(SystemChrome.latestStyle!.systemNavigationBarColor, Colors.transparent);
    });

    testWidgets('顶图滚出后恢复主题，返回页面时恢复可见区域样式', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(402, 874);
      tester.view.padding = const FakeViewPadding(top: 62, bottom: 34);
      tester.view.viewPadding = tester.view.padding;
      addTearDown(tester.view.reset);
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(MaterialApp(
        navigatorKey: nav,
        builder: (_, child) => SystemUiHost(
          brightness: Brightness.light,
          child: child!,
        ),
        home: SingleChildScrollView(
          controller: scroll,
          child: const Column(children: [
            SystemBarRegion(
              brightness: Brightness.dark,
              child: SizedBox(height: 360, width: double.infinity),
            ),
            SizedBox(height: 1400),
          ]),
        ),
      ));
      await tester.pumpAndSettle();
      expect(SystemChrome.latestStyle!.statusBarIconBrightness, Brightness.light);
      expect(SystemChrome.latestStyle!.statusBarBrightness, Brightness.dark);
      expect(SystemChrome.latestStyle!.systemNavigationBarIconBrightness, Brightness.dark);
      scroll.jumpTo(420);
      await tester.pumpAndSettle();
      expect(SystemChrome.latestStyle!.statusBarIconBrightness, Brightness.dark);
      nav.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => const SystemBarRegion(
          brightness: Brightness.dark,
          navigationBrightness: Brightness.light,
          child: SizedBox.expand(),
        ),
      ));
      await tester.pumpAndSettle();
      expect(SystemChrome.latestStyle!.statusBarIconBrightness, Brightness.light);
      expect(SystemChrome.latestStyle!.systemNavigationBarIconBrightness, Brightness.dark);
      nav.currentState!.pop();
      await tester.pumpAndSettle();
      expect(SystemChrome.latestStyle!.statusBarIconBrightness, Brightness.dark);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  });
}

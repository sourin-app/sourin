import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/app_player.dart';
import 'package:sourin_spike/core/app_player_platform_native.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/media_page.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/theme_bridge.dart';
import 'package:sourin_spike/ui/titlebar_visibility.dart';
import 'package:sourin_spike/ui/tokens.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';
import 'package:sourin_spike/ui/widgets/danmaku_overlay.dart';
import 'package:sourin_spike/ui/widgets/page_transition.dart';
import 'package:sourin_spike/ui/widgets/page_transition_route.dart';
import 'package:window_manager/window_manager.dart';

String? _discoverSignedMacOsLibmpv() {
  if (!Platform.isMacOS) return null;
  final env = Platform.environment['SOURIN_TEST_LIBMPV'];
  final candidates = <String>[
    if (env != null && env.isNotEmpty) env,
    'build/macos/Build/Products/Release/sourin_spike.app/Contents/Frameworks/Mpv.framework/Versions/A/Mpv',
    '.workspace/windows-csp-20261211/latest/sourin_spike.app/Contents/Frameworks/Mpv.framework/Versions/A/Mpv',
  ];
  for (final rel in candidates) {
    final f = File(rel);
    if (f.existsSync()) return f.absolute.path;
  }
  return null;
}

Widget _buildTestApp({
  required GlobalKey<NavigatorState> navigatorKey,
  TargetPlatform platform = TargetPlatform.windows,
}) {
  final base = AppTheme.themeFor(Brightness.dark);
  final theme = base.copyWith(
    platform: platform,
    pageTransitionsTheme: buildPageTransitionsTheme(),
  );
  return MaterialApp(
    navigatorKey: navigatorKey,
    theme: theme,
    themeAnimationDuration: Duration.zero,
    builder: (_, child) => ToastHost(
      child: AppThemeHost(
        data: theme,
        child: child ?? const SizedBox.shrink(),
      ),
    ),
    home: const Scaffold(body: Center(child: Text('宿主首页'))),
  );
}

Future<void> _drainPlayerTeardown(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  for (var i = 0; i < 12; i++) {
    RemoteBridge.instance.stop();
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  setUp(() {
    UiPrefs.debugResetForTest();
    PageTransitionStyleStore.resetForTest(PageTransitionStyle.slideRight);
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = true;
    SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
    SourinCore.debugCallAsyncTransport = (command, args) async =>
        switch (command) {
          'list_providers' ||
          'resolve_stream' ||
          'list_favorites' ||
          'list_history' ||
          'list_all_progress' => <Object>[],
          'get_detail' => <String, Object?>{
            'id': 'work-1',
            'title': '测试剧集',
            'episodes': <Map<String, Object?>>[
              {'id': 'ep-1', 'title': '第1集', 'index': 0, 'flag': '主线'},
              {'id': 'ep-2', 'title': '第2集', 'index': 1, 'flag': '主线'},
            ],
          },
          'pan_cleanup_temp' || 'end_yield_for_seek' => <String, Object?>{},
          _ => <String, Object?>{},
        };
  });

  tearDown(() {
    Device.overrideKind(null);
    debugPlayerSkipOpenForProbe = false;
    SourinApi.debugSkipMarkerFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
    RemoteBridge.instance.stop();
    UiPrefs.debugResetForTest();
    PageTransitionStyleStore.syncFromPrefs();
  });

  testWidgets(
    '1. _exitPlayer 在 Navigator.pop 前立即停止轮询/定时器并局部冻结弹幕 Ticker',
    (tester) async {
      Device.overrideKind(DeviceKind.desktop);
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(_buildTestApp(navigatorKey: nav));
      await tester.pump();

      nav.currentState!.push<bool>(
        MaterialPageRoute<bool>(
          builder: (_) => const PlayerPage(
            provider: 'vod-fixture',
            id: 'work-1',
            title: '退出冻结验证',
            isTv: false,
            isTouchOnly: false,
          ),
        ),
      );
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.byType(PlayerPage), findsOneWidget);

      // 启动播放态与高频定时器 / 缓冲轮询器
      debugPlayerSetPlayingAndStartTimersForProbe(true);
      await tester.pump();
      expect(debugPlayerPlayingStateForProbe(), isTrue);
      expect(debugPlayerProgressTimerActiveForProbe(), isTrue);
      expect(debugPlayerBufferPollerRunningForProbe(), isTrue);
      expect(
        tester.widget<DanmakuOverlay>(find.byType(DanmakuOverlay)).playing,
        isTrue,
      );

      // 统计退场触发帧 PlayerPage 本体是否发生多余 setState 重建
      var playerPageRebuilds = 0;
      debugOnRebuildDirtyWidget = (element, _) {
        if (element.widget is PlayerPage) playerPageRebuilds++;
      };
      addTearDown(() => debugOnRebuildDirtyWidget = null);

      // 走生产返回出口 _exitPlayer()
      expect(debugPlayerBackForProbe(), isTrue);
      // 同步段立即生效（尚未推进完整 260ms 退场过渡）
      expect(debugPlayerIsExitingForProbe(), isTrue);
      expect(debugPlayerProgressTimerActiveForProbe(), isNull,
          reason: '_progressTimer 必须在 pop 前同步取消');
      expect(debugPlayerBufferPollerRunningForProbe(), isFalse,
          reason: '_bufferPoller 必须在 pop 前同步停止，禁止退场期间继续跨 FFI 读属性');
      expect(debugPlayerPlayingStateForProbe(), isFalse);

      // 推进退场首帧（40ms < 260ms）：PlayerPage 仍在树上做退场过渡，但 DanmakuOverlay.playing 已置 false
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      debugOnRebuildDirtyWidget = null;
      expect(find.byType(PlayerPage), findsOneWidget);
      expect(
        tester.widget<DanmakuOverlay>(find.byType(DanmakuOverlay)).playing,
        isFalse,
        reason: '退场动画期间 DanmakuOverlay.playing 必须立即变为 false 以停掉 60fps Ticker',
      );
      expect(playerPageRebuilds, 0,
          reason: '局部冻结弹幕 Ticker 不应触发整棵 PlayerPage 重建');

      // 走完剩余退场动画，确认路由干净卸载
      await tester.pump(Motion.base);
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(PlayerPage), findsNothing);
      await _drainPlayerTeardown(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '2. 全屏状态下点返回：仅恢复宿主窗口与标题栏，不弹退出全屏提示且不展开 DetailPage 侧栏',
    (tester) async {
      Device.overrideKind(DeviceKind.desktop);
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final fullScreenCalls = <bool>[];
      const wmChannel = MethodChannel('window_manager');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(wmChannel, (call) async {
        if (call.method == 'setFullScreen') {
          final args = call.arguments as Map<dynamic, dynamic>;
          fullScreenCalls.add(args['isFullScreen'] as bool);
        }
        if (call.method == 'isFullScreen' || call.method == 'isMaximized') {
          return false;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(wmChannel, null));

      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(_buildTestApp(navigatorKey: nav));
      await tester.pump();

      nav.currentState!.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const MediaPage(
            provider: 'vod-fixture',
            id: 'work-1',
            title: '全屏退出防重排测试',
            isTv: false,
            isTouchOnly: false,
          ),
        ),
      );
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.byType(MediaPage), findsOneWidget);

      Offstage detailOffstage() => tester.widget<Offstage>(
        find.ancestor(
          of: find.byType(DetailPage, skipOffstage: false),
          matching: find.byType(Offstage, skipOffstage: false),
        ).first,
      );

      // 初始窗口态：右侧 DetailPage 侧栏可见（offstage == false）
      expect(detailOffstage().offstage, isFalse);

      // ── 阳性对照：进入全屏 -> 按 Esc 仅退全屏（留在页面）⇒ 侧栏必须恢复展开且提示“退出全屏”
      await debugPlayerAwaitToggleFullscreenForProbe();
      await tester.pump();
      expect(detailOffstage().offstage, isTrue);
      expect(titleBarVisible.value, isFalse);
      expect(fullScreenCalls.last, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(detailOffstage().offstage, isFalse,
          reason: '阳性对照：留在页面内按 Esc 退出全屏时必须恢复右侧详情栏');
      expect(debugPlayerLastTip(), '退出全屏');

      // ── 修复验证：再次进入全屏 -> 点顶栏返回走 _exitPlayer() 直接离开页面
      await debugPlayerAwaitToggleFullscreenForProbe();
      await tester.pump();
      expect(detailOffstage().offstage, isTrue);
      expect(titleBarVisible.value, isFalse);
      expect(debugPlayerLastTip(), '全屏');
      fullScreenCalls.clear();

      var detailRebuildsDuringExit = 0;
      debugOnRebuildDirtyWidget = (element, _) {
        if (element.widget is DetailPage) detailRebuildsDuringExit++;
      };

      expect(debugPlayerBackForProbe(), isTrue);
      await tester.pump();

      // 退场首帧：已发出宿主窗口退全屏请求，但未弹“退出全屏”提示、未展开右侧 DetailPage
      expect(fullScreenCalls, [false]);
      expect(debugPlayerLastTip(), isNot('退出全屏'));
      expect(detailOffstage().offstage, isTrue,
          reason: '全屏返回退场期间严禁把即将销毁的 DetailPage 侧栏重新展开布局');

      // 模拟 macOS 宿主窗口在退场动画中途派发 leave-full-screen 事件
      final mediaState = tester.state(find.byType(MediaPage));
      (mediaState as WindowListener).onWindowLeaveFullScreen();
      await tester.pump(const Duration(milliseconds: 80));
      expect(detailOffstage().offstage, isTrue,
          reason: '退场中途收到 onWindowLeaveFullScreen 事件也不得重排展开侧栏');
      expect(detailRebuildsDuringExit, lessThanOrEqualTo(1));
      debugOnRebuildDirtyWidget = null;

      // 退场动画结束：MediaPage 彻底销毁，标题栏恢复可见且浅色，dispose 不重复发 setFullScreen(false)
      await tester.pump(Motion.base);
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(MediaPage), findsNothing);
      expect(titleBarVisible.value, isTrue);
      expect(titleBarDark.value, isFalse);
      expect(fullScreenCalls, [false],
          reason: 'dispose 幂等兜底不得重复发出第二次 setFullScreen(false)');

      await _drainPlayerTeardown(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '3. 路由转场快照：普通页面退场启用 SnapshotWidget 缓存，含原生视频纹理的播放页全程禁用 toImageSync',
    (tester) async {
      Device.overrideKind(DeviceKind.desktop);
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      const plainKey = ValueKey<String>('plain-route-body');
      final nav = GlobalKey<NavigatorState>();
      PageTransitionStyleStore.resetForTest(PageTransitionStyle.slideRight);
      await tester.pumpWidget(_buildTestApp(navigatorKey: nav));
      await tester.pump();

      // ── 阳性对照：普通页面退场期间 allowSnapshotting == true
      final plainRoute = MaterialPageRoute<void>(
        builder: (_) => const Scaffold(
          body: SizedBox.expand(key: plainKey, child: Text('普通二级页')),
        ),
      );
      nav.currentState!.push<void>(plainRoute);
      await tester.pump();
      await tester.pump(Motion.base + const Duration(milliseconds: 40));
      expect(routeHasLiveTexture(plainRoute), isFalse);

      nav.currentState!.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      final plainSnaps = tester
          .widgetList<SnapshotWidget>(
            find.ancestor(
              of: find.byKey(plainKey),
              matching: find.byType(SnapshotWidget),
            ),
          )
          .toList();
      expect(plainSnaps, isNotEmpty);
      expect(
        plainSnaps.any((s) => s.controller.allowSnapshotting),
        isTrue,
        reason: '阳性对照：不含原生纹理的普通路由退场应启用离屏快照缓存',
      );
      await tester.pump(Motion.base + const Duration(milliseconds: 50));

      // ── 播放页验证：覆盖 slideRight / fade / zoom 三种风格均禁用 allowSnapshotting
      for (final style in <PageTransitionStyle>[
        PageTransitionStyle.slideRight,
        PageTransitionStyle.fade,
        PageTransitionStyle.zoom,
      ]) {
        PageTransitionStyleStore.resetForTest(style);
        final playerRoute = MaterialPageRoute<bool>(
          builder: (_) => const PlayerPage(
            provider: 'vod-fixture',
            id: 'work-tex',
            title: '纹理路由退场验证',
            isTv: false,
            isTouchOnly: false,
          ),
        );
        nav.currentState!.push<bool>(playerRoute);
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(routeHasLiveTexture(playerRoute), isTrue,
            reason: '风格 ${style.name} 下播放路由必须标记含原生视频纹理');

        expect(debugPlayerBackForProbe(), isTrue);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 40));
        final playerSnaps = tester
            .widgetList<SnapshotWidget>(
              find.ancestor(
                of: find.byType(PlayerPage),
                matching: find.byType(SnapshotWidget),
              ),
            )
            .toList();
        expect(
          playerSnaps.every((s) => !s.controller.allowSnapshotting),
          isTrue,
          reason:
              '风格 ${style.name} 下含原生 Texture 的播放页退场必须禁用 allowSnapshotting，避免 UI 线程同步 toImageSync 卡顿',
        );
        await tester.pump(Motion.base + const Duration(milliseconds: 60));
        expect(find.byType(PlayerPage), findsNothing);
      }

      await _drainPlayerTeardown(tester);
      expect(tester.takeException(), isNull);
    },
  );

  test(
    '4. macOS 端 AppPlayer 启用 BackgroundPropertyNativePlayer 跨后台 Isolate 读取属性并帧后释放',
    () async {
      final mpvPath = _discoverSignedMacOsLibmpv();
      if (mpvPath == null) {
        // 无签名 libmpv 环境（如纯 Linux/Windows CI 未传路径）：验证无头回退创建与销毁不抛异常
        final fallback = AppPlayer();
        await fallback.pause();
        await fallback.dispose();
        return;
      }
      try {
        preloadMacOsMpvSiblingFrameworks(mpvPath);
        MediaKit.ensureInitialized(libmpv: mpvPath);
      } catch (_) {
        final fallback = AppPlayer();
        await fallback.pause();
        await fallback.dispose();
        return;
      }
      final player = AppPlayer(
        configuration: const PlayerConfiguration(vo: 'null', muted: true),
      );
      expect(
        player.platform,
        isA<BackgroundPropertyNativePlayer>(),
        reason: 'macOS 必须启用 BackgroundPropertyNativePlayer 消除主线程同步 mpv_get_property_string',
      );
      final native = player.platform! as BackgroundPropertyNativePlayer;
      await native.waitForPlayerInitialization;

      // 主线程 NativePlayer.lock 被锁住期间，后台属性读取仍可并行完成
      await NativePlayer.lock.synchronized(() async {
        final version = await native.getProperty('mpv-version');
        expect(version, contains('mpv'));
      });

      final closing = player.dispose();
      await expectLater(native.getProperty('mpv-version'), throwsStateError);
      await closing;
      expect(native.disposed, isTrue);
    },
  );
}

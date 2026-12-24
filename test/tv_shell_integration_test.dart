import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/shell.dart' show AppTab, ShellPage;
import 'package:sourin_spike/ui/app_scaffold.dart' show AppThemeHost;
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/shell_layouts/tv_side_rail_layout.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';

Widget _hostShell({
  ValueChanged<AppTab>? onTabChanged,
  String? coreError = 'core disabled in shell integration test',
}) {
  final theme = AppTheme.themeFor(Brightness.dark);
  return MaterialApp(
    theme: theme,
    builder: (_, child) => AppThemeHost(
      data: theme,
      child: ToastHost(child: child ?? const SizedBox.shrink()),
    ),
    home: ShellPage(
      coreError: coreError,
      coreDataDir: '/tmp/sourin-tv-test',
      onTabChanged: onTabChanged,
    ),
  );
}

void main() {
  setUp(() {
    UiPrefs.debugResetForTest();
    RemoteBridgeEvents.resetForTest();
    SourinCore.debugCallAsyncTransport = null;
    Device.overrideKind(DeviceKind.tv);
  });

  tearDown(() {
    Device.overrideKind(null);
    SourinCore.debugCallAsyncTransport = null;
    RemoteBridgeEvents.resetForTest();
    UiPrefs.debugResetForTest();
  });

  testWidgets('TV 模式 ShellPage 自动挂载左侧导航栏且无底部悬浮栏，切回触屏恢复底栏', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 720);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_hostShell());
    await tester.pumpAndSettle();

    expect(find.byKey(TvSideRailShellLayout.railContainerKey), findsOneWidget);
    expect(find.byKey(const ValueKey('shell-navigation-bar')), findsNothing);

    final initialRailSize = tester.getSize(
      find.byKey(TvSideRailShellLayout.railContainerKey),
    );
    expect(initialRailSize.width, TvSideRailShellLayout.collapsedWidth);

    Device.overrideKind(DeviceKind.touchOnly);
    await tester.pumpAndSettle();

    expect(find.byKey(TvSideRailShellLayout.railContainerKey), findsNothing);
    expect(find.byKey(const ValueKey('shell-navigation-bar')), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('TV 根路由 Back 键分层：内容区入侧栏自动展开 -> 上下仅高亮 -> Enter 切页 -> 首页二次 Back 提示退出', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 720);
    addTearDown(tester.view.reset);

    final switched = <AppTab>[];
    await tester.pumpWidget(_hostShell(onTabChanged: switched.add));
    await tester.pumpAndSettle();

    // 首次在内容区按 Back -> 进入左侧导航栏并展开
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    expect(
      tester.getSize(find.byKey(TvSideRailShellLayout.railContainerKey)).width,
      TvSideRailShellLayout.expandedWidth,
    );

    // 侧栏内按 ↓ 只移焦不自动切页
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(switched, isEmpty);

    // 按 Enter 确认切到 live Tab
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(switched, <AppTab>[AppTab.live]);

    // 在非首页侧栏按 Back -> 回到首页
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(switched.last, AppTab.home);

    // 在首页侧栏按 Back -> 弹「再按一次返回键退出」
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('再按一次返回键退出'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  test('RemoteLanPeer JSON 解析与 SourinApi 设备发现/身份上报调用', () async {
    final calls = <(String, Map<String, dynamic>?)>[];
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      calls.add((cmd, args));
      if (cmd == 'remote_set_device_info') {
        return <String, dynamic>{
          'running': true,
          'deviceId': 'dev-tv-1',
          'deviceName': '客厅 TV',
          'deviceType': 'tv',
        };
      }
      if (cmd == 'remote_discover_peers') {
        return <Map<String, dynamic>>[
          <String, dynamic>{
            'device_id': 'dev-tv-1',
            'device_name': '客厅 TV',
            'device_type': 'tv',
            'ip': '192.168.1.20',
            'port': 8642,
            'url': 'http://192.168.1.20:8642',
            'is_self': true,
          },
          <String, dynamic>{
            'device_id': 'dev-mac-1',
            'device_name': '源影 Mac',
            'device_type': 'desktop',
            'ip': '192.168.1.30',
            'port': 8642,
            'url': 'http://192.168.1.30:8642',
            'is_self': false,
          },
        ];
      }
      return null;
    };

    final status = await SourinApi.remoteSetDeviceInfo(
      deviceName: '客厅 TV',
      deviceType: 'tv',
    );
    expect(status.deviceId, 'dev-tv-1');
    expect(status.deviceName, '客厅 TV');
    expect(status.deviceType, 'tv');

    final peers = await SourinApi.remoteDiscoverPeers(timeoutMs: 400);
    expect(peers, hasLength(2));
    expect(peers[0].isSelf, isTrue);
    expect(peers[1].deviceType, 'desktop');
    expect(peers[1].url, 'http://192.168.1.30:8642');
    expect(calls.map((c) => c.$1).toList(), <String>[
      'remote_set_device_info',
      'remote_discover_peers',
    ]);
  });
}

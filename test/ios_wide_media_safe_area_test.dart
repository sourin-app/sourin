@Tags(['native-media'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/cache_page.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/media_page.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';

void main() {
  setUpAll(() {
    final native = File(Platform.environment['SOURIN_TEST_LIBMPV'] ??
        'build/windows/x64/libmpv/libmpv-2.dll');
    MediaKit.ensureInitialized(libmpv: native.absolute.path);
  });

  testWidgets('横屏分栏避让两侧，进入和退出全屏复用播放器', (tester) async {
    final root = Directory.systemTemp.createTempSync('sourin-wide-media-');
    CachePage.debugScanRootOverride = root.path;
    Device.overrideKind(DeviceKind.touchOnly);
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = true;
    addTearDown(() {
      RemoteBridge.instance.stop();
      debugPlayerSkipOpenForProbe = false;
      Device.overrideKind(null);
      CachePage.debugScanRootOverride = null;
      root.deleteSync(recursive: true);
    });
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1024, 600);
    tester.view.padding = const FakeViewPadding(left: 54, right: 36, bottom: 21);
    tester.view.viewPadding = tester.view.padding;
    addTearDown(tester.view.reset);
    final theme = AppTheme.themeFor(Brightness.light);
    await tester.pumpWidget(MaterialApp(
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: const MediaPage(
        provider: 'fixture',
        id: 'film',
        title: '横屏验收',
        isTouchOnly: true,
      ),
    ));
    await tester.pump();
    final player = find.byType(PlayerPage);
    final detail = find.byType(DetailPage);
    final state = tester.state(player);
    expect(tester.getRect(player).left, 54);
    expect(tester.getRect(detail).right, lessThanOrEqualTo(1024 - 36));

    expect(debugPlayerSetFullscreenForProbe(true), isTrue);
    tester.view.physicalSize = const Size(1024, 601);
    await tester.pump();
    expect(tester.state(player), same(state));
    expect(tester.getRect(player).left, 0);
    expect(tester.getRect(player).right, 1024);
    expect(detail, findsNothing);

    expect(debugPlayerSetFullscreenForProbe(false), isTrue);
    tester.view.physicalSize = const Size(1024, 600);
    await tester.pump();
    expect(tester.state(player), same(state));
    expect(tester.getRect(player).left, 54);
    expect(tester.getRect(detail).right, lessThanOrEqualTo(1024 - 36));
    await tester.pumpWidget(const SizedBox.shrink());
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(seconds: 3));
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}

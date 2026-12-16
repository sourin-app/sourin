import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/shell.dart' show usesCustomTitleBarForPlatform;
import 'package:sourin_spike/ui/widgets/pan_web_login.dart';
import 'package:sourin_spike/ui/widgets/window_frame.dart';

void main() {
  tearDown(() => Device.overrideKind(null));

  testWidgets(
    'iOS 首次读取和启动初始化都选用触控交互',
    (tester) async {
      expect(Device.kind, DeviceKind.touchOnly);
      Device.overrideKind(null);
      await Device.init();
      expect(await Device.detectViaPlatform(), DeviceKind.touchOnly);
      expect(Device.isTouchOnly, isTrue);
      expect(Device.isDesktop, isFalse);
      expect(Device.isTv, isFalse);
      expect(Device.showsHints, isFalse);
      expect(hintsFor(), isEmpty);
      expect(hintsFor(isLive: true), isEmpty);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'iOS 隐藏桌面网页登录入口并直接渲染窗口内容',
    (tester) async {
      await Device.init();
      expect(PanWebLoginSpec.of(PanWebLoginSpec.all.keys.first), isNull);
      expect(await panWebviewRuntimeAvailable(), isFalse);
      expect(usesCustomTitleBarForPlatform(), isFalse);
      expect(usesCustomWindowFrameForPlatform(), isFalse);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        const MaterialApp(
          home: WindowFrame(
            isFullscreen: false,
            backdrop: Color(0xFF112233),
            child: SizedBox.expand(),
          ),
        ),
      );
      expect(tester.getSize(find.byType(WindowFrame)), const Size(390, 844));
      expect(find.byType(ClipRRect), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );
}

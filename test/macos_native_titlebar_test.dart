import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/shell.dart'
    show
        SourinApp,
        desktopWindowOptionsForPlatform,
        usesCustomTitleBarForPlatform;
import 'package:sourin_spike/ui/titlebar_visibility.dart';
import 'package:sourin_spike/ui/widgets/window_frame.dart';
import 'package:window_manager/window_manager.dart';

import 'support/follow_fixture.dart';

void main() {
  setUp(() {
    UiPrefs.debugResetForTest();
    Device.overrideKind(DeviceKind.touchOnly);
    SourinCore.debugCallAsyncTransport = followFixtureTransport;
    titleBarVisible.value = true;
    titleBarDark.value = false;
  });

  tearDown(() {
    Device.overrideKind(null);
    SourinCore.debugCallAsyncTransport = null;
    titleBarVisible.value = true;
    titleBarDark.value = false;
    UiPrefs.debugResetForTest();
  });

  test('macOS keeps native title bar options while Windows keeps custom bar', () {
    expect(
      usesCustomTitleBarForPlatform(platformOverride: TargetPlatform.macOS),
      isFalse,
    );
    expect(
      usesCustomTitleBarForPlatform(platformOverride: TargetPlatform.windows),
      isTrue,
    );
    expect(
      usesCustomWindowFrameForPlatform(platformOverride: TargetPlatform.macOS),
      isFalse,
    );
    expect(
      usesCustomWindowFrameForPlatform(
        platformOverride: TargetPlatform.windows,
      ),
      isTrue,
    );

    final macOptions = desktopWindowOptionsForPlatform(
      size: const Size(1280, 800),
      customTitleBar: false,
    );
    expect(macOptions.titleBarStyle, isNull);
    expect(macOptions.backgroundColor, isNull);
    expect(macOptions.minimumSize, const Size(900, 600));
    expect(macOptions.center, isTrue);
    expect(macOptions.title, '源影');

    final winOptions = desktopWindowOptionsForPlatform(
      size: const Size(1280, 800),
      customTitleBar: true,
    );
    expect(winOptions.titleBarStyle, TitleBarStyle.hidden);
    expect(winOptions.backgroundColor, Colors.transparent);
    expect(winOptions.minimumSize, const Size(900, 600));
    expect(winOptions.center, isTrue);
    expect(winOptions.title, '源影');
  });

  testWidgets(
    'macOS does not render custom caption controls or transparent window frame',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(tester.view.reset);
      final calls = <String>[];
      const channel = MethodChannel('window_manager');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (call) async {
          calls.add(call.method);
          return false;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );

      await tester.pumpWidget(
        const SourinApp(coreError: 'isolated macOS titlebar check'),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('shell-window-minimize')), findsNothing);
      expect(find.byKey(const ValueKey('shell-window-maximize')), findsNothing);
      expect(find.byKey(const ValueKey('shell-window-close')), findsNothing);
      expect(calls, isNot(contains('setBackgroundColor')));
      expect(calls, isNot(contains('isMaximized')));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'macOS WindowFrame passes child through without ClipRRect or backdrop',
    (tester) async {
      const marker = Color(0xFFFF00FF);
      await tester.pumpWidget(
        const MaterialApp(
          home: SizedBox(
            width: 200,
            height: 200,
            child: WindowFrame(
              isFullscreen: false,
              backdrop: marker,
              child: ColoredBox(color: Color(0xFF112233)),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(ClipRRect), findsNothing);
      final boxes = tester.widgetList<ColoredBox>(find.byType(ColoredBox));
      expect(boxes.any((b) => b.color == marker), isFalse);
      expect(boxes.any((b) => b.color == const Color(0xFF112233)), isTrue);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'Windows keeps rendering the custom caption bar controls',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(tester.view.reset);
      const channel = MethodChannel('window_manager');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (call) async => call.method == 'isMaximized' ? false : null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );

      await tester.pumpWidget(
        const SourinApp(coreError: 'isolated Windows titlebar check'),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('shell-window-minimize')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('shell-window-maximize')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('shell-window-close')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}

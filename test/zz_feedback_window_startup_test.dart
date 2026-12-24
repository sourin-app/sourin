import 'dart:io';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/shell.dart'
    show SourinApp, showDesktopWindowForTest;
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/titlebar_visibility.dart';
import 'package:sourin_spike/ui/tokens.dart';

import 'support/follow_fixture.dart';

Finder _caption(String name) => find.byKey(ValueKey('shell-window-$name'));

bool _ownsPrimaryFocus(Finder caption) {
  final focusContext = FocusManager.instance.primaryFocus?.context;
  if (focusContext == null) return false;
  final focusedElement = find.byElementPredicate(
    (element) => identical(element, focusContext),
  );
  return find
      .ancestor(of: focusedElement, matching: caption)
      .evaluate()
      .isNotEmpty;
}

final _focusTransitions = <String>[];

void _recordFocusTransition() {
  if (_focusTransitions.length < 48) {
    final focus = FocusManager.instance.primaryFocus;
    _focusTransitions.add(
      'phase=${WidgetsBinding.instance.schedulerPhase.name} '
      'primary=$focus scope=${focus is FocusScopeNode}',
    );
  }
}

String _focusDiagnostics() {
  final primary = FocusManager.instance.primaryFocus;
  final ancestors = <String>[];
  primary?.context?.visitAncestorElements((element) {
    ancestors.add('${element.widget.runtimeType} key=${element.widget.key}');
    return true;
  });
  return 'transitions=$_focusTransitions\n'
      'primary=$primary context=${primary?.context}\n'
      'ancestors=$ancestors\n${FocusManager.instance.toStringDeep()}';
}

bool _paintsFocusRing(WidgetTester tester, Finder caption) {
  final colors = miuix.MiuixTheme.of(tester.element(caption)).colors;
  final expectedFill = colors.onSurface.withValues(alpha: 0.08);
  final boxes = tester.renderObjectList<RenderDecoratedBox>(
    find.descendant(of: caption, matching: find.byType(DecoratedBox)),
  );
  // 聚焦态不得绘制主色边框
  final hasPrimaryBorder = boxes.any((box) {
    final decoration = box.decoration;
    return decoration is BoxDecoration &&
        decoration.border != null &&
        decoration.border!.top.color == colors.primary &&
        decoration.border!.top.width > 0;
  });
  if (hasPrimaryBorder) return false;
  return boxes.any((box) {
    final decoration = box.decoration;
    return decoration is BoxDecoration &&
        decoration.border == null &&
        decoration.color == expectedFill;
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const window = MethodChannel('window_manager');
  const startup = MethodChannel('sourin/window_startup');
  final methods = <MethodCall>[];
  late FocusHighlightStrategy previousStrategy;

  setUp(() {
    UiPrefs.debugResetForTest();
    // Reuse the production error shell; never initialize a real core/profile,
    // remote bridge or platform window during these widget/channel checks.
    Device.overrideKind(DeviceKind.touchOnly);
    SourinCore.debugCallAsyncTransport = followFixtureTransport;
    titleBarVisible.value = true;
    titleBarDark.value = false;
    previousStrategy = FocusManager.instance.highlightStrategy;
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    methods.clear();
    _focusTransitions.clear();
    FocusManager.instance.addListener(_recordFocusTransition);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(window, (call) async {
      methods.add(call);
      return ['isMinimized', 'isMaximized'].contains(call.method)
          ? false
          : null;
    });
    messenger.setMockMethodCallHandler(startup, (call) async {
      methods.add(call);
      return null;
    });
  });

  tearDown(() {
    FocusManager.instance.removeListener(_recordFocusTransition);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(window, null);
    messenger.setMockMethodCallHandler(startup, null);
    FocusManager.instance.highlightStrategy = previousStrategy;
    RemoteBridge.instance.stop();
    Device.overrideKind(null);
    SourinCore.debugCallAsyncTransport = null;
    titleBarDark.value = false;
    titleBarVisible.value = true;
    UiPrefs.debugResetForTest();
  });

  test(
    'real startup helper uses the platform-specific channel contract',
    () async {
      await showDesktopWindowForTest();
      if (Platform.isWindows) {
        expect(methods.map((call) => call.method), ['showInactive']);
        expect(methods.single.arguments, isNull);
      } else if (Platform.isLinux || Platform.isMacOS) {
        expect(methods.map((call) => call.method), [
          'isMinimized',
          'show',
          'focus',
        ]);
      } else {
        expect(methods, isEmpty);
      }
    },
  );

  test(
    'Windows never falls back to an activating plugin on channel failure',
    () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(startup, (call) async {
        methods.add(call);
        throw PlatformException(code: 'startup-test');
      });
      messenger.setMockMethodCallHandler(window, (call) async {
        methods.add(call);
        if (call.method == 'focus') throw PlatformException(code: 'focus-test');
        return call.method == 'isMinimized' ? false : null;
      });
      if (Platform.isWindows) {
        await showDesktopWindowForTest();
        expect(methods.map((call) => call.method), ['showInactive']);
      } else if (Platform.isLinux || Platform.isMacOS) {
        await expectLater(
          showDesktopWindowForTest(),
          throwsA(isA<PlatformException>()),
        );
        expect(methods.map((call) => call.method), [
          'isMinimized',
          'show',
          'focus',
        ]);
      } else {
        await showDesktopWindowForTest();
        expect(methods, isEmpty);
      }
    },
  );

  for (final dark in [false, true]) {
    testWidgets(
      'caption preserves seed and keyboard/remote activation / dark=$dark',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);
        titleBarDark.value = dark;
        await tester.pumpWidget(const SourinApp(coreError: 'isolated fixture'));
        // Wait for the route startup callbacks and their bounded priming
        // retries; inspect the actual focus target produced by the app.
        await tester.pumpAndSettle();

        // Observe the real primed focus and painted border, not a test-side flag.
        expect(
          _ownsPrimaryFocus(_caption('minimize')),
          isTrue,
          reason: _focusDiagnostics(),
        );
        expect(_paintsFocusRing(tester, _caption('minimize')), isFalse);
        expect(
          find.descendant(
            of: _caption('minimize'),
            matching: find.byType(miuix.MiuixIconButton),
          ),
          findsOneWidget,
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(_ownsPrimaryFocus(_caption('maximize')), isTrue);
        expect(_paintsFocusRing(tester, _caption('maximize')), isTrue);

        for (final key in [
          LogicalKeyboardKey.enter,
          LogicalKeyboardKey.space,
          LogicalKeyboardKey.select,
        ]) {
          final before = methods
              .where((call) => call.method == 'maximize')
              .length;
          await tester.sendKeyEvent(
            key,
            platform: key == LogicalKeyboardKey.select ? 'android' : 'windows',
          );
          await tester.pumpAndSettle();
          expect(
            methods.where((call) => call.method == 'maximize').length,
            before + 1,
          );
          expect(_ownsPrimaryFocus(_caption('maximize')), isTrue);
        }

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(100, 100));
        await mouse.moveTo(const Offset(200, 200));
        await tester.pumpAndSettle();
        expect(_ownsPrimaryFocus(_caption('maximize')), isTrue);
        expect(_paintsFocusRing(tester, _caption('maximize')), isFalse);
        final beforeClick = methods
            .where((call) => call.method == 'minimize')
            .length;
        await mouse.moveTo(tester.getCenter(_caption('minimize')));
        await mouse.down(tester.getCenter(_caption('minimize')));
        await mouse.up();
        await tester.pumpAndSettle();
        expect(
          methods.where((call) => call.method == 'minimize').length,
          beforeClick + 1,
        );
        expect(_paintsFocusRing(tester, _caption('minimize')), isFalse);

        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();
        expect(
          _ownsPrimaryFocus(_caption('minimize')),
          isTrue,
          reason: _focusDiagnostics(),
        );
        expect(_paintsFocusRing(tester, _caption('minimize')), isTrue);

        // Changing only the key-routing device fixture does not rebuild the
        // app/remote host. Exercise the existing early directional handler.
        for (final kind in [DeviceKind.desktop, DeviceKind.tv]) {
          Device.overrideKind(kind);
          await tester.pumpAndSettle();
          if (!_ownsPrimaryFocus(_caption('minimize'))) {
            Focus.of(
              tester.element(
                find.descendant(
                  of: _caption('minimize'),
                  matching: find.byType(DecoratedBox),
                ).first,
              ),
            ).requestFocus();
            await tester.pumpAndSettle();
          }
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
          await tester.pumpAndSettle();
          expect(_ownsPrimaryFocus(_caption('maximize')), isTrue);
          expect(_paintsFocusRing(tester, _caption('maximize')), isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
          await tester.pumpAndSettle();
          expect(
            _ownsPrimaryFocus(_caption('minimize')),
            isTrue,
            reason: _focusDiagnostics(),
          );
        }
        Device.overrideKind(DeviceKind.touchOnly);
        await tester.pumpAndSettle();

        await mouse.removePointer();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        RemoteBridge.instance.stop();
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );
  }
}

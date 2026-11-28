import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/shell.dart' show SourinApp, ShellPage;
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/widgets/motion_prefs.dart';

import 'support/follow_fixture.dart';

// The actual application root must carry native preferences into descendants.
// Only the platform transport is replaced; no system settings are changed.
const _channel = MethodChannel('sourin/windows_motion');

Future<void> _notify(WidgetTester tester, bool reduced) async {
  final done = Completer<void>();
  tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    _channel.name,
    const StandardMethodCodec().encodeMethodCall(
      MethodCall('changed', reduced),
    ),
    (_) => done.complete(),
  );
  await done.future;
  await tester.pump();
}

Duration _duration(WidgetTester tester) => MotionPrefs.duration(
  tester.element(find.byType(ShellPage)),
  const Duration(milliseconds: 180),
);

Future<void> _mount(
  WidgetTester tester, {
  bool initiallyReduced = false,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 800);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    SourinApp(coreError: '隔离动画验收', windowsReduceMotion: initiallyReduced),
  );
  await tester.pumpAndSettle();
  RemoteBridge.instance.stop();
  expect(tester.takeException(), isNull);
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    RemoteBridge.instance.stop();
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final reads = <String>[];
  setUp(() {
    UiPrefs.debugResetForTest();
    Device.overrideKind(DeviceKind.desktop);
    SourinCore.debugCallAsyncTransport = followFixtureTransport;
    reads.clear();
    messenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (call) async => call.method == 'isMaximized' ? false : null,
    );
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    messenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      null,
    );
    Device.overrideKind(null);
    SourinCore.debugCallAsyncTransport = null;
    UiPrefs.debugResetForTest();
  });

  testWidgets('Windows system reduction reaches the actual application root', (
    tester,
  ) async {
    messenger.setMockMethodCallHandler(_channel, (call) async {
      reads.add(call.method);
      return true;
    });
    await _mount(tester);
    expect(_duration(tester), Duration.zero);
    expect(reads, ['getReduceMotion']);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows startup preference applies before a slow refresh', (
    tester,
  ) async {
    final pending = Completer<bool>();
    messenger.setMockMethodCallHandler(_channel, (_) => pending.future);
    await _mount(tester, initiallyReduced: true);
    expect(_duration(tester), Duration.zero);
    await tester.pump(const Duration(seconds: 2));
    expect(_duration(tester), Duration.zero);
    pending.complete(false);
    await tester.pump();
    expect(
      _duration(tester),
      Duration.zero,
      reason: 'A response arriving after the timeout must remain retired.',
    );
    await _notify(tester, false);
    expect(_duration(tester), const Duration(milliseconds: 180));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows initial read can finish after application disposal', (
    tester,
  ) async {
    final pending = Completer<bool>();
    messenger.setMockMethodCallHandler(_channel, (_) => pending.future);
    await _mount(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    pending.complete(true);
    await tester.pump();
    await _notify(tester, true);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows changes update mounted pages without replacing state', (
    tester,
  ) async {
    messenger.setMockMethodCallHandler(_channel, (_) async => false);
    await _mount(tester);
    final page = tester.element(find.byType(ShellPage));
    expect(_duration(tester), const Duration(milliseconds: 180));
    await _notify(tester, true);
    expect(_duration(tester), Duration.zero);
    await _notify(tester, false);
    expect(_duration(tester), const Duration(milliseconds: 180));
    expect(tester.element(find.byType(ShellPage)), same(page));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows notification wins over a delayed initial read', (
    tester,
  ) async {
    final pending = Completer<bool>();
    messenger.setMockMethodCallHandler(_channel, (_) => pending.future);
    await _mount(tester);
    await _notify(tester, true);
    pending.complete(false);
    await tester.pump();
    expect(_duration(tester), Duration.zero);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows native false preserves engine accessibility reduction', (
    tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    messenger.setMockMethodCallHandler(_channel, (_) async => false);
    await _mount(tester);
    expect(_duration(tester), Duration.zero);
    await _notify(tester, false);
    expect(_duration(tester), Duration.zero);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows preference read failure leaves the application usable', (
    tester,
  ) async {
    messenger.setMockMethodCallHandler(_channel, (_) async {
      throw PlatformException(code: 'system_preferences_unavailable');
    });
    await _mount(tester);
    expect(_duration(tester), const Duration(milliseconds: 180));
    await _notify(tester, true);
    expect(_duration(tester), Duration.zero);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}

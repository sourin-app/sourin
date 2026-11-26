import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/app_dialog_shell.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/overlay_motion.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/shell.dart' show SourinApp;
import 'package:sourin_spike/ui/titlebar_visibility.dart';

import 'support/follow_fixture.dart';

Future<FocusNode> _open(
  WidgetTester tester, {
  required Brightness brightness,
  bool busy = false,
  bool autofocusEditor = false,
}) async {
  final caption = FocusNode(debugLabel: 'desktop caption');
  addTearDown(caption.dispose);
  final theme = AppTheme.themeFor(brightness);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      builder: (_, child) => AppThemeHost(
        data: theme,
        child: Column(
          children: [
            SizedBox(
              height: 40,
              child: Focus(
                focusNode: caption,
                autofocus: true,
                child: const Text('窗口标题栏'),
              ),
            ),
            Expanded(child: child!),
          ],
        ),
      ),
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ui.TextButton(
              onPressed: () => showAppDialog<void>(
                context: context,
                builder: (dialogContext) => AppDialogShell(
                  title: '样本源 · 请求记录',
                  fill: false,
                  closeEnabled: !busy,
                  onClose: () => Navigator.of(dialogContext).pop(),
                  child: autofocusEditor
                      ? const TextField(autofocus: true)
                      : const Text('首页请求已完成'),
                ),
              ),
              child: const Text('请求详情'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  caption.requestFocus();
  await tester.pump();
  expect(caption.hasPrimaryFocus, isTrue);
  await tester.tap(find.text('请求详情'));
  await tester.pumpAndSettle();
  expect(find.text('样本源 · 请求记录'), findsOneWidget);
  return caption;
}

bool _focusInsideDialog() {
  var inside = false;
  FocusManager.instance.primaryFocus?.context?.visitAncestorElements((element) {
    if (element.widget is AppDialogShell) inside = true;
    return !inside;
  });
  return inside;
}

void main() {
  testWidgets('Windows production caption yields to information dialog', (
    tester,
  ) async {
    UiPrefs.debugResetForTest();
    Device.overrideKind(DeviceKind.touchOnly);
    SourinCore.debugCallAsyncTransport = followFixtureTransport;
    titleBarVisible.value = true;
    const channel = MethodChannel('window_manager');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      return call.method == 'isMaximized' ? false : null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      Device.overrideKind(null);
      SourinCore.debugCallAsyncTransport = null;
      UiPrefs.debugResetForTest();
    });
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SourinApp(coreError: '隔离键盘验收'));
    await tester.pumpAndSettle();
    final caption = find.byKey(const ValueKey('shell-window-minimize'));
    expect(caption, findsOneWidget);
    final originalFocus = FocusManager.instance.primaryFocus;
    expect(originalFocus, isNotNull);
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    final result = showAppDialog<void>(
      context: navigator.overlay!.context,
      builder: (context) => AppDialogShell(
        title: '实际应用请求记录',
        fill: false,
        onClose: () => Navigator.of(context).pop(),
        child: const Text('首页请求已完成'),
      ),
    );
    await tester.pumpAndSettle();
    expect(_focusInsideDialog(), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(_focusInsideDialog(), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await result;
    expect(find.text('实际应用请求记录'), findsNothing);
    expect(FocusManager.instance.primaryFocus, same(originalFocus));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  for (final brightness in Brightness.values) {
    testWidgets('Windows $brightness information dialog handles first Esc', (
      tester,
    ) async {
      final caption = await _open(tester, brightness: brightness);
      expect(caption.hasFocus, isFalse);
      expect(_focusInsideDialog(), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('样本源 · 请求记录'), findsNothing);
      expect(_focusInsideDialog(), isFalse);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

    testWidgets('Windows $brightness dialog contains forward and reverse Tab', (
      tester,
    ) async {
      final caption = await _open(tester, brightness: brightness);
      for (var index = 0; index < 4; index++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(caption.hasFocus, isFalse);
        expect(_focusInsideDialog(), isTrue);
      }
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(_focusInsideDialog(), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('样本源 · 请求记录'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }

  testWidgets('Windows busy information dialog keeps keyboard within modal', (
    tester,
  ) async {
    final caption = await _open(
      tester,
      brightness: Brightness.light,
      busy: true,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(find.text('样本源 · 请求记录'), findsOneWidget);
    expect(caption.hasFocus, isFalse);
    expect(_focusInsideDialog(), isTrue);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows dialog preserves intentional editor autofocus', (
    tester,
  ) async {
    await _open(tester, brightness: Brightness.light, autofocusEditor: true);
    final editor = tester.widget<EditableText>(find.byType(EditableText));
    expect(editor.focusNode.hasFocus, isTrue);
    await tester.enterText(find.byType(TextField), '未保存草稿');
    await tester.pump();
    expect(editor.controller.text, '未保存草稿');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('样本源 · 请求记录'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}

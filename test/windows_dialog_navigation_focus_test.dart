import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/app_tray.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/shell.dart' show SourinApp;
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/spatial_nav.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/settings/source_manager_page.dart';
import 'package:sourin_spike/ui/settings/theme_page.dart';
import 'package:sourin_spike/ui/settings_page.dart';
import 'package:sourin_spike/ui/titlebar_visibility.dart';
import 'package:sourin_spike/ui/widgets/app_dialog_shell.dart';
import 'package:sourin_spike/ui/widgets/app_miuix_dialog_host.dart';
import 'package:sourin_spike/ui/widgets/settings_kit.dart';
import 'package:sourin_spike/ui/widgets/settings_sub_page.dart';

import 'support/follow_fixture.dart';
import 'support/windows_shell_fixture.dart';

Future<List<String>> _mount(WidgetTester tester, {bool ready = false}) async {
  UiPrefs.debugResetForTest();
  Device.overrideKind(DeviceKind.desktop);
  SourinCore.debugCallAsyncTransport = (command, args) async =>
      switch (command) {
        'list_plugins' => {'plugins': <Object>[], 'failed': <Object>[]},
        'remote_status_cmd' => {'running': false},
        'remote_auto_start' => false,
        'list_skip_markers' ||
        'restore_failures' ||
        'global_proxy_migration_choices' ||
        'list_history' ||
        'get_provider_order' => <Object>[],
        'list_tvbox_sources' => {'sources': <Object>[]},
        'list_plugin_sources' ||
        'list_proxy_configs' ||
        'source_discovery_status' ||
        'source_catalog_get' ||
        'tvbox_update_schedule_get' => <String, Object?>{},
        _ => followFixtureTransport(command, args),
      };
  titleBarVisible.value = true;
  final calls = <String>[];
  const channel = MethodChannel('window_manager');
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    calls.add(call.method);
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
  await tester.pumpWidget(SourinApp(coreError: ready ? null : '隔离键盘验收'));
  await tester.pumpAndSettle();
  // The application singleton outlives widget disposal; stop its test polling.
  RemoteBridge.instance.stop();
  return calls;
}

bool _focusInsideDialog() {
  var inside = false;
  FocusManager.instance.primaryFocus?.context?.visitAncestorElements((e) {
    if (e.widget is AppDialogShell) inside = true;
    return !inside;
  });
  return inside;
}

bool _focusInsideMiuixDialog() {
  var inside = false;
  FocusManager.instance.primaryFocus?.context?.visitAncestorElements((e) {
    if (e.widget is AppMiuixDialogHost) inside = true;
    return !inside;
  });
  return inside;
}

void main() {
  testWidgets(
    'Windows preview return stays live through native motion changes',
    (tester) async {
      useWindowsShellPlatform();
      const motion = MethodChannel('sourin/windows_motion');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(motion, (_) async => false);
      addTearDown(() => messenger.setMockMethodCallHandler(motion, null));
      await _mount(tester, ready: true);
      await tester.tap(find.text('设置').last);
      await tester.pumpAndSettle();
      final preview = find.text('试试页面切换');
      await tester.scrollUntilVisible(
        preview,
        400,
        scrollable: find
            .descendant(
              of: find.byType(SettingsPage),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.ensureVisible(preview);
      await tester.pumpAndSettle();

      Future<void> visitAndReturn() async {
        await tester.tap(preview, kind: PointerDeviceKind.mouse);
        for (var frame = 0; frame < 40; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        primeFocus();
        await tester.pumpAndSettle();
        expect(find.text('动画预览'), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.text('动画预览'), findsNothing);
        // A settled route must not keep showing its transition snapshot.
        for (final snapshot in tester.widgetList<SnapshotWidget>(
          find.byType(SnapshotWidget),
        )) {
          expect(snapshot.controller.allowSnapshotting, isFalse);
        }
      }

      await visitAndReturn();
      for (final reduced in [true, false, true, false]) {
        final delivered = Completer<void>();
        messenger.handlePlatformMessage(
          motion.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('changed', reduced),
          ),
          (_) => delivered.complete(),
        );
        await delivered.future;
        await tester.pumpAndSettle();
        expect(
          find.textContaining('系统已关闭动态效果'),
          reduced ? findsOneWidget : findsNothing,
        );
        await visitAndReturn();
        expect(tester.takeException(), isNull);
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  for (final reduced in [false, true]) {
    testWidgets(
      'Windows settings preview receives Escape after deferred focus reduced=$reduced',
      (tester) async {
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            FakeAccessibilityFeatures(disableAnimations: reduced);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        await _mount(tester, ready: true);
        await tester.tap(find.text('设置').last);
        await tester.pumpAndSettle();
        final preview = find.text('试试页面切换');
        await tester.scrollUntilVisible(
          preview,
          400,
          scrollable: find
              .descendant(
                of: find.byType(SettingsPage),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await tester.ensureVisible(preview);
        await tester.pumpAndSettle();
        await tester.tap(preview, kind: PointerDeviceKind.mouse);
        // Pump the intermediate frames too: the observer retries during route
        // entry, not only after the page has settled.
        for (var frame = 0; frame < 40; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        await tester.pumpAndSettle();
        expect(find.text('动画预览'), findsOneWidget);
        // Resolve a late priming attempt as seen in the guest trace.
        primeFocus();
        await tester.pumpAndSettle();
        final focus = FocusManager.instance.primaryFocus;
        var insidePage = false;
        focus?.context?.visitAncestorElements((element) {
          if (element.widget is SettingsSubPage) insidePage = true;
          return !insidePage;
        });
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        final returned = find.text('动画预览').evaluate().isEmpty;
        final focusDescription = focus.toString();
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
        expect(
          insidePage,
          isTrue,
          reason:
              'New page must receive keyboard input; focus was $focusDescription',
        );
        expect(returned, isTrue, reason: 'Escape must return to settings');
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );
  }

  testWidgets(
    'Windows settings navigation keeps repeated close dialog focus above covered pages',
    (tester) async {
      await _mount(tester, ready: true);
      await tester.tap(find.text('设置').last);
      await tester.pumpAndSettle();
      final appearance = find.byWidgetPredicate(
        (widget) => widget is SettingsEntryRow && widget.title == '外观',
      );
      await tester.scrollUntilVisible(
        appearance,
        400,
        scrollable: find
            .descendant(
              of: find.byType(SettingsPage),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();
      expect(appearance.hitTestable(), findsOneWidget);
      await tester.tap(appearance);
      await tester.pumpAndSettle();
      expect(find.byType(ThemeSettingsPage), findsOneWidget);
      final focusStayedInside = <bool>[];
      final escaped = <bool>[];
      for (final label in ['跟随系统', '深色', '深色', '跟随系统']) {
        await tester.tap(find.text(label).first);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('shell-window-close')));
        AppTray.instance.onWindowClose();
        await tester.pumpAndSettle();
        // Real windows keep receiving later frames after the route settles.
        // Drain the navigation observer's deferred focus attempts as well.
        for (var frame = 0; frame < 12; frame++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        focusStayedInside.add(_focusInsideMiuixDialog());
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        final closed = find.text('要关闭还是彻底退出？').evaluate().isEmpty;
        escaped.add(closed);
        if (!closed) {
          await tester.tap(find.text('取消'));
          await tester.pumpAndSettle();
        }
      }
      AppTray.instance.onWindowClose();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      focusStayedInside.add(_focusInsideMiuixDialog());
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      focusStayedInside.add(_focusInsideMiuixDialog());
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      final keyboardCanceled = find.text('要关闭还是彻底退出？').evaluate().isEmpty;
      if (!keyboardCanceled) {
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(focusStayedInside, everyElement(isTrue));
      expect(escaped, everyElement(isTrue));
      expect(keyboardCanceled, isTrue);
      expect(AppTray.instance.action, CloseAction.ask);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'Windows repeated close dialogs retain keyboard after theme changes',
    (tester) async {
      await _mount(tester);
      final navigator = AppTray.navigatorKey.currentState!;
      navigator.push(
        MaterialPageRoute<void>(builder: (_) => const ThemeSettingsPage()),
      );
      await tester.pumpAndSettle();
      final closedStates = <bool>[];
      for (final label in ['跟随系统', '深色', '跟随系统']) {
        await tester.tap(find.text(label).first);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('shell-window-close')));
        AppTray.instance.onWindowClose();
        await tester.pumpAndSettle();
        expect(find.text('要关闭还是彻底退出？'), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        final closed = find.text('要关闭还是彻底退出？').evaluate().isEmpty;
        closedStates.add(closed);
        if (!closed) {
          await tester.tap(find.text('取消'));
          await tester.pumpAndSettle();
        }
      }
      expect(closedStates, [true, true, true]);
      expect(AppTray.instance.action, CloseAction.ask);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  for (final mode in [AppThemeMode.light, AppThemeMode.dark]) {
    testWidgets('Windows $mode close dialog Esc cancels without remembering', (
      tester,
    ) async {
      final calls = await _mount(tester);
      AppTheme.setMode(mode);
      notifyThemeChanged();
      await tester.pumpAndSettle();
      AppTray.instance.onWindowClose();
      await tester.pumpAndSettle();
      expect(find.text('要关闭还是彻底退出？'), findsOneWidget);
      await tester.tapAt(const Offset(300, 120));
      await tester.pumpAndSettle();
      expect(find.text('要关闭还是彻底退出？'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      final closed = find.text('要关闭还是彻底退出？').evaluate().isEmpty;
      // Always release AppTray's pending close operation, including RED runs.
      if (!closed) {
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
      }
      expect(AppTray.instance.action, CloseAction.ask);
      expect(calls, isNot(contains('hide')));
      expect(calls, isNot(contains('destroy')));
      expect(calls, isNot(contains('close')));
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(closed, isTrue, reason: 'Esc must use the existing cancel action');
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }

  testWidgets(
    'Windows dialog receives keys after theme and nested navigation',
    (tester) async {
      await _mount(tester);
      final navigator = AppTray.navigatorKey.currentState!;
      navigator.push(
        MaterialPageRoute<void>(builder: (_) => const ThemeSettingsPage()),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('深色').first);
      await tester.pumpAndSettle();
      AppTray.instance.onWindowClose();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('要关闭还是彻底退出？'), findsNothing);
      expect(AppTray.instance.action, CloseAction.ask);
      navigator.pop();
      await tester.pumpAndSettle();
      DiskCache.debugResetForTest();
      SourceDiscoveryService.current.value = null;
      addTearDown(() => SourceDiscoveryService.current.value = null);
      await SourceHealthStore.instance.load();
      await SourceHealthStore.instance.track<void>(
        'navigation-sample',
        SourceOperation.home,
        () async {},
      );
      await SourceHealthStore.instance.flush();
      SourinCore.debugCallAsyncTransport = (command, args) async =>
          switch (command) {
            'list_providers' => [
              {
                'id': 'navigation-sample',
                'name': '样本源',
                'kind': 'js',
                'enabled': false,
                'capabilities': {'vod': true, 'search': true},
              },
            ],
            'source_catalog_get' => {
              'origins': <Object>[],
              'groups': <Object>[],
            },
            'source_discovery_status' => <String, Object?>{},
            _ => followFixtureTransport(command, args),
          };
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => SourceManagerPage(
            onSourcesChanged: () {},
            onImportTvbox: () async {},
            onPasteJs: () async {},
            onEditProvider: (_) async {},
            onConfigureProvider: (_) async {},
            onRemoveProvider: (_) async {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (var attempt = 0; attempt < 2; attempt++) {
        await tester.tap(find.byKey(const ValueKey('source-more-navigation-sample')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('请求详情'));
        await tester.pumpAndSettle();
        expect(_focusInsideDialog(), isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(_focusInsideDialog(), isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.text('样本源 · 请求记录'), findsNothing);
        expect(find.byKey(const ValueKey('source-more-navigation-sample')), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}

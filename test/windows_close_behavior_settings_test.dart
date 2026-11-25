import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/app_tray.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/theme_page.dart';
import 'package:sourin_spike/ui/widgets/settings_kit.dart';

void main() {
  testWidgets('Windows close choice can be changed and survives reopening', (
    tester,
  ) async {
    UiPrefs.debugResetForTest();
    final directory = Directory.systemTemp.createTempSync(
      'sourin-close-choice-',
    );
    addTearDown(() async {
      UiPrefs.debugResetForTest();
      await tester.runAsync(() => directory.delete(recursive: true));
    });
    await tester.runAsync(() => UiPrefs.load(directory.path));
    // Reproduce the user who has already remembered "quit" in the dialog.
    AppTray.rememberCloseAction(CloseAction.quit);
    await tester.runAsync(() => UiPrefs.flush());
    final theme = AppTheme.themeFor(Brightness.light);
    Widget page() => MaterialApp(
      theme: theme,
      builder: (context, child) => AppThemeHost(data: theme, child: child!),
      home: const Scaffold(body: ThemeSettingsPage()),
    );
    await tester.binding.setSurfaceSize(const Size(900, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    expect(find.text('关闭窗口时'), findsOneWidget);
    for (final choice in <CloseAction, String>{
      CloseAction.ask: '询问并记住选择',
      CloseAction.tray: '最小化到托盘',
      CloseAction.quit: '彻底退出',
    }.entries) {
      final option = find.widgetWithText(SettingsGesturePill, choice.value);
      await tester.ensureVisible(option);
      await tester.pumpAndSettle();
      await tester.tap(option);
      await tester.runAsync(() => UiPrefs.flush());
      await tester.pumpAndSettle();
      expect(AppTray.instance.action, choice.key);
      expect(tester.widget<SettingsGesturePill>(option).selected, isTrue);
      await tester.runAsync(() async {
        final stored = jsonDecode(
          await File('${directory.path}/ui-prefs.json').readAsString(),
        );
        expect(stored[AppTray.closeActionKey], choice.key.name);
        UiPrefs.debugResetForTest();
        await UiPrefs.load(directory.path);
      });
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(page());
      await tester.pumpAndSettle();
      expect(AppTray.instance.action, choice.key);
      expect(tester.widget<SettingsGesturePill>(option).selected, isTrue);
      expect(tester.takeException(), isNull);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}

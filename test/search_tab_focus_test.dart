import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/design/icons/app_icons.dart';
import 'package:sourin_spike/shell.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/search_page.dart';
import 'package:sourin_spike/ui/settings/touch_gestures_page.dart';
import 'package:sourin_spike/ui/settings_page.dart';

void main() {
  setUp(UiPrefs.debugResetForTest);
  tearDown(() {
    Device.overrideKind(null);
    UiPrefs.debugResetForTest();
  });

  for (final device in [DeviceKind.desktop, DeviceKind.touchOnly]) {
    testWidgets('搜索切设置、二级页返回与再次打开搜索时焦点正确 $device', (t) async {
      Device.overrideKind(device);
      final desktop = Device.isDesktop;
      await t.binding.setSurfaceSize(desktop ? const Size(1280, 820) : const Size(390, 850));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final theme = AppTheme.themeFor(Brightness.light);
      await t.pumpWidget(MaterialApp(
        theme: theme,
        builder: (context, child) => AppThemeHost(data: theme, child: child!),
        home: ShellPage(key: debugShellKey),
      ));
      await t.pump(const Duration(seconds: 2));
      final shell = debugShellKey.currentState!;
      Future<void> switchTo(AppTab tab) async {
        shell.debugSwitchTo(tab);
        await t.pump();
        await t.pump(const Duration(seconds: 1));
        await t.pump();
      }

      await switchTo(AppTab.search);
      final page = find.byType(SearchPage);
      final field = find.descendant(of: page, matching: find.byType(EditableText));
      final node = t.widget<EditableText>(field).focusNode;
      expect(node.hasPrimaryFocus, desktop);
      node.unfocus();
      await t.pump();
      await t.tap(find.descendant(of: page, matching: find.byIcon(AppIcons.search)));
      await t.pump();
      expect(node.hasPrimaryFocus, isTrue);
      await t.enterText(field, '电影 ABC');
      await t.pump();
      await switchTo(AppTab.settings);
      expect(node.canRequestFocus, isFalse);
      expect(node.hasFocus, isFalse);
      final nav = Navigator.of(t.element(find.byType(SettingsPage)));
      nav.push<void>(MaterialPageRoute(builder: (_) => const TouchGesturesSettingsPage()));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(find.byType(TouchGesturesSettingsPage), findsOneWidget);
      nav.pop();
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      await t.pump();
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(node.hasFocus, isFalse);
      expect(FocusManager.instance.primaryFocus, isNot(node));
      expect(t.testTextInput.isVisible, isFalse);
      await switchTo(AppTab.search);
      expect(t.widget<EditableText>(field).focusNode, same(node));
      expect(node.hasPrimaryFocus, desktop);
      expect(t.widget<EditableText>(field).controller.text, '电影 ABC');
      await t.pumpWidget(const SizedBox.shrink());
      await t.pump(const Duration(seconds: 5));
    });
  }
}

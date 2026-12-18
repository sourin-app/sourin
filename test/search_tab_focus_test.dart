import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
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
    SourinCore.debugCallAsyncTransport = null;
    SearchPageState.debugAggChannelNamesFetcher = null;
    SearchPageState.debugSearchStreamRunner = null;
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

  testWidgets('搜索框聚焦后不吞 Enter/NumpadEnter/Space，点放大镜不失焦且回车可触发搜索', (t) async {
    Device.overrideKind(DeviceKind.desktop);
    await t.binding.setSurfaceSize(const Size(1280, 820));
    addTearDown(() => t.binding.setSurfaceSize(null));

    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      if (cmd == 'list_providers') {
        return [
          {
            'id': 'isolated-search',
            'name': '隔离搜索源',
            'kind': 'js',
            'enabled': true,
            'capabilities': {'search': true},
          },
        ];
      }
      throw StateError('Unexpected command $cmd');
    };
    SearchPageState.debugAggChannelNamesFetcher = () async => {};
    final queries = <String>[];
    SearchPageState.debugSearchStreamRunner = (keyword, onEvent) async {
      queries.add(keyword);
    };

    final theme = AppTheme.themeFor(Brightness.light);
    await t.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (context, child) => AppThemeHost(data: theme, child: child!),
        home: const Scaffold(body: SearchPage()),
      ),
    );
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));

    final page = find.byType(SearchPage);
    final field = find.descendant(of: page, matching: find.byType(EditableText));
    final searchIcon = find
        .descendant(of: page, matching: find.byIcon(AppIcons.search))
        .first;
    final node = t.widget<EditableText>(field).focusNode;

    // 搜索框外层不再包裹 MiuixPressable
    expect(
      find.ancestor(of: field, matching: find.byType(miuix.MiuixPressable)),
      findsNothing,
    );

    // 未聚焦时点击放大镜可聚焦
    expect(node.hasPrimaryFocus, isFalse);
    await t.tap(searchIcon);
    await t.pump();
    expect(node.hasPrimaryFocus, isTrue);

    // 已聚焦状态下再次点击放大镜，不触发 onTapOutside 失焦
    var lostFocusCount = 0;
    void trackFocus() {
      if (!node.hasFocus) lostFocusCount++;
    }

    node.addListener(trackFocus);
    addTearDown(() => node.removeListener(trackFocus));
    await t.tap(searchIcon);
    await t.pump();
    expect(node.hasPrimaryFocus, isTrue);
    expect(lostFocusCount, 0);

    // 真实 KeyDownEvent 下，FocusManager 不得消费 Enter / NumpadEnter / Space
    final keys = <(LogicalKeyboardKey, PhysicalKeyboardKey)>[
      (LogicalKeyboardKey.enter, PhysicalKeyboardKey.enter),
      (LogicalKeyboardKey.numpadEnter, PhysicalKeyboardKey.numpadEnter),
      (LogicalKeyboardKey.space, PhysicalKeyboardKey.space),
    ];
    for (final (logical, physical) in keys) {
      final handled = HardwareKeyboard.instance.handleKeyEvent(
        KeyDownEvent(
          physicalKey: physical,
          logicalKey: logical,
          timeStamp: Duration.zero,
        ),
      );
      expect(handled, isFalse, reason: '输入框聚焦时 $logical 不应被 FocusManager 拦截');
      HardwareKeyboard.instance.handleKeyEvent(
        KeyUpEvent(
          physicalKey: physical,
          logicalKey: logical,
          timeStamp: const Duration(milliseconds: 10),
        ),
      );
    }

    // 输入关键词后平台动作 TextInputAction.search 稳定触发搜索
    await t.enterText(field, '三体');
    await t.pump();
    await t.testTextInput.receiveAction(TextInputAction.search);
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    expect(queries, ['三体']);

    await t.pumpWidget(const SizedBox.shrink());
    await t.pump();
  });
}

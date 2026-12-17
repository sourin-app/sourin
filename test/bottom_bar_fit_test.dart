import 'support/miuix_finders.dart';

import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/shell.dart' show AppTab;
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings_page.dart';
import 'package:sourin_spike/ui/shell_layouts/bottom_bar_layout.dart';
import 'package:sourin_spike/ui/shell_layouts/miuix_shell_navigation.dart';
import 'package:sourin_spike/ui/widgets/settings_kit.dart';

void main() {
  setUp(UiPrefs.debugResetForTest);
  tearDown(UiPrefs.debugResetForTest);

  testWidgets(
    'iOS 设置页滚到底时关于行和核心版本完整露出',
    (tester) async {
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(1206, 2622);
      tester.view.padding = const FakeViewPadding(top: 186, bottom: 102);
      tester.view.viewPadding = tester.view.padding;
      addTearDown(tester.view.reset);
      addTearDown(() => Device.overrideKind(null));
      final theme = AppTheme.themeFor(Brightness.light);
      void select(AppTab tab) {}
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: AppScaffold(
            child: Builder(
              builder: (context) => BottomBarShellLayout(
                nav: MiuixShellNavigation(
                  current: AppTab.settings,
                  unread: 0,
                  onSelect: select,
                ),
              ).build(
                context: context,
                current: AppTab.settings,
                onSelect: select,
                body: const SafeArea(bottom: false, child: SettingsPage()),
                tabs: AppTab.values,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final list = find.byType(ListView);
      await tester.drag(list, const Offset(0, -10000));
      await tester.pumpAndSettle();
      final about = find.widgetWithText(SettingsEntryRow, '关于');
      final version = find.textContaining('架构与设备信息');
      final nav = find.byType(miuix.MiuixGlassNavigationBar);
      expect(tester.getRect(about).bottom, lessThan(tester.getRect(nav).top));
      expect(version.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  for (final (size, dpr) in const [
    (Size(300, 700), 1.0),
    (Size(320, 700), 1.0),
    (Size(360, 800), 3.0),
    (Size(402, 874), 3.0),
    (Size(411.43, 914.29), 2.625),
    (Size(899, 700), 1.0),
    (Size(900, 700), 1.0),
    (Size(960, 540), 2.0),
    (Size(1280, 800), 1.0),
  ]) {
    final iphone = size == const Size(402, 874);
    final bottom = iphone ? 34.0 : 0.0;
    testWidgets(
      'Miuix navigation fits $size at DPR $dpr and reaches all pages',
      (tester) async {
        Device.overrideKind(DeviceKind.touchOnly);
        addTearDown(() => Device.overrideKind(null));
        // Keep MediaQuery and layout constraints on the same logical viewport.
        tester.view.devicePixelRatio = dpr;
        tester.view.physicalSize = size * dpr;
        tester.view.padding = FakeViewPadding(bottom: bottom * dpr);
        tester.view.viewPadding = tester.view.padding;
        addTearDown(tester.view.reset);
        var current = AppTab.home;
        final visited = <AppTab>[];
        final theme = AppTheme.themeFor(Brightness.dark);
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            builder: (_, child) => AppThemeHost(data: theme, child: child!),
            home: AppScaffold(
              child: StatefulBuilder(
                builder: (context, setState) {
                  void select(AppTab tab) => setState(() {
                    current = tab;
                    visited.add(tab);
                  });
                  return BottomBarShellLayout(
                    nav: MiuixShellNavigation(
                      current: current,
                      unread: 0,
                      onSelect: select,
                    ),
                  ).build(
                    context: context,
                    current: current,
                    onSelect: select,
                    body: const SizedBox.expand(key: ValueKey('page-body')),
                    tabs: AppTab.values,
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final panel = find.byType(miuix.MiuixGlassNavigationBar);
        expect(panel, findsOneWidget);
        expect(find.byType(miuix.MiuixNavigationRail), findsNothing);
        final panelBounds = tester.getRect(panel);
        expect(panelBounds.left, greaterThanOrEqualTo(12));
        expect(panelBounds.width, lessThanOrEqualTo(420));
        expect(panelBounds.center.dx, closeTo(size.width / 2, .01));
        expect(panelBounds.right, lessThanOrEqualTo(size.width + .01));
        expect(panelBounds.top, greaterThanOrEqualTo(0));
        expect(panelBounds.bottom, closeTo(size.height - bottom - 10, .01));
        final body = tester.getRect(find.byKey(const ValueKey('page-body')));
        expect(body.left, 0);
        expect(body.width, closeTo(size.width, .01));
        final compact = size.width < 304;
        if (!compact) {
          expect(tester.widget<miuix.MiuixGlassNavigationBar>(panel).items,
              hasLength(AppTab.values.length));
        }
        final direct = compact ? AppTab.values.take(4) : AppTab.values;
        for (final tab in direct) {
          final target = miuixNavigationItem(tab.label);
          final bounds = tester.getRect(target);
          expect(bounds.width, greaterThanOrEqualTo(44));
          expect(bounds.height, greaterThanOrEqualTo(44));
          expect(panelBounds.inflate(.01).contains(bounds.topLeft), isTrue);
          expect(panelBounds.inflate(.01).contains(bounds.bottomRight), isTrue);
          await tester.tap(target);
          await tester.pumpAndSettle();
          expect(current, tab);
        }
        if (compact) {
          for (final tab in [AppTab.cached, AppTab.settings]) {
            await tester.tap(
              miuixNavigationItem(
                current == AppTab.cached ? current.label : '更多',
              ),
            );
            await tester.pumpAndSettle();
            expect(find.byType(miuix.MiuixWindowListPopup), findsOneWidget);
            await tester.tap(find.text(tab.label).last);
            await tester.pumpAndSettle();
            expect(current, tab);
            final selected = tester.widget<miuix.MiuixGlassNavigationBar>(
              panel,
            );
            expect(selected.selectedIndex, 4);
            expect(selected.items.last.label, tab.label);
          }
        }
        expect(visited, AppTab.values.skip(1));
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(
        iphone ? TargetPlatform.iOS : TargetPlatform.android,
      ),
    );
  }
}

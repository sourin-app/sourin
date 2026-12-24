import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings_page.dart';
import 'package:sourin_spike/ui/settings/source_manager_page.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';

Widget _host(Widget child) {
  final theme = AppTheme.themeFor(Brightness.light);
  return MaterialApp(
    theme: theme,
    builder: (_, c) => AppThemeHost(data: theme, child: ToastHost(child: c!)),
    home: AppScaffold(child: child),
  );
}

void main() {
  tearDown(() {
    SourinCore.debugCallAsyncTransport = null;
    Device.overrideKind(null);
  });

  testWidgets('手机设置页仅保留触摸手势单入口，不再内联重复播放手势块', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 900);
    addTearDown(tester.view.reset);
    Device.overrideKind(DeviceKind.touchOnly);
    SourinCore.debugCallAsyncTransport = (cmd, _) async => switch (cmd) {
      'list_providers' => <dynamic>[],
      'list_plugins' => {'plugins': <dynamic>[], 'failures': <dynamic>[]},
      'remote_status_cmd' => {'running': false},
      'remote_auto_start' => false,
      'list_skip_markers' => <dynamic>[],
      'list_plugin_sources' => <dynamic>[],
      'list_tvbox_sources' => <dynamic>[],
      'source_catalog_get' => {'origins': <dynamic>[], 'groups': <dynamic>[]},
      'source_discovery_status' => <String, dynamic>{},
      _ => null,
    };

    await tester.pumpWidget(_host(const SettingsPage()));
    await tester.pumpAndSettle();

    final scrollable = find.descendant(
      of: find.byType(ListView),
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(
      find.text('触摸手势'),
      240,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();

    expect(find.text('触摸手势'), findsOneWidget);
    expect(find.text('播放手势'), findsNothing);
    expect(find.text('双击左右侧快进快退'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('源管理页顶部主栏直接提供 GitHub 安装按钮并可打开预览弹窗', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 720);
    addTearDown(tester.view.reset);
    Device.overrideKind(DeviceKind.touchOnly);
    SourinCore.debugCallAsyncTransport = (cmd, _) async => switch (cmd) {
      'list_providers' => <dynamic>[],
      'source_catalog_get' => {'origins': <dynamic>[], 'groups': <dynamic>[]},
      'source_discovery_status' => <String, dynamic>{},
      _ => null,
    };

    await tester.pumpWidget(
      _host(
        SourceManagerPage(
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

    final btn = find.text('扩展市场');
    expect(btn, findsOneWidget);
    await tester.tap(btn);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('github-plugin-repo')), findsOneWidget);
    expect(find.byKey(const ValueKey('market-tab-search')), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

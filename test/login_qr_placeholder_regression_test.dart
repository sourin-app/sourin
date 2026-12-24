import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/source_manager_page.dart';
import 'package:sourin_spike/ui/widgets/provider_login_panel.dart';
import 'package:sourin_spike/ui/widgets/qr_view.dart';

Widget _wrapApp(Widget child) {
  final theme = AppTheme.themeFor(Brightness.light);
  return MaterialApp(
    theme: theme,
    builder: (context, c) => AppThemeHost(
      data: theme,
      child: c ?? const SizedBox(),
    ),
    home: Scaffold(
      body: SizedBox(
        width: 520,
        child: SingleChildScrollView(child: child),
      ),
    ),
  );
}

void main() {
  tearDown(() {
    SourinCore.debugCallAsyncTransport = null;
  });

  testWidgets('MiuixTextField useLabelAsPlaceholder 输入后立即隐藏占位并在清空后恢复',
      (tester) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(_wrapApp(
      Padding(
        padding: const EdgeInsets.all(16),
        child: miuix.MiuixTextField(
          controller: controller,
          label: '请输入搜索关键词',
          useLabelAsPlaceholder: true,
        ),
      ),
    ));
    await tester.pump();

    expect(find.text('请输入搜索关键词'), findsOneWidget);

    await tester.enterText(find.byType(EditableText), '三体');
    await tester.pump();

    expect(find.text('请输入搜索关键词'), findsNothing);

    await tester.enterText(find.byType(EditableText), '');
    await tester.pump();

    expect(find.text('请输入搜索关键词'), findsOneWidget);
  });

  testWidgets('ProviderLoginPanel 扫码区域居中且等待态支持点击重新获取二维码',
      (tester) async {
    var startCount = 0;
    const svgA =
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><rect width="10" height="10" fill="#000"/></svg>';
    const svgB =
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><rect width="5" height="5" fill="#000"/></svg>';

    SourinCore.debugCallAsyncTransport = (command, args) async {
      switch (command) {
        case 'provider_session_state':
          return 'expired';
        case 'provider_session':
          return null;
        case 'provider_qr_login_start':
          startCount++;
          return {
            'key': 'qr-key-$startCount',
            'url': 'https://example.invalid/qr/$startCount',
            'svg': startCount == 1 ? svgA : svgB,
            'hint': '请使用手机客户端扫码登录',
          };
        case 'provider_qr_login_poll':
          return {'status': 'pending', 'message': '等待扫码…'};
        default:
          return null;
      }
    };

    await tester.pumpWidget(_wrapApp(
      const SizedBox(
        width: 480,
        child: ProviderLoginPanel(
          providerId: 'demo-qr',
          providerName: '示例扫码源',
          caps: Capabilities(
            loginRequired: true,
            loginSupported: true,
            loginQrSupported: true,
          ),
          defaultOpen: true,
        ),
      ),
    ));

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(startCount, 1);
    final qrFinder = find.byType(QrView);
    expect(qrFinder, findsOneWidget);

    final panelRect = tester.getRect(find.byType(ProviderLoginPanel));
    final qrRect = tester.getRect(qrFinder);
    expect((qrRect.center.dx - panelRect.center.dx).abs(), lessThan(2.0),
        reason: '二维码应在登录面板内水平居中');

    final refreshBtn = find.byKey(const ValueKey('qr-refresh-button'));
    expect(refreshBtn, findsOneWidget);
    expect(find.text('重新获取二维码'), findsOneWidget);

    await tester.tap(refreshBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(startCount, 2);
    final qrWidget = tester.widget<QrView>(qrFinder);
    expect(qrWidget.svg, svgB);

    // 卸载组件清理轮询定时器
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('SourceManagerPage 卡片展示已登录状态与账号信息并随登出联动刷新',
      (tester) async {
    var loggedIn = true;

    SourinCore.debugCallAsyncTransport = (command, args) async {
      switch (command) {
        case 'list_providers':
          return [
            {
              'id': 'pan-demo',
              'name': '示例云盘',
              'kind': 'js',
              'version': '1.0.0',
              'enabled': true,
              'working': true,
              'capabilities': {
                'vod': true,
                'search': true,
                'login_required': true,
                'login_supported': true,
                'login_qr_supported': true,
              },
            },
          ];
        case 'source_catalog_get':
          return {'origins': const <Object?>[], 'groups': const <Object?>[]};
        case 'list_plugin_sources':
          return {'sources': const <String, String>{}};
        case 'source_discovery_status':
          return const <String, Object?>{};
        case 'provider_session_state':
          return loggedIn ? 'active' : 'expired';
        case 'provider_session':
          return loggedIn
              ? {'token': 'tok', 'display_name': 'Alice_Cloud'}
              : null;
        default:
          return null;
      }
    };

    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final theme = AppTheme.themeFor(Brightness.light);
    await tester.pumpWidget(MaterialApp(
      theme: theme,
      builder: (context, c) => AppThemeHost(
        data: theme,
        child: c ?? const SizedBox(),
      ),
      home: Scaffold(
        body: SourceManagerPage(
          onSourcesChanged: () {},
          onImportTvbox: () async {},
          onPasteJs: () async {},
          onEditProvider: (_) async {},
          onConfigureProvider: (_) async {},
          onRemoveProvider: (_) async {},
        ),
      ),
    ));

    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('source-logged-in-badge-pan-demo')),
        findsOneWidget);
    expect(find.text('已登录'), findsOneWidget);
    expect(find.byKey(const ValueKey('source-account-pan-demo')),
        findsOneWidget);
    expect(find.text('账号：Alice_Cloud'), findsOneWidget);
    expect(find.byKey(const ValueKey('source-login-required-badge-pan-demo')),
        findsNothing);

    // 模拟在登录面板登出后的状态联动
    loggedIn = false;
    ProviderLoginPanel.sessionRevision.value++;
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('source-logged-in-badge-pan-demo')),
        findsNothing);
    expect(find.byKey(const ValueKey('source-account-pan-demo')), findsNothing);
    expect(find.byKey(const ValueKey('source-login-required-badge-pan-demo')),
        findsOneWidget);
  });
}

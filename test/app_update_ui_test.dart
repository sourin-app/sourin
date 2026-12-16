import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/app_update/app_update_controller.dart';
import 'package:sourin_spike/core/app_update/release.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/about_page.dart';
import 'package:sourin_spike/ui/settings/global_proxy_settings_page.dart';
import 'package:sourin_spike/ui/widgets/proxy_panel.dart';
import 'package:sourin_spike/ui/widgets/release_notes.dart';
import 'package:sourin_spike/ui/widgets/update_dialog.dart';

import 'support/ui_shot.dart';

/// 关于页 / 更新对话框的无头截图 + 结构断言
///
/// ⚠️ 这里**不**把真「关于」页整个拉起来（它 initState 里会打 FFI 核心），
///    而是渲染对话框与「更新下载方式」区块本身 —— 用户看得见的那部分。
void main() {
  setUpAll(loadRealFonts);

  ReleaseInfo release() => parseReleaseJson(
    jsonDecode(
      File('test/fixtures/github_release_v1_1_0.json').readAsStringSync(),
    ) as Map<String, dynamic>,
  );

  final windowsOnly = ReleaseInfo(
    tag: 'v1.1.0',
    name: '',
    notes: '只有 Windows 包',
    assets: const [
      ReleaseAsset(
        name: 'Sourin-Setup-1.1.0.exe',
        size: 29800000,
        url: 'https://example.com/x.exe',
        browserUrl: 'https://example.com/x.exe',
      ),
    ],
    prerelease: false,
    htmlUrl: '',
    publishedAt: null,
  );

  setUp(() {
    // UI fixtures use in-memory preferences. A disk write started by a prior
    // widget test belongs to its fake-async zone and must not be awaited here.
    UiPrefs.debugResetForTest();
    AppUpdateController.instance.loadPrefs();
    AppUpdateController.instance.debugResetAvailable();
    AppUpdateController.instance.debugSetDownloadState(
      UpdateDownloadState.idle,
    );
    ProxyCache.reset();
    SourinCore.debugCallAsyncTransport = (command, args) async =>
        switch (command) {
          'global_proxy_migration_choices' => <dynamic>[],
          'list_proxy_configs' => {
            SourinApi.globalProxyProvider: {
              'mode': 'custom',
              'url': 'http://global-proxy.invalid:7890',
              'scope': 'api_only',
            },
          },
          'has_proxy_password' => {'has': false},
          'system_proxy_hint' => {'hint': null},
          _ => throw StateError('Unexpected core command: $command'),
        };
  });

  tearDown(() {
    SourinCore.debugCallAsyncTransport = null;
    ProxyCache.reset();
    UiPrefs.debugResetForTest();
  });

  Widget host(Widget child) {
    final theme = AppTheme.themeFor(Brightness.dark);
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: Scaffold(body: Center(child: child)),
    );
  }

  /// 拉起对话框（返回触发器，点它开窗）
  Widget opener(ReleaseInfo rel, UpdatePlatform platform, {String? abi}) => Builder(
    builder: (ctx) => TextButton(
      onPressed: () => showUpdateDialog(ctx, rel, platform: platform, abi: abi),
      child: const Text('打开'),
    ),
  );

  testWidgets('Android TV 缺少对应架构时不提供 ARM 下载', (tester) async {
    await tester.pumpWidget(
      host(opener(release(), UpdatePlatform.androidTv, abi: 'x86_64')),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.textContaining('没有提供当前设备的安装包'), findsOneWidget);
    final button = tester.widget<miuix.MiuixButton>(
      find.widgetWithText(miuix.MiuixButton, '下载更新'),
    );
    expect(button.onPressed, isNull);
  });

  testWidgets('Android 弹窗选中 ARMv7，链接无效时保留窗口并允许重试', (tester) async {
    final data = jsonDecode(
      File('test/fixtures/github_release_v1_1_0.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    for (final asset in data['assets'] as List) {
      if ((asset['name'] as String).contains('armv7')) {
        asset['browser_download_url'] = 'invalid:';
      }
    }
    await tester.pumpWidget(
      host(opener(parseReleaseJson(data), UpdatePlatform.android, abi: 'armeabi-v7a')),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.textContaining('sourin-android-armv7-'), findsOneWidget);
    expect(find.textContaining('sourin-android-arm64-'), findsNothing);
    await tester.tap(find.text('下载更新'));
    await tester.pumpAndSettle();
    expect(find.textContaining('无法打开下载链接'), findsOneWidget);
    final button = tester.widget<miuix.MiuixButton>(
      find.widgetWithText(miuix.MiuixButton, '下载更新'),
    );
    expect(button.onPressed, isNotNull);
    await tester.tap(find.text('稍后'));
    await tester.pumpAndSettle();
    expect(find.textContaining('发现新版本'), findsNothing);
  });

  testWidgets('更新对话框：版本号、说明、三个动作都在', (tester) async {
    await setShotViewport(tester, const Size(1440, 900));
    await tester.pumpWidget(host(opener(release(), UpdatePlatform.windows)));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.textContaining('发现新版本 1.1.0'), findsOneWidget);
    expect(find.textContaining('Sourin-Setup-1.1.0.exe'), findsOneWidget);
    expect(find.text('下载更新'), findsOneWidget);
    expect(find.text('稍后'), findsOneWidget);
    expect(find.text('忽略此版本'), findsOneWidget);

    final f = await saveViewShot(tester, 'update_dialog');
    expect(f.existsSync(), isTrue);
  });

  testWidgets('版本说明被正确渲染（标题/列表/加粗/链接）', (tester) async {
    await setShotViewport(tester, const Size(1440, 900));
    await tester.pumpWidget(host(opener(release(), UpdatePlatform.macos)));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.text('本次更新'), findsOneWidget, reason: '## 标题');
    expect(find.textContaining('按 ABI 选择安装包'), findsOneWidget);
    expect(find.text('第一项'), findsOneWidget);
    expect(
      find.textContaining('发行说明'),
      findsOneWidget,
      reason: '[文字](链接) 应渲染成可读文字，而不是把原始语法露出来',
    );
    expect(find.textContaining('dmg'), findsOneWidget);

    final f = await saveViewShot(tester, 'update_dialog_macos');
    expect(f.existsSync(), isTrue);
  });

  testWidgets('没有本平台安装包时给出说明、下载按钮变灰', (tester) async {
    await setShotViewport(tester, const Size(1440, 900));
    await tester.pumpWidget(host(opener(windowsOnly, UpdatePlatform.macos)));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.textContaining('没有提供当前设备的安装包'), findsOneWidget);
    final btn = tester.widget<miuix.MiuixButton>(
      find.widgetWithText(miuix.MiuixButton, '下载更新'),
    );
    expect(btn.enabled, isFalse);
    expect(btn.onPressed, isNull, reason: '没有可下的东西就不能让用户点下载');

    final f = await saveViewShot(tester, 'update_dialog_no_asset');
    expect(f.existsSync(), isTrue);
  });

  testWidgets('下载中：进度条与取消都在', (tester) async {
    await setShotViewport(tester, const Size(1440, 900));
    final c = AppUpdateController.instance;
    await tester.pumpWidget(
      host(
        _afterBuild(
          () => c.debugSetDownloadState(
            const UpdateDownloadState(
              active: true,
              bytes: 12 << 20,
              total: 28 << 20,
            ),
          ),
          opener(release(), UpdatePlatform.windows),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.textContaining('正在下载'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
    expect(find.byType(miuix.MiuixLinearProgressIndicator), findsOneWidget);

    final f = await saveViewShot(tester, 'update_dialog_downloading');
    expect(f.existsSync(), isTrue);
  });

  testWidgets('下载失败：错误以提示条出现，不弹第二个窗', (tester) async {
    await setShotViewport(tester, const Size(1440, 900));
    final c = AppUpdateController.instance;
    await tester.pumpWidget(
      host(
        _afterBuild(
          () => c.debugSetDownloadState(
            const UpdateDownloadState(
              active: false,
              error: '下载失败，请检查网络或下载方式设置',
            ),
          ),
          opener(release(), UpdatePlatform.windows),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.textContaining('下载失败'), findsOneWidget);
    final f = await saveViewShot(tester, 'update_dialog_error');
    expect(f.existsSync(), isTrue);
  });

  testWidgets('更新下载方式共用全局代理并保留镜像选择', (tester) async {
    await setShotViewport(tester, const Size(1440, 900));
    await tester.pumpWidget(host(const UpdateRouteEditor()));
    await tester.pumpAndSettle();

    expect(find.text('跟随全局代理'), findsOneWidget);
    expect(find.text('全局代理设置'), findsOneWidget);
    expect(find.text('镜像加速下载'), findsOneWidget);
    expect(find.byType(miuix.MiuixTextField), findsNothing);

    var f = await saveViewShot(tester, 'update_route_direct');
    expect(f.existsSync(), isTrue);

    // 切到镜像：预置镜像 + 自定义输入 + 那句说明
    await tester.tap(find.text('镜像加速下载'));
    await tester.pumpAndSettle();
    expect(find.text('ghfast'), findsOneWidget);
    expect(find.textContaining('所有更新请求均跟随全局代理'), findsOneWidget);
    expect(find.byType(miuix.MiuixTextField), findsOneWidget);
    f = await saveViewShot(tester, 'update_route_mirror');
    expect(f.existsSync(), isTrue);
  });

  testWidgets('旧更新代理配置只显示全局入口，不再出现独立地址表单', (tester) async {
    await setShotViewport(tester, const Size(1440, 900));
    UiPrefs.debugResetForTest({
      'appupdate.route': 'proxy',
      'appupdate.proxyHost': 'old-proxy.invalid',
      'appupdate.proxyPort': '8080',
    });
    AppUpdateController.instance.loadPrefs();
    await tester.pumpWidget(host(const UpdateRouteEditor()));
    await tester.pumpAndSettle();
    expect(find.text('跟随全局代理'), findsOneWidget);
    expect(find.text('通过代理下载'), findsNothing);
    expect(find.byType(miuix.MiuixTextField), findsNothing);
    expect(find.byType(ProxyPanel), findsNothing);
    await tester.tap(find.text('全局代理设置'));
    await tester.pumpAndSettle();
    expect(find.byType(GlobalProxySettingsPage), findsOneWidget);
    expect(
      tester.widget<ProxyPanel>(find.byType(ProxyPanel)).providerId,
      SourinApi.globalProxyProvider,
    );
    expect(
      tester
          .widget<EditableText>(find.byType(EditableText).first)
          .controller
          .text,
      'http://global-proxy.invalid:7890',
    );
    Navigator.of(tester.element(find.byType(GlobalProxySettingsPage))).pop();
    await tester.pumpAndSettle();
    expect(find.byType(miuix.MiuixTextField), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机窄屏下更新对话框不溢出', (tester) async {
    await setShotViewport(tester, const Size(412, 915));
    await tester.pumpWidget(host(opener(release(), UpdatePlatform.android)));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final f = await saveViewShot(tester, 'update_dialog_phone');
    expect(f.existsSync(), isTrue);
  });

  testWidgets('各种窗口尺寸下都不溢出（桌面/手机/电视）', (tester) async {
    // 看不到图的替代验证：RenderFlex 溢出与 RenderBox 越界都会抛异常，
    // 这里逐个尺寸 pump 一遍并断言没有 —— 三种输入形态各自不会把按钮挤出屏幕。
    for (final size in const [
      Size(1440, 900), // 桌面
      Size(1920, 1080), // 电视
      Size(412, 915), // 手机
      Size(360, 640), // 小屏手机（最紧）
    ]) {
      await setShotViewport(tester, size);
      await tester.pumpWidget(host(opener(release(), UpdatePlatform.android)));
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '更新对话框 @ $size');
      expect(find.text('下载更新'), findsOneWidget, reason: '@ $size');
      expect(find.text('忽略此版本'), findsOneWidget, reason: '@ $size');

      await tester.tap(find.text('稍后'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(host(const UpdateRouteEditor()));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '下载方式 @ $size');
      expect(find.text('镜像加速下载'), findsOneWidget, reason: '@ $size');
    }
  });

  testWidgets('空说明退化成一句话，不留空白', (tester) async {
    await setShotViewport(tester, const Size(1440, 900));
    await tester.pumpWidget(
      host(
        SingleChildScrollView(
          child: Column(
            children: buildReleaseNotes('', linkColor: Colors.white),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('这个版本没有写说明。'), findsOneWidget);
  });
}

/// 首帧之后执行一次（用来先摆好控制器状态，再让用户点开对话框）
Widget _afterBuild(VoidCallback after, Widget child) {
  WidgetsBinding.instance.addPostFrameCallback((_) => after());
  return child;
}

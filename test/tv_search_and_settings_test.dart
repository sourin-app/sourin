import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart' show AppThemeHost;
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/search_page.dart';
import 'package:sourin_spike/ui/settings/pan_settings_page.dart';
import 'package:sourin_spike/ui/settings_page.dart';
import 'package:sourin_spike/ui/tv/tv_search_keyboard.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';
import 'package:sourin_spike/ui/widgets/qr_view.dart';

const String _qrSvgFixture =
    '<svg viewBox="0 0 21 21"><rect width="21" height="21" fill="#ffffff"/>'
    '<path fill="#0b0d12" d="M0 0h1v1H0V1M2 0h1v1H2V1"/></svg>';

Widget _host(Widget child) {
  final theme = AppTheme.themeFor(Brightness.dark);
  return MaterialApp(
    theme: theme,
    builder: (_, c) => AppThemeHost(
      data: theme,
      child: ToastHost(child: c ?? const SizedBox.shrink()),
    ),
    home: Scaffold(body: child),
  );
}

List<Map<String, dynamic>> _searchableProvidersPayload() =>
    <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 'p-test-1',
        'name': '测试影视源',
        'kind': 'js',
        'enabled': true,
        'working': true,
        'capabilities': <String, dynamic>{
          'search': true,
          'home': true,
          'detail': true,
          'live': false,
        },
      },
    ];

Future<dynamic> _searchAndSettingsTransport(
  String cmd,
  Map<String, dynamic>? args, {
  RemoteStatus? remoteStatus,
  List<Map<String, dynamic>>? lanPeers,
}) async {
  switch (cmd) {
    case 'list_providers':
      return _searchableProvidersPayload();
    case 'list_plugins':
      return <String, dynamic>{
        'plugins': const <dynamic>[],
        'failed': const <dynamic>[],
      };
    case 'remote_status_cmd':
      final st = remoteStatus ?? const RemoteStatus();
      return <String, dynamic>{
        'running': st.running,
        'url': st.url,
        'port': st.port,
        'pin': st.pin,
        'fixed_pin': st.fixedPin,
        'lan_ip': st.lanIp,
        'reachable': st.reachable,
        'qr_svg': st.qrSvg,
        'device_id': st.deviceId,
        'device_name': st.deviceName,
        'device_type': st.deviceType,
      };
    case 'remote_auto_start_get':
      return <String, dynamic>{'enabled': true};
    case 'list_skip_markers':
      return const <dynamic>[];
    case 'list_plugin_sources':
      return <String, dynamic>{};
    case 'list_tvbox_sources':
      return <String, dynamic>{'sources': const <dynamic>[]};
    case 'remote_discover_peers':
      return lanPeers ?? const <dynamic>[];
    default:
      return null;
  }
}

void main() {
  setUp(() {
    UiPrefs.debugResetForTest();
    RemoteBridgeEvents.resetForTest();
    SourinCore.debugCallAsyncTransport = null;
    SearchPageState.debugSearchStreamRunner = null;
    SearchPageState.debugTvRemoteStatusLoader = null;
    SearchPageState.debugAggChannelNamesFetcher = () async => const {};
    debugPanCredentialStatusFetcher = null;
    debugPanQrLoginStarter = null;
    debugPanQrLoginPoller = null;
    debugPanLogoutCaller = null;
    Device.overrideKind(DeviceKind.tv);
  });

  tearDown(() {
    Device.overrideKind(null);
    SourinCore.debugCallAsyncTransport = null;
    SearchPageState.debugSearchStreamRunner = null;
    SearchPageState.debugTvRemoteStatusLoader = null;
    SearchPageState.debugAggChannelNamesFetcher = null;
    debugPanCredentialStatusFetcher = null;
    debugPanQrLoginStarter = null;
    debugPanQrLoginPoller = null;
    debugPanLogoutCaller = null;
    RemoteBridgeEvents.resetForTest();
    UiPrefs.debugResetForTest();
  });

  group('TV 搜索页：内置键盘与远程搜片推送', () {
    testWidgets('渲染 A–Z/0–9 键盘，输入字母、退格、清空并触发搜索', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 720);
      addTearDown(tester.view.reset);

      final searchedKeywords = <String>[];
      SourinCore.debugCallAsyncTransport = (cmd, args) =>
          _searchAndSettingsTransport(cmd, args);
      SearchPageState.debugTvRemoteStatusLoader = () async =>
          const RemoteStatus(running: false);
      SearchPageState.debugSearchStreamRunner = (kw, onEvent) async {
        searchedKeywords.add(kw);
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'p-test-1',
            providerName: '测试影视源',
            items: <MediaItem>[
              MediaItem(
                id: 'm1',
                provider: 'p-test-1',
                title: 'AB 电影',
              ),
            ],
          ),
        );
      };

      await tester.pumpWidget(_host(const SearchPage(isTv: true)));
      await tester.pumpAndSettle();

      expect(find.byType(TvSearchKeyboard), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('tv-search-two-column')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey<String>('tv-search-key-A')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('tv-search-key-Z')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('tv-search-key-0')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('tv-search-key-9')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('tv-search-key-A')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey<String>('tv-search-key-B')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey<String>('tv-search-key-1')));
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('tv-search-keyword-preview')),
          matching: find.text('AB1'),
        ),
        findsOneWidget,
      );

      // 退格删掉 '1'
      await tester.tap(find.byKey(const ValueKey<String>('tv-search-backspace')));
      await tester.pump();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('tv-search-keyword-preview')),
          matching: find.text('AB'),
        ),
        findsOneWidget,
      );

      // 触发搜索
      await tester.tap(find.byKey(const ValueKey<String>('tv-search-submit')));
      await tester.pumpAndSettle();
      expect(searchedKeywords, <String>['AB']);

      // 清空输入
      await tester.tap(find.byKey(const ValueKey<String>('tv-search-clear')));
      await tester.pump();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('tv-search-keyword-preview')),
          matching: find.text('按键盘输入片名或手机扫码搜片'),
        ),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('已挂载时收到 emitSearchPush 自动填入并触发搜索', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 720);
      addTearDown(tester.view.reset);

      final searchedKeywords = <String>[];
      SourinCore.debugCallAsyncTransport = (cmd, args) =>
          _searchAndSettingsTransport(cmd, args);
      SearchPageState.debugTvRemoteStatusLoader = () async =>
          const RemoteStatus(running: false);
      SearchPageState.debugSearchStreamRunner = (kw, onEvent) async {
        searchedKeywords.add(kw);
      };

      await tester.pumpWidget(_host(const SearchPage(isTv: true)));
      await tester.pumpAndSettle();

      RemoteBridgeEvents.emitSearchPush('流浪地球');
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('tv-search-keyword-preview')),
          matching: find.text('流浪地球'),
        ),
        findsOneWidget,
      );
      expect(searchedKeywords, <String>['流浪地球']);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('先 emitSearchPush 再懒挂载 SearchPage 能自动触发搜索，且重建不重复搜索同一事件', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 720);
      addTearDown(tester.view.reset);

      final searchedKeywords = <String>[];
      SourinCore.debugCallAsyncTransport = (cmd, args) =>
          _searchAndSettingsTransport(cmd, args);
      SearchPageState.debugTvRemoteStatusLoader = () async =>
          const RemoteStatus(running: false);
      SearchPageState.debugSearchStreamRunner = (kw, onEvent) async {
        searchedKeywords.add(kw);
      };

      // 先触发推送，再创建 SearchPage（模拟首页懒挂载切入搜索 Tab）
      RemoteBridgeEvents.emitSearchPush('三体');

      await tester.pumpWidget(
        _host(const SearchPage(key: ValueKey<String>('s1'), isTv: true)),
      );
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('tv-search-keyword-preview')),
          matching: find.text('三体'),
        ),
        findsOneWidget,
      );
      expect(searchedKeywords, <String>['三体']);

      // 卸载后重建 SearchPage，不应重复触发已消费的同一推送事件
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pumpWidget(
        _host(const SearchPage(key: ValueKey<String>('s2'), isTv: true)),
      );
      await tester.pumpAndSettle();

      expect(searchedKeywords, <String>['三体']);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('TV 设置页：精简入口、界面模式与局域网设备扫描', () {
    testWidgets('TV 模式下隐藏触摸手势与 PC 播放手势，展示界面模式并可切换 auto/touch/tv', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      // 使用 debugSetDetectedKindForTest(tv) 以验证 applyUserUiMode 对有效形态与持久化的影响
      Device.debugSetDetectedKindForTest(DeviceKind.tv);
      SourinCore.debugCallAsyncTransport = (cmd, args) =>
          _searchAndSettingsTransport(cmd, args);

      await tester.pumpWidget(_host(const SettingsPage(isTv: true)));
      await tester.pumpAndSettle();

      final listScroll = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey<String>('settings-ui-mode-block')),
        250,
        scrollable: listScroll,
      );
      await tester.pumpAndSettle();

      expect(find.text('触摸手势'), findsNothing);
      expect(find.text('PC 播放手势'), findsNothing);
      expect(find.text('自定义 HTML 首页'), findsNothing);
      expect(find.text('界面模式'), findsOneWidget);
      expect(find.text('自动（推荐）'), findsOneWidget);
      expect(find.text('触屏'), findsOneWidget);
      expect(find.text('TV'), findsOneWidget);

      await tester.tap(find.text('触屏'));
      await tester.pumpAndSettle();
      expect(Device.userUiMode, UiModePreference.touch);
      expect(UiPrefs.uiMode, 'touch');
      expect(Device.kind, DeviceKind.touchOnly);

      await tester.tap(find.text('TV'));
      await tester.pumpAndSettle();
      expect(Device.userUiMode, UiModePreference.tv);
      expect(UiPrefs.uiMode, 'tv');
      expect(Device.kind, DeviceKind.tv);

      await tester.tap(find.text('自动（推荐）'));
      await tester.pumpAndSettle();
      expect(Device.userUiMode, UiModePreference.auto);
      expect(UiPrefs.uiMode, 'auto');
      expect(Device.kind, DeviceKind.tv);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('局域网遥控运行中展示当前设备名与多设备提示，并可扫描展示多台设备（电脑 + TV）', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      var discoverCalls = 0;
      SourinCore.debugCallAsyncTransport = (cmd, args) async {
        if (cmd == 'remote_discover_peers') {
          discoverCalls++;
        }
        return _searchAndSettingsTransport(
          cmd,
          args,
          remoteStatus: const RemoteStatus(
            running: true,
            url: 'http://192.168.1.20:8642',
            port: 8642,
            pin: '123456',
            lanIp: '192.168.1.20',
            reachable: true,
            qrSvg: _qrSvgFixture,
            deviceId: 'dev-tv-1',
            deviceName: '客厅电视',
            deviceType: 'tv',
          ),
          lanPeers: const <Map<String, dynamic>>[
            <String, dynamic>{
              'device_id': 'dev-tv-1',
              'device_name': '客厅电视',
              'device_type': 'tv',
              'ip': '192.168.1.20',
              'port': 8642,
              'url': 'http://192.168.1.20:8642',
              'is_self': true,
            },
            <String, dynamic>{
              'device_id': 'dev-pc-1',
              'device_name': '书房 Mac',
              'device_type': 'desktop',
              'ip': '192.168.1.30',
              'port': 8642,
              'url': 'http://192.168.1.30:8642',
              'is_self': false,
            },
          ],
        );
      };

      await tester.pumpWidget(_host(const SettingsPage(isTv: true)));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('remote-current-device')),
        findsOneWidget,
      );
      expect(find.text('当前设备：客厅电视'), findsOneWidget);
      expect(
        find.text('同局域网多台电脑/TV 共存时，手机遥控页可一键切换设备'),
        findsOneWidget,
      );

      final scanBtn = find.byKey(const ValueKey<String>('remote-scan-peers'));
      expect(scanBtn, findsOneWidget);
      await tester.scrollUntilVisible(
        scanBtn,
        240,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(scanBtn);
      await tester.pumpAndSettle();

      expect(discoverCalls, 1);
      expect(
        find.byKey(const ValueKey<String>('remote-lan-peers-list')),
        findsOneWidget,
      );
      expect(find.text('客厅电视'), findsOneWidget);
      expect(find.text('书房 Mac'), findsOneWidget);
      expect(find.text('本机'), findsOneWidget);
      expect(find.text('电脑'), findsOneWidget);
      expect(find.text('192.168.1.20:8642'), findsOneWidget);
      expect(find.text('192.168.1.30:8642'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('TV 账号中心（PanSettingsBody）：扫码优先与网页登录隐藏', () {
    testWidgets('TV 模式下隐藏网页登录按钮，保留扫码登录入口并渲染 pan-tv-qr-priority 与移动免登提示', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      var qrStartCalls = 0;
      debugPanCredentialStatusFetcher = () async => const <PanAccountStatus>[
        PanAccountStatus(
          kind: 'quark',
          kindName: '夸克网盘',
          loggedIn: false,
          expired: false,
          keyringAvailable: true,
        ),
        PanAccountStatus(
          kind: 'uc',
          kindName: 'UC 网盘',
          loggedIn: false,
          expired: false,
          keyringAvailable: true,
        ),
        PanAccountStatus(
          kind: 'mobile',
          kindName: '移动云盘',
          loggedIn: false,
          expired: false,
          keyringAvailable: true,
        ),
      ];
      debugPanQrLoginStarter = (kind) async {
        qrStartCalls++;
        return <String, dynamic>{
          'key': 'tv-qr-key-1',
          'svg': _qrSvgFixture,
        };
      };
      debugPanQrLoginPoller = (kind, key) async => <String, dynamic>{
        'status': 'pending',
        'message': '',
      };

      await tester.pumpWidget(_host(const PanSettingsBody()));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('pan-tv-qr-priority')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('pan-account-weblogin-quark')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('pan-account-weblogin-uc')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('pan-account-qrlogin-quark')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('pan-account-qrlogin-uc')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('pan-account-exempt-mobile')),
        findsOneWidget,
      );
      expect(find.byIcon(Icons.play_arrow), findsNothing);

      // 点击 TV 扫码快捷区的获取/刷新按钮，拉起 220dp 内联 QrView
      await tester.tap(find.byKey(const ValueKey<String>('pan-tv-qr-refresh')));
      await tester.pump();
      await tester.pump();

      expect(qrStartCalls, 1);
      expect(find.byKey(const ValueKey<String>('pan-tv-qr-view')), findsOneWidget);
      expect(find.byType(QrView), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });
}

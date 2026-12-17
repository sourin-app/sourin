import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/external_url.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/pan_settings_page.dart';
import 'package:sourin_spike/ui/widgets/provider_login_panel.dart';
import 'package:sourin_spike/ui/widgets/settings_sub_page.dart';
import 'package:sourin_spike/ui/widgets/source_pan_badge.dart';

Widget _host(Widget child, {Brightness brightness = Brightness.dark}) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    theme: theme,
    builder: (_, home) => AppThemeHost(data: theme, child: home!),
    home: child,
  );
}

List<PanAccountStatus> _panFixtures() => const <PanAccountStatus>[
  PanAccountStatus(
    kind: 'quark',
    kindName: '夸克网盘',
    loggedIn: true,
    expired: false,
    keyringAvailable: true,
    account: '演示账号',
  ),
  PanAccountStatus(
    kind: 'uc',
    kindName: 'UC 网盘',
    loggedIn: false,
    expired: false,
    keyringAvailable: true,
  ),
  PanAccountStatus(
    kind: 'aliyun',
    kindName: '阿里云盘',
    loggedIn: false,
    expired: false,
    keyringAvailable: true,
  ),
];

List<SiteAccountStatus> _siteFixtures({
  bool juyingLoggedIn = false,
  String juyingAccount = '',
  bool renrenLoggedIn = false,
}) => <SiteAccountStatus>[
  SiteAccountStatus(
    kind: 'juying',
    kindName: '聚影资源',
    cspClass: 'Juying',
    authMode: 'password_or_token',
    loggedIn: juyingLoggedIn,
    expired: false,
    keyringAvailable: true,
    account: juyingAccount,
    reuseScope: '所有聚影站点源共享此登录态',
    matchedProviders: const <String>['csp-juying-1', 'csp-juying-2'],
    matchedNames: const <String>['聚影资源', '聚影备用'],
  ),
  SiteAccountStatus(
    kind: 'renren',
    kindName: '人人影视',
    cspClass: 'RenRen',
    authMode: 'cookie',
    loggedIn: renrenLoggedIn,
    expired: false,
    keyringAvailable: true,
    reuseScope: '所有人人影视站点源共享此登录态',
    matchedProviders: const <String>['csp-renren-1'],
    matchedNames: const <String>['人人影视'],
  ),
  const SiteAccountStatus(
    kind: 'bili_ys',
    kindName: '哔哩影视',
    cspClass: 'BiliYS',
    authMode: 'cookie',
    loggedIn: false,
    expired: false,
    keyringAvailable: true,
    reuseScope: '所有哔哩影视站点源共享此登录态',
  ),
];

List<LoginProviderAccount> _providerFixtures() => const <LoginProviderAccount>[
  LoginProviderAccount(
    id: 'demo-plugin-source',
    name: '演示插件源',
    kind: 'js',
    loginRequired: true,
    loginSupported: true,
    loginNeedsUsername: true,
    loginQrSupported: false,
    enabled: true,
    siteUrl: 'https://plugin.example.org/',
  ),
];

List<PanAccountStatus> _allNinePanFixtures() => const <PanAccountStatus>[
  PanAccountStatus(
    kind: 'quark',
    kindName: '夸克网盘',
    loggedIn: true,
    expired: false,
    keyringAvailable: true,
    account: '演示主号',
  ),
  PanAccountStatus(
    kind: 'uc',
    kindName: 'UC 网盘',
    loggedIn: true,
    expired: true,
    keyringAvailable: true,
    account: '过期账号',
  ),
  PanAccountStatus(
    kind: 'baidu',
    kindName: '百度网盘',
    loggedIn: false,
    expired: false,
    keyringAvailable: true,
  ),
  PanAccountStatus(
    kind: 'aliyun',
    kindName: '阿里云盘',
    loggedIn: false,
    expired: false,
    keyringAvailable: true,
  ),
  PanAccountStatus(
    kind: '123',
    kindName: '123 云盘',
    loggedIn: false,
    expired: false,
    keyringAvailable: true,
  ),
  PanAccountStatus(
    kind: '115',
    kindName: '115 网盘',
    loggedIn: false,
    expired: false,
    keyringAvailable: true,
  ),
  PanAccountStatus(
    kind: 'tianyi',
    kindName: '天翼云盘',
    loggedIn: false,
    expired: false,
    keyringAvailable: true,
  ),
  PanAccountStatus(
    kind: 'guangya',
    kindName: '光鸭网盘',
    loggedIn: false,
    expired: false,
    keyringAvailable: true,
  ),
  PanAccountStatus(
    kind: 'xunlei',
    kindName: '迅雷云盘',
    loggedIn: false,
    expired: false,
    keyringAvailable: true,
  ),
];

List<SiteAccountStatus> _allFourSiteFixtures() => <SiteAccountStatus>[
  ..._siteFixtures(),
  const SiteAccountStatus(
    kind: 'wn4k',
    kindName: '蜗牛 4K',
    cspClass: 'Wn4k',
    authMode: 'password_or_cookie',
    loggedIn: false,
    expired: false,
    keyringAvailable: true,
    reuseScope: '所有蜗牛 4K 站点源共享此登录态',
  ),
];

void main() {
  tearDown(() {
    debugPanCredentialStatusFetcher = null;
    debugSiteAccountStatusFetcher = null;
    debugSiteAccountLoginCaller = null;
    debugSiteAccountSaveCaller = null;
    debugSiteAccountLogoutCaller = null;
    debugLoginProvidersFetcher = null;
    debugExternalUrlLauncher = null;
    SourinCore.debugCallAsyncTransport = null;
  });

  testWidgets('showPanSettingsPage 推入独立 SettingsSubPage，标题为账号中心并含网盘与站点源分节', (
    tester,
  ) async {
    debugPanCredentialStatusFetcher = () async => _panFixtures();
    debugSiteAccountStatusFetcher = () async => _siteFixtures();
    debugLoginProvidersFetcher = () async => _providerFixtures();

    await tester.pumpWidget(
      _host(
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showPanSettingsPage(context),
              child: const Text('打开账号中心'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开账号中心'));
    await tester.pumpAndSettle();

    expect(find.byType(PanSettingsPage), findsOneWidget);
    expect(find.byType(SettingsSubPage), findsOneWidget);
    expect(find.text('账号中心'), findsOneWidget);
    expect(find.text('网盘账号'), findsOneWidget);
    expect(find.text('站点源账号'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('site-accounts-section')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('site-accounts-grid')), findsOneWidget);
    for (final kind in const ['quark', 'uc', 'aliyun']) {
      final card = find.byKey(ValueKey<String>('pan-account-$kind'));
      final icon = tester.widget<PanDriveIcon>(
        find.descendant(of: card, matching: find.byType(PanDriveIcon)),
      );
      expect(icon.canonicalKind, kind);
      expect(icon.size, 22);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('响应式栅格：宽屏 1200px 多列对齐，窄屏 420px 单列无溢出', (tester) async {
    debugPanCredentialStatusFetcher = () async => _panFixtures();
    debugSiteAccountStatusFetcher = () async => _siteFixtures();
    debugLoginProvidersFetcher = () async => _providerFixtures();

    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    // 宽屏 1200px：3 列栅格，同排卡片 y 一致、x 递增
    tester.view.physicalSize = const Size(1200, 900);
    await tester.pumpWidget(_host(const PanSettingsPage()));
    await tester.pumpAndSettle();

    final quarkRect = tester.getRect(find.byKey(const ValueKey('pan-account-quark')));
    final ucRect = tester.getRect(find.byKey(const ValueKey('pan-account-uc')));
    final aliyunRect = tester.getRect(find.byKey(const ValueKey('pan-account-aliyun')));
    expect(quarkRect.top, closeTo(ucRect.top, 0.5));
    expect(ucRect.top, closeTo(aliyunRect.top, 0.5));
    expect(quarkRect.left, lessThan(ucRect.left));
    expect(ucRect.left, lessThan(aliyunRect.left));

    final juyingRect = tester.getRect(find.byKey(const ValueKey('site-account-juying')));
    final renrenRect = tester.getRect(find.byKey(const ValueKey('site-account-renren')));
    final biliRect = tester.getRect(find.byKey(const ValueKey('site-account-bili_ys')));
    expect(juyingRect.top, closeTo(renrenRect.top, 0.5));
    expect(renrenRect.top, closeTo(biliRect.top, 0.5));
    expect(juyingRect.left, lessThan(renrenRect.left));
    expect(renrenRect.left, lessThan(biliRect.left));
    expect(tester.takeException(), isNull);

    // 窄屏 420px：退化为单列，卡片纵向排列无溢出
    tester.view.physicalSize = const Size(420, 900);
    await tester.pumpWidget(_host(const PanSettingsPage()));
    await tester.pumpAndSettle();

    final narrowQuark = tester.getRect(find.byKey(const ValueKey('pan-account-quark')));
    final narrowUc = tester.getRect(find.byKey(const ValueKey('pan-account-uc')));
    expect(narrowQuark.left, closeTo(narrowUc.left, 0.5));
    expect(narrowQuark.bottom, lessThanOrEqualTo(narrowUc.top + 0.5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('站点源支持账号密码登录、Token/Cookie 保存与登出刷新，未登录态不出现已登录', (
    tester,
  ) async {
    var juyingLoggedIn = false;
    var juyingAccount = '';
    var renrenLoggedIn = false;
    var statusFetches = 0;
    final loginCalls = <List<String>>[];
    final saveCalls = <List<String>>[];
    final logoutCalls = <String>[];

    debugPanCredentialStatusFetcher = () async => const <PanAccountStatus>[];
    debugSiteAccountStatusFetcher = () async {
      statusFetches++;
      return _siteFixtures(
        juyingLoggedIn: juyingLoggedIn,
        juyingAccount: juyingAccount,
        renrenLoggedIn: renrenLoggedIn,
      );
    };
    debugSiteAccountLoginCaller = (kind, account, password) async {
      loginCalls.add(<String>[kind, account, password]);
      juyingLoggedIn = true;
      juyingAccount = account;
      return <String, dynamic>{'ok': true, 'kind': kind, 'account': account};
    };
    debugSiteAccountSaveCaller = (kind, account, secret) async {
      saveCalls.add(<String>[kind, account, secret]);
      renrenLoggedIn = true;
      return <String, dynamic>{'ok': true, 'kind': kind, 'account': account};
    };
    debugSiteAccountLogoutCaller = (kind) async {
      logoutCalls.add(kind);
      if (kind == 'juying') {
        juyingLoggedIn = false;
        juyingAccount = '';
      }
    };

    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1000, 900);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_host(const Scaffold(body: PanSettingsBody())));
    await tester.pumpAndSettle();

    // 未登录态严格不出现「已登录」，且展示复用范围与关联源
    expect(find.textContaining('已登录'), findsNothing);
    expect(find.text('所有聚影站点源共享此登录态'), findsOneWidget);
    expect(find.text('关联源（2）：聚影资源、聚影备用'), findsOneWidget);
    expect(find.byKey(const ValueKey('site-account-logout-juying')), findsNothing);
    expect(statusFetches, 1);

    // ① 聚影账号密码登录
    await tester.ensureVisible(find.byKey(const ValueKey('site-account-login-juying')));
    await tester.tap(find.byKey(const ValueKey('site-account-login-juying')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('site-login-mode-password')), findsOneWidget);
    expect(find.byKey(const ValueKey('site-login-mode-secret')), findsOneWidget);
    final pwdEditable = tester.widget<EditableText>(
      find.descendant(
        of: find.byKey(const ValueKey('site-login-password')),
        matching: find.byType(EditableText),
      ),
    );
    expect(pwdEditable.obscureText, isTrue);

    await tester.enterText(find.byKey(const ValueKey('site-login-account')), 'alice');
    await tester.enterText(find.byKey(const ValueKey('site-login-password')), 's3cret!');
    await tester.tap(find.byKey(const ValueKey('site-login-submit')));
    await tester.pumpAndSettle();

    expect(loginCalls, [
      ['juying', 'alice', 's3cret!'],
    ]);
    expect(statusFetches, 2);
    expect(find.text('已登录聚影资源（应用已读取保存的凭据）'), findsOneWidget);
    expect(find.text('账号：alice'), findsOneWidget);
    expect(find.byKey(const ValueKey('site-account-logout-juying')), findsOneWidget);

    // ② 人人影视仅 Cookie 保存
    await tester.ensureVisible(find.byKey(const ValueKey('site-account-login-renren')));
    await tester.tap(find.byKey(const ValueKey('site-account-login-renren')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('site-login-mode-password')), findsNothing);
    final secretEditable = tester.widget<EditableText>(
      find.descendant(
        of: find.byKey(const ValueKey('site-login-secret')),
        matching: find.byType(EditableText),
      ),
    );
    expect(secretEditable.obscureText, isTrue);

    await tester.enterText(find.byKey(const ValueKey('site-login-account')), '主号');
    await tester.enterText(find.byKey(const ValueKey('site-login-secret')), 'sid=abc123');
    await tester.tap(find.byKey(const ValueKey('site-login-submit')));
    await tester.pumpAndSettle();

    expect(saveCalls, [
      ['renren', '主号', 'sid=abc123'],
    ]);
    expect(statusFetches, 3);
    expect(find.text('已登录人人影视（应用已读取保存的凭据）'), findsOneWidget);

    // ③ 聚影登出并刷新状态
    await tester.ensureVisible(find.byKey(const ValueKey('site-account-logout-juying')));
    await tester.tap(find.byKey(const ValueKey('site-account-logout-juying')));
    await tester.pumpAndSettle();

    expect(logoutCalls, ['juying']);
    expect(statusFetches, 4);
    expect(find.text('需要先登录聚影资源'), findsOneWidget);
    expect(find.byKey(const ValueKey('site-account-logout-juying')), findsNothing);
  });

  testWidgets('插件源账号卡片展示并触发 ProviderLoginPanel 登录弹窗', (tester) async {
    debugPanCredentialStatusFetcher = () async => const <PanAccountStatus>[];
    debugSiteAccountStatusFetcher = () async => const <SiteAccountStatus>[];
    debugLoginProvidersFetcher = () async => _providerFixtures();
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'provider_auth_status') {
        return <String, dynamic>{'loggedIn': false};
      }
      if (command == 'list_providers') {
        return const <Map<String, dynamic>>[];
      }
      return <String, dynamic>{};
    };

    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1000, 900);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_host(const Scaffold(body: PanSettingsBody())));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('provider-account-demo-plugin-source')), findsOneWidget);
    expect(find.text('演示插件源'), findsOneWidget);
    expect(find.text('插件源 · 需登录'), findsOneWidget);

    final btn = find.byKey(const ValueKey('provider-account-login-demo-plugin-source'));
    await tester.ensureVisible(btn);
    await tester.tap(btn);
    await tester.pumpAndSettle();

    expect(find.byType(ProviderLoginPanel), findsOneWidget);
    expect(find.text('登录 演示插件源'), findsOneWidget);
  });

  testWidgets('生产路径单次 pan_auth_status 同时读取 pan、siteAccounts 与 providerAccounts', (
    tester,
  ) async {
    final commands = <String>[];
    SourinCore.debugCallAsyncTransport = (command, args) async {
      commands.add(command);
      expect(command, 'pan_auth_status');
      return <String, dynamic>{
        'accounts': const <Map<String, dynamic>>[],
        'baiduOpenConfigured': false,
        'siteAccounts': <Map<String, dynamic>>[
          <String, dynamic>{
            'kind': 'juying',
            'kindName': '聚影资源',
            'cspClass': 'Juying',
            'authMode': 'password_or_token',
            'loggedIn': false,
            'account': '',
            'expired': false,
            'keyringAvailable': true,
            'reuseScope': '所有聚影站点源共享此登录态',
            'matchedProviders': const <String>['csp-juying-1'],
            'matchedNames': const <String>['聚影资源'],
          },
        ],
        'providerAccounts': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'js-demo',
            'name': 'DemoJS',
            'kind': 'js',
            'loginRequired': true,
            'loginSupported': true,
            'loginNeedsUsername': true,
            'loginQrSupported': false,
            'enabled': true,
          },
        ],
      };
    };

    await tester.pumpWidget(_host(const Scaffold(body: PanSettingsBody())));
    await tester.pumpAndSettle();

    expect(commands, ['pan_auth_status']);
    expect(find.byKey(const ValueKey('site-account-juying')), findsOneWidget);
    expect(find.byKey(const ValueKey('provider-account-js-demo')), findsOneWidget);
    expect(find.textContaining('已登录'), findsNothing);
  });

  testWidgets('siteAccountPresetOf 与 showSiteAccountLoginDialog 支持由 siteKind 直接拉起', (
    tester,
  ) async {
    final juying = siteAccountPresetOf('juying');
    expect(juying.kind, 'juying');
    expect(juying.kindName, '聚影资源');
    expect(juying.supportsPasswordLogin, isTrue);
    expect(juying.secretLabel, 'Token');

    final wn4k = siteAccountPresetOf('wn4k');
    expect(wn4k.kind, 'wn4k');
    expect(wn4k.kindName, '蜗牛 4K');
    expect(wn4k.supportsPasswordLogin, isTrue);
    expect(wn4k.secretLabel, 'Cookie');

    final biliYs = siteAccountPresetOf('bili_ys');
    expect(biliYs.kindName, '哔哩影视');
    expect(biliYs.supportsPasswordLogin, isFalse);
    expect(biliYs.secretLabel, 'Cookie');

    final saved = <List<String>>[];
    debugSiteAccountSaveCaller = (kind, account, secret) async {
      saved.add(<String>[kind, account, secret]);
      return <String, dynamic>{'ok': true, 'kind': kind, 'account': account};
    };

    bool? dialogResult;
    await tester.pumpWidget(
      _host(
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                dialogResult = await showSiteAccountLoginDialog(
                  context,
                  siteKind: 'juying',
                );
              },
              child: const Text('直接拉起聚影登录'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('直接拉起聚影登录'));
    await tester.pumpAndSettle();

    expect(find.text('登录 聚影资源'), findsOneWidget);
    // 切换到 Token 保存模式
    await tester.tap(find.byKey(const ValueKey('site-login-mode-secret')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('site-login-secret')), 'tok-xyz');
    await tester.tap(find.byKey(const ValueKey('site-login-submit')));
    await tester.pumpAndSettle();

    expect(dialogResult, isTrue);
    expect(saved, [
      ['juying', '', 'tok-xyz'],
    ]);
  });

  testWidgets('站点源卡片的关联源英文类名自动映射为中文展示名', (tester) async {
    debugPanCredentialStatusFetcher = () async => _panFixtures();
    debugSiteAccountStatusFetcher = () async => const <SiteAccountStatus>[
      SiteAccountStatus(
        kind: 'juying',
        kindName: '聚影资源',
        cspClass: 'Juying',
        authMode: 'password_or_token',
        loggedIn: false,
        expired: false,
        keyringAvailable: true,
        reuseScope: '所有聚影站点源共享此登录态',
        matchedProviders: <String>['csp-juying'],
        matchedNames: <String>['Juying'],
      ),
      SiteAccountStatus(
        kind: 'wn4k',
        kindName: '蜗牛 4K',
        cspClass: 'Wn4k',
        authMode: 'password_or_cookie',
        loggedIn: false,
        expired: false,
        keyringAvailable: true,
        reuseScope: '所有蜗牛 4K 站点源共享此登录态',
        matchedProviders: <String>['csp-wn4k'],
        matchedNames: <String>['Wn4k'],
      ),
    ];
    debugLoginProvidersFetcher = () async => const <LoginProviderAccount>[];

    await tester.pumpWidget(
      _host(
        const AppScaffold(
          child: PanSettingsPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('关联源（1）：聚影资源'), findsOneWidget);
    expect(find.text('关联源（1）：蜗牛 4K'), findsOneWidget);
    expect(find.textContaining('Juying'), findsNothing);
    expect(find.textContaining('Wn4k'), findsNothing);
  });

  testWidgets('全部 9 家网盘与站点/插件源卡片在 1200px 和 800px 下严格等宽等高', (
    tester,
  ) async {
    debugPanCredentialStatusFetcher = () async => _allNinePanFixtures();
    debugSiteAccountStatusFetcher = () async => _allFourSiteFixtures();
    debugLoginProvidersFetcher = () async => _providerFixtures();

    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    for (final width in const <double>[1200, 800]) {
      tester.view.physicalSize = Size(width, 2400);
      await tester.pumpWidget(_host(const PanSettingsPage()));
      await tester.pumpAndSettle();

      final cardKeys = <String>[
        for (final p in _allNinePanFixtures()) 'pan-account-${p.kind}',
        for (final s in _allFourSiteFixtures()) 'site-account-${s.kind}',
        'provider-account-demo-plugin-source',
      ];
      final firstSize = tester.getSize(find.byKey(ValueKey<String>(cardKeys.first)));
      expect(firstSize.width, greaterThan(180));
      expect(firstSize.height, greaterThan(180));

      for (final key in cardKeys) {
        final size = tester.getSize(find.byKey(ValueKey<String>(key)));
        expect(
          size.width,
          closeTo(firstSize.width, 0.5),
          reason: '宽度 $width 下卡片 $key 宽度必须一致',
        );
        expect(
          size.height,
          closeTo(firstSize.height, 0.5),
          reason: '宽度 $width 下卡片 $key 高度必须一致',
        );
      }
      expect(find.byKey(const ValueKey<String>('pan-password-123-form')), findsNothing);
      expect(find.byKey(const ValueKey<String>('pan-account-pwdjump-123')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('pan-baidu-open-token')), findsOneWidget);
      final tianyiCard = find.byKey(const ValueKey<String>('pan-account-tianyi'));
      expect(
        find.descendant(
          of: tianyiCard,
          matching: find.byKey(const ValueKey('pan-account-qrlogin-tianyi')),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: tianyiCard,
          matching: find.text('扫码登录'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: tianyiCard,
          matching: find.byKey(const ValueKey('pan-account-weblogin-tianyi')),
        ),
        findsNothing,
      );
      expect(find.textContaining('天翼登录协议尚未完成'), findsNothing);
      expect(find.text('暂不支持登录'), findsNothing);
      final qrPanelSize = tester.getSize(
        find.byKey(const ValueKey<String>('pan-tools-qr-panel')),
      );
      final sharePanelSize = tester.getSize(
        find.byKey(const ValueKey<String>('pan-tools-share-panel')),
      );
      final qrPanelTopLeft = tester.getTopLeft(
        find.byKey(const ValueKey<String>('pan-tools-qr-panel')),
      );
      final sharePanelTopLeft = tester.getTopLeft(
        find.byKey(const ValueKey<String>('pan-tools-share-panel')),
      );
      expect(
        qrPanelSize.width,
        closeTo(sharePanelSize.width, 0.5),
        reason: '宽度 $width 下底部两个工具面板宽度必须一致',
      );
      if ((qrPanelTopLeft.dy - sharePanelTopLeft.dy).abs() < 1.0) {
        expect(
          qrPanelSize.height,
          closeTo(sharePanelSize.height, 0.5),
          reason: '宽度 $width 并排时底部两个工具面板高度必须一致',
        );
      }
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('全部网盘、内置站点源及插件源展示可点击网址并触发外链跳转与失败提示', (
    tester,
  ) async {
    final launched = <Uri>[];
    var shouldSucceed = true;
    debugExternalUrlLauncher = (uri) async {
      launched.add(uri);
      return shouldSucceed;
    };
    debugPanCredentialStatusFetcher = () async => _allNinePanFixtures();
    debugSiteAccountStatusFetcher = () async => _allFourSiteFixtures();
    debugLoginProvidersFetcher = () async => _providerFixtures();

    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1200, 2600);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_host(const PanSettingsPage()));
    await tester.pumpAndSettle();

    const expectedPanUrls = <String, String>{
      'quark': 'https://pan.quark.cn/',
      'uc': 'https://drive.uc.cn/',
      'baidu': 'https://pan.baidu.com/',
      'aliyun': 'https://www.alipan.com/',
      '123': 'https://www.123pan.com/',
      '115': 'https://115.com/',
      'tianyi': 'https://cloud.189.cn/',
      'guangya': 'https://guangyapan.com/',
      'xunlei': 'https://pan.xunlei.com/',
    };
    for (final entry in expectedPanUrls.entries) {
      final link = find.byKey(ValueKey<String>('pan-account-url-${entry.key}'));
      expect(link, findsOneWidget);
      await tester.ensureVisible(link);
      await tester.tap(link);
      await tester.pump();
      expect(launched.last.toString(), entry.value);
    }

    const expectedSiteUrls = <String, String>{
      'juying': 'https://www.jying.top/',
      'wn4k': 'https://wn4k.com/',
      'renren': 'https://www.rrdynb.com/',
      'bili_ys': 'https://www.bilibili.com/',
    };
    for (final entry in expectedSiteUrls.entries) {
      final link = find.byKey(ValueKey<String>('site-account-url-${entry.key}'));
      expect(link, findsOneWidget);
      await tester.ensureVisible(link);
      await tester.tap(link);
      await tester.pump();
      expect(launched.last.toString(), entry.value);
    }

    final providerLink = find.byKey(
      const ValueKey<String>('provider-account-url-demo-plugin-source'),
    );
    expect(providerLink, findsOneWidget);
    await tester.ensureVisible(providerLink);
    await tester.tap(providerLink);
    await tester.pump();
    expect(launched.last.toString(), 'https://plugin.example.org/');

    // 打开外链失败时展示错误提示且不抛异常
    shouldSucceed = false;
    final quarkLink = find.byKey(const ValueKey<String>('pan-account-url-quark'));
    await tester.ensureVisible(quarkLink);
    await tester.tap(quarkLink);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('account-link-error')), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 站点源登录弹窗顶部同样展示对应可点击网址
    shouldSucceed = true;
    final juyingLoginBtn = find.byKey(
      const ValueKey<String>('site-account-login-juying'),
    );
    await tester.ensureVisible(juyingLoginBtn);
    await tester.tap(juyingLoginBtn);
    await tester.pumpAndSettle();
    final dialogLink = find.byKey(const ValueKey<String>('site-login-url-juying'));
    expect(dialogLink, findsOneWidget);
    await tester.tap(dialogLink);
    await tester.pump();
    expect(launched.last.toString(), 'https://www.jying.top/');
    expect(tester.takeException(), isNull);
  });

  test('parseExternalHttpUrl 仅放行合法 HTTP/HTTPS 网址并拦截非法协议与控制字符', () {
    expect(parseExternalHttpUrl('https://pan.quark.cn/')?.host, 'pan.quark.cn');
    expect(parseExternalHttpUrl('http://example.com/a?x=1&y=2')?.scheme, 'http');
    expect(parseExternalHttpUrl(''), isNull);
    expect(parseExternalHttpUrl('   '), isNull);
    expect(parseExternalHttpUrl('javascript:alert(1)'), isNull);
    expect(parseExternalHttpUrl('file:///etc/passwd'), isNull);
    expect(parseExternalHttpUrl('https://'), isNull);
    expect(parseExternalHttpUrl('https://pan.quark.cn/\nopen'), isNull);
    expect(parseExternalHttpUrl('https://pan.quark.cn/\x00test'), isNull);
  });

  test('手机系统浏览器保留网址中的中文路径、编码参数和片段', () {
    final uri = parseExternalHttpUrl(
      'https://example.org/网盘?next=%2Ffolder%3Fa%3D1%26b%3D2&lang=zh#help',
    )!;
    for (final os in ['ios', 'android']) {
      final url = externalBrowserPluginUrl(uri, operatingSystem: os);
      expect(url, isNotNull);
      expect(url.toString(), uri.toString());
      expect(url!.queryParameters['next'], '/folder?a=1&b=2');
    }
    for (final os in ['macos', 'windows', 'linux']) {
      expect(externalBrowserPluginUrl(uri, operatingSystem: os), isNull);
    }
  });

  testWidgets('浅色与深色主题在 420px 与 1200px 下无布局溢出且未登录态不出现已登录', (
    tester,
  ) async {
    final unloggedPans = <PanAccountStatus>[
      for (final p in _allNinePanFixtures())
        PanAccountStatus(
          kind: p.kind,
          kindName: p.kindName,
          loggedIn: false,
          expired: false,
          keyringAvailable: true,
        ),
    ];
    debugPanCredentialStatusFetcher = () async => unloggedPans;
    debugSiteAccountStatusFetcher = () async => _allFourSiteFixtures();
    debugLoginProvidersFetcher = () async => _providerFixtures();

    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    addTearDown(() => Device.overrideKind(null));

    for (final brightness in const <Brightness>[Brightness.light, Brightness.dark]) {
      for (final width in const <double>[420, 1200]) {
        Device.overrideKind(width == 420 ? DeviceKind.touchOnly : DeviceKind.desktop);
        tester.view.physicalSize = Size(width, 900);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(_host(const PanSettingsPage(), brightness: brightness));
        await tester.pumpAndSettle();
        if (Device.isTouchOnly) {
          expect(find.textContaining('WebView2'), findsNothing);
          expect(find.text('网页登录'), findsNothing);
        }
        expect(find.textContaining('已登录'), findsNothing);
        expect(find.textContaining('登录成功'), findsNothing);
        expect(tester.takeException(), isNull);
      }
    }
  });
}

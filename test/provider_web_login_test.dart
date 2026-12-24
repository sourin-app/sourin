import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/provider_login_panel.dart';
import 'package:sourin_spike/ui/widgets/provider_web_login.dart';

Widget _host(Widget child) {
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

class _FakeWebLoginWindow implements ProviderWebLoginWindow {
  _FakeWebLoginWindow(this.cookies);

  List<CapturedWebCookie> cookies;
  final Completer<void> _closeCompleter = Completer<void>();
  bool closed = false;

  @override
  Future<void> get onClose => _closeCompleter.future;

  @override
  Future<List<CapturedWebCookie>> readCookies() async =>
      List<CapturedWebCookie>.of(cookies);

  @override
  Future<void> close() async {
    closed = true;
    if (!_closeCompleter.isCompleted) {
      _closeCompleter.complete();
    }
  }
}

void main() {
  tearDown(() {
    debugProviderWebLoginHandler = null;
    debugClearProviderWebLoginCookies = null;
    SourinCore.debugCallAsyncTransport = null;
  });

  group('Capabilities & ProviderWebLoginSpec 解析与安全校验', () {
    test('Capabilities.fromJson 解析声明式网页登录字段', () {
      final caps = Capabilities.fromJson(const {
        'vod': true,
        'login_required': true,
        'login_supported': true,
        'login_web_url': 'https://auth.example.test/login',
        'login_web_cookie_domain': 'example.test',
        'login_web_cookie_keys': ['sid', 'token'],
      });
      expect(caps.loginWebSupported, isTrue);
      expect(caps.loginWebUrl, 'https://auth.example.test/login');
      expect(caps.loginWebCookieDomain, 'example.test');
      expect(caps.loginWebCookieKeys, ['sid', 'token']);

      final incomplete = Capabilities.fromJson(const {
        'login_web_url': 'https://auth.example.test/login',
        'login_web_cookie_domain': 'example.test',
        'login_web_cookie_keys': <String>[],
      });
      expect(incomplete.loginWebSupported, isFalse);
    });

    test('标签边界域匹配阻止前缀拼接绕过并拒绝非 https 链接', () {
      expect(providerWebCookieDomainMatches('auth.example.test', 'example.test'), isTrue);
      expect(providerWebCookieDomainMatches('.example.test', 'example.test'), isTrue);
      expect(providerWebCookieDomainMatches('evil-example.test', 'example.test'), isFalse);

      final httpSpec = ProviderWebLoginSpec.fromCapabilities(
        providerId: 'demo',
        providerName: '示例源',
        caps: const Capabilities(
          loginWebUrl: 'http://auth.example.test/login',
          loginWebCookieDomain: 'example.test',
          loginWebCookieKeys: ['sid'],
        ),
      );
      expect(httpSpec, isNull);

      final mismatchedSpec = ProviderWebLoginSpec.fromCapabilities(
        providerId: 'demo',
        providerName: '示例源',
        caps: const Capabilities(
          loginWebUrl: 'https://other.test/login',
          loginWebCookieDomain: 'example.test',
          loginWebCookieKeys: ['sid'],
        ),
      );
      expect(mismatchedSpec, isNull);
    });

    test('Cookie 捕获仅取目标域并过滤含分隔符的异常键', () {
      const spec = ProviderWebLoginSpec(
        providerId: 'demo',
        providerName: '示例源',
        loginUrl: 'https://auth.example.test/login',
        cookieDomainSuffix: 'example.test',
        requiredKeys: ['sid', 'token'],
      );
      const cookies = [
        CapturedWebCookie(domain: 'other.test', name: 'sid', value: 'wrong'),
        CapturedWebCookie(domain: '.example.test', name: 'sid', value: 's1'),
        CapturedWebCookie(domain: 'auth.example.test', name: 'token', value: 't2'),
        CapturedWebCookie(domain: '.example.test', name: 'bad;name', value: 'x'),
        CapturedWebCookie(domain: '.example.test', name: 'badval', value: 'v;inject=1'),
      ];
      expect(providerWebLoginCaptured(cookies, spec), isTrue);
      expect(providerWebLoginMissingKeys(cookies, spec), isEmpty);
      expect(providerWebBuildCookieString(cookies, spec), 'sid=s1; token=t2');
    });

    test('Cookie 键名匹配大小写不敏感且拼装保留原始大小写', () {
      const spec = ProviderWebLoginSpec(
        providerId: 'demo',
        providerName: '示例源',
        loginUrl: 'https://auth.example.test/login',
        cookieDomainSuffix: 'example.test',
        requiredKeys: ['authorization'],
      );
      const initial = [
        CapturedWebCookie(domain: '.example.test', name: 'Authorization', value: 'old'),
      ];
      const updated = [
        CapturedWebCookie(domain: '.example.test', name: 'Authorization', value: 'fresh'),
      ];
      final baseline = providerWebAuthBaseline(initial, spec);
      expect(baseline['authorization'], 'old');
      expect(providerWebLoginCaptured(updated, spec), isTrue);
      expect(providerWebLoginMissingKeys(updated, spec), isEmpty);
      expect(providerWebAuthenticationChanged(initial, spec, baseline), isFalse);
      expect(providerWebAuthenticationChanged(updated, spec, baseline), isTrue);
      expect(providerWebBuildCookieString(updated, spec), 'Authorization=fresh');
    });
  });

  group('ProviderWebLoginWaitingDialog 捕获与基线保护', () {
    const spec = ProviderWebLoginSpec(
      providerId: 'cloud-demo',
      providerName: '示例存储源',
      loginUrl: 'https://auth.example.test/login',
      cookieDomainSuffix: 'example.test',
      requiredKeys: ['sid'],
    );

    testWidgets('已有登录会话时自动提交 Cookie 并关闭，无需手动点击', (tester) async {
      final window = _FakeWebLoginWindow(const [
        CapturedWebCookie(domain: '.example.test', name: 'sid', value: 'old-val'),
      ]);
      String? submittedCookie;
      Map<String, dynamic>? dialogResult;

      await tester.pumpWidget(_host(
        Builder(
          builder: (context) => ui.FilledButton(
            onPressed: () async {
              dialogResult = await showDialog<Map<String, dynamic>?>(
                context: context,
                builder: (_) => ProviderWebLoginWaitingDialog(
                  window: window,
                  spec: spec,
                  initialAuthKeys: const {'sid': 'old-val'},
                  submitCookie: (cookie) async {
                    submittedCookie = cookie;
                    return {'token': 'ok', 'display_name': '测试用户'};
                  },
                ),
              );
            },
            child: const Text('打开等待弹窗'),
          ),
        ),
      ));

      await tester.tap(find.text('打开等待弹窗'));
      await tester.pump();
      await tester.pumpAndSettle();

      expect(submittedCookie, 'sid=old-val');
      expect(dialogResult?['display_name'], '测试用户');
      expect(window.closed, isTrue);
    });

    testWidgets('已有登录会话自动提交失败后不重复提交，可点击「使用当前登录态」重试成功',
        (tester) async {
      final window = _FakeWebLoginWindow(const [
        CapturedWebCookie(domain: '.example.test', name: 'sid', value: 'old-val'),
      ]);
      var submitCount = 0;
      Map<String, dynamic>? dialogResult;

      await tester.pumpWidget(_host(
        Builder(
          builder: (context) => ui.FilledButton(
            onPressed: () async {
              dialogResult = await showDialog<Map<String, dynamic>?>(
                context: context,
                builder: (_) => ProviderWebLoginWaitingDialog(
                  window: window,
                  spec: spec,
                  initialAuthKeys: const {'sid': 'old-val'},
                  submitCookie: (cookie) async {
                    submitCount++;
                    if (submitCount == 1) throw StateError('temporary');
                    return {'token': 'ok', 'display_name': '重试用户'};
                  },
                ),
              );
            },
            child: const Text('打开等待弹窗'),
          ),
        ),
      ));

      await tester.tap(find.text('打开等待弹窗'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(submitCount, 1);
      expect(find.textContaining('提交网页登录凭据失败'), findsOneWidget);

      await tester.pump(const Duration(seconds: 5));
      expect(submitCount, 1);

      await tester.tap(find.byKey(const ValueKey<String>('provider-web-login-confirm-existing')));
      await tester.pumpAndSettle();
      expect(submitCount, 2);
      expect(dialogResult?['display_name'], '重试用户');
      expect(window.closed, isTrue);
    });

    testWidgets('检测到新登录态后自动提交 Cookie 并返回会话', (tester) async {
      final window = _FakeWebLoginWindow(const [
        CapturedWebCookie(domain: '.example.test', name: 'sid', value: 'fresh-val'),
      ]);
      String? submittedCookie;
      Map<String, dynamic>? dialogResult;

      await tester.pumpWidget(_host(
        Builder(
          builder: (context) => ui.FilledButton(
            onPressed: () async {
              dialogResult = await showDialog<Map<String, dynamic>?>(
                context: context,
                builder: (_) => ProviderWebLoginWaitingDialog(
                  window: window,
                  spec: spec,
                  initialAuthKeys: const {'sid': ''},
                  submitCookie: (cookie) async {
                    submittedCookie = cookie;
                    return {'token': 'ok', 'display_name': '新会话用户'};
                  },
                ),
              );
            },
            child: const Text('打开等待弹窗'),
          ),
        ),
      ));

      await tester.tap(find.text('打开等待弹窗'));
      await tester.pump();
      await tester.pumpAndSettle();

      expect(submittedCookie, 'sid=fresh-val');
      expect(dialogResult?['display_name'], '新会话用户');
      expect(window.closed, isTrue);
    });
  });

  group('ProviderLoginPanel 网页登录页签集成', () {
    testWidgets('仅声明网页登录时默认落在网页登录页签，登录后刷新状态并递增 sessionRevision',
        (tester) async {
      var onLoggedInCount = 0;
      final beforeRev = ProviderLoginPanel.sessionRevision.value;
      ProviderWebLoginSpec? receivedSpec;

      debugProviderWebLoginHandler = (spec) async {
        receivedSpec = spec;
        return {'token': 'ok', 'display_name': 'WebUser'};
      };

      await tester.pumpWidget(_host(ProviderLoginPanel(
        providerId: 'demo-web',
        providerName: '示例网页源',
        caps: const Capabilities(
          loginRequired: true,
          loginSupported: true,
          loginNeedsUsername: false,
          loginWebUrl: 'https://auth.example.test/login',
          loginWebCookieDomain: 'example.test',
          loginWebCookieKeys: ['sid'],
        ),
        defaultOpen: true,
        debugSessionStateOverride: SessionState.expired,
        onLoggedIn: () => onLoggedInCount++,
      )));
      await tester.pumpAndSettle();

      expect(find.text('扫码登录'), findsNothing);
      expect(find.text('网页登录'), findsOneWidget);
      expect(find.text('其它方式'), findsOneWidget);
      expect(find.byKey(const ValueKey('web-login-start-button')), findsOneWidget);
      expect(find.byType(ui.TextField), findsNothing);

      // 切到「其它方式」应可见 Cookie 粘贴表单
      await tester.tap(find.text('其它方式'));
      await tester.pumpAndSettle();
      expect(find.byType(ui.TextField), findsOneWidget);

      // 切回「网页登录」并完成登录
      await tester.tap(find.text('网页登录'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('web-login-start-button')));
      await tester.pumpAndSettle();

      expect(receivedSpec?.providerId, 'demo-web');
      expect(receivedSpec?.loginUrl, 'https://auth.example.test/login');
      expect(receivedSpec?.cookieDomainSuffix, 'example.test');
      expect(receivedSpec?.requiredKeys, ['sid']);
      expect(find.text('已登录'), findsOneWidget);
      expect(find.text('WebUser'), findsOneWidget);
      expect(onLoggedInCount, 1);
      expect(ProviderLoginPanel.sessionRevision.value, beforeRev + 1);
    });

    testWidgets('同时声明扫码与网页登录时默认扫码页签，并可在三页签间切换',
        (tester) async {
      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'provider_session_state':
            return 'expired';
          case 'provider_session':
            return null;
          case 'provider_qr_login_start':
            return {
              'key': 'qr-1',
              'url': 'https://auth.example.test/qr',
              'svg': '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><rect width="10" height="10" fill="#000"/></svg>',
            };
          case 'provider_qr_login_poll':
            return {'status': 'pending', 'message': '等待扫码…'};
          default:
            return null;
        }
      };

      await tester.pumpWidget(_host(const ProviderLoginPanel(
        providerId: 'demo-both',
        providerName: '双模登录源',
        caps: Capabilities(
          loginRequired: true,
          loginSupported: true,
          loginQrSupported: true,
          loginNeedsUsername: false,
          loginWebUrl: 'https://auth.example.test/login',
          loginWebCookieDomain: 'example.test',
          loginWebCookieKeys: ['sid'],
        ),
        defaultOpen: true,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('扫码登录'), findsOneWidget);
      expect(find.text('网页登录'), findsOneWidget);
      expect(find.text('其它方式'), findsOneWidget);
      expect(find.byKey(const ValueKey('qr-refresh-button')), findsOneWidget);

      await tester.tap(find.text('网页登录'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('web-login-start-button')), findsOneWidget);

      await tester.tap(find.text('其它方式'));
      await tester.pumpAndSettle();
      expect(find.byType(ui.TextField), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('扫码登录后登出再切回扫码页签会重新申请二维码，不复用旧二维码', (tester) async {
      var qrStartCalls = 0;
      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'provider_logout':
            return null;
          case 'provider_qr_login_start':
            qrStartCalls++;
            return {
              'key': 'qr-$qrStartCalls',
              'url': 'https://auth.example.test/qr',
              'svg': '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><rect width="10" height="10" fill="#000"/></svg>',
            };
          case 'provider_qr_login_poll':
            return {
              'status': 'confirmed',
              'message': '登录成功',
              'session': {'token': 'demo', 'display_name': '扫码用户'},
            };
          default:
            return null;
        }
      };

      await tester.pumpWidget(_host(const ProviderLoginPanel(
        providerId: 'demo-qr-reset',
        providerName: '扫码登录源',
        caps: Capabilities(
          loginRequired: false,
          loginSupported: true,
          loginQrSupported: true,
          loginNeedsUsername: false,
        ),
        defaultOpen: true,
        debugSessionStateOverride: SessionState.notRequired,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(qrStartCalls, 1);

      // 等待首次轮询返回 confirmed，使面板进入已登录状态
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('扫码用户'), findsOneWidget);

      await tester.tap(find.text('登出'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.text('登录'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.text('扫码登录'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(qrStartCalls, 2);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('登出时按插件声明的网页登录域清理对应 Cookie（通用能力）', (tester) async {
      final cleared = <String>[];
      debugClearProviderWebLoginCookies = (suffix) async => cleared.add(suffix);
      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'provider_session':
            return {'token': 'demo', 'display_name': '测试用户'};
          case 'provider_session_state':
            return 'active';
          case 'provider_logout':
          case 'forget_provider_credentials':
            return null;
          default:
            return null;
        }
      };

      await tester.pumpWidget(_host(const ProviderLoginPanel(
        providerId: 'demo-web-logout',
        providerName: '网页登录源',
        caps: Capabilities(
          loginRequired: false,
          loginSupported: true,
          loginNeedsUsername: false,
          loginWebUrl: 'https://auth.example.test/login',
          loginWebCookieDomain: 'example.test',
          loginWebCookieKeys: ['sid'],
        ),
        defaultOpen: true,
      )));
      await tester.pumpAndSettle();

      await tester.tap(find.text('登出'));
      await tester.pumpAndSettle();
      expect(cleared, ['example.test']);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('未声明网页登录的源登出时不清理任何网页 Cookie', (tester) async {
      final cleared = <String>[];
      debugClearProviderWebLoginCookies = (suffix) async => cleared.add(suffix);
      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'provider_session':
            return {'token': 'demo', 'display_name': '测试用户'};
          case 'provider_session_state':
            return 'active';
          case 'provider_logout':
            return null;
          default:
            return null;
        }
      };

      await tester.pumpWidget(_host(const ProviderLoginPanel(
        providerId: 'demo-no-web',
        providerName: '非网页登录源',
        caps: Capabilities(
          loginRequired: false,
          loginSupported: true,
          loginNeedsUsername: false,
        ),
        defaultOpen: true,
      )));
      await tester.pumpAndSettle();

      await tester.tap(find.text('登出'));
      await tester.pumpAndSettle();
      expect(cleared, isEmpty);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });
}

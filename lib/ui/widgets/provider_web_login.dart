import 'dart:async';
import 'dart:io' show Platform;

import 'package:desktop_webview_window/desktop_webview_window.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/device.dart' show Device;
import '../../core/ffi.dart' show userErrorText;
import '../../core/models.dart' show Capabilities;
import '../../core/sourin_api.dart' show SourinApi;
import '../../design/widgets/app_glass_dialog.dart';
import '../../design/widgets/app_text_button.dart';
import '../tokens.dart';
import 'app_loading.dart';
import 'overlay_motion.dart' show showAppDialog;

/// 通用声明式网页登录配置（来自插件 Capabilities，主仓不包含任何站名或网盘域名）
class ProviderWebLoginSpec {
  const ProviderWebLoginSpec({
    required this.providerId,
    required this.providerName,
    required this.loginUrl,
    required this.cookieDomainSuffix,
    required this.requiredKeys,
  });

  final String providerId;
  final String providerName;
  final String loginUrl;
  final String cookieDomainSuffix;
  final List<String> requiredKeys;

  static ProviderWebLoginSpec? fromCapabilities({
    required String providerId,
    required String providerName,
    required Capabilities caps,
  }) {
    if (!caps.loginWebSupported) return null;
    final url = caps.loginWebUrl!.trim();
    final domain = caps.loginWebCookieDomain!
        .trim()
        .replaceFirst(RegExp(r'^\.+'), '')
        .toLowerCase();
    final keys = caps.loginWebCookieKeys
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) return null;
    if (!providerWebCookieDomainMatches(uri.host, domain) || keys.isEmpty) {
      return null;
    }
    return ProviderWebLoginSpec(
      providerId: providerId,
      providerName: providerName.trim().isEmpty ? providerId : providerName.trim(),
      loginUrl: url,
      cookieDomainSuffix: domain,
      requiredKeys: keys,
    );
  }
}

/// 捕获到的一条 Cookie（与底层插件解耦，便于单测构造夹具）
class CapturedWebCookie {
  const CapturedWebCookie({
    required this.domain,
    required this.name,
    required this.value,
  });

  final String domain;
  final String name;
  final String value;
}

const Duration providerWebLoginRequestTimeout = Duration(seconds: 10);
const Duration providerWebLoginTimeout = Duration(seconds: 120);

/// 域后缀匹配（严格按标签边界，防止 evil-example.com 冒充 example.com）
bool providerWebCookieDomainMatches(String domain, String suffix) {
  final d = domain.trim().replaceFirst(RegExp(r'^\.+'), '').toLowerCase();
  final s = suffix.trim().replaceFirst(RegExp(r'^\.+'), '').toLowerCase();
  if (d.isEmpty || s.isEmpty) return false;
  return d == s || d.endsWith('.$s');
}

/// 过滤目标域上的 Cookie
List<CapturedWebCookie> providerWebTargetDomainCookies(
  List<CapturedWebCookie> cookies,
  ProviderWebLoginSpec spec,
) {
  return cookies
      .where((c) => providerWebCookieDomainMatches(c.domain, spec.cookieDomainSuffix))
      .toList(growable: false);
}

Map<String, String> _providerWebCookieValues(
  List<CapturedWebCookie> cookies,
  ProviderWebLoginSpec spec,
) {
  final values = <String, String>{};
  final invalidName = RegExp(r'[=;\s\x00-\x1f\x7f]');
  final invalidValue = RegExp(r'[;\x00-\x1f\x7f]');
  final controlCharacter = RegExp(r'[\x00-\x1f\x7f]');
  for (final cookie in providerWebTargetDomainCookies(cookies, spec)) {
    if (controlCharacter.hasMatch(cookie.name)) continue;
    final name = cookie.name.trim();
    if (name.isEmpty || invalidName.hasMatch(name)) continue;
    values[name] =
        invalidValue.hasMatch(cookie.value) ? '' : cookie.value.trim();
  }
  return values;
}

Map<String, String> _providerWebCookieValuesLower(
  List<CapturedWebCookie> cookies,
  ProviderWebLoginSpec spec,
) {
  final raw = _providerWebCookieValues(cookies, spec);
  final lower = <String, String>{};
  for (final entry in raw.entries) {
    final k = entry.key.toLowerCase();
    if (entry.value.isNotEmpty || !lower.containsKey(k)) {
      lower[k] = entry.value;
    }
  }
  return lower;
}

/// 目标域上缺失的关键登录态 Cookie 键名（键名按大小写不敏感匹配，兼容站点头/Cookie 命名差异）
List<String> providerWebLoginMissingKeys(
  List<CapturedWebCookie> cookies,
  ProviderWebLoginSpec spec,
) {
  final target = _providerWebCookieValuesLower(cookies, spec);
  final missing = <String>[];
  for (final key in spec.requiredKeys) {
    if (target[key.toLowerCase()]?.isNotEmpty != true) missing.add(key);
  }
  return missing;
}

/// 目标域关键 Cookie 是否全部存在且非空
bool providerWebLoginCaptured(
  List<CapturedWebCookie> cookies,
  ProviderWebLoginSpec spec,
) {
  return spec.requiredKeys.isNotEmpty &&
      providerWebLoginMissingKeys(cookies, spec).isEmpty;
}

/// 拼装安全的 `k=v; ...` Cookie 串（仅取目标域，丢弃含分隔符/控制符的注入键）
String? providerWebBuildCookieString(
  List<CapturedWebCookie> cookies,
  ProviderWebLoginSpec spec,
) {
  final parts = _providerWebCookieValues(cookies, spec);
  parts.removeWhere((_, value) => value.isEmpty);
  if (parts.isEmpty) return null;
  return parts.entries.map((entry) => '${entry.key}=${entry.value}').join('; ');
}

/// 导航前读取认证键基线，避免静默误用旧会话
Map<String, String> providerWebAuthBaseline(
  List<CapturedWebCookie> cookies,
  ProviderWebLoginSpec spec,
) {
  final values = _providerWebCookieValuesLower(cookies, spec);
  return Map.unmodifiable({
    for (final key in spec.requiredKeys) key: values[key.toLowerCase()] ?? '',
  });
}

/// 判断是否产生了新的有效登录态
bool providerWebAuthenticationChanged(
  List<CapturedWebCookie> cookies,
  ProviderWebLoginSpec spec,
  Map<String, String>? baseline,
) {
  if (baseline == null || !providerWebLoginCaptured(cookies, spec)) return false;
  final current = providerWebAuthBaseline(cookies, spec);
  return spec.requiredKeys.any((key) => current[key] != (baseline[key] ?? ''));
}

/// 检查当前桌面环境是否可用独立 WebView 窗口
Future<bool> providerWebviewRuntimeAvailable() async {
  if (!Device.isDesktop) return true;
  try {
    return await WebviewWindow.isWebviewAvailable()
        .timeout(providerWebLoginRequestTimeout);
  } catch (_) {
    return false;
  }
}

/// 抽象桌面网页登录窗口，便于单测注入夹具
abstract interface class ProviderWebLoginWindow {
  Future<void> get onClose;
  Future<List<CapturedWebCookie>> readCookies();
  Future<void> close();
}

class _NativeDesktopWebLoginWindow implements ProviderWebLoginWindow {
  const _NativeDesktopWebLoginWindow(this.webview);
  final Webview webview;

  @override
  Future<void> get onClose => webview.onClose;

  @override
  Future<void> close() => webview.close();

  @override
  Future<List<CapturedWebCookie>> readCookies() async => [
        for (final c in await webview.getAllCookies())
          CapturedWebCookie(domain: c.domain, name: c.name, value: c.value),
      ];
}

Future<void> _closeWindowSafely(Future<void> Function() close) async {
  try {
    await close().timeout(providerWebLoginRequestTimeout);
  } catch (_) {}
}

/// 仅测试用：替换网页登录弹窗执行流程，避免单测唤起原生浏览器窗口
@visibleForTesting
Future<Map<String, dynamic>?> Function(ProviderWebLoginSpec spec)?
    debugProviderWebLoginHandler;

/// 仅测试用：替换按域清理网页登录 Cookie 的平台实现。
@visibleForTesting
Future<void> Function(String domainSuffix)? debugClearProviderWebLoginCookies;

/// 按插件声明的 `login_web_cookie_domain` 清理对应域的网页登录 Cookie。
///
/// 通用能力：任何声明了网页登录的插件在登出时都通过同一入口清理；
/// 只删除域名匹配目标后缀的 Cookie，不影响其它站点或其它插件的登录态。
/// 目前依赖 flutter_inappwebview 的 CookieManager（macOS / iOS / Android）；
/// Windows / Linux 桌面 WebView 暂未暴露按域删除接口，安全跳过。
Future<void> clearProviderWebLoginCookies(String domainSuffix) async {
  final debug = debugClearProviderWebLoginCookies;
  if (debug != null) return debug(domainSuffix);
  final suffix =
      domainSuffix.trim().replaceFirst(RegExp(r'^\.+'), '').toLowerCase();
  if (suffix.isEmpty) return;
  if (!(Platform.isMacOS || Platform.isIOS || Platform.isAndroid)) return;
  try {
    final manager = CookieManager.instance();
    final all = await manager.getAllCookies();
    for (final cookie in all) {
      final domain = (cookie.domain ?? '').trim();
      if (domain.isEmpty ||
          !providerWebCookieDomainMatches(domain, suffix)) {
        continue;
      }
      final host = domain.replaceFirst(RegExp(r'^\.+'), '');
      final rawPath = (cookie.path ?? '/').trim();
      final path = rawPath.isEmpty ? '/' : rawPath;
      await manager.deleteCookie(
        url: WebUri('https://$host/'),
        name: cookie.name,
        path: path,
        domain: domain,
      );
    }
  } catch (_) {
    // 清理失败不阻塞登出主流程。
  }
}

/// 打开通用应用内网页登录，并在捕获到目标 Cookie 后自动提交给插件 `login('', cookie)`。
/// 返回登录成功后的会话对象；用户取消、超时或失败时返回 null。
Future<Map<String, dynamic>?> showProviderWebLogin(
  BuildContext context, {
  required ProviderWebLoginSpec spec,
}) async {
  final debugHandler = debugProviderWebLoginHandler;
  if (debugHandler != null) {
    return debugHandler(spec);
  }
  if (!Device.isDesktop) {
    return showAppDialog<Map<String, dynamic>?>(
      context: context,
      builder: (_) => _MobileProviderWebLoginDialog(spec: spec),
    );
  }

  if (!await providerWebviewRuntimeAvailable()) {
    if (!context.mounted) return null;
    await showAppDialog<void>(
      context: context,
      builder: (dctx) => AppGlassDialog(
        title: '网页登录不可用',
        content: Text(
          Platform.isWindows
              ? '当前系统未检测到可用的 WebView2 运行时，无法打开登录窗口。请安装 Microsoft Edge WebView2 Runtime 后重试，或改用其它登录方式。'
              : '当前设备无法打开内置网页登录窗口，请改用其它登录方式。',
          style: TextStyle(
            fontSize: FontSizes.cap,
            color: Theme.of(dctx).colorScheme.onSurface,
          ),
        ),
        actions: Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            AppTextButton(
              onPressed: () => Navigator.of(dctx).pop(),
              child: const Text('关闭'),
            ),
          ],
        ),
      ),
    );
    return null;
  }

  if (!context.mounted) return null;
  Webview? createdWindow;
  Map<String, String>? initialBaseline;
  var abandoned = false;
  try {
    final creation = WebviewWindow.create(
      configuration: CreateConfiguration(
        title: '网页登录 · ${spec.providerName}',
        windowWidth: 1080,
        windowHeight: 780,
      ),
    );
    unawaited(
      creation.then<void>((win) {
        if (abandoned) unawaited(_closeWindowSafely(win.close));
      }, onError: (Object _, StackTrace __) {}),
    );
    createdWindow = await creation.timeout(
      providerWebLoginRequestTimeout,
      onTimeout: () {
        abandoned = true;
        throw TimeoutException('打开网页登录窗口超时');
      },
    );
    try {
      final initial = await _NativeDesktopWebLoginWindow(createdWindow)
          .readCookies()
          .timeout(providerWebLoginRequestTimeout);
      initialBaseline = providerWebAuthBaseline(initial, spec);
    } catch (_) {
      initialBaseline = null;
    }
    if (!context.mounted) {
      unawaited(_closeWindowSafely(createdWindow.close));
      return null;
    }
    await createdWindow
        .launch(spec.loginUrl)
        .timeout(providerWebLoginRequestTimeout);
  } catch (e) {
    abandoned = true;
    if (createdWindow != null) {
      unawaited(_closeWindowSafely(createdWindow.close));
    }
    if (!context.mounted) return null;
    await showAppDialog<void>(
      context: context,
      builder: (dctx) => AppGlassDialog(
        title: '网页登录',
        content: Text(
          userErrorText(e, fallback: '无法打开登录窗口，请重试或改用其它登录方式'),
        ),
        actions: Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            AppTextButton(
              onPressed: () => Navigator.of(dctx).pop(),
              child: const Text('关闭'),
            ),
          ],
        ),
      ),
    );
    return null;
  }

  final window = _NativeDesktopWebLoginWindow(createdWindow);
  try {
    if (!context.mounted) return null;
    return await showAppDialog<Map<String, dynamic>?>(
      context: context,
      builder: (_) => ProviderWebLoginWaitingDialog(
        window: window,
        spec: spec,
        initialAuthKeys: initialBaseline,
      ),
    );
  } finally {
    unawaited(_closeWindowSafely(window.close));
  }
}

/// 桌面端等待弹窗：轮询目标域 Cookie，在检测到新登录态（或用户确认复用已有登录态）后自动提交给插件。
class ProviderWebLoginWaitingDialog extends StatefulWidget {
  const ProviderWebLoginWaitingDialog({
    super.key,
    required this.window,
    required this.spec,
    this.initialAuthKeys,
    this.submitCookie,
  });

  final ProviderWebLoginWindow window;
  final ProviderWebLoginSpec spec;
  final Map<String, String>? initialAuthKeys;

  /// 测试注入点：替换默认 `SourinApi.providerLogin(providerId, '', cookie)`
  @visibleForTesting
  final Future<Map<String, dynamic>> Function(String cookie)? submitCookie;

  @override
  State<ProviderWebLoginWaitingDialog> createState() =>
      _ProviderWebLoginWaitingDialogState();
}

class _ProviderWebLoginWaitingDialogState
    extends State<ProviderWebLoginWaitingDialog> {
  final Stopwatch _waited = Stopwatch()..start();
  Timer? _timer;
  Timer? _deadline;
  bool _pollBusy = false;
  bool _cancelled = false;
  bool _finished = false;
  bool _windowClosed = false;
  bool _hasExistingSession = false;
  bool _autoSubmittedExisting = false;
  String _state = '请在弹出的浏览器窗口中完成登录，登录成功后将自动识别并保存…';
  String _hint = '';
  String _error = '';
  List<String> _lastMissingKeys = const <String>[];

  @override
  void initState() {
    super.initState();
    unawaited(
      widget.window.onClose.then((_) {
        _windowClosed = true;
        if (!mounted || _cancelled || _finished) return;
        _stopWithError('登录窗口已关闭，尚未完成登录。');
      }),
    );
    _startPolling();
  }

  @override
  void dispose() {
    _cancelled = true;
    _waited.stop();
    _timer?.cancel();
    _deadline?.cancel();
    super.dispose();
  }

  void _startPolling() {
    _timer?.cancel();
    _timer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(_poll()),
    );
    _deadline?.cancel();
    _deadline = Timer(providerWebLoginTimeout, _onTimeout);
    unawaited(_poll());
  }

  void _onTimeout() {
    if (!mounted || _cancelled || _finished) return;
    final miss = _lastMissingKeys.isEmpty
        ? ''
        : '（仍缺 Cookie：${_lastMissingKeys.join('/')}）';
    _stopWithError(
      '已等待 ${providerWebLoginTimeout.inSeconds} 秒仍未检测到登录态$miss。'
      '请确认已在网页窗口中完成登录，然后点击「重新检测」或「使用当前登录态」。',
    );
  }

  Future<void> _poll({bool confirmExisting = false}) async {
    if (!mounted || _pollBusy || _cancelled || _finished || _windowClosed) {
      return;
    }
    _pollBusy = true;
    try {
      final cookies = await widget.window
          .readCookies()
          .timeout(providerWebLoginRequestTimeout);
      if (!mounted || _cancelled || _finished) return;

      final missing = providerWebLoginMissingKeys(cookies, widget.spec);
      _lastMissingKeys = missing;
      final captured = providerWebLoginCaptured(cookies, widget.spec);

      if (!captured) {
        final waitedSec = _waited.elapsed.inSeconds;
        final targetCount =
            providerWebTargetDomainCookies(cookies, widget.spec).length;
        setState(() {
          _hasExistingSession = false;
          _hint = targetCount == 0
              ? '已等待 ${waitedSec}s：当前在 ${widget.spec.cookieDomainSuffix} 域尚未读取到 Cookie，请在弹出的窗口中完成登录。'
              : '已等待 ${waitedSec}s：尚未检测到完整登录态（${widget.spec.cookieDomainSuffix} 域还缺 ${missing.join('/')}）。';
        });
        return;
      }

      final changed = providerWebAuthenticationChanged(
        cookies,
        widget.spec,
        widget.initialAuthKeys,
      );
      final autoExisting = !changed && !confirmExisting;
      if (autoExisting) {
        if (_autoSubmittedExisting) {
          setState(() {
            _hasExistingSession = true;
            _hint = '检测到浏览器中已存在 ${widget.spec.cookieDomainSuffix} 登录会话。'
                '若自动验证未通过，请点「使用当前登录态」重试，或先在窗口中切换/重新登录。';
          });
          return;
        }
        // 已登录时自动提交一次，无需用户手动点击「使用当前登录态」；失败后保留按钮供重试
        _autoSubmittedExisting = true;
      }

      final cookieStr = providerWebBuildCookieString(cookies, widget.spec);
      if (cookieStr == null || cookieStr.isEmpty) {
        setState(() {
          _hint = '已检测到目标域登录键，但未能拼出有效 Cookie，请重新登录或改用其它方式。';
        });
        return;
      }

      _timer?.cancel();
      _waited.stop();
      setState(() {
        _hasExistingSession = autoExisting || _hasExistingSession;
        _state = autoExisting
            ? '检测到已登录会话，正在自动验证并保存…'
            : '已捕获登录凭据，正在提交验证…';
        _hint = '';
        _error = '';
      });

      final submit = widget.submitCookie ??
          (String c) => SourinApi.providerLogin(widget.spec.providerId, '', c);
      final session = await submit(cookieStr);
      if (!mounted || _cancelled) return;
      _finished = true;
      _deadline?.cancel();
      unawaited(_closeWindowSafely(widget.window.close));
      Navigator.of(context).pop(session);
    } catch (e) {
      if (!mounted || _cancelled || _finished) return;
      if (confirmExisting || _autoSubmittedExisting) {
        _stopWithError(
          '提交网页登录凭据失败：${userErrorText(e, fallback: '请重新检测或检查账号状态')}',
        );
      } else {
        setState(() {
          _hint = '读取或验证登录态时发生错误：${userErrorText(e, fallback: '正在重试…')}';
        });
      }
    } finally {
      _pollBusy = false;
    }
  }

  void _stopWithError(String msg) {
    _finished = true;
    _waited.stop();
    _timer?.cancel();
    _deadline?.cancel();
    setState(() {
      _state = '';
      _hint = '';
      _error = msg;
    });
  }

  void _recheck({bool confirmExisting = false}) {
    if (_pollBusy || _cancelled || _windowClosed) return;
    _finished = false;
    if (!confirmExisting) _autoSubmittedExisting = false;
    _waited
      ..reset()
      ..start();
    setState(() {
      _error = '';
      _hint = '';
      _state = '正在检测网页登录状态…';
    });
    _timer?.cancel();
    _timer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(_poll()),
    );
    _deadline?.cancel();
    _deadline = Timer(providerWebLoginTimeout, _onTimeout);
    unawaited(_poll(confirmExisting: confirmExisting));
  }

  void _cancel() {
    _cancelled = true;
    _finished = true;
    _waited.stop();
    _timer?.cancel();
    _deadline?.cancel();
    unawaited(_closeWindowSafely(widget.window.close));
    Navigator.of(context).pop(null);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return AppGlassDialog(
      title: '网页登录 · ${widget.spec.providerName}',
      maxWidth: 460,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_state.isNotEmpty) ...[
            Text(
              _state,
              key: const ValueKey<String>('provider-web-login-status'),
              style: TextStyle(fontSize: FontSizes.cap, color: colors.onSurface),
            ),
            const SizedBox(height: Sp.x2),
          ],
          if (_hint.isNotEmpty)
            Text(
              _hint,
              key: const ValueKey<String>('provider-web-login-hint'),
              style: TextStyle(
                fontSize: FontSizes.cap,
                color: colors.onSurfaceVariant,
              ),
            ),
          if (_error.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: Sp.x2),
              child: Center(
                child: SizedBox(width: 22, height: 22, child: AppLoading()),
              ),
            ),
          if (_error.isNotEmpty)
            Text(
              _error,
              key: const ValueKey<String>('provider-web-login-error'),
              style: TextStyle(fontSize: FontSizes.cap, color: colors.error),
            ),
        ],
      ),
      actions: Wrap(
        alignment: WrapAlignment.end,
        spacing: Sp.x1,
        runSpacing: Sp.x1,
        children: [
          AppTextButton(
            key: const ValueKey<String>('provider-web-login-confirm-existing'),
            onPressed: _pollBusy || _windowClosed
                ? null
                : () => _recheck(confirmExisting: true),
            child: Text(_hasExistingSession ? '使用当前登录态' : '已登录，立即捕获'),
          ),
          AppTextButton(
            key: const ValueKey<String>('provider-web-login-recheck'),
            onPressed: _pollBusy || _windowClosed ? null : () => _recheck(),
            child: const Text('重新检测'),
          ),
          AppTextButton(
            key: const ValueKey<String>('provider-web-login-cancel'),
            onPressed: _cancel,
            child: Text(_error.isEmpty ? '取消登录' : '关闭'),
          ),
        ],
      ),
    );
  }
}

/// 移动端应用内 WebView 登录弹窗（使用 flutter_inappwebview + CookieManager 捕获目标域 Cookie）
class _MobileProviderWebLoginDialog extends StatefulWidget {
  const _MobileProviderWebLoginDialog({required this.spec});

  final ProviderWebLoginSpec spec;

  @override
  State<_MobileProviderWebLoginDialog> createState() =>
      _MobileProviderWebLoginDialogState();
}

class _MobileProviderWebLoginDialogState
    extends State<_MobileProviderWebLoginDialog> {
  final CookieManager _cookieManager = CookieManager.instance();
  bool _submitting = false;
  String _error = '';

  Future<List<CapturedWebCookie>> _readCookies(WebUri? currentUrl) async {
    final urls = <WebUri>[
      WebUri(widget.spec.loginUrl),
      WebUri('https://${widget.spec.cookieDomainSuffix}/'),
      if (currentUrl != null && currentUrl.scheme == 'https') currentUrl,
    ];
    final captured = <CapturedWebCookie>[];
    for (final u in urls) {
      try {
        final list = await _cookieManager.getCookies(url: u);
        for (final c in list) {
          final dom = (c.domain ?? u.host).trim();
          final val = c.value?.toString() ?? '';
          captured.add(CapturedWebCookie(domain: dom, name: c.name, value: val));
        }
      } catch (_) {}
    }
    return captured;
  }

  Future<void> _checkAndSubmit(WebUri? currentUrl, {bool manual = false}) async {
    if (_submitting || !mounted) return;
    final cookies = await _readCookies(currentUrl);
    if (!mounted) return;
    if (!providerWebLoginCaptured(cookies, widget.spec)) {
      if (manual) {
        final missing = providerWebLoginMissingKeys(cookies, widget.spec);
        setState(() {
          _error = '尚未检测到完整登录态（还缺 ${missing.join('/')}），请确认已在页面中完成登录。';
        });
      }
      return;
    }
    final cookieStr = providerWebBuildCookieString(cookies, widget.spec);
    if (cookieStr == null || cookieStr.isEmpty) {
      if (manual) {
        setState(() => _error = '检测到登录键但未能提取有效 Cookie，请重试。');
      }
      return;
    }
    setState(() {
      _submitting = true;
      _error = '';
    });
    try {
      final session = await SourinApi.providerLogin(
        widget.spec.providerId,
        '',
        cookieStr,
      );
      if (!mounted) return;
      Navigator.of(context).pop(session);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = '保存登录态失败：${userErrorText(e, fallback: '请重试')}';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final colors = Theme.of(context).colorScheme;
    return AppGlassDialog(
      title: '网页登录 · ${widget.spec.providerName}',
      maxWidth: size.width * 0.94,
      content: SizedBox(
        width: size.width * 0.9,
        height: (size.height * 0.65).clamp(320.0, 640.0),
        child: Column(
          children: [
            if (_error.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: Sp.x2),
                child: Text(
                  _error,
                  style: TextStyle(fontSize: FontSizes.cap, color: colors.error),
                ),
              ),
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(Radii.sm),
                child: InAppWebView(
                  initialUrlRequest:
                      URLRequest(url: WebUri(widget.spec.loginUrl)),
                  onLoadStop: (controller, url) {
                    unawaited(_checkAndSubmit(url));
                  },
                ),
              ),
            ),
          ],
        ),
      ),
      actions: Wrap(
        alignment: WrapAlignment.end,
        spacing: Sp.x1,
        children: [
          AppTextButton(
            onPressed: _submitting
                ? null
                : () => unawaited(_checkAndSubmit(null, manual: true)),
            child: Text(_submitting ? '验证中…' : '完成登录'),
          ),
          AppTextButton(
            onPressed: () => Navigator.of(context).pop(null),
            child: const Text('取消'),
          ),
        ],
      ),
    );
  }
}

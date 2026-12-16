import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart'
    show InAppBrowser, WebUri;

import 'app_log.dart';

final RegExp _controlChars = RegExp(r'[\x00-\x1f\x7f]');

/// 测试注入点（生产恒为 null）：用于在不拉起系统浏览器的情况下验证外链跳转。
@visibleForTesting
Future<bool> Function(Uri uri)? debugExternalUrlLauncher;

/// 仅接受格式合法且不含控制字符的 HTTP/HTTPS 网址。
Uri? parseExternalHttpUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || _controlChars.hasMatch(trimmed)) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;
  if (uri.host.isEmpty) return null;
  return uri;
}

WebUri? externalBrowserPluginUrl(Uri uri, {required String operatingSystem}) {
  return operatingSystem == 'ios' ? WebUri.uri(uri) : null;
}

/// 使用系统默认浏览器打开 HTTP/HTTPS 网址；校验失败或拉起失败时返回 false。
Future<bool> openExternalUrl(String rawUrl) async {
  final uri = parseExternalHttpUrl(rawUrl);
  if (uri == null) return false;
  final override = debugExternalUrlLauncher;
  if (override != null) return override(uri);

  try {
    final pluginUrl = externalBrowserPluginUrl(
      uri,
      operatingSystem: Platform.operatingSystem,
    );
    if (pluginUrl != null) {
      await InAppBrowser.openWithSystemBrowser(url: pluginUrl);
      return true;
    }
    final target = uri.toString();
    final ProcessResult result;
    if (Platform.isMacOS) {
      result = await Process.run('open', <String>[target]);
    } else if (Platform.isWindows) {
      // 使用 rundll32 url.dll 避免 cmd.exe 解析 URL 中的 & 等元字符。
      result = await Process.run('rundll32', <String>[
        'url.dll,FileProtocolHandler',
        target,
      ]);
    } else if (Platform.isLinux) {
      result = await Process.run('xdg-open', <String>[target]);
    } else if (Platform.isAndroid) {
      result = await Process.run('am', <String>[
        'start',
        '-a',
        'android.intent.action.VIEW',
        '-d',
        target,
      ]);
    } else {
      return false;
    }
    return result.exitCode == 0;
  } catch (e) {
    AppLog.write('EXTERNAL_URL', '打开外部链接失败 (${e.runtimeType})');
    return false;
  }
}

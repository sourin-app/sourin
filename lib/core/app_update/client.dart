// ═══════════════════════════════════════════════════════════════════════
//  更新相关的 HTTP 出口（全局代理 / 镜像）
// ═══════════════════════════════════════════════════════════════════════
//
// 核心按当前全局代理建立上游连接，Dart 通过一次性的本地端点流式读取。
// 镜像失败可重试原地址，两者均遵守同一代理配置。代理失败不会绕过代理。
// 下载保留流式进度、取消和临时文件清理；本地桥接请求始终直连。

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import '../app_log.dart';
import '../ffi.dart';
import 'release.dart';
import 'route.dart';

/// 更新功能用的 HTTP 客户端
class UpdateHttp {
  UpdateHttp(this.config);

  UpdateRouteConfig config;

  static const Duration _timeout = Duration(seconds: 20);
  static final _htmlStart = RegExp(
    r'^\s*<(?:!doctype\s+html|html|head|body|script|title|meta)\b',
    caseSensitive: false,
  );

  /// 当前设备该用的平台 + ABI
  static (UpdatePlatform, String?) currentTarget() =>
      targetFor(Platform.operatingSystem);

  static (UpdatePlatform, String?) targetFor(
    String operatingSystem, {
    Abi? abi,
  }) => switch (operatingSystem) {
    'ios' => (UpdatePlatform.ios, null),
    'macos' => (UpdatePlatform.macos, null),
    'android' => (UpdatePlatform.android, _androidAbi(abi ?? Abi.current())),
    'windows' => (UpdatePlatform.windows, null),
    _ => (UpdatePlatform.unsupported, null),
  };

  static String _androidAbi(Abi abi) => switch (abi) {
    Abi.androidArm => 'armeabi-v7a',
    Abi.androidArm64 => 'arm64-v8a',
    Abi.androidIA32 => 'x86',
    Abi.androidX64 => 'x86_64',
    Abi.androidRiscv64 => 'riscv64',
    _ => const String.fromEnvironment('SOURIN_ABI'),
  };

  Future<_UpdateOpen> _open(Uri url, {Map<String, String>? headers}) async {
    final result = await SourinCore.callAsync('global_proxy_open_download', {
      'url': url.toString(),
      'headers': {...?headers, 'User-Agent': 'Sourin-App/1.4'},
    });
    final local = Uri.parse((result as Map)['url'] as String);
    if (local.scheme != 'http' ||
        InternetAddress.tryParse(local.host)?.isLoopback != true) {
      throw StateError('无效的本机更新端点');
    }
    final client = HttpClient()
      ..connectionTimeout = _timeout
      ..autoUncompress = true
      ..findProxy = (_) => 'DIRECT';
    try {
      final request = await client.getUrl(local).timeout(_timeout);
      request.followRedirects = false; // 上游跳转只能由遵守全局代理的核心处理。
      final response = await request.close().timeout(_timeout);
      if (response.statusCode != HttpStatus.ok) {
        throw _UpdateHttpStatus(response.statusCode);
      }
      if (response.headers.contentType?.mimeType == 'text/html') {
        throw const FormatException('更新请求返回网页');
      }
      return _UpdateOpen(client, response);
    } catch (_) {
      client.close(force: true);
      rethrow;
    }
  }

  /// GET 一个文本（API / SHA256SUMS.txt）
  ///
  /// 版本信息和校验表都包含可信摘要，不允许通过安装包镜像获取。
  Future<String> getText(
    Uri url, {
    Map<String, String> headers = const {},
  }) async {
    _UpdateOpen? opened;
    try {
      opened = await _open(url, headers: headers);
      final body = await utf8.decoder
          .bind(opened.response)
          .join()
          .timeout(_timeout);
      if (body.trimLeft().startsWith('<')) {
        throw const FormatException('更新请求返回网页');
      }
      return body;
    } catch (e) {
      if (e is TimeoutException) {
        opened?.close(force: true);
        opened = null;
      }
      final stage = url.path.endsWith('/SHA256SUMS.txt') ? '校验表' : '版本信息';
      throw _failure(e, stage, download: false);
    } finally {
      opened?.close();
    }
  }

  /// 下载到临时文件，带进度回调与取消
  ///
  /// - [onProgress] 收到 (已写字节, 总字节)；总字节未知时 total ≤ 0
  /// - 返回写好的文件
  /// - 抛 [UpdateCancelled] 表示用户取消（不留半截文件）
  Future<File> download(
    Uri url,
    File dest, {
    void Function(int done, int total)? onProgress,
    Future<bool> Function()? cancelled,
  }) async {
    final destName = dest.path.split(RegExp(r'[\\/]')).last;
    if (!isValidReleaseAssetName(destName) ||
        dest.path.split(RegExp(r'[\\/]')).contains('..')) {
      throw UpdateNetworkException('安装包文件名不合法，已拒绝写入');
    }
    late UpdateNetworkException last;
    final fallbacks = <Uri>[url];
    final prefix = config.mirrorPrefix;
    if (prefix.isNotEmpty && url.toString().startsWith(prefix)) {
      final original = Uri.tryParse(url.toString().substring(prefix.length));
      if (original != null && RouteRewriter.isMirrorable(original)) {
        fallbacks.add(original);
      }
    }
    for (final target in fallbacks) {
      {
        File? part;
        _UpdateOpen? opened;
        try {
          part = File('${dest.path}.part');
          part.parent.createSync(recursive: true);
          opened = await _open(target);
          final r = opened.response;
          // 部分镜像把错误页标成二进制，首部可能跨多个数据块。
          final prefixBytes = <int>[];
          final total = r.contentLength;
          final sink = part.openWrite();
          var done = 0;
          var lastTick = DateTime.now();
          try {
            await for (final chunk in r.timeout(_timeout)) {
              // 返回 true 才算取消 —— 以前返回值被丢掉，UpdateCancelled
              // 永远抛不出来，用户点「取消」下载照跑到底。
              if (cancelled != null && await cancelled()) {
                throw UpdateCancelled();
              }
              if (prefixBytes.length < 128) {
                prefixBytes.addAll(chunk.take(128 - prefixBytes.length));
                final start = utf8.decode(prefixBytes, allowMalformed: true);
                if (_htmlStart.hasMatch(start)) {
                  throw const FormatException('安装包请求返回网页');
                }
              }
              sink.add(chunk);
              done += chunk.length;
              // 进度回调节流到 ~10Hz —— 每个 chunk 都回调会让 UI 重建上百次
              final now = DateTime.now();
              if (onProgress != null &&
                  now.difference(lastTick) >
                      const Duration(milliseconds: 100)) {
                lastTick = now;
                onProgress(done, total);
              }
            }
          } finally {
            await sink.flush();
            await sink.close();
            // 写完（或中途放弃）都要关掉 client
            opened.close();
            opened = null;
          }
          if (done == 0) throw const FormatException('安装包为空');
          onProgress?.call(done, total);
          _replaceWithBackupSync(part, dest);
          return dest;
        } on UpdateCancelled {
          opened?.close();
          _safeDelete(part);
          rethrow;
        } catch (e) {
          opened?.close();
          _safeDelete(part);
          final stage = target == fallbacks.last ? '安装包' : '镜像安装包';
          last = _failure(e, stage, download: true);
          if (e is FileSystemException) throw last;
        }
      }
    }
    throw last;
  }

  /// Windows 下不能直接 rename 覆盖已存在文件；改为先备份旧文件为 `.bak`，
  /// 再将 `.part` 改名为目标，若替换失败则回滚旧文件，成功后清理 `.bak`。
  static void _replaceWithBackupSync(File part, File dest) {
    final backup = File('${dest.path}.bak');
    var backedUp = false;
    if (dest.existsSync()) {
      if (backup.existsSync()) {
        backup.deleteSync();
      }
      dest.renameSync(backup.path);
      backedUp = true;
    }
    try {
      part.renameSync(dest.path);
    } catch (_) {
      if (backedUp && backup.existsSync() && !dest.existsSync()) {
        try {
          backup.renameSync(dest.path);
        } catch (_) {
          AppLog.write('UPDATE', '替换安装包失败且回滚旧备份未成功');
        }
      }
      rethrow;
    }
    if (backedUp) {
      _safeDelete(backup);
    }
  }

  static UpdateNetworkException _failure(
    Object cause,
    String stage, {
    required bool download,
  }) {
    final status = cause is _UpdateHttpStatus ? cause.statusCode : null;
    // 不记录原始异常、网址、响应正文或本机一次性端点。
    final detail = status == null ? cause.runtimeType : 'HTTP $status';
    AppLog.write('UPDATE', '$stage 请求失败：$detail');
    final message = switch (status) {
      403 => '更新服务暂时限制了访问，请稍后再试',
      429 => '更新请求过于频繁，请稍后再试',
      404 => download ? '安装包已不可用，请重新检查更新' : '暂未找到版本信息，请稍后再试',
      407 => '代理认证失败，请检查全局代理设置',
      502 => '无法连接更新服务，请检查网络或全局代理设置',
      408 || 504 => '更新服务响应超时，请稍后重试',
      int code when code >= 500 => '更新服务暂时不可用，请稍后再试',
      _ when cause is TimeoutException => '更新服务响应超时，请稍后重试',
      _ when cause is FormatException =>
        download ? '未获取到有效安装包，请检查下载方式' : '更新信息读取异常',
      _ when cause is FileSystemException => '无法保存安装包，请检查存储空间和权限',
      _ when cause is SourinCoreException => '更新连接不可用，请检查全局代理设置',
      _ => download ? '下载失败，请检查网络或下载方式设置' : '连不上更新服务，已改为稍后再试',
    };
    return UpdateNetworkException(message, cause);
  }

  static void _safeDelete(File? f) {
    try {
      if (f != null && f.existsSync()) f.deleteSync();
    } catch (_) {
      AppLog.write('UPDATE', '未能清理未完成的安装包');
    }
  }
}

/// 一个已建立的连接：响应体由调用方读完，然后必须 [close]。
///
/// 以前每次请求都 new 一个 HttpClient 却从不 close，等于每个请求泄漏一个
/// 连接；现在把 client 和响应绑在一起，读完一起关。
class _UpdateOpen {
  _UpdateOpen(this.client, this.response);

  final HttpClient client;
  final HttpClientResponse response;

  void close({bool force = false}) => client.close(force: force);
}

class _UpdateHttpStatus extends HttpException {
  _UpdateHttpStatus(this.statusCode) : super('HTTP $statusCode');
  final int statusCode;
}

/// 网络类失败（统一一个类型，UI 只显示 [message]）
class UpdateNetworkException implements Exception {
  UpdateNetworkException(this.message, [this.cause]);
  final String message;
  final Object? cause;
  int? get statusCode => switch (cause) {
    _UpdateHttpStatus(:final statusCode) => statusCode,
    _ => null,
  };
  @override
  String toString() => message;
}

/// 用户主动取消
class UpdateCancelled implements Exception {
  UpdateCancelled();
  @override
  String toString() => '已取消';
}

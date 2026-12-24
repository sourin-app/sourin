// ═══════════════════════════════════════════════════════════════════════
//  装完之后的最后一步：把安装包交给系统
// ═══════════════════════════════════════════════════════════════════════
//
// # 各平台的做法（能到��一步就到哪一步，不到的地方如实说）
// ```text
// Windows : Process.start(安装包) → 立刻 exit(0)
//           安装包是 NSIS 自解压，起来就是安装向导
// macOS   : open( dmg )  —— 用户自己把 App 拖进「应用程序」
// Android : ⚠️ 装 APK 需要 FileProvider + REQUEST_INSTALL_PACKAGES，
//           是**原生改动**且在 Android 11+ 需要用户手动授权。
//           本轮不引入 ⇒ 降级为「用浏览��打开下载页」，
//           系统浏览器会自己处理 APK（这是 Android 上最省事也最合规的路）。
// ```
//
// # 为什么「交给系统」比「自己实现」对
//
// 打开一个文件是**操作系统**的职责（注册表关联、用户会话、
// UAC 提权、来源校验）。Flutter 侧绕过去只会做出一份更差的复制品。

import 'dart:io';

import '../app_log.dart';
import '../external_url.dart';
import 'release.dart';

class InstallLaunch {
  InstallLaunch._();

  /// 需要用户处理时返回说明；Windows 成功打开安装包时返回 null。
  ///
  /// [expectedUpdatesDir] 可选传入预期更新目录；若传入则强制断言目标文件位于该目录内。
  static Future<String?> open(
    File file, {
    Directory? expectedUpdatesDir,
  }) async {
    final validationError = validateInstallFile(
      file,
      expectedUpdatesDir: expectedUpdatesDir,
    );
    if (validationError != null) {
      AppLog.write('UPDATE', '拒绝拉起异常安装包路径');
      return validationError;
    }
    try {
      final safePath = file.absolute.path;
      if (Platform.isWindows) {
        await Process.start(safePath, const [], mode: ProcessStartMode.detached);
        return null; // 成功：直接退出应用，不打扰
      }
      if (Platform.isMacOS) {
        await Process.run('open', [safePath]);
        return '已打开安装镜像，把「源影」拖进「应用程序」即可完成更新。';
      }
    } catch (e) {
      AppLog.write('UPDATE', '拉起安装包失败：${e.runtimeType}');
      return '没能自动打开安装包，请在「关于」页重试更新。';
    }
    return null;
  }

  /// 校验安装包文件路径是否安全、存在于预期更新目录且为常规文件。
  /// 返回 null 表示通过；否则返回面向用户的中文说明。
  static String? validateInstallFile(
    File file, {
    Directory? expectedUpdatesDir,
  }) {
    final rawPath = file.path;
    if (rawPath.trim().isEmpty) {
      return '安装包路径不合法，已停止安装。';
    }
    final rawSegs = rawPath.split(RegExp(r'[\\/]'));
    if (rawSegs.contains('..')) {
      return '安装包路径不合法，已停止安装。';
    }
    final baseName = rawSegs.last;
    if (!isValidReleaseAssetName(baseName)) {
      return '安装包文件名不合法，已停止安装。';
    }
    if (expectedUpdatesDir != null) {
      final expectedPath = resolveUpdateAssetPath(
        expectedUpdatesDir.absolute.path,
        baseName,
      );
      if (expectedPath == null) {
        return '安装包不在预期更新目录内，已停止安装。';
      }
      final expectedNorm = _normAbsPath(expectedPath);
      final actualNorm = _normAbsPath(file.absolute.path);
      if (expectedNorm != actualNorm) {
        return '安装包不在预期更新目录内，已停止安装。';
      }
    }
    final stat = FileStat.statSync(file.path);
    if (stat.type != FileSystemEntityType.file) {
      return '安装包不存在或不是有效文件，请重新下载更新。';
    }
    if (expectedUpdatesDir != null) {
      try {
        final dirReal = _normAbsPath(expectedUpdatesDir.resolveSymbolicLinksSync());
        final fileReal = _normAbsPath(file.resolveSymbolicLinksSync());
        final prefix = dirReal.endsWith('/') ? dirReal : '$dirReal/';
        if (!fileReal.startsWith(prefix)) {
          return '安装包不在预期更新目录内，已停止安装。';
        }
      } on FileSystemException {
        return '安装包路径校验失败，已停止安装。';
      }
    }
    return null;
  }

  static String _normAbsPath(String p) {
    final s = p.replaceAll('\\', '/');
    return Platform.isWindows ? s.toLowerCase() : s;
  }

  static Future<bool> openInBrowser(String url) => openExternalUrl(url);

  /// 这个平台能不能「下载完直接装」
  static bool get canInstallDirectly => Platform.isWindows || Platform.isMacOS;
}

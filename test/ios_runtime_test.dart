import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/download_dir.dart';
import 'package:sourin_spike/core/ffi.dart';

void main() {
  test('iOS 只在 Runner.app 内的 Frameworks 查找核心库', () {
    final root = Directory.systemTemp.createTempSync('ios_runtime_');
    addTearDown(() => root.deleteSync(recursive: true));
    final app = '${root.path}/Runner.app';
    final exe = File('$app/Runner')..createSync(recursive: true);
    const relativePath = 'Frameworks/libsourin_core.dylib';
    String? resolve() =>
        SourinCore.debugBundledDylibPathFor(exe.path, isIOS: true);

    expect(resolve(), isNull);
    File('${root.path}/$relativePath').createSync(recursive: true);
    expect(resolve(), isNull);
    final library = File('$app/$relativePath')..createSync(recursive: true);
    expect(resolve(), library.absolute.path);
  });

  test('iOS 定位文件时跳过桌面命令', () {
    expect(
      DownloadDir.revealFileCommand(
        operatingSystem: 'ios',
        filePath: '/Documents/片段.mp4',
        parentDir: '/Documents',
      ),
      isNull,
    );
  });
}

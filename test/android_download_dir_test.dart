import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/clip_download.dart';
import 'package:sourin_spike/core/download_dir.dart';
import 'package:sourin_spike/core/ui_prefs.dart';

final class _ProbeCounter extends IOOverrides {
  _ProbeCounter(this.directory);

  final String directory;
  final _ready = Completer<void>();
  int _stats = 0;
  int writes = 0;

  @override
  Future<FileStat> stat(String path) async {
    final result = await super.stat(path);
    if (path == directory) {
      if (++_stats == 2) _ready.complete();
      await _ready.future.timeout(const Duration(seconds: 5));
    }
    return result;
  }

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    if (file.parent.parent.path == directory &&
        path.endsWith('${Platform.pathSeparator}probe.mp4')) {
      writes++;
    }
    return file;
  }
}

void main() {
  late Directory sandbox;
  late Directory chosen;
  late String fallback;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('sourin-android-download-');
    chosen = await sandbox.createTemp('测试 目录');
    fallback = '${sandbox.path}${Platform.pathSeparator}downloads';
    ClipDownloader.debugSetDataDir(sandbox.path);
    DownloadDir.debugReset();
    UiPrefs.debugResetForTest();
    await UiPrefs.load(sandbox.path);
  });

  tearDown(() async {
    await UiPrefs.flush();
    UiPrefs.debugResetForTest();
    DownloadDir.debugReset();
    ClipDownloader.debugSetDataDir(null);
    await sandbox.delete(recursive: true);
  });

  test('Android 并行验证和重读偏好后，保留已有文件且不留下探针', () async {
    final existing = File('${chosen.path}/probe.mp4');
    await existing.writeAsBytes([1, 2, 3]);
    expect(await DownloadDir.trySetAndroidDirectory(chosen.path), isTrue);
    await UiPrefs.flush();
    UiPrefs.debugResetForTest();
    await UiPrefs.load(sandbox.path);
    final roots = await Future.wait(
      List.generate(8, (_) => DownloadDir.androidRoot()),
    );
    expect(roots, everyElement(chosen.path));
    expect(await existing.readAsBytes(), [1, 2, 3]);
    expect(await chosen.list().map((e) => e.path).toList(), [existing.path]);
  });

  test('Android 主动刷新独立探测，普通并发读取合并探测', () async {
    final refresh = _ProbeCounter(chosen.path);
    final saved = await IOOverrides.runWithIOOverrides(
      () => Future.wait(List.generate(
        2, (_) => DownloadDir.trySetAndroidDirectory(chosen.path),
      )),
      refresh,
    );
    expect(saved, [true, true]);
    expect(refresh.writes, 2);

    final reads = _ProbeCounter(chosen.path);
    final roots = await IOOverrides.runWithIOOverrides(
      () => Future.wait(List.generate(2, (_) => DownloadDir.androidRoot())),
      reads,
    );
    expect(roots, [chosen.path, chosen.path]);
    expect(reads.writes, 1);
    expect(await chosen.list().toList(), isEmpty);
  });

  test('Android 无效选择保留原有目录，不创建缺失路径或覆盖文件', () async {
    expect(await DownloadDir.trySetAndroidDirectory(chosen.path), isTrue);
    final existing = File('${sandbox.path}/文件');
    await existing.writeAsString('原内容');
    final missing = Directory('${sandbox.path}/缺失');
    for (final path in [
      existing.path,
      missing.path,
      'content://storage/tree/test',
      'relative',
      '',
      '${chosen.path}\x00',
    ]) {
      expect(await DownloadDir.trySetAndroidDirectory(path), isFalse);
      expect(DownloadDir.configuredDir, chosen.path);
      expect(await DownloadDir.androidRoot(), chosen.path);
    }
    expect(await missing.exists(), isFalse);
    expect(await existing.readAsString(), '原内容');
  });

  test('Android 已选目录失效时回退私有目录，恢复后重用原选择', () async {
    expect(await DownloadDir.trySetAndroidDirectory(chosen.path), isTrue);
    expect(await DownloadDir.androidRoot(), chosen.path);
    await chosen.delete();
    expect(await DownloadDir.androidRoot(), fallback);
    expect(await Directory(fallback).list().toList(), isEmpty);
    expect(DownloadDir.configuredDir, chosen.path);
    await chosen.create();
    expect(await DownloadDir.androidRoot(), chosen.path);
    expect(await DownloadDir.trySetAndroidDirectory(null), isTrue);
    expect(await DownloadDir.androidRoot(), fallback);
  });

  test('Android 私有目录被文件占用时保留可用目录及原文件', () async {
    final file = File(fallback);
    await file.writeAsString('原内容');
    await expectLater(
      DownloadDir.androidRoot(),
      throwsA(isA<FileSystemException>()),
    );
    expect(await DownloadDir.trySetAndroidDirectory(chosen.path), isTrue);
    expect(await DownloadDir.trySetAndroidDirectory(null), isFalse);
    expect(await DownloadDir.androidRoot(), chosen.path);
    expect(await file.readAsString(), '原内容');
  });

  test('Android 现有目录失去写权限时拒绝保存并回退', () async {
    expect(await DownloadDir.trySetAndroidDirectory(chosen.path), isTrue);
    final chmod = await Process.run('chmod', ['500', chosen.path]);
    expect(chmod.exitCode, 0);
    try {
      expect(await chosen.exists(), isTrue);
      expect(await DownloadDir.trySetAndroidDirectory(chosen.path), isFalse);
      expect(await DownloadDir.androidRoot(), fallback);
      expect(DownloadDir.configuredDir, chosen.path);
    } finally {
      final restore = await Process.run('chmod', ['700', chosen.path]);
      expect(restore.exitCode, 0);
    }
    expect(await DownloadDir.androidRoot(), chosen.path);
    expect(await chosen.list().toList(), isEmpty);
  }, skip: !Platform.isMacOS);
}

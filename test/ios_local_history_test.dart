import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/ios_local_history.dart';
import 'package:sourin_spike/core/models.dart' show Progress;

void main() {
  const uuid = '11111111-2222-3333-4444-555555555555';
  const app = 'Containers/Data/Application/$uuid/Library/Application Support';
  const file = '第02集 第2集.mp4';
  const suffix = 'downloads/花园/$file';
  const device = '/var/mobile/$app';
  const sim =
      '/Users/test/Library/Developer/CoreSimulator/Devices/$uuid/data/$app';
  late Directory sandbox;
  late String dataDir;
  late File actual;

  setUp(() {
    sandbox = Directory.systemTemp.createTempSync('sourin-ios-history-');
    dataDir = '${sandbox.path}/current/Library/Application Support';
    actual = File('$dataDir/$suffix');
    actual.parent.createSync(recursive: true);
    actual.writeAsStringSync('video');
  });
  tearDown(() => sandbox.deleteSync(recursive: true));

  Progress row(
    String id, {
    String episode = file,
    String title = '',
    String provider = 'local',
  }) => Progress(
    key: 'original',
    provider: provider,
    nativeId: id,
    title: '花园',
    episodeId: episode,
    episodeTitle: title,
    position: 61,
    duration: 96,
  );

  test('真机和模拟器覆盖安装后读取当前文件，原续播身份和位置保持不变', () {
    for (final prefix in [device, '/private$device', sim, dataDir]) {
      final p = row('$prefix/$suffix');
      final result = resolveIosLocalHistory(
        p,
        dataDir: dataDir,
        configuredDir: null,
      )!;
      expect(result.localPath, actual.path);
      expect(File(result.localPath).readAsStringSync(), 'video');
      expect(result.episodeTitle, '第2集');
      expect(
        (p.key, p.nativeId, p.episodeId, p.position),
        ('original', '$prefix/$suffix', file, 61),
      );
    }
  });

  test('默认目录和自选目录允许尾斜杠及系统路径别名', () {
    final key = iosLocalPathKey(actual.path);
    expect(iosLocalPathKey('/private/var/mobile/video.mp4'), '/var/mobile/video.mp4');
    expect(iosLocalPathKey('/private/other/video.mp4'), '/private/other/video.mp4');
    final result = resolveIosLocalHistory(
      row(key),
      dataDir: '$dataDir///',
      configuredDir: null,
    );
    expect(result?.localPath, actual.path);
  });

  test('非入口分集只恢复同一下载目录中唯一对应的旧进度键', () {
    final newDevice = device.replaceFirst(uuid, 'AAAAAAAA-2222-3333-4444-555555555555');
    final entry = '/private$newDevice/downloads/花园/第01集.mp4';
    final current = '$newDevice/$suffix';
    const old = '/private$device/$suffix';
    final rows = [
      row(old),
      row('$sim/downloads/其他/$file'),
      row(current, provider: 'cms'),
      row(current, episode: '其他.mp4'),
      row('/other/$suffix'),
    ];
    expect(iosLocalProgressIds(rows, entryPath: entry), {current: old});
    rows.add(row('$sim/$suffix'));
    expect(iosLocalProgressIds(rows, entryPath: entry), isEmpty);
    rows.add(row('/private$current'));
    expect(iosLocalProgressIds(rows, entryPath: entry), {current: '/private$current'});
    expect(iosLocalProgressIds(rows, entryPath: '/custom/花园/第01集.mp4'), isEmpty);
  });

  test('保留已有集名和有效自选目录', () {
    final custom = '${sandbox.path}/custom';
    final target = File('$custom/花园/$file');
    target.parent.createSync(recursive: true);
    target.writeAsStringSync('custom');
    final result = resolveIosLocalHistory(
      row(target.path, title: '原集名'),
      dataDir: dataDir,
      configuredDir: '$custom/',
    )!;
    expect(result.localPath, target.path);
    expect(result.episodeTitle, '原集名');
  });

  test('不查询同名异目录、站点、冲突分集和越界路径', () {
    for (final p in [
      row('$device/downloads/另一部/$file'),
      row('$sim/$suffix', provider: 'cms'),
      row('$sim/$suffix', episode: '第1集.mp4'),
      row('$sim/downloads/../$file'),
      row('$sim/downloads/../花园/$file'),
      row('$sim/downloads/花园/子目录/$file'),
      row('/other/$app/$suffix'),
      row('$dataDir/downloads/花园/不存在.mp4', episode: '不存在.mp4'),
      row('$dataDir/downloads/花园/$file\x00'),
    ]) {
      expect(
        resolveIosLocalHistory(p, dataDir: dataDir, configuredDir: null),
        isNull,
      );
    }
  });

  test('拒绝下载根、作品目录和分集文件的符号链接', () {
    final outside = Directory('${sandbox.path}/outside')..createSync();
    File('${outside.path}/$file').writeAsStringSync('other');
    final root = '$dataDir/downloads';
    Link('$root/异目录').createSync(outside.path);
    Link('$root/花园/另集.mp4').createSync('${outside.path}/$file');
    for (final p in [
      row('$device/downloads/异目录/$file'),
      row('$device/downloads/花园/另集.mp4', episode: '另集.mp4'),
    ]) {
      expect(
        resolveIosLocalHistory(p, dataDir: dataDir, configuredDir: null),
        isNull,
      );
    }
    final other = Directory('${sandbox.path}/other')..createSync();
    Link('${other.path}/downloads').createSync(root);
    expect(
      resolveIosLocalHistory(
        row('$device/$suffix'),
        dataDir: other.path,
        configuredDir: null,
      ),
      isNull,
    );
  }, skip: Platform.isWindows);
}

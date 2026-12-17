import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/clip_download.dart';
import 'package:sourin_spike/core/download_dir.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/settings/playback_page.dart';
import 'package:sourin_spike/ui/widgets/settings_kit.dart';

void main() {
  late Directory sandbox;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('sourin-download-ui-');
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

  Future<void> showSettings(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 1600);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: PlaybackSettingsPage()));
  }

  Future<void> expectDirectory(WidgetTester tester, String value) async {
    final row = find.byWidgetPredicate((w) =>
        w is SettingsInfoRow && w.label == '下载目录' && w.value == value);
    final elapsed = Stopwatch()..start();
    while (row.evaluate().isEmpty && elapsed.elapsed < const Duration(seconds: 5)) {
      await Directory(sandbox.path).stat();
      await tester.pump();
    }
    expect(row, findsOneWidget);
  }

  testWidgets('iOS 旧目录失效后恢复默认，清除错误和目录操作', (tester) async {
    await tester.runAsync(() async {
      final blocked = File('${sandbox.path}/downloads');
      await blocked.writeAsString('占位');
      DownloadDir.setConfiguredDir('${blocked.path}/旧目录');
      await showSettings(tester);
      await expectDirectory(tester, '下载目录不可用，请检查存储空间');
      expect(find.textContaining('片段缓存使用上面的并发上限'), findsOneWidget);
      expect(find.text('改目录'), findsNothing);
      expect(find.text('打开'), findsNothing);
      await blocked.delete();
      final reset = find.text('恢复默认');
      await tester.ensureVisible(reset);
      await tester.tap(reset);
      await expectDirectory(tester, blocked.path);
      expect(DownloadDir.hasConfiguredDir, isFalse);
      expect(reset, findsNothing);
      expect(await Directory(blocked.path).exists(), isTrue);
    });
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('Android 保留改目录与恢复默认，隐藏桌面打开按钮', (tester) async {
    await tester.runAsync(() async {
      await showSettings(tester);
      await expectDirectory(tester, '${sandbox.path}/downloads');
      expect(find.textContaining('片段缓存使用上面的并发上限'), findsOneWidget);
      expect(find.text('改目录'), findsOneWidget);
      expect(find.text('恢复默认'), findsOneWidget);
      expect(find.text('打开'), findsNothing);
    });
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('Android 默认目录被文件占用时恢复默认保留原目录', (tester) async {
    await tester.runAsync(() async {
      final chosen = await sandbox.createTemp('自选目录');
      final blocked = File('${sandbox.path}/downloads');
      await blocked.writeAsString('占位');
      DownloadDir.setConfiguredDir(chosen.path);
      await showSettings(tester);
      await expectDirectory(tester, chosen.path);
      final reset = find.text('恢复默认');
      await tester.ensureVisible(reset);
      await tester.tap(reset);
      await tester.pumpAndSettle();
      expect(DownloadDir.configuredDir, chosen.path);
      expect(await blocked.readAsString(), '占位');
    });
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}

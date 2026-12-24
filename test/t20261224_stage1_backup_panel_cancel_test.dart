import 'dart:async';

// Replace only the native picker through file_selector's existing test interface.
// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart'
    as fsi;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/app_log.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/widgets/backup_panel.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

class _FakeFileSelector extends fsi.FileSelectorPlatform {
  _FakeFileSelector({this.openPath, this.savePath});

  final String? openPath;
  final String? savePath;

  @override
  Future<fsi.XFile?> openFile({
    List<fsi.XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async => openPath == null ? null : fsi.XFile(openPath!);

  @override
  Future<fsi.FileSaveLocation?> getSaveLocation({
    List<fsi.XTypeGroup>? acceptedTypeGroups,
    fsi.SaveDialogOptions options = const fsi.SaveDialogOptions(),
  }) async => savePath == null ? null : fsi.FileSaveLocation(savePath!);

  @override
  Future<String?> getDirectoryPath({
    String? initialDirectory,
    String? confirmButtonText,
  }) async => null;
}

Map<String, dynamic> _previewReply({bool withCredentials = false}) => {
  'version': 1,
  'deviceId': 'stage1c-test-device',
  'counts': {'favorites': 3, 'providers': 2},
  'plugins': <dynamic>[],
  if (withCredentials)
    'credentials': {
      'included': true,
      'providers': 2,
      'plaintextPasswordProviders': <String>[],
    },
};

Future<void> _mountPanel(WidgetTester tester, {Widget? child}) async {
  tester.view.physicalSize = const Size(1200, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(child: child ?? const BackupPanel()),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

Future<void> _pumpSettleDialog(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  setUp(() {
    AppLog.debugClear();
  });

  tearDown(() {
    SourinCore.debugCallAsyncTransport = null;
    SourinApi.installSyncDebugFetchers();
    AppLog.debugClear();
  });

  testWidgets(
    '取消导入含登录态备份的口令弹窗后 _busy 复位，可继续导出或再次导入',
    (tester) async {
      final oldSelector = fsi.FileSelectorPlatform.instance;
      addTearDown(() => fsi.FileSelectorPlatform.instance = oldSelector);
      fsi.FileSelectorPlatform.instance = _FakeFileSelector(
        openPath: 'encrypted-backup.zip',
        savePath: 'exported-after-cancel.zip',
      );

      final importCalls = <Map<String, dynamic>>[];
      var exportCalls = 0;

      SourinCore.debugCallAsyncTransport = (cmd, args) async {
        switch (cmd) {
          case 'backup_default_name':
            return 'stage1c-backup.zip';
          case 'backup_preview':
            return _previewReply();
          case 'backup_inspect':
            return _previewReply(withCredentials: true);
          case 'credentials_status':
            return {
              'enabled': false,
              'passphraseSet': false,
              'providers': 0,
              'plaintextPasswordProviders': <String>[],
            };
          case 'backup_export':
            exportCalls++;
            return {
              'path': args?['path'] ?? 'exported-after-cancel.zip',
              'bytes': 1024,
              'credentialsIncluded': false,
              'credentialsProviders': 0,
            };
          case 'backup_import':
            importCalls.add(Map<String, dynamic>.from(args ?? const {}));
            return {'favorites_added': 3};
          default:
            throw StateError('Unexpected command: $cmd');
        }
      };

      await _mountPanel(tester);

      final exportButton = find.ancestor(
        of: find.text('导出'),
        matching: find.byType(ui.FilledButton),
      );
      final pickButton = find.ancestor(
        of: find.text('选择文件'),
        matching: find.byType(ui.OutlinedButton),
      );
      expect(tester.widget<ui.FilledButton>(exportButton).onPressed, isNotNull);
      expect(tester.widget<ui.OutlinedButton>(pickButton).onPressed, isNotNull);

      // ① 选中含登录态备份包，展示导入确认区
      await tester.tap(pickButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('确认导入'), findsOneWidget);

      // ② 点「确认导入」→ 弹出输入口令框
      await tester.tap(find.text('确认导入'));
      await _pumpSettleDialog(tester);
      expect(find.text('这个备份包含登录态'), findsOneWidget);
      expect(find.text('取消导入'), findsOneWidget);
      expect(importCalls, isEmpty);

      // ③ 点「取消导入」→ 弹窗关闭，且面板未锁死（_busy 已复位）
      await tester.tap(find.text('取消导入'));
      await _pumpSettleDialog(tester);
      expect(find.text('这个备份包含登录态'), findsNothing);
      expect(find.text('导入中…'), findsNothing);
      expect(importCalls, isEmpty);

      final confirmImportButton = find.ancestor(
        of: find.text('确认导入'),
        matching: find.byType(ui.FilledButton),
      );
      expect(
        tester.widget<ui.FilledButton>(confirmImportButton).onPressed,
        isNotNull,
        reason: '取消口令弹窗后「确认导入」必须恢复可点击',
      );
      expect(
        tester.widget<ui.FilledButton>(exportButton).onPressed,
        isNotNull,
        reason: '取消口令弹窗后「导出」必须恢复可点击',
      );
      expect(
        tester.widget<ui.OutlinedButton>(pickButton).onPressed,
        isNotNull,
        reason: '取消口令弹窗后「选择文件」必须恢复可点击',
      );
      expect(find.textContaining('导入：用户在口令输入处取消'), findsOneWidget);

      // ④ 验证可立即再次点击「导出」并正常完成
      await tester.tap(exportButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(exportCalls, 1);
      expect(find.textContaining('已导出到 exported-after-cancel.zip'), findsOneWidget);

      // ⑤ 验证可再次点击「确认导入」，输入口令后真正完成导入
      await tester.tap(confirmImportButton);
      await _pumpSettleDialog(tester);
      expect(find.text('这个备份包含登录态'), findsOneWidget);
      await tester.enterText(find.byType(ui.TextField), 'unit-test-pass-1234');
      await tester.pump();
      await tester.tap(find.text('导入'));
      await _pumpSettleDialog(tester);

      expect(importCalls.length, 1);
      expect(importCalls.single['passphrase'], 'unit-test-pass-1234');
      expect(find.text('导入完成'), findsWidgets);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    '导出流程在含登录态提示与设置口令弹窗处取消后 _busy 均复位',
    (tester) async {
      final oldSelector = fsi.FileSelectorPlatform.instance;
      addTearDown(() => fsi.FileSelectorPlatform.instance = oldSelector);
      fsi.FileSelectorPlatform.instance = _FakeFileSelector(
        savePath: 'should-not-export.zip',
      );

      var exportCalls = 0;
      SourinCore.debugCallAsyncTransport = (cmd, args) async {
        switch (cmd) {
          case 'backup_default_name':
            return 'stage1c-backup.zip';
          case 'backup_preview':
            return _previewReply();
          case 'credentials_status':
            return {
              'enabled': true,
              'passphraseSet': true,
              'providers': 2,
              'plaintextPasswordProviders': <String>[],
            };
          case 'backup_export':
            exportCalls++;
            return {
              'path': 'should-not-export.zip',
              'bytes': 512,
              'credentialsIncluded': true,
              'credentialsProviders': 2,
            };
          default:
            throw StateError('Unexpected command: $cmd');
        }
      };

      await _mountPanel(tester);

      final exportButton = find.ancestor(
        of: find.text('导出'),
        matching: find.byType(ui.FilledButton),
      );
      final pickButton = find.ancestor(
        of: find.text('选择文件'),
        matching: find.byType(ui.OutlinedButton),
      );

      // ① 第一次弹窗（含登录态提示）点击取消
      await tester.tap(exportButton);
      await _pumpSettleDialog(tester);
      expect(find.text('这个备份文件含登录态'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await _pumpSettleDialog(tester);

      expect(find.text('导出中…'), findsNothing);
      expect(tester.widget<ui.FilledButton>(exportButton).onPressed, isNotNull);
      expect(tester.widget<ui.OutlinedButton>(pickButton).onPressed, isNotNull);
      expect(exportCalls, 0);

      // ② 进入第二层口令设置弹窗后点击取消
      await tester.tap(exportButton);
      await _pumpSettleDialog(tester);
      await tester.tap(find.text('设口令并加密'));
      await _pumpSettleDialog(tester);
      expect(find.text('设置导出用口令'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await _pumpSettleDialog(tester);

      expect(find.text('设置导出用口令'), findsNothing);
      expect(find.text('导出中…'), findsNothing);
      expect(tester.widget<ui.FilledButton>(exportButton).onPressed, isNotNull);
      expect(tester.widget<ui.OutlinedButton>(pickButton).onPressed, isNotNull);
      expect(exportCalls, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    '导入完成重读 credentials_status 期间卸载面板不抛异常',
    (tester) async {
      final oldSelector = fsi.FileSelectorPlatform.instance;
      addTearDown(() => fsi.FileSelectorPlatform.instance = oldSelector);
      fsi.FileSelectorPlatform.instance = _FakeFileSelector(
        openPath: 'encrypted-unmount.zip',
      );

      final statusCompleter = Completer<Map<String, dynamic>>();
      var statusCalled = false;

      SourinCore.debugCallAsyncTransport = (cmd, args) async {
        switch (cmd) {
          case 'backup_default_name':
            return 'stage1c-backup.zip';
          case 'backup_preview':
            return _previewReply();
          case 'backup_inspect':
            return _previewReply(withCredentials: true);
          case 'backup_import':
            return {'favorites_added': 1};
          case 'credentials_status':
            statusCalled = true;
            return statusCompleter.future;
          default:
            throw StateError('Unexpected command: $cmd');
        }
      };

      await _mountPanel(tester);

      await tester.tap(find.text('选择文件'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.text('确认导入'));
      await _pumpSettleDialog(tester);
      await tester.enterText(find.byType(ui.TextField), 'unit-test-pass-5678');
      await tester.pump();
      await tester.tap(find.text('导入'));
      await _pumpSettleDialog(tester);

      expect(statusCalled, isTrue);

      // 在 credentials_status 尚未返回前离开页面
      await tester.pumpWidget(const MaterialApp(home: Text('left-page')));
      await tester.pump();

      statusCompleter.complete({
        'enabled': true,
        'passphraseSet': true,
        'providers': 2,
        'plaintextPasswordProviders': <String>[],
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('left-page'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '导出含登录态弹窗确认前卸载面板时，不继续弹出第二层口令框且不抛异常',
    (tester) async {
      SourinCore.debugCallAsyncTransport = (cmd, args) async {
        switch (cmd) {
          case 'backup_default_name':
            return 'stage1c-backup.zip';
          case 'backup_preview':
            return _previewReply();
          case 'credentials_status':
            return {
              'enabled': true,
              'passphraseSet': true,
              'providers': 2,
              'plaintextPasswordProviders': <String>[],
            };
          default:
            throw StateError('Unexpected command: $cmd');
        }
      };

      late void Function(VoidCallback) hostSetState;
      var showPanel = true;

      await _mountPanel(
        tester,
        child: StatefulBuilder(
          builder: (context, setState) {
            hostSetState = setState;
            return showPanel ? const BackupPanel() : const Text('panel-removed');
          },
        ),
      );

      await tester.tap(find.text('导出'));
      await _pumpSettleDialog(tester);
      expect(find.text('这个备份文件含登录态'), findsOneWidget);

      // 弹窗仍打开在 Navigator 上，先卸载底层 BackupPanel
      hostSetState(() => showPanel = false);
      await tester.pump();
      expect(find.byType(BackupPanel), findsNothing);

      // 再点击「设口令并加密」，若缺 mounted 校验会在二次 showAppDialog 处抛错
      await tester.tap(find.text('设口令并加密'));
      await _pumpSettleDialog(tester);

      expect(find.text('设置导出用口令'), findsNothing);
      expect(find.text('panel-removed'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

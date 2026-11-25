import 'dart:async';

// Replace only the native picker through file_selector's existing test interface.
// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart'
    as fsi;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/ui/widgets/backup_panel.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

const previewError = '暂时无法读取本机备份信息，请重新读取后再导出。';

class OwnedFileSelector extends fsi.FileSelectorPlatform {
  @override
  Future<fsi.XFile?> openFile({
    List<fsi.XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async => fsi.XFile('owned-import.zip');
}

Map<String, dynamic> previewReply() => {
  'version': 1,
  'deviceId': 'owned-init-test',
  'counts': {'favorites': 2, 'providers': 1},
  'plugins': <dynamic>[],
};

Future<void> mountPanel(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1200, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    const MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: BackupPanel())),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

void main() {
  tearDown(() => SourinCore.debugCallAsyncTransport = null);

  for (final lateFailure in [false, true]) {
    testWidgets(
      'import refresh wins over pending initial preview ${lateFailure ? 'failure' : 'success'}',
      (tester) async {
        final oldSelector = fsi.FileSelectorPlatform.instance;
        addTearDown(() => fsi.FileSelectorPlatform.instance = oldSelector);
        fsi.FileSelectorPlatform.instance = OwnedFileSelector();
        final initial = Completer<dynamic>();
        var reads = 0;
        SourinCore.debugCallAsyncTransport = (cmd, args) async {
          if (cmd == 'backup_default_name') return 'owned.zip';
          if (cmd == 'backup_preview') {
            if (++reads == 1) return initial.future;
            return previewReply();
          }
          if (cmd == 'backup_inspect') return previewReply();
          if (cmd == 'backup_import') return {'favorites_added': 2};
          throw StateError('Unexpected operation: $cmd');
        };
        await mountPanel(tester);
        expect(find.text('读取中…'), findsOneWidget);
        await tester.tap(find.text('选择文件'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(find.text('确认导入'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('导入完成'), findsWidgets);
        if (lateFailure) {
          initial.completeError(StateError('old initial failure'));
        } else {
          initial.complete({
            ...previewReply(),
            'counts': {'favorites': 0},
          });
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final row = find.ancestor(
          of: find.text('收藏'),
          matching: find.byType(Row),
        );
        expect(
          find.descendant(of: row, matching: find.text('2')),
          findsOneWidget,
        );
        expect(find.text(previewError), findsNothing);
        expect(reads, 2);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  for (final malformedReply in [false, true]) {
    testWidgets(
      'initial ${malformedReply ? 'null reply' : 'native failure'} belongs to export preview and retries without importing',
      (tester) async {
        final calls = <String>[];
        final retry = Completer<dynamic>();
        var reads = 0;
        SourinCore.debugCallAsyncTransport = (cmd, args) async {
          calls.add(cmd);
          if (cmd == 'backup_default_name') return 'owned.zip';
          if (cmd == 'backup_preview') {
            if (++reads > 1) return retry.future;
            if (malformedReply) return null;
            throw SourinCoreException(
              'Invalid column type Text at index: 4, name: intro_start',
              'other',
            );
          }
          throw StateError('Unexpected operation: $cmd');
        };
        await mountPanel(tester);
        expect(find.text(previewError), findsOneWidget);
        expect(find.textContaining('Invalid column'), findsNothing);
        expect(find.textContaining('期望对象'), findsNothing);
        expect(find.text('收藏'), findsNothing);
        expect(
          tester.getBottomLeft(find.text(previewError)).dy,
          lessThan(tester.getTopLeft(find.text('导入备份')).dy),
        );
        final exportButton = find.ancestor(
          of: find.text('导出'),
          matching: find.byType(ui.FilledButton),
        );
        expect(tester.widget<ui.FilledButton>(exportButton).onPressed, isNull);
        final importButton = find.ancestor(
          of: find.text('选择文件'),
          matching: find.byType(ui.OutlinedButton),
        );
        expect(
          tester.widget<ui.OutlinedButton>(importButton).onPressed,
          isNotNull,
        );
        await tester.tap(find.text('重新读取备份信息'));
        await tester.tap(find.text('重新读取备份信息'));
        await tester.pump();
        expect(reads, 2);
        expect(find.text('读取中…'), findsOneWidget);
        expect(find.text(previewError), findsNothing);
        expect(tester.widget<ui.FilledButton>(exportButton).onPressed, isNull);
        retry.complete(previewReply());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('收藏'), findsOneWidget);
        expect(find.text(previewError), findsNothing);
        expect(find.text('重新读取备份信息'), findsNothing);
        expect(
          tester.widget<ui.FilledButton>(exportButton).onPressed,
          isNotNull,
        );
        expect(calls.where((cmd) => cmd != 'backup_default_name'), [
          'backup_preview',
          'backup_preview',
        ]);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('leaving during preview retry ignores its late failure', (
    tester,
  ) async {
    final retry = Completer<dynamic>();
    var reads = 0;
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      if (cmd == 'backup_default_name') return 'owned.zip';
      if (cmd == 'backup_preview') {
        if (++reads == 1) throw StateError('unavailable');
        return retry.future;
      }
      throw StateError('Unexpected operation: $cmd');
    };
    await mountPanel(tester);
    await tester.tap(find.text('重新读取备份信息'));
    await tester.pump();
    await tester.pumpWidget(const MaterialApp(home: Text('next-page')));
    retry.completeError(StateError('late failure'));
    await tester.pump();
    expect(find.text('next-page'), findsOneWidget);
    expect(find.text(previewError), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

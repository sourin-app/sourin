import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';
import 'package:sourin_spike/ui/widgets/sync_panel.dart';

Future<void> mountPanel(WidgetTester tester, {bool dark = false}) async {
  tester.view.physicalSize = const Size(1280, 2200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(brightness: dark ? Brightness.dark : Brightness.light),
      home: const AppToaster(
        child: Scaffold(body: SingleChildScrollView(child: SyncPanel())),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

void main() {
  setUp(() {
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      if (cmd == 'credentials_status') return {'enabled': false};
      throw StateError('Unexpected command: $cmd');
    };
  });
  tearDown(() {
    SourinCore.debugCallAsyncTransport = null;
    SourinApi.installSyncDebugFetchers();
  });

  testWidgets('pending remote list never claims zero backups', (tester) async {
    final result = Completer<List<SyncBackupEntry>>();
    SourinApi.installSyncDebugFetchers(
      status: () async => const SyncStatus(connected: true, backend: 'WebDAV'),
      settings: () async => const SyncSettings(connected: true),
      backups: () => result.future,
    );
    await mountPanel(tester);
    expect(find.text('正在读取云端备份…'), findsOneWidget);
    expect(find.textContaining('云端还没有备份'), findsNothing);
    expect(find.text('云端备份（0 份）'), findsNothing);
    result.complete([]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('云端备份（0 份）'), findsOneWidget);
    expect(find.textContaining('云端还没有备份'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final dark in [false, true]) {
    testWidgets(
      'failed list is explicit and retries once (${dark ? 'dark' : 'light'})',
      (tester) async {
        final retry = Completer<List<SyncBackupEntry>>();
        var calls = 0;
        SourinApi.installSyncDebugFetchers(
          status: () async =>
              const SyncStatus(connected: true, backend: 'WebDAV'),
          settings: () async => const SyncSettings(connected: true),
          backups: () async {
            calls++;
            if (calls == 1)
              throw SourinCoreException('HTTP 401：账号验证失败', 'unauthorized');
            return retry.future;
          },
        );
        await mountPanel(tester, dark: dark);
        expect(find.text('云端备份加载失败'), findsOneWidget);
        expect(find.textContaining('账号验证失败'), findsOneWidget);
        expect(find.textContaining('SourinCoreException'), findsNothing);
        expect(find.textContaining('云端还没有备份'), findsNothing);
        expect(find.text('云端备份（0 份）'), findsNothing);
        await tester.ensureVisible(find.text('重新加载备份'));
        await tester.tap(find.text('重新加载备份'));
        await tester.tap(find.text('重新加载备份'));
        await tester.pump();
        expect(calls, 2);
        expect(find.text('正在读取云端备份…'), findsOneWidget);
        expect(find.text('云端备份加载失败'), findsNothing);
        retry.complete(
          dark
              ? []
              : const [
                  SyncBackupEntry(
                    name: 'sourin-backup-device-20261125-120000.zip',
                    bytes: 1024,
                  ),
                  SyncBackupEntry(
                    name: 'dsh-backup-legacy-box-20261124-083000.zip',
                    bytes: 2048,
                  ),
                ],
        );
        await tester.pump();
        expect(find.text('云端备份（${dark ? 0 : 2} 份）'), findsOneWidget);
        if (!dark) {
          expect(find.text('2026-11-25 12:00:00'), findsOneWidget);
          expect(find.textContaining('device'), findsOneWidget);
          expect(find.text('2026-11-24 08:30:00'), findsOneWidget);
          expect(find.textContaining('legacy-box'), findsOneWidget);
          expect(find.textContaining('sourin-backup-device'), findsNothing);
          expect(find.textContaining('dsh-backup-legacy-box'), findsNothing);
        }
        expect(find.text('云端备份加载失败'), findsNothing);
        expect(
          find.textContaining('云端还没有备份'),
          dark ? findsOneWidget : findsNothing,
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('leaving while a list fails has no late UI or exception', (
    tester,
  ) async {
    final result = Completer<List<SyncBackupEntry>>();
    SourinApi.installSyncDebugFetchers(
      status: () async => const SyncStatus(connected: true, backend: 'WebDAV'),
      settings: () async => const SyncSettings(connected: true),
      backups: () => result.future,
    );
    await mountPanel(tester);
    await tester.pumpWidget(const MaterialApp(home: Text('new-page')));
    result.completeError(SourinCoreException('HTTP 401', 'unauthorized'));
    await tester.pump();
    expect(find.text('new-page'), findsOneWidget);
    expect(find.textContaining('HTTP 401'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

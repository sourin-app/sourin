import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';
import 'package:sourin_spike/ui/widgets/backup_panel.dart';
import 'package:sourin_spike/ui/widgets/sync_panel.dart';

// The production Rust backup_preview reply omits credentials. That field is
// added by backup_inspect, after a file has actually been selected.
Map<String, dynamic> _previewReply() => {
  'version': 1,
  'deviceId': 'isolated-test-device',
  'appVersion': 'test',
  'counts': {
    'favorites': 2,
    'following': 1,
    'progress': 3,
    'history': 4,
    'skipMarkers': 1,
    'plugins': 1,
    'providers': 2,
  },
  'plugins': [
    {'name': 'demo.js', 'bytes': 6028},
  ],
};

Future<void> _mount(WidgetTester tester, Widget panel) async {
  tester.view.physicalSize = const Size(1440, 1100);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: AppToaster(
        child: Scaffold(
          body: SingleChildScrollView(
            child: Padding(padding: const EdgeInsets.all(16), child: panel),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

void main() {
  tearDown(() {
    SourinCore.debugCallAsyncTransport = null;
    SourinApi.installSyncDebugFetchers();
  });

  test(
    'native preview without optional credentials remains a valid preview',
    () {
      final preview = BackupPreview.fromJson(_previewReply());
      expect(preview.counts['favorites'], 2);
      expect(preview.plugins, [('demo.js', 6028)]);
      expect(preview.credentials.included, isFalse);
    },
  );

  test('legacy inspection with null credentials remains importable', () {
    final preview = BackupPreview.fromJson({
      ..._previewReply(),
      'credentials': null,
    });
    expect(preview.credentials.included, isFalse);
    expect(preview.credentials.providers, 0);
  });

  test('encrypted inspection still preserves the passphrase requirement', () {
    final preview = BackupPreview.fromJson({
      ..._previewReply(),
      'credentials': {
        'included': true,
        'providers': 2,
        'plaintextPasswordProviders': ['test-provider'],
      },
    });
    expect(preview.credentials.included, isTrue);
    expect(preview.credentials.providers, 2);
    expect(preview.credentials.plaintextPasswordProviders, ['test-provider']);
  });

  test('malformed credentials are not silently treated as an empty backup', () {
    expect(
      () =>
          BackupPreview.fromJson({..._previewReply(), 'credentials': 'broken'}),
      throwsA(isA<SourinCoreException>()),
    );
  });

  testWidgets('opening BackupPanel before choosing a file shows valid counts', (
    tester,
  ) async {
    final calls = <String>[];
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      calls.add(cmd);
      switch (cmd) {
        case 'backup_preview':
          return _previewReply();
        case 'backup_default_name':
          return 'isolated-backup.zip';
        default:
          throw StateError('Unexpected command before file selection: $cmd');
      }
    };
    await _mount(tester, const BackupPanel());
    expect(find.textContaining('期望对象'), findsNothing);
    expect(find.textContaining('收藏'), findsOneWidget);
    final skipCountRow = find.ancestor(
      of: find.text('片头片尾'),
      matching: find.byType(Row),
    );
    expect(
      find.descendant(of: skipCountRow, matching: find.text('1')),
      findsOneWidget,
    );
    expect(calls, containsAll(['backup_preview', 'backup_default_name']));
    expect(calls, isNot(contains('backup_inspect')));
    expect(calls, isNot(contains('backup_import')));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('SyncPanel parses sourin-backup- and legacy dsh-backup- entries', (
    tester,
  ) async {
    SourinApi.installSyncDebugFetchers(
      status: () async => const SyncStatus(connected: true, backend: 'WebDAV'),
      settings: () async => const SyncSettings(connected: true),
      backups: () async => const [
        SyncBackupEntry(
          name: 'sourin-backup-my-mac-20261218-112233.zip',
          bytes: 4096,
        ),
        SyncBackupEntry(
          name: 'dsh-backup-old-pc-20261217-091011.zip',
          bytes: 2048,
        ),
        SyncBackupEntry(
          name: 'sourin-backup-20261216-010203.zip',
          bytes: 1024,
        ),
      ],
    );
    await _mount(tester, const SyncPanel());
    expect(find.text('云端备份（3 份）'), findsOneWidget);
    expect(find.text('2026-12-18 11:22:33'), findsOneWidget);
    expect(find.text('my-mac · 4.0 KB'), findsOneWidget);
    expect(find.text('2026-12-17 09:10:11'), findsOneWidget);
    expect(find.text('old-pc · 2.0 KB'), findsOneWidget);
    expect(find.text('2026-12-16 01:02:03'), findsOneWidget);
    expect(find.text('1.0 KB'), findsOneWidget);
    expect(find.textContaining('sourin-backup-（及历史 dsh-backup-）'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final succeeds in [false, true]) {
    testWidgets(
      'WebDAV test ${succeeds ? 'success' : 'failure'} appears in Toast outside the panel',
      (tester) async {
        SourinApi.installSyncDebugFetchers(
          status: () async =>
              const SyncStatus(connected: true, backend: 'WebDAV'),
          settings: () async => const SyncSettings(connected: true),
          backups: () async => [],
        );
        const message = '连接测试结果';
        SourinCore.debugCallAsyncTransport = (cmd, args) async {
          if (cmd == 'credentials_status') return {'enabled': false};
          if (cmd == 'test_sync') {
            if (succeeds) return message;
            throw SourinCoreException(message, 'unauthorized');
          }
          throw StateError('Unexpected command: $cmd');
        };
        await _mount(tester, const SyncPanel());
        await tester.tap(find.text('测试连接'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.textContaining(message), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(SyncPanel),
            matching: find.textContaining(message),
          ),
          findsNothing,
        );
        expect(find.textContaining('SourinCoreException'), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('a WebDAV result after leaving the panel does not show a Toast', (
    tester,
  ) async {
    SourinApi.installSyncDebugFetchers(
      status: () async => const SyncStatus(connected: true, backend: 'WebDAV'),
      settings: () async => const SyncSettings(connected: true),
      backups: () async => [],
    );
    final result = Completer<String>();
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      if (cmd == 'credentials_status') return {'enabled': false};
      if (cmd == 'test_sync') return result.future;
      throw StateError('Unexpected command: $cmd');
    };
    await _mount(tester, const SyncPanel());
    await tester.tap(find.text('测试连接'));
    await tester.pump();
    await tester.pumpWidget(
      const MaterialApp(home: AppToaster(child: Text('new-page'))),
    );
    result.complete('late-result');
    await tester.pump();
    expect(find.text('late-result'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final succeeds in [false, true]) {
    testWidgets(
      'WebDAV late completion during route exit ${succeeds ? 'success' : 'failure'} stays silent',
      (tester) async {
        tester.view.physicalSize = const Size(1440, 1100);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        SourinApi.installSyncDebugFetchers(
          status: () async => const SyncStatus(connected: true, backend: 'WebDAV'),
          settings: () async => const SyncSettings(connected: true),
          backups: () async => [],
        );
        final result = Completer<String>();
        SourinCore.debugCallAsyncTransport = (cmd, args) async {
          if (cmd == 'credentials_status') return {'enabled': false};
          if (cmd == 'test_sync') return result.future;
          throw StateError('Unexpected command: $cmd');
        };
        final navigator = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: navigator,
            builder: (_, child) => AppToaster(child: child!),
            home: const Scaffold(body: Text('new-page')),
          ),
        );
        navigator.currentState!.push<void>(
          PageRouteBuilder<void>(
            transitionDuration: const Duration(seconds: 1),
            reverseTransitionDuration: const Duration(seconds: 1),
            pageBuilder: (_, __, ___) => const Scaffold(
              body: SingleChildScrollView(child: SyncPanel()),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await tester.tap(find.text('测试连接'));
        await tester.pump();
        navigator.currentState!.pop();
        await tester.pump(const Duration(milliseconds: 20));
        // Real Navigator retains the outgoing panel until reverse animation ends.
        expect(find.byType(SyncPanel, skipOffstage: false), findsOneWidget);
        if (succeeds) {
          result.complete('late-route-result');
        } else {
          result.completeError(SourinCoreException('late-route-result', 'timeout'));
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.textContaining('late-route-result'), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}

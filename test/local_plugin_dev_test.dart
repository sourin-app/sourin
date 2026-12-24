import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/local_plugin_hot_reload.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/source_manager_page.dart';
import 'package:sourin_spike/ui/widgets/local_plugin_dev_dialog.dart';
import 'package:sourin_spike/ui/widgets/plugin_edit_dialog.dart';

const _sampleJs = '''/**
 * @id local_demo_a
 * @name 本地示例源
 * @author dev
 * @version 1.0.0
 */
globalThis.plugin = {
  home: async () => ({ sections: [] }),
};
''';

void main() {
  group('LocalPluginHotReloadService', () {
    late Directory tempDir;

    setUp(() async {
      UiPrefs.debugResetForTest();
      await LocalPluginHotReloadService.instance.debugResetForTest();
      tempDir = await Directory.systemTemp.createTemp('sourin-hot-reload-test-');
    });

    tearDown(() async {
      await LocalPluginHotReloadService.instance.debugResetForTest();
      UiPrefs.debugResetForTest();
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('persists watch config, debounces fs events, filters ignored dirs and supports stop/restore', () async {
      final service = LocalPluginHotReloadService.instance;
      service.debounceDuration = const Duration(milliseconds: 50);

      final watchCtrl = StreamController<FileSystemEvent>.broadcast();
      addTearDown(watchCtrl.close);
      service.debugWatchOverride = (_) => watchCtrl.stream;

      final calls = <Map<String, dynamic>>[];
      final revisionBefore = service.reloadRevision.value;
      service.debugSyncOverride = (
        String directory, {
        required bool devWatch,
        required bool syncDeletes,
      }) async {
        calls.add({
          'directory': directory,
          'devWatch': devWatch,
          'syncDeletes': syncDeletes,
        });
        return LocalPluginBatchResult.fromJson({
          'changed': true,
          'totalLoaded': calls.length,
          'installed': calls.length == 1
              ? [
                  {
                    'id': 'local_demo_a',
                    'name': '本地示例源',
                    'author': 'dev',
                    'version': '1.0.0',
                    'file': 'local_demo_a.js',
                    'sourcePath': 'a.js',
                  },
                ]
              : const <dynamic>[],
          'updated': calls.length > 1
              ? [
                  {
                    'id': 'local_demo_a',
                    'name': '本地示例源',
                    'author': 'dev',
                    'version': '1.0.${calls.length}',
                    'file': 'local_demo_a.js',
                    'sourcePath': 'a.js',
                  },
                ]
              : const <dynamic>[],
          'unchanged': const <dynamic>[],
          'removed': const <dynamic>[],
          'conflicts': const <dynamic>[],
          'failed': const <dynamic>[],
        });
      };

      final first = await service.startWatching(tempDir.path, syncDeletes: true);
      expect(first?.changed, isTrue);
      expect(service.state.value.isActive, isTrue);
      expect(service.state.value.watchDirectory, tempDir.path);
      expect(service.reloadRevision.value, revisionBefore + 1);
      expect(UiPrefs.get(LocalPluginHotReloadService.prefWatchDirectoryKey), tempDir.path);
      expect(UiPrefs.get(LocalPluginHotReloadService.prefEnabledKey), '1');

      // 忽略 node_modules 下的 .js 事件
      expect(
        service.debugNotifyPathForTest('${tempDir.path}/node_modules/skip.js'),
        isFalse,
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(calls.length, 1);

      // 短时间内连续 3 次子目录 .js 修改事件应防抖合并为 1 次同步
      expect(
        service.debugNotifyPathForTest('${tempDir.path}/sub/plugin_a.js'),
        isTrue,
      );
      expect(
        service.debugNotifyPathForTest('${tempDir.path}/sub/plugin_a.js'),
        isTrue,
      );
      expect(
        service.debugNotifyPathForTest('${tempDir.path}/sub/plugin_b.js'),
        isTrue,
      );
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(calls.length, 2);
      expect(calls.last['devWatch'], isTrue);
      expect(calls.last['syncDeletes'], isTrue);

      // 切换同步删除开关会持久化并同步一次
      await service.setSyncDeletes(false);
      expect(UiPrefs.get(LocalPluginHotReloadService.prefSyncDeletesKey), '0');
      expect(calls.length, 3);
      expect(calls.last['syncDeletes'], isFalse);

      // 停止监听但保留目录路径
      await service.stopWatching();
      expect(service.state.value.isActive, isFalse);
      expect(service.state.value.watchDirectory, tempDir.path);
      expect(UiPrefs.get(LocalPluginHotReloadService.prefEnabledKey), '0');

      // 恢复监听：从 UiPrefs 重新开启并触发同步
      UiPrefs.set(LocalPluginHotReloadService.prefEnabledKey, '1');
      await service.restoreFromPrefs();
      expect(service.state.value.isActive, isTrue);
      expect(calls.length, 4);
    });
  });

  group('LocalPluginDevDialog & SourceManagerPage integration', () {
    setUp(() async {
      UiPrefs.debugResetForTest();
      await LocalPluginHotReloadService.instance.debugResetForTest();
      SourceDiscoveryService.current.value = null;
      Device.overrideKind(DeviceKind.desktop);
    });

    tearDown(() async {
      SourinCore.debugCallAsyncTransport = null;
      await LocalPluginHotReloadService.instance.debugResetForTest();
      UiPrefs.debugResetForTest();
      SourceDiscoveryService.current.value = null;
      Device.overrideKind(null);
    });

    testWidgets('dialog installs selected local JS files and displays conflicts/failures', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      Map<String, dynamic>? capturedArgs;
      SourinCore.debugCallAsyncTransport = (command, args) async {
        if (command == 'install_local_plugin_files') {
          capturedArgs = args;
          return {
            'changed': true,
            'totalLoaded': 1,
            'installed': [
              {
                'id': 'local_demo_a',
                'name': '本地示例源',
                'author': 'dev',
                'version': '1.0.0',
                'file': 'local_demo_a.js',
                'sourcePath': 'local_demo_a.js',
              },
            ],
            'updated': const <dynamic>[],
            'unchanged': const <dynamic>[],
            'removed': const <dynamic>[],
            'conflicts': [
              {
                'sourcePath': 'dup.js',
                'id': 'shared_id',
                'name': '另一源',
                'author': 'other',
                'reason': '与已安装插件作者或插件名不一致，已跳过以免误覆盖',
              },
            ],
            'failed': const <dynamic>[],
          };
        }
        throw StateError('Unexpected command: $command');
      };

      var notified = 0;
      final theme = AppTheme.themeFor(Brightness.light);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: AppScaffold(
            child: LocalPluginDevDialog(
              onSourcesChanged: () => notified++,
              pickFilesOverride: () async => [
                XFile.fromData(
                  Uint8List.fromList(utf8.encode(_sampleJs)),
                  name: 'local_demo_a.js',
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('local-js-pick-files')));
      await tester.pumpAndSettle();

      expect(capturedArgs, isNotNull);
      expect((capturedArgs!['entries'] as List).length, 1);
      expect(notified, 1);
      expect(find.byKey(const ValueKey('local-js-batch-result')), findsOneWidget);
      expect(find.textContaining('新增 1'), findsOneWidget);
      expect(find.textContaining('冲突跳过 1'), findsOneWidget);
      expect(find.textContaining('归属冲突'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('PluginEditDialog loads local JS file and opens local dev dialog', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      var openedLocalDev = false;
      final theme = AppTheme.themeFor(Brightness.light);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: AppScaffold(
            child: Builder(
              builder: (context) => TextButton(
                onPressed: () {
                  unawaited(
                    showPluginEditDialog(
                      context: context,
                      onOpenLocalDev: () => openedLocalDev = true,
                      pickSingleFileOverride: () async => XFile.fromData(
                        Uint8List.fromList(utf8.encode(_sampleJs)),
                        name: 'single.js',
                      ),
                    ),
                  );
                },
                child: const Text('打开编辑框'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开编辑框'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('plugin-edit-load-file')));
      await tester.pumpAndSettle();
      final sourceField = find.descendant(
        of: find.byKey(const ValueKey('plugin-edit-source')),
        matching: find.byType(EditableText),
      );
      expect(
        tester.widget<EditableText>(sourceField).controller.text,
        contains('@id local_demo_a'),
      );

      await tester.tap(find.byKey(const ValueKey('plugin-edit-open-local-dev')));
      await tester.pumpAndSettle();
      expect(openedLocalDev, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('SourceManagerPage opens local dev from more menu and shows hot-reload banner', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(tester.view.reset);

      SourinCore.debugCallAsyncTransport = (command, _) async {
        switch (command) {
          case 'list_providers':
            return const <dynamic>[];
          case 'source_catalog_get':
            return {'origins': const <dynamic>[], 'groups': const <dynamic>[]};
          case 'source_discovery_status':
            return <String, dynamic>{};
          default:
            throw StateError('Unexpected command: $command');
        }
      };

      final tempDir = Directory.systemTemp.createTempSync('sourin-banner-test-');
      final watchCtrl = StreamController<FileSystemEvent>.broadcast();
      addTearDown(() async {
        await watchCtrl.close();
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      LocalPluginHotReloadService.instance.debugWatchOverride = (_) => watchCtrl.stream;
      LocalPluginHotReloadService.instance.debugSyncOverride = (
        String directory, {
        required bool devWatch,
        required bool syncDeletes,
      }) async => LocalPluginBatchResult.fromJson({
        'changed': false,
        'totalLoaded': 0,
        'installed': const <dynamic>[],
        'updated': const <dynamic>[],
        'unchanged': const <dynamic>[],
        'removed': const <dynamic>[],
        'conflicts': const <dynamic>[],
        'failed': const <dynamic>[],
      });
      await tester.runAsync(
        () => LocalPluginHotReloadService.instance.startWatching(tempDir.path),
      );

      final theme = AppTheme.themeFor(Brightness.light);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: AppScaffold(
            child: SourceManagerPage(
              onSourcesChanged: () {},
              onImportTvbox: () async {},
              onPasteJs: () async {},
              onEditProvider: (_) async {},
              onConfigureProvider: (_) async {},
              onRemoveProvider: (_) async {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('local-plugin-hot-reload-banner')), findsOneWidget);
      expect(find.textContaining(tempDir.path), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('hot-reload-banner-stop')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('local-plugin-hot-reload-banner')), findsNothing);

      final more = find.byKey(const ValueKey('source-manager-more'));
      await tester.tap(more);
      await tester.pumpAndSettle();
      await tester.tap(find.text('本地 JS / 热重载'));
      await tester.pumpAndSettle();
      expect(find.byType(LocalPluginDevDialog), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}

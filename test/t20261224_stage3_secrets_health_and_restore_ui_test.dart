import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';
import 'package:sourin_spike/ui/widgets/tvbox_source_panel.dart';

class _MemorySecretBackend implements UiSecretBackend {
  final Map<String, String> values = <String, String>{};
  final List<String> ops = <String>[];
  bool failSet = false;
  bool failGet = false;
  bool failDelete = false;

  @override
  Future<String?> get(String key) async {
    ops.add('get:$key');
    if (failGet) throw StateError('synthetic secret get failure');
    return values[key];
  }

  @override
  Future<void> set(String key, String value) async {
    ops.add('set:$key');
    if (failSet) throw StateError('synthetic secret set failure');
    if (value.isEmpty) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }

  @override
  Future<void> delete(String key) async {
    ops.add('delete:$key');
    if (failDelete) throw StateError('synthetic secret delete failure');
    values.remove(key);
  }
}

class _GatedSnapshotFile extends Fake implements File {
  _GatedSnapshotFile(this._content, this._path);

  final Future<String> _content;
  final String _path;
  int reads = 0;

  @override
  String get path => _path;

  @override
  Future<bool> exists() async => true;

  @override
  Future<String> readAsString({Encoding encoding = utf8}) {
    reads++;
    return _content;
  }
}

final class _SnapshotReadOverride extends IOOverrides {
  _SnapshotReadOverride(this.targetPath, this.reader);

  final String targetPath;
  final _GatedSnapshotFile reader;
  bool intercept = true;

  @override
  File createFile(String path) {
    if (intercept && path == targetPath) return reader;
    return super.createFile(path);
  }
}

Widget _toastAppHost(Widget child) {
  final theme = AppTheme.themeFor(Brightness.dark);
  return MaterialApp(
    theme: theme,
    themeAnimationDuration: Duration.zero,
    builder: (_, inner) => ToastHost(child: inner ?? const SizedBox()),
    home: Scaffold(body: SingleChildScrollView(child: child)),
  );
}

void main() {
  group('P0-11：Android 备份/换机规则与 UiPrefs 敏感凭据安全存储', () {
    late Directory scratch;

    setUp(() async {
      UiPrefs.debugResetForTest();
      SourinCore.debugCallAsyncTransport = null;
      scratch = await Directory.systemTemp.createTemp('stage3-p0-11-');
    });

    tearDown(() async {
      SourinCore.debugCallAsyncTransport = null;
      await UiPrefs.flush();
      UiPrefs.debugResetForTest();
      if (await scratch.exists()) {
        await scratch.delete(recursive: true);
      }
    });

    test('Android backup_rules.xml 与 data_extraction_rules.xml 排除敏感文件且保留钥匙串规则', () {
      final backupXml = File(
        'android/app/src/main/res/xml/backup_rules.xml',
      ).readAsStringSync();
      final extractXml = File(
        'android/app/src/main/res/xml/data_extraction_rules.xml',
      ).readAsStringSync();

      expect(backupXml, contains('<full-backup-content>'));
      expect(backupXml, contains('</full-backup-content>'));
      expect(extractXml, contains('<data-extraction-rules>'));
      expect(extractXml, contains('<cloud-backup>'));
      expect(extractXml, contains('<device-transfer>'));

      final cloudStart = extractXml.indexOf('<cloud-backup>');
      final cloudEnd = extractXml.indexOf('</cloud-backup>');
      final transferStart = extractXml.indexOf('<device-transfer>');
      final transferEnd = extractXml.indexOf('</device-transfer>');
      expect(cloudStart, greaterThan(0));
      expect(cloudEnd, greaterThan(cloudStart));
      expect(transferStart, greaterThan(cloudEnd));
      expect(transferEnd, greaterThan(transferStart));

      final cloudSection = extractXml.substring(cloudStart, cloudEnd);
      final transferSection = extractXml.substring(transferStart, transferEnd);

      const requiredExcludes = <String>[
        '<exclude domain="sharedpref" path="keyring-default.xml" />',
        '<exclude domain="sharedpref" path="keyring-default.xml.bak" />',
        '<exclude domain="file" path="ui-prefs.json" />',
        '<exclude domain="file" path="plugins/.data" />',
        '<exclude domain="file" path="sync-settings.json" />',
        '<exclude domain="file" path="proxy-config.json" />',
        '<exclude domain="file" path="global-proxy.json" />',
        '<exclude domain="file" path="provider-proxies.json" />',
        '<exclude domain="file" path="third-party-providers.json" />',
        '<exclude domain="root" path="app_flutter/ui-prefs.json" />',
        '<exclude domain="root" path="app_flutter/plugins/.data" />',
      ];
      for (final rule in requiredExcludes) {
        expect(backupXml, contains(rule), reason: 'backup_rules 缺少 $rule');
        expect(cloudSection, contains(rule), reason: 'cloud-backup 缺少 $rule');
        expect(
          transferSection,
          contains(rule),
          reason: 'device-transfer 缺少 $rule',
        );
      }
    });

    test('hydrateSecrets 无感迁移旧明文凭据到安全后端并从 ui-prefs.json 抹除', () async {
      final prefsFile = File(
        '${scratch.path}${Platform.pathSeparator}ui-prefs.json',
      );
      await prefsFile.writeAsString(
        jsonEncode(<String, String>{
          UiPrefs.homeSourceKey: 'demo-source',
          UiPrefs.danmakuAppSecretKey: 'legacy-app-secret-value',
          UiPrefs.danmakuTokenKey: 'legacy-endpoint-token',
          UiPrefs.danmakuProxyUrlKey: 'http://user:pass@127.0.0.1:7890',
        }),
      );

      final backend = _MemorySecretBackend();
      await UiPrefs.load(scratch.path);
      UiPrefs.attachSecretBackend(backend);
      await UiPrefs.hydrateSecrets();

      expect(backend.values['ui.danmaku.appSecret'], 'legacy-app-secret-value');
      expect(
        backend.values['ui.danmaku.endpoint.token'],
        'legacy-endpoint-token',
      );
      expect(
        backend.values['ui.danmaku.proxy.url'],
        'http://user:pass@127.0.0.1:7890',
      );

      // 内存同步读保持完全一致
      expect(
        UiPrefs.get(UiPrefs.danmakuAppSecretKey),
        'legacy-app-secret-value',
      );
      expect(UiPrefs.danmakuToken, 'legacy-endpoint-token');
      expect(UiPrefs.danmakuProxyUrl, 'http://user:pass@127.0.0.1:7890');
      expect(UiPrefs.homeSource, 'demo-source');

      // 磁盘 ui-prefs.json 已抹除明文，仅保留非敏感偏好
      final diskRaw = await prefsFile.readAsString();
      final diskMap = jsonDecode(diskRaw) as Map<String, dynamic>;
      expect(diskMap, <String, dynamic>{UiPrefs.homeSourceKey: 'demo-source'});
      expect(diskRaw, isNot(contains('legacy-app-secret-value')));
      expect(diskRaw, isNot(contains('legacy-endpoint-token')));
      expect(diskRaw, isNot(contains('user:pass')));
    });

    test('冷启动从安全后端回填敏感键并触发连接变更通知，且不写回明文', () async {
      final prefsFile = File(
        '${scratch.path}${Platform.pathSeparator}ui-prefs.json',
      );
      await prefsFile.writeAsString(
        jsonEncode(<String, String>{UiPrefs.homeSourceKey: 'clean-source'}),
      );

      final backend = _MemorySecretBackend()
        ..values['ui.danmaku.appSecret'] = 'stored-secret'
        ..values['ui.danmaku.endpoint.token'] = 'stored-token'
        ..values['ui.danmaku.proxy.url'] = 'socks5://127.0.0.1:1080';

      await UiPrefs.load(scratch.path);
      UiPrefs.attachSecretBackend(backend);
      var notifyCount = 0;
      void onConnChanged() => notifyCount++;
      UiPrefs.addDanmakuConnectionListener(onConnChanged);
      addTearDown(() => UiPrefs.removeDanmakuConnectionListener(onConnChanged));

      final revBefore = UiPrefs.danmakuConnectionRevision;
      await UiPrefs.hydrateSecrets();

      expect(notifyCount, 1);
      expect(UiPrefs.danmakuConnectionRevision, greaterThan(revBefore));
      expect(UiPrefs.get(UiPrefs.danmakuAppSecretKey), 'stored-secret');
      expect(UiPrefs.danmakuToken, 'stored-token');
      expect(UiPrefs.danmakuProxyUrl, 'socks5://127.0.0.1:1080');

      final diskMap =
          jsonDecode(await prefsFile.readAsString()) as Map<String, dynamic>;
      expect(diskMap, <String, dynamic>{UiPrefs.homeSourceKey: 'clean-source'});
    });

    test('挂载安全后端后 set/remove 同步改内存、异步写安全后端且永不向 ui-prefs.json 写明文', () async {
      final backend = _MemorySecretBackend();
      await UiPrefs.load(scratch.path);
      UiPrefs.attachSecretBackend(backend);

      UiPrefs.setHomeSource('plain-src');
      UiPrefs.set(UiPrefs.danmakuAppSecretKey, 'new-secret');
      UiPrefs.setDanmakuToken('new-token');
      UiPrefs.setDanmakuProxy(
        mode: 'custom',
        url: 'http://alice:pw@127.0.0.1:8888',
      );
      await UiPrefs.flush();

      expect(backend.values['ui.danmaku.appSecret'], 'new-secret');
      expect(backend.values['ui.danmaku.endpoint.token'], 'new-token');
      expect(
        backend.values['ui.danmaku.proxy.url'],
        'http://alice:pw@127.0.0.1:8888',
      );

      final prefsFile = File(
        '${scratch.path}${Platform.pathSeparator}ui-prefs.json',
      );
      final diskRaw = await prefsFile.readAsString();
      final diskMap = jsonDecode(diskRaw) as Map<String, dynamic>;
      expect(diskMap[UiPrefs.homeSourceKey], 'plain-src');
      expect(diskMap[UiPrefs.danmakuProxyModeKey], 'custom');
      expect(diskMap.containsKey(UiPrefs.danmakuAppSecretKey), isFalse);
      expect(diskMap.containsKey(UiPrefs.danmakuTokenKey), isFalse);
      expect(diskMap.containsKey(UiPrefs.danmakuProxyUrlKey), isFalse);
      expect(diskRaw, isNot(contains('new-secret')));
      expect(diskRaw, isNot(contains('new-token')));
      expect(diskRaw, isNot(contains('alice:pw')));

      // 删除操作同步清内存并异步从安全后端删除
      UiPrefs.setDanmakuToken('');
      UiPrefs.setDanmakuProxy(mode: 'direct');
      UiPrefs.remove(UiPrefs.danmakuAppSecretKey);
      await UiPrefs.flush();

      expect(UiPrefs.get(UiPrefs.danmakuAppSecretKey), isNull);
      expect(UiPrefs.danmakuToken, isEmpty);
      expect(UiPrefs.danmakuProxyUrl, isEmpty);
      expect(backend.values, isEmpty);
    });

    test('安全后端失败时不抛未捕获异常，迁移失败时不提前抹除旧明文并在恢复后完成迁移', () async {
      final prefsFile = File(
        '${scratch.path}${Platform.pathSeparator}ui-prefs.json',
      );
      await prefsFile.writeAsString(
        jsonEncode(<String, String>{
          UiPrefs.homeSourceKey: 'keep-me',
          UiPrefs.danmakuTokenKey: 'must-not-lose',
        }),
      );

      final backend = _MemorySecretBackend()..failSet = true;
      await UiPrefs.load(scratch.path);
      UiPrefs.attachSecretBackend(backend);

      await expectLater(UiPrefs.hydrateSecrets(), completes);
      // 迁移失败时未主动抹除磁盘明文
      expect(await prefsFile.readAsString(), contains('must-not-lose'));

      // 运行期写失败同样不抛未捕获异常
      UiPrefs.set(UiPrefs.danmakuAppSecretKey, 'temp-secret');
      await expectLater(UiPrefs.flush(), completes);

      // 恢复后再次 hydrate 完成迁移并抹除明文
      backend.failSet = false;
      await UiPrefs.hydrateSecrets();
      expect(backend.values['ui.danmaku.endpoint.token'], 'must-not-lose');
      expect(backend.values['ui.danmaku.appSecret'], 'temp-secret');
      final cleaned = await prefsFile.readAsString();
      expect(cleaned, contains('keep-me'));
      expect(cleaned, isNot(contains('must-not-lose')));
      expect(cleaned, isNot(contains('temp-secret')));
    });

    test('SourinApi secretGet/secretSet/secretDelete 与 shell 接入契约对齐', () async {
      final calls = <(String cmd, Map<String, dynamic>? args)>[];
      SourinCore.debugCallAsyncTransport = (cmd, args) async {
        calls.add((cmd, args));
        return switch (cmd) {
          'secret_get' =>
            args?['key'] == 'ui.danmaku.endpoint.token'
                ? <String, dynamic>{'value': 'tok-123'}
                : <String, dynamic>{'value': null},
          'secret_set' => <String, dynamic>{'ok': true},
          'secret_delete' => <String, dynamic>{'ok': true},
          _ => throw StateError('unexpected cmd $cmd'),
        };
      };

      const backend = SourinUiSecretBackend();
      expect(await backend.get('ui.danmaku.endpoint.token'), 'tok-123');
      expect(await backend.get('ui.danmaku.appSecret'), isNull);
      await backend.set('ui.danmaku.proxy.url', 'http://127.0.0.1:7890');
      await backend.delete('ui.danmaku.proxy.url');

      expect(calls.map((c) => c.$1).toList(), <String>[
        'secret_get',
        'secret_get',
        'secret_set',
        'secret_delete',
      ]);
      expect(calls[2].$2, <String, dynamic>{
        'key': 'ui.danmaku.proxy.url',
        'value': 'http://127.0.0.1:7890',
      });
      expect(calls[3].$2, <String, dynamic>{'key': 'ui.danmaku.proxy.url'});

      final shellSrc = File('lib/shell.dart').readAsStringSync();
      expect(
        shellSrc,
        contains('UiPrefs.attachSecretBackend(const SourinUiSecretBackend());'),
      );
      expect(shellSrc, contains('await UiPrefs.hydrateSecrets();'));
    });
  });

  group('P1-11 Dart 侧：代理切换后 TVBox/CSP 源旧健康记录不再复活', () {
    late Directory scratch;
    late SourceHealthStore store;
    final tvboxTag = 'tvbox-vod-v1:${'a' * 64}';
    final cspTag = 'tvbox-vod-v1:${'b' * 64}';

    setUp(() async {
      SourinCore.debugCallAsyncTransport = null;
      scratch = await Directory.systemTemp.createTemp('stage3-p1-11-');
      DiskCache.debugResetForTest(scratch.path);
      store = SourceHealthStore(persistDebounce: Duration.zero);
      await store.load();
    });

    tearDown(() async {
      SourinCore.debugCallAsyncTransport = null;
      await store.flush();
      await SourceHealthStore.instance.flush();
      store.dispose();
      DiskCache.debugResetForTest();
      if (await scratch.exists()) {
        await scratch.delete(recursive: true);
      }
    });

    test('全局代理切换 invalidateAll 清除带 configTag 的 TVBox/CSP 失败且刷新源列表后不复活', () async {
      await store.observe(
        'tvbox_src',
        SourceOperation.home,
        healthLease: HealthLease('tvbox_src', tvboxTag),
        failure: const SourceFailure(httpStatus: 502, kind: 'network'),
      );
      await store.observe(
        'csp_src',
        SourceOperation.detail,
        healthLease: HealthLease('csp_src', cspTag),
        failure: const SourceFailure(kind: 'timeout'),
      );
      await store.observe(
        'plain_src',
        SourceOperation.list,
        failure: const SourceFailure(httpStatus: 503, kind: 'network'),
      );
      store.setCurrentConfigurations([
        (id: 'tvbox_src', managed: true, tag: tvboxTag),
        (id: 'csp_src', managed: true, tag: cspTag),
        (id: 'plain_src', managed: false, tag: null),
      ]);
      expect(store.snapshot('tvbox_src').failures, hasLength(1));
      expect(store.snapshot('csp_src').failures, hasLength(1));
      expect(store.snapshot('plain_src').failures, hasLength(1));

      await store.invalidateAll();
      await store.flush();

      // 即使后端刷新列表返回相同 configTag，旧代理报错也绝不复活
      store.setCurrentConfigurations([
        (id: 'tvbox_src', managed: true, tag: tvboxTag),
        (id: 'csp_src', managed: true, tag: cspTag),
        (id: 'plain_src', managed: false, tag: null),
      ]);
      expect(store.snapshot('tvbox_src').requests, isEmpty);
      expect(store.snapshot('csp_src').requests, isEmpty);
      expect(store.snapshot('plain_src').requests, isEmpty);

      // 重启后重新从磁盘读取，同样不会复活
      final reopened = SourceHealthStore(persistDebounce: Duration.zero);
      addTearDown(reopened.dispose);
      await reopened.load();
      reopened.setCurrentConfigurations([
        (id: 'tvbox_src', managed: true, tag: tvboxTag),
        (id: 'csp_src', managed: true, tag: cspTag),
        (id: 'plain_src', managed: false, tag: null),
      ]);
      expect(reopened.snapshot('tvbox_src').requests, isEmpty);
      expect(reopened.snapshot('csp_src').requests, isEmpty);
      expect(reopened.snapshot('plain_src').requests, isEmpty);
    });

    test('冷启动未读完磁盘缓存时调用 invalidateAll 与单源 includeTagged 均能拦截旧记录不复活', () async {
      await store.observe(
        'tvbox_cold',
        SourceOperation.home,
        healthLease: HealthLease('tvbox_cold', tvboxTag),
        failure: const SourceFailure(httpStatus: 504, kind: 'timeout'),
      );
      await store.observe(
        'csp_cold',
        SourceOperation.list,
        healthLease: HealthLease('csp_cold', cspTag),
        failure: const SourceFailure(httpStatus: 502, kind: 'network'),
      );
      await store.flush();

      final snapshotPath =
          '${scratch.path}${Platform.pathSeparator}${SourceHealthStore.fileName}';
      final originalBytes = await File(snapshotPath).readAsString();

      // 场景 A：冷读阻塞期间全局代理切换 invalidateAll
      final coldAll = SourceHealthStore(persistDebounce: Duration.zero);
      addTearDown(coldAll.dispose);
      final gateAll = Completer<String>();
      final readerAll = _GatedSnapshotFile(gateAll.future, snapshotPath);
      final overrideAll = _SnapshotReadOverride(snapshotPath, readerAll);
      await IOOverrides.runWithIOOverrides(() async {
        final invFuture = coldAll.invalidateAll();
        await Future<void>.delayed(Duration.zero);
        expect(readerAll.reads, 1);
        overrideAll.intercept = false;
        gateAll.complete(originalBytes);
        await invFuture;
        await coldAll.flush();
      }, overrideAll);
      coldAll.setCurrentConfigurations([
        (id: 'tvbox_cold', managed: true, tag: tvboxTag),
        (id: 'csp_cold', managed: true, tag: cspTag),
      ]);
      expect(coldAll.snapshot('tvbox_cold').requests, isEmpty);
      expect(coldAll.snapshot('csp_cold').requests, isEmpty);

      // 还原磁盘快照，测场景 B：冷读阻塞期间仅单源代理切换 invalidateProvider(includeTagged: true)
      await File(snapshotPath).writeAsString(originalBytes);
      final coldOne = SourceHealthStore(persistDebounce: Duration.zero);
      addTearDown(coldOne.dispose);
      final gateOne = Completer<String>();
      final readerOne = _GatedSnapshotFile(gateOne.future, snapshotPath);
      final overrideOne = _SnapshotReadOverride(snapshotPath, readerOne);
      await IOOverrides.runWithIOOverrides(() async {
        final invFuture = coldOne.invalidateProvider(
          'tvbox_cold',
          includeTagged: true,
        );
        await Future<void>.delayed(Duration.zero);
        expect(readerOne.reads, 1);
        overrideOne.intercept = false;
        gateOne.complete(originalBytes);
        await invFuture;
        await coldOne.flush();
      }, overrideOne);
      coldOne.setCurrentConfigurations([
        (id: 'tvbox_cold', managed: true, tag: tvboxTag),
        (id: 'csp_cold', managed: true, tag: cspTag),
      ]);
      expect(coldOne.snapshot('tvbox_cold').requests, isEmpty);
      expect(coldOne.snapshot('csp_cold').failures, hasLength(1));
    });

    test('代理切换前在途 tagged 请求返回失败不会污染新代理健康，且 SourinApi.setProxyConfig 正确触发清理', () async {
      final singleton = SourceHealthStore.instance;
      await singleton.load();
      singleton.setCurrentConfigurations([
        (id: 'csp_live', managed: true, tag: cspTag),
      ]);

      final pendingReply = Completer<dynamic>();
      SourinCore.debugCallAsyncTransport = (cmd, args) {
        if (cmd == 'get_list') return pendingReply.future;
        return Future<dynamic>.value(<String, dynamic>{'ok': true});
      };

      final inFlight = singleton.track<dynamic>(
        'csp_live',
        SourceOperation.list,
        () => SourinCore.callAsync('get_list', {'provider': 'csp_live'}),
      );
      final expectedErr = expectLater(
        inFlight,
        throwsA(isA<SourinCoreException>()),
      );

      // 先写入一条已落内存的旧代理失败
      await singleton.observe(
        'csp_live',
        SourceOperation.home,
        healthLease: HealthLease('csp_live', cspTag),
        failure: const SourceFailure(httpStatus: 503, kind: 'network'),
      );
      expect(singleton.snapshot('csp_live').failures, hasLength(1));

      // 单源代理切换（应走 invalidateProvider(..., includeTagged: true)）
      await SourinApi.setProxyConfig(
        'csp_live',
        const ProxyConfig(mode: ProxyMode.direct),
      );
      singleton.setCurrentConfigurations([
        (id: 'csp_live', managed: true, tag: cspTag),
      ]);

      // 旧代理的在途请求迟到返回失败：应被围栏拦截，不污染新代理
      pendingReply.complete(<String, dynamic>{
        '_sourin_health': 1,
        'health_lease': <String, dynamic>{
          'provider_id': 'csp_live',
          'config_tag': cspTag,
        },
        'error': 'HTTP 502',
        'kind': 'network',
      });
      await expectedErr;
      expect(singleton.snapshot('csp_live').requests, isEmpty);

      // 新代理下发起的新请求正常记录
      await singleton.observe(
        'csp_live',
        SourceOperation.home,
        healthLease: HealthLease('csp_live', cspTag),
      );
      expect(singleton.snapshot('csp_live').requests, hasLength(1));
      expect(singleton.snapshot('csp_live').requests.single.succeeded, isTrue);
    });
  });

  group('P1-15 Dart 侧：clear_restore_failures 契约与 UI 清理闭环', () {
    tearDown(() {
      SourinCore.debugCallAsyncTransport = null;
      SourinApi.debugRestoreFailuresFetcher = null;
      SourinApi.debugClearRestoreFailuresHandler = null;
    });

    test('SourinApi.clearRestoreFailures 正确构造 FFI 参数并解析返回（含 name 回退）', () async {
      final calls = <(String cmd, Map<String, dynamic>? args)>[];
      SourinCore.debugCallAsyncTransport = (cmd, args) async {
        calls.add((cmd, args));
        if (args != null && args.containsKey('ids')) {
          return <String, dynamic>{
            'removed': 1,
            'remaining': 1,
            'items': <Map<String, dynamic>>[
              <String, dynamic>{
                'id': 'f2',
                'name': 'csp_FallbackName',
                'reason': '配置损坏',
              },
            ],
          };
        }
        return <String, dynamic>{
          'removed': 2,
          'remaining': 0,
          'items': <Map<String, dynamic>>[],
        };
      };

      final partial = await SourinApi.clearRestoreFailures(
        ids: const <String>[' f1 ', ''],
      );
      expect(calls[0].$1, 'clear_restore_failures');
      expect(calls[0].$2, <String, dynamic>{
        'ids': <String>['f1'],
      });
      expect(partial.removed, 1);
      expect(partial.remaining, 1);
      expect(partial.items, hasLength(1));
      expect(partial.items.single.id, 'f2');
      expect(partial.items.single.displayName, 'csp_FallbackName');

      final clearedAll = await SourinApi.clearRestoreFailures();
      expect(calls[1].$1, 'clear_restore_failures');
      expect(calls[1].$2, isEmpty);
      expect(clearedAll.removed, 2);
      expect(clearedAll.remaining, 0);
      expect(clearedAll.items, isEmpty);
    });

    testWidgets('逐条移除与一键清理不可用源完整闭环（刷新列表 + 轻提示）', (tester) async {
      const initial = <RestoreFailure>[
        RestoreFailure(id: 'src_1', api: 'csp_One', reason: 'csp_One 尚未实现'),
        RestoreFailure(id: 'src_2', api: 'csp_Two', reason: 'csp_Two 尚未实现'),
      ];
      final receivedIds = <List<String>?>[];
      SourinApi.debugRestoreFailuresFetcher = () async => initial;
      SourinApi.debugClearRestoreFailuresHandler = ({List<String>? ids}) async {
        receivedIds.add(ids);
        if (ids != null && ids.contains('src_1')) {
          return (
            removed: 1,
            remaining: 1,
            items: const <RestoreFailure>[
              RestoreFailure(
                id: 'src_2',
                api: 'csp_Two',
                reason: 'csp_Two 尚未实现',
              ),
            ],
          );
        }
        return (removed: 1, remaining: 0, items: const <RestoreFailure>[]);
      };

      await tester.pumpWidget(_toastAppHost(const TvboxRestoreFailuresView()));
      await tester.pump();
      await tester.pump();

      expect(find.text('上次启动没能恢复 2 个源'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('tvbox-restore-failures-clear-all')),
        findsOneWidget,
      );

      // 点击第一条的「移除」
      await tester.tap(
        find.byKey(const ValueKey<String>('tvbox-restore-failure-remove-src_1')),
      );
      await tester.pump();
      await tester.pump();

      expect(receivedIds, <List<String>?>[
        <String>['src_1'],
      ]);
      expect(find.text('上次启动没能恢复 1 个源'), findsOneWidget);
      expect(find.textContaining('csp_One：'), findsNothing);
      expect(find.textContaining('csp_Two：'), findsOneWidget);
      expect(find.text('已移除「csp_One」'), findsOneWidget);

      // 点击「一键清理不可用源」
      await tester.tap(
        find.byKey(const ValueKey<String>('tvbox-restore-failures-clear-all')),
      );
      await tester.pump();
      await tester.pump();

      expect(receivedIds.last, isNull);
      expect(
        find.byKey(const ValueKey<String>('tvbox-restore-failures')),
        findsNothing,
      );
      expect(find.text('已清理 1 个不可用源'), findsOneWidget);

      // 耗尽 toast 计时器避免悬空 timer
      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('清理忙碌态防重入、错误脱敏提示与 unmount 守卫', (tester) async {
      const sample = <RestoreFailure>[
        RestoreFailure(id: 'src_a', api: 'csp_Alpha', reason: '配置已失效'),
      ];
      final pending =
          Completer<({int removed, int remaining, List<RestoreFailure> items})>();
      var calls = 0;
      SourinApi.debugClearRestoreFailuresHandler = ({List<String>? ids}) {
        calls++;
        return pending.future;
      };

      await tester.pumpWidget(
        _toastAppHost(const TvboxRestoreFailuresView(failures: sample)),
      );
      await tester.pump();

      final clearBtn = find.byKey(
        const ValueKey<String>('tvbox-restore-failures-clear-all'),
      );
      final removeBtn = find.byKey(
        const ValueKey<String>('tvbox-restore-failure-remove-src_a'),
      );

      // 第一次点击进入忙碌态
      await tester.tap(clearBtn);
      await tester.pump();
      expect(calls, 1);
      expect(find.text('清理中…'), findsOneWidget);

      // 忙碌期间再次点击全部清理与单条移除均被阻止
      await tester.tap(clearBtn);
      await tester.tap(removeBtn);
      await tester.pump();
      expect(calls, 1);

      // 返回内部异常：不得泄露堆栈细节，仅显示安全业务提示
      pending.completeError(
        StateError('FileSystemException: /private/secret/path stack#0'),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('清理不可用源失败，请稍后重试'), findsOneWidget);
      expect(find.textContaining('FileSystemException'), findsNothing);
      expect(find.textContaining('/private/secret'), findsNothing);

      // 再次点击并在挂起期间 unmount，验证 mounted 守卫不抛异常
      final unmountPending =
          Completer<({int removed, int remaining, List<RestoreFailure> items})>();
      SourinApi.debugClearRestoreFailuresHandler = ({List<String>? ids}) =>
          unmountPending.future;
      await tester.tap(clearBtn);
      await tester.pump();
      await tester.pumpWidget(_toastAppHost(const SizedBox.shrink()));
      await tester.pump();
      unmountPending.complete(
        (removed: 1, remaining: 0, items: const <RestoreFailure>[]),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.pump(const Duration(seconds: 4));
    });
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide Page;
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/home_failure_retry.dart';
import 'package:sourin_spike/core/home_mode.dart';
import 'package:sourin_spike/core/snapshot_cover_codec.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/home_page.dart';
import 'package:sourin_spike/ui/settings/source_manager_page.dart';
import 'package:sourin_spike/ui/webhome/webhome_store.dart';
import 'package:sourin_spike/ui/widgets/my_shelf.dart';

// Component regression only: this transport exercises production Dart/FFI
// envelope routing, not HTTP, native decoding, a product binary, or real UI.
const _target = 'home-retry-target';
const _other = 'home-retry-other';
final _tagA = 'tvbox-vod-v1:${'a' * 64}';
final _tagB = 'tvbox-vod-v1:${'b' * 64}';

Map<String, Object?> _reply(
  String provider,
  String? tag, {
  Object? data = const <Object>[],
  int? failure,
  String? networkError,
}) => {
  '_sourin_health': 1,
  'health_lease': tag == null
      ? null
      : {'provider_id': provider, 'config_tag': tag},
  if (failure == null && networkError == null) 'data': data,
  if (failure != null || networkError != null)
    'error': networkError ?? 'HTTP $failure',
  if (failure != null || networkError != null) 'kind': 'network',
};

class _Backend {
  String tag = _tagA;
  bool enabled = true;
  bool managed = true;
  int notifications = 0;
  final calls = <({String command, Map<String, dynamic> args})>[];
  Future<dynamic> Function(String id)? home;
  Future<dynamic> Function(String command, String resource, String tag)?
  content;

  int count(String command, [String? resource]) => calls
      .where(
        (call) =>
            call.command == command &&
            (resource == null ||
                call.args['category_id'] == resource ||
                call.args['rank_id'] == resource),
      )
      .length;

  Future<dynamic> call(String command, Map<String, dynamic>? args) async {
    calls.add((command: command, args: Map.of(args ?? {})));
    switch (command) {
      case 'list_providers':
        return [
          for (final id in [_target, _other])
            {
              'id': id,
              'name': id,
              'kind': 'tvbox',
              'enabled': id == _target ? enabled : true,
              'health_config_managed': managed,
              'health_config_tag': managed ? tag : null,
              'capabilities': {'vod': true},
            },
        ];
      case 'source_catalog_get':
        return {'origins': <Object>[], 'groups': <Object>[]};
      case 'source_discovery_status':
        return <String, Object?>{};
      case 'list_all_progress':
        return <Object>[];
      case 'repair_library_covers':
        return 0;
      case 'get_provider_home':
        final id = args!['provider'] as String;
        final override = home;
        if (override != null) return override(id);
        return _reply(
          id,
          managed ? tag : null,
          data: [
            ProviderGroup(
              provider: id,
              providerName: id,
              sections: [
                for (final name in ['good', 'bad', 'empty'])
                  Section(
                    id: name,
                    title: name,
                    source: SectionSource(type: 'category', categoryId: name),
                  ),
                Section(
                  id: 'rank',
                  title: 'rank',
                  source: const SectionSource(type: 'rank', rankId: 'rank'),
                ),
              ],
            ).toJson(),
          ],
        );
      case 'get_list':
      case 'get_rank':
        final id = args!['provider'] as String;
        final resource = (args['category_id'] ?? args['rank_id']) as String;
        if (id == _target && content != null) {
          return content!(command, resource, tag);
        }
        if (id == _target && (resource == 'bad' || resource == 'rank')) {
          return _reply(id, managed ? tag : null, failure: 503);
        }
        return _reply(
          id,
          managed ? tag : null,
          data: {
            'items': [
              if (resource == 'good') {'id': '$id:good', 'title': '已有正常内容'},
            ],
            'page': 1,
          },
        );
      case 'get_detail':
        return _reply(
          args!['provider'] as String,
          managed ? tag : null,
          failure: 404,
        );
      default:
        throw StateError('Unexpected native command: $command');
    }
  }
}

class _Harness extends StatefulWidget {
  const _Harness({super.key, required this.backend, required this.homeKey});
  final _Backend backend;
  final GlobalKey<HomePageState> homeKey;
  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  bool showSources = false;
  void sources() => setState(() => showSources = true);
  @override
  Widget build(BuildContext context) => IndexedStack(
    index: showSources ? 1 : 0,
    children: [
      HomePage(key: widget.homeKey),
      SourceManagerPage(
        onSourcesChanged: () => widget.backend.notifications++,
        onRetryHomeFailures: (id) =>
            widget.homeKey.currentState!.retryFailedSectionsFromSourceCard(id),
        onImportTvbox: () async {},
        onPasteJs: () async {},
        onEditProvider: (_) async {},
        onConfigureProvider: (_) async {},
        onRemoveProvider: (_) async {},
      ),
    ],
  );
}

Future<void> _frames(WidgetTester tester) async {
  // Never wait for an intentionally pending request's animated progress to end.
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  late Directory scratch;
  late _Backend backend;
  late GlobalKey<HomePageState> homeKey;
  late GlobalKey<_HarnessState> harnessKey;
  var persistenceDrained = false;
  setUp(() async {
    persistenceDrained = false;
    // Root redirects TEMP/TMP to external artifacts before serial execution.
    scratch = await Directory.systemTemp.createTemp('source-home-retry-');
    DiskCache.debugResetForTest(scratch.path);
    await SourceHealthStore.instance.load();
    UiPrefs.debugResetForTest({UiPrefs.homeSourceKey: _target});
    HomeModeStore.resetForTest(HomeLayoutMode.classic);
    SourceDiscoveryService.current.value = null;
    homeListCache.clear();
    Device.overrideKind(DeviceKind.desktop);
    debugShelfLoadOverride = () async =>
        (<Favorite>[], <Favorite>[], <Progress>[]);
    debugShelfPreloadOverride = () async => null;
    backend = _Backend();
    homeKey = GlobalKey<HomePageState>();
    harnessKey = GlobalKey<_HarnessState>();
    SourinCore.debugCallAsyncTransport = backend.call;
  });
  tearDown(() async {
    HomeModeStore.resetForTest();
    for (final call in backend.calls.where(
      (call) => call.command == 'get_list' || call.command == 'get_rank',
    )) {
      // Check outside the transport callback: Home may catch its exceptions,
      // and Flutter's guarded expect cannot run inside an in-flight pump.
      expect(call.args['with_health_lease'], isTrue);
    }
    SourinCore.debugCallAsyncTransport = null;
    SourinCore.debugCancelPendingCalls();
    SourinApi.debugSetListFetchers();
    SourinApi.debugHomeFetcher = null;
    debugShelfLoadOverride = null;
    debugShelfPreloadOverride = null;
    WebHomeController.debugSetDataDir(null);
    DiskCache.debugResetForTest();
    UiPrefs.debugResetForTest();
    homeListCache.clear();
    Device.overrideKind(null);
    SourceDiscoveryService.current.value = null;
    expect(
      persistenceDrained,
      isTrue,
      reason:
          'Unfinished real disk writes preserve ${scratch.path} for diagnosis.',
    );
    if (persistenceDrained) await scratch.delete(recursive: true);
  });

  Future<void> mount(WidgetTester tester, {bool expectHomeSnapshot = true}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 1200);
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      WebHomeController.debugSetDataDir(scratch.path);
      await WebHomeController.instance.reload();
    });
    final theme = AppTheme.themeFor(Brightness.light);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (_, child) => AppThemeHost(data: theme, child: child!),
        home: Scaffold(
          body: _Harness(key: harnessKey, backend: backend, homeKey: homeKey),
        ),
      ),
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      // Real disk callbacks started inside FakeAsync still need frames. Drain
      // before binding.postTest closes that scheduler, without disabling I/O.
      var settled = false;
      Object? drainError;
      final snapshots = [
        'shelf-cache.json',
        if (expectHomeSnapshot) 'home-cache-$_target.json',
        'home-cache-$_other.json',
      ];
      unawaited(
        Future.wait<void>([
          SourceHealthStore.instance.flush(),
          for (final name in snapshots)
            SnapshotCacheWrites.run(
              name: name,
              snapshot: const {},
              convert: (data) async => data,
              // This queue fence never replaces the real persisted snapshot.
              write: (_) async => false,
            ),
        ]).then<void>(
          (_) => settled = true,
          onError: (Object error) {
            drainError = error;
            settled = true;
          },
        ),
      );
      final deadline = Stopwatch()..start();
      while (!settled && deadline.elapsed < const Duration(seconds: 10)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(
        settled,
        isTrue,
        reason: 'Real snapshot writes must finish within 10s.',
      );
      expect(drainError, isNull);
      await tester.runAsync(() async {
        for (final name in [SourceHealthStore.fileName, ...snapshots]) {
          final file = File('${scratch.path}/$name');
          if (name == 'home-cache-$_other.json' && !await file.exists())
            continue;
          expect(
            await file.exists(),
            isTrue,
            reason: 'Missing real snapshot $name',
          );
          final data = jsonDecode(await file.readAsString()) as Map;
          expect(data['v'], kDiskCacheVersion);
          expect(data.containsKey('data'), isTrue);
        }
        expect(
          await scratch
              .list(recursive: true)
              .where((file) => file.path.endsWith('.tmp'))
              .toList(),
          isEmpty,
        );
      });
      persistenceDrained = true;
    });
    await _frames(tester);
  }

  for (final fixture in [
    (
      error: 'AppGet 返回 HTTP 403 Forbidden',
      summary: '源请求返回 HTTP 403',
      status: 403,
    ),
    (
      error: 'AppGet 分类连接上游失败',
      summary: '本次网络请求未完成',
      status: null,
    ),
  ]) {
    testWidgets('AppGet home retry and source card report ${fixture.summary}', (
      tester,
    ) async {
      backend.home = (id) async => _reply(id, _tagA, networkError: fixture.error);
      await mount(tester, expectHomeSnapshot: false);
      final retry = find.text('重试').hitTestable();
      expect(retry, findsOneWidget);
      expect(find.text(fixture.summary), findsOneWidget);
      expect(find.text('暂无内容'), findsNothing);
      expect(backend.count('get_provider_home'), 1);

      await tester.tap(retry);
      await _frames(tester);
      expect(backend.count('get_provider_home'), 2);
      expect(find.text(fixture.summary), findsOneWidget);
      expect(retry, findsOneWidget);

      harnessKey.currentState!.sources();
      await _frames(tester);
      final row = find.byKey(const ValueKey('source-last-request-$_target'));
      expect(row, findsOneWidget);
      expect(
        find.descendant(of: row, matching: find.textContaining(fixture.summary)),
        findsOneWidget,
      );
      final failure = SourceHealthStore.instance.snapshot(_target).latestFailure;
      expect(failure?.operation, SourceOperation.home);
      expect(failure?.failure?.kind, 'network');
      expect(failure?.failure?.httpStatus, fixture.status);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'source card shows the latest home failure without another content request',
    (tester) async {
      final requestedProviders = <String>[];
      backend.home = (id) async {
        requestedProviders.add(id);
        return _reply(id, _tagA, networkError: requestedProviders.length == 1
            ? 'HTTP 502 Bad Gateway'
            : 'AppGet 分类连接上游失败');
      };
      await mount(tester, expectHomeSnapshot: false);
      expect(find.text('源请求返回 HTTP 502'), findsOneWidget);
      await tester.tap(find.text('重试').hitTestable());
      await _frames(tester);
      expect(find.text('本次网络请求未完成'), findsOneWidget);
      expect(find.textContaining('HTTP 502'), findsNothing);

      harnessKey.currentState!.sources();
      await _frames(tester);
      final targetRow = find.byKey(const ValueKey('source-last-request-$_target'));
      expect(find.descendant(of: targetRow, matching: find.textContaining('本次网络请求未完成')),
          findsOneWidget);
      expect(find.textContaining('HTTP 502'), findsNothing);
      expect(requestedProviders, [_target, _target]);
      expect(backend.count('get_list') + backend.count('get_rank'), 0);
      expect(SourceHealthStore.instance.snapshot(_other).latestFailure, isNull);
    },
  );

  testWidgets(
    'source card retries retained list and rank; empty success keeps detail failure',
    (tester) async {
      await mount(tester);
      expect(find.text('已有正常内容'), findsOneWidget);
      await expectLater(
        SourinApi.getDetail(_target, 'detail'),
        throwsA(isA<SourinCoreException>()),
      );
      final homeCalls = backend.count('get_provider_home');
      final goodCalls = backend.count('get_list', 'good');
      final emptyCalls = backend.count('get_list', 'empty');
      final badCalls = backend.count('get_list', 'bad');
      final rankCalls = backend.count('get_rank', 'rank');
      final held = Completer<dynamic>();
      backend.content = (_, resource, tag) => resource == 'bad'
          ? held.future
          : Future.value(_reply(_target, tag, data: {'items': <Object>[]}));
      harnessKey.currentState!.sources();
      await _frames(tester);
      final more = find.byKey(const ValueKey('source-more-$_target'));
      expect(more, findsOneWidget);
      try {
        await tester.tap(more);
        await _frames(tester);
        final action = find.text('重试首页失败项');
        expect(action, findsOneWidget);
        await tester.tap(action);
        await _frames(tester);
        expect(backend.count('get_list', 'bad'), badCalls + 1);
        await tester.tap(more);
        await _frames(tester);
        expect(find.text('正在重试首页失败项…'), findsOneWidget);
        await tester.tapAt(const Offset(4, 4));
        await _frames(tester);
        final duplicate = await homeKey.currentState!
            .retryFailedSectionsFromSourceCard(_target);
        expect(duplicate.status, HomeFailureRetryStatus.busy);
        expect(backend.count('get_list', 'bad'), badCalls + 1);
      } finally {
        held.complete(_reply(_target, _tagA, data: {'items': <Object>[]}));
        await _frames(tester);
      }
      expect(backend.count('get_rank', 'rank'), rankCalls + 1);
      expect(backend.count('get_list', 'good'), goodCalls);
      expect(backend.count('get_list', 'empty'), emptyCalls);
      expect(backend.count('get_provider_home'), homeCalls);
      expect(backend.notifications, 0);
      expect(UiPrefs.homeSource, _target);
      expect(find.textContaining('2 个请求成功，0 个仍失败'), findsOneWidget);
      final health = SourceHealthStore.instance.snapshot(_target);
      expect(health.failures.map((row) => row.operation), [
        SourceOperation.detail,
      ]);
      expect(
        health.requests
            .where(
              (row) =>
                  row.operation == SourceOperation.list ||
                  row.operation == SourceOperation.rank,
            )
            .every((row) => row.succeeded),
        isTrue,
      );
      final before = backend.count('get_list') + backend.count('get_rank');
      final none = await homeKey.currentState!
          .retryFailedSectionsFromSourceCard(_target);
      expect(none.status, HomeFailureRetryStatus.unavailable);
      expect(backend.count('get_list') + backend.count('get_rank'), before);
      await SourinApi.listProviders();
      await _frames(tester);
      expect(
        find.textContaining('2 个请求成功，0 个仍失败'),
        findsOneWidget,
        reason: 'An unchanged configuration preserves its result.',
      );
      backend.tag = _tagB;
      await SourinApi.listProviders();
      await _frames(tester);
      expect(
        find.textContaining('2 个请求成功，0 个仍失败'),
        findsNothing,
        reason: 'A health notification must hide an old configuration result without reloading the page.',
      );
      backend.tag = _tagA;
      await SourinApi.listProviders();
      await _frames(tester);
      expect(
        find.textContaining('2 个请求成功，0 个仍失败'),
        findsNothing,
        reason: 'A to B to A must not revive a previous completion.',
      );
      expect(tester.takeException(), isNull);
    },
  );

  for (final mode in [
    'config',
    'disabled',
    'wrong-lease',
    'source',
    'dispose',
  ]) {
    testWidgets('source card rejects stale $mode completion', (tester) async {
      await mount(tester);
      final held = Completer<dynamic>();
      backend.content = (_, __, ___) => held.future;
      final state = homeKey.currentState!;
      final pending = state.retryFailedSectionsFromSourceCard(_target);
      try {
        await _frames(tester);
        expect(backend.count('get_list', 'bad'), 2);
        if (mode == 'config') {
          backend.tag = _tagB;
          await SourinApi.listProviders();
          backend.tag = _tagA;
          await SourinApi.listProviders();
        } else if (mode == 'disabled') {
          backend.enabled = false;
          await SourinApi.listProviders();
        } else if (mode == 'source') {
          state.debugSwitchSource(_other);
          await _frames(tester);
        } else if (mode == 'dispose') {
          await tester.pumpWidget(const SizedBox.shrink());
        }
        held.complete(
          _reply(
            _target,
            mode == 'wrong-lease' ? _tagB : _tagA,
            data: {
              'items': [
                {'id': '$_target:late', 'title': '过期回包'},
              ],
            },
          ),
        );
        final result = await pending;
        await _frames(tester);
        expect(result.status, HomeFailureRetryStatus.stale);
        expect(result.succeeded, 0);
        expect(result.failed, 0);
        expect(backend.count('get_rank', 'rank'), mode == 'source' ? 2 : 1);
        expect(find.text('过期回包'), findsNothing);
        expect(backend.notifications, 0);
        expect(tester.takeException(), isNull);
      } finally {
        if (!held.isCompleted) {
          held.complete(_reply(_target, _tagA, data: {'items': <Object>[]}));
        }
        await pending;
        await _frames(tester);
      }
    });
  }

  testWidgets(
    'a repeated leased failure remains retryable until real empty success',
    (tester) async {
      await mount(tester);
      backend.content = (_, __, tag) async =>
          _reply(_target, tag, failure: 503);
      final state = homeKey.currentState!;
      final failed = await state.retryFailedSectionsFromSourceCard(_target);
      await _frames(tester);
      expect(failed.status, HomeFailureRetryStatus.completed);
      expect(failed.attempted, 2);
      expect(failed.succeeded, 0);
      expect(failed.failed, 2);
      expect(find.textContaining('HTTP 503'), findsOneWidget);
      backend.content = (_, __, tag) async =>
          _reply(_target, tag, data: {'items': <Object>[]});
      final recovered = await state.retryFailedSectionsFromSourceCard(_target);
      await _frames(tester);
      expect(recovered.status, HomeFailureRetryStatus.completed);
      expect(recovered.attempted, 2);
      expect(recovered.succeeded, 2);
      expect(recovered.failed, 0);
      expect(backend.count('get_list', 'bad'), 3);
      expect(backend.count('get_rank', 'rank'), 3);
      expect(backend.count('get_list', 'good'), 1);
      expect(find.textContaining('HTTP 503'), findsNothing);
      expect(backend.notifications, 0);
      expect(tester.takeException(), isNull);
    },
  );

  for (final invalidate in [false, true]) {
    testWidgets('observed null lease retry respects invalidation=$invalidate', (
      tester,
    ) async {
      backend.managed = false;
      await mount(tester);
      final held = Completer<dynamic>();
      backend.content = (_, resource, __) => resource == 'bad'
          ? held.future
          : Future.value(_reply(_target, null, data: {'items': <Object>[]}));
      final pending = homeKey.currentState!.retryFailedSectionsFromSourceCard(
        _target,
      );
      try {
        await _frames(tester);
        expect(backend.count('get_list', 'bad'), 2);
        if (invalidate) {
          SourceHealthStore.instance.invalidateProvider(_target);
          await SourinApi.listProviders();
        }
        held.complete(_reply(_target, null, data: {'items': <Object>[]}));
        final result = await pending;
        await _frames(tester);
        expect(
          result.status,
          invalidate
              ? HomeFailureRetryStatus.stale
              : HomeFailureRetryStatus.completed,
        );
        expect(result.succeeded, invalidate ? 0 : 2);
        expect(result.failed, 0);
        expect(backend.count('get_rank', 'rank'), invalidate ? 1 : 2);
        expect(backend.count('get_list', 'good'), 1);
        expect(backend.notifications, 0);
        expect(tester.takeException(), isNull);
      } finally {
        if (!held.isCompleted)
          held.complete(_reply(_target, null, data: {'items': <Object>[]}));
        await pending;
        await _frames(tester);
      }
    });
  }

  for (final managed in [false, true]) {
    testWidgets('no native lease is not retryable for managed=$managed', (
      tester,
    ) async {
      backend.managed = managed;
      backend.content = (_, __, ___) async =>
          throw SourinCoreException('HTTP 503 before native reply', 'network');
      await mount(tester);
      final before = backend.count('get_list') + backend.count('get_rank');
      final result = await homeKey.currentState!
          .retryFailedSectionsFromSourceCard(_target);
      expect(result.status, HomeFailureRetryStatus.unavailable);
      expect(backend.count('get_list') + backend.count('get_rank'), before);
    });
  }
}

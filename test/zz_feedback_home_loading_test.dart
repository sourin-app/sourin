import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide Page;
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/home_mode.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/home_page.dart';
import 'package:sourin_spike/ui/webhome/webhome_store.dart';
import 'package:sourin_spike/ui/widgets/app_loading.dart';
import 'package:sourin_spike/ui/widgets/my_shelf.dart';
import 'package:sourin_spike/ui/widgets/poster_card.dart';

Future<void> frames(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> home(
  WidgetTester tester,
  Future<List<ProviderGroup>> Function() fetch, {
  FutureOr<List<Map<String, dynamic>>> Function()? providers,
  String initialSource = 'fixture',
}) async {
  UiPrefs.debugResetForTest({UiPrefs.homeSourceKey: initialSource});
  DiskCache.debugResetForTest();
  homeListCache.clear();
  Device.overrideKind(DeviceKind.desktop);
  SourceDiscoveryService.current.value = null;
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 1000);
  late Directory scratch;
  await tester.runAsync(() async {
    scratch = await Directory.systemTemp.createTemp('feedback-home-');
    WebHomeController.debugSetDataDir(scratch.path);
    await WebHomeController.instance.reload();
  });
  debugShelfLoadOverride = () async =>
      (<Favorite>[], <Favorite>[], <Progress>[]);
  debugShelfPreloadOverride = () async => null;
  SourinApi.debugHomeFetcher = fetch;
  SourinCore.debugCallAsyncTransport = (command, args) async {
    switch (command) {
      case 'list_providers':
        if (providers != null) return providers();
        return [
          {
            'id': 'fixture',
            'name': '测试源',
            'kind': 'tvbox',
            'enabled': true,
            'capabilities': {'vod': true},
          },
        ];
      case 'list_all_progress':
        return <dynamic>[];
      case 'repair_library_covers':
        return 0;
      case 'source_discovery_status':
        return {
          'proxyUrl': '',
          'automatic': false,
          'running': false,
          'lastError': '',
          'lastScan': 0,
          'candidates': [],
          'notices': [],
        };
      default:
        throw StateError('Unexpected fixture command: ' + command);
    }
  };
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    SourinCore.debugCallAsyncTransport = null;
    SourinApi.debugHomeFetcher = null;
    SourinApi.debugSetListFetchers();
    debugShelfLoadOverride = null;
    debugShelfPreloadOverride = null;
    homeListCache.clear();
    DiskCache.debugResetForTest();
    UiPrefs.debugResetForTest();
    Device.overrideKind(null);
    SourceDiscoveryService.current.value = null;
    WebHomeController.debugSetDataDir(null);
    tester.view.reset();
    await tester.runAsync(() => scratch.delete(recursive: true));
  });
  final theme = AppTheme.themeFor(Brightness.light);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: const Scaffold(body: HomePage()),
    ),
  );
  await frames(tester);
}

void main() {
  setUp(() => HomeModeStore.resetForTest(HomeLayoutMode.classic));
  tearDown(HomeModeStore.resetForTest);

  testWidgets(
    'initial local registry failure retries without a selected source',
    (tester) async {
      var reads = 0;
      var homeReads = 0;
      final retry = Completer<List<Map<String, dynamic>>>();
      await home(
        tester,
        () async {
          homeReads++;
          return const [
            ProviderGroup(provider: 'fixture', providerName: '恢复源'),
          ];
        },
        initialSource: '',
        providers: () {
          if (++reads == 1) {
            throw SourinCoreException('本机核心读取失败 private-detail', 'other');
          }
          return retry.future;
        },
      );
      expect(reads, 1);
      expect(homeReads, 0);
      expect(find.textContaining('private-detail'), findsNothing);
      await tester.tap(find.text('重试'));
      await tester.pump();
      expect(
        reads,
        2,
        reason: 'Registry retry cannot depend on a selected source.',
      );
      expect(find.text('正在重试'), findsOneWidget);
      await tester.tap(find.text('正在重试'));
      await tester.pump();
      expect(reads, 2);
      retry.complete([
        {
          'id': 'fixture',
          'name': '恢复源',
          'kind': 'http',
          'enabled': true,
          'capabilities': {'vod': true},
        },
      ]);
      await frames(tester);
      expect(homeReads, 1);
      expect(find.text('恢复源'), findsOneWidget);
      expect(find.text('重试'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('local registry error is not attributed to the current source', (
    tester,
  ) async {
    await home(
      tester,
      () async => throw StateError('No provider request should run'),
      providers: () => throw SourinCoreException('核心尚未启动', 'other'),
    );
    expect(find.text('内容源列表读取失败'), findsOneWidget);
    expect(find.text('当前源请求未完成'), findsNothing);
    expect(find.text('暂时无法读取本机的内容源列表，请重试。'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'refreshed source availability replaces previous request errors',
    (tester) async {
      var working = true;
      var listFails = false;
      var calls = 0;
      await home(
        tester,
        () async {
          calls++;
          throw SourinCoreException('HTTP 503', 'network');
        },
        providers: () {
          if (listFails) throw SourinCoreException('本机核心读取失败', 'other');
          return [
            {
              'id': 'fixture',
              'name': '测试源',
              'kind': 'http',
              'enabled': true,
              'working': working,
              'capabilities': {'vod': true},
            },
          ];
        },
      );
      expect(find.text('当前源请求未完成'), findsOneWidget);
      final state = tester.state<HomePageState>(find.byType(HomePage));
      working = false;
      await state.loadAll(force: true, reason: 'tab-switch');
      await frames(tester);
      expect(find.text('当前源请求未完成'), findsNothing);
      expect(find.text('已启用的首页内容源暂不可用'), findsOneWidget);
      listFails = true;
      await state.loadAll(force: true, reason: 'tab-switch');
      await frames(tester);
      expect(find.text('内容源列表读取失败'), findsOneWidget);
      expect(find.text('当前源请求未完成'), findsNothing);
      listFails = false;
      await state.loadAll(force: true, reason: 'tab-switch');
      await frames(tester);
      expect(find.text('当前源请求未完成'), findsNothing);
      expect(find.text('内容源列表读取失败'), findsNothing);
      expect(find.text('已启用的首页内容源暂不可用'), findsOneWidget);
      expect(calls, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'registry retry keeps cards and distinguishes later source failure',
    (tester) async {
      var registryFails = false;
      var sourceFails = false;
      var homeReads = 0;
      SourinApi.debugSetListFetchers(
        getList: (_, __, {int page = 1}) async => const Page(
          items: [MediaItem(id: 'fixture:kept', title: '已有内容')],
        ),
      );
      await home(
        tester,
        () async {
          homeReads++;
          if (sourceFails) throw SourinCoreException('HTTP 503', 'network');
          return const [
            ProviderGroup(
              provider: 'fixture',
              providerName: '测试源',
              sections: [
                Section(
                  id: 'recent',
                  title: '最近更新',
                  source: SectionSource(type: 'category', categoryId: 'recent'),
                ),
              ],
            ),
          ];
        },
        providers: () {
          if (registryFails) throw SourinCoreException('本机读取失败', 'other');
          return [
            {
              'id': 'fixture',
              'name': '测试源',
              'kind': 'http',
              'enabled': true,
              'capabilities': {'vod': true},
            },
          ];
        },
      );
      expect(find.text('已有内容'), findsOneWidget);
      registryFails = true;
      await tester.tap(
        find.byKey(const ValueKey('home-refresh-current-source')),
      );
      await frames(tester);
      expect(find.text('正在显示上次内容，内容源列表读取失败'), findsOneWidget);
      expect(find.text('已有内容'), findsOneWidget);
      expect(homeReads, 1);
      await tester.tap(find.text('重试'));
      await frames(tester);
      expect(find.text('正在显示上次内容，内容源列表读取失败'), findsOneWidget);
      expect(homeReads, 1);
      registryFails = false;
      sourceFails = true;
      await tester.tap(find.text('重试'));
      await frames(tester);
      expect(find.text('正在显示上次内容，内容源列表读取失败'), findsNothing);
      expect(find.text('正在显示上次缓存，本次刷新失败'), findsOneWidget);
      expect(find.textContaining('HTTP 503'), findsOneWidget);
      expect(find.text('已有内容'), findsOneWidget);
      sourceFails = false;
      await tester.tap(find.text('重试'));
      await frames(tester);
      expect(find.text('重试'), findsNothing);
      expect(find.text('已有内容'), findsOneWidget);
      expect(homeReads, 3);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('late registry failure cannot replace a newer successful page', (
    tester,
  ) async {
    var reads = 0;
    final oldRead = Completer<List<Map<String, dynamic>>>();
    await home(
      tester,
      () async => const [
        ProviderGroup(provider: 'fixture', providerName: '测试源'),
      ],
      providers: () {
        if (++reads == 1) return oldRead.future;
        return [
          {
            'id': 'fixture',
            'name': '测试源',
            'kind': 'http',
            'enabled': true,
            'capabilities': {'vod': true},
          },
        ];
      },
    );
    final state = tester.state<HomePageState>(find.byType(HomePage));
    await state.loadAll(force: true, reason: 'providers-changed');
    await frames(tester);
    expect(find.text('「测试源」暂时没有内容'), findsOneWidget);
    oldRead.completeError(SourinCoreException('旧本机读取失败', 'other'));
    await frames(tester);
    expect(find.text('「测试源」暂时没有内容'), findsOneWidget);
    expect(find.text('内容源列表读取失败'), findsNothing);
    expect(find.text('重试'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'home distinguishes declared unavailable, unsupported, and disabled sources',
    (tester) async {
      var working = false;
      var enabled = true;
      var vod = true;
      var calls = 0;
      await home(
        tester,
        () async {
          calls++;
          return [
            const ProviderGroup(
              provider: 'fixture',
              providerName: '测试源',
              sections: [],
            ),
          ];
        },
        providers: () => [
          {
            'id': 'fixture',
            'name': '测试源',
            'kind': 'http',
            'enabled': enabled,
            'working': working,
            'broken_reason': 'private upstream diagnostic',
            'capabilities': {'vod': vod, 'live': true},
          },
        ],
      );
      expect(find.text('已启用的首页内容源暂不可用'), findsOneWidget);
      expect(find.text('源已声明不可用，可在设置中查看原因或更新配置'), findsOneWidget);
      expect(find.textContaining('在设置里启用或导入'), findsNothing);
      expect(find.textContaining('private upstream'), findsNothing);
      expect(calls, 0);
      final state = tester.state<HomePageState>(find.byType(HomePage));
      working = true;
      await state.loadAll(force: true, reason: 'providers-changed');
      await frames(tester);
      expect(find.text('「测试源」暂时没有内容'), findsOneWidget);
      expect(find.text('已启用的首页内容源暂不可用'), findsNothing);
      expect(calls, 1);
      vod = false;
      await state.loadAll(force: true, reason: 'providers-changed');
      await frames(tester);
      expect(find.text('已启用的源不提供首页内容'), findsOneWidget);
      expect(find.text('在设置中启用支持首页内容的源'), findsOneWidget);
      expect(calls, 1);
      enabled = false;
      await state.loadAll(force: true, reason: 'providers-changed');
      await frames(tester);
      expect(find.text('在设置里启用或导入一个内容源即可开始'), findsOneWidget);
      expect(find.text('已启用的源不提供首页内容'), findsNothing);
      expect(calls, 1);
    },
  );

  testWidgets(
    'a successful empty provider group shows the source empty explanation',
    (tester) async {
      await home(
        tester,
        () async => [
          const ProviderGroup(
            provider: 'fixture',
            providerName: '测试源',
            sections: [],
          ),
        ],
      );
      expect(find.text('「测试源」暂时没有内容'), findsOneWidget);
      expect(find.textContaining('点击刷新重试'), findsOneWidget);
      expect(find.text('当前源请求未完成'), findsNothing);
      expect(find.byType(PosterCard), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'refresh failure after a successful empty group does not claim cached content',
    (tester) async {
      var calls = 0;
      await home(tester, () async {
        if (++calls > 1) {
          throw SourinCoreException('分类列表格式错误', 'parse');
        }
        return [
          const ProviderGroup(
            provider: 'fixture',
            providerName: '测试源',
            sections: [],
          ),
        ];
      });
      await tester.tap(
        find.byKey(const ValueKey('home-refresh-current-source')),
      );
      await frames(tester);
      expect(find.text('当前源请求未完成'), findsOneWidget);
      expect(find.text('源返回的数据格式无法解析，可重试或更新源配置'), findsOneWidget);
      expect(find.text('正在显示上次缓存，本次刷新失败'), findsNothing);
      expect(find.textContaining('暂时没有内容'), findsNothing);
      expect(find.text('重试').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'cold content shows one central loading indicator and keeps refresh visible',
    (tester) async {
      final pending = Completer<List<ProviderGroup>>();
      await home(tester, () => pending.future);
      expect(find.byType(AppLoading), findsOneWidget);
      expect(find.byType(PosterCard), findsNothing);
      expect(
        find.byKey(const ValueKey('home-refresh-current-source')).hitTestable(),
        findsOneWidget,
      );
      pending.complete([]);
      await frames(tester);
      expect(find.byType(AppLoading), findsNothing);
      expect(find.textContaining('点击刷新重试'), findsOneWidget);
      expect(find.textContaining('下拉刷新'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'desktop refresh invokes the real force path once while pending',
    (tester) async {
      final pending = Completer<List<ProviderGroup>>();
      var calls = 0;
      await home(
        tester,
        () => ++calls == 1 ? Future.value([]) : pending.future,
      );
      expect(calls, 1);
      final refresh = find.byKey(const ValueKey('home-refresh-current-source'));
      await tester.tap(refresh);
      await tester.pump();
      expect(calls, 2);
      await tester.tap(refresh, warnIfMissed: false);
      await tester.pump();
      expect(calls, 2);
      pending.complete([]);
      await frames(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'business request failure is actionable content, not a successful empty catalog',
    (tester) async {
      await home(
        tester,
        () async =>
            throw SourinCoreException('上游返回 code=100002；未取得可用结果', 'other'),
      );
      expect(find.text('当前源请求未完成'), findsOneWidget);
      expect(find.textContaining('100002'), findsOneWidget);
      expect(find.textContaining('暂时没有内容'), findsNothing);
      expect(find.text('重试').hitTestable(), findsOneWidget);
      expect(find.byType(AppLoading), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}

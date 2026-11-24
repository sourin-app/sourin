import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide Page;
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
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
  Future<List<ProviderGroup>> Function() fetch,
) async {
  UiPrefs.debugResetForTest({UiPrefs.homeSourceKey: 'fixture'});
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
  testWidgets(
    'a successful empty provider group shows the source empty explanation',
    (tester) async {
      await home(tester, () async => [
        const ProviderGroup(
          provider: 'fixture',
          providerName: '测试源',
          sections: [],
        ),
      ]);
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
      await tester.tap(find.byKey(const ValueKey('home-refresh-current-source')));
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

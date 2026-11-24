import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/widgets/app_loading.dart';
import 'package:sourin_spike/ui/widgets/provider_name.dart';

// Controlled native transport; the real DetailPage init, failure, retry and
// SourceHealthStore paths run unchanged. This is not device or decoder evidence.
Future<void> mountDetail(WidgetTester tester,
    Future<dynamic> Function() detail, Brightness brightness) async {
  DiskCache.debugResetForTest();
  UiPrefs.debugResetForTest();
  resetProviderNameCache();
  SourinCore.debugCallAsyncTransport = (command, args) async {
    switch (command) {
      case 'get_detail':
        expect(args, {'provider': 'failure-fixture', 'id': 'work',
            'with_health_lease': true});
        return detail();
      case 'get_progress':
        return null;
      case 'list_favorites':
        return <dynamic>[];
      case 'list_providers':
        return [
          {'id': 'failure-fixture', 'name': 'Fixture', 'enabled': true,
           'kind': 'tvbox', 'capabilities': {'vod': true}},
        ];
      default:
        throw StateError('Unexpected native command: $command');
    }
  };
  tester.view.physicalSize = const Size(400, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    SourinCore.debugCallAsyncTransport = null;
    DiskCache.debugResetForTest();
    UiPrefs.debugResetForTest();
    resetProviderNameCache();
    tester.view.reset();
  });
  final theme = AppTheme.themeFor(brightness);
  await tester.pumpWidget(MaterialApp(
    theme: theme,
    builder: (_, child) => AppThemeHost(data: theme, child: child!),
    home: const Scaffold(body: DetailPage(
        provider: 'failure-fixture', id: 'work', embedded: true)),
  ));
  await tester.pumpAndSettle();
}

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('detail failure shows safe facts and a retry $brightness',
        (tester) async {
      var requests = 0;
      await mountDetail(tester, () async {
        requests++;
        throw SourinCoreException(
          'HTTP 444 at https://media.fixture.invalid/path?st=private-signature',
          'network');
      }, brightness);
      expect(requests, 1);
      expect(find.text('加载失败'), findsOneWidget);
      expect(find.text('源请求返回 HTTP 444'), findsOneWidget,
          reason: 'DETAIL_SAFE_FAILURE_REQUIRED: show protocol fact, not raw exception.');
      expect(find.textContaining('private-signature'), findsNothing);
      expect(find.textContaining('SourinCoreException'), findsNothing);
      expect(find.text('重试').hitTestable(), findsOneWidget);
      expect(SourceHealthStore.instance.snapshot('failure-fixture')
          .latestFailure?.failure?.httpStatus, 444);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('embedded detail retries once and replaces the old error with content',
      (tester) async {
    var requests = 0;
    final pending = Completer<dynamic>();
    await mountDetail(tester, () {
      requests++;
      if (requests == 1) {
        return Future.error(SourinCoreException(
            'network at https://media.fixture.invalid/path?st=private-signature',
            'network'));
      }
      return pending.future;
    }, Brightness.light);
    expect(requests, 1);
    final retry = find.text('重试').hitTestable();
    expect(retry, findsOneWidget,
        reason: 'DETAIL_RETRY_REQUIRED: embedded failures must be recoverable.');
    await tester.tap(retry);
    await tester.pump();
    expect(requests, 2);
    expect(find.byType(AppLoading), findsOneWidget);
    expect(find.text('加载失败'), findsNothing);
    expect(find.text('重试'), findsNothing);
    pending.complete({'id': 'work', 'title': 'Recovered work',
        'episodes': <dynamic>[], 'sources': <dynamic>[]});
    await tester.pumpAndSettle();
    expect(requests, 2);
    expect(find.text('Recovered work'), findsOneWidget);
    expect(find.text('加载失败'), findsNothing);
    expect(find.byType(AppLoading), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

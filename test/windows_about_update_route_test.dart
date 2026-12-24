import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/app_log.dart';
import 'package:sourin_spike/core/app_update/app_update_controller.dart';
import 'package:sourin_spike/core/app_update/app_version.dart';
import 'package:sourin_spike/core/clip_download.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/about_page.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';

import 'support/ui_shot.dart';
import 'support/zz_cr_upd_origin.dart';

// Keep the real About button, controller and Navigator transition. Only the
// update HTTP boundary is held; no installer or network request can run.
void main() {
  final controller = AppUpdateController.instance;
  late Completer<dynamic> check;
  late HttpOverrides? previousHttp;
  var metadata = <String, dynamic>{};
  var checks = 0;
  var downloads = 0;
  Completer<dynamic>? downloadGate;
  late Directory temporary;
  setUpAll(loadRealFonts);
  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('sourin_about_route_');
    ClipDownloader.debugSetDataDir(temporary.path);
    UiPrefs.debugResetForTest();
    controller.loadPrefs();
    controller.debugResetAvailable();
    controller.debugSetDownloadState(UpdateDownloadState.idle);
    AppVersion.debugSetForTest(
      const AppVersionInfo(version: '1.0.0', fromRelease: false),
    );
    AppLog.debugSetEnabled(false);
    checks = 0;
    downloads = 0;
    downloadGate = null;
    metadata = {'tag_name': 'v1.0.0', 'assets': <Object>[]};
    previousHttp = HttpOverrides.current;
    HttpOverrides.global = _Http(() => metadata);
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'global_proxy_open_download') {
        if (args!['url'] == 'http://127.0.0.1/asset') {
          downloads++;
          return downloadGate!.future;
        }
        expect(args['url'], endsWith('/releases/latest'));
        checks++;
        return check.future;
      }
      return switch (command) {
        'sync_status' => {'connected': false, 'backend': ''},
        'list_providers' => <Object>[],
        'list_proxy_configs' => <String, Object>{},
        'global_proxy_migration_choices' => <Object>[],
        'has_proxy_password' => {'has': false},
        'system_proxy_hint' => {'hint': null},
        _ => throw StateError('Unexpected About command: $command'),
      };
    };
  });
  tearDown(() async {
    SourinCore.debugCallAsyncTransport = null;
    HttpOverrides.global = previousHttp;
    AppVersion.debugSetForTest(null);
    ClipDownloader.debugSetDataDir(null);
    UiPrefs.debugResetForTest();
    AppLog.debugSetEnabled(true);
    await SourceHealthStore.instance.flush();
    await temporary.delete(recursive: true);
  });

  Future<GlobalKey<NavigatorState>> start(
    WidgetTester tester, {
    bool realAsync = false,
  }) async {
    // Create the gate inside the test's fake-async zone, like the real tap.
    check = Completer<dynamic>();
    await setShotViewport(tester, const Size(1200, 1000));
    final navigator = GlobalKey<NavigatorState>();
    final theme = AppTheme.themeFor(Brightness.light);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        theme: theme,
        builder: (_, child) => AppThemeHost(
          data: theme,
          child: ToastHost(child: child!),
        ),
        home: const Scaffold(body: Text('returned settings')),
      ),
    );
    navigator.currentState!.push<void>(
      PageRouteBuilder<void>(
        transitionDuration: const Duration(seconds: 1),
        reverseTransitionDuration: const Duration(seconds: 1),
        pageBuilder: (_, __, ___) => const AboutSettingsPage(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('检查更新'));
    if (realAsync) {
      await tester.runAsync(() async {
        check = Completer<dynamic>();
        await tester.tap(find.text('检查更新'));
        for (var i = 0; i < 100 && checks == 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
    } else {
      await tester.tap(find.text('检查更新'));
    }
    await tester.pump();
    expect(checks, 1);
    expect(controller.checking, isTrue);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 4));
    });
    return navigator;
  }

  for (final covering in [false, true]) {
    for (final outcome in ['failure', 'current', 'newer']) {
      testWidgets(
        'About $outcome completion after ${covering ? 'cover' : 'exit'} stays on destination page',
        (tester) async {
          final navigator = await start(tester);
          if (covering) {
            navigator.currentState!.push<void>(
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('proxy settings')),
              ),
            );
          } else {
            navigator.currentState!.pop();
          }
          await tester.pump(const Duration(milliseconds: 20));
          expect(
            find.byType(AboutSettingsPage, skipOffstage: false),
            findsOneWidget,
          );
          if (outcome == 'failure') {
            check.completeError(StateError('owned update failure'));
          } else {
            if (outcome == 'newer') metadata['tag_name'] = 'v999.0.198';
            check.complete({'url': 'http://127.0.0.1/metadata'});
          }
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          expect(controller.checking, isFalse);
          expect(find.textContaining('连不上更新服务'), findsNothing);
          expect(find.textContaining('当前已是最新版本'), findsNothing);
          expect(find.textContaining('发现新版本'), findsNothing);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 4));
        },
      );
    }
  }

  for (final leave in [false, true]) {
    testWidgets(
      'About download failure ${leave ? 'after exit stays silent' : 'on current page stays visible'}',
      (tester) async {
        final navigator = await start(tester, realAsync: true);
        metadata = {
          'tag_name': 'v999.0.198',
          'assets': [
            {
              'name': Platform.isMacOS
                  ? 'sourin-macos.dmg'
                  : 'Sourin-Setup-999.0.198.exe',
              'size': 1,
              'browser_download_url': 'http://127.0.0.1/asset',
              'digest': 'sha256:${'0' * 64}',
            },
          ],
        };
        await tester.runAsync(() async {
          check.complete({'url': 'http://127.0.0.1/metadata'});
          for (var i = 0; i < 100 && controller.checking; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });
        await tester.pumpAndSettle();
        expect(find.text('下载更新'), findsOneWidget);
        await tester.runAsync(() async {
          downloadGate = Completer<dynamic>();
          await tester.tap(find.text('下载更新'));
          for (var i = 0; i < 100 && downloads == 0; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });
        await tester.pumpAndSettle();
        expect(downloads, 1);
        expect(controller.download.active, isTrue);
        if (leave) navigator.currentState!.pop();
        await tester.pump(const Duration(milliseconds: 20));
        expect(
          find.byType(AboutSettingsPage, skipOffstage: false),
          findsOneWidget,
        );
        await tester.runAsync(() async {
          downloadGate!.completeError(StateError('owned download failure'));
          for (var i = 0; i < 100 && controller.download.active; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });
        await tester.pump();
        expect(controller.download.active, isFalse);
        expect(controller.download.error, '下载失败，请检查网络或下载方式设置');
        expect(
          find.text('下载失败，请检查网络或下载方式设置'),
          leave ? findsNothing : findsOneWidget,
        );
        expect(find.textContaining('owned download failure'), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
      },
    );
  }

  testWidgets(
    'current About check failure remains visible and original button retries',
    (tester) async {
      await start(tester);
      check.completeError(StateError('owned update failure'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('连不上更新服务，已改为稍后再试'), findsOneWidget);
      expect(find.textContaining('owned update failure'), findsNothing);
      check = Completer<dynamic>();
      await tester.tap(find.text('检查更新'));
      await tester.pump();
      expect(checks, 2);
      check.complete({'url': 'http://127.0.0.1/metadata'});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('当前已是最新版本 1.0.0'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 4));
    },
  );
}

class _Http extends HttpOverrides {
  _Http(this.metadata);
  final Map<String, dynamic> Function() metadata;
  @override
  HttpClient createHttpClient(SecurityContext? context) => _Client(metadata);
}

class _Client implements HttpClient {
  _Client(this.metadata);
  final Map<String, dynamic> Function() metadata;
  @override
  Duration? connectionTimeout;
  @override
  bool autoUncompress = false;
  @override
  set findProxy(String Function(Uri)? callback) {}
  @override
  void close({bool force = false}) {}
  @override
  Future<HttpClientRequest> getUrl(Uri uri) async =>
      _Request(_Response(utf8.encode(jsonEncode(metadata()))));
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected HTTP call: ${invocation.memberName}');
}

class _Request implements HttpClientRequest {
  _Request(this.response);
  final HttpClientResponse response;
  @override
  bool followRedirects = true;
  @override
  Future<HttpClientResponse> close() async => response;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected request call: ${invocation.memberName}');
}

class _Response extends Stream<List<int>> implements HttpClientResponse {
  _Response(this.body);
  final List<int> body;
  @override
  int get statusCode => HttpStatus.ok;
  @override
  HttpHeaders get headers => UpdateFixtureHeaders();
  @override
  int get contentLength => body.length;
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<List<int>>.value(body).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected response call: ${invocation.memberName}');
}

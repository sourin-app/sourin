import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/app_log.dart';
import 'package:sourin_spike/core/app_tray.dart';
import 'package:sourin_spike/core/app_update/app_update_controller.dart';
import 'package:sourin_spike/core/app_update/install.dart';
import 'package:sourin_spike/core/clip_download.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/app_update_bootstrap.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';

import 'support/ui_shot.dart';
import 'support/zz_cr_upd_origin.dart';

// Exercise the original startup hook, controller, dialog and ToastHost. Only
// the HTTP boundary is replaced. Package writes/deletion use an owned temp dir;
// every payload fails verification or download, so no installer can run.
final _packageName = Platform.isMacOS
    ? 'sourin-macos.dmg'
    : 'Sourin-Setup-999.0.178.exe';

void main() {
  late Directory temporary;
  late HttpOverrides? originalHttp;
  var failDownload = false;
  var failCheck = false;
  Completer<void>? downloadGate;
  late List<String> requests;
  final controller = AppUpdateController.instance;

  setUpAll(loadRealFonts);
  setUp(() async {
    temporary = await Directory.systemTemp.createTemp(
      'sourin_update_feedback_',
    );
    ClipDownloader.debugSetDataDir(temporary.path);
    UiPrefs.debugResetForTest();
    AppUpdateBootstrap.debugReset();
    AppUpdateController.debugSetDevModeForTest(false);
    controller.debugResetAvailable();
    controller.debugSetDownloadState(UpdateDownloadState.idle);
    failDownload = false;
    failCheck = false;
    downloadGate = null;
    requests = [];
    originalHttp = HttpOverrides.current;
    HttpOverrides.global = _UpdateHttp();
    AppLog.debugSetEnabled(false);
    SourinCore.debugCallAsyncTransport = (command, args) async {
      expect(command, 'global_proxy_open_download');
      final url = args!['url'] as String;
      requests.add(url);
      if (url.endsWith('/latest')) {
        if (failCheck) throw StateError('owned-check-detail');
        return {'url': 'http://127.0.0.1/metadata'};
      }
      expect(url, 'http://127.0.0.1/asset');
      await downloadGate?.future;
      if (failDownload) throw StateError('owned-download-detail');
      return {'url': url};
    };
  });
  tearDown(() async {
    SourinCore.debugCallAsyncTransport = null;
    HttpOverrides.global = originalHttp;
    ClipDownloader.debugSetDataDir(null);
    AppUpdateController.debugSetDevModeForTest(null);
    AppUpdateBootstrap.debugReset();
    UiPrefs.debugResetForTest();
    AppLog.debugSetEnabled(true);
    await temporary.delete(recursive: true);
  });

  Future<Future<void> Function()> start(WidgetTester tester) async {
    await setShotViewport(tester, const Size(1200, 900));
    final theme = AppTheme.themeFor(Brightness.light);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: AppTray.navigatorKey,
        theme: theme,
        builder: (_, child) => AppThemeHost(
          data: theme,
          child: ToastHost(child: child!),
        ),
        home: const Scaffold(body: Text('Windows home')),
      ),
    );
    late Future<void> task;
    await tester.runAsync(() async {
      task = AppUpdateBootstrap.run();
      await Future<void>.delayed(const Duration(milliseconds: 3150));
    });
    await tester.pumpAndSettle();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 4));
    });
    return () => task;
  }

  test(
    'Windows launch failure points to About instead of an incorrect folder',
    () async {
      final file = File('${temporary.path}/owned-inert-update.exe');
      const payload = 'Owned test data, not a Windows executable.';
      await file.writeAsString(payload);
      expect(await InstallLaunch.open(file), '没能自动打开安装包，请在「关于」页重试更新。');
      expect(await file.readAsString(), payload);
    },
    skip: !Platform.isWindows,
  );

  for (final networkFailure in [false, true]) {
    testWidgets(
      networkFailure
          ? 'startup download failure shows a short toast and expires'
          : 'startup digest mismatch shows the reason after closing the dialog',
      (tester) async {
        failDownload = networkFailure;
        final task = await start(tester);
        expect(find.text('下载更新'), findsOneWidget);
        await tester.tap(find.text('下载更新'));
        await tester.pumpAndSettle();
        await tester.runAsync(() => task().timeout(const Duration(seconds: 5)));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        final message = networkFailure
            ? '下载失败，请检查网络或下载方式设置'
            : '文件校验未通过，已删除，请重试';
        expect(controller.download.error, message);
        expect(find.text('下载更新'), findsNothing);
        expect(find.text(message), findsOneWidget);
        expect(find.textContaining('owned-download-detail'), findsNothing);
        expect(requests, hasLength(2));
        expect(
          File('${temporary.path}/updates/$_packageName')
              .existsSync(),
          isFalse,
        );
        // Bootstrap runs in runAsync so its file I/O and expiry timer use the
        // real clock; a fake-time pump alone cannot expire this toast.
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(seconds: 3)),
        );
        await tester.pump();
        expect(find.text(message), findsNothing);
        expect(find.text('Windows home'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('automatic check failure stays quiet before any user download', (
    tester,
  ) async {
    failCheck = true;
    final task = await start(tester);
    await tester.runAsync(task);
    expect(find.text('下载更新'), findsNothing);
    expect(find.textContaining('连不上更新服务'), findsNothing);
    expect(requests, hasLength(1));
    expect(controller.download.error, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('late download failure does not notify a replacement app shell', (
    tester,
  ) async {
    failDownload = true;
    downloadGate = Completer<void>();
    final task = await start(tester);
    await tester.tap(find.text('下载更新'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      for (var i = 0; i < 100 && requests.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    expect(requests, hasLength(2));
    expect(controller.download.active, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: AppTray.navigatorKey,
        builder: (_, child) => ToastHost(child: child!),
        home: const Scaffold(body: Text('replacement shell')),
      ),
    );
    downloadGate!.complete();
    await tester.runAsync(() => task().timeout(const Duration(seconds: 5)));
    await tester.pump();
    expect(controller.download.error, '下载失败，请检查网络或下载方式设置');
    expect(find.text('下载失败，请检查网络或下载方式设置'), findsNothing);
    expect(find.text('replacement shell'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

class _UpdateHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _Client();
}

class _Client implements HttpClient {
  @override
  Duration? connectionTimeout;
  @override
  bool autoUncompress = false;
  @override
  set findProxy(String Function(Uri)? callback) {}
  @override
  void close({bool force = false}) {}
  @override
  Future<HttpClientRequest> getUrl(Uri uri) async {
    final body = uri.path == '/metadata'
        ? jsonEncode({
            'tag_name': 'v999.0.178',
            'body': 'Windows update feedback',
            'assets': [
              {
                'name': _packageName,
                'size': 20,
                'browser_download_url': 'http://127.0.0.1/asset',
                'digest': 'sha256:${'0' * 64}',
              },
            ],
          })
        : 'Owned inert payload';
    return _Request(_Response(utf8.encode(body)));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected HTTP client call: ${invocation.memberName}');
}

class _Request implements HttpClientRequest {
  _Request(this.response);
  final HttpClientResponse response;
  @override
  bool followRedirects = true;
  @override
  Future<HttpClientResponse> close() async => response;
  @override
  dynamic noSuchMethod(Invocation invocation) => throw StateError(
    'Unexpected HTTP request call: ${invocation.memberName}',
  );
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
  dynamic noSuchMethod(Invocation invocation) => throw StateError(
    'Unexpected HTTP response call: ${invocation.memberName}',
  );
}

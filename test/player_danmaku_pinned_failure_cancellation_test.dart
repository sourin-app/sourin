@Tags(['native-media'])
library;

// Mounts the production PlayerPage, exercises its real selected comment fetch,
// and observes transport requests and the host's actual panel state. Native
// video initialization is acknowledged; opening media is disabled. These cases
// prove request cancellation, not live source playback or decoded pixels.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:sourin_spike/core/batch_bind.dart';
import 'package:sourin_spike/core/bili/bili_api.dart';
import 'package:sourin_spike/core/clip_download.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/danmaku_search_page.dart';
import 'package:sourin_spike/ui/media_session.dart';
import 'package:sourin_spike/ui/player/player_bottom_bar.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/tokens.dart';
import 'package:sourin_spike/ui/widgets/danmaku_info_panel.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

const _videoChannelName = 'com.alexmercerind/media_kit_video';
const _videoChannel = MethodChannel(_videoChannelName);
final _createdHandles = <String>[];
final _disposedHandles = <String>[];
final _pushedHandles = <String>{};

Future<void> _pushCreatedTextures() async {
  for (final handle in _createdHandles.toList()) {
    if (!_pushedHandles.add(handle)) continue;
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          _videoChannelName,
          _videoChannel.codec.encodeMethodCall(
            MethodCall('VideoOutput.Resize', <String, dynamic>{
              'handle': int.parse(handle),
              'rect': <String, dynamic>{
                'left': 0.0,
                'top': 0.0,
                'width': 0.0,
                'height': 0.0,
              },
              'id': 7,
            }),
          ),
          null,
        );
  }
}

Future<void> _waitFor(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 100; i++) {
    await tester.pump();
    if (ready()) return;
    await tester.runAsync(() async {
      await _pushCreatedTextures();
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
  }
  expect(ready(), isTrue, reason: 'The real production stage must finish');
}

class _PinnedFailureTransport implements DanmakuTransport {
  final calls = <String>[];
  final entered = Completer<void>();
  final pending = Completer<DanmakuHttpResponse>();
  bool recovered = false;
  int matchStatus = 200;

  void fail() {
    if (!pending.isCompleted) {
      pending.complete(const DanmakuHttpResponse(statusCode: 500, body: '{}'));
    }
  }

  @override
  Future<DanmakuHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    calls.add(uri.path);
    if (uri.path.endsWith('/version')) {
      return const DanmakuHttpResponse(
        statusCode: 200,
        body: '{"version":"fixture"}',
      );
    }
    if (uri.path == '/api/v2/comment/41') {
      if (recovered) {
        return const DanmakuHttpResponse(
          statusCode: 200,
          body:
              '{"comments":[{"cid":41,"p":"1,1,25,16777215",'
              '"m":"selected episode recovered"}]}',
        );
      }
      if (!entered.isCompleted) entered.complete();
      return pending.future;
    }
    if (uri.path.startsWith('/api/v2/comment/')) {
      return const DanmakuHttpResponse(
        statusCode: 200,
        body: '{"comments":[]}',
      );
    }
    return DanmakuHttpResponse(
      statusCode: matchStatus,
      body: jsonEncode({'isMatched': false, 'matches': [], 'animes': []}),
    );
  }

  @override
  void close() {}
}

class _NoSearchNetwork implements HttpClient {
  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('No external HTTP: ${invocation.memberName}');
}

class _PendingVideoSearch extends BiliApi {
  _PendingVideoSearch() : super(client: _NoSearchNetwork());
  final pending = Completer<List<BiliSearchItem>>();
  bool entered = false;

  @override
  Future<List<BiliSearchItem>> searchVideos(String keyword, {int page = 1}) {
    entered = true;
    return pending.future;
  }

  void release() {
    if (!pending.isCompleted) pending.complete(const []);
  }
}

Future<DanmakuSearchPage> _openSearch(WidgetTester tester) async {
  expect(debugPlayerForceBarsForShot(), isTrue);
  await tester.pump();
  final gear = find.descendant(
    of: find.byKey(PlayerBottomBar.danmakuSettingsKey),
    matching: find.byType(ui.TextButton),
  );
  tester.widget<ui.TextButton>(gear).onPressed!();
  await tester.pump();
  await tester.pump(Motion.fast);
  final details = find.descendant(
    of: find.byKey(PlayerBottomBar.danmakuQuickSearchKey),
    matching: find.byType(ui.TextButton),
  );
  tester.widget<ui.TextButton>(details).onPressed!();
  await tester.pump();
  return tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage));
}

void _bind(int id) => saveDanmakuBind(
  'fixture',
  'work',
  DanmakuBindStore(workTitle: 'Fixture', episodes: {0: id}, updatedAt: 1),
);

class _ConfigurationTransport implements DanmakuTransport {
  _ConfigurationTransport(this.gatedPath);
  final String gatedPath;
  final calls = <Uri>[];
  final entered = Completer<void>();
  final pending = Completer<DanmakuHttpResponse>();

  static DanmakuHttpResponse response(String path, {int id = 42}) {
    final Object data;
    if (path.endsWith('/version')) {
      data = {'version': 'fixture-$id'};
    } else if (path.endsWith('/match')) {
      data = {
        'isMatched': true,
        'matches': [
          {'episodeId': id, 'animeTitle': 'Fixture', 'episodeTitle': 'One'},
        ],
      };
    } else if (path.endsWith('/search/episodes')) {
      data = {
        'animes': [
          {
            'animeId': id,
            'animeTitle': 'Fixture',
            'episodes': [
              {'episodeId': id, 'episodeTitle': 'One'},
            ],
          },
        ],
      };
    } else {
      data = {
        'comments': [
          {'cid': id, 'p': '1,1,25,16777215', 'm': 'Comment $id'},
        ],
      };
    }
    return DanmakuHttpResponse(statusCode: 200, body: jsonEncode(data));
  }

  @override
  Future<DanmakuHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    calls.add(uri);
    if (uri.path.endsWith(gatedPath) && !entered.isCompleted) {
      entered.complete();
      return pending.future;
    }
    return response(uri.path);
  }

  @override
  void close() {} // A transport may still complete after close.
}

void _changeConnection(String change) {
  switch (change) {
    case 'endpoint':
      UiPrefs.setDanmakuEndpoint('http://127.0.0.1:38882');
    case 'token':
      UiPrefs.setDanmakuToken('fixture-token');
    case 'proxy':
      UiPrefs.setDanmakuProxy(mode: 'custom', url: 'http://127.0.0.1:38883');
    case 'ABA':
      UiPrefs.setDanmakuEndpoint('http://127.0.0.1:38882');
      UiPrefs.setDanmakuEndpoint('http://127.0.0.1:38881');
  }
}

Future<void> _mount(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 800);
  addTearDown(tester.view.reset);
  final theme = AppTheme.themeFor(Brightness.light);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: const PlayerPage(
        provider: 'fixture',
        id: 'work',
        title: 'Fixture',
        episodes: [Episode(id: 'ep1', title: 'Episode One')],
        episodeIndex: 0,
        episodeId: 'ep1',
        episodeTitle: 'Episode One',
      ),
    ),
  );
  addTearDown(() async {
    if (find.byType(PlayerPage).evaluate().isNotEmpty) await _finish(tester);
  });
  final native =
      tester.widget<Video>(find.byType(Video)).controller.player.platform
          as NativePlayer;
  await _waitFor(tester, () => native.videoControllerCompleter.isCompleted);
  await tester.pump();
}

Future<void> _finish(WidgetTester tester) async {
  final native =
      tester.widget<Video>(find.byType(Video)).controller.player.platform
          as NativePlayer;
  final handle = _createdHandles.single;
  await tester.pumpWidget(const SizedBox.shrink());
  await _waitFor(
    tester,
    () => native.disposed && _disposedHandles.contains(handle),
  );
  var unlocked = false;
  final disposalBarrier = NativePlayer.lock.synchronized(() async {
    unlocked = true;
  });
  await _waitFor(tester, () => unlocked);
  await disposalBarrier;
  await tester.pump(const Duration(seconds: 6));
  await tester.pump(const Duration(seconds: 1));
  expect(tester.takeException(), isNull);
}

Future<int> _completeLoad(WidgetTester tester, Future<int> load) async {
  int? result;
  load.then((value) => result = value);
  await _waitFor(tester, () => result != null);
  return load;
}

Future<({Future<int> load})> _startPinned(
  WidgetTester tester,
  _PinnedFailureTransport transport,
) async {
  _bind(41);
  final load = debugPlayerLoadDanmakuForProbe('OldRequest');
  addTearDown(() async {
    transport.fail();
    await _completeLoad(tester, load);
  });
  await _waitFor(tester, () => transport.entered.isCompleted);
  expect(transport.calls.where((path) => path.contains('/comment/')), [
    '/api/v2/comment/41',
  ]);
  return (load: load);
}

void main() {
  late Directory scratch;
  setUpAll(() {
    final dll = File('build/windows/x64/libmpv/libmpv-2.dll');
    expect(dll.existsSync(), isTrue);
    MediaKit.ensureInitialized(libmpv: dll.absolute.path);
  });
  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('pinned-fallback-test-');
    ClipDownloader.debugSetDataDir(scratch.path);
    _createdHandles.clear();
    _disposedHandles.clear();
    _pushedHandles.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_videoChannel, (call) async {
          if (call.method == 'VideoOutputManager.Create') {
            _createdHandles.add(call.arguments['handle'] as String);
          } else if (call.method == 'VideoOutputManager.Dispose') {
            _disposedHandles.add(call.arguments['handle'] as String);
          }
          return null;
        });
    UiPrefs.debugResetForTest();
    Device.overrideKind(DeviceKind.desktop);
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = true;
    SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'resolve_stream' || command == 'list_providers') {
        return <dynamic>[];
      }
      if (command == 'pan_cleanup_temp' ||
          command == 'end_yield_for_seek' ||
          command == 'save_progress') {
        return <String, dynamic>{};
      }
      throw SourinCoreException('No isolated fixture data', 'other');
    };
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_videoChannel, null);
    debugSetDanmakuTransportForTest(null);
    debugPlayerDanmakuLocalProbeTransportForTest = null;
    debugPlayerSkipOpenForProbe = false;
    Device.overrideKind(null);
    RemoteBridge.instance.stop();
    SourinApi.debugSkipMarkerFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
    UiPrefs.debugResetForTest();
    ClipDownloader.debugSetDataDir(null);
    await scratch.delete(recursive: true);
  });

  for (final change in ['endpoint', 'token', 'proxy', 'ABA']) {
    for (final status in [200, 503]) {
      testWidgets('connection $change rejects pending binding $status', (
        tester,
      ) async {
        UiPrefs.setDanmakuEndpoint('http://127.0.0.1:38881');
        final transport = _ConfigurationTransport('/comment/41');
        debugSetDanmakuTransportForTest(transport);
        debugPlayerDanmakuLocalProbeTransportForTest = transport;
        await _mount(tester);
        _bind(41);
        final load = debugPlayerLoadDanmakuForProbe('Old connection');
        try {
          await _waitFor(tester, () => transport.entered.isCompleted);
          _changeConnection(change);
          transport.pending.complete(
            status == 200
                ? _ConfigurationTransport.response('/comment/41', id: 41)
                : const DanmakuHttpResponse(statusCode: 503, body: '{}'),
          );
          await _completeLoad(tester, load);
          final state = debugPlayerDanmakuSettingsState()!;
          expect(
            debugPlayerDanmakuCount(),
            0,
            reason: 'Old connection data is obsolete',
          );
          expect(
            state.error,
            isNull,
            reason: 'Old failures cannot describe the new connection',
          );
          expect(state.loading, isFalse);
          expect(loadDanmakuBind('fixture', 'work')!.episodes, {0: 41});
          expect(
            await _completeLoad(
              tester,
              debugPlayerLoadDanmakuForProbe('Current connection'),
            ),
            1,
          );
          expect(
            debugPlayerDanmakuSettingsState()!.status,
            contains('Current connection'),
          );
        } finally {
          if (!transport.pending.isCompleted) {
            transport.pending.complete(
              const DanmakuHttpResponse(statusCode: 503, body: '{}'),
            );
          }
          await _completeLoad(tester, load);
          await _finish(tester);
        }
      });
    }
  }

  for (final status in [200, 503]) {
    testWidgets('connection ABA rejects pending search $status and retries', (
      tester,
    ) async {
      UiPrefs.setDanmakuEndpoint('http://127.0.0.1:38881');
      final transport = _ConfigurationTransport('/search/episodes');
      debugSetDanmakuTransportForTest(transport);
      debugPlayerDanmakuLocalProbeTransportForTest = transport;
      await _mount(tester);
      var completed = false;
      debugPlayerDanmakuSearchForProbe('Fixture Season 2')
          .then((_) => completed = true);
      try {
        await _waitFor(tester, () => transport.entered.isCompleted);
        _changeConnection('ABA');
        transport.pending.complete(
          status == 200
              ? _ConfigurationTransport.response('/search/episodes', id: 41)
              : const DanmakuHttpResponse(statusCode: 503, body: '{}'),
        );
        await _waitFor(tester, () => completed);
        final state = debugPlayerDanmakuSettingsState()!;
        expect(state.searchResults, isEmpty);
        expect(state.searchError, isNull);
        expect(state.searchLoading, isFalse);
        expect(state.searchStale, isTrue);
        expect(state.searchKeyword, 'Fixture Season 2');
        expect(
          transport.calls.where((uri) => uri.path.endsWith('/search/episodes')),
          hasLength(1),
        );
        completed = false;
        debugPlayerDanmakuSearchForProbe('Fixture Season 2')
            .then((_) => completed = true);
        await _waitFor(tester, () => completed);
        expect(
          debugPlayerDanmakuSettingsState()!.searchResults.single.episodeId,
          42,
        );
      } finally {
        if (!transport.pending.isCompleted) {
          transport.pending.complete(
            const DanmakuHttpResponse(statusCode: 503, body: '{}'),
          );
        }
        await _waitFor(tester, () => completed);
        await _finish(tester);
      }
    });
  }

  testWidgets('connection change stops old match before comment follow-up', (
    tester,
  ) async {
    UiPrefs.setDanmakuEndpoint('http://127.0.0.1:38881');
    final transport = _ConfigurationTransport('/match');
    debugSetDanmakuTransportForTest(transport);
    debugPlayerDanmakuLocalProbeTransportForTest = transport;
    await _mount(tester);
    final load = debugPlayerLoadDanmakuForProbe('Old match');
    try {
      await _waitFor(tester, () => transport.entered.isCompleted);
      _changeConnection('endpoint');
      transport.pending.complete(
        _ConfigurationTransport.response('/match', id: 41),
      );
      await _completeLoad(tester, load);
      expect(
        transport.calls.where((uri) => uri.path.contains('/comment/')),
        isEmpty,
      );
      expect(debugPlayerDanmakuCount(), 0);
    } finally {
      if (!transport.pending.isCompleted) {
        transport.pending.complete(
          const DanmakuHttpResponse(statusCode: 503, body: '{}'),
        );
      }
      await _completeLoad(tester, load);
      await _finish(tester);
    }
  });

  testWidgets('connection change discards pending probe cache', (tester) async {
    UiPrefs.setDanmakuEndpoint('http://127.0.0.1:38881');
    final transport = _ConfigurationTransport('/version');
    debugSetDanmakuTransportForTest(transport);
    debugPlayerDanmakuLocalProbeTransportForTest = transport;
    await _mount(tester);
    final old = debugPlayerLoadDanmakuForProbe('Old probe');
    try {
      await _waitFor(tester, () => transport.entered.isCompleted);
      _changeConnection('endpoint');
      transport.pending.complete(
        _ConfigurationTransport.response('/version', id: 41),
      );
      await _completeLoad(tester, old);
      expect(
        transport.calls.where((uri) => !uri.path.endsWith('/version')),
        isEmpty,
      );
      expect(
        await _completeLoad(
          tester,
          debugPlayerLoadDanmakuForProbe('New probe'),
        ),
        1,
      );
      expect(
        transport.calls.where(
          (uri) => uri.port == 38882 && uri.path.endsWith('/version'),
        ),
        hasLength(1),
      );
      expect(debugPlayerDanmakuSettingsState()!.sourceLine, contains('38882'));
    } finally {
      if (!transport.pending.isCompleted) {
        transport.pending.complete(
          const DanmakuHttpResponse(statusCode: 503, body: '{}'),
        );
      }
      await _completeLoad(tester, old);
      await _finish(tester);
    }
  });

  for (final scenario in ['completed failure', 'pending success', 'pending config']) {
    testWidgets('video search back preserves service ownership: $scenario', (
      tester,
    ) async {
      final transport = _PinnedFailureTransport();
      final videoSearch = _PendingVideoSearch();
      debugSetDanmakuTransportForTest(transport);
      debugPlayerDanmakuLocalProbeTransportForTest = transport;
      await _mount(tester);
      debugPlayerSetBiliApiForProbe(videoSearch);
      _bind(41);
      final load = debugPlayerLoadDanmakuForProbe('Service request');
      try {
        await _waitFor(tester, () => transport.entered.isCompleted);
        if (scenario == 'completed failure') {
          transport.fail();
          expect(await _completeLoad(tester, load), -1);
        }
        final search = await _openSearch(tester);
        search.onBiliSearch('Fixture');
        await tester.pump();
        expect(videoSearch.entered, isTrue);
        expect(
          tester.widget<DanmakuSearchPage>(find.byType(DanmakuSearchPage))
              .biliState.loading,
          isTrue,
        );
        search.onBack!();
        await tester.pump();
        if (scenario == 'pending success') {
          transport.pending.complete(_ConfigurationTransport.response('/comment/41'));
          expect(await _completeLoad(tester, load), 1);
          expect(debugPlayerDanmakuCount(), 1);
          expect(debugPlayerDanmakuSettingsState()!.loading, isFalse);
        } else {
          UiPrefs.setDanmakuEndpoint('http://127.0.0.1:38882');
          expect(debugPlayerDanmakuSettingsState()!.error, isNull);
          expect(debugPlayerDanmakuSettingsState()!.loading, isFalse);
          expect(debugPlayerDanmakuSettingsState()!.status, contains('配置已更新'));
          transport.fail();
          await _completeLoad(tester, load);
          expect(debugPlayerDanmakuSettingsState()!.error, isNull);
        }
      } finally {
        videoSearch.release();
        transport.fail();
        await _completeLoad(tester, load);
        await tester.pump();
        await _finish(tester);
      }
    });
  }

  testWidgets('connection change clears a completed service failure', (
    tester,
  ) async {
    final transport = _PinnedFailureTransport();
    debugSetDanmakuTransportForTest(transport);
    debugPlayerDanmakuLocalProbeTransportForTest = transport;
    await _mount(tester);
    _bind(41);
    final load = debugPlayerLoadDanmakuForProbe('Failed old service');
    try {
      await _waitFor(tester, () => transport.entered.isCompleted);
      transport.fail();
      expect(await _completeLoad(tester, load), -1);
      expect(debugPlayerDanmakuSettingsState()!.error, isNotNull);
      UiPrefs.setDanmakuEndpoint('http://127.0.0.1:38882');
      expect(debugPlayerDanmakuSettingsState()!.error, isNull);
      expect(debugPlayerDanmakuSettingsState()!.status, contains('配置已更新'));
      expect(debugPlayerDanmakuInfoForTest()!.error, isNull);
    } finally {
      transport.fail();
      await _completeLoad(tester, load);
      await _finish(tester);
    }
  });

  testWidgets('connection change preserves completed comments and session', (
    tester,
  ) async {
    final transport = _PinnedFailureTransport()..recovered = true;
    debugSetDanmakuTransportForTest(transport);
    debugPlayerDanmakuLocalProbeTransportForTest = transport;
    await _mount(tester);
    _bind(41);
    expect(
      await _completeLoad(
        tester,
        debugPlayerLoadDanmakuForProbe('Loaded service'),
      ),
      1,
    );
    final session = debugPlayerSessionGenForProbe();
    final calls = List<String>.of(transport.calls);
    UiPrefs.setDanmakuEndpoint('http://127.0.0.1:38882');
    expect(debugPlayerDanmakuCount(), 1);
    expect(debugPlayerSessionGenForProbe(), session);
    expect(transport.calls, calls);
    expect(
      debugPlayerDanmakuSettingsState()!.status,
      contains('Loaded service'),
    );
    await _finish(tester);
  });

  for (final change in ['same saved value', 'appearance']) {
    testWidgets('connection keeps a request after $change change', (
      tester,
    ) async {
      UiPrefs.setDanmakuEndpoint('http://127.0.0.1:38881');
      final transport = _ConfigurationTransport('/comment/41');
      debugSetDanmakuTransportForTest(transport);
      debugPlayerDanmakuLocalProbeTransportForTest = transport;
      await _mount(tester);
      _bind(41);
      final load = debugPlayerLoadDanmakuForProbe('Retained request');
      try {
        await _waitFor(tester, () => transport.entered.isCompleted);
        if (change == 'same saved value') {
          UiPrefs.setDanmakuEndpoint('  http://127.0.0.1:38881  ');
        } else {
          UiPrefs.set('dsh.theme', 'dark');
        }
        transport.pending.complete(
          _ConfigurationTransport.response('/comment/41'),
        );
        expect(await _completeLoad(tester, load), 1);
        expect(
          debugPlayerDanmakuSettingsState()!.status,
          contains('Retained request'),
        );
      } finally {
        if (!transport.pending.isCompleted) {
          transport.pending.complete(
            const DanmakuHttpResponse(statusCode: 503, body: '{}'),
          );
        }
        await _completeLoad(tester, load);
        await _finish(tester);
      }
    });
  }

  for (final cancellation in ['new request', 'disabled', 'unmounted']) {
    testWidgets('$cancellation: late pinned failure sends no old fallback', (
      tester,
    ) async {
      final transport = _PinnedFailureTransport();
      debugSetDanmakuTransportForTest(transport);
      debugPlayerDanmakuLocalProbeTransportForTest = transport;
      await _mount(tester);
      final old = (await _startPinned(tester, transport)).load;
      if (cancellation == 'new request') {
        _bind(42);
        expect(
          await _completeLoad(
            tester,
            debugPlayerLoadDanmakuForProbe('CurrentRequest'),
          ),
          0,
        );
        expect(debugPlayerDanmakuStatus(), contains('CurrentRequest'));
      } else if (cancellation == 'disabled') {
        expect(await debugPlayerToggleDanmakuForProbe(), isFalse);
      } else {
        await _finish(tester);
      }
      final before = List<String>.of(transport.calls);
      transport.fail();
      await _completeLoad(tester, old);
      expect(
        transport.calls,
        before,
        reason: 'Canceled work must stop before starting match/search I/O',
      );
      if (cancellation == 'new request') {
        expect(debugPlayerDanmakuStatus(), contains('CurrentRequest'));
        expect(debugPlayerDanmakuSettingsState()!.error, isNull);
      } else if (cancellation == 'disabled') {
        expect(debugPlayerDanmakuSettingsState()!.enabled, isFalse);
      }
      if (find.byType(PlayerPage).evaluate().isNotEmpty) await _finish(tester);
    });
  }

  testWidgets(
    'a current selected failure keeps its error and retries the selected episode',
    (tester) async {
      final transport = _PinnedFailureTransport();
      debugSetDanmakuTransportForTest(transport);
      debugPlayerDanmakuLocalProbeTransportForTest = transport;
      await _mount(tester);
      final current = (await _startPinned(tester, transport)).load;
      transport.fail();
      expect(await _completeLoad(tester, current), -1);
      expect(transport.calls.where((path) => path.endsWith('/match')), isEmpty);
      expect(
        transport.calls.any((path) => path.contains('/search/episodes')),
        isFalse,
      );
      final failed = debugPlayerDanmakuSettingsState()!;
      expect(failed.error?.statusCode, 500);
      expect(failed.loading, isFalse);
      expect(loadDanmakuBind('fixture', 'work')!.episodes, {0: 41});
      transport.recovered = true;
      expect(
        await _completeLoad(
          tester,
          debugPlayerLoadDanmakuForProbe('RetrySelectedEpisode'),
        ),
        1,
      );
      expect(transport.calls.where((path) => path.contains('/comment/')), [
        '/api/v2/comment/41',
        '/api/v2/comment/41',
      ]);
      expect(debugPlayerDanmakuSettingsState()!.loading, isFalse);
      expect(debugPlayerDanmakuSettingsState()!.error, isNull);
      expect(
        debugPlayerDanmakuSettingsState()!.status,
        contains('RetrySelectedEpisode'),
      );
      await _finish(tester);
    },
  );

  testWidgets('selected success completes the live settings state', (
    tester,
  ) async {
    final transport = _PinnedFailureTransport()..recovered = true;
    debugSetDanmakuTransportForTest(transport);
    debugPlayerDanmakuLocalProbeTransportForTest = transport;
    await _mount(tester);
    _bind(41);
    expect(
      await _completeLoad(
        tester,
        debugPlayerLoadDanmakuForProbe('SelectedSuccess'),
      ),
      1,
    );
    final settings = debugPlayerDanmakuSettingsState()!;
    expect(settings.loading, isFalse);
    expect(settings.error, isNull);
    expect(settings.status, contains('SelectedSuccess'));
    expect(transport.calls.where((path) => path.endsWith('/match')), isEmpty);
    await _finish(tester);
  });

  testWidgets('an unbound request still uses normal matching and search', (
    tester,
  ) async {
    final transport = _PinnedFailureTransport();
    debugSetDanmakuTransportForTest(transport);
    debugPlayerDanmakuLocalProbeTransportForTest = transport;
    await _mount(tester);
    expect(
      await _completeLoad(
        tester,
        debugPlayerLoadDanmakuForProbe('UnboundWork'),
      ),
      0,
    );
    expect(
      transport.calls.where((path) => path.endsWith('/match')),
      hasLength(1),
    );
    expect(
      transport.calls.any((path) => path.contains('/search/episodes')),
      isTrue,
    );
    expect(debugPlayerDanmakuSettingsState()!.loading, isFalse);
    expect(debugPlayerDanmakuSettingsState()!.error, isNull);
    await _finish(tester);
  });

  testWidgets('an unsaved selected failure retains its id for retry', (
    tester,
  ) async {
    final transport = _PinnedFailureTransport();
    debugSetDanmakuTransportForTest(transport);
    debugPlayerDanmakuLocalProbeTransportForTest = transport;
    await _mount(tester);
    debugPlayerPickDanmakuMatchForProbe(
      const DanmakuMatch(
        episodeId: 41,
        animeTitle: 'Selection',
        episodeTitle: 'Episode One',
      ),
    );
    await _waitFor(tester, () => transport.entered.isCompleted);
    transport.fail();
    await _waitFor(tester, () => !debugPlayerDanmakuSettingsState()!.loading);
    expect(debugPlayerDanmakuSettingsState()!.error?.statusCode, 500);
    expect(loadDanmakuBind('fixture', 'work'), isNull);
    transport.recovered = true;
    expect(
      await _completeLoad(
        tester,
        debugPlayerLoadDanmakuForProbe('RetryUnsavedSelection'),
      ),
      1,
    );
    expect(transport.calls.where((path) => path.contains('/comment/')), [
      '/api/v2/comment/41',
      '/api/v2/comment/41',
    ]);
    expect(transport.calls.where((path) => path.endsWith('/match')), isEmpty);
    expect(debugPlayerDanmakuSettingsState()!.loading, isFalse);
    await _finish(tester);
  });

  for (final change in ['line', 'content']) {
    for (final oldStatus in [200, 503]) {
      testWidgets(
        'Windows $change clears pending binding metadata before late $oldStatus',
        (tester) async {
          final transport = _PinnedFailureTransport()..matchStatus = 501;
          debugSetDanmakuTransportForTest(transport);
          debugPlayerDanmakuLocalProbeTransportForTest = transport;
          await _mount(tester);
          debugPlayerPickDanmakuMatchForProbe(
            const DanmakuMatch(
              episodeId: 41,
              animeTitle: 'Old Work',
              episodeTitle: 'Episode One',
            ),
          );
          await _waitFor(tester, () => transport.entered.isCompleted);
          expect(
            debugPlayerDanmakuInfoForTest()!.match,
            DanmakuInfoMatch.manual,
          );
          expect(debugPlayerDanmakuBoundId(), 41);
          final session = tester.state(find.byType(PlayerPage)) as MediaSession;
          await session.applySession(
            PlayRequestData(
              provider: change == 'content' ? 'next' : 'fixture',
              id: change == 'content' ? 'next-work' : 'work',
              title: 'Current Work',
              sourceCode: 'B',
              episodeId: 'b1',
              episodeTitle: 'Episode One',
              episodes: const [
                Episode(id: 'b1', title: 'Episode One', flag: 'B'),
              ],
            ),
          );
          await tester.pump();
          final current = debugPlayerLoadDanmakuForProbe('Current Work');
          expect(await _completeLoad(tester, current), -1);
          final before = debugPlayerDanmakuInfoForTest()!;
          expect(before.error, contains('501'));
          transport.pending.complete(
            DanmakuHttpResponse(
              statusCode: oldStatus,
              body: oldStatus == 200
                  ? '{"comments":[{"cid":41,"p":"1,1,25,16777215","m":"Old comment"}]}'
                  : '{}',
            ),
          );
          await tester.runAsync(
            () async => Future<void>.delayed(const Duration(milliseconds: 100)),
          );
          await tester.pump();
          final after = debugPlayerDanmakuInfoForTest()!;
          expect(
            after.error,
            before.error,
            reason: 'The old response cannot replace the new match error',
          );
          expect(debugPlayerDanmakuCount(), 0);
          expect(
            transport.calls.where((p) => p.endsWith('/comment/41')),
            hasLength(1),
          );
          expect(
            before.cid,
            0,
            reason: 'The new line/work has no selected comment id',
          );
          expect(before.match, DanmakuInfoMatch.none);
          expect(after.cid, 0);
          expect(after.match, DanmakuInfoMatch.none);
          expect(after.source, DanmakuInfoSource.none);
          expect(after.title, isNull);
          expect(after.detail, isNull);
          expect(after.aggregate, isEmpty);
          await _finish(tester);
        },
      );
    }
  }
}

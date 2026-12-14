@Tags(['native-media'])
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart' show Video;
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/player/player_popover.dart';
import 'package:sourin_spike/ui/player/player_bottom_bar.dart'
    show PlayerBottomBar;
import 'package:sourin_spike/ui/media_page.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/tvbox_tool_entries.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/cache_page.dart';
import 'package:sourin_spike/core/clip_download.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/core/playback_entry_snapshot.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/theme_bridge.dart';
import 'package:sourin_spike/ui/tokens.dart';

// Source ownership through the real MediaPage, PlayerPage and DetailPage.
// This reuses the established native-player fixture: real libmpv construction and
// transport setup, simulated texture adapter, final native open observed only.
// No rendered video/audio or packaged Windows acceptance is claimed here.

// Run explicitly, serially, with the repository's real libmpv fixture:
// RUN_NATIVE_PLAYER_TESTS=1 flutter test <this file> --run-skipped
//   --tags native-media --concurrency=1 --reporter=expanded
// A skipped native-media file is not a RED or a GREEN result.
const _provider = 'cache-reopen-fixture';
const _contentId = 'series-reopen';
const _line = 'line-a';
const _episodes = [
  Episode(id: 'episode-1', title: 'Episode 1', index: 0, flag: _line),
  Episode(id: 'episode-2', title: 'Episode 2', index: 1, flag: _line),
];
const _miss = <String, dynamic>{'cache_hit': false};
const _videoChannel = MethodChannel('com.alexmercerind/media_kit_video');
const _windowChannel = MethodChannel('window_manager');

typedef _CacheCall = ({String command, Map<String, dynamic> arguments});
typedef _ResolveCall = ({
  String provider,
  String id,
  Map<String, dynamic> request,
});
typedef _OpenCall = ({String uri, Map<String, String> headers, bool play});

final _createdHandles = <String>[];
final _disposedHandles = <String>[];
final _pushedHandles = <String>{};
final _cacheCalls = <_CacheCall>[];
final _resolveCalls = <_ResolveCall>[];
final _openCalls = <_OpenCall>[];
final _events = <String>[];
final _finishMounted = Expando<Future<void> Function()>();
Future<dynamic> Function()? _resolve;
Map<String, dynamic>? _detailResponse;
Future<void> Function()? _repoint;
final _repointCalls = <Map<String, dynamic>>[];

// Match the existing event-ownership native fixture: only the desktop texture
// adapter is simulated. NativePlayer construction and prepareNativeMediaTransport
// still run; zero texture dimensions do not pretend that a frame was decoded.
Future<void> _pushCreatedTextures() async {
  for (final handle in _createdHandles.toList()) {
    if (!_pushedHandles.add(handle)) continue;
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          _videoChannel.name,
          _videoChannel.codec.encodeMethodCall(
            MethodCall('VideoOutput.Resize', <String, dynamic>{
              'handle': int.parse(handle),
              'id': 7,
              'rect': const <String, dynamic>{
                'left': 0.0,
                'top': 0.0,
                'width': 0.0,
                'height': 0.0,
              },
            }),
          ),
          null,
        );
  }
}

Future<void> _waitFor(
  WidgetTester tester,
  bool Function() ready,
  String stage,
) async {
  final elapsed = Stopwatch()..start();
  while (!ready() && elapsed.elapsed < const Duration(seconds: 10)) {
    await tester.pump(const Duration(milliseconds: 20));
    await tester.runAsync(() async {
      await _pushCreatedTextures();
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
  }
  expect(
    ready(),
    isTrue,
    reason:
        'Fixture must finish: $stage; events=$_events; '
        'playerError=${debugPlayerErrorForProbe()}; '
        'attempt=${debugPlayerAttemptSnapshotForProbe()}',
  );
}

class _Operation {
  _Operation(Future<bool> future) {
    future.then(
      (value) {
        result = value;
        done = true;
      },
      onError: (Object caught, StackTrace stack) {
        error = caught;
        done = true;
      },
    );
  }

  bool done = false;
  bool? result;
  Object? error;

  Future<void> finish(WidgetTester tester) async {
    await _waitFor(tester, () => done, 'production player operation');
    expect(error, isNull);
    expect(
      result,
      isTrue,
      reason: 'The mounted production entry must be used.',
    );
  }
}

Future<void> _mount(
  WidgetTester tester, {
  Size size = const Size(1280, 800),
  Brightness? brightness,
  List<Episode> episodes = _episodes,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: brightness == null ? null : buildAppTheme(brightness),
      home: MediaPage(
        provider: _provider,
        id: _contentId,
        title: 'Original title',
        episodes: episodes,
        episodeIndex: 0,
        episodeId: 'episode-1',
        episodeTitle: 'Episode 1',
        sourceCode: _line,
        entrySnapshot: PlaybackEntrySnapshot(
          provider: _provider,
          id: _contentId,
          detail: MediaDetail(
            id: _contentId,
            title: 'Original title',
            episodes: episodes,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  expect(debugPlayerSessionKeyForProbe(), '$_provider:$_contentId');
  expect(debugPlayerEpisodeIndexForProbe(), 0);
  final native =
      tester.widget<Video>(find.byType(Video)).controller.player.platform
          as NativePlayer;
  var finished = false;
  Future<void> finish() async {
    if (finished) return;
    finished = true;
    debugPlayerSetOpenForProbe(null);
    final handle = _createdHandles.single;
    await tester.pumpWidget(const SizedBox.shrink());
    await _waitFor(
      tester,
      () => native.disposed && _disposedHandles.contains(handle),
      'native player and video controller disposal',
    );
    var unlocked = false;
    final barrier = NativePlayer.lock.synchronized(() async {
      unlocked = true;
    });
    await _waitFor(tester, () => unlocked, 'native disposal lock release');
    await barrier;
    // The existing native fixture accounts for delayed mpv destruction and
    // retired production observers; this is teardown, not a playback assertion.
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(seconds: 1));
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      });
      await tester.pump(const Duration(seconds: 1));
    }
  }

  _finishMounted[tester] = finish;
  addTearDown(finish);
  await _waitFor(
    tester,
    () => native.videoControllerCompleter.isCompleted,
    'real native player and video controller initialization',
  );
  // Mount with a genuine cache miss + empty resolve result so no media can open
  // before the final native-open observer is armed. The cases below call the
  // production source-switch entry, not a copied selection algorithm.
  await _waitFor(
    tester,
    () => debugPlayerErrorForProbe() != null,
    'unarmed initial load to finish',
  );
  expect(debugPlayerLoadCallsForProbe(), 1);
  expect(debugPlayerStartPlaybackCallsForProbe(), 0);
  _cacheCalls.clear();
  _resolveCalls.clear();
  _events.clear();
  expect(
    debugPlayerSetOpenForProbe((media, {required bool play}) async {
      _events.add('open');
      _openCalls.add((
        uri: media.uri,
        headers: Map<String, String>.from(media.httpHeaders ?? const {}),
        play: play,
      ));
    }),
    isTrue,
  );
}

void main() {
  setUpAll(() {
    expect(
      Platform.environment['RUN_NATIVE_PLAYER_TESTS'],
      '1',
      reason: 'Set RUN_NATIVE_PLAYER_TESTS=1 and run the native-media tag explicitly.',
    );
    final override = Platform.environment['SOURIN_TEST_LIBMPV']?.trim();
    final native = File(
      (override != null && override.isNotEmpty)
          ? override
          : 'build/windows/x64/libmpv/libmpv-2.dll',
    );
    expect(
      native.existsSync(),
      isTrue,
      reason: 'Real native fixture is required.',
    );
    MediaKit.ensureInitialized(libmpv: native.absolute.path);
  });

  setUp(() async {
    // Each case starts without the previous case's successful health record.
    // Disabled roots keep advisory health independent of disk IO.
    DiskCache.debugResetForTest('');
    await SourceHealthStore.instance.load();
    DiskCache.debugResetForTest();
    await SourceHealthStore.instance.load();
    _createdHandles.clear();
    _disposedHandles.clear();
    _pushedHandles.clear();
    _cacheCalls.clear();
    _resolveCalls.clear();
    _openCalls.clear();
    _events.clear();
    _resolve = null;
    _detailResponse = null;
    _repoint = null;
    _repointCalls.clear();
    final scratch = Directory.systemTemp.createTempSync('sourin-sidebar-v234-');
    CachePage.debugScanRootOverride = scratch.path;
    ClipDownloader.debugSetDataDir(scratch.path);
    // Keep advisory health writes disabled in the widget clock. Download IO
    // still uses the explicit isolated directory above.
    DiskCache.debugResetForTest();
    UiPrefs.debugResetForTest({
      'dsh.danmaku.enabled': '0',
      'dsh.playprefs.lastVolume': '0',
    });
    addTearDown(() {
      CachePage.debugScanRootOverride = null;
      ClipDownloader.debugSetDataDir(null);
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_videoChannel, (call) async {
          if (call.method == 'VideoOutputManager.Create') {
            _createdHandles.add(call.arguments['handle'] as String);
          } else if (call.method == 'VideoOutputManager.Dispose') {
            _disposedHandles.add(call.arguments['handle'] as String);
          }
          return null;
        });
    // The widget process has no OS window. Keep the real fullscreen state and
    // callback path, replacing only the unavailable window-manager endpoint.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_windowChannel, (call) async {
          if (call.method == 'isFullScreen') return false;
          return null;
        });
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = true;
    PlaybackDiskCache.debugTransport = (command, args) async {
      _cacheCalls.add((command: command, arguments: args));
      if (command == 'playback_cache_reopen') {
        _events.add('reopen');
        return _miss;
      }
      if (command == 'playback_cache_register') {
        _events.add('register');
        return {'cache_enabled': false};
      }
      throw StateError('Unexpected cache command: $command');
    };
    SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'resolve_stream') {
        // This callback may run in the health observer's zone while pump is
        // active. Its assertion is synchronous, so it must not enter the
        // widget test's asynchronous guard.
        expectSync(args?['with_health_lease'], isTrue);
        _resolveCalls.add((
          provider: args!['provider'] as String,
          id: args['id'] as String,
          request: Map<String, dynamic>.from(args['req'] as Map),
        ));
        _events.add('resolve');
        return _resolve == null ? <Object>[] : await _resolve!();
      }

      if (command == 'get_progress') return null;
      if (command == 'list_favorites' ||
          command == 'list_providers' ||
          command == 'list_all_progress') {
        return <dynamic>[];
      }
      if (command == 'get_episodes') {
        return [
          {'id': 'new-3', 'title': '第3集', 'flag': 'new-line', 'index': 0},
          {'id': 'new-1', 'title': '第1集', 'flag': 'new-line', 'index': 1},
          {'id': 'new-2', 'title': '第2集', 'flag': 'new-line', 'index': 2},
        ];
      }
      if (command == 'save_progress') return <String, dynamic>{};
      if (command == 'repoint_item') {
        _events.add('repoint');
        _repointCalls.add(Map<String, dynamic>.from(args!));
        await _repoint?.call();
        return <String, dynamic>{};
      }
      if (command == 'get_detail') {
        if (_detailResponse != null) return _detailResponse;
        throw StateError('Switch must reuse the already fetched detail');
      }
      if (command == 'pan_cleanup_temp' || command == 'end_yield_for_seek') {
        return <String, dynamic>{};
      }
      throw SourinCoreException('Isolated player fixture has no data', 'other');
    };
  });

  tearDown(() async {
    await SourceHealthStore.instance.flush();
    DiskCache.debugResetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_videoChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_windowChannel, null);
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = false;
    PlaybackDiskCache.debugTransport = null;
    SourinApi.debugResolveStreamFetcher = null;
    SourinApi.debugSkipMarkerFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
    _resolve = null;
  });

  for (final local in [false, true]) {
    testWidgets('push tool opens the submitted ${local ? 'file' : 'URL'}', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: PushLinkToolButton())),
      );
      await tester.tap(find.text('打开推送链接'));
      await tester.pumpAndSettle();
      final uri = local
          ? Uri.file('${Directory.systemTemp.path}${Platform.pathSeparator}push fixture.mp4').toString()
          : 'https://media.fixture.invalid/push.mp4?signature=fixture';
      await tester.enterText(find.byType(EditableText), uri);
      await tester.tap(find.text('打开'));
      await tester.pump();
      await _waitFor(tester, () => _createdHandles.isNotEmpty, 'push player');
      final page = tester.widget<PlayerPage>(find.byType(PlayerPage));
      expect(page.title, local ? 'push fixture.mp4' : 'push.mp4');
      if (local) {
        expect(page.localPath, Uri.parse(uri).toFilePath());
      } else {
        expect(page.pushedStream?.url, uri);
      }
      expect(debugPlayerSetOpenForProbe((media, {required play}) async {
        _openCalls.add((uri: media.uri, headers: const {}, play: play));
        if (!local && _openCalls.length == 1) {
          throw StateError('Isolated native open failure');
        }
      }), isTrue);
      final native = tester.widget<Video>(find.byType(Video)).controller.player.platform as NativePlayer;
      final handle = _createdHandles.single;
      try {
        await _waitFor(tester, () => _openCalls.length == 1, 'push transport');
        if (local) {
          final expectedPath = Uri.parse(uri).toFilePath().replaceAll('\\', '/');
          expect(_openCalls.single.uri.replaceAll('\\', '/'), expectedPath);
        } else {
          expect(_openCalls.single.uri, uri);
        }
        expect(_openCalls.single.play, isTrue);
        if (!local) {
          await _waitFor(tester, () => debugPlayerErrorForProbe() != null, 'first push failure');
          await tester.tap(find.widgetWithText(ui.FilledButton, '重试'));
          await _waitFor(tester, () => _openCalls.length == 2, 'push retry');
          expect(_openCalls.last.uri, uri);
        }
        expect(_resolveCalls, isEmpty);
        expect(_cacheCalls, isEmpty);
      } finally {
        debugPlayerSetOpenForProbe(null);
        await tester.pumpWidget(const SizedBox.shrink());
        await _waitFor(tester, () => native.disposed && _disposedHandles.contains(handle), 'push player disposal');
        await tester.pump(const Duration(seconds: 7));
      }
    });
  }

  for (final fullscreen in [false, true]) {
    for (final id in [PlayerPopoverIds.rate, PlayerPopoverIds.more]) {
      testWidgets(
        'bottom control $id owns keyboard activation in the actual page fullscreen=$fullscreen',
        (tester) async {
          await _mount(
            tester,
            size: fullscreen ? const Size(1440, 900) : const Size(900, 600),
            episodes: fullscreen
                ? List.generate(
                    36,
                    (i) => Episode(
                      id: 'episode-${i + 1}',
                      title: 'Episode ${i + 1}',
                      index: i,
                      flag: _line,
                    ),
                  )
                : _episodes,
          );
          final detailState = tester.state(find.byType(DetailPage));
          final playerState = tester.state(find.byType(PlayerPage));
          if (fullscreen) {
            var toggled = false;
            final toggle = debugPlayerAwaitToggleFullscreenForProbe().then(
              (_) => toggled = true,
            );
            await _waitFor(
              tester,
              () => toggled,
              'production fullscreen toggle',
            );
            await toggle;
            await tester.pump(const Duration(milliseconds: 300));
            expect(debugPlayerIsFullscreen(), isTrue);
            expect(find.byType(DetailPage), findsNothing);
            expect(
              find.byType(DetailPage, skipOffstage: false),
              findsOneWidget,
            );
          }
          // Only make the controls visible. Keyboard dispatch and menu callbacks
          // remain the production MediaPage / PlayerPage paths.
          expect(debugPlayerForceBarsForShot(), isTrue);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          final anchor = find.byWidgetPredicate(
            (widget) => widget is PopoverAnchorButton && widget.id == id,
          );
          expect(anchor, findsOneWidget);
          final controller = tester
              .widget<PopoverAnchorButton>(anchor)
              .controller;
          bool focusInside(Finder finder) {
            final ancestors = finder.evaluate().toSet();
            final focused = FocusManager.instance.primaryFocus?.context;
            if (focused is! Element) return false;
            var found = ancestors.contains(focused);
            focused.visitAncestorElements((element) {
              found = found || ancestors.contains(element);
              return !found;
            });
            return found;
          }

          // Traverse from the page to the actual control without directly opening
          // the menu or dispatching its callback.
          var reached = false;
          for (var i = 0; i < 45; i++) {
            if (focusInside(anchor)) {
              reached = true;
              break;
            }
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pump(const Duration(milliseconds: 20));
            if (fullscreen) {
              expect(
                focusInside(find.byType(DetailPage, skipOffstage: false)),
                isFalse,
                reason:
                    'Hidden fullscreen details must not take keyboard focus.',
              );
            }
          }
          expect(reached, isTrue, reason: 'Tab must reach the $id control.');
          final fullscreenBefore = debugPlayerFullscreenCalls();
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pump(const Duration(milliseconds: 250));
          expect(
            controller.openId,
            id,
            reason: 'Enter must open the focused control.',
          );
          expect(debugPlayerFullscreenCalls(), fullscreenBefore);
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump(const Duration(milliseconds: 250));
          expect(
            focusInside(find.byType(PopoverKeepAlive)),
            isTrue,
            reason: 'The first Tab after opening must enter the $id menu.',
          );
          final target = id == PlayerPopoverIds.rate
              ? find.byWidgetPredicate(
                  (widget) => widget is PopoverRow && widget.label == '1.5x',
                )
              : find.byType(PopoverKeepAlive);
          var menuReached = false;
          for (var i = 0; i < 45; i++) {
            if (focusInside(target)) {
              menuReached = true;
              break;
            }
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pump(const Duration(milliseconds: 20));
            expect(
              focusInside(find.byType(PopoverKeepAlive)),
              isTrue,
              reason:
                  'Each Tab before the target must stay inside the $id menu.',
            );
          }
          expect(
            menuReached,
            isTrue,
            reason: 'Tab must enter the open $id menu.',
          );
          if (id == PlayerPopoverIds.rate) {
            await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
            await tester.pump(const Duration(milliseconds: 500));
            expect(focusInside(find.byType(PopoverKeepAlive)), isTrue);
            expect(controller.openId, id);
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pump(const Duration(milliseconds: 500));
            expect(focusInside(target), isTrue);
          }
          await tester.pump(const Duration(seconds: 1));
          expect(
            controller.openId,
            id,
            reason: 'Keyboard focus keeps its menu open.',
          );
          if (id == PlayerPopoverIds.rate) {
            await tester.sendKeyEvent(LogicalKeyboardKey.enter);
            await tester.pump(const Duration(milliseconds: 250));
            expect(
              tester.widget<PlayerBottomBar>(find.byType(PlayerBottomBar)).rate,
              1.5,
            );
            expect(controller.openId, isNull);
            expect(debugPlayerFullscreenCalls(), fullscreenBefore);
          } else {
            await tester.sendKeyEvent(LogicalKeyboardKey.escape);
            await tester.pump(const Duration(milliseconds: 250));
            expect(controller.openId, isNull);
          }
          expect(
            focusInside(anchor),
            isTrue,
            reason: 'Closing the $id menu should return focus to its button.',
          );
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pump(const Duration(milliseconds: 250));
          expect(
            controller.openId,
            id,
            reason:
                'The same button must reopen without tabbing through the bar.',
          );
          expect(find.byType(PlayerPage), findsOneWidget);
          expect(tester.takeException(), isNull);
          if (fullscreen) {
            await tester.sendKeyEvent(LogicalKeyboardKey.escape);
            await tester.pump(const Duration(milliseconds: 250));
            var restored = false;
            final toggle = debugPlayerAwaitToggleFullscreenForProbe().then(
              (_) => restored = true,
            );
            await _waitFor(
              tester,
              () => restored,
              'production fullscreen exit',
            );
            await toggle;
            await tester.pump(const Duration(milliseconds: 300));
            expect(debugPlayerIsFullscreen(), isFalse);
            expect(tester.state(find.byType(DetailPage)), same(detailState));
            expect(tester.state(find.byType(PlayerPage)), same(playerState));
            var reachedDetail = false;
            for (var i = 0; i < 45; i++) {
              await tester.sendKeyEvent(LogicalKeyboardKey.tab);
              await tester.pump(const Duration(milliseconds: 20));
              if (focusInside(find.byType(DetailPage))) {
                reachedDetail = true;
                break;
              }
            }
            expect(
              reachedDetail,
              isTrue,
              reason: 'Restored details must accept keyboard focus again.',
            );
          }
          await _finishMounted[tester]!();
        },
      );
    }
  }

  for (final id in [PlayerPopoverIds.rate, PlayerPopoverIds.more]) {
    testWidgets(
      'Escape closes $id above zoom before closing the zoom bar',
      (tester) async {
        await _mount(tester, size: const Size(901, 800));
        expect(debugPlayerForceBarsForShot(), isTrue);
        await tester.pump(const Duration(milliseconds: 300));
        PopoverAnchorButton anchorFor(String menu) => tester.widget(
          find.byWidgetPredicate(
            (widget) => widget is PopoverAnchorButton && widget.id == menu,
          ),
        );
        PlayerBottomBar bar() => tester.widget(find.byType(PlayerBottomBar));
        final more = anchorFor(PlayerPopoverIds.more);
        more.focusNode!.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump(const Duration(milliseconds: 250));
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump(const Duration(milliseconds: 250));
        expect(bar().zoomOpen, isTrue);
        expect(more.controller.openId, isNull);
        expect(more.focusNode!.hasPrimaryFocus, isTrue);

        final anchor = anchorFor(id);
        anchor.focusNode!.requestFocus();
        await tester.pump();
        final fullscreenBefore = debugPlayerFullscreenCalls();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump(const Duration(milliseconds: 250));
        expect(anchor.controller.openId, id);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump(const Duration(milliseconds: 250));
        expect(anchor.controller.openId, isNull,
            reason: 'Escape must dismiss the menu above the zoom bar.');
        expect(bar().zoomOpen, isTrue);
        expect(anchor.focusNode!.hasPrimaryFocus, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump(const Duration(milliseconds: 250));
        expect(anchor.controller.openId, id);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump(const Duration(milliseconds: 250));
        expect(anchor.controller.openId, isNull);
        expect(bar().zoomOpen, isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump(const Duration(milliseconds: 250));
        expect(bar().zoomOpen, isFalse);
        expect(find.byType(PlayerPage), findsOneWidget);
        expect(debugPlayerFullscreenCalls(), fullscreenBefore);
        expect(tester.takeException(), isNull);
        await _finishMounted[tester]!();
      },
    );
  }

  for (final brightness in Brightness.values) {
    for (final size in [const Size(1280, 800), const Size(900, 600)]) {
      testWidgets(
        'player repaints do not repaint the unchanged detail clip $brightness $size',
        (tester) async {
          await _mount(tester, size: size, brightness: brightness);
          await tester.pump(const Duration(seconds: 1));
          final detailClipFinder = find.ancestor(
            of: find.byType(DetailPage),
            matching: find.byType(ClipRRect),
          );
          expect(detailClipFinder, findsOneWidget);
          final detailClip = tester.renderObject<RenderClipRRect>(
            detailClipFinder,
          );
          final radius = detailClip.borderRadius.resolve(TextDirection.ltr);
          expect(radius.topLeft, const Radius.circular(Radii.lg));
          expect(radius.topRight, const Radius.circular(Radii.lg));
          expect(radius.bottomLeft, const Radius.circular(Radii.lg));
          expect(radius.bottomRight, Radius.zero);
          expect(detailClip.size.width, 440);
          final player = tester.renderObject(find.byType(PlayerPage));
          final previous = debugOnProfilePaint;
          var detailPaints = 0;
          debugOnProfilePaint = (object) {
            previous?.call(object);
            if (identical(object, detailClip)) detailPaints++;
          };
          addTearDown(() => debugOnProfilePaint = previous);
          // Drive a real player subtree paint, as controls/overlays do. This counts
          // actual paints in MediaPage, not merely widget builds or layer existence.
          for (var i = 0; i < 12; i++) {
            player.markNeedsPaint();
            await tester.pump(const Duration(milliseconds: 16));
          }
          final paintsFromPlayer = detailPaints;
          detailClip.markNeedsPaint();
          await tester.pump();
          expect(
            detailPaints,
            greaterThan(paintsFromPlayer),
            reason: 'The probe must observe a genuine detail repaint.',
          );
          debugOnProfilePaint = previous;
          expect(
            paintsFromPlayer,
            0,
            reason:
                'An unchanged sidebar must not redraw for every player paint.',
          );
          expect(tester.takeException(), isNull);
          await _finishMounted[tester]!();
        },
      );
    }
  }

  for (final (startTitle, startNumber, targetNumbers, targetNumber) in [
    ('第8集', 8, [1, 7, 9], 7),
    ('31', 31, List.generate(30, (index) => index + 1), 30),
  ]) {
    testWidgets(
      'detail source switch selects nearest episode and retains it on retry ($startNumber)',
      (tester) async {
        final targetId = 'new-$targetNumber';
        await _mount(tester, episodes: [
          Episode(id: 'episode-1', title: startTitle, flag: _line, index: 0),
        ]);
        final playerState = tester.state(find.byType(PlayerPage));
        _detailResponse = {
          'id': 'new-work',
          'title': 'Nearest source title',
          'episodes': [
            for (final number in targetNumbers)
              {'id': 'new-$number', 'title': '第$number集', 'flag': 'new-line'},
          ],
        };
        _resolve = () async => <Object>[];
        tester.widget<DetailPage>(find.byType(DetailPage)).onOpenDetail!(
          'new-provider', 'new-work', episodeIndex: startNumber,
          resumeFrom: const Duration(seconds: 123),
        );
        await _waitFor(
          tester,
          () => _resolveCalls.isNotEmpty &&
              debugPlayerErrorForProbe() == '新源没有可播放的地址',
          'detail source failure',
        );
        expect(_resolveCalls.single.request['episode_id'], targetId);
        expect(_openCalls, isEmpty);
        expect(_repointCalls, isEmpty);
        expect(tester.widget<DetailPage>(find.byType(DetailPage)).provider, _provider);
        expect((playerState as MediaSession).currentEpisodeId, 'episode-1');

        _resolve = () async => [
          {'url': 'https://media.fixture.invalid/nearest.mp4', 'kind': 'mp4'},
        ];
        await tester.tap(find.widgetWithText(ui.FilledButton, '重试'));
        await _waitFor(tester, () => _openCalls.length == 1, 'detail source retry');
        await tester.pump(const Duration(milliseconds: 300));
        expect(_resolveCalls, hasLength(2));
        expect(_resolveCalls.map((call) => call.request['episode_id']), [targetId, targetId]);
        expect(_repointCalls, hasLength(1));
        final detail = tester.widget<DetailPage>(find.byType(DetailPage));
        expect(detail.provider, 'new-provider');
        expect(detail.currentEpisodeId, targetId);
        expect((playerState as MediaSession).currentEpisodeId, targetId);
        final targetButton = find.ancestor(
          of: find.descendant(
            of: find.byType(DetailPage),
            matching: find.text('第$targetNumber集'),
          ),
          matching: find.byWidgetPredicate(
            (widget) => widget.runtimeType.toString() == '_EpisodeButton',
          ),
        );
        expect(targetButton, findsOneWidget);
        // ignore: avoid_dynamic_calls
        expect((tester.widget(targetButton) as dynamic).active, isTrue);
        expect(debugPlayerPendingSeekForProbe(), const Duration(seconds: 123));
        expect(tester.state(find.byType(PlayerPage)), same(playerState));
        expect(tester.takeException(), isNull);
        await _finishMounted[tester]!();
      },
    );
  }

  testWidgets(
    'detail source switch keeps the current episode on a later line',
    (tester) async {
      await _mount(tester, episodes: [
        const Episode(id: 'episode-1', title: '31', flag: _line, index: 0),
      ]);
      _detailResponse = {
        'id': 'new-work',
        'title': 'New source title',
        'meta': {'episode_catalogue_in_detail': true},
        'sources': [
          {'code': 'first', 'title': 'First line', 'count': 2},
          {'code': 'later', 'title': 'Later line', 'count': 2},
        ],
        'episodes': [
          {'id': 'first-29', 'title': '第29集', 'flag': 'first'},
          {'id': 'first-30', 'title': '第30集', 'flag': 'first'},
          {'id': 'later-30', 'title': '第30集', 'flag': 'later'},
          {'id': 'later-31', 'title': '第31集', 'flag': 'later'},
        ],
      };
      _resolve = () async => <Object>[];
      tester.widget<DetailPage>(find.byType(DetailPage)).onOpenDetail!(
        'new-provider', 'new-work', episodeIndex: 31,
      );
      await _waitFor(
        tester,
        () => _resolveCalls.isNotEmpty &&
            debugPlayerErrorForProbe() == '新源没有可播放的地址',
        'source switch request',
      );
      expect(_resolveCalls.single.request['episode_id'], 'later-31');
      expect(_resolveCalls.single.request['flag'], 'later');
      expect(_repointCalls, isEmpty);
      expect(tester.widget<DetailPage>(find.byType(DetailPage)).provider, _provider);

      _resolve = () async => [
        {'url': 'https://media.fixture.invalid/later.mp4', 'kind': 'mp4'},
      ];
      await tester.tap(find.widgetWithText(ui.FilledButton, '重试'));
      await _waitFor(tester, () => _openCalls.length == 1, 'later-line retry');
      await tester.pump(const Duration(milliseconds: 300));
      expect(_resolveCalls.map((call) => call.request['episode_id']), [
        'later-31', 'later-31',
      ]);
      expect(_repointCalls, hasLength(1));
      final detail = tester.widget<DetailPage>(find.byType(DetailPage));
      expect(detail.provider, 'new-provider');
      expect(detail.currentEpisodeId, 'later-31');
      expect(tester.takeException(), isNull);
      await _finishMounted[tester]!();
    },
  );

  testWidgets(
    'accepted player source switch updates actual detail without rebuilding player or resolving again',
    (tester) async {
      await _mount(tester);
      final originalState = tester.state(find.byType(PlayerPage));
      expect(
        tester.widget<DetailPage>(find.byType(DetailPage)).provider,
        _provider,
      );
      _resolve = () async => [
        {'url': 'https://media.fixture.invalid/new.mp4', 'kind': 'mp4'},
      ];
      final pending = _Operation(
        debugPlayerApplySwitchForProbe(
          provider: 'new-provider',
          id: 'new-work',
          repointThroughTransport: true,
          detail: const MediaDetail(
            id: 'new-work',
            title: 'New source title',
            description: 'New source description',
            episodes: [
              Episode(id: 'new-1', title: '第1集', flag: 'new-line', index: 0),
            ],
            sources: [
              PlaySource(code: 'new-line', title: 'New catalogue', count: 3),
            ],
          ),
        ),
      );
      await pending.finish(tester);
      await tester.pump(const Duration(milliseconds: 300));
      expect(debugPlayerSessionKeyForProbe(), 'new-provider:new-work');
      expect(_openCalls, hasLength(1));
      expect(_resolveCalls, hasLength(1));
      expect(
        identical(tester.state(find.byType(PlayerPage)), originalState),
        isTrue,
      );
      final detail = tester.widget<DetailPage>(find.byType(DetailPage));
      expect(
        detail.provider,
        'new-provider',
        reason: 'Actual detail must follow the accepted player source.',
      );
      expect(detail.id, 'new-work');
      expect(
        debugPlayerEpisodeIndexForProbe(),
        1,
        reason: 'The full authoritative catalogue must survive detail loading.',
      );
      expect((originalState as MediaSession).currentEpisodeId, 'new-1');
      expect(find.text('New source description'), findsOneWidget);
      expect(find.text('第3集'), findsWidgets);
      expect(find.text('第2集'), findsWidgets);
      expect(tester.takeException(), isNull);
      await _finishMounted[tester]!();
    },
  );

  testWidgets(
    'failed source keeps old detail and original retry adopts fetched catalogue',
    (tester) async {
      await _mount(tester);
      final originalState = tester.state(find.byType(PlayerPage));
      expect(
        debugPlayerSetPositionOnlyForProbe(const Duration(seconds: 141)),
        isTrue,
      );
      _resolve = () async => <Object>[];
      final pending = _Operation(_switch('new-provider', 'new-work'));
      await pending.finish(tester);
      await tester.pump();
      expect(debugPlayerSessionKeyForProbe(), '$_provider:$_contentId');
      expect(
        tester.widget<DetailPage>(find.byType(DetailPage)).provider,
        _provider,
      );
      expect(_openCalls, isEmpty);
      expect((originalState as MediaSession).currentEpisodeId, 'episode-1');
      expect(
        (originalState as MediaSession).currentPosition,
        const Duration(seconds: 141),
      );
      expect(debugPlayerEpisodeIndexForProbe(), 0);
      expect(debugPlayerPendingSeekForProbe(), isNull);
      expect(_events, isNot(contains('repoint')));
      expect(_resolveCalls.single.request['flag'], 'new-line');
      expect(_resolveCalls.single.request['episode_title'], '第1集');
      expect(_resolveCalls.single.request['episode_order'], 2);
      expect(debugPlayerErrorForProbe(), '新源没有可播放的地址');
      expect(find.textContaining('新源没有可播放的地址'), findsOneWidget);
      expect(
        find.textContaining('New source title · 第1集 · new-line'),
        findsOneWidget,
      );
      expect(find.textContaining('Original title · Episode 1'), findsNothing);
      _resolve = () async => [
        {'url': 'https://media.fixture.invalid/retry.mp4', 'kind': 'mp4'},
      ];
      await tester.tap(find.widgetWithText(ui.FilledButton, '重试'));
      await _waitFor(tester, () => _openCalls.length == 1, 'original retry');
      await tester.pump(const Duration(milliseconds: 300));
      expect(_resolveCalls, hasLength(2));
      expect(
        _resolveCalls.every(
          (call) => call.provider == 'new-provider' && call.id == 'new-work',
        ),
        isTrue,
      );
      expect(
        tester.widget<DetailPage>(find.byType(DetailPage)).provider,
        'new-provider',
      );
      expect(find.text('New source description'), findsOneWidget);
      expect(debugPlayerEpisodeIndexForProbe(), 1);
      expect((originalState as MediaSession).currentEpisodeId, 'new-1');
      expect(debugPlayerPendingSeekForProbe(), const Duration(seconds: 141));
      expect(_events.where((event) => event == 'repoint'), hasLength(1));
      expect(
        identical(tester.state(find.byType(PlayerPage)), originalState),
        isTrue,
      );
      expect(tester.takeException(), isNull);
      await _finishMounted[tester]!();
    },
  );

  testWidgets(
    'declared HTML playback page stops before the native player opens it',
    (tester) async {
      await _mount(tester);
      _resolve = () async => [
        {
          'url': 'https://media.fixture.invalid/watch.html',
          'kind': 'mp4',
          'label': '线路（需 parse）',
        },
      ];
      // The widget binding returns HTTP 400 for HTTP requests in this fixture.
      final pending = _Operation(_switch('new-provider', 'new-work'));
      await pending.finish(tester);
      await _waitFor(
        tester,
        () => debugPlayerErrorForProbe()?.contains('播放网页') ?? false,
        'playback page rejected before native open',
      );
      await tester.pump();

      expect(debugPlayerErrorForProbe(), contains('请换一条线路'));
      expect(find.textContaining('未解析出可播放的媒体流'), findsOneWidget);
      expect(_openCalls, isEmpty);
      expect(tester.takeException(), isNull);
      await _finishMounted[tester]!();
    },
  );

  testWidgets(
    'pending and rejected source keeps current episode and progress',
    (tester) async {
      await _mount(tester);
      final session = tester.state(find.byType(PlayerPage)) as MediaSession;
      expect(
        debugPlayerSetPositionOnlyForProbe(const Duration(seconds: 63)),
        isTrue,
      );
      final held = Completer<dynamic>();
      _resolve = () => held.future;
      final pending = _Operation(_switch('new-provider', 'new-work'));
      await _waitFor(tester, () => _resolveCalls.length == 1, 'pending source');
      expect(session.currentEpisodeId, 'episode-1');
      expect(session.currentPosition, const Duration(seconds: 63));
      expect(debugPlayerPendingSeekForProbe(), isNull);
      expect(_openCalls, isEmpty);
      expect(_events, isNot(contains('repoint')));
      held.completeError(SourinCoreException('new HTTP 503', 'network'));
      await pending.finish(tester);
      await tester.pump();
      expect(session.currentEpisodeId, 'episode-1');
      expect(session.currentPosition, const Duration(seconds: 63));
      expect(debugPlayerSessionKeyForProbe(), '$_provider:$_contentId');
      expect(
        tester.widget<DetailPage>(find.byType(DetailPage)).provider,
        _provider,
      );
      expect(_openCalls, isEmpty);
      expect(debugPlayerErrorForProbe(), contains('new HTTP 503'));
      expect(
        find.textContaining('New source title · 第1集 · new-line'),
        findsOneWidget,
      );
      expect(find.textContaining('Original title · Episode 1'), findsNothing);
      expect(_events, isNot(contains('repoint')));
      await _finishMounted[tester]!();
    },
  );

  for (final failed in [false, true]) {
    testWidgets(
      'record migration ${failed ? 'failure' : 'success'} waits before new media opens',
      (tester) async {
        await _mount(tester);
        final session = tester.state(find.byType(PlayerPage)) as MediaSession;
        final held = Completer<void>();
        _repoint = () => held.future;
        _resolve = () async => [
          {'url': 'https://media.fixture.invalid/new.mp4', 'kind': 'mp4'},
        ];
        final pending = _Operation(_switch('new-provider', 'new-work'));
        await _waitFor(
          tester,
          () => _repointCalls.length == 1,
          'record migration',
        );
        expect(_repointCalls.single, {
          'fromProvider': _provider,
          'fromId': _contentId,
          'toProvider': 'new-provider',
          'toId': 'new-work',
        });
        expect(session.currentEpisodeId, 'episode-1');
        expect(debugPlayerSessionKeyForProbe(), '$_provider:$_contentId');
        expect(_openCalls, isEmpty);
        if (failed) {
          held.completeError(StateError('record write rejected'));
        } else {
          held.complete();
        }
        await pending.finish(tester);
        expect(_openCalls, hasLength(1));
        expect(debugPlayerSessionKeyForProbe(), 'new-provider:new-work');
        expect(session.currentEpisodeId, 'new-1');
        expect(debugPlayerErrorForProbe(), isNull);
        expect(_events.indexOf('repoint'), lessThan(_events.indexOf('open')));
        await _finishMounted[tester]!();
      },
    );

    testWidgets(
      'late source ${failed ? 'failure' : 'success'} cannot replace a newer accepted sidebar',
      (tester) async {
        await _mount(tester);
        final originalState = tester.state(find.byType(PlayerPage));
        final held = Completer<dynamic>();
        _resolve = () => held.future;
        final previous = _Operation(
          _switch('obsolete-provider', 'obsolete-work'),
        );
        await _waitFor(
          tester,
          () => _resolveCalls.length == 1,
          'held old resolve',
        );
        expect(
          tester.widget<DetailPage>(find.byType(DetailPage)).provider,
          _provider,
        );
        _resolve = () async => [
          {'url': 'https://media.fixture.invalid/current.mp4', 'kind': 'mp4'},
        ];
        await _Operation(_switch('current-provider', 'current-work'))
            .finish(tester);
        await tester.pump(const Duration(milliseconds: 300));
        expect(
          tester.widget<DetailPage>(find.byType(DetailPage)).provider,
          'current-provider',
        );
        if (failed) {
          held.completeError(SourinCoreException('old HTTP 503', 'network'));
        } else {
          held.complete([
            {
              'url': 'https://media.fixture.invalid/obsolete.mp4',
              'kind': 'mp4',
            },
          ]);
        }
        await previous.finish(tester);
        await tester.pump(const Duration(milliseconds: 300));
        final detail = tester.widget<DetailPage>(find.byType(DetailPage));
        expect(detail.provider, 'current-provider');
        expect(detail.id, 'current-work');
        expect(
          debugPlayerSessionKeyForProbe(),
          'current-provider:current-work',
        );
        expect(_openCalls, hasLength(1));
        expect(
          _openCalls.single.uri,
          'https://media.fixture.invalid/current.mp4',
        );
        expect(_resolveCalls, hasLength(2));
        expect(_repointCalls, hasLength(1));
        expect(_repointCalls.single['toProvider'], 'current-provider');
        expect(debugPlayerErrorForProbe(), isNull);
        expect(
          identical(tester.state(find.byType(PlayerPage)), originalState),
          isTrue,
        );
        expect(tester.takeException(), isNull);
        await _finishMounted[tester]!();
      },
    );
  }

  for (final seconds in [0, 3, 4]) {
    testWidgets('accepted source resume threshold at $seconds seconds', (
      tester,
    ) async {
      await _mount(tester);
      expect(
        debugPlayerSetPositionOnlyForProbe(Duration(seconds: seconds)),
        isTrue,
      );
      _resolve = () async => [
        {'url': 'https://media.fixture.invalid/resume.mp4', 'kind': 'mp4'},
      ];
      await _Operation(_switch('new-provider', 'new-work')).finish(tester);
      expect(_openCalls, hasLength(1));
      expect(
        debugPlayerPendingSeekForProbe(),
        seconds > 3 ? Duration(seconds: seconds) : isNull,
      );
      await _finishMounted[tester]!();
    });
  }

  testWidgets(
    'switching from playable source to unplayable source stops playback and Back reverts to last playable source',
    (tester) async {
      await _mount(tester);
      expect(debugPlayerMarkFirstFrameForProbe(), isTrue);
      expect(
        debugPlayerSetPositionOnlyForProbe(const Duration(seconds: 42)),
        isTrue,
      );
      expect(debugPlayerAttemptSnapshotForProbe()?.sawFirstFrame, isTrue);

      _resolve = () async => throw SourinCoreException('需要登录夸克网盘', 'unauthorized');
      await _Operation(_switch('pan-unauth', 'work-unauth')).finish(tester);
      await tester.pump();

      // Old playback stopped and error overlay shows Back without switching away from PlayerPage.
      expect(debugPlayerAttemptSnapshotForProbe()?.sawFirstFrame, isFalse);
      expect(debugPlayerErrorForProbe(), contains('需要登录夸克网盘'));
      expect(find.widgetWithText(ui.OutlinedButton, '返回'), findsOneWidget);

      // Tapping Back reverts to the previous playable source instead of exiting PlayerPage.
      _resolve = () async => [
        {'url': 'https://media.fixture.invalid/reverted-original.mp4', 'kind': 'mp4'},
      ];
      await tester.tap(find.widgetWithText(ui.OutlinedButton, '返回'));
      await _waitFor(tester, () => _openCalls.length == 1, 'revert to last playable source');
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(PlayerPage), findsOneWidget);
      expect(debugPlayerSessionKeyForProbe(), '$_provider:$_contentId');
      expect(_resolveCalls.last.provider, _provider);
      expect(_resolveCalls.last.id, _contentId);
      expect(_openCalls.single.uri, 'https://media.fixture.invalid/reverted-original.mp4');
      expect(debugPlayerPendingSeekForProbe(), const Duration(seconds: 42));
      expect(debugPlayerErrorForProbe(), isNull);
      await _finishMounted[tester]!();
    },
  );

  testWidgets(
    'switching from playable line to unplayable line stops playback and Back reverts to playable line',
    (tester) async {
      const multiLineEpisodes = [
        Episode(id: 'ep-line-a-1', title: '第1集', index: 0, flag: 'line-a'),
        Episode(id: 'ep-line-b-1', title: '第1集', index: 0, flag: 'line-b'),
      ];
      await _mount(tester, episodes: multiLineEpisodes);
      expect(debugPlayerMarkFirstFrameForProbe(), isTrue);
      expect(
        debugPlayerSetPositionOnlyForProbe(const Duration(seconds: 25)),
        isTrue,
      );
      expect(debugPlayerAttemptSnapshotForProbe()?.sawFirstFrame, isTrue);

      _resolve = () async => <Object>[];
      final detail = tester.widget<DetailPage>(find.byType(DetailPage));
      detail.onPickLine!('line-b');
      await _waitFor(
        tester,
        () => debugPlayerErrorForProbe() == '这一集没有可播放的地址',
        'line-b resolve failure',
      );
      await tester.pump();

      expect(debugPlayerAttemptSnapshotForProbe()?.sawFirstFrame, isFalse);
      expect(
        tester.widget<DetailPage>(find.byType(DetailPage)).currentEpisodeId,
        'ep-line-b-1',
      );

      _resolve = () async => [
        {'url': 'https://media.fixture.invalid/reverted-line-a.mp4', 'kind': 'mp4'},
      ];
      await tester.tap(find.widgetWithText(ui.OutlinedButton, '返回'));
      await _waitFor(tester, () => _openCalls.length == 1, 'revert to line-a');
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(PlayerPage), findsOneWidget);
      expect(
        tester.widget<DetailPage>(find.byType(DetailPage)).currentEpisodeId,
        'ep-line-a-1',
      );
      expect(_openCalls.single.uri, 'https://media.fixture.invalid/reverted-line-a.mp4');
      expect(debugPlayerPendingSeekForProbe(), const Duration(seconds: 25));
      expect(debugPlayerErrorForProbe(), isNull);
      await _finishMounted[tester]!();
    },
  );
}

Future<bool> _switch(String provider, String id) =>
    debugPlayerApplySwitchForProbe(
      provider: provider,
      id: id,
      repointThroughTransport: true,
      detail: MediaDetail(
        id: id,
        title: 'New source title',
        description: 'New source description',
        episodes: const [
          Episode(id: 'new-1', title: '第1集', flag: 'new-line', index: 0),
        ],
        sources: const [
          PlaySource(code: 'new-line', title: 'New catalogue', count: 3),
        ],
      ),
    );

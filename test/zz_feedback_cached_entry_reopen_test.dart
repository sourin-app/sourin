@Tags(['native-media'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart' show Video;
import 'package:sourin_spike/core/clip_download.dart' show ClipDownloader;
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/shell.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/app_scaffold.dart' show AppThemeHost;
import 'package:sourin_spike/ui/cache_page.dart' show CachePage, scanCacheWorksAtRoot;
import 'package:sourin_spike/ui/detail_page.dart' show DetailPage;
import 'package:sourin_spike/ui/player/playback_attempt_status.dart' show PlaybackAttemptPhase;
import 'package:sourin_spike/ui/media_page.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/widgets/compact_shelf_card.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';
import 'package:sourin_spike/ui/widgets/my_shelf.dart';

// Root only, serial. Run after task-34 service API freezes, before UI changes:
// RUN_NATIVE_PLAYER_TESTS=1 flutter test test/zz_feedback_cached_entry_reopen_test.dart
//   --run-skipped --tags native-media --concurrency=1 --reporter=expanded
//   --plain-name "persisted identity reaches cache-only open through the real Shell card"
// Additional RED selector (same native-media ENV and isolation):
//   --plain-name "real detail tuple replacement cancels the pending old cache request"
// Second window: "real detail tuple replacement cancels cache candidate awaiting native texture"
// Same-tuple positive: "real same-tuple detail preserves the pending cache request"
// Missing service API/DLL or native initialization failure is setup failure, not RED.
// The service transport and desktop texture are fixtures. Shell, Nav, MediaPage,
// PlayerPage, strict reopen decoder, native transport preparation and the on-disk
// metadata writer are production. An observed open is not decoded media.
// DiskCache AND ClipDownloader are injected before mounting. Skip-open does
// not suppress mpv-cache mkdir; no default APPDATA/HOME dataDir is resolved.
// The real MediaPage download scan also receives a distinct empty batch root
// through CachePage.debugScanRootOverride, before DownloadDir.root can run.
const _artifactRoot = String.fromEnvironment('SOURIN_TEST_OUTPUT_ROOT');
const _provider = 'cached-entry-host';
const _content = 'work-for-entry';
const _episode = 'episode-fourteen';
const _line = 'actual-line-a';
const _title = 'Cached entry host fixture';
const _metadataName = 'playback-resume-metadata.json';
const _sourceUrl = 'https://media.fixture.invalid/episode.m3u8?temporary=discard';
const _registeredUrl = 'http://127.0.0.1:45831/s/registered-fixture';
const _cacheUrl = 'http://127.0.0.1:45831/b/'
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/'
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const _videoChannel = MethodChannel('com.alexmercerind/media_kit_video');
const _progress = Progress(
  key: 'cached-entry-host:work-for-entry:episode-fourteen',
  provider: _provider,
  nativeId: _content,
  title: _title,
  episodeId: _episode,
  episodeTitle: 'Episode 14',
  // Identity selection does not require artificial native position/frame events.
  position: 0,
  duration: 120,
  updatedAt: 1,
);

typedef _Call = ({String command, Map<String, dynamic> arguments});
typedef _Open = ({String uri, Map<String, String> headers, bool play});
final _cacheCalls = <_Call>[];
final _coreCalls = <String>[];
final _unexpectedCoreCalls = <String>[];
final _opens = <_Open>[];
final _createdHandles = <String>[];
final _disposedHandles = <String>[];
final _pushedHandles = <String>{};
final _events = <String>[];
var _observerArmed = false;
var _resolveCalls = 0;
var _selectedHistoryScenario = false;
String? _selectedFailureScenario;
const _otherProgress = Progress(
  key: 'cached-entry-host:work-for-entry:episode-main',
  provider: _provider, nativeId: _content, title: _title,
  episodeId: 'episode-main', episodeTitle: 'Earlier main line',
  position: 30, duration: 120, updatedAt: 10,
);
const _laterProgress = Progress(
  key: 'cached-entry-host:work-for-entry:episode-later',
  provider: _provider, nativeId: _content, title: _title,
  episodeId: 'episode-later', episodeTitle: 'Later episode',
  position: 49, duration: 120, updatedAt: 20,
);
Completer<Map<String, dynamic>>? _detailReply;
Completer<Map<String, dynamic>>? _heldReopenReply;
Stopwatch? _heldReopenClock;
bool _holdTextures = false;
const _sameTupleTitle = 'Real same-tuple detail';
final _progressWrites = <Map<String, dynamic>>[];
const _replacementEpisode = 'actual-replacement-episode';
const _replacementLine = 'actual-line-b';

Map<String, dynamic> _replacementDetail() => {
  'id': '$_provider:$_content', 'title': 'Real replacement detail',
  'episodes': [{
    'id': _replacementEpisode, 'title': 'Actual Episode B',
    'flag': _replacementLine, 'index': 0,
  }],
  'sources': <dynamic>[],
};

Map<String, dynamic> _sameTupleDetail() => {
  'id': '$_provider:$_content', 'title': _sameTupleTitle,
  'episodes': [{
    'id': _episode, 'title': 'Actual Episode A retained',
    'flag': _line, 'index': 0,
  }],
  'sources': <dynamic>[],
};

List<_Call> get _reopens => _cacheCalls
    .where((call) => call.command == 'playback_cache_reopen')
    .toList();

Future<void> _pushCreatedTextures() async {
  // Hold only the real SDK readiness event, not a fake NativePlayer/completer.
  if (_holdTextures) return;
  for (final handle in _createdHandles.toList()) {
    if (!_pushedHandles.add(handle)) continue;
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
      _videoChannel.name,
      _videoChannel.codec.encodeMethodCall(MethodCall('VideoOutput.Resize', {
        'handle': int.parse(handle),
        'id': 7,
        // This resolves the host adapter; it is explicitly not a decoded frame.
        'rect': {'left': 0.0, 'top': 0.0, 'width': 0.0, 'height': 0.0},
      })),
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
    await tester.pump();
    await tester.runAsync(() async {
      await _pushCreatedTextures();
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
  }
  expect(ready(), isTrue, reason: 'Host prerequisite: $stage; events=$_events');
  // Never swallow framework/native initialization failures to reach the RED.
  expect(tester.takeException(), isNull, reason: 'No suppressed host exception');
}

Future<dynamic> _coreTransport(String command, Map<String, dynamic>? args) async {
  _coreCalls.add(command);
  switch (command) {
    case 'source_catalog_get':
      expect(args, isEmpty);
      return {'version': 1, 'origins': [], 'groups': []};
    case 'covers_to_durable':
    case 'covers_to_display':
      final items = args!['items'] as List;
      expect(items, isNotEmpty);
      for (final item in items) {
        expect(item, containsPair('provider', _provider));
        expect(item, containsPair('id', _content));
        expect(item['cover'], anyOf(isNull, isEmpty));
      }
      return {'items': items};
    case 'list_all_progress':
      _events.add('local-progress');
      return [_progress.toJson(),
        if (_selectedHistoryScenario) _otherProgress.toJson(),
        if (_selectedHistoryScenario) _laterProgress.toJson()];
    case 'get_progress':
      return _progress.toJson();
    case 'get_detail':
      if (_selectedFailureScenario == 'selected-missing') {
        return _replacementDetail();
      }
      if (_selectedFailureScenario == 'selected-duplicate') {
        return {
          'id': '$_provider:$_content', 'title': _title,
          'episodes': [
            {'id': _episode, 'title': 'Episode 14 A', 'flag': _line, 'index': 0},
            {'id': _episode, 'title': 'Episode 14 B', 'flag': 'actual-line-other', 'index': 1},
          ],
          'sources': <dynamic>[],
        };
      }
      final detail = _detailReply;
      if (detail != null) {
        _events.add('real-detail-future-await');
        return detail.future;
      }
      _events.add('api-rejected:$command');
      throw SourinCoreException('Controlled API is offline', 'network');
    case 'get_episodes':
    case 'get_sources':
    case 'resolve_stream':
      _events.add('api-rejected:$command');
      throw SourinCoreException('Controlled API is offline', 'network');
    case 'list_providers':
    case 'get_provider_order':
    case 'list_favorites':
    case 'list_following_for_ui':
    case 'continue_watching':
    case 'list_history':
    case 'get_home':
    case 'list_downloads':
    case 'download_list':
    case 'list_plugins':
    case 'list_tvbox_sources':
    case 'get_source_health':
      return <dynamic>[];
    case 'total_unread':
    case 'continue_watching_count':
    case 'repair_library_covers':
      return 0;
    case 'remote_status_cmd':
      return <String, dynamic>{'enabled': false};
    case 'source_discovery_status':
      return <String, dynamic>{};
    case 'get_pref':
      return null;
    case 'get_prefs':
    case 'get_preferences':
    case 'get_settings':
    case 'pan_cleanup_temp':
    case 'end_yield_for_seek':
      return <String, dynamic>{};
    case 'save_progress':
      _progressWrites.add(Map<String, dynamic>.from(args ?? const {}));
      return <String, dynamic>{};
    case 'patch_progress_metadata':
      return <String, dynamic>{};
    default:
      _unexpectedCoreCalls.add(command);
      throw StateError('Unconfigured host command: $command');
  }
}

Future<void> _recordThroughProductionWriter(WidgetTester tester) async {
  await tester.runAsync(() async {
    final wrapped = await PlaybackDiskCache.wrap(
      sourceId: _provider,
      contentId: _content,
      episodeId: _episode,
      lineId: _line,
      episodeOrder: 14,
      recordResumeIdentity: true,
      url: _sourceUrl,
      kind: 'vod_hls',
      title: _title,
      episodeTitle: 'Episode 14',
    );
    expect(wrapped, _registeredUrl, reason: 'Accepted production wrap is required');
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    final file = File('${DiskCache.dataDir}/$_metadataName');
    expect(await file.exists(), isTrue, reason: 'Real writer file prerequisite');
    final text = await file.readAsString();
    final envelope = jsonDecode(text) as Map;
    expect(envelope['v'], 1);
    expect((envelope['data'] as Map)['schemaVersion'], 1);
    for (final privateValue in [_provider, _content, _episode, _sourceUrl, _title]) {
      expect(text.contains(privateValue), isFalse,
          reason: 'Metadata must not duplicate raw scope, URL or display title');
    }
    // Simulate a process restart: no handmade target JSON and no in-memory seed.
    PlaybackDiskCache.debugResetResumeMetadataForTest();
    final identity = await PlaybackDiskCache.lookupResumeIdentity(
      sourceId: _provider,
      contentId: _content,
      progress: const [_progress],
    );
    expect(identity, isNotNull, reason: 'Service must reconstruct only from disk + Progress');
    final persisted = identity!;
    expect(persisted.sourceId, _provider);
    expect(persisted.contentId, _content);
    expect(persisted.episodeId, _episode);
    expect(persisted.lineId, _line);
    expect(persisted.episodeOrder, 14);
    expect(persisted.title, _title);
    if (_selectedHistoryScenario) {
      for (final extra in [
        (episode: _otherProgress.episodeId!, line: 'actual-line-other', order: 1),
        (episode: _laterProgress.episodeId!, line: _line, order: 15),
      ]) {
        expect(await PlaybackDiskCache.wrap(
          sourceId: _provider, contentId: _content, episodeId: extra.episode,
          lineId: extra.line, episodeOrder: extra.order,
          url: _sourceUrl, kind: 'vod_hls', title: _title,
        ), _registeredUrl);
      }
      await PlaybackDiskCache.flushResumeMetadataWritesForTest();
      // This pre-existing conservative assertion must still pass after the fix.
      expect(await PlaybackDiskCache.lookupResumeIdentity(
        sourceId: _provider, contentId: _content,
        progress: const [_progress, _otherProgress, _laterProgress],
      ), isNull, reason: 'Work-only multi-line lookup must remain ambiguous');
    }
    PlaybackDiskCache.debugResetResumeMetadataForTest();
  });
  _cacheCalls.clear();
  _coreCalls.clear();
  _events.clear();
}

Widget _app() {
  final theme = AppTheme.themeFor(Brightness.dark);
  return MaterialApp(
    theme: theme,
    builder: (context, child) => AppThemeHost(
      data: theme,
      child: ToastHost(child: child ?? const SizedBox.shrink()),
    ),
    home: ShellPage(key: debugShellKey),
  );
}

Future<void> _disposeNativeHost(WidgetTester tester, NativePlayer? native) async {
  debugPlayerSetOpenForProbe(null);
  RemoteBridge.instance.stop();
  await tester.pumpWidget(const SizedBox.shrink());
  if (native != null) {
    await _waitFor(tester, () => native.disposed &&
        _createdHandles.every(_disposedHandles.contains), 'all native/video disposals');
    var unlocked = false;
    final barrier = NativePlayer.lock.synchronized(() async { unlocked = true; });
    await _waitFor(tester, () => unlocked, 'native disposal lock release');
    await barrier;
  }
  // Match the existing real native fixture's delayed disposal accounting.
  await tester.pump(const Duration(seconds: 6));
  for (var i = 0; i < 8; i++) {
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
    await tester.pump(const Duration(seconds: 1));
  }
  expect(tester.takeException(), isNull, reason: 'No swallowed teardown exception');
}

void main() {
  setUpAll(() {
    expect(Platform.environment['RUN_NATIVE_PLAYER_TESTS'], '1');
    final dll = File(Platform.environment['SOURIN_TEST_LIBMPV'] ??
        'build/windows/x64/libmpv/libmpv-2.dll');
    expect(dll.existsSync(), isTrue, reason: 'Real libmpv prerequisite');
    MediaKit.ensureInitialized(libmpv: dll.absolute.path);
  });

  for (final scenario in ['initial-hit', 'ffi-replacement', 'texture-replacement', 'same-tuple', 'selected-history', 'selected-missing', 'selected-duplicate', 'selected-offline-no-descriptor']) {
  final replaceDetail = scenario == 'ffi-replacement';
  final textureReplacement = scenario == 'texture-replacement';
  final sameTuple = scenario == 'same-tuple';
  final selectedFailure = const {
    'selected-missing', 'selected-duplicate', 'selected-offline-no-descriptor',
  }.contains(scenario);
  final selectedHistory = scenario == 'selected-history' || selectedFailure;
  final expectedSelectedError = switch (scenario) {
    'selected-missing' => '这条观看记录对应的剧集已不存在，请从作品卡片重新选择。',
    'selected-duplicate' => '这条观看记录对应多条线路，请从作品卡片重新选择。',
    _ => '暂时无法确认这条观看记录对应的剧集，请稍后重试。',
  };
  final changesTuple = replaceDetail || textureReplacement;
  final name = switch (scenario) {
    'selected-history' => 'clicked history episode reopens its exact cached line among multiple lines',
    'selected-missing' => 'clicked missing history episode stops before default playback with visible feedback',
    'selected-duplicate' => 'clicked ambiguous history episode stops before default playback with visible feedback',
    'selected-offline-no-descriptor' => 'clicked history episode without descriptor or details stops with visible feedback',
    'ffi-replacement' => 'real detail tuple replacement cancels the pending old cache request',
    'texture-replacement' => 'real detail tuple replacement cancels cache candidate awaiting native texture',
    'same-tuple' => 'real same-tuple detail preserves the pending cache request',
    _ => 'persisted identity reaches cache-only open through the real Shell card',
  };
  testWidgets(
    name,
    (tester) async {
      _cacheCalls.clear(); _coreCalls.clear(); _unexpectedCoreCalls.clear();
      _opens.clear(); _createdHandles.clear(); _disposedHandles.clear();
      _pushedHandles.clear(); _events.clear(); _observerArmed = false; _resolveCalls = 0;
      _progressWrites.clear();
      _selectedHistoryScenario = selectedHistory;
      _selectedFailureScenario = selectedFailure ? scenario : null;
      _detailReply = !selectedHistory && scenario != 'initial-hit'
          ? Completer<Map<String, dynamic>>() : null;
      _heldReopenReply = null; _heldReopenClock = null;
      _holdTextures = textureReplacement;
      final previousDataDir = DiskCache.dataDir;
      final previousScanRoot = CachePage.debugScanRootOverride;
      final previousTransport = SourinCore.debugCallAsyncTransport;
      final previousCacheTransport = PlaybackDiskCache.debugTransport;
      final previousResolve = SourinApi.debugResolveStreamFetcher;
      final previousSkipMarker = SourinApi.debugSkipMarkerFetcher;
      final previousSkipOpen = debugPlayerSkipOpenForProbe;
      Directory? artifacts;
      NativePlayer? native;
      var assertionsCompleted = false;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      try {
        print('HOST_DIAGNOSTIC stage=before_roots');
        await tester.runAsync(() async {
          final root = _artifactRoot.isEmpty ? Directory.systemTemp : Directory(_artifactRoot);
          await root.create(recursive: true);
          artifacts = await root.createTemp('shell-red-');
          final emptyDownloads = Directory('${artifacts!.path}/downloads-empty');
          await emptyDownloads.create();
          expect(await emptyDownloads.exists(), isTrue,
              reason: 'Isolated download scan root exists on disk');
          expect(await emptyDownloads.list().isEmpty, isTrue,
              reason: 'Isolated download scan directory starts genuinely empty');
          CachePage.debugScanRootOverride = emptyDownloads.path;

        });
        print('HOST_DIAGNOSTIC stage=roots_created');
        DiskCache.init(artifacts!.path);
        ClipDownloader.debugSetDataDir(artifacts!.path);
        await tester.runAsync(() async {
          expect(await ClipDownloader.dataDir(), artifacts!.path,
              reason: 'Native mpv-cache side effects must stay inside the batch root');
        });
        PlaybackDiskCache.debugResetResumeMetadataForTest();
        debugPlayerSkipOpenForProbe = true;
        RemoteBridge.instance.stop();
        SourinCore.debugCallAsyncTransport = _coreTransport;
        SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
        SourinApi.debugResolveStreamFetcher = (provider, id, {PlayRequest? req}) async {
          _resolveCalls++;
          _events.add('resolve-rejected');
          throw SourinCoreException('Controlled API is offline', 'network');
        };
        PlaybackDiskCache.debugTransport = (command, arguments) async {
          _cacheCalls.add((command: command, arguments: arguments));
          if (command == 'playback_cache_register') {
            _events.add('register');
            return {'cache_enabled': true, 'stage': 'registered', 'url': _registeredUrl};
          }
          if (command == 'playback_cache_reopen') {
            _events.add('reopen');
            expect(arguments, {'identity': {
              'source_id': _provider, 'content_id': _content,
              'episode_id': _episode, 'line_id': _line,
            }});
            if (replaceDetail || sameTuple) {
              expect(_heldReopenReply, isNull, reason: 'Hold exactly the original request once');
              _heldReopenReply = Completer<Map<String, dynamic>>();
              _heldReopenClock = Stopwatch()..start();
              _events.add('old-reopen-held');
              _detailReply!.complete(sameTuple ? _sameTupleDetail() : _replacementDetail());
              final reply = await _heldReopenReply!.future;
              _events.add('old-reopen-reply-delivered');
              return reply;
            }
            if (textureReplacement) _events.add('old-reopen-reply-delivered');
            return {'cache_hit': true, 'stage': 'cache_only',
              'kind': 'vod_hls', 'url': _cacheUrl};
          }
          throw StateError('Unconfigured cache command: $command');
        };
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_videoChannel, (call) async {
          if (call.method == 'VideoOutputManager.Create') {
            _createdHandles.add(call.arguments['handle'] as String);
            // Install at the real texture-creation seam, before its readiness
            // future can let prepareNativeMediaTransport reach the first open.
            _observerArmed = debugPlayerSetOpenForProbe((media, {required bool play}) async {
              _events.add('open');
              _opens.add((uri: media.uri,
                  headers: Map<String, String>.from(media.httpHeaders ?? const {}),
                  play: play));
            });
          } else if (call.method == 'VideoOutputManager.Dispose') {
            _disposedHandles.add(call.arguments['handle'] as String);
          }
          return null;
        });
        print('HOST_DIAGNOSTIC stage=scan_begin');
        await tester.runAsync(() async {
          expect(await scanCacheWorksAtRoot(), isEmpty,
              reason: 'Real production scanner stays inside the empty injected batch root');
        });
        print('HOST_DIAGNOSTIC stage=scan_complete');
        if (selectedFailure) {
          await tester.runAsync(() async {
            expect(await File('${DiskCache.dataDir}/$_metadataName').exists(), isFalse,
                reason: 'The no-descriptor scenario uses a genuinely empty isolated metadata directory');
          });
        } else {
          await _recordThroughProductionWriter(tester);
        }
        print('HOST_DIAGNOSTIC stage=${selectedFailure ? 'empty_descriptor_confirmed' : 'writer_complete'}');
        await tester.pumpWidget(_app());
        await tester.pump();
        RemoteBridge.instance.stop();
        await tester.pump(const Duration(milliseconds: 1500));
        expect(tester.takeException(), isNull);
        expect(_unexpectedCoreCalls, isEmpty, reason: 'No fixture setup failures');
        final shelf = tester.state<MyShelfState>(find.byType(MyShelf));
        if (selectedHistory) {
          shelf.debugSetData(tab: ShelfTab.history, history: const [_progress]);
        } else {
          shelf.debugSetData(tab: ShelfTab.following, following: const [Favorite(
            key: 'cached-entry-host:work-for-entry', provider: _provider,
            nativeId: _content, title: _title, following: true,
            lastEpisodeTitle: 'Episode 14', lastEpisodeCount: 14,
          )]);
        }
        await tester.pump();
        final cards = tester.widgetList<CompactShelfCard>(find.byType(CompactShelfCard))
            .where((card) => card.title == _title).toList();
        expect(cards, hasLength(1), reason: 'Current Home compact card must really exist');
        final beforeProgressCalls = _coreCalls.where((c) => c == 'list_all_progress').length;
        _events.add('card-callback');
        cards.single.onTap(); // Actual Home -> Shell callback, not a copied Nav.
        if (selectedFailure) {
          await _waitFor(tester, () =>
              _coreCalls.where((c) => c == 'list_all_progress').length > beforeProgressCalls &&
              debugShellKey.currentState!.debugResumeResolveInFlightCount == 0,
              'selected history resolver reaches a terminal state');
          await tester.pump();
          final unexpectedVideo = find.byType(Video);
          if (unexpectedVideo.evaluate().isNotEmpty) {
            native = tester.widget<Video>(unexpectedVideo).controller.player.platform as NativePlayer;
          }
          expect(find.byType(MediaPage, skipOffstage: false), findsNothing, reason:
              'BUSINESS_RED_SELECTED_FALLBACK: unconfirmed explicit episode must not start a default player');
          expect(find.text(expectedSelectedError), findsOneWidget, reason:
              'Rejected explicit selection must show user-visible feedback');
          expect(_opens, isEmpty);
          expect(_reopens, isEmpty);
          expect(_resolveCalls, 0);
          expect(_cacheCalls.where((c) => c.command == 'playback_cache_register'), isEmpty);
          expect(_unexpectedCoreCalls, isEmpty);
          expect(tester.takeException(), isNull);
          assertionsCompleted = true;
          return;
        }
        await _waitFor(tester, () => find.byType(Video).evaluate().isNotEmpty,
            'real MediaPage and NativePlayer mount after the card');
        final video = tester.widget<Video>(find.byType(Video));
        expect(video.controller.player.platform, isA<NativePlayer>());
        native = video.controller.player.platform as NativePlayer;
        if (replaceDetail || sameTuple) {
          // These results traverse the real DetailPage.onLoaded -> MediaSession.
          final expectedEpisode = sameTuple ? _episode : null;
          await _waitFor(tester, () => find.byType(DetailPage).evaluate().isNotEmpty &&
              tester.widget<DetailPage>(find.byType(DetailPage)).currentEpisodeId == expectedEpisode &&
              (sameTuple ? find.text(_sameTupleTitle).evaluate().isNotEmpty :
                  debugPlayerErrorForProbe() == '无法确认原线路上的剧集，请重新选集。'),
              'actual detail Future is rendered and current tuple is confirmed before cache release');
          expect(_events, contains('real-detail-future-await'));
          expect(_reopens, hasLength(1));
          expect(_opens, isEmpty, reason: 'A is genuinely held before release');
          expect(_heldReopenReply, isNotNull);
          expect(_heldReopenClock!.elapsed, lessThan(PlaybackDiskCache.reopenBudget),
              reason: 'Real detail must arrive within the unchanged native-reopen budget');
          _events.add(sameTuple ? 'actual-same-tuple-a-observed' : 'actual-tuple-b-observed');
          _heldReopenReply!.complete({
            'cache_hit': true, 'stage': 'cache_only',
            'kind': 'vod_hls', 'url': _cacheUrl,
          });
        }
        if (textureReplacement) {
          await _waitFor(tester, () => _events.contains('old-reopen-reply-delivered') &&
              debugPlayerAttemptSnapshotForProbe()?.phase == PlaybackAttemptPhase.connecting &&
              _createdHandles.isNotEmpty, 'cache A candidate reached guarded native preparation');
          expect(debugPlayerStartPlaybackCallsForProbe(), 1);
          expect(native!.videoControllerCompleter.isCompleted, isFalse,
              reason: 'The real SDK texture readiness is still held, not faked ready');
          expect(_opens, isEmpty);
          expect(_heldReopenReply, isNull, reason: 'This is after reopen, not the first FFI window');
          _events.add('texture-held-before-details');
          _detailReply!.complete(_replacementDetail());
          await _waitFor(tester, () => find.byType(DetailPage).evaluate().isNotEmpty &&
              tester.widget<DetailPage>(find.byType(DetailPage)).currentEpisodeId == null &&
              debugPlayerErrorForProbe() == '无法确认原线路上的剧集，请重新选集。',
              'unrelated line cannot replace A while native texture is pending');
          expect(native!.videoControllerCompleter.isCompleted, isFalse);
          expect(_opens, isEmpty);
          _events.add('actual-tuple-b-observed');
          _holdTextures = false;
          _events.add('real-texture-readiness-released');
          await tester.runAsync(_pushCreatedTextures);
        }
        await _waitFor(tester, () => native!.videoControllerCompleter.isCompleted,
            'real NativePlayer/controller initialization');
        expect(_observerArmed, isTrue, reason: 'First-open observer must be armed, not a skipped open');
        expect(_unexpectedCoreCalls, isEmpty, reason: 'Only intended API failure is admitted');
        expect(_coreCalls.where((c) => c == 'list_all_progress').length,
            greaterThan(beforeProgressCalls), reason: 'Card must reach production local-progress Nav');
        expect(find.byType(MediaPage, skipOffstage: false), findsOneWidget);
        if (!changesTuple) {
        // Baseline UI must reach this business assertion and fail with 0 vs 1.
        // The service/file/native prerequisites above have already been proved.
        expect(_reopens, hasLength(1), reason:
            'BUSINESS_RED_TARGET: persisted exact identity must reach Shell cache-only reopen');
        await _waitFor(tester, () => _opens.isNotEmpty, 'guarded initial cache-only open');
        expect(_opens, hasLength(1));
        expect(_opens.single.uri, _cacheUrl);
        expect(_opens.single.headers, isEmpty);
        expect(_opens.single.play, isTrue);
        expect(_resolveCalls, 0, reason: 'Strict initial cache-only hit needs no provider resolve');
        expect(_cacheCalls.where((c) => c.command == 'playback_cache_register'), isEmpty);
        expect(_events.indexOf('reopen'), lessThan(_events.indexOf('open')));
        // The right-side detail API can fail independently of cached playback.
        expect(_coreCalls.where((c) => c == 'get_detail'), isNotEmpty);
        expect(debugPlayerErrorForProbe(), isNull);
        expect(tester.takeException(), isNull);
        if (sameTuple) {
          expect(_events, contains('actual-same-tuple-a-observed'));
          expect(tester.widget<DetailPage>(find.byType(DetailPage)).currentEpisodeId, _episode);
          expect(debugPlayerAttemptSnapshotForProbe()?.phase, isNot(PlaybackAttemptPhase.cancelled),
              reason: 'A real same-tuple detail refresh must preserve the pending A request');
        }
        } else {
          await _waitFor(tester, () {
            final observed = debugPlayerAttemptSnapshotForProbe();
            return _events.contains('old-reopen-reply-delivered') &&
                (_opens.isNotEmpty ||
                  (observed?.phase == PlaybackAttemptPhase.cancelled &&
                    observed?.loading == false));
          }, 'released original request reaches observed old open or cancellation terminal');
          expect(_opens, isEmpty, reason:
              'BUSINESS_RED_TUPLE: old cache A must never open after actual tuple B');
          final terminal = debugPlayerAttemptSnapshotForProbe();
          expect(terminal?.phase, PlaybackAttemptPhase.cancelled);
          expect(terminal?.loading, isFalse, reason: 'Cancelled A must not leave a permanent spinner');
          expect(tester.widget<DetailPage>(find.byType(DetailPage)).currentEpisodeId,
              isNull, reason: 'A different line requires an explicit selection');
          expect(debugPlayerErrorForProbe(), '无法确认原线路上的剧集，请重新选集。');
          expect(_resolveCalls, 0, reason: 'Do not fallback-resolve the cancelled old A');
          expect(_progressWrites.where((p) => p['episode_id'] == _replacementEpisode), isEmpty,
              reason: 'An A completion must not create progress labelled as B');
          expect(_cacheCalls.where((c) => c.command == 'playback_cache_register'), isEmpty);
          expect(_reopens, hasLength(1));
          expect(tester.takeException(), isNull);
        }
        assertionsCompleted = true;
      } finally {
        _holdTextures = false;
        await tester.runAsync(_pushCreatedTextures);
        if (_detailReply != null && !_detailReply!.isCompleted) {
          _detailReply!.complete(_replacementDetail());
        }
        if (_heldReopenReply != null && !_heldReopenReply!.isCompleted) {
          _heldReopenReply!.complete({'cache_hit': false});
        }
        try {
          // Reopen may submit genuine advisory IO in this widget's FakeAsync
          // zone. Settle it while this zone can still pump, BEFORE root reset
          // and the next case; waiting in the next runAsync would strand it.
          var metadataSettled = false;
          Object? metadataDrainError;
          await tester.runAsync(() async {
            PlaybackDiskCache.flushResumeMetadataWritesForTest().then((_) {
              metadataSettled = true;
            }, onError: (Object error) {
              metadataDrainError = error;
              metadataSettled = true;
            });
          });
          await _waitFor(tester, () => metadataSettled,
              'real submitted metadata IO settles before widget/root teardown');
          expect(metadataDrainError, isNull, reason: 'Do not swallow metadata drain errors');
          await _disposeNativeHost(tester, native);
          if (artifacts != null && _artifactRoot.isNotEmpty) {
            await tester.runAsync(() => File('${artifacts!.path}/trace.json').writeAsString(
                const JsonEncoder.withIndent('  ').convert({
                  'classification': 'production-host-component-not-decoded',
                  'assertionsCompleted': assertionsCompleted,
                  'scenario': scenario,
                  'heldReopenMs': _heldReopenClock?.elapsedMilliseconds,
                  'progressWrites': _progressWrites,
                  'cacheCalls': _cacheCalls.map((c) => {'command': c.command,
                      'arguments': c.arguments}).toList(),
                  'coreCalls': _coreCalls, 'unexpectedCoreCalls': _unexpectedCoreCalls,
                  'events': _events, 'resolveCalls': _resolveCalls,
                  'observerArmed': _observerArmed,
                  'opens': _opens.map((o) => {'uri': o.uri, 'headers': o.headers,
                      'play': o.play}).toList(),
                  'createdHandles': _createdHandles, 'disposedHandles': _disposedHandles,
                })));
          }
        } finally {
          RemoteBridge.instance.stop();
          debugPlayerSkipOpenForProbe = previousSkipOpen;
          PlaybackDiskCache.debugTransport = previousCacheTransport;
          SourinCore.debugCallAsyncTransport = previousTransport;
          SourinApi.debugResolveStreamFetcher = previousResolve;
          SourinApi.debugSkipMarkerFetcher = previousSkipMarker;
          PlaybackDiskCache.debugResetResumeMetadataForTest();
          DiskCache.debugResetForTest(previousDataDir);
          // Reset the private injected cache only AFTER every native teardown.
          // Do not call dataDir() here: that would resolve a personal profile.
          ClipDownloader.debugSetDataDir(null);
          CachePage.debugScanRootOverride = previousScanRoot;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(_videoChannel, null);
          tester.view.reset();
          _detailReply = null; _heldReopenReply = null; _heldReopenClock = null;
          _holdTextures = false;
          _selectedHistoryScenario = false;
          _selectedFailureScenario = null;
          if (artifacts != null && _artifactRoot.isEmpty) {
            await tester.runAsync(() => artifacts!.delete(recursive: true));
          }
        }
      }
    },
  );
  }
}

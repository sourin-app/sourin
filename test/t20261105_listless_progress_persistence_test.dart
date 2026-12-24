@Tags(['native-media'])
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart' show Video;
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/media_session.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';

const _oldProvider = 'old-listless-fixture';
const _oldContentId = 'old-share';
const _oldEpisodeId = 'old-fixture::episode:old-file';
const _oldEpisodeTitle = 'Old file.mp4';
const _newProvider = 'new-listless-fixture';
const _newContentId = 'new-share';
const _newEpisodeId = 'new-fixture::episode:selected-file';
const _newEpisodeTitle = 'Selected file.mp4';
const _otherFiles = [
  Episode(
    id: 'new-fixture::episode:other-file',
    title: 'Other file.mp4',
    index: 0,
    flag: 'main',
  ),
];
const _stream = [
  {'url': 'https://fixture.invalid/current.m3u8', 'kind': 'hls'},
];

final _writes = <Map<String, dynamic>>[];
final _stored = <String, Map<String, dynamic>>{};
final _requests = <Map<String, dynamic>>[];
const _videoChannel = MethodChannel('com.alexmercerind/media_kit_video');
final _createdHandles = <String>[];
final _pushedHandles = <String>{};
final _nativePlayers = Expando<NativePlayer>();

Future<void> _pushTextures() async {
  for (final handle in _createdHandles.toList()) {
    if (!_pushedHandles.add(handle)) continue;
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          _videoChannel.name,
          _videoChannel.codec.encodeMethodCall(
            MethodCall('VideoOutput.Resize', {
              'handle': int.parse(handle),
              'id': 7,
              'rect': const {'left': 0.0, 'top': 0.0, 'width': 0.0, 'height': 0.0},
            }),
          ),
          null,
        );
  }
}

Future<void> _dispose(WidgetTester t) async {
  final native = _nativePlayers[t];
  await t.pumpWidget(const SizedBox.shrink());
  final wait = Stopwatch()..start();
  var unlocked = native == null;
  final barrier = native == null
      ? Future<void>.value()
      : NativePlayer.lock.synchronized(() async {
          unlocked = true;
        });
  while ((native?.disposed == false || !unlocked) &&
      wait.elapsed < const Duration(seconds: 10)) {
    await t.pump();
    await t.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
  }
  expect(native?.disposed ?? true, isTrue);
  expect(unlocked, isTrue);
  await barrier;
  await t.pump(const Duration(seconds: 6));
  for (var i = 0; i < 10; i++) {
    await t.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
    await t.pump(const Duration(seconds: 1));
  }
}

Future<void> _advance(WidgetTester t) async {
  for (var i = 0; i < 5; i++) {
    await t.pump(const Duration(milliseconds: 100));
    await t.runAsync(() async {
      await _pushTextures();
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
  }
}

Future<MediaSession> _mount(
  WidgetTester t, {
  String? episodeId = _oldEpisodeId,
  String? episodeTitle = _oldEpisodeTitle,
}) async {
  await t.binding.setSurfaceSize(const Size(1280, 800));
  addTearDown(() => t.binding.setSurfaceSize(null));
  addTearDown(() async {
    if (find.byType(PlayerPage).evaluate().isNotEmpty) await _dispose(t);
  });
  await t.pumpWidget(
    MaterialApp(
      home: PlayerPage(
        provider: _oldProvider,
        id: _oldContentId,
        title: 'Old share',
        episodeId: episodeId,
        episodeTitle: episodeTitle,
      ),
    ),
  );
  await _advance(t);
  final native =
      t.widget<Video>(find.byType(Video)).controller.player.platform
          as NativePlayer;
  _nativePlayers[t] = native;
  final wait = Stopwatch()..start();
  while (!native.videoControllerCompleter.isCompleted &&
      wait.elapsed < const Duration(seconds: 10)) {
    await _advance(t);
  }
  expect(native.videoControllerCompleter.isCompleted, isTrue);
  return (t.state(find.byType(PlayerPage)) as dynamic) as MediaSession;
}

Future<void> _replace(WidgetTester t, MediaSession session) async {
  await session.applySession(
    const PlayRequestData(
      provider: _newProvider,
      id: _newContentId,
      title: 'New share',
      episodeId: _newEpisodeId,
      episodeTitle: _newEpisodeTitle,
    ),
  );
  await _advance(t);
  expect(session.currentEpisodeId, _newEpisodeId);
}

Future<Map<String, dynamic>> _saveCurrent() async {
  _writes.clear();
  expect(
    await debugPlayerSaveProgressForProbe(
      duration: const Duration(seconds: 1800),
      position: const Duration(seconds: 123),
    ),
    isTrue,
  );
  expect(_writes, hasLength(1));
  return _writes.single;
}

void main() {
  setUpAll(() {
    final dll = File('build/windows/x64/libmpv/libmpv-2.dll');
    if (dll.existsSync()) MediaKit.ensureInitialized(libmpv: dll.absolute.path);
  });
  setUp(() {
    _createdHandles.clear();
    _pushedHandles.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_videoChannel, (call) async {
          if (call.method == 'VideoOutputManager.Create') {
            _createdHandles.add(call.arguments['handle'] as String);
          }
          return null;
        });
    _writes.clear();
    _stored.clear();
    _requests.clear();
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = true;
    SourinApi.debugResolveStreamFetcher = null;
    SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      if (cmd == 'resolve_stream') {
        _requests.add(Map<String, dynamic>.from(args!));
        return _stream;
      }
      if (cmd == 'save_progress') {
        final saved = Map<String, dynamic>.from(args!);
        _writes.add(saved);
        final provider = saved['provider'] as String;
        final id = saved['id'] as String;
        _stored['$provider:$id'] = Progress(
          key: 'opaque-fixture-progress',
          provider: provider,
          nativeId: id,
          title: saved['title'] as String,
          cover: saved['cover'] as String?,
          episodeId: saved['episode_id'] as String?,
          episodeTitle: saved['episode_title'] as String?,
          position: (saved['position'] as num).toInt(),
          duration: (saved['duration'] as num).toInt(),
          updatedAt: 1,
        ).toJson();
        return null;
      }
      if (cmd == 'get_progress') {
        return _stored['${args!['provider']}:${args['id']}'];
      }
      throw SourinCoreException('isolated fixture has no data', 'other');
    };
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_videoChannel, null);
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = false;
    SourinApi.debugResolveStreamFetcher = null;
    SourinApi.debugSkipMarkerFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
    _writes.clear();
    _stored.clear();
    _requests.clear();
  });

  testWidgets('listless replacement persists and resumes its own file', (
    t,
  ) async {
    final session = await _mount(t);
    await _replace(t, session);
    final saved = await _saveCurrent();
    expect(saved['provider'], _newProvider);
    expect(saved['id'], _newContentId);
    expect(saved['episode_id'], _newEpisodeId);
    expect(saved['episode_title'], _newEpisodeTitle);
    final progress = await SourinApi.getProgress(_newProvider, _newContentId);
    expect(progress?.episodeId, _newEpisodeId);
    expect(progress?.episodeTitle, _newEpisodeTitle);
    expect(progress?.position, 123);
    expect(debugPlayerResetResumeGuardForProbe(), isTrue);
    expect(await debugPlayerPrepareResumeForProbe(), isTrue);
    expect(debugPlayerPendingSeekForProbe(), const Duration(seconds: 123));
    await _dispose(t);
    expect(t.takeException(), isNull);
  });

  testWidgets('a disappeared explicit file keeps its persisted identity', (
    t,
  ) async {
    final session = await _mount(t);
    await _replace(t, session);
    session.updateEpisodes(_otherFiles);
    await _advance(t);
    expect(session.currentEpisodeId, _newEpisodeId);
    final saved = await _saveCurrent();
    expect(saved['provider'], _newProvider);
    expect(saved['id'], _newContentId);
    expect(saved['episode_id'], _newEpisodeId);
    expect(saved['episode_title'], _newEpisodeTitle);
    expect(saved['episode_id'], isNot(_otherFiles.first.id));
    await _dispose(t);
    expect(t.takeException(), isNull);
  });

  for (final initiallyListed in [false, true]) {
    testWidgets(
      'missing ordinary episode retains identity after catalogue backfill '
      '(initiallyListed=$initiallyListed)',
      (t) async {
        const current = Episode(
          id: 'a36', title: 'Episode 36', index: 35, flag: 'A',
        );
        const other = Episode(
          id: 'a1', title: 'Episode 1', index: 0, flag: 'A',
        );
        final session = await _mount(t);
        await session.applySession(PlayRequestData(
          provider: _newProvider,
          id: _newContentId,
          title: 'Ordinary series',
          episodeId: current.id,
          episodeTitle: current.title,
          sourceCode: 'A',
          episodes: initiallyListed ? const [current, other] : const [],
        ));
        await _advance(t);
        final starts = debugPlayerStartPlaybackCallsForProbe();
        final generation = debugPlayerSessionGenForProbe();
        final requests = _requests.length;
        final reported = <String?>[];
        session.onEpisodeChanged = reported.add;

        session.updateEpisodes(const [other]);
        await _advance(t);
        expect(session.currentEpisodeId, current.id);
        expect(reported, [current.id]);
        expect(_requests, hasLength(requests));
        expect(debugPlayerStartPlaybackCallsForProbe(), starts);
        expect(debugPlayerSessionGenForProbe(), generation);
        final saved = await _saveCurrent();
        expect(saved['episode_id'], current.id);
        expect(saved['episode_title'], current.title);
        expect(saved['position'], 123);
        final topBar = find.byWidgetPredicate(
          (widget) => widget.runtimeType.toString() == '_TopBar',
        );
        expect(find.descendant(of: topBar, matching: find.text(current.title)),
            findsOneWidget);

        // A later catalogue can restore the original row without reopening.
        session.updateEpisodes(const [other, current]);
        await _advance(t);
        expect(session.currentEpisodeId, current.id);
        expect(debugPlayerEpisodeIndexForProbe(), 1);
        expect(_requests, hasLength(requests));
        expect(debugPlayerStartPlaybackCallsForProbe(), starts);
        await _dispose(t);
        expect(t.takeException(), isNull);
      },
    );
  }

  testWidgets('listless replacement renders its file title in the top bar', (
    t,
  ) async {
    final session = await _mount(t);
    final topBar = find.byWidgetPredicate(
      (widget) => widget.runtimeType.toString() == '_TopBar',
    );
    expect(topBar, findsOneWidget);
    expect(
      find.descendant(of: topBar, matching: find.text(_oldEpisodeTitle)),
      findsOneWidget,
    );
    await _replace(t, session);
    expect(
      find.descendant(of: topBar, matching: find.text(_newEpisodeTitle)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: topBar, matching: find.text(_oldEpisodeTitle)),
      findsNothing,
    );
    await _dispose(t);
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'an empty alternate source keeps the current file until a new session is chosen',
    (t) async {
      final session = await _mount(t, episodeId: null, episodeTitle: null);
      await _replace(t, session);
      const provider = 'empty-source-fixture';
      const id = 'empty-source-item';
      expect(
        await debugPlayerApplySwitchForProbe(
          provider: provider,
          id: id,
          detail: const MediaDetail(id: id, title: 'New share'),
        ),
        isTrue,
      );
      await _advance(t);
      expect(_requests.last['provider'], _newProvider);
      expect(session.currentEpisodeId, _newEpisodeId);
      expect(debugPlayerSessionKeyForProbe(), '$_newProvider:$_newContentId');

      // Explicitly opening a different work is not a same-episode source switch.
      await session.applySession(const PlayRequestData(
        provider: provider, id: id, title: 'Empty source',
      ));
      await _advance(t);
      expect(_requests.last['provider'], provider);
      expect(_requests.last['id'], id);
      final request = Map<String, dynamic>.from(_requests.last['req'] as Map);
      expect(request['episode_id'], isNull);
      expect(request['episode_title'], isNull);
      expect(session.currentEpisodeId, isNull);
      final saved = await _saveCurrent();
      expect(saved['provider'], provider);
      expect(saved['id'], id);
      expect(saved['episode_id'], isNull);
      expect(saved['episode_title'], isNull);
      await _dispose(t);
      expect(t.takeException(), isNull);
    },
  );
}

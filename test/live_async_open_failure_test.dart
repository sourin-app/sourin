import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/models.dart' show StreamCandidate;
import 'package:sourin_spike/core/models.dart' show ProxyConfig, ProxyMode, ProxyScope;
import 'package:sourin_spike/core/sourin_api.dart' show ProxyCache, SourinApi;
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/live_embedded_player.dart';

import 'support/live_selection_fixture.dart';

class _Streams extends Fake implements PlayerStream {
  final errors = StreamController<String>.broadcast();
  final positions = StreamController<Duration>.broadcast();
  final completions = StreamController<bool>.broadcast();
  @override
  Stream<String> get error => errors.stream;
  @override
  Stream<Duration> get position => positions.stream;
  @override
  Stream<bool> get completed => completions.stream;
}

class _NativeBoundary extends Fake implements Player {
  @override
  final _Streams stream = _Streams();
  final opened = <String>[];
  int stops = 0;
  PlayerState _state = const PlayerState();
  @override
  PlatformPlayer? get platform => null;
  @override
  PlayerState get state => _state;
  @override
  Future<void> open(Playable media, {bool play = true}) async {
    final item = media as Media;
    opened.add(item.uri);
    _state = _state.copyWith(
      playlist: Playlist([item], index: 0),
      completed: false,
    );
  }
  @override
  Future<void> play() async {}
  @override
  Future<void> stop() async => stops++;
  @override
  Future<void> setVolume(double value) async {}
  @override
  Future<void> dispose() async {
    await stream.errors.close();
    await stream.positions.close();
    await stream.completions.close();
  }

  void finish() {
    _state = _state.copyWith(completed: true);
    stream.completions.add(true);
  }

  void progress(int milliseconds, {bool video = true}) {
    _state = _state.copyWith(videoParams: video ? const VideoParams(dw: 1280) : const VideoParams());
    stream.positions.add(Duration(milliseconds: milliseconds));
  }
}

const _first = StreamCandidate(url: 'https://fixture.invalid/first.m3u8');
const _second = StreamCandidate(url: 'http://127.0.0.1:18080/second.m3u8');
const _nonCanonical = StreamCandidate(
  url: 'https://FIXTURE.invalid:443/live.flv?ticket=a%2fb',
);

class _Scene {
  _Scene({StreamCandidate initial = _first}) : selected = ValueNotifier(initial);

  final key = GlobalKey<LiveEmbeddedPlayerState>();
  final ValueNotifier<StreamCandidate?> selected;
  final player = _NativeBoundary();
  final errors = <String>[];
  final recovered = <String>[];
  final startupFailures = <String>[];

  Future<void> mount(WidgetTester tester) async {
    final theme = AppTheme.themeFor(Brightness.dark);
    await tester.pumpWidget(MaterialApp(
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: Scaffold(body: ValueListenableBuilder<StreamCandidate?>(
        valueListenable: selected,
        builder: (_, stream, __) => LiveEmbeddedPlayer(
          key: key,
          stream: stream,
          streamProvider: 'feiqiu-fixture',
          title: 'Channel',
          onError: errors.add,
          onPlaybackProgress: recovered.add,
          onStartupOpenFailure: (url) {
            startupFailures.add(url);
            return false;
          },
        ),
      )),
    ));
    key.currentState!.attachPlayerForTest(player, observeErrors: true);
    await key.currentState!.retry();
    await tester.pump();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
      selected.dispose();
      expect(tester.takeException(), isNull);
    });
  }

  Future<void> emit(WidgetTester tester, String message) async {
    player.stream.errors.add(message);
    await tester.pump();
  }
}

void main() {
  setUp(() => debugSkipPlayerCreation = true);
  tearDown(() => debugSkipPlayerCreation = false);

  testWidgets('RTMP is blocked before native open, including retry and switch', (tester) async {
    const rtmp = StreamCandidate(url: 'rtmp://fixture.invalid/live/one');
    ProxyCache.reset();
    addTearDown(ProxyCache.reset);
    ProxyCache.overrideFetchers(configs: () async => {
      '__global__': const ProxyConfig(mode: ProxyMode.system, scope: ProxyScope.all),
    });
    final scene = _Scene(initial: rtmp);
    await scene.mount(tester);
    expect(scene.player.opened, isEmpty);
    expect(find.textContaining(SourinApi.liveRtmpProxyMessage), findsOneWidget);
    await scene.key.currentState!.retry();
    expect(scene.player.opened, isEmpty);
    scene.selected.value = _second;
    await tester.pump();
    await tester.pump();
    expect(scene.player.opened, [_second.url]);
    scene.selected.value = rtmp;
    await tester.pump();
    await tester.pump();
    expect(scene.player.opened, [_second.url]);
  });

  testWidgets('enabling an all-traffic proxy stops the current RTMP stream', (tester) async {
    const rtmp = StreamCandidate(url: 'rtmp://fixture.invalid/live/one');
    ProxyCache.reset();
    addTearDown(ProxyCache.reset);
    var config = const ProxyConfig(mode: ProxyMode.system, scope: ProxyScope.apiOnly);
    ProxyCache.overrideFetchers(configs: () async => {'__global__': config});
    final scene = _Scene(initial: rtmp);
    await scene.mount(tester);
    expect(scene.player.opened, [rtmp.url]);
    final stopsBefore = scene.player.stops;
    config = const ProxyConfig(mode: ProxyMode.system, scope: ProxyScope.all);
    ProxyCache.invalidate();
    await tester.pump();
    await tester.pump();
    expect(scene.player.stops, stopsBefore + 1);
    expect(find.textContaining(SourinApi.liveRtmpProxyMessage), findsOneWidget);
  });

  testWidgets('live page tries each remaining line once on startup failure', (tester) async {
    final scene = LiveSelectionScene();
    final held = scene.holdStream(selectionProvider, selectionA);
    await scene.mount(tester, initialStreamHeld: true);
    final initial = selectionUrl(selectionProvider, selectionA);
    final backup = selectionUrl(selectionProvider, selectionA, 'backup');
    await scene.complete(tester, held, [
      {'url': initial, 'kind': 'hls', 'label': 'First'},
      {'url': initial, 'kind': 'hls', 'label': 'Duplicate'},
      {'url': backup, 'kind': 'hls', 'label': 'Backup'},
    ]);
    final native = _NativeBoundary();
    final embed = tester.state<LiveEmbeddedPlayerState>(find.byType(LiveEmbeddedPlayer));
    embed.attachPlayerForTest(native, observeErrors: true);
    await embed.retry();
    expect(native.opened, [initial]);

    native.stream.errors.add('Failed to open $initial.');
    await scene.drain(tester);
    expect(native.opened, [initial, backup]);
    expect(scene.streamUrl(tester), backup);
    expect(find.textContaining('线路打开失败'), findsNothing);
    expect(scene.streamRequests, hasLength(1));

    native.stream.errors.add('Failed to open $initial.');
    await scene.drain(tester);
    expect(find.textContaining('线路打开失败'), findsNothing);
    native.stream.errors.add('Failed to open $backup.');
    await scene.drain(tester);
    expect(native.opened, [initial, backup]);
    expect(find.textContaining('线路打开失败'), findsOneWidget);
  });

  for (final mode in ['auto', 'manual', 'paused', 'pause-pending']) {
    testWidgets('live EOF after playback advances: $mode', (tester) async {
      final scene = LiveSelectionScene();
      final held = scene.holdStream(selectionProvider, selectionA);
      await scene.mount(tester, initialStreamHeld: true);
      final initial = selectionUrl(selectionProvider, selectionA);
      final backup = selectionUrl(selectionProvider, selectionA, 'backup');
      await scene.complete(tester, held, [
        {'url': initial, 'kind': 'hls', 'label': 'First'},
        {'url': initial, 'kind': 'hls', 'label': 'Duplicate'},
        {'url': backup, 'kind': 'hls', 'label': 'Backup'},
      ]);
      final target = find.byType(LiveEmbeddedPlayer);
      final native = _NativeBoundary();
      final embed = tester.state<LiveEmbeddedPlayerState>(target);
      embed.attachPlayerForTest(native, observeErrors: true);
      await embed.retry();
      final player = tester.widget<LiveEmbeddedPlayer>(target);
      if (mode == 'manual') {
        if (player.lineOptions.length >= 2) {
          player.onLineChanged!(player.lineOptions.last);
        } else {
          player.onQualityChanged!(player.qualityOptions.last);
        }
        await scene.drain(tester);
      }
      Future<void> advance() async {
        for (final position in [41, 83, 4053]) {
          native.progress(position);
          await tester.pump();
        }
      }

      await advance();
      if (mode == 'paused') player.onUserPause!(true);
      if (mode == 'pause-pending') {
        player.onUserPauseRequestChanged!(true, settled: false);
      }
      native.finish();
      await scene.drain(tester);
      if (mode == 'auto') {
        expect(scene.streamUrl(tester), backup);
        expect(find.text('直播线路已中断'), findsNothing);
        native.stream.completions.add(true);
        await scene.drain(tester);
        expect(find.text('直播线路已中断'), findsNothing);
        await advance();
        native.finish();
        await scene.drain(tester);
      }
      final switched = mode == 'auto' || mode == 'manual';
      expect(native.opened, [initial, if (switched) backup]);
      expect(scene.streamUrl(tester), switched ? backup : initial);
      expect(scene.streamRequests, hasLength(1));
      expect(find.text('直播线路已中断'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
    });
  }

  for (final completionFirst in [false, true]) {
    final order = completionFirst ? 'EOF before position' : 'position before EOF';
    Future<void> earlyEof(WidgetTester tester, _NativeBoundary native) async {
      if (completionFirst) {
        native.finish();
        await tester.pump();
        expect(find.text('直播线路已中断'), findsNothing);
        native.progress(106);
      } else {
        native.progress(106);
        await tester.pump();
        native.finish();
      }
    }

    testWidgets('$order tries the backup once and refreshes exhausted lines on retry', (tester) async {
      final scene = LiveSelectionScene();
      final held = scene.holdStream(selectionProvider, selectionA);
      await scene.mount(tester, initialStreamHeld: true);
      final initial = selectionUrl(selectionProvider, selectionA);
      final backup = selectionUrl(selectionProvider, selectionA, 'backup');
      await scene.complete(tester, held, [
        ...selectionStream(selectionProvider, selectionA),
        ...selectionStream(selectionProvider, selectionA, 'backup'),
      ]);
      final native = _NativeBoundary();
      final embed = tester.state<LiveEmbeddedPlayerState>(find.byType(LiveEmbeddedPlayer));
      embed.attachPlayerForTest(native, observeErrors: true);
      await embed.retry();
      await earlyEof(tester, native);
      await scene.drain(tester);
      expect(native.opened, [initial, backup]);
      expect(find.text('直播线路已中断'), findsNothing);
      expect(scene.streamRequests, hasLength(1));

      await earlyEof(tester, native);
      await scene.drain(tester);
      expect(native.opened, [initial, backup]);
      expect(find.text('直播线路已中断'), findsOneWidget);
      await tester.tap(find.text('重试'));
      await tester.pump(const Duration(milliseconds: 350));
      await scene.drain(tester);
      expect(scene.streamRequests, hasLength(2));
      expect(native.opened, [initial, backup, initial]);
      expect(find.text('直播线路已中断'), findsNothing);
    });

    testWidgets('$order on a manual line does not select a different line', (tester) async {
      final scene = LiveSelectionScene();
      final held = scene.holdStream(selectionProvider, selectionA);
      await scene.mount(tester, initialStreamHeld: true);
      final initial = selectionUrl(selectionProvider, selectionA);
      final backup = selectionUrl(selectionProvider, selectionA, 'backup');
      await scene.complete(tester, held, [
        ...selectionStream(selectionProvider, selectionA),
        ...selectionStream(selectionProvider, selectionA, 'backup'),
      ]);
      final target = find.byType(LiveEmbeddedPlayer);
      final embed = tester.state<LiveEmbeddedPlayerState>(target);
      final native = _NativeBoundary();
      embed.attachPlayerForTest(native, observeErrors: true);
      await embed.retry();
      final player = tester.widget<LiveEmbeddedPlayer>(target);
      if (player.lineOptions.length >= 2) {
          player.onLineChanged!(player.lineOptions.last);
        } else {
          player.onQualityChanged!(player.qualityOptions.last);
        }
      await scene.drain(tester);
      expect(scene.streamUrl(tester), backup);

      await earlyEof(tester, native);
      await scene.drain(tester);
      expect(native.opened, [initial, backup]);
      expect(scene.streamUrl(tester), backup);
      expect(find.text('直播线路已中断'), findsOneWidget);
    });
  }

  testWidgets('pending EOF cannot cross a same-URL retry or a completion reset', (tester) async {
    final scene = _Scene();
    await scene.mount(tester);
    scene.player.finish();
    await tester.pump();
    await scene.key.currentState!.retry();
    scene.player._state = scene.player.state.copyWith(completed: true);
    scene.player.progress(106);
    await tester.pump();
    expect(scene.startupFailures, isEmpty);

    await scene.key.currentState!.retry();
    scene.player.finish();
    await tester.pump();
    scene.player.progress(0);
    scene.player.progress(106, video: false);
    await tester.pump();
    expect(scene.startupFailures, isEmpty);
    scene.player._state = scene.player.state.copyWith(completed: false);
    scene.player.stream.completions.add(false);
    await tester.pump();
    scene.player._state = scene.player.state.copyWith(completed: true);
    scene.player.progress(107);
    await tester.pump();
    expect(scene.startupFailures, isEmpty);
    expect(scene.errors, isEmpty);
  });

  testWidgets('early EOF requires decoded evidence from the current open of the same URL', (tester) async {
    final scene = _Scene();
    await scene.mount(tester);
    final oldPlaylist = scene.player.state.playlist;
    await scene.key.currentState!.retry();
    final current = scene.player.state.playlist;
    scene.player._state = scene.player.state.copyWith(playlist: oldPlaylist);
    scene.player.progress(67);
    await tester.pump();
    scene.player.finish();
    await tester.pump();
    scene.player._state = scene.player.state.copyWith(playlist: current);
    scene.player.finish();
    await tester.pump();
    expect(scene.startupFailures, isEmpty);
    expect(scene.errors, isEmpty);

    scene.player._state = scene.player.state.copyWith(completed: false);
    scene.player.progress(68);
    await tester.pump();
    scene.player.stream.completions.add(true);
    await tester.pump();
    expect(scene.startupFailures, isEmpty);
    scene.player.finish();
    await tester.pump();
    expect(scene.startupFailures, [_first.url]);
    expect(scene.errors, ['直播线路已中断']);
  });

  for (final manual in [false, true]) {
    testWidgets('keeps a ${manual ? 'manually selected' : 'playing'} line on failure', (tester) async {
      final scene = LiveSelectionScene();
      final held = scene.holdStream(selectionProvider, selectionA);
      await scene.mount(tester, initialStreamHeld: true);
      final initial = selectionUrl(selectionProvider, selectionA);
      final backup = selectionUrl(selectionProvider, selectionA, 'backup');
      await scene.complete(tester, held, [
        ...selectionStream(selectionProvider, selectionA),
        ...selectionStream(selectionProvider, selectionA, 'backup'),
      ]);
      final target = find.byType(LiveEmbeddedPlayer);
      final embed = tester.state<LiveEmbeddedPlayerState>(target);
      final native = _NativeBoundary();
      embed.attachPlayerForTest(native, observeErrors: true);
      await embed.retry();

      if (manual) {
        final player = tester.widget<LiveEmbeddedPlayer>(target);
        if (player.lineOptions.length >= 2) {
          player.onLineChanged!(player.lineOptions.last);
        } else {
          player.onQualityChanged!(player.qualityOptions.last);
        }
        await scene.drain(tester);
      } else {
        native.progress(100);
        await tester.pump();
        native.progress(200);
        await tester.pump();
      }
      final active = manual ? backup : initial;
      native.stream.errors.add('Failed to open $active.');
      await scene.drain(tester);
      expect(scene.streamUrl(tester), active);
      expect(native.opened, [initial, if (manual) backup]);
      expect(find.textContaining('线路打开失败'), findsOneWidget);
    });
  }

  testWidgets('asynchronous open failure ends loading and retry opens again', (tester) async {
    final scene = _Scene();
    await scene.mount(tester);
    expect(scene.player.opened, [_first.url]);
    await scene.emit(tester, 'Failed to open ${_first.url}.');
    expect(scene.errors, hasLength(1));
    expect(find.textContaining('线路打开失败'), findsOneWidget);
    expect(find.text('正在加载直播画面…'), findsNothing);
    await tester.tap(find.text('重试'));
    await tester.pump();
    expect(scene.player.opened, [_first.url, _first.url]);
    expect(find.textContaining('线路打开失败'), findsNothing);
  });

  testWidgets('decoder fallback logs do not cover a recovering live stream', (tester) async {
    final scene = _Scene();
    await scene.mount(tester);
    await scene.emit(tester, 'Failed to allocate AVHWDeviceContext.');
    await scene.emit(tester, 'tcp: Connection reset by peer');
    expect(scene.errors, isEmpty);
    expect(find.textContaining('线路打开失败'), findsNothing);
  });

  testWidgets('RTMP switch and retry open fresh addresses for the chosen line', (tester) async {
    ProxyCache.reset();
    addTearDown(ProxyCache.reset);
    ProxyCache.overrideFetchers(configs: () async => {});
    final scene = LiveSelectionScene();
    final initial = scene.holdStream(selectionProvider, selectionA);
    await scene.mount(tester, initialStreamHeld: true);
    const first = 'rtmp://fixture.invalid/live/main';
    const oldLine = 'rtmp://fixture.invalid/live/alternate?revision=old';
    const freshLine = 'rtmp://fixture.invalid/live/alternate?revision=fresh';
    const retryLine = 'rtmp://fixture.invalid/live/alternate?revision=retry';
    await scene.complete(tester, initial, [
      {'url': first, 'label': 'Main'},
      {'url': oldLine, 'label': 'Alternate'},
    ]);
    final target = find.byType(LiveEmbeddedPlayer);
    final embed = tester.state<LiveEmbeddedPlayerState>(target);
    final native = _NativeBoundary();
    embed.attachPlayerForTest(native, observeErrors: true);
    await embed.retry();
    final widget = tester.widget<LiveEmbeddedPlayer>(target);
    final missingLine = scene.holdStream(selectionProvider, selectionA);
    if (widget.lineOptions.length >= 2) {
      widget.onLineChanged!(widget.lineOptions.last);
    } else {
      widget.onQualityChanged!(widget.qualityOptions.last);
    }
    await scene.drain(tester);
    await scene.complete(tester, missingLine, [
      {'url': first, 'label': 'Main'},
    ]);
    expect(find.text('所选线路暂不可用'), findsOneWidget);
    expect(scene.streamUrl(tester), first);
    expect(native.opened, [first]);

    final failedSwitch = scene.holdStream(selectionProvider, selectionA);
    if (widget.lineOptions.length >= 2) {
      widget.onLineChanged!(widget.lineOptions.last);
    } else {
      widget.onQualityChanged!(widget.qualityOptions.last);
    }
    await scene.drain(tester);
    await scene.complete(tester, failedSwitch, null, failure: true);
    expect(find.textContaining('切换线路失败'), findsOneWidget);
    expect(scene.streamUrl(tester), first);
    expect(native.opened, [first]);

    final switchRequest = scene.holdStream(selectionProvider, selectionA);
    if (widget.lineOptions.length >= 2) {
      widget.onLineChanged!(widget.lineOptions.last);
    } else {
      widget.onQualityChanged!(widget.qualityOptions.last);
    }
    await scene.drain(tester);
    expect(switchRequest.entered, isTrue);
    expect(native.opened, [first]);
    await scene.complete(tester, switchRequest, [
      {'url': first, 'label': 'Main'},
      {'url': freshLine, 'label': 'Alternate'},
    ]);
    expect(scene.streamUrl(tester), freshLine);
    expect(find.textContaining('切换线路失败'), findsNothing);
    expect(native.opened, [first, freshLine]);

    native.stream.errors.add('Failed to open $freshLine.');
    await scene.drain(tester);
    expect(find.textContaining('线路打开失败'), findsOneWidget);

    final refresh = scene.holdStream(selectionProvider, selectionA);
    await tester.tap(find.text('重试'));
    await tester.pump(const Duration(milliseconds: 350));
    await scene.drain(tester);
    expect(refresh.entered, isTrue);
    expect(native.opened, [first, freshLine]);
    await scene.complete(tester, refresh, [
      {'url': first, 'label': 'Main'},
      {'url': retryLine, 'label': 'Alternate'},
    ]);
    expect(scene.streamRequests, hasLength(5));
    expect(scene.streamUrl(tester), retryLine);
    expect(native.opened, [first, freshLine, retryLine]);
  });

  testWidgets('an ended live stream refreshes its addresses on retry', (tester) async {
    final scene = LiveSelectionScene();
    await scene.mount(tester);
    final native = _NativeBoundary();
    final embed = tester.state<LiveEmbeddedPlayerState>(find.byType(LiveEmbeddedPlayer));
    embed.attachPlayerForTest(native, observeErrors: true);
    await embed.retry();
    native.progress(100);
    await tester.pump();
    native.progress(200);
    await tester.pump();
    native.finish();
    await scene.drain(tester);
    expect(find.text('直播线路已中断'), findsOneWidget);
    expect(find.text('正在加载直播画面…'), findsNothing);

    final requests = scene.streamRequests.length;
    await tester.tap(find.text('重试'));
    await tester.pump(const Duration(milliseconds: 350));
    await scene.drain(tester);
    expect(scene.streamRequests.length, requests + 1);
    expect(find.text('直播线路已中断'), findsNothing);
    expect(native.opened, hasLength(2));
  });

  testWidgets('a stale completion cannot interrupt the newly playing line', (tester) async {
    final scene = _Scene();
    await scene.mount(tester);
    scene.player.finish();
    await tester.pump();
    expect(scene.errors, isEmpty);

    scene.selected.value = _second;
    await tester.pump();
    await tester.pump();
    scene.player.progress(100);
    await tester.pump();
    scene.player.progress(200);
    await tester.pump();
    scene.player.stream.completions.add(true);
    await tester.pump();
    expect(scene.errors, isEmpty);

    scene.player.finish();
    await tester.pump();
    expect(scene.errors, ['直播线路已中断']);
  });

  testWidgets('switching clears failure and rejects the previous channel error', (tester) async {
    final scene = _Scene();
    await scene.mount(tester);
    await scene.emit(tester, 'Failed to open ${_first.url}.');
    scene.selected.value = _second;
    await tester.pump();
    await tester.pump();
    expect(scene.player.opened.last, _second.url);
    expect(find.textContaining('线路打开失败'), findsNothing);
    await scene.emit(tester, 'Failed to open ${_first.url}.');
    expect(scene.errors, hasLength(1));
    await scene.emit(tester, 'Failed to open ${_second.url}.');
    expect(scene.errors, hasLength(2));
    expect(scene.errors.last, '线路打开失败：无法打开播放地址');
    expect(find.textContaining('线路打开失败'), findsOneWidget);
  });

  testWidgets('cancelled selection clears failure and ignores late errors', (tester) async {
    final scene = _Scene();
    await scene.mount(tester);
    await scene.emit(tester, 'Failed to open ${_first.url}.');
    scene.selected.value = null;
    await tester.pump();
    await scene.emit(tester, 'Failed to open ${_first.url}.');
    expect(scene.errors, hasLength(1));
    expect(find.textContaining('线路打开失败'), findsNothing);
  });

  testWidgets('failed line reveals hidden controls and keeps them available', (tester) async {
    debugForcePlaying = true;
    addTearDown(() => debugForcePlaying = null);
    final scene = _Scene();
    await scene.mount(tester);
    scene.key.currentState!.revealControls();
    await tester.pump(const Duration(seconds: 4));
    expect(scene.key.currentState!.controlsVisibleForProbe, isFalse);
    await scene.emit(tester, 'Failed to open ${_first.url}.');
    expect(scene.key.currentState!.controlsVisibleForProbe, isTrue);
    scene.key.currentState!.revealControls();
    await tester.pump(const Duration(seconds: 4));
    expect(scene.key.currentState!.controlsVisibleForProbe, isTrue);
  });

  testWidgets('normalized media reports progress once using the original stream identity', (tester) async {
    final normalized = Media.normalizeURI(_nonCanonical.url);
    expect(normalized, isNot(_nonCanonical.url));
    final scene = _Scene(initial: _nonCanonical);
    await scene.mount(tester);
    expect(scene.player.opened, [normalized]);
    expect(scene.player.state.playlist.medias.single.uri, normalized);

    scene.player.progress(100);
    await tester.pump();
    expect(scene.recovered, isEmpty);
    scene.player.progress(200);
    await tester.pump();
    expect(scene.recovered, [_nonCanonical.url]);
    scene.player.progress(400);
    await tester.pump();
    expect(scene.recovered, [_nonCanonical.url]);
    expect(scene.errors, isEmpty);
  });

  testWidgets('progress rejects a different query on the same media path', (tester) async {
    final scene = _Scene(initial: _nonCanonical);
    await scene.mount(tester);
    final selectedPlaylist = scene.player.state.playlist;
    final other = Media('https://fixture.invalid/live.flv?ticket=different');
    expect(other.uri, isNot(selectedPlaylist.medias.single.uri));
    scene.player._state = scene.player._state.copyWith(
      playlist: Playlist([other], index: 0),
    );

    scene.player.progress(100);
    await tester.pump();
    scene.player.progress(200);
    await tester.pump();
    expect(scene.recovered, isEmpty);

    scene.player._state = scene.player._state.copyWith(playlist: selectedPlaylist);
    scene.player.progress(100);
    await tester.pump();
    expect(scene.recovered, isEmpty);
    scene.player.progress(200);
    await tester.pump();
    expect(scene.recovered, [_nonCanonical.url]);
  });

  testWidgets('a late previous playlist cannot report progress for a normalized new channel', (tester) async {
    final scene = _Scene();
    await scene.mount(tester);
    final previousPlaylist = scene.player.state.playlist;
    scene.player.progress(100);
    await tester.pump();
    scene.player.progress(200);
    await tester.pump();
    expect(scene.recovered, [_first.url]);

    scene.selected.value = _nonCanonical;
    await tester.pump();
    await tester.pump();
    final selectedPlaylist = scene.player.state.playlist;
    expect(selectedPlaylist.medias.single.uri, Media.normalizeURI(_nonCanonical.url));
    scene.player._state = scene.player._state.copyWith(playlist: previousPlaylist);
    scene.player.progress(300);
    await tester.pump();
    scene.player.progress(400);
    await tester.pump();
    expect(scene.recovered, [_first.url]);

    scene.player._state = scene.player._state.copyWith(playlist: selectedPlaylist);
    scene.player.progress(100);
    await tester.pump();
    expect(scene.recovered, [_first.url]);
    scene.player.progress(200);
    await tester.pump();
    expect(scene.recovered, [_first.url, _nonCanonical.url]);
  });

  testWidgets('normalized media completion interrupts only the matching selected line', (tester) async {
    final scene = _Scene(initial: _nonCanonical);
    await scene.mount(tester);
    scene.player.progress(100);
    await tester.pump();
    scene.player.progress(200);
    await tester.pump();
    expect(scene.recovered, [_nonCanonical.url]);
    final selectedPlaylist = scene.player.state.playlist;

    scene.player._state = scene.player._state.copyWith(
      playlist: Playlist([
        Media('https://fixture.invalid/live.flv?ticket=different'),
      ], index: 0),
    );
    scene.player.finish();
    await tester.pump();
    expect(scene.errors, isEmpty);
    expect(find.text('\u76f4\u64ad\u7ebf\u8def\u5df2\u4e2d\u65ad'), findsNothing);

    scene.player._state = scene.player._state.copyWith(
      playlist: selectedPlaylist,
      completed: false,
    );
    scene.player.finish();
    await tester.pump();
    expect(scene.errors, ['\u76f4\u64ad\u7ebf\u8def\u5df2\u4e2d\u65ad']);
    expect(find.text('\u76f4\u64ad\u7ebf\u8def\u5df2\u4e2d\u65ad'), findsOneWidget);
    expect(find.text('\u6b63\u5728\u52a0\u8f7d\u76f4\u64ad\u753b\u9762\u2026'), findsNothing);
  });

  testWidgets('normalized native open failure reports the original selected stream', (tester) async {
    final scene = _Scene(initial: _nonCanonical);
    await scene.mount(tester);
    final normalized = scene.player.state.playlist.medias.single.uri;
    expect(normalized, isNot(_nonCanonical.url));
    await scene.emit(tester, 'Failed to open https://fixture.invalid/live.flv?ticket=different.');
    expect(scene.startupFailures, isEmpty);
    expect(scene.errors, isEmpty);

    await scene.emit(tester, 'Failed to open $normalized.');
    expect(scene.startupFailures, [_nonCanonical.url]);
    expect(scene.errors, hasLength(1));
    expect(find.textContaining('\u7ebf\u8def\u6253\u5f00\u5931\u8d25'), findsOneWidget);
    expect(find.text('\u6b63\u5728\u52a0\u8f7d\u76f4\u64ad\u753b\u9762\u2026'), findsNothing);
    expect(scene.recovered, isEmpty);
  });

  testWidgets('recovery requires advancing decoded time for the selected line', (tester) async {
    final scene = _Scene();
    await scene.mount(tester);
    await scene.emit(tester, 'Failed to open ${_first.url}.');
    scene.player.progress(100);
    scene.player.progress(200);
    await tester.pump();
    expect(scene.recovered, isEmpty);
    scene.selected.value = _second;
    await tester.pump();
    await tester.pump();
    scene.player.progress(100, video: false);
    scene.player.progress(200, video: false);
    await tester.pump();
    expect(scene.recovered, isEmpty);
    scene.player.progress(200);
    await tester.pump();
    expect(scene.recovered, isEmpty);
    scene.player.progress(400);
    await tester.pump();
    expect(scene.recovered, [_second.url]);
    scene.player.progress(600);
    await tester.pump();
    expect(scene.recovered, [_second.url]);
  });
}

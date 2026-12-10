@Tags(['native-media'])
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/network_status.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/cache_page.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/media_page.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/widgets/detail_raw_meta.dart';

const _episodes = [
  Episode(id: 'b2', title: '第一季第2集', flag: 'B', index: 0),
  Episode(id: 'b1', title: '第一季第1集', flag: 'B', index: 1),
  Episode(id: 'c2', title: '第一季第2集', flag: 'C', index: 2),
];
const _videoChannel = MethodChannel('com.alexmercerind/media_kit_video');
const _windowChannel = MethodChannel('window_manager');

void main() {
  setUpAll(() => MediaKit.ensureInitialized(
    libmpv: File(Platform.environment['SOURIN_TEST_MPV'] ??
        'build/windows/x64/libmpv/libmpv-2.dll').absolute.path,
  ));

  testWidgets('Windows: a failed source keeps resume when returning to a playable source', (tester) async {
    // The widget runner has no desktop plugin host. Keep the native player,
    // replacing only the texture and window method channels.
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    String? textureHandle;
    messenger.setMockMethodCallHandler(_videoChannel, (call) async {
      if (call.method == 'VideoOutputManager.Create') {
        textureHandle = call.arguments['handle'] as String;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_windowChannel, (call) async {
      if (call.method == 'isFullScreen') return false;
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(_videoChannel, null);
      messenger.setMockMethodCallHandler(_windowChannel, null);
    });
    final scratch = Directory.systemTemp.createTempSync('sourin-source-resume-');
    CachePage.debugScanRootOverride = scratch.path;
    UiPrefs.debugResetForTest({
      'dsh.danmaku.enabled': '0',
      'dsh.playprefs.lastVolume': '0',
    });
    NetworkStatus.debugResetForTest();
    NetworkStatus.debugProbe = () async => true;
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = true;
    SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
    final requests = <Map<String, dynamic>>[];
    final directories = <String>[];
    final initialResolve = Completer<void>();
    final opened = <String>[];
    final eps = _episodes.map((e) => {
      'id': e.id, 'title': e.title, 'flag': e.flag, 'index': e.index,
    }).toList();
    SourinCore.debugCallAsyncTransport = (command, args) async {
      switch (command) {
        case 'get_detail':
          return {
            'id': 'fixture:work', 'title': 'Source resume fixture',
            'episodes': eps.where((e) => e['flag'] == 'B').toList(),
            'sources': [
              {'code': 'B', 'title': 'Source B', 'count': 2},
              {'code': 'C', 'title': 'Source C', 'count': 1},
            ],
          };
        case 'get_episodes':
          final code = (args?['sourceCode'] ?? args?['source_code']).toString();
          directories.add(code);
          return eps.where((e) => e['flag'] == code).toList();
        case 'get_progress':
          return null;
        case 'list_favorites':
        case 'list_providers':
        case 'list_all_progress':
          return <Object>[];
        case 'save_progress':
        case 'pan_cleanup_temp':
        case 'end_yield_for_seek':
          return <String, dynamic>{};
        case 'resolve_stream':
          final request = Map<String, dynamic>.from(args!['req'] as Map);
          requests.add(request);
          if (request['episode_id'] == 'c2') {
            throw SourinCoreException('Owned source C cannot resolve', 'parse');
          }
          await initialResolve.future;
          return [{'url': 'https://fixture.invalid/not-opened.mp4', 'kind': 'mp4'}];
        default:
          throw SourinCoreException('Fixture has no data: $command', 'other');
      }
    };
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    Future<void> advance() async {
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }
    Future<void> pick(String label) async {
      final option = find.descendant(
        of: find.byType(DetailSourcePicker), matching: find.text(label),
      );
      expect(option, findsOneWidget);
      await tester.ensureVisible(option);
      await tester.tap(option);
      await advance();
    }
    try {
      await tester.pumpWidget(const MaterialApp(home: MediaPage(
        provider: 'fixture', id: 'work', title: 'Source resume fixture',
        episodeId: 'b2', episodeTitle: '第一季第2集', episodeIndex: 0,
        sourceCode: 'B', episodes: _episodes,
      )));
      expect(debugPlayerSetOpenForProbe((media, {required play}) async {
        opened.add(media.uri);
      }), isTrue);
      initialResolve.complete();
      var textureAcknowledged = false;
      for (var i = 0; i < 250 && opened.isEmpty; i++) {
        final handle = textureHandle;
        if (handle != null && !textureAcknowledged) {
          textureAcknowledged = true;
          await messenger.handlePlatformMessage(
            _videoChannel.name,
            _videoChannel.codec.encodeMethodCall(MethodCall('VideoOutput.Resize', {
              'handle': int.parse(handle),
              'id': 7,
              'rect': {'left': 0.0, 'top': 0.0, 'width': 0.0, 'height': 0.0},
            })),
            null,
          );
        }
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(opened, ['https://fixture.invalid/not-opened.mp4']);
      expect(requests.last['episode_id'], 'b2');
      // Native position is the only controlled input; real MediaPage, player
      // session publication, DetailPage and original source buttons stay wired.
      debugPlayerPushPositionForProbe(const Duration(seconds: 221));
      expect(debugPlayerSessionCurrentPositionForProbe(), const Duration(seconds: 221));
      await advance();
      await pick('Source C');
      expect(requests.last['episode_id'], 'c2');
      expect(debugPlayerErrorForProbe(), contains('Owned source C cannot resolve'));
      expect(debugPlayerPendingSeekForProbe(), const Duration(seconds: 221));
      await pick('Source B');
      expect(directories, containsAllInOrder(['C', 'B']));
      expect(requests.map((r) => r['episode_id']), ['b2', 'c2', 'b2']);
      expect(debugPlayerPendingSeekForProbe(), const Duration(seconds: 221),
        reason: 'A failed resolve must not turn the pending resume into zero on the next source switch');
      // Selecting a different episode must still start that episode normally.
      final other = find.descendant(
        of: find.byType(DetailPage), matching: find.text('第一季第1集'),
      );
      await tester.ensureVisible(other);
      await tester.tap(other);
      await advance();
      expect(requests.last['episode_id'], 'b1');
      expect(debugPlayerPendingSeekForProbe(), isNull);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox());
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(seconds: 3));
      }
      tester.view.reset();
      RemoteBridge.instance.stop();
      debugPlayerSkipOpenForProbe = false;
      SourinCore.debugCallAsyncTransport = null;
      SourinApi.debugSkipMarkerFetcher = null;
      UiPrefs.debugResetForTest();
      NetworkStatus.debugResetForTest();
      CachePage.debugScanRootOverride = null;
      // Keep owned scratch for failed-test diagnosis.
    }
  });
}

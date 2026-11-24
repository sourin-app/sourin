@Tags(['native-media'])
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';

void main() {
  setUpAll(() {
    final dll = File('build/windows/x64/libmpv/libmpv-2.dll');
    MediaKit.ensureInitialized(libmpv: dll.absolute.path);
  });
  setUp(() {
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = true;
    SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
    SourinApi.debugResolveStreamFetcher = (_, __, {PlayRequest? req}) async =>
        [];
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      if (cmd == 'pan_cleanup_temp') return <String, dynamic>{};
      throw SourinCoreException('isolated test has no remote data', 'other');
    };
  });
  tearDown(() {
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = false;
    SourinApi.debugSkipMarkerFetcher = null;
    SourinApi.debugResolveStreamFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
  });

  testWidgets(
    'Windows: the hidden video controls remain reachable by the original play action',
    (t) async {
      await t.binding.setSurfaceSize(const Size(1280, 800));
      final semantics = t.ensureSemantics();
      try {
        await t.pumpWidget(
          const MaterialApp(
            home: PlayerPage(
              provider: 'owned-video-access',
              id: 'video',
              title: '隔离画面入口',
            ),
          ),
        );
        for (var i = 0; i < 8; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        expect(debugPlayerForceBarsForShot(), isTrue);
        expect(debugPlayerSetPlayingForProbe(true), isTrue);
        expect(debugPlayerAutoHideControlsForProbe(), isTrue);
        await t.pump(const Duration(milliseconds: 400));
        final video = t.getSemantics(find.bySemanticsLabel('播放画面'));
        final data = video.getSemanticsData();
        expect(data.flagsCollection.isButton, isTrue);
        expect(data.hasAction(ui.SemanticsAction.tap), isTrue);
        expect(video.rect.isEmpty, isFalse);
        final before = debugPlayerTogglePlayCalls()!;
        video.owner!.performAction(video.id, ui.SemanticsAction.tap);
        await t.pump(const Duration(milliseconds: 400));
        expect(debugPlayerTogglePlayCalls(), before + 1);
        expect(debugPlayerControlsVisibleForProbe(), isTrue);

        // The ordinary pointer gesture retains the same single action.
        await t.tapAt(t.getRect(find.bySemanticsLabel('播放画面')).center);
        await t.pump(const Duration(milliseconds: 400));
        expect(debugPlayerTogglePlayCalls(), before + 2);

        // An open original player panel must block the underlying action.
        expect(debugPlayerOpenEpisodeSheetForProbe(), isTrue);
        await t.pump(const Duration(milliseconds: 400));
        final blocked = t.getSemantics(find.bySemanticsLabel('播放画面'));
        expect(
          blocked.getSemanticsData().hasAction(ui.SemanticsAction.tap),
          isFalse,
        );
        expect(debugPlayerTogglePlayCalls(), before + 2);
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 60; i++) {
          await t.pump(const Duration(seconds: 3));
        }
        semantics.dispose();
        await t.binding.setSurfaceSize(null);
      }
    },
  );
}

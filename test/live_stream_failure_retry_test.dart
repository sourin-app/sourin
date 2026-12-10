import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/widgets/live_embedded_player.dart';

import 'support/live_selection_fixture.dart';

void main() {
  for (final empty in [true, false]) {
    testWidgets(
      'current ${empty ? 'empty' : 'failed'} stream ends loading and retries the source',
      (tester) async {
        final scene = LiveSelectionScene();
        final held = scene.holdStream(selectionProvider, selectionA);
        await scene.mount(tester, initialStreamHeld: true);
        await scene.complete(tester, held, [], failure: !empty);
        expect(
          tester
              .widget<LiveEmbeddedPlayer>(find.byType(LiveEmbeddedPlayer))
              .streamError,
          isNotEmpty,
        );
        expect(find.text('正在加载直播画面…'), findsNothing);
        expect(find.text('重试'), findsOneWidget);
        final requests = scene.streamRequests.length;
        await tester.tap(find.text('重试'));
        // The live viewport also recognizes double taps for fullscreen.
        await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 1));
        await scene.drain(tester);
        expect(scene.streamRequests.length, requests + 1);
        expect(
          scene.streamUrl(tester),
          selectionUrl(selectionProvider, selectionA),
        );
        expect(find.text('重试'), findsNothing);
        expect(
          tester
              .widget<LiveEmbeddedPlayer>(find.byType(LiveEmbeddedPlayer))
              .streamError,
          isNull,
        );
      },
    );
  }

  testWidgets(
    'an old channel failure cannot replace the newly selected stream',
    (tester) async {
      final scene = LiveSelectionScene();
      final held = scene.holdStream(selectionProvider, selectionA);
      await scene.mount(tester, initialStreamHeld: true);
      await scene.pick(tester, selectionProvider, selectionB);
      await scene.complete(tester, held, [], failure: true);
      expect(
        scene.streamUrl(tester),
        selectionUrl(selectionProvider, selectionB),
      );
      expect(
        tester
            .widget<LiveEmbeddedPlayer>(find.byType(LiveEmbeddedPlayer))
            .streamError,
        isNull,
      );
      expect(find.text('重试'), findsNothing);
      SourinApi.debugClearLiveStreamCache();
    },
  );
}

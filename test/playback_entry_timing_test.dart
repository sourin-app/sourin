import 'dart:convert';
import 'dart:ui' show FrameTiming;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/playback_entry_timing.dart';
import 'package:sourin_spike/ui/playback_entry_page.dart';

void main() {
  test('entry timing requires Windows and an explicit isolated namespace', () {
    const owned = {
      'SOURIN_ENTRY_TIMING': '1',
      'SOURIN_KEYRING_SERVICE': 'sourin-feedback17-smoke-owned',
    };
    expect(PlaybackEntryTiming.allowed(owned, windows: true), isTrue);
    expect(PlaybackEntryTiming.allowed(owned, windows: false), isFalse);
    expect(PlaybackEntryTiming.allowed({}, windows: true), isFalse);
    expect(
      PlaybackEntryTiming.allowed({
        ...owned,
        'SOURIN_KEYRING_SERVICE': 'personal',
      }, windows: true),
      isFalse,
    );
  });

  testWidgets('frame evidence is batched, bounded and ignores sink failure', (
    tester,
  ) async {
    final writes = <Map<String, dynamic>>[];
    final timing = PlaybackEntryTiming(
      maxFrames: 1,
      write: (line) {
        writes.add(jsonDecode(line) as Map<String, dynamic>);
        throw StateError('Owned diagnostic sink failure');
      },
    )..start();
    final frame = FrameTiming(
      vsyncStart: 100,
      buildStart: 200,
      buildFinish: 1200,
      rasterStart: 1300,
      rasterFinish: 3300,
      rasterFinishWallTime: 1700000000003300,
    );
    timing.begin()!.mark('historyRead');
    timing.recordFrames([frame, frame]);
    expect(
      writes,
      isEmpty,
      reason: 'No serialization or writes inside the frame callback.',
    );
    await tester.pump();
    expect(writes, hasLength(1));
    expect(writes.single['frames'], [
      [1700000000003300, 1000, 2000, 3200],
    ]);
    expect(timing.begin(), isNull);
    timing.stop();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'same route records waiting, media, animation and close separately',
    (tester) async {
      final writes = <Map<String, dynamic>>[];
      final timing = PlaybackEntryTiming(
        write: (line) {
          writes.add(jsonDecode(line) as Map<String, dynamic>);
        },
      )..start();
      final key = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(navigatorKey: key, home: const Text('Home')),
      );
      final attempt = timing.begin()!;
      final entry = PlaybackEntryPage(
        key.currentState!,
        onClosed: () {},
        timing: attempt,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      entry.show(
        (_) => attempt.observeFrame('mediaBuilt', const Text('Media')),
      );
      await tester.pump();
      expect(find.text('Media'), findsOneWidget);
      entry.close();
      entry.close();
      await tester.pumpAndSettle();
      expect(find.text('Home'), findsOneWidget);
      timing.stop();
      final events = writes.expand((row) => row['events'] as List).cast<Map>();
      final stages = events.map((event) => event['stage']).toList();
      for (final stage in [
        'entry',
        'waitingBuilt',
        'mediaBuilt',
        'routeInteractive',
        'routeClosed',
      ]) {
        expect(stages.where((value) => value == stage), hasLength(1));
      }
      expect(tester.takeException(), isNull);
    },
  );
}

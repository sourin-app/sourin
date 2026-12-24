import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/live_availability.dart';
import 'package:sourin_spike/ui/live_page.dart';

import 'support/live_selection_fixture.dart';

List<dynamic> _groups() => [
  {
    'provider': selectionProvider,
    'providerName': 'Renamed live source',
    'probeLiveOnly': true,
    'channels': [
      {'id': selectionA, 'name': 'Primary channel A', 'now_playing': '直播中'},
      {'id': selectionB, 'name': 'Primary channel B', 'now_playing': '未开赛'},
      {'id': 'unknown', 'name': 'Unknown channel'},
      {'id': 'live', 'name': 'Other live channel', 'now_playing': '直播中'},
    ],
  },
];

List<dynamic> _changingGroups(String status, {bool liveOnly = true}) => [
  {
    'provider': selectionProvider,
    'providerName': 'Renamed live source',
    'probeLiveOnly': liveOnly,
    'channels': [
      {'id': selectionA, 'name': 'Primary channel A', 'now_playing': '直播中'},
      {'id': selectionB, 'name': 'Primary channel B', 'now_playing': status},
    ],
  },
];

Future<void> _reload(WidgetTester tester, LiveSelectionScene scene,
    List<dynamic> groups) async {
  scene.holdGroups().succeed(groups);
  final loaded = scene.key.currentState!.loadAll(keepSelection: true);
  for (var turn = 0; turn < 10; turn++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await scene.drain(tester);
  }
  await loaded;
}

LiveChannelList _channelList(WidgetTester tester) =>
    tester.widget<LiveChannelList>(find.byType(LiveChannelList));

void main() {
  for (final liveOnly in [true, false]) {
    testWidgets('schedule change ignores old hidden cache only when live-only=$liveOnly',
        (tester) async {
      final scene = LiveSelectionScene();
      scene.holdGroups().succeed(_changingGroups('直播中', liveOnly: liveOnly));
      await scene.mount(tester);
      await tester.pump(const Duration(seconds: 31));
      await scene.drain(tester);
      final oldDirectory = DiskCache.dataDir;
      addTearDown(() => DiskCache.debugResetForTest(oldDirectory));
      final directory = await tester.runAsync(() =>
          Directory.systemTemp.createTemp('live-cache-change-'));
      DiskCache.debugResetForTest(directory!.path);
      await tester.runAsync(() => LiveHealthCache.save({
        liveHealthCacheKey(selectionProvider, selectionA): LivePlaybackHealthEntry(
          health: LivePlaybackHealth.playable, at: DateTime.now()),
        liveHealthCacheKey(selectionProvider, selectionB): LivePlaybackHealthEntry(
          health: LivePlaybackHealth.broken, at: DateTime.now(), detail: 'Prior player failure'),
      }));
      await _reload(tester, scene, _changingGroups('直播中', liveOnly: liveOnly));
      expect(find.byKey(liveChannelTileKey(selectionProvider, selectionB)), findsNothing,
          reason: 'First prove the real disk entry seeded a hiding probe result');
      final before = scene.streamRequests.length;
      await _reload(tester, scene, _changingGroups('已结束', liveOnly: liveOnly));
      expect(scene.streamRequests.length, before);
      final target = find.byKey(liveChannelTileKey(selectionProvider, selectionB));
      if (!liveOnly) {
        expect(target, findsNothing, reason: 'Explicit false retains ordinary source filtering');
        return;
      }
      expect(target, findsOneWidget);
      expect(_channelList(tester).healthOf!(
          const LiveChannel(id: selectionB, name: 'Primary channel B')),
          LivePlaybackHealth.broken, reason: 'Visibility does not erase the real failure');
      SourinApi.debugClearLiveStreamCache();
      await scene.pick(tester, selectionProvider, selectionB);
      expect(scene.streamRequests.length, before + 1);
      expect(scene.streamRequests.last.channel, selectionB);
    });
  }

  testWidgets('late audio-only result cannot hide or relabel an ended event',
      (tester) async {
    final scene = LiveSelectionScene();
    scene.holdGroups().succeed(_changingGroups('直播中'));
    await scene.mount(tester);
    final held = scene.holdStream(selectionProvider, selectionB);
    await tester.pump(const Duration(seconds: 31));
    await scene.drain(tester);
    expect(held.entered, isTrue);
    await _reload(tester, scene, _changingGroups('已结束'));
    final before = scene.streamRequests.length;
    await scene.complete(tester, held, [
      {'url': selectionUrl(selectionProvider, selectionB), 'kind': 'mp4', 'label': 'audio'},
    ]);
    expect(find.byKey(liveChannelTileKey(selectionProvider, selectionB)), findsOneWidget);
    expect(scene.streamRequests.length, before);
    expect(_channelList(tester).healthOf!(
        const LiveChannel(id: selectionB, name: 'Primary channel B')),
        LivePlaybackHealth.unknown, reason: 'Late probe must not create a new health record');
  });

  testWidgets('delayed probes skip upcoming events but manual selection works',
      (tester) async {
    final scene = LiveSelectionScene();
    scene.holdGroups().succeed(_groups());
    await scene.mount(tester);
    await tester.pump(const Duration(seconds: 31));
    await scene.drain(tester);
    expect(scene.streamRequests.map((r) => r.channel), [selectionA, 'live']);
    await scene.pick(tester, selectionProvider, selectionB);
    expect(scene.streamRequests.last.channel, selectionB);
    expect(scene.streamUrl(tester), selectionUrl(selectionProvider, selectionB));
  });

  testWidgets('snapshot keeps the rule and periodic retries honor live status',
      (tester) async {
    final scene = LiveSelectionScene();
    scene.holdGroups().succeed(_groups());
    await scene.mount(tester);
    await tester.pump(const Duration(seconds: 31));
    await scene.drain(tester);
    final oldDirectory = DiskCache.dataDir;
    addTearDown(() => DiskCache.debugResetForTest(oldDirectory));
    final directory = await tester.runAsync(() =>
        Directory.systemTemp.createTemp('live-probe-policy-'));
    DiskCache.debugResetForTest(directory!.path);
    await tester.runAsync(() async {
      await LiveHealthCache.save({
        liveHealthCacheKey(selectionProvider, selectionA):
            LivePlaybackHealthEntry(
          health: LivePlaybackHealth.playable,
          at: DateTime.now(),
        ),
        for (final channel in [selectionB, 'unknown', 'live', 'removed'])
          liveHealthCacheKey(selectionProvider, channel):
              LivePlaybackHealthEntry(
            health: LivePlaybackHealth.broken,
            at: DateTime.now().subtract(const Duration(minutes: 20)),
          ),
      });
      expect(await DiskCache.read(kLiveHealthCacheName), isNotNull);
    });
    scene.holdGroups().succeed(_groups());
    final reloaded = scene.key.currentState!.loadAll(keepSelection: true);
    for (var turn = 0; turn < 10; turn++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await scene.drain(tester);
    }
    await reloaded;
    final snapshot = await tester.runAsync(() =>
        DiskCache.read('live-channels-cache.json'));
    expect(snapshot, isNotNull);
    final restored = (snapshot!.data as List).map((raw) =>
        LiveGroup.fromJson(Map<String, dynamic>.from(raw as Map))).toList();
    final restoredRequests = <String>[];
    final probe = LiveAvailabilityProbe(fetch: (_, id) async {
      restoredRequests.add(id);
      return const [];
    });
    await probe.probe(restored);
    expect(restoredRequests, [selectionA, 'live']);
    scene.streamRequests.clear();
    SourinApi.debugClearLiveStreamCache();
    await tester.pump(const Duration(minutes: 10));
    await scene.drain(tester);
    expect(scene.streamRequests.map((r) => r.channel), ['live']);
  });
}

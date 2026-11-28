import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/playback_entry_timing.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/shell.dart';
import 'package:sourin_spike/ui/media_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/widgets/compact_shelf_card.dart';
import 'package:sourin_spike/ui/widgets/my_shelf.dart';

import 'support/follow_fixture.dart';

void main() {
  for (final stage in ['progress', 'detail', 'episodes']) {
    testWidgets('Windows entry shows a cancellable page while $stage waits', (
      tester,
    ) async {
      UiPrefs.debugResetForTest();
      DiskCache.debugResetForTest();
      PlaybackDiskCache.debugResetResumeMetadataForTest();
      Device.overrideKind(DeviceKind.desktop);
      final timingRows = <Map<String, dynamic>>[];
      final timing = PlaybackEntryTiming(
        write: (line) =>
            timingRows.add(jsonDecode(line) as Map<String, dynamic>),
      )..start();
      PlaybackEntryTiming.active = timing;
      addTearDown(() {
        timing.stop();
        PlaybackEntryTiming.active = null;
      });
      final pending = <Completer<dynamic>>[];
      var hold = false;
      final commandToHold = switch (stage) {
        'progress' => 'list_all_progress',
        'detail' => 'get_detail',
        _ => 'get_episodes',
      };
      SourinCore.debugCallAsyncTransport = (command, args) async {
        if (hold && command == commandToHold) {
          final request = Completer<dynamic>();
          pending.add(request);
          return request.future;
        }
        return switch (command) {
          'get_detail' => {
            'id': 'fixture:continue',
            'title': '继续观看示例',
            'episodes': <Object>[],
            'sources': [
              {'code': 'A', 'title': '线路 A', 'count': 2},
            ],
          },
          'list_plugins' => {'plugins': <Object>[], 'failed': <Object>[]},
          'remote_status_cmd' => {'running': false},
          'remote_auto_start' => false,
          'list_skip_markers' ||
          'restore_failures' ||
          'global_proxy_migration_choices' ||
          'get_provider_order' => <Object>[],
          'list_tvbox_sources' => {'sources': <Object>[]},
          'list_plugin_sources' ||
          'list_proxy_configs' ||
          'source_discovery_status' ||
          'source_catalog_get' ||
          'tvbox_update_schedule_get' ||
          'pan_cleanup_temp' => <String, Object?>{},
          _ => followFixtureTransport(command, args),
        };
      };
      const channel = MethodChannel('window_manager');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => call.method == 'isMaximized' ? false : null,
      );
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        Device.overrideKind(null);
        SourinCore.debugCallAsyncTransport = null;
        UiPrefs.debugResetForTest();
        tester.view.reset();
      });
      await tester.pumpWidget(const SourinApp());
      await tester.pumpAndSettle();
      RemoteBridge.instance.stop();
      final shelf = tester.state<MyShelfState>(find.byType(MyShelf));
      shelf.debugSetData(
        tab: ShelfTab.history,
        history: [followProgressFixture],
      );
      await tester.pump();
      final open = tester
          .widget<CompactShelfCard>(find.byType(CompactShelfCard))
          .onTap;
      hold = true;
      open();
      open();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final immediateFeedback = find.text('正在读取播放信息…').evaluate().isNotEmpty;
      await tester.pump(const Duration(seconds: 3));
      final feedbackRemains = find.text('正在读取播放信息…').evaluate().isNotEmpty;
      expect(pending, hasLength(1));
      if (immediateFeedback) {
        hold = false; // The shelf refresh on return is a separate reader.
        await tester.tap(find.text('取消打开'));
        await tester.pumpAndSettle();
        // A cancelled attempt must release the same card before its old reply.
        hold = true;
        open();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(pending, hasLength(2));
        pending.first.complete(switch (stage) {
          'progress' => [followProgressFixture.toJson()],
          'detail' => {
            'id': 'fixture:continue',
            'title': '继续观看示例',
            'episodes': <Object>[],
          },
          _ => <Object>[],
        });
        await tester.pump();
        open();
        await tester.pump();
        expect(
          pending,
          hasLength(2),
          reason: 'The old completion must not release the new attempt.',
        );
        hold = false;
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        for (final request in pending) {
          if (request.isCompleted) continue;
          request.completeError(
            SourinCoreException('Owned cancelled request failed', 'network'),
          );
        }
        await tester.pumpAndSettle();
        expect(find.byType(MediaPage), findsNothing);
        expect(find.text('正在读取播放信息…'), findsNothing);
        expect(find.text('暂时无法确认这条观看记录对应的剧集，请稍后重试。'), findsNothing);
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      for (final request in pending) {
        if (!request.isCompleted) request.complete(<Object>[]);
      }
      await tester.pump();
      timing.stop();
      final events = timingRows
          .expand((row) => row['events'] as List)
          .cast<Map>();
      expect(events.where((event) => event['stage'] == 'entry'), hasLength(2));
      expect(
        events.where((event) => event['stage'] == 'waitingBuilt'),
        hasLength(2),
      );
      expect(
        events.where((event) => event['stage'] == 'routeClosed'),
        hasLength(2),
      );
      expect(
        immediateFeedback,
        isTrue,
        reason: 'The page must render before history or the source responds.',
      );
      expect(
        feedbackRemains,
        isTrue,
        reason: 'A slow request must keep its visible state.',
      );
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }
}

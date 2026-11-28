@Tags(['native-media'])
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/clip_download.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/network_status.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/shell.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/cache_page.dart';
import 'package:sourin_spike/ui/media_page.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';
import 'package:sourin_spike/ui/widgets/compact_shelf_card.dart';
import 'package:sourin_spike/ui/widgets/my_shelf.dart';

const _provider = 'source-history';
const _work = 'work';
const _title = 'Source history entry';
const _progressA = Progress(
  key: 'source-history:work:a2', provider: _provider, nativeId: _work,
  title: _title, episodeId: 'a2', episodeTitle: '第一季第2集',
  position: 59, duration: 600, updatedAt: 1,
);
const _progressB = Progress(
  key: 'source-history:work:b2', provider: _provider, nativeId: _work,
  title: _title, episodeId: 'b2', episodeTitle: '第一季第2集',
  position: 166, duration: 600, updatedAt: 2,
);

void main() {
  setUpAll(() => MediaKit.ensureInitialized(
    libmpv: File(Platform.environment['SOURIN_TEST_MPV'] ??
        'build/windows/x64/libmpv/libmpv-2.dll').absolute.path,
  ));

  for (final scenario in ['work', 'history', 'nested', 'catalogue-failure', 'selected-other-source', 'bundled-flags',
    'detail-config-success', 'detail-config-failure', 'episodes-config-success', 'episodes-config-failure']) {
    final configScenario = scenario.contains('-config-');
    final tagA = 'tvbox-vod-v1:${'a' * 64}';
    final tagB = 'tvbox-vod-v1:${'b' * 64}';
    final history = scenario == 'history' || scenario == 'selected-other-source';
    final selectedA = scenario == 'selected-other-source';
    final expectedProgress = selectedA ? _progressA : _progressB;
    final expectedSource = selectedA ? 'A' : 'B';
    testWidgets('Windows source history entry: $scenario', (tester) async {
      final scratch = Directory.systemTemp.createTempSync('sourin-source-history-');
      DiskCache.debugResetForTest(scratch.path);
      ClipDownloader.debugSetDataDir(scratch.path);
      CachePage.debugScanRootOverride = scratch.path;
      PlaybackDiskCache.debugResetResumeMetadataForTest();
      UiPrefs.debugResetForTest({
        'dsh.srcpref.$_provider:$_work': 'B',
        'dsh.danmaku.enabled': '0', 'dsh.playprefs.lastVolume': '0',
      });
      NetworkStatus.debugResetForTest();
      NetworkStatus.debugProbe = () async => true;
      RemoteBridge.instance.stop();
      debugPlayerSkipOpenForProbe = true;
      SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const videoChannel = MethodChannel('com.alexmercerind/media_kit_video');
      const windowChannel = MethodChannel('window_manager');
      messenger.setMockMethodCallHandler(videoChannel, (_) async => null);
      messenger.setMockMethodCallHandler(windowChannel, (call) async =>
          call.method == 'isFullScreen' ? false : null);
      final requests = <Map<String, dynamic>>[];
      final directories = <String>[];
      final heldContent = Completer<dynamic>();
      Object? heldPayload;
      var detailRequests = 0;
      List<Map<String, dynamic>> episodes(String source) => [
        for (final n in source == 'B' ? [3, 2, 1] : [1, 2])
          {'id': '${source.toLowerCase()}$n', 'title': '第一季第$n集', 'flag': source, 'index': n - 1},
      ];
      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'get_detail':
            detailRequests++;
            final detail = {
              'id': '$_provider:$_work', 'title': _title,
              'episodes': [...episodes('A'), if (scenario == 'bundled-flags') ...episodes('B')],
              'sources': [
                {'code': 'A', 'title': 'Source A', 'count': 2},
                if (scenario == 'nested')
                  {'code': 'group', 'title': 'Group', 'nested': [{'code': 'B', 'title': 'Source B', 'count': 3}]}
                else if (scenario != 'bundled-flags')
                  {'code': 'B', 'title': 'Source B', 'count': 3},
              ],
            };
            if (scenario.startsWith('detail-config-') && heldPayload == null) {
              heldPayload = detail;
              return heldContent.future;
            }
            return detail;
          case 'get_episodes':
            final code = (args?['sourceCode'] ?? args?['source_code']).toString();
            directories.add(code);
            if (scenario == 'catalogue-failure' && code == 'B') {
              throw SourinCoreException('Controlled B catalogue failure', 'network');
            }
            final catalogue = episodes(code);
            if (scenario.startsWith('episodes-config-') && heldPayload == null) {
              heldPayload = catalogue;
              return heldContent.future;
            }
            return catalogue;
          case 'list_all_progress': return [_progressA.toJson(), _progressB.toJson()];
          case 'get_progress': return _progressB.toJson();
          case 'resolve_stream':
            requests.add(Map<String, dynamic>.from(args!['req'] as Map));
            return [{'url': 'https://fixture.invalid/not-opened.mp4', 'kind': 'mp4'}];
          case 'list_favorites': case 'list_following_for_ui':
            // Route return rereads the real shelf; keep its fixture available.
            return configScenario ? [const Favorite(
              key: 'source-history:work', provider: _provider, nativeId: _work,
              title: _title, following: true,
            ).toJson()] : <Object>[];
          case 'list_providers': case 'get_provider_order':
          case 'continue_watching': case 'list_history': case 'get_home':
          case 'list_downloads': case 'download_list': case 'list_plugins':
          case 'list_tvbox_sources': case 'get_source_health':
            return <Object>[];
          case 'total_unread': case 'continue_watching_count': case 'repair_library_covers': return 0;
          case 'remote_status_cmd': return {'enabled': false};
          case 'get_pref': return null;
          case 'get_prefs': case 'get_preferences': case 'get_settings':
          case 'source_discovery_status': case 'pan_cleanup_temp':
          case 'save_progress': case 'patch_progress_metadata':
          case 'end_yield_for_seek': return <String, dynamic>{};
          default: throw StateError('Unconfigured history fixture command: $command');
        }
      };
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      Future<void> advance() async {
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 50));
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 2)));
        }
      }
      try {
        final theme = AppTheme.themeFor(Brightness.light);
        await tester.pumpWidget(MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: ToastHost(child: child ?? const SizedBox())),
          home: ShellPage(key: debugShellKey),
        ));
        await advance();
        final shelf = tester.state<MyShelfState>(find.byType(MyShelf));
        if (history) {
          shelf.debugSetData(tab: ShelfTab.history, history: [expectedProgress]);
        } else {
          shelf.debugSetData(tab: ShelfTab.following, following: const [Favorite(
            key: 'source-history:work', provider: _provider, nativeId: _work,
            title: _title, following: true,
          )]);
        }
        await tester.pump();
        final cards = tester.widgetList<CompactShelfCard>(find.byType(CompactShelfCard)).where((c) => c.title == _title);
        expect(cards, hasLength(1));
        final health = SourceHealthStore.instance;
        void accept(String tag) => health.setCurrentConfigurations(
          [(id: _provider, managed: true, tag: tag)],
          retryAllowed: {_provider: true},
        );
        if (configScenario) accept(tagA);
        cards.single.onTap();
        await advance();
        if (configScenario) {
          expect(heldPayload, isNotNull);
          expect(find.byType(MediaPage), findsNothing);
          health.invalidateProvider(_provider);
          accept(tagB);
          health.invalidateProvider(_provider);
          accept(tagA);
          heldContent.complete({
            '_sourin_health': 1,
            'health_lease': {'provider_id': _provider, 'config_tag': tagA},
            if (scenario.endsWith('failure')) 'error': 'old HTTP 503',
            if (scenario.endsWith('failure')) 'kind': 'network',
            if (!scenario.endsWith('failure')) 'data': heldPayload,
          });
          await advance();
          expect(find.byType(MediaPage), findsNothing,
              reason: 'A stale entry may neither push old detail nor fall back to a new media route.');
          expect(requests, isEmpty);
          expect(find.text('内容源配置已更新，请重新打开作品。'), findsOneWidget);
          // Returning from the waiting route refreshes the shelf. Resolve its
          // current card instead of retaining the old lazy element iterator.
          tester.widgetList<CompactShelfCard>(find.byType(CompactShelfCard))
              .singleWhere((card) => card.title == _title).onTap();
          await advance();
          expect(find.byType(MediaPage), findsOneWidget,
              reason: 'The old entry releases its dedupe key for an explicit retry.');
          final page = tester.widget<MediaPage>(find.byType(MediaPage));
          expect(page.episodeId, _progressB.episodeId);
          expect(page.sourceCode, 'B');
          expect(requests.single['episode_id'], _progressB.episodeId);
          expect(debugPlayerPendingSeekForProbe(), const Duration(seconds: 166));
          expect(tester.takeException(), isNull);
          return;
        }
        if (scenario == 'catalogue-failure') {
          expect(find.byType(MediaPage), findsNothing);
          expect(find.text('上次播放线路的剧集加载失败，请稍后重试。'), findsOneWidget);
          expect(requests, isEmpty, reason: 'Failed preferred catalogue must not autoplay another source');
          expect(tester.takeException(), isNull);
          return;
        }
        expect(find.byType(MediaPage), findsOneWidget);
        final page = tester.widget<MediaPage>(find.byType(MediaPage));
        expect(page.episodeId, expectedProgress.episodeId, reason: 'Work preference and explicit history selection retain their own episode');
        expect(page.sourceCode, expectedSource);
        expect(page.episodes.map((e) => e.id), episodes(expectedSource).map((e) => e['id']));
        if (scenario != 'bundled-flags') expect(directories, contains(expectedSource));
        expect(detailRequests, 1,
            reason: 'The sidebar reuses the detail just fetched by the entry');
        expect(directories, [scenario == 'bundled-flags' ? 'A' : expectedSource],
            reason: 'Entry and sidebar must not fetch the same catalogue twice');
        expect(requests.single['episode_id'], expectedProgress.episodeId);
        expect(requests.single['source_code'], expectedSource);
        expect(debugPlayerPendingSeekForProbe(), Duration(seconds: expectedProgress.position));
        expect(tester.takeException(), isNull);
        if (scenario == 'work') {
          // A layout remount belongs to the current page, not the old entry.
          // It must fetch current data instead of replaying the entry snapshot.
          tester.view.physicalSize = const Size(760, 900);
          await advance();
          expect(detailRequests, 2);
          expect(directories, ['B', 'B']);
          tester.view.physicalSize = const Size(1440, 900);
          await advance();
          expect(detailRequests, 3);
          expect(directories, ['B', 'B', 'B']);
          expect(requests, hasLength(1), reason: 'Sidebar remount must not reopen the player');
          expect(tester.takeException(), isNull);
        }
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
        PlaybackDiskCache.debugResetResumeMetadataForTest();
        DiskCache.debugResetForTest();
        ClipDownloader.debugSetDataDir(null);
        CachePage.debugScanRootOverride = null;
        messenger.setMockMethodCallHandler(videoChannel, null);
        messenger.setMockMethodCallHandler(windowChannel, null);
      }
    });
  }
}

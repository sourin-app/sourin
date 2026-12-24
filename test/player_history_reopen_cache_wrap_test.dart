import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';

const _provider = 'history-reopen-fixture';
const _contentId = 'work-42';
const _episodeId = 'ep-14';
const _lineId = 'line-hd-1';
const _title = '历史重进缓存回归测试影片';
const _upstreamUrl = 'https://media.fixture.invalid/ep14/index.m3u8?sig=temp';
const _wrappedUrl = 'http://127.0.0.1:45831/s/abcdef123456/';

void main() {
  late Directory tempRoot;
  late String? previousDataDir;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('history-reopen-wrap-');
    previousDataDir = DiskCache.dataDir;
    DiskCache.init(tempRoot.path);
    PlaybackDiskCache.debugResetResumeMetadataForTest();
    RemoteBridge.instance.stop();
    UiPrefs.debugResetForTest();
    debugPlayerSkipOpenForProbe = true;
    SourinApi.debugSkipMarkerFetcher = (_, _) async => null;
  });

  tearDown(() async {
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = false;
    PlaybackDiskCache.debugTransport = null;
    SourinApi.debugResolveStreamFetcher = null;
    SourinApi.debugSkipMarkerFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
    PlaybackDiskCache.debugResetResumeMetadataForTest();
    DiskCache.debugResetForTest(previousDataDir);
    UiPrefs.debugResetForTest();
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  testWidgets(
    '历史首项部分缓存 0ms RESOLVE_CACHE 重进在详情未返回前仍用 initialCachedIdentity.lineId 包装本地代理缓存',
    (tester) async {
      final cacheCalls = <({String command, Map<String, dynamic> args})>[];
      final events = <String>[];
      var resolveCount = 0;

      // 1. 先通过生产写入路径持久化该集的历史恢复元数据（模拟首次观看并缓存了部分分片）。
      PlaybackDiskCache.debugTransport = (command, args) async {
        expect(command, 'playback_cache_register');
        return <String, dynamic>{
          'cache_enabled': true,
          'stage': 'registered',
          'url': _wrappedUrl,
        };
      };
      await tester.runAsync(() async {
        final firstWrap = await PlaybackDiskCache.wrap(
          sourceId: _provider,
          contentId: _contentId,
          episodeId: _episodeId,
          lineId: _lineId,
          episodeOrder: 14,
          recordResumeIdentity: true,
          url: _upstreamUrl,
          kind: 'vod_hls',
          title: _title,
          episodeTitle: '第14集',
        );
        expect(firstWrap, _wrappedUrl);
        await PlaybackDiskCache.flushResumeMetadataWritesForTest();
      });

      // 模拟返回后重进：清内存缓存，仅靠磁盘恢复元数据 + 历史记录重建 initialCachedIdentity。
      const progress = Progress(
        key: '$_provider:$_contentId:$_episodeId',
        provider: _provider,
        nativeId: _contentId,
        title: _title,
        episodeId: _episodeId,
        episodeTitle: '第14集',
        position: 95,
        duration: 1500,
        updatedAt: 100,
      );
      final initialIdentity = await tester.runAsync(() async {
        PlaybackDiskCache.debugResetResumeMetadataForTest();
        return PlaybackDiskCache.lookupResumeIdentity(
          sourceId: _provider,
          contentId: _contentId,
          progress: const [progress],
        );
      });
      expect(initialIdentity, isNotNull);
      expect(initialIdentity!.lineId, _lineId);
      expect(initialIdentity.episodeId, _episodeId);

      // 2. 配置重进时传输桩：
      //    - playback_cache_reopen 返回 miss（仅部分分片落盘，非完整离线剧集）
      //    - resolveStream 0ms 返回上游 HLS URL（模拟 RESOLVE_CACHE 命中）
      //    - 不响应额外未知命令（例如 playback_cache_release 不得在 mock 下被发出）
      PlaybackDiskCache.debugTransport = (command, args) async {
        cacheCalls.add((command: command, args: Map<String, dynamic>.from(args)));
        if (command == 'playback_cache_reopen') {
          events.add('reopen');
          return const <String, dynamic>{'cache_hit': false};
        }
        if (command == 'playback_cache_register') {
          events.add('register');
          return const <String, dynamic>{
            'cache_enabled': true,
            'stage': 'registered',
            'url': _wrappedUrl,
          };
        }
        throw StateError('Unexpected cache command during mock test: $command');
      };
      SourinApi.debugResolveStreamFetcher = (provider, id, {PlayRequest? req}) async {
        resolveCount++;
        events.add('resolve');
        return const [
          StreamCandidate(
            url: _upstreamUrl,
            kind: 'hls',
            headers: [('Referer', 'https://source.fixture.invalid/')],
          ),
        ];
      };
      SourinCore.debugCallAsyncTransport = (command, args) async {
        if (command == 'get_progress') return progress.toJson();
        if (command == 'list_providers') return const <dynamic>[];
        if (command == 'end_yield_for_seek') return const <String, dynamic>{};
        if (command == 'save_progress') return const <String, dynamic>{};
        if (command == 'patch_progress_metadata') return const <String, dynamic>{};
        return null;
      };

      // 3. 挂载 PlayerPage：模拟从历史记录首项进入（episodes 尚未加载、sourceCode 为 null）。
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: PlayerPage(
            provider: _provider,
            id: _contentId,
            title: _title,
            episodes: const [],
            episodeId: _episodeId,
            episodeTitle: '第14集',
            sourceCode: null,
            initialCachedIdentity: initialIdentity,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      // 4. 断言：先尝试 reopen（miss）-> 0ms resolve -> 必须经 playback_cache_register 包装。
      expect(resolveCount, 1);
      final reopenCalls =
          cacheCalls.where((c) => c.command == 'playback_cache_reopen').toList();
      final registerCalls =
          cacheCalls.where((c) => c.command == 'playback_cache_register').toList();
      expect(reopenCalls, hasLength(1));
      expect(
        registerCalls,
        hasLength(1),
        reason:
            'episodes 为空且 sourceCode 为 null 时必须回退到 initialCachedIdentity.lineId 调用 PlaybackDiskCache.wrap',
      );
      expect(registerCalls.single.args['identity'], {
        'source_id': _provider,
        'content_id': _contentId,
        'episode_id': _episodeId,
        'line_id': _lineId,
        'variant_id': '||hls|video',
      });
      expect(registerCalls.single.args['url'], _upstreamUrl);
      expect(registerCalls.single.args['kind'], 'vod_hls');
      expect(events, ['reopen', 'resolve', 'register']);
      expect(debugPlayerErrorForProbe(), isNull);

      // 5. 卸载播放器时 releaseHandle 不得在 mock 环境下发出额外命令或抛出异常。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
      expect(
        cacheCalls.where((c) => c.command == 'playback_cache_release'),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    },
  );

  test('PlaybackDiskCache.releaseHandle 在非法 handle 或未加载 FFI 时安全静默返回', () async {
    await PlaybackDiskCache.releaseHandle(null);
    await PlaybackDiskCache.releaseHandle('');
    await PlaybackDiskCache.releaseHandle('https://example.invalid/stream.m3u8');
    await PlaybackDiskCache.releaseHandle(_wrappedUrl);
  });
}

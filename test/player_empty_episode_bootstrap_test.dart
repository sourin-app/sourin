import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/media_session.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';

const _streamUrl = 'https://media.invalid/bootstrapped.m3u8';

void _playerTest(String description, WidgetTesterCallback body) {
  testWidgets(description, (tester) async {
    try {
      await body(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
    }
  });
}

Future<MediaSession> _mountIdOnly(
  WidgetTester t, {
  String provider = 'fixture',
  String id = '635',
  String title = '测试影片',
  String? sourceCode,
}) async {
  await t.binding.setSurfaceSize(const Size(1280, 800));
  addTearDown(() => t.binding.setSurfaceSize(null));
  await t.pumpWidget(
    MaterialApp(
      home: PlayerPage(
        provider: provider,
        id: id,
        title: title,
        sourceCode: sourceCode,
      ),
    ),
  );
  await t.pump();
  await t.pump(const Duration(milliseconds: 50));
  return t.state(find.byType(PlayerPage)) as MediaSession;
}

void main() {
  late List<PlayRequest> resolveRequests;
  late List<Map<String, dynamic>> detailCalls;
  late List<Map<String, dynamic>> episodesCalls;

  setUp(() {
    resolveRequests = <PlayRequest>[];
    detailCalls = <Map<String, dynamic>>[];
    episodesCalls = <Map<String, dynamic>>[];
    RemoteBridge.instance.stop();
    UiPrefs.debugResetForTest();
    EntryQualityCache.debugReset();
    debugPlayerSkipOpenForProbe = true;
    PlaybackDiskCache.debugTransport = (_, _) async => null;
    SourinApi.debugSkipMarkerFetcher = (_, _) async => null;
    SourinApi.debugResolveStreamFetcher = (_, _, {PlayRequest? req}) async {
      resolveRequests.add(req!);
      final epId = req.episodeId?.trim() ?? '';
      final flag = req.flag?.trim() ?? '';
      if (epId.isEmpty && flag.isEmpty) {
        throw SourinCoreException('not_found: 剧集参数不完整', 'not_found');
      }
      if (epId.isEmpty) {
        throw SourinCoreException('not_found: 返回地址无效', 'not_found');
      }
      return const [StreamCandidate(url: _streamUrl, kind: 'hls')];
    };
  });

  tearDown(() {
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = false;
    PlaybackDiskCache.debugTransport = null;
    SourinApi.debugSkipMarkerFetcher = null;
    SourinApi.debugResolveStreamFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
    UiPrefs.debugResetForTest();
    EntryQualityCache.debugReset();
  });

  _playerTest('仅传条目 ID 进入播放时先补齐详情首集与线路再 resolveStream，不发空参请求', (t) async {
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'get_detail') {
        detailCalls.add(Map<String, dynamic>.from(args!));
        return {
          'id': 'fixture:635',
          'title': '测试影片',
          'sources': [
            {'code': '线A', 'title': '线A', 'count': 2},
            {'code': '线B', 'title': '线B', 'count': 2},
          ],
          'episodes': [
            {'id': 'lineA@@@ep1', 'title': '第1集', 'flag': '线A'},
            {'id': 'lineA@@@ep2', 'title': '第2集', 'flag': '线A'},
            {'id': 'lineB@@@ep1', 'title': '第1集', 'flag': '线B'},
            {'id': 'lineB@@@ep2', 'title': '第2集', 'flag': '线B'},
          ],
        };
      }
      if (command == 'get_progress') return null;
      return null;
    };

    final session = await _mountIdOnly(t);
    expect(detailCalls, hasLength(1));
    expect(detailCalls.single['provider'], 'fixture');
    expect(detailCalls.single['id'], '635');
    expect(resolveRequests, hasLength(1));
    expect(resolveRequests.single.episodeId, 'lineA@@@ep1');
    expect(resolveRequests.single.flag, '线A');
    expect(resolveRequests.single.sourceCode, '线A');
    expect(resolveRequests.single.episodeOrder, 1);
    expect(session.currentEpisodeId, 'lineA@@@ep1');
    expect(debugPlayerStartPlaybackCallsForProbe(), 1);
    expect(debugPlayerStreamUrlsForProbe(), [_streamUrl]);
  });

  _playerTest('仅传条目 ID 且存在记忆线路或质量缓存最佳线路时优先命中对应线路首集', (t) async {
    EntryQualityCache.recordMeasured(
      'fixture',
      '635',
      height: 2160,
      bestLineCode: '超清4K',
    );
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'get_detail') {
        detailCalls.add(Map<String, dynamic>.from(args!));
        return {
          'id': 'fixture:635',
          'title': '测试影片',
          'episodes': [
            {'id': 'sd@@@ep1', 'title': '第1集', 'flag': '标清'},
            {'id': 'uhd@@@ep1', 'title': '第1集', 'flag': '超清4K'},
          ],
        };
      }
      if (command == 'get_progress') return null;
      return null;
    };

    final session = await _mountIdOnly(t);
    expect(resolveRequests, hasLength(1));
    expect(resolveRequests.single.episodeId, 'uhd@@@ep1');
    expect(resolveRequests.single.flag, '超清4K');
    expect(session.currentEpisodeId, 'uhd@@@ep1');
    expect(debugPlayerStartPlaybackCallsForProbe(), 1);
  });

  _playerTest('detail 未直接带 episodes 时按首条 source 拉取 getEpisodes 补齐首集，不触发空参错误', (t) async {
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'get_detail') {
        detailCalls.add(Map<String, dynamic>.from(args!));
        return {
          'id': 'fixture:635',
          'title': '测试影片',
          'sources': [
            {'code': 'src_main', 'title': '主线', 'count': 2},
          ],
          'episodes': <dynamic>[],
        };
      }
      if (command == 'get_episodes') {
        episodesCalls.add(Map<String, dynamic>.from(args!));
        return [
          {'id': 'src_main@@@ep1', 'title': '第1集', 'flag': 'src_main'},
          {'id': 'src_main@@@ep2', 'title': '第2集', 'flag': 'src_main'},
        ];
      }
      if (command == 'get_progress') return null;
      return null;
    };

    final session = await _mountIdOnly(t, sourceCode: 'src_main');
    expect(episodesCalls, hasLength(1));
    expect(episodesCalls.single['source_code'], 'src_main');
    expect(resolveRequests, hasLength(1));
    expect(resolveRequests.single.episodeId, 'src_main@@@ep1');
    expect(resolveRequests.single.flag, 'src_main');
    expect(session.currentEpisodeId, 'src_main@@@ep1');
    expect(debugPlayerStartPlaybackCallsForProbe(), 1);
  });

  _playerTest('applySession 切到仅带 id 的新源且无 episodes 时同样先补齐详情首集再起播', (t) async {
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'get_detail') {
        detailCalls.add(Map<String, dynamic>.from(args!));
        final id = args['id'] as String;
        if (id == '635') {
          return {
            'id': 'fixture:635',
            'title': '旧片',
            'episodes': [
              {'id': 'old@@@ep1', 'title': '第1集', 'flag': 'A'},
            ],
          };
        }
        return {
          'id': 'other:900',
          'title': '新片',
          'episodes': [
            {'id': 'new@@@ep1', 'title': '第1集', 'flag': 'B'},
          ],
        };
      }
      if (command == 'get_progress') return null;
      return null;
    };

    final session = await _mountIdOnly(t);
    expect(session.currentEpisodeId, 'old@@@ep1');

    await session.applySession(
      const PlayRequestData(
        provider: 'other',
        id: '900',
        title: '新片',
      ),
    );
    await t.pump();
    await t.pump(const Duration(milliseconds: 50));

    expect(resolveRequests.last.episodeId, 'new@@@ep1');
    expect(resolveRequests.last.flag, 'B');
    expect(session.currentEpisodeId, 'new@@@ep1');
    expect(debugPlayerStartPlaybackCallsForProbe(), 2);
  });

  _playerTest('getDetail 失败时回退原 resolveStream 路径，兼容无目录源与隔离测试', (t) async {
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'get_detail') {
        throw SourinCoreException('isolated test has no remote data', 'other');
      }
      if (command == 'get_progress') return null;
      return null;
    };
    SourinApi.debugResolveStreamFetcher = (_, _, {PlayRequest? req}) async {
      resolveRequests.add(req!);
      return const [StreamCandidate(url: _streamUrl, kind: 'hls')];
    };

    await _mountIdOnly(t);
    expect(resolveRequests, hasLength(1));
    expect(resolveRequests.single.episodeId, isNull);
    expect(debugPlayerStartPlaybackCallsForProbe(), 1);
  });
}

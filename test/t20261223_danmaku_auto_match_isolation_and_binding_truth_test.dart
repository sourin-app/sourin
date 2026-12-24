@Tags(['native-media'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/danmaku_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/widgets/danmaku_info_panel.dart';

class _AutoMatchTransport implements DanmakuTransport {
  _AutoMatchTransport({
    required this.matchResponse,
    required this.searchResponse,
    required this.commentText,
  });

  final Map<String, Object?> matchResponse;
  final Map<String, Object?> searchResponse;
  final String commentText;

  final List<String> matchFileNames = <String>[];
  final List<int> commentEpisodeIds = <int>[];

  @override
  Future<DanmakuHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    if (uri.path.endsWith('/version')) {
      return const DanmakuHttpResponse(
        statusCode: 200,
        body: '{"version":"fixture"}',
      );
    }
    if (uri.path.endsWith('/match')) {
      if (body != null && body.isNotEmpty) {
        final j = jsonDecode(body) as Map<String, dynamic>;
        matchFileNames.add((j['fileName'] ?? '').toString());
      }
      return DanmakuHttpResponse(
        statusCode: 200,
        body: jsonEncode(matchResponse),
      );
    }
    if (uri.path.contains('/search/episodes')) {
      return DanmakuHttpResponse(
        statusCode: 200,
        body: jsonEncode(searchResponse),
      );
    }
    if (uri.path.contains('/comment/')) {
      final epId = int.tryParse(uri.pathSegments.last) ?? 0;
      commentEpisodeIds.add(epId);
      return DanmakuHttpResponse(
        statusCode: 200,
        body: jsonEncode({
          'count': 1,
          'comments': [
            {
              'cid': 1,
              'p': '5.0,1,16777215,u1',
              'm': commentText,
            },
          ],
        }),
      );
    }
    return const DanmakuHttpResponse(statusCode: 404, body: '{}');
  }

  @override
  void close() {}
}

final List<Episode> _elevenEpisodes = List<Episode>.generate(
  11,
  (i) => Episode(id: 'ep-${i + 1}', title: '第${i + 1}集'),
);

Future<void> _mountPlayer(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 800);
  addTearDown(tester.view.reset);
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox());
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(seconds: 3));
    }
  });
  await tester.pumpWidget(
    MaterialApp(
      home: PlayerPage(
        provider: 'fixture-src',
        id: 'work-164329',
        title: '测试剧集甲',
        episodes: _elevenEpisodes,
        episodeIndex: 10,
        episodeId: 'ep-11',
        episodeTitle: '第11集',
      ),
    ),
  );
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  late Directory cacheDir;

  setUpAll(() {
    final dll = File('build/windows/x64/libmpv/libmpv-2.dll');
    if (dll.existsSync()) {
      MediaKit.ensureInitialized(libmpv: dll.absolute.path);
    }
  });

  setUp(() async {
    cacheDir = Directory.systemTemp.createTempSync('dm-isolation-player-');
    DanmakuDiskCache.debugResetForTest(dir: cacheDir);
    UiPrefs.debugResetForTest(<String, String>{});
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = true;
    SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
    SourinApi.debugResolveStreamFetcher = (_, __, {PlayRequest? req}) async =>
        [];
    SourinCore.debugCallAsyncTransport = (command, args) async {
      if (command == 'save_progress') return {};
      throw SourinCoreException('No fixture data', 'other');
    };
  });

  tearDown(() async {
    debugSetDanmakuTransportForTest(null);
    debugPlayerDanmakuLocalProbeTransportForTest = null;
    RemoteBridge.instance.stop();
    debugPlayerSkipOpenForProbe = false;
    SourinApi.debugSkipMarkerFetcher = null;
    SourinApi.debugResolveStreamFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
    UiPrefs.debugResetForTest(<String, String>{});
    DanmakuDiskCache.debugResetForTest();
    if (cacheDir.existsSync()) {
      cacheDir.deleteSync(recursive: true);
    }
  });

  testWidgets(
    'unmatched auto-lookup ignores polluted legacy cache, shows 0 danmaku, and stays unbound',
    (tester) async {
      final legacyEpKey = DanmakuDiskCache.danApiEpisodeKey(
        endpointScope: 'builtin-public',
        episodeId: 10002,
      );
      final pollutedAutoKey = DanmakuDiskCache.danApiAutoKey(
        provider: 'fixture-src',
        contentId: 'work-164329',
        episodeKey: 'ep-11',
        fileName: '测试剧集甲 S01E11',
      );
      await tester.runAsync(() async {
        await DanmakuDiskCache.instance.write(
          key: legacyEpKey,
          channel: DanmakuCacheChannel.danApi,
          comments: const [
            DanmakuComment(cid: 1, time: 2, text: '跨作品污染弹幕'),
          ],
        );
        await DanmakuDiskCache.instance.write(
          key: pollutedAutoKey,
          channel: DanmakuCacheChannel.danApi,
          comments: const [
            DanmakuComment(cid: 2, time: 3, text: '旧版错配脏缓存弹幕'),
          ],
          meta: const {
            'match': {
              'episodeId': 10002,
              'animeTitle': '完全无关电影乙',
              'episodeTitle': '第1集',
              'shift': 0.0,
            },
          },
        );
      });

      final transport = _AutoMatchTransport(
        matchResponse: {
          'isMatched': true,
          'matches': [
            {
              'episodeId': 10002,
              'animeId': 9001,
              'animeTitle': '完全无关电影乙',
              'episodeTitle': '第1集',
            },
          ],
        },
        searchResponse: {
          'animes': [
            {
              'animeId': 9002,
              'animeTitle': '毫不相干作品丙',
              'episodes': [
                {'episodeId': 10002, 'episodeTitle': '第11集'},
              ],
            },
          ],
        },
        commentText: '绝不应该被拉取的错配弹幕',
      );
      debugSetDanmakuTransportForTest(transport);
      debugPlayerDanmakuLocalProbeTransportForTest = transport;

      await _mountPlayer(tester);
      final count = await tester.runAsync(
        () => debugPlayerLoadDanmakuForProbe('测试剧集甲'),
      );
      await tester.pump();

      expect(transport.matchFileNames, contains('测试剧集甲 S01E11'));
      expect(transport.commentEpisodeIds, isEmpty);
      expect(count, 0);
      expect(debugPlayerDanmakuCount(), 0);
      final bindings = debugPlayerDanmakuBindingsForTest()!;
      final danApiRow = bindings.firstWhere(
        (r) => r.route == DanmakuBindRoute.danApi,
      );
      expect(danApiRow.bound, isFalse);
      expect(danApiRow.bindId, 0);
      expect(danApiRow.active, isFalse);
      expect(danApiRow.note, isEmpty);
    },
  );

  testWidgets(
    'verified auto-match uses S01E11, reports autoSearch, and does not fake a persistent binding',
    (tester) async {
      final transport = _AutoMatchTransport(
        matchResponse: {
          'isMatched': true,
          'matches': [
            {
              'episodeId': 10011,
              'animeId': 501,
              'animeTitle': '测试剧集甲',
              'episodeTitle': '第11集',
            },
          ],
        },
        searchResponse: const {'animes': []},
        commentText: '第11集正确弹幕',
      );
      debugSetDanmakuTransportForTest(transport);
      debugPlayerDanmakuLocalProbeTransportForTest = transport;

      await _mountPlayer(tester);
      final count = await tester.runAsync(
        () => debugPlayerLoadDanmakuForProbe('测试剧集甲'),
      );
      await tester.pump();

      expect(transport.matchFileNames, contains('测试剧集甲 S01E11'));
      expect(transport.commentEpisodeIds, [10011]);
      expect(count, 1);
      expect(debugPlayerDanmakuCount(), 1);

      final info = debugPlayerDanmakuInfoForTest()!;
      expect(info.match, DanmakuPairKind.autoSearch);
      expect(info.title, contains('测试剧集甲'));

      final bindings = debugPlayerDanmakuBindingsForTest()!;
      final danApiRow = bindings.firstWhere(
        (r) => r.route == DanmakuBindRoute.danApi,
      );
      expect(danApiRow.bound, isFalse);
      expect(danApiRow.bindId, 0);
      expect(danApiRow.active, isTrue);
      expect(danApiRow.note, '自动匹配（未绑定）');
    },
  );
}

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/danmaku_cache.dart';

class _StubTransport implements DanmakuTransport {
  _StubTransport(this._handler);

  final Future<DanmakuHttpResponse> Function(
    String method,
    Uri uri,
    String? body,
  ) _handler;

  final List<String> paths = <String>[];
  final List<String?> bodies = <String?>[];

  @override
  Future<DanmakuHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    paths.add(uri.path + (uri.hasQuery ? '?${uri.query}' : ''));
    bodies.add(body);
    return _handler(method, uri, body);
  }

  @override
  void close() {}
}

DanmakuHttpResponse _okJson(Object payload) => DanmakuHttpResponse(
  statusCode: 200,
  body: jsonEncode(payload),
);

void main() {
  group('danmakuBuildMatchFileName', () {
    test('appends canonical S01E11 for multi-episode series', () {
      expect(
        danmakuBuildMatchFileName(
          title: '测试剧集甲',
          episodeTitle: '第11集',
          episodeIndex: 10,
          episodeCount: 24,
        ),
        '测试剧集甲 S01E11',
      );
    });

    test('preserves explicit season number from title', () {
      expect(
        danmakuBuildMatchFileName(
          title: '测试剧集甲 第二季',
          episodeTitle: '第11集',
          episodeIndex: 10,
          episodeCount: 24,
        ),
        '测试剧集甲 第二季 S02E11',
      );
    });

    test('keeps single-entry movie title without forcing S01E01', () {
      expect(
        danmakuBuildMatchFileName(
          title: '测试电影甲',
          episodeTitle: '正片',
          episodeIndex: 0,
          episodeCount: 1,
        ),
        '测试电影甲',
      );
    });

    test('does not duplicate SxxExx if already present', () {
      expect(
        danmakuBuildMatchFileName(
          title: '测试剧集甲 S02E05',
          episodeTitle: '第5集',
          episodeIndex: 4,
          episodeCount: 12,
        ),
        '测试剧集甲 S02E05',
      );
    });
  });

  group('danmaku relevance & episode verification', () {
    test('rejects unrelated titles and numeric-only false positives', () {
      expect(danmakuIsTitleRelevant('测试剧集甲', '完全无关电影乙'), isFalse);
      expect(danmakuIsTitleRelevant('测试剧集甲', '我11'), isFalse);
      expect(danmakuIsTitleRelevant('测试剧集甲 第一季', '测试剧集甲 第二季'), isFalse);
    });

    test('accepts matching titles with common source/year suffixes', () {
      expect(
        danmakuIsTitleRelevant('测试剧集甲', '测试剧集甲 (2026) from ext'),
        isTrue,
      );
      expect(danmakuIsTitleRelevant('测试剧集甲 S01E11', '测试剧集甲'), isTrue);
    });

    test('verifies episode number strictly when expected episode is known', () {
      const ep1 = DanmakuMatch(
        episodeId: 10001,
        animeTitle: '测试剧集甲',
        episodeTitle: '第1集',
      );
      const ep11 = DanmakuMatch(
        episodeId: 10011,
        animeTitle: '测试剧集甲',
        episodeTitle: '第11集',
      );
      const special = DanmakuMatch(
        episodeId: 10099,
        animeTitle: '测试剧集甲',
        episodeTitle: 'SP11 花絮',
      );
      expect(danmakuIsEpisodeMatch(ep1, 11), isFalse);
      expect(danmakuIsEpisodeMatch(special, 11), isFalse);
      expect(danmakuIsEpisodeMatch(ep11, 11), isTrue);
      expect(danmakuIsEpisodeMatch(ep1, null), isTrue);
    });

    test('picks verified candidate over unrelated first item', () {
      final picked = danmakuPickVerifiedMatch(
        const [
          DanmakuMatch(
            episodeId: 10002,
            animeTitle: '完全无关电影乙',
            episodeTitle: '第11集',
          ),
          DanmakuMatch(
            episodeId: 10001,
            animeTitle: '测试剧集甲',
            episodeTitle: '第1集',
          ),
          DanmakuMatch(
            episodeId: 10011,
            animeTitle: '测试剧集甲 (2026)',
            episodeTitle: '第11集',
          ),
        ],
        expectedTitle: '测试剧集甲',
        expectedEpisode: 11,
      );
      expect(picked?.episodeId, 10011);
    });
  });

  group('ExternalDanmakuClient.loadFor verifyMatch', () {
    test('throws DanmakuNoMatch when all match and search candidates are unrelated', () async {
      final t = _StubTransport((method, uri, body) async {
        if (uri.path.endsWith('/match')) {
          return _okJson({
            'isMatched': true,
            'matches': [
              {
                'episodeId': 10002,
                'animeId': 99,
                'animeTitle': '完全无关电影乙',
                'episodeTitle': '第1集',
              },
            ],
          });
        }
        if (uri.path.contains('/search/episodes')) {
          return _okJson({
            'animes': [
              {
                'animeId': 88,
                'animeTitle': '我11',
                'episodes': [
                  {'episodeId': 10002, 'episodeTitle': '第11集'},
                ],
              },
            ],
          });
        }
        fail('Should not fetch comments for rejected candidates: $uri');
      });

      final client = ExternalDanmakuClient(
        transport: t,
        endpoint: const DanmakuEndpoint(baseUrl: 'https://danmu.example.test'),
      );

      await expectLater(
        client.loadFor(
          fileName: '测试剧集甲 S01E11',
          anime: '测试剧集甲',
          episode: '第11集',
          verifyMatch: true,
        ),
        throwsA(isA<DanmakuNoMatch>()),
      );
    });

    test('falls back to search when /match returns wrong episode (ep 1 instead of ep 11)', () async {
      final fetchedEpIds = <int>[];
      final t = _StubTransport((method, uri, body) async {
        if (uri.path.endsWith('/match')) {
          return _okJson({
            'isMatched': true,
            'matches': [
              {
                'episodeId': 10001,
                'animeId': 1,
                'animeTitle': '测试剧集甲',
                'episodeTitle': '第1集',
              },
            ],
          });
        }
        if (uri.path.contains('/search/episodes')) {
          return _okJson({
            'animes': [
              {
                'animeId': 1,
                'animeTitle': '测试剧集甲',
                'episodes': [
                  {'episodeId': 10001, 'episodeTitle': '第1集'},
                  {'episodeId': 10011, 'episodeTitle': '第11集'},
                ],
              },
            ],
          });
        }
        if (uri.path.contains('/comment/')) {
          final id = int.parse(uri.pathSegments.last);
          fetchedEpIds.add(id);
          return _okJson({
            'count': 1,
            'comments': [
              {'cid': 7, 'p': '10.0,1,16777215,u1', 'm': '第11集真弹幕'},
            ],
          });
        }
        return const DanmakuHttpResponse(statusCode: 404, body: '{}');
      });

      final client = ExternalDanmakuClient(
        transport: t,
        endpoint: const DanmakuEndpoint(baseUrl: 'https://danmu.example.test'),
      );

      final result = await client.loadFor(
        fileName: '测试剧集甲 S01E11',
        anime: '测试剧集甲',
        episode: '第11集',
        verifyMatch: true,
      );
      expect(fetchedEpIds, [10011]);
      expect(result.match?.episodeId, 10011);
      expect(result.comments.single.text, '第11集真弹幕');
    });
  });

  group('DanmakuDiskCache.danApiPinnedKey isolation', () {
    test('isolates volatile episodeId across distinct works and episodes', () {
      final workA = DanmakuDiskCache.danApiPinnedKey(
        endpointScope: 'builtin-public',
        provider: 'fixture-a',
        contentId: 'work-a',
        episodeKey: 'ep-1',
        episodeId: 10002,
      );
      final workB = DanmakuDiskCache.danApiPinnedKey(
        endpointScope: 'builtin-public',
        provider: 'fixture-b',
        contentId: 'work-b',
        episodeKey: 'ep-11',
        episodeId: 10002,
      );
      expect(workA, isNot(workB));
      expect(workA, startsWith('v1:danapi:pin:'));
      expect(workB, startsWith('v1:danapi:pin:'));
    });
  });
}

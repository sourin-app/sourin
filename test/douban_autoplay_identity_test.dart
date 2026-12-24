import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/douban_autoplay_resolver.dart';
import 'package:sourin_spike/core/sourin_api.dart';

const _target = MediaItem(id: 'catalog:1', title: '星海 第二季', year: '2025');
const _episode = Episode(id: 'feature', title: '第1集', index: 1);
const _streams = [StreamCandidate(url: 'https://example.invalid/feature.m3u8')];

SearchStreamEvent _hit(List<MediaItem> items) => SearchStreamEvent(
  kind: SearchEventKind.hit,
  provider: 'vod',
  providerName: '点播源',
  items: items,
);

void main() {
  setUp(DoubanAutoPlayResolver.debugResetRunners);
  tearDown(DoubanAutoPlayResolver.debugResetRunners);

  test('先按原作品筛选再截取候选，复用同名搜索缓存时重新核对年份', () async {
    var searches = 0;
    final probed = <String>[];
    final resolver = DoubanAutoPlayResolver(
      maxConcurrency: 1,
      searchRunner: (_, emit) async {
        searches++;
        emit(
          _hit(const [
            MediaItem(id: 'vod:2020', title: '星海 第二季', year: '2020'),
            MediaItem(id: 'vod:season', title: '星海 第一季'),
            MediaItem(id: 'vod:edition', title: '星海 第二季 剧场版'),
            MediaItem(id: 'vod:extra', title: '星海 第二季 剧情解读'),
            MediaItem(id: 'vod:2025', title: '星海 S02 4K', year: '2025'),
          ]),
        );
      },
      detailRunner: (provider, id) async {
        probed.add(id);
        return MediaDetail(
          id: '$provider:$id',
          title: '星海 第2季',
          episodes: const [_episode],
        );
      },
      resolveRunner: (_, _, {req}) async => _streams,
    );

    final current = await resolver.resolve(_target, checkHistory: false);
    final old = await resolver.resolve(
      const MediaItem(id: 'catalog:2', title: '星海 第二季', year: '2020'),
      checkHistory: false,
    );
    expect(current.match?.mediaId, '2025');
    expect(old.match?.mediaId, '2020');
    expect(probed, ['2025', '2020']);
    expect(searches, 1);
  });

  test('目录缺年时也核对命中与详情的年份；衍生、错季和年份冲突均不得解析流', () async {
    final resolved = <String>[];
    final resolver = DoubanAutoPlayResolver(
      searchRunner: (_, emit) async {
        emit(
          _hit(const [
            MediaItem(id: 'vod:year', title: '星海 第二季', year: '2020'),
            MediaItem(id: 'vod:clip', title: '星海 第二季'),
            MediaItem(id: 'vod:season', title: '星海 第二季'),
          ]),
        );
      },
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: switch (id) {
          'clip' => '星海 第二季 剧情解读',
          'season' => '星海 S03',
          _ => '星海 第二季',
        },
        meta: const {'year': 2025},
        episodes: const [_episode],
      ),
      resolveRunner: (provider, id, {req}) async {
        resolved.add(id);
        return _streams;
      },
    );

    final result = await resolver.resolve(
      const MediaItem(id: 'catalog:1', title: '星海 第二季'),
      checkHistory: false,
    );
    expect(result.isSuccess, isFalse);
    expect(result.triedAttempts, hasLength(3));
    expect(resolved, isEmpty);
  });

  test('历史、当前源、缓存均须复核详情，失效后仅对新命中的正片解析流', () async {
    WorkSearchMemoryCache.put(_target.title, [
      _hit(const [MediaItem(id: 'vod:cached', title: '星海 第二季')]),
    ]);
    final probes = <String>[];
    final resolved = <String>[];
    final resolver = DoubanAutoPlayResolver(
      historyRunner: ({limit = 100}) async => const [
        HistoryEntry(
          key: 'old:history',
          provider: 'old',
          nativeId: 'history',
          title: '星海 第二季',
          position: 230,
        ),
      ],
      enabledProvidersRunner: () async => const {'old', 'current', 'vod'},
      progressRunner: (_, _) async => null,
      searchRunner: (_, emit) async {
        emit(_hit(const [MediaItem(id: 'vod:fresh', title: '星海 S02')]));
      },
      detailRunner: (provider, id) async {
        probes.add(id);
        return MediaDetail(
          id: '$provider:$id',
          title: switch (id) {
            'history' => '星海 第二季 番外',
            'cached' => '星海 第二季 解读',
            _ => '星海 第二季',
          },
          meta: {'year': id == 'preferred' ? 2020 : 2025},
          episodes: const [
            Episode(id: 'trailer', title: '预告'),
            _episode,
          ],
        );
      },
      resolveRunner: (provider, id, {req}) async {
        resolved.add('$provider:$id');
        return _streams;
      },
    );

    final result = await resolver.resolve(
      const MediaItem(id: 'current:preferred', title: '星海 第二季', year: '2025'),
      preferCurrentSource: true,
    );
    expect(probes, ['history', 'preferred', 'cached', 'fresh']);
    expect(resolved, ['vod:feature']);
    expect(result.match?.mediaId, 'fresh');
    expect(result.match?.resumePosition, 0);
    expect(result.match?.fromHistory, isFalse);
  });

  test('明确手选只解析指定来源与集号，独立拉取剧集后仍保留进度和线路', () async {
    final resolved = <(String, String, String?)>[];
    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '星海 第2季',
        meta: const {'year': 2025},
        sources: const [PlaySource(code: 'inline', title: '自选线路')],
      ),
      episodesRunner: (_, _, _) async => const [
        Episode(id: 'clip', title: '剧情解析'),
        _episode,
        Episode(id: 'six', title: '第6集', index: 6),
        Episode(id: 'seven', title: '第7集', index: 7),
      ],
      resolveRunner: (provider, id, {req}) async {
        resolved.add((provider, id, req?.sourceCode));
        return _streams;
      },
    );
    final result = await resolver.resolveSelected(
      _target,
      selection: const MediaItem(id: 'chosen:11', title: '星海 S02 4K'),
      episodeNumber: 6,
      position: 375,
      isCancelled: () => false,
    );
    expect(resolved, [('chosen', 'six', 'inline')]);
    expect(result.match?.episodeId, 'six');
    expect(result.match?.episodeIndex, 1);
    expect(result.match?.resumePosition, 375);
    expect(result.match?.episodes.map((e) => e.id), [
      'feature',
      'six',
      'seven',
    ]);
  });

  test('相同 ID 不覆盖历史片名冲突；等价季号命中后不套用其他版本的进度', () async {
    final probes = <String>[];
    final resolver = DoubanAutoPlayResolver(
      historyRunner: ({limit = 100}) async => const [
        HistoryEntry(
          key: 'current:preferred',
          provider: 'current',
          nativeId: 'preferred',
          title: '星海 第二季 2020',
          watchedAt: 20,
        ),
        HistoryEntry(
          key: 'vod:valid',
          provider: 'vod',
          nativeId: 'valid',
          title: '星海 S02 4K',
          episodeTitle: '第2集',
          position: 85,
          watchedAt: 10,
        ),
      ],
      enabledProvidersRunner: () async => const {'current', 'vod'},
      progressRunner: (provider, id) async => Progress(
        key: '$provider:$id',
        provider: provider,
        nativeId: id,
        title: '星海 第二季 剧场版',
        episodeId: 'feature',
        position: 900,
      ),
      searchRunner: (_, _) async {},
      detailRunner: (provider, id) async {
        probes.add(id);
        return MediaDetail(
          id: '$provider:$id',
          title: '星海 第二季',
          episodes: const [
            _episode,
            Episode(id: 'second', title: '第2集', index: 2),
          ],
        );
      },
      resolveRunner: (_, _, {req}) async => _streams,
    );

    final result = await resolver.resolve(
      const MediaItem(id: 'current:preferred', title: '星海 第二季', year: '2025'),
      preferCurrentSource: true,
    );
    expect(probes, ['valid']);
    expect(result.match?.fromHistory, isTrue);
    expect(result.match?.episodeId, 'second');
    expect(result.match?.episodeIndex, 1);
    expect(result.match?.resumePosition, 85);
  });
}

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/douban_autoplay_resolver.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/widgets/line_quality_builder.dart';

void main() {
  setUp(() {
    DoubanAutoPlayResolver.debugResetRunners();
    EntryQualityCache.debugReset();
    SourceQualityCache.debugReset();
    LineQualityBuilder.debugProbeRunner = null;
    LineQualityBuilder.debugClearCache();
  });

  tearDown(() {
    LineQualityBuilder.debugProbeRunner = null;
    LineQualityBuilder.debugClearCache();
    EntryQualityCache.debugReset();
    SourceQualityCache.debugReset();
    DoubanAutoPlayResolver.debugResetRunners();
  });

  test('1. 自动选源播放并发探测同集多线路并自动起播最高 2160P 线路而非首位 720P', () async {
    final resolvedEpisodeIds = <String>[];
    final resolvedSourceCodes = <String?>[];
    var probeCalls = 0;

    final resolver = DoubanAutoPlayResolver(
      initialWaitWindow: const Duration(milliseconds: 50),
      searchRunner: (keyword, onEvent) async {
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'csp-multi',
            providerName: '多线源',
            items: [MediaItem(id: 'csp-multi:101', title: '沙丘2')],
          ),
        );
        onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
      },
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '沙丘2',
        episodes: const [
          Episode(id: 'ep-720', title: 'HD国语', index: 1, flag: 'R蓝光'),
          Episode(id: 'ep-1080', title: '超清', index: 1, flag: 'B超高清'),
          Episode(id: 'ep-4k', title: '4K', index: 1, flag: '高清4k'),
        ],
      ),
      probeLineQualitiesRunner: ({
        required provider,
        required contentId,
        required episodes,
        required current,
        timeout,
      }) async {
        probeCalls++;
        expect(provider, 'csp-multi');
        expect(contentId, '101');
        expect(current.id, 'ep-720');
        return const LineQualitySnapshot({
          'R蓝光': (height: 720, declared: false, latencyMs: 60, failed: false),
          'B超高清': (height: 1080, declared: false, latencyMs: 80, failed: false),
          '高清4k': (height: 2160, declared: false, latencyMs: 120, failed: false),
        });
      },
      resolveRunner: (provider, episodeId, {req}) async {
        resolvedEpisodeIds.add(episodeId);
        resolvedSourceCodes.add(req?.sourceCode);
        return [StreamCandidate(url: 'https://cdn.example.com/$episodeId.m3u8')];
      },
      historyRunner: ({limit = 100}) async => const [],
    );

    final result = await resolver.resolve(
      const MediaItem(
        id: 'csp-douban:101',
        provider: 'csp-douban',
        title: '沙丘2',
      ),
    );

    expect(result.isSuccess, isTrue);
    expect(probeCalls, 1);
    expect(resolvedEpisodeIds, ['ep-4k']);
    expect(resolvedSourceCodes, ['高清4k']);
    expect(result.match!.episodeId, 'ep-4k');
    expect(result.match!.sourceCode, '高清4k');
    expect(result.match!.episodeIndex, 2);
  });

  test('2. 同分辨率按更低延迟优选线路', () async {
    final resolver = DoubanAutoPlayResolver(
      initialWaitWindow: const Duration(milliseconds: 50),
      searchRunner: (_, onEvent) async {
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'csp-tie',
            providerName: '同档源',
            items: [MediaItem(id: 'csp-tie:202', title: '三体')],
          ),
        );
        onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
      },
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '三体',
        episodes: const [
          Episode(id: 'slow-1', title: '第1集', index: 1, flag: '慢线'),
          Episode(id: 'fast-1', title: '第1集', index: 1, flag: '快线'),
        ],
      ),
      probeLineQualitiesRunner: ({
        required provider,
        required contentId,
        required episodes,
        required current,
        timeout,
      }) async => const LineQualitySnapshot({
        '慢线': (height: 1080, declared: false, latencyMs: 320, failed: false),
        '快线': (height: 1080, declared: false, latencyMs: 45, failed: false),
      }),
      resolveRunner: (provider, episodeId, {req}) async => [
        StreamCandidate(url: 'https://cdn.example.com/$episodeId.m3u8'),
      ],
      historyRunner: ({limit = 100}) async => const [],
    );

    final result = await resolver.resolve(
      const MediaItem(id: 'csp-douban:202', provider: 'csp-douban', title: '三体'),
    );

    expect(result.isSuccess, isTrue);
    expect(result.match!.episodeId, 'fast-1');
    expect(result.match!.sourceCode, '快线');
  });

  test('3. 探测超时或异常时静默安全回退原线路，不阻断起播', () async {
    final resolvedIds = <String>[];
    final resolver = DoubanAutoPlayResolver(
      initialWaitWindow: const Duration(milliseconds: 50),
      probeTimeout: const Duration(milliseconds: 800),
      searchRunner: (_, onEvent) async {
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'csp-timeout',
            providerName: '超时源',
            items: [MediaItem(id: 'csp-timeout:303', title: '繁花')],
          ),
        );
        onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
      },
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '繁花',
        episodes: const [
          Episode(id: 'orig-1', title: '第1集', index: 1, flag: '线路1'),
          Episode(id: 'alt-1', title: '第1集', index: 1, flag: '线路2'),
        ],
      ),
      probeLineQualitiesRunner: ({
        required provider,
        required contentId,
        required episodes,
        required current,
        timeout,
      }) => Completer<LineQualitySnapshot>().future,
      resolveRunner: (provider, episodeId, {req}) async {
        resolvedIds.add(episodeId);
        return [StreamCandidate(url: 'https://cdn.example.com/$episodeId.m3u8')];
      },
      historyRunner: ({limit = 100}) async => const [],
    );

    final result = await resolver.resolve(
      const MediaItem(id: 'csp-douban:303', provider: 'csp-douban', title: '繁花'),
    );

    expect(result.isSuccess, isTrue);
    expect(resolvedIds, ['orig-1']);
    expect(result.match!.episodeId, 'orig-1');
    expect(result.match!.sourceCode, '线路1');
  });

  test('4. 探测选出的最高画质线路解析失败时自动回退原线路兜底起播', () async {
    final resolvedIds = <String>[];
    final resolver = DoubanAutoPlayResolver(
      initialWaitWindow: const Duration(milliseconds: 50),
      searchRunner: (_, onEvent) async {
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'csp-fallback',
            providerName: '兜底源',
            items: [MediaItem(id: 'csp-fallback:404', title: '流浪地球2')],
          ),
        );
        onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
      },
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '流浪地球2',
        episodes: const [
          Episode(id: 'ep-720', title: '正片', index: 1, flag: '线路1'),
          Episode(id: 'ep-4k-broken', title: '正片', index: 1, flag: '线路4K'),
        ],
      ),
      probeLineQualitiesRunner: ({
        required provider,
        required contentId,
        required episodes,
        required current,
        timeout,
      }) async => const LineQualitySnapshot({
        '线路1': (height: 720, declared: false, latencyMs: 80, failed: false),
        '线路4K': (height: 2160, declared: false, latencyMs: 60, failed: false),
      }),
      resolveRunner: (provider, episodeId, {req}) async {
        resolvedIds.add(episodeId);
        if (episodeId == 'ep-4k-broken') {
          return const [];
        }
        return [StreamCandidate(url: 'https://cdn.example.com/$episodeId.m3u8')];
      },
      historyRunner: ({limit = 100}) async => const [],
    );

    final result = await resolver.resolve(
      const MediaItem(
        id: 'csp-douban:404',
        provider: 'csp-douban',
        title: '流浪地球2',
      ),
    );

    expect(result.isSuccess, isTrue);
    expect(resolvedIds, ['ep-4k-broken', 'ep-720']);
    expect(result.match!.episodeId, 'ep-720');
    expect(result.match!.sourceCode, '线路1');
  });

  test('5. 历史续播明确指定 episodeId 时不误切线路；未绑定 episodeId 时仍可优选最高画质线路', () async {
    var probeCalls = 0;

    DoubanAutoPlayResolver buildResolver({required String? progressEpisodeId}) =>
        DoubanAutoPlayResolver(
          initialWaitWindow: const Duration(milliseconds: 50),
          detailRunner: (provider, id) async => MediaDetail(
            id: '$provider:$id',
            title: '庆余年',
            episodes: const [
              Episode(id: 'l1-e2', title: '第2集', index: 2, flag: '线路1'),
              Episode(id: 'l2-e2', title: '第2集', index: 2, flag: '线路4K'),
            ],
          ),
          historyRunner: ({limit = 100}) async => const [
            HistoryEntry(
              key: 'csp-hist:505',
              provider: 'csp-hist',
              nativeId: '505',
              title: '庆余年',
              episodeTitle: '第2集',
              position: 180,
              duration: 2700,
              watchedAt: 8888,
            ),
          ],
          progressRunner: (provider, id) async => Progress(
            key: 'csp-hist:505',
            provider: 'csp-hist',
            nativeId: '505',
            title: '庆余年',
            episodeId: progressEpisodeId,
            episodeTitle: '第2集',
            position: 185,
            duration: 2700,
          ),
          enabledProvidersRunner: () async => const {'csp-hist'},
          probeLineQualitiesRunner: ({
            required provider,
            required contentId,
            required episodes,
            required current,
            timeout,
          }) async {
            probeCalls++;
            return const LineQualitySnapshot({
              '线路1': (height: 720, declared: false, latencyMs: 100, failed: false),
              '线路4K': (height: 2160, declared: false, latencyMs: 70, failed: false),
            });
          },
          resolveRunner: (provider, episodeId, {req}) async => [
            StreamCandidate(url: 'https://cdn.example.com/$episodeId.m3u8'),
          ],
        );

    // 情况 A：历史记录明确绑定 episodeId -> 不触发探测，锁定原线路
    final locked = await buildResolver(progressEpisodeId: 'l1-e2').resolve(
      const MediaItem(id: 'csp-douban:505', provider: 'csp-douban', title: '庆余年'),
    );
    expect(locked.isSuccess, isTrue);
    expect(probeCalls, 0);
    expect(locked.match!.episodeId, 'l1-e2');
    expect(locked.match!.sourceCode, '线路1');
    expect(locked.match!.fromHistory, isTrue);

    // 情况 B：历史记录仅记录集名未绑定 episodeId -> 触发探测并优选 4K 同集
    final unlocked = await buildResolver(progressEpisodeId: null).resolve(
      const MediaItem(id: 'csp-douban:505', provider: 'csp-douban', title: '庆余年'),
    );
    expect(unlocked.isSuccess, isTrue);
    expect(probeCalls, 1);
    expect(unlocked.match!.episodeId, 'l2-e2');
    expect(unlocked.match!.sourceCode, '线路4K');
    expect(unlocked.match!.fromHistory, isTrue);
  });

  test('6. 默认探测路径走 LineQualityBuilder.probeSameEpisode 并复用进程级缓存', () async {
    var nativeProbeCalls = 0;
    LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) async {
      nativeProbeCalls++;
      return const {
        '线路1': (height: 720, declared: false, latencyMs: 90, failed: false),
        '线路4K': (height: 2160, declared: false, latencyMs: 75, failed: false),
      };
    };

    final resolver = DoubanAutoPlayResolver(
      initialWaitWindow: const Duration(milliseconds: 50),
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '热辣滚烫',
        episodes: const [
          Episode(id: 'm-1', title: 'HD国语', index: 1, flag: '线路1'),
          Episode(id: 'm-2', title: '全1集', index: 1, flag: '线路4K'),
        ],
      ),
      resolveRunner: (provider, episodeId, {req}) async => [
        StreamCandidate(url: 'https://cdn.example.com/$episodeId.m3u8'),
      ],
      historyRunner: ({limit = 100}) async => const [],
    );

    final first = await resolver.resolve(
      const MediaItem(
        id: 'csp-cache:606',
        provider: 'csp-cache',
        title: '热辣滚烫',
      ),
      preferCurrentSource: true,
    );
    expect(first.isSuccess, isTrue);
    expect(first.match!.episodeId, 'm-2');
    expect(first.match!.sourceCode, '线路4K');
    expect(nativeProbeCalls, 1);

    // 二次进入同作品复用 LineQualityBuilder 进程级缓存，不重复探测
    final second = await resolver.resolve(
      const MediaItem(
        id: 'csp-cache:606',
        provider: 'csp-cache',
        title: '热辣滚烫',
      ),
      preferCurrentSource: true,
    );
    expect(second.isSuccess, isTrue);
    expect(second.match!.episodeId, 'm-2');
    expect(nativeProbeCalls, 1);
  });

  test('7. 自动寻源并发 3 源：淘汰快速 403 坏源，在择优窗口内等待并胜出稍慢的 4K 源而非先到的 720P 源', () async {
    final resolvedProviders = <String>[];

    final resolver = DoubanAutoPlayResolver(
      initialWaitWindow: const Duration(milliseconds: 30),
      selectionGraceWindow: const Duration(milliseconds: 600),
      minQualityCandidates: 3,
      maxConcurrency: 4,
      searchRunner: (_, onEvent) async {
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-bad-403',
            providerName: '坏源A',
            items: [MediaItem(id: 'src-bad-403:1', title: '沙丘2')],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-fast-720',
            providerName: '普通源B',
            items: [MediaItem(id: 'src-fast-720:2', title: '沙丘2')],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-slow-4k',
            providerName: '高画质源C',
            items: [MediaItem(id: 'src-slow-4k:3', title: '沙丘2')],
          ),
        );
        onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
      },
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '沙丘2',
        episodes: [
          Episode(id: 'ep-$provider', title: '正片', index: 1, flag: 'main'),
        ],
      ),
      probeLineQualitiesRunner: ({
        required provider,
        required contentId,
        required episodes,
        required current,
        timeout,
      }) async {
        if (provider == 'src-bad-403') {
          // 源 A 最快返回，但真实流探测返回 403/failed
          return const LineQualitySnapshot({
            'main': (height: 0, declared: false, latencyMs: 49, failed: true),
          });
        }
        if (provider == 'src-fast-720') {
          // 源 B 较快返回 720P
          await Future<void>.delayed(const Duration(milliseconds: 30));
          return const LineQualitySnapshot({
            'main': (height: 720, declared: false, latencyMs: 90, failed: false),
          });
        }
        // 源 C 稍慢但在择优窗口内返回 4K（延迟 > 1200ms 确保按择优收集完成而非极速 4K 捷径）
        await Future<void>.delayed(const Duration(milliseconds: 140));
        return const LineQualitySnapshot({
          'main': (height: 2160, declared: false, latencyMs: 1350, failed: false),
        });
      },
      resolveRunner: (provider, episodeId, {req}) async {
        resolvedProviders.add(provider);
        return [StreamCandidate(url: 'https://cdn.example.com/$provider.m3u8')];
      },
      historyRunner: ({limit = 100}) async => const [],
    );

    final result = await resolver.resolve(
      const MediaItem(
        id: 'csp-douban:707',
        provider: 'csp-douban',
        title: '沙丘2',
      ),
    );

    expect(result.isSuccess, isTrue);
    expect(result.match!.provider, 'src-slow-4k');
    expect(result.match!.episodeId, 'ep-src-slow-4k');
    expect(result.match!.measuredHeight, 2160);
    expect(result.match!.measuredLatencyMs, 1350);
    // 坏源 A 被真实探测直接拦截，绝不进入 resolveStream 也不会被选中
    expect(resolvedProviders, isNot(contains('src-bad-403')));
    expect(
      result.triedAttempts.any(
        (a) =>
            a.provider == 'src-bad-403' && a.reason == '线路不可用或源站拒绝访问',
      ),
      isTrue,
    );
    // 真实测得画质与坏源失败态同步写入缓存
    expect(EntryQualityCache.recordOf('src-slow-4k', '3')?.maxHeight, 2160);
    expect(EntryQualityCache.recordOf('src-fast-720', '2')?.maxHeight, 720);
    expect(EntryQualityCache.recordOf('src-bad-403', '1')?.available, isFalse);
  });

  test('8. 测得极速 4K 源时立即结束择优窗口，不空等其他慢源', () async {
    final slowGate = Completer<LineQualitySnapshot>();

    final resolver = DoubanAutoPlayResolver(
      initialWaitWindow: const Duration(milliseconds: 20),
      selectionGraceWindow: const Duration(seconds: 5),
      minQualityCandidates: 3,
      maxConcurrency: 4,
      searchRunner: (_, onEvent) async {
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-fast-4k',
            providerName: '极速4K源',
            items: [MediaItem(id: 'src-fast-4k:1', title: '奥本海默')],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-hang',
            providerName: '慢源',
            items: [MediaItem(id: 'src-hang:2', title: '奥本海默')],
          ),
        );
        onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
      },
      detailRunner: (provider, id) async => MediaDetail(
        id: '$provider:$id',
        title: '奥本海默',
        episodes: [
          Episode(id: 'ep-$provider', title: '正片', index: 1, flag: 'main'),
        ],
      ),
      probeLineQualitiesRunner: ({
        required provider,
        required contentId,
        required episodes,
        required current,
        timeout,
      }) {
        if (provider == 'src-fast-4k') {
          return Future.value(
            const LineQualitySnapshot({
              'main': (height: 2160, declared: false, latencyMs: 320, failed: false),
            }),
          );
        }
        return slowGate.future;
      },
      resolveRunner: (provider, episodeId, {req}) async => [
        StreamCandidate(url: 'https://cdn.example.com/$provider.m3u8'),
      ],
      historyRunner: ({limit = 100}) async => const [],
    );

    final sw = Stopwatch()..start();
    final result = await resolver.resolve(
      const MediaItem(
        id: 'csp-douban:808',
        provider: 'csp-douban',
        title: '奥本海默',
      ),
    );
    sw.stop();

    expect(result.isSuccess, isTrue);
    expect(result.match!.provider, 'src-fast-4k');
    expect(result.match!.measuredHeight, 2160);
    expect(sw.elapsedMilliseconds, lessThan(1500));
    slowGate.complete(const LineQualitySnapshot({}));
  });
}

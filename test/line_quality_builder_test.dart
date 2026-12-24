import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/widgets/line_quality_builder.dart';

void main() {
  setUp(() {
    LineQualityBuilder.debugProbeRunner = null;
    LineQualityBuilder.debugClearCache();
  });

  tearDown(() {
    LineQualityBuilder.debugProbeRunner = null;
    LineQualityBuilder.debugClearCache();
  });

  testWidgets('单条正片允许 HD 与正片互认，不按画质名匹配预告或多集线路', (tester) async {
    const episodes = [
      Episode(id: '1', title: '正片', flag: 'a'),
      Episode(id: '2', title: 'HD', flag: 'b'),
      Episode(id: '3', title: 'HD中字', flag: 'c'),
      Episode(id: '4', title: '高清预告', flag: 'd'),
      Episode(id: '5', title: '高清', flag: 'e'),
      Episode(id: '6', title: '第2集', flag: 'e'),
    ];
    for (final episode in episodes) {
      LineQualityBuilder.recordDecoded(
        provider: 'movie',
        contentId: '1',
        episode: episode,
        height: 720,
      );
    }
    await tester.pumpWidget(
      LineQualityBuilder(
        provider: 'movie',
        contentId: '1',
        episodes: episodes,
        current: episodes.first,
        builder: (_, quality) => Text(
          quality.readings.keys.join(),
          textDirection: TextDirection.ltr,
        ),
      ),
    );
    expect(find.text('abc'), findsOneWidget);
  });

  test('按分辨率、延迟与原次序展示，清单标注最高档', () {
    const quality = LineQualitySnapshot({
      'a': (height: 720, declared: false, latencyMs: 90, failed: false),
      'b': (height: 2160, declared: true, latencyMs: 400, failed: false),
      'c': (height: 720, declared: false, latencyMs: 10, failed: false),
      'd': (height: 720, declared: false, latencyMs: 10, failed: false),
    });
    final original = ['u', 'a', 'v', 'c', 'd', 'b'];
    expect(quality.sorted(original, (s) => s), ['b', 'c', 'd', 'a', 'u', 'v']);
    expect(original, ['u', 'a', 'v', 'c', 'd', 'b']);
    expect(quality.label('b'), '最高 4K');
    expect(quality.label('c'), '720P');
    expect(quality.label('u'), isNull);
  });

  test('failed 线路标为无效并沉底，任意 height >= 2160 均标 4K', () {
    const quality = LineQualitySnapshot({
      'dead': (height: 0, declared: false, latencyMs: 5, failed: true),
      'hd': (height: 1080, declared: false, latencyMs: 50, failed: false),
      'uhd': (height: 2176, declared: false, latencyMs: 120, failed: false),
      'qhd': (height: 1440, declared: false, latencyMs: 40, failed: false),
      'sd': (height: 540, declared: false, latencyMs: 20, failed: false),
    });
    expect(quality.isFailed('dead'), isTrue);
    expect(quality.label('dead'), '无效');
    expect(quality.label('uhd'), '4K');
    expect(quality.label('qhd'), '2K');
    expect(quality.label('hd'), '1080P');
    expect(quality.label('sd'), '540P');
    expect(
      quality.sorted(['dead', 'unknown', 'sd', 'hd', 'qhd', 'uhd'], (s) => s),
      ['uhd', 'qhd', 'hd', 'sd', 'unknown', 'dead'],
    );
  });

  testWidgets('单线路源也允许探测并输出清晰度与无效态', (tester) async {
    var probeCalls = 0;
    LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) async {
      probeCalls++;
      expect(lines, {'only': 'e1'});
      return const {
        'only': (height: 2160, declared: false, latencyMs: 65, failed: false),
      };
    };

    const episodes = [Episode(id: 'e1', title: '第1集', flag: 'only')];
    final snapshot = await LineQualityBuilder.probeSameEpisode(
      provider: 'single-src',
      contentId: '1',
      episodes: episodes,
      current: episodes.first,
    );
    expect(probeCalls, 1);
    expect(snapshot.label('only'), '4K');

    await tester.pumpWidget(
      LineQualityBuilder(
        provider: 'single-src',
        contentId: '1',
        episodes: episodes,
        current: episodes.first,
        builder: (_, quality) => Text(
          quality.label('only') ?? '-',
          textDirection: TextDirection.ltr,
        ),
      ),
    );
    expect(find.text('4K'), findsOneWidget);
  });

  test('SourceQualityCache 无效沉底与宽银幕 4K 归一，条目级实测 4K 优先不跨影片串味', () {
    UiPrefs.debugResetForTest();
    SourceQualityCache.debugReset();
    EntryQualityCache.debugReset();
    SourceAvailabilityStore.clear();

    expect(normalizeVideoHeight(width: 3840, height: 1600), 2160);
    expect(parseQualityHeightFromText('3840x1600 HDR'), 2160);
    expect(parseQualityHeightFromText('1080P 高清'), 1080);

    SourceQualityCache.record('src-dead', maxHeight: 0, available: false, latencyMs: 20);
    SourceQualityCache.record('src-1080', maxHeight: 1080, available: true, latencyMs: 30);
    SourceQualityCache.record('src-4k', maxHeight: 2160, available: true, latencyMs: 80);

    // 仅按源级比较时：无效源沉底，跨影片的源级 maxHeight 不替代当前影片实测画质
    final sourceOnlyIds = ['src-dead', 'src-unknown', 'src-1080', 'src-4k'];
    sourceOnlyIds.sort(SourceQualityCache.compareWithAvailability);
    expect(sourceOnlyIds.last, 'src-dead');
    expect(SourceQualityCache.of('src-4k')?.badgeLabel, '4K');
    expect(SourceQualityCache.of('src-dead')?.badgeLabel, '无效');

    // 条目级实测（同影片 mediaId）严格按 4K > 1080P > 未知 > 无效 排序
    EntryQualityCache.recordMeasured('src-1080', 'ep-movie', height: 1080, latencyMs: 30);
    EntryQualityCache.recordMeasured('src-4k', 'ep-movie', height: 2160, latencyMs: 80);
    final entryIds = ['src-dead', 'src-unknown', 'src-1080', 'src-4k'];
    entryIds.sort(
      (a, b) => SourceQualityCache.compareRankedSource(
        a: a,
        b: b,
        mediaIdA: 'ep-movie',
        mediaIdB: 'ep-movie',
      ),
    );
    expect(entryIds, ['src-4k', 'src-1080', 'src-unknown', 'src-dead']);

    EntryQualityCache.debugReset();
    SourceQualityCache.debugReset();
    UiPrefs.debugResetForTest();
  });

  test('episodeGridColumns 根据宽度与集数标题长度自适应 4/3/2 列', () {
    const shortEps = [
      Episode(id: '1', title: '第1集'),
      Episode(id: '2', title: '第100集'),
    ];
    const mediumEps = [
      Episode(id: '1', title: '第01集 粤语配音'),
      Episode(id: '2', title: '第02集 粤语配音'),
    ];
    const longEps = [
      Episode(id: '1', title: '第01集 导演剪辑无删减加长典藏版'),
      Episode(id: '2', title: '第02集 导演剪辑无删减加长典藏版'),
    ];
    expect(episodeGridColumns(340, shortEps), 4);
    expect(episodeGridColumns(340, mediumEps), 3);
    expect(episodeGridColumns(340, longEps), 2);
  });

  testWidgets('实播值跨页面复用，换集、换源与换作品隔离，不能猜测相邻集', (tester) async {
    const episodes = [
      Episode(id: 'a1', title: '第1集', flag: 'a'),
      Episode(id: 'a2', title: '第2集', flag: 'a'),
      Episode(id: 'b1', title: '01', flag: 'b'),
      Episode(id: 'c3', title: '第3集', flag: 'c'),
      Episode(id: 'd1', title: '第1集', flag: 'd'),
      Episode(id: 'd2', title: '第1集', flag: 'd'),
    ];
    Widget page(
      Episode current, {
      String provider = 'site',
      String content = 'item',
    }) => LineQualityBuilder(
      provider: provider,
      contentId: content,
      episodes: episodes,
      current: current,
      builder: (context, quality) => Text(
        quality
            .sorted(['a', 'b', 'c', 'd'], (f) => f)
            .map((f) => '$f:${quality.label(f) ?? "-"}')
            .join(','),
        textDirection: TextDirection.ltr,
      ),
    );
    await tester.pumpWidget(page(episodes.first));
    for (final episode in [episodes[2], episodes[3], episodes[4]]) {
      LineQualityBuilder.recordDecoded(
        provider: 'site',
        contentId: 'item',
        episode: episode,
        height: 1080,
      );
    }
    await tester.pump();
    expect(find.text('b:1080P,a:-,c:-,d:-'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(page(episodes.first));
    expect(find.text('b:1080P,a:-,c:-,d:-'), findsOneWidget);
    for (final other in [
      page(episodes[1]),
      page(episodes.first, provider: 'other'),
      page(episodes.first, content: 'other'),
    ]) {
      await tester.pumpWidget(other);
      expect(find.text('a:-,b:-,c:-,d:-'), findsOneWidget);
    }
    await tester.pumpWidget(page(episodes.first));
    LineQualityBuilder.recordDecoded(
      provider: 'site',
      contentId: 'item',
      episode: episodes[2],
      height: 540,
    );
    await tester.pump();
    expect(find.text('b:540P,a:-,c:-,d:-'), findsOneWidget);
  });

  testWidgets('probeSameEpisode 兼容电影正片名、flag 空格归一、共享缓存并触发 onSnapshot', (
    tester,
  ) async {
    var probeCalls = 0;
    Map<String, String>? lastProbedLines;
    LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) async {
      probeCalls++;
      lastProbedLines = Map<String, String>.from(lines);
      return const {
        'R蓝光': (height: 720, declared: false, latencyMs: 120, failed: false),
        'B超高清': (height: 1080, declared: false, latencyMs: 80, failed: false),
        '高清4k': (height: 2160, declared: true, latencyMs: 95, failed: false),
      };
    };

    const episodes = [
      Episode(id: 'm1', title: 'HD国语', flag: ' R蓝光 '),
      Episode(id: 'm2', title: '全1集', flag: 'B超高清'),
      Episode(id: 'm3', title: '第1集', flag: '高清4k'),
    ];

    final snapshot = await LineQualityBuilder.probeSameEpisode(
      provider: 'vod-movie',
      contentId: '100',
      episodes: episodes,
      current: episodes.first,
      timeout: const Duration(seconds: 2),
    );
    expect(probeCalls, 1);
    expect(lastProbedLines, {'R蓝光': 'm1', 'B超高清': 'm2', '高清4k': 'm3'});
    expect(snapshot.label('R蓝光'), '720P');
    expect(snapshot.label('B超高清'), '1080P');
    expect(snapshot.label('高清4k'), '最高 4K');
    expect(
      snapshot.sorted(['R蓝光', 'B超高清', '高清4k'], (f) => f),
      ['高清4k', 'B超高清', 'R蓝光'],
    );

    // 同一集再次探测直接命中进程级缓存，不重复调用底层探测
    final cached = await LineQualityBuilder.probeSameEpisode(
      provider: 'vod-movie',
      contentId: '100',
      episodes: episodes,
      current: episodes.first,
    );
    expect(probeCalls, 1);
    expect(cached.readingOf('高清4k')?.height, 2160);

    // LineQualityBuilder 复用同一份缓存并通过 onSnapshot 通知父组件
    final snapshots = <LineQualitySnapshot>[];
    await tester.pumpWidget(
      LineQualityBuilder(
        provider: 'vod-movie',
        contentId: '100',
        episodes: episodes,
        current: episodes.first,
        onSnapshot: snapshots.add,
        builder: (_, quality) => Text(
          quality
              .sorted(['R蓝光', 'B超高清', '高清4k'], (f) => f)
              .map((f) => '$f:${quality.label(f)}')
              .join(','),
          textDirection: TextDirection.ltr,
        ),
      ),
    );
    await tester.pump();
    expect(probeCalls, 1);
    expect(snapshots, isNotEmpty);
    expect(snapshots.last.readingOf('高清4k')?.height, 2160);
    expect(
      find.text('高清4k:最高 4K,B超高清:1080P,R蓝光:720P'),
      findsOneWidget,
    );
  });

  testWidgets('extraLineEpisodes 合并按需拉取线路并兼容空 flag 剧集触发探测', (
    tester,
  ) async {
    final completer = Completer<Map<String, LineQualityReading>>();
    Map<String, String>? probedLines;
    LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) {
      probedLines = Map<String, String>.from(lines);
      return completer.future;
    };

    const currentEp = Episode(id: 'l1-e1', title: '第1集');
    final snapshots = <LineQualitySnapshot>[];
    await tester.pumpWidget(
      LineQualityBuilder(
        provider: 'lazy-vod',
        contentId: '88',
        episodes: const [],
        extraLineEpisodes: const {
          'line1': [currentEp, Episode(id: 'l1-e2', title: '第2集')],
          'line2': [Episode(id: 'l2-e1', title: '第1集'), Episode(id: 'l2-e2', title: '第2集')],
        },
        current: currentEp,
        onSnapshot: snapshots.add,
        builder: (_, quality) => Text(
          quality
              .sorted(['line1', 'line2'], (f) => f)
              .map((f) => '$f:${quality.label(f) ?? "-"}')
              .join(','),
          textDirection: TextDirection.ltr,
        ),
      ),
    );
    expect(probedLines, {'line1': 'l1-e1', 'line2': 'l2-e1'});
    expect(find.text('line1:-,line2:-'), findsOneWidget);

    completer.complete(const {
      'line1': (height: 720, declared: false, latencyMs: 90, failed: false),
      'line2': (height: 2160, declared: false, latencyMs: 110, failed: false),
    });
    await tester.pumpAndSettle();

    expect(find.text('line2:4K,line1:720P'), findsOneWidget);
    expect(snapshots, isNotEmpty);
    expect(snapshots.last.readingOf('line2')?.height, 2160);
  });

  testWidgets('1920x800 宽银幕视频通过 recordDecoded 归一为 1080 并显示 1080P', (
    tester,
  ) async {
    const episodes = [
      Episode(id: 'w1', title: '正片', flag: 'widescreen'),
      Episode(id: 'w2', title: '正片', flag: 'hd720'),
    ];
    final snapshots = <LineQualitySnapshot>[];
    await tester.pumpWidget(
      LineQualityBuilder(
        provider: 'cinema-src',
        contentId: 'movie-1920x800',
        episodes: episodes,
        current: episodes.first,
        onSnapshot: snapshots.add,
        builder: (_, quality) => Text(
          quality
              .sorted(['hd720', 'widescreen'], (f) => f)
              .map((f) => '$f:${quality.label(f) ?? "-"}')
              .join(','),
          textDirection: TextDirection.ltr,
        ),
      ),
    );

    LineQualityBuilder.recordDecoded(
      provider: 'cinema-src',
      contentId: 'movie-1920x800',
      episode: episodes[1],
      height: 720,
      width: 1280,
    );
    LineQualityBuilder.recordDecoded(
      provider: 'cinema-src',
      contentId: 'movie-1920x800',
      episode: episodes[0],
      height: 800,
      width: 1920,
    );
    await tester.pump();

    expect(snapshots, isNotEmpty);
    expect(snapshots.last.readingOf('widescreen')?.height, 1080);
    expect(snapshots.last.readingOf('widescreen')?.failed, isFalse);
    expect(snapshots.last.label('widescreen'), '1080P');
    expect(find.text('widescreen:1080P,hd720:720P'), findsOneWidget);
  });

  testWidgets('recordFailed 标记线路无效、立即触发更新并在 sorted 中沉底，且不被漏网探测覆写', (
    tester,
  ) async {
    final probeCompleter = Completer<Map<String, LineQualityReading>>();
    LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) =>
        probeCompleter.future;

    const episodes = [
      Episode(id: 'f1', title: '第1集', flag: 'broken'),
      Episode(id: 'f2', title: '第1集', flag: 'normal'),
      Episode(id: 'f3', title: '第1集', flag: 'unknown'),
    ];
    final snapshots = <LineQualitySnapshot>[];
    await tester.pumpWidget(
      LineQualityBuilder(
        provider: 'vod-fail',
        contentId: 'item-502',
        episodes: episodes,
        current: episodes.first,
        onSnapshot: snapshots.add,
        builder: (_, quality) => Text(
          quality
              .sorted(['broken', 'unknown', 'normal'], (f) => f)
              .map((f) => '$f:${quality.label(f) ?? "-"}')
              .join(','),
          textDirection: TextDirection.ltr,
        ),
      ),
    );

    LineQualityBuilder.recordDecoded(
      provider: 'vod-fail',
      contentId: 'item-502',
      episode: episodes[1],
      height: 720,
      width: 1280,
    );
    LineQualityBuilder.recordFailed(
      provider: 'vod-fail',
      contentId: 'item-502',
      episode: episodes[0],
    );
    await tester.pump();

    expect(snapshots.last.isFailed('broken'), isTrue);
    expect(snapshots.last.readingOf('broken')?.failed, isTrue);
    expect(snapshots.last.readingOf('broken')?.height, 0);
    expect(snapshots.last.readingOf('broken')?.declared, isFalse);
    expect(snapshots.last.label('broken'), '无效');
    expect(find.text('normal:720P,unknown:-,broken:无效'), findsOneWidget);

    probeCompleter.complete(const {
      'broken': (height: 1080, declared: false, latencyMs: 40, failed: false),
      'normal': (height: 720, declared: false, latencyMs: 60, failed: false),
    });
    await tester.pumpAndSettle();

    expect(snapshots.last.isFailed('broken'), isTrue);
    expect(snapshots.last.label('broken'), '无效');
    expect(find.text('normal:720P,unknown:-,broken:无效'), findsOneWidget);

    LineQualityBuilder.recordDecoded(
      provider: 'vod-fail',
      contentId: 'item-502',
      episode: episodes[0],
      height: 800,
      width: 1920,
    );
    await tester.pump();

    expect(snapshots.last.isFailed('broken'), isFalse);
    expect(snapshots.last.readingOf('broken')?.height, 1080);
    expect(find.text('broken:1080P,normal:720P,unknown:-'), findsOneWidget);
  });

  testWidgets('clearFailed reverts mistaken failed status without erasing decoded quality', (tester) async {
    LineQualityBuilder.debugClearCache();
    LineQualityBuilder.debugProbeRunner = (_, __, ___) async => const {};
    addTearDown(() {
      LineQualityBuilder.debugProbeRunner = null;
      LineQualityBuilder.debugClearCache();
    });

    const ep = Episode(id: 'ep-403', title: '第1集', flag: 'line-a');
    late LineQualitySnapshot latest;

    await tester.pumpWidget(
      LineQualityBuilder(
        provider: 'vod-proxy-403',
        contentId: 'item-403',
        episodes: const [ep],
        current: ep,
        builder: (_, quality) {
          latest = quality;
          return Text(
            quality.label('line-a') ?? '-',
            textDirection: TextDirection.ltr,
          );
        },
      ),
    );
    await tester.pump();

    LineQualityBuilder.recordFailed(
      provider: 'vod-proxy-403',
      contentId: 'item-403',
      episode: ep,
    );
    await tester.pump();
    expect(latest.isFailed('line-a'), isTrue);
    expect(latest.label('line-a'), '无效');

    LineQualityBuilder.clearFailed(
      provider: 'vod-proxy-403',
      contentId: 'item-403',
      episode: ep,
    );
    await tester.pump();
    expect(latest.isFailed('line-a'), isFalse);
    expect(latest.label('line-a'), isNull);

    LineQualityBuilder.recordDecoded(
      provider: 'vod-proxy-403',
      contentId: 'item-403',
      episode: ep,
      height: 1080,
      width: 1920,
    );
    await tester.pump();
    expect(latest.label('line-a'), '1080P');

    LineQualityBuilder.clearFailed(
      provider: 'vod-proxy-403',
      contentId: 'item-403',
      episode: ep,
    );
    await tester.pump();
    expect(latest.label('line-a'), '1080P');
  });
}

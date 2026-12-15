import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/models.dart';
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
      'a': (height: 720, declared: false, latencyMs: 90),
      'b': (height: 2160, declared: true, latencyMs: 400),
      'c': (height: 720, declared: false, latencyMs: 10),
      'd': (height: 720, declared: false, latencyMs: 10),
    });
    final original = ['u', 'a', 'v', 'c', 'd', 'b'];
    expect(quality.sorted(original, (s) => s), ['b', 'c', 'd', 'a', 'u', 'v']);
    expect(original, ['u', 'a', 'v', 'c', 'd', 'b']);
    expect(quality.label('b'), '最高 4K');
    expect(quality.label('c'), '720P');
    expect(quality.label('u'), isNull);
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
        'R蓝光': (height: 720, declared: false, latencyMs: 120),
        'B超高清': (height: 1080, declared: false, latencyMs: 80),
        '高清4k': (height: 2160, declared: true, latencyMs: 95),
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
      'line1': (height: 720, declared: false, latencyMs: 90),
      'line2': (height: 2160, declared: false, latencyMs: 110),
    });
    await tester.pumpAndSettle();

    expect(find.text('line2:4K,line1:720P'), findsOneWidget);
    expect(snapshots, isNotEmpty);
    expect(snapshots.last.readingOf('line2')?.height, 2160);
  });
}

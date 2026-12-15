import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/ui/widgets/line_quality_builder.dart';

void main() {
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
}

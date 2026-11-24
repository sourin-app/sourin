import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/ui/player/episode_line_selection.dart';

Episode ep(String id, String title) =>
    Episode(id: id, title: title, index: 0, flag: id);

void main() {
  test('Windows: Chinese season names cannot resume a different season', () {
    for (final pair in [
      ('第一季第2集', '第二季第2集'),
      ('第1季第02集', '第2季第2集'),
      ('第十二季第2集', '第十一季第2集'),
      ('第两季第2集', '第三季第2集'),
      ('S01E02', '第二季第2集'),
    ]) {
      expect(
        matchingEpisodeOnLine(ep('A', pair.$1), [ep('B', pair.$2)]),
        isNull,
        reason: '${pair.$1} must not select ${pair.$2}',
      );
    }
  });

  test(
    'Windows: equivalent season notation matches the episode after reorder',
    () {
      final target = ep('B2', '第十二季第02集');
      expect(
        matchingEpisodeOnLine(ep('A2', 'S12E02'), [
          ep('B1', '第十二季第1集'),
          ep('other-season', '第十一季第2集'),
          target,
        ]),
        same(target),
      );
    },
  );

  test(
    'Windows: unknown and ambiguous season labels do not become matches',
    () {
      expect(
        matchingEpisodeOnLine(ep('A', '第未知季第2集'), [ep('B', '第2集')]),
        isNull,
      );
      expect(
        matchingEpisodeOnLine(ep('A', '第一季 第二季 第2集'), [ep('B', '第2集')]),
        isNull,
      );
    },
  );

  test('Windows: legacy episode-only titles still match numbered titles', () {
    final target = ep('B2', '第02集');
    expect(matchingEpisodeOnLine(ep('A2', 'S01E02'), [target]), same(target));
    expect(matchingEpisodeOnLine(ep('A2', 'E02'), [target]), same(target));
  });
}

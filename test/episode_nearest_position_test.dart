import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/ui/player/episode_line_selection.dart';

Episode ep(String title) => Episode(id: title, title: title);

void main() {
  test('exact normalized episode takes precedence over list position', () {
    final target = ep('第08集');
    expect(episodeNearPosition(ep('第8集'), [target, ep('第1集')],
      currentLineIndex: 1), same(target));
  });
  test('missing episode selects nearest number and prefers previous on ties', () {
    final previous = ep('第7集');
    expect(episodeNearPosition(ep('第8集'), [ep('第9集'), previous, ep('第1集')],
      currentLineIndex: 7), same(previous));
  });
  test('bare episode 31 matches the last available Chinese episode on switch', () {
    // The two App99 catalogues for the same work label episodes differently.
    final destination = List.generate(30, (index) => ep('第${index + 1}集'));
    expect(
      episodeNearPosition(ep('31'), destination, currentLineIndex: 0),
      same(destination.last),
    );
  });
  test('English episode labels match numbered Chinese episodes before position', () {
    final first = ep('第1集');
    expect(episodeNearPosition(ep('Episode 1'), [ep('第3集'), first, ep('第2集')],
      currentLineIndex: 0), same(first));
  });
  test('unnumbered names preserve position and clamp to final available episode', () {
    final line = [ep('上篇'), ep('中篇'), ep('下篇')];
    expect(episodeNearPosition(ep('Part B'), line, currentLineIndex: 1), same(line[1]));
    expect(episodeNearPosition(ep('Part Z'), line, currentLineIndex: 9), same(line.last));
  });
  test('empty line and different season do not start unrelated content', () {
    expect(episodeNearPosition(ep('S01E08'), [], currentLineIndex: 7), isNull);
    expect(episodeNearPosition(ep('S01E08'), [ep('S02E08')],
      currentLineIndex: 7), isNull);
  });
}

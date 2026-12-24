import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/ui/tokens.dart';
import 'package:sourin_spike/ui/widgets/episode_wrap_layout.dart';

void main() {
  test('scroll extent counts only the included tiles in a partial row', () {
    final layout = EpisodeWrapLayout(
      const [
        Size(80, 48),
        Size(90, 20),
        Size(120, 22),
        Size(72, 61),
        Size(120, 18),
      ],
      220,
      TextDirection.ltr,
    );

    expect(layout.computeMaxScrollOffset(0), 0);
    expect(layout.computeMaxScrollOffset(2), 48);
    expect(layout.computeMaxScrollOffset(3), 48 + Sp.x2 + 22);
    expect(layout.computeMaxScrollOffset(4), 48 + Sp.x2 + 61);
    expect(layout.computeMaxScrollOffset(5), 48 + Sp.x2 * 2 + 61 + 18);
  });
}

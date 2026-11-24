import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/sourin_api.dart';

void main() {
  test('Windows: known missing episode uses catalogue facts without a media retry', () {
    final failure = PlaybackErrorText.classify(
      '这条线路没有当前集，请选择其他集',
      kindHint: 'missing_episode',
      hadCandidates: true,
    );
    expect(failure.headline, '这条线路没有当前集');
    expect(failure.owner.label, '线路目录');
    expect(failure.canRetry, isFalse);
    expect(failure.nextStep, contains('线路'));
  });

  test('Windows: source prose alone does not establish a missing catalogue episode', () {
    final failure = PlaybackErrorText.classify('这条线路没有当前集，请选择其他集');
    expect(failure.kind, isNot(PlaybackFailureKind.missingEpisode));
    expect(failure.canRetry, isTrue);
  });
}

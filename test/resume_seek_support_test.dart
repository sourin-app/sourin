import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/ui/player/resume_seek_support.dart';

void main() {
  test('limited seek respects gaps, invalid ranges and original target', () {
    const support = ResumeSeekSupport(
      seekable: 'yes',
      partial: 'yes',
      cacheState:
          '{"seekable-ranges":[{"start":10,"end":30},{"start":50,"end":80}]}',
    );
    expect(support.allows(const Duration(seconds: 25)), isTrue);
    expect(support.allows(const Duration(seconds: 40)), isFalse);
    expect(support.allows(const Duration(seconds: 300)), isFalse);
    for (final raw in [
      '{}',
      'null',
      '[1]',
      '{',
      '{"seekable-ranges":[{"start":"0","end":999}]}',
    ]) {
      expect(
        ResumeSeekSupport(
          seekable: 'yes',
          partial: 'yes',
          cacheState: raw,
        ).allows(const Duration(seconds: 300)),
        isFalse,
      );
    }
    expect(
      const ResumeSeekSupport(seekable: 'no').allows(Duration.zero),
      isFalse,
    );
  });

  test('unknown or full native capability keeps ordinary duration policy', () {
    for (final support in [
      const ResumeSeekSupport(),
      const ResumeSeekSupport(seekable: 'yes', partial: 'no'),
    ]) {
      expect(support.limited, isFalse);
      expect(support.allows(const Duration(seconds: 800)), isTrue);
    }
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';

void main() {
  for (final message in [
    '星芽内容请求未完成',
    'AList 请求未完成，请检查源连接或代理',
    '请求超时',
    'Connection timed out',
    '服务暂时不可用，请稍后重试',
  ]) {
    for (final hadCandidates in [false, true]) {
      test('unlocated network failure keeps ownership unknown: $message/$hadCandidates', () {
        for (final withHint in [false, true]) {
          final failure = PlaybackErrorText.classify(
            SourinCoreException(message, 'network'),
            kindHint: withHint ? 'network' : null,
            hadCandidates: hadCandidates,
          );
          expect(failure.kind, PlaybackFailureKind.unknown);
          expect(failure.owner, PlaybackFailureOwner.unknown);
          expect(failure.headline, '播放失败');
          expect(failure.detail, message);
          expect(failure.canRetry, isTrue);
          expect(failure.canSwitchSource, isTrue);
        }
      });
    }
  }

  test('a timeout without a typed error also does not establish the failing side', () {
    for (final message in ['timeout', '请求超时', 'temporarily unavailable']) {
      final failure = PlaybackErrorText.classify(message, hadCandidates: true);
      expect(failure.owner, PlaybackFailureOwner.unknown, reason: message);
      expect(failure.canRetry, isTrue);
      expect(failure.detail, message);
    }
  });

  test('explicit response facts still precede the generic network hint', () {
    for (final (message, kind, owner) in [
      ('业务请求返回 HTTP 503', PlaybackFailureKind.network, PlaybackFailureOwner.remote),
      ('AList 上游限流（HTTP 200，code=500），请稍后重试',
        PlaybackFailureKind.network, PlaybackFailureOwner.remote),
      ('HTTP 504 Gateway Timeout', PlaybackFailureKind.timeout, PlaybackFailureOwner.service),
      ('HTTP 403 Forbidden', PlaybackFailureKind.permission, PlaybackFailureOwner.unknown),
      ('HTTP 404 Not Found', PlaybackFailureKind.source, PlaybackFailureOwner.plugin),
    ]) {
      final failure = PlaybackErrorText.classify(
        SourinCoreException(message, 'network'),
        kindHint: 'network',
      );
      expect(failure.kind, kind, reason: message);
      expect(failure.owner, owner, reason: message);
    }
  });
}

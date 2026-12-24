import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';

void main() {
  for (final (message, coreKind, kind, owner) in [
    (
      '获取播放地址失败，解析器 1：业务 HTTP 503',
      'network',
      PlaybackFailureKind.parserFailure,
      PlaybackFailureOwner.parser,
    ),
    (
      '获取播放地址失败，解析器 3：媒体请求返回 HTTP 404',
      'network',
      PlaybackFailureKind.parserFailure,
      PlaybackFailureOwner.parser,
    ),
    (
      '播放链接解析失败：解析器 2 未返回媒体地址。请切换线路',
      'parse',
      PlaybackFailureKind.parserFailure,
      PlaybackFailureOwner.parser,
    ),
  ]) {
    test('App99 playback attributes $message', () {
      final failure = PlaybackErrorText.classify(
        SourinCoreException(message, coreKind),
        kindHint: coreKind,
      );
      expect(failure.kind, kind);
      expect(failure.owner, owner);
      expect(failure.detail, message);
      expect(failure.canRetry, isTrue);
    });
  }
}

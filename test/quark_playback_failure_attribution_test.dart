import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';

const rejected = '夸克视频播放接口拒绝请求（HTTP 400，code=21005）';
const limited = '该文件超过夸克账号的下载上限（code=23018）；备用在线播放也失败：';

void main() {
  test('reported cloud refusal does not claim a decoder or plugin failure', () {
    final failure = PlaybackErrorText.classify(
      SourinCoreException(rejected, 'parse'),
    );
    expect(failure.kind, PlaybackFailureKind.cloudPlaybackRejected);
    expect(failure.owner.label, '网盘取流');
    expect(failure.detail, rejected);
    expect(failure.canRetry, isTrue);
    expect(failure.headline, isNot(contains('格式')));
  });

  test('download limit retains both API outcomes and suggests another file', () {
    // The player keeps the FFI kind separate from the original error text.
    final failure = PlaybackErrorText.classify(
      '$limited$rejected',
      kindHint: 'parse',
      hadCandidates: false,
    );
    expect(failure.kind, PlaybackFailureKind.cloudDownloadLimit);
    expect(failure.owner, PlaybackFailureOwner.cloud);
    expect(failure.detail, contains('23018'));
    expect(failure.detail, contains('21005'));
    expect(failure.canRetry, isFalse);
    expect(failure.canSwitchSource, isTrue);
    expect(failure.headline, '这个文件超过网盘账号的下载上限');
    expect(failure.nextStep, contains('体积较小的版本'));
  });

  test('legacy download diagnostic is recognized by context and business code', () {
    final failure = PlaybackErrorText.classify(
      '夸克网盘 取下载地址返回 HTTP 400：'
      '{"code":23018,"message":"download file size limit"}',
    );
    expect(failure.kind, PlaybackFailureKind.cloudDownloadLimit);
  });

  test('cloud login and transient fallback errors keep their useful action', () {
    expect(
      PlaybackErrorText.classify(SourinCoreException(
        '$limited$rejected', 'unauthorized', loginKind: 'quark',
      )).kind,
      PlaybackFailureKind.accountSignIn,
    );
    for (final (error, kind, owner) in [
      ('${limited}夸克视频播放接口拒绝请求（HTTP 503，code=21005）',
        PlaybackFailureKind.network, PlaybackFailureOwner.remote),
      ('${limited}夸克视频播放请求失败，请稍后重试',
        PlaybackFailureKind.unknown, PlaybackFailureOwner.unknown),
    ]) {
      final failure = PlaybackErrorText.classify(error);
      expect(failure.kind, kind);
      expect(failure.owner, owner);
      expect(failure.canRetry, isTrue);
    }
  });

  test('unrelated numbers, URL paths and other providers do not become Quark errors', () {
    for (final error in [
      'code=21005',
      '夸克网盘 第23018集',
      '另一个源 code=23018 download file size limit',
      '夸克网盘 取下载地址失败：download file size limit '
          'https://example.invalid/video?code=23018',
      'Failed to open https://example.invalid/夸克视频播放接口拒绝请求?code=21005',
    ]) {
      final failure = PlaybackErrorText.classify(error, hadCandidates: true);
      expect(failure.owner, isNot(PlaybackFailureOwner.cloud), reason: error);
    }
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/player/playback_attempt_status.dart';
import 'package:sourin_spike/ui/player_page.dart';

void main() {
  test('formatVideoResolutionLabel maps standard resolutions', () {
    expect(formatVideoResolutionLabel(width: 3840, height: 2160), '4K');
    expect(formatVideoResolutionLabel(width: 2560, height: 1440), '2K');
    expect(formatVideoResolutionLabel(width: 1920, height: 1080), '1080P');
    expect(formatVideoResolutionLabel(width: 1920, height: 800), '1080P');
    expect(formatVideoResolutionLabel(width: 1280, height: 720), '720P');
    expect(formatVideoResolutionLabel(width: 854, height: 480), '480P');
    expect(formatVideoResolutionLabel(width: 640, height: 360), '360P');
  });

  test('top bar preserves measured heights below the shared HD threshold', () {
    expect(
      formatVideoResolutionLabel(width: 960, height: 540, fallbackQuality: 'HD'),
      '540P',
    );
    expect(formatVideoResolutionLabel(width: 1024, height: 576), '576P');
    expect(formatVideoResolutionLabel(width: 1199, height: 600), '600P');
    expect(formatVideoResolutionLabel(width: 1200, height: 600), '720P');
  });

  test('top bar falls back only when dimensions yield no quality label', () {
    expect(formatVideoResolutionLabel(height: 540), '540P');
    expect(formatVideoResolutionLabel(width: 960, fallbackQuality: ' HD '), 'HD');
    expect(formatVideoResolutionLabel(fallbackQuality: '  '), isNull);
    expect(formatVideoResolutionLabel(width: 0, height: 0), isNull);
    expect(
      formatVideoResolutionLabel(width: 0, height: 0, fallbackQuality: '蓝光'),
      '蓝光',
    );
  });

  test('formatLoadSpeedLabel formats B/s, KB/s, MB/s', () {
    expect(formatLoadSpeedLabel(null), isNull);
    expect(formatLoadSpeedLabel(0), isNull);
    expect(formatLoadSpeedLabel(-100), isNull);
    expect(formatLoadSpeedLabel(512), '512 B/s');
    expect(formatLoadSpeedLabel(150 * 1024), '150 KB/s');
    expect(formatLoadSpeedLabel(1536 * 1024), '1.5 MB/s');
    expect(formatLoadSpeedLabel(12.5 * 1024 * 1024), '12.5 MB/s');
  });

  test('canRevertToLastPlayableSource covers cross-source, line, episode and no-loop cases', () {
    // Never played or live mode -> cannot revert.
    expect(
      canRevertToLastPlayableSource(
        isLive: false,
        lastProvider: null,
        lastContentId: null,
        currentProvider: 'a',
        currentContentId: '1',
      ),
      isFalse,
    );
    expect(
      canRevertToLastPlayableSource(
        isLive: true,
        lastProvider: 'a',
        lastContentId: '1',
        currentProvider: 'b',
        currentContentId: '2',
      ),
      isFalse,
    );

    // Cross-source switch fails during getDetail/resolveStream before adopting new provider.
    expect(
      canRevertToLastPlayableSource(
        isLive: false,
        lastProvider: 'appysv2',
        lastContentId: 'vod-731',
        lastSourceCode: 'line-1',
        lastEpisodeId: 'ep-1',
        currentProvider: 'appysv2',
        currentContentId: 'vod-731',
        currentSourceCode: 'line-1',
        currentEpisodeId: 'ep-1',
        attemptProvider: 'pomo',
        attemptContentId: 'alt-731',
        hasAttemptTarget: true,
        attemptLineKnown: false,
      ),
      isTrue,
    );
    expect(
      canRevertToLastPlayableSource(
        isLive: false,
        lastProvider: 'appysv2',
        lastContentId: 'vod-731',
        lastSourceCode: 'line-1',
        lastEpisodeId: 'ep-1',
        currentProvider: 'appysv2',
        currentContentId: 'vod-731',
        currentSourceCode: 'line-1',
        currentEpisodeId: 'ep-1',
        attemptProvider: 'pomo',
        attemptContentId: 'alt-731',
        attemptSourceCode: 'alternate',
        attemptEpisodeId: 'alt-ep-1',
        hasAttemptTarget: true,
        attemptLineKnown: true,
      ),
      isTrue,
    );

    // Same-source line switch fails -> can revert.
    expect(
      canRevertToLastPlayableSource(
        isLive: false,
        lastProvider: 'appysv2',
        lastContentId: 'vod-731',
        lastSourceCode: 'MAIN1',
        lastEpisodeId: 'ep-main1-1',
        currentProvider: 'appysv2',
        currentContentId: 'vod-731',
        currentSourceCode: 'CO4K',
        currentEpisodeId: 'ep-co4k-1',
        attemptProvider: 'appysv2',
        attemptContentId: 'vod-731',
        attemptSourceCode: 'CO4K',
        attemptEpisodeId: 'ep-co4k-1',
        hasAttemptTarget: true,
        attemptLineKnown: true,
      ),
      isTrue,
    );

    // Same-source episode switch fails -> can revert.
    expect(
      canRevertToLastPlayableSource(
        isLive: false,
        lastProvider: 'appysv2',
        lastContentId: 'vod-731',
        lastSourceCode: 'MAIN1',
        lastEpisodeId: 'ep-1',
        currentProvider: 'appysv2',
        currentContentId: 'vod-731',
        currentSourceCode: 'MAIN1',
        currentEpisodeId: 'ep-2',
        attemptProvider: 'appysv2',
        attemptContentId: 'vod-731',
        attemptSourceCode: 'MAIN1',
        attemptEpisodeId: 'ep-2',
        hasAttemptTarget: true,
        attemptLineKnown: true,
      ),
      isTrue,
    );

    // Already retrying or reverting back to the exact same playable target -> exit cleanly, no loop.
    expect(
      canRevertToLastPlayableSource(
        isLive: false,
        lastProvider: 'appysv2',
        lastContentId: 'vod-731',
        lastSourceCode: 'MAIN1',
        lastEpisodeId: 'ep-1',
        currentProvider: 'appysv2',
        currentContentId: 'vod-731',
        currentSourceCode: 'MAIN1',
        currentEpisodeId: 'ep-1',
        attemptProvider: 'appysv2',
        attemptContentId: 'vod-731',
        attemptSourceCode: 'MAIN1',
        attemptEpisodeId: 'ep-1',
        hasAttemptTarget: true,
        attemptLineKnown: true,
      ),
      isFalse,
    );
    expect(
      canRevertToLastPlayableSource(
        isLive: false,
        lastProvider: 'appysv2',
        lastContentId: 'vod-731',
        lastSourceCode: 'MAIN1',
        lastEpisodeId: 'ep-1',
        currentProvider: 'pomo',
        currentContentId: 'alt-731',
        attemptProvider: 'appysv2',
        attemptContentId: 'vod-731',
        hasAttemptTarget: true,
        attemptLineKnown: false,
      ),
      isFalse,
    );
  });

  test('shouldRecordLineQualityFailure filters non-line and auth errors', () {
    expect(
      shouldRecordLineQualityFailure(
        isLive: false,
        isLocalSession: false,
        isPushedStream: false,
        errorText: 'HTTP 502',
      ),
      isTrue,
    );
    expect(
      shouldRecordLineQualityFailure(
        isLive: false,
        isLocalSession: false,
        isPushedStream: false,
        errorText: '该内容没有可播放的地址',
      ),
      isTrue,
    );
    expect(
      shouldRecordLineQualityFailure(
        isLive: false,
        isLocalSession: false,
        isPushedStream: false,
        error: SourinCoreException('无法连接源站', 'network'),
      ),
      isTrue,
    );
    expect(
      shouldRecordLineQualityFailure(
        isLive: true,
        isLocalSession: false,
        isPushedStream: false,
        errorText: 'HTTP 502',
      ),
      isFalse,
    );
    expect(
      shouldRecordLineQualityFailure(
        isLive: false,
        isLocalSession: true,
        isPushedStream: false,
        errorText: 'Failed to open file',
      ),
      isFalse,
    );
    expect(
      shouldRecordLineQualityFailure(
        isLive: false,
        isLocalSession: false,
        isPushedStream: true,
        errorText: 'HTTP 502',
      ),
      isFalse,
    );
    expect(
      shouldRecordLineQualityFailure(
        isLive: false,
        isLocalSession: false,
        isPushedStream: false,
        error: const PlaybackAttemptCancelled(),
      ),
      isFalse,
    );
    expect(
      shouldRecordLineQualityFailure(
        isLive: false,
        isLocalSession: false,
        isPushedStream: false,
        error: SourinCoreException('请先登录', 'unauthorized'),
      ),
      isFalse,
    );
    expect(
      shouldRecordLineQualityFailure(
        isLive: false,
        isLocalSession: false,
        isPushedStream: false,
        error: SourinCoreException('NEED_LOGIN:site', 'other', loginKind: 'site'),
      ),
      isFalse,
    );
    expect(
      shouldRecordLineQualityFailure(
        isLive: false,
        isLocalSession: false,
        isPushedStream: false,
        errorText: '登录已失效，请重新登录',
      ),
      isFalse,
    );
    expect(
      shouldRecordLineQualityFailure(
        isLive: false,
        isLocalSession: false,
        isPushedStream: false,
        errorKind: 'missing_episode',
        errorText: '这条线路没有当前集，请选择其他集',
      ),
      isFalse,
    );
    expect(
      shouldRecordLineQualityFailure(
        isLive: false,
        isLocalSession: false,
        isPushedStream: false,
        errorText: 'HTTP 403',
      ),
      isFalse,
    );
    expect(
      shouldRecordLineQualityFailure(
        isLive: false,
        isLocalSession: false,
        isPushedStream: false,
        errorText: 'Failed to open http://127.0.0.1:9000/s/abc/',
        proxyFailure: const StreamProxyFailure(
          status: 403,
          stage: 'manifest',
          origin: 'source',
          reasonCode: 'forbidden',
          upstreamHost: 'cdn.example.com',
        ),
      ),
      isFalse,
    );
    expect(
      shouldRecordLineQualityFailure(
        isLive: false,
        isLocalSession: false,
        isPushedStream: false,
        proxyFailure: const StreamProxyFailure(
          status: 451,
          stage: 'manifest',
          origin: 'source',
          reasonCode: 'geo_blocked',
          upstreamHost: 'cdn.example.com',
        ),
      ),
      isFalse,
    );
    expect(
      shouldRecordLineQualityFailure(
        isLive: false,
        isLocalSession: false,
        isPushedStream: false,
        errorText: '等待源站媒体响应超时',
      ),
      isFalse,
    );
  });
}

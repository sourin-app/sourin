import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/ui/player_page.dart';

void main() {
  test('formatVideoResolutionLabel maps standard resolutions', () {
    expect(formatVideoResolutionLabel(width: 3840, height: 2160), '4K');
    expect(formatVideoResolutionLabel(width: 2560, height: 1440), '2K');
    expect(formatVideoResolutionLabel(width: 1920, height: 1080), '1080P');
    expect(formatVideoResolutionLabel(width: 1280, height: 720), '720P');
    expect(formatVideoResolutionLabel(width: 854, height: 480), '480P');
    expect(formatVideoResolutionLabel(width: 640, height: 360), '360P');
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
        attemptContentId: 'pan-731',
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
        attemptContentId: 'pan-731',
        attemptSourceCode: 'quark',
        attemptEpisodeId: 'pan-ep-1',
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
        lastSourceCode: 'PAN1',
        lastEpisodeId: 'ep-pan1-1',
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
        lastSourceCode: 'PAN1',
        lastEpisodeId: 'ep-1',
        currentProvider: 'appysv2',
        currentContentId: 'vod-731',
        currentSourceCode: 'PAN1',
        currentEpisodeId: 'ep-2',
        attemptProvider: 'appysv2',
        attemptContentId: 'vod-731',
        attemptSourceCode: 'PAN1',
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
        lastSourceCode: 'PAN1',
        lastEpisodeId: 'ep-1',
        currentProvider: 'appysv2',
        currentContentId: 'vod-731',
        currentSourceCode: 'PAN1',
        currentEpisodeId: 'ep-1',
        attemptProvider: 'appysv2',
        attemptContentId: 'vod-731',
        attemptSourceCode: 'PAN1',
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
        lastSourceCode: 'PAN1',
        lastEpisodeId: 'ep-1',
        currentProvider: 'pomo',
        currentContentId: 'pan-731',
        attemptProvider: 'appysv2',
        attemptContentId: 'vod-731',
        hasAttemptTarget: true,
        attemptLineKnown: false,
      ),
      isFalse,
    );
  });
}

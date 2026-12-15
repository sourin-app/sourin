import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/player_page.dart';

void main() {
  group('15 秒短片/试看时长对比与无标签缓存键', () {
    test('pickDefaultPlayable 优先读取 playlistTotalMs 跳过 15 秒片段', () {
      const clip15s = StreamCandidate(
        url: 'https://cdn.example.com/clip15.m3u8',
        label: '线路1',
        playlistTotalMs: 15000,
      );
      const unknownLine = StreamCandidate(
        url: 'https://cdn.example.com/full.m3u8',
        label: '线路2',
      );

      final chosen = pickDefaultPlayable(
        const [clip15s, unknownLine],
        (_) => null,
      );
      expect(identical(chosen, unknownLine), isTrue);
    });

    test('同集时长对比识别并跳过 180 秒试看片段（对比 2700 秒正片）', () {
      const preview180s = StreamCandidate(
        url: 'https://cdn.example.com/preview.mp4',
        label: '线路A',
        playlistTotalMs: 180000,
      );
      const feature2700s = StreamCandidate(
        url: 'https://cdn.example.com/feature.mp4',
        label: '线路B',
        playlistTotalMs: 2700000,
      );

      expect(
        referenceEpisodeDurationSeconds(
          const [preview180s, feature2700s],
          (_) => null,
        ),
        2700,
      );
      expect(
        isSuspectedSampleLine(180, referenceDurationSeconds: 2700),
        isTrue,
      );
      expect(
        isSuspectedSampleLine(2700, referenceDurationSeconds: 2700),
        isFalse,
      );

      final chosen = pickDefaultPlayable(
        const [preview180s, feature2700s],
        (_) => null,
      );
      expect(identical(chosen, feature2700s), isTrue);
    });

    test('无 >=300s 参考正片时，不误判 180 秒内容为试看；全短片时保留默认首条', () {
      const mv180s = StreamCandidate(
        url: 'https://cdn.example.com/mv.mp4',
        label: 'MV线路',
        playlistTotalMs: 180000,
      );
      const short15s = StreamCandidate(
        url: 'https://cdn.example.com/s1.mp4',
        label: '短1',
        playlistTotalMs: 15000,
      );
      const short25s = StreamCandidate(
        url: 'https://cdn.example.com/s2.mp4',
        label: '短2',
        playlistTotalMs: 25000,
      );

      expect(
        isSuspectedSampleLine(180, referenceDurationSeconds: null),
        isFalse,
      );
      expect(
        identical(pickDefaultPlayable(const [mv180s], (_) => null), mv180s),
        isTrue,
      );
      expect(
        identical(
          pickDefaultPlayable(const [short15s, short25s], (_) => null),
          short15s,
        ),
        isTrue,
      );
    });

    test('无标签候选 lineDurationKey 使用脱敏 URL host+path，不再为空后缀', () {
      const noLabel = StreamCandidate(
        url: 'https://user:pass@CDN.Example.COM:8443/live/ep1.m3u8?token=abc#t=1',
      );
      final key = lineDurationKey(
        provider: 'tvbox',
        contentId: 'vid-1',
        s: noLabel,
      );
      expect(key.endsWith(':'), isFalse);
      expect(key, 'tvbox:vid-1:url:cdn.example.com/live/ep1.m3u8');
      expect(key.contains('token'), isFalse);
      expect(key.contains('pass'), isFalse);
    });

    test('pickNextNonSampleCandidate 跳过当前流、已尝试 URL 与短片候选', () {
      const currentShort = StreamCandidate(
        url: 'https://cdn.example.com/15s.m3u8',
        label: '线1',
        playlistTotalMs: 15000,
      );
      const anotherShort = StreamCandidate(
        url: 'https://cdn.example.com/180s.m3u8',
        label: '线2',
        playlistTotalMs: 180000,
      );
      const normalFeature = StreamCandidate(
        url: 'https://cdn.example.com/2700s.m3u8',
        label: '线3',
        playlistTotalMs: 2700000,
      );

      final next = pickNextNonSampleCandidate(
        streams: const [currentShort, anotherShort, normalFeature],
        current: currentShort,
        triedUrls: {currentShort.url},
        durationOf: (_) => null,
      );
      expect(identical(next, normalFeature), isTrue);

      final exhausted = pickNextNonSampleCandidate(
        streams: const [currentShort, anotherShort, normalFeature],
        current: currentShort,
        triedUrls: {currentShort.url, normalFeature.url},
        durationOf: (_) => null,
      );
      expect(exhausted, isNull);
    });
  });

  group('播放器错误页与横幅的复制诊断日志按钮', () {
    testWidgets('_ErrorOverlay 显示并触发复制诊断日志按钮', (tester) async {
      var copied = 0;
      final theme = AppTheme.themeFor(Brightness.dark);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: Scaffold(
            body: PlayerErrorCardForProbe(
              failure: const PlaybackFailure(
                kind: PlaybackFailureKind.source,
                detail: '该内容没有可播放的地址',
              ),
              onRetry: () {},
              onBack: () {},
              onCopyDiagnostics: () => copied++,
            ),
          ),
        ),
      );

      final btn = find.text('复制诊断日志');
      expect(btn, findsOneWidget);
      await tester.tap(btn);
      await tester.pump();
      expect(copied, 1);
    });

    testWidgets('_PlaybackFailureBanner 显示并触发复制诊断日志按钮', (tester) async {
      var copied = 0;
      final theme = AppTheme.themeFor(Brightness.dark);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: Scaffold(
            body: Stack(
              children: [
                playerPlaybackFailureBannerForProbe(
                  message: '网络中断',
                  onRetry: () {},
                  onCopyDiagnostics: () => copied++,
                ),
              ],
            ),
          ),
        ),
      );

      final btn = find.text('复制诊断日志');
      expect(btn, findsOneWidget);
      await tester.tap(btn);
      await tester.pump();
      expect(copied, 1);
    });
  });
}

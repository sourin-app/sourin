import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/player_page.dart';

void main() {
  for (final (size, padding, longMessage) in [
    (const Size(874, 402), const EdgeInsets.fromLTRB(62, 0, 62, 21), false),
    (const Size(402, 226), EdgeInsets.zero, false),
    (const Size(402, 226), const EdgeInsets.only(top: 62), true),
  ]) {
    testWidgets('播放故障操作可达 $size 安全区 $padding', (tester) async {
      final screen = size.width > 402 ? size : const Size(402, 874);
      await tester.binding.setSurfaceSize(screen);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final theme = AppTheme.themeFor(Brightness.dark);
      final tapped = <String>[];
      const contextLabel = 'Iris 花间 · 第1集 · 故障 503 · 花园甲';
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: Scaffold(
            body: MediaQuery(
              data: MediaQueryData(
                size: screen,
                padding: padding,
                viewPadding: padding,
                textScaler: TextScaler.linear(longMessage ? 1.4 : 1),
              ),
              child: SizedBox.fromSize(
                size: size,
                child: PlayerErrorCardForProbe(
                  failure: const PlaybackFailure(
                    kind: PlaybackFailureKind.network,
                    detail: '源站服务器异常（HTTP 503）',
                  ),
                  contextLabel: longMessage ? contextLabel * 5 : contextLabel,
                  onSource: () => tapped.add('换源'),
                  onLines: () => tapped.add('线路'),
                  onCopyDiagnostics: () => tapped.add('复制诊断日志'),
                  onBack: () => tapped.add('返回'),
                  onRetry: () => tapped.add('重试'),
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final safe = padding.deflateRect(Offset.zero & size);
      expect(safe.contains(tester.getCenter(find.text('源站暂时连不上'))), isTrue);
      const actions = ['换源', '线路', '复制诊断日志', '返回', '重试'];
      for (final label in actions) {
        final button = find.text(label);
        for (
          var i = 0;
          longMessage && tester.getRect(button).bottom > safe.bottom && i < 10;
          i++
        ) {
          await tester.dragFrom(safe.center, const Offset(0, -72));
          await tester.pumpAndSettle();
        }
        final rect = tester.getRect(button);
        expect(safe.contains(rect.topLeft), isTrue, reason: label);
        expect(safe.contains(rect.bottomRight), isTrue, reason: label);
        await tester.tap(button);
        await tester.pumpAndSettle();
      }
      expect(tapped, actions);
      expect(tester.takeException(), isNull);
    });
  }
}

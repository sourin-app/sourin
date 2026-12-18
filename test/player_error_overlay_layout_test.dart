import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/design/icons/app_icons.dart';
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

  testWidgets('手机竖屏紧凑错误层标题避开顶栏且操作按钮紧凑可点击', (tester) async {
    const screen = Size(402, 874);
    const playerSize = Size(402, 226);
    await tester.binding.setSurfaceSize(screen);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final theme = AppTheme.themeFor(Brightness.dark);
    final tapped = <String>[];
    final failure = PlaybackErrorText.classify(
      SourinCoreException(
        '还未登录迅雷云盘账号，请前往【账号中心】登录',
        'unauthorized',
        loginKind: 'xunlei',
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (_, child) => AppThemeHost(data: theme, child: child!),
        home: Scaffold(
          body: MediaQuery(
            data: const MediaQueryData(size: screen),
            child: SizedBox.fromSize(
              size: playerSize,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  PlayerErrorCardForProbe(
                    failure: failure,
                    touchOnly: true,
                    reserveTopBar: true,
                    contextLabel: '星际穿越 · 第1集 · 迅雷',
                    onLogin: () => tapped.add('登录'),
                    onSource: () => tapped.add('换源'),
                    onCopyDiagnostics: () => tapped.add('复制诊断日志'),
                    onBack: () => tapped.add('返回'),
                    onRetry: () => tapped.add('重试'),
                  ),
                  playerTopBarForTest(
                    touchOnly: true,
                    title: '星际穿越',
                    episodeTitle: '第1集',
                    providerName: '迅雷',
                    resolutionLabel: '',
                    speedLabel: '',
                    onBack: () => tapped.add('顶栏返回'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);

    final topBarBackRect = tester.getRect(find.byIcon(AppIcons.arrow_back));
    final topBarTitleRect = tester.getRect(find.text('星际穿越 · 第1集'));
    final topBarBottom = topBarBackRect.bottom > topBarTitleRect.bottom
        ? topBarBackRect.bottom
        : topBarTitleRect.bottom;
    final headlineRect = tester.getRect(find.text('请先登录网盘账号'));
    expect(
      headlineRect.top,
      greaterThanOrEqualTo(topBarBottom),
      reason: '错误层标题不得与顶栏返回/标题行重叠',
    );

    const actions = ['登录', '换源', '复制诊断日志', '返回'];
    for (final label in actions) {
      final btn = find.ancestor(
        of: find.text(label),
        matching: find.byType(miuix.MiuixButton),
      );
      expect(btn, findsOneWidget, reason: label);
      final btnRect = tester.getRect(btn);
      expect(
        btnRect.height,
        lessThanOrEqualTo(36),
        reason: '紧凑态按钮「$label」高度应收敛至 <= 36（实测 ${btnRect.height}）',
      );
      await tester.ensureVisible(btn);
      await tester.pump();
      await tester.tap(btn);
      await tester.pump();
    }
    await tester.tap(find.byIcon(AppIcons.arrow_back));
    await tester.pump();
    expect(tapped, [...actions, '顶栏返回']);
    expect(tester.takeException(), isNull);
  });
}

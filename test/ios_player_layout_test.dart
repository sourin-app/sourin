import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/design/icons/app_icons.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/media_page.dart';
import 'package:sourin_spike/ui/player/player_bottom_bar.dart';
import 'package:sourin_spike/ui/player/player_popover.dart';
import 'package:sourin_spike/ui/player_page.dart';

void main() {
  for (final (landscape, full) in const [
    (false, false),
    (true, false),
    (false, true),
    (true, true),
  ]) {
    testWidgets(
      'iOS ${landscape ? "横屏" : "竖屏"}${full ? "全屏" : "分栏"}标题、进度与按钮避开安全区',
      (t) async {
        t.view.devicePixelRatio = 3;
        t.view.physicalSize = landscape
            ? const Size(2622, 1206)
            : const Size(1206, 2622);
        t.view.padding = landscape
            ? const FakeViewPadding(left: 186, right: 186, bottom: 63)
            : const FakeViewPadding(top: 186, bottom: 102);
        t.view.viewPadding = t.view.padding;
        addTearDown(t.view.reset);
        final controller = PopoverController();
        final position = ValueNotifier(const Duration(seconds: 1));
        addTearDown(controller.dispose);
        addTearDown(position.dispose);
        final seeks = <Duration>[];
        var backs = 0;
        var toggles = 0;
        var reveals = 0;
        final compact = !landscape && !full;
        const loading = '正在等待首帧…';
        const subtitle = 'Iris 花间 · 第2集 · 高清 540P · 持久播放缓存';
        final theme = AppTheme.themeFor(Brightness.light);
        late final PlayerBottomBar bar;
        final controls = Stack(
          fit: StackFit.expand,
          children: [
            playerLoadingForTest(
              fullscreen: full,
              label: loading,
              contextLabel: subtitle,
              onReveal: () => reveals++,
            ),
            playerTopBarForTest(
              touchOnly: true,
              fullscreen: full,
              title: 'Iris 花间',
              episodeTitle: '第2集',
              providerName: '花园甲',
              resolutionLabel: '480P',
              speedLabel: '7.6 MB/s',
              onBack: () => backs++,
            ),
            bar = PlayerBottomBar(
              touchOnly: true,
              controller: controller,
              playing: true,
              positionListenable: position,
              duration: const Duration(seconds: 95),
              isLive: false,
              rate: 1,
              volume: 50,
              muted: false,
              fullscreen: full,
              onTogglePlay: () {},
              onSeek: seeks.add,
              onVolume: (_) {},
              onToggleMute: () {},
              onRate: (_) {},
              onToggleFullscreen: () => toggles++,
              onEpisodes: () {},
              hasEpisodes: true,
              showEpisodeNav: true,
              onNext: () {},
              hasNext: true,
              qualityOptions: const [
                PopoverOption(value: 'a', label: '1080P'),
                PopoverOption(value: 'b', label: '720P'),
              ],
              lineOptions: const [
                PopoverOption(value: 'a', label: '线路甲'),
                PopoverOption(value: 'b', label: '线路乙'),
              ],
              trackGroups: const {
                '字幕': [PopoverOption(value: 'zh', label: '中文')],
              },
              more: const PlayerMoreMenuData(groups: []),
            ),
            Positioned.fill(
              bottom: PlayerBottomBar.compactHeight,
              child: ListenableBuilder(
                listenable: controller,
                builder: (context, _) => bar.buildPopoverLayer(),
              ),
            ),
          ],
        );
        await t.pumpWidget(MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: AppScaffold(
            child: full
                ? controls
                : MediaVerticalLayout(
                    touchOnly: true,
                    player: controls,
                    detailPanel: const SizedBox.expand(key: Key('detail')),
                  ),
          ),
        ));
        await t.pump(const Duration(milliseconds: 400));
        final slider = find.byType(PlayerProgressSlider);
        final back = find.byIcon(AppIcons.arrow_back);
        final fullscreen = find.byIcon(
          full ? AppIcons.fullscreen_exit : AppIcons.fullscreen,
        );
        final track = t.getRect(slider);
        final loadingBounds = t.getRect(find.text(loading));
        expect(loadingBounds.top, greaterThan(t.getRect(back).bottom));
        expect(loadingBounds.bottom, lessThan(track.top));
        if (!full) expect(find.text(subtitle), findsNothing);
        for (final item in [
          find.byIcon(AppIcons.skip_previous),
          find.byIcon(AppIcons.skip_next),
          find.byIcon(AppIcons.closed_caption),
          find.byIcon(AppIcons.volume_up),
          find.byKey(PlayerBottomBar.danmakuToggleKey),
          find.byKey(PlayerBottomBar.danmakuSettingsKey),
          find.text('清晰度'),
          find.text('线路'),
        ]) {
          expect(item, compact ? findsNothing : findsOneWidget);
        }
        for (final item in [
          back,
          if (compact) find.text('Iris 花间 · 第2集') else ...[
            find.text('Iris 花间'),
            find.text('第2集'),
          ],
          if (landscape) find.text('花园甲'),
          find.text('480P'),
          if (landscape) find.text('7.6 MB/s'),
        ]) {
          final bounds = t.getRect(item);
          expect(bounds.top, greaterThanOrEqualTo(landscape ? 0 : 62));
          expect(bounds.bottom, lessThanOrEqualTo(track.top));
          expect(bounds.left, greaterThanOrEqualTo(landscape ? 62 : 0));
          expect(bounds.right, lessThanOrEqualTo(landscape ? 812 : 402));
        }
        final bottom = full
            ? (landscape ? 381.0 : 840.0)
            : t.getRect(find.byKey(const Key('detail'))).top;
        expect(t.getRect(fullscreen).bottom, lessThan(bottom));
        expect(t.getRect(fullscreen).right, lessThan(landscape ? 812 : 402));
        expect(track.left, greaterThanOrEqualTo(landscape ? 62 : 0));
        expect(track.right, lessThanOrEqualTo(landscape ? 812 : 402));
        expect(t.getRect(fullscreen).top, greaterThanOrEqualTo(track.bottom));
        await t.tap(find.text(loading));
        expect(reveals, 1);
        await t.tap(back);
        await t.tap(fullscreen);
        await t.dragFrom(track.center, Offset(track.width * .25, 0));
        await t.pump(const Duration(milliseconds: 400));
        if (compact) {
          expect(track.height, 28);
          expect(t.getSize(find.byType(PlayerBottomBar)).height, lessThanOrEqualTo(68));
          await t.tap(find.byIcon(AppIcons.more_horiz));
          await t.pump();
          await t.pump(const Duration(milliseconds: 400));
          for (final label in ['选集', '清晰度', '线路', '字幕与音轨', '音量', '开启弹幕', '弹幕设置', '下一集']) {
            expect(find.text(label), findsOneWidget);
          }
          await t.ensureVisible(find.text('线路'));
          await t.pump();
          await t.tap(find.text('线路'));
          await t.pump();
          await t.pump(const Duration(milliseconds: 400));
          expect(find.text('线路乙'), findsOneWidget);
          controller.close();
        }
        expect(backs, 1);
        expect(toggles, 1);
        expect(seeks.single.inSeconds, closeTo(71, 2));
        expect(t.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  }
}

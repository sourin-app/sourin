import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/models.dart' show Episode, MediaDetail;
import 'package:sourin_spike/core/sourin_api.dart' show PlaybackErrorText;
import 'package:sourin_spike/design/icons/app_icons.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/media_page.dart';
import 'package:sourin_spike/ui/player/player_bottom_bar.dart';
import 'package:sourin_spike/ui/player/player_popover.dart';
import 'package:sourin_spike/ui/player_page.dart';

void main() {
  for (final failed in [false, true]) {
    testWidgets('横屏小窗${failed ? "出错" : "播放"}时可滚动详情并选集', (t) async {
      Device.overrideKind(DeviceKind.touchOnly);
      addTearDown(() => Device.overrideKind(null));
      t.view.devicePixelRatio = 3;
      t.view.physicalSize = const Size(2622, 1206);
      t.view.padding = const FakeViewPadding(left: 186, right: 186, bottom: 63);
      t.view.viewPadding = t.view.padding;
      addTearDown(t.view.reset);
      final theme = AppTheme.themeFor(Brightness.light);
      final detailKey = GlobalKey<State<DetailPage>>();
      final episodes = [
        for (final line in ['高清', '标清', '备用'])
          for (var i = 1; i <= 3; i++)
            Episode(id: '$line-$i', title: '第$i集', flag: line),
      ];
      final detail = MediaDetail(
        id: 'garden:iris',
        title: 'Iris 花间',
        kind: 'series',
        description: '花瓣与枝叶随风轻轻摇曳，一只蜜蜂在花丛中停留。' * 5,
        episodes: episodes,
      );
      var retries = 0;
      String? selected;
      await t.pumpWidget(MaterialApp(
        theme: theme,
        builder: (_, child) => AppThemeHost(data: theme, child: child!),
        home: AppScaffold(
          child: MediaVerticalLayout(
            touchOnly: true,
            player: Stack(
              key: const Key('video'),
              fit: StackFit.expand,
              children: [
                if (failed)
                  PlayerErrorCardForProbe(
                    contextLabel: 'Iris 花间 · 第2集 · 故障 503 · 花园甲',
                    onRetry: () => retries++,
                    onLines: () {},
                    onSource: () {},
                    onCopyDiagnostics: () {},
                    onBack: () {},
                  )
                else
                  playerTopBarForTest(
                    touchOnly: true,
                    title: detail.title,
                    episodeTitle: '第2集',
                    providerName: '花园甲',
                    resolutionLabel: '540P',
                    speedLabel: '',
                    onBack: () {},
                  ),
              ],
            ),
            detailPanel: DetailPage(
              key: detailKey,
              provider: 'garden',
              id: 'iris',
              embedded: true,
              compactHeader: true,
              currentEpisodeId: '高清-2',
              onPlay: (request) => selected = request.episodeId,
            ),
          ),
        ),
      ));
      await t.pump();
      (detailKey.currentState! as dynamic).debugSetDetail(detail, episodes: episodes);
      await t.pump();
      await t.pump(const Duration(milliseconds: 100));
      expect(t.takeException(), isNull);
      for (final size in [const Size(2622, 1206), const Size(2001, 960)]) {
        t.view.physicalSize = size;
        await t.pump();
        final video = find.byKey(const Key('video'));
        final bounds = t.getRect(video);
        if (failed) {
          await t.ensureVisible(find.text('重试'));
          await t.pump();
          await t.tap(find.text('重试'));
        }
        final episode = find.descendant(of: find.byType(DetailPage), matching: find.text('第3集'));
        await t.ensureVisible(episode);
        await t.pump();
        expect(t.getRect(video), bounds);
        expect(t.getRect(episode).top, greaterThanOrEqualTo(bounds.bottom));
        expect(t.getRect(episode).bottom, lessThanOrEqualTo(size.height / 3 - 21));
        selected = null;
        await t.tap(episode);
        await t.pump();
        expect(selected, '高清-3');
        expect(t.takeException(), isNull);
      }
      expect(retries, failed ? 2 : 0);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }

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

  testWidgets('iOS 竖屏分栏错误态顶栏不重叠且紧凑按钮高度收敛可点', (t) async {
    Device.overrideKind(DeviceKind.touchOnly);
    addTearDown(() => Device.overrideKind(null));
    t.view.devicePixelRatio = 3;
    t.view.physicalSize = const Size(1206, 2622);
    t.view.padding = const FakeViewPadding(top: 186, bottom: 102);
    t.view.viewPadding = t.view.padding;
    addTearDown(t.view.reset);

    final theme = AppTheme.themeFor(Brightness.dark);
    final tapped = <String>[];
    final failure = PlaybackErrorText.classify(
      SourinCoreException(
        '还未登录迅雷云盘账号，请前往【账号中心】登录',
        'unauthorized',
        loginKind: 'xunlei',
      ),
    );

    await t.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (_, child) => AppThemeHost(data: theme, child: child!),
        home: AppScaffold(
          child: MediaVerticalLayout(
            touchOnly: true,
            player: Stack(
              fit: StackFit.expand,
              children: [
                PlayerErrorCardForProbe(
                  failure: failure,
                  touchOnly: true,
                  reserveTopBar: true,
                  contextLabel: 'Iris 花间 · 第2集 · 迅雷',
                  onLogin: () => tapped.add('登录'),
                  onSource: () => tapped.add('换源'),
                  onCopyDiagnostics: () => tapped.add('复制诊断日志'),
                  onBack: () => tapped.add('返回'),
                  onRetry: () => tapped.add('重试'),
                ),
                playerTopBarForTest(
                  touchOnly: true,
                  title: 'Iris 花间',
                  episodeTitle: '第2集',
                  providerName: '迅雷',
                  resolutionLabel: '',
                  speedLabel: '',
                  onBack: () => tapped.add('顶栏返回'),
                ),
              ],
            ),
            detailPanel: const SizedBox.expand(key: Key('detail')),
          ),
        ),
      ),
    );
    await t.pump();
    expect(t.takeException(), isNull);

    final topBarBack = find.byIcon(AppIcons.arrow_back);
    final topBarTitle = find.text('Iris 花间 · 第2集');
    final topBarBottom = t.getRect(topBarBack).bottom > t.getRect(topBarTitle).bottom
        ? t.getRect(topBarBack).bottom
        : t.getRect(topBarTitle).bottom;
    final headlineRect = t.getRect(find.text('请先登录网盘账号'));
    expect(headlineRect.top, greaterThanOrEqualTo(topBarBottom));

    const actions = ['登录', '换源', '复制诊断日志', '返回'];
    for (final label in actions) {
      final btn = find.ancestor(
        of: find.text(label),
        matching: find.byType(miuix.MiuixButton),
      );
      expect(btn, findsOneWidget, reason: label);
      expect(t.getRect(btn).height, lessThanOrEqualTo(36), reason: label);
      await t.ensureVisible(btn);
      await t.pump();
      await t.tap(btn);
      await t.pump();
    }
    await t.tap(topBarBack);
    await t.pump();
    expect(tapped, [...actions, '顶栏返回']);
    expect(t.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}

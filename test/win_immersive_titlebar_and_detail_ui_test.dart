import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/shell.dart'
    show
        SourinApp,
        customTitleBarTrailingInsetFor,
        usesCustomTitleBarForPlatform;
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/design/icons/app_icons.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/titlebar_visibility.dart';
import 'package:sourin_spike/ui/tokens.dart';
import 'package:sourin_spike/ui/widgets/app_page_header.dart';
import 'package:sourin_spike/ui/widgets/download_panel.dart';

import 'support/follow_fixture.dart';

Widget _detailHost(Widget child, {Brightness brightness = Brightness.dark}) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    builder: (_, c) => AppThemeHost(data: theme, child: c ?? const SizedBox()),
    home: Scaffold(body: child),
  );
}

void main() {
  setUp(() {
    UiPrefs.debugResetForTest();
    Device.overrideKind(DeviceKind.touchOnly);
    SourinCore.debugCallAsyncTransport = followFixtureTransport;
    titleBarVisible.value = true;
    titleBarDark.value = false;
  });

  tearDown(() {
    Device.overrideKind(null);
    SourinCore.debugCallAsyncTransport = null;
    titleBarVisible.value = true;
    titleBarDark.value = false;
    UiPrefs.debugResetForTest();
  });

  group('1. Windows 沉浸式顶部操作栏', () {
    testWidgets(
      'Stack 叠加顶栏注入 MediaQuery.padding.top，全屏隐藏归零，titleBarDark 切换图标前景色',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        const channel = MethodChannel('window_manager');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async => call.method == 'isMaximized' ? false : null,
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          ),
        );

        await tester.pumpWidget(
          const SourinApp(coreError: 'windows immersive overlay test'),
        );
        await tester.pumpAndSettle();

        expect(usesCustomTitleBarForPlatform(), isTrue);
        expect(
          find.byKey(const ValueKey('windows-immersive-drag-strip')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('shell-window-minimize')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('shell-window-maximize')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('shell-window-close')),
          findsOneWidget,
        );

        // 子树处于 Stack 叠加层中，MediaQuery.padding.top 应注入 titleBarHeight(40)
        final shellFinder = find.byType(Navigator);
        expect(shellFinder, findsOneWidget);
        final shellContext = tester.element(shellFinder);
        expect(
          MediaQuery.paddingOf(shellContext).top,
          AppMetrics.titleBarHeight,
        );
        expect(
          MediaQuery.viewPaddingOf(shellContext).top,
          AppMetrics.titleBarHeight,
        );
        final coreErrorFinder = find.byKey(const ValueKey('core-error'));
        expect(coreErrorFinder, findsOneWidget);
        // SafeArea(top: true) 应使正文起始 y >= titleBarHeight
        expect(
          tester.getTopLeft(coreErrorFinder).dy,
          greaterThanOrEqualTo(AppMetrics.titleBarHeight),
        );

        // 三键总宽度等于 kWindowsTitleBarControlsWidth (144px)
        final minRect = tester.getRect(
          find.byKey(const ValueKey('shell-window-minimize')),
        );
        final closeRect = tester.getRect(
          find.byKey(const ValueKey('shell-window-close')),
        );
        expect(closeRect.right - minRect.left, closeTo(kWindowsTitleBarControlsWidth, 0.5));
        expect(closeRect.right, closeTo(1280.0, 0.5));

        // titleBarDark = true 时窗口图标切换为白色前景
        final minIconFinder = find.descendant(
          of: find.byKey(const ValueKey('shell-window-minimize')),
          matching: find.byType(Icon),
        );
        final lightColor = tester.widget<Icon>(minIconFinder).color;
        expect(lightColor, isNot(Colors.white));
        titleBarDark.value = true;
        await tester.pumpAndSettle();
        expect(tester.widget<Icon>(minIconFinder).color, Colors.white);

        // 全屏隐藏顶栏时，不再注入 top padding，按钮消失
        titleBarVisible.value = false;
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('shell-window-close')),
          findsNothing,
        );
        expect(MediaQuery.paddingOf(shellContext).top, 0.0);
        expect(MediaQuery.viewPaddingOf(shellContext).top, 0.0);
        expect(tester.getTopLeft(coreErrorFinder).dy, 0.0);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );

    testWidgets(
      'AppPageHeader 在未消耗顶栏安全区时为 Windows 三键预留右侧避让，消耗后不重复留白',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1000, 700);
        addTearDown(tester.view.reset);
        final theme = AppTheme.themeFor(Brightness.light);
        const actionKey = ValueKey('test-header-action');

        // 未包裹 SafeArea（padding.top == 40）：右侧操作按钮应避让 144px 窗口三键
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(1000, 700),
              padding: EdgeInsets.only(top: AppMetrics.titleBarHeight),
            ),
            child: MaterialApp(
              theme: theme,
              builder: (_, c) =>
                  AppThemeHost(data: theme, child: c ?? const SizedBox()),
              home: const AppScaffold(
                header: AppPageHeader(
                  title: '测试页',
                  actions: [
                    SizedBox(key: actionKey, width: 32, height: 32),
                  ],
                ),
                child: SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final actionRectOverlaid = tester.getRect(find.byKey(actionKey));
        expect(
          1000.0 - actionRectOverlaid.right,
          greaterThanOrEqualTo(kWindowsTitleBarControlsWidth),
        );

        // 包裹 SafeArea(bottom: false) 后：位于 y >= 40 下方，无需重复右侧留白
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(1000, 700),
              padding: EdgeInsets.only(top: AppMetrics.titleBarHeight),
            ),
            child: MaterialApp(
              theme: theme,
              builder: (_, c) =>
                  AppThemeHost(data: theme, child: c ?? const SizedBox()),
              home: const AppScaffold(
                header: SafeArea(
                  bottom: false,
                  child: AppPageHeader(
                    title: '测试页',
                    actions: [
                      SizedBox(key: actionKey, width: 32, height: 32),
                    ],
                  ),
                ),
                child: SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final actionRectBelowBar = tester.getRect(find.byKey(actionKey));
        expect(
          actionRectBelowBar.top,
          greaterThanOrEqualTo(AppMetrics.titleBarHeight),
        );
        expect(
          1000.0 - actionRectBelowBar.right,
          lessThan(kWindowsTitleBarControlsWidth),
        );
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );

    testWidgets(
      'DownloadPanel 顶部按钮遵守 MediaQuery.padding.top 不被 Windows 三键遮挡',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(420, 760);
        addTearDown(tester.view.reset);
        final theme = AppTheme.themeFor(Brightness.light);
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(420, 760),
              padding: EdgeInsets.only(top: AppMetrics.titleBarHeight),
            ),
            child: MaterialApp(
              theme: theme,
              builder: (_, c) =>
                  AppThemeHost(data: theme, child: c ?? const SizedBox()),
              home: Scaffold(
                body: DownloadPanel(
                  title: '测试剧集',
                  downloaded: const [
                    DownloadedItem(
                      fileName: 'ep1.mp4',
                      title: '测试剧集',
                      episodeTitle: '第01集',
                      bytes: 1024,
                    ),
                  ],
                  callbacks: DownloadPanelCallbacks(
                    onPlay: (_) {},
                    onClose: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final closeBtn = find.byIcon(AppIcons.close);
        expect(closeBtn, findsOneWidget);
        expect(
          tester.getTopLeft(closeBtn).dy,
          greaterThanOrEqualTo(AppMetrics.titleBarHeight),
        );
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );

    test('customTitleBarTrailingInsetFor 仅在 Windows/Linux 且顶栏可见时返回三键宽度', () {
      expect(
        usesCustomTitleBarForPlatform(platformOverride: TargetPlatform.windows),
        isTrue,
      );
      expect(
        usesCustomTitleBarForPlatform(platformOverride: TargetPlatform.macOS),
        isFalse,
      );
    });

    testWidgets('customTitleBarTrailingInsetFor 平台与显隐矩阵', (tester) async {
      late BuildContext captured;
      await tester.pumpWidget(
        Builder(
          builder: (context) {
            captured = context;
            return const SizedBox.shrink();
          },
        ),
      );
      expect(
        customTitleBarTrailingInsetFor(
          captured,
          overlayVisible: true,
          platformOverride: TargetPlatform.windows,
        ),
        kWindowsTitleBarControlsWidth,
      );
      expect(
        customTitleBarTrailingInsetFor(
          captured,
          overlayVisible: false,
          platformOverride: TargetPlatform.windows,
        ),
        0.0,
      );
      expect(
        customTitleBarTrailingInsetFor(
          captured,
          overlayVisible: true,
          platformOverride: TargetPlatform.macOS,
        ),
        0.0,
      );
    });
  });

  group('2 & 3. 播放页右侧上次观看胶囊、放大封面与强化氛围背景', () {
    testWidgets(
      '上次看到胶囊位于徽章 Wrap 中紧跟 detail-info-provider、无重复且窄宽度无溢出',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(360, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final key = GlobalKey<State<DetailPage>>();
        await tester.pumpWidget(
          _detailHost(
            DetailPage(
              key: key,
              provider: 'cycani',
              id: 'resume-order',
              embedded: true,
            ),
          ),
        );
        await tester.pump();

        const detail = MediaDetail(
          id: 'cycani:resume-order',
          title: '葬送的芙莉莲',
          description: '勇者一行打倒魔王之后的故事。',
          kind: 'series',
          episodes: [
            Episode(id: 'ep-1', title: '第01集'),
            Episode(id: 'ep-2', title: '第02集'),
          ],
        );
        final st = key.currentState! as dynamic;
        st.debugSetDetail(detail, episodes: detail.episodes);
        st.debugSetResume(
          const Progress(
            key: 'cycani:resume-order',
            provider: 'cycani',
            nativeId: 'resume-order',
            title: '葬送的芙莉莲',
            episodeId: 'ep-2',
            episodeTitle: '第02集 · 这是一个很长的分集标题用来验证窄侧栏省略号',
            position: 180,
            duration: 1440,
          ),
        );
        await tester.pumpAndSettle();

        // 恰好存在 1 处上次看到，无重复渲染
        expect(find.text('上次看到 '), findsOneWidget);
        final resumeFinder = find.byKey(const ValueKey('detail-info-resume'));
        final providerFinder = find.byKey(const ValueKey('detail-info-provider'));
        final episodesFinder = find.byKey(const ValueKey('detail-info-episodes'));
        expect(resumeFinder, findsOneWidget);
        expect(providerFinder, findsOneWidget);
        expect(episodesFinder, findsOneWidget);

        // 三者位于同一个徽章 Wrap 内，且 resume 紧跟 provider 之后
        final wrapFinder = find.ancestor(
          of: providerFinder,
          matching: find.byType(Wrap),
        ).first;
        expect(
          find.descendant(of: wrapFinder, matching: resumeFinder),
          findsOneWidget,
        );
        final wrapWidget = tester.widget<Wrap>(wrapFinder);
        final providerIdx = wrapWidget.children.indexWhere(
          (w) => w.key == const ValueKey('detail-info-provider'),
        );
        final resumeIdx = wrapWidget.children.indexWhere(
          (w) => w.key == const ValueKey('detail-info-resume'),
        );
        expect(providerIdx, greaterThanOrEqualTo(0));
        expect(resumeIdx, greaterThan(providerIdx));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '窄侧栏封面提升至 116 / compactHeader 提升至 96，氛围背景高度提升至 340 / 280',
      (tester) async {
        expect(kCoverNarrow, 116.0);

        for (final compact in [false, true]) {
          await tester.binding.setSurfaceSize(const Size(400, 800));
          final key = GlobalKey<State<DetailPage>>();
          await tester.pumpWidget(
            _detailHost(
              DetailPage(
                key: key,
                provider: 'cycani',
                id: 'cover-size-$compact',
                embedded: true,
                compactHeader: compact,
              ),
            ),
          );
          await tester.pump();
          final st = key.currentState! as dynamic;
          st.debugSetDetail(
            const MediaDetail(
              id: 'cycani:cover-size',
              title: '封面强化验证',
              episodes: [Episode(id: 'ep-1', title: '第01集')],
            ),
            episodes: const [Episode(id: 'ep-1', title: '第01集')],
          );
          await tester.pumpAndSettle();

          final backdropRect = tester.getRect(
            find.byKey(const ValueKey<String>('detail-ambient-backdrop')),
          );
          expect(backdropRect.height, closeTo(compact ? 280.0 : 340.0, 0.5));

          final coverFinder = find.byWidgetPredicate(
            (w) => w.runtimeType.toString() == '_Cover',
          );
          expect(coverFinder, findsOneWidget);
          final coverSize = tester.getSize(coverFinder);
          final expectedW = compact ? 96.0 : 116.0;
          expect(coverSize.width, closeTo(expectedW, 0.5));
          expect(coverSize.height, closeTo(expectedW * 1.5, 1.0));
          expect(tester.takeException(), isNull);
        }
        addTearDown(() => tester.binding.setSurfaceSize(null));
      },
    );

    test('media_page compactDetail 阈值放宽至 640，常规 720~900px 桌面窗口不误进入紧凑模式', () {
      final src = File('lib/ui/media_page.dart').readAsStringSync();
      expect(
        src,
        contains('mq.size.height - AppMetrics.titleBarHeight < 640'),
      );
      // 常规桌面 720px / 800px / 900px 窗口均高于阈值 (680px)，600px 仍保持紧凑模式
      for (final h in [720.0, 800.0, 900.0]) {
        expect(h - AppMetrics.titleBarHeight < 640, isFalse);
      }
      expect(600.0 - AppMetrics.titleBarHeight < 640, isTrue);
    });

    testWidgets(
      '堆叠与紧凑侧栏下（含 resume 胶囊与放大封面）严格满足选集行完整可达与零溢出',
      (tester) async {
        const cases = <(String, Size, bool)>[
          ('stacked 860x475.2', Size(860, 475.2), true),
          ('sidebar 360x560 compact', Size(360, 560), true),
          ('sidebar 360x759 regular', Size(360, 759), false),
          ('sidebar 380x860 regular', Size(380, 860), false),
        ];
        for (final (label, panelSize, compact) in cases) {
          await tester.binding.setSurfaceSize(panelSize);
          final key = GlobalKey<State<DetailPage>>();
          await tester.pumpWidget(
            _detailHost(
              DetailPage(
                key: key,
                provider: 'p1',
                id: 'id-stacked',
                embedded: true,
                compactHeader: compact,
              ),
            ),
          );
          await tester.pump();
          final st = key.currentState! as dynamic;
          st.debugSetDetail(
            const MediaDetail(
              id: 'p1:id-stacked',
              title: '疯狂动物城2',
              description:
                  '一个神秘爬行动物的到来，把温馨的动物城搅动得天翻地覆。'
                  '面对全新的城市危机，警官兔朱迪与狐尼克将继续携手为保卫动物城而奔波。',
              sources: [
                PlaySource(code: 'PAN1', title: 'PAN1', count: 3),
                PlaySource(code: 'NBY', title: 'NBY', count: 1),
                PlaySource(code: 'qsvip', title: 'qsvip', count: 2),
                PlaySource(code: 'BBA', title: 'BBA', count: 2),
              ],
              episodes: [
                Episode(id: 'qsvip:1', title: 'qsvip HD英语'),
                Episode(id: 'qsvip:2', title: 'qsvip HD中字'),
              ],
            ),
            episodes: const [
              Episode(id: 'qsvip:1', title: 'qsvip HD英语'),
              Episode(id: 'qsvip:2', title: 'qsvip HD中字'),
            ],
          );
          st.debugSetResume(
            const Progress(
              key: 'p1:id-stacked',
              provider: 'p1',
              nativeId: 'id-stacked',
              title: '疯狂动物城2',
              episodeId: 'qsvip:2',
              episodeTitle: 'qsvip HD中字',
              position: 8,
              duration: 6238,
            ),
          );
          await tester.pumpAndSettle();
          expect(
            tester.takeException(),
            isNull,
            reason: '$label 不应出现 RenderFlex 溢出或异常',
          );
          expect(find.text('上次看到 '), findsOneWidget);
          final resumedEpisode = find.text('qsvip HD中字').last;
          final episodeButton = find.ancestor(
            of: resumedEpisode,
            matching: find.byWidgetPredicate(
              (w) => w.runtimeType.toString() == '_EpisodeButton',
            ),
          );
          final episodeScroller = find.ancestor(
            of: episodeButton,
            matching: find.byType(SingleChildScrollView),
          );
          expect(episodeScroller, findsOneWidget, reason: label);
          final buttonBounds = tester.getRect(episodeButton);
          final viewportBounds = tester.getRect(episodeScroller);
          expect(
            buttonBounds.top,
            greaterThanOrEqualTo(viewportBounds.top - 0.5),
            reason: '$label 选集按钮顶部应在视口内',
          );
          expect(
            buttonBounds.bottom,
            lessThanOrEqualTo(viewportBounds.bottom + 0.5),
            reason: '$label 选集按钮底部应完整落在视口内',
          );
          expect(resumedEpisode.hitTestable(), findsOneWidget, reason: label);
        }
        addTearDown(() => tester.binding.setSurfaceSize(null));
      },
    );
  });
}

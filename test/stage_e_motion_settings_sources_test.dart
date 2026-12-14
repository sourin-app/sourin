import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/home_failure_retry.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/source_manager_page.dart';
import 'package:sourin_spike/ui/theme_bridge.dart';
import 'package:sourin_spike/ui/tokens.dart';
import 'package:sourin_spike/ui/widgets/page_transition.dart';
import 'package:sourin_spike/ui/widgets/page_transition_route.dart';
import 'package:sourin_spike/ui/widgets/settings_kit.dart';
import 'package:sourin_spike/ui/widgets/settings_motion_panel.dart';

void main() {
  setUp(() {
    UiPrefs.debugResetForTest();
    PageTransitionStyleStore.syncFromPrefs();
    SourceDiscoveryService.current.value = null;
  });

  tearDown(() {
    SourinCore.debugCallAsyncTransport = null;
    SourceDiscoveryService.current.value = null;
    UiPrefs.debugResetForTest();
    PageTransitionStyleStore.syncFromPrefs();
  });

  group('macOS/iOS 页面过渡动画', () {
    test('buildPageTransitionsTheme 为 macOS 与 iOS 注册 SourinPageTransitionsBuilder', () {
      final theme = buildPageTransitionsTheme();
      for (final platform in const [TargetPlatform.macOS, TargetPlatform.iOS]) {
        final builder = theme.builders[platform];
        expect(builder, isA<SourinPageTransitionsBuilder>());
        expect(
          (builder! as SourinPageTransitionsBuilder).backgroundColor,
          Colors.transparent,
        );
      }
    });

    testWidgets('macOS 上 MaterialPageRoute 按 6 种风格执行过渡（含无动画立即切换）', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const pageKey = ValueKey<String>('macos-transition-page');
      final deltas = <PageTransitionStyle, Offset>{};

      for (final style in PageTransitionStyle.values) {
        PageTransitionStyleStore.resetForTest(style);
        final nav = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: nav,
            theme: ThemeData(
              platform: TargetPlatform.macOS,
              pageTransitionsTheme: buildPageTransitionsTheme(),
            ),
            home: const SizedBox.expand(child: Text('首页')),
          ),
        );

        final route = MaterialPageRoute<void>(
          builder: (_) => const SizedBox.expand(
            key: pageKey,
            child: ColoredBox(color: Colors.white, child: Center(child: Text('目标页'))),
          ),
        );
        nav.currentState!.push(route);

        final expectedMs =
            style == PageTransitionStyle.none ? 0 : Motion.base.inMilliseconds;
        expect(route.transitionDuration.inMilliseconds, expectedMs);

        await tester.pump();
        var frames = 0;
        while (frames < 6 && find.byKey(pageKey).evaluate().isEmpty) {
          await tester.pump();
          frames++;
        }
        expect(find.byKey(pageKey), findsOneWidget);

        final start = tester.getTopLeft(find.byKey(pageKey));
        final snaps = tester
            .widgetList(
              find.ancestor(
                of: find.byKey(pageKey),
                matching: find.byType(SnapshotWidget),
              ),
            )
            .length;
        if (style == PageTransitionStyle.none) {
          expect(snaps, 0);
          expect(route.animation!.isCompleted, isTrue);
        } else {
          expect(snaps, greaterThanOrEqualTo(1));
        }

        await tester.pumpAndSettle();
        final end = tester.getTopLeft(find.byKey(pageKey));
        deltas[style] = start - end;
      }

      expect(deltas[PageTransitionStyle.slideRight]!.dx, closeTo(25.6, 0.5));
      expect(deltas[PageTransitionStyle.slideUp]!.dy, closeTo(48.0, 0.5));
      expect(deltas[PageTransitionStyle.fadeUp]!.dy, closeTo(16.0, 0.5));
      expect(deltas[PageTransitionStyle.fade], Offset.zero);
      expect(deltas[PageTransitionStyle.none], Offset.zero);
      expect(tester.takeException(), isNull);
    });
  });

  group('设置页按钮居中与紧凑尺寸', () {
    testWidgets('SettingsGesturePill 与动效面板按钮文字严格水平和垂直居中', (tester) async {
      final theme = AppTheme.themeFor(Brightness.dark);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: const Scaffold(
            body: SingleChildScrollView(child: SettingsMotionPanel()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      for (final label in const ['右滑', '淡入', '上滑', '再次预览', '试试页面切换']) {
        final pill = find.widgetWithText(SettingsGesturePill, label);
        expect(pill, findsOneWidget);
        final text = find.descendant(of: pill, matching: find.text(label));
        final pillRect = tester.getRect(pill);
        final textRect = tester.getRect(text);
        expect(pillRect.height, inInclusiveRange(34.0, 36.5));
        expect((textRect.center.dx - pillRect.center.dx).abs(), lessThan(1.0));
        expect((textRect.center.dy - pillRect.center.dy).abs(), lessThan(1.0));
      }
      expect(tester.takeException(), isNull);
    });
  });

  group('源管理卡片紧凑布局与菜单收纳', () {
    testWidgets('外露最多 2 个紧凑按钮，低频操作收纳进更多菜单，网格行高对齐', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await SourceHealthStore.instance.track<void>(
        'js-1',
        SourceOperation.home,
        () async {},
      );

      SourinCore.debugCallAsyncTransport = (command, _) async {
        switch (command) {
          case 'list_providers':
            return [
              {
                'id': 'js-1',
                'name': '脚本源甲',
                'kind': 'js',
                'enabled': true,
                'capabilities': {'vod': true, 'search': true},
              },
              {
                'id': 'sub-1',
                'name': '订阅源乙',
                'kind': 'tvbox',
                'enabled': true,
                'capabilities': {'vod': true, 'search': true},
              },
            ];
          case 'source_catalog_get':
            return {
              'origins': [
                {
                  'id': 'origin-js',
                  'name': '脚本来源',
                  'kind': 'js',
                  'primaryUrl': 'https://example.invalid/a.js',
                  'providerIds': ['js-1'],
                },
                {
                  'id': 'origin-sub',
                  'name': '聚合订阅',
                  'kind': 'tvbox',
                  'primaryUrl': 'https://example.invalid/sub.json',
                  'providerIds': ['sub-1'],
                },
              ],
              'groups': <dynamic>[],
            };
          case 'source_discovery_status':
            return <String, dynamic>{};
          default:
            throw StateError('Unexpected command: $command');
        }
      };

      final theme = AppTheme.themeFor(Brightness.light);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: AppScaffold(
            child: SourceManagerPage(
              onSourcesChanged: () {},
              onImportTvbox: () async {},
              onPasteJs: () async {},
              onEditProvider: (_) async {},
              onConfigureProvider: (_) async {},
              onRemoveProvider: (_) async {},
              onRetryHomeFailures: (_) async => const HomeFailureRetryResult(
                HomeFailureRetryStatus.completed,
                attempted: 1,
                succeeded: 1,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final jsCard = find.byKey(const ValueKey('managed-source-js-1'));
      final subCard = find.byKey(const ValueKey('managed-source-sub-1'));
      expect(jsCard, findsOneWidget);
      expect(subCard, findsOneWidget);

      // Grid row heights are aligned.
      expect(
        (tester.getRect(jsCard).height - tester.getRect(subCard).height).abs(),
        lessThan(0.5),
      );

      // Compact primary/secondary buttons are exposed with height 28~30px.
      final configureBtn = find.byKey(const ValueKey('source-configure-js-1'));
      final remarkBtn = find.byKey(const ValueKey('source-remark-edit-js-1'));
      final updateBtn = find.byKey(const ValueKey('source-update-origin-sub-1'));
      expect(configureBtn, findsOneWidget);
      expect(remarkBtn, findsOneWidget);
      expect(updateBtn, findsOneWidget);
      expect(tester.getRect(configureBtn).height, inInclusiveRange(28.0, 30.5));
      expect(tester.getRect(remarkBtn).height, inInclusiveRange(28.0, 30.5));
      expect(tester.getRect(updateBtn).height, inInclusiveRange(28.0, 30.5));

      // Low-frequency maintenance actions are folded into the more menu.
      expect(find.descendant(of: jsCard, matching: find.text('请求详情')), findsNothing);
      expect(find.descendant(of: jsCard, matching: find.text('主地址与备用地址')), findsNothing);
      expect(find.descendant(of: jsCard, matching: find.text('重试首页失败项')), findsNothing);
      expect(find.descendant(of: jsCard, matching: find.text('编辑 JS')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('source-more-js-1')));
      await tester.pumpAndSettle();
      expect(find.text('请求详情'), findsOneWidget);
      expect(find.text('主地址与备用地址'), findsOneWidget);
      expect(find.text('重试首页失败项'), findsOneWidget);
      expect(find.text('编辑 JS'), findsOneWidget);
      expect(find.text('移除源'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}

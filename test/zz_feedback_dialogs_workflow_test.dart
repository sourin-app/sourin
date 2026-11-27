import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/app_scaffold.dart' show AppThemeHost;
import 'package:sourin_spike/ui/danmaku_search_page.dart';
import 'package:sourin_spike/ui/tokens.dart';
import 'package:sourin_spike/ui/widgets/app_dialog_shell.dart';
import 'package:sourin_spike/ui/widgets/bili_import_dialog.dart';
import 'package:sourin_spike/ui/widgets/danmaku_info_panel.dart';
import 'package:sourin_spike/ui/widgets/danmaku_settings_dialog.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/overlay_motion.dart';
import 'package:sourin_spike/ui/widgets/page_transition.dart';
import 'package:sourin_spike/ui/widgets/skip_marker_dialog.dart';

import 'support/miuix_dialog_host.dart';

DanmakuSettingsState searchState({int count = 1}) => DanmakuSettingsState(
  enabled: true,
  appId: '',
  appSecret: '',
  fontScale: 1,
  opacity: 1,
  speed: 1,
  area: 1,
  searchKeyword: '作品',
  searchSearched: true,
  searchResults: List.generate(
    count,
    (i) => DanmakuMatch(
      episodeId: i + 1,
      animeTitle: '作品',
      episodeTitle: '第' + (i + 1).toString() + '集',
    ),
  ),
);
Finder inputWithin(Finder f) =>
    find.descendant(of: f, matching: find.byType(EditableText));

void main() {
  setUp(() => UiPrefs.debugResetForTest());
  tearDown(() => UiPrefs.debugResetForTest());

  for (final width in [820.0, 360.0]) {
    testWidgets('Windows local mapping labels fit at width $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 800);
      addTearDown(t.view.reset);
      await pumpMiuixDialog(t, DanmakuSearchPage(
        state: searchState(), biliState: const BiliImportState(),
        localTitles: const ['第1集', '第2集'],
        onSearch: (_) {}, onBiliSearch: (_) {}, onPickMatch: (_) {},
        onBatchBind: (_) {}, onBiliImport: (_) {}, onBiliSelectPage: (_) {}, onClose: () {},
      ));
      final pick = find.byKey(const ValueKey('danmaku-local-pick'));
      final label = find.descendant(of: pick, matching: find.text('不绑定'));
      await t.ensureVisible(pick);
      await t.pumpAndSettle();
      expect(t.renderObject<RenderParagraph>(label).didExceedMaxLines, isFalse);
      final checkbox = find.descendant(
        of: find.byKey(const ValueKey<int>(1)), matching: find.byType(ui.Checkbox));
      await t.ensureVisible(checkbox);
      await t.tap(checkbox);
      await t.pumpAndSettle();
      final selected = find.descendant(of: pick, matching: find.text('第1集'));
      expect(t.renderObject<RenderParagraph>(selected).didExceedMaxLines, isFalse);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets(
    'Windows long search brings the actual mapping preview into view',
    (t) async {
      await pumpMiuixDialog(
        t,
        DanmakuSearchPage(
          state: searchState(count: 30),
          biliState: const BiliImportState(),
          localTitles: const ['第1集', '第2集'],
          onSearch: (_) {},
          onBiliSearch: (_) {},
          onPickMatch: (_) {},
          onBatchBind: (_) {},
          onBiliImport: (_) {},
          onBiliSelectPage: (_) {},
          onClose: () {},
        ),
      );
      for (final id in [1, 2]) {
        final row = find.byKey(ValueKey<int>(id));
        await t.ensureVisible(row);
        await t.tap(row);
        await t.pump();
      }
      await t.tap(find.text('预览批量绑定'));
      await t.pumpAndSettle();
      final viewport = t.getRect(find.byKey(const ValueKey('danmaku-search-results-scroll')));
      final summary = t.getRect(find.text('将匹配 2 / 2 集；未匹配 0 集'));
      expect(summary.top, greaterThanOrEqualTo(viewport.top));
      expect(summary.bottom, lessThanOrEqualTo(viewport.bottom));
      expect(find.text('确认并交由播放器绑定').hitTestable(), findsOneWidget);
    },
  );

  testWidgets('Windows binding editors have route-specific actionable names', (t) async {
    final semantics = t.ensureSemantics();
    try {
    await pumpMiuixDialog(
      t,
      AppDialogShell(
        title: '绑定',
        fill: false,
        child: DanmakuBindingsEditor(
          bindings: const [
            DanmakuBindRouteView(
              route: DanmakuBindRoute.danApi,
              label: 'dan-api',
              workTitle: '作品',
              bindId: 8802,
              episodeNo: 2,
              bound: true,
              enabled: true,
              offsetSeconds: 0,
              unbindable: true,
            ),
          ],
          onSetRouteEnabled: (_, __) {},
          onSetRouteOffset: (_, __) {},
          onUnbindRoute: (_) {},
        ),
      ),
    );
    expect(find.bySemanticsLabel('dan-api 偏移秒数'), findsOneWidget);
    expect(find.bySemanticsLabel('启用 dan-api 绑定'), findsOneWidget);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('Windows stale search explanation stays above long binding content', (t) async {
    await pumpMiuixDialog(
      t,
      DanmakuSearchPage(
        state: searchState(count: 30).copyWith(searchStale: true),
        biliState: const BiliImportState(),
        localTitles: const ['第1集', '第2集'],
        bindingEditor: DanmakuBindingsEditor(
          bindings: [
            for (final route in DanmakuBindRoute.values)
              DanmakuBindRouteView(
                route: route,
                label: route.name,
                workTitle: '作品',
                bindId: 8802,
                episodeNo: 2,
                bound: true,
                enabled: true,
                offsetSeconds: 0,
              ),
          ],
          onSetRouteEnabled: (_, __) {},
          onSetRouteOffset: (_, __) {},
        ),
        onSearch: (_) {}, onBiliSearch: (_) {}, onPickMatch: (_) {},
        onBatchBind: (_) {}, onBiliImport: (_) {}, onBiliSelectPage: (_) {}, onClose: () {},
      ),
    );
    final explanation = find.text('结果已过期：播放内容或服务配置已变化，请重新搜索。');
    final query = t.getRect(find.byKey(const ValueKey('danmaku-search-group')));
    final viewport = t.getRect(find.byKey(const ValueKey('danmaku-search-results-scroll')));
    expect(t.getRect(explanation).top, greaterThanOrEqualTo(query.bottom));
    expect(t.getRect(explanation).bottom, lessThanOrEqualTo(viewport.top));
  });

  testWidgets(
    'search remains mounted, trims both channels and blocks empty/repeated Enter',
    (t) async {
      final calls = <String>[];
      var closed = 0;
      await pumpMiuixDialog(
        t,
        DanmakuSearchPage(
          state: searchState(),
          biliState: const BiliImportState(),
          localTitles: const ['第1集'],
          onSearch: (v) => calls.add('dan:' + v),
          onBiliSearch: (v) => calls.add('video:' + v),
          onPickMatch: (_) {},
          onBatchBind: (_) {},
          onBiliImport: (_) {},
          onBiliSelectPage: (_) {},
          onClose: () => closed++,
        ),
      );
      final edit = find.byType(EditableText).first;
      await t.enterText(edit, '   ');
      await t.testTextInput.receiveAction(TextInputAction.search);
      await t.pump();
      expect(calls, isEmpty);
      await t.enterText(edit, '  作品甲  ');
      await t.testTextInput.receiveAction(TextInputAction.search);
      await t.pump();
      expect(calls, ['dan:作品甲', 'video:作品甲']);
      await t.testTextInput.receiveAction(TextInputAction.search);
      await t.pump();
      expect(calls.length, 2);
      expect(closed, 0);
      expect(find.byType(DanmakuSearchPage), findsOneWidget);
    },
  );

  testWidgets(
    'cleared keyword, selections and scroll survive actual unmount/reopen without query',
    (t) async {
      final draft = DanmakuSearchDraft();
      var queries = 0;
      Widget page() => DanmakuSearchPage(
        state: searchState(count: 30),
        biliState: const BiliImportState(),
        draft: draft,
        localTitles: List.generate(30, (i) => '第' + (i + 1).toString() + '集'),
        onSearch: (_) => queries++,
        onBiliSearch: (_) => queries++,
        onPickMatch: (_) {},
        onBatchBind: (_) {},
        onBiliImport: (_) {},
        onBiliSelectPage: (_) {},
        onClose: () {},
      );
      await pumpMiuixDialog(t, page());
      await t.enterText(find.byType(EditableText).first, '');
      final first = find.byKey(const ValueKey<int>(1));
      await t.ensureVisible(first);
      await t.tap(first);
      await t.pump();
      final scroll = find.byKey(
        const ValueKey('danmaku-search-results-scroll'),
      );
      await t.drag(scroll, const Offset(0, -280));
      await t.pumpAndSettle();
      final position = t
          .widget<SingleChildScrollView>(scroll)
          .controller!
          .offset;
      expect(position, greaterThan(0));
      await t.pumpWidget(const SizedBox.shrink());
      await t.pump();
      await pumpMiuixDialog(t, page());
      expect(
        t.widget<EditableText>(find.byType(EditableText).first).controller.text,
        isEmpty,
      );
      expect(
        t.widget<SingleChildScrollView>(scroll).controller!.offset,
        closeTo(position, 1),
      );
      expect(draft.selectedEpisodeIds, contains(1));
      expect(queries, 0);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'modal single binding menu and preview batch use existing callbacks without closing',
    (t) async {
      final singles = <DanmakuMatch>[];
      final batches = <List<DanmakuMatch>>[];
      var closed = 0;
      await pumpMiuixDialog(
        t,
        DanmakuSearchPage(
          state: searchState(),
          biliState: const BiliImportState(),
          localTitles: const ['第1集'],
          onSearch: (_) {},
          onBiliSearch: (_) {},
          onPickMatch: singles.add,
          onBatchBind: batches.add,
          onBiliImport: (_) {},
          onBiliSelectPage: (_) {},
          onClose: () => closed++,
        ),
      );
      final menu = find.byKey(const ValueKey('danmaku-match-menu-1'));
      await t.ensureVisible(menu);
      await t.tap(menu);
      await t.pumpAndSettle();
      await t.tap(find.text('绑定当前集'));
      await t.pumpAndSettle();
      expect(singles.single.episodeId, 1);
      expect(closed, 0);
      await t.tap(find.byKey(const ValueKey<int>(1)));
      await t.pump();
      await t.tap(find.text('预览批量绑定'));
      await t.pumpAndSettle();
      await t.tap(find.text('确认并交由播放器绑定'));
      await t.pump();
      expect(batches.single.single.episodeId, 1);
      expect(closed, 0);
      expect(find.byType(DanmakuSearchPage), findsOneWidget);
    },
  );

  testWidgets(
    'binding editor sends genuine route actions and validates finite offsets',
    (t) async {
      final enabled = <bool>[];
      final removed = <DanmakuBindRoute>[];
      final offsets = <double>[];
      await pumpMiuixDialog(
        t,
        AppDialogShell(
          title: '绑定',
          fill: false,
          child: DanmakuBindingsEditor(
            bindings: const [
              DanmakuBindRouteView(
                route: DanmakuBindRoute.sourceNative,
                label: '本片源',
                bindId: 2,
                bound: true,
                unbindable: true,
                enabled: true,
              offsetSeconds: 0,
              ),
              DanmakuBindRouteView(
                route: DanmakuBindRoute.danApi,
                label: 'dan-api',
                workTitle: '作品',
                episodeNo: 1,
                bindId: 7,
                bound: true,
                unbindable: true,
                enabled: true,
                offsetSeconds: 0,
              ),
            ],
            onUnbindRoute: removed.add,
            onSetRouteEnabled: (_, v) => enabled.add(v),
            onSetRouteOffset: (_, v) => offsets.add(v),
          ),
        ),
      );
      expect(
        find.byKey(const ValueKey('danmaku-binding-remove-sourceNative')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('danmaku-binding-enabled-sourceNative')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('danmaku-binding-offset-sourceNative')), findsNothing);
    final toggle = find.byKey(
        const ValueKey('danmaku-binding-enabled-danApi'),
      );
      await t.ensureVisible(toggle);
      await t.tap(toggle);
      await t.pumpAndSettle();
      expect(enabled, [false]);
      final editor = inputWithin(
        find.byKey(const ValueKey('danmaku-binding-offset-danApi')),
      );
      await t.ensureVisible(editor);
      await t.enterText(editor, 'NaN');
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pump();
      expect(offsets, isEmpty);
      expect(find.text('请输入有效的偏移秒数'), findsOneWidget);
      await t.enterText(editor, '-2.5');
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pump();
      expect(offsets, [-2.5]);
      final remove = find.byKey(
        const ValueKey('danmaku-binding-remove-danApi'),
      );
      await t.ensureVisible(remove);
      await t.tap(remove);
      await t.pump();
      expect(removed, [DanmakuBindRoute.danApi]);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'tab content and indicator animate with tokens, preserve per-tab scroll, and honor no-animation',
    (t) async {
      final oldStyle = PageTransitionStyleStore.current.value;
      addTearDown(() => PageTransitionStyleStore.current.value = oldStyle);
      PageTransitionStyleStore.current.value = PageTransitionStyle.fade;
      var queries = 0;
      await pumpMiuixDialog(
        t,
        DanmakuSettingsDialog(
          state: searchState(),
          fill: false,
          onSetEnabled: (_) {},
          onSetFontScale: (_) {},
          onSetOpacity: (_) {},
          onSetSpeed: (_) {},
          onSetArea: (_) {},
          onReload: () {},
          onClose: () {},
          onSearch: (_) => queries++,
        ),
      );
      final scroll = find.byKey(
        const ValueKey('danmaku-settings-scroll-display'),
      );
      await t.drag(scroll, const Offset(0, -180));
      await t.pumpAndSettle();
      final offset = t.widget<SingleChildScrollView>(scroll).controller!.offset;
      expect(offset, greaterThan(0));
      await t.tap(find.text('高级'));
      await t.pump();
      final slide = t.widget<SlideTransition>(
        find.byKey(const ValueKey('danmaku-tab-content-motion')),
      );
      expect(slide.position.value.dy, greaterThan(0));
      final indicator = t.widget<AnimatedAlign>(
        find.byKey(const ValueKey('danmaku-settings-tab-indicator')),
      );
      expect(indicator.duration, Motion.medium);
      expect(indicator.alignment, Alignment.centerRight);
      await t.pumpAndSettle();
      expect(t.widget<SlideTransition>(find.byKey(
        const ValueKey('danmaku-tab-content-motion'))).position.value, Offset.zero,
        reason: 'The transition must finish at the normal content position');
      await t.pumpAndSettle();
      await t.tap(find.text('显示'));
      await t.pumpAndSettle();
      expect(
        t.widget<SingleChildScrollView>(scroll).controller!.offset,
        closeTo(offset, 1),
      );
      PageTransitionStyleStore.current.value = PageTransitionStyle.none;
      await t.pump();
      await t.tap(find.text('高级'));
      await t.pump();
      expect(
        t
            .widget<AnimatedAlign>(
              find.byKey(const ValueKey('danmaku-settings-tab-indicator')),
            )
            .duration,
        Duration.zero,
      );
      expect(
        t
            .widget<SlideTransition>(
              find.byKey(const ValueKey('danmaku-tab-content-motion')),
            )
            .position
            .value,
        Offset.zero,
      );
      expect(queries, 0);
      expect(t.takeException(), isNull);
    },
  );

  test(
    'typed skip seconds preserves null, long durations and neighbor bounds',
    () {
      expect(parseSkipTimeInput('', minSeconds: 0, maxSeconds: 20000), (
        seconds: null,
        error: null,
      ));
      expect(
        parseSkipTimeInput(
          '02:03:04',
          minSeconds: 0,
          maxSeconds: 20000,
        ).seconds,
        7384,
      );
      expect(
        parseSkipTimeInput('125', minSeconds: 0, maxSeconds: 20000).seconds,
        125,
      );
      for (final text in ['1:60', '-5', 'text', '00:00:05']) {
        expect(
          parseSkipTimeInput(text, minSeconds: 10, maxSeconds: 20000).error,
          isNotNull,
        );
      }
    },
  );

  testWidgets('typed skip invalid entry stays open; cancel never applies', (
    t,
  ) async {
    (int?,)? selected = (999,);
    final nav = GlobalKey<NavigatorState>();
    final theme = AppTheme.themeFor(Brightness.light);
    await t.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        theme: theme,
        builder: (_, child) => AppThemeHost(data: theme, child: child!),
        home: const Scaffold(body: SizedBox.shrink()),
      ),
    );
    unawaited(
      showAppDialog<(int?,)>(
        context: nav.currentContext!,
        builder: (_) => const SkipTimeInputDialog(
          title: '片头开始',
          initialValue: 10,
          minSeconds: 5,
          maxSeconds: 30,
        ),
      ).then((value) => selected = value),
    );
    await t.pumpAndSettle();
    final input = find.byType(EditableText);
    expect(input, findsOneWidget);
    await t.enterText(input, '00:50');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pump();
    expect(find.textContaining('时间应介于'), findsOneWidget);
    expect(selected, (999,));
    expect(find.byType(SkipTimeInputDialog), findsOneWidget);
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    expect(selected, isNull);
  });
}

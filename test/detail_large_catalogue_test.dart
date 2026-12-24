import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/playback_entry_snapshot.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/spatial_nav.dart';

const _provider = 'owned-large-catalogue';
String _title(int n) => '第一季第$n集 Windows 长名称展示与性能验收';

void main() {
  final played = <Object>[];
  Map<String, dynamic> makeData(int count, String Function(int) title) => {
    'id': '$_provider:work',
    'title': '长列表验收',
    'sources': [
      {'code': 'A', 'title': '目录 A', 'count': count},
    ],
    'episodes': [
      for (var n = 1; n <= count; n++)
        {'id': 'a$n', 'title': title(n), 'flag': 'A', 'order': n},
    ],
  };
  var data = makeData(500, _title);

  setUp(() {
    UiPrefs.debugResetForTest();
    played.clear();
    SourinCore.debugCallAsyncTransport = (command, args) async =>
        switch (command) {
          'get_detail' => data,
          'get_episodes' => data['episodes'],
          'get_progress' => null,
          'list_favorites' || 'list_providers' => <Object>[],
          _ => throw SourinCoreException(
            'Unexpected command: $command',
            'other',
          ),
        };
  });
  tearDown(() {
    SourinCore.debugCallAsyncTransport = null;
    UiPrefs.debugResetForTest();
  });

  Future<void> mount(
    WidgetTester tester, {
    String? episode = 'a2',
    double width = 360,
    double height = 900,
    double textScale = 1,
    int count = 500,
    String Function(int) title = _title,
    String workTitle = '长列表验收',
    String? description,
    Brightness brightness = Brightness.light,
  }) async {
    data = makeData(count, title);
    data['title'] = workTitle;
    if (description != null) data['description'] = description;
    final snapshot = PlaybackEntrySnapshot(
      provider: _provider,
      id: 'work',
      detail: MediaDetail.fromJson(data),
      sourceCode: 'A',
      catalogueSource: 'A',
      catalogue: (data['episodes'] as List)
          .map((e) => Episode.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, height);
    final theme = AppTheme.themeFor(brightness);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: AppThemeHost(data: theme, child: child!),
        ),
        home: Scaffold(
          body: DetailPage(
            key: const ValueKey('large-catalogue'),
            provider: _provider,
            id: 'work',
            embedded: true,
            compactHeader: true,
            currentEpisodeId: episode,
            entrySnapshot: snapshot,
            onPlay: played.add,
          ),
        ),
      ),
    );
    for (var n = 0; n < 20; n++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    tester.view.reset();
  }

  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets('unlisted playing episode never highlights another row $brightness',
        (tester) async {
      try {
        await mount(tester, count: 3, episode: 'a36', brightness: brightness);
        final buttons = find.byWidgetPredicate(
            (widget) => widget.runtimeType.toString() == '_EpisodeButton');
        expect(buttons, findsNWidgets(3));
        expect(tester.widgetList(buttons).where((widget) => (widget as dynamic).active),
            isEmpty, reason: 'The player is still on a36, which is absent from this catalogue.');
        final state = tester.state(find.byType(DetailPage)) as dynamic;
        state.debugSetResume(const Progress(
          key: 'owned-unlisted', provider: _provider, nativeId: 'work',
          title: '长列表验收', episodeId: 'a2', episodeTitle: '第二集',
          position: 40, duration: 600,
        ));
        await tester.pumpAndSettle();
        expect(tester.widgetList(buttons).where((widget) => (widget as dynamic).active),
            isEmpty, reason: 'Old progress must not override the playing identity.');
        state.debugSetResume(const Progress(
          key: 'owned-unlisted', provider: _provider, nativeId: 'work',
          title: '长列表验收', episodeId: 'a36', episodeTitle: '第36集',
          position: 42, duration: 600,
        ));
        await tester.pumpAndSettle();
        expect(tester.widgetList(buttons).where((widget) => (widget as dynamic).active),
            isEmpty, reason: 'A missing episode must not highlight the nearest available row.');
        await tester.tap(find.text(_title(3)));
        await tester.pumpAndSettle();
        expect((played.single as PlayRequestData).episodeId, 'a3');
        expect(tester.widgetList(buttons).where((widget) => (widget as dynamic).active),
            isEmpty, reason: 'A requested row is not the playing episode until the player reports it.');
        await mount(tester, count: 3, episode: 'a3', brightness: brightness);
        final active = tester.widgetList(buttons)
            .where((widget) => (widget as dynamic).active).toList();
        expect(active, hasLength(1));
        expect(find.descendant(of: find.byWidget(active.single),
            matching: find.text(_title(3))), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await finish(tester);
      }
    });
  }

  testWidgets('unreported player keeps the original first-row selection', (tester) async {
    try {
      await mount(tester, count: 3, episode: null);
      final active = tester.widgetList(find.byWidgetPredicate(
          (widget) => widget.runtimeType.toString() == '_EpisodeButton'))
          .where((widget) => (widget as dynamic).active).toList();
      expect(active, hasLength(1));
      expect(find.descendant(of: find.byWidget(active.single),
          matching: find.text(_title(1))), findsOneWidget);
    } finally {
      await finish(tester);
    }
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets('wheel then Tab reveals the focused episode $brightness',
        (tester) async {
      try {
        await mount(tester, width: 440, height: 560,
            brightness: brightness);
        final grid = find.byType(GridView);
        final viewport = find.descendant(of: grid,
            matching: find.byType(Scrollable));
        final header = tester.getTopLeft(find.text('长列表验收'));
        Focus.of(tester.element(find.text('下载'))).requestFocus();
        await tester.pumpAndSettle();
        final pointer = TestPointer(1, PointerDeviceKind.mouse);
        await tester.sendEventToBinding(pointer.hover(tester.getCenter(grid)));
        await tester.sendEventToBinding(pointer.scroll(const Offset(0, 800)));
        await tester.pumpAndSettle();
        final scroller = tester.state<ScrollableState>(viewport);
        expect(scroller.position.pixels, closeTo(800, .01),
            reason: 'Mouse scrolling must not snap back to the old selection.');
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        final focus = FocusManager.instance.primaryFocus!;
        final focusedBox = focus.context!.findRenderObject()! as RenderBox;
        final bounds = focusedBox.localToGlobal(Offset.zero) & focusedBox.size;
        final view = tester.getRect(viewport);
        expect(bounds.top, greaterThanOrEqualTo(view.top),
            reason: 'The focused cached episode must be visible before Enter.');
        expect(bounds.bottom, lessThanOrEqualTo(view.bottom));
        expect(tester.getTopLeft(find.text('长列表验收')), header);
        expect(played, isEmpty);
        final visibleOffset = scroller.position.pixels;
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();
        expect(FocusManager.instance.primaryFocus, same(focus));
        expect(scroller.position.pixels, visibleOffset,
            reason: 'Already-visible focus must not move the list.');
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(played, hasLength(1));
        expect(tester.takeException(), isNull);
      } finally {
        await finish(tester);
      }
    });

    testWidgets('minimum-height sidebar keeps long episodes reachable $brightness',
        (tester) async {
      try {
        await mount(tester,
            width: 440,
            height: 560,
            workTitle: '隔离播放器操作验收',
            description: 'Owned entry benchmark, silent video',
            brightness: brightness);
        final state = tester.state(find.byType(DetailPage)) as dynamic;
        state.debugSetResume(const Progress(
          key: 'owned-minimum-window', provider: _provider, nativeId: 'work',
          title: '隔离播放器操作验收', episodeId: 'a2',
          episodeTitle: '第一季第2集 Windows 长名称展示与性能验收',
          position: 57, duration: 600,
        ));
        await tester.pumpAndSettle();
        final episode = find.text(_title(2)).last;
        final button = find.ancestor(of: episode,
            matching: find.byWidgetPredicate(
                (widget) => widget.runtimeType.toString() == '_EpisodeButton'));
        final viewport = find.ancestor(of: button,
            matching: find.byType(Scrollable)).first;
        final bounds = tester.getRect(button);
        final visible = tester.getRect(viewport);
        expect(bounds.top, greaterThanOrEqualTo(visible.top));
        expect(bounds.bottom, lessThanOrEqualTo(visible.bottom));
        expect(episode.hitTestable(), findsOneWidget);
        final titleBefore = tester.getTopLeft(find.text('隔离播放器操作验收'));
        Focus.of(tester.element(episode)).requestFocus();
        await tester.pump();
        for (var n = 0; n < 20; n++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pumpAndSettle();
        }
        expect(find.text(_title(22)).hitTestable(), findsOneWidget);
        expect(tester.getTopLeft(find.text('隔离播放器操作验收')), titleBefore);
        expect(played, isEmpty);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(played, hasLength(1));
        expect((played.single as PlayRequestData).episodeId, 'a22');
        expect(tester.takeException(), isNull);
      } finally {
        await finish(tester);
      }
    });
  }

  testWidgets('500 episode sidebar only builds the visible neighbourhood', (
    tester,
  ) async {
    try {
      await mount(tester);
      expect(find.text('500 集'), findsOneWidget);
      expect(find.text(_title(2)).hitTestable(), findsOneWidget);
      final buttons = find.byWidgetPredicate(
        (widget) => widget.runtimeType.toString() == '_EpisodeButton',
      );
      debugPrint('Visible-neighbourhood button count: ${buttons.evaluate().length}');
      expect(
        buttons.evaluate().length,
        lessThan(80),
        reason:
            'The small sidebar must not construct all 500 pressable buttons.',
      );
      expect(tester.takeException(), isNull);
    } finally {
      await finish(tester);
    }
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets('large sidebar follows distant current episode $brightness', (
      tester,
    ) async {
      try {
        await mount(tester, brightness: brightness);
        final header = tester.getTopLeft(find.text('长列表验收'));
        await mount(tester, episode: 'a498', brightness: brightness);
        expect(find.text(_title(498)).hitTestable(), findsOneWidget);
        expect(tester.getTopLeft(find.text('长列表验收')), header);
        await mount(
          tester,
          episode: 'a498',
          width: 620,
          brightness: brightness,
        );
        expect(find.text(_title(498)).hitTestable(), findsOneWidget);
        await mount(
          tester,
          episode: 'a498',
          width: 320,
          brightness: brightness,
        );
        expect(find.text(_title(498)).hitTestable(), findsOneWidget);
        await mount(tester, episode: 'a2', brightness: brightness);
        expect(find.text(_title(2)).hitTestable(), findsOneWidget);
        expect(
          played,
          isEmpty,
          reason: 'Following the current item must not play it again.',
        );
        expect(tester.takeException(), isNull);
      } finally {
        await finish(tester);
      }
    });
  }

  for (final (width, scale) in [(360.0, 1.0), (620.0, 1.0), (360.0, 1.5)]) {
    testWidgets('lazy catalogue preserves Wrap geometry at $width / $scale', (
      tester,
    ) async {
      String mixed(int n) => switch (n % 4) {
        0 => '第$n集',
        1 => '$n',
        2 => '第$n集 较长中文名称与 English mixed text 保持完整换行',
        _ => 'Episode $n\n第二行',
      };
      Finder button(int n) => find.ancestor(
        of: find.text(mixed(n)),
        matching: find.byWidgetPredicate(
          (w) => w.runtimeType.toString() == '_EpisodeButton',
        ),
      );
      try {
        await mount(
          tester,
          count: 8,
          title: mixed,
          width: width,
          height: 1600,
          textScale: scale,
        );
        final origin = tester.getTopLeft(button(1));
        final reference = [
          for (var n = 1; n <= 8; n++) tester.getRect(button(n)).shift(-origin),
        ];
        await finish(tester);
        await mount(
          tester,
          title: mixed,
          width: width,
          height: 1600,
          textScale: scale,
        );
        final lazyOrigin = tester.getTopLeft(button(1));
        for (var n = 1; n <= 8; n++) {
          final actual = tester.getRect(button(n)).shift(-lazyOrigin);
          final expected = reference[n - 1];
          expect(actual.left, closeTo(expected.left, .01), reason: 'item $n x');
          expect(actual.top, closeTo(expected.top, .01), reason: 'item $n y');
          expect(
            actual.width,
            closeTo(expected.width, .01),
            reason: 'item $n width',
          );
          expect(
            actual.height,
            closeTo(expected.height, .01),
            reason: 'item $n height',
          );
        }
        expect(tester.takeException(), isNull);
      } finally {
        await finish(tester);
      }
    });
  }

  testWidgets(
    'keyboard traverses unbuilt episodes and activates only on Enter',
    (tester) async {
      try {
        await mount(tester);
        expect(find.text(_title(62)), findsNothing);
        Focus.of(tester.element(find.text(_title(2)))).requestFocus();
        await tester.pump();
        for (var n = 0; n < 60; n++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pumpAndSettle();
        }
        expect(find.text(_title(62)).hitTestable(), findsOneWidget);
        expect(
          Focus.of(tester.element(find.text(_title(62)))).hasPrimaryFocus,
          isTrue,
        );
        expect(played, isEmpty);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(played, hasLength(1));
        expect((played.single as PlayRequestData).episodeId, 'a62');
        expect(tester.takeException(), isNull);
      } finally {
        await finish(tester);
      }
    },
  );

  testWidgets('directional navigation crosses lazy catalogue boundaries', (
    tester,
  ) async {
    try {
      await mount(tester);
      final grid = tester.widget<GridView>(find.byType(GridView));
      final delegate =
          grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
      expect(delegate.crossAxisCount, 2);
      const steps = 60;
      final targetEpisode = 2 + steps * delegate.crossAxisCount;
      Focus.of(tester.element(find.text(_title(2)))).requestFocus();
      await tester.pump();
      for (var n = 0; n < steps; n++) {
        expect(moveFocus(NavDir.down), isTrue, reason: 'down ${n + 1}');
        await tester.pumpAndSettle();
      }
      expect(find.text(_title(targetEpisode)).hitTestable(), findsOneWidget);
      expect(
        Focus.of(
          tester.element(find.text(_title(targetEpisode))),
        ).hasPrimaryFocus,
        isTrue,
      );
      for (var n = 0; n < steps; n++) {
        expect(moveFocus(NavDir.up), isTrue, reason: 'up ${n + 1}');
        await tester.pumpAndSettle();
      }
      expect(find.text(_title(2)).hitTestable(), findsOneWidget);
      expect(
        Focus.of(tester.element(find.text(_title(2)))).hasPrimaryFocus,
        isTrue,
      );
      expect(played, isEmpty);
      expect(tester.takeException(), isNull);
    } finally {
      await finish(tester);
    }
  });
}

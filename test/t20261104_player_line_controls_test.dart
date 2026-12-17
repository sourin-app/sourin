import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/ui/app_scaffold.dart' show AppThemeHost;
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/detail_raw_meta.dart';
import 'package:sourin_spike/ui/player/player_bottom_bar.dart'
    show PlayerBottomBar, PlayerMoreMenuData;
import 'package:sourin_spike/ui/player/player_popover.dart'
    show PopoverController, PopoverOption, PlayerPopoverSurface;
import 'package:sourin_spike/ui/widgets/episode_strip.dart'
    show EpisodeLineBar, LineChip;

Future<void> _mountBar(
  WidgetTester t, {
  required Size size,
  required List<PopoverOption<String>> lines,
  ValueNotifier<List<PopoverOption<String>>>? updatedLines,
  List<StreamCandidate> streams = const [],
  required ValueChanged<String> onLine,
}) async {
  await t.binding.setSurfaceSize(size);
  addTearDown(() => t.binding.setSurfaceSize(null));
  final controller = PopoverController();
  final position = ValueNotifier(Duration.zero);
  addTearDown(controller.dispose);
  addTearDown(position.dispose);
  final bar = PlayerBottomBar(
    controller: controller,
    playing: false,
    positionListenable: position,
    duration: Duration.zero,
    isLive: false,
    rate: 1,
    volume: 50,
    muted: false,
    fullscreen: false,
    onTogglePlay: () {},
    onSeek: (_) {},
    onVolume: (_) {},
    onToggleMute: () {},
    onRate: (_) {},
    onToggleFullscreen: () {},
    onEpisodes: () {},
    hasEpisodes: false,
    showEpisodeNav: false,
    onNext: () {},
    hasNext: false,
    more: const PlayerMoreMenuData(groups: []),
    streams: streams,
    lineOptions: lines,
    onPickLine: onLine,
  );
  await t.pumpWidget(MaterialApp(
    home: Scaffold(
      body: Stack(
        children: [
          bar,
          ListenableBuilder(
            listenable: controller,
            builder: (_, __) => Positioned.fill(
              bottom: 120,
              child: updatedLines == null
                  ? bar.buildPopoverLayer()
                  : ValueListenableBuilder<List<PopoverOption<String>>>(
                      valueListenable: updatedLines,
                      builder: (_, options, _) =>
                          bar.buildPopoverLayerWithLines(options),
                    ),
            ),
          ),
        ],
      ),
    ),
  ));
  await t.pump();
}

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('播放页和选集面板的无效线路显示错误色且允许重试和切线 $brightness', (t) async {
      final theme = AppTheme.themeFor(brightness);
      final selected = <String>[];
      const sources = [
        PlaySource(code: 'hd', title: '高清'),
        PlaySource(code: 'bad', title: '故障 503', count: 3),
      ];
      Future<void> mount(bool failed) async {
        String? quality(String code) => code == 'bad' && failed ? '无效' : '540P';
        await t.pumpWidget(MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: Scaffold(
            body: Column(children: [
              DetailSourcePicker(
                sources: sources,
                active: 'bad',
                onPick: (source) => selected.add(source.code),
                qualityLabel: quality,
              ),
              EpisodeLineBar(
                flags: const ['hd', 'bad'],
                selected: 'bad',
                onPick: selected.add,
                qualityLabel: quality,
              ),
            ]),
          ),
        ));
        await t.pumpAndSettle();
      }

      miuix.MiuixButtonColors colors(String label) => t.widget<miuix.MiuixButton>(
        find.ancestor(of: find.text(label), matching: find.byType(miuix.MiuixButton)),
      ).colors!;
      await mount(true);
      final scheme = Theme.of(t.element(find.text('故障 503'))).colorScheme;
      for (final label in ['故障 503', 'bad · 无效']) {
        expect(colors(label).color, scheme.errorContainer);
        await t.tap(find.text(label));
        await t.pumpAndSettle();
      }
      expect(colors('故障 503').contentColor, scheme.onErrorContainer);
      for (final label in ['无效', '3', 'bad · 无效']) {
        expect(t.widget<Text>(find.text(label)).style?.color, scheme.onErrorContainer);
      }
      await t.tap(find.text('高清'));
      await t.tap(find.text('hd · 540P'));
      await t.pumpAndSettle();
      expect(selected, ['bad', 'bad', 'hd', 'hd']);
      await mount(false);
      expect(colors('故障 503').color, isNot(scheme.errorContainer));
      expect(colors('bad · 540P').color, isNot(scheme.errorContainer));
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('底栏无效线路的选中勾使用错误色且可以换线', (t) async {
    final selected = <String>[];
    await _mountBar(t, size: const Size(360, 800), lines: const [
      PopoverOption(value: 'bad', label: '故障 503', hint: '无效', checked: true),
      PopoverOption(value: 'hd', label: '高清'),
    ], onLine: selected.add);
    await t.tap(find.text('线路'));
    await t.pumpAndSettle();
    final scheme = Theme.of(t.element(find.text('无效'))).colorScheme;
    final check = find.descendant(of: find.byType(PlayerPopoverSurface), matching: find.byType(Icon));
    expect(t.widget<Icon>(check).color, scheme.error);
    await t.tap(find.text('高清'));
    await t.pumpAndSettle();
    expect(selected, ['hd']);
  });

  test('episode context uses compatible optional snake-case fields', () {
    expect(const PlayRequest().toJson(), isEmpty);
    expect(
      const PlayRequest(
        episodeId: 'file-2',
        flag: 'line-b',
        episodeTitle: '第02集',
        episodeOrder: 2,
      ).toJson(),
      {
        'episode_id': 'file-2',
        'flag': 'line-b',
        'episode_title': '第02集',
        'episode_order': 2,
      },
    );
  });

  for (final size in [const Size(1280, 720), const Size(360, 800)]) {
    for (final streamCount in [0, 1]) {
      testWidgets('${size.width}: lines remain available with $streamCount streams',
          (t) async {
        final selected = <String>[];
        await _mountBar(
          t,
          size: size,
          streams: [
            for (var i = 0; i < streamCount; i++)
              const StreamCandidate(url: 'https://fixture.invalid/test.m3u8'),
          ],
          lines: const [
            PopoverOption(value: 'a', label: '线路A', checked: true),
            PopoverOption(value: 'b', label: '线路B'),
          ],
          onLine: selected.add,
        );
        expect(find.text('线路'), findsOneWidget);
        expect(find.text('清晰度'), findsNothing);
        await t.tap(find.text('线路'));
        await t.pumpAndSettle();
        expect(find.byType(PlayerPopoverSurface), findsOneWidget);
        await t.tap(find.text('线路B'));
        await t.pumpAndSettle();
        expect(selected, ['b']);
        expect(find.text('线路B'), findsNothing);
        expect(t.takeException(), isNull);
      });
    }
  }

  testWidgets('single episode line does not show a line tool', (t) async {
    await _mountBar(
      t,
      size: const Size(1280, 720),
      lines: const [PopoverOption(value: 'a', label: '唯一线路')],
      onLine: (_) => fail('A single line is not a switching action.'),
    );
    expect(find.text('线路'), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('显示分辨率后重新排序，遥控确认仍选择原来聚焦的线路', (t) async {
    final selected = <String>[];
    final options = ValueNotifier<List<PopoverOption<String>>>(const [
      PopoverOption(value: 'a', label: '线路A', checked: true),
      PopoverOption(value: 'b', label: '线路B'),
    ]);
    addTearDown(options.dispose);
    await _mountBar(
      t,
      size: const Size(360, 800),
      lines: options.value,
      updatedLines: options,
      onLine: selected.add,
    );
    await t.tap(find.text('线路'));
    await t.pumpAndSettle();
    await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await t.pump();
    options.value = const [
      PopoverOption(value: 'b', label: '线路B', hint: '最高 1080P'),
      PopoverOption(value: 'a', label: '线路A', checked: true),
    ];
    await t.pumpAndSettle();
    expect(find.text('最高 1080P'), findsOneWidget);
    expect(t.getTopLeft(find.text('线路B')).dy,
        lessThan(t.getTopLeft(find.text('线路A')).dy));
    expect(selected, isEmpty);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(selected, ['b']);
    expect(t.takeException(), isNull);
  });

  testWidgets('选集面板的分辨率文字不改变线路值和选中状态', (t) async {
    final selected = <String>[];
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: EpisodeLineBar(
          flags: const ['线路B', '线路A'],
          selected: '线路A',
          qualityLabel: (flag) => flag == '线路B' ? '4K' : null,
          onPick: selected.add,
        ),
      ),
    ));
    expect(t.widget<LineChip>(find.byKey(const ValueKey('线路A'))).selected,
        isTrue);
    expect(find.text('线路A'), findsOneWidget);
    await t.tap(find.text('线路B · 4K'));
    await t.pumpAndSettle();
    expect(selected, ['线路B']);
    expect(t.takeException(), isNull);
  });

  testWidgets('many long names stay in a bounded scrollable popover', (t) async {
    final selected = <String>[];
    await _mountBar(
      t,
      size: const Size(360, 800),
      lines: [
        for (var i = 1; i <= 31; i++)
          PopoverOption(value: '$i', label: '线路$i-长名称用于验证窄屏排版'),
      ],
      onLine: selected.add,
    );
    await t.tap(find.text('线路'));
    await t.pumpAndSettle();
    final panel = find.byType(PlayerPopoverSurface);
    final rect = t.getRect(panel);
    expect(rect.height, lessThanOrEqualTo(328));
    expect(rect.left, greaterThanOrEqualTo(0));
    expect(rect.right, lessThanOrEqualTo(360));
    final last = find.text('线路31-长名称用于验证窄屏排版');
    await t.ensureVisible(last);
    await t.pumpAndSettle();
    await t.tap(last);
    await t.pumpAndSettle();
    expect(selected, ['31']);
    expect(t.takeException(), isNull);
  });

  testWidgets('line chip can be reached and activated by keyboard', (t) async {
    var calls = 0;
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              LineChip(
                flag: '线路A',
                selected: true,
                onTap: () => fail('Right-arrow navigation must leave line A.'),
              ),
              LineChip(
                flag: '线路B',
                selected: false,
                onTap: () => calls++,
              ),
            ],
          ),
        ),
      ),
    ));
    await t.sendKeyEvent(LogicalKeyboardKey.tab);
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await t.pump();
    final focus = FocusManager.instance.primaryFocus;
    expect(focus, isNotNull);
    expect(
      focus!.context!.findAncestorWidgetOfExactType<LineChip>(),
      isA<LineChip>().having((chip) => chip.flag, 'focused line', '线路B'),
      reason: 'The rendered chip, not a player-level shortcut, must own focus.',
    );
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pump();
    expect(calls, 1);
    expect(t.takeException(), isNull);
  });
}

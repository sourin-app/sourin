import 'dart:ui' as semantics_ui;

import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/ui/player/episode_panel.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

Widget _host(Widget child) => MaterialApp(
  home: Scaffold(body: Center(child: child)),
);

List<SemanticsNode> _nodes(WidgetTester tester) {
  final nodes = <SemanticsNode>[];
  bool visit(SemanticsNode node) {
    if (!node.isMergedIntoParent) nodes.add(node);
    node.visitChildren(visit);
    return true;
  }

  visit(
    tester.binding.renderViews.single.owner!.semanticsOwner!.rootSemanticsNode!,
  );
  return nodes;
}

void main() {
  testWidgets('Windows: icon accessible name does not repeat its tooltip', (
    t,
  ) async {
    final semantics = t.ensureSemantics();
    try {
      await t.pumpWidget(
        _host(
          ui.IconButton(
            tooltip: '关闭',
            icon: const Icon(Icons.close),
            onPressed: () {},
          ),
        ),
      );
      await t.pump();
      final node = _nodes(t)
          .singleWhere((n) => n.getSemanticsData().label == '关闭');
      expect(
        node.getSemanticsData().tooltip,
        isEmpty,
        reason: 'Windows appends tooltip to the label; keep the name once.',
      );
      expect(
        node.getSemanticsData().hasAction(semantics_ui.SemanticsAction.tap),
        isTrue,
      );
      await t.pumpWidget(const SizedBox.shrink());
    } finally {
      semantics.dispose();
    }
  });

  testWidgets(
    'Windows: named icon exposes one button and activates its action',
    (t) async {
      final semantics = t.ensureSemantics();
      try {
        var calls = 0;
        await t.pumpWidget(
          _host(
            ui.IconButton(
              tooltip: '关闭',
              icon: const Icon(Icons.close),
              onPressed: () => calls++,
            ),
          ),
        );
        await t.pump();
        final named = _nodes(t).where(
          (n) =>
              n.getSemanticsData().label == '关闭' ||
              n.getSemanticsData().tooltip == '关闭',
        );
        expect(named, hasLength(1));
        final node = named.single;
        final data = node.getSemanticsData();
        expect(data.flagsCollection.isButton, isTrue);
        expect(data.hasAction(semantics_ui.SemanticsAction.tap), isTrue);
        node.owner!.performAction(node.id, semantics_ui.SemanticsAction.tap);
        await t.pump();
        expect(calls, 1);
        await t.tap(find.byType(ui.IconButton));
        await t.pump();
        expect(calls, 2);
        await t.pumpWidget(const SizedBox.shrink());
      } finally {
        semantics.dispose();
      }
    },
  );

  testWidgets('Windows: disabled icon retains its name without an action', (
    t,
  ) async {
    final semantics = t.ensureSemantics();
    try {
      await t.pumpWidget(
        _host(
          const ui.IconButton(
            tooltip: '关闭',
            icon: Icon(Icons.close),
            onPressed: null,
          ),
        ),
      );
      await t.pump();
      final named = _nodes(t).where(
        (n) =>
            n.getSemanticsData().label == '关闭' ||
            n.getSemanticsData().tooltip == '关闭',
      );
      expect(named, hasLength(1));
      final data = named.single.getSemanticsData();
      expect(data.flagsCollection.isButton, isTrue);
      expect(data.flagsCollection.isEnabled, semantics_ui.Tristate.isFalse);
      expect(data.hasAction(semantics_ui.SemanticsAction.tap), isFalse);
      await t.pumpWidget(const SizedBox.shrink());
    } finally {
      semantics.dispose();
    }
  });

  testWidgets(
    'Windows: reordered episode titles and selected identity stay together',
    (t) async {
      final semantics = t.ensureSemantics();
      try {
        t.view.physicalSize = const Size(1000, 900);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        final episodes = [
          Episode(id: 'b2', title: '第2集', flag: 'B'),
          Episode(id: 'b1', title: '第1集', flag: 'B'),
          Episode(id: 'b3', title: '第一季 第3集 完整长标题与来源说明', flag: 'B'),
          Episode(id: 'b4', title: '  ', flag: 'B'),
        ];
        final picked = <String>[];
        var open = true;
        await t.pumpWidget(
          _host(
            StatefulBuilder(
              builder: (_, update) => open
                  ? PlayerEpisodePanel(
                      episodes: episodes,
                      currentIndex: 1,
                      selectedFlag: 'B',
                      onPick: (e) => picked.add(e.id),
                      onClose: () => update(() => open = false),
                    )
                  : const Text('已关闭'),
            ),
          ),
        );
        await t.pump();
        expect(find.text('第2集'), findsOneWidget);
        expect(find.text('第1集'), findsOneWidget);
        expect(find.text(episodes[2].title), findsOneWidget);
        expect(find.text('第 4 集'), findsOneWidget);
        final current = _nodes(t)
            .singleWhere((n) => n.getSemanticsData().label == '第1集');
        expect(
          current.getSemanticsData().flagsCollection.isSelected,
          semantics_ui.Tristate.isTrue,
        );
        final other = _nodes(
          t,
        ).singleWhere((n) => n.getSemanticsData().label == episodes[2].title);
        other.owner!.performAction(other.id, semantics_ui.SemanticsAction.tap);
        await t.pump();
        expect(picked, ['b3']);
        final close = _nodes(t)
            .singleWhere((n) => n.getSemanticsData().label == '关闭');
        close.owner!.performAction(close.id, semantics_ui.SemanticsAction.tap);
        await t.pump();
        expect(find.byType(PlayerEpisodePanel), findsNothing);
        expect(find.text('已关闭'), findsOneWidget);
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox.shrink());
      } finally {
        semantics.dispose();
      }
    },
  );
}

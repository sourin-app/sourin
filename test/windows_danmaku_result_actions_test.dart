import 'dart:ui' as semantics_ui;

import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/danmaku_search_page.dart';
import 'package:sourin_spike/ui/widgets/bili_import_dialog.dart';
import 'package:sourin_spike/ui/widgets/danmaku_settings_dialog.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

import 'support/miuix_dialog_host.dart';

const _match = DanmakuMatch(
  episodeId: 8802,
  animeTitle: '验收作品',
  episodeTitle: '第2集',
);

List<SemanticsNode> _exposed(WidgetTester tester) {
  final result = <SemanticsNode>[];
  bool visit(SemanticsNode node) {
    if (!node.isMergedIntoParent) result.add(node);
    node.visitChildren(visit);
    return true;
  }

  visit(
    tester.binding.renderViews.single.owner!.semanticsOwner!.rootSemanticsNode!,
  );
  return result;
}

SemanticsNode _action(WidgetTester tester, String label) {
  final matches = _exposed(tester).where((node) {
    final data = node.getSemanticsData();
    return data.label.contains(label) &&
        data.hasAction(semantics_ui.SemanticsAction.tap);
  }).toList();
  expect(
    matches,
    hasLength(1),
    reason: 'Expected one independent action: $label',
  );
  return matches.single;
}

Future<void> _tap(WidgetTester tester, SemanticsNode node) async {
  tester.binding.renderViews.single.owner!.semanticsOwner!.performAction(
    node.id,
    semantics_ui.SemanticsAction.tap,
  );
  await tester.pumpAndSettle();
}

Future<void> _host(WidgetTester tester, List<DanmakuMatch> picked) async {
  await pumpMiuixDialog(
    tester,
    DanmakuSearchPage(
      state: const DanmakuSettingsState(
        enabled: true,
        appId: '',
        appSecret: '',
        fontScale: 1,
        opacity: 1,
        speed: 1,
        area: 1,
        searchSearched: true,
        searchResults: [_match],
      ),
      biliState: const BiliImportState(),
      localTitles: const ['第1集', '第2集'],
      onSearch: (_) {},
      onBiliSearch: (_) {},
      onPickMatch: picked.add,
      onBatchBind: (_) {},
      onBiliImport: (_) {},
      onBiliSelectPage: (_) {},
      onClose: () {},
    ),
  );
  await tester.ensureVisible(find.byKey(const ValueKey<int>(8802)));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() => UiPrefs.debugResetForTest());
  tearDown(() => UiPrefs.debugResetForTest());

  testWidgets('Windows danmaku result exposes a separate single-bind menu', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      final picked = <DanmakuMatch>[];
      await _host(tester, picked);
      final menu = _action(tester, '这条的更多操作');
      expect(menu.getSemanticsData().label, isNot(contains('对应本地')));
      expect(menu.getSemanticsData().label, contains('验收作品 · 第2集'));
      await _tap(tester, menu);
      expect(find.text('绑定当前集'), findsOneWidget);
      expect(
        tester
            .widget<ui.CheckboxListTile>(find.byKey(const ValueKey<int>(8802)))
            .value,
        isFalse,
      );
      await _tap(tester, _action(tester, '绑定当前集'));
      expect(picked.map((match) => match.episodeId), [8802]);
      expect(tester.takeException(), isNull);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('Windows danmaku result mapping is independent of selection', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      final picked = <DanmakuMatch>[];
      await _host(tester, picked);
      final dropdown = _action(tester, '不绑定');
      expect(dropdown.getSemanticsData().label, isNot(contains('这条的更多操作')));
      expect(dropdown.getSemanticsData().label, contains('验收作品 · 第2集'));
      await _tap(tester, dropdown);
      await _tap(tester, _action(tester, '第1集'));
      expect(
        tester
            .widget<ui.CheckboxListTile>(find.byKey(const ValueKey<int>(8802)))
            .value,
        isFalse,
      );
      expect(picked, isEmpty);
      final checkbox = _exposed(tester).singleWhere(
        (node) =>
            node.getSemanticsData().flagsCollection.isChecked !=
            semantics_ui.CheckedState.none,
      );
      expect(checkbox.getSemanticsData().label, contains('验收作品 · 第2集'));
      await _tap(tester, checkbox);
      expect(
        tester
            .widget<ui.CheckboxListTile>(find.byKey(const ValueKey<int>(8802)))
            .value,
        isTrue,
      );
      expect(picked, isEmpty);
      expect(tester.takeException(), isNull);
    } finally {
      semantics.dispose();
    }
  });
}

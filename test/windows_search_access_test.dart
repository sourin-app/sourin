import 'package:flutter/foundation.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/search_page.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as controls;

Future<void> openSearch(WidgetTester t) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.windows;
  t.view.physicalSize = const Size(1280, 800);
  t.view.devicePixelRatio = 1;
  addTearDown(() {
    debugDefaultTargetPlatformOverride = null;
    t.view.reset();
    SourinCore.debugCallAsyncTransport = null;
    SearchPageState.debugAggChannelNamesFetcher = null;
    SearchPageState.debugSearchStreamRunner = null;
  });
  SourinCore.debugCallAsyncTransport = (cmd, args) async {
    if (cmd == 'list_providers') {
      return [
        {
          'id': 'isolated-search',
          'name': '隔离搜索源',
          'kind': 'js',
          'enabled': true,
          'capabilities': {'search': true},
        },
      ];
    }
    throw StateError('Unexpected command $cmd');
  };
  SearchPageState.debugAggChannelNamesFetcher = () async => {};
  final theme = AppTheme.themeFor(Brightness.light);
  await t.pumpWidget(
    MaterialApp(
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: const Scaffold(body: SearchPage()),
    ),
  );
  await t.pump();
  await t.pump(const Duration(milliseconds: 100));
}

List<SemanticsNode> visibleNodes(WidgetTester t) {
  final nodes = <SemanticsNode>[];
  bool visit(SemanticsNode n) {
    if (!n.isMergedIntoParent) nodes.add(n);
    n.visitChildren(visit);
    return true;
  }

  visit(t.binding.renderViews.single.owner!.semanticsOwner!.rootSemanticsNode!);
  return nodes;
}

void main() {
  testWidgets(
    'Windows: original editor tap enables the next search after results',
    (t) async {
      final semantics = t.ensureSemantics();
      final queries = <String>[];
      try {
        await openSearch(t);
        SearchPageState.debugSearchStreamRunner = (keyword, onEvent) async {
          queries.add(keyword);
          onEvent(
            SearchStreamEvent(
              kind: SearchEventKind.hit,
              provider: 'isolated-search',
              providerName: '隔离搜索源',
              items: [
                MediaItem(id: 'isolated-search:$keyword', title: keyword),
              ],
            ),
          );
        };
        for (final keyword in ['潜伏：附身', '冻劫']) {
          final editor = visibleNodes(t).singleWhere(
            (n) => n.getSemanticsData().flagsCollection.isTextField,
          );
          expect(
            editor.getSemanticsData().hasAction(SemanticsAction.tap),
            isTrue,
          );
          editor.owner!.performAction(editor.id, SemanticsAction.tap);
          await t.pump();
          final readyEditor = visibleNodes(t).singleWhere(
            (n) => n.getSemanticsData().flagsCollection.isTextField,
          );
          expect(
            t
                .widget<EditableText>(find.byType(EditableText))
                .focusNode
                .hasFocus,
            isTrue,
          );
          expect(
            readyEditor.getSemanticsData().hasAction(SemanticsAction.setText),
            isTrue,
          );
          readyEditor.owner!.performAction(
            readyEditor.id,
            SemanticsAction.setText,
            keyword,
          );
          await t.pump();
          expect(
            t.widget<EditableText>(find.byType(EditableText)).controller.text,
            keyword,
          );
          final submit = t.getSemantics(find.byType(controls.FilledButton));
          submit.owner!.performAction(submit.id, SemanticsAction.tap);
          await t.pump();
          await t.pump(const Duration(milliseconds: 100));
          expect(
            find.byWidgetPredicate((w) => w is Text && w.data == keyword),
            findsOneWidget,
          );
        }
        expect(queries, ['潜伏：附身', '冻劫']);
        expect(t.takeException(), isNull);
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        semantics.dispose();
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'Windows: original search editor is named and accepts native setText',
    (t) async {
      final semantics = t.ensureSemantics();
      try {
        await openSearch(t);
        final field = visibleNodes(t).singleWhere(
          (n) => n.getSemanticsData().flagsCollection.isTextField,
        );
        expect(field.getSemanticsData().label, '搜索关键词');
        field.owner!.performAction(field.id, SemanticsAction.tap);
        await t.pump();
        final editor = visibleNodes(
          t,
        ).singleWhere((n) => n.getSemanticsData().flagsCollection.isTextField);
        expect(editor.getSemanticsData().label, '搜索关键词');
        expect(
          editor.getSemanticsData().hasAction(SemanticsAction.setText),
          isTrue,
        );
        editor.owner!.performAction(
          editor.id,
          SemanticsAction.setText,
          '潜伏：附身',
        );
        await t.pump();
        expect(
          t.widget<EditableText>(find.byType(EditableText)).controller.text,
          '潜伏：附身',
        );
        expect(
          t
              .widget<controls.FilledButton>(find.byType(controls.FilledButton))
              .onPressed,
          isNotNull,
        );
        expect(t.takeException(), isNull);
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        semantics.dispose();
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets('Windows: named submit action runs the original search', (
    t,
  ) async {
    final semantics = t.ensureSemantics();
    final queries = <String>[];
    try {
      await openSearch(t);
      SearchPageState.debugSearchStreamRunner = (keyword, onEvent) async {
        queries.add(keyword);
      };
      await t.enterText(find.byType(EditableText), '冻劫');
      await t.pump();
      final submit = t.getSemantics(find.byType(controls.FilledButton));
      expect(submit.getSemanticsData().label, '开始搜索');
      expect(submit.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      submit.owner!.performAction(submit.id, SemanticsAction.tap);
      await t.pump();
      await t.pump(const Duration(milliseconds: 100));
      expect(queries, ['冻劫']);
      expect(t.takeException(), isNull);
    } finally {
      await t.pumpWidget(const SizedBox.shrink());
      semantics.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

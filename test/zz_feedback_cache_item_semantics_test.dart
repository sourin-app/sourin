import 'dart:ui' as semantics_ui;

import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/data_manage_page.dart';
import 'package:sourin_spike/ui/widgets/app_dialog_shell.dart';

// Only cache statistics cross a controlled transport boundary. The production
// section, Miuix buttons, semantic tree, and confirmation route are unchanged.
// This is a widget accessibility regression, not native clearing or device proof.
const _titles = [
  'Cache film A · Episode One',
  'Cache film B · Episode Two',
];

List<SemanticsNode> _nodes(WidgetTester tester) {
  final result = <SemanticsNode>[];
  final visited = <int>{};
  void visit(SemanticsNode node) {
    expect(visited.add(node.id), isTrue);
    if (!node.isMergedIntoParent) result.add(node);
    node.visitChildren((child) {
      expect(child.parent, same(node));
      visit(child);
      return true;
    });
  }

  visit(tester.binding.renderViews.single.owner!.semanticsOwner!.rootSemanticsNode!);
  return result;
}

bool _isClearButton(SemanticsNode node) {
  final data = node.getSemanticsData();
  return !node.isMergedIntoParent &&
      data.label == '清理此项' &&
      data.flagsCollection.isButton &&
      data.hasAction(semantics_ui.SemanticsAction.tap);
}

bool _isWithin(SemanticsNode node, SemanticsNode ancestor) {
  for (var current = node.parent; current != null; current = current.parent) {
    if (identical(current, ancestor)) return true;
  }
  return false;
}

void main() {
  testWidgets('each cache clear action belongs to its own named media group',
      (tester) async {
    UiPrefs.debugResetForTest();
    final calls = <String>[];
    PlaybackDiskCache.debugTransport = (command, args) async {
      calls.add(command);
      if (command != 'playback_cache_stats') {
        throw StateError('No clear or settings write is expected: $command');
      }
      return {
        'enabled': true,
        'limit_bytes': PlaybackDiskCache.defaultLimitBytes,
        'used_bytes': 2048,
        'metadata_bytes': 4096,
        'reserved_bytes': 0,
        'pinned_blocks': 0,
        'prefetch_paused': false,
        'last_error': null,
        'entries': [
          for (var index = 0; index < _titles.length; index++)
            {
              'content_key': (index == 0 ? 'a' : 'b') * 64,
              'title': index == 0 ? 'Cache film A' : 'Cache film B',
              'episode_title': index == 0 ? 'Episode One' : 'Episode Two',
              'bytes': 1024,
              'blocks': 1,
              'ranges': [
                {
                  'kind': 'segment',
                  'start_bytes': 0,
                  'end_bytes_exclusive': 1024,
                  'start_ms': 0,
                  'end_ms': 5000,
                },
              ],
            },
        ],
      };
    };
    tester.view.physicalSize = const Size(1280, 1460);
    tester.view.devicePixelRatio = 1;
    final semantics = tester.ensureSemantics();
    addTearDown(() {
      tester.view.reset();
      PlaybackDiskCache.debugTransport = null;
      UiPrefs.debugResetForTest();
    });
    try {
      final theme = AppTheme.themeFor(Brightness.light);
      await tester.pumpWidget(MaterialApp(
        theme: theme,
        builder: (_, child) => AppThemeHost(data: theme, child: child!),
        home: const AppScaffold(
          child: SingleChildScrollView(child: PlaybackDiskCacheSection()),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.byType(PlaybackDiskCacheSection), findsOneWidget);
      expect(find.text(_titles.first), findsOneWidget);
      expect(find.text(_titles.last), findsOneWidget);
      expect(tester.takeException(), isNull);

      for (final title in _titles) {
        final nodes = _nodes(tester);
        final clearButtons = nodes.where(_isClearButton).toList();
        expect(clearButtons, hasLength(_titles.length),
            reason: 'Both production clear actions must be present before ownership is checked.');
        final groups = nodes.where((node) {
          final labels = node.getSemanticsData().label.split('\n');
          return labels.contains(title) &&
              !_titles.where((other) => other != title).any(labels.contains) &&
              clearButtons.where((button) => _isWithin(button, node)).length == 1;
        }).toList();
        expect(groups, hasLength(1),
            reason: 'CACHE_ITEM_OWNER_REQUIRED: each clear action needs one named '
                'media ancestor that does not also own another entry.\n'
                '${tester.binding.renderViews.single.owner!.semanticsOwner!.rootSemanticsNode!.toStringDeep()}');
        final button = clearButtons.singleWhere((node) => _isWithin(node, groups.single));
        expect(button.getSemanticsData().flagsCollection.isEnabled,
            semantics_ui.Tristate.isTrue);
        tester.binding.renderViews.single.owner!.semanticsOwner!.performAction(
            button.id, semantics_ui.SemanticsAction.tap);
        await tester.pumpAndSettle();
        final modal = find.byType(AppDialogShell);
        expect(modal, findsOneWidget);
        expect(find.descendant(of: modal, matching: find.text(title)), findsOneWidget,
            reason: 'The qualified semantic action must open this media item.');
        for (final other in _titles.where((value) => value != title)) {
          expect(find.descendant(of: modal, matching: find.text(other)), findsNothing);
        }
        await tester.tap(find.descendant(of: modal, matching: find.text('取消')));
        await tester.pumpAndSettle();
        expect(find.byType(AppDialogShell), findsNothing);
        expect(calls.where((call) => call != 'playback_cache_stats'), isEmpty);
        expect(tester.takeException(), isNull);
      }
    } finally {
      semantics.dispose();
    }
  });
}

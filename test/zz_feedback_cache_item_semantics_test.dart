import 'dart:ui' as semantics_ui;

import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/data_manage_page.dart';
import 'package:sourin_spike/ui/settings/playback_cache_manage_page.dart';
import 'package:sourin_spike/ui/widgets/app_dialog_shell.dart';

const _movieTitles = ['Cache film A', 'Cache film B'];
const _episodeTitles = ['Episode One', 'Episode Two'];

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

  visit(
    tester.binding.renderViews.single.owner!.semanticsOwner!.rootSemanticsNode!,
  );
  return result;
}

bool _isClearButton(SemanticsNode node) {
  final data = node.getSemanticsData();
  return !node.isMergedIntoParent &&
      data.label == '清理' &&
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
  testWidgets(
    'each movie and episode clear action in PlaybackCacheManagePage belongs to its own named semantic group',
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
          'used_bytes': 3072,
          'metadata_bytes': 4096,
          'reserved_bytes': 0,
          'pinned_blocks': 0,
          'prefetch_paused': false,
          'last_error': null,
          'entries': [
            {
              'content_key': 'a' * 64,
              'title': _movieTitles[0],
              'episode_title': _episodeTitles[0],
              'bytes': 1280,
              'blocks': 1,
              'ranges': [
                {
                  'kind': 'segment',
                  'start_bytes': 0,
                  'end_bytes_exclusive': 1280,
                  'start_ms': 0,
                  'end_ms': 5000,
                },
              ],
            },
            {
              'content_key': 'c' * 64,
              'title': _movieTitles[0],
              'episode_title': _episodeTitles[1],
              'bytes': 768,
              'blocks': 1,
              'ranges': [
                {
                  'kind': 'segment',
                  'start_bytes': 0,
                  'end_bytes_exclusive': 768,
                  'start_ms': 5000,
                  'end_ms': 10000,
                },
              ],
            },
            {
              'content_key': 'b' * 64,
              'title': _movieTitles[1],
              'episode_title': 'Single Cut',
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
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            builder: (_, child) => AppThemeHost(data: theme, child: child!),
            home: const AppScaffold(
              child: SingleChildScrollView(child: PlaybackDiskCacheSection()),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(PlaybackDiskCacheSection), findsOneWidget);
        expect(find.text('已缓存 2 部影片（3 集）'), findsOneWidget);
        expect(find.text(_movieTitles.first), findsNothing);
        expect(find.text(_movieTitles.last), findsNothing);

        await tester.tap(find.byKey(const ValueKey('playback-cache-manage')));
        await tester.pumpAndSettle();

        expect(find.byType(PlaybackCacheManagePage), findsOneWidget);
        expect(find.text(_movieTitles.first), findsOneWidget);
        expect(find.text(_movieTitles.last), findsOneWidget);
        expect(tester.takeException(), isNull);

        for (final title in _movieTitles) {
          final nodes = _nodes(tester);
          final clearButtons = nodes.where(_isClearButton).toList();
          expect(
            clearButtons,
            hasLength(_movieTitles.length),
            reason:
                'Both movie group clear actions must be present before ownership is checked.\n'
                '${tester.binding.renderViews.single.owner!.semanticsOwner!.rootSemanticsNode!.toStringDeep()}',
          );
          final groups = nodes.where((node) {
            final labels = node.getSemanticsData().label.split('\n');
            return labels.contains(title) &&
                !_movieTitles
                    .where((other) => other != title)
                    .any(labels.contains) &&
                clearButtons.where((button) => _isWithin(button, node)).length ==
                    1;
          }).toList();
          expect(
            groups,
            hasLength(1),
            reason:
                'CACHE_ITEM_OWNER_REQUIRED: each movie clear action needs one named '
                'ancestor that does not also own another movie.\n'
                '${tester.binding.renderViews.single.owner!.semanticsOwner!.rootSemanticsNode!.toStringDeep()}',
          );
          final button = clearButtons.singleWhere(
            (node) => _isWithin(node, groups.single),
          );
          expect(
            button.getSemanticsData().flagsCollection.isEnabled,
            semantics_ui.Tristate.isTrue,
          );
          tester.binding.renderViews.single.owner!.semanticsOwner!
              .performAction(button.id, semantics_ui.SemanticsAction.tap);
          await tester.pumpAndSettle();
          final modal = find.byType(AppDialogShell);
          expect(modal, findsOneWidget);
          expect(
            find.descendant(of: modal, matching: find.text('清理影片缓存')),
            findsOneWidget,
          );
          expect(
            find.descendant(of: modal, matching: find.textContaining(title)),
            findsOneWidget,
            reason: 'The qualified semantic action must open this movie group.',
          );
          for (final other in _movieTitles.where((value) => value != title)) {
            expect(
              find.descendant(of: modal, matching: find.textContaining(other)),
              findsNothing,
            );
          }
          await tester.tap(find.descendant(of: modal, matching: find.text('取消')));
          await tester.pumpAndSettle();
          expect(find.byType(AppDialogShell), findsNothing);
          expect(calls.where((call) => call != 'playback_cache_stats'), isEmpty);
          expect(tester.takeException(), isNull);
        }

        // Expand Cache film A and check episode-level semantic ownership.
        await tester.tap(find.text(_movieTitles.first));
        await tester.pumpAndSettle();
        expect(find.text(_episodeTitles.first), findsOneWidget);
        expect(find.text(_episodeTitles.last), findsOneWidget);

        for (final epTitle in _episodeTitles) {
          final nodes = _nodes(tester);
          final clearButtons = nodes.where(_isClearButton).toList();
          expect(
            clearButtons,
            hasLength(_movieTitles.length + _episodeTitles.length),
          );
          final groups = nodes.where((node) {
            final labels = node.getSemanticsData().label.split('\n');
            return labels.contains(epTitle) &&
                !_episodeTitles
                    .where((other) => other != epTitle)
                    .any(labels.contains) &&
                clearButtons.where((button) => _isWithin(button, node)).length ==
                    1;
          }).toList();
          expect(
            groups,
            hasLength(1),
            reason:
                'CACHE_EPISODE_OWNER_REQUIRED: each episode clear action needs one named '
                'ancestor that does not also own another episode.\n'
                '${tester.binding.renderViews.single.owner!.semanticsOwner!.rootSemanticsNode!.toStringDeep()}',
          );
          final button = clearButtons.singleWhere(
            (node) => _isWithin(node, groups.single),
          );
          expect(
            button.getSemanticsData().flagsCollection.isEnabled,
            semantics_ui.Tristate.isTrue,
          );
          tester.binding.renderViews.single.owner!.semanticsOwner!
              .performAction(button.id, semantics_ui.SemanticsAction.tap);
          await tester.pumpAndSettle();
          final modal = find.byType(AppDialogShell);
          expect(modal, findsOneWidget);
          expect(
            find.descendant(of: modal, matching: find.text('清理分集缓存')),
            findsOneWidget,
          );
          expect(
            find.descendant(of: modal, matching: find.textContaining(epTitle)),
            findsOneWidget,
          );
          for (final other in _episodeTitles.where((v) => v != epTitle)) {
            expect(
              find.descendant(of: modal, matching: find.textContaining(other)),
              findsNothing,
            );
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
    },
  );
}

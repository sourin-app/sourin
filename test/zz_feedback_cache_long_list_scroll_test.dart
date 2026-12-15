import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/clip_download.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/data_manage_page.dart';
import 'package:sourin_spike/ui/settings/playback_cache_manage_page.dart';

List<SemanticsNode> scrollNodes(WidgetTester tester) {
  final result = <SemanticsNode>[];
  void visit(SemanticsNode node) {
    if (!node.isMergedIntoParent &&
        node.getSemanticsData().hasAction(ui.SemanticsAction.scrollToOffset)) {
      result.add(node);
    }
    node.visitChildren((child) {
      visit(child);
      return true;
    });
  }

  visit(
    tester.binding.renderViews.single.owner!.semanticsOwner!.rootSemanticsNode!,
  );
  return result;
}

Map<String, dynamic> _buildLongStats(int count) {
  final entries = [
    for (var index = 0; index < count; index++)
      {
        'content_key': index.toRadixString(16).padLeft(64, '0'),
        'title': 'Cache film ${index + 1}',
        'episode_title': 'Owned episode',
        'bytes': (count - index) * 1024,
        'blocks': 1,
        'ranges': [
          {
            'kind': 'range',
            'start_bytes': 0,
            'end_bytes_exclusive': (count - index) * 1024,
          },
        ],
      },
  ];
  final usedBytes = entries.fold<int>(
    0,
    (sum, entry) => sum + (entry['bytes'] as int),
  );
  return {
    'enabled': true,
    'limit_bytes': PlaybackDiskCache.defaultLimitBytes,
    'used_bytes': usedBytes,
    'metadata_bytes': 4096,
    'reserved_bytes': 0,
    'pinned_blocks': 0,
    'prefetch_paused': false,
    'entries': entries,
  };
}

void main() {
  testWidgets(
    'data manage keeps summary compact and manage page scrolls long movie list to last item',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'sourin-cache-list-',
      );
      ClipDownloader.debugSetDataDir(directory.path);
      UiPrefs.debugResetForTest();
      final stats = Completer<Map<String, dynamic>>();
      final calls = <String>[];
      PlaybackDiskCache.debugTransport = (command, _) async {
        calls.add(command);
        if (command != 'playback_cache_stats') {
          throw StateError('Read-only list validation: $command');
        }
        return stats.future;
      };
      tester.view.physicalSize = const Size(900, 560);
      tester.view.devicePixelRatio = 1;
      final semantics = tester.ensureSemantics();
      addTearDown(() {
        tester.view.reset();
        PlaybackDiskCache.debugTransport = null;
        ClipDownloader.debugSetDataDir(null);
        UiPrefs.debugResetForTest();
        try {
          directory.deleteSync(recursive: true);
        } catch (_) {}
      });
      final theme = AppTheme.themeFor(Brightness.light);
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            builder: (_, child) => AppThemeHost(data: theme, child: child!),
            home: const DataManagePage(),
          ),
        );
        for (var i = 0; i < 30 && calls.isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(calls, ['playback_cache_stats']);

        stats.complete(_buildLongStats(25));
        await tester.pumpAndSettle();

        expect(find.text('已缓存 25 部影片（25 集）'), findsOneWidget);
        expect(find.text('Cache film 1'), findsNothing);
        expect(find.text('Cache film 25'), findsNothing);
        expect(find.textContaining('查看更多'), findsNothing);

        final manageButton = find.byKey(const ValueKey('playback-cache-manage'));
        await tester.ensureVisible(manageButton);
        await tester.tap(manageButton);
        await tester.pumpAndSettle();

        expect(find.byType(PlaybackCacheManagePage), findsOneWidget);
        expect(
          calls,
          ['playback_cache_stats'],
          reason:
              'Opening manage page from loaded summary should reuse initialSnapshot.',
        );
        expect(find.text('Cache film 1').hitTestable(), findsOneWidget);
        expect(find.text('Cache film 25'), findsNothing);

        final listFinder = find.descendant(
          of: find.byType(PlaybackCacheManagePage),
          matching: find.byType(ListView),
        );
        final scrollable = tester.state<ScrollableState>(
          find.descendant(of: listFinder, matching: find.byType(Scrollable)),
        );
        expect(scrollable.position.maxScrollExtent, greaterThan(0));

        final manageScrollNode = scrollNodes(tester).singleWhere(
          (node) =>
              (node.getSemanticsData().scrollExtentMax ?? 0) > 0 &&
              (node.getSemanticsData().scrollExtentMax! -
                          scrollable.position.maxScrollExtent)
                      .abs() <=
                  1,
        );
        final owner = tester.binding.renderViews.single.owner!.semanticsOwner!;
        owner.performAction(
          manageScrollNode.id,
          ui.SemanticsAction.scrollToOffset,
          Float64List.fromList([
            0,
            manageScrollNode.getSemanticsData().scrollExtentMax!,
          ]),
        );
        await tester.pumpAndSettle();

        final last = find.text('Cache film 25');
        expect(last.hitTestable(), findsOneWidget);
        expect(
          find.byKey(const ValueKey('playback-cache-search')).hitTestable(),
          findsOneWidget,
          reason: 'Pinned search header must remain visible after scrolling.',
        );
        expect(calls, ['playback_cache_stats']);
        expect(tester.takeException(), isNull);
      } finally {
        semantics.dispose();
      }
    },
  );

  testWidgets(
    'standalone PlaybackCacheManagePage updates scroll range on late stats and reaches last movie',
    (tester) async {
      UiPrefs.debugResetForTest();
      final stats = Completer<Map<String, dynamic>>();
      final calls = <String>[];
      PlaybackDiskCache.debugTransport = (command, _) async {
        calls.add(command);
        if (command != 'playback_cache_stats') {
          throw StateError('Read-only list validation: $command');
        }
        return stats.future;
      };
      tester.view.physicalSize = const Size(900, 560);
      tester.view.devicePixelRatio = 1;
      final semantics = tester.ensureSemantics();
      addTearDown(() {
        tester.view.reset();
        PlaybackDiskCache.debugTransport = null;
        UiPrefs.debugResetForTest();
      });
      final theme = AppTheme.themeFor(Brightness.light);
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            builder: (_, child) => AppThemeHost(data: theme, child: child!),
            home: const PlaybackCacheManagePage(),
          ),
        );
        await tester.pump();
        expect(calls, ['playback_cache_stats']);

        stats.complete(_buildLongStats(25));
        await tester.pumpAndSettle();

        final scrollable = tester.state<ScrollableState>(
          find.descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          ),
        );
        expect(scrollable.position.maxScrollExtent, greaterThan(0));
        final node = scrollNodes(tester).single;
        expect(
          node.getSemanticsData().scrollExtentMax,
          closeTo(scrollable.position.maxScrollExtent, 1),
          reason:
              'The exported scroll range must include asynchronously loaded movie rows.',
        );
        final owner = tester.binding.renderViews.single.owner!.semanticsOwner!;
        owner.performAction(
          node.id,
          ui.SemanticsAction.scrollToOffset,
          Float64List.fromList([0, node.getSemanticsData().scrollExtentMax!]),
        );
        await tester.pumpAndSettle();

        expect(find.text('Cache film 25').hitTestable(), findsOneWidget);
        expect(calls, ['playback_cache_stats']);
        expect(tester.takeException(), isNull);
      } finally {
        semantics.dispose();
      }
    },
  );
}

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

void main() {
  testWidgets(
    'late cache entries update the scroll range and last page is reachable',
    (tester) async {
      final directory = await tester.runAsync(
        () => Directory.systemTemp.createTemp('sourin-cache-list-'),
      );
      ClipDownloader.debugSetDataDir(directory!.path);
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
      addTearDown(() async {
        tester.view.reset();
        PlaybackDiskCache.debugTransport = null;
        ClipDownloader.debugSetDataDir(null);
        UiPrefs.debugResetForTest();
        await directory.delete(recursive: true);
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
        stats.complete({
          'enabled': true,
          'limit_bytes': PlaybackDiskCache.defaultLimitBytes,
          'used_bytes': 23 * 1024,
          'metadata_bytes': 4096,
          'reserved_bytes': 0,
          'pinned_blocks': 0,
          'prefetch_paused': false,
          'entries': [
            for (var index = 0; index < 23; index++)
              {
                'content_key': index.toRadixString(16).padLeft(64, '0'),
                'title': 'Cache film ${index + 1}',
                'episode_title': 'Owned episode',
                'bytes': 1024,
                'blocks': 1,
                'ranges': [
                  {
                    'kind': 'range',
                    'start_bytes': 0,
                    'end_bytes_exclusive': 1024,
                  },
                ],
              },
          ],
        });
        await tester.pumpAndSettle();
        final scrollable = tester.state<ScrollableState>(
          find.byType(Scrollable).first,
        );
        final node = scrollNodes(tester).single;
        expect(
          node.getSemanticsData().scrollExtentMax,
          closeTo(scrollable.position.maxScrollExtent, 1),
          reason: 'The exported range must include asynchronously loaded cache rows.',
        );
        final owner = tester.binding.renderViews.single.owner!.semanticsOwner!;
        owner.performAction(
          node.id,
          ui.SemanticsAction.scrollToOffset,
          Float64List.fromList([0, node.getSemanticsData().scrollExtentMax!]),
        );
        await tester.pumpAndSettle();
        expect(
          calls,
          ['playback_cache_stats'],
          reason: 'Scrolling past the large cache section must not discard its loaded rows.',
        );
        final more = find.text('查看更多（剩余 3 项）');
        await tester.ensureVisible(more);
        await tester.pumpAndSettle();
        expect(more.hitTestable(), findsOneWidget);
        await tester.tap(more);
        await tester.pumpAndSettle();
        final last = find.text('Cache film 23 · Owned episode');
        await tester.ensureVisible(last);
        await tester.pumpAndSettle();
        expect(last.hitTestable(), findsOneWidget);
        expect(find.text('查看更多（剩余 3 项）'), findsNothing);
        expect(calls, ['playback_cache_stats']);
        expect(tester.takeException(), isNull);
      } finally {
        semantics.dispose();
      }
    },
    skip: !Platform.isWindows,
  );
}

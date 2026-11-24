import 'dart:ui' as semantics_ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart' as mui;
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/ui/app_scaffold.dart' show AppThemeHost;
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/detail_page.dart';

void main() {
  for (final brightness in mui.Brightness.values) {
    testWidgets(
      'detail Miuix info and actions stay distinct at narrow width $brightness',
      (tester) async {
        const width = 240.0;
        final source = List.filled(12, '很长的来源名称').join();
        final theme = AppTheme.themeFor(brightness);
        var favorite = false, following = false;
        var favoriteCalls = 0,
            followCalls = 0,
            switchCalls = 0,
            downloadCalls = 0;
        final semantics = tester.ensureSemantics();
        try {
          await tester.pumpWidget(
            mui.MaterialApp(
              theme: theme,
              builder: (_, child) => AppThemeHost(data: theme, child: child!),
              home: mui.Scaffold(
                body: Center(
                  child: SizedBox(
                    width: width,
                    child: StatefulBuilder(
                      builder: (context, rebuild) =>
                          debugBuildDetailControlsForTest(
                            detail: const MediaDetail(
                              id: 'isolated-ui',
                              title: '展示作品',
                            ),
                            providerName: source,
                            episodeCount: 24,
                            sourceCount: 3,
                            isFav: favorite,
                            following: following,
                            onToggleFav: () => rebuild(() {
                              favorite = !favorite;
                              favoriteCalls++;
                            }),
                            onToggleFollow: () => rebuild(() {
                              following = !following;
                              followCalls++;
                            }),
                            onSwitchSource: () => switchCalls++,
                            onDownloadCurrent: () => downloadCalls++,
                          ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
          final provider = find.byKey(const ValueKey('detail-info-provider'));
          expect(
            find.descendant(
              of: provider,
              matching: find.byType(miuix.MiuixBadge),
            ),
            findsOneWidget,
          );
          expect(tester.getSize(provider).width, lessThanOrEqualTo(width));
          final sourceText = find.descendant(
            of: provider,
            matching: find.text(source),
          );
          expect(tester.getSize(sourceText).width, lessThanOrEqualTo(width));
          final providerSemantics = find.descendant(
            of: provider,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is Semantics && widget.properties.label == source,
            ),
          );
          expect(providerSemantics, findsOneWidget);
          final infoData = tester
              .getSemantics(providerSemantics)
              .getSemanticsData();
          expect(infoData.label, contains(source));
          expect(infoData.hasAction(semantics_ui.SemanticsAction.tap), isFalse);
          expect(infoData.flagsCollection.isButton, isFalse);
          expect(find.byType(miuix.MiuixButton), findsNWidgets(4));
          final fav = find.byKey(const ValueKey('detail-action-favorite'));
          final follow = find.byKey(const ValueKey('detail-action-follow'));
          await tester.tap(fav);
          await tester.pump();
          expect(favoriteCalls, 1);
          expect(followCalls, 0);
          expect(find.text('已收藏'), findsOneWidget);
          await tester.tap(follow);
          await tester.pump();
          expect(favoriteCalls, 1);
          expect(followCalls, 1);
          expect(find.text('追更中'), findsOneWidget);
          await tester.tap(
            find.byKey(const ValueKey('detail-action-switch-source')),
          );
          await tester.pump();
          expect(switchCalls, 1);
          await tester.tap(
            find.byKey(const ValueKey('detail-action-download')),
          );
          await tester.pumpAndSettle();
          // The download trigger still opens the existing real menu; no action is
          // executed just by opening it.
          expect(downloadCalls, 0);
          expect(find.text('下载本集'), findsOneWidget);
          await tester.tap(find.text('下载本集'));
          await tester.pumpAndSettle();
          expect(downloadCalls, 1);
          expect(tester.takeException(), isNull);
        } finally {
          semantics.dispose();
        }
      },
    );
  }
}

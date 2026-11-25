import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/overlay_motion.dart';
import 'package:sourin_spike/ui/widgets/skip_marker_dialog.dart';

void main() {
  for (final brightness in [Brightness.dark, Brightness.light]) {
    testWidgets(
      'Windows: all four skip controls are visible at 900x600 $brightness',
      (t) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        // The normal Windows title bar consumes 40 logical pixels.
        t.view.physicalSize = const Size(900, 560);
        t.view.devicePixelRatio = 1;
        final nav = GlobalKey<NavigatorState>();
        final theme = AppTheme.themeFor(brightness);
        final semantics = t.ensureSemantics();
        SourinApi.debugSkipMarkerFetcher = (_, _) async => null;
        try {
          await t.pumpWidget(
            MaterialApp(
              navigatorKey: nav,
              theme: theme,
              builder: (_, child) => AppThemeHost(data: theme, child: child!),
              home: const Scaffold(body: SizedBox.shrink()),
            ),
          );
          unawaited(
            showAppDialog<SkipMarkerResult>(
              context: nav.currentContext!,
              builder: (_) => const SkipMarkerDialog(
                provider: 'isolated-short-window',
                id: 'video',
                title: 'Windows 切线路验收',
                streamUrl: '',
                duration: Duration(seconds: 600),
              ),
            ),
          );
          await t.pump();
          await t.pump(const Duration(milliseconds: 400));
          final viewport = t.getRect(find.byType(SingleChildScrollView));
          for (final label in ['片头开始', '片头结束', '片尾开始', '片尾结束']) {
            final labelRect = t.getRect(find.text(label));
            expect(
              labelRect.top,
              greaterThanOrEqualTo(viewport.top),
              reason: '$label is above the viewport',
            );
            expect(
              labelRect.bottom,
              lessThanOrEqualTo(viewport.bottom),
              reason: '$label is clipped below the viewport',
            );
            expect(
              find.bySemanticsLabel('预览「$label」这一帧').hitTestable(),
              findsOneWidget,
              reason: '$label preview must be reachable in the initial view',
            );
            final paragraph = t.renderObject<RenderParagraph>(
              find.descendant(
                of: find.text(label),
                matching: find.byType(RichText),
              ),
            );
            expect(paragraph.didExceedMaxLines, isFalse);
          }
          expect(find.text('确认设置').hitTestable(), findsOneWidget);
          expect(t.takeException(), isNull);
        } finally {
          await t.pumpWidget(const SizedBox.shrink());
          semantics.dispose();
          SourinApi.debugSkipMarkerFetcher = null;
          debugDefaultTargetPlatformOverride = null;
          t.view.reset();
        }
      },
    );
  }
}

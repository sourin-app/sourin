import 'dart:ui' as raster;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart' as mui;
import 'package:sourin_spike/ui/app_scaffold.dart' show AppThemeHost;
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/core/models.dart' show StreamCandidate;
import 'package:sourin_spike/ui/player/player_bottom_bar.dart';
import 'package:sourin_spike/ui/player/player_popover.dart';

void main() {
  testWidgets(
    'actual Miuix progress thumb paints beyond thin track without clipping',
    (tester) async {
      final boundary = GlobalKey();
      final theme = AppTheme.themeFor(mui.Brightness.dark);
      final seeks = <Duration>[];
      await tester.pumpWidget(
        mui.MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: mui.Scaffold(
            body: Center(
              child: RepaintBoundary(
                key: boundary,
                child: ColoredBox(
                  color: const Color(0xFF000000),
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: SizedBox(
                      width: 400,
                      child: PlayerProgressSlider(
                        position: const Duration(seconds: 50),
                        duration: const Duration(seconds: 100),
                        onSeek: seeks.add,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(miuix.MiuixSlider), findsOneWidget);
      expect(tester.getSize(find.byType(PlayerProgressSlider)).height, 40);
      final painter = find.descendant(
        of: find.byType(miuix.MiuixSlider),
        matching: find.byType(CustomPaint),
      );
      expect(
        tester.getSize(painter).height,
        4,
        reason: 'keep thin track and original axis geometry',
      );
      final paintedHeight = await tester.runAsync(() async {
        final box =
            boundary.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        final image = await box.toImage(pixelRatio: 4);
        final bytes = (await image.toByteData(
          format: raster.ImageByteFormat.rawRgba,
        ))!;
        var minY = image.height, maxY = -1, whitePixels = 0;
        for (var y = 0; y < image.height; y++) {
          for (var x = 0; x < image.width; x++) {
            final i = (y * image.width + x) * 4;
            if (bytes.getUint8(i) > 230 &&
                bytes.getUint8(i + 1) > 230 &&
                bytes.getUint8(i + 2) > 230 &&
                bytes.getUint8(i + 3) > 230) {
              whitePixels++;
              if (y < minY) minY = y;
              if (y > maxY) maxY = y;
            }
          }
        }
        image.dispose();
        expect(
          whitePixels,
          greaterThan(300),
          reason: 'visible real white knob, not a data-only radius',
        );
        return (maxY - minY + 1) / 4;
      });
      expect(
        paintedHeight,
        greaterThanOrEqualTo(10),
        reason: '6px radius must not be clipped into 4px track',
      );
      expect(seeks, isEmpty);
      // The upper part of the enlarged hit box still reaches the real slider.
      final rect = tester.getRect(find.byType(PlayerProgressSlider));
      await tester.tapAt(Offset(rect.left + rect.width * .75, rect.top + 1));
      await tester.pumpAndSettle();
      expect(seeks, hasLength(1));
      expect(seeks.single.inSeconds, closeTo(75, 1));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'real bottom-bar row paints endpoint thumb into its own time-gap padding',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(900, 180);
      addTearDown(tester.view.reset);
      final boundary = GlobalKey();
      final position = ValueNotifier<Duration>(Duration.zero);
      final seeks = <Duration>[];
      final controller = PopoverController();
      addTearDown(position.dispose);
      addTearDown(controller.dispose);
      final theme = AppTheme.themeFor(mui.Brightness.dark);
      final bar = PlayerBottomBar(
        controller: controller,
        playing: true,
        positionListenable: position,
        duration: const Duration(minutes: 2),
        isLive: false,
        rate: 1,
        volume: 50,
        muted: false,
        fullscreen: false,
        onTogglePlay: () {},
        onSeek: seeks.add,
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
        streams: const <StreamCandidate>[],
      );
      await tester.pumpWidget(
        mui.MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: mui.Scaffold(
            body: RepaintBoundary(
              key: boundary,
              child: Stack(children: [bar]),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final slider = find.byType(PlayerProgressSlider);
      expect(slider, findsOneWidget);
      final boundaryRect = tester.getRect(find.byKey(boundary));
      final boundaryBox =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;

      for (final fraction in <double>[0, 1]) {
        position.value = fraction == 0
            ? Duration.zero
            : const Duration(minutes: 2);
        await tester.pumpAndSettle();
        final rect = tester.getRect(slider);
        final gap = fraction == 0
            ? Rect.fromLTRB(
                rect.left - 3.5,
                rect.center.dy - 4,
                rect.left - .5,
                rect.center.dy + 4,
              )
            : Rect.fromLTRB(
                rect.right + .5,
                rect.center.dy - 4,
                rect.right + 3.5,
                rect.center.dy + 4,
              );
        final whiteOutsideTrack = await tester.runAsync(() async {
          final image = await boundaryBox.toImage(pixelRatio: 4);
          final bytes = (await image.toByteData(
            format: raster.ImageByteFormat.rawRgba,
          ))!;
          var count = 0;
          final x0 = ((gap.left - boundaryRect.left) * 4).floor();
          final x1 = ((gap.right - boundaryRect.left) * 4).ceil();
          final y0 = ((gap.top - boundaryRect.top) * 4).floor();
          final y1 = ((gap.bottom - boundaryRect.top) * 4).ceil();
          for (var y = y0; y < y1; y++) {
            for (var x = x0; x < x1; x++) {
              final i = (y * image.width + x) * 4;
              if (bytes.getUint8(i) > 220 &&
                  bytes.getUint8(i + 1) > 220 &&
                  bytes.getUint8(i + 2) > 220 &&
                  bytes.getUint8(i + 3) > 220) {
                count++;
              }
            }
          }
          image.dispose();
          return count;
        });
        expect(
          whiteOutsideTrack,
          greaterThan(30),
          reason: 'the real endpoint thumb must overpaint the thin track into its parent gap',
        );
      }
      expect(
        seeks,
        isEmpty,
        reason: 'external playback position does not commit a seek',
      );
      expect(tester.takeException(), isNull);
    },
  );
}

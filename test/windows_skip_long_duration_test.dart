import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/overlay_motion.dart';
import 'package:sourin_spike/ui/widgets/skip_marker_dialog.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as controls;

Future<GlobalKey<NavigatorState>> host(
  WidgetTester t,
  Brightness brightness,
) async {
  final nav = GlobalKey<NavigatorState>();
  final theme = AppTheme.themeFor(brightness);
  await t.pumpWidget(
    MaterialApp(
      navigatorKey: nav,
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: const Scaffold(body: SizedBox.shrink()),
    ),
  );
  return nav;
}

void main() {
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);
  tearDown(() {
    SourinApi.debugSkipMarkerFetcher = null;
    debugDefaultTargetPlatformOverride = null;
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets('Windows long skip ranges stay readable at 900x600 $brightness', (
      t,
    ) async {
      t.view.physicalSize = const Size(900, 560);
      t.view.devicePixelRatio = 1;
      SourinApi.debugSkipMarkerFetcher = (_, _) async => const SkipMarker(
        key: 'owned:long',
        provider: 'owned',
        nativeId: 'long',
        introStart: 3601,
        introEnd: 3670,
        outroStart: 14430,
        outroEnd: 14490,
      );
      try {
        final nav = await host(t, brightness);
        unawaited(
          showAppDialog<SkipMarkerResult>(
            context: nav.currentContext!,
            builder: (_) => const SkipMarkerDialog(
              provider: 'owned',
              id: 'long',
              title: '五小时节目',
              streamUrl: '',
              duration: Duration(hours: 5),
            ),
          ),
        );
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        final ranges = find.byWidgetPredicate(
          (w) =>
              w is Text &&
              RegExp(r'^(≤ |≥ |\d{2}:\d{2}:\d{2}-)').hasMatch(w.data ?? ''),
        );
        expect(ranges, findsNWidgets(4));
        for (var i = 0; i < 4; i++) {
          await t.ensureVisible(ranges.at(i));
          await t.pump();
          final paragraph = t.renderObject<RenderParagraph>(
            find.descendant(of: ranges.at(i), matching: find.byType(RichText)),
          );
          expect(
            paragraph.didExceedMaxLines,
            isFalse,
            reason:
                'The full editable range must be readable: ${t.widget<Text>(ranges.at(i)).data}',
          );
        }
        expect(find.text('确认设置').hitTestable(), findsOneWidget);
        for (final value in ['01:00:01', '01:01:10', '04:00:30', '04:01:30']) {
          final paragraph = t.renderObject<RenderParagraph>(
            find.descendant(
              of: find.text(value),
              matching: find.byType(RichText),
            ),
          );
          expect(
            paragraph.didExceedMaxLines,
            isFalse,
            reason:
                '$value: available=${paragraph.size.width}, '
                'needed=${paragraph.getMaxIntrinsicWidth(double.infinity)}, '
                'style=${paragraph.text.style}',
          );
        }
        expect(t.takeException(), isNull);
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
        t.view.reset();
      }
    });

    testWidgets(
      'Windows Tab reaches auto skip and Space changes its draft $brightness',
      (t) async {
        t.view.physicalSize = const Size(900, 560);
        t.view.devicePixelRatio = 1;
        SourinApi.debugSkipMarkerFetcher = (_, _) async => null;
        final semantics = t.ensureSemantics();
        try {
          final nav = await host(t, brightness);
          void open() {
            unawaited(
              showAppDialog<SkipMarkerResult>(
                context: nav.currentContext!,
                builder: (_) => const SkipMarkerDialog(
                  provider: 'owned',
                  id: 'keyboard',
                  title: '键盘设置',
                  streamUrl: '',
                  duration: Duration(hours: 5),
                ),
              ),
            );
          }

          open();
          await t.pump();
          await t.pump(const Duration(milliseconds: 400));
          final toggle = find.byType(controls.SwitchListTile);
          final initialValue = t.widget<controls.SwitchListTile>(toggle).value;
          var reached = false;
          for (var i = 0; i < 45; i++) {
            await t.sendKeyEvent(LogicalKeyboardKey.tab);
            await t.pump(const Duration(milliseconds: 100));
            if (FocusManager.instance.primaryFocus?.context
                    ?.findAncestorWidgetOfExactType<
                      controls.SwitchListTile
                    >() !=
                null) {
              reached = true;
              break;
            }
          }
          expect(
            reached,
            isTrue,
            reason: 'Tab must reach the switch without a pointer',
          );
          expect(toggle.hitTestable(), findsOneWidget);
          await t.sendKeyEvent(LogicalKeyboardKey.space);
          await t.pump(const Duration(milliseconds: 100));
          expect(
            t.widget<controls.SwitchListTile>(toggle).value,
            !initialValue,
          );
          await t.sendKeyEvent(LogicalKeyboardKey.escape);
          await t.pumpAndSettle();
          expect(toggle, findsNothing);
          open();
          await t.pump();
          await t.pump(const Duration(milliseconds: 400));
          expect(t.widget<controls.SwitchListTile>(toggle).value, initialValue);
          expect(t.takeException(), isNull);
        } finally {
          await t.pumpWidget(const SizedBox.shrink());
          semantics.dispose();
          debugDefaultTargetPlatformOverride = null;
          t.view.reset();
        }
      },
    );

    testWidgets(
      'Windows long time accepts submit and cancels Escape $brightness',
      (t) async {
        t.view.physicalSize = const Size(600, 560);
        t.view.devicePixelRatio = 1;
        final results = <(int?,)?>[];
        try {
          final nav = await host(t, brightness);
          void open() {
            unawaited(
              showAppDialog<(int?,)>(
                context: nav.currentContext!,
                builder: (_) => const SkipTimeInputDialog(
                  title: '片尾结束',
                  initialValue: 14490,
                  minSeconds: 14431,
                  maxSeconds: 18000,
                ),
              ).then(results.add),
            );
          }

          open();
          await t.pumpAndSettle();
          expect(
            t.widget<EditableText>(find.byType(EditableText)).controller.text,
            '04:01:30',
          );
          await t.enterText(find.byType(EditableText), '04:02:03');
          // The engine translates Enter into this text-input action.
          await t.testTextInput.receiveAction(TextInputAction.done);
          await t.pumpAndSettle();
          expect(results, [(14523,)]);
          open();
          await t.pumpAndSettle();
          await t.enterText(find.byType(EditableText), '05:00:01');
          await t.testTextInput.receiveAction(TextInputAction.done);
          await t.pumpAndSettle();
          expect(results, hasLength(1));
          expect(find.text('时间应介于 04:00:31 与 05:00:00'), findsOneWidget);
          await t.sendKeyEvent(LogicalKeyboardKey.escape);
          await t.pumpAndSettle();
          expect(results, [(14523,), null]);
          expect(t.takeException(), isNull);
        } finally {
          await t.pumpWidget(const SizedBox.shrink());
          debugDefaultTargetPlatformOverride = null;
          t.view.reset();
        }
      },
    );
  }
}

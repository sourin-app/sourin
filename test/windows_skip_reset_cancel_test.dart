import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/skip_marker_dialog.dart';
import 'package:sourin_spike/ui/widgets/overlay_motion.dart';

void main() {
  for (final close in [false, true]) {
    testWidgets(
      'Windows: Reset then ${close ? 'Close' : 'Cancel'} keeps the saved markers',
      (t) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        t.view.physicalSize = const Size(1280, 800);
        t.view.devicePixelRatio = 1;
        final nav = GlobalKey<NavigatorState>();
        final semantics = t.ensureSemantics();
        final theme = AppTheme.themeFor(Brightness.light);
        var clears = 0;
        var writes = 0;
        SourinApi.debugSkipMarkerFetcher = (_, _) async => const SkipMarker(
          key: 'p:n',
          provider: 'p',
          nativeId: 'n',
          introStart: 10,
          introEnd: 50,
          outroStart: 500,
          outroEnd: 550,
        );
        SourinApi.debugSkipMarkerClearer = () async {
          clears++;
        };
        SourinApi.debugSkipMarkerWriter =
            ({
              String? title,
              int? introStart,
              int? introEnd,
              int? outroStart,
              int? outroEnd,
              bool? autoSkip,
              List<({int startSec, int endSec})>? midrolls,
            }) async {
              writes++;
            };
        try {
          await t.pumpWidget(
            MaterialApp(
              navigatorKey: nav,
              theme: theme,
              builder: (_, c) => AppThemeHost(data: theme, child: c!),
              home: const Scaffold(body: SizedBox.shrink()),
            ),
          );
          unawaited(
            showAppDialog<SkipMarkerResult>(
              context: nav.currentContext!,
              builder: (_) => const SkipMarkerDialog(
                provider: 'p',
                id: 'n',
                title: 'T',
                streamUrl: 'file:///nonexistent.mp4',
                duration: Duration(seconds: 600),
              ),
            ),
          );
          await t.pump();
          await t.pump(const Duration(milliseconds: 400));
          expect(find.text('00:10'), findsOneWidget);
          await t.tap(find.text('重置'));
          await t.pump();
          await t.pump(const Duration(milliseconds: 100));
          expect(find.textContaining('片头未设'), findsWidgets);
          await t.tap(close ? find.bySemanticsLabel('关闭') : find.text('取消'));
          await t.pump();
          await t.pump(const Duration(milliseconds: 400));
          expect(
            clears,
            0,
            reason: 'Reset is a draft until Confirm, so Cancel must not delete saved settings.',
          );
          expect(writes, 0);
          expect(find.text('确认设置'), findsNothing);
        } finally {
          await t.pumpWidget(const SizedBox.shrink());
          semantics.dispose();
          SourinApi.debugSkipMarkerFetcher = null;
          SourinApi.debugSkipMarkerClearer = null;
          SourinApi.debugSkipMarkerWriter = null;
          debugDefaultTargetPlatformOverride = null;
          t.view.reset();
        }
      },
    );
  }

  testWidgets(
    'Windows: Reset commits one full snapshot only on Confirm and allows retry',
    (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      t.view.physicalSize = const Size(1280, 800);
      t.view.devicePixelRatio = 1;
      final nav = GlobalKey<NavigatorState>();
      final theme = AppTheme.themeFor(Brightness.light);
      final writes = <Map<String, dynamic>>[];
      final commands = <String>[];
      SourinCore.debugCallAsyncTransport = (command, args) async {
        commands.add(command);
        if (command == 'get_skip_marker') {
          return {
            'key': 'p:n',
            'provider': 'p',
            'native_id': 'n',
            'intro_start': 10,
            'intro_end': 50,
            'outro_start': 500,
            'outro_end': 550,
            'auto_skip': true,
          };
        }
        if (command == 'set_skip_marker') {
          writes.add(Map<String, dynamic>.from(args!));
          if (writes.length == 1) throw Exception('snapshot rejected');
          return null;
        }
        throw StateError('Unexpected command $command');
      };
      try {
        await t.pumpWidget(
          MaterialApp(
            navigatorKey: nav,
            theme: theme,
            builder: (_, c) => AppThemeHost(data: theme, child: c!),
            home: const Scaffold(body: SizedBox.shrink()),
          ),
        );
        unawaited(
          showAppDialog<SkipMarkerResult>(
            context: nav.currentContext!,
            builder: (_) => const SkipMarkerDialog(
              provider: 'p',
              id: 'n',
              title: 'T',
              streamUrl: 'file:///nonexistent.mp4',
              duration: Duration(seconds: 600),
            ),
          ),
        );
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        await t.tap(find.text('重置'));
        await t.pump();
        expect(writes, isEmpty);
        expect(commands, ['get_skip_marker']);
        await t.tap(find.text('确认设置'));
        await t.pump();
        await t.pump(const Duration(milliseconds: 100));
        expect(writes, hasLength(1));
        expect(writes.single['replace'], true);
        expect(
          writes.single.keys.toSet().intersection({
            'intro_start',
            'intro_end',
            'outro_start',
            'outro_end',
          }),
          isEmpty,
        );
        expect(commands.contains('clear_skip_marker'), false);
        expect(find.text('确认设置'), findsOneWidget);
        expect(find.textContaining('片头未设'), findsWidgets);
        await t.tap(find.text('确认设置'));
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        expect(writes, hasLength(2));
        expect(writes[0], writes[1]);
        expect(find.text('确认设置'), findsNothing);
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        SourinCore.debugCallAsyncTransport = null;
        debugDefaultTargetPlatformOverride = null;
        t.view.reset();
      }
    },
  );
}

import 'dart:ui' as ui;
import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/skip_marker_dialog.dart';
import 'package:sourin_spike/ui/widgets/overlay_motion.dart';

Widget _host(Widget child) {
  final theme = AppTheme.themeFor(Brightness.light);
  return MaterialApp(
    theme: theme,
    builder: (_, body) => AppThemeHost(data: theme, child: body!),
    home: Scaffold(body: child),
  );
}

void main() {
  testWidgets('Windows: invalid Apply returns focus to the time editor', (
    t,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final semantics = t.ensureSemantics();
    final nav = GlobalKey<NavigatorState>();
    final theme = AppTheme.themeFor(Brightness.light);
    (int?,)? selected = (999,);
    try {
      await t.pumpWidget(
        MaterialApp(
          navigatorKey: nav,
          theme: theme,
          builder: (_, body) => AppThemeHost(data: theme, child: body!),
          home: const Scaffold(body: SizedBox.shrink()),
        ),
      );
      unawaited(
        showAppDialog<(int?,)>(
          context: nav.currentContext!,
          builder: (_) => const SkipTimeInputDialog(
            title: '片头开始',
            minSeconds: 0,
            maxSeconds: 600,
          ),
        ).then((value) => selected = value),
      );
      await t.pumpAndSettle();
      await t.enterText(find.byType(EditableText), '1:60');
      // Desktop pointer activation takes focus away before running Apply.
      await t.tap(find.text('应用'), kind: PointerDeviceKind.mouse);
      await t.pumpAndSettle();
      expect(find.text('分、秒应介于 00 到 59'), findsOneWidget);
      expect(selected, (999,));
      final editable = t.widget<EditableText>(find.byType(EditableText));
      expect(
        editable.focusNode.hasFocus,
        isTrue,
        reason: 'An invalid Apply must return focus so the user can correct the field.',
      );
      await t.enterText(find.byType(EditableText), '00:10');
      await t.tap(find.text('应用'), kind: PointerDeviceKind.mouse);
      await t.pumpAndSettle();
      expect(selected, (10,));
    } finally {
      await t.pumpWidget(const SizedBox.shrink());
      semantics.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('Windows: invalid time can be corrected after original Apply', (
    t,
  ) async {
    final semantics = t.ensureSemantics();
    final nav = GlobalKey<NavigatorState>();
    (int?,)? selected = (999,);
    final theme = AppTheme.themeFor(Brightness.light);
    try {
      await t.pumpWidget(
        MaterialApp(
          navigatorKey: nav,
          theme: theme,
          builder: (_, body) => AppThemeHost(data: theme, child: body!),
          home: const Scaffold(body: SizedBox.shrink()),
        ),
      );
      unawaited(
        showAppDialog<(int?,)>(
          context: nav.currentContext!,
          builder: (_) => const SkipTimeInputDialog(
            title: '片头开始',
            minSeconds: 0,
            maxSeconds: 600,
          ),
        ).then((value) => selected = value),
      );
      await t.pumpAndSettle();
      SemanticsNode editor() {
        final nodes = <SemanticsNode>[];
        bool visit(SemanticsNode node) {
          if (!node.isMergedIntoParent) nodes.add(node);
          node.visitChildren(visit);
          return true;
        }

        visit(
          t
              .binding
              .renderViews
              .single
              .owner!
              .semanticsOwner!
              .rootSemanticsNode!,
        );
        return nodes.singleWhere(
          (n) => n.getSemanticsData().flagsCollection.isTextField,
        );
      }

      void setText(String value) {
        final node = editor();
        expect(
          node.getSemanticsData().hasAction(ui.SemanticsAction.setText),
          isTrue,
        );
        node.owner!.performAction(node.id, ui.SemanticsAction.setText, value);
      }

      setText('1:60');
      await t.pump();
      final apply = t.getSemantics(find.bySemanticsLabel('应用'));
      apply.owner!.performAction(apply.id, ui.SemanticsAction.tap);
      await t.pumpAndSettle();
      expect(find.text('分、秒应介于 00 到 59'), findsOneWidget);
      expect(selected, (999,));
      setText('00:10');
      await t.pump();
      expect(
        t.widget<EditableText>(find.byType(EditableText)).controller.text,
        '00:10',
      );
      final retry = t.getSemantics(find.bySemanticsLabel('应用'));
      retry.owner!.performAction(retry.id, ui.SemanticsAction.tap);
      await t.pumpAndSettle();
      expect(selected, (10,));
    } finally {
      await t.pumpWidget(const SizedBox.shrink());
      semantics.dispose();
    }
  });

  testWidgets(
    'Windows: typed skip time has a named editable native semantics node',
    (t) async {
      final semantics = t.ensureSemantics();
      try {
        await t.pumpWidget(
          _host(
            const SkipTimeInputDialog(
              title: '片头开始',
              minSeconds: 0,
              maxSeconds: 600,
            ),
          ),
        );
        await t.pump();
        // A directly mounted shell has no pushed route to assign modal focus.
        // Focus its real editor before checking Flutter's focused-only setText.
        await t.showKeyboard(find.byType(EditableText));
        await t.pump();
        final nodes = <SemanticsNode>[];
        bool visit(SemanticsNode node) {
          if (!node.isMergedIntoParent) nodes.add(node);
          node.visitChildren(visit);
          return true;
        }

        visit(
          t
              .binding
              .renderViews
              .single
              .owner!
              .semanticsOwner!
              .rootSemanticsNode!,
        );
        final input = nodes.singleWhere(
          (n) => n.getSemanticsData().flagsCollection.isTextField,
        );
        final data = input.getSemanticsData();
        expect(data.label, '时间');
        expect(data.flagsCollection.isTextField, isTrue);
        expect(data.hasAction(ui.SemanticsAction.setText), isTrue);
        input.owner!.performAction(
          input.id,
          ui.SemanticsAction.setText,
          '00:10',
        );
        await t.pump();
        expect(
          t.widget<EditableText>(find.byType(EditableText)).controller.text,
          '00:10',
        );
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        semantics.dispose();
      }
    },
  );

  testWidgets(
    'Windows: all four original edge preview labels fit on one line',
    (t) async {
      SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
      await t.binding.setSurfaceSize(const Size(1280, 800));
      final semantics = t.ensureSemantics();
      try {
        await t.pumpWidget(
          _host(
            const SkipMarkerDialog(
              provider: 'owned-skip-label',
              id: 'video',
              title: '隔离片头片尾',
              streamUrl: '',
              duration: Duration(seconds: 600),
            ),
          ),
        );
        for (var i = 0; i < 4; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        final previews = find.text('预览');
        expect(previews, findsNWidgets(4));
        for (final label in ['片头开始', '片头结束', '片尾开始', '片尾结束']) {
          expect(find.bySemanticsLabel('预览「$label」这一帧'), findsOneWidget);
        }
        for (var i = 0; i < 4; i++) {
          final paragraph = t.renderObject<RenderParagraph>(
            find.descendant(
              of: previews.at(i),
              matching: find.byType(RichText),
            ),
          );
          final boxes = paragraph.getBoxesForSelection(
            const TextSelection(baseOffset: 0, extentOffset: 2),
          );
          expect(
            boxes,
            hasLength(1),
            reason: 'Each original edge action needs a horizontal label.',
          );
          expect(paragraph.didExceedMaxLines, isFalse);
          expect(paragraph.size.height, lessThanOrEqualTo(32));
        }
        expect(t.takeException(), isNull);
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        semantics.dispose();
        SourinApi.debugSkipMarkerFetcher = null;
        await t.binding.setSurfaceSize(null);
      }
    },
  );
}

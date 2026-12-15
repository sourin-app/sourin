import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/follow_page.dart';
import 'package:sourin_spike/ui/tokens.dart';
import 'package:sourin_spike/ui/widgets/compact_shelf_card.dart';
import 'package:sourin_spike/ui/widgets/poster_card.dart';

import 'support/follow_fixture.dart';

Widget _host(Widget child, {Brightness brightness = Brightness.light}) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    builder: (_, body) => AppThemeHost(data: theme, child: body!),
    home: Scaffold(body: Center(child: child)),
  );
}

void main() {
  testWidgets(
    'PosterCard hover uses rounded cover glow without rectangular MiuixPressable overlay',
    (tester) async {
      var taps = 0;
      await tester.pumpWidget(
        _host(
          PosterCard(
            title: '悬停卡片测试标题',
            subtitle: '第 1 集',
            onTap: () => taps++,
          ),
        ),
      );
      await tester.pump();

      expect(
        find.descendant(
          of: find.byType(PosterCard),
          matching: find.byType(miuix.MiuixPressable),
        ),
        findsNothing,
      );

      final pointer = TestPointer(1, PointerDeviceKind.mouse);
      final center = tester.getCenter(find.byType(PosterCard));
      await tester.sendEventToBinding(pointer.addPointer(location: center));
      await tester.sendEventToBinding(pointer.hover(center));
      await tester.pumpAndSettle();

      final glow = find.byKey(const ValueKey<String>('poster-hover-glow'));
      expect(glow, findsOneWidget);
      expect(tester.widget<AnimatedOpacity>(glow).opacity, 1.0);

      final glowBox = tester.widget<DecoratedBox>(
        find.descendant(of: glow, matching: find.byType(DecoratedBox)),
      );
      expect((glowBox.decoration as BoxDecoration).borderRadius, Radii.rMd);

      await tester.tap(find.byType(PosterCard));
      await tester.pump();
      expect(taps, 1);

      Focus.of(tester.element(find.text('悬停卡片测试标题'))).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(taps, 2);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'FollowPage continue card does not clip bottom caption text with rounded corners',
    (tester) async {
      final previousTransport = SourinCore.debugCallAsyncTransport;
      SourinCore.debugCallAsyncTransport = followFixtureTransport;
      addTearDown(() => SourinCore.debugCallAsyncTransport = previousTransport);

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      final opened = <String>[];
      await tester.pumpWidget(
        _host(
          FollowPage(
            initialTab: 'continue',
            onOpenDetail: (provider, id) => opened.add('$provider:$id'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final titleFinder = find.text(followProgressFixture.title);
      expect(titleFinder, findsOneWidget);

      final cardFinder = find
          .ancestor(of: titleFinder, matching: find.byType(miuix.MiuixCard))
          .first;
      final card = tester.widget<miuix.MiuixCard>(cardFinder);
      expect(card.cornerRadius, 0);
      expect(card.colors?.color, Colors.transparent);

      // No ClipRRect ancestor may wrap the caption text inside the card.
      final clippingAncestors = find.ancestor(
        of: titleFinder,
        matching: find.byType(ClipRRect),
      );
      expect(clippingAncestors, findsNothing);

      // No MiuixPressable rectangular hover overlay inside the continue card.
      expect(
        find.descendant(
          of: cardFinder,
          matching: find.byType(miuix.MiuixPressable),
        ),
        findsNothing,
      );

      await tester.tap(titleFinder);
      await tester.pump();
      expect(opened, ['fixture:continue']);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'CompactShelfCard uses tighter corner radius so captions stay clear of rounded corners',
    (tester) async {
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (context) => SizedBox(
              width: CompactShelfCard.width,
              height: CompactShelfCard.heightOf(context),
              child: CompactShelfCard(
                title: '紧凑卡片标题测试',
                subtitle: '更新至 12 集',
                onTap: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final card = tester.widget<miuix.MiuixCard>(find.byType(miuix.MiuixCard));
      expect(card.cornerRadius, Radii.sm);
      expect(tester.takeException(), isNull);
    },
  );
}

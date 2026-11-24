import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' as mui;
import 'package:sourin_spike/ui/app_scaffold.dart' show AppThemeHost;
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/player/player_popover.dart';

const _panelKey = ValueKey('feedback-panel');
const _controlKey = ValueKey('feedback-panel-control');
const _anchorKey = ValueKey('feedback-anchor');

Future<void> _mount(
  WidgetTester tester,
  PopoverController c,
  FocusNode control,
) async {
  final theme = AppTheme.themeFor(mui.Brightness.dark);
  await tester.pumpWidget(
    mui.MaterialApp(
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: mui.Scaffold(
        body: ListenableBuilder(
          listenable: c,
          builder: (_, __) => Stack(
            children: [
              Positioned(
                left: 240,
                top: 360,
                child: PopoverAnchorButton(
                  controller: c,
                  id: 'test',
                  child: const SizedBox(
                    key: _anchorKey,
                    width: 100,
                    height: 40,
                  ),
                ),
              ),
              if (c.openId != null)
                Positioned(
                  left: 200,
                  top: 100,
                  child: PopoverKeepAlive(
                    key: _panelKey,
                    controller: c,
                    child: SizedBox(
                      width: 220,
                      height: 180,
                      child: Center(
                        child: Focus(
                          focusNode: control,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: control.requestFocus,
                            child: const SizedBox(
                              key: _controlKey,
                              width: 100,
                              height: 48,
                              child: Center(child: Text('Control')),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    ),
  );
  expect(tester.takeException(), isNull);
}

void main() {
  testWidgets('mouse residual button focus does not pin an exited panel', (
    tester,
  ) async {
    final c = PopoverController()..toggleOpen('test');
    final focus = FocusNode();
    addTearDown(c.dispose);
    addTearDown(focus.dispose);
    await _mount(tester, c, focus);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(find.byKey(_controlKey)));
    addTearDown(mouse.removePointer);
    await mouse.down(tester.getCenter(find.byKey(_controlKey)));
    await mouse.up();
    await tester.pump();
    expect(
      focus.hasFocus,
      isTrue,
      reason: 'real pointer click leaves control focus',
    );
    await mouse.moveTo(const Offset(5, 5));
    await tester.pump();
    await tester.pump(
      PopoverController.closeDelay + const Duration(milliseconds: 1),
    );
    expect(
      c.openId,
      isNull,
      reason: 'mouse-only focus must not defeat pointer exit',
    );
  });

  testWidgets(
    'real keyboard intent pins focused panel and Escape still closes',
    (tester) async {
      final c = PopoverController()..toggleOpen('test');
      final focus = FocusNode();
      addTearDown(c.dispose);
      addTearDown(focus.dispose);
      await _mount(tester, c, focus);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(
        location: tester.getCenter(find.byKey(_controlKey)),
      );
      addTearDown(mouse.removePointer);
      await mouse.down(tester.getCenter(find.byKey(_controlKey)));
      await mouse.up();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await mouse.moveTo(const Offset(5, 5));
      await tester.pump();
      await tester.pump(
        PopoverController.closeDelay + const Duration(milliseconds: 1),
      );
      expect(c.openId, 'test');
      expect(focus.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(c.openId, isNull);
    },
  );

  testWidgets('active pointer keeps adjustment open outside until release', (
    tester,
  ) async {
    final c = PopoverController()..toggleOpen('test');
    final focus = FocusNode();
    addTearDown(c.dispose);
    addTearDown(focus.dispose);
    await _mount(tester, c, focus);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(find.byKey(_controlKey)));
    addTearDown(mouse.removePointer);
    await mouse.down(tester.getCenter(find.byKey(_controlKey)));
    await mouse.moveTo(const Offset(5, 5));
    await tester.pump();
    await tester.pump(
      PopoverController.closeDelay + const Duration(milliseconds: 1),
    );
    expect(c.openId, 'test', reason: 'capture/drag protects live adjustment');
    await mouse.up();
    await tester.pump();
    await tester.pump(
      PopoverController.closeDelay + const Duration(milliseconds: 1),
    );
    expect(c.openId, isNull);
  });

  testWidgets('touch release does not start mouse hover dismissal', (
    tester,
  ) async {
    final c = PopoverController()..toggleOpen('test');
    final focus = FocusNode();
    addTearDown(c.dispose);
    addTearDown(focus.dispose);
    await _mount(tester, c, focus);
    final touch = await tester.createGesture(kind: PointerDeviceKind.touch);
    await touch.addPointer(location: tester.getCenter(find.byKey(_controlKey)));
    addTearDown(touch.removePointer);
    await touch.down(tester.getCenter(find.byKey(_controlKey)));
    await touch.up();
    await tester.pump();
    await tester.pump(
      PopoverController.closeDelay + const Duration(milliseconds: 1),
    );
    expect(c.openId, 'test', reason: 'touch has no hover-exit event');
  });

  testWidgets(
    'anchor and surface share one hover lifetime without extra geometry',
    (tester) async {
      final c = PopoverController()..toggleOpen('test');
      final focus = FocusNode();
      addTearDown(c.dispose);
      addTearDown(focus.dispose);
      await _mount(tester, c, focus);
      expect(tester.getSize(find.byKey(_panelKey)), const Size(220, 180));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(find.byKey(_panelKey)));
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.byKey(_anchorKey)));
      await tester.pump();
      await tester.pump(
        PopoverController.closeDelay + const Duration(milliseconds: 1),
      );
      expect(
        c.openId,
        'test',
        reason: 'surface exit cannot close a hovered anchor',
      );
      await mouse.moveTo(const Offset(5, 5));
      await tester.pump();
      await tester.pump(
        PopoverController.closeDelay + const Duration(milliseconds: 1),
      );
      expect(c.openId, isNull);
    },
  );
}

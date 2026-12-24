import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/keyboard_diagnostics.dart';

void main() {
  testWidgets(
    'diagnostics observe control keys without consuming or logging text',
    (tester) async {
      final lines = <String>[];
      final diagnostics = KeyboardDiagnostics(write: lines.add)..start();
      addTearDown(diagnostics.stop);
      var escapes = 0;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.escape): () => escapes++,
            },
            child: const Focus(
              autofocus: true,
              debugLabel: 'private focus label',
              child: SizedBox(),
            ),
          ),
        ),
      );
      await tester.pump();
      lines.clear();
      await tester.sendKeyEvent(
        LogicalKeyboardKey.keyA,
        character: 'private input',
      );
      expect(lines, isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      expect(escapes, 1);
      expect(
        lines.any((line) => line.startsWith('hardware escape down')),
        isTrue,
      );
      expect(
        lines.any((line) => line.startsWith('focus-early escape down')),
        isTrue,
      );
      expect(lines.join(), isNot(contains('private')));
      expect(lines.join(), contains('framesEnabled=true'));
      expect(lines.join(), contains('phase=idle'));
      expect(lines.join(), contains('rasterFrames='));
      expect(lines.join(), contains('lastBuildUs='));
      expect(lines.join(), contains('lastRasterUs='));
      diagnostics.stop();
      lines.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      expect(escapes, 2);
      expect(lines, isEmpty);
    },
  );
}

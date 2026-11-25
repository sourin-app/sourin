import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/plugin_edit_dialog.dart';

void main() {
  testWidgets(
    'link and JS have independent visible fields and explicit selection',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1024, 900);
      addTearDown(tester.view.reset);
      PluginEditResult? result;
      final theme = AppTheme.themeFor(Brightness.light);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: AppScaffold(
            child: Builder(
              builder: (context) => ui.TextButton(
                onPressed: () async =>
                    result = await showPluginEditDialog(context: context),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      final link = find.descendant(
        of: find.byKey(const ValueKey('plugin-edit-link')),
        matching: find.byType(EditableText),
      );
      final source = find.descendant(
        of: find.byKey(const ValueKey('plugin-edit-source')),
        matching: find.byType(EditableText),
      );
      expect(
        link,
        findsOneWidget,
        reason: 'Link must have its own field while JS is selected',
      );
      expect(source, findsOneWidget);
      await tester.enterText(link, 'https://fixture.invalid/plugin.js');
      await tester.enterText(source, '// @id separate\n// local JS');
      await tester.pumpAndSettle();
      expect(
        tester.widget<EditableText>(link).controller.text,
        'https://fixture.invalid/plugin.js',
      );
      expect(
        tester
            .widget<ui.ChoiceChip>(find.widgetWithText(ui.ChoiceChip, '源码'))
            .selected,
        isTrue,
      );
      await tester.tap(find.text('安装'));
      await tester.pumpAndSettle();
      expect(result?.kind, PluginInputKind.source);
      expect(result?.text, '// @id separate\n// local JS');
    },
  );
}

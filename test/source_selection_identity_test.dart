import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/tvbox_aggregate_page.dart';
import 'package:sourin_spike/ui/widgets/detail_raw_meta.dart';
import 'package:sourin_spike/ui/widgets/source_bar.dart';

Widget _host(Widget child, {Brightness brightness = Brightness.dark}) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    theme: theme,
    builder: (_, child) => AppThemeHost(data: theme, child: child!),
    home: AppScaffold(
      child: Center(child: SizedBox(width: 320, child: child)),
    ),
  );
}

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('home source selection keeps tap identity in $brightness', (tester) async {
      String? picked;
      await tester.pumpWidget(
        _host(
          SourceBar(
            sources: const [
              ProviderManifest(id: 'custom-source', name: '个人收藏'),
              ProviderManifest(id: 'ordinary', name: '普通来源'),
            ],
            current: 'ordinary',
            onSelect: (id) => picked = id,
          ),
          brightness: brightness,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('普通来源'), findsOneWidget);
      await tester.tap(find.text('个人收藏'));
      expect(picked, 'custom-source');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('aggregate keeps both sources with the same display name', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        TvboxAggregateSitesList(
          sites: const [
            TvboxAggregateSite(id: 'a', name: '普通来源', api: 'csp_Custom'),
            TvboxAggregateSite(id: 'b', name: '普通来源', api: 'csp_AppGet'),
          ],
          selected: const {},
          onToggle: (_, _) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('普通来源'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('DetailSourcePicker preserves user-provided line labels', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        DetailSourcePicker(
          sources: const [
            PlaySource(code: 'q1', title: '线路甲', count: 12),
            PlaySource(code: 'b1', title: '线路乙', count: 8),
            PlaySource(code: 'cdn', title: '极速直链', count: 8),
          ],
          active: 'q1',
          onPick: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final title in ['线路甲', '线路乙', '极速直链']) {
      expect(find.text(title), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  });
}

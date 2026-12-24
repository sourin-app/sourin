import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/open_detail.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/widgets/app_loading.dart';

Widget _host(Widget child) {
  final theme = AppTheme.themeFor(Brightness.dark);
  return MaterialApp(
    theme: theme,
    builder: (_, child) => AppThemeHost(data: theme, child: child!),
    home: Scaffold(body: child),
  );
}

void main() {
  test('作品入口保留片名并兼容仅接收来源与作品编号的回调', () {
    final opened = <String>[];
    void open(String provider, String id, {String title = ''}) =>
        opened.add('$provider/$id/$title');
    void legacy(String provider, String id) => opened.add('$provider/$id');
    final callbacks = <void Function(String, String)>[open, legacy];
    for (final callback in callbacks) {
      callback.openWork('source', 'work', '片名');
    }
    expect(opened, ['source/work/片名', 'source/work']);
  });

  for (final title in ['片名', '']) {
    testWidgets('详情失效时换源可输入片名，初始片名「$title」', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(400, 760);
      tester.view.padding = const FakeViewPadding(bottom: 34);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_host(DetailPage(
        provider: 'missing-provider',
        id: 'work',
        embedded: true,
        localTitle: title,
        onOpenDetail: (_, _, {resumeFrom, episodeIndex}) {},
      )));
      final loading = find.descendant(
        of: find.byType(DetailPage),
        matching: find.byType(AppLoading),
      );
      expect(tester.getCenter(loading).dy, closeTo((760 - 34) / 2, 0.5));
      await tester.pump();
      final dynamic detail = tester.state(find.byType(DetailPage));
      detail.debugSetError('源不可用');
      await tester.pumpAndSettle();
      final change = find.text('换源').hitTestable();
      expect(change, findsOneWidget);
      expect(find.text('重试').hitTestable(), findsOneWidget);
      expect(tester.getBottomLeft(change).dy, lessThan(726));
      await tester.tap(change);
      await tester.pumpAndSettle();
      final field = tester.widget<EditableText>(find.byType(EditableText));
      expect(field.controller.text, title);
      if (title.isEmpty) {
        expect(field.focusNode.hasFocus, isTrue);
        expect(find.text('请输入片名搜索其他源'), findsOneWidget);
        expect(find.text('没有找到其他源'), findsNothing);
        expect(find.text('搜索').hitTestable(), findsOneWidget);
      } else {
        expect(find.text('重搜'), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  }

  for (final touchOnly in [true, false]) {
    testWidgets('播放器慢等待可换源、返回，触屏 $touchOnly', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize =
          touchOnly ? const Size(320, 180) : const Size(800, 450);
      addTearDown(tester.view.reset);
      var changes = 0;
      var backs = 0;
      Widget overlay({required bool slow, required bool vod}) => _host(
        playerLoadingForTest(
          touchOnly: touchOnly,
          fullscreen: false,
          label: '加载中',
          contextLabel: '测试作品',
          onBack: slow ? () => backs++ : null,
          onSwitchSource: slow && vod ? () => changes++ : null,
        ),
      );
      await tester.pumpWidget(overlay(slow: false, vod: true));
      expect(find.text('换源'), findsNothing);
      await tester.pumpWidget(overlay(slow: true, vod: true));
      expect(find.text('测试作品'), findsOneWidget);
      await tester.tap(find.text('换源').hitTestable());
      await tester.tap(find.text('返回').hitTestable());
      expect(changes, 1);
      expect(backs, 1);
      await tester.pumpWidget(overlay(slow: true, vod: false));
      expect(find.text('换源'), findsNothing);
      await tester.tap(find.text('返回').hitTestable());
      expect(backs, 2);
      expect(tester.takeException(), isNull);
    });
  }
}

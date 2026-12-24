import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/progress_origin.dart' show kProgressLocalProvider;
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/shelf_tabs.dart';
import 'package:sourin_spike/ui/widgets/watch_history.dart';

bool _tabHasPrimaryBorder(WidgetTester tester, String label) {
  final text = find.text(label);
  final box = find
      .ancestor(of: text, matching: find.byType(DecoratedBox))
      .first;
  final decoration = tester.widget<DecoratedBox>(box).decoration;
  if (decoration is! ShapeDecoration) return false;
  final shape = decoration.shape;
  if (shape is! StadiumBorder) return false;
  return shape.side != BorderSide.none;
}

void main() {
  group('ShelfTabs & GlassInteractive pointer/keyboard focus ring', () {
    tearDown(() {
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.automatic;
    });

    testWidgets('指针点击从追更切到历史后，追更不残留蓝色焦点边框', (tester) async {
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.automatic;
      var selected = 0;
      final theme = AppTheme.themeFor(Brightness.light);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: ShelfTabs.widthOf(context, counts: const [2, 3, 5]),
                  child: ShelfTabs(
                    selected: selected,
                    counts: const [2, 3, 5],
                    onSelected: (index) => setState(() => selected = index),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      // 先按 Tab 进入传统键盘高亮模式并聚焦到「追更 2」，确认会显示焦点边框。
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(
        FocusManager.instance.highlightMode,
        FocusHighlightMode.traditional,
      );
      expect(
        Focus.of(tester.element(find.text('追更 2'))).hasPrimaryFocus,
        isTrue,
      );
      expect(_tabHasPrimaryBorder(tester, '追更 2'), isTrue);

      // 指针/触屏点击「历史 5」：highlightMode 切回 touch，且追更不再有焦点边框。
      await tester.tap(find.text('历史 5'));
      await tester.pumpAndSettle();
      expect(selected, 2);
      expect(
        tester
            .widget<miuix.MiuixGlassSegmentedTabRow>(
              find.byType(miuix.MiuixGlassSegmentedTabRow),
            )
            .selectedIndex,
        2,
      );
      expect(FocusManager.instance.highlightMode, FocusHighlightMode.touch);
      expect(_tabHasPrimaryBorder(tester, '追更 2'), isFalse);
      expect(_tabHasPrimaryBorder(tester, '历史 5'), isFalse);
      expect(
        Focus.of(tester.element(find.text('追更 2'))).hasPrimaryFocus,
        isFalse,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('alwaysTraditional 键盘/遥控模式下点击切 Tab 同步转移焦点，旧 Tab 不残留边框', (
      tester,
    ) async {
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
      var selected = 0;
      final theme = AppTheme.themeFor(Brightness.light);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: ShelfTabs.widthOf(context, counts: const [1, 1, 4]),
                  child: ShelfTabs(
                    selected: selected,
                    counts: const [1, 1, 4],
                    onSelected: (index) => setState(() => selected = index),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      Focus.of(tester.element(find.text('追更 1'))).requestFocus();
      await tester.pump();
      expect(_tabHasPrimaryBorder(tester, '追更 1'), isTrue);

      await tester.tap(find.text('历史 4'));
      await tester.pumpAndSettle();
      expect(selected, 2);
      expect(_tabHasPrimaryBorder(tester, '追更 1'), isFalse);
      expect(_tabHasPrimaryBorder(tester, '历史 4'), isTrue);
      expect(
        Focus.of(tester.element(find.text('历史 4'))).hasPrimaryFocus,
        isTrue,
      );

      // 方向键仍可继续导航并高亮当前焦点 Tab。
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(selected, 1);
      expect(_tabHasPrimaryBorder(tester, '收藏 1'), isTrue);
      expect(_tabHasPrimaryBorder(tester, '历史 4'), isFalse);
      expect(tester.takeException(), isNull);
    });
  });

  group('watchHistoryPreview 同名不同源合并', () {
    test('合并不同源同名作品，保留最新记录、回填封面与集名，并同步 count', () {
      final preview = watchHistoryPreview(
        limit: 20,
        history: const [
          HistoryEntry(
            key: 'src_a:101',
            provider: 'src_a',
            nativeId: '101',
            title: '凡人修仙传',
            cover: null,
            episodeTitle: null,
            position: 600,
            duration: 1200,
            watchedAt: 300,
          ),
          HistoryEntry(
            key: 'src_b:202',
            provider: 'src_b',
            nativeId: '202',
            title: '  凡人修仙传 [2024]  ',
            cover: 'https://img.example/fanren.jpg',
            episodeTitle: '第204集',
            position: 500,
            duration: 1200,
            watchedAt: 200,
          ),
          HistoryEntry(
            key: 'src_c:303',
            provider: 'src_c',
            nativeId: '303',
            title: '凡人修仙传 4K 蓝光',
            cover: 'https://img.example/older.jpg',
            episodeTitle: '第203集',
            position: 400,
            duration: 1200,
            watchedAt: 100,
          ),
          HistoryEntry(
            key: 'src_a:401',
            provider: 'src_a',
            nativeId: '401',
            title: '罗小黑战记(2011)',
            cover: 'https://img.example/lxh.jpg',
            episodeTitle: '第01集',
            position: 120,
            duration: 600,
            watchedAt: 180,
          ),
          HistoryEntry(
            key: 'src_b:402',
            provider: 'src_b',
            nativeId: '402',
            title: '罗小黑战记 1080P',
            cover: null,
            episodeTitle: '第02集',
            position: 240,
            duration: 600,
            watchedAt: 250,
          ),
        ],
        progress: const [],
      );

      expect(preview.count, 2);
      expect(preview.rows, hasLength(2));

      final first = preview.rows[0];
      expect(first.provider, 'src_a');
      expect(first.nativeId, '101');
      expect(first.updatedAt, 300);
      expect(first.cover, 'https://img.example/fanren.jpg');
      expect(first.episodeTitle, '第204集');

      final second = preview.rows[1];
      expect(second.provider, 'src_b');
      expect(second.nativeId, '402');
      expect(second.updatedAt, 250);
      expect(second.cover, 'https://img.example/lxh.jpg');
      expect(second.episodeTitle, '第02集');
    });

    test('全半角与大小写统一，空标题/裸文件名与本地文件不误合并', () {
      final preview = watchHistoryPreview(
        limit: 20,
        history: const [
          HistoryEntry(
            key: 'src_a:1',
            provider: 'src_a',
            nativeId: '1',
            title: 'Ｚｏｏｔｏｐｉａ（2016）',
            cover: 'cover_a.jpg',
            watchedAt: 50,
          ),
          HistoryEntry(
            key: 'src_b:2',
            provider: 'src_b',
            nativeId: '2',
            title: 'zootopia 4K',
            watchedAt: 60,
          ),
          HistoryEntry(
            key: 'src_a:empty1',
            provider: 'src_a',
            nativeId: 'empty1',
            title: '',
            watchedAt: 40,
          ),
          HistoryEntry(
            key: 'src_b:empty2',
            provider: 'src_b',
            nativeId: 'empty2',
            title: '   ',
            watchedAt: 35,
          ),
          HistoryEntry(
            key: 'src_a:raw1',
            provider: 'src_a',
            nativeId: 'raw1',
            title: 'episode01.mp4',
            watchedAt: 30,
          ),
          HistoryEntry(
            key: 'src_b:raw2',
            provider: 'src_b',
            nativeId: 'raw2',
            title: 'episode01.mp4',
            watchedAt: 25,
          ),
        ],
        progress: const [
          Progress(
            key: 'local:1',
            provider: kProgressLocalProvider,
            nativeId: '/downloads/zootopia/ep1.mp4',
            title: 'zootopia',
            updatedAt: 20,
          ),
        ],
      );

      // zootopia 两个在线源合并为 1 + 2 空标题 + 2 裸文件名 + 1 本地文件 = 6
      expect(preview.count, 6);
      expect(preview.rows, hasLength(6));
      expect(preview.rows.first.provider, 'src_b');
      expect(preview.rows.first.cover, 'cover_a.jpg');
    });
  });
}

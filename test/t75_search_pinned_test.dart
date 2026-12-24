// 搜索框、页头和筛选区固定；仅下方结果网格随搜索结果的滚动控制器移动。
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/ui/search_page.dart';
import 'package:sourin_spike/ui/widgets/poster_card.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';

const Size kViewport = Size(1400, 900);
const double kBarH = 50;
const double kPadTop = 12;
const double kMaxHeaderH = 56;
const double kContentPad = 24;
final _viewport = find.byKey(const Key('search-results-scroll'));
final _summary = find.byKey(const Key('search-summary-bar'));
final _title = find.byKey(const Key('search-page-title'));

Widget host(Widget child, Size size) {
  final theme = AppTheme.themeFor(Brightness.light);
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    builder: (_, c) => AppThemeHost(data: theme, child: c ?? const SizedBox()),
    home: MediaQuery(
      data: MediaQueryData(size: size),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Scaffold(body: child),
      ),
    ),
  );
}

MediaItem item(String title, String id) => MediaItem(id: id, title: title);

SearchStreamEvent hit(String name, List<MediaItem> items) => SearchStreamEvent(
  kind: SearchEventKind.hit,
  provider: name,
  providerName: name,
  items: items,
);

/// 搜索框的 Miuix 卡片（= `_searchBoxKey` 挂的那个）。
final Finder kBoxFinder = find
    .ancestor(
      of: find.byType(ui.TextField),
      matching: find.byType(miuix.MiuixCard),
    )
    .first;

Future<(SearchPageState, ScrollPosition)> seeded(WidgetTester t) async {
  t.view.physicalSize = kViewport;
  t.view.devicePixelRatio = 1.0;
  addTearDown(t.view.reset);

  await t.pumpWidget(host(const SearchPage(), kViewport));
  await t.pump();

  final st = t.state<SearchPageState>(find.byType(SearchPage));
  st.debugSetProviderCount(4);
  st.debugBeginSearch('条目');
  await t.pump();

  for (var g = 0; g < 3; g++) {
    st.debugFeedHit(
      hit('源$g', [for (var i = 0; i < 24; i++) item('条目$g-$i', 'p$g:$i')]),
    );
    await t.pump();
  }

  st.debugEndSearch();
  await t.pumpAndSettle();
  final pos = t.widget<CustomScrollView>(_viewport).controller!.position;
  expect(pos.maxScrollExtent, greaterThan(1200));
  return (st, pos);
}

/// 滚到某偏移并等一帧（`jumpTo` 是瞬时的，不走物理/回弹）
Future<void> at(WidgetTester t, ScrollPosition pos, double off) async {
  pos.jumpTo(off.clamp(0.0, pos.maxScrollExtent));
  await t.pump();
}

void main() {
  testWidgets('A1 结果保留原生滚动网格，页头、搜索框与筛选区均在滚动区外', (t) async {
    await seeded(t);
    expect(find.byType(CustomScrollView), findsOneWidget);
    expect(
      find.descendant(of: _viewport, matching: find.byType(SliverGrid)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: _viewport, matching: find.byType(ListView)),
      findsNothing,
    );
    for (final control in [
      _title,
      kBoxFinder,
      _summary,
      find.byKey(const Key('search-view-mode-switch')),
    ]) {
      expect(control, findsOneWidget);
      expect(find.descendant(of: _viewport, matching: control), findsNothing);
    }
  });

  testWidgets('A2 搜索框与页头对齐，依次排列在筛选和结果上方', (t) async {
    await seeded(t);
    final box = t.getRect(kBoxFinder);
    final summary = t.getRect(_summary);
    final title = t.getRect(_title);
    expect(box.left, title.left);
    expect(box.top, greaterThanOrEqualTo(title.bottom));
    expect(summary.top, greaterThanOrEqualTo(box.bottom));
    expect(t.getRect(_viewport).top, greaterThanOrEqualTo(summary.bottom));
  });

  group('固定区域位置', () {
    testWidgets('B1 静止态：搜索框保持紧凑、左右居中', (t) async {
      await seeded(t);
      final r = t.getRect(kBoxFinder);
      expect(r.height, kBarH);
      expect(r.top, greaterThan(kPadTop));
      expect(r.top, lessThanOrEqualTo(kMaxHeaderH + kPadTop));
      final resultsRect = t.getRect(
        find.byKey(const ValueKey<String>('search-results-scroll')),
      );
      expect(
        (r.left - resultsRect.left - (resultsRect.right - r.right)).abs(),
        lessThan(0.5),
        reason:
            '★ 搜索框必须在**结果滚动区内**水平居中 —— 左右留白相等。'
            'left=${r.left} right=${r.right} 结果区=${resultsRect.left}..${resultsRect.right}',
      );
      expect(
        r.left,
        greaterThanOrEqualTo(kContentPad - 0.5),
        reason: '★ 不许贴边 —— 左留白至少一个内容内边距',
      );
      expect(
        kViewport.width - r.right,
        greaterThanOrEqualTo(kContentPad - 0.5),
        reason: '★ 不许贴边 —— 右留白至少一个内容内边距',
      );
    });

    testWidgets('B2 逐帧扫描 13 个偏移，搜索框和摘要始终固定', (t) async {
      final (_, pos) = await seeded(t);
      final rest = t.getRect(kBoxFinder);
      final summary = t.getRect(_summary);
      const offsets = <double>[
        0,
        10,
        20,
        40,
        60,
        78,
        90,
        98,
        110,
        140,
        300,
        600,
        1200,
      ];
      for (final off in offsets) {
        await at(t, pos, off);
        expect(pos.pixels, off);
        expect(t.getRect(kBoxFinder), rest);
        expect(t.getRect(_summary), summary);
      }
    });

    testWidgets('B3 首尾大幅跳转不改变页头、搜索框和摘要位置', (t) async {
      final (_, pos) = await seeded(t);
      final fixed = [_title, kBoxFinder, _summary];
      final before = fixed.map(t.getRect).toList();
      for (final off in [pos.maxScrollExtent, 300.0, 600.0, 0.0]) {
        await at(t, pos, off);
        expect(fixed.map(t.getRect), before);
      }
    });
  });

  testWidgets('C1 同一张海报随结果上移，页头位置不变', (t) async {
    final (_, pos) = await seeded(t);
    final titleTop = t.getRect(_title).top;
    final card = find.byType(PosterCard).first;
    final top = t.getRect(card).top;
    await at(t, pos, 98);
    expect(t.getRect(_title).top, titleTop);
    expect(t.getRect(card).top, closeTo(top - 98, 0.01));
  });

  testWidgets('C2 滚动到末尾时展示新卡片，搜索框位置不变', (t) async {
    final (_, pos) = await seeded(t);
    final box = t.getRect(kBoxFinder);
    final first = t.widget<PosterCard>(find.byType(PosterCard).first).title;
    await at(t, pos, pos.maxScrollExtent);
    expect(find.text(first), findsNothing);
    expect(find.byType(PosterCard), findsWidgets);
    expect(t.getRect(kBoxFinder), box);
  });

  group('搜索框交互', () {
    testWidgets('D1 滚动后点击搜索框可以聚焦', (t) async {
      final (_, pos) = await seeded(t);
      await at(t, pos, 600);
      await t.tap(find.byType(ui.TextField));
      await t.pump();
      expect(
        t.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus,
        isTrue,
      );
    });

    testWidgets('D2 滚动和重建保留控制器、文字和选区', (t) async {
      final (_, pos) = await seeded(t);
      await at(t, pos, 600);
      final field = find.byType(EditableText);
      final controller = t.widget<EditableText>(field).controller;
      await t.enterText(field, '测试关键词');
      controller.selection = const TextSelection.collapsed(offset: 2);
      await t.pump();
      await at(t, pos, 0);
      expect(t.widget<EditableText>(field).controller, same(controller));
      expect(controller.text, '测试关键词');
      expect(controller.selection.baseOffset, 2);
    });
  });

  testWidgets('E1 结果视口裁剪滚过顶边的海报，避免与固定区叠字', (t) async {
    final (_, pos) = await seeded(t);
    await at(t, pos, 98);
    expect(
      t.widget<CustomScrollView>(_viewport).clipBehavior,
      isNot(Clip.none),
    );
    expect(t.getRect(_viewport).top, greaterThan(t.getRect(_summary).bottom));
    expect(
      t.getRect(find.byType(PosterCard).first).top,
      lessThan(t.getRect(_viewport).top),
    );
  });
}

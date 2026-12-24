import 'package:flutter_miuix/miuix.dart' as miuix;

import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

import 'support/miuix_dialog_host.dart';
import 'support/miuix_finders.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/ui/danmaku_search_page.dart';
import 'package:sourin_spike/ui/widgets/danmaku_settings_dialog.dart';

Finder _keywordEditor() => find.descendant(
  of: find.byType(miuix.MiuixTextField),
  matching: find.byType(EditableText),
);

void main() {
  const match = DanmakuMatch(
    episodeId: 42,
    animeTitle: '作品',
    episodeTitle: '第1集',
  );
  DanmakuSettingsState state({bool stale = false}) => DanmakuSettingsState(
    enabled: true,
    appId: '',
    appSecret: '',
    fontScale: 1,
    opacity: 1,
    speed: 1,
    area: 1,
    searchSearched: true,
    searchStale: stale,
    searchResults: const [match],
  );

  testWidgets(
    'search dispatches both channels and batch requires preview confirmation',
    (tester) async {
      final searches = <String>[];
      final batches = <List<DanmakuMatch>>[];
      await pumpMiuixDialog(
        tester,
        DanmakuSearchPage(
          state: state(),
          localTitles: const ['第1集', '第2集'],
          pluginChannels: const [
            DanmakuPluginSearchChannel(
              pluginId: 'fixture-danmaku',
              name: '示例弹幕插件',
            ),
          ],
          onSearch: (q) => searches.add('dan:$q'),
          onPluginSearch: (pid, q) => searches.add('$pid:$q'),
          onPickMatch: (_) {},
          onBatchBind: batches.add,
          onClose: () {},
        ),
      );
      final editor = _keywordEditor();
      expect(editor, findsOneWidget);
      await tester.enterText(editor, '作品');
      expect(tester.widget<EditableText>(editor).controller.text, '作品');
      expect(tester.widget<EditableText>(editor).focusNode.hasFocus, isTrue);
      await tester.tap(miuixTooltip('搜索弹幕'));
      await tester.pump();
      expect(searches, ['dan:作品', 'fixture-danmaku:作品']);
      final row = find.byKey(const ValueKey<int>(42));
      await tester.ensureVisible(row);
      await tester.tap(row);
      await tester.pump();
      expect(tester.widget<ui.CheckboxListTile>(row).value, isTrue);
      expect(batches, isEmpty);
      await tester.ensureVisible(find.text('预览批量绑定'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('预览批量绑定'));
      await tester.pump();
      expect(find.text('将匹配 1 / 2 集；未匹配 1 集'), findsOneWidget);
      expect(batches, isEmpty);
      await tester.ensureVisible(find.text('确认并交由播放器绑定'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认并交由播放器绑定'));
      await tester.pump();
      expect(batches.single.single.episodeId, 42);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('stale results cannot be selected or bound', (tester) async {
    await pumpMiuixDialog(
      tester,
      DanmakuSearchPage(
        state: state(stale: true),
        localTitles: const ['第1集'],
        onSearch: (_) {},
        onPickMatch: (_) => fail('stale bind'),
        onBatchBind: (_) => fail('stale batch'),
        onClose: () {},
      ),
    );
    expect(
      tester
          .widget<ui.CheckboxListTile>(find.byType(ui.CheckboxListTile))
          .onChanged,
      isNull,
    );
    /*
     * ★ 2026-10-28（N4-3 #5）：**断言形态变了，语义没变**（不是放宽）
     * ```text
     * 改前：「绑定当前集」是每条结果左侧的常驻 TextButton ⇒ 这里断 `onPressed == null`。
     * 现在：单条绑定收进条目菜单（`⋯`）⇒ 那个 TextButton 已不存在。
     * ⇒ 改成**行为断言**：打开菜单 → 菜单项必须 `enabled == false` → 点它不触发回调。
     *   `onPickMatch: (_) => fail('stale bind')` 原样保留：一旦真的回调，这条立刻炸
     *   （比只读 `onPressed` 更强：它证明"点了也不会绑"，而不是"属性看起来是 null"）。
     * ```
     */
    final menu = find.byKey(const ValueKey<String>('danmaku-match-menu-42'));
    await tester.ensureVisible(menu);
    await tester.tap(menu);
    await tester.pumpAndSettle();
    expect(find.byType(miuix.MiuixWindowListPopup), findsOneWidget);
    final item = tester.widget<miuix.MiuixBasicComponent>(
      find
          .ancestor(
            of: find.text('绑定当前集'),
            matching: find.byType(miuix.MiuixBasicComponent),
          )
          .first,
    );
    expect(
      item.enabled,
      isFalse,
      reason: 'stale menu entries must be visibly disabled and cannot bind',
    );
    await tester.tap(find.text('绑定当前集'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  // ══════════════════════════════════════════════════════════════════════
  //  第 11 项验收剩下的两条：**渠道标注** 与 **部分失败**
  // ══════════════════════════════════════════════════════════════════════
  testWidgets('★★★ 每条结果都标明渠道（不许只给标题）', (tester) async {
    await pumpMiuixDialog(
      tester,
      DanmakuSearchPage(
        state: state(),
        localTitles: const ['第1集'],
        pluginChannels: const [
          DanmakuPluginSearchChannel(
            pluginId: 'fixture-danmaku',
            name: '示例弹幕插件',
          ),
        ],
        onSearch: (_) {},
        onPickMatch: (_) {},
        onBatchBind: (_) {},
        onClose: () {},
      ),
    );
    // 渠道是验收原文的一句（「搜索结果标明渠道」）—— 只断"有结果"是漏掉它
    expect(
      find.text('渠道：dan-api'),
      findsOneWidget,
      reason: '★★★ 跨渠道搜索后用户必须能分清这条结果来自哪个渠道',
    );
    expect(
      find.text('示例弹幕插件（弹幕插件）'),
      findsOneWidget,
      reason: '★ 另一条渠道有自己的分区标题，不许把两路结果混在一起',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('★★★ 一个渠道失败：错误各自展示，另一路结果仍然可用', (tester) async {
    final batches = <List<DanmakuMatch>>[];
    await pumpMiuixDialog(
      tester,
      DanmakuSearchPage(
        state: DanmakuSettingsState(
          enabled: true,
          appId: '',
          appSecret: '',
          fontScale: 1,
          opacity: 1,
          speed: 1,
          area: 1,
          searchSearched: true,
          // dan-api 这一路失败，但上一批结果**还在**
          searchError: DanmakuException('dan-api 这一路超时', statusCode: 0),
          searchResults: const [match],
        ),
        // 独立弹幕插件这一路也失败
        pluginChannels: const [
          DanmakuPluginSearchChannel(
            pluginId: 'fixture-danmaku',
            name: '示例弹幕插件',
            error: '插件渠道这一路超时',
          ),
        ],
        localTitles: const ['第1集'],
        onSearch: (_) {},
        onPickMatch: (_) {},
        onBatchBind: batches.add,
        onClose: () {},
      ),
    );
    // ① 失败原因各自上屏（不互相覆盖、不被吞）
    expect(
      find.textContaining('dan-api 这一路超时'),
      findsOneWidget,
      reason: '★★★ 失败原因必须透出（渠道失败分别展示）',
    );
    expect(
      find.textContaining('插件渠道这一路超时'),
      findsOneWidget,
      reason: '★★★ 插件渠道失败原因也必须各自透出，不被吞',
    );
    // ② **已有结果继续可用** —— 这是验收原文的另一半
    final tile = find.byType(ui.CheckboxListTile);
    expect(tile, findsOneWidget, reason: '★★★ 一路失败不许把另一路的结果也清掉');
    expect(
      tester.widget<ui.CheckboxListTile>(tile).onChanged,
      isNotNull,
      reason: '★★★ 失败 ≠ 过期：结果还在，就必须能勾选',
    );
    await tester.ensureVisible(tile);
    await tester.tap(tile);
    await tester.pump();
    expect(tester.widget<ui.CheckboxListTile>(tile).value, isTrue);
    await tester.ensureVisible(find.text('预览批量绑定'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('预览批量绑定'));
    await tester.pump();
    await tester.ensureVisible(find.text('确认并交由播放器绑定'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认并交由播放器绑定'));
    await tester.pump();
    expect(
      batches.single.single.episodeId,
      42,
      reason: '★ 部分失败之后绑定链路仍然真的能走通（不是只画了个勾）',
    );
    expect(tester.takeException(), isNull);
  });
}

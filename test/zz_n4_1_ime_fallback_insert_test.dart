// ═══════════════════════════════════════════════════════════════════════
//  IME 兜底通道：Dart 侧插入行为
// ═══════════════════════════════════════════════════════════════════════
//
// # 这条门禁守什么
// ```text
// runner 读出了中文（`ime-fallback commit chars=2`）之后，字必须真的进输入框。
// 三个具体判据：
//   ① 有焦点时：字插在光标处，光标落在插入末尾，composing 被清空；
//   ② 选中一段时：替换选区（不是插在选区前面）；
//   ③ 没有焦点输入框时：**什么都不做**（不许乱插到别处），且返回 false。
// ```
// 注入：把 `_insertNow` 里的 `replaceRange(start, end, text)` 改成只拼在末尾
//       ⇒ ① 的"替换选区"与 ② 都会红。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/ime_fallback.dart';

Widget _host(TextEditingController c, FocusNode f) => MaterialApp(
      home: Scaffold(
        body: TextField(controller: c, focusNode: f, autofocus: true),
      ),
    );

void main() {
  tearDown(debugResetImeFallbackForTest);

  Future<void> commit(WidgetTester t, String text) async {
    await t.binding.defaultBinaryMessenger.handlePlatformMessage(
      'sourin/ime',
      const StandardMethodCodec().encodeMethodCall(MethodCall('commit', text)),
      null,
    );
  }

  testWidgets('IME 连续提交不丢字，引擎已有中文和英文时不重插', (t) async {
    installImeFallbackChannel();
    final c = TextEditingController();
    final f = FocusNode();
    addTearDown(c.dispose);
    addTearDown(f.dispose);
    await t.pumpWidget(_host(c, f));
    await t.pumpAndSettle();
    await commit(t, '电');
    await commit(t, '影');
    await t.pump();
    expect(c.text, '电影');
    for (final value in ['搜索', 'ABC']) {
      final next = c.text + value;
      await commit(t, value);
      t.testTextInput.enterText(next);
      await t.pump();
      expect(c.text, next);
    }
    await commit(t, 'ABC');
    await t.pump();
    expect(c.text, '电影搜索ABCABC');
  });

  testWidgets('隐藏、只读及提交后已切换的输入框均不接收 IME 补写', (t) async {
    installImeFallbackChannel();
    final first = FocusNode();
    final second = FocusNode();
    final one = TextEditingController();
    final two = TextEditingController();
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    addTearDown(one.dispose);
    addTearDown(two.dispose);
    await t.pumpWidget(MaterialApp(home: Scaffold(body: Column(children: [
      Offstage(child: TextField(focusNode: first, controller: one)),
      TextField(focusNode: second, controller: two),
      const TextField(readOnly: true),
    ]))));
    first.requestFocus();
    await t.pumpAndSettle();
    expect(first.hasPrimaryFocus, isTrue);
    expect(insertIntoFocusedEditableNow('隐藏'), isFalse);
    await t.tap(find.byType(TextField).last);
    await t.pumpAndSettle();
    expect(insertIntoFocusedEditableNow('只读'), isFalse);
    second.requestFocus();
    await t.pumpAndSettle();
    await commit(t, '旧内容');
    first.requestFocus();
    await t.pumpAndSettle();
    expect(one.text, isEmpty);
    expect(two.text, isEmpty);
  });

  testWidgets('① 有焦点：中文插在光标处，光标跟在后面，composing 清空', (t) async {
    final c = TextEditingController(text: 'ab');
    final f = FocusNode();
    addTearDown(() {
      c.dispose();
      f.dispose();
    });
    await t.pumpWidget(_host(c, f));
    await t.pumpAndSettle();
    // 光标放在 ab 之间
    c.selection = const TextSelection.collapsed(offset: 1);

    final ok = insertIntoFocusedEditableNow('中文');
    await t.pump();

    expect(ok, isTrue, reason: '★ 有焦点输入框时必须插进去');
    expect(c.text, 'a中文b', reason: '★★ 必须插在**光标处**，不是拼在末尾');
    expect(c.selection.baseOffset, 3, reason: '★ 光标要落在插入内容之后');
    expect(c.value.composing, TextRange.empty,
        reason: '★ 这是"已提交"的字，composing 必须清空（否则输入法会再改它）');
  });

  testWidgets('② 选中一段时：替换选区', (t) async {
    final c = TextEditingController(text: 'abcd');
    final f = FocusNode();
    addTearDown(() {
      c.dispose();
      f.dispose();
    });
    await t.pumpWidget(_host(c, f));
    await t.pumpAndSettle();
    c.selection = const TextSelection(baseOffset: 1, extentOffset: 3); // "bc"

    expect(insertIntoFocusedEditableNow('X'), isTrue);
    await t.pump();

    expect(c.text, 'aXd', reason: '★★ 选中 bc 时插入必须**替换**它们');
    expect(c.selection.baseOffset, 2);
  });

  testWidgets('③ 没有焦点输入框：什么都不做', (t) async {
    final c = TextEditingController(text: 'keep');
    final f = FocusNode();
    addTearDown(() {
      c.dispose();
      f.dispose();
    });
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: Text('没有输入框'))));
    await t.pumpAndSettle();

    expect(insertIntoFocusedEditableNow('X'), isFalse,
        reason: '★ 没有焦点输入框时必须返回 false（不许假装成功）');
    await t.pump();
    expect(c.text, 'keep', reason: '★ 也不许改到别的 controller');
  });

  testWidgets('④ 空串直接丢（不许把已有内容清掉）', (t) async {
    final c = TextEditingController(text: 'keep');
    final f = FocusNode();
    addTearDown(() {
      c.dispose();
      f.dispose();
    });
    await t.pumpWidget(_host(c, f));
    await t.pumpAndSettle();

    expect(insertIntoFocusedEditableNow(''), isFalse);
    await t.pump();
    expect(c.text, 'keep', reason: '★★ 空串会清空用户已经打好的字 —— 必须直接丢');
  });

  testWidgets('⑤ 已有文本时收到 commit 且引擎发空更新：保留原文本并正确插入中文', (t) async {
    installImeFallbackChannel();
    final c = TextEditingController(text: 'abc');
    final f = FocusNode();
    addTearDown(c.dispose);
    addTearDown(f.dispose);
    await t.pumpWidget(_host(c, f));
    await t.pumpAndSettle();
    c.selection = const TextSelection.collapsed(offset: 3);

    await commit(t, '你好');
    // 模拟 Windows 引擎在 WM_IME_COMPOSITION 发出 len=0 空更新把框清空
    t.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '',
        selection: TextSelection.collapsed(offset: 0),
        composing: TextRange.empty,
      ),
    );
    await t.pump();

    expect(c.text, 'abc你好');
    expect(c.selection, const TextSelection.collapsed(offset: 5));
    expect(c.value.composing, TextRange.empty);
  });

  testWidgets('⑥ enqueue 时刻 composing 展开且引擎结束合成未写汉字：下一帧替换为中文', (t) async {
    installImeFallbackChannel();
    final c = TextEditingController(text: '前nihao后');
    final f = FocusNode();
    addTearDown(c.dispose);
    addTearDown(f.dispose);
    await t.pumpWidget(_host(c, f));
    await t.pumpAndSettle();

    // 情况 A：引擎收到 WM_IME_ENDCOMPOSITION 后仅清除拼音区间回到基线文本
    t.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '前nihao后',
        selection: TextSelection.collapsed(offset: 6),
        composing: TextRange(start: 1, end: 6),
      ),
    );
    await commit(t, '你好');
    t.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '前后',
        selection: TextSelection.collapsed(offset: 1),
        composing: TextRange.empty,
      ),
    );
    await t.pump();

    expect(c.text, '前你好后');
    expect(c.selection, const TextSelection.collapsed(offset: 3));
    expect(c.value.composing, TextRange.empty);

    // 情况 B：引擎仅收起 composing 却残留拼音文本
    t.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'nihao',
        selection: TextSelection.collapsed(offset: 5),
        composing: TextRange(start: 0, end: 5),
      ),
    );
    await commit(t, '你好');
    t.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'nihao',
        selection: TextSelection.collapsed(offset: 5),
        composing: TextRange.empty,
      ),
    );
    await t.pump();

    expect(c.text, '你好');
    expect(c.selection, const TextSelection.collapsed(offset: 2));
    expect(c.value.composing, TextRange.empty);
  });

  testWidgets('⑦ 同帧连续两次 commit 期间 selection/composing 变化：合并提交不丢字', (t) async {
    installImeFallbackChannel();
    final c = TextEditingController();
    final f = FocusNode();
    addTearDown(c.dispose);
    addTearDown(f.dispose);
    await t.pumpWidget(_host(c, f));
    await t.pumpAndSettle();

    t.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'ni',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2),
      ),
    );
    await commit(t, '你');
    // 两次 commit 之间引擎改变 selection 与 composing
    t.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '',
        selection: TextSelection.collapsed(offset: 0),
        composing: TextRange.empty,
      ),
    );
    await commit(t, '好');
    await t.pump();

    expect(c.text, '你好');
    expect(c.selection, const TextSelection.collapsed(offset: 2));
    expect(c.value.composing, TextRange.empty);
  });

  testWidgets('⑧ 原生引擎已正常提交中文时不重复双插', (t) async {
    installImeFallbackChannel();
    final c = TextEditingController(text: '搜索');
    final f = FocusNode();
    addTearDown(c.dispose);
    addTearDown(f.dispose);
    await t.pumpWidget(_host(c, f));
    await t.pumpAndSettle();

    t.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '搜索santi',
        selection: TextSelection.collapsed(offset: 7),
        composing: TextRange(start: 2, end: 7),
      ),
    );
    await commit(t, '三体');
    t.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '搜索三体',
        selection: TextSelection.collapsed(offset: 4),
        composing: TextRange.empty,
      ),
    );
    await t.pump();

    expect(c.text, '搜索三体');
    expect(c.selection, const TextSelection.collapsed(offset: 4));
  });
}

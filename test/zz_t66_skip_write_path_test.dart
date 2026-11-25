// Confirmation failure and pending state regressions. Reset is a draft;
// its cancellation coverage lives in windows_skip_reset_cancel_test.dart.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/skip_marker_dialog.dart';

Widget _host(Widget child) {
  final theme = AppTheme.themeFor(Brightness.light);
  return MaterialApp(
    theme: theme,
    builder: (_, c) => AppThemeHost(data: theme, child: c ?? const SizedBox()),
    home: Scaffold(body: child),
  );
}

/// 打开弹窗（读已成功，四值 = null 的"未设置"态）
///
/// [setDefaultFetcher] = false 时**不覆盖**调用方已设的 fetcher
/// （④ 需要自定义"首次读到 null、第二次读到真值"的序列）。
Future<void> _open(WidgetTester t, {bool setDefaultFetcher = true}) async {
  t.view.physicalSize = const Size(1400, 900);
  t.view.devicePixelRatio = 1.0;
  addTearDown(t.view.reset);

  // 读路径用 fake 保证快且稳（本文件不测读路径）
  if (setDefaultFetcher) {
    SourinApi.debugSkipMarkerFetcher = (provider, id) async => null;
  }

  await t.pumpWidget(_host(Builder(
    builder: (ctx) => ElevatedButton(
      onPressed: () => showDialog<SkipMarkerResult>(
        context: ctx,
        barrierDismissible: false,
        builder: (_) => const SkipMarkerDialog(
          provider: 'p',
          id: '1',
          title: 'T',
          streamUrl: 'file:///nonexistent.mp4',
          duration: Duration(seconds: 600),
        ),
      ),
      child: const Text('open'),
    ),
  )));
  await t.tap(find.text('open'));
  await t.pump();
  await t.pump(const Duration(milliseconds: 50));
}

void main() {
  tearDown(() {
    SourinApi.debugSkipMarkerFetcher = null;
    SourinApi.debugSkipMarkerWriter = null;
    SourinApi.debugSkipMarkerClearer = null;
  });

  // ══════════════════════════════════════════════════════════════════
  //  ① 保存超时 ⇒ 失败态 + _saving 复位（按钮回到可点）
  // ══════════════════════════════════════════════════════════════════
  testWidgets('① 保存超时 ⇒ 显式失败 + _saving 复位（按钮恢复可点）', (t) async {
    SourinApi.debugSkipMarkerWriter = ({String? title, int? introStart,
            int? introEnd, int? outroStart, int? outroEnd, bool? autoSkip,
            List<({int endSec, int startSec})>? midrolls}) =>
        Completer<void>().future; // 永不完成

    await _open(t);
    expect(find.text('确认设置'), findsOneWidget);

    await t.tap(find.text('确认设置'));
    await t.pump();
    // 保存中：按钮应禁用（_canSave == false）
    expect(find.text('保存中…'), findsOneWidget);

    // 推进超过 10 秒超时
    await t.pump(const Duration(seconds: 11));
    await t.pump(const Duration(milliseconds: 100));

    // ★ 超时后必须复位 ⇒ 文案回到「确认设置」
    expect(find.text('保存中…'), findsNothing,
        reason: '★★ 超时后必须复位 _saving，否则按钮永久「保存中…」');
    expect(find.text('确认设置'), findsOneWidget,
        reason: '复位后按钮文案应回到正常态');

    // 必须有失败说明（底栏 _saveError 的实际文案是「核心层 N 秒无响应」）
    expect(find.textContaining('无响应'), findsWidgets,
        reason: '★★ 超时必须如实说（底栏 _saveError）');
    // 且绝不能显示「已保存」「成功」这类词
    expect(find.textContaining('已保存'), findsNothing);
  });

  // ══════════════════════════════════════════════════════════════════
  //  ② 阴性对照：保存成功 ⇒ 正常关闭
  // ══════════════════════════════════════════════════════════════════
  testWidgets('② 阴性对照：保存成功 ⇒ 弹窗正常关闭（没被失败态弄坏）', (t) async {
    var called = 0;
    SourinApi.debugSkipMarkerWriter = ({String? title, int? introStart,
        int? introEnd, int? outroStart, int? outroEnd, bool? autoSkip,
            List<({int endSec, int startSec})>? midrolls}) async {
      called++;
    };

    await _open(t);
    await t.tap(find.text('确认设置'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));

    expect(called, 1, reason: '必须真的调用了 writer');
    // 成功后应该 pop 掉弹窗
    expect(find.text('确认设置'), findsNothing,
        reason: '★★ 成功后弹窗应关闭 —— 这条防"加了失败态把成功态弄坏"');
    expect(find.textContaining('失败'), findsNothing);
  });

  // ══════════════════════════════════════════════════════════════════
  //  ⑦ ★ 保存进行中**不许**显示「区间不合法」
  // ══════════════════════════════════════════════════════════════════
  testWidgets('⑦ 保存进行中不显示「区间不合法」（假报错）', (t) async {
    SourinApi.debugSkipMarkerWriter = ({String? title, int? introStart,
            int? introEnd, int? outroStart, int? outroEnd, bool? autoSkip,
            List<({int endSec, int startSec})>? midrolls}) =>
        Completer<void>().future;

    await _open(t);
    // 打开时区间是合法的（没有不合法组合）⇒ 本来就不该显示这句
    expect(find.textContaining('区间不合法'), findsNothing);

    await t.tap(find.text('确认设置'));
    await t.pump();

    // ★ 保存中（_canSave == false 因为 _saving），但**输入是合法的**
    expect(find.textContaining('区间不合法'), findsNothing,
        reason: '★★ 保存进行中不许显示「区间不合法」—— '
            '此时区间明明是合法的（用户刚因为合法才点的保存）。'
            '改前 _canSave 混了"是否在忙"⇒ 这里会闪假报错');
    expect(find.text('保存中…'), findsOneWidget);

    // 收尾：把 10 秒超时定时器跑完，避免 "Pending timers" 让测试失败
    // （那不是断言失败，是 fake async 的卫生要求）
    await t.pump(const Duration(seconds: 11));
    await t.pump(const Duration(milliseconds: 100));
  });
}

// Toast call-site coverage. The skip-marker case mounts its real dialog;
// other source checks below establish wiring only, not native UI acceptance.

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' as m;
import 'package:sourin_spike/ui/widgets/skip_marker_dialog.dart';
import 'package:sourin_spike/ui/widgets/overlay_motion.dart' show showAppDialog;
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';

String stripComments(String src) {
  final out = <String>[];
  var inBlock = false;
  for (final raw in src.split('\n')) {
    final line = raw.trimLeft();
    if (inBlock) {
      if (line.contains('*/')) inBlock = false;
      continue;
    }
    if (line.startsWith('/*')) {
      if (!line.contains('*/')) inBlock = true;
      continue;
    }
    if (line.startsWith('//')) continue;
    out.add(raw);
  }
  return out.join('\n');
}

/// 带 `ToastHost` 的宿主（模拟 shell.dart 的 MaterialApp.builder）
Widget _hosted(Widget home) => m.MaterialApp(
  theme: AppTheme.themeFor(Brightness.dark),
  themeAnimationDuration: Duration.zero,
  builder: (ctx, inner) => ToastHost(child: inner ?? const SizedBox()),
  home: home,
);

void main() {
  for (final size in [
    const Size(1280, 800),
    const Size(900, 600),
    const Size(1200, 900),
  ]) {
    final timeout = size.width == 900;
    final databaseBusy = size.width == 1200;
    testWidgets(
      'Windows real skip dialog: ${timeout ? 'timeout' : databaseBusy ? 'database busy' : 'rejection'} toast keeps draft and allows retry at $size',
      (t) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        t.view.physicalSize = size;
        t.view.devicePixelRatio = 1;
        final theme = AppTheme.themeFor(
          timeout ? Brightness.dark : Brightness.light,
        );
        final nav = GlobalKey<m.NavigatorState>();
        final semantics = t.ensureSemantics();
        final pending = Completer<dynamic>();
        final writes = <Map<String, dynamic>>[];
        SourinCore.debugCallAsyncTransport = (command, args) async {
          if (command == 'get_skip_marker') {
            return {
              'key': 'p:n',
              'provider': 'p',
              'native_id': 'n',
              'intro_start': 10,
              'intro_end': 50,
              'outro_start': 500,
              'outro_end': 550,
              'auto_skip': true,
            };
          }
          if (command == 'set_skip_marker') {
            writes.add(Map<String, dynamic>.from(args!));
            if (writes.length == 1) return pending.future;
            return null;
          }
          throw StateError('Unexpected command $command');
        };
        try {
          await t.pumpWidget(
            m.MaterialApp(
              navigatorKey: nav,
              theme: theme,
              builder: (_, c) => AppThemeHost(
                data: theme,
                child: ToastHost(child: c!),
              ),
              home: const m.Scaffold(body: SizedBox.shrink()),
            ),
          );
          final closed = showAppDialog<SkipMarkerResult>(
            context: nav.currentContext!,
            builder: (_) => const SkipMarkerDialog(
              provider: 'p',
              id: 'n',
              title: 'T',
              streamUrl: 'file:///nonexistent.mp4',
              duration: Duration(seconds: 600),
            ),
          );
          await t.pump();
          await t.pump(const Duration(milliseconds: 400));
          expect(find.text('00:10'), findsOneWidget);
          await t.tap(find.text('确认设置'));
          await t.pump();
          expect(writes, hasLength(1));
          expect(find.text('保存中…'), findsOneWidget);
          if (timeout) {
            await t.pump(const Duration(seconds: 11));
          } else {
            pending.completeError(databaseBusy
                ? SourinCoreException(
                    '写入跳过点失败: database is locked', 'other')
                : StateError('受控保存失败'));
            await t.pump();
          }
          await t.pump(const Duration(milliseconds: 180));
          final toast = find.byType(miuix.MiuixSnackbar);
          expect(toast, findsOneWidget);
          final message = t
              .widget<miuix.MiuixSnackbar>(toast)
              .data
              .visuals
              .message;
          expect(message, equals(timeout
              ? '保存失败：超时'
              : databaseBusy
                  ? '保存失败：数据暂时忙，请稍后重试'
                  : '保存失败：请稍后重试'));
          for (final point in ['00:10', '00:50', '08:20', '09:10']) {
            expect(find.text(point), findsOneWidget);
          }
          final confirm = find.text('确认设置');
          expect(confirm, findsOneWidget);
          expect(
            t.getRect(toast).overlaps(t.getRect(confirm)),
            false,
            reason: 'The toast must leave the original retry action visible.',
          );
          await t.tap(confirm);
          await t.pump();
          await t.pump(const Duration(milliseconds: 400));
          expect(writes, hasLength(2));
          expect(writes[1], writes[0]);
          expect(writes[1]['replace'], true);
          expect(find.byType(SkipMarkerDialog), findsNothing);
          final result = await closed;
          expect(result?.introStart, 10);
          expect(result?.introEnd, 50);
          expect(result?.outroStart, 500);
          expect(result?.outroEnd, 550);
          if (timeout) {
            pending.complete(null);
            await t.pump();
            expect(writes, hasLength(2));
          }
          expect(t.takeException(), isNull);
        } finally {
          if (!pending.isCompleted) pending.complete(null);
          await t.pumpWidget(const SizedBox.shrink());
          semantics.dispose();
          SourinCore.debugCallAsyncTransport = null;
          debugDefaultTargetPlatformOverride = null;
          t.view.reset();
        }
      },
    );
  }

  // ══════════════════════════════════════════════════════════════════
  group('①-⑤ 源码级：每处真的调到 showAppToast', () {
    /*
     * ★ 这是 a) 条的**可执行版本**：
     *   不是"文件里有 showAppToast 这个词"（注释里也有），
     *   而是"在**那个具体函数体**里，剥注释后存在调用"。
     */
    final cases = <String, List<String>>{
      'lib/ui/detail_page.dart': ['void _flash(String msg)'],
      'lib/ui/cache_page.dart': ['void _say(String msg)'],
      'lib/ui/cast/cast_button.dart': ['void _toast(String msg)'],
      'lib/ui/widgets/plugin_speedtest.dart': ['已清空', '没有测速记录'],
      'lib/ui/app_update_bootstrap.dart': ['showAppToast(c2, msg)'],
      'lib/ui/widgets/skip_marker_dialog.dart': ['void _toast(String msg)'],
    };

    cases.forEach((path, anchors) {
      test('★★ $path 真的调 showAppToast', () {
        final code = stripComments(File(path).readAsStringSync());
        expect(code.contains('showAppToast('), isTrue,
            reason: '★★ $path 剥注释后必须真的调用 showAppToast');
        for (final a in anchors) {
          expect(code.contains(a), isTrue,
              reason: '★★ 锚点 "$a" 必须还在（防止函数被改名/删除后门禁假绿）');
        }
      });
    });
  });

  // ══════════════════════════════════════════════════════════════════
  //  ③ cast_button —— [降级] 直接调 _toast
  // ══════════════════════════════════════════════════════════════════
  group('③ cast_button._toast', () {
    test('★★ 源码级：_toast 里 onLog 与 showAppToast **都在**', () {
      /*
       * cast_button 的 `_toast` 有两条路径：
       *   ① widget.onLog?.call('[投屏] $msg')  ← 排障日志
       *   ② showAppToast(context, msg)         ← 用户可见
       * ★ 换成 toast 后**两条都保留**（日志不是用户提示，是排障信息）。
       */
      final code = stripComments(
          File('lib/ui/cast/cast_button.dart').readAsStringSync());
      final i = code.indexOf('void _toast(String msg)');
      expect(i, greaterThan(0), reason: '前提：_toast 存在');
      final body = code.substring(i, i + 900);
      expect(body.contains('onLog?.call'), isTrue,
          reason: '★★ 排障日志必须保留（它与用户提示是两件事）');
      expect(body.contains('showAppToast('), isTrue,
          reason: '★★ 必须真的调 showAppToast');
    });
  });

  // ══════════════════════════════════════════════════════════════════
  //  ④ plugin_speedtest —— [降级] 源码级
  // ══════════════════════════════════════════════════════════════════
  group('④ plugin_speedtest', () {
    test('★★ 源码级：清空测速记录后真的弹 toast（含 0 条的分支）', () {
      final code = stripComments(
          File('lib/ui/widgets/plugin_speedtest.dart').readAsStringSync());
      expect(code.contains("'没有测速记录可以清空'"), isTrue,
          reason: '★★ 0 条的分支文案必须还在');
      expect(code.contains("'已清空 \$n 个源的测速记录'"), isTrue,
          reason: '★★ 清空成功的文案必须还在');
      // 两者都在同一个 showAppToast 调用里（三元）
      expect(RegExp(r'showAppToast\(\s*context,\s*n == 0').hasMatch(code), isTrue,
          reason: '★★ 必须是同一个 showAppToast 的三元分支');
    });
  });

  // ══════════════════════════════════════════════════════════════════
  //  ⑤ app_update_bootstrap —— [降级] 源码级
  // ══════════════════════════════════════════════════════════════════
  group('⑤ app_update_bootstrap', () {
    test('★★ 源码级：安装回调里真的弹 toast（且用了非空 context 守卫）', () {
      final code = stripComments(
          File('lib/ui/app_update_bootstrap.dart').readAsStringSync());
      expect(code.contains('showAppToast(c2, msg)'), isTrue,
          reason: '★★ 必须真的调 showAppToast');
      // 它依赖 _dialogContext 的非空 + mounted 守卫
      expect(code.contains('c2 != null && c2.mounted'), isTrue,
          reason: '★★ context 守卫必须还在（否则会在卸载后调用）');
    });
  });

  // ══════════════════════════════════════════════════════════════════
  //  ① detail_page / ② cache_page —— [降级] 源码级 + 通用机制已覆盖
  // ══════════════════════════════════════════════════════════════════
  group('①② detail_page / cache_page', () {
    test('★★ detail_page._flash 保留 mounted 守卫', () {
      final code = stripComments(
          File('lib/ui/detail_page.dart').readAsStringSync());
      final i = code.indexOf('void _flash(String msg)');
      expect(i, greaterThan(0));
      final body = code.substring(i, i + 300);
      expect(body.contains('if (!mounted) return;'), isTrue,
          reason: '★★ await 之后调用必须先查 mounted');
      expect(body.contains('showAppToast(context, msg)'), isTrue);
    });

    test('★★ cache_page._say 保留 mounted 守卫', () {
      final code = stripComments(
          File('lib/ui/cache_page.dart').readAsStringSync());
      final i = code.indexOf('void _say(String msg)');
      expect(i, greaterThan(0));
      final body = code.substring(i, i + 300);
      expect(body.contains('if (!mounted) return;'), isTrue);
      expect(body.contains('showAppToast(context, msg)'), isTrue);
    });
  });

  // ══════════════════════════════════════════════════════════════════
  //  ★★★ 通用机制：showAppToast 真的能弹（6 点共用的底座）
  // ══════════════════════════════════════════════════════════════════
  group('★ 底座：showAppToast 真的能弹', () {
    testWidgets('★★★ [真实UI] 6 个调用点都依赖的同一条路径能工作', (t) async {
      /*
       * ★ 这条不替代上面 6 条，而是**证明底座是好的**：
       *   若底座坏了，6 个调用点全都不弹，而上面那些源码级断言仍然全绿。
       * ⇒ 必须有一条真实渲染断言兜底。
       */
      await t.pumpWidget(_hosted(m.Builder(builder: (ctx) {
        return m.GestureDetector(
          onTap: () => showAppToast(ctx, '已删除 3 个文件'),
          child: const m.ColoredBox(color: m.Color(0xFF202020)),
        );
      })));
      await t.tap(find.byType(m.GestureDetector));
      await t.pump();
      await t.pump(const Duration(milliseconds: 50));
      expect(find.text('已删除 3 个文件'), findsWidgets,
          reason: '★★★ 底座必须能真的把文字画出来');
    });
  });
}

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/work_search_cache.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/tokens.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/source_switch_dialog.dart';

class _ControlledRun {
  _ControlledRun(this.keyword, this.onEvent);

  final String keyword;
  final bool Function(SearchStreamEvent) onEvent;
  final completion = Completer<void>();

  void finish() {
    if (!completion.isCompleted) completion.complete();
  }
}

SearchStreamEvent _hit(
  String provider,
  String providerName,
  String nativeId,
  String title,
) => SearchStreamEvent(
  kind: SearchEventKind.hit,
  provider: provider,
  providerName: providerName,
  items: [MediaItem(id: '$provider:$nativeId', title: title)],
);

Widget _host(Widget child) {
  final theme = AppTheme.themeFor(Brightness.light);
  return MaterialApp(
    theme: theme,
    builder: (_, c) => AppThemeHost(data: theme, child: c!),
    home: Scaffold(body: child),
  );
}

void main() {
  setUp(() {
    debugSetSwitchSearchRunner(null);
    WorkSearchCache.debugReset();
  });

  tearDown(() {
    debugSetSwitchSearchRunner(null);
    WorkSearchCache.debugReset();
  });

  group('sanitizeSwitchSearchTitle', () {
    test('strips trailing quality/language/version tags while keeping work identity', () {
      expect(sanitizeSwitchSearchTitle('星际旅人4k'), '星际旅人');
      expect(sanitizeSwitchSearchTitle('星际旅人 1080P'), '星际旅人');
      expect(sanitizeSwitchSearchTitle('星际旅人(高清中字)'), '星际旅人');
      expect(sanitizeSwitchSearchTitle('星际旅人 [蓝光国语]'), '星际旅人');
      expect(sanitizeSwitchSearchTitle('星际旅人 第二季 4K'), '星际旅人 第二季');
      expect(sanitizeSwitchSearchTitle('4K'), '4K');
      expect(sanitizeSwitchSearchTitle('   '), '');
    });
  });

  group('SourceSwitchDialog continuity across consecutive switches', () {
    testWidgets(
      'picking mid-search keeps session alive and second open with dirty 4k title reattaches without losing earlier hits',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 860);
        addTearDown(tester.view.reset);

        final runs = <_ControlledRun>[];
        debugSetSwitchSearchRunner((keyword, onEvent) {
          final run = _ControlledRun(keyword, onEvent);
          runs.add(run);
          return run.completion.future;
        });
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          for (final r in runs) {
            r.finish();
          }
          await tester.pump();
        });

        SwitchPick? firstPick;
        String activeTitle = '星际旅人';
        String activeProvider = 'src-initial';
        late StateSetter rebuildHost;

        await tester.pumpWidget(
          _host(
            StatefulBuilder(
              builder: (context, setState) {
                rebuildHost = setState;
                return ui.FilledButton(
                  onPressed: () async {
                    final pick = await showSourceSwitchDialog(
                      context,
                      title: activeTitle,
                      currentProvider: activeProvider,
                      currentProviderName: activeProvider,
                    );
                    if (pick != null) {
                      firstPick = pick;
                    }
                  },
                  child: const Text('打开换源'),
                );
              },
            ),
          ),
        );

        // 1. 第一次打开换源，搜到一半（源 A 与 源 B 到达）
        await tester.tap(find.text('打开换源'));
        await tester.pump();
        await tester.pump(Motion.base);
        await tester.pump();

        expect(runs, hasLength(1));
        expect(runs.single.keyword, '星际旅人');

        expect(
          runs.single.onEvent(_hit('src-a', '源A', '101', '星际旅人4k')),
          isTrue,
        );
        expect(
          runs.single.onEvent(_hit('src-b', '源B', '202', '星际旅人')),
          isTrue,
        );
        await tester.pump();
        expect(find.text('源A'), findsOneWidget);
        expect(find.text('源B'), findsOneWidget);

        // 用户在搜索未结束时选中源A（其标题带 4k 后缀）
        await tester.tap(find.text('源A'));
        await tester.pumpAndSettle();
        expect(firstPick, isNotNull);
        expect(firstPick!.provider, 'src-a');
        expect(firstPick!.title, '星际旅人4k');

        // 弹窗关闭后，后台搜索仍在继续接收剩余源（不被中止）
        expect(
          runs.single.onEvent(_hit('src-c', '源C', '303', '星际旅人')),
          isTrue,
        );

        // 2. 切到 src-a 后标题变成 "星际旅人4k"，用户马上第二次点开换源
        rebuildHost(() {
          activeTitle = firstPick!.title;
          activeProvider = firstPick!.provider;
        });
        await tester.pump();

        await tester.tap(find.text('打开换源'));
        await tester.pump();
        await tester.pump(Motion.base);
        await tester.pump();

        // 复用同一个搜索会话（不发起第二次搜索），搜索框自动清洗为干净片名
        expect(runs, hasLength(1));
        final editable = tester.widget<EditableText>(find.byType(EditableText));
        expect(editable.controller.text, '星际旅人');

        // 之前已搜到的 源B、后台收到的 源C 全部保留展示（当前源 src-a 被自动排除）
        expect(find.text('源A'), findsNothing);
        expect(find.text('源B'), findsOneWidget);
        expect(find.text('源C'), findsOneWidget);

        // 继续实时接收剩余源 源D，并完成搜索落缓存
        expect(
          runs.single.onEvent(_hit('src-d', '源D', '404', '星际旅人')),
          isTrue,
        );
        runs.single.finish();
        await tester.pumpAndSettle();

        expect(find.text('源D'), findsOneWidget);
        final cached = WorkSearchCache.getMemory('星际旅人');
        expect(cached, isNotNull);
        expect(cached!.events.length, 4);
      },
    );

    testWidgets(
      'picking mid-search lets background finish into WorkSearchCache so later reopen hits cache',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 860);
        addTearDown(tester.view.reset);

        final runs = <_ControlledRun>[];
        debugSetSwitchSearchRunner((keyword, onEvent) {
          final run = _ControlledRun(keyword, onEvent);
          runs.add(run);
          return run.completion.future;
        });

        String activeTitle = '深海密码';
        String activeProvider = 'src-0';
        late StateSetter rebuildHost;

        await tester.pumpWidget(
          _host(
            StatefulBuilder(
              builder: (context, setState) {
                rebuildHost = setState;
                return ui.FilledButton(
                  onPressed: () {
                    unawaited(
                      showSourceSwitchDialog(
                        context,
                        title: activeTitle,
                        currentProvider: activeProvider,
                        currentProviderName: activeProvider,
                      ),
                    );
                  },
                  child: const Text('打开换源'),
                );
              },
            ),
          ),
        );

        await tester.tap(find.text('打开换源'));
        await tester.pump();
        await tester.pump(Motion.base);
        await tester.pump();

        runs.single.onEvent(_hit('src-1', '一线源', '1', '深海密码4K'));
        runs.single.onEvent(_hit('src-2', '二线源', '2', '深海密码'));
        await tester.pump();

        // 搜到一半选中一线源
        await tester.tap(find.text('一线源'));
        await tester.pumpAndSettle();

        // 后台跑完剩余源并完成
        expect(
          runs.single.onEvent(_hit('src-3', '三线源', '3', '深海密码')),
          isTrue,
        );
        runs.single.finish();
        await tester.pump();

        // 共享缓存已写入全部 3 个源
        final cached = WorkSearchCache.getMemory('深海密码');
        expect(cached, isNotNull);
        expect(cached!.events.length, 3);

        // 稍后以脏标题 "深海密码4K" 再次打开换源，直接秒中缓存、不重新搜索
        rebuildHost(() {
          activeTitle = '深海密码4K';
          activeProvider = 'src-1';
        });
        await tester.pump();

        await tester.tap(find.text('打开换源'));
        await tester.pumpAndSettle();

        expect(runs, hasLength(1));
        expect(find.byKey(const ValueKey<String>('source-switch-cache-age')), findsOneWidget);
        expect(find.text('一线源'), findsNothing);
        expect(find.text('二线源'), findsOneWidget);
        expect(find.text('三线源'), findsOneWidget);
      },
    );
  });
}

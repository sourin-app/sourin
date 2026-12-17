import 'dart:async';

import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/download_queue.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';

import 'support/ui_shot.dart';

// Exercise the embedded detail buttons used by MediaPage. Only the asynchronous
// core boundary is held; neither page state nor the Toast host is replaced.
void main() {
  late Completer<dynamic> pending;
  late Map<String, dynamic> stored;
  final writes = <Map<String, dynamic>>[];
  final unexpected = <String>[];
  setUpAll(loadRealFonts);
  setUp(() {
    UiPrefs.debugResetForTest();
    writes.clear();
    unexpected.clear();
    stored = {
      'key': 'fixture-feedback:work',
      'provider': 'fixture-feedback',
      'native_id': 'work',
      'title': '反馈示例',
      'favorited': false,
      'following': false,
    };
    SourinCore.debugCallAsyncTransport = (command, args) async {
      switch (command) {
        case 'get_detail':
          return {
            'id': 'work',
            'title': '反馈示例',
            'episodes': [
              {'id': 'episode-1', 'title': '第一集'},
            ],
            'sources': <Object>[],
          };
        case 'get_progress':
          return null;
        case 'list_favorites':
          return [Map<String, dynamic>.from(stored)];
        case 'list_history':
          if (args?['limit'] != 100) unexpected.add(command);
          return <Object>[];
        case 'list_providers':
          return <Object>[];
        case 'set_favorite':
        case 'set_following':
          writes.add({'command': command, ...args!});
          if (writes.length == 1) return pending.future;
          stored = {
            ...stored,
            if (command == 'set_favorite') 'favorited': args['on'],
            if (command == 'set_following') 'following': args['following'],
          };
          return Map<String, dynamic>.from(stored);
        default:
          unexpected.add(command);
          throw StateError('Unexpected detail command: $command');
      }
    };
  });
  tearDown(() async {
    SourinCore.debugCallAsyncTransport = null;
    UiPrefs.debugResetForTest();
    await SourceHealthStore.instance.flush();
    expect(unexpected, isEmpty);
  });

  Finder button(bool follow) =>
      find.byKey(ValueKey('detail-action-${follow ? 'follow' : 'favorite'}'));
  void label(bool follow, bool on) {
    expect(
      find.descendant(
        of: button(follow),
        matching: find.text(follow ? (on ? '追更中' : '追更') : (on ? '已收藏' : '收藏')),
      ),
      findsOneWidget,
    );
  }

  List<String> messages(WidgetTester tester) => tester
      .widgetList<miuix.MiuixSnackbar>(find.byType(miuix.MiuixSnackbar))
      .map((widget) => widget.data.visuals.message)
      .toList();
  Future<void> advance(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  Future<GlobalKey<NavigatorState>> start(WidgetTester tester) async {
    pending = Completer<dynamic>();
    await setShotViewport(tester, const Size(1200, 1000));
    final nav = GlobalKey<NavigatorState>();
    final theme = AppTheme.themeFor(Brightness.light);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        theme: theme,
        builder: (_, child) => AppThemeHost(
          data: theme,
          child: ToastHost(child: child!),
        ),
        home: const Scaffold(body: Text('作品列表')),
      ),
    );
    nav.currentState!.push<void>(
      PageRouteBuilder<void>(
        transitionDuration: const Duration(seconds: 1),
        reverseTransitionDuration: const Duration(seconds: 1),
        pageBuilder: (_, __, ___) => const Scaffold(
          body: DetailPage(
            key: ValueKey('detail:fixture-feedback:work'),
            provider: 'fixture-feedback',
            id: 'work',
            embedded: true,
            compactHeader: true,
          ),
        ),
      ),
    );
    await advance(tester);
    await tester.pump(const Duration(seconds: 1));
    await advance(tester);
    addTearDown(() async {
      if (!pending.isCompleted) {
        pending.complete(Map<String, dynamic>.from(stored));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 4));
    });
    expect(find.text('反馈示例'), findsOneWidget);
    return nav;
  }

  Future<void> openDownloadMenu(WidgetTester tester) async {
    await start(tester);
    DownloadQueue.debugReset();
    addTearDown(DownloadQueue.debugReset);
    // Occupy the only worker slot so the real queue never starts a transfer.
    DownloadQueue.enqueue(const DownloadTask(
      id: 'occupied', title: '', episodeTitle: '', provider: '', mediaId: '',
      episodeId: '', sourceCode: null, fileName: '', state: DownloadState.running,
    ));
    final episodes = [
      for (final line in ['A', 'B', 'C'])
        for (var n = 1; n <= 3; n++)
          Episode(id: '$line$n', title: '第$n集', flag: line),
    ];
    final detail = MediaDetail(id: 'work', title: '反馈示例', episodes: episodes);
    final dynamic state = tester.state(find.byType(DetailPage));
    state.debugSetDetail(detail, episodes: episodes);
    state.debugSetResume(const Progress(
      key: 'history', provider: 'fixture-feedback', nativeId: 'work',
      title: '反馈示例', episodeId: 'B2',
    ));
    await tester.pump();
    final download = find.byKey(const ValueKey('detail-action-download'));
    await tester.ensureVisible(download);
    await tester.tap(download);
    await tester.pumpAndSettle();
    expect(find.text('下载全部集（3 集）'), findsOneWidget);
  }

  testWidgets('下载本集只加入当前集，保留全目录文件名与下载键', (tester) async {
    await openDownloadMenu(tester);
    await tester.tap(find.text('下载本集'));
    await tester.pumpAndSettle();
    final task = DownloadQueue.tasks.value.skip(1).single;
    expect(task.id, 'fixture-feedback:work:B2');
    expect(task.fileName, '第05集 第2集');
    expect(messages(tester), ['已将本集加入下载队列']);
  });

  for (final changed in [false, true]) {
    testWidgets('下载全部只确认本线路的三集，确认期间变更线路 $changed', (tester) async {
      await openDownloadMenu(tester);
      await tester.tap(find.text('下载全部集（3 集）'));
      await tester.pumpAndSettle();
      expect(find.text('将当前线路的 3 集加入下载队列，可随时取消。'), findsOneWidget);
      if (changed) {
        final dynamic state = tester.state(find.byType(DetailPage));
        state.debugSetResume(const Progress(
          key: 'history', provider: 'fixture-feedback', nativeId: 'work',
          title: '反馈示例', episodeId: 'C2',
        ));
        await tester.pump();
      }
      await tester.tap(find.text('下载 3 集'));
      await tester.pumpAndSettle();
      final jobs = DownloadQueue.tasks.value.skip(1);
      if (changed) {
        expect(jobs, isEmpty);
        expect(messages(tester), ['播放源或线路已变化，请重新选择下载内容']);
      } else {
        expect(jobs.map((job) => job.episodeId), ['B1', 'B2', 'B3']);
        expect(jobs.map((job) => job.fileName), ['第04集 第1集', '第05集 第2集', '第06集 第3集']);
        expect(messages(tester), ['已加入 3 集到下载队列']);
      }
    });
  }

  for (final follow in [false, true]) {
    final action = follow ? 'follow' : 'favorite';
    for (final initiallyOn in [false, true]) {
      testWidgets(
        '$action busy failure rolls back and original button retries from $initiallyOn',
        (tester) async {
          stored['favorited'] = follow ? true : initiallyOn;
          stored['following'] = follow ? initiallyOn : true;
          await start(tester);
          label(follow, initiallyOn);
          label(!follow, true);
          await tester.ensureVisible(button(follow));
          await tester.tap(button(follow));
          await advance(tester);
          label(follow, !initiallyOn);
          expect(writes, hasLength(1));
          pending.completeError(
            SourinCoreException('写入收藏失败: database is locked', 'other'),
          );
          await advance(tester);
          label(follow, initiallyOn);
          label(!follow, true);
          expect(messages(tester), ['数据暂时忙，请稍后重试']);
          await tester.pump(const Duration(seconds: 4));
          await tester.tap(button(follow));
          await advance(tester);
          expect(writes, hasLength(2));
          expect(writes[1], writes[0]);
          label(follow, !initiallyOn);
          label(!follow, true);
          expect(stored[follow ? 'following' : 'favorited'], !initiallyOn);
          expect(stored[follow ? 'favorited' : 'following'], isTrue);
          expect(messages(tester), [
            follow
                ? (initiallyOn ? '已关闭追更' : '已开启追更')
                : (initiallyOn ? '已取消收藏' : '已收藏'),
          ]);
          expect(tester.takeException(), isNull);
        },
      );
    }
    for (final covered in [false, true]) {
      for (final failure in [false, true]) {
        testWidgets(
          '$action ${failure ? 'failure' : 'success'} after ${covered ? 'cover' : 'exit'} does not leak a toast',
          (tester) async {
            final nav = await start(tester);
            await tester.ensureVisible(button(follow));
            await tester.tap(button(follow));
            await tester.pump();
            expect(writes, hasLength(1));
            if (covered) {
              nav.currentState!.push<void>(
                MaterialPageRoute<void>(
                  builder: (_) => const Scaffold(body: Text('其他设置')),
                ),
              );
            } else {
              nav.currentState!.pop();
            }
            await tester.pump(const Duration(milliseconds: 20));
            expect(
              find.byType(DetailPage, skipOffstage: false),
              findsOneWidget,
            );
            if (failure) {
              pending.completeError(StateError('owned delayed write failure'));
            } else {
              pending.complete({
                ...stored,
                follow ? 'following' : 'favorited': true,
              });
            }
            await advance(tester);
            expect(messages(tester), isEmpty);
            await tester.pump(const Duration(seconds: 1));
            expect(find.text(covered ? '其他设置' : '作品列表'), findsOneWidget);
            expect(messages(tester), isEmpty);
            if (covered) {
              nav.currentState!.pop();
              await tester.pumpAndSettle();
              label(follow, !failure);
              label(!follow, false);
            }
            expect(tester.takeException(), isNull);
          },
        );
      }
    }
    testWidgets('$action unexpected failure shows a short retry message', (
      tester,
    ) async {
      await start(tester);
      await tester.ensureVisible(button(follow));
      await tester.tap(button(follow));
      await tester.pump();
      pending.completeError(StateError('private diagnostic detail'));
      await advance(tester);
      label(follow, false);
      expect(messages(tester), [follow ? '追更操作没有完成，请重试' : '收藏操作没有完成，请重试']);
      expect(tester.takeException(), isNull);
    });
  }
}

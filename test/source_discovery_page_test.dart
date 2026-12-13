import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' show SemanticsAction;

import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/semantics.dart' show SemanticsNode;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/source_discovery_page.dart';
import 'package:sourin_spike/ui/settings/global_proxy_settings_page.dart';
import 'package:sourin_spike/ui/widgets/proxy_panel.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/source_pan_badge.dart';

Map<String, dynamic> _snapshot({
  bool automatic = false,
  bool running = false,
  bool installed = false,
  bool unread = true,
  bool tokenConfigured = false,
  int lastScan = 100,
}) => {
  'automatic': automatic,
  'running': running,
  'tokenConfigured': tokenConfigured,
  'lastScan': lastScan,
  'candidates': [
    {
      'id': 'ready',
      'name': 'Synthetic catalog',
      'repository': 'fixture/public-config',
      'status': 'ready',
      'message': '分类与内容接口校验通过',
      'installed': installed,
      if (installed) 'providerId': 'github-ready',
    },
  ],
  'notices': [
    {'at': lastScan, 'text': '发现 1 个可启用的候选', 'unread': unread},
  ],
};

void _transport(
  Future<dynamic> Function(String, Map<String, dynamic>?) transport,
) {
  SourceDiscoveryService.current.value = null;
  SourinCore.debugCallAsyncTransport = transport;
  addTearDown(() {
    SourinCore.debugCallAsyncTransport = null;
    SourceDiscoveryService.current.value = null;
  });
}

Future<void> _showDiscovery(
  WidgetTester t, {
  VoidCallback? onChanged,
  Size size = const Size(1280, 1100),
}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  final theme = AppTheme.themeFor(Brightness.light);
  await t.pumpWidget(MaterialApp(
    theme: theme,
    builder: (_, child) => AppThemeHost(data: theme, child: child!),
    home: Scaffold(body: SourceDiscoveryPage(onSourcesChanged: onChanged)),
  ));
  await t.pump();
}

bool _automatic(WidgetTester t) => t.widget<miuix.MiuixSwitchPreference>(
  find.byType(miuix.MiuixSwitchPreference),
).value;

void main() {
  testWidgets('discovery marks only drive adapters and keeps raw APIs hidden', (t) async {
    final repository = 'fixture/${'long-name-' * 12}';
    final calls = <String>[];
    _transport((command, args) async {
      calls.add(command);
      return {
        'candidates': [
          {
            'id': 'drive',
            'name': '分享库',
            'repository': repository,
            'api': 'csp_PanWebShare',
            'status': 'ready',
          },
          {'id': 'video', 'name': '夸克网盘', 'api': 'csp_XBPQ', 'status': 'ready'},
          {'id': 'tool', 'name': '账号', 'api': 'csp_Config', 'status': 'panAccounts'},
        ],
      };
    });
    await _showDiscovery(t, size: const Size(360, 1600));
    await t.pumpAndSettle();
    expect(find.text('分享库'), findsOneWidget);
    expect(find.text('夸克网盘'), findsOneWidget);
    expect(find.textContaining('csp_'), findsNothing);
    final badge = find.byType(SourcePanBadge);
    expect(t.widget<SourcePanBadge>(badge).label, '网盘');
    final origin = find.text('来自 GitHub · $repository');
    expect(t.widget<Text>(origin).overflow, TextOverflow.ellipsis);
    expect(t.getRect(badge).right, lessThanOrEqualTo(t.getRect(origin).left));
    expect(t.getRect(origin).right, lessThanOrEqualTo(360));
    expect(calls, ['source_discovery_status']);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('GitHub token is obscured, saved, cleared from the editor and removable', (t) async {
    var configured = false;
    final calls = <String>[];
    _transport((command, args) async {
      calls.add(command);
      if (command == 'source_discovery_token_save') {
        expect(args, {'token': 'fixture_token'});
        configured = true;
      } else if (command == 'source_discovery_token_clear') {
        configured = false;
      }
      return _snapshot(tokenConfigured: configured);
    });
    await _showDiscovery(t);
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('github-token-configure')));
    await t.pumpAndSettle();
    final input = find.byKey(const ValueKey('github-token-input'));
    expect(t.widget<ui.TextField>(input).obscureText, isTrue);
    await t.enterText(input, ' fixture_token ');
    await t.tap(find.byKey(const ValueKey('github-token-save')));
    await t.pumpAndSettle();
    expect(find.text('已配置 Token'), findsOneWidget);
    expect(input, findsNothing);
    await t.tap(find.byKey(const ValueKey('github-token-configure')));
    await t.pumpAndSettle();
    expect(t.widget<ui.TextField>(input).controller!.text, isEmpty);
    await t.tap(find.byKey(const ValueKey('github-token-clear')));
    await t.pumpAndSettle();
    expect(find.text('未配置 Token'), findsOneWidget);
    expect(calls.where((s) => s == 'source_discovery_token_save'), hasLength(1));
    expect(calls.where((s) => s == 'source_discovery_token_clear'), hasLength(1));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('rejected replacement preserves saved token state and shows the reason', (t) async {
    _transport((command, args) async {
      if (command == 'source_discovery_token_save') {
        throw SourinCoreException('GitHub Token 无效或已过期（HTTP 401）', 'other');
      }
      return _snapshot(tokenConfigured: true);
    });
    await _showDiscovery(t);
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('github-token-configure')));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const ValueKey('github-token-input')), 'fixture_bad');
    await t.tap(find.byKey(const ValueKey('github-token-save')));
    await t.pumpAndSettle();
    expect(find.textContaining('HTTP 401'), findsOneWidget);
    expect(find.text('已配置 Token'), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('discovery shows missing configuration separately from request failures', (t) async {
    _transport((command, args) async {
      expect(command, 'source_discovery_status');
      return {
        'candidates': [
          {'id': 'csp', 'name': '盘搜', 'status': 'needsConfiguration', 'message': '缺少搜索接口地址'},
          {'id': 'remote', 'name': '远程源', 'status': 'failed', 'message': '上游请求失败'},
        ],
      };
    });
    await _showDiscovery(t);
    await t.pumpAndSettle();
    expect(find.textContaining('校验失败 1 · 待配置 1'), findsOneWidget);
    expect(find.text('缺少搜索接口地址'), findsOneWidget);
    final pending = find.widgetWithText(ui.FilledButton, '待配置');
    expect(pending, findsOneWidget);
    expect(t.widget<ui.FilledButton>(pending).onPressed, isNull);
    final failed = find.widgetWithText(ui.FilledButton, '校验失败');
    expect(failed, findsOneWidget);
    expect(t.widget<ui.FilledButton>(failed).onPressed, isNull);
    expect(find.text('上游请求失败'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  for (final input in ['touch drag', 'mouse wheel', 'accessibility action']) {
    testWidgets(
      'discovery scrolls 50 candidates with $input and enables only the last',
      (t) async {
        final candidates = <Map<String, dynamic>>[
          for (var i = 0; i < 50; i++)
            {
              'id': 'source-$i',
              'name': 'Fixture source $i',
              'repository': 'fixture/public-config',
              'status': i == 49 ? 'ready' : 'failed',
              'message': 'Fixture status',
            },
        ];
        var sourceChanges = 0;
        final enabled = <String>[];
        _transport((command, args) async {
          if (command == 'source_discovery_enable') {
            enabled.add(args!['id'] as String);
            candidates.last['installed'] = true;
            candidates.last['providerId'] = 'github-source-49';
          }
          return {..._snapshot(), 'candidates': candidates};
        });

        await _showDiscovery(
          t,
          onChanged: () => sourceChanges++,
          size: input == 'touch drag'
              ? const Size(1280, 1100)
              : const Size(1280, 800),
        );
        await t.pumpAndSettle();
        final enable = find.widgetWithText(ui.FilledButton, '启用');
        expect(enable.hitTestable(), findsNothing);

        final scrollView = find.byType(CustomScrollView);
        expect(scrollView, findsOneWidget);
        final position = t.state<ScrollableState>(find.byType(Scrollable)).position;
        for (var i = 0; i < 25 && enable.hitTestable().evaluate().isEmpty; i++) {
          final before = position.pixels;
          if (input == 'accessibility action') {
            final owner = t.binding.renderViews.single.owner!.semanticsOwner!;
            final scrollNodes = <SemanticsNode>[];
            void visit(SemanticsNode node) {
              if (!node.isMergedIntoParent &&
                  node.getSemanticsData().hasAction(
                    SemanticsAction.scrollToOffset,
                  )) {
                scrollNodes.add(node);
              }
              node.visitChildren((child) {
                visit(child);
                return true;
              });
            }

            visit(owner.rootSemanticsNode!);
            final scrollNode = scrollNodes.single;
            final data = scrollNode.getSemanticsData();
            expect(
              data.hasAction(SemanticsAction.scrollUp) ||
                  data.hasAction(SemanticsAction.scrollDown),
              isTrue,
            );
            expect(data.scrollPosition, closeTo(before, 1));
            expect(data.scrollExtentMax, closeTo(position.maxScrollExtent, 1));
            final target = (before + 600).clamp(before, data.scrollExtentMax!);
            owner.performAction(
              scrollNode.id,
              SemanticsAction.scrollToOffset,
              Float64List.fromList([0, target.toDouble()]),
            );
          } else if (input == 'mouse wheel') {
            await t.sendEventToBinding(
              PointerScrollEvent(
                position: t.getCenter(scrollView),
                scrollDelta: const Offset(0, 600),
              ),
            );
          } else {
            await t.drag(scrollView, const Offset(0, -750));
          }
          await t.pumpAndSettle();
          expect(position.pixels, greaterThan(before));
        }
        expect(find.text('Fixture source 49').hitTestable(), findsOneWidget);
        expect(enable.hitTestable(), findsOneWidget);
        expect(enabled, isEmpty);

        await t.tap(enable.hitTestable());
        await t.pumpAndSettle();
        expect(enabled, ['source-49']);
        expect(sourceChanges, 1);
        expect(SourceDiscoveryService.current.value!.candidates.last.installed, isTrue);
        await t.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  final actions = <String, Future<DiscoverySnapshot> Function()>{
    'configure': () => SourceDiscoveryService.configure(true),
    'scan': SourceDiscoveryService.scan,
    'enable': () => SourceDiscoveryService.enable('ready'),
    'read': SourceDiscoveryService.markRead,
    'token_save': () => SourceDiscoveryService.saveToken('fixture_token'),
    'token_clear': SourceDiscoveryService.clearToken,
  };
  for (final action in actions.entries) {
    for (final statusDuringAction in [false, true]) {
      test(
        'discovery late status ${statusDuringAction ? 'during' : 'before'} ${action.key} cannot undo its result',
        () async {
          final oldStatus = Completer<dynamic>();
          final mutation = Completer<dynamic>();
          final oldData = _snapshot(running: action.key == 'scan');
          final updatedData = _snapshot(
            tokenConfigured: action.key == 'token_save',
            automatic: action.key == 'configure',
            installed: action.key == 'enable',
            unread: action.key != 'read',
            lastScan: action.key == 'scan' ? 200 : 100,
          );
          _transport((command, args) {
            if (command == 'source_discovery_status') return oldStatus.future;
            expect(command, 'source_discovery_${action.key}');
            return mutation.future;
          });
          late Future<DiscoverySnapshot> pendingStatus;
          if (!statusDuringAction) pendingStatus = SourceDiscoveryService.refresh();
          final pendingAction = action.value();
          if (statusDuringAction) pendingStatus = SourceDiscoveryService.refresh();
          mutation.complete(updatedData);
          final accepted = await pendingAction;
          oldStatus.complete(oldData);
          await pendingStatus;
          expect(SourceDiscoveryService.current.value, same(accepted));
        },
      );
    }
  }

  test('discovery refresh after a save does not reuse the pre-save read', () async {
    final oldStatus = Completer<dynamic>();
    var statusCalls = 0;
    _transport((command, args) async {
      if (command == 'source_discovery_status') {
        statusCalls++;
        if (statusCalls == 1) return oldStatus.future;
      }
      return _snapshot(automatic: true);
    });
    final oldRead = SourceDiscoveryService.refresh();
    await SourceDiscoveryService.configure(true);
    final freshRead = SourceDiscoveryService.refresh();
    oldStatus.complete(_snapshot());
    await Future.wait([oldRead, freshRead]);
    expect(statusCalls, 2);
    expect(SourceDiscoveryService.current.value!.automatic, isTrue);
  });

  testWidgets('discovery saves from reopened pages reach the backend in user order', (t) async {
    final firstSave = Completer<void>();
    var persistedAutomatic = false;
    final sent = <bool>[];
    _transport((command, args) async {
      if (command == 'source_discovery_configure') {
        final automatic = args!['automatic'] as bool;
        sent.add(automatic);
        if (sent.length == 1) await firstSave.future;
        persistedAutomatic = automatic;
      }
      return _snapshot(automatic: persistedAutomatic);
    });
    t.view.physicalSize = const Size(1280, 1100);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final theme = AppTheme.themeFor(Brightness.light);
    await t.pumpWidget(MaterialApp(
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: const Scaffold(body: SourceDiscoveryEntry()),
    ));
    await t.pumpAndSettle();
    await t.tap(find.text('GitHub 源发现'));
    await t.pumpAndSettle();
    await t.tap(find.text('每天自动发现'));
    await t.pumpAndSettle();
    await t.tap(find.text('保存设置'));
    await t.pump();

    // Pop the actual route while its save is held, then create another page.
    await t.tap(find.byKey(const ValueKey('page-header-back')));
    await t.pumpAndSettle();
    await t.tap(find.text('GitHub 源发现'));
    await t.pumpAndSettle();
    await t.tap(find.text('保存设置'));
    await t.pump();
    final sentBeforeFirstSettled = List<bool>.of(sent);

    firstSave.complete();
    await t.pumpAndSettle();
    final displayedAutomatic = _automatic(t);
    await t.pumpWidget(const SizedBox.shrink());
    expect(sentBeforeFirstSettled, [true], reason: 'the second page must queue its write');
    expect(sent, [true, false]);
    expect(persistedAutomatic, isFalse, reason: 'backend writes must follow user intent order');
    expect(SourceDiscoveryService.current.value!.automatic, isFalse);
    expect(displayedAutomatic, isFalse);
    expect(t.takeException(), isNull);
  });

  test('discovery failed mutation does not block the next queued save', () async {
    final firstSave = Completer<dynamic>();
    final sent = <bool>[];
    _transport((command, args) async {
      expect(command, 'source_discovery_configure');
      sent.add(args!['automatic'] as bool);
      if (sent.length == 1) return await firstSave.future;
      return _snapshot();
    });
    final first = SourceDiscoveryService.configure(true);
    final failure = expectLater(first, throwsA(isA<SourinCoreException>()));
    final second = SourceDiscoveryService.configure(false);
    await Future<void>.delayed(Duration.zero);
    final sentBeforeFirstSettled = List<bool>.of(sent);
    firstSave.completeError(SourinCoreException('第一次保存失败', 'other'));
    await failure;
    final saved = await second;
    expect(sentBeforeFirstSettled, [true]);
    expect(sent, [true, false]);
    expect(saved.automatic, isFalse);
    expect(SourceDiscoveryService.current.value, same(saved));
  });

  testWidgets('discovery initial status preserves an edited automatic draft', (t) async {
    final status = Completer<dynamic>();
    _transport((command, args) => status.future);
    await _showDiscovery(t);
    await t.tap(find.text('每天自动发现'));
    await t.pump();
    status.complete(_snapshot());
    await t.pumpAndSettle();
    expect(_automatic(t), isTrue);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('discovery unedited automatic switch follows refreshed settings', (t) async {
    var automatic = false;
    _transport((command, args) async => _snapshot(automatic: automatic));
    await _showDiscovery(t);
    await t.pumpAndSettle();
    automatic = true;
    await SourceDiscoveryService.refresh();
    await t.pumpAndSettle();
    expect(_automatic(t), isTrue);
    await t.pumpWidget(const SizedBox.shrink());
  });

  for (final savedAutomatic in [false, true]) {
    testWidgets('discovery failed save restores confirmed automatic=$savedAutomatic', (t) async {
      final configured = <bool>[];
      _transport((command, args) async {
        if (command == 'source_discovery_configure') {
          configured.add(args!['automatic'] as bool);
          throw SourinCoreException('保存发现设置失败', 'other');
        }
        return _snapshot(automatic: savedAutomatic);
      });
      await _showDiscovery(t);
      await t.pumpAndSettle();
      await t.tap(find.text('每天自动发现'));
      await t.pumpAndSettle();
      await t.tap(find.text('保存设置'));
      await t.pumpAndSettle();
      expect(configured, [!savedAutomatic]);
      expect(_automatic(t), savedAutomatic);
      expect(find.text('保存发现设置失败'), findsOneWidget);
      expect(SourceDiscoveryService.current.value!.automatic, savedAutomatic);
      await t.pumpWidget(const SizedBox.shrink());
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('discovery ignores an old poll failure after saving successfully', (t) async {
    final poll = Completer<dynamic>();
    var statusCalls = 0;
    _transport((command, args) async {
      if (command == 'source_discovery_status') {
        statusCalls++;
        if (statusCalls > 1) return poll.future;
        return _snapshot(running: true);
      }
      return _snapshot();
    });
    await _showDiscovery(t);
    await t.pump(const Duration(seconds: 5));
    await t.tap(find.text('保存设置'));
    await t.pump();
    poll.completeError(SourinCoreException('过期的状态读取失败', 'network'));
    await t.pumpAndSettle();
    expect(statusCalls, 2);
    expect(find.text('过期的状态读取失败'), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
    expect(t.takeException(), isNull);
  });

  testWidgets('discovery successful enable still notifies its owner after page disposal', (t) async {
    final enable = Completer<dynamic>();
    var changed = 0;
    var statusCalls = 0;
    _transport((command, args) async {
      if (command == 'source_discovery_enable') return enable.future;
      statusCalls++;
      return _snapshot();
    });
    await _showDiscovery(t, onChanged: () => changed++);
    await t.pumpAndSettle();
    await t.ensureVisible(find.text('启用'));
    await t.tap(find.text('启用'));
    await t.pump();
    await t.pumpWidget(const SizedBox.shrink());
    enable.complete(_snapshot(installed: true));
    await t.pump();
    await t.pump(const Duration(seconds: 6));
    expect(changed, 1);
    expect(SourceDiscoveryService.current.value!.candidates.single.installed, isTrue);
    expect(statusCalls, 1, reason: 'disposing the page cancels its polling timer');
    expect(t.takeException(), isNull);
  });

  testWidgets('discovery disposed poll failure does not require a cached snapshot', (t) async {
    final poll = Completer<dynamic>();
    var statusCalls = 0;
    _transport((command, args) async {
      statusCalls++;
      if (statusCalls == 1) return _snapshot(running: true);
      return await poll.future;
    });
    await _showDiscovery(t);
    await t.pump(const Duration(seconds: 5));
    await t.pumpWidget(const SizedBox.shrink());
    SourceDiscoveryService.current.value = null;
    poll.completeError(SourinCoreException('状态读取失败', 'network'));
    await t.pump();
    await t.pump(const Duration(seconds: 6));
    expect(statusCalls, 2);
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'discovery stays pending until explicit enable and displays origin and messages',
    (t) async {
      var installed = false;
      var read = false;
      var changed = 0;
      final calls = <String>[];
      final configureCalls = <Map<String, dynamic>>[];
      Map<String, dynamic> snapshot() => {
        'automatic': false,
        'running': false,
        'candidates': [
          {
            'id': 'ready',
            'name': 'Synthetic catalog',
            'repository': 'fixture/public-config',
            'status': 'ready',
            'message': '分类与内容接口校验通过',
            'installed': installed,
            if (installed) 'providerId': 'github-ready',
          },
          {
            'id': 'failed',
            'name': 'Unsupported fixture',
            'repository': 'fixture/public-config',
            'status': 'unsupported',
            'message': '暂不支持此校验类型',
          },
        ],
        'notices': [
          {'at': 100, 'text': '发现 1 个可启用的候选', 'unread': !read},
        ],
      };
      SourceDiscoveryService.current.value = null;
      ProxyCache.reset();
      SourinCore.debugCallAsyncTransport = (command, args) async {
        calls.add(command);
        if (command == 'global_proxy_migration_choices') return <dynamic>[];
        if (command == 'list_proxy_configs') return <String, dynamic>{};
        if (command == 'has_proxy_password') return {'has': false};
        if (command == 'system_proxy_hint') return {'hint': null};
        if (command == 'source_discovery_configure') {
          configureCalls.add(Map<String, dynamic>.from(args!));
        }
        if (command == 'source_discovery_enable') {
          expect(args!['id'], 'ready');
          installed = true;
        }
        if (command == 'source_discovery_read') read = true;
        return snapshot();
      };
      addTearDown(() {
        SourinCore.debugCallAsyncTransport = null;
        SourceDiscoveryService.current.value = null;
        ProxyCache.reset();
      });
      t.view.physicalSize = const Size(1280, 1100);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final theme = AppTheme.themeFor(Brightness.light);
      await t.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: Scaffold(
            body: SourceDiscoveryPage(onSourcesChanged: () => changed++),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(calls, ['source_discovery_status']);
      expect(find.byType(miuix.MiuixTextField), findsNothing);
      final proxyEntry = find.ancestor(
        of: find.text('全局代理设置'),
        matching: find.byType(miuix.MiuixButton),
      );
      expect(proxyEntry, findsOneWidget);
      expect(find.byType(miuix.MiuixSwitchPreference), findsOneWidget);
      expect(find.byType(miuix.MiuixButton), findsWidgets);
      expect(find.byType(miuix.MiuixCard), findsWidgets);
      expect(find.text('发现 1 个可启用的候选'), findsOneWidget);
      await t.tap(proxyEntry);
      await t.pumpAndSettle();
      expect(find.byType(GlobalProxySettingsPage), findsOneWidget);
      expect(
        t.widget<ProxyPanel>(find.byType(ProxyPanel)).providerId,
        SourinApi.globalProxyProvider,
      );
      Navigator.of(t.element(find.byType(GlobalProxySettingsPage))).pop();
      await t.pumpAndSettle();
      await t.tap(find.text('发现并校验'));
      await t.pumpAndSettle();
      expect(calls.where((c) => c == 'source_discovery_enable'), isEmpty);
      expect(
        calls,
        containsAllInOrder([
          'source_discovery_configure',
          'source_discovery_scan',
        ]),
      );
      expect(configureCalls, [
        <String, dynamic>{'automatic': false},
      ]);
      await t.ensureVisible(find.text('启用'));
      await t.tap(find.text('启用'));
      await t.pumpAndSettle();
      expect(changed, 1);
      expect(installed, isTrue);
      expect(find.text('已加入源页面'), findsOneWidget);
      await t.ensureVisible(find.text('全部已读'));
      await t.tap(find.text('全部已读'));
      await t.pumpAndSettle();
      expect(read, isTrue);
      expect(find.text('消息 · 0 条未读'), findsOneWidget);
      installed = false;
      final removed = snapshot();
      (removed['candidates'] as List).first['providerId'] = 'github-ready';
      SourceDiscoveryService.current.value = DiscoverySnapshot(removed);
      await t.pumpAndSettle();
      expect(
        find.text('启用'),
        findsOneWidget,
        reason: 'A removed source must offer manual reinstall',
      );
      await t.ensureVisible(find.text('启用'));
      await t.tap(find.text('启用'));
      await t.pumpAndSettle();
      expect(
        changed,
        2,
        reason: 'Removing a source keeps provenance but allows reinstall',
      );
      await t.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: GithubSourceOrigin(providerId: 'github-ready')),
        ),
      );
      expect(find.text('来自 GitHub · fixture/public-config'), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );
}

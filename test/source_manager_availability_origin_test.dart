import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/home_failure_retry.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/source_manager_page.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/plugin_speedtest.dart';
import 'package:sourin_spike/ui/widgets/source_origin_badge.dart';

class _SourceManagerHarness {
  _SourceManagerHarness({
    required this.providers,
    required this.origins,
    this.availabilityById = const {},
    this.demoSource = '// demo plugin source\nfunction home() { return []; }\n',
  }) {
    for (final p in providers) {
      enabledById[p['id']! as String] = (p['enabled'] as bool?) ?? true;
    }
  }

  final List<Map<String, Object?>> providers;
  final List<Map<String, Object?>> origins;
  final Map<String, Map<String, Object?>> availabilityById;
  final String demoSource;

  final Map<String, bool> enabledById = <String, bool>{};
  final List<Map<String, Object?>> enabledWrites = <Map<String, Object?>>[];
  final List<String> readPluginFiles = <String>[];
  final List<List<String>> checkCalls = <List<String>>[];
  int notifications = 0;

  void install() {
    SourinCore.debugCallAsyncTransport = (command, args) async {
      final map = args ?? const <String, dynamic>{};
      switch (command) {
        case 'list_providers':
          return providers
              .map(
                (p) => <String, Object?>{
                  ...p,
                  'enabled': enabledById[p['id']! as String] ?? true,
                },
              )
              .toList(growable: false);
        case 'source_catalog_get':
          return <String, Object?>{
            'origins': origins,
            'groups': const <Object?>[],
          };
        case 'source_discovery_status':
          return const <String, Object?>{};
        case 'set_provider_enabled':
          final id = map['id'] as String;
          final enabled = map['enabled'] as bool;
          enabledWrites.add({'id': id, 'enabled': enabled});
          if (!enabledById.containsKey(id)) return false;
          enabledById[id] = enabled;
          return true;
        case 'check_sources_availability':
          final ids =
              (map['ids'] as List?)?.cast<String>().toList() ??
              providers.map((p) => p['id']! as String).toList();
          checkCalls.add(ids);
          return ids.map((id) {
            final preset = availabilityById[id];
            if (preset != null) {
              return <String, Object?>{
                ...preset,
                'id': id,
                'enabled': enabledById[id] ?? false,
              };
            }
            return <String, Object?>{
              'id': id,
              'name': id,
              'status': 'available',
              'reachable': true,
              'latency_ms': 95,
              'enabled': enabledById[id] ?? true,
            };
          }).toList(growable: false);
        case 'read_plugin':
          final file = map['file'] as String;
          readPluginFiles.add(file);
          return demoSource;
        default:
          throw StateError('Unexpected command: $command');
      }
    };
  }
}

Map<String, Object?> _providerJson({
  required String id,
  required String name,
  String kind = 'tvbox',
  bool enabled = true,
  bool working = true,
  bool vod = true,
  bool catalogOnly = false,
  String? brokenReason,
}) => <String, Object?>{
  'id': id,
  'name': name,
  'kind': kind,
  'enabled': enabled,
  'working': working,
  if (brokenReason != null) 'brokenReason': brokenReason,
  'capabilities': <String, Object?>{
    'vod': vod,
    'search': vod && !catalogOnly,
    'catalog_only': catalogOnly,
  },
};

Future<void> _mountPage(
  WidgetTester tester,
  _SourceManagerHarness harness, {
  Size size = const Size(1280, 900),
  Brightness brightness = Brightness.light,
  HomeFailureRetry? onRetryHomeFailures,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  harness.install();
  final theme = AppTheme.themeFor(brightness);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      builder: (_, child) => ToastHost(
        child: AppThemeHost(data: theme, child: child!),
      ),
      home: AppScaffold(
        child: SourceManagerPage(
          onSourcesChanged: () => harness.notifications++,
          onImportTvbox: () async {},
          onPasteJs: () async {},
          onEditProvider: (_) async {},
          onConfigureProvider: (_) async {},
          onRemoveProvider: (_) async {},
          onRetryHomeFailures: onRetryHomeFailures,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _unmountPage(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    SourceDiscoveryService.current.value = null;
    SourinApi.debugCheckSourcesAvailability = null;
  });

  tearDown(() {
    SourinCore.debugCallAsyncTransport = null;
    SourinApi.debugCheckSourcesAvailability = null;
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    SourceDiscoveryService.current.value = null;
  });

  testWidgets(
    'availability dialog checks statuses, filters, toggles rows, runs batch actions safely, and updates card badges',
    (tester) async {
      final harness = _SourceManagerHarness(
        providers: [
          _providerJson(id: 'src-ok-on', name: '畅看影视', enabled: true),
          _providerJson(id: 'src-ok-off', name: '极速影院', enabled: false),
          _providerJson(id: 'src-bad', name: '失效线路', enabled: true),
          _providerJson(id: 'src-login', name: '会员站', enabled: true),
          _providerJson(
            id: 'csp-douban',
            name: '豆瓣推荐',
            kind: 'builtin',
            enabled: true,
            catalogOnly: true,
          ),
          _providerJson(
            id: 'demo',
            name: '示例插件',
            kind: 'js',
            enabled: false,
          ),
        ],
        origins: [
          {
            'id': 'sub-fan',
            'name': '',
            'kind': 'tvbox',
            'primaryUrl': 'https://cdn.example.com/fan/tv.json',
            'providerIds': ['src-ok-on', 'src-ok-off', 'src-bad', 'src-login'],
          },
        ],
        availabilityById: {
          'src-ok-on': {
            'name': '畅看影视',
            'status': 'available',
            'reachable': true,
            'latency_ms': 120,
          },
          'src-ok-off': {
            'name': '极速影院',
            'status': 'available',
            'reachable': true,
            'latency_ms': 88,
          },
          'src-bad': {
            'name': '失效线路',
            'status': 'unavailable',
            'reachable': false,
            'reason': 'HTTP 503 服务不可用',
          },
          'src-login': {
            'name': '会员站',
            'status': 'login_required',
            'reachable': false,
            'reason': '需要登录 Cookie',
          },
          'csp-douban': {
            'name': '豆瓣推荐',
            'status': 'catalog_only',
            'reachable': true,
            'catalog_only': true,
          },
          'demo': {
            'name': '示例插件',
            'status': 'demo_readonly',
            'reachable': false,
          },
        },
      );

      await _mountPage(tester, harness);

      await tester.tap(find.byKey(const ValueKey('source-availability-check')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('source-availability-dialog')),
        findsOneWidget,
      );
      expect(harness.checkCalls, hasLength(1));

      // Verify summary counts across all five categories.
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('availability-stat-available')),
          matching: find.text('可用 2'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('availability-stat-unavailable')),
          matching: find.text('不可用 1'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('availability-stat-loginRequired')),
          matching: find.text('需登录 1'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('availability-stat-catalogOnly')),
          matching: find.text('推荐榜单 1'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('availability-stat-demoReadonly')),
          matching: find.text('示例只读 1'),
        ),
        findsOneWidget,
      );

      // Demo row in dialog is strictly read-only.
      final demoRowSwitch = tester.widget<ui.Switch>(
        find.byKey(const ValueKey('availability-switch-demo')),
      );
      expect(demoRowSwitch.value, isFalse);
      expect(demoRowSwitch.onChanged, isNull);
      expect(
        find.byKey(const ValueKey('availability-view-demo-demo')),
        findsOneWidget,
      );

      // Filter chips filter rows cleanly.
      await tester.tap(
        find.byKey(const ValueKey('availability-filter-unavailable')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('availability-row-src-bad')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('availability-row-src-ok-on')),
        findsNothing,
      );

      await tester.tap(
        find.byKey(const ValueKey('availability-filter-loginRequired')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('availability-row-src-login')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('availability-row-src-bad')),
        findsNothing,
      );

      await tester.tap(find.byKey(const ValueKey('availability-filter-all')));
      await tester.pumpAndSettle();

      // Single-row instant toggle updates backend immediately.
      await tester.tap(
        find.byKey(const ValueKey('availability-switch-src-ok-on')),
      );
      await tester.pumpAndSettle();
      expect(harness.enabledById['src-ok-on'], isFalse);
      expect(harness.enabledWrites.last, {'id': 'src-ok-on', 'enabled': false});

      // Batch "停用不可用源" disables unavailable only, keeping Douban intact.
      await tester.tap(
        find.byKey(const ValueKey('availability-disable-unavailable')),
      );
      await tester.pumpAndSettle();
      expect(harness.enabledById['src-bad'], isFalse);
      expect(harness.enabledById['csp-douban'], isTrue);
      expect(harness.enabledById['demo'], isFalse);
      expect(find.text('已停用 1 个不可用源'), findsOneWidget);

      // Re-enable src-bad via single toggle to verify "仅启用可用源" disables it again
      // while enabling both available sources, leaving Douban enabled and demo disabled.
      await tester.tap(
        find.byKey(const ValueKey('availability-switch-src-bad')),
      );
      await tester.pumpAndSettle();
      expect(harness.enabledById['src-bad'], isTrue);

      await tester.tap(
        find.byKey(const ValueKey('availability-enable-only-available')),
      );
      await tester.pumpAndSettle();

      expect(harness.enabledById['src-ok-on'], isTrue);
      expect(harness.enabledById['src-ok-off'], isTrue);
      expect(harness.enabledById['src-bad'], isFalse);
      expect(harness.enabledById['csp-douban'], isTrue);
      expect(harness.enabledById['demo'], isFalse);
      expect(
        harness.enabledWrites.where((w) => w['id'] == 'demo'),
        isEmpty,
      );
      expect(
        harness.enabledWrites.where((w) => w['id'] == 'csp-douban'),
        isEmpty,
      );
      expect(find.text('已启用 2 个可用源，停用 1 个不可用源'), findsOneWidget);

      // Close dialog and confirm cards reflect SourceAvailabilityStore statuses.
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('source-availability-dialog')),
        findsNothing,
      );

      expect(
        find.descendant(
          of: find.byKey(const ValueKey('source-availability-badge-src-ok-on')),
          matching: find.text('可用 120ms'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('source-availability-badge-src-bad')),
          matching: find.text('不可用'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('source-availability-badge-src-login')),
          matching: find.text('需登录'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await _unmountPage(tester);
    },
  );

  testWidgets(
    'demo source is strictly read-only and opens read-only viewer via read_plugin demo.js',
    (tester) async {
      final harness = _SourceManagerHarness(
        providers: [
          _providerJson(
            id: 'demo',
            name: '示例源',
            kind: 'js',
            // Even if raw payload reports enabled=true, UI keeps demo disabled.
            enabled: true,
          ),
          _providerJson(id: 'vod-1', name: '常规点播', enabled: true),
        ],
        origins: const [],
        demoSource: 'export const name = "demo-only";\nexport function home() {}\n',
      );

      await _mountPage(
        tester,
        harness,
        onRetryHomeFailures: (_) async =>
            const HomeFailureRetryResult(HomeFailureRetryStatus.completed),
      );

      final demoCard = find.byKey(const ValueKey('managed-source-demo'));
      expect(demoCard, findsOneWidget);

      // Switch is forced false and disabled.
      final demoSwitch = tester.widget<ui.Switch>(
        find.byKey(const ValueKey('source-enabled-demo')),
      );
      expect(demoSwitch.value, isFalse);
      expect(demoSwitch.onChanged, isNull);

      // Read-only badge and actions; edit/configure/retry controls are hidden.
      expect(
        find.byKey(const ValueKey('source-demo-badge-demo')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: demoCard, matching: find.text('示例 · 仅查看')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: demoCard, matching: find.text('编辑 JS')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('source-configure-demo')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('source-retry-home-demo')),
        findsNothing,
      );

      // Demo is excluded from speed test all button.
      final speedBtn = tester.widget<PluginSpeedTestAllButton>(
        find.byType(PluginSpeedTestAllButton),
      );
      expect(speedBtn.pluginIds, ['vod-1']);

      // Open read-only viewer dialog and verify read_plugin('demo.js') call.
      await tester.tap(find.byKey(const ValueKey('source-view-demo-demo')));
      await tester.pumpAndSettle();

      expect(harness.readPluginFiles, ['demo.js']);
      expect(
        find.byKey(const ValueKey('demo-source-viewer-dialog')),
        findsOneWidget,
      );
      final viewerText = tester.widget<SelectableText>(
        find.byKey(const ValueKey('demo-source-viewer-code')),
      );
      expect(viewerText.data, contains('demo-only'));
      expect(find.byKey(const ValueKey('demo-source-copy')), findsOneWidget);
      expect(find.text('保存'), findsNothing);
      expect(find.text('启用'), findsNothing);

      // Clipboard copy works without throwing.
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied.add((call.arguments as Map)['text'] as String);
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      await tester.tap(find.byKey(const ValueKey('demo-source-copy')));
      await tester.pumpAndSettle();
      expect(copied, [harness.demoSource]);
      expect(harness.enabledWrites, isEmpty);
      expect(tester.takeException(), isNull);
      await _unmountPage(tester);
    },
  );

  testWidgets(
    'Douban catalogOnly source shows recommendation badge and is excluded from speed test and home retry',
    (tester) async {
      final harness = _SourceManagerHarness(
        providers: [
          _providerJson(
            id: 'csp-douban',
            name: '豆瓣推荐',
            kind: 'builtin',
            enabled: true,
            vod: true,
            catalogOnly: true,
          ),
          _providerJson(
            id: 'vod-main',
            name: '主点播源',
            kind: 'tvbox',
            enabled: true,
            vod: true,
          ),
        ],
        origins: const [],
      );

      await _mountPage(
        tester,
        harness,
        onRetryHomeFailures: (_) async =>
            const HomeFailureRetryResult(HomeFailureRetryStatus.completed),
      );

      final doubanCard = find.byKey(const ValueKey('managed-source-csp-douban'));
      expect(doubanCard, findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('source-catalog-badge-csp-douban')),
          matching: find.text('推荐榜单 · 自动寻源'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('source-catalog-hint-csp-douban')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('source-retry-home-csp-douban')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('source-more-csp-douban')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('source-more-csp-douban')));
      await tester.pumpAndSettle();
      expect(find.text('重试首页失败项'), findsNothing);
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('source-more-vod-main')));
      await tester.pumpAndSettle();
      expect(find.text('重试首页失败项'), findsOneWidget);
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();

      final speedBtn = tester.widget<PluginSpeedTestAllButton>(
        find.byType(PluginSpeedTestAllButton),
      );
      expect(speedBtn.pluginIds, ['vod-main']);
      expect(speedBtn.pluginIds, isNot(contains('csp-douban')));
      expect(tester.takeException(), isNull);
      await _unmountPage(tester);
    },
  );

  testWidgets(
    'multiple unnamed aggregate origins get distinct short names, badges, and collapsible grouped batch controls',
    (tester) async {
      final harness = _SourceManagerHarness(
        providers: [
          _providerJson(id: 'fan-a', name: '饭太硬线路A', enabled: true),
          _providerJson(id: 'fan-bad', name: '饭太硬失效源', enabled: false),
          _providerJson(id: 'shared-1', name: '双订阅共享源', enabled: false),
          _providerJson(id: 'ok-a', name: 'OK 线路A', enabled: false),
          _providerJson(
            id: 'csp-douban',
            name: '豆瓣推荐',
            kind: 'builtin',
            enabled: true,
            catalogOnly: true,
          ),
          _providerJson(id: 'demo', name: '示例插件', kind: 'js', enabled: false),
        ],
        origins: [
          {
            'id': 'sub-fan',
            'name': '',
            'kind': 'tvbox',
            'primaryUrl': 'https://cdn.example.com/fan/tv.json',
            'providerIds': ['fan-a', 'fan-bad', 'shared-1'],
          },
          {
            'id': 'sub-ok',
            'name': 'TVBox 订阅',
            'kind': 'tvbox',
            'primaryUrl': 'https://mirror.demo.org/okjack/config.json',
            'providerIds': ['ok-a'],
            'relatedProviderIds': ['shared-1'],
          },
        ],
      );

      // Seed availability store so fan-bad is known unavailable.
      SourceAvailabilityStore.recordAll([
        const SourceAvailabilityResult(
          id: 'fan-bad',
          name: '饭太硬失效源',
          status: SourceAvailabilityStatus.unavailable,
          reachable: false,
          enabled: false,
        ),
      ]);

      await _mountPage(tester, harness);

      // SourceOriginRegistry synced on load with distinct derived short names.
      expect(
        SourceOriginRegistry.originsOf('fan-a').map((e) => e.label),
        ['fan/tv'],
      );
      expect(
        SourceOriginRegistry.originsOf('ok-a').map((e) => e.label),
        ['okjack/config'],
      );
      expect(
        SourceOriginRegistry.originsOf('shared-1').map((e) => e.label),
        ['fan/tv', 'okjack/config'],
      );

      // Shared card displays both aggregate badges in flat view.
      final sharedCard = find.byKey(const ValueKey('managed-source-shared-1'));
      expect(
        find.descendant(of: sharedCard, matching: find.byType(SourceOriginBadge)),
        findsNWidgets(2),
      );
      expect(
        find.descendant(of: sharedCard, matching: find.text('fan/tv')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sharedCard, matching: find.text('okjack/config')),
        findsOneWidget,
      );

      // Picker distinguishes both unnamed subscriptions via formatOriginShortName.
      await tester.tap(find.byKey(const ValueKey('source-origin-picker')));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('source-origin-option-sub-fan')),
          matching: find.text('fan/tv'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('source-origin-option-sub-ok')),
          matching: find.text('okjack/config'),
        ),
        findsOneWidget,
      );
      // Dismiss picker by selecting "全部聚合来源".
      await tester.tap(find.text('全部聚合来源').last);
      await tester.pumpAndSettle();

      // Switch to "按聚合分组" view.
      await tester.tap(find.byKey(const ValueKey('source-view-mode-grouped')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('source-group-header-origin:sub-fan')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('source-group-header-origin:sub-ok')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('source-group-update-sub-fan')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('source-group-count-origin:sub-fan')),
            )
            .data,
        '已启用 1/3',
      );

      // Collapse and expand sub-fan group.
      expect(find.byKey(const ValueKey('managed-source-fan-a')), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('source-group-toggle-origin:sub-fan')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('managed-source-fan-a')), findsNothing);

      await tester.tap(
        find.byKey(const ValueKey('source-group-toggle-origin:sub-fan')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('managed-source-fan-a')), findsOneWidget);

      // Group batch enable skips unavailable fan-bad, enables shared-1.
      await tester.tap(
        find.byKey(const ValueKey('source-group-enable-origin:sub-fan')),
      );
      await tester.pumpAndSettle();
      expect(harness.enabledById['fan-a'], isTrue);
      expect(harness.enabledById['shared-1'], isTrue);
      expect(harness.enabledById['fan-bad'], isFalse);
      expect(find.textContaining('已启用 1 个源'), findsOneWidget);
      expect(find.textContaining('跳过 1 个不可用或只读源'), findsOneWidget);

      // Group batch disable disables enabled members in sub-fan.
      await tester.tap(
        find.byKey(const ValueKey('source-group-disable-origin:sub-fan')),
      );
      await tester.pumpAndSettle();
      expect(harness.enabledById['fan-a'], isFalse);
      expect(harness.enabledById['shared-1'], isFalse);
      expect(find.textContaining('已停用 2 个源'), findsOneWidget);

      // Standalone group batch enable never enables demo.
      final listScrollable = find.descendant(
        of: find.byKey(const PageStorageKey('source-manager-list')),
        matching: find.byType(Scrollable),
      );
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('source-group-header-standalone')),
        240,
        scrollable: listScrollable,
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('source-group-header-standalone')),
        findsOneWidget,
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('source-group-enable-standalone')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('source-group-enable-standalone')),
      );
      await tester.pumpAndSettle();
      expect(harness.enabledById['demo'], isFalse);
      expect(
        harness.enabledWrites.where((w) => w['id'] == 'demo'),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
      await _unmountPage(tester);
    },
  );

  testWidgets(
    'grouped view and dark narrow viewport render without overflow or exceptions',
    (tester) async {
      final harness = _SourceManagerHarness(
        providers: [
          _providerJson(id: 'fan-a', name: '饭太硬主线路超长名称验证不溢出', enabled: true),
          _providerJson(
            id: 'csp-douban',
            name: '豆瓣推荐',
            kind: 'builtin',
            enabled: true,
            catalogOnly: true,
          ),
          _providerJson(id: 'demo', name: '示例插件', kind: 'js', enabled: false),
        ],
        origins: [
          {
            'id': 'sub-fan',
            'name': '',
            'kind': 'tvbox',
            'primaryUrl': 'https://cdn.example.com/fan/tv.json',
            'providerIds': ['fan-a'],
          },
        ],
      );

      await _mountPage(
        tester,
        harness,
        size: const Size(360, 640),
        brightness: Brightness.dark,
      );

      await tester.tap(find.byKey(const ValueKey('source-view-mode-grouped')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('source-group-header-origin:sub-fan')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await _unmountPage(tester);
    },
  );
}

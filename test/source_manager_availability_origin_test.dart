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
    this.pluginSources = const {},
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
  final Map<String, String> pluginSources;
  final pluginChecks = <String>[];
  final pluginUpdates = <Map<String, dynamic>>[];
  String? checkSource;

  final Map<String, bool> enabledById = <String, bool>{};
  final List<Map<String, Object?>> enabledWrites = <Map<String, Object?>>[];
  final List<String> readPluginFiles = <String>[];
  final List<List<String>> checkCalls = <List<String>>[];
  int notifications = 0;

  void install() {
    SourinCore.debugCallAsyncTransport = (command, args) async {
      final map = args ?? const <String, dynamic>{};
      switch (command) {
        case 'list_plugin_sources':
          return {'sources': pluginSources};
        case 'check_plugin_update':
          final id = map['id'] as String;
          pluginChecks.add(id);
          return {
            'id': id,
            'version': providers.singleWhere((p) => p['id'] == id)['version'],
            'source_url': checkSource ?? pluginSources[id],
            'remote_version': '1.10.0',
            'has_update': true,
          };
        case 'update_plugin_from_source':
          pluginUpdates.add(map);
          final provider = providers.singleWhere((p) => p['id'] == map['id']);
          provider['version'] = map['expected_version'];
          return {'updated': true, 'version': provider['version']};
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

  testWidgets('仅非示例 JS 显示版本和单行用途，更新必须验证安装来源并经用户确认', (tester) async {
    const url = 'https://fixture.invalid/one.js';
    final harness = _SourceManagerHarness(
      providers: [
        for (final id in ['one', 'local', 'demo', 'native'])
          {
            ..._providerJson(id: id, name: '源$id', kind: id == 'native' ? 'tvbox' : 'js'),
            'version': '1.9.0',
            'description': '$id 的用途说明',
          },
      ],
      origins: [],
      pluginSources: const {'one': url, 'demo': url, 'native': url},
    );
    await _mountPage(tester, harness);
    expect(find.text('v1.9.0'), findsNWidgets(2));
    expect(find.text('demo 的用途说明'), findsNothing);
    expect(find.text('native 的用途说明'), findsNothing);
    final description = tester.widget<Text>(find.text('one 的用途说明'));
    expect(description.maxLines, 1);
    expect(description.overflow, TextOverflow.ellipsis);
    expect(find.text('检测更新'), findsOneWidget);
    expect(harness.pluginChecks, isEmpty);
    final check = find.byKey(const ValueKey('source-plugin-update-one'));
    await tester.ensureVisible(check);
    harness.checkSource = 'https://other.invalid/one.js';
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(find.textContaining('未能核对插件来源'), findsOneWidget);
    expect(find.text('确认更新'), findsNothing);
    harness.checkSource = null;
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(find.textContaining('v1.9.0 → v1.10.0'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(harness.pluginUpdates, isEmpty);
    await tester.tap(check);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认更新'));
    await tester.pumpAndSettle();
    expect(harness.pluginUpdates, [
      {'id': 'one', 'expected_source_url': url, 'expected_version': '1.10.0'},
    ]);
    expect(harness.notifications, 1);
    expect(find.text('v1.10.0'), findsOneWidget);
    expect(find.textContaining('插件已更新到'), findsOneWidget);
    expect(harness.enabledWrites, isEmpty);
    expect(tester.takeException(), isNull);
    await _unmountPage(tester);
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

      await _mountPage(tester, harness, size: const Size(1280, 1400));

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
          matching: find.text('仅信息源 1'),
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
          matching: find.text('仅信息源 · 无播放'),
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

      final listScrollable = find.descendant(
        of: find.byKey(const PageStorageKey('source-manager-list')),
        matching: find.byType(Scrollable),
      ).first;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('source-group-header-origin:sub-fan')),
        200,
        scrollable: listScrollable,
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('source-group-header-origin:sub-fan')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await _unmountPage(tester);
    },
  );

  testWidgets(
    'login-required plugins automatically form an independent group in both flat and grouped views',
    (tester) async {
      final harness = _SourceManagerHarness(
        providers: [
          {
            'id': 'public-vod',
            'name': '公开点播源',
            'kind': 'tvbox',
            'enabled': true,
            'working': true,
            'capabilities': {'vod': true, 'search': true},
          },
          {
            'id': 'login-plugin-a',
            'name': '需登录插件甲',
            'kind': 'js',
            'enabled': false,
            'working': true,
            'capabilities': {
              'vod': true,
              'search': true,
              'login_required': true,
              'login_supported': true,
            },
          },
          {
            'id': 'login-plugin-b',
            'name': '需登录插件乙',
            'kind': 'js',
            'enabled': true,
            'working': true,
            'capabilities': {
              'vod': true,
              'search': true,
              'login_required': true,
            },
          },
        ],
        origins: [
          {
            'id': 'sub-main',
            'name': '主订阅',
            'kind': 'tvbox',
            'primaryUrl': 'https://cdn.example.invalid/main.json',
            'providerIds': ['public-vod', 'login-plugin-a'],
          },
        ],
      );

      await _mountPage(tester, harness);

      // Default flat view places standalone login-required sources in top-level group,
      // while aggregate subscription sources stay under their own subscription group
      // with secondary subgroup split.
      expect(
        find.byKey(const ValueKey('source-group-header-login-required')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('source-group-header-login-required')),
          matching: find.text('需要登录'),
        ),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('source-group-count-login-required')),
            )
            .data,
        '已启用 1/1',
      );
      expect(
        find.byKey(const ValueKey('source-group-header-origin:sub-main')),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey('source-group-header-origin:sub-main:login-required'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey('source-group-header-origin:sub-main:regular'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('managed-source-public-vod')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('managed-source-login-plugin-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('managed-source-login-plugin-b')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('source-login-required-badge-login-plugin-a')),
        findsOneWidget,
      );

      // Collapse and expand only affects the top-level login-required group, not aggregate sources.
      await tester.tap(
        find.byKey(const ValueKey('source-group-toggle-login-required')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('managed-source-public-vod')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('managed-source-login-plugin-b')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('managed-source-login-plugin-a')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('source-group-toggle-login-required')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('managed-source-login-plugin-b')),
        findsOneWidget,
      );

      // Batch enable inside the subscription login-required subgroup enables login-plugin-a.
      await tester.tap(
        find.byKey(
          const ValueKey('source-group-enable-origin:sub-main:login-required'),
        ),
      );
      await tester.pumpAndSettle();
      expect(harness.enabledById['login-plugin-a'], isTrue);

      // In grouped mode, standalone login-required stays above aggregate subscription,
      // and aggregate subscription keeps its own members with internal subgroups.
      await tester.tap(find.byKey(const ValueKey('source-view-mode-grouped')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('source-group-header-login-required')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('source-group-header-origin:sub-main')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('source-group-count-origin:sub-main')),
            )
            .data,
        '已启用 2/2',
      );
      expect(
        find.byKey(
          const ValueKey('source-group-header-origin:sub-main:login-required'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey('source-group-header-origin:sub-main:regular'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('managed-source-login-plugin-a')),
        findsOneWidget,
      );

      expect(tester.takeException(), isNull);
      await _unmountPage(tester);
    },
  );

  testWidgets(
    'pan, login-required, and regular sources split into three mutually exclusive sections in flat and grouped views',
    (tester) async {
      final harness = _SourceManagerHarness(
        providers: [
          {
            'id': 'public-vod',
            'name': '公开点播源',
            'kind': 'tvbox',
            'enabled': true,
            'working': true,
            'capabilities': {'vod': true, 'search': true},
          },
          {
            'id': 'standalone-vod',
            'name': '独立点播源',
            'kind': 'js',
            'enabled': true,
            'working': true,
            'capabilities': {'vod': true, 'search': true},
          },
          {
            'id': 'pan-plugin-login',
            'name': '云盘聚合插件',
            'kind': 'js',
            'source_type': 'pan',
            'enabled': false,
            'working': true,
            'capabilities': {
              'vod': true,
              'search': true,
              'login_required': true,
              'login_supported': true,
            },
          },
          {
            'id': 'pan-kind-drive',
            'name': '云盘存储源',
            'kind': 'pan',
            'enabled': true,
            'working': true,
            'capabilities': {'vod': true, 'search': true},
          },
          {
            'id': 'login-plugin-a',
            'name': '需登录插件甲',
            'kind': 'js',
            'enabled': false,
            'working': true,
            'capabilities': {
              'vod': true,
              'search': true,
              'login_required': true,
              'login_supported': true,
            },
          },
          {
            'id': 'login-plugin-b',
            'name': '需登录插件乙',
            'kind': 'js',
            'enabled': true,
            'working': true,
            'capabilities': {
              'vod': true,
              'search': true,
              'login_required': true,
            },
          },
          {
            'id': 'second-pan',
            'name': '副订阅网盘源',
            'kind': 'pan',
            'enabled': false,
            'working': true,
            'capabilities': {'vod': true, 'search': true},
          },
          {
            'id': 'second-vod',
            'name': '副订阅点播源',
            'kind': 'tvbox',
            'enabled': true,
            'working': true,
            'capabilities': {'vod': true, 'search': true},
          },
        ],
        origins: [
          {
            'id': 'sub-main',
            'name': '主订阅',
            'kind': 'tvbox',
            'primaryUrl': 'https://cdn.example.invalid/main.json',
            'providerIds': ['public-vod', 'pan-plugin-login', 'login-plugin-a'],
          },
          {
            'id': 'sub-second',
            'name': '副订阅',
            'kind': 'tvbox',
            'primaryUrl': 'https://cdn.example.invalid/second.json',
            'providerIds': ['second-pan', 'second-vod'],
          },
        ],
      );

      await _mountPage(tester, harness, size: const Size(1280, 2400));

      final panHeader = find.byKey(const ValueKey('source-group-header-pan'));
      final loginHeader = find.byKey(
        const ValueKey('source-group-header-login-required'),
      );
      final regularHeader = find.byKey(
        const ValueKey('source-group-header-regular'),
      );
      final mainOriginHeader = find.byKey(
        const ValueKey('source-group-header-origin:sub-main'),
      );
      final mainPanHeader = find.byKey(
        const ValueKey('source-group-header-origin:sub-main:pan'),
      );
      final mainLoginHeader = find.byKey(
        const ValueKey('source-group-header-origin:sub-main:login-required'),
      );
      final mainRegularHeader = find.byKey(
        const ValueKey('source-group-header-origin:sub-main:regular'),
      );
      final secondOriginHeader = find.byKey(
        const ValueKey('source-group-header-origin:sub-second'),
      );
      final secondPanHeader = find.byKey(
        const ValueKey('source-group-header-origin:sub-second:pan'),
      );
      final secondRegularHeader = find.byKey(
        const ValueKey('source-group-header-origin:sub-second:regular'),
      );
      final publicCard = find.byKey(const ValueKey('managed-source-public-vod'));
      final standaloneCard = find.byKey(
        const ValueKey('managed-source-standalone-vod'),
      );
      final panLoginCard = find.byKey(
        const ValueKey('managed-source-pan-plugin-login'),
      );
      final panKindCard = find.byKey(
        const ValueKey('managed-source-pan-kind-drive'),
      );
      final loginACard = find.byKey(
        const ValueKey('managed-source-login-plugin-a'),
      );
      final loginBCard = find.byKey(
        const ValueKey('managed-source-login-plugin-b'),
      );
      final secondPanCard = find.byKey(
        const ValueKey('managed-source-second-pan'),
      );
      final secondVodCard = find.byKey(
        const ValueKey('managed-source-second-vod'),
      );

      // Default flat view order: standalone 网盘 -> 需要登录 -> 免登录源 -> 订阅1(网盘/需要登录/免登录源) -> 订阅2(网盘/免登录源).
      expect(panHeader, findsOneWidget);
      expect(loginHeader, findsOneWidget);
      expect(regularHeader, findsOneWidget);
      expect(mainOriginHeader, findsOneWidget);
      expect(mainPanHeader, findsOneWidget);
      expect(mainLoginHeader, findsOneWidget);
      expect(mainRegularHeader, findsOneWidget);
      expect(secondOriginHeader, findsOneWidget);
      expect(secondPanHeader, findsOneWidget);
      expect(secondRegularHeader, findsOneWidget);
      expect(standaloneCard, findsOneWidget);
      expect(publicCard, findsOneWidget);
      expect(secondPanCard, findsOneWidget);
      expect(secondVodCard, findsOneWidget);
      expect(
        find.descendant(of: panHeader, matching: find.text('网盘')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: panHeader, matching: find.text('网盘类插件与存储源')),
        findsOneWidget,
      );
      // Top-level pan only holds standalone pan-kind-drive (1/1); each subscription splits internally.
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('source-group-count-pan')),
            )
            .data,
        '已启用 1/1',
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('source-group-count-login-required')),
            )
            .data,
        '已启用 1/1',
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('source-group-count-regular')),
            )
            .data,
        '已启用 1/1',
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('source-group-count-origin:sub-main')),
            )
            .data,
        '已启用 1/3',
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(
                const ValueKey('source-group-count-origin:sub-main:pan'),
              ),
            )
            .data,
        '已启用 0/1',
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(
                const ValueKey(
                  'source-group-count-origin:sub-main:login-required',
                ),
              ),
            )
            .data,
        '已启用 0/1',
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(
                const ValueKey('source-group-count-origin:sub-main:regular'),
              ),
            )
            .data,
        '已启用 1/1',
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(
                const ValueKey('source-group-count-origin:sub-second'),
              ),
            )
            .data,
        '已启用 1/2',
      );
      expect(
        tester.getTopLeft(panHeader).dy,
        lessThan(tester.getTopLeft(loginHeader).dy),
      );
      expect(
        tester.getTopLeft(loginHeader).dy,
        lessThan(tester.getTopLeft(regularHeader).dy),
      );
      expect(
        tester.getTopLeft(regularHeader).dy,
        lessThan(tester.getTopLeft(mainOriginHeader).dy),
      );
      expect(
        tester.getTopLeft(mainOriginHeader).dy,
        lessThan(tester.getTopLeft(mainPanHeader).dy),
      );
      expect(
        tester.getTopLeft(mainPanHeader).dy,
        lessThan(tester.getTopLeft(mainLoginHeader).dy),
      );
      expect(
        tester.getTopLeft(mainLoginHeader).dy,
        lessThan(tester.getTopLeft(mainRegularHeader).dy),
      );
      expect(
        tester.getTopLeft(mainRegularHeader).dy,
        lessThan(tester.getTopLeft(publicCard).dy),
      );
      expect(
        tester.getTopLeft(publicCard).dy,
        lessThan(tester.getTopLeft(secondOriginHeader).dy),
      );
      expect(
        tester.getTopLeft(secondOriginHeader).dy,
        lessThan(tester.getTopLeft(secondPanHeader).dy),
      );
      expect(
        tester.getTopLeft(secondPanHeader).dy,
        lessThan(tester.getTopLeft(secondRegularHeader).dy),
      );

      // Every source appears once in its exact group.
      expect(panLoginCard, findsOneWidget);
      expect(panKindCard, findsOneWidget);
      expect(loginACard, findsOneWidget);
      expect(loginBCard, findsOneWidget);
      expect(
        find.byKey(const ValueKey('source-pan-type-badge-pan-plugin-login')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('source-pan-type-badge-pan-kind-drive')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('source-pan-type-badge-login-plugin-a')),
        findsNothing,
      );

      // Collapsing top-level pan only hides standalone pan, not subscription pan.
      await tester.tap(find.byKey(const ValueKey('source-group-toggle-pan')));
      await tester.pumpAndSettle();
      expect(panKindCard, findsNothing);
      expect(panLoginCard, findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('source-group-toggle-pan')));
      await tester.pumpAndSettle();
      expect(panKindCard, findsOneWidget);

      // Collapsing sub-main hides only sub-main subgroups & cards, leaving sub-second visible.
      await tester.tap(
        find.byKey(const ValueKey('source-group-toggle-origin:sub-main')),
      );
      await tester.pumpAndSettle();
      expect(mainPanHeader, findsNothing);
      expect(panLoginCard, findsNothing);
      expect(loginACard, findsNothing);
      expect(publicCard, findsNothing);
      expect(standaloneCard, findsOneWidget);
      expect(secondOriginHeader, findsOneWidget);
      expect(secondPanCard, findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('source-group-toggle-origin:sub-main')),
      );
      await tester.pumpAndSettle();
      expect(mainPanHeader, findsOneWidget);
      expect(panLoginCard, findsOneWidget);

      // Batch enable & disable inside sub-main pan subgroup only toggles pan-plugin-login.
      await tester.tap(
        find.byKey(const ValueKey('source-group-enable-origin:sub-main:pan')),
      );
      await tester.pumpAndSettle();
      expect(harness.enabledById['pan-plugin-login'], isTrue);
      expect(harness.enabledById['login-plugin-a'], isFalse);
      expect(harness.enabledById['second-pan'], isFalse);

      await tester.tap(
        find.byKey(const ValueKey('source-group-disable-origin:sub-main:pan')),
      );
      await tester.pumpAndSettle();
      expect(harness.enabledById['pan-plugin-login'], isFalse);

      // Switch to grouped view: standalone 网盘/需要登录/免登录源 stay above each subscription origin.
      await tester.tap(find.byKey(const ValueKey('source-view-mode-grouped')));
      await tester.pumpAndSettle();

      final originHeader = find.byKey(
        const ValueKey('source-group-header-origin:sub-main'),
      );
      final standaloneHeader = find.byKey(
        const ValueKey('source-group-header-standalone'),
      );
      expect(panHeader, findsOneWidget);
      expect(loginHeader, findsOneWidget);
      expect(standaloneHeader, findsOneWidget);
      expect(originHeader, findsOneWidget);
      expect(secondOriginHeader, findsOneWidget);
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('source-group-count-origin:sub-main')),
            )
            .data,
        '已启用 1/3',
      );
      expect(
        find.byKey(const ValueKey('source-group-header-origin:sub-main:pan')),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey('source-group-header-origin:sub-main:login-required'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey('source-group-header-origin:sub-main:regular'),
        ),
        findsOneWidget,
      );
      expect(
        tester.getTopLeft(panHeader).dy,
        lessThan(tester.getTopLeft(loginHeader).dy),
      );
      expect(
        tester.getTopLeft(loginHeader).dy,
        lessThan(tester.getTopLeft(standaloneHeader).dy),
      );
      expect(
        tester.getTopLeft(standaloneHeader).dy,
        lessThan(tester.getTopLeft(originHeader).dy),
      );

      expect(tester.takeException(), isNull);
      await _unmountPage(tester);
    },
  );

  testWidgets(
    'omits pan and login-required groups when neither type exists',
    (tester) async {
      final harness = _SourceManagerHarness(
        providers: [
          {
            'id': 'public-vod',
            'name': '公开点播源',
            'kind': 'tvbox',
            'enabled': true,
            'working': true,
            'capabilities': {'vod': true, 'search': true},
          },
          {
            'id': 'standalone-vod',
            'name': '独立点播源',
            'kind': 'js',
            'enabled': false,
            'working': true,
            'capabilities': {'vod': true, 'search': true},
          },
        ],
        origins: [
          {
            'id': 'sub-main',
            'name': '主订阅',
            'kind': 'tvbox',
            'primaryUrl': 'https://cdn.example.invalid/main.json',
            'providerIds': ['public-vod'],
          },
        ],
      );

      await _mountPage(tester, harness);
      expect(
        find.byKey(const ValueKey('source-group-header-pan')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('source-group-header-login-required')),
        findsNothing,
      );

      await tester.tap(find.byKey(const ValueKey('source-view-mode-grouped')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('source-group-header-origin:sub-main')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('source-group-header-standalone')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('source-group-header-pan')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('source-group-header-login-required')),
        findsNothing,
      );

      expect(tester.takeException(), isNull);
      await _unmountPage(tester);
    },
  );
}

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/provider_display.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/settings/source_manager_page.dart';
import 'package:sourin_spike/ui/widgets/source_bar.dart';

void main() {
  setUp(() {
    UiPrefs.debugResetForTest();
  });

  tearDown(() {
    UiPrefs.debugResetForTest();
  });

  test('maps English CSP class names and builtin ids to Chinese display labels', () {
    expect(chineseSourceNameFor('AppLY'), '梨园戏曲');
    expect(chineseSourceNameFor('YunDuo'), '云朵影视');
    expect(chineseSourceNameFor('PanQuark'), '夸克网盘');
    expect(chineseSourceNameFor('Juying'), '聚影资源');
    expect(chineseSourceNameFor('Wn4k'), '蜗牛 4K');
    expect(chineseSourceNameFor('4KZhinan'), '4K 指南');
    expect(chineseSourceNameFor('Zhinan'), '4K 指南');
    expect(chineseSourceNameFor('TingHai'), '听海听书');
    expect(chineseSourceNameFor('', providerId: 'csp-ting-hai'), '听海听书');
    expect(chineseSourceNameFor('csp_XpgApp'), '小苹果影视');
    expect(chineseSourceNameFor('', providerId: 'csp-pan-quark'), '夸克网盘');
    expect(chineseSourceNameFor('', providerId: 'csp-juying-1234abcd'), '聚影资源');
    expect(chineseSourceNameFor('PanQuark', providerId: 'csp-pan_quark-89abcdef-2'), '夸克网盘');
    expect(sourceDisplayLabel('AppGet', providerId: 'csp-app-get'), '魔方影视');
  });

  test('preserves existing Chinese names and cleans noisy decorations', () {
    expect(chineseSourceNameFor('🔥玩偶哥哥丨4K'), '玩偶哥哥 · 4K');
    expect(chineseSourceNameFor('自定义中文源', providerId: 'csp-pan-quark'), '自定义中文源');
    expect(chineseSourceNameFor('custom-unknown'), 'custom-unknown');
  });

  test('persists, clips, clears, and formats custom provider remarks', () {
    var notified = 0;
    void listener() => notified++;
    ProviderRemarks.revision.addListener(listener);
    addTearDown(() => ProviderRemarks.revision.removeListener(listener));

    expect(ProviderRemarks.of('csp-juying'), '');
    ProviderRemarks.set('csp-juying', '  主用蓝光  ');
    expect(ProviderRemarks.of('csp-juying'), '主用蓝光');
    expect(notified, 1);
    expect(
      formatProviderDisplayName('Juying', providerId: 'csp-juying', includeRemark: true),
      '聚影资源（主用蓝光）',
    );
    expect(
      formatProviderDisplayName('Juying', providerId: 'csp-juying'),
      '聚影资源',
    );

    ProviderRemarks.set('csp-juying', 'a' * 100);
    expect(ProviderRemarks.of('csp-juying').length, kMaxProviderRemarkLength);

    ProviderRemarks.set('csp-juying', '   ');
    expect(ProviderRemarks.of('csp-juying'), '');
  });

  test('managedSourceList matches Chinese display names and custom remarks', () {
    const providers = [
      ProviderManifest(id: 'csp-juying', name: 'Juying', kind: 'tvbox'),
      ProviderManifest(id: 'csp-yun-duo', name: 'YunDuo', kind: 'tvbox'),
    ];
    ProviderRemarks.set('csp-juying', '客厅电视专用');

    final byChinese = managedSourceList(
      providers,
      type: ManagedSourceType.all,
      status: ManagedSourceStatus.all,
      query: '云朵',
    );
    expect(byChinese.map((p) => p.id), ['csp-yun-duo']);

    final byRemark = managedSourceList(
      providers,
      type: ManagedSourceType.all,
      status: ManagedSourceStatus.all,
      query: '客厅电视',
    );
    expect(byRemark.map((p) => p.id), ['csp-juying']);
  });

  testWidgets('SourcePill renders Chinese name and updates reactively with remarks', (tester) async {
    final theme = AppTheme.themeFor(Brightness.light);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (_, child) => AppThemeHost(data: theme, child: child!),
        home: Scaffold(
          body: SourcePill(
            label: 'Juying',
            providerId: 'csp-juying',
            active: true,
            onTap: () {},
          ),
        ),
      ),
    );
    expect(find.text('聚影资源'), findsOneWidget);

    ProviderRemarks.set('csp-juying', '蓝光主力');
    await tester.pump();
    expect(find.text('聚影资源（蓝光主力）'), findsOneWidget);

    ProviderRemarks.set('csp-juying', '');
    await tester.pump();
    expect(find.text('聚影资源'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 350));
  });

  testWidgets('SourceManagerPage shows Chinese source names and saves/clears remarks', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(960, 800);
    addTearDown(tester.view.reset);
    SourceDiscoveryService.current.value = null;
    Device.overrideKind(DeviceKind.desktop);
    SourinCore.debugCallAsyncTransport = (command, _) async => switch (command) {
      'list_providers' => [
        {
          'id': 'csp-juying',
          'name': 'Juying',
          'kind': 'tvbox',
          'enabled': true,
          'capabilities': {'vod': true, 'search': true},
        },
      ],
      'source_catalog_get' => {'origins': <dynamic>[], 'groups': <dynamic>[]},
      'source_discovery_status' => <String, dynamic>{},
      _ => throw StateError('Unexpected command: $command'),
    };
    addTearDown(() {
      SourinCore.debugCallAsyncTransport = null;
      Device.overrideKind(null);
    });

    final theme = AppTheme.themeFor(Brightness.light);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (_, child) => AppThemeHost(data: theme, child: child!),
        home: AppScaffold(
          child: SourceManagerPage(
            onSourcesChanged: () {},
            onImportTvbox: () async {},
            onPasteJs: () async {},
            onEditProvider: (_) async {},
            onConfigureProvider: (_) async {},
            onRemoveProvider: (_) async {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('聚影资源'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('source-remark-edit-csp-juying')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('source-remark-input-csp-juying')),
      '家庭共享',
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('source-remark-csp-juying')), findsOneWidget);
    expect(find.text('备注：家庭共享'), findsOneWidget);
    expect(ProviderRemarks.of('csp-juying'), '家庭共享');
    await tester.pump(const Duration(milliseconds: 350));
  });
}

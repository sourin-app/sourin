import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/source_discovery.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/home_page.dart' show kTvboxAggregateId;
import 'package:sourin_spike/ui/search_page.dart';
import 'package:sourin_spike/ui/widgets/source_pan_badge.dart';
import 'package:sourin_spike/ui/widgets/source_switch_dialog.dart';

const _longName = '自定义的超长来源名称，用来检查窄屏时名称、图标和数量是否还能正常排版';
const _github = 'github-0123456789abcdef0123456789abcdef';

void _discovery({bool installed = true, bool duplicate = false, String api = 'csp_PanQuark'}) {
  SourceDiscoveryService.current.value = DiscoverySnapshot({
    'candidates': [
      for (final value in [api, if (duplicate) 'csp_PanBaidu'])
        {'providerId': _github, 'api': value, 'installed': installed},
    ],
  });
}

Future<void> _checkBadgeRefresh(WidgetTester tester, int count) async {
  final badges = find.byType(SourcePanBadge);
  expect(badges, findsNothing);
  _discovery();
  await tester.pump();
  expect(tester.widgetList<SourcePanBadge>(badges).map((b) => b.label), List.filled(count, '夸克'));
  _discovery(api: 'csp_PanBaidu');
  await tester.pump();
  expect(tester.widgetList<SourcePanBadge>(badges).map((b) => b.label), List.filled(count, '百度'));
  _discovery(duplicate: true);
  await tester.pump();
  expect(badges, findsNothing);
  _discovery();
  await tester.pump();
  expect(badges, findsNWidgets(count));
  _discovery(installed: false);
  await tester.pump();
  expect(badges, findsNothing);
  _discovery();
  await tester.pump();
}

Widget _host(Widget child) {
  final theme = AppTheme.themeFor(Brightness.light);
  return MaterialApp(
    theme: theme,
    builder: (_, child) => AppThemeHost(data: theme, child: child!),
    home: Scaffold(body: child),
  );
}

void _viewport(WidgetTester tester, double width) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 900);
  addTearDown(tester.view.reset);
}

void main() {
  setUp(() {
    final previous = SourceDiscoveryService.current.value;
    addTearDown(() => SourceDiscoveryService.current.value = previous);
    SourceDiscoveryService.current.value = null;
  });

  test('only a unique installed GitHub provider can identify a drive', () {
    _discovery(installed: false);
    expect(sourceGroupPanLabel(_github, []), isNull);
    _discovery(duplicate: true);
    expect(sourceGroupPanLabel(_github, []), isNull);
    _discovery();
    expect(sourceGroupPanLabel(_github, []), '夸克');
    expect(sourceGroupPanLabel('github-other', []), isNull);
  });

  test('mixed and malformed aggregate groups never claim a single drive', () {
    MediaItem item(String id) => MediaItem(id: id, title: '作品');
    final first = item('$kTvboxAggregateId:csp-pan-quark::1');
    expect(sourceGroupPanLabel(kTvboxAggregateId, [first]), '夸克');
    expect(sourceGroupPanLabel(kTvboxAggregateId, []), isNull);
    for (final other in [
      '$kTvboxAggregateId:csp-pan-baidu::2',
      '$kTvboxAggregateId:unknown',
      'other:csp-pan-quark::3',
    ]) {
      expect(
        sourceGroupPanLabel(kTvboxAggregateId, [first, item(other)]),
        isNull,
      );
    }
    expect(sourceGroupPanLabel('ordinary', [first]), isNull);
  });

  for (final (width, child, aggregate) in [
    (360.0, 'csp-pan-quark', true),
    (1280.0, 'csp-pan-quark', true),
    (1280.0, _github, true),
    (360.0, _github, false),
  ]) {
    final provider = aggregate ? kTvboxAggregateId : child;
    final native = aggregate ? '$child::1' : '1';
    testWidgets('search uses $child and keeps the original route at $width', (
      tester,
    ) async {
      _viewport(tester, width);
      final previous = SourinCore.debugCallAsyncTransport;
      final previousNames = SearchPageState.debugAggChannelNamesFetcher;
      final previousSearch = SearchPageState.debugSearchStreamRunner;
      var searches = 0;
      SearchPageState.debugSearchStreamRunner = (_, _) async { searches++; };
      addTearDown(() {
        SourinCore.debugCallAsyncTransport = previous;
        SearchPageState.debugAggChannelNamesFetcher = previousNames;
        SearchPageState.debugSearchStreamRunner = previousSearch;
      });
      SourinCore.debugCallAsyncTransport = (command, _) async =>
          switch (command) {
            'list_providers' => <dynamic>[
              for (final id in [provider, 'ordinary'])
                {'id': id, 'name': id, 'enabled': true},
            ],
            _ => throw UnsupportedError(command),
          };
      SearchPageState.debugAggChannelNamesFetcher = () async => {
        child: _longName,
        'ordinary': '百度网盘',
      };
      (String, String)? opened;
      await tester.pumpWidget(
        _host(SearchPage(onOpenDetail: (p, id) => opened = (p, id))),
      );
      await tester.pump();
      tester.state<SearchPageState>(find.byType(SearchPage))
        ..debugSetProviderCount(2)
        ..debugBeginSearch('作品')
        ..debugFeedHit(
          SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: provider,
            providerName: aggregate ? '聚合' : _longName,
            items: [
              MediaItem(id: '$provider:$native', title: '作品'),
              if (aggregate)
                MediaItem(id: '$kTvboxAggregateId:ordinary::2', title: '另一部'),
            ],
          ),
        )
        ..debugEndSearch();
      await tester.pumpAndSettle();
      // 方案 A 默认进入「按作品」聚合视图；切换到「按源」视图以验证按源分组标题中的网盘徽标。
      await tester.tap(find.byKey(const ValueKey<String>('search-view-mode-source')));
      await tester.pumpAndSettle();
      if (child == _github) {
        await _checkBadgeRefresh(tester, width > 720 ? 2 : 1);
        expect(searches, 0);
      }
      final badges = tester.widgetList<SourcePanBadge>(
        find.byType(SourcePanBadge),
      );
      expect(badges.map((b) => b.label), width > 720 ? ['夸克', '夸克'] : ['夸克']);
      expect(find.text(_longName), findsWidgets);
      if (width > 720) {
        final ordinary = find.byKey(const Key('search-source-row-百度网盘'));
        expect(ordinary, findsOneWidget);
        expect(
          find.descendant(of: ordinary, matching: find.byType(SourcePanBadge)),
          findsNothing,
        );
      }
      await tester.tap(find.text('作品'));
      expect(opened, (provider, native));
      expect(tester.takeException(), isNull);
    });
  }

  for (final (provider, expected) in [
    ('csp-pan-baidu', '百度'),
    (_github, '夸克'),
  ]) {
    testWidgets('switch keeps original title, $provider and resume position', (
      tester,
    ) async {
      _viewport(tester, 360);
      var searches = 0;
      debugSetSwitchSearchRunner((_, onEvent) async {
        searches++;
        onEvent(
          SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: provider,
            providerName: _longName,
            items: [MediaItem(id: '$provider:42', title: '目标作品')],
          ),
        );
      });
      addTearDown(() => debugSetSwitchSearchRunner(null));
      await tester.pumpWidget(_host(const Text('入口')));
      final result = showSourceSwitchDialog(
        tester.element(find.text('入口')),
        title: '目标作品',
        currentProvider: 'current',
        episodeIndex: 3,
        position: 95,
      );
      await tester.pumpAndSettle();
      if (provider == _github) await _checkBadgeRefresh(tester, 1);
      expect(searches, 1);
      expect(find.text(_longName), findsOneWidget);
      expect(
        tester.widget<SourcePanBadge>(find.byType(SourcePanBadge)).label,
        expected,
      );
      await tester.tap(find.text('目标作品').last);
      await tester.pumpAndSettle();
      final picked = (await result)!;
      expect((picked.provider, picked.id), (provider, '42'));
      expect((picked.episodeIndex, picked.position), (3, 95));
      expect(tester.takeException(), isNull);
    });
  }
}

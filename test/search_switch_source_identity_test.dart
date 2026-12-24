import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/home_page.dart' show kTvboxAggregateId;
import 'package:sourin_spike/ui/search_page.dart';
import 'package:sourin_spike/ui/widgets/source_switch_dialog.dart';

const _longName = '自定义的超长来源名称，用来检查窄屏时名称、图标和数量是否还能正常排版';
const _github = 'github-0123456789abcdef0123456789abcdef';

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
  for (final (width, child, aggregate) in [
    (360.0, 'custom-source', true),
    (1280.0, 'custom-source', true),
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
        'ordinary': '线路乙',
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
                const MediaItem(id: '$kTvboxAggregateId:ordinary::2', title: '另一部作品'),
            ],
          ),
        )
        ..debugEndSearch();
      await tester.pumpAndSettle();
      // 按来源查看分组后，点击条目仍使用聚合源及原始剧集标识。
      await tester.tap(find.byKey(const ValueKey<String>('search-view-mode-source')));
      await tester.pumpAndSettle();
      expect(searches, 0);
      expect(find.text(_longName), findsWidgets);
      if (width > 720) {
        final ordinary = find.byKey(const Key('search-source-row-线路乙'));
        expect(ordinary, findsOneWidget);
      }
      await tester.tap(find.text('作品'));
      expect(opened, (provider, native));
      expect(tester.takeException(), isNull);
    });
  }

  for (final provider in ['custom-source', _github]) {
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
      expect(searches, 1);
      expect(find.text(_longName), findsOneWidget);
      await tester.tap(find.text(_longName));
      await tester.pumpAndSettle();
      final picked = (await result)!;
      expect((picked.provider, picked.id), (provider, '42'));
      expect((picked.episodeIndex, picked.position), (3, 95));
      expect(tester.takeException(), isNull);
    });
  }
}

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/douban_autoplay_resolver.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/design/icons/app_icons.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/tokens.dart';
import 'package:sourin_spike/ui/widgets/home_source_picker_dialog.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;
import 'package:sourin_spike/ui/widgets/source_origin_badge.dart';

Future<void> _mountAndOpenPicker(
  WidgetTester tester, {
  required MediaItem item,
  String? preferProvider,
  String? preferProviderName,
  required DoubanAutoPlayResolver resolver,
  required List<DoubanAutoPlayMatch?> results,
  Brightness brightness = Brightness.light,
  Size surfaceSize = const Size(1280, 800),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = surfaceSize;
  addTearDown(tester.view.reset);

  final theme = AppTheme.themeFor(brightness);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      builder: (_, child) => AppThemeHost(data: theme, child: child!),
      home: Scaffold(
        body: Builder(
          builder: (context) => ui.TextButton(
            onPressed: () async {
              results.add(
                await showHomeSourcePickerDialog(
                  context,
                  item: item,
                  preferProvider: preferProvider,
                  preferProviderName: preferProviderName,
                  resolver: resolver,
                ),
              );
            },
            child: const Text('打开选源弹层'),
          ),
        ),
      ),
    ),
  );

  await tester.tap(find.text('打开选源弹层'));
  await tester.pump();
  await tester.pump(Motion.base);
  await tester.pump();
}

SourceCatalog _sampleOriginCatalog() => const SourceCatalog(
  origins: [
    SourceOrigin(
      id: 'origin-agg-1',
      name: '青禾订阅',
      kind: 'tvbox',
      primaryUrl: 'https://example.com/qinghe.json',
      providerIds: ['src-custom'],
    ),
  ],
);

void main() {
  setUp(() {
    debugHomeSourcePickerSearchRunner = null;
    DoubanAutoPlayResolver.debugResetRunners();
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    CatalogOnlyProviderStore.clear();
  });

  tearDown(() {
    debugHomeSourcePickerSearchRunner = null;
    DoubanAutoPlayResolver.debugResetRunners();
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    CatalogOnlyProviderStore.clear();
  });

  testWidgets(
    '1. 自动搜索、按可用性与相似度排序、排除 demo/catalogOnly、展示聚合徽章及延迟',
    (tester) async {
      SourceOriginRegistry.debugSetCatalog(_sampleOriginCatalog());
      CatalogOnlyProviderStore.sync(const [
        ProviderManifest(
          id: 'csp-douban',
          name: '豆瓣推荐',
          capabilities: Capabilities(vod: false, catalogOnly: true),
        ),
      ]);
      SourceAvailabilityStore.recordAll([
        const SourceAvailabilityResult(
          id: 'src-slow',
          name: '慢速源',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 320,
        ),
        const SourceAvailabilityResult(
          id: 'src-custom',
          name: '高速聚合源',
          status: SourceAvailabilityStatus.available,
          reachable: true,
          latencyMs: 120,
        ),
        const SourceAvailabilityResult(
          id: 'src-login',
          name: '登录源',
          status: SourceAvailabilityStatus.loginRequired,
          reachable: true,
        ),
        const SourceAvailabilityResult(
          id: 'src-catalog',
          name: '仅榜单源',
          status: SourceAvailabilityStatus.catalogOnly,
          reachable: true,
        ),
      ]);

      String? capturedKeyword;
      debugHomeSourcePickerSearchRunner = (keyword, onEvent) async {
        capturedKeyword = keyword;
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'demo',
            providerName: '示例源',
            items: [MediaItem(id: 'demo:1', title: '繁花')],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'csp-douban',
            providerName: '豆瓣推荐',
            items: [MediaItem(id: 'csp-douban:2', title: '繁花')],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-catalog',
            providerName: '仅榜单源',
            items: [MediaItem(id: 'src-catalog:3', title: '繁花')],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-partial',
            providerName: '部分匹配源',
            items: [
              MediaItem(
                id: 'src-partial:4',
                title: '繁花外传幕后特辑',
                year: '2024',
              ),
            ],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-slow',
            providerName: '慢速源',
            items: [
              MediaItem(
                id: 'src-slow:5',
                title: '繁花',
                note: '全30集',
                year: '2023',
              ),
            ],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-login',
            providerName: '登录源',
            items: [MediaItem(id: 'src-login:6', title: '繁花')],
          ),
        );
        onEvent(
          const SearchStreamEvent(
            kind: SearchEventKind.hit,
            provider: 'src-custom',
            providerName: '高速聚合源',
            items: [
              MediaItem(
                id: 'src-custom:7',
                title: '繁花',
                note: '4K高码',
                year: '2023',
              ),
            ],
          ),
        );
        onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
      };

      final results = <DoubanAutoPlayMatch?>[];
      await _mountAndOpenPicker(
        tester,
        item: const MediaItem(id: 'csp-douban:db1', title: '繁花'),
        resolver: const DoubanAutoPlayResolver(),
        results: results,
      );
      await tester.pumpAndSettle();

      expect(capturedKeyword, '繁花');
      expect(find.text('示例源'), findsNothing);
      expect(find.text('豆瓣推荐'), findsNothing);
      expect(find.text('仅榜单源'), findsNothing);

      expect(find.text('高速聚合源'), findsOneWidget);
      expect(find.text('慢速源'), findsOneWidget);
      expect(find.text('登录源'), findsOneWidget);
      expect(find.text('部分匹配源'), findsOneWidget);

      // 聚合归属徽章 + 延迟/状态文案（无可用性记录的 src-partial 不伪造延迟）
      expect(find.byType(SourceOriginBadge), findsOneWidget);
      expect(find.text('青禾订阅'), findsOneWidget);
      expect(find.text('可用 · 120 ms'), findsOneWidget);
      expect(find.text('可用 · 320 ms'), findsOneWidget);
      expect(find.text('需登录'), findsOneWidget);
      expect(find.textContaining('ms'), findsNWidgets(2));

      // 排序：同高相似度档按可用性延迟（高速聚合源 120ms < 慢速源 320ms < 登录源），低相似度放最后
      final yFast = tester.getTopLeft(find.text('高速聚合源')).dy;
      final ySlow = tester.getTopLeft(find.text('慢速源')).dy;
      final yLogin = tester.getTopLeft(find.text('登录源')).dy;
      final yPartial = tester.getTopLeft(find.text('部分匹配源')).dy;
      expect(yFast, lessThan(ySlow));
      expect(ySlow, lessThan(yLogin));
      expect(yLogin, lessThan(yPartial));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('2. 点击「直接播放」返回完整 DoubanAutoPlayMatch（含按线路兜底拉取剧集）', (
    tester,
  ) async {
    debugHomeSourcePickerSearchRunner = (keyword, onEvent) async {
      onEvent(
        const SearchStreamEvent(
          kind: SearchEventKind.hit,
          provider: 'src-direct',
          providerName: '极速影院',
          items: [
            MediaItem(
              id: 'src-direct:m100',
              title: '三体',
              cover: 'https://img.example.com/santi.jpg',
              note: '全30集',
              year: '2023',
            ),
          ],
        ),
      );
      onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
    };

    final detailCalls = <(String, String)>[];
    final episodeCalls = <(String, String, String)>[];
    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async {
        detailCalls.add((provider, id));
        return const MediaDetail(
          id: 'src-direct:m100',
          title: '三体',
          cover: 'https://img.example.com/santi-detail.jpg',
          sources: [
            PlaySource(code: 'empty-line', title: '空线路'),
            PlaySource(code: 'hd-line', title: '高清主线', count: 2),
          ],
        );
      },
      episodesRunner: (provider, id, code) async {
        episodeCalls.add((provider, id, code));
        if (code == 'empty-line') return const <Episode>[];
        return const [
          Episode(id: 'ep-hd-1', title: '第1集', index: 1, flag: 'hd-line'),
          Episode(id: 'ep-hd-2', title: '第2集', index: 2, flag: 'hd-line'),
        ];
      },
    );

    final results = <DoubanAutoPlayMatch?>[];
    await _mountAndOpenPicker(
      tester,
      item: const MediaItem(id: 'csp-douban:s1', title: '三体'),
      resolver: resolver,
      results: results,
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('直接播放'));
    await tester.pumpAndSettle();

    expect(detailCalls, [('src-direct', 'm100')]);
    expect(episodeCalls, [
      ('src-direct', 'm100', 'empty-line'),
      ('src-direct', 'm100', 'hd-line'),
    ]);
    expect(results, hasLength(1));
    final match = results.single!;
    expect(match.provider, 'src-direct');
    expect(match.providerName, '极速影院');
    expect(match.mediaId, 'm100');
    expect(match.title, '三体');
    expect(match.cover, 'https://img.example.com/santi-detail.jpg');
    expect(match.sourceCode, 'hd-line');
    expect(match.episodeId, 'ep-hd-1');
    expect(match.episodeTitle, '第1集');
    expect(match.episodes, hasLength(2));
    expect(match.episodeIndex, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('3. 点击「线路」展开多条线路并点选第二条线路精确匹配 sourceCode 与 episodeId', (
    tester,
  ) async {
    debugHomeSourcePickerSearchRunner = (keyword, onEvent) async {
      onEvent(
        const SearchStreamEvent(
          kind: SearchEventKind.hit,
          provider: 'src-multi',
          providerName: '多线影院',
          items: [MediaItem(id: 'src-multi:vid9', title: '漫长的季节')],
        ),
      );
      onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
    };

    var detailFetchCount = 0;
    final episodeCalls = <String>[];
    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async {
        detailFetchCount++;
        return const MediaDetail(
          id: 'src-multi:vid9',
          title: '漫长的季节',
          sources: [
            PlaySource(code: 'line-a', title: '蓝光一号线', count: 12),
            PlaySource(code: 'line-b', title: '备用二号线', count: 12),
          ],
        );
      },
      episodesRunner: (provider, id, code) async {
        episodeCalls.add(code);
        if (code == 'line-b') {
          return const [
            Episode(id: 'ep-line-b-01', title: '第01集', index: 1, flag: 'line-b'),
            Episode(id: 'ep-line-b-02', title: '第02集', index: 2, flag: 'line-b'),
          ];
        }
        return const [
          Episode(id: 'ep-line-a-01', title: '第01集', index: 1, flag: 'line-a'),
        ];
      },
    );

    final results = <DoubanAutoPlayMatch?>[];
    await _mountAndOpenPicker(
      tester,
      item: const MediaItem(id: 'csp-douban:m9', title: '漫长的季节'),
      resolver: resolver,
      results: results,
      brightness: Brightness.dark,
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('线路'));
    await tester.pumpAndSettle();

    expect(detailFetchCount, 1);
    expect(find.text('蓝光一号线'), findsOneWidget);
    expect(find.text('备用二号线'), findsOneWidget);

    await tester.tap(find.text('备用二号线'));
    await tester.pumpAndSettle();

    // 复用详情缓存，不再重复拉详情
    expect(detailFetchCount, 1);
    expect(episodeCalls, ['line-b']);
    expect(results, hasLength(1));
    final match = results.single!;
    expect(match.provider, 'src-multi');
    expect(match.mediaId, 'vid9');
    expect(match.sourceCode, 'line-b');
    expect(match.episodeId, 'ep-line-b-01');
    expect(match.episodes, hasLength(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('4. 首个源拉详情失败留在弹窗显示错误，改点第二个源成功返回', (tester) async {
    SourceAvailabilityStore.recordAll([
      const SourceAvailabilityResult(
        id: 'src-bad',
        name: '故障源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 50,
      ),
      const SourceAvailabilityResult(
        id: 'src-good',
        name: '稳定源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 180,
      ),
    ]);

    debugHomeSourcePickerSearchRunner = (keyword, onEvent) async {
      onEvent(
        const SearchStreamEvent(
          kind: SearchEventKind.hit,
          provider: 'src-bad',
          providerName: '故障源',
          items: [MediaItem(id: 'src-bad:b1', title: '狂飙')],
        ),
      );
      onEvent(
        const SearchStreamEvent(
          kind: SearchEventKind.hit,
          provider: 'src-good',
          providerName: '稳定源',
          items: [MediaItem(id: 'src-good:g2', title: '狂飙')],
        ),
      );
      onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
    };

    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async {
        if (provider == 'src-bad') {
          throw StateError('源站超时无响应');
        }
        return const MediaDetail(
          id: 'src-good:g2',
          title: '狂飙',
          sources: [PlaySource(code: 'main', title: '主线路')],
          episodes: [
            Episode(id: 'good-ep-1', title: '第1集', index: 1, flag: 'main'),
          ],
        );
      },
    );

    final results = <DoubanAutoPlayMatch?>[];
    await _mountAndOpenPicker(
      tester,
      item: const MediaItem(id: 'csp-douban:kb', title: '狂飙'),
      resolver: resolver,
      results: results,
    );
    await tester.pumpAndSettle();

    final playButtons = find.text('直接播放');
    expect(playButtons, findsNWidgets(2));

    // 先点排序第一的「故障源」
    await tester.tap(playButtons.first);
    await tester.pumpAndSettle();

    // 留在弹窗内并显示内联错误
    expect(results, isEmpty);
    expect(find.text('选择播放源'), findsOneWidget);
    expect(find.textContaining('源站超时无响应'), findsOneWidget);

    // 改点第二个「稳定源」成功返回
    await tester.tap(playButtons.last);
    await tester.pumpAndSettle();

    expect(results, hasLength(1));
    final match = results.single!;
    expect(match.provider, 'src-good');
    expect(match.mediaId, 'g2');
    expect(match.episodeId, 'good-ep-1');
    expect(match.sourceCode, 'main');
    expect(tester.takeException(), isNull);
  });

  testWidgets('5. 传入普通源 preferProvider 时置顶展示且不与搜索命中重复，关闭即取消未完成搜索', (
    tester,
  ) async {
    SourceAvailabilityStore.recordAll([
      const SourceAvailabilityResult(
        id: 'src-current',
        name: '当前普通源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 420,
      ),
      const SourceAvailabilityResult(
        id: 'src-faster',
        name: '更快的其他源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 60,
      ),
    ]);

    final searchCompleter = Completer<void>();
    late bool Function(SearchStreamEvent) capturedOnEvent;
    debugHomeSourcePickerSearchRunner = (keyword, onEvent) async {
      capturedOnEvent = onEvent;
      onEvent(
        const SearchStreamEvent(
          kind: SearchEventKind.hit,
          provider: 'src-faster',
          providerName: '更快的其他源',
          items: [MediaItem(id: 'src-faster:f1', title: '庆余年')],
        ),
      );
      // 搜索命中同一 provider + mediaId，必须去重合并而不重复展示
      onEvent(
        const SearchStreamEvent(
          kind: SearchEventKind.hit,
          provider: 'src-current',
          providerName: '当前普通源',
          items: [MediaItem(id: 'src-current:c77', title: '庆余年', note: '全46集')],
        ),
      );
      await searchCompleter.future;
    };

    final results = <DoubanAutoPlayMatch?>[];
    await _mountAndOpenPicker(
      tester,
      item: const MediaItem(
        id: 'src-current:c77',
        title: '庆余年',
        year: '2019',
        provider: 'src-current',
      ),
      preferProvider: 'src-current',
      preferProviderName: '当前普通源',
      resolver: const DoubanAutoPlayResolver(),
      results: results,
    );
    await tester.pump();

    expect(find.text('当前源'), findsOneWidget);
    expect(find.text('当前普通源'), findsOneWidget);
    expect(find.text('更快的其他源'), findsOneWidget);
    // 虽然后者延迟更低，但当前普通源置顶
    final yCurrent = tester.getTopLeft(find.text('当前普通源')).dy;
    final yFaster = tester.getTopLeft(find.text('更快的其他源')).dy;
    expect(yCurrent, lessThan(yFaster));

    // 关闭弹层后，未完成的搜索回调立即返回 false 以取消底层流
    await tester.tap(find.byIcon(AppIcons.close));
    await tester.pump();
    final acceptedAfterClose = capturedOnEvent(
      const SearchStreamEvent(
        kind: SearchEventKind.hit,
        provider: 'src-late',
        providerName: '迟到源',
        items: [MediaItem(id: 'src-late:l9', title: '庆余年')],
      ),
    );
    expect(acceptedAfterClose, isFalse);
    searchCompleter.complete();
    await tester.pump(Motion.base);
    await tester.pump();

    expect(results, [null]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('6. 窄屏与深色主题下点击行主体可直接播放且无溢出', (tester) async {
    SourceOriginRegistry.debugSetCatalog(_sampleOriginCatalog());
    SourceAvailabilityStore.recordAll([
      const SourceAvailabilityResult(
        id: 'src-custom',
        name: '自定义极速源',
        status: SourceAvailabilityStatus.available,
        reachable: true,
        latencyMs: 95,
      ),
    ]);

    debugHomeSourcePickerSearchRunner = (keyword, onEvent) async {
      onEvent(
        const SearchStreamEvent(
          kind: SearchEventKind.hit,
          provider: 'src-custom',
          providerName: '自定义极速源',
          items: [
            MediaItem(
              id: 'src-custom:q1',
              title: '流浪地球2 超长副标题展示测试避免布局溢出',
              note: '4K HDR 原盘',
              year: '2023',
            ),
          ],
        ),
      );
      onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
    };

    final resolver = DoubanAutoPlayResolver(
      detailRunner: (provider, id) async => const MediaDetail(
        id: 'src-custom:q1',
        title: '流浪地球2',
        episodes: [Episode(id: 'ep-q1', title: '正片', index: 1, flag: 'custom')],
      ),
    );

    final results = <DoubanAutoPlayMatch?>[];
    await _mountAndOpenPicker(
      tester,
      item: const MediaItem(id: 'csp-douban:earth2', title: '流浪地球2'),
      resolver: resolver,
      results: results,
      brightness: Brightness.dark,
      surfaceSize: const Size(390, 844),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('流浪地球2 超长副标题展示测试避免布局溢出'));
    await tester.pumpAndSettle();

    expect(results, hasLength(1));
    expect(results.single!.provider, 'src-custom');
    expect(results.single!.episodeId, 'ep-q1');
    expect(results.single!.sourceCode, 'custom');
    expect(tester.takeException(), isNull);
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/danmaku_search_page.dart';
import 'package:sourin_spike/ui/home_page.dart'
    show homeSourceList, providesHomeContent;
import 'package:sourin_spike/ui/widgets/danmaku_info_panel.dart';
import 'package:sourin_spike/ui/widgets/danmaku_settings_dialog.dart';
import 'package:sourin_spike/ui/widgets/marketplace_sheets.dart'
    show marketplaceVisualForPlugin;

Widget _wrapApp(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: AppTheme.themeFor(Brightness.dark),
  home: Scaffold(backgroundColor: const Color(0xFF0A0B0D), body: child),
);

DanmakuSettingsState _baseSettingsState({
  String searchKeyword = '',
  List<DanmakuMatch> searchResults = const <DanmakuMatch>[],
  bool searchSearched = false,
}) => DanmakuSettingsState(
  enabled: true,
  appId: '',
  appSecret: '',
  fontScale: 1.0,
  opacity: 0.9,
  speed: 1.0,
  area: 0.6,
  loading: false,
  count: 42,
  sourceLine: '示例剧集 · 第1集',
  searchKeyword: searchKeyword,
  searchResults: searchResults,
  searchSearched: searchSearched,
);

void main() {
  group('DanmakuSettingsDialog 解绑 / 恢复自动 / 独立弹幕插件来源', () {
    testWidgets(
      'dan-api 解绑与恢复自动切换回调正确触发，动态独立弹幕插件开关/搜索/解绑/恢复自动均真实回调',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 1000);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        var unbindDanApiCalls = 0;
        var restoreDanApiCalls = 0;
        final toggled = <(String, bool)>[];
        final openedSearch = <String>[];
        final unboundPlugins = <String>[];
        final restoredPlugins = <String>[];

        var danApiBound = true;
        var danApiSuppressed = false;
        var pluginAlphaBound = true;
        var pluginAlphaSuppressed = false;
        var pluginBetaSuppressed = true;

        await tester.pumpWidget(
          _wrapApp(
            StatefulBuilder(
              builder: (context, setState) {
                return DanmakuSettingsDialog(
                  fill: false,
                  state: _baseSettingsState(),
                  onSetEnabled: (_) {},
                  onSetFontScale: (_) {},
                  onSetOpacity: (_) {},
                  onSetSpeed: (_) {},
                  onSetArea: (_) {},
                  onReload: () {},
                  onClose: () {},
                  onOpenSearch: () {},
                  danApiBound: danApiBound,
                  danApiSuppressed: danApiSuppressed,
                  danApiDetail: danApiBound ? '手动绑定：星际巡航 第1集' : null,
                  onUnbindDanApi: () {
                    unbindDanApiCalls++;
                    setState(() {
                      danApiBound = false;
                      danApiSuppressed = true;
                    });
                  },
                  onRestoreDanApiAuto: () {
                    restoreDanApiCalls++;
                    setState(() {
                      danApiSuppressed = false;
                    });
                  },
                  pluginSources: [
                    DanmakuPluginSourceView(
                      pluginId: 'dm-alpha',
                      name: '社区弹幕源 Alpha',
                      enabled: true,
                      bound: pluginAlphaBound,
                      suppressed: pluginAlphaSuppressed,
                      count: 128,
                      detail: pluginAlphaBound ? '已绑定：星际巡航 第1集' : '',
                    ),
                    DanmakuPluginSourceView(
                      pluginId: 'dm-beta',
                      name: '社区弹幕源 Beta',
                      enabled: true,
                      bound: false,
                      suppressed: pluginBetaSuppressed,
                    ),
                  ],
                  onTogglePluginSource: (id, on) => toggled.add((id, on)),
                  onOpenPluginSearch: openedSearch.add,
                  onUnbindPlugin: (id) {
                    unboundPlugins.add(id);
                    if (id == 'dm-alpha') {
                      setState(() {
                        pluginAlphaBound = false;
                        pluginAlphaSuppressed = true;
                      });
                    }
                  },
                  onRestorePluginAuto: (id) {
                    restoredPlugins.add(id);
                    if (id == 'dm-beta') {
                      setState(() {
                        pluginBetaSuppressed = false;
                      });
                    }
                  },
                  probeOverride: (_) async =>
                      const DanmakuLocalStatus(online: false),
                );
              },
            ),
          ),
        );
        await tester.pump();

        // 切到「弹幕来源」页签
        await tester.tap(find.text('弹幕来源'));
        await tester.pump(const Duration(milliseconds: 100));

        // 验证 dan-api 与两路独立弹幕插件均已渲染
        expect(find.byKey(const ValueKey('danmaku-feed-danApi')), findsOneWidget);
        expect(find.byKey(const ValueKey('danmaku-plugin-dm-alpha')), findsOneWidget);
        expect(find.byKey(const ValueKey('danmaku-plugin-dm-beta')), findsOneWidget);
        expect(find.text('社区弹幕源 Alpha'), findsOneWidget);
        expect(find.text('社区弹幕源 Beta'), findsOneWidget);

        // 1) 点击 dan-api 解绑 -> 状态切换为「已解绑（不再自动匹配）」并露出「恢复自动」
        final danApiUnbindBtn = find.byKey(
          const ValueKey('danmaku-feed-danApi-unbind'),
        );
        expect(danApiUnbindBtn, findsOneWidget);
        await tester.ensureVisible(danApiUnbindBtn);
        await tester.tap(danApiUnbindBtn);
        await tester.pump();

        expect(unbindDanApiCalls, 1);
        expect(find.text('已解绑（不再自动匹配）'), findsWidgets);
        final danApiRestoreBtn = find.byKey(
          const ValueKey('danmaku-feed-danApi-restore'),
        );
        expect(danApiRestoreBtn, findsOneWidget);

        // 2) 点击 dan-api「恢复自动」
        await tester.ensureVisible(danApiRestoreBtn);
        await tester.tap(danApiRestoreBtn);
        await tester.pump();
        expect(restoreDanApiCalls, 1);
        expect(danApiRestoreBtn, findsNothing);

        // 3) 独立弹幕插件 Alpha 点击「解绑」
        final alphaUnbindBtn = find.byKey(
          const ValueKey('danmaku-plugin-unbind-dm-alpha'),
        );
        expect(alphaUnbindBtn, findsOneWidget);
        await tester.ensureVisible(alphaUnbindBtn);
        await tester.tap(alphaUnbindBtn);
        await tester.pump();
        expect(unboundPlugins, ['dm-alpha']);
        expect(
          find.byKey(const ValueKey('danmaku-plugin-restore-dm-alpha')),
          findsOneWidget,
        );

        // 4) 独立弹幕插件 Beta 点击「恢复自动」
        final betaRestoreBtn = find.byKey(
          const ValueKey('danmaku-plugin-restore-dm-beta'),
        );
        expect(betaRestoreBtn, findsOneWidget);
        await tester.ensureVisible(betaRestoreBtn);
        await tester.tap(betaRestoreBtn);
        await tester.pump();
        expect(restoredPlugins, ['dm-beta']);

        // 5) 点击插件 Beta 的「搜索…」回调精准带上 pluginId
        final betaRow = find.byKey(const ValueKey('danmaku-plugin-dm-beta'));
        final betaSearchBtn = find.descendant(
          of: betaRow,
          matching: find.text('搜索…'),
        );
        expect(betaSearchBtn, findsOneWidget);
        await tester.ensureVisible(betaSearchBtn);
        await tester.tap(betaSearchBtn);
        await tester.pump();
        expect(openedSearch, ['dm-beta']);

        // 6) 点击插件 Alpha 整行开关，触发 onTogglePluginSource('dm-alpha', false)
        await tester.tap(find.text('社区弹幕源 Alpha'));
        await tester.pump();
        expect(toggled, [('dm-alpha', false)]);
      },
    );
  });

  group('DanmakuInfoPanel 插件渠道展示与精准解绑', () {
    testWidgets(
      '展示独立弹幕插件渠道并只对 unbindable 路触发 onUnbindView(route, pluginId)',
      (tester) async {
        final unboundViews = <DanmakuBindRouteView>[];
        const data = DanmakuInfoData(
          source: DanmakuInfoSource.plugin,
          count: 86,
          title: '星际巡航 第1集',
          enabled: true,
          aggregate: <DanmakuAggregateFeed>[
            DanmakuAggregateFeed(label: '本片源自带', count: 10),
            DanmakuAggregateFeed(label: '弹幕插件', count: 76),
          ],
          bindings: <DanmakuBindRouteView>[
            DanmakuBindRouteView(
              route: DanmakuBindRoute.sourceNative,
              label: '本片源自带',
              bound: true,
              active: true,
              unbindable: false,
            ),
            DanmakuBindRouteView(
              route: DanmakuBindRoute.plugin,
              pluginId: 'dm-alpha',
              label: '社区弹幕源 Alpha',
              workTitle: '星际巡航',
              episodeNo: 1,
              episodeTitle: '启程',
              bindKey: 'ep-alpha-1',
              bound: true,
              active: true,
              unbindable: true,
            ),
            DanmakuBindRouteView(
              route: DanmakuBindRoute.danApi,
              label: 'dan-api',
              bound: false,
              active: false,
              unbindable: false,
            ),
          ],
        );

        await tester.pumpWidget(
          _wrapApp(
            Align(
              alignment: Alignment.topRight,
              child: SizedBox(
                width: 320,
                child: DanmakuInfoPanel(
                  data: data,
                  onUnbindView: unboundViews.add,
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.textContaining('弹幕插件'), findsWidgets);
        expect(find.textContaining('社区弹幕源 Alpha'), findsWidgets);

        // 仅可解绑的插件路应提供解绑按钮，本片源自带不可解绑
        final unbindFinder = find.text('解绑');
        expect(unbindFinder, findsOneWidget);
        await tester.ensureVisible(unbindFinder);
        await tester.tap(unbindFinder);
        await tester.pump();

        expect(unboundViews, hasLength(1));
        expect(unboundViews.single.route, DanmakuBindRoute.plugin);
        expect(unboundViews.single.pluginId, 'dm-alpha');
      },
    );
  });

  group('DanmakuSearchPage 独立弹幕插件搜索与候选绑定', () {
    testWidgets(
      '支持 initialPluginId 初始聚焦插件渠道、展示类型/年份/集数元信息并回调搜索与单集绑定',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final danApiSearches = <String>[];
        final pluginSearches = <(String, String)>[];
        final pickedCandidates = <(String, PluginDanmakuCandidate)>[];

        const candidate = PluginDanmakuCandidate(
          workId: 'work-001',
          workTitle: '星际巡航',
          episodeId: 'ep-001',
          episodeTitle: '第1集 启程',
          episodeNumber: 1,
          episodeCount: 12,
          mediaType: 'tv',
          typeDescription: '动画剧集',
          year: 2025,
          source: '社区弹幕库',
        );

        var pluginLoading = false;
        late StateSetter searchSetState;

        await tester.pumpWidget(
          _wrapApp(
            StatefulBuilder(
              builder: (context, setState) {
                searchSetState = setState;
                return DanmakuSearchPage(
                  state: _baseSettingsState(
                    searchKeyword: '星际巡航',
                    searchSearched: true,
                    searchResults: const <DanmakuMatch>[
                      DanmakuMatch(
                        episodeId: 10001,
                        animeTitle: '星际巡航',
                        episodeTitle: '第1集',
                        typeDescription: '番剧',
                        year: 2025,
                        episodeCount: 12,
                      ),
                    ],
                  ),
                  localTitles: const <String>['第1集', '第2集'],
                  workTitle: '星际巡航',
                  initialPluginId: 'dm-alpha',
                  pluginChannels: <DanmakuPluginSearchChannel>[
                    DanmakuPluginSearchChannel(
                      pluginId: 'dm-alpha',
                      name: '社区弹幕源 Alpha',
                      loading: pluginLoading,
                      searched: true,
                      results: const <PluginDanmakuCandidate>[candidate],
                    ),
                  ],
                  onSearch: danApiSearches.add,
                  onPickMatch: (_) {},
                  onBatchBind: (_) {},
                  onPluginSearch: (pid, kw) {
                    pluginSearches.add((pid, kw));
                    setState(() => pluginLoading = true);
                  },
                  onPluginPickCandidate: (pid, c) =>
                      pickedCandidates.add((pid, c)),
                  onClose: () {},
                );
              },
            ),
          ),
        );
        await tester.pump();

        // 1) 初始聚焦 dm-alpha 时展示候选标题与元信息（类型 · 年份 · 集数 · 来源）
        expect(find.text('星际巡航 · 第1集 启程'), findsOneWidget);
        expect(find.text('动画剧集 · 2025 · 共12集 · 社区弹幕库'), findsOneWidget);

        // 2) 点「绑定当前集」触发 onPluginPickCandidate('dm-alpha', candidate)
        final bindBtn = find.text('绑定当前集');
        expect(bindBtn, findsOneWidget);
        await tester.ensureVisible(bindBtn);
        await tester.tap(bindBtn);
        await tester.pump();
        expect(pickedCandidates, hasLength(1));
        expect(pickedCandidates.single.$1, 'dm-alpha');
        expect(pickedCandidates.single.$2.episodeId, 'ep-001');

        // 3) 留在 dm-alpha 渠道点「搜索弹幕」只打插件搜索，不误打 dan-api
        final searchBtn = find.byIcon(Icons.search);
        expect(searchBtn, findsOneWidget);
        await tester.tap(searchBtn);
        await tester.pump();
        expect(pluginSearches, [('dm-alpha', '星际巡航')]);
        expect(danApiSearches, isEmpty);

        // 模拟宿主完成上一轮插件搜索，复位 _dispatching
        searchSetState(() => pluginLoading = false);
        await tester.pump();

        // 4) 切到「全部」渠道再次点「搜索弹幕」，同时触发 dan-api 与插件搜索，并展示 dan-api 元信息
        await tester.tap(find.text('全部'));
        await tester.pump();
        expect(find.text('番剧 · 2025 · 共12集'), findsOneWidget);

        await tester.tap(searchBtn);
        await tester.pump();
        expect(danApiSearches, ['星际巡航']);
        expect(pluginSearches, [('dm-alpha', '星际巡航'), ('dm-alpha', '星际巡航')]);
      },
    );
  });

  group('扩展市场标签与首页独立弹幕插件过滤', () {
    test('marketplaceVisualForPlugin 正确识别 danmaku 与 short-drama 标签', () {
      final scheme = AppTheme.themeFor(Brightness.dark).colorScheme;
      final danmakuVisual = marketplaceVisualForPlugin('danmaku', scheme, true);
      final shortDramaVisual = marketplaceVisualForPlugin(
        'short-drama',
        scheme,
        true,
      );
      final danmakuLight = marketplaceVisualForPlugin('DANMAKU', scheme, false);

      expect(danmakuVisual.label, '弹幕源');
      expect(danmakuLight.label, '弹幕源');
      expect(shortDramaVisual.label, '短剧');
    });

    test('providesHomeContent 与 homeSourceList 排除独立弹幕插件且保留正常点播源', () {
      const standaloneBySourceType = ProviderManifest(
        id: 'dm-standalone-type',
        name: '独立弹幕源 A',
        sourceType: 'danmaku',
        capabilities: Capabilities(vod: true, danmaku: true),
      );
      const standaloneByCaps = ProviderManifest(
        id: 'dm-standalone-caps',
        name: '独立弹幕源 B',
        capabilities: Capabilities(vod: false, live: false, danmaku: true),
      );
      const normalVodWithDanmaku = ProviderManifest(
        id: 'vod-normal',
        name: '常规点播源',
        sourceType: 'vod',
        capabilities: Capabilities(vod: true, danmaku: true),
      );
      const shortDramaSource = ProviderManifest(
        id: 'short-drama-1',
        name: '短剧片库',
        sourceType: 'short-drama',
        capabilities: Capabilities(vod: true, shortDrama: true),
      );

      expect(standaloneBySourceType.isStandaloneDanmaku, isTrue);
      expect(standaloneByCaps.isStandaloneDanmaku, isTrue);
      expect(normalVodWithDanmaku.isStandaloneDanmaku, isFalse);
      expect(shortDramaSource.isShortDrama, isTrue);

      expect(providesHomeContent(standaloneBySourceType), isFalse);
      expect(providesHomeContent(standaloneByCaps), isFalse);
      expect(providesHomeContent(normalVodWithDanmaku), isTrue);
      expect(providesHomeContent(shortDramaSource), isTrue);

      final visible = homeSourceList(const <ProviderManifest>[
        standaloneBySourceType,
        normalVodWithDanmaku,
        standaloneByCaps,
        shortDramaSource,
      ]);
      expect(visible.map((p) => p.id).toList(), [
        'vod-normal',
        'short-drama-1',
      ]);
    });
  });
}

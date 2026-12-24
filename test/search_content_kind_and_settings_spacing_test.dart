import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart' show AppThemeHost;
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/search_page.dart';
import 'package:sourin_spike/ui/settings_page.dart';
import 'package:sourin_spike/ui/tokens.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';
import 'package:sourin_spike/ui/widgets/poster_card.dart';
import 'package:sourin_spike/ui/widgets/settings_home_mode_panel.dart';
import 'package:sourin_spike/ui/widgets/settings_kit.dart';
import 'package:sourin_spike/ui/widgets/settings_motion_panel.dart';

Widget _host(Widget child, {Brightness brightness = Brightness.light}) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    builder: (_, c) => AppThemeHost(
      data: theme,
      child: ToastHost(child: c ?? const SizedBox.shrink()),
    ),
    home: Scaffold(body: child),
  );
}

SearchStreamEvent _hit(String provider, String name, List<MediaItem> items) =>
    SearchStreamEvent(
      kind: SearchEventKind.hit,
      provider: provider,
      providerName: name,
      items: items,
    );

Future<dynamic> _settingsTransport(String cmd, Map<String, dynamic>? args) async {
  switch (cmd) {
    case 'list_providers':
      return const <dynamic>[];
    case 'list_plugins':
      return const <String, dynamic>{
        'plugins': <dynamic>[],
        'failed': <dynamic>[],
      };
    case 'remote_status_cmd':
      return const <String, dynamic>{
        'running': false,
        'url': '',
        'port': 8642,
        'pin': '',
        'fixed_pin': '',
        'lan_ip': '',
        'reachable': false,
        'qr_svg': '',
      };
    case 'remote_auto_start_get':
      return const <String, dynamic>{'enabled': false};
    case 'list_skip_markers':
      return const <dynamic>[];
    case 'list_plugin_sources':
      return const <String, dynamic>{};
    case 'list_tvbox_sources':
      return const <String, dynamic>{'sources': <dynamic>[]};
    default:
      return null;
  }
}

void main() {
  setUp(() {
    UiPrefs.debugResetForTest();
    Device.overrideKind(DeviceKind.desktop);
    SourinCore.debugCallAsyncTransport = null;
    SearchPageState.debugAggChannelNamesFetcher = () async => const {};
  });

  tearDown(() {
    Device.overrideKind(null);
    SourinCore.debugCallAsyncTransport = null;
    SearchPageState.debugAggChannelNamesFetcher = null;
    UiPrefs.debugResetForTest();
  });

  group('1. 搜索内容大类识别与多源影视排序优先', () {
    test('classifySearchEntryKind 正确识别音乐合集/UGC短视频与影视正片', () {
      expect(
        classifySearchEntryKind(
          provider: 'kuwo-music',
          sourceName: '音乐合集',
          item: const MediaItem(id: 'kuwo-music:1', title: '罗小黑主题曲'),
        ),
        SearchContentKind.videoMusic,
      );
      expect(
        classifySearchEntryKind(
          provider: 'listen-sea',
          sourceName: '听海曲库',
          item: const MediaItem(id: 'listen-sea:1', title: '罗小黑配乐'),
        ),
        SearchContentKind.videoMusic,
      );
      expect(
        classifySearchEntryKind(
          provider: 'ugc-feed',
          sourceName: '社区频道',
          item: const MediaItem(
            id: 'ugc-feed:1',
            title: '罗小黑手工黏土教程',
            note: '1:23',
          ),
        ),
        SearchContentKind.videoMusic,
      );
      expect(
        classifySearchEntryKind(
          provider: 'ugc-feed',
          sourceName: '个人小号频道',
          item: const MediaItem(
            id: 'ugc-feed:2',
            title: '罗小黑二创混剪',
            note: 'UP主: 某创作者',
          ),
        ),
        SearchContentKind.videoMusic,
      );
      expect(
        classifySearchEntryKind(
          provider: 'film-hub',
          sourceName: '极速影视',
          item: const MediaItem(
            id: 'film-hub:101',
            title: '罗小黑战记',
            note: 'HD国语中字',
          ),
        ),
        SearchContentKind.filmTv,
      );
    });

    test('aggregateSearchHits 混合命中时归类正确，且多源影视正片排在音乐合集与短视频之前', () {
      final groups = <SearchHitGroup>[
        (
          provider: 'music-pack',
          name: '音乐合集',
          items: const [
            MediaItem(id: 'music-pack:1', title: '罗小黑', note: '3:42'),
          ],
        ),
        (
          provider: 'short-ugc',
          name: '手工短视频',
          items: const [
            MediaItem(id: 'short-ugc:2', title: '罗小黑手工小剧场', note: '0:45'),
          ],
        ),
        (
          provider: 'film-a',
          name: '蓝光影院',
          items: const [
            MediaItem(id: 'film-a:10', title: '罗小黑战记', note: '1080P'),
            MediaItem(id: 'film-a:11', title: '罗小黑', note: '全40集'),
          ],
        ),
        (
          provider: 'film-b',
          name: '极速影库',
          items: const [
            MediaItem(id: 'film-b:20', title: '罗小黑战记', note: '4K'),
          ],
        ),
      ];

      final works = aggregateSearchHits('罗小黑', groups);
      expect(works, hasLength(3));

      // 「罗小黑」同时被音乐合集与影视源命中，应归为影视且是多源正片
      final lxh = works.firstWhere((w) => w.primaryItem.title == '罗小黑');
      expect(lxh.contentKind, SearchContentKind.filmTv);
      expect(lxh.sourceCount, 2);

      // 多源影视正片（罗小黑 / 罗小黑战记）全部排在单源短视频之前
      expect(works.last.primaryItem.title, '罗小黑手工小剧场');
      expect(works.last.contentKind, SearchContentKind.videoMusic);
      expect(
        works
            .take(2)
            .every((w) => w.contentKind == SearchContentKind.filmTv),
        isTrue,
      );
    });

    test('同名仅被音乐/短视频命中时排在多源影视正片后面', () {
      final groups = <SearchHitGroup>[
        (
          provider: 'kuwo-agg',
          name: '裤峨音乐合集',
          items: const [
            MediaItem(id: 'kuwo-agg:1', title: '罗小黑', note: '2:15'),
          ],
        ),
        (
          provider: 'film-a',
          name: '影视源甲',
          items: const [
            MediaItem(id: 'film-a:1', title: '罗小黑战记', note: 'HD'),
          ],
        ),
        (
          provider: 'film-b',
          name: '影视源乙',
          items: const [
            MediaItem(id: 'film-b:1', title: '罗小黑战记', note: '4K'),
          ],
        ),
      ];

      final works = aggregateSearchHits('罗小黑', groups);
      expect(works.map((w) => w.primaryItem.title).toList(), [
        '罗小黑战记',
        '罗小黑',
      ]);
      expect(works[0].contentKind, SearchContentKind.filmTv);
      expect(works[1].contentKind, SearchContentKind.videoMusic);
    });
  });

  group('2. 搜索页内容类型筛选切换 UI', () {
    testWidgets('纯影视结果不显示内容类型切换条；混合结果可切换全部/影视/视频/音乐，选单源时展示完整条目', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_host(const SearchPage()));
      await tester.pump();
      final st = tester.state<SearchPageState>(find.byType(SearchPage));
      st.debugSetProviderCount(4);

      // 场景 A：纯影视结果 → 不显示筛选切换条
      st.debugBeginSearch('三体');
      st.debugFeedHit(
        _hit('film-a', '电影天堂', const [
          MediaItem(id: 'film-a:1', title: '三体', note: '全30集'),
        ]),
      );
      st.debugEndSearch();
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('search-content-kind-switch')),
        findsNothing,
      );

      // 场景 B：混合影视 + 音乐合集/短视频 → 显示筛选切换条与数量
      st.debugBeginSearch('罗小黑');
      st.debugFeedHit(
        _hit('music-a', '音乐合集', const [
          MediaItem(id: 'music-a:1', title: '罗小黑主题曲合集', note: '3:18'),
        ]),
      );
      st.debugFeedHit(
        _hit('film-a', '蓝光影视', const [
          MediaItem(id: 'film-a:1', title: '罗小黑战记', note: 'HD'),
        ]),
      );
      st.debugFeedHit(
        _hit('film-b', '极速影库', const [
          MediaItem(id: 'film-b:1', title: '罗小黑战记', note: '4K'),
        ]),
      );
      st.debugEndSearch();
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('search-content-kind-switch')),
        findsOneWidget,
      );
      expect(find.text('全部 2'), findsOneWidget);
      expect(find.text('影视 1'), findsOneWidget);
      expect(find.text('视频/音乐 1'), findsOneWidget);

      // 「全部」视角下多源影视正片排在音乐合集前（更靠左/靠上）
      final filmRect = tester.getRect(
        find.byWidgetPredicate((w) => w is PosterCard && w.title == '罗小黑战记'),
      );
      final musicRect = tester.getRect(
        find.byWidgetPredicate(
          (w) => w is PosterCard && w.title == '罗小黑主题曲合集',
        ),
      );
      expect(
        filmRect.top * 10000 + filmRect.left,
        lessThan(musicRect.top * 10000 + musicRect.left),
      );

      // 切到「影视」→ 只剩正片
      await tester.tap(find.byKey(const Key('search-content-kind-film-tv')));
      await tester.pumpAndSettle();
      expect(
        find.byWidgetPredicate((w) => w is PosterCard && w.title == '罗小黑战记'),
        findsOneWidget,
      );
      expect(
        find.byWidgetPredicate(
          (w) => w is PosterCard && w.title == '罗小黑主题曲合集',
        ),
        findsNothing,
      );

      // 切到「视频/音乐」→ 只剩音乐合集
      await tester.tap(
        find.byKey(const Key('search-content-kind-video-music')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byWidgetPredicate((w) => w is PosterCard && w.title == '罗小黑战记'),
        findsNothing,
      );
      expect(
        find.byWidgetPredicate(
          (w) => w is PosterCard && w.title == '罗小黑主题曲合集',
        ),
        findsOneWidget,
      );

      // 选中左侧具体单源「音乐合集」时，隐藏内容筛选并完整展示该源内容
      await tester.tap(find.byKey(const Key('search-source-row-音乐合集')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('search-content-kind-switch')),
        findsNothing,
      );
      expect(
        find.byWidgetPredicate(
          (w) => w is PosterCard && w.title == '罗小黑主题曲合集',
        ),
        findsOneWidget,
      );

      // 切回左侧「全部」并点「全部 2」→ 恢复全部卡片
      await tester.tap(find.byKey(const Key('search-source-all')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('search-content-kind-all')));
      await tester.pumpAndSettle();
      expect(
        find.byWidgetPredicate((w) => w is PosterCard && w.title == '罗小黑战记'),
        findsOneWidget,
      );
      expect(
        find.byWidgetPredicate(
          (w) => w is PosterCard && w.title == '罗小黑主题曲合集',
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('3. 设置页卡片全宽对齐与间距统一', () {
    testWidgets('SettingsBlock 内部短内容 MiuixCard 与整行等宽，且窄屏 header 不拉伸 trailing', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1000, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _host(
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: ListView(
              children: const [
                SettingsBlock(
                  key: Key('short-block'),
                  title: '界面模式',
                  children: [
                    Text('自动识别设备形态'),
                  ],
                ),
                SettingsEntryRow(
                  key: Key('ref-entry-row'),
                  title: '外观',
                  subtitle: '切换主题模式',
                  onTap: _noop,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final blockCard = find.descendant(
        of: find.byKey(const Key('short-block')),
        matching: find.byType(miuix.MiuixCard),
      );
      final entryCard = find.descendant(
        of: find.byKey(const Key('ref-entry-row')),
        matching: find.byType(miuix.MiuixCard),
      );
      expect(blockCard, findsOneWidget);
      expect(entryCard, findsOneWidget);

      final blockRect = tester.getRect(blockCard);
      final entryRect = tester.getRect(entryCard);
      expect(blockRect.width, closeTo(entryRect.width, 0.5));
      expect(blockRect.left, closeTo(entryRect.left, 0.5));
      expect(blockRect.right, closeTo(entryRect.right, 0.5));
    });

    testWidgets('设置页「局域网遥控」与「全局代理」间有 Sp.x2 间距，且「外观与数据」分区卡片全宽且无冗余断层', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 2600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SourinCore.debugCallAsyncTransport = _settingsTransport;
      await tester.pumpWidget(_host(const SettingsPage()));
      await tester.pumpAndSettle();

      // 1) 局域网遥控卡片底边 → 全局代理卡片顶边 = Sp.x2 (8px)，不再 0px 贴死
      final remoteCard = find.descendant(
        of: find.byType(RemoteBlock),
        matching: find.byType(miuix.MiuixCard),
      );
      final proxyRow = find.ancestor(
        of: find.text('全局代理'),
        matching: find.byType(SettingsEntryRow),
      );
      final proxyCard = find.descendant(
        of: proxyRow,
        matching: find.byType(miuix.MiuixCard),
      );
      expect(remoteCard, findsOneWidget);
      expect(proxyCard, findsOneWidget);
      final remoteRect = tester.getRect(remoteCard);
      final proxyRect = tester.getRect(proxyCard);
      expect(
        proxyRect.top - remoteRect.bottom,
        closeTo(Sp.x2, 0.5),
        reason: '局域网遥控与全局代理之间应保持 Sp.x2(8px) 统一间距，避免 0px 贴死',
      );

      // 2) 外观与数据分区：3 个 SettingsBlock 连续排布且无额外 SizedBox 叠加
      final homeBlock = find.byType(SettingsHomeModePanel);
      final motionBlock = find.byType(SettingsMotionPanel);
      final uiModeBlock = find.byKey(const Key('settings-ui-mode-block'));
      final appearanceRow = find.ancestor(
        of: find.text('外观'),
        matching: find.byType(SettingsEntryRow),
      );
      final backupRow = find.ancestor(
        of: find.text('备份与恢复'),
        matching: find.byType(SettingsEntryRow),
      );

      final homeCard = find.descendant(
        of: homeBlock,
        matching: find.byType(miuix.MiuixCard),
      ).first;
      final uiModeCard = find.descendant(
        of: uiModeBlock,
        matching: find.byType(miuix.MiuixCard),
      );
      final appearanceCard = find.descendant(
        of: appearanceRow,
        matching: find.byType(miuix.MiuixCard),
      );
      final backupCard = find.descendant(
        of: backupRow,
        matching: find.byType(miuix.MiuixCard),
      );

      // 「界面模式」卡片宽度与「外观」入口行卡片等宽（全宽对齐）
      final uiModeCardRect = tester.getRect(uiModeCard);
      final appearanceCardRect = tester.getRect(appearanceCard);
      expect(
        uiModeCardRect.width,
        closeTo(appearanceCardRect.width, 0.5),
        reason: '「界面模式」卡片必须撑满整行，与其余设置卡片同宽',
      );

      // 块间间距：SettingsHomeModePanel 底边 → SettingsMotionPanel 顶边 = Sp.x8 (32px)，无额外 12px 叠加成 44px
      final homeCardRect = tester.getRect(homeCard);
      final motionTop = tester.getTopLeft(motionBlock).dy;
      expect(motionTop - homeCardRect.bottom, closeTo(Sp.x8, 0.5));

      // 「界面模式」区块底边 → 「外观」入口行顶边 = Sp.x8 (32px)，分组自然过渡
      expect(
        appearanceCardRect.top - uiModeCardRect.bottom,
        closeTo(Sp.x8, 0.5),
      );

      // 连续入口行（外观 → 自定义 HTML 首页 → 备份与恢复）严格以 Sp.x2 间隔排布
      final htmlHomeRow = find.ancestor(
        of: find.text('自定义 HTML 首页'),
        matching: find.byType(SettingsEntryRow),
      );
      final htmlHomeCardRect = tester.getRect(
        find.descendant(of: htmlHomeRow, matching: find.byType(miuix.MiuixCard)),
      );
      final backupCardRect = tester.getRect(backupCard);
      expect(htmlHomeCardRect.top - appearanceCardRect.bottom, closeTo(Sp.x2, 0.5));
      expect(backupCardRect.top - htmlHomeCardRect.bottom, closeTo(Sp.x2, 0.5));

      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  });
}

void _noop() {}

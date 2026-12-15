import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/live_quality.dart' as shared_quality;
import 'package:sourin_spike/core/live_stream_loader.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/design/icons/app_icons.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/live_page.dart';
import 'package:sourin_spike/ui/player/player_bottom_bar.dart';
import 'package:sourin_spike/ui/player/player_more_menu.dart';
import 'package:sourin_spike/ui/player/player_popover.dart'
    show PlayerPopoverSurface, PopoverController, PopoverOption;
import 'package:sourin_spike/ui/tokens.dart';
import 'package:sourin_spike/ui/widgets/app_menu.dart';
import 'package:sourin_spike/ui/widgets/live_embedded_player.dart';
import 'package:sourin_spike/ui/widgets/miuix_controls.dart' as ui;

Widget _host(
  Widget child, {
  Brightness brightness = Brightness.dark,
  bool disableAnimations = false,
}) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    theme: theme,
    builder: (context, inner) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        disableAnimations: disableAnimations,
      ),
      child: AppThemeHost(data: theme, child: inner ?? const SizedBox.shrink()),
    ),
    home: Scaffold(body: child),
  );
}

const _groupA = LiveGroup(
  provider: 'src_a',
  providerName: '甲源',
  channels: [
    LiveChannel(id: 'a1', name: '甲频道一', group: '综合'),
    LiveChannel(id: 'a2', name: '甲频道二', group: '体育'),
  ],
);

const _groupB = LiveGroup(
  provider: 'src_b',
  providerName: '乙源',
  channels: [
    LiveChannel(id: 'b1', name: '乙频道一', group: '综合'),
    LiveChannel(id: 'b2', name: '乙频道二', group: '电影'),
  ],
);

void main() {
  late bool oldSkipPlayer;
  late Future<List<LiveGroup>> Function()? oldLiveGroupsFetcher;
  late Future<List<StreamCandidate>> Function(String, String)?
      oldLiveStreamFetcher;
  late LiveStreamDebugLoader? oldDebugStreamLoader;

  setUp(() {
    UiPrefs.debugResetForTest(<String, String>{});
    oldSkipPlayer = debugSkipPlayerCreation;
    oldLiveGroupsFetcher = LivePageState.debugLiveGroupsFetcher;
    oldLiveStreamFetcher = SourinApi.debugLiveStreamFetcher;
    oldDebugStreamLoader = LiveStreamLoader.debugStreamLoader;
    debugSkipPlayerCreation = true;
    SourinApi.debugLiveStreamFetcher = (provider, channelId) async => [
      StreamCandidate(
        url: 'https://live.example.invalid/$provider/$channelId.m3u8',
        kind: 'hls',
        label: '1080P 原画',
      ),
    ];
  });

  tearDown(() {
    debugSkipPlayerCreation = oldSkipPlayer;
    LivePageState.debugLiveGroupsFetcher = oldLiveGroupsFetcher;
    SourinApi.debugLiveStreamFetcher = oldLiveStreamFetcher;
    LiveStreamLoader.debugStreamLoader = oldDebugStreamLoader;
    UiPrefs.debugResetForTest(<String, String>{});
  });

  group('1. 紧凑限高菜单 (showAppMenu)', () {
    testWidgets('compact + maxHeight 限制菜单总高与单行高度并支持选中标记和滚动', (t) async {
      t.view.physicalSize = const Size(1200, 900);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);

      String? picked;
      final items = [
        for (var i = 0; i < 30; i++)
          AppMenuItem<String>(value: 'cat-$i', label: '分类选项 $i'),
      ];
      await t.pumpWidget(
        _host(
          Center(
            child: Builder(
              builder: (context) => ui.TextButton(
                onPressed: () async {
                  picked = await showAppMenu<String>(
                    context: context,
                    position: const RelativeRect.fromLTRB(400, 100, 600, 700),
                    initialValue: 'cat-1',
                    maxHeight: 320,
                    compact: true,
                    items: items,
                  );
                },
                child: const Text('打开分类'),
              ),
            ),
          ),
        ),
      );

      await t.tap(find.text('打开分类'));
      await t.pumpAndSettle();

      final cardRect = t.getRect(find.byType(miuix.MiuixCard));
      expect(cardRect.height, lessThanOrEqualTo(320.5));

      final row0 = t.getRect(find.text('分类选项 0'));
      final row1 = t.getRect(find.text('分类选项 1'));
      expect(row1.top - row0.top, lessThan(44));
      expect(find.byIcon(AppIcons.check), findsOneWidget);

      await t.ensureVisible(find.text('分类选项 29'));
      await t.pumpAndSettle();
      await t.tap(find.text('分类选项 29'));
      await t.pumpAndSettle();

      expect(picked, 'cat-29');
      expect(t.takeException(), isNull);
    });

    testWidgets('compact 菜单支持键盘上下切换与回车确认', (t) async {
      t.view.physicalSize = const Size(1000, 700);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);

      String? picked;
      await t.pumpWidget(
        _host(
          Center(
            child: Builder(
              builder: (context) => ui.TextButton(
                onPressed: () async {
                  picked = await showAppMenu<String>(
                    context: context,
                    position: const RelativeRect.fromLTRB(300, 120, 500, 500),
                    initialValue: 'a',
                    maxHeight: 280,
                    compact: true,
                    items: const [
                      AppMenuItem(value: 'a', label: '第一分类'),
                      AppMenuItem(value: 'b', label: '第二分类'),
                      AppMenuItem(value: 'c', label: '第三分类'),
                    ],
                  );
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      );

      await t.tap(find.text('打开'));
      await t.pumpAndSettle();
      await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await t.pumpAndSettle();
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();

      expect(picked, 'b');
    });

    testWidgets('减弱动效模式同样遵守 maxHeight 限制', (t) async {
      t.view.physicalSize = const Size(1000, 800);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);

      await t.pumpWidget(
        _host(
          disableAnimations: true,
          Center(
            child: Builder(
              builder: (context) => ui.TextButton(
                onPressed: () => showAppMenu<String>(
                  context: context,
                  position: const RelativeRect.fromLTRB(200, 80, 600, 600),
                  maxHeight: 240,
                  compact: true,
                  items: [
                    for (var i = 0; i < 20; i++)
                      AppMenuItem(value: 'v$i', label: '选项 $i'),
                  ],
                ),
                child: const Text('展开'),
              ),
            ),
          ),
        ),
      );

      await t.tap(find.text('展开'));
      await t.pump();
      await t.pump();

      final cardRect = t.getRect(find.byType(miuix.MiuixCard));
      expect(cardRect.height, lessThanOrEqualTo(240.5));
      expect(t.takeException(), isNull);
    });
  });

  group('2. 置顶持久化与排序', () {
    test('UiPrefs 置顶列表读写、切换、去重与坏数据降级', () {
      const refA = LiveChannelRef('src_a', 'a1');
      const refB = LiveChannelRef('src_b', 'b2');

      expect(UiPrefs.livePinnedChannels(), isEmpty);
      expect(UiPrefs.isLiveChannelPinned(refA), isFalse);

      expect(UiPrefs.toggleLivePinnedChannel(refB), isTrue);
      expect(UiPrefs.toggleLivePinnedChannel(refA), isTrue);
      expect(UiPrefs.livePinnedChannels(), [refB, refA]);
      expect(UiPrefs.isLiveChannelPinned(refB), isTrue);

      UiPrefs.setLivePinnedChannels([refB, refB, refA]);
      expect(UiPrefs.livePinnedChannels(), [refB, refA]);

      expect(UiPrefs.toggleLivePinnedChannel(refB), isFalse);
      expect(UiPrefs.livePinnedChannels(), [refA]);

      UiPrefs.setLivePinnedChannels(const []);
      expect(UiPrefs.get(UiPrefs.livePinnedChannelsKey), isNull);

      UiPrefs.debugResetForTest({UiPrefs.livePinnedChannelsKey: '{invalid'});
      expect(UiPrefs.livePinnedChannels(), isEmpty);
    });

    test('sortByPinnedChannels 按置顶顺序排在前面且其余保持原序', () {
      final raw = [
        (provider: 'src_a', id: 'a1'),
        (provider: 'src_a', id: 'a2'),
        (provider: 'src_b', id: 'b1'),
        (provider: 'src_b', id: 'b2'),
      ];
      final sorted = sortByPinnedChannels(
        raw,
        pinned: const [
          LiveChannelRef('src_b', 'b2'),
          LiveChannelRef('src_a', 'a2'),
        ],
        providerOf: (e) => e.provider,
        channelIdOf: (e) => e.id,
      );
      expect(
        [for (final e in sorted) '${e.provider}:${e.id}'],
        ['src_b:b2', 'src_a:a2', 'src_a:a1', 'src_b:b1'],
      );
    });

    testWidgets('点击置顶按钮刷新列表与全屏频道顺序且不触发切换播放', (t) async {
      t.view.physicalSize = const Size(1100, 720);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);

      LivePageState.debugLiveGroupsFetcher = () async => [_groupA, _groupB];
      final pageKey = GlobalKey<LivePageState>();

      await t.pumpWidget(_host(LivePage(key: pageKey)));
      await t.pump();
      await t.pump();
      await t.pump();

      final state = pageKey.currentState!;
      expect(state.channelsForFullscreen()?.channels.first.id, 'a1');
      expect(state.channelsForFullscreen()?.index, 0);

      await t.tap(find.byKey(liveChannelPinKey('src_b', 'b2')));
      await t.pump();

      expect(
        UiPrefs.livePinnedChannels(),
        const [LiveChannelRef('src_b', 'b2')],
      );
      final fs = state.channelsForFullscreen()!;
      expect([for (final c in fs.channels) c.id], ['b2', 'a1', 'a2', 'b1']);
      expect(fs.index, 1, reason: '置顶 b2 不应触发切台，当前播放仍是 a1');

      final stepped = state.stepChannelForFullscreen(-1);
      expect(stepped?.provider, 'src_b');
      expect(stepped?.channel.id, 'b2');

      await t.tap(find.byKey(liveChannelPinKey('src_b', 'b2')));
      await t.pump();
      expect(UiPrefs.livePinnedChannels(), isEmpty);
      expect(
        [for (final c in state.channelsForFullscreen()!.channels) c.id],
        ['a1', 'a2', 'b1', 'b2'],
      );

      await t.pumpWidget(const SizedBox.shrink());
    });
  });

  group('3. 上次观看记忆与冷启动恢复', () {
    test('UiPrefs.liveLastWatched 序列化与损坏降级', () {
      expect(UiPrefs.liveLastWatched(), isNull);
      const saved = LiveLastWatched(
        provider: 'src_b',
        channelId: 'b2',
        groupFilter: '电影',
        sourceFilter: 'src_b',
        sourceGroupFilter: '常看',
      );
      UiPrefs.setLiveLastWatched(saved);
      expect(UiPrefs.liveLastWatched(), saved);

      UiPrefs.setLiveLastWatched(null);
      expect(UiPrefs.get(UiPrefs.liveLastWatchedKey), isNull);

      UiPrefs.debugResetForTest({UiPrefs.liveLastWatchedKey: 'not-json'});
      expect(UiPrefs.liveLastWatched(), isNull);
    });

    testWidgets('流式冷启动等待命中上次观看源后再起播，不抢播先到达的其他源', (t) async {
      t.view.physicalSize = const Size(1100, 720);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);

      UiPrefs.setLiveLastWatched(
        const LiveLastWatched(provider: 'src_b', channelId: 'b2'),
      );

      final secondReady = Completer<void>();
      final streamCalls = <String>[];
      SourinApi.debugLiveStreamFetcher = (provider, channelId) async {
        streamCalls.add('$provider:$channelId');
        return [
          StreamCandidate(
            url: 'https://live.example.invalid/$provider/$channelId.m3u8',
            kind: 'hls',
            label: '1080P',
          ),
        ];
      };
      LiveStreamLoader.debugStreamLoader = (onEvent) async {
        onEvent(const LiveStreamInitEvent(total: 2));
        onEvent(const LiveStreamGroupEvent(group: _groupA, done: 1, total: 2));
        await secondReady.future;
        onEvent(const LiveStreamGroupEvent(group: _groupB, done: 2, total: 2));
        onEvent(const LiveStreamDoneEvent(done: 2, total: 2));
      };

      final pageKey = GlobalKey<LivePageState>();
      await t.pumpWidget(_host(LivePage(key: pageKey)));
      await t.pump();
      await t.pump();

      expect(streamCalls, isEmpty, reason: '首源未命中上次观看时不得抢播');

      secondReady.complete();
      await t.pump();
      await t.pump();
      await t.pump();

      expect(streamCalls, ['src_b:b2']);
      final fs = pageKey.currentState!.channelsForFullscreen()!;
      expect(fs.channels[fs.index].id, 'b2');

      await t.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('上次观看频道已下线时，全部源加载完成后回落第一个可见频道', (t) async {
      t.view.physicalSize = const Size(1100, 720);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);

      UiPrefs.setLiveLastWatched(
        const LiveLastWatched(provider: 'src_gone', channelId: 'missing'),
      );
      LiveStreamLoader.debugStreamLoader = (onEvent) async {
        onEvent(const LiveStreamInitEvent(total: 1));
        onEvent(const LiveStreamGroupEvent(group: _groupA, done: 1, total: 1));
        onEvent(const LiveStreamDoneEvent(done: 1, total: 1));
      };

      final pageKey = GlobalKey<LivePageState>();
      await t.pumpWidget(_host(LivePage(key: pageKey)));
      await t.pump();
      await t.pump();
      await t.pump();

      final fs = pageKey.currentState!.channelsForFullscreen()!;
      expect(fs.channels[fs.index].id, 'a1');
      expect(UiPrefs.liveLastWatched()?.provider, 'src_a');
      expect(UiPrefs.liveLastWatched()?.channelId, 'a1');

      await t.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('LiveChannelList 记忆并回填筛选条件，失效分类自动回退全部', (t) async {
      t.view.physicalSize = const Size(420, 720);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);

      UiPrefs.setLiveLastWatched(
        const LiveLastWatched(
          provider: 'src_a',
          channelId: 'a2',
          groupFilter: '体育',
          sourceFilter: 'src_a',
        ),
      );
      final flat = <LiveFlatEntry>[
        for (final c in _groupA.channels)
          (channel: c, tag: _groupA.providerName, provider: _groupA.provider),
        for (final c in _groupB.channels)
          (channel: c, tag: _groupB.providerName, provider: _groupB.provider),
      ];

      await t.pumpWidget(
        _host(
          LiveChannelList(
            providers: const [_groupA, _groupB],
            enabledProviders: const {'src_a', 'src_b'},
            channels: flat,
            selectedId: 'a2',
            onPickChannel: (_) {},
          ),
        ),
      );
      await t.pump();

      expect(find.text('甲频道二'), findsOneWidget);
      expect(find.text('甲频道一'), findsNothing);
      expect(find.text('乙频道一'), findsNothing);

      UiPrefs.setLiveLastWatched(
        const LiveLastWatched(
          provider: 'src_a',
          channelId: 'a1',
          groupFilter: '已失效分类',
        ),
      );
      await t.pumpWidget(
        _host(
          LiveChannelList(
            key: const ValueKey('rebuilt-list'),
            providers: const [_groupA, _groupB],
            enabledProviders: const {'src_a', 'src_b'},
            channels: flat,
            selectedId: 'a1',
            onPickChannel: (_) {},
          ),
        ),
      );
      await t.pump();

      expect(find.text('甲频道一'), findsOneWidget);
      expect(find.text('乙频道二'), findsOneWidget);
    });
  });

  group('4. 共享清晰度与 PlayerBottomBar 直播频道入口', () {
    test('live_page 复用 shared_quality 的 formatLiveQualityLabel 与 buildLiveQualityEntries', () {
      const streams = [
        StreamCandidate(
          url: 'https://live.example.invalid/1.m3u8',
          kind: 'hls',
          label: '蓝光8M · 8000kbps · hls-AL',
        ),
        StreamCandidate(
          url: 'https://live.example.invalid/2.m3u8',
          kind: 'hls',
          label: '原画',
        ),
        StreamCandidate(
          url: 'https://live.example.invalid/3.m3u8',
          kind: 'hls',
          label: '超清 720p',
        ),
      ];
      expect(
        formatLiveQualityLabel(streams[0]),
        shared_quality.formatLiveQualityLabel(streams[0]),
      );
      final entries = buildLiveQualityEntries(streams);
      final options = buildLiveQualityOptions(streams);
      expect(
        [for (final o in options) o.label],
        ['1080P 原画 · 线路 1', '1080P 原画 · 线路 2', '720P'],
      );
      expect(
        [for (final o in options) o.label],
        [for (final e in entries) e.label],
      );
    });

    testWidgets('PlayerBottomBar 在桌面与触屏显示直播频道按钮并触发回调，清晰度面板宽 228 且可滚动', (t) async {
      final controller = PopoverController();
      addTearDown(controller.dispose);
      final pos = ValueNotifier<Duration>(Duration.zero);
      addTearDown(pos.dispose);
      var channelClicks = 0;

      final manyQualities = [
        for (var i = 1; i <= 12; i++)
          PopoverOption<String>(
            value: 'https://live.example.invalid/q$i.m3u8',
            label: '线路 $i',
            hint: '1080P 原画',
            checked: i == 1,
          ),
      ];

      Widget buildBar({required bool hasLiveChannels}) {
        final bar = PlayerBottomBar(
          controller: controller,
          playing: true,
          positionListenable: pos,
          duration: Duration.zero,
          isLive: true,
          rate: 1.0,
          volume: 80,
          muted: false,
          fullscreen: false,
          onTogglePlay: () {},
          onSeek: (_) {},
          onVolume: (_) {},
          onToggleMute: () {},
          onRate: (_) {},
          onToggleFullscreen: () {},
          onEpisodes: () {},
          hasEpisodes: false,
          hasLiveChannels: hasLiveChannels,
          onLiveChannels: () => channelClicks++,
          liveChannelsOpen: false,
          showEpisodeNav: false,
          onNext: () {},
          hasNext: false,
          more: const PlayerMoreMenuData(groups: <MoreMenuGroup>[]),
          streams: const [
            StreamCandidate(url: 'https://live.example.invalid/q1.m3u8'),
            StreamCandidate(url: 'https://live.example.invalid/q2.m3u8'),
          ],
          qualityOptions: manyQualities,
          onPickQuality: (_) {},
        );
        return _host(
          Material(
            type: MaterialType.transparency,
            child: Stack(
              children: [
                bar,
                ListenableBuilder(
                  listenable: controller,
                  builder: (_, __) => Positioned.fill(
                    child: Align(
                      alignment: Alignment.bottomRight,
                      child: Padding(
                        padding: const EdgeInsets.only(
                          right: Sp.x2,
                          bottom: 96,
                        ),
                        child: bar.buildPopoverLayer(),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      }

      // 桌面宽屏
      t.view.physicalSize = const Size(1280, 800);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);

      await t.pumpWidget(buildBar(hasLiveChannels: true));
      await t.pump();
      expect(find.byIcon(AppIcons.live_tv), findsOneWidget);
      expect(find.text('频道'), findsOneWidget);
      await t.tap(find.text('频道'));
      await t.pump();
      expect(channelClicks, 1);

      // 展开清晰度 popover，验证宽度 228 且限高 280 可滚动无溢出
      controller.toggle(PlayerPopoverIds.quality);
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      final surface = t.widget<PlayerPopoverSurface>(
        find.byType(PlayerPopoverSurface),
      );
      expect(surface.width, 228);
      final surfaceRect = t.getRect(find.byType(PlayerPopoverSurface));
      expect(surfaceRect.height, lessThanOrEqualTo(296));
      expect(t.takeException(), isNull);
      controller.close();
      await t.pump();

      // 触屏窄屏仍显示频道按钮
      t.view.physicalSize = const Size(390, 844);
      await t.pumpWidget(buildBar(hasLiveChannels: true));
      await t.pump();
      expect(find.byIcon(AppIcons.live_tv), findsOneWidget);
      expect(find.text('频道'), findsOneWidget);

      // hasLiveChannels == false 时不渲染
      await t.pumpWidget(buildBar(hasLiveChannels: false));
      await t.pump();
      expect(find.byIcon(AppIcons.live_tv), findsNothing);
    });
  });
}

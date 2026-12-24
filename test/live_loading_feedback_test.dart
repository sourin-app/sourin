import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/live_stream_loader.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/live_page.dart';
import 'package:sourin_spike/ui/widgets/app_inline_spinner.dart';
import 'package:sourin_spike/ui/widgets/app_loading.dart';
import 'package:sourin_spike/ui/widgets/live_embedded_player.dart';

LiveGroup _group(
  String provider,
  String providerName,
  List<(String, String)> channels,
) => LiveGroup(
  provider: provider,
  providerName: providerName,
  channels: [
    for (final (id, name) in channels) LiveChannel(id: id, name: name),
  ],
);

String _streamUrl(String provider, String channelId) =>
    'https://live-feedback.invalid/$provider/$channelId.m3u8';

class _ControlledLiveStream {
  final _started = Completer<void>();
  final _finish = Completer<void>();
  LiveStreamEventHandler? _handler;
  bool cancelled = false;
  int emitCount = 0;

  Future<void> get started => _started.future;

  Future<void> run(LiveStreamEventHandler onEvent) async {
    _handler = onEvent;
    if (!_started.isCompleted) _started.complete();
    await _finish.future;
  }

  bool emit(LiveStreamEvent event) {
    final handler = _handler;
    if (handler == null) {
      throw StateError('Stream has not started yet');
    }
    emitCount++;
    final keep = handler(event);
    if (!keep) cancelled = true;
    return keep;
  }

  void complete([LiveStreamDoneEvent? done]) {
    if (done != null && !cancelled && _handler != null) {
      emit(done);
    }
    if (!_finish.isCompleted) _finish.complete();
  }
}

class _LiveFeedbackHarness {
  final List<_ControlledLiveStream> _streams = [];
  final List<({String provider, String channelId})> streamRequests = [];
  final List<Directory> _tempDirs = [];

  late final bool _oldSkipPlayer;
  late final bool? _oldForcePlaying;
  late final LiveStreamDebugLoader? _oldStreamLoader;
  late final Future<List<LiveGroup>> Function()? _oldGroupsFetcher;
  late final Future<List<StreamCandidate>> Function(String, String)?
  _oldStreamFetcher;
  late final Future<dynamic> Function(String, Map<String, dynamic>?)?
  _oldCallAsync;
  late final String? _oldDiskDir;
  bool _disposed = false;

  void setUp(WidgetTester tester, {Size size = const Size(1280, 800)}) {
    _oldSkipPlayer = debugSkipPlayerCreation;
    _oldForcePlaying = debugForcePlaying;
    _oldStreamLoader = LiveStreamLoader.debugStreamLoader;
    _oldGroupsFetcher = LivePageState.debugLiveGroupsFetcher;
    _oldStreamFetcher = SourinApi.debugLiveStreamFetcher;
    _oldCallAsync = SourinCore.debugCallAsyncTransport;
    _oldDiskDir = DiskCache.dataDir;

    addTearDown(() => tearDown(tester));

    debugSkipPlayerCreation = true;
    debugForcePlaying = null;
    LiveStreamLoader.debugStreamLoader = null;
    LivePageState.debugLiveGroupsFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
    SourinApi.debugClearLiveStreamCache();
    SourinApi.debugLiveStreamFetcher = (provider, channelId) async {
      streamRequests.add((provider: provider, channelId: channelId));
      return [
        StreamCandidate(url: _streamUrl(provider, channelId), kind: 'hls'),
      ];
    };
    DiskCache.debugResetForTest();
    UiPrefs.debugResetForTest(<String, String>{});

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
  }

  _ControlledLiveStream trackStream(_ControlledLiveStream stream) {
    _streams.add(stream);
    return stream;
  }

  Directory createTempDiskCacheDir() {
    final dir = Directory.systemTemp.createTempSync('sourin_live_loading_');
    _tempDirs.add(dir);
    DiskCache.init(dir.path);
    return dir;
  }

  Future<void> mount(
    WidgetTester tester, {
    GlobalKey<LivePageState>? pageKey,
    bool disableAnimations = false,
    Brightness brightness = Brightness.dark,
  }) async {
    final theme = AppTheme.themeFor(brightness);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (context, child) {
          final inner = AppThemeHost(
            data: theme,
            child: child ?? const SizedBox.shrink(),
          );
          if (!disableAnimations) return inner;
          return MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: inner,
          );
        },
        home: Scaffold(body: LivePage(key: pageKey)),
      ),
    );
    await drain(tester);
  }

  Future<void> drain(
    WidgetTester tester, {
    int turns = 8,
    Duration step = const Duration(milliseconds: 16),
    Duration ioDelay = Duration.zero,
  }) async {
    for (var i = 0; i < turns; i++) {
      await tester.pump(step);
      await tester.runAsync(() => Future<void>.delayed(ioDelay));
    }
    await tester.pump(step);
  }

  Future<void> tearDown(WidgetTester tester) async {
    if (_disposed) return;
    _disposed = true;
    try {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        for (final stream in _streams) {
          stream.complete();
        }
        await Future<void>.delayed(Duration.zero);
      });
      await tester.pump();
      expect(find.byType(LivePage), findsNothing);
      expect(tester.takeException(), isNull);
    } finally {
      LiveStreamLoader.debugStreamLoader = _oldStreamLoader;
      LivePageState.debugLiveGroupsFetcher = _oldGroupsFetcher;
      SourinApi.debugLiveStreamFetcher = _oldStreamFetcher;
      SourinApi.debugClearLiveStreamCache();
      SourinCore.debugCallAsyncTransport = _oldCallAsync;
      DiskCache.debugResetForTest(_oldDiskDir);
      UiPrefs.debugResetForTest(<String, String>{});
      debugSkipPlayerCreation = _oldSkipPlayer;
      debugForcePlaying = _oldForcePlaying;
      tester.view.reset();
      for (final dir in _tempDirs) {
        if (dir.existsSync()) {
          dir.deleteSync(recursive: true);
        }
      }
      _tempDirs.clear();
    }
  }
}

void main() {
  group('LiveStreamLoader 事件解析与兼容路由', () {
    tearDown(() {
      LiveStreamLoader.debugStreamLoader = null;
      SourinCore.debugCallAsyncTransport = null;
    });

    test('parseEvent 支持全部事件类型并兼容蛇形/嵌套字段', () {
      final init = LiveStreamLoader.parseEvent({'kind': 'init', 'total': 4});
      expect(init, isA<LiveStreamInitEvent>());
      expect((init! as LiveStreamInitEvent).total, 4);

      final flatGroup = LiveStreamLoader.parseEvent({
        'kind': 'group',
        'provider': 'src_a',
        'providerName': '源 A',
        'probe_live_only': true,
        'channels': [
          {'id': 'ch1', 'name': 'CCTV-1'},
        ],
        'done': 1,
        'total': 4,
      });
      expect(flatGroup, isA<LiveStreamGroupEvent>());
      final flatTyped = flatGroup! as LiveStreamGroupEvent;
      expect(flatTyped.group.provider, 'src_a');
      expect(flatTyped.group.providerName, '源 A');
      expect(flatTyped.group.probeLiveOnly, isTrue);
      expect(flatTyped.group.channels.single.id, 'ch1');
      expect(flatTyped.done, 1);
      expect(flatTyped.total, 4);

      final nestedGroup = LiveStreamLoader.parseEvent({
        'kind': 'group',
        'group': {
          'provider': 'src_b',
          'providerName': '源 B',
          'channels': [
            {'id': 'ch2', 'name': 'CCTV-2'},
          ],
        },
        'done': 2,
        'total': 4,
      });
      expect(nestedGroup, isA<LiveStreamGroupEvent>());
      expect((nestedGroup! as LiveStreamGroupEvent).group.provider, 'src_b');

      final empty = LiveStreamLoader.parseEvent({
        'kind': 'provider_empty',
        'provider': 'src_c',
        'provider_name': '空源 C',
        'done': 3,
        'total': 4,
      });
      expect(empty, isA<LiveStreamProviderEmptyEvent>());
      final emptyTyped = empty! as LiveStreamProviderEmptyEvent;
      expect(emptyTyped.provider, 'src_c');
      expect(emptyTyped.providerName, '空源 C');
      expect(emptyTyped.done, 3);
      expect(emptyTyped.total, 4);

      final err = LiveStreamLoader.parseEvent({
        'kind': 'provider_error',
        'provider': 'src_d',
        'provider_name': '异常源 D',
        'done': 4,
        'total': 4,
      });
      expect(err, isA<LiveStreamProviderErrorEvent>());
      final errTyped = err! as LiveStreamProviderErrorEvent;
      expect(errTyped.providerName, '异常源 D');
      expect(errTyped.error, '直播源加载失败');

      final done = LiveStreamLoader.parseEvent({
        'kind': 'done',
        'done': 4,
        'total': 4,
      });
      expect(done, isA<LiveStreamDoneEvent>());
      expect((done! as LiveStreamDoneEvent).done, 4);

      expect(LiveStreamLoader.parseEvent({'kind': 'unknown'}), isNull);
      expect(LiveStreamLoader.parseEvent('not-a-map'), isNull);
    });

    test('isUnsupportedStreamError 识别旧核心报错且不误判普通超时', () {
      expect(
        LiveStreamLoader.isUnsupportedStreamError(
          SourinCoreException(
            'sourin_call_stream 只支持 search_all_stream',
            'invalid_request',
          ),
        ),
        isTrue,
      );
      expect(
        LiveStreamLoader.isUnsupportedStreamError(
          SourinCoreException('command not available', 'unsupported'),
        ),
        isTrue,
      );
      expect(
        LiveStreamLoader.isUnsupportedStreamError(
          SourinCoreException(
            '未知流式命令 live_channels_stream',
            'invalid_request',
          ),
        ),
        isTrue,
      );
      expect(
        LiveStreamLoader.isUnsupportedStreamError(
          SourinCoreException('request timeout after 10s', 'timeout'),
        ),
        isFalse,
      );
    });

    test('load 支持 debugStreamLoader 取消与缺省补发 done', () async {
      final seen = <LiveStreamEvent>[];
      LiveStreamLoader.debugStreamLoader = (onEvent) async {
        onEvent(const LiveStreamInitEvent(total: 2));
        onEvent(
          LiveStreamGroupEvent(
            group: _group('p1', '源 1', [('c1', '频道 1')]),
            done: 1,
            total: 2,
          ),
        );
      };

      await LiveStreamLoader.load(
        onEvent: (event) {
          seen.add(event);
          return true;
        },
      );
      expect(seen.length, 3);
      expect(seen.last, isA<LiveStreamDoneEvent>());
      expect((seen.last as LiveStreamDoneEvent).done, 1);
      expect((seen.last as LiveStreamDoneEvent).total, 2);

      final cancelledSeen = <LiveStreamEvent>[];
      var secondDelivered = true;
      LiveStreamLoader.debugStreamLoader = (onEvent) async {
        onEvent(const LiveStreamInitEvent(total: 2));
        secondDelivered = onEvent(
          LiveStreamGroupEvent(
            group: _group('p1', '源 1', [('c1', '频道 1')]),
            done: 1,
            total: 2,
          ),
        );
      };

      await LiveStreamLoader.load(
        onEvent: (event) {
          cancelledSeen.add(event);
          return false;
        },
      );
      expect(cancelledSeen.length, 1);
      expect(secondDelivered, isFalse);
    });

    test('load 在 legacyFetcher 与 debugCallAsyncTransport 下回退为同构事件流', () async {
      final fromLegacy = <LiveStreamEvent>[];
      await LiveStreamLoader.load(
        legacyFetcher: () async => [
          _group('p1', '源 1', [('c1', '频道 1')]),
          _group('p2', '空源 2', const []),
        ],
        onEvent: (event) {
          fromLegacy.add(event);
          return true;
        },
      );
      expect(fromLegacy.map((e) => e.runtimeType).toList(), [
        LiveStreamInitEvent,
        LiveStreamGroupEvent,
        LiveStreamProviderEmptyEvent,
        LiveStreamDoneEvent,
      ]);

      final fromTransport = <LiveStreamEvent>[];
      SourinCore.debugCallAsyncTransport = (command, args) async {
        expect(command, 'get_live_channels');
        return [
          {
            'provider': 'raw_1',
            'providerName': '原生源 1',
            'channels': [
              {'id': 'ch1', 'name': '测试台 1'},
            ],
          },
        ];
      };
      await LiveStreamLoader.load(
        onEvent: (event) {
          fromTransport.add(event);
          return true;
        },
      );
      expect(fromTransport.map((e) => e.runtimeType).toList(), [
        LiveStreamInitEvent,
        LiveStreamGroupEvent,
        LiveStreamDoneEvent,
      ]);
      expect(
        (fromTransport[1] as LiveStreamGroupEvent).group.provider,
        'raw_1',
      );
    });
  });

  group('场景 1：初始冷加载态骨架布局与实时进度', () {
    testWidgets('宽屏展示左播放器骨架与右 300px 列表骨架并实时更新进度', (tester) async {
      final harness = _LiveFeedbackHarness()
        ..setUp(tester, size: const Size(1280, 800));
      final stream = harness.trackStream(_ControlledLiveStream());
      LiveStreamLoader.debugStreamLoader = stream.run;

      await harness.mount(tester);
      await tester.runAsync(() => stream.started);
      await harness.drain(tester, turns: 4);

      final playerSkeleton = find.byKey(
        const ValueKey('live-loading-player-skeleton'),
      );
      final listSkeleton = find.byKey(
        const ValueKey('live-loading-list-skeleton'),
      );
      expect(playerSkeleton, findsOneWidget);
      expect(listSkeleton, findsOneWidget);

      final playerRect = tester.getRect(playerSkeleton);
      final listRect = tester.getRect(listSkeleton);
      expect(playerRect.right, lessThan(listRect.left));
      expect(listRect.width, closeTo(300, 0.5));
      expect(playerRect.top, closeTo(listRect.top, 0.5));
      expect(playerRect.bottom, closeTo(listRect.bottom, 0.5));

      expect(
        find.descendant(of: playerSkeleton, matching: find.byType(AppLoading)),
        findsOneWidget,
      );
      expect(find.text('正在连接直播源…'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('live-loading-progress')),
        findsOneWidget,
      );
      expect(find.text('正在读取已启用的直播源…'), findsOneWidget);
      expect(
        find.descendant(
          of: playerSkeleton,
          matching: find.byType(FadeTransition),
        ),
        findsWidgets,
      );

      stream.emit(const LiveStreamInitEvent(total: 3));
      await harness.drain(tester, turns: 3);
      expect(find.text('已响应 0 / 3 个直播源'), findsOneWidget);

      stream.emit(
        const LiveStreamProviderEmptyEvent(
          provider: 'empty_src',
          providerName: '空测试源',
          done: 1,
          total: 3,
        ),
      );
      await harness.drain(tester, turns: 3);
      expect(playerSkeleton, findsOneWidget);
      expect(find.text('已响应 1 / 3 个直播源 · 空测试源'), findsOneWidget);

      stream.complete(const LiveStreamDoneEvent(done: 3, total: 3));
      await harness.drain(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('窄屏与矮视口下播放器与列表骨架上下排布且不溢出', (tester) async {
      for (final viewport in const [Size(420, 800), Size(800, 600)]) {
        final harness = _LiveFeedbackHarness()..setUp(tester, size: viewport);
        final stream = harness.trackStream(_ControlledLiveStream());
        LiveStreamLoader.debugStreamLoader = stream.run;

        await harness.mount(tester);
        await tester.runAsync(() => stream.started);
        await harness.drain(tester, turns: 4);

        final playerSkeleton = find.byKey(
          const ValueKey('live-loading-player-skeleton'),
        );
        final listSkeleton = find.byKey(
          const ValueKey('live-loading-list-skeleton'),
        );
        expect(playerSkeleton, findsOneWidget);
        expect(listSkeleton, findsOneWidget);

        final playerRect = tester.getRect(playerSkeleton);
        final listRect = tester.getRect(listSkeleton);
        expect(playerRect.bottom, lessThan(listRect.top));
        expect(playerRect.left, closeTo(listRect.left, 0.5));
        expect(playerRect.right, closeTo(listRect.right, 0.5));
        expect(tester.takeException(), isNull);

        await harness.tearDown(tester);
      }
    });
  });

  group('场景 2：流式分批到达、错误重试与卸载取消', () {
    testWidgets('首源到达立刻退出骨架并起播，后续源平滑合并且不中断播放', (tester) async {
      final harness = _LiveFeedbackHarness()
        ..setUp(tester, size: const Size(1280, 800));
      final stream = harness.trackStream(_ControlledLiveStream());
      LiveStreamLoader.debugStreamLoader = stream.run;

      await harness.mount(tester);
      await tester.runAsync(() => stream.started);
      await harness.drain(tester, turns: 4);

      stream.emit(const LiveStreamInitEvent(total: 2));
      await harness.drain(tester, turns: 3);
      expect(
        find.byKey(const ValueKey('live-loading-player-skeleton')),
        findsOneWidget,
      );

      stream.emit(
        LiveStreamGroupEvent(
          group: _group('src_a', '卫视频道源', [
            ('a1', '央视一套'),
            ('a2', '央视二套'),
          ]),
          done: 1,
          total: 2,
        ),
      );
      await harness.drain(tester, turns: 10);

      expect(
        find.byKey(const ValueKey('live-loading-player-skeleton')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('live-loading-list-skeleton')),
        findsNothing,
      );
      expect(find.byKey(liveChannelTileKey('src_a', 'a1')), findsOneWidget);
      expect(find.byKey(liveChannelTileKey('src_a', 'a2')), findsOneWidget);
      expect(
        tester.widget<LiveChannelList>(find.byType(LiveChannelList)).selectedRow,
        liveChannelRowKey('src_a', 'a1'),
      );
      expect(
        tester
            .widget<LiveEmbeddedPlayer>(find.byType(LiveEmbeddedPlayer))
            .stream
            ?.url,
        _streamUrl('src_a', 'a1'),
      );
      expect(harness.streamRequests, [(provider: 'src_a', channelId: 'a1')]);

      final pill = find.byKey(const ValueKey('live-loading-status-pill'));
      expect(pill, findsOneWidget);
      expect(
        find.descendant(of: pill, matching: find.byType(AppInlineSpinner)),
        findsOneWidget,
      );
      expect(find.text('正在加载其余直播源 1/2…'), findsOneWidget);

      stream.emit(
        LiveStreamGroupEvent(
          group: _group('src_b', '地方台源', [
            ('b1', '广东卫视'),
            ('b2', '深圳卫视'),
          ]),
          done: 2,
          total: 2,
        ),
      );
      await harness.drain(tester, turns: 10);

      expect(find.byKey(liveChannelTileKey('src_a', 'a1')), findsOneWidget);
      expect(find.byKey(liveChannelTileKey('src_b', 'b1')), findsOneWidget);
      expect(find.byKey(liveChannelTileKey('src_b', 'b2')), findsOneWidget);
      expect(find.text('4 个频道'), findsOneWidget);
      expect(
        tester.widget<LiveChannelList>(find.byType(LiveChannelList)).selectedRow,
        liveChannelRowKey('src_a', 'a1'),
      );
      expect(
        tester
            .widget<LiveEmbeddedPlayer>(find.byType(LiveEmbeddedPlayer))
            .stream
            ?.url,
        _streamUrl('src_a', 'a1'),
      );
      expect(
        harness.streamRequests,
        [(provider: 'src_a', channelId: 'a1')],
        reason: '后续直播源到达时不得重复取流或中断当前播放',
      );
      expect(find.text('正在加载其余直播源 2/2…'), findsOneWidget);

      stream.complete(const LiveStreamDoneEvent(done: 2, total: 2));
      await harness.drain(tester, turns: 10);

      expect(pill, findsNothing);
      expect(
        tester.widget<LiveChannelList>(find.byType(LiveChannelList)).selectedRow,
        liveChannelRowKey('src_a', 'a1'),
      );
      expect(
        tester
            .widget<LiveEmbeddedPlayer>(find.byType(LiveEmbeddedPlayer))
            .stream
            ?.url,
        _streamUrl('src_a', 'a1'),
      );
      expect(harness.streamRequests.length, 1);
    });

    testWidgets('全部源返回 provider_error 后进入错误态且点击重试可恢复加载', (tester) async {
      final harness = _LiveFeedbackHarness()
        ..setUp(tester, size: const Size(1280, 800));
      var attempt = 0;
      LiveStreamLoader.debugStreamLoader = (onEvent) async {
        attempt++;
        if (attempt == 1) {
          onEvent(const LiveStreamInitEvent(total: 2));
          onEvent(
            const LiveStreamProviderErrorEvent(
              provider: 'bad_1',
              providerName: '故障源 1',
              error: 'timeout',
              done: 1,
              total: 2,
            ),
          );
          onEvent(
            const LiveStreamProviderErrorEvent(
              provider: 'bad_2',
              providerName: '故障源 2',
              error: 'connect refused',
              done: 2,
              total: 2,
            ),
          );
          onEvent(const LiveStreamDoneEvent(done: 2, total: 2));
          return;
        }
        onEvent(const LiveStreamInitEvent(total: 1));
        onEvent(
          LiveStreamGroupEvent(
            group: _group('good_1', '恢复源', [('g1', '恢复频道')]),
            done: 1,
            total: 1,
          ),
        );
        onEvent(const LiveStreamDoneEvent(done: 1, total: 1));
      };

      await harness.mount(tester);
      await harness.drain(tester, turns: 10);

      expect(
        find.byKey(const ValueKey('live-loading-player-skeleton')),
        findsNothing,
      );
      expect(find.text('这次没能取到直播频道。点重试再拉一次。'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);

      await tester.tap(find.text('重试'));
      await harness.drain(tester, turns: 10);

      expect(attempt, 2);
      expect(find.byKey(liveChannelTileKey('good_1', 'g1')), findsOneWidget);
      expect(
        tester
            .widget<LiveEmbeddedPlayer>(find.byType(LiveEmbeddedPlayer))
            .stream
            ?.url,
        _streamUrl('good_1', 'g1'),
      );
    });

    testWidgets('加载过程中卸载页面后立即取消在途流回调且无异常', (tester) async {
      final harness = _LiveFeedbackHarness()
        ..setUp(tester, size: const Size(1280, 800));
      final stream = harness.trackStream(_ControlledLiveStream());
      LiveStreamLoader.debugStreamLoader = stream.run;

      await harness.mount(tester);
      await tester.runAsync(() => stream.started);
      await harness.drain(tester, turns: 4);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      final keep = stream.emit(
        LiveStreamGroupEvent(
          group: _group('late_src', '迟到源', [('l1', '迟到频道')]),
          done: 1,
          total: 1,
        ),
      );
      expect(keep, isFalse);
      expect(stream.cancelled, isTrue);

      stream.complete();
      await harness.drain(tester, turns: 4);
      expect(tester.takeException(), isNull);
    });
  });

  group('场景 3：磁盘快照命中与已有列表二次刷新不回退骨架', () {
    testWidgets('磁盘快照命中时首屏直接显示缓存频道，后台刷新展示胶囊并平滑切真数据', (tester) async {
      final harness = _LiveFeedbackHarness()
        ..setUp(tester, size: const Size(1280, 800));
      harness.createTempDiskCacheDir();
      await tester.runAsync(() async {
        final written = await DiskCache.write('live-channels-cache.json', [
          {
            'provider': 'cached_src',
            'providerName': '缓存源',
            'channels': [
              {'id': 'c1', 'name': '缓存频道一'},
              {'id': 'c2', 'name': '缓存频道二'},
            ],
          },
        ]);
        expect(written, isTrue);
      });

      final stream = harness.trackStream(_ControlledLiveStream());
      LiveStreamLoader.debugStreamLoader = stream.run;

      await harness.mount(tester);
      await tester.runAsync(() => stream.started);
      await harness.drain(
        tester,
        turns: 10,
        ioDelay: const Duration(milliseconds: 2),
      );

      expect(
        find.byKey(const ValueKey('live-loading-player-skeleton')),
        findsNothing,
      );
      expect(find.byKey(liveChannelTileKey('cached_src', 'c1')), findsOneWidget);
      expect(find.byKey(liveChannelTileKey('cached_src', 'c2')), findsOneWidget);

      final pill = find.byKey(const ValueKey('live-loading-status-pill'));
      expect(pill, findsOneWidget);
      expect(find.text('正在更新频道列表…'), findsOneWidget);

      stream.emit(const LiveStreamInitEvent(total: 2));
      await harness.drain(tester, turns: 4);
      expect(find.text('更新频道列表中 0/2…'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('live-loading-player-skeleton')),
        findsNothing,
      );

      stream.emit(
        LiveStreamGroupEvent(
          group: _group('cached_src', '缓存源', [
            ('c1', '缓存频道一'),
            ('c2', '缓存频道二'),
            ('c3', '实时新增频道三'),
          ]),
          done: 1,
          total: 2,
        ),
      );
      await harness.drain(tester, turns: 10);

      expect(
        find.byKey(const ValueKey('live-loading-player-skeleton')),
        findsNothing,
      );
      expect(find.byKey(liveChannelTileKey('cached_src', 'c3')), findsOneWidget);
      expect(find.text('更新频道列表中 1/2…'), findsOneWidget);
      expect(
        tester
            .widget<LiveEmbeddedPlayer>(find.byType(LiveEmbeddedPlayer))
            .stream
            ?.url,
        _streamUrl('cached_src', 'c1'),
      );

      stream.emit(
        LiveStreamGroupEvent(
          group: _group('fresh_src', '新源', [('f1', '新源频道')]),
          done: 2,
          total: 2,
        ),
      );
      stream.complete(const LiveStreamDoneEvent(done: 2, total: 2));
      await harness.drain(tester, turns: 10);

      expect(pill, findsNothing);
      expect(find.byKey(liveChannelTileKey('fresh_src', 'f1')), findsOneWidget);
      expect(find.text('4 个频道'), findsOneWidget);
    });

    testWidgets('已有列表执行二次刷新时保留选台与播放流、不回退骨架并展示刷新胶囊', (tester) async {
      final harness = _LiveFeedbackHarness()
        ..setUp(tester, size: const Size(1280, 800));
      final pageKey = GlobalKey<LivePageState>();
      final firstStream = harness.trackStream(_ControlledLiveStream());
      final refreshStream = harness.trackStream(_ControlledLiveStream());
      var loadRound = 0;

      LiveStreamLoader.debugStreamLoader = (onEvent) {
        loadRound++;
        return loadRound == 1
            ? firstStream.run(onEvent)
            : refreshStream.run(onEvent);
      };

      await harness.mount(tester, pageKey: pageKey);
      await tester.runAsync(() => firstStream.started);
      firstStream.emit(const LiveStreamInitEvent(total: 1));
      firstStream.emit(
        LiveStreamGroupEvent(
          group: _group('src_a', '主直播源', [
            ('a1', '频道一'),
            ('a2', '频道二'),
          ]),
          done: 1,
          total: 1,
        ),
      );
      firstStream.complete(const LiveStreamDoneEvent(done: 1, total: 1));
      await harness.drain(tester, turns: 10);

      await tester.tap(find.byKey(liveChannelTileKey('src_a', 'a2')));
      await harness.drain(tester, turns: 10);
      expect(
        tester.widget<LiveChannelList>(find.byType(LiveChannelList)).selectedRow,
        liveChannelRowKey('src_a', 'a2'),
      );
      expect(
        tester
            .widget<LiveEmbeddedPlayer>(find.byType(LiveEmbeddedPlayer))
            .stream
            ?.url,
        _streamUrl('src_a', 'a2'),
      );
      final requestsBeforeRefresh = List.of(harness.streamRequests);

      Future<void>? refreshing;
      await tester.runAsync(() async {
        refreshing = pageKey.currentState!.loadAll(keepSelection: true);
      });
      await tester.runAsync(() => refreshStream.started);
      await harness.drain(tester, turns: 6);

      expect(
        find.byKey(const ValueKey('live-loading-player-skeleton')),
        findsNothing,
      );
      final pill = find.byKey(const ValueKey('live-loading-status-pill'));
      expect(pill, findsOneWidget);
      expect(find.text('正在更新频道列表…'), findsOneWidget);

      refreshStream.emit(const LiveStreamInitEvent(total: 2));
      await harness.drain(tester, turns: 4);
      expect(find.text('更新频道列表中 0/2…'), findsOneWidget);

      refreshStream.emit(
        LiveStreamGroupEvent(
          group: _group('src_a', '主直播源', [
            ('a1', '频道一'),
            ('a2', '频道二'),
          ]),
          done: 1,
          total: 2,
        ),
      );
      await harness.drain(tester, turns: 4);
      expect(find.text('更新频道列表中 1/2…'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('live-loading-player-skeleton')),
        findsNothing,
      );
      expect(
        tester
            .widget<LiveEmbeddedPlayer>(find.byType(LiveEmbeddedPlayer))
            .stream
            ?.url,
        _streamUrl('src_a', 'a2'),
      );

      refreshStream.emit(
        LiveStreamGroupEvent(
          group: _group('src_b', '补充源', [('b1', '新增频道')]),
          done: 2,
          total: 2,
        ),
      );
      refreshStream.complete(const LiveStreamDoneEvent(done: 2, total: 2));
      await tester.runAsync(() async => await refreshing);
      await harness.drain(tester, turns: 10);

      expect(pill, findsNothing);
      expect(find.byKey(liveChannelTileKey('src_b', 'b1')), findsOneWidget);
      expect(
        tester.widget<LiveChannelList>(find.byType(LiveChannelList)).selectedRow,
        liveChannelRowKey('src_a', 'a2'),
      );
      expect(
        tester
            .widget<LiveEmbeddedPlayer>(find.byType(LiveEmbeddedPlayer))
            .stream
            ?.url,
        _streamUrl('src_a', 'a2'),
      );
      expect(harness.streamRequests, requestsBeforeRefresh);
    });
  });

  group('场景 4：减动效模式静态渲染骨架', () {
    testWidgets('disableAnimations 为 true 时不创建骨架呼吸 FadeTransition 且无异常', (
      tester,
    ) async {
      final harness = _LiveFeedbackHarness()
        ..setUp(tester, size: const Size(1280, 800));
      final stream = harness.trackStream(_ControlledLiveStream());
      LiveStreamLoader.debugStreamLoader = stream.run;

      await harness.mount(tester, disableAnimations: true);
      await tester.runAsync(() => stream.started);
      await harness.drain(tester, turns: 4);

      final playerSkeleton = find.byKey(
        const ValueKey('live-loading-player-skeleton'),
      );
      final listSkeleton = find.byKey(
        const ValueKey('live-loading-list-skeleton'),
      );
      expect(playerSkeleton, findsOneWidget);
      expect(listSkeleton, findsOneWidget);
      expect(
        find.descendant(of: playerSkeleton, matching: find.byType(AppLoading)),
        findsOneWidget,
      );
      expect(find.text('正在连接直播源…'), findsOneWidget);

      expect(
        find.descendant(
          of: playerSkeleton,
          matching: find.byType(FadeTransition),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: listSkeleton,
          matching: find.byType(FadeTransition),
        ),
        findsNothing,
      );

      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 400));
      }
      expect(tester.takeException(), isNull);
    });
  });

  group('场景 5：僵尸直播快照清理与未选台静默空态', () {
    testWidgets('未选台且无流时播放器展示静默空态，不显示死转圈加载提示', (tester) async {
      final theme = AppTheme.themeFor(Brightness.dark);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: const Scaffold(
            body: SizedBox(
              width: 640,
              height: 360,
              child: LiveEmbeddedPlayer(
                stream: null,
                title: '未选择频道',
                hasSelection: false,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('正在加载直播画面…'), findsNothing);
      expect(find.text('未选择频道'), findsOneWidget);
      expect(find.text('请在右侧选择直播频道'), findsOneWidget);

      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: const Scaffold(
            body: SizedBox(
              width: 640,
              height: 360,
              child: LiveEmbeddedPlayer(
                stream: null,
                title: '演示台',
                hasSelection: true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('正在加载直播画面…'), findsOneWidget);
      expect(find.text('请在右侧选择直播频道'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('磁盘快照预热尚未选台时不转圈；后端返回 0 源时清理僵尸快照与磁盘缓存', (tester) async {
      final harness = _LiveFeedbackHarness()
        ..setUp(tester, size: const Size(1280, 800));
      harness.createTempDiskCacheDir();
      await tester.runAsync(() async {
        await DiskCache.write('live-channels-cache.json', [
          {
            'provider': 'csp-all-live',
            'providerName': '已移除直播源',
            'channels': [
              {'id': 'z1', 'name': '僵尸频道一'},
            ],
          },
        ]);
      });

      final stream = harness.trackStream(_ControlledLiveStream());
      LiveStreamLoader.debugStreamLoader = stream.run;

      await harness.mount(tester);
      await tester.runAsync(() => stream.started);
      await harness.drain(
        tester,
        turns: 10,
        ioDelay: const Duration(milliseconds: 2),
      );

      // 快照预热后未自动选台：播放器应呈静默空态，不能一直转圈「正在加载直播画面…」
      expect(find.byKey(liveChannelTileKey('csp-all-live', 'z1')), findsOneWidget);
      expect(
        tester
            .widget<LiveEmbeddedPlayer>(find.byType(LiveEmbeddedPlayer))
            .hasSelection,
        isFalse,
      );
      expect(find.text('正在加载直播画面…'), findsNothing);
      expect(find.text('请在右侧选择直播频道'), findsOneWidget);

      // 后端返回 0 个已启用直播源 -> 清理内存与磁盘僵尸快照，进入真·空态
      stream.emit(const LiveStreamInitEvent(total: 0));
      stream.complete(const LiveStreamDoneEvent(done: 0, total: 0));
      await harness.drain(
        tester,
        turns: 12,
        ioDelay: const Duration(milliseconds: 2),
      );

      expect(find.byKey(liveChannelTileKey('csp-all-live', 'z1')), findsNothing);
      expect(find.text('没有可用的直播源'), findsOneWidget);
      final cachedAfter = await tester.runAsync(
        () => DiskCache.read('live-channels-cache.json'),
      );
      expect(cachedAfter, isNull, reason: '0 源时必须清除过期磁盘快照，避免重启复活僵尸频道');
      expect(tester.takeException(), isNull);
    });

    testWidgets('后台全源报错时剔除已移除 provider 的僵尸快照，仅保留仍存活且瞬时失败的源', (tester) async {
      final harness = _LiveFeedbackHarness()
        ..setUp(tester, size: const Size(1280, 800));
      harness.createTempDiskCacheDir();
      await tester.runAsync(() async {
        await DiskCache.write('live-channels-cache.json', [
          {
            'provider': 'csp-all-live',
            'providerName': '已移除直播源',
            'channels': [
              {'id': 'z1', 'name': '僵尸频道'},
            ],
          },
          {
            'provider': 'active_live',
            'providerName': '存活直播源',
            'channels': [
              {'id': 'a1', 'name': '存活频道'},
            ],
          },
        ]);
      });

      final stream = harness.trackStream(_ControlledLiveStream());
      LiveStreamLoader.debugStreamLoader = stream.run;

      await harness.mount(tester);
      await tester.runAsync(() => stream.started);
      await harness.drain(
        tester,
        turns: 10,
        ioDelay: const Duration(milliseconds: 2),
      );

      expect(find.byKey(liveChannelTileKey('csp-all-live', 'z1')), findsOneWidget);
      expect(find.byKey(liveChannelTileKey('active_live', 'a1')), findsOneWidget);

      // 后端只有 active_live 仍在且瞬时超时报错，csp-all-live 已被移除
      stream.emit(const LiveStreamInitEvent(total: 1));
      stream.emit(
        const LiveStreamProviderErrorEvent(
          provider: 'active_live',
          providerName: '存活直播源',
          error: '请求超时',
          done: 1,
          total: 1,
        ),
      );
      stream.complete(const LiveStreamDoneEvent(done: 1, total: 1));
      await harness.drain(
        tester,
        turns: 12,
        ioDelay: const Duration(milliseconds: 2),
      );

      // csp-all-live 已被剔除，active_live 瞬时故障仍保留
      expect(find.byKey(liveChannelTileKey('csp-all-live', 'z1')), findsNothing);
      expect(find.byKey(liveChannelTileKey('active_live', 'a1')), findsOneWidget);
      final cachedAfter = await tester.runAsync(
        () => DiskCache.read('live-channels-cache.json'),
      );
      expect(cachedAfter, isNotNull);
      final providersInCache = (cachedAfter!.data as List)
          .map((e) => (e as Map)['provider'])
          .toList();
      expect(providersInCache, ['active_live']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('快照里仅有已移除源且后台其它源全报错时彻底清空僵尸列表与磁盘快照', (tester) async {
      final harness = _LiveFeedbackHarness()
        ..setUp(tester, size: const Size(1280, 800));
      harness.createTempDiskCacheDir();
      await tester.runAsync(() async {
        await DiskCache.write('live-channels-cache.json', [
          {
            'provider': 'csp-all-live',
            'providerName': '已移除直播源',
            'channels': [
              {'id': 'z1', 'name': '僵尸频道'},
            ],
          },
        ]);
      });

      final stream = harness.trackStream(_ControlledLiveStream());
      LiveStreamLoader.debugStreamLoader = stream.run;

      await harness.mount(tester);
      await tester.runAsync(() => stream.started);
      await harness.drain(
        tester,
        turns: 10,
        ioDelay: const Duration(milliseconds: 2),
      );
      expect(find.byKey(liveChannelTileKey('csp-all-live', 'z1')), findsOneWidget);

      // 后端仅有另一个源 other_live 且报错，快照中的 csp-all-live 已不存在
      stream.emit(const LiveStreamInitEvent(total: 1));
      stream.emit(
        const LiveStreamProviderErrorEvent(
          provider: 'other_live',
          providerName: '其它直播源',
          error: '请求超时',
          done: 1,
          total: 1,
        ),
      );
      stream.complete(const LiveStreamDoneEvent(done: 1, total: 1));
      await harness.drain(
        tester,
        turns: 12,
        ioDelay: const Duration(milliseconds: 2),
      );

      expect(find.byKey(liveChannelTileKey('csp-all-live', 'z1')), findsNothing);
      expect(find.text('重试'), findsOneWidget);
      final cachedAfter = await tester.runAsync(
        () => DiskCache.read('live-channels-cache.json'),
      );
      expect(cachedAfter, isNull);
      expect(tester.takeException(), isNull);
    });
  });
}

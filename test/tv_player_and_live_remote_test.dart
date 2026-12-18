import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

import 'package:sourin_spike/core/danmaku.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/live_page.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/remote_bridge.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';
import 'package:sourin_spike/ui/widgets/live_embedded_player.dart'
    show debugSkipPlayerCreation;
import 'package:sourin_spike/ui/widgets/player_settings_sheet.dart';

String? _findNativeLibmpv() {
  final envLib = Platform.environment['SOURIN_TEST_LIBMPV'];
  final candidates = <String>[
    if (envLib != null && envLib.isNotEmpty) envLib,
    if (Platform.isWindows) 'build/windows/x64/libmpv/libmpv-2.dll',
    if (Platform.isMacOS) ...[
      'build/macos/Build/Products/Release/XCFrameworkIntermediates/media_kit_libs_macos_video/Mpv.framework/Versions/A/Mpv',
      if (Platform.environment['PUB_CACHE'] != null)
        '${Platform.environment['PUB_CACHE']}/hosted/pub.dev/media_kit_libs_macos_video-1.1.4/macos/Frameworks/Mpv.xcframework/macos-arm64_x86_64/Mpv.framework/Versions/A/Mpv',
    ],
  ];
  for (final path in candidates) {
    final f = File(path);
    if (f.existsSync()) return f.absolute.path;
  }
  return null;
}

final bool _mediaKitReady = () {
  final lib = _findNativeLibmpv();
  try {
    if (lib != null) {
      MediaKit.ensureInitialized(libmpv: lib);
      return true;
    }
    MediaKit.ensureInitialized();
    return true;
  } catch (_) {
    return false;
  }
}();

KeyDownEvent _keyDown(LogicalKeyboardKey key) => KeyDownEvent(
  timeStamp: Duration.zero,
  physicalKey: const PhysicalKeyboardKey(0),
  logicalKey: key,
);

KeyRepeatEvent _keyRepeat(LogicalKeyboardKey key) => KeyRepeatEvent(
  timeStamp: Duration.zero,
  physicalKey: const PhysicalKeyboardKey(0),
  logicalKey: key,
);

KeyUpEvent _keyUp(LogicalKeyboardKey key) => KeyUpEvent(
  timeStamp: Duration.zero,
  physicalKey: const PhysicalKeyboardKey(0),
  logicalKey: key,
);

Widget _wrapApp(Widget home) {
  final theme = AppTheme.themeFor(Brightness.dark);
  return MaterialApp(
    theme: theme,
    builder: (_, child) => ToastHost(
      child: AppThemeHost(data: theme, child: child ?? const SizedBox()),
    ),
    home: home,
  );
}

const _vodEpisodes = <Episode>[
  Episode(id: 'ep1', title: '第1集', index: 0, flag: '主线'),
  Episode(id: 'ep2', title: '第2集', index: 1, flag: '主线'),
  Episode(id: 'ep3', title: '第3集', index: 2, flag: '主线'),
];

Future<void> _mountTvPlayer(WidgetTester t) async {
  await t.binding.setSurfaceSize(const Size(1280, 720));
  addTearDown(() => t.binding.setSurfaceSize(null));
  await t.pumpWidget(
    _wrapApp(
      const PlayerPage(
        provider: 'tv-fixture',
        id: 'work-1',
        title: 'TV 遥控测试剧集',
        episodes: _vodEpisodes,
        episodeIndex: 0,
        episodeId: 'ep1',
        episodeTitle: '第1集',
        isTv: true,
        isTouchOnly: false,
      ),
    ),
  );
  await t.pump();
  await t.pump(const Duration(milliseconds: 80));
  expect(debugPlayerForceBarsForShot(), isTrue);
  debugPlayerSetPositionAndDurationForProbe(
    position: const Duration(minutes: 5),
    duration: const Duration(minutes: 45),
  );
  await t.pump();
}

Future<void> _teardownPlayer(WidgetTester t) async {
  await t.pumpWidget(const SizedBox.shrink());
  for (var i = 0; i < 40; i++) {
    await t.pump(const Duration(seconds: 3));
  }
  RemoteBridge.instance.stop();
}

Future<LivePageState> _mountTvLivePage(
  WidgetTester t, {
  List<LiveGroup>? groups,
}) async {
  t.view.devicePixelRatio = 1.0;
  t.view.physicalSize = const Size(1280, 720);
  addTearDown(() {
    t.view.resetPhysicalSize();
    t.view.resetDevicePixelRatio();
  });
  final liveGroups = groups ??
      const <LiveGroup>[
        LiveGroup(
          provider: 'iptv',
          providerName: 'IPTV',
          channels: [
            LiveChannel(id: 'c1', name: 'CCTV-1 综合', group: '央视'),
            LiveChannel(id: 'c2', name: 'CCTV-2 财经', group: '央视'),
            LiveChannel(id: 'c3', name: '湖南卫视', group: '卫视'),
            LiveChannel(id: 'c4', name: '浙江卫视', group: '卫视'),
          ],
        ),
      ];
  LivePageState.debugLiveGroupsFetcher = () async => liveGroups;
  await t.pumpWidget(_wrapApp(const Scaffold(body: LivePage(isTv: true))));
  await t.pump();
  await t.pump(const Duration(milliseconds: 50));
  return t.state<LivePageState>(find.byType(LivePage));
}

void main() {
  late bool prevSkipPlayerCreation;

  setUp(() {
    prevSkipPlayerCreation = debugSkipPlayerCreation;
    if (!_mediaKitReady) {
      debugSkipPlayerCreation = true;
    }
    RemoteBridge.instance.stop();
    Device.overrideKind(null);
    UiPrefs.remove(DanmakuConfig.keyArea);
    UiPrefs.setLiveLastWatched(null);
    debugPlayerTvNowForProbe = null;
    debugPlayerSkipOpenForProbe = true;
    SourinApi.debugResolveStreamFetcher = (_, __, {PlayRequest? req}) async =>
        const <StreamCandidate>[];
    SourinApi.debugSkipMarkerFetcher = (_, __) async => null;
    SourinCore.debugCallAsyncTransport = (command, arguments) async {
      if (command == 'get_progress') return null;
      if (command == 'pan_cleanup_temp') return <String, dynamic>{};
      if (command == 'get_live_stream') return <dynamic>[];
      throw SourinCoreException('fixture offline', 'other');
    };
  });

  tearDown(() {
    debugSkipPlayerCreation = prevSkipPlayerCreation;
    RemoteBridge.instance.stop();
    Device.overrideKind(null);
    UiPrefs.remove(DanmakuConfig.keyArea);
    UiPrefs.setLiveLastWatched(null);
    LivePageState.debugLiveGroupsFetcher = null;
    debugPlayerTvNowForProbe = null;
    debugPlayerSkipOpenForProbe = false;
    SourinApi.debugResolveStreamFetcher = null;
    SourinApi.debugSkipMarkerFetcher = null;
    SourinCore.debugCallAsyncTransport = null;
  });

  group('TV 遥控器纯状态机与兜底策略', () {
    test('TvSeekAccelerator: 短按 10s，连按/长按阶梯 10s -> 30s -> 60s，松开重置', () {
      final accel = TvSeekAccelerator();
      var now = DateTime(2026, 12, 18, 12, 0, 0);

      // 短按首次 10s
      expect(accel.nextStepSeconds(direction: 1, isRepeat: false, now: now), 10);

      // 连续 KeyRepeat 阶梯加速：10 -> 10 -> 30 -> ... -> 60
      now = now.add(const Duration(milliseconds: 120));
      expect(accel.nextStepSeconds(direction: 1, isRepeat: true, now: now), 10);
      now = now.add(const Duration(milliseconds: 120));
      expect(accel.nextStepSeconds(direction: 1, isRepeat: true, now: now), 30);
      for (var i = 0; i < 3; i++) {
        now = now.add(const Duration(milliseconds: 120));
        expect(accel.nextStepSeconds(direction: 1, isRepeat: true, now: now), 30);
      }
      now = now.add(const Duration(milliseconds: 120));
      expect(accel.nextStepSeconds(direction: 1, isRepeat: true, now: now), 60);

      // 松开重置回 10s
      accel.reset();
      now = now.add(const Duration(milliseconds: 50));
      expect(accel.nextStepSeconds(direction: 1, isRepeat: false, now: now), 10);

      // 反向切换立刻归零到 10s
      now = now.add(const Duration(milliseconds: 100));
      expect(accel.nextStepSeconds(direction: -1, isRepeat: true, now: now), 10);
    });

    test('TvBackExitGuard: 2s 内连按两次返回退出，超过 2s 自动重置', () {
      final guard = TvBackExitGuard();
      final t0 = DateTime(2026, 12, 18, 12, 0, 0);

      expect(guard.registerBackPress(t0), isFalse);
      expect(guard.isArmed, isTrue);

      // 1.5s 内再次按 Back => 退出
      expect(
        guard.registerBackPress(t0.add(const Duration(milliseconds: 1500))),
        isTrue,
      );
      expect(guard.isArmed, isFalse);

      // 超出 2s => 重新记为第一次
      expect(guard.registerBackPress(t0), isFalse);
      expect(
        guard.registerBackPress(t0.add(const Duration(milliseconds: 2200))),
        isFalse,
      );
      expect(
        guard.registerBackPress(t0.add(const Duration(milliseconds: 3000))),
        isTrue,
      );
    });

    test('TV 低负载弹幕区域默认档位与硬解失败识别', () {
      expect(
        tvEffectiveDanmakuArea(
          isTv: true,
          explicitPref: null,
          configuredArea: 0.5,
        ),
        kTvDefaultDanmakuArea,
      );
      expect(
        tvEffectiveDanmakuArea(
          isTv: true,
          explicitPref: '0.8',
          configuredArea: 0.8,
        ),
        0.8,
      );
      expect(
        tvEffectiveDanmakuArea(
          isTv: false,
          explicitPref: null,
          configuredArea: 0.5,
        ),
        0.5,
      );
      expect(
        isTvHardwareDecodeFailure('Failed to open hardware decoder mediacodec'),
        isTrue,
      );
      expect(
        isTvHardwareDecodeFailure('Failed to allocate AVHWDeviceContext.'),
        isTrue,
      );
      expect(
        isTvHardwareDecodeFailure('HTTP 404 Not Found'),
        isFalse,
      );
    });

    test('TvChannelNumberBuffer 与数字键映射', () {
      expect(tvDigitFromLogicalKey(LogicalKeyboardKey.digit0), 0);
      expect(tvDigitFromLogicalKey(LogicalKeyboardKey.digit7), 7);
      expect(tvDigitFromLogicalKey(LogicalKeyboardKey.numpad9), 9);
      expect(tvDigitFromLogicalKey(LogicalKeyboardKey.arrowUp), isNull);

      final buf = TvChannelNumberBuffer();
      expect(buf.hasDigits, isFalse);
      expect(buf.appendDigit(0), '0');
      expect(buf.appendDigit(1), '01');
      expect(buf.appendDigit(2), '012');
      expect(buf.takeNumber(), 12);
      expect(buf.hasDigits, isFalse);
    });
  });

  group('TV 点播播放页（PlayerPage）遥控器交互集成测试', () {
    testWidgets(
      '←/→ 短按 ±10s、长按阶梯加速 10s→30s→60s 且松手重置、HUD 可见',
      (t) async {
        if (!_mediaKitReady) return;
        var now = DateTime(2026, 12, 18, 12, 0, 0);
        debugPlayerTvNowForProbe = () => now;
        await _mountTvPlayer(t);

        // 短按 →：+10s
        expect(
          debugPlayerDispatchKeyEventForProbe(
            _keyDown(LogicalKeyboardKey.arrowRight),
          ),
          KeyEventResult.handled,
        );
        await t.pump();
        expect(find.byKey(const ValueKey<String>('tv-seek-hud')), findsOneWidget);
        expect(debugPlayerLastTip(), contains('+10s'));

        // 连续 repeat 加速到 +30s 与 +60s
        now = now.add(const Duration(milliseconds: 100));
        debugPlayerDispatchKeyEventForProbe(
          _keyRepeat(LogicalKeyboardKey.arrowRight),
        );
        now = now.add(const Duration(milliseconds: 100));
        debugPlayerDispatchKeyEventForProbe(
          _keyRepeat(LogicalKeyboardKey.arrowRight),
        );
        await t.pump();
        expect(debugPlayerLastTip(), contains('+30s'));

        for (var i = 0; i < 4; i++) {
          now = now.add(const Duration(milliseconds: 100));
          debugPlayerDispatchKeyEventForProbe(
            _keyRepeat(LogicalKeyboardKey.arrowRight),
          );
        }
        await t.pump();
        expect(debugPlayerLastTip(), contains('+60s'));

        // KeyUp 松开后重置回 10s
        expect(
          debugPlayerDispatchKeyEventForProbe(
            _keyUp(LogicalKeyboardKey.arrowRight),
          ),
          KeyEventResult.handled,
        );
        now = now.add(const Duration(milliseconds: 80));
        debugPlayerDispatchKeyEventForProbe(
          _keyDown(LogicalKeyboardKey.arrowLeft),
        );
        await t.pump();
        expect(debugPlayerLastTip(), contains('-10s'));

        await _teardownPlayer(t);
      },
    );

    testWidgets(
      'OK 切播放/暂停、↓ 呼出快捷选集抽屉、↑/Menu 呼出播放设置、低负载弹幕与软解回退',
      (t) async {
        if (!_mediaKitReady) return;
        await _mountTvPlayer(t);

        // TV 默认低负载弹幕显示区
        expect(debugPlayerDanmakuAreaForProbe(), kTvDefaultDanmakuArea);

        // OK / GameButtonA 切换播放/暂停
        final beforeToggle = debugPlayerTogglePlayCalls()!;
        expect(
          debugPlayerDispatchKeyEventForProbe(
            _keyDown(LogicalKeyboardKey.gameButtonA),
          ),
          KeyEventResult.handled,
        );
        await t.pump();
        expect(debugPlayerTogglePlayCalls(), beforeToggle + 1);
        expect(debugPlayerControlsVisibleForProbe(), isTrue);

        // ↓ 直接呼出快捷面板（多集优先选集抽屉）
        expect(
          debugPlayerDispatchKeyEventForProbe(
            _keyDown(LogicalKeyboardKey.arrowDown),
          ),
          KeyEventResult.handled,
        );
        await t.pump();
        expect(debugPlayerIsEpisodeSheetOpenForProbe(), isTrue);

        // Back 先关抽屉
        expect(
          debugPlayerDispatchKeyEventForProbe(
            _keyDown(LogicalKeyboardKey.goBack),
          ),
          KeyEventResult.handled,
        );
        await t.pump();
        expect(debugPlayerIsEpisodeSheetOpenForProbe(), isFalse);

        // ↑ 直接呼出播放设置面板
        expect(
          debugPlayerDispatchKeyEventForProbe(
            _keyDown(LogicalKeyboardKey.arrowUp),
          ),
          KeyEventResult.handled,
        );
        await t.pump();
        expect(debugPlayerIsSettingsOpenForProbe(), isTrue);

        // Back 关闭播放设置面板
        debugPlayerDispatchKeyEventForProbe(_keyDown(LogicalKeyboardKey.goBack));
        await t.pump();
        expect(debugPlayerIsSettingsOpenForProbe(), isFalse);

        // Menu / F1 呼出播放设置面板
        expect(
          debugPlayerDispatchKeyEventForProbe(
            _keyDown(LogicalKeyboardKey.contextMenu),
          ),
          KeyEventResult.handled,
        );
        await t.pump();
        expect(debugPlayerIsSettingsOpenForProbe(), isTrue);
        debugPlayerDispatchKeyEventForProbe(_keyDown(LogicalKeyboardKey.goBack));
        await t.pump();

        // 硬解初始化失败静默回退软解并轻提示一次
        expect(debugPlayerHwdecModeForProbe(), HwdecMode.auto);
        debugPlayerInjectStreamErrorForProbe(
          'Failed to open hardware decoder mediacodec',
        );
        await t.pump();
        expect(debugPlayerHwdecModeForProbe(), HwdecMode.sw);
        expect(debugPlayerErrorForProbe(), isNull);
        expect(debugPlayerLastTip(), '已自动切换为软件解码');

        await _teardownPlayer(t);
      },
    );

    testWidgets(
      'Back 分层收起：控制条隐藏 -> 首次提示再按一次退出 -> 超时重置 -> 2s 内二次退出',
      (t) async {
        if (!_mediaKitReady) return;
        var now = DateTime(2026, 12, 18, 12, 10, 0);
        debugPlayerTvNowForProbe = () => now;
        await _mountTvPlayer(t);

        // 1. 控制条可见时按 Back => 先隐藏控制条，不退出
        expect(debugPlayerControlsVisibleForProbe(), isTrue);
        debugPlayerDispatchKeyEventForProbe(_keyDown(LogicalKeyboardKey.goBack));
        await t.pump();
        expect(debugPlayerControlsVisibleForProbe(), isFalse);
        expect(debugPlayerIsExitingForProbe(), isFalse);

        // 2. 纯净播放态首次 Back => 轻提示「再按一次退出播放」，不退出
        debugPlayerDispatchKeyEventForProbe(_keyDown(LogicalKeyboardKey.goBack));
        await t.pump();
        expect(debugPlayerLastTip(), '再按一次退出播放');
        expect(debugPlayerIsExitingForProbe(), isFalse);

        // 3. 超过 2s 后再按 Back => 超时已重置，再次提示而非退出
        now = now.add(const Duration(milliseconds: 2300));
        await t.pump(const Duration(milliseconds: 2300));
        debugPlayerDispatchKeyEventForProbe(_keyDown(LogicalKeyboardKey.goBack));
        await t.pump();
        expect(debugPlayerLastTip(), '再按一次退出播放');
        expect(debugPlayerIsExitingForProbe(), isFalse);

        // 4. 2s 内再次按 Back => 真正退出播放页
        now = now.add(const Duration(milliseconds: 800));
        debugPlayerDispatchKeyEventForProbe(_keyDown(LogicalKeyboardKey.goBack));
        await t.pump();
        expect(debugPlayerIsExitingForProbe(), isTrue);

        await _teardownPlayer(t);
      },
    );

    testWidgets(
      '错误态下按 Back 直接退出，且桌面端(!isTv)保持既有 Enter 全屏与单按 Esc 退出',
      (t) async {
        if (!_mediaKitReady) return;

        // 1. TV 错误态按 Back 直接退出（不触发双按提示）
        await t.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => t.binding.setSurfaceSize(null));
        await t.pumpWidget(
          _wrapApp(
            const PlayerPage(
              provider: 'tv-fixture',
              id: 'work-err',
              title: 'TV 错误态测试',
              episodes: _vodEpisodes,
              episodeIndex: 0,
              episodeId: 'ep1',
              isTv: true,
              isTouchOnly: false,
            ),
          ),
        );
        await t.pump();
        await t.pump(const Duration(milliseconds: 80));
        expect(debugPlayerErrorForProbe(), isNotNull);
        debugPlayerDispatchKeyEventForProbe(_keyDown(LogicalKeyboardKey.goBack));
        await t.pump();
        expect(debugPlayerIsExitingForProbe(), isTrue);
        await _teardownPlayer(t);

        // 2. 桌面端 (!isTv) 保持 Enter 全屏与单按 Esc 退出
        await t.pumpWidget(
          _wrapApp(
            const PlayerPage(
              provider: 'desktop-fixture',
              id: 'work-pc',
              title: '桌面端回归测试',
              episodes: _vodEpisodes,
              episodeIndex: 0,
              episodeId: 'ep1',
              isTv: false,
              isTouchOnly: false,
            ),
          ),
        );
        await t.pump();
        await t.pump(const Duration(milliseconds: 80));
        expect(debugPlayerForceBarsForShot(), isTrue);
        await t.pump();
        final fsBefore = debugPlayerFullscreenCalls()!;
        debugPlayerDispatchKeyEventForProbe(_keyDown(LogicalKeyboardKey.enter));
        await t.pump();
        expect(debugPlayerFullscreenCalls(), fsBefore + 1);
        // 非全屏单按 Esc 直接退出（不走 TV 隐藏控制条/双按防误触）
        if (debugPlayerIsFullscreen() == true) {
          debugPlayerDispatchKeyEventForProbe(_keyDown(LogicalKeyboardKey.escape));
          await t.pump();
        }
        debugPlayerDispatchKeyEventForProbe(_keyDown(LogicalKeyboardKey.escape));
        await t.pump();
        expect(debugPlayerIsExitingForProbe(), isTrue);
        await _teardownPlayer(t);
      },
    );
  });

  group('TV 直播页（LivePage）电视换台与抽屉交互集成测试', () {
    testWidgets(
      'TV 简洁影院视图 + ↑/↓ 与 CH± 切台 + OK 开抽屉方向键选台 + Back 关抽屉/放行',
      (t) async {
        final state = await _mountTvLivePage(t);

        // TV 影院视图不渲染桌面搜索框与页头
        expect(find.byType(LiveSearchField), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('tv-live-channel-list-btn')),
          findsOneWidget,
        );
        expect(state.debugSelectedChannel?.id, 'c1');

        // ↓ / CH- 切下一台，↑ / CH+ 切上一台
        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.arrowDown)),
          isTrue,
        );
        await t.pump();
        expect(state.debugSelectedChannel?.id, 'c2');

        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.channelDown)),
          isTrue,
        );
        await t.pump();
        expect(state.debugSelectedChannel?.id, 'c3');

        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.channelUp)),
          isTrue,
        );
        await t.pump();
        expect(state.debugSelectedChannel?.id, 'c2');

        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.pageUp)),
          isTrue,
        );
        await t.pump();
        expect(state.debugSelectedChannel?.id, 'c1');

        // OK 打开左侧「分组 + 频道」抽屉
        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.select)),
          isTrue,
        );
        await t.pump();
        expect(state.debugAllChannelsOpen, isTrue);
        expect(
          find.byKey(const ValueKey<String>('tv-live-channel-drawer')),
          findsOneWidget,
        );

        // 抽屉内 → 切分组（「全部」->「央视」->「卫视」），↓ 选下一台，OK 确认并收起
        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.arrowRight)),
          isTrue,
        );
        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.arrowRight)),
          isTrue,
        );
        await t.pump();
        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.arrowDown)),
          isTrue,
        );
        await t.pump();
        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.enter)),
          isTrue,
        );
        await t.pump();
        expect(state.debugAllChannelsOpen, isFalse);
        expect(state.debugSelectedChannel?.id, 'c4');

        // 再次打开抽屉，Back 先关抽屉（消费）；抽屉已关时 Back 放行给外层 Shell
        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.gameButtonA)),
          isTrue,
        );
        await t.pump();
        expect(state.debugAllChannelsOpen, isTrue);
        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.goBack)),
          isTrue,
        );
        await t.pump();
        expect(state.debugAllChannelsOpen, isFalse);
        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.goBack)),
          isFalse,
        );

        await t.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      '数字键 0–9 1.5s 缓冲 OSD 自动跳台 + OK 立即跳台 + 超出范围轻提示 + 多线路 ←/→ 切换',
      (t) async {
        final state = await _mountTvLivePage(t);
        expect(state.debugSelectedChannel?.id, 'c1');

        // 1. 单线路时 ← 不阻断返回左侧全局导航栏
        state.debugSetStreamsForTest(const [
          StreamCandidate(
            url: 'https://live.example/single.m3u8',
            kind: 'hls',
            label: '高清',
          ),
        ]);
        await t.pump();
        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.arrowLeft)),
          isFalse,
        );
        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.arrowRight)),
          isFalse,
        );

        // 2. 多线路时 →/← 切换备用线路并弹轻提示
        const line1 = StreamCandidate(
          url: 'https://live.example/hd.m3u8',
          kind: 'hls',
          label: '高清',
        );
        const line2 = StreamCandidate(
          url: 'https://live.example/sd.m3u8',
          kind: 'hls',
          label: '标清',
        );
        state.debugSetStreamsForTest(const [line1, line2], active: line1);
        await t.pump();
        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.arrowRight)),
          isTrue,
        );
        await t.pump();
        expect(state.debugCurrentStream?.url, line2.url);
        expect(find.textContaining('线路 2/2'), findsWidgets);

        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.arrowLeft)),
          isTrue,
        );
        await t.pump();
        expect(state.debugCurrentStream?.url, line1.url);
        expect(find.textContaining('线路 1/2'), findsWidgets);

        // 3. 数字键 0 3 + 等待 1.5s 自动跳转到第 3 台（c3）
        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.digit0)),
          isTrue,
        );
        expect(
          state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.digit3)),
          isTrue,
        );
        await t.pump();
        expect(state.debugTvChannelOsd, '03');
        expect(
          find.byKey(const ValueKey<String>('tv-live-digit-osd')),
          findsOneWidget,
        );
        await t.pump(const Duration(milliseconds: 1600));
        expect(state.debugTvChannelOsd, isNull);
        expect(state.debugSelectedChannel?.id, 'c3');

        // 4. 数字键 2 + 立即按 OK 跳转到第 2 台（c2）
        state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.digit2));
        await t.pump();
        expect(state.debugTvChannelOsd, '2');
        state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.enter));
        await t.pump();
        expect(state.debugTvChannelOsd, isNull);
        expect(state.debugAllChannelsOpen, isFalse);
        expect(state.debugSelectedChannel?.id, 'c2');

        // 5. 输入超出范围的频道号 9 9 => 轻提示并清空，不改当前台
        state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.digit9));
        state.debugHandleKeyForTest(_keyDown(LogicalKeyboardKey.digit9));
        await t.pump(const Duration(milliseconds: 1600));
        expect(state.debugTvChannelOsd, isNull);
        expect(state.debugSelectedChannel?.id, 'c2');
        expect(find.textContaining('超出范围'), findsWidgets);

        // 清空提示定时器
        await t.pump(const Duration(seconds: 3));
        await t.pumpWidget(const SizedBox.shrink());
      },
    );
  });
}

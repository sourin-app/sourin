import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/ui/player/adaptive_buffer_controller.dart';

void main() {
  group('AdaptiveBufferController', () {
    test('steadyCacheSecsFor 按片长 20% 钳位到 120..240s，直播与未知时长保持 60s', () {
      expect(
        AdaptiveBufferController.steadyCacheSecsFor(
          const Duration(minutes: 45),
          isLive: true,
        ),
        60,
      );
      expect(
        AdaptiveBufferController.steadyCacheSecsFor(
          Duration.zero,
          isLive: false,
        ),
        60,
      );
      expect(
        AdaptiveBufferController.steadyCacheSecsFor(
          const Duration(minutes: 6),
          isLive: false,
        ),
        120,
      );
      expect(
        AdaptiveBufferController.steadyCacheSecsFor(
          const Duration(minutes: 15),
          isLive: false,
        ),
        180,
      );
      expect(
        AdaptiveBufferController.steadyCacheSecsFor(
          const Duration(minutes: 45),
          isLive: false,
        ),
        240,
      );
    });

    test('起播前 15s 维持 60s，稳态自动切换至 2–4 分钟，常规暂停 10s 后收紧到 60s', () {
      fakeAsync((async) {
        final cacheHistory = <int>[];
        final boostHistory = <bool>[];
        var clock = DateTime(2026, 12, 23, 12, 0, 0);

        final ctrl = AdaptiveBufferController(
          applyCacheSecs: (secs) async => cacheHistory.add(secs),
          applyWeakNetworkBoost: (on) async => boostHistory.add(on),
          now: () => clock,
        );

        ctrl.onPlaybackStart(isLive: false);
        ctrl.onPlayingChanged(true);
        ctrl.onDuration(const Duration(minutes: 15));
        expect(cacheHistory, [60]);
        expect(boostHistory, [false]);

        // 起播窗口内即使有采样也不提前扩窗
        clock = clock.add(const Duration(seconds: 10));
        async.elapse(const Duration(seconds: 10));
        ctrl.onBufferSample(
          spanSec: 35,
          position: const Duration(seconds: 10),
          duration: const Duration(minutes: 15),
        );
        expect(cacheHistory, [60]);

        // 满 15s 进入稳态：15 分钟 * 20% = 180s
        clock = clock.add(const Duration(seconds: 5));
        async.elapse(const Duration(seconds: 5));
        expect(cacheHistory, [60, 180]);

        // 常规暂停 10s 后收紧到 60s，恢复播放回到 180s
        ctrl.onPlayingChanged(false);
        clock = clock.add(const Duration(seconds: 9));
        async.elapse(const Duration(seconds: 9));
        expect(cacheHistory, [60, 180]);

        clock = clock.add(const Duration(seconds: 1));
        async.elapse(const Duration(seconds: 1));
        expect(cacheHistory, [60, 180, 60]);

        ctrl.onPlayingChanged(true);
        expect(cacheHistory, [60, 180, 60, 180]);

        ctrl.dispose();
      });
    });

    test('起播/Seek 10s 宽限期内不触发弱网并发；稳态持续卡顿 ≥1.5s 触发且暂停不收紧；3 分钟健康后回落', () {
      fakeAsync((async) {
        final cacheHistory = <int>[];
        final boostHistory = <bool>[];
        var clock = DateTime(2026, 12, 23, 12, 0, 0);

        final ctrl = AdaptiveBufferController(
          applyCacheSecs: (secs) async => cacheHistory.add(secs),
          applyWeakNetworkBoost: (on) async => boostHistory.add(on),
          now: () => clock,
        );

        ctrl.onPlaybackStart(isLive: false);
        ctrl.onPlayingChanged(true);
        ctrl.onDuration(const Duration(minutes: 45));
        expect(boostHistory, [false]);

        // 起播宽限期内卡顿 2s 与低水位不触发弱网并发
        ctrl.onBufferingChanged(true);
        clock = clock.add(const Duration(seconds: 2));
        async.elapse(const Duration(seconds: 2));
        ctrl.onBufferingChanged(false);
        ctrl.onBufferSample(
          spanSec: 5,
          position: const Duration(seconds: 2),
          duration: const Duration(minutes: 45),
        );
        ctrl.onBufferSample(
          spanSec: 5,
          position: const Duration(seconds: 3),
          duration: const Duration(minutes: 45),
        );
        expect(boostHistory, [false]);

        // 超过 10s 宽限期与 15s 起播窗
        clock = clock.add(const Duration(seconds: 14));
        async.elapse(const Duration(seconds: 14));
        expect(cacheHistory, [60, 240]);

        // 稳态持续卡顿 1.5s ⇒ 开启弱网并发
        ctrl.onBufferingChanged(true);
        clock = clock.add(const Duration(milliseconds: 1500));
        async.elapse(const Duration(milliseconds: 1500));
        expect(ctrl.weakNetworkBoostActive, isTrue);
        expect(boostHistory, [false, true]);
        ctrl.onBufferingChanged(false);

        // 弱网模式下暂停 20s 也不收紧缓冲窗，避免打断补缓冲
        ctrl.onPlayingChanged(false);
        clock = clock.add(const Duration(seconds: 20));
        async.elapse(const Duration(seconds: 20));
        expect(cacheHistory, [60, 240]);
        ctrl.onPlayingChanged(true);

        // 连续 180s 零卡顿且前向余量 ≥30s ⇒ 自动回落
        ctrl.onBufferSample(
          spanSec: 40,
          position: const Duration(minutes: 1),
          duration: const Duration(minutes: 45),
        );
        clock = clock.add(const Duration(seconds: 179));
        async.elapse(const Duration(seconds: 179));
        ctrl.onBufferSample(
          spanSec: 42,
          position: const Duration(minutes: 4),
          duration: const Duration(minutes: 45),
        );
        expect(ctrl.weakNetworkBoostActive, isTrue);

        clock = clock.add(const Duration(seconds: 1));
        async.elapse(const Duration(seconds: 1));
        ctrl.onBufferSample(
          spanSec: 45,
          position: const Duration(minutes: 4, seconds: 1),
          duration: const Duration(minutes: 45),
        );
        expect(ctrl.weakNetworkBoostActive, isFalse);
        expect(boostHistory, [false, true, false]);

        ctrl.dispose();
      });
    });

    test('非片尾连续 2 次低水位触发弱网并发，片尾 30s 内不误触，Seek 立即回落并重启保护窗', () {
      fakeAsync((async) {
        final cacheHistory = <int>[];
        final boostHistory = <bool>[];
        var clock = DateTime(2026, 12, 23, 12, 0, 0);

        final ctrl = AdaptiveBufferController(
          applyCacheSecs: (secs) async => cacheHistory.add(secs),
          applyWeakNetworkBoost: (on) async => boostHistory.add(on),
          now: () => clock,
        );

        ctrl.onPlaybackStart(isLive: false);
        ctrl.onPlayingChanged(true);
        ctrl.onDuration(const Duration(minutes: 10));

        clock = clock.add(const Duration(seconds: 16));
        async.elapse(const Duration(seconds: 16));
        expect(cacheHistory, [60, 120]);

        // 片尾 30s 内低水位不误触
        ctrl.onBufferSample(
          spanSec: 8,
          position: const Duration(minutes: 9, seconds: 40),
          duration: const Duration(minutes: 10),
        );
        ctrl.onBufferSample(
          spanSec: 6,
          position: const Duration(minutes: 9, seconds: 42),
          duration: const Duration(minutes: 10),
        );
        expect(ctrl.weakNetworkBoostActive, isFalse);

        // 非片尾连续 2 次 <15s 触发
        ctrl.onBufferSample(
          spanSec: 12,
          position: const Duration(minutes: 2),
          duration: const Duration(minutes: 10),
        );
        expect(ctrl.weakNetworkBoostActive, isFalse);
        ctrl.onBufferSample(
          spanSec: 10,
          position: const Duration(minutes: 2, seconds: 1),
          duration: const Duration(minutes: 10),
        );
        expect(ctrl.weakNetworkBoostActive, isTrue);
        expect(boostHistory, [false, true]);

        // Seek 立即回到 60s 并关闭弱网并发
        ctrl.onSeek();
        expect(ctrl.weakNetworkBoostActive, isFalse);
        expect(cacheHistory.last, 60);
        expect(boostHistory, [false, true, false]);

        ctrl.dispose();
      });
    });

    test('120s 内 2 次短暂卡顿触发弱网并发；直播绝不扩窗也不触发弱网并发', () {
      fakeAsync((async) {
        final cacheHistory = <int>[];
        final boostHistory = <bool>[];
        var clock = DateTime(2026, 12, 23, 12, 0, 0);

        final ctrl = AdaptiveBufferController(
          applyCacheSecs: (secs) async => cacheHistory.add(secs),
          applyWeakNetworkBoost: (on) async => boostHistory.add(on),
          now: () => clock,
        );

        ctrl.onPlaybackStart(isLive: false);
        ctrl.onPlayingChanged(true);
        ctrl.onDuration(const Duration(minutes: 20));
        clock = clock.add(const Duration(seconds: 16));
        async.elapse(const Duration(seconds: 16));

        // 第 1 次短暂卡顿（500ms < 1.5s）不立即触发
        ctrl.onBufferingChanged(true);
        clock = clock.add(const Duration(milliseconds: 500));
        async.elapse(const Duration(milliseconds: 500));
        ctrl.onBufferingChanged(false);
        expect(ctrl.weakNetworkBoostActive, isFalse);

        // 60s 内第 2 次卡顿 ⇒ 立即触发
        clock = clock.add(const Duration(seconds: 30));
        async.elapse(const Duration(seconds: 30));
        ctrl.onBufferingChanged(true);
        expect(ctrl.weakNetworkBoostActive, isTrue);

        // 切到直播：保持 60s 且关闭弱网并发
        ctrl.onPlaybackStart(isLive: true);
        ctrl.onPlayingChanged(true);
        clock = clock.add(const Duration(seconds: 20));
        async.elapse(const Duration(seconds: 20));
        ctrl.onBufferingChanged(true);
        clock = clock.add(const Duration(seconds: 3));
        async.elapse(const Duration(seconds: 3));
        expect(cacheHistory.last, 60);
        expect(ctrl.weakNetworkBoostActive, isFalse);

        ctrl.dispose();
      });
    });
  });
}

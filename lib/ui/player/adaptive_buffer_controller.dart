import 'dart:async';

/// 自适应播放缓冲与弱网按需并发控制器。
///
/// 职责拆分：
/// 1. **缓冲时长（mpv `cache-secs`）**：
///    - 起播 / 切集 / Seek 前 15 秒维持 `60s`，保护首帧、试看换集不白拉流量；
///    - 稳态播放后按片长 20% 钳位到 `120s..240s`（2–4 分钟），直播维持 `60s`；
///    - 常规网络下暂停超过 10 秒收紧到 `60s`（已缓存数据不丢），弱网模式暂停不收紧。
/// 2. **弱网应对（Rust `StreamProxy` 按需并发提速）**：
///    - 起播 / Seek 前 10 秒绝不触发，保护 `<1s` 首字节；
///    - 稳态期出现持续卡顿（≥1.5s）、2 分钟内 2 次卡顿或非片尾连续低水位（<15s）时开启并发提速；
///    - 连续 3 分钟零卡顿且前向余量充裕（≥30s）后自动回落。
class AdaptiveBufferController {
  AdaptiveBufferController({
    required this.applyCacheSecs,
    required this.applyWeakNetworkBoost,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  static const int startupCacheSecs = 60;
  static const int steadyMinCacheSecs = 120;
  static const int steadyMaxCacheSecs = 240;
  static const int pausedCacheSecs = 60;

  static const Duration startupWindow = Duration(seconds: 15);
  static const Duration weakNetGraceWindow = Duration(seconds: 10);
  static const Duration pauseTightenDelay = Duration(seconds: 10);
  static const Duration sustainedBufferingThreshold = Duration(milliseconds: 1500);
  static const Duration bufferingBurstWindow = Duration(seconds: 120);
  static const double lowWaterSpanSec = 15.0;
  static const double healthySpanSec = 30.0;
  static const Duration nearEndMargin = Duration(seconds: 30);
  static const Duration recoveryWindow = Duration(seconds: 180);

  final Future<void> Function(int cacheSecs) applyCacheSecs;
  final Future<void> Function(bool enabled) applyWeakNetworkBoost;
  final DateTime Function() _now;

  bool _disposed = false;
  bool _isLive = false;
  bool _playing = false;
  bool _buffering = false;
  bool _pausedTightened = false;
  bool _weakNetworkBoost = false;
  Duration _duration = Duration.zero;
  DateTime? _phaseStartedAt;
  DateTime? _healthySince;
  int _lowWaterStreak = 0;
  final List<DateTime> _bufferingEvents = <DateTime>[];

  int? _lastAppliedCacheSecs;
  bool? _lastAppliedBoost;

  Timer? _startupTimer;
  Timer? _pauseTimer;
  Timer? _sustainedBufferTimer;

  int? get lastAppliedCacheSecs => _lastAppliedCacheSecs;
  bool get weakNetworkBoostActive => _weakNetworkBoost;

  static int steadyCacheSecsFor(Duration duration, {required bool isLive}) {
    if (isLive || duration <= Duration.zero) return startupCacheSecs;
    final target = (duration.inSeconds * 0.20).round();
    if (target < steadyMinCacheSecs) return steadyMinCacheSecs;
    if (target > steadyMaxCacheSecs) return steadyMaxCacheSecs;
    return target;
  }

  bool get _inStartupWindow {
    final started = _phaseStartedAt;
    if (started == null) return true;
    return _now().difference(started) < startupWindow;
  }

  bool get _inWeakNetGraceWindow {
    final started = _phaseStartedAt;
    if (started == null) return true;
    return _now().difference(started) < weakNetGraceWindow;
  }

  void onPlaybackStart({required bool isLive}) {
    if (_disposed) return;
    _isLive = isLive;
    _duration = Duration.zero;
    _buffering = false;
    _pausedTightened = false;
    _lowWaterStreak = 0;
    _healthySince = null;
    _bufferingEvents.clear();
    _enterStartupPhase();
  }

  void onSeek() {
    if (_disposed) return;
    _pausedTightened = false;
    _lowWaterStreak = 0;
    _healthySince = null;
    _enterStartupPhase();
  }

  void onDuration(Duration duration) {
    if (_disposed) return;
    if (duration <= Duration.zero || duration == _duration) return;
    _duration = duration;
    if (_playing && !_inStartupWindow && !_pausedTightened) {
      _setCacheSecs(steadyCacheSecsFor(_duration, isLive: _isLive));
    }
  }

  void onPlayingChanged(bool playing) {
    if (_disposed) return;
    _playing = playing;
    if (playing) {
      _pauseTimer?.cancel();
      _pauseTimer = null;
      _pausedTightened = false;
      if (_inStartupWindow) {
        _setCacheSecs(startupCacheSecs);
      } else {
        _setCacheSecs(steadyCacheSecsFor(_duration, isLive: _isLive));
      }
    } else {
      _sustainedBufferTimer?.cancel();
      _sustainedBufferTimer = null;
      _healthySince = null;
      _schedulePauseTighten();
    }
  }

  void onBufferingChanged(bool buffering) {
    if (_disposed) return;
    _buffering = buffering;
    if (!buffering) {
      _sustainedBufferTimer?.cancel();
      _sustainedBufferTimer = null;
      return;
    }
    _healthySince = null;
    if (_isLive || !_playing || _inWeakNetGraceWindow) return;

    final now = _now();
    _bufferingEvents.removeWhere((t) => now.difference(t) > bufferingBurstWindow);
    _bufferingEvents.add(now);
    if (_bufferingEvents.length >= 2) {
      _activateWeakNetworkBoost();
      return;
    }

    _sustainedBufferTimer?.cancel();
    _sustainedBufferTimer = Timer(sustainedBufferingThreshold, () {
      _sustainedBufferTimer = null;
      if (_disposed || !_buffering || !_playing || _isLive || _inWeakNetGraceWindow) {
        return;
      }
      _activateWeakNetworkBoost();
    });
  }

  void onBufferSample({
    required double? spanSec,
    required Duration position,
    required Duration duration,
  }) {
    if (_disposed) return;
    if (duration > Duration.zero && duration != _duration) {
      _duration = duration;
    }
    if (_isLive || !_playing) return;

    if (!_inStartupWindow && !_pausedTightened) {
      _setCacheSecs(steadyCacheSecsFor(_duration, isLive: _isLive));
    }
    if (spanSec == null || !spanSec.isFinite || _inWeakNetGraceWindow) return;

    final remaining = _duration > Duration.zero ? _duration - position : null;
    final nearEnd = remaining != null && remaining <= nearEndMargin;

    if (!nearEnd && spanSec < lowWaterSpanSec) {
      _lowWaterStreak++;
      _healthySince = null;
      if (_lowWaterStreak >= 2) {
        _activateWeakNetworkBoost();
      }
      return;
    }

    _lowWaterStreak = 0;
    if (_weakNetworkBoost && !_buffering && spanSec >= healthySpanSec) {
      final now = _now();
      _healthySince ??= now;
      if (now.difference(_healthySince!) >= recoveryWindow) {
        _setWeakNetworkBoost(false);
        _healthySince = null;
      }
    } else {
      _healthySince = null;
    }
  }

  void _enterStartupPhase() {
    _phaseStartedAt = _now();
    _startupTimer?.cancel();
    _pauseTimer?.cancel();
    _pauseTimer = null;
    _sustainedBufferTimer?.cancel();
    _sustainedBufferTimer = null;

    _setCacheSecs(startupCacheSecs);
    _setWeakNetworkBoost(false);

    _startupTimer = Timer(startupWindow, () {
      _startupTimer = null;
      if (_disposed || !_playing || _pausedTightened) return;
      _setCacheSecs(steadyCacheSecsFor(_duration, isLive: _isLive));
    });
  }

  void _schedulePauseTighten() {
    _pauseTimer?.cancel();
    if (_isLive || _weakNetworkBoost) return;
    _pauseTimer = Timer(pauseTightenDelay, () {
      _pauseTimer = null;
      if (_disposed || _playing || _weakNetworkBoost) return;
      _pausedTightened = true;
      _setCacheSecs(pausedCacheSecs);
    });
  }

  void _activateWeakNetworkBoost() {
    _pauseTimer?.cancel();
    _pauseTimer = null;
    _pausedTightened = false;
    _setWeakNetworkBoost(true);
  }

  void _setCacheSecs(int secs) {
    if (_lastAppliedCacheSecs == secs) return;
    _lastAppliedCacheSecs = secs;
    unawaited(applyCacheSecs(secs).catchError((Object _) {}));
  }

  void _setWeakNetworkBoost(bool enabled) {
    _weakNetworkBoost = enabled;
    if (_lastAppliedBoost == enabled) return;
    _lastAppliedBoost = enabled;
    unawaited(applyWeakNetworkBoost(enabled).catchError((Object _) {}));
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _startupTimer?.cancel();
    _startupTimer = null;
    _pauseTimer?.cancel();
    _pauseTimer = null;
    _sustainedBufferTimer?.cancel();
    _sustainedBufferTimer = null;
    if (_lastAppliedBoost != false) {
      _lastAppliedBoost = false;
      _weakNetworkBoost = false;
      unawaited(applyWeakNetworkBoost(false).catchError((Object _) {}));
    }
  }
}

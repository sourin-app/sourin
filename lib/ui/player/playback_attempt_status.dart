/// Local playback UX deadlines, independent of the transport's socket timeout.
/// All times are supplied by the host's monotonic clock; no timers or I/O here.
enum PlaybackAttemptPhase {
  details,
  resolving,
  connecting,
  firstFrame,
  buffering,
  playing,
  ended,
  failed,
  cancelled,
}

extension PlaybackAttemptPhaseText on PlaybackAttemptPhase {
  String get label => switch (this) {
    PlaybackAttemptPhase.details => '正在获取剧集信息…',
    PlaybackAttemptPhase.resolving => '正在解析播放地址…',
    PlaybackAttemptPhase.connecting => '正在连接媒体…',
    PlaybackAttemptPhase.firstFrame => '正在等待首帧…',
    PlaybackAttemptPhase.buffering => '正在缓冲…',
    PlaybackAttemptPhase.playing => '正在播放',
    PlaybackAttemptPhase.ended => '已播放完毕',
    PlaybackAttemptPhase.failed => '本次播放未能完成',
    PlaybackAttemptPhase.cancelled => '已取消本次播放',
  };
}

/// A deadline reports only the observed phase, never guesses HTTP/codec/owner.
class PlaybackAttemptTimeout implements Exception {
  const PlaybackAttemptTimeout(this.phase);
  final PlaybackAttemptPhase phase;
  String get headline => switch (phase) {
    PlaybackAttemptPhase.details => '获取剧集信息超时',
    PlaybackAttemptPhase.resolving => '解析播放地址超时',
    PlaybackAttemptPhase.connecting => '连接媒体长时间没有进展',
    PlaybackAttemptPhase.firstFrame => '等待首帧长时间没有进展',
    _ => '缓冲长时间没有进展',
  };
  @override
  String toString() => '$headline。具体原因尚未确定，请重试本集或更换线路。';
}

class PlaybackAttemptCancelled implements Exception {
  const PlaybackAttemptCancelled();
}

/// One token owns one episode/line attempt, including all late completions.
/// Duplicate status events and oscillating cache ranges are not progress.
class PlaybackAttemptStatus {
  static const pollInterval = Duration(seconds: 1);
  static const metadataIdleLimit = Duration(seconds: 45);
  static const mediaIdleLimit = Duration(seconds: 60);

  int _token = 0;
  int get token => _token;
  PlaybackAttemptPhase phase = PlaybackAttemptPhase.cancelled;
  String contextLabel = '';
  Duration _lastProgress = Duration.zero;
  Duration _bufferHighWater = Duration.zero;
  Duration _position = Duration.zero;
  Duration _firstFrameProgress = Duration.zero;
  Duration? _pausedAt;
  bool _hasFrame = false;
  bool _buffering = false;
  String? _transferHandle;
  int _transferBytes = 0;
  int _nextResumeSeek = 0;
  int? _resumeSeek;
  Duration? _resumeTarget;
  bool _resumeCommandCompleted = false;
  bool _resumeAwaitingBaseline = false;
  Duration _resumeProgress = Duration.zero;
  Duration _resumeOffTargetProgress = Duration.zero;
  bool _resumeOffTargetReleased = false;
  Duration? _resumeConfirmFloor;
  // Cancelling a wait or reaching EOF is not proof that its position played.
  // Keep the persistence guard after terminal cleanup until new playback or
  // an explicit user seek establishes a new position owner.
  bool _resumePositionUnconfirmed = false;
  Duration? _unconfirmedResumePosition;
  bool get resumePositionUnconfirmed => _resumePositionUnconfirmed;
  Duration? get unconfirmedResumePosition => _unconfirmedResumePosition;
  int _nextUserSeek = 0;
  final Set<int> _userSeeksInFlight = <int>{};
  bool _awaitingUserSeekEcho = false;
  PlaybackAttemptTimeout? timeout;

  bool get terminal =>
      phase == PlaybackAttemptPhase.failed ||
      phase == PlaybackAttemptPhase.cancelled;
  bool get waitingForResume => _resumeSeek != null;
  bool get waiting =>
      !terminal &&
      (waitingForResume ||
          (phase != PlaybackAttemptPhase.playing &&
              phase != PlaybackAttemptPhase.ended));
  bool accepts(int token) => token == _token && !terminal;
  bool get hasFrame => _hasFrame;

  // A first-frame deadline ends the UI wait, but the already opened file and
  // its native seek can still finish. A replacement or any other failure
  // retires that seek as usual.
  bool ownsResumeSeek(int token, int? seek) =>
      token == _token && seek != null && seek == _resumeSeek &&
      (accepts(token) || timeout?.phase == PlaybackAttemptPhase.firstFrame);

  bool recoverFirstFrameWait(int token, Duration now) {
    if (token != _token || timeout?.phase != PlaybackAttemptPhase.firstFrame) {
      return false;
    }
    timeout = null;
    phase = PlaybackAttemptPhase.firstFrame;
    _lastProgress = now;
    return true;
  }

  int begin({
    required PlaybackAttemptPhase phase,
    required Duration now,
    required String contextLabel,
  }) {
    _token++;
    this.phase = phase;
    this.contextLabel = contextLabel;
    _lastProgress = now;
    _bufferHighWater = Duration.zero;
    _position = Duration.zero;
    _firstFrameProgress = Duration.zero;
    _pausedAt = null;
    _hasFrame = false;
    _buffering = false;
    _transferHandle = null;
    _transferBytes = 0;
    _clearResumeSeek();
    _confirmResumePosition();
    _userSeeksInFlight.clear();
    _awaitingUserSeekEcho = false;
    timeout = null;
    return _token;
  }

  bool transition(int token, PlaybackAttemptPhase next, Duration now) {
    if (!accepts(token)) return false;
    if (phase == next) return false;
    phase = next;
    if (next == PlaybackAttemptPhase.firstFrame) {
      _bufferHighWater = Duration.zero;
      _position = Duration.zero;
    }
    _lastProgress = now;
    return true;
  }

  bool firstFrame(int token, Duration now) {
    if (!accepts(token) ||
        phase == PlaybackAttemptPhase.details ||
        phase == PlaybackAttemptPhase.resolving ||
        phase == PlaybackAttemptPhase.connecting) {
      return false;
    }
    _hasFrame = true;
    return transition(
      token,
      (_buffering || waitingForResume)
          ? PlaybackAttemptPhase.buffering
          : PlaybackAttemptPhase.playing,
      now,
    );
  }

  bool buffering(int token, bool value, Duration now) {
    if (!accepts(token) ||
        phase == PlaybackAttemptPhase.details ||
        phase == PlaybackAttemptPhase.resolving ||
        phase == PlaybackAttemptPhase.connecting) {
      return false;
    }
    _buffering = value;
    // Only a real frame/position observation establishes playback, not false.
    if (!_hasFrame) return false;
    if (value && phase != PlaybackAttemptPhase.buffering) {
      return transition(token, PlaybackAttemptPhase.buffering, now);
    }
    return false;
  }

  bool observeBuffer(int token, Duration end, Duration now) {
    if (!accepts(token) ||
        phase == PlaybackAttemptPhase.details ||
        phase == PlaybackAttemptPhase.resolving) {
      return false;
    }
    if (end <= _bufferHighWater) return false;
    _bufferHighWater = end;
    _lastProgress = now;
    return true;
  }

  void bindTransfer(int token, String handle) {
    if (!accepts(token) || _transferHandle != null) return;
    _transferHandle = handle;
    _transferBytes = 0;
  }

  bool observeTransfer(int token, String handle, int bytes, Duration observedAt) {
    if (!accepts(token) || handle != _transferHandle || _hasFrame ||
        phase != PlaybackAttemptPhase.firstFrame || _pausedAt != null ||
        bytes <= _transferBytes) {
      return false;
    }
    _transferBytes = bytes;
    if (observedAt <= _lastProgress) return false;
    _lastProgress = observedAt;
    return true;
  }

  bool observePosition(
    int token,
    Duration position,
    Duration now, {
    bool audioOnly = false,
    bool playing = false,
  }) {
    if (!accepts(token)) return false;
    final previous = _position;
    final delta = position - previous;
    _position = position;
    // Native seek echoes may be smaller than the normal tick limit. Their
    // source, not their distance, decides whether they are media progress.
    if (_userSeeksInFlight.isNotEmpty || _awaitingUserSeekEcho) {
      if (_userSeeksInFlight.isEmpty) _awaitingUserSeekEcho = false;
      return false;
    }
    if (waitingForResume) {
      // A seek command and its position echo do not prove that playback has
      // reached the requested location. Establish a post-command baseline,
      // then require a full second of ordinary ticks at/after that location.
      if (!_resumeCommandCompleted || _resumeTarget == null) return false;
      if (_resumeAwaitingBaseline) {
        _resumeAwaitingBaseline = false;
        return false;
      }
      // Native position streams may repeat a sample. It neither confirms
      // progress nor invalidates the forward ticks already observed.
      if (delta == Duration.zero) return false;
      // HLS/TS seek 常落到目标之前的关键帧或分片起点；允许至多 min(10s, target/2) 的前向容差，
      // 同时在已出首帧且无缓冲连续播放满 2s 时先撤除遮罩、保持历史进度未确认。
      final target = _resumeTarget!;
      final halfTarget = Duration(microseconds: target.inMicroseconds ~/ 2);
      final tolerance = halfTarget < const Duration(seconds: 10)
          ? halfTarget
          : const Duration(seconds: 10);
      final floor = target - tolerance;
      final normalForwardTick =
          delta > Duration.zero && delta <= const Duration(seconds: 2);
      if (!normalForwardTick || (!_hasFrame && !audioOnly)) {
        _resumeProgress = Duration.zero;
        _resumeOffTargetProgress = Duration.zero;
        return false;
      }
      if (previous < floor || position < floor) {
        _resumeProgress = Duration.zero;
        if (!playing || !_hasFrame || _buffering) {
          _resumeOffTargetProgress = Duration.zero;
          return false;
        }
        _resumeOffTargetProgress += delta;
        if (_resumeOffTargetProgress < const Duration(seconds: 2)) {
          return false;
        }
        // 关键帧落点早于容差下限时：已出首帧且持续正常播放满 2s 立即撤罩，
        // 但保留 _resumePositionUnconfirmed=true，避免用早期秒数覆写原历史进度。
        _resumeConfirmFloor = _unconfirmedResumePosition ?? target;
        _resumeOffTargetReleased = true;
        _clearResumeSeek();
      } else {
        _resumeOffTargetProgress = Duration.zero;
        _resumeProgress += delta;
        _lastProgress = now;
        if (_resumeProgress < const Duration(seconds: 1)) return false;
        if (!_hasFrame) _hasFrame = true;
        _clearResumeSeek();
        _confirmResumePosition();
      }
    }
    // A seek jump, duplicate event or old timestamp cannot keep a stall alive.
    if (delta <= Duration.zero || delta > const Duration(seconds: 2)) {
      if (delta != Duration.zero) _resumeProgress = Duration.zero;
      return false;
    }
    if (!_hasFrame && !audioOnly) return false;
    if (!_hasFrame) {
      if (phase != PlaybackAttemptPhase.firstFrame) return false;
      _firstFrameProgress += delta;
      if (_firstFrameProgress < const Duration(seconds: 1)) return false;
      _hasFrame =
          true; // Confirmed audio-only playback, not a video frame claim.
    }
    // EOF can end a clamped resume before a full second of confirmation.
    // Replay retires that UI wait, but must actually advance before saving.
    // Off-target overlay release keeps the guard until playback reaches/passes
    // the original target (or an explicit user seek takes ownership).
    if (resumePositionUnconfirmed) {
      if (_resumeOffTargetReleased) {
        final confirmFloor =
            _resumeConfirmFloor ?? _unconfirmedResumePosition ?? Duration.zero;
        if (previous >= confirmFloor && position >= confirmFloor) {
          _resumeProgress += delta;
          if (_resumeProgress >= const Duration(seconds: 1)) {
            _confirmResumePosition();
          }
        } else {
          _resumeProgress = Duration.zero;
        }
      } else {
        _resumeProgress += delta;
        if (_resumeProgress >= const Duration(seconds: 1)) {
          _confirmResumePosition();
        }
      }
    }
    _lastProgress = now;
    return transition(
      token,
      (_buffering || waitingForResume)
          ? PlaybackAttemptPhase.buffering
          : PlaybackAttemptPhase.playing,
      now,
    );
  }

  /// A resume wait belongs to this attempt and this dispatch, not to a frame
  /// at the beginning of the newly opened file. No new transport deadline is
  /// introduced: increasing real data keeps the existing idle budget alive.
  int? beginResumeSeek(int token, Duration now, {Duration? originalTarget}) {
    if (!accepts(token) ||
        phase == PlaybackAttemptPhase.details ||
        phase == PlaybackAttemptPhase.resolving ||
        phase == PlaybackAttemptPhase.connecting) {
      return null;
    }
    _resumeSeek = ++_nextResumeSeek;
    _resumePositionUnconfirmed = true;
    _unconfirmedResumePosition = originalTarget;
    _resumeTarget = null;
    _resumeCommandCompleted = false;
    _resumeAwaitingBaseline = true;
    _resumeProgress = Duration.zero;
    _resumeOffTargetProgress = Duration.zero;
    _resumeOffTargetReleased = false;
    _resumeConfirmFloor = null;
    _lastProgress = now;
    if (_hasFrame) transition(token, PlaybackAttemptPhase.buffering, now);
    return _resumeSeek;
  }

  bool prepareResumeSeek(int token, int? seek, Duration target, Duration now) {
    if (!ownsResumeSeek(token, seek)) return false;
    _resumeTarget = target;
    _resumeCommandCompleted = false;
    _resumeAwaitingBaseline = true;
    _resumeProgress = Duration.zero;
    _resumeOffTargetProgress = Duration.zero;
    _resumeOffTargetReleased = false;
    _resumeConfirmFloor = null;
    // Native seeking can restart buffering from an earlier byte. Compare
    // subsequent samples within this dispatch, not against the old range.
    _bufferHighWater = Duration.zero;
    _lastProgress = now;
    return true;
  }

  bool completeResumeSeek(int token, int? seek) {
    if (!ownsResumeSeek(token, seek)) return false;
    _resumeCommandCompleted = true;
    _resumeAwaitingBaseline = true;
    return true;
  }

  void _clearResumeSeek() {
    _resumeSeek = null;
    _resumeTarget = null;
    _resumeCommandCompleted = false;
    _resumeAwaitingBaseline = false;
    _resumeProgress = Duration.zero;
    _resumeOffTargetProgress = Duration.zero;
  }

  void _confirmResumePosition() {
    _resumePositionUnconfirmed = false;
    _unconfirmedResumePosition = null;
    _resumeOffTargetReleased = false;
    _resumeConfirmFloor = null;
  }

  /// EOF retires the old wait without claiming that its resume target was
  /// confirmed. Replay can resume ordinary observations in the same open.
  bool endPlayback(int token, Duration now) {
    if (!accepts(token) ||
        (phase != PlaybackAttemptPhase.firstFrame &&
            phase != PlaybackAttemptPhase.buffering &&
            phase != PlaybackAttemptPhase.playing)) {
      return false;
    }
    _clearResumeSeek();
    _resumeOffTargetReleased = false;
    _resumeConfirmFloor = null;
    _buffering = false;
    _userSeeksInFlight.clear();
    _awaitingUserSeekEcho = false;
    return transition(token, PlaybackAttemptPhase.ended, now);
  }

  /// Mark before dispatch: a native seek may publish position synchronously.
  int? beginUserSeek(int token) {
    if (!accepts(token)) return null;
    _clearResumeSeek();
    _confirmResumePosition();
    final seek = ++_nextUserSeek;
    _userSeeksInFlight.add(seek);
    _firstFrameProgress = Duration.zero;
    return seek;
  }

  void completeUserSeek(int token, int? seek, {required bool succeeded}) {
    if (!accepts(token) || seek == null || !_userSeeksInFlight.remove(seek)) {
      return;
    }
    // Command completion can precede the position event. Keep one baseline
    // sample after completion; ordinary ticks after it can renew the deadline.
    if (succeeded) _awaitingUserSeekEcho = true;
  }

  void pause(int token, bool paused, Duration now) {
    if (!accepts(token) ||
        (!_hasFrame && phase != PlaybackAttemptPhase.firstFrame)) {
      return;
    }
    if (paused) {
      _pausedAt ??= now;
    } else if (_pausedAt != null) {
      _lastProgress += now - _pausedAt!;
      _pausedAt = null;
    }
  }

  PlaybackAttemptTimeout? check(int token, Duration now) {
    if (!accepts(token) || !waiting || _pausedAt != null) return null;
    final limit =
        phase == PlaybackAttemptPhase.details ||
            phase == PlaybackAttemptPhase.resolving
        ? metadataIdleLimit
        : mediaIdleLimit;
    if (now - _lastProgress < limit) return null;
    timeout = PlaybackAttemptTimeout(phase);
    if (phase != PlaybackAttemptPhase.firstFrame) _clearResumeSeek();
    phase = PlaybackAttemptPhase.failed;
    return timeout;
  }

  void fail(int token) {
    if (accepts(token) || ownsResumeSeek(token, _resumeSeek)) {
      _clearResumeSeek();
      timeout = null;
      phase = PlaybackAttemptPhase.failed;
    }
  }

  void cancel() {
    _token++;
    _clearResumeSeek();
    phase = PlaybackAttemptPhase.cancelled;
    timeout = null;
  }
}

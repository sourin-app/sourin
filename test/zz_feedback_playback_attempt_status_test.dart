import 'package:flutter_test/flutter_test.dart';

import '../lib/ui/player/playback_attempt_status.dart';

void main() {
  const zero = Duration.zero;
  Duration sec(int n) => Duration(seconds: n);
  PlaybackAttemptStatus begin(PlaybackAttemptPhase phase) =>
      PlaybackAttemptStatus()
        ..begin(phase: phase, now: zero, contextLabel: '作品 · 第2集 · 线路甲');

  test('WebDAV fresh bytes renew first frame wait but repeats and rollback expire', () {
    final a = begin(PlaybackAttemptPhase.firstFrame);
    a.bindTransfer(a.token, 'current');
    for (var t = 50; t <= 150; t += 50) {
      expect(a.observeTransfer(a.token, 'current', t * 256, sec(t)), isTrue);
      expect(a.check(a.token, sec(t + 49)), isNull);
    }
    expect(a.observeTransfer(a.token, 'other', 999999, sec(200)), isFalse);
    expect(a.observeTransfer(a.token, 'current', 150 * 256, sec(200)), isFalse);
    expect(a.observeTransfer(a.token, 'current', 1, sec(209)), isFalse);
    expect(a.check(a.token, sec(210))?.phase, PlaybackAttemptPhase.firstFrame);
  });

  test('old, paused and post-frame transfers cannot renew an attempt', () {
    final a = begin(PlaybackAttemptPhase.firstFrame);
    final old = a.token;
    a.bindTransfer(old, 'old');
    a.begin(phase: PlaybackAttemptPhase.firstFrame, now: sec(5), contextLabel: 'new');
    a.bindTransfer(a.token, 'new');
    expect(a.observeTransfer(old, 'old', 1024, sec(50)), isFalse);
    expect(a.observeTransfer(a.token, 'old', 1024, sec(50)), isFalse);
    a.pause(a.token, true, sec(10));
    expect(a.observeTransfer(a.token, 'new', 1024, sec(40)), isFalse);
    a.pause(a.token, false, sec(50));
    expect(a.observeTransfer(a.token, 'new', 2048, sec(9)), isFalse);
    expect(a.check(a.token, sec(105))?.phase, PlaybackAttemptPhase.firstFrame);
    final b = begin(PlaybackAttemptPhase.firstFrame);
    b.bindTransfer(b.token, 'current');
    b.firstFrame(b.token, sec(1));
    b.buffering(b.token, true, sec(2));
    expect(b.observeTransfer(b.token, 'current', 4096, sec(50)), isFalse);
    expect(b.check(b.token, sec(62))?.phase, PlaybackAttemptPhase.buffering);
  });

  for (final phase in [
    PlaybackAttemptPhase.details,
    PlaybackAttemptPhase.resolving,
  ]) {
    test('$phase has a bounded metadata wait, not the 5s socket timeout', () {
      final a = begin(phase);
      expect(a.check(a.token, sec(5)), isNull);
      expect(a.check(a.token, sec(44)), isNull);
      final failure = a.check(a.token, sec(45));
      expect(failure?.phase, phase);
      expect(a.phase, PlaybackAttemptPhase.failed);
      expect(a.check(a.token, sec(90)), isNull);
    });
  }

  for (final phase in [
    PlaybackAttemptPhase.connecting,
    PlaybackAttemptPhase.firstFrame,
  ]) {
    test('$phase fails once after 60 seconds without progress', () {
      final a = begin(phase);
      expect(a.check(a.token, sec(59)), isNull);
      expect(a.check(a.token, sec(60))?.phase, phase);
      expect(a.accepts(a.token), isFalse);
    });
  }

  test('actual increasing buffered data keeps a slow first frame alive', () {
    final a = begin(PlaybackAttemptPhase.firstFrame);
    for (var time = 50; time <= 500; time += 50) {
      expect(a.observeBuffer(a.token, sec(time ~/ 10), sec(time)), isTrue);
      expect(a.check(a.token, sec(time + 49)), isNull);
    }
    expect(a.check(a.token, sec(560))?.phase, PlaybackAttemptPhase.firstFrame);
  });

  test(
    'same samples, cache oscillation and buffering events do not feed watchdog',
    () {
      final a = begin(PlaybackAttemptPhase.firstFrame);
      final token = a.token;
      a.observeBuffer(token, sec(3), sec(1));
      for (var time = 2; time <= 60; time++) {
        a.buffering(token, time.isEven, sec(time));
        a.observeBuffer(token, sec(time.isEven ? 2 : 3), sec(time));
      }
      expect(a.check(token, sec(61))?.phase, PlaybackAttemptPhase.firstFrame);
    },
  );

  test('frame establishes playing; false buffering alone does not', () {
    final a = begin(PlaybackAttemptPhase.firstFrame);
    a.buffering(a.token, false, sec(1));
    expect(a.phase, PlaybackAttemptPhase.firstFrame);
    a.firstFrame(a.token, sec(2));
    expect(a.phase, PlaybackAttemptPhase.playing);
    expect(a.check(a.token, sec(500)), isNull);
  });

  test(
    'frame transition result distinguishes rejection from repeated frame',
    () {
      final a = begin(PlaybackAttemptPhase.connecting);
      final token = a.token;
      expect(a.firstFrame(token, sec(1)), isFalse);
      expect(a.hasFrame, isFalse);
      expect(a.phase, PlaybackAttemptPhase.connecting);
      a.transition(token, PlaybackAttemptPhase.firstFrame, sec(2));
      expect(a.firstFrame(token, sec(3)), isTrue);
      expect(a.firstFrame(token, sec(4)), isFalse);
      expect(a.hasFrame, isTrue);
      expect(a.phase, PlaybackAttemptPhase.playing);
    },
  );

  test('buffer stall starts a fresh bounded wait after healthy playback', () {
    final a = begin(PlaybackAttemptPhase.firstFrame);
    final token = a.token;
    a.firstFrame(token, sec(2));
    a.buffering(token, true, sec(500));
    expect(a.check(token, sec(559)), isNull);
    expect(a.check(token, sec(560))?.phase, PlaybackAttemptPhase.buffering);
  });

  test('slow buffering with data progress is not failed by wall time', () {
    final a = begin(PlaybackAttemptPhase.firstFrame);
    a.firstFrame(a.token, sec(1));
    a.buffering(a.token, true, sec(2));
    for (var time = 50; time < 400; time += 50) {
      a.observeBuffer(a.token, sec(time), sec(time));
      expect(a.check(a.token, sec(time + 49)), isNull);
    }
    expect(a.phase, PlaybackAttemptPhase.buffering);
  });

  test(
    'paused buffering is suspended, then resumed with remaining idle budget',
    () {
      final a = begin(PlaybackAttemptPhase.firstFrame);
      final token = a.token;
      a.firstFrame(token, sec(1));
      a.buffering(token, true, sec(2));
      a.pause(token, true, sec(20));
      expect(a.check(token, sec(1000)), isNull);
      a.pause(token, false, sec(1000));
      expect(a.check(token, sec(1041)), isNull);
      expect(a.check(token, sec(1042))?.phase, PlaybackAttemptPhase.buffering);
    },
  );

  test('playback progress releases buffering; seek jumps alone cannot', () {
    final a = begin(PlaybackAttemptPhase.firstFrame);
    a.firstFrame(a.token, sec(1));
    a.buffering(a.token, true, sec(2));
    a.buffering(a.token, false, sec(3));
    a.observePosition(a.token, sec(500), sec(40));
    expect(a.phase, PlaybackAttemptPhase.buffering);
    expect(a.check(a.token, sec(62))?.phase, PlaybackAttemptPhase.buffering);
  });

  test('audio-only requires actual continuous position progress', () {
    final a = begin(PlaybackAttemptPhase.firstFrame);
    a.observePosition(a.token, sec(100), sec(1), audioOnly: true);
    expect(a.phase, PlaybackAttemptPhase.firstFrame);
    a.observePosition(
      a.token,
      const Duration(milliseconds: 100500),
      sec(2),
      audioOnly: true,
    );
    expect(a.phase, PlaybackAttemptPhase.firstFrame);
    a.observePosition(a.token, sec(101), sec(3), audioOnly: true);
    expect(a.phase, PlaybackAttemptPhase.playing);
  });

  test('audio advancing on a video track is not evidence of a video frame', () {
    final a = begin(PlaybackAttemptPhase.firstFrame);
    for (var n = 1; n <= 60; n++) {
      a.observePosition(a.token, sec(n), sec(n));
    }
    expect(a.check(a.token, sec(60))?.phase, PlaybackAttemptPhase.firstFrame);
  });

  test(
    'new episode/line rejects every kind of late old observation and timeout',
    () {
      final a = begin(PlaybackAttemptPhase.firstFrame);
      final old = a.token;
      final fresh = a.begin(
        phase: PlaybackAttemptPhase.resolving,
        now: sec(30),
        contextLabel: '另一集 · 线路乙',
      );
      expect(a.firstFrame(old, sec(31)), isFalse);
      expect(a.transition(old, PlaybackAttemptPhase.playing, sec(31)), isFalse);
      expect(a.observeBuffer(old, sec(600), sec(31)), isFalse);
      a.observePosition(old, sec(1), sec(31), audioOnly: true);
      a.fail(old);
      expect(a.check(old, sec(100)), isNull);
      expect(a.phase, PlaybackAttemptPhase.resolving);
      expect(a.token, fresh);
      expect(a.contextLabel, '另一集 · 线路乙');
      expect(a.check(fresh, sec(75))?.phase, PlaybackAttemptPhase.resolving);
    },
  );

  test(
    'failure and cancellation are terminal until an explicit new attempt',
    () {
      final a = begin(PlaybackAttemptPhase.connecting);
      final old = a.token;
      a.fail(old);
      expect(a.firstFrame(old, sec(1)), isFalse);
      expect(a.check(old, sec(500)), isNull);
      a.cancel();
      expect(a.accepts(old), isFalse);
      expect(a.phase, PlaybackAttemptPhase.cancelled);
      final retry = a.begin(
        phase: PlaybackAttemptPhase.connecting,
        now: sec(500),
        contextLabel: '重试',
      );
      expect(a.accepts(retry), isTrue);
      expect(a.timeout, isNull);
    },
  );

  test('zero buffer readings never renew the deadline', () {
    final a = begin(PlaybackAttemptPhase.firstFrame);
    expect(a.observeBuffer(a.token, zero, sec(20)), isFalse);
    expect(a.observeBuffer(a.token, zero, sec(40)), isFalse);
    expect(a.check(a.token, sec(60))?.phase, PlaybackAttemptPhase.firstFrame);
  });

  test('a phase deadline does not blame HTTP, source, permission or codec', () {
    final failure = const PlaybackAttemptTimeout(
      PlaybackAttemptPhase.firstFrame,
    );
    expect(failure.headline, contains('首帧'));
    expect(failure.toString(), contains('原因尚未确定'));
    expect(failure.toString(), isNot(contains('403')));
    expect(failure.toString(), isNot(contains('解码失败')));
  });

  test('resume waits through first frame, false buffering and seek echoes', () {
    final a = begin(PlaybackAttemptPhase.firstFrame);
    final token = a.token;
    final seek = a.beginResumeSeek(token, sec(1));
    expect(seek, isNotNull);
    a.firstFrame(token, sec(2));
    a.buffering(token, false, sec(3));
    expect(a.phase, PlaybackAttemptPhase.buffering);
    expect(a.waitingForResume, isTrue);
    a.prepareResumeSeek(token, seek, sec(34), sec(4));
    a.observePosition(token, sec(34), sec(5));
    a.completeResumeSeek(token, seek);
    a.observePosition(token, sec(34), sec(6));
    a.firstFrame(token, sec(7));
    a.observePosition(token, sec(34), sec(8));
    expect(a.waitingForResume, isTrue);
    expect(a.check(token, sec(63)), isNull);
    expect(a.check(token, sec(64))?.phase, PlaybackAttemptPhase.buffering);
  });

  test('resume releases after ordinary progress beyond the target', () {
    final a = begin(PlaybackAttemptPhase.firstFrame);
    final token = a.token;
    a.firstFrame(token, sec(1));
    final seek = a.beginResumeSeek(token, sec(2));
    expect(a.phase, PlaybackAttemptPhase.buffering);
    a.prepareResumeSeek(token, seek, sec(34), sec(3));
    a.completeResumeSeek(token, seek);
    a.observePosition(token, sec(34), sec(4));
    a.observePosition(token, const Duration(milliseconds: 34500), sec(5));
    expect(a.waitingForResume, isTrue);
    a.observePosition(token, sec(35), sec(6));
    expect(a.waitingForResume, isFalse);
    expect(a.phase, PlaybackAttemptPhase.playing);
    expect(a.resumePositionUnconfirmed, isFalse);
  });

  test(
    'duplicate position samples preserve resume progress without renewing idle',
    () {
      final a = begin(PlaybackAttemptPhase.firstFrame);
      final token = a.token;
      a.firstFrame(token, sec(1));
      final seek = a.beginResumeSeek(token, sec(2));
      a.prepareResumeSeek(token, seek, sec(34), sec(3));
      expect(a.completeResumeSeek(token, seek), isTrue);
      a.observePosition(token, sec(34), sec(4));
      a.observePosition(token, const Duration(milliseconds: 34500), sec(5));
      a.observePosition(token, const Duration(milliseconds: 34500), sec(6));
      expect(a.waitingForResume, isTrue);
      a.observePosition(token, sec(35), sec(7));
      expect(a.waitingForResume, isFalse);
      expect(a.phase, PlaybackAttemptPhase.playing);

      final next = a.beginResumeSeek(token, sec(8));
      a.prepareResumeSeek(token, next, sec(50), sec(9));
      a.completeResumeSeek(token, next);
      a.observePosition(token, sec(50), sec(10));
      a.observePosition(token, sec(50), sec(68));
      expect(a.check(token, sec(69))?.phase, PlaybackAttemptPhase.buffering);
      expect(a.waitingForResume, isFalse);
      expect(a.completeResumeSeek(token, next), isFalse);
    },
  );

  test('slow data before the resume target renews only the idle budget', () {
    final a = begin(PlaybackAttemptPhase.firstFrame);
    final token = a.token;
    a.firstFrame(token, sec(1));
    final seek = a.beginResumeSeek(token, sec(2));
    a.prepareResumeSeek(token, seek, sec(600), sec(3));
    a.completeResumeSeek(token, seek);
    a.observePosition(token, sec(600), sec(4));
    for (var time = 50; time <= 500; time += 50) {
      expect(a.observeBuffer(token, sec(time ~/ 10), sec(time)), isTrue);
      expect(a.check(token, sec(time + 49)), isNull);
      expect(a.waitingForResume, isTrue);
    }
    expect(a.check(token, sec(560))?.phase, PlaybackAttemptPhase.buffering);
  });

  test('EOF retires resume wait; replay still detects a later real stall', () {
    final a = begin(PlaybackAttemptPhase.firstFrame);
    final token = a.token;
    a.firstFrame(token, sec(1));
    final resume = a.beginResumeSeek(token, sec(2));
    a.prepareResumeSeek(token, resume, sec(599), sec(3));
    a.completeResumeSeek(token, resume);
    a.observePosition(token, sec(599), sec(4));
    expect(a.waitingForResume, isTrue);
    expect(a.endPlayback(token, sec(5)), isTrue);
    expect(a.phase, PlaybackAttemptPhase.ended);
    expect(a.waiting, isFalse);
    expect(a.waitingForResume, isFalse);
    expect(a.completeResumeSeek(token, resume), isFalse);
    expect(a.resumePositionUnconfirmed, isTrue);
    expect(a.check(token, sec(500)), isNull);

    a.observePosition(token, zero, sec(501));
    a.observePosition(token, sec(1), sec(502));
    expect(a.phase, PlaybackAttemptPhase.playing);
    expect(a.resumePositionUnconfirmed, isFalse);
    a.buffering(token, true, sec(503));
    expect(a.check(token, sec(562)), isNull);
    expect(a.check(token, sec(563))?.phase, PlaybackAttemptPhase.buffering);
  });

  test('EOF cannot finish metadata, a failed attempt, or a newer token', () {
    final a = begin(PlaybackAttemptPhase.resolving);
    final old = a.token;
    expect(a.endPlayback(old, sec(1)), isFalse);
    expect(a.phase, PlaybackAttemptPhase.resolving);
    final current = a.begin(phase: PlaybackAttemptPhase.firstFrame,
        now: sec(2), contextLabel: '下一集');
    expect(a.endPlayback(old, sec(3)), isFalse);
    expect(a.phase, PlaybackAttemptPhase.firstFrame);
    a.fail(current);
    expect(a.endPlayback(current, sec(4)), isFalse);
    expect(a.phase, PlaybackAttemptPhase.failed);
  });

  test('user seek retires the old resume and its late completion', () {
    final a = begin(PlaybackAttemptPhase.firstFrame);
    final token = a.token;
    a.firstFrame(token, sec(1));
    final resume = a.beginResumeSeek(token, sec(2));
    a.prepareResumeSeek(token, resume, sec(42), sec(3));
    final user = a.beginUserSeek(token);
    expect(a.waitingForResume, isFalse);
    expect(a.resumePositionUnconfirmed, isFalse);
    a.completeResumeSeek(token, resume);
    expect(a.waitingForResume, isFalse);
    a.observePosition(token, sec(15), sec(4));
    a.completeUserSeek(token, user, succeeded: true);
    a.observePosition(token, sec(15), sec(5));
    expect(a.phase, PlaybackAttemptPhase.buffering);
    a.observePosition(token, sec(16), sec(6));
    expect(a.phase, PlaybackAttemptPhase.playing);
  });

  test('new resume and attempt reject earlier dispatch completions', () {
    final a = begin(PlaybackAttemptPhase.firstFrame);
    final token = a.token;
    a.firstFrame(token, sec(1));
    final old = a.beginResumeSeek(token, sec(2));
    a.prepareResumeSeek(token, old, sec(42), sec(3));
    final fresh = a.beginResumeSeek(token, sec(4));
    a.prepareResumeSeek(token, fresh, sec(60), sec(5));
    a.completeResumeSeek(token, old);
    a.observePosition(token, sec(60), sec(6));
    a.observePosition(token, sec(61), sec(7));
    a.observePosition(token, sec(62), sec(8));
    expect(a.waitingForResume, isTrue);
    final newToken = a.begin(
      phase: PlaybackAttemptPhase.resolving,
      now: sec(9),
      contextLabel: '另一集',
    );
    a.completeResumeSeek(token, fresh);
    expect(a.waitingForResume, isFalse);
    expect(a.token, newToken);
    expect(a.phase, PlaybackAttemptPhase.resolving);
    expect(a.resumePositionUnconfirmed, isFalse);
  });

  test(
    'resume does not use playback before its target as arrival evidence',
    () {
      final a = begin(PlaybackAttemptPhase.firstFrame);
      final token = a.token;
      a.firstFrame(token, sec(1));
      final seek = a.beginResumeSeek(token, sec(2));
      a.prepareResumeSeek(token, seek, sec(42), sec(3));
      a.completeResumeSeek(token, seek);
      for (var n = 0; n < 10; n++) {
        a.observePosition(token, sec(n), sec(n + 4));
      }
      expect(a.waitingForResume, isTrue);
      expect(a.check(token, sec(63))?.phase, PlaybackAttemptPhase.buffering);
    },
  );
}

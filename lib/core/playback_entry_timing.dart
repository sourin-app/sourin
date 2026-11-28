import 'dart:async';
import 'dart:convert';
import 'dart:ui' show FramePhase;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// Read-only, opt-in entry timings. No source names, URLs or account data.
/// Batches output outside frame callbacks and stops after a bounded session.
class PlaybackEntryTiming {
  PlaybackEntryTiming({required this.write, this.maxFrames = 60000});

  static PlaybackEntryTiming? active;
  final void Function(String) write;
  final int maxFrames;
  final List<Map<String, Object?>> _events = [];
  final List<FrameTiming> _frames = [];
  Timer? _timer;
  int _frameCount = 0;
  int _entryCount = 0;
  int _flushCount = 0;
  bool _started = false;

  static bool allowed(
    Map<String, String> environment, {
    required bool windows,
  }) =>
      windows &&
      environment['SOURIN_ENTRY_TIMING'] == '1' &&
      RegExp(r'^sourin-feedback17-smoke-[A-Za-z0-9_-]+$')
          .hasMatch(environment['SOURIN_KEYRING_SERVICE'] ?? '');

  void start() {
    if (_started) return;
    _started = true;
    SchedulerBinding.instance.addTimingsCallback(recordFrames);
    _timer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (++_flushCount >= 600) {
        stop();
      } else {
        flush();
      }
    });
  }

  EntryTimingAttempt? begin() {
    if (!_started || _entryCount >= 100) return null;
    final attempt = EntryTimingAttempt._(this, ++_entryCount);
    attempt.mark('entry');
    return attempt;
  }

  void recordFrames(List<FrameTiming> timings) {
    if (!_started) return;
    for (final timing in timings) {
      if (_frameCount >= maxFrames) {
        scheduleMicrotask(stop);
        return;
      }
      _frameCount++;
      _frames.add(timing);
    }
  }

  void flush() {
    if (_events.isEmpty && _frames.isEmpty) return;
    final events = List<Map<String, Object?>>.of(_events);
    final frames = List<FrameTiming>.of(_frames);
    _events.clear();
    _frames.clear();
    try {
      write(
        jsonEncode({
          'schema': 1,
          'events': events,
          'frames': [
            for (final frame in frames)
              [
                frame.timestampInMicroseconds(FramePhase.rasterFinishWallTime),
                frame.buildDuration.inMicroseconds,
                frame.rasterDuration.inMicroseconds,
                frame.totalSpan.inMicroseconds,
              ],
          ],
        }),
      );
    } catch (_) {
      // Diagnostic output never changes playback or input behavior.
    }
  }

  void stop() {
    if (!_started) return;
    _started = false;
    SchedulerBinding.instance.removeTimingsCallback(recordFrames);
    _timer?.cancel();
    _timer = null;
    flush();
  }
}

class EntryTimingAttempt {
  EntryTimingAttempt._(this.owner, this.id);
  final PlaybackEntryTiming owner;
  final int id;
  final Stopwatch _watch = Stopwatch()..start();
  final Set<String> _recorded = {};

  void mark(String stage) {
    if (!owner._started || _recorded.length >= 20 || !_recorded.add(stage)) {
      return;
    }
    owner._events.add({
      'entry': id,
      'stage': stage,
      'elapsedUs': _watch.elapsedMicroseconds,
      'wallUs': DateTime.now().microsecondsSinceEpoch,
    });
  }

  /// Observes the existing route; never schedules additional rendering.
  void observeRoute(ModalRoute<dynamic> route) {
    void status(AnimationStatus value) {
      if (value == AnimationStatus.completed) {
        mark('routeInteractive');
        route.animation?.removeStatusListener(status);
      }
    }

    final animation = route.animation;
    if (animation?.status == AnimationStatus.completed) {
      mark('routeInteractive');
    } else {
      animation?.addStatusListener(status);
      route.completed.whenComplete(
        () => animation?.removeStatusListener(status),
      );
    }
    route.popped.whenComplete(() => mark('routeClosed'));
  }

  Widget observeFrame(String stage, Widget child) => _EntryFrame(
    key: ValueKey(stage),
    attempt: this,
    stage: stage,
    child: child,
  );
}

class _EntryFrame extends StatefulWidget {
  const _EntryFrame({
    super.key,
    required this.attempt,
    required this.stage,
    required this.child,
  });
  final EntryTimingAttempt attempt;
  final String stage;
  final Widget child;

  @override
  State<_EntryFrame> createState() => _EntryFrameState();
}

class _EntryFrameState extends State<_EntryFrame> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.attempt.mark(widget.stage);
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

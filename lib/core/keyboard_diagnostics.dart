import 'dart:ui' show FrameTiming;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Opt-in, bounded diagnostics for native Windows keyboard acceptance.
/// Never changes focus or records characters, labels, values, or other keys.
class KeyboardDiagnostics {
  KeyboardDiagnostics({required this.write});

  final void Function(String) write;
  bool _installed = false;
  int _lines = 0;
  int _rasterFrames = 0;
  int _lastBuildUs = -1;
  int _lastRasterUs = -1;
  int _lastTotalUs = -1;
  int _maxBuildUs = 0;
  int _maxRasterUs = 0;
  final Stopwatch _clock = Stopwatch();
  int? _lastRasterMs;

  void start() {
    if (_installed) return;
    _installed = true;
    _clock.start();
    WidgetsBinding.instance.addTimingsCallback(_timings);
    HardwareKeyboard.instance.addHandler(_hardware);
    FocusManager.instance.addEarlyKeyEventHandler(_early);
    FocusManager.instance.addLateKeyEventHandler(_late);
    FocusManager.instance.addListener(_focusChanged);
    _record('started');
  }

  void stop() {
    if (!_installed) return;
    _installed = false;
    WidgetsBinding.instance.removeTimingsCallback(_timings);
    _clock.stop();
    HardwareKeyboard.instance.removeHandler(_hardware);
    FocusManager.instance.removeEarlyKeyEventHandler(_early);
    FocusManager.instance.removeLateKeyEventHandler(_late);
    FocusManager.instance.removeListener(_focusChanged);
  }

  String? _control(KeyEvent event) => switch (event.logicalKey) {
    LogicalKeyboardKey.escape => 'escape',
    LogicalKeyboardKey.tab => 'tab',
    LogicalKeyboardKey.enter => 'enter',
    LogicalKeyboardKey.shiftLeft => 'shift',
    LogicalKeyboardKey.shiftRight => 'shift',
    _ => null,
  };

  void _event(String stage, KeyEvent event) {
    final control = _control(event);
    if (control == null) return;
    final kind = event is KeyDownEvent
        ? 'down'
        : event is KeyUpEvent
        ? 'up'
        : 'repeat';
    _record('$stage $control $kind synthetic=${event.synthesized}');
  }

  bool _hardware(KeyEvent event) {
    _event('hardware', event);
    return false;
  }

  KeyEventResult _early(KeyEvent event) {
    _event('focus-early', event);
    return KeyEventResult.ignored;
  }

  KeyEventResult _late(KeyEvent event) {
    _event('focus-late', event);
    return KeyEventResult.ignored;
  }

  void _focusChanged() => _record('focus-changed');

  void _timings(List<FrameTiming> timings) {
    _rasterFrames += timings.length;
    _lastRasterMs = _clock.elapsedMilliseconds;
    for (final timing in timings) {
      _lastBuildUs = timing.buildDuration.inMicroseconds;
      _lastRasterUs = timing.rasterDuration.inMicroseconds;
      _lastTotalUs = timing.totalSpan.inMicroseconds;
      if (_lastBuildUs > _maxBuildUs) _maxBuildUs = _lastBuildUs;
      if (_lastRasterUs > _maxRasterUs) _maxRasterUs = _lastRasterUs;
    }
  }

  String _frameState() {
    final binding = WidgetsBinding.instance;
    final age = _lastRasterMs == null
        ? -1
        : _clock.elapsedMilliseconds - _lastRasterMs!;
    return 'framesEnabled=${binding.framesEnabled}'
        ' scheduled=${binding.hasScheduledFrame}'
        ' phase=${binding.schedulerPhase.name}'
        ' lifecycle=${binding.lifecycleState?.name}'
        ' transientCallbacks=${binding.transientCallbackCount}'
        ' rasterFrames=$_rasterFrames rasterAgeMs=$age'
        ' lastBuildUs=$_lastBuildUs lastRasterUs=$_lastRasterUs'
        ' lastTotalUs=$_lastTotalUs maxBuildUs=$_maxBuildUs'
        ' maxRasterUs=$_maxRasterUs';
  }

  void _record(String event) {
    if (_lines++ >= 400) return;
    final primary = FocusManager.instance.primaryFocus;
    String describe(FocusNode node) =>
        '${identityHashCode(node)}:${node is FocusScopeNode ? 'scope' : 'node'}'
        ':request=${node.canRequestFocus}:skip=${node.skipTraversal}'
        ':handler=${node.onKeyEvent != null}';
    final chain = primary == null
        ? 'none'
        : [primary, ...primary.ancestors].map(describe).join('>');
    final widgets = <String>[];
    primary?.context?.visitAncestorElements((element) {
      widgets.add(element.widget.runtimeType.toString());
      return widgets.length < 32;
    });
    try {
      write('$event ${_frameState()} chain=$chain widgets=${widgets.join('>')}');
    } catch (_) {
      // A diagnostic sink must never affect input dispatch.
    }
  }
}

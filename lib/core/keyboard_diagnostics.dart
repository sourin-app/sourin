import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Opt-in, bounded diagnostics for native Windows keyboard acceptance.
/// Never changes focus or records characters, labels, values, or other keys.
class KeyboardDiagnostics {
  KeyboardDiagnostics({required this.write});

  final void Function(String) write;
  bool _installed = false;
  int _lines = 0;

  void start() {
    if (_installed) return;
    _installed = true;
    HardwareKeyboard.instance.addHandler(_hardware);
    FocusManager.instance.addEarlyKeyEventHandler(_early);
    FocusManager.instance.addLateKeyEventHandler(_late);
    FocusManager.instance.addListener(_focusChanged);
    _record('started');
  }

  void stop() {
    if (!_installed) return;
    _installed = false;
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
      write('$event chain=$chain widgets=${widgets.join('>')}');
    } catch (_) {
      // A diagnostic sink must never affect input dispatch.
    }
  }
}

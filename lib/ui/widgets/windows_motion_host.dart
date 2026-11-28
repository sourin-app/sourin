import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

const _channel = MethodChannel('sourin/windows_motion');

/// Read before the first app frame; an unavailable preference must not stop
/// startup or erase accessibility information already supplied by the engine.
Future<bool?> readWindowsReduceMotion() async {
  if (!Platform.isWindows) return null;
  try {
    return await _channel
        .invokeMethod<bool>('getReduceMotion')
        .timeout(const Duration(seconds: 1));
  } on MissingPluginException {
    return null;
  } on PlatformException {
    return null;
  } on TimeoutException {
    return null;
  }
}

/// The current Windows engine supplies high contrast but not animation
/// preferences. Keep the platform fallback above the app's Navigator so pages,
/// overlays and existing MotionPrefs consumers share the same preference.
class WindowsMotionHost extends StatefulWidget {
  const WindowsMotionHost({
    super.key,
    required this.child,
    this.initiallyReduced = false,
  });

  final Widget child;
  final bool initiallyReduced;

  @override
  State<WindowsMotionHost> createState() => _WindowsMotionHostState();
}

class _WindowsMotionHostState extends State<WindowsMotionHost> {
  late bool _reduced = widget.initiallyReduced;
  int _revision = 0;

  @override
  void initState() {
    super.initState();
    if (!Platform.isWindows) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'changed' && call.arguments is bool && mounted) {
        _revision++;
        _update(call.arguments as bool);
      }
    });
    // Recheck after subscribing, including changes during application startup.
    unawaited(_readInitial());
  }

  Future<void> _readInitial() async {
    final revision = _revision;
    final reduced = await readWindowsReduceMotion();
    if (mounted && revision == _revision && reduced != null) {
      _update(reduced);
    }
  }

  void _update(bool reduced) {
    if (_reduced != reduced) setState(() => _reduced = reduced);
  }

  @override
  void dispose() {
    if (Platform.isWindows) _channel.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.maybeOf(context);
    if (media == null) return widget.child;
    return MediaQuery(
      data: media.copyWith(
        disableAnimations: media.disableAnimations || _reduced,
      ),
      child: widget.child,
    );
  }
}

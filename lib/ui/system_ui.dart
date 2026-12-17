import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

SystemUiOverlayStyle systemUiOverlayStyleFor(
  Brightness brightness, {
  Brightness? navigationBrightness,
}) {
  const transparent = Color(0x00000000);
  return SystemUiOverlayStyle(
    statusBarColor: transparent,
    statusBarIconBrightness: brightness == Brightness.light
        ? Brightness.dark
        : Brightness.light,
    statusBarBrightness: brightness,
    systemNavigationBarColor: transparent,
    systemNavigationBarDividerColor: transparent,
    systemNavigationBarIconBrightness:
        (navigationBrightness ?? brightness) == Brightness.light
            ? Brightness.dark
            : Brightness.light,
    systemNavigationBarContrastEnforced: false,
    systemStatusBarContrastEnforced: false,
  );
}

class SystemBarRegion extends StatelessWidget {
  const SystemBarRegion({
    super.key,
    required this.brightness,
    this.navigationBrightness,
    required this.child,
  });

  final Brightness brightness;
  final Brightness? navigationBrightness;
  final Widget child;

  @override
  Widget build(BuildContext context) => AnnotatedRegion<SystemUiOverlayStyle>(
    value: systemUiOverlayStyleFor(
      brightness,
      navigationBrightness: navigationBrightness,
    ),
    child: child,
  );
}

class SystemUiHost extends StatefulWidget {
  const SystemUiHost({super.key, required this.brightness, required this.child});

  final Brightness brightness;
  final Widget child;

  @override
  State<SystemUiHost> createState() => _SystemUiHostState();
}

class _SystemUiHostState extends State<SystemUiHost> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      SystemChrome.restoreSystemUIOverlays();
      WidgetsBinding.instance.scheduleFrame();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SystemBarRegion(
    brightness: widget.brightness,
    child: widget.child,
  );
}

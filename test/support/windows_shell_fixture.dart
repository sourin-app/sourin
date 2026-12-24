import 'dart:io' show Platform;

import 'package:flutter_test/flutter_test.dart';

/// TargetPlatformVariant changes Flutter's target, not the dart:io check
/// used by the shell's playback route and native motion subscription.
void useWindowsShellPlatform() {
  final original = Platform.isWindows;
  Platform.isWindows = true;
  addTearDown(() => Platform.isWindows = original);
}

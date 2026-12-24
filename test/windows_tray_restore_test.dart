import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/app_tray.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const restore = MethodChannel('sourin/window_restore');
  const window = MethodChannel('window_manager');
  const tray = MethodChannel('tray_manager');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final events = <String>[];
  Completer<void>? showing;
  var failShow = false;

  setUp(() {
    events.clear();
    showing = null;
    failShow = false;
    messenger.setMockMethodCallHandler(restore, (call) async {
      events.add(call.method);
      if (call.method == 'show') {
        if (failShow) throw PlatformException(code: 'window_not_visible');
        await showing?.future;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(window, (call) async {
      events.add(
        call.method == 'setSkipTaskbar'
            ? 'taskbar:${(call.arguments as Map)['isSkipTaskbar']}'
            : call.method,
      );
      return null;
    });
    messenger.setMockMethodCallHandler(tray, (_) async => null);
  });
  tearDown(() async {
    await AppTray.instance.dispose();
    for (final channel in [restore, window, tray]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  test(
    'restore waits for visible window, then restores taskbar and focus',
    () async {
      showing = Completer<void>();
      final first = AppTray.instance.restoreWindow();
      final repeated = AppTray.instance.restoreWindow();
      await Future<void>.delayed(Duration.zero);
      expect(events, ['show']);
      showing!.complete();
      await Future.wait([first, repeated]);
      expect(events, ['show', 'taskbar:false', 'focus']);
    },
  );

  test('failed visibility leaves taskbar alone and can be retried', () async {
    failShow = true;
    await AppTray.instance.restoreWindow();
    expect(events, ['show']);
    failShow = false;
    await AppTray.instance.restoreWindow();
    expect(events, ['show', 'show', 'taskbar:false', 'focus']);
  });

  test(
    'second launch uses the same restore path and unregisters on dispose',
    () async {
      await AppTray.instance.start();
      expect(events, contains('ready'));
      events.clear();
      Future<void> sendRestore() async {
        final completed = Completer<void>();
        messenger.handlePlatformMessage(
          restore.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('restore'),
          ),
          (_) => completed.complete(),
        );
        await completed.future;
      }

      await sendRestore();
      expect(events, ['show', 'taskbar:false', 'focus']);
      await AppTray.instance.dispose();
      events.clear();
      await sendRestore();
      expect(events, isEmpty);
    },
  );
}

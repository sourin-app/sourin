@Tags(['native-media'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/app_player.dart';

// The test DLL forwards to the packaged libmpv. Only the public property read
// is delayed in native code, so a Dart Future that still calls C synchronously
// cannot pass the heartbeat assertion.
void main() {
  test(
    'native property wait keeps Dart responsive and disposal owns the handle',
    () async {
      final shim = Platform.environment['SOURIN_PROPERTY_TEST_DLL']!;
      final reportFile = File(
        Platform.environment['SOURIN_PROPERTY_TEST_REPORT']!,
      );
      final report = <String, Object?>{
        'passed': false,
        'productAcceptance': false,
      };
      final library = DynamicLibrary.open(shim);
      final setDelay = library
          .lookupFunction<Void Function(Uint32), void Function(int)>(
            'test_set_delay',
          );
      final activeReads = library
          .lookupFunction<Int32 Function(), int Function()>(
            'test_active_reads',
          );
      final lastReadThread = library
          .lookupFunction<Uint32 Function(), int Function()>(
            'test_read_thread',
          );
      final currentThread = DynamicLibrary.open(
        'kernel32.dll',
      ).lookupFunction<Uint32 Function(), int Function()>('GetCurrentThreadId');
      MediaKit.ensureInitialized(libmpv: shim);
      final player = AppPlayer(
        configuration: const PlayerConfiguration(
          vo: 'null',
          muted: true,
          title: '源影属性读取检查',
        ),
      );
      final native = player.platform as NativePlayer;
      Timer? heartbeat;
      Object? failure;
      StackTrace? failureStack;
      try {
        await native.waitForPlayerInitialization;
        await native.setProperty('ao', 'null');
        expect(await native.getProperty('pause'), 'yes');
        expect(
          await native.getProperty('title', waitForInitialization: false),
          '源影属性读取检查',
        );
        expect(await native.getProperty('sourin-no-such-property'), '');
        final regular = Stopwatch()..start();
        for (var index = 0; index < 60; index++) {
          expect(await native.getProperty('pause'), 'yes');
        }
        report['sixtyRegularReadsMs'] = regular.elapsedMilliseconds;
        await native.setProperty('pause', 'no');
        expect(await native.getProperty('pause'), 'no');
        await native.setProperty('pause', 'yes');
        setDelay(700);
        var ticks = 0;
        final mainThread = currentThread();
        heartbeat = Timer.periodic(
          const Duration(milliseconds: 20),
          (_) => ticks++,
        );
        final started = Stopwatch()..start();
        final reading = native.getProperty('pause');
        final value = await reading;
        final elapsed = started.elapsedMilliseconds;
        report.addAll({
          'readValue': value,
          'readMs': elapsed,
          'heartbeatTicks': ticks,
          'mainThread': mainThread,
          'nativeReadThread': lastReadThread(),
        });
        expect(value, 'yes');
        expect(elapsed, greaterThanOrEqualTo(650));
        expect(
          ticks,
          greaterThanOrEqualTo(10),
          reason: 'A native wait must not block the UI isolate',
        );
        expect(lastReadThread(), isNot(mainThread));

        // Observe entry into C before asking for ordinary product disposal.
        var finished = false;
        final pending = native.getProperty('pause');
        while (activeReads() == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        final disposing = player.dispose().then((_) => finished = true);
        final queuedAfterDispose = expectLater(
          native.getProperty('pause'),
          throwsA(isA<AssertionError>()),
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(finished, isFalse);
        expect(native.disposed, isFalse);
        expect(activeReads(), 1);
        expect(await pending, 'yes');
        await disposing;
        await queuedAfterDispose;
        expect(native.disposed, isTrue);
        expect(activeReads(), 0);
        await expectLater(
          native.getProperty('pause'),
          throwsA(isA<AssertionError>()),
        );
        report['concurrentDisposePassed'] = true;
        report['passed'] = true;
      } catch (error, stack) {
        failure = error;
        failureStack = stack;
        report['failure'] = error.toString();
      } finally {
        heartbeat?.cancel();
        setDelay(0);
        if (!native.disposed) await player.dispose();
        await Future<void>.delayed(const Duration(seconds: 6));
        report['disposed'] = native.disposed;
        report['shimSHA256'] = sha256
            .convert(File(shim).readAsBytesSync())
            .toString();
        reportFile.writeAsStringSync(
          const JsonEncoder.withIndent('  ').convert(report),
        );
      }
      if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );
}

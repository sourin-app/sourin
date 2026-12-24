@Tags(['native-media'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/app_player.dart';
import 'package:sourin_spike/core/native_media_transport.dart';

Future<void> _until(bool Function() condition) async {
  final limit = DateTime.now().add(const Duration(seconds: 10));
  while (!condition()) {
    if (DateTime.now().isAfter(limit)) {
      throw StateError('Playback did not advance');
    }
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
}

void main() {
  test(
    'Windows app backend reads properties during real decode, pause and seek',
    () async {
      final dll = File(Platform.environment['SOURIN_PLAYBACK_TEST_DLL']!);
      final asset = File(Platform.environment['SOURIN_PLAYBACK_TEST_ASSET']!);
      final reportFile = File(
        Platform.environment['SOURIN_PLAYBACK_TEST_REPORT']!,
      );
      expect(
        sha256.convert(dll.readAsBytesSync()).toString().toUpperCase(),
        'D5F0694B08C124E785D858D00082F3E3B158DD9138BFC48C0382BF1EB443A5FC',
      );
      expect(
        sha256.convert(asset.readAsBytesSync()).toString().toUpperCase(),
        'A8A081E2DF8876601B321A200BA927B9F32D08FBA8B06D3AC5B0C0A9FAB819DC',
      );
      MediaKit.ensureInitialized(libmpv: dll.path);
      final report = <String, Object?>{'passed': false, 'guiAcceptance': false};
      final player = AppPlayer(
        configuration: const PlayerConfiguration(
          vo: 'null',
          muted: true,
          protocolWhitelist: ['file'],
        ),
      );
      final native = player.platform as NativePlayer;
      final errors = <String>[];
      final subscription = player.stream.error.listen(errors.add);
      Object? failure;
      StackTrace? failureStack;
      try {
        await native.setProperty('ao', 'null');
        await native.setProperty('vid', 'auto');
        await native.setProperty('hwdec', 'no');
        await prepareNativeMediaTransport(native);
        await player.open(Media(asset.uri.toString()));
        await _until(() => player.state.position.inMilliseconds >= 800);
        final start = player.state.position.inMilliseconds;
        final samples = <Map<String, String>>[];
        for (var i = 0; i < 20; i++) {
          samples.add({
            for (final key in [
              'time-pos',
              'video-params',
              'demuxer-cache-time',
              'demuxer-cache-duration',
              'cache-buffering-state',
            ])
              key: await native.getProperty(key),
          });
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(player.state.position.inMilliseconds - start, greaterThan(1000));
        expect(samples.last['video-params'], isNotEmpty);
        await player.pause();
        expect(await native.getProperty('pause'), 'yes');
        await player.seek(const Duration(seconds: 12));
        await _until(() => player.state.position.inMilliseconds >= 11500);
        final paused = player.state.position;
        await Future<void>.delayed(const Duration(milliseconds: 250));
        expect(player.state.position, paused);
        await player.play();
        await _until(
          () =>
              player.state.position >
              paused + const Duration(milliseconds: 500),
        );
        report['samples'] = samples;
        report['pauseSeekResumePassed'] = true;
        report['passed'] = true;
      } catch (error, stack) {
        failure = error;
        failureStack = stack;
        report['failure'] = error.toString();
      } finally {
        await player.dispose();
        await Future<void>.delayed(const Duration(seconds: 6));
        await subscription.cancel();
        report['disposed'] = native.disposed;
        report['errors'] = errors;
        if (errors.isNotEmpty) report['passed'] = false;
        reportFile.writeAsStringSync(
          const JsonEncoder.withIndent('  ').convert(report),
        );
      }
      if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
      expect(report['passed'], isTrue);
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );
}

@Tags(['native-media'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/app_player_platform_native.dart';

void main() {
  final library = Platform.environment['SOURIN_TEST_LIBMPV'];
  test('原生属性并行读取不占用全局锁，关闭时取消待处理的读取', () async {
    MediaKit.ensureInitialized(libmpv: library);
    final players = List.generate(
      2,
      (_) => BackgroundPropertyNativePlayer(
        configuration: const PlayerConfiguration(),
      ),
    );
    addTearDown(() => Future.wait(players.map((player) => player.dispose())));
    await Future.wait(
      players.map((player) => player.waitForPlayerInitialization),
    );
    await NativePlayer.lock
        .synchronized(() async {
          final results = await Future.wait([
            for (final player in players)
              for (var i = 0; i < 8; i++) player.getProperty('mpv-version'),
          ]);
          expect(results, everyElement(contains('mpv')));
          expect(await players.first.getProperty('sourin-unknown'), isEmpty);
        })
        .timeout(const Duration(seconds: 8));
    final first = players.first;
    final pending = expectLater(
      first.getProperty('mpv-version', waitForInitialization: false),
      throwsStateError,
    );
    final closing = first.dispose(synchronized: false);
    expect(identical(first.dispose(), closing), isTrue);
    await pending;
    await closing;
    await expectLater(first.getProperty('mpv-version'), throwsStateError);
    expect(await players.last.getProperty('mpv-version'), contains('mpv'));
  }, skip: library == null ? '需要 SOURIN_TEST_LIBMPV' : false);
}

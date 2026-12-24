@Tags(['native-media'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/core/app_player_platform_native.dart';

void main() {
  final library = Platform.environment['SOURIN_TEST_LIBMPV'];
  final skip = library == null ? '需要 SOURIN_TEST_LIBMPV' : false;

  Future<BackgroundPropertyNativePlayer> openPlayer() async {
    MediaKit.ensureInitialized(libmpv: library);
    final player = BackgroundPropertyNativePlayer(
      configuration: const PlayerConfiguration(),
    );
    addTearDown(() => player.dispose());
    expect(await player.getProperty('mpv-version'), contains('mpv'));
    return player;
  }

  Future<Isolate> pauseReader(BackgroundPropertyNativePlayer player) async {
    final (worker, _) = player.debugPropertyWorker;
    final ack = ReceivePort();
    try {
      worker.pause();
      worker.ping(ack.sendPort, priority: Isolate.immediate);
      await ack.first.timeout(const Duration(seconds: 2));
    } finally {
      ack.close();
    }
    return worker;
  }

  test('活动请求超时后清理排队请求，下一次读取重建线程', () async {
    final player = await openPlayer();
    final worker = await pauseReader(player);
    await Future.wait([
      for (var i = 0; i < 3; i++)
        expectLater(
          player.getProperty('mpv-version'),
          throwsA(isA<TimeoutException>()),
        ),
    ]).timeout(const Duration(seconds: 4));
    expect(await player.getProperty('mpv-version'), contains('mpv'));
    expect(
      player.debugPropertyWorker.$1.controlPort,
      isNot(worker.controlPort),
    );
  }, skip: skip);

  test('读取线程异常退出时保留异常并允许下一次读取', () async {
    final player = await openPlayer();
    final (worker, commands) = player.debugPropertyWorker;
    commands.send('invalid command');
    await expectLater(
      player.getProperty('mpv-version', waitForInitialization: false),
      throwsA(isA<RemoteError>()),
    );
    expect(await player.getProperty('mpv-version'), contains('mpv'));
    expect(
      player.debugPropertyWorker.$1.controlPort,
      isNot(worker.controlPort),
    );
  }, skip: skip);

  test('读取线程停止响应时关闭播放器会强制退出并完成释放', () async {
    final player = await openPlayer();
    final worker = await pauseReader(player);
    final exit = ReceivePort();
    addTearDown(exit.close);
    worker.addOnExitListener(exit.sendPort);
    final pending = expectLater(
      player.getProperty('mpv-version', waitForInitialization: false),
      throwsStateError,
    );
    final closing = player.dispose();
    await pending;
    expect(player.disposed, isFalse);
    await closing.timeout(const Duration(seconds: 2));
    await exit.first.timeout(const Duration(seconds: 1));
    expect(player.disposed, isTrue);
    expect(identical(player.dispose(), closing), isTrue);
  }, skip: skip);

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
  }, skip: skip);
}

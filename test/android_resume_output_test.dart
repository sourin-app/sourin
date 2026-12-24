import 'dart:async';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:synchronized/synchronized.dart';

void main() {
  const video = PlayerState(videoParams: VideoParams(dw: 960, dh: 540, rotate: 0));
  const size = Rect.fromLTWH(0, 0, 960, 540);
  late Lock lock;
  late ValueNotifier<int?> wid;
  late ValueNotifier<Rect?> rect;
  late bool current;
  late PlayerState media;

  setUp(() {
    lock = Lock();
    wid = ValueNotifier(1);
    rect = ValueNotifier(size);
    current = true;
    media = video;
  });

  tearDown(() {
    wid.dispose();
    rect.dispose();
  });

  Future<bool> ready({Duration timeout = const Duration(seconds: 2)}) =>
      waitForAndroidResumeOutput(
        lock: lock,
        wid: wid,
        rect: rect,
        state: () => media,
        ownsSeek: () => current,
        timeout: timeout,
      );

  test('Surface 变更时等待新的归零操作完成，且不持锁调用播放', () async {
    final first = Completer<void>();
    final second = Completer<void>();
    final order = <int>[];
    final a = lock.synchronized(() => first.future);
    final result = ready().then((allowed) {
      if (allowed) order.add(30);
    });
    wid.value = 2;
    final b = lock.synchronized(() async {
      await second.future;
      order.add(0);
    });
    first.complete();
    await a;
    second.complete();
    await b;
    await result;
    await lock.synchronized(() => expect(order, [0, 30]));
  });

  test('手动跳转或切集后，旧请求在获得锁时失效', () async {
    final release = Completer<void>();
    final busy = lock.synchronized(() => release.future);
    final result = ready();
    current = false;
    release.complete();
    await busy;
    expect(await result, isFalse);
  });

  test('旧尺寸和空 Surface 均不放行，等待有上限', () async {
    rect.value = const Rect.fromLTWH(0, 0, 640, 360);
    await expectLater(ready(timeout: const Duration(milliseconds: 20)),
        throwsA(isA<TimeoutException>()));
    rect.value = size;
    wid.value = 0;
    await expectLater(ready(timeout: const Duration(milliseconds: 20)),
        throwsA(isA<TimeoutException>()));
  });

  test('锁超时后不会执行迟到的续播，也不阻止下一次获取锁', () async {
    final release = Completer<void>();
    final busy = lock.synchronized(() => release.future);
    await expectLater(ready(timeout: const Duration(milliseconds: 20)),
        throwsA(isA<TimeoutException>()));
    release.complete();
    await busy;
    expect(await ready(), isTrue);
  });

  test('纯音频不等待 Surface，旋转视频按显示尺寸匹配', () async {
    wid.value = null;
    media = const PlayerState(tracks: Tracks(audio: [AudioTrack('1', null, null)]));
    expect(await ready(timeout: Duration.zero), isTrue);
    wid.value = 2;
    media = const PlayerState(videoParams: VideoParams(dw: 540, dh: 960, rotate: 90));
    expect(await ready(), isTrue);
  });
}

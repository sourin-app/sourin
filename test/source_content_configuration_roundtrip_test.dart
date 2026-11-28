import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/core/sourin_api.dart';

// Exercise production API parsing and FFI lease decoding. Packaged Windows
// acceptance separately checks that these results cannot navigate or open media.
void main() {
  const provider = 'owned-config-content';
  final tagA = 'tvbox-vod-v1:${'a' * 64}';
  final tagB = 'tvbox-vod-v1:${'b' * 64}';
  final store = SourceHealthStore.instance;
  late Directory scratch;

  void accept(String tag, {bool managed = true}) => store.setCurrentConfigurations(
    [(id: provider, managed: managed, tag: managed ? tag : null)],
    retryAllowed: {provider: true},
  );

  Object payload(String command, String title) => switch (command) {
    'get_detail' => {'id': 'work', 'title': title, 'episodes': <Object>[]},
    'get_sources' => [{'code': 'line', 'title': title}],
    'get_episodes' => [{'id': 'ep', 'title': title, 'index': 0}],
    'resolve_stream' => [{'url': 'https://fixture.invalid/$title.mp4', 'kind': 'mp4'}],
    _ => throw StateError(command),
  };

  Map<String, Object?> reply(String command, String tag, {bool failed = false}) => {
    '_sourin_health': 1,
    'health_lease': {'provider_id': provider, 'config_tag': tag},
    if (failed) 'error': 'old HTTP 503',
    if (failed) 'kind': 'network',
    if (!failed) 'data': payload(command, 'old'),
  };

  Future<Object> request(String command, {String owner = provider}) async =>
      switch (command) {
        'get_detail' => await SourinApi.getDetail(owner, 'work'),
        'get_sources' => await SourinApi.getSources(owner, 'work'),
        'get_episodes' => await SourinApi.getEpisodes(owner, 'work', 'line'),
        'resolve_stream' => await SourinApi.resolveStream(owner, 'work'),
        _ => throw StateError(command),
      };

  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('source-content-config-');
    DiskCache.debugResetForTest(scratch.path);
    await store.load();
    accept(tagA);
  });
  tearDown(() async {
    SourinCore.debugCallAsyncTransport = null;
    await store.flush();
    DiskCache.debugResetForTest();
    await scratch.delete(recursive: true);
  });

  for (final command in ['get_detail', 'get_sources', 'get_episodes', 'resolve_stream']) {
    for (final failed in [false, true]) {
      test('$command rejects old ${failed ? 'failure' : 'content'} after A B A', () async {
        final held = Completer<dynamic>();
        SourinCore.debugCallAsyncTransport = (actual, args) {
          expect(actual, command);
          expect(args?['with_health_lease'], isTrue);
          return held.future;
        };
        final checked = expectLater(request(command), throwsA(
          isA<SourinCoreException>().having((error) => error.kind, 'kind', 'source_changed'),
        ));
        store.invalidateProvider(provider);
        accept(tagB);
        store.invalidateProvider(provider);
        accept(tagA);
        held.complete(reply(command, tagA, failed: failed));
        await checked;
        expect(store.snapshot(provider).requests, isEmpty);
        expect(store.debugActiveTicketCount, 0);

        SourinCore.debugCallAsyncTransport = (_, __) async => reply(command, tagA);
        expect(await request(command), isNotNull,
            reason: 'An explicit retry under the current configuration still works.');
        expect(store.snapshot(provider).requests.single.succeeded, isTrue);
      });
    }
  }

  test('an unchanged configuration still delivers its detail', () async {
    final held = Completer<dynamic>();
    SourinCore.debugCallAsyncTransport = (_, __) => held.future;
    final work = request('get_detail');
    accept(tagA);
    held.complete(reply('get_detail', tagA));
    expect((await work as MediaDetail).title, 'old');
  });

  test('a current B native lease is accepted after starting under A metadata', () async {
    final held = Completer<dynamic>();
    SourinCore.debugCallAsyncTransport = (_, __) => held.future;
    final work = request('get_detail');
    store.invalidateProvider(provider);
    accept(tagB);
    held.complete(reply('get_detail', tagB));
    expect((await work as MediaDetail).title, 'old');
    expect(store.snapshot(provider).requests.single.configTag, tagB);
  });

  test('routed content checks the native source instead of its alias', () async {
    final held = Completer<dynamic>();
    SourinCore.debugCallAsyncTransport = (_, __) => held.future;
    final checked = expectLater(request('get_detail', owner: 'alias'), throwsA(
      isA<SourinCoreException>().having((error) => error.kind, 'kind', 'source_changed'),
    ));
    store.invalidateProvider(provider);
    accept(tagB);
    store.invalidateProvider(provider);
    accept(tagA);
    held.complete(reply('get_detail', tagA));
    await checked;
    expect(store.historySnapshot('alias').requests, isEmpty);
  });

  test('an acknowledged unmanaged source edit rejects an untagged reply', () async {
    accept(tagA, managed: false);
    final held = Completer<dynamic>();
    SourinCore.debugCallAsyncTransport = (_, __) => held.future;
    final checked = expectLater(request('get_detail'), throwsA(
      isA<SourinCoreException>().having((error) => error.kind, 'kind', 'source_changed'),
    ));
    store.invalidateProvider(provider);
    accept(tagA, managed: false);
    held.complete(payload('get_detail', 'old'));
    await checked;
    expect(store.snapshot(provider).requests, isEmpty);
  });

  test('current upstream failures retain their real error and retry path', () async {
    SourinCore.debugCallAsyncTransport = (_, __) async => reply('get_detail', tagA, failed: true);
    await expectLater(request('get_detail'), throwsA(
      isA<SourinCoreException>().having((error) => error.kind, 'kind', 'network'),
    ));
    expect(store.snapshot(provider).latestFailure?.failure?.httpStatus, 503);
  });

  test('configuration changes have a short reason without blaming the remote', () {
    final error = SourinCoreException('内容源配置已更新，请重试', 'source_changed');
    expect(SourceFailure.fromError(error).safeSummary, '内容源配置已更新，请重试');
    final playback = PlaybackErrorText.classify(error, kindHint: error.kind);
    expect(playback.detail, '内容源配置已更新，请重试');
    expect(playback.canRetry, isTrue);
    expect(playback.owner, isNot(PlaybackFailureOwner.remote));
    expect(playback.owner, isNot(PlaybackFailureOwner.plugin));
    expect(playback.headline, '内容源配置已更新');
    expect(playback.nextStep, '点「重试」，使用当前配置重新获取播放地址。');
  });

  test('structured configuration changes take priority over stale error prose', () {
    for (final error in [
      SourinCoreException('old HTTP 503', 'source_changed'),
      'SourinCoreException(source_changed): old HTTP 503',
    ]) {
      final playback = PlaybackErrorText.classify(error, kindHint: 'source_changed');
      expect(playback.kind, PlaybackFailureKind.configurationChanged);
      expect(playback.detail, '内容源配置已更新，请重试');
      expect(playback.owner, PlaybackFailureOwner.configuration);
      expect(playback.canRetry, isTrue);
    }
    final typed = PlaybackErrorText.classify(
      SourinCoreException('old HTTP 503', 'source_changed'),
    );
    expect(typed.kind, PlaybackFailureKind.configurationChanged);
    expect(
      PlaybackErrorText.classify('内容源配置已更新，请重试').kind,
      isNot(PlaybackFailureKind.configurationChanged),
      reason: 'Upstream text alone cannot prove configuration replacement.',
    );
    expect(
      PlaybackErrorText.classify('HTTP 503', kindHint: 'network').kind,
      PlaybackFailureKind.network,
    );
  });
}

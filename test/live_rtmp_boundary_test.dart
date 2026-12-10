import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/app_log.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/stream_prepare.dart';

const stream = StreamCandidate(
  url: 'rtmp://media.invalid:1935/live/private-route?key=private-value',
);
const http = StreamCandidate(url: 'https://media.invalid/live.m3u8');
const all = ProxyConfig(mode: ProxyMode.system, scope: ProxyScope.all);

void main() {
  setUp(ProxyCache.reset);
  tearDown(() {
    ProxyCache.reset();
    SourinApi.debugClearLiveStreamCache();
    SourinApi.debugLiveStreamFetcher = null;
    StreamPreparer.debugReset();
  });

  test('RTMP is accepted only as a direct and valid live URL', () async {
    final list = [stream, http];
    expect(await StreamPreparer.prepare(list), [http]);
    expect(await StreamPreparer.prepare(list, allowLiveRtmp: true), same(list));
    StreamPreparer.resolver = (url, {siteId}) async => stream.url;
    final unresolved = await StreamPreparer.prepare([
      http.copyWith(needsHostResolve: true),
    ], allowLiveRtmp: true);
    expect(unresolved.single.needsHostResolve, isTrue);
    for (final bad in [
      'rtmp://@media.invalid/live/key',
      'rtmp://media.invalid:0/live/key',
      'rtmp://media.invalid:65536/live/key',
      'rtmp://media.invalid/live/key#fragment',
      'rtmp://media.invalid/',
      'rtmp://media.invalid/live/private%0aheader',
      'rtmp://media.invalid/live/a b',
      'rtmps://media.invalid/live/key',
    ]) {
      expect(StreamPreparer.isLiveRtmp(bad), isFalse, reason: bad);
    }
  });

  test('direct and API-only permit RTMP, but cached RTMP follows current policy', () async {
    var config = const ProxyConfig(mode: ProxyMode.direct, scope: ProxyScope.all);
    ProxyCache.overrideFetchers(configs: () async => {'__global__': config});
    var requests = 0;
    SourinApi.debugLiveStreamFetcher = (_, _) async {
      requests++;
      return [stream];
    };
    expect(await SourinApi.getLiveStream('feiqiu', '125'), [stream]);
    config = const ProxyConfig(mode: ProxyMode.system, scope: ProxyScope.apiOnly);
    ProxyCache.invalidate();
    expect(await SourinApi.getLiveStream('feiqiu', '125'), [stream]);
    config = all;
    ProxyCache.invalidate();
    await expectLater(
      SourinApi.getLiveStream('feiqiu', '125'),
      throwsA(isA<StateError>().having((error) => error.message, 'message', SourinApi.liveRtmpProxyMessage)),
    );
    expect(requests, 1);
  });

  test('policy change during the proxy lookup retires the old decision', () async {
    final first = Completer<Map<String, ProxyConfig>>();
    var fetches = 0;
    ProxyCache.overrideFetchers(configs: () async {
      if (fetches++ == 0) return first.future;
      return {'__global__': all};
    });
    final check = SourinApi.liveRtmpBlockedByProxy('feiqiu');
    ProxyCache.invalidate();
    first.complete({});
    expect(await check, isTrue);
    expect(fetches, 2);
  });

  test('policy change during take-stream applies before return', () async {
    final first = Completer<List<StreamCandidate>>();
    SourinApi.debugLiveStreamFetcher = (_, _) => first.future;
    var config = const ProxyConfig();
    ProxyCache.overrideFetchers(configs: () async => {'feiqiu': config});
    final result = SourinApi.getLiveStream('feiqiu', '125');
    config = all;
    ProxyCache.invalidate();
    first.complete([stream, http]);
    expect(await result, [http]);
  });

  test('RTMP error and log messages conceal path and query', () {
    for (final protocol in ['rtmp', 'rtmps', 'rtsp']) {
      final message = 'Failed to open ${stream.url.replaceFirst('rtmp', protocol)}';
      for (final output in [AppLog.redact(message), PlaybackErrorText.forDisplay(message)]) {
        expect(output, isNot(contains('private-route')));
        expect(output, isNot(contains('private-value')));
      }
    }
  });
}

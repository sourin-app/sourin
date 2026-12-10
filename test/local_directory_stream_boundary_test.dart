import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/stream_prepare.dart';

void main() {
  const file = 'file:///D:/%E4%B8%AD%E6%96%87/02%20%23%25.mp4';
  Map<String, dynamic> candidate(String url, {bool trusted = false}) => {
    'url': url,
    'kind': 'mp4',
    if (trusted) 'stream_flags': {'core_local_file': true},
  };

  setUp(() {
    StreamPreparer.debugReset();
    SourinApi.debugResolveStreamFetcher = null;
    SourinApi.debugLiveStreamFetcher = null;
    SourinApi.debugClearLiveStreamCache();
  });
  tearDown(() {
    SourinCore.debugCallAsyncTransport = null;
    SourinApi.debugClearLiveStreamCache();
    StreamPreparer.debugReset();
  });

  test('core-verified directory candidate survives the real VOD boundary', () async {
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      expect(cmd, 'resolve_stream');
      return [candidate(file, trusted: true)];
    };
    final streams = await SourinApi.resolveStream('arbitrary-id', 'local/item');
    expect(streams.single.url, file);
    expect(streams.single.isPlayable, isTrue);
    expect(streams.single.streamFlags.coreLocalFile, isTrue);
    expect(StreamPreparer.lastDroppedCount, 0);
  });

  test('a source name or ID cannot grant file access without a core marker', () async {
    SourinCore.debugCallAsyncTransport = (cmd, args) async => [candidate(file)];
    expect(await SourinApi.resolveStream('csp-localfile', 'local/item'), isEmpty);
    expect(StreamPreparer.lastDroppedCount, 1);
  });

  test('live streams reject files even if a marker is present', () async {
    SourinCore.debugCallAsyncTransport = (cmd, args) async {
      expect(cmd, 'get_live_stream');
      return [candidate(file, trusted: true)];
    };
    expect(await SourinApi.getLiveStream('local-file-name', 'channel'), isEmpty);
  });

  test('local marker does not allow UNC, query, fragment, or other schemes', () async {
    for (final url in [
      'file://server/share/movie.mp4',
      '$file?token=x',
      '$file#fragment',
      'file:',
      'data:video/mp4;base64,AAAA',
      'ftp://example.invalid/movie.mp4',
    ]) {
      SourinCore.debugCallAsyncTransport = (cmd, args) async => [candidate(url, trusted: true)];
      expect(await SourinApi.resolveStream('directory', 'item'), isEmpty, reason: url);
    }
  });

  test('mixed candidates keep order and normal network media', () async {
    SourinCore.debugCallAsyncTransport = (cmd, args) async => [
      candidate(file),
      candidate('https://example.invalid/movie.mp4'),
      candidate(file, trusted: true),
    ];
    final streams = await SourinApi.resolveStream('directory', 'item');
    expect(streams.map((stream) => stream.url), ['https://example.invalid/movie.mp4', file]);
  });
}

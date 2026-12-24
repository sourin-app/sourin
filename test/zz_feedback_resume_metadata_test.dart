import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/app_log.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/playback_disk_cache.dart';
import 'package:sourin_spike/core/playback_resume.dart';
import 'package:sourin_spike/core/models.dart';

const _outputRoot = String.fromEnvironment('SOURIN_TEST_OUTPUT_ROOT');

Future<bool> _waitForActualFile(File file) async {
  final elapsed = Stopwatch()..start();
  while (elapsed.elapsed < const Duration(seconds: 2)) {
    if (await file.exists()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  return file.exists();
}

void main() {
  late Directory dataRoot;

  setUp(() async {
    final outputs = _outputRoot.isEmpty ? Directory.systemTemp : Directory(_outputRoot);
    await outputs.create(recursive: true);
    dataRoot = await outputs.createTemp('registered-writer-');
    DiskCache.debugResetForTest(dataRoot.path);
    PlaybackDiskCache.debugResetResumeMetadataForTest();
    PlaybackDiskCache.debugTransport = null;
    AppLog.debugClear();
    AppLog.debugSetEnabled(false);
  });

  tearDown(() async {
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    PlaybackDiskCache.debugTransport = null;
    DiskCache.debugResetForTest();
    AppLog.debugClear();
    AppLog.debugSetEnabled(true);
    if (_outputRoot.isEmpty) await dataRoot.delete(recursive: true);
  });

  test(
    'accepted native registration persists hashed resume metadata through the real writer',
    () async {
      const sourceId = 'fixture-source-private-marker';
      const contentId = 'fixture-content-private-marker';
      const episodeId = 'https://episode.invalid/one?token=episode-private';
      const lineId = 'fixture-line-a';
      const mediaUrl = 'https://media.invalid/one.m3u8?token=media-private';
      const localUrl = 'http://127.0.0.1:34567/s/fixture-registration/';
      final calls = <Map<String, dynamic>>[];
      final target = File(
        '${dataRoot.path}${Platform.pathSeparator}'
        'playback-resume-metadata.json',
      );
      expect(await target.exists(), isFalse,
          reason: 'fresh root contains no manually seeded descriptor');
      PlaybackDiskCache.debugTransport = (command, args) async {
        expect(command, 'playback_cache_register');
        calls.add(args);
        return <String, dynamic>{
          'cache_enabled': true,
          'stage': 'registered',
          'cache_hit': false,
          'url': localUrl,
        };
      };

      // Existing parameters only: no missing future API may cause the RED.
      final wrapped = await PlaybackDiskCache.wrap(
        sourceId: sourceId,
        contentId: contentId,
        episodeId: episodeId,
        lineId: lineId,
        url: mediaUrl,
        kind: 'vod_hls',
        headers: const {'Referer': 'https://referer.invalid/private'},
        title: 'Fixture title not persisted',
        episodeTitle: 'Fixture episode title not persisted',
      );
      expect(wrapped, localUrl);
      expect(calls, hasLength(1));
      expect(calls.single['identity'], containsPair('line_id', lineId));
      expect(calls.single['identity'], containsPair('episode_id', episodeId));
      expect(calls.single['url'], mediaUrl);

      // Only filesystem observation waits; the production 2s/500ms budgets are
      // unchanged. The baseline reaches this assertion after accepted wrap.
      expect(await _waitForActualFile(target), isTrue,
          reason: 'accepted registration must persist the production resume descriptor');
      final bytes = await target.readAsString();
      final envelope = jsonDecode(bytes) as Map<String, dynamic>;
      expect(envelope['v'], kDiskCacheVersion);
      final payload = envelope['data'] as Map<String, dynamic>;
      expect(payload['rows'], isA<List<dynamic>>());
      expect(payload['rows'] as List<dynamic>, hasLength(1));
      for (final privateText in [
        sourceId,
        contentId,
        episodeId,
        mediaUrl,
        'episode-private',
        'media-private',
        'referer.invalid',
        'Fixture title not persisted',
        'Fixture episode title not persisted',
      ]) {
        expect(bytes, isNot(contains(privateText)),
            reason: 'new metadata may not duplicate provider identities or stream secrets');
      }
    },
  );

  _metadataBoundaryTests(() => dataRoot);
}

const _source = 'fixture-source';
const _content = 'fixture-content';
const _proxy = 'http://127.0.0.1:34567/s/fixture-registration/';
const _origin = 'https://media.invalid/movie.m3u8?private=stream-marker';
Map<String, dynamic> _registration() => {
  'cache_enabled': true, 'stage': 'registered', 'cache_hit': false, 'url': _proxy,
};
Map<String, dynamic> _cacheState(bool enabled) => {
  'enabled': enabled, 'limit_bytes': PlaybackDiskCache.defaultLimitBytes,
  'used_bytes': 0, 'metadata_bytes': 0, 'reserved_bytes': 0, 'pinned_blocks': 0,
  'prefetch_paused': false, 'last_error': null, 'entries': <dynamic>[],
};
File _metadataFile(String root) => File(root + Platform.pathSeparator + PlaybackResumeMetadata.fileName);
Progress _progress(String episode, {String source = _source, String content = _content,
    String title = 'Title from existing progress', String? episodeTitle,
    int updatedAt = 0}) => Progress(
  key: 'fixture-key-' + episode, provider: source, nativeId: content,
  title: title, episodeId: episode, episodeTitle: episodeTitle, updatedAt: updatedAt,
);
Future<String> _accepted({String source = _source, String content = _content,
    String episode = 'one', String line = 'line-a', int? order,
    bool record = true}) {
  PlaybackDiskCache.debugTransport ??= (command, args) async {
    expect(command, 'playback_cache_register');
    return _registration();
  };
  return PlaybackDiskCache.wrap(sourceId: source, contentId: content,
    episodeId: episode, lineId: line, episodeOrder: order,
    recordResumeIdentity: record, kind: 'vod_hls', url: _origin,
    title: 'Never persist native title', episodeTitle: 'Never persist native episode title');
}
Future<CachedPlaybackIdentity?> _lookup(List<Progress> progress,
    {String source = _source, String content = _content}) =>
  PlaybackDiskCache.lookupResumeIdentity(sourceId: source, contentId: content, progress: progress);

void _metadataBoundaryTests(Directory Function() root) {
  test('persisted lookup joins real progress after reset and ranks only complete actual order', () async {
    await _accepted(episode: 'one', order: 1);
    await _accepted(episode: 'two', order: 14);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    final file = _metadataFile(root().path);
    final original = await file.readAsString();
    final local = [_progress('one', updatedAt: 999999),
      _progress('two', title: 'Displayed from progress only', episodeTitle: 'Local second', updatedAt: 1)];
    final first = await _lookup(local);
    expect(first, isNotNull);
    expect(first!.episodeId, 'two');
    expect(first.episodeOrder, 14);
    expect(first.title, 'Displayed from progress only');
    expect(first.episodeTitle, 'Local second');
    expect(first.matches(sourceId: _source, contentId: _content), isTrue);
    expect(first.matches(sourceId: 'other', contentId: _content), isFalse);
    PlaybackDiskCache.debugResetResumeMetadataForTest();
    expect(first.isCurrent, isFalse);
    DiskCache.debugResetForTest(root().path);
    final cold = await _lookup(local);
    expect(cold?.episodeId, 'two');
    expect(await file.readAsString(), original); // reset/read do not rewrite bytes
    expect(await _lookup([_progress('two', source: 'other')]), isNull);
    expect(await _lookup([]), isNull);
  });

  test('no descriptor never invents cached identity from local progress', () async {
    var nativeCalls = 0;
    PlaybackDiskCache.debugTransport = (command, args) async { nativeCalls++; return {}; };
    expect(await _lookup([_progress('one')]), isNull);
    expect(nativeCalls, 0);
    expect(await _metadataFile(root().path).exists(), isFalse);
  });

  test('explicit history episode selects only its unique persisted line', () async {
    await _accepted(episode: 'main-two', line: 'line-a', order: 2);
    await _accepted(episode: 'alternate-two', line: 'line-b', order: 2);
    await _accepted(episode: 'alternate-three', line: 'line-b', order: 3);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    PlaybackDiskCache.debugResetResumeMetadataForTest();
    final progress = [_progress('main-two'), _progress('alternate-two'),
      _progress('alternate-three', updatedAt: 999999)];
    expect(await _lookup(progress), isNull);
    final selected = await PlaybackDiskCache.lookupResumeIdentity(
      sourceId: _source, contentId: _content, progress: progress,
      selectedEpisodeId: 'alternate-two',
    );
    expect(selected?.episodeId, 'alternate-two');
    expect(selected?.lineId, 'line-b');
    expect(selected?.episodeOrder, 2);
  });

  test('explicit episode does not choose between two persisted lines for that id', () async {
    await _accepted(episode: 'shared', line: 'line-a', order: 2);
    await _accepted(episode: 'shared', line: 'line-b', order: 2);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect(await PlaybackDiskCache.lookupResumeIdentity(
      sourceId: _source, contentId: _content, progress: [_progress('shared')],
      selectedEpisodeId: 'shared',
    ), isNull);
  });

  test('explicit selection requires matching local progress and descriptor', () async {
    await _accepted(episode: 'one', line: 'line-a', order: 1);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    for (final selected in ['unrecorded', 'other-scope', '', 'bad\nvalue']) {
      expect(await PlaybackDiskCache.lookupResumeIdentity(
        sourceId: _source, contentId: _content,
        progress: [_progress('one'), _progress('unrecorded'),
          _progress('other-scope', source: 'other')],
        selectedEpisodeId: selected,
      ), isNull);
    }
    expect(await PlaybackDiskCache.lookupResumeIdentity(
      sourceId: _source, contentId: _content, progress: const [],
      selectedEpisodeId: 'one',
    ), isNull);
  });

  test('explicit selection does not relax duplicate progress or unknown line guards', () async {
    await _accepted(episode: 'one', line: 'line-a');
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect(await PlaybackDiskCache.lookupResumeIdentity(
      sourceId: _source, contentId: _content,
      progress: [_progress('one'), _progress('one')], selectedEpisodeId: 'one',
    ), isNull);
    final selected = await PlaybackDiskCache.lookupResumeIdentity(
      sourceId: _source, contentId: _content,
      progress: [_progress('one')], selectedEpisodeId: 'one',
    );
    expect(selected?.episodeId, 'one');
    expect(selected?.lineId, 'line-a');
    expect(selected?.episodeOrder, isNull,
        reason: 'Explicit ID requires no inferred episode order');
  });

  test('multiple lines miss before episode-order comparison', () async {
    await _accepted(episode: 'one', line: 'line-a', order: 1);
    await _accepted(episode: 'two', line: 'line-b', order: 99);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect(await _lookup([_progress('one'), _progress('two')]), isNull);
  });

  test('explicit preferredLineId disambiguates multi-line work and shared-episode lookup', () async {
    await _accepted(episode: 'one', line: 'line-a', order: 1);
    await _accepted(episode: 'two', line: 'line-b', order: 2);
    await _accepted(episode: 'shared', line: 'line-a', order: 3);
    await _accepted(episode: 'shared', line: 'line-b', order: 3);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();

    final progress = [_progress('one'), _progress('two'), _progress('shared')];
    expect(await _lookup(progress), isNull);

    final workHit = await PlaybackDiskCache.lookupResumeIdentity(
      sourceId: _source, contentId: _content, progress: progress,
      preferredLineId: 'line-b',
    );
    expect(workHit?.episodeId, 'shared');
    expect(workHit?.lineId, 'line-b');

    final sharedHit = await PlaybackDiskCache.lookupResumeIdentity(
      sourceId: _source, contentId: _content, progress: progress,
      selectedEpisodeId: 'shared',
      preferredLineId: 'line-a',
    );
    expect(sharedHit?.episodeId, 'shared');
    expect(sharedHit?.lineId, 'line-a');
  });

  test('multiple episodes with any missing order miss even when one order is known', () async {
    await _accepted(episode: 'one', order: 99);
    await _accepted(episode: 'two');
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect(await _lookup([_progress('one'), _progress('two', updatedAt: 999999)]), isNull);
  });

  test('duplicate highest actual order and duplicate progress both miss', () async {
    await _accepted(episode: 'one', order: 14);
    await _accepted(episode: 'two', order: 14);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect(await _lookup([_progress('one'), _progress('two')]), isNull);
    expect(await _lookup([_progress('one'), _progress('one')]), isNull);
  });

  test('hash arrays preserve source-content boundaries in actual writer rows', () async {
    await _accepted(source: 'ab', content: 'c', episode: 'episode-one');
    await _accepted(source: 'a', content: 'bc', episode: 'episode-two');
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    final envelope = jsonDecode(await _metadataFile(root().path).readAsString()) as Map;
    final payload = envelope['data'] as Map;
    expect(payload['schemaVersion'], 1);
    final rows = payload['rows'] as List;
    expect(rows, hasLength(2));
    expect((rows[0] as Map)['scopeDigest'], isNot((rows[1] as Map)['scopeDigest']));
    for (final raw in rows) {
      final row = raw as Map;
      expect(row['scopeDigest'], matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(row['episodeDigest'], matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(row.keys, unorderedEquals(['scopeDigest', 'episodeDigest', 'lineId']));
    }
    expect((await _lookup([_progress('episode-two', source: 'a', content: 'bc')],
      source: 'a', content: 'bc'))?.episodeId, 'episode-two');
  });

  test('invalid URI control or overlong line does not record but byte registration stays unchanged', () async {
    for (final line in ['https://line.invalid/private', 'source:code', '/relative',
      'percent%2fencoded', 'line' + String.fromCharCode(10) + 'control', 'x' * 257]) {
      expect(await _accepted(line: line), _proxy);
      await PlaybackDiskCache.flushResumeMetadataWritesForTest();
      expect(await _metadataFile(root().path).exists(), isFalse);
      expect(await _lookup([_progress('one')]), isNull);
    }
  });

  test('false record provenance only skips metadata and preserves accepted proxy', () async {
    var calls = 0;
    PlaybackDiskCache.debugTransport = (command, args) async { calls++; return _registration(); };
    expect(await _accepted(record: false), _proxy);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect(calls, 1);
    expect(await _metadataFile(root().path).exists(), isFalse);
    expect(await _accepted(record: true), _proxy);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect(await _metadataFile(root().path).exists(), isTrue);
  });

  test('native errors malformed registration and old-core misses do not record or leak', () async {
    final printed = <String>[];
    await runZoned(() async {
      for (final response in [
        {'cache_enabled': false, 'stage': 'registered', 'url': _proxy},
        {'cache_enabled': true, 'stage': 'wrong-stage', 'url': _proxy},
        {'cache_enabled': true, 'stage': 'registered', 'url': 'https://foreign.invalid/private'},
        <String, dynamic>{},
      ]) {
        PlaybackDiskCache.debugTransport = (_, _) async => response;
        expect(await _accepted(), _origin);
      }
      PlaybackDiskCache.debugTransport = (_, _) async => throw StateError('https://raw-error.invalid/secret');
      expect(await _accepted(), _origin);
      PlaybackDiskCache.debugTransport = (_, _) async => throw StateError('old core unsupported');
      expect(await PlaybackDiskCache.reopen(sourceId: _source, contentId: _content,
          episodeId: 'one', lineId: 'line-a'), isNull);
      await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    }, zoneSpecification: ZoneSpecification(print: (self, parent, zone, line) { printed.add(line); }));
    expect(await _metadataFile(root().path).exists(), isFalse);
    final logs = AppLog.lines.map((line) => line.text).join('\n') + printed.join('\n');
    expect(logs, isNot(contains('raw-error.invalid')));
    expect(logs, isNot(contains('foreign.invalid')));
    expect(logs, isNot(contains(_origin)));
    expect(logs, isNot(contains(_proxy)));
  });

  test('dispatch ticket rejects root ABA without observing B while keeping native proxy', () async {
    final other = await root().createTemp('aba-root-');
    final reply = Completer<dynamic>();
    PlaybackDiskCache.debugTransport = (_, _) => reply.future;
    final pending = _accepted();
    DiskCache.init(other.path);
    DiskCache.init(root().path); // No metadata call between root A -> B -> A.
    reply.complete(_registration());
    expect(await pending, _proxy);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect(await _metadataFile(root().path).exists(), isFalse);
    expect(await _metadataFile(other.path).exists(), isFalse);
  });

  test('strict reopen root ABA is a miss and cannot record a stale decoded hit', () async {
    final other = await root().createTemp('reopen-aba-');
    final reply = Completer<dynamic>();
    PlaybackDiskCache.debugTransport = (_, _) => reply.future;
    final pending = PlaybackDiskCache.reopen(sourceId: _source, contentId: _content,
        episodeId: 'one', lineId: 'line-a');
    DiskCache.init(other.path);
    DiskCache.init(root().path);
    reply.complete({'cache_hit': true, 'cache_enabled': true, 'stage': 'cache_only',
      'kind': 'vod_hls', 'url': 'http://127.0.0.1:34567/b/' + 'a' * 64 + '/' + 'b' * 64});
    expect(await pending, isNull);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect(await _metadataFile(root().path).exists(), isFalse);
  });

  test('timeout ignores late accepted registration without recording private values', () async {
    final reply = Completer<dynamic>();
    PlaybackDiskCache.debugTransport = (_, _) => reply.future;
    final pending = _accepted();
    expect(await pending, _origin); // real original two-second registration budget
    reply.complete(_registration());
    await Future<void>.delayed(Duration.zero);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect(await _metadataFile(root().path).exists(), isFalse);
    expect(PlaybackDiskCache.registrationBudget, const Duration(seconds: 2));
    expect(PlaybackDiskCache.reopenBudget, const Duration(milliseconds: 500));
  });

  test('same-root debug reset invalidates already dispatched registration', () async {
    final reply = Completer<dynamic>();
    PlaybackDiskCache.debugTransport = (_, _) => reply.future;
    final pending = _accepted();
    PlaybackDiskCache.debugResetResumeMetadataForTest();
    reply.complete(_registration());
    expect(await pending, _proxy);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect(await _metadataFile(root().path).exists(), isFalse);
  });

  test('clear invalidates typed object and submitted writer before native completion', () async {
    await _accepted();
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    final identity = (await _lookup([_progress('one')]))!;
    expect(identity.isCurrent, isTrue);
    await _accepted(episode: 'two', order: 2); // production advisory writer submitted
    final nativeClear = Completer<dynamic>();
    PlaybackDiskCache.debugTransport = (command, args) {
      expect(command, 'playback_cache_clear');
      expect(args, {'content_key': 'opaque-one-content'});
      return nativeClear.future;
    };
    final clear = PlaybackDiskCache.clear(contentKey: 'opaque-one-content');
    expect(identity.isCurrent, isFalse); // before native reply or cleanup await
    nativeClear.complete({'deleted_blocks': 1, 'freed_bytes': 100, 'skipped_pinned_blocks': 0});
    await clear;
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect(await _metadataFile(root().path).exists(), isFalse);
    PlaybackDiskCache.debugResetResumeMetadataForTest();
    expect(await _lookup([_progress('one'), _progress('two')]), isNull);
  });

  test('disable rejects late native registration and enables only after native success', () async {
    await _accepted();
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    final identity = (await _lookup([_progress('one')]))!;
    final lateReply = Completer<dynamic>();
    PlaybackDiskCache.debugTransport = (command, args) {
      if (command == 'playback_cache_register') return lateReply.future;
      expect(command, 'playback_cache_configure');
      return Future<dynamic>.value(_cacheState(args['enabled'] == true));
    };
    final late = _accepted(episode: 'two');
    final disabled = PlaybackDiskCache.configure(enabled: false);
    expect(identity.isCurrent, isFalse);
    await disabled;
    lateReply.complete(_registration());
    expect(await late, _proxy);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect(await _metadataFile(root().path).exists(), isFalse);
    expect(await _lookup([_progress('one'), _progress('two')]), isNull);
    await PlaybackDiskCache.configure(enabled: true);
    PlaybackDiskCache.debugTransport = (_, _) async => _registration();
    expect(await _accepted(episode: 'three', order: 3), _proxy);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect((await _lookup([_progress('three')]))?.episodeId, 'three');
  });

  test('zero capacity invalidates current metadata before late native registration', () async {
    await _accepted(episode: 'one', order: 1);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    final before = (await _lookup([_progress('one')]))!;
    final nativeRegister = Completer<Map<String, dynamic>>();
    PlaybackDiskCache.debugTransport = (command, args) async {
      if (command == 'playback_cache_register') return nativeRegister.future;
      expect(command, 'playback_cache_configure');
      expect(args, {'limit_bytes': 0});
      return _cacheState(false);
    };
    final pending = _accepted(episode: 'two', order: 2);
    final state = await PlaybackDiskCache.configure(limitBytes: 0);
    nativeRegister.complete(_registration());
    expect(await pending, _proxy, reason: 'Descriptor invalidation must not discard the original accepted proxy');
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect(state.enabled, isFalse);
    expect(before.isCurrent, isFalse, reason: 'ZERO_CAPACITY_DISABLE_RED: native zero-capacity close must invalidate the typed descriptor');
    expect(await _metadataFile(root().path).exists(), isFalse);
    PlaybackDiskCache.debugResetResumeMetadataForTest();
    expect(await _lookup([_progress('one'), _progress('two')]), isNull);
  });

  test('actual native disabled configuration response invalidates current descriptor', () async {
    await _accepted(episode: 'one', order: 1);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    final before = (await _lookup([_progress('one')]))!;
    PlaybackDiskCache.debugTransport = (command, args) async {
      expect(command, 'playback_cache_configure');
      return _cacheState(false);
    };
    final state = await PlaybackDiskCache.configure(limitBytes: 1024);
    expect(state.enabled, isFalse);
    expect(before.isCurrent, isFalse, reason: 'ACTUAL_NATIVE_DISABLED_RED: configuration response must preserve native disabled semantics');
    expect(await _metadataFile(root().path).exists(), isFalse);
  });

  test('zero is not a one-based actual episode order', () async {
    expect(await _accepted(episode: 'one', order: 0), _proxy);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect(await _metadataFile(root().path).exists(), isFalse,
        reason: 'NONPOSITIVE_ACTUAL_ORDER_RED: an actual one-based order may never be zero');
    expect(await _lookup([_progress('one')]), isNull);
  });

  test('strict reopen records identity only after decoding hit and never persists b token', () async {
    final local = 'http://127.0.0.1:34567/b/' + 'a' * 64 + '/' + 'b' * 64;
    PlaybackDiskCache.debugTransport = (_, _) async => {
      'cache_hit': true, 'cache_enabled': true, 'stage': 'cache_only', 'kind': 'vod_hls', 'url': local,
    };
    expect((await PlaybackDiskCache.reopen(sourceId: _source, contentId: _content,
        episodeId: 'one', lineId: 'line-a', episodeOrder: 14))?.url, local);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    final bytes = await _metadataFile(root().path).readAsString();
    expect(bytes, isNot(contains(local)));
    expect(bytes, isNot(contains('/b/')));
    expect((await _lookup([_progress('one')]))?.episodeOrder, 14);
    final stages = AppLog.lines.where((line) => line.tag == 'CACHE').map((line) => line.message).toList();
    expect(stages.any((line) => line.contains('native_reopen') && line.contains('cache_only')), isTrue);
    expect(stages.any((line) => line.contains('resume_lookup') && line.contains('descriptor_found')), isTrue);
    expect(stages.where((line) => line.contains('resume_lookup')).any((line) => line.contains('cache_hit')), isFalse);
    for (final line in stages) {
      expect(line, isNot(contains(_source)));
      expect(line, isNot(contains(_content)));
      expect(line, isNot(contains('line-a')));
      expect(line, isNot(contains(local)));
    }
  });

  test('corrupt persisted reader misses silently rather than logging raw parse input', () async {
    await _accepted();
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    final file = _metadataFile(root().path);
    // Corruption negative only; the positive descriptor came from real wrap.
    await file.writeAsString('https://raw-corrupt.invalid/private not json', flush: true);
    final printed = <String>[];
    final result = await runZoned(() => _lookup([_progress('one')]),
      zoneSpecification: ZoneSpecification(print: (self, parent, zone, line) { printed.add(line); }));
    expect(result, isNull);
    final logs = printed.join('\n') + AppLog.lines.map((line) => line.text).join('\n');
    expect(logs, isNot(contains('raw-corrupt.invalid')));
  });

  test('real rename and fallback OS failures never become a metadata write acknowledgment', () async {
    final io = _ReplaceFailureIO(_metadataFile(root().path).path);
    await io.run(() async {
      expect(await _accepted(), _proxy);
      await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    });
    expect(io.renameFailures, greaterThan(0));
    expect(io.fallbackFailures, greaterThan(0));
    expect(await _lookup([_progress('one')]), isNull);
    final records = AppLog.lines.where((line) => line.tag == 'CACHE' && line.message.contains('resume_record'));
    expect(records.any((line) => line.message.contains('"recorded":false')), isTrue);
    expect(records.any((line) => line.message.contains('"recorded":true')), isFalse);
  });

  test('already-flushed writer cannot republish after unobserved root ABA before rename', () async {
    final other = await root().createTemp('writer-aba-');
    final io = _PausedRenameIO(_metadataFile(root().path).path);
    await io.run(() async {
      expect(await _accepted(), _proxy);
      await io.entered.future.timeout(const Duration(seconds: 5));
      // Real temp bytes are flushed; the actual destination rename is paused.
      DiskCache.init(other.path);
      DiskCache.init(root().path);
      io.release.complete();
      await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    });
    expect(await _metadataFile(root().path).exists(), isFalse);
    expect(await _metadataFile(other.path).exists(), isFalse);
    PlaybackDiskCache.debugResetResumeMetadataForTest();
    expect(await _lookup([_progress('one')]), isNull);
  });

  test('clear serializes behind actual paused writer publish and prevents cold resurrection', () async {
    await _accepted();
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    final oldIdentity = (await _lookup([_progress('one')]))!;
    final io = _PausedRenameIO(_metadataFile(root().path).path);
    await io.run(() async {
      expect(await _accepted(episode: 'two', order: 2), _proxy);
      await io.entered.future.timeout(const Duration(seconds: 5));
      PlaybackDiskCache.debugTransport = (command, args) async {
        expect(command, 'playback_cache_clear');
        return {'deleted_blocks': 1, 'freed_bytes': 100, 'skipped_pinned_blocks': 0};
      };
      final cleared = PlaybackDiskCache.clear(contentKey: 'one-content');
      expect(oldIdentity.isCurrent, isFalse);
      io.release.complete();
      await cleared;
      await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    });
    expect(await _metadataFile(root().path).exists(), isFalse);
    PlaybackDiskCache.debugResetResumeMetadataForTest();
    expect(await _lookup([_progress('one'), _progress('two')]), isNull);
  });

  test('failed stale-sidecar cleanup remains a miss across reset until fresh real writer acknowledgment', () async {
    final io = _DeleteFailureIO(_metadataFile(root().path).path);
    await io.run(() async {
      expect(await _accepted(), _proxy);
      await io.entered.future.timeout(const Duration(seconds: 5));
      PlaybackDiskCache.debugResetResumeMetadataForTest();
      io.release.complete();
      await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    });
    expect(io.deleteFailures, greaterThan(0));
    final file = _metadataFile(root().path);
    expect(await file.exists(), isTrue); // real publish happened; actual cleanup failed
    final publishedBytes = await file.readAsString();
    PlaybackDiskCache.debugResetResumeMetadataForTest();
    expect(await _lookup([_progress('one')]), isNull);
    expect(await file.readAsString(), publishedBytes); // reset itself does no disk IO
    expect(await _accepted(episode: 'fresh'), _proxy);
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    expect((await _lookup([_progress('fresh')]))?.episodeId, 'fresh');
    expect(await _lookup([_progress('one')]), isNull);
  });

  test('writer bounds actual persisted rows without evicting ambiguity evidence', () async {
    for (var index = 0; index <= PlaybackResumeMetadata.maximumRows; index++) {
      expect(await _accepted(episode: 'capacity-' + index.toString(), order: index + 1), _proxy);
    }
    await PlaybackDiskCache.flushResumeMetadataWritesForTest();
    final envelope = jsonDecode(await _metadataFile(root().path).readAsString()) as Map;
    expect(((envelope['data'] as Map)['rows'] as List), hasLength(512));
    expect(await _lookup([_progress('capacity-512')]), isNull);
  }, timeout: const Timeout(Duration(minutes: 2)));
}

// Intercept arguments only: create a real directory at the destination at the
// first actual rename. Both rename and fallback open then fail through native IO;
// no return value from DiskCache or metadata is mocked.
abstract base class _FileProbeIO extends IOOverrides {
  String get target;
  Future<void> beforeRename(String newPath) async {}
  void renameFailed() {}
  void openFailed() {}
  Future<FileSystemEntity> deleteFile(File real, bool recursive) => real.delete(recursive: recursive);
  Future<T> run<T>(Future<T> Function() action) => IOOverrides.runWithIOOverrides(action, this);
  @override File createFile(String path) => _ObservedFile(super.createFile(path), this);
}
final class _ReplaceFailureIO extends _FileProbeIO {
  _ReplaceFailureIO(this.target);
  @override final String target;
  int renameFailures = 0;
  int fallbackFailures = 0;
  @override Future<void> beforeRename(String newPath) async {
    if (newPath == target) await super.createDirectory(target).create();
  }
  @override void renameFailed() { renameFailures++; }
  @override void openFailed() { fallbackFailures++; }
}
base class _PausedRenameIO extends _FileProbeIO {
  _PausedRenameIO(this.target);
  @override final String target;
  final entered = Completer<void>();
  final release = Completer<void>();
  @override Future<T> run<T>(Future<T> Function() action) async {
    try { return await super.run(action); }
    finally { if (!release.isCompleted) release.complete(); }
  }
  @override Future<void> beforeRename(String newPath) async {
    if (newPath != target) return;
    if (!entered.isCompleted) entered.complete();
    await release.future;
  }
}
class _ObservedFile implements File {
  _ObservedFile(this.real, this.io);
  final File real;
  final _FileProbeIO io;
  @override String get path => real.path;
  @override Future<bool> exists() => real.exists();
  @override Future<FileSystemEntity> delete({bool recursive = false}) => io.deleteFile(real, recursive);
  @override Future<Uint8List> readAsBytes() => real.readAsBytes();
  @override Future<String> readAsString({Encoding encoding = utf8}) => real.readAsString(encoding: encoding);
  @override Future<File> writeAsString(String contents,
      {FileMode mode = FileMode.write, Encoding encoding = utf8, bool flush = false}) =>
      real.writeAsString(contents, mode: mode, encoding: encoding, flush: flush);
  @override Future<File> rename(String newPath) async {
    await io.beforeRename(newPath);
    try { return await real.rename(newPath); }
    catch (_) { if (newPath == io.target) io.renameFailed(); rethrow; }
  }
  @override Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    try { return await real.open(mode: mode); }
    catch (_) { if (path == io.target) io.openFailed(); rethrow; }
  }
  @override dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// Explicit native-argument negative: File.delete targets the nonempty owned
// parent directory, so native IO really fails while the published sidecar stays.
// This is not a natural filesystem failure claim and does not fabricate a bool.
final class _DeleteFailureIO extends _PausedRenameIO {
  _DeleteFailureIO(super.target);
  int deleteFailures = 0;
  @override Future<FileSystemEntity> deleteFile(File real, bool recursive) async {
    if (real.path != target) return real.delete(recursive: recursive);
    try { return await super.createFile(real.parent.path).delete(); }
    catch (_) { deleteFailures++; rethrow; }
  }
}

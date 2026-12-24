import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/core/sourin_api.dart';

void main() {
  late Directory directory;
  final tagB = 'tvbox-vod-v1:${'b' * 64}';
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('health-lease-');
    DiskCache.debugResetForTest(directory.path);
    await SourceHealthStore.instance.load();
  });
  tearDown(() async {
    SourinCore.debugCallAsyncTransport = null;
    SourinApi.debugSearchStreamTransport = null;
    SourinCore.debugCancelPendingCalls();
    await SourceHealthStore.instance.flush();
    DiskCache.debugResetForTest();
    await directory.delete(recursive: true);
  });

  test('invalidation during cold read drops null records and preserves tagged history', () async {
    const provider = 'cold-unmanaged-invalidation';
    final original = SourceHealthStore.instance;
    await original.observe(
      provider,
      SourceOperation.home,
      healthLease: HealthLease(provider, tagB),
    );
    await original.observe(
      provider,
      SourceOperation.list,
      failure: const SourceFailure(httpStatus: 503),
    );
    await original.flush();
    final snapshotPath =
        '${directory.path}${Platform.pathSeparator}${SourceHealthStore.fileName}';
    final originalBytes = await File(snapshotPath).readAsString();
    final originalRows =
        ((jsonDecode(originalBytes) as Map)['data'] as Map)['records'] as List;
    expect(originalRows, hasLength(2));
    expect(
      originalRows.where((row) => (row as Map)['configTag'] == tagB),
      hasLength(1),
    );
    expect(
      originalRows.where((row) => (row as Map)['configTag'] == null),
      hasLength(1),
    );

    final fresh = SourceHealthStore();
    final readGate = Completer<String>();
    final reader = _GatedSnapshotFile(readGate.future);
    final files = _SnapshotReadOverride(snapshotPath, reader);
    try {
      await IOOverrides.runWithIOOverrides(() async {
        final reading = fresh.load();
        try {
          await Future<void>.delayed(Duration.zero);
          expect(
            reader.reads,
            1,
            reason:
                'The fresh store must be blocked inside its initial disk read.',
          );
          expect(readGate.isCompleted, isFalse);
          expect(fresh.historySnapshot(provider).requests, isEmpty);

          fresh.invalidateProvider(provider);
          fresh.setCurrentConfigurations(
            [(id: provider, managed: false, tag: null)],
            retryAllowed: {provider: true},
          );
          readGate.complete(originalBytes);
          await reading;
          await fresh.flush();

          expect(
            fresh.snapshot(provider).requests,
            isEmpty,
            reason: 'The old null-tag disk record must not become current after invalidation.',
          );
          final historical = fresh.historySnapshot(provider).requests;
          expect(historical, hasLength(1));
          expect(
            historical.single.configTag,
            tagB,
            reason:
                'Independently tagged history must survive the delayed read.',
          );
          expect(historical.single.operation, SourceOperation.home);
          final persisted = await DiskCache.read(SourceHealthStore.fileName);
          final persistedRows = (persisted!.data as Map)['records'] as List;
          expect(persistedRows, hasLength(1));
          expect((persistedRows.single as Map)['configTag'], tagB);
          expect((persistedRows.single as Map)['providerId'], provider);
          expect(
            await directory
                .list()
                .where((entry) => entry.path.endsWith('.tmp'))
                .toList(),
            isEmpty,
          );
        } finally {
          if (!readGate.isCompleted) readGate.complete(originalBytes);
          await reading;
          await fresh.flush();
        }
      }, files);
    } finally {
      fresh.dispose();
    }
  });

  test('native success lease envelope preserves the business value', () async {
    final id = SourinCore.debugOpenPendingCall('get_categories');
    final future = SourinCore.debugPendingFuture(id)!;
    SourinCore.debugFeedNativeResult(
      id,
      jsonEncode({
        '_sourin_health': 1,
        'health_lease': {'provider_id': 'lease-source', 'config_tag': tagB},
        'data': [
          {'id': 'movie', 'name': 'Movies'},
        ],
      }),
    );
    expect(await future, [
      {'id': 'movie', 'name': 'Movies'},
    ]);
  });

  test(
    'authoritative managed B reload excludes unversioned old failure',
    () async {
      await expectLater(
        SourceHealthStore.instance.track<void>(
          'lease-source',
          SourceOperation.categories,
          () async => throw SourinCoreException('HTTP 444', 'network'),
        ),
        throwsA(isA<SourinCoreException>()),
      );
      expect(
        SourceHealthStore.instance.snapshot('lease-source').failures,
        hasLength(1),
      );
      SourinCore.debugCallAsyncTransport = (cmd, args) async => [
        {
          'id': 'lease-source',
          'name': 'Lease source',
          'kind': 'tvbox',
          'health_config_managed': true,
          'health_config_tag': tagB,
        },
      ];
      await SourinApi.listProviders();
      expect(
        SourceHealthStore.instance.snapshot('lease-source').failures,
        isEmpty,
        reason: 'Old unversioned evidence is historical, not current managed B evidence',
      );
    },
  );

  test('late list replies neither roll back B nor clear a newer ack', () async {
    const id = 'list-race';
    final tagA = 'tvbox-vod-v1:' + 'a' * 64;
    final store = SourceHealthStore.instance;
    for (final tag in [tagA, tagB]) {
      await store.observe(
        id,
        SourceOperation.search,
        healthLease: HealthLease(id, tag),
      );
    }
    final replies = <Completer<dynamic>>[];
    SourinCore.debugCallAsyncTransport = (cmd, args) {
      expect(cmd, 'list_providers');
      final reply = Completer<dynamic>();
      replies.add(reply);
      return reply.future;
    };
    Object rows(String tag) => [
      {
        'id': id,
        'name': 'Lease source',
        'kind': 'tvbox',
        'health_config_managed': true,
        'health_config_tag': tag,
      },
    ];
    final older = SourinApi.listProviders();
    final newer = SourinApi.listProviders();
    replies[1].complete(rows(tagB));
    expect((await newer).single.healthConfigTag, tagB);
    replies[0].complete(rows(tagA));
    expect((await older).single.healthConfigTag, tagA);
    expect(store.snapshot(id).requests.single.configTag, tagB);

    final beforeAck = SourinApi.listProviders();
    store.invalidateProvider(id);
    replies[2].complete(rows(tagA));
    await beforeAck;
    expect(store.projectionStale(id), isTrue);
    expect(store.snapshot(id).requests, isEmpty);

    final afterAck = SourinApi.listProviders();
    replies[3].complete(rows(tagB));
    await afterAck;
    expect(store.projectionStale(id), isFalse);
    expect(store.snapshot(id).requests.single.configTag, tagB);
    expect(store.historySnapshot(id).requests, hasLength(2));
  });

  test('B issued before A still records when A finishes first', () async {
    final calls = <int>[];
    SourinCore.debugCallAsyncTransport = (cmd, args) {
      final id = SourinCore.debugOpenPendingCall(cmd);
      calls.add(id);
      return SourinCore.debugPendingFuture(id)!;
    };
    final b = SourinApi.getCategories('race-source');
    final a = SourinApi.getCategories('race-source');
    expect(calls, hasLength(2));
    void reply(int id, String letter) => SourinCore.debugFeedNativeResult(
      id,
      jsonEncode({
        '_sourin_health': 1,
        'health_lease': {
          'provider_id': 'race-source',
          'config_tag': 'tvbox-vod-v1:${letter * 64}',
        },
        'data': <Object>[],
      }),
    );
    reply(calls[1], 'a');
    await a;
    reply(calls[0], 'b');
    await b;
    await SourceHealthStore.instance.flush();
    final saved = await DiskCache.read(SourceHealthStore.fileName);
    final records = (saved!.data as Map)['records'] as List;
    expect(
      records.where((r) => (r as Map)['providerId'] == 'race-source'),
      hasLength(2),
      reason: 'Issue tickets must be compared inside the final A/B partition',
    );
  });

  test(
    'persisted A and B partitions retain independent request records',
    () async {
      final key = sha256
          .convert(
            utf8.encode(
              jsonEncode([
                'partition-source',
                SourceOperation.categories.name,
                '',
              ]),
            ),
          )
          .toString();
      final records = [
        for (final letter in ['a', 'b'])
          {
            'providerId': 'partition-source',
            'operation': 'categories',
            'requestKey': key,
            'configTag': 'tvbox-vod-v1:${letter * 64}',
            'checkedAt': letter == 'a' ? 1000 : 2000,
            'succeeded': false,
            'failure': {
              'kind': 'network',
              'httpStatus': letter == 'a' ? 444 : 503,
            },
          },
      ];
      await DiskCache.write(SourceHealthStore.fileName, {
        'schema': 1,
        'records': records,
      });
      final restored = SourceHealthStore();
      await restored.load();
      expect(
        restored.historySnapshot('partition-source').requests,
        hasLength(2),
        reason: 'Same resource in A and B must not overwrite a configuration partition',
      );
      expect(
        restored.snapshot('partition-source').requests,
        isEmpty,
        reason:
            'Persisted leases alone establish history, not current identity',
      );
      restored.setCurrentConfigurations([
        (id: 'partition-source', managed: false, tag: null),
      ]);
      expect(restored.snapshot('partition-source').requests, isEmpty);
      restored.setCurrentConfigurations([
        (id: 'partition-source', managed: true, tag: tagB),
      ]);
      expect(restored.snapshot('partition-source').requests, hasLength(1));
      expect(
        restored
            .snapshot('partition-source')
            .latestFailure!
            .failure!
            .httpStatus,
        503,
      );
      restored.setCurrentConfigurations([
        (id: 'partition-source', managed: true, tag: null),
      ]);
      expect(restored.snapshot('partition-source').requests, isEmpty);
      expect(
        restored.historySnapshot('partition-source').requests,
        hasLength(2),
      );
      restored.dispose();
    },
  );
  test('native failure retains lease and original exception fields', () async {
    final calls = <int>[];
    SourinCore.debugCallAsyncTransport = (cmd, args) {
      expect(args?['with_health_lease'], isTrue);
      final id = SourinCore.debugOpenPendingCall(cmd);
      calls.add(id);
      return SourinCore.debugPendingFuture(id)!;
    };
    final result = SourinApi.getCategories('lease-error');
    final check = expectLater(
      result,
      throwsA(
        isA<SourinCoreException>()
            .having((e) => e.message, 'message', 'HTTP 444')
            .having((e) => e.kind, 'kind', 'unauthorized')
            .having((e) => e.loginKind, 'login_kind', 'fixture-site')
            .having((e) => e.healthLease?.configTag, 'lease', tagB),
      ),
    );
    SourinCore.debugFeedNativeResult(
      calls.single,
      jsonEncode({
        '_sourin_health': 1,
        'health_lease': {'provider_id': 'lease-error', 'config_tag': tagB},
        'error': 'HTTP 444',
        'kind': 'unauthorized',
        'login_kind': 'fixture-site',
      }),
    );
    await check;
    final store = SourceHealthStore.instance;
    store.setCurrentConfigurations([
      (id: 'lease-error', managed: true, tag: tagB),
    ]);
    expect(store.snapshot('lease-error').latestFailure!.configTag, tagB);
    store.invalidateProvider('lease-error');
    expect(store.snapshot('lease-error').requests, isEmpty);
    expect(store.historySnapshot('lease-error').requests, hasLength(1));
    store.setCurrentConfigurations([
      (id: 'lease-error', managed: true, tag: tagB),
    ]);
    expect(
      store.snapshot('lease-error').latestFailure!.failure!.httpStatus,
      444,
      reason:
          'Manual acknowledgement must not erase an already returned B result',
    );
  });

  test(
    'stream startup and terminal failures release the same ticket',
    () async {
      final store = SourceHealthStore.instance;
      final failure = StateError('stream fixture failed');
      SourinApi.debugSearchStreamTransport = (cmd, args, onEvent) {
        expect(cmd, 'search_all_stream');
        expect(args['with_health_lease'], isTrue);
        expect(store.debugActiveTicketCount, 1);
        throw failure;
      };
      expect(
        () => SourinApi.searchAllStream('fixture', (_) => true),
        throwsA(same(failure)),
      );
      expect(store.debugActiveTicketCount, 0);

      final terminal = Completer<void>();
      SourinApi.debugSearchStreamTransport = (cmd, args, onEvent) =>
          terminal.future;
      final stream = SourinApi.searchAllStream('fixture', (_) => true);
      expect(store.debugActiveTicketCount, 1);
      final check = expectLater(stream, throwsA(same(failure)));
      terminal.completeError(failure);
      await check;
      expect(store.debugActiveTicketCount, 0);
    },
  );

  for (final readFails in [false, true]) {
    test(
      readFails
          ? 'snapshot read error stays isolated from a stream with a hit'
          : 'stream with a hit finishes before a blocked snapshot read',
      () async {
        const id = 'stream-lease-source';
        final store = SourceHealthStore.instance;
        final cold = await directory.createTemp('stream-cold-');
        DiskCache.debugResetForTest(cold.path);
        final snapshotPath =
            '${cold.path}${Platform.pathSeparator}${SourceHealthStore.fileName}';
        final readGate = Completer<String>();
        final file = _GatedSnapshotFile(readGate.future);
        final files = _SnapshotReadOverride(snapshotPath, file);
        final terminal = Completer<void>();
        SourinApi.debugSearchStreamTransport = (cmd, args, onEvent) {
          expect(cmd, 'search_all_stream');
          expect(args['with_health_lease'], isTrue);
          expect(
            onEvent({
              'kind': 'hit',
              'provider': id,
              'items': <Object>[],
              '_sourin_health': 1,
              'health_lease': {'provider_id': id, 'config_tag': tagB},
            }),
            isTrue,
          );
          return terminal.future;
        };

        await IOOverrides.runWithIOOverrides(() async {
          final hits = <SearchStreamEvent>[];
          var businessFinished = false;
          final business =
              SourinApi.searchAllStream('fixture', (event) {
                hits.add(event);
                return true;
              }).then<void>((_) {
                businessFinished = true;
              });
          final businessCheck = expectLater(business, completes);
          const emptySnapshot =
              '{"v":1,"at":0,"data":{"schema":1,"records":[]}}';

          try {
            terminal.complete();
            // Drain microtasks while the filesystem gate remains closed.
            await Future<void>.delayed(Duration.zero);
            expect(
              file.reads,
              1,
              reason: 'The actual snapshot read must be blocked',
            );
            expect(hits.single.kind, SearchEventKind.hit);
            expect(hits.single.provider, id);
            expect(hits.single.items, isEmpty);
            expect(businessFinished, isTrue);
            expect(store.debugActiveTicketCount, 1);
            expect(store.historySnapshot(id).requests, isEmpty);
          } finally {
            if (file.reads != 0 && readFails) {
              readGate.completeError(
                FileSystemException('fixture read failure', snapshotPath),
              );
            } else {
              readGate.complete(emptySnapshot);
            }
            await businessCheck;
            await Future<void>.delayed(Duration.zero);
            await store.flush();
          }

          final record = store.historySnapshot(id).requests.single;
          expect(record.configTag, tagB);
          expect(record.operation, SourceOperation.search);
          expect(record.succeeded, isTrue);
          expect(store.debugActiveTicketCount, 0);
        }, files);
      },
    );
  }

  test(
    'conflicting leases in one tracked operation never use last-wins',
    () async {
      SourinCore.debugCallAsyncTransport = (cmd, args) async => {
        '_sourin_health': 1,
        'health_lease': {
          'provider_id': 'conflict-source',
          'config_tag': cmd == 'a' ? 'tvbox-vod-v1:${'a' * 64}' : tagB,
        },
        'data': cmd,
      };
      final store = SourceHealthStore.instance;
      final result = await store.track(
        'conflict-source',
        SourceOperation.home,
        () async {
          expect(await SourinCore.callAsync('a'), 'a');
          return SourinCore.callAsync('b');
        },
      );
      expect(result, 'b');
      expect(store.historySnapshot('conflict-source').requests, isEmpty);
    },
  );
}

// Only the first File for the cold snapshot is intercepted; writes go to disk.
final class _SnapshotReadOverride extends IOOverrides {
  _SnapshotReadOverride(this.snapshotPath, this.reader);

  final String snapshotPath;
  final File reader;
  bool _intercepted = false;

  @override
  File createFile(String path) {
    if (path == snapshotPath && !_intercepted) {
      _intercepted = true;
      return reader;
    }
    return super.createFile(path);
  }
}

class _GatedSnapshotFile implements File {
  _GatedSnapshotFile(this.result);

  final Future<String> result;
  int reads = 0;

  @override
  Future<bool> exists() async => true;

  @override
  Future<String> readAsString({Encoding encoding = utf8}) {
    reads++;
    return result;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

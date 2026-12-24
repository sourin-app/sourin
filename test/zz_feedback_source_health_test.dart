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
  late SourceHealthStore store;
  var tick = 0;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('source-health-');
    DiskCache.debugResetForTest(directory.path);
    store = SourceHealthStore(
      clock: () => DateTime(2026, 11, 21, 8).add(Duration(seconds: tick++)),
    );
    await store.load();
  });
  tearDown(() async {
    SourinCore.debugCallAsyncTransport = null;
    await store.flush();
    await SourceHealthStore.instance.flush();
    store.dispose();
    DiskCache.debugResetForTest();
    await directory.delete(recursive: true);
  });

  test('HTTP facts never persist private request contents', () async {
    await expectLater(
      store.track<void>(
        'fixture-source',
        SourceOperation.list,
        () async => throw SourinCoreException(
          'HTTP 444 https://private.invalid/video?token=do-not-store Cookie=secret',
          'network',
        ),
        resource: 'https://private.invalid/category?token=hidden',
      ),
      throwsA(isA<SourinCoreException>()),
    );
    final failed = store.snapshot('fixture-source').latestFailure!;
    expect(failed.failure!.httpStatus, 444);
    expect(failed.failure!.safeSummary, '源请求返回 HTTP 444');
    await store.flush();
    final disk = await File('${directory.path}/${SourceHealthStore.fileName}')
        .readAsString();
    expect(disk, contains('444'));
    for (final secret in [
      'private.invalid',
      'token=',
      'Cookie=',
      'secret',
      'SourinCoreException',
    ]) {
      expect(disk, isNot(contains(secret)));
    }
  });

  test('query/header code and HTTP-looking path are not response facts', () {
    for (final error in <Object>[
      StateError('GET https://fixture.invalid/path?code=fixture_private_token'),
      SourinCoreException(
        'GET https://fixture.invalid/HTTP404?code=123456',
        'other',
      ),
      SourinCoreException(
        'Cookie: code=123456; session=fixture-private',
        'other',
      ),
      SourinCoreException(
        'Authorization: Bearer fixture-private code=123456',
        'other',
      ),
    ]) {
      final failure = SourceFailure.fromError(error);
      expect(failure.businessCode, isNull);
      expect(failure.httpStatus, isNull);
      expect(failure.toJson(), isNot(contains('businessCode')));
    }
    final real = SourceFailure.fromError(
      SourinCoreException(
        'HTTP 444 https://fixture.invalid/path?code=private-token',
        'network',
      ),
    );
    expect(real.httpStatus, 444);
    expect(real.businessCode, isNull);
  });

  test('typed parse failures retain a safe reason after persistence', () {
    final failure = SourceFailure.fromError(
      SourinCoreException(
        'class:null https://fixture.invalid/?token=private-fixture Cookie: private',
        'parse',
      ),
    );
    expect(failure.kind, 'parse');
    final restored = SourceFailure.fromJson(failure.toJson())!;
    expect(restored.kind, 'parse');
    expect(restored.safeSummary, '源返回的数据格式无法解析，可重试或更新源配置');
    expect(failure.toJson().toString(), isNot(contains('private')));
    expect(SourceFailure.fromError(StateError('parse: class:null')).kind, 'other');
  });

  test('parenthesized source business codes remain visible after reopening', () async {
    for (final delimiters in [('（', '）'), ('(', ')')]) {
      final failure = SourceFailure.fromError(SourinCoreException(
        '星芽上游拒绝请求${delimiters.$1}code=2010007${delimiters.$2}，请稍后重试',
        'network',
      ));
      expect(failure.businessCode, '2010007');
      expect(failure.safeSummary, '源返回错误码 2010007');
    }
    await expectLater(
      store.track<void>('xingya-fixture', SourceOperation.detail, () async {
        throw SourinCoreException('星芽上游拒绝请求（code=2010007），请稍后重试', 'network');
      }, resource: '26557'),
      throwsA(isA<SourinCoreException>()),
    );
    await store.flush();
    final reopened = SourceHealthStore();
    await reopened.load();
    expect(reopened.snapshot('xingya-fixture').latestFailure!.failure!.safeSummary,
        '源返回错误码 2010007');
    reopened.dispose();
    for (final raw in [
      'GET https://fixture.invalid/(code=2010007)',
      'Cookie: session=fixture-private（code=2010007）',
      'Authorization: Bearer fixture-private(code=2010007)',
      'source_code=2010007',
      '(code=2010007suffix)',
      '(code=1234567890123)',
    ]) {
      expect(SourceFailure.fromError(SourinCoreException(raw, 'network')).businessCode,
          isNull, reason: raw);
    }
  });

  test(
    'another category success cannot erase an unresolved category failure',
    () async {
      await expectLater(
        store.track<void>(
          'fixture-source',
          SourceOperation.list,
          () async => throw SourinCoreException('HTTP 403', 'network'),
          resource: 'category-a',
        ),
        throwsA(isA<SourinCoreException>()),
      );
      expect(
        await store.track(
          'fixture-source',
          SourceOperation.list,
          () async => <String>[],
          resource: 'category-b',
        ),
        isEmpty,
      );
      expect(store.snapshot('fixture-source').failures, hasLength(1));
      await store.track(
        'fixture-source',
        SourceOperation.list,
        () async => <String>[],
        resource: 'category-a',
      );
      expect(store.snapshot('fixture-source').failures, isEmpty);
      expect(store.snapshot('fixture-source').lastSuccessAt, isNotNull);
    },
  );

  test('stale failure cannot overwrite a newer successful response', () async {
    final older = Completer<int>();
    final newer = Completer<int>();
    final first = store.track(
      'fixture-source',
      SourceOperation.home,
      () => older.future,
    );
    final errorCheck = expectLater(first, throwsA(isA<SourinCoreException>()));
    await Future<void>.value();
    final second = store.track(
      'fixture-source',
      SourceOperation.home,
      () => newer.future,
    );
    await Future<void>.value();
    newer.complete(2);
    expect(await second, 2);
    older.completeError(SourinCoreException('HTTP 444', 'network'));
    await errorCheck;
    expect(store.snapshot('fixture-source').failures, isEmpty);
    expect(store.snapshot('fixture-source').requests.single.succeeded, isTrue);
  });

  test('cancellation is not a source failure', () async {
    await expectLater(
      store.track<void>(
        'fixture-source',
        SourceOperation.resolve,
        () async => throw SourinCoreException('cancelled', 'cancelled'),
      ),
      throwsA(isA<SourinCoreException>()),
    );
    expect(store.snapshot('fixture-source').requests, isEmpty);
  });

  test('business failure and legitimate empty result are distinct', () async {
    await expectLater(
      store.track<void>(
        'fixture-source',
        SourceOperation.home,
        () async =>
            throw SourinCoreException('上游返回 code=100002；未取得可用结果', 'other'),
      ),
      throwsA(isA<SourinCoreException>()),
    );
    expect(
      store.snapshot('fixture-source').latestFailure!.failure!.businessCode,
      '100002',
    );
    await store.track(
      'fixture-source',
      SourceOperation.home,
      () async => <String>[],
    );
    expect(store.snapshot('fixture-source').failures, isEmpty);
    expect(store.snapshot('fixture-source').requests.single.succeeded, isTrue);
  });

  test(
    'semantic failure records facts without changing returned results',
    () async {
      final result = await store.track<List<String>>(
        'fixture-source',
        SourceOperation.resolve,
        () async => <String>[],
        failureOf: (items) =>
            items.isEmpty ? const SourceFailure(kind: 'no_playable') : null,
      );
      expect(result, isEmpty);
      expect(
        store.snapshot('fixture-source').latestFailure!.failure!.safeSummary,
        '本次未返回可播放地址',
      );
    },
  );

  test('actual atomic snapshots survive reopening the store', () async {
    await expectLater(
      store.track<void>(
        'fixture-source',
        SourceOperation.detail,
        () async => throw SourinCoreException('HTTP 404', 'not_found'),
        resource: 'item',
      ),
      throwsA(isA<SourinCoreException>()),
    );
    await store.flush();
    final reopened = SourceHealthStore();
    await reopened.load();
    expect(
      reopened.snapshot('fixture-source').latestFailure!.operation,
      SourceOperation.detail,
    );
    expect(
      reopened.snapshot('fixture-source').latestFailure!.failure!.httpStatus,
      404,
    );
    reopened.dispose();
  });

  test('real provider-home API entry records its transport failure', () async {
    final calls = <String>[];
    SourinCore.debugCallAsyncTransport = (command, args) async {
      calls.add(command);
      expect(args!['provider'], 'fixture-provider-home');
      throw SourinCoreException('HTTP 444', 'network');
    };
    await expectLater(
      SourinApi.getProviderHome('fixture-provider-home'),
      throwsA(isA<SourinCoreException>()),
    );
    expect(calls, ['get_provider_home']);
    final health = SourceHealthStore.instance.snapshot('fixture-provider-home');
    expect(health.latestFailure!.operation, SourceOperation.home);
    expect(health.latestFailure!.failure!.httpStatus, 444);
  });

  test(
    'snapshot loading ignores arbitrary display text and malformed records',
    () async {
      final key = List.filled(64, '0').join();
      await DiskCache.write(SourceHealthStore.fileName, {
        'schema': 1,
        'records': [
          {
            'providerId': 'fixture-source',
            'operation': 'home',
            'requestKey': key,
            'checkedAt': 1,
            'succeeded': false,
            'failure': {
              'httpStatus': 444,
              'kind': 'other',
              'safeSummary': 'private-secret',
            },
          },
          {
            'providerId': 'fixture-source',
            'requestKey': '../bad',
            'checkedAt': 2,
          },
        ],
      });
      final reopened = SourceHealthStore();
      await reopened.load();
      final records = reopened.snapshot('fixture-source').requests;
      expect(records, hasLength(1));
      expect(records.single.failure!.safeSummary, '源请求返回 HTTP 444');
      reopened.dispose();
    },
  );
  test('advisory snapshot IO never delays the actual source request', () async {
    await DiskCache.write(SourceHealthStore.fileName, {
      'schema': 1,
      'records': [],
    });
    final fresh = SourceHealthStore();
    var began = false;
    final result = fresh.track('fixture-source', SourceOperation.home, () {
      began = true;
      return Future.value(7);
    });
    expect(began, isTrue);
    expect(await result, 7);
    await fresh.flush();
    fresh.dispose();
  });

  test('configuration edit rejects a late failure from the previous provider epoch', () async {
    final old = Completer<int>();
    final pending = store.track(
      'fixture-source',
      SourceOperation.detail,
      () => old.future,
    );
    final rejected = expectLater(pending, throwsA(isA<SourinCoreException>()));
    store.invalidateProvider('fixture-source');
    old.completeError(SourinCoreException('HTTP 403', 'network'));
    await rejected;
    expect(store.snapshot('fixture-source').requests, isEmpty);
  });
  test(
    'a fast failure preserves known last-success history loaded afterwards',
    () async {
      await store.track(
        'fixture-source',
        SourceOperation.detail,
        () async => 1,
        resource: 'same-item',
      );
      final known = store.snapshot('fixture-source').lastSuccessAt;
      await store.flush();
      final now = DateTime(2026, 11, 21, 9);
      final fresh = SourceHealthStore(clock: () => now);
      await expectLater(
        fresh.track<void>(
          'fixture-source',
          SourceOperation.detail,
          () async => throw SourinCoreException('HTTP 403', 'network'),
          resource: 'same-item',
        ),
        throwsA(isA<SourinCoreException>()),
      );
      await fresh.flush();
      final latest = fresh.snapshot('fixture-source').latestFailure!;
      expect(latest.checkedAt, now);
      expect(latest.failure!.httpStatus, 403);
      expect(latest.lastSuccessAt, known);
      fresh.dispose();
    },
  );

  test(
    'real episode API entry records its failed operation without leaking ids',
    () async {
      SourinCore.debugCallAsyncTransport = (command, args) async {
        expect(command, 'get_episodes');
        expect(args!['source_code'], 'fixture-line');
        throw SourinCoreException('HTTP 403', 'network');
      };
      await expectLater(
        SourinApi.getEpisodes(
          'fixture-episodes',
          'fixture-item',
          'fixture-line',
        ),
        throwsA(isA<SourinCoreException>()),
      );
      final status = SourceHealthStore.instance
          .snapshot('fixture-episodes')
          .latestFailure!;
      expect(status.operation, SourceOperation.episodes);
      expect(status.failure!.httpStatus, 403);
      expect(status.toJson().toString(), isNot(contains('fixture-item')));
    },
  );

  test('search observation distinguishes empty success and ignores abandoned batches', () async {
    await store.observe(
      'fixture-source',
      SourceOperation.search,
      failure: const SourceFailure(httpStatus: 444),
    );
    expect(store.snapshot('fixture-source').latestFailure, isNotNull);
    await store.observe(
      'fixture-source',
      SourceOperation.search,
      failure: const SourceFailure(httpStatus: 403),
      isCurrent: () => false,
    );
    expect(
      store.snapshot('fixture-source').latestFailure!.failure!.httpStatus,
      444,
    );
    await store.observe('fixture-source', SourceOperation.search);
    expect(store.snapshot('fixture-source').failures, isEmpty);
  });

  for (final errorKind in ['parse', 'network']) {
    test('typed search failure $errorKind survives health persistence and recovery', () async {
      final health = SourceHealthStore.instance;
      await health.load();
      const id = 'typed-search-source';
      var reason = '上游响应错误 private-response Cookie: private-token';
      SourinApi.debugSearchStreamTransport = (_, __, onEvent) async {
        onEvent({'kind': 'miss', 'provider': id, 'reason': reason, 'error_kind': errorKind});
      };
      try {
        Future<void> search(bool accept) async {
          await SourinApi.searchAllStream('private keyword', (_) => accept);
          await Future<void>.delayed(Duration.zero);
          await health.flush();
        }
        await search(true);
        final failed = health.snapshot(id).latestFailure!;
        expect(failed.failure!.kind, errorKind);
        final reopened = SourceHealthStore();
        try {
          await reopened.load();
          expect(reopened.snapshot(id).latestFailure!.failure!.kind, errorKind);
        } finally { reopened.dispose(); }
        final disk = await File('${directory.path}/${SourceHealthStore.fileName}').readAsString();
        expect(disk, isNot(contains('private-response')));
        expect(disk, isNot(contains('private-token')));
        expect(disk, isNot(contains('private keyword')));
        reason = '';
        await search(false);
        expect(health.snapshot(id).latestFailure, same(failed));
        await search(true);
        expect(health.snapshot(id).failures, isEmpty);
        expect(health.snapshot(id).requests.single.succeeded, isTrue);
        expect(health.debugActiveTicketCount, 0);
      } finally { SourinApi.debugSearchStreamTransport = null; }
    });
  }

  for (final emptyReason in ['', null]) {
    test('real search API records empty miss reason $emptyReason as success', () async {
      final health = SourceHealthStore.instance;
      // Search intentionally finishes before diagnostic IO. Establish the
      // snapshot before asserting immediate records; cold IO has separate tests.
      await health.load();
      const id = 'empty-search-source';
      var failure = true;
      SourinApi.debugSearchStreamTransport = (command, args, onEvent) async {
        expect(command, 'search_all_stream');
        onEvent({
          'kind': 'miss', 'provider': id,
          'reason': failure ? 'HTTP 503' : emptyReason,
        });
      };
      try {
        Future<void> search(bool accept) async {
          await SourinApi.searchAllStream('private keyword', (_) => accept);
          await Future<void>.delayed(Duration.zero);
          await health.flush();
        }
        await search(true);
        final failed = health.snapshot(id).latestFailure!;
        expect(failed.failure!.httpStatus, 503);
        failure = false;
        await search(false);
        expect(health.snapshot(id).latestFailure, same(failed),
          reason: 'An abandoned empty response must not clear the failure');
        await search(true);
        final record = health.snapshot(id).requests.single;
        expect(record.succeeded, isTrue);
        expect(record.failure, isNull);
        expect(health.snapshot(id).latestFailure, isNull);
        expect(record.lastSuccessAt, isNotNull);
        expect(health.debugActiveTicketCount, 0);
        final reopened = SourceHealthStore();
        try {
          await reopened.load();
          expect(reopened.snapshot(id).requests.single.succeeded, isTrue);
        } finally {
          reopened.dispose();
        }
      } finally {
        SourinApi.debugSearchStreamTransport = null;
      }
    });
  }

  test(
    'snapshot merge prunes the combined live and persisted records',
    () async {
      await DiskCache.write(SourceHealthStore.fileName, {
        'schema': 1,
        'records': List.generate(
          2048,
          (i) => {
            'providerId': 'bounded-source',
            'operation': 'detail',
            'requestKey': i.toRadixString(16).padLeft(64, '0'),
            'checkedAt': i + 1,
            'succeeded': true,
          },
        ),
      });
      final fresh = SourceHealthStore(clock: () => DateTime(2026, 11, 21));
      try {
        // Let the real asynchronous file read race a fast current request.
        await fresh.track(
          'bounded-source',
          SourceOperation.detail,
          () async => 1,
          resource: 'new-current-item',
        );
        await fresh.load();
        await fresh.flush();
        final records = fresh.snapshot('bounded-source').requests;
        expect(records, hasLength(2048));
        expect(
          records.where((r) => r.requestKey == List.filled(64, '0').join()),
          isEmpty,
        );
        expect(records.where((r) => r.checkedAt.year == 2026), hasLength(1));
        final reopened = SourceHealthStore();
        try {
          await reopened.load();
          expect(reopened.snapshot('bounded-source').requests, hasLength(2048));
          expect(
            reopened
                .snapshot('bounded-source')
                .requests
                .where((r) => r.checkedAt.year == 2026),
            hasLength(1),
          );
        } finally {
          reopened.dispose();
        }
      } finally {
        fresh.dispose();
      }
    },
  );

  test(
    'HTTP replacement invalidates acknowledged identity and late old replies',
    () async {
      final health = SourceHealthStore.instance;
      await health.observe(
        'fixture-http',
        SourceOperation.home,
        failure: const SourceFailure(httpStatus: 444),
      );
      await health.observe(
        'fixture-unrelated',
        SourceOperation.home,
        failure: const SourceFailure(httpStatus: 403),
      );
      final old = Completer<int>();
      final pending = health.track(
        'fixture-http',
        SourceOperation.detail,
        () => old.future,
      );
      final rejection = expectLater(
        pending,
        throwsA(isA<SourinCoreException>()),
      );
      SourinCore.debugCallAsyncTransport = (command, args) async {
        expect(command, 'install_http_provider');
        expect(args!['base_url'], 'https://fixture.invalid/reconfigured');
        return {'id': 'fixture-http', 'name': 'Fixture HTTP'};
      };
      final manifest = await SourinApi.installHttpProvider(
        'https://fixture.invalid/reconfigured',
      );
      expect(manifest.id, 'fixture-http');
      final immediatelyAfterSave = health
          .snapshot('fixture-http')
          .requests
          .toList();
      old.completeError(SourinCoreException('HTTP 444', 'network'));
      await rejection;
      await health.flush();
      expect(immediatelyAfterSave, isEmpty);
      expect(health.snapshot('fixture-http').requests, isEmpty);
      expect(health.snapshot('fixture-unrelated').failures, hasLength(1));
    },
  );

  test('failed HTTP replacement preserves existing health', () async {
    final health = SourceHealthStore.instance;
    await health.observe(
      'fixture-http',
      SourceOperation.home,
      failure: const SourceFailure(httpStatus: 444),
    );
    SourinCore.debugCallAsyncTransport = (_, __) async =>
        throw SourinCoreException('HTTP 403', 'network');
    await expectLater(
      SourinApi.installHttpProvider('https://fixture.invalid/failed'),
      throwsA(isA<SourinCoreException>()),
    );
    expect(
      health.snapshot('fixture-http').latestFailure!.failure!.httpStatus,
      444,
    );
  });

  test(
    'TVBox import invalidates imported providers but not skipped entries',
    () async {
      final health = SourceHealthStore.instance;
      for (final id in ['fixture-imported', 'fixture-skipped']) {
        await health.observe(
          id,
          SourceOperation.home,
          failure: const SourceFailure(httpStatus: 444),
        );
      }
      SourinCore.debugCallAsyncTransport = (command, args) async {
        expect(command, 'import_tvbox_config');
        return {
          'imported': [
            {'id': 'fixture-imported', 'name': 'Imported'},
          ],
          'skipped': [
            {
              'id': 'fixture-skipped',
              'name': 'Skipped',
              'reason': 'probe failed',
            },
          ],
        };
      };
      await SourinApi.importTvboxConfig('{"sites":[]}');
      expect(health.snapshot('fixture-imported').requests, isEmpty);
      expect(health.snapshot('fixture-skipped').failures, hasLength(1));
    },
  );

  test(
    'TVBox update invalidates only actually applied provider changes',
    () async {
      final health = SourceHealthStore.instance;
      for (final id in [
        'added',
        'changed',
        'deleted',
        'removed',
        'failed',
        'not-applied',
        'unrelated',
      ]) {
        await health.observe(
          'fixture-$id',
          SourceOperation.home,
          failure: const SourceFailure(httpStatus: 444),
        );
      }
      SourinCore.debugCallAsyncTransport = (command, args) async {
        expect(command, 'update_tvbox_source');
        expect(args!['id'], 'fixture-parent');
        return {
          'updated': true,
          for (final kind in [
            'added',
            'changed',
            'deleted',
            'removed',
            'failed',
            'notApplied',
          ])
            kind: [
              {
                'id': 'fixture-${kind == 'notApplied' ? 'not-applied' : kind}',
                'name': kind,
              },
            ],
        };
      };
      await SourinApi.updateTvboxSource('fixture-parent');
      for (final id in ['added', 'changed', 'deleted']) {
        expect(health.snapshot('fixture-$id').requests, isEmpty, reason: id);
      }
      for (final id in ['removed', 'failed', 'not-applied', 'unrelated']) {
        expect(
          health.snapshot('fixture-$id').failures,
          hasLength(1),
          reason: id,
        );
      }
    },
  );

  test(
    'TVBox no-op and failed update retain existing provider health',
    () async {
      final health = SourceHealthStore.instance;
      await health.observe(
        'fixture-retained',
        SourceOperation.home,
        failure: const SourceFailure(httpStatus: 444),
      );
      SourinCore.debugCallAsyncTransport = (_, __) async => {'updated': false};
      await SourinApi.updateTvboxSource('fixture-retained');
      expect(health.snapshot('fixture-retained').failures, hasLength(1));
      SourinCore.debugCallAsyncTransport = (_, __) async =>
          throw SourinCoreException('HTTP 403', 'network');
      await expectLater(
        SourinApi.updateTvboxSource('fixture-retained'),
        throwsA(isA<SourinCoreException>()),
      );
      expect(
        health.snapshot('fixture-retained').latestFailure!.failure!.httpStatus,
        444,
      );
    },
  );

  final jsMutations =
      <
        ({
          String name,
          String command,
          Object response,
          Future<Object> Function(String provider) apply,
        })
      >[
        (
          name: 'JS update',
          command: 'update_plugin_from_source',
          response: {'updated': true, 'version': '2.0', 'file': 'fixture.js'},
          apply: (provider) => SourinApi.updatePluginFromSource(provider),
        ),
        (
          name: 'JS rollback',
          command: 'rollback_plugin',
          response: {
            'rolledBack': true,
            'version': '1.0',
            'file': 'fixture.js',
          },
          apply: (provider) => SourinApi.rollbackPlugin(provider, '1.0'),
        ),
        (
          name: 'JS config save',
          command: 'plugin_config_set',
          response: 1,
          apply: (provider) => SourinApi.pluginConfigSet(provider, {
            'endpoint': 'https://fixture.invalid/new-api',
          }),
        ),
      ];
  for (final mutation in jsMutations) {
    test(
      '${mutation.name} invalidates health and fences a real old API reply',
      () async {
        const provider = 'fixture-js-edited';
        final health = SourceHealthStore.instance;
        await health.observe(
          provider,
          SourceOperation.home,
          failure: const SourceFailure(httpStatus: 444),
        );
        await health.observe(
          'fixture-unrelated-js',
          SourceOperation.home,
          failure: const SourceFailure(httpStatus: 403),
        );
        final oldReply = Completer<dynamic>();
        SourinCore.debugCallAsyncTransport = (command, args) async {
          if (command == 'get_detail') {
            expect(args!['provider'], provider);
            if (args['id'] == 'held-before-edit') return oldReply.future;
            expect(args['id'], 'after-edit');
            return {'id': '$provider:after-edit', 'title': 'Fresh detail'};
          }
          expect(command, mutation.command);
          expect(args!['id'], provider);
          if (command == 'rollback_plugin') {
            expect(args['version'], '1.0');
          } else if (command == 'plugin_config_set') {
            expect(args['values'], {
              'endpoint': 'https://fixture.invalid/new-api',
            });
          }
          return mutation.response;
        };
        final oldRequest = SourinApi.getDetail(provider, 'held-before-edit');
        final oldRejected = expectLater(
          oldRequest,
          throwsA(isA<SourinCoreException>()),
        );
        await mutation.apply(provider);
        final afterAcknowledgement = health
            .snapshot(provider)
            .requests
            .toList();
        final fresh = await SourinApi.getDetail(provider, 'after-edit');
        oldReply.completeError(SourinCoreException('HTTP 444', 'network'));
        await oldRejected;
        await health.flush();

        expect(fresh.title, 'Fresh detail');
        expect(afterAcknowledgement, isEmpty);
        final current = health.snapshot(provider);
        expect(current.requests, hasLength(1));
        expect(current.requests.single.operation, SourceOperation.detail);
        expect(current.requests.single.succeeded, isTrue);
        expect(current.failures, isEmpty);
        expect(health.snapshot('fixture-unrelated-js').failures, hasLength(1));
      },
    );

    test(
      '${mutation.name} failure preserves health and the old request',
      () async {
        const provider = 'fixture-js-retained';
        final health = SourceHealthStore.instance;
        await health.observe(
          provider,
          SourceOperation.home,
          failure: const SourceFailure(httpStatus: 444),
        );
        final oldReply = Completer<dynamic>();
        SourinCore.debugCallAsyncTransport = (command, args) async {
          expect(
            args!['id'],
            command == 'get_detail' ? 'held-before-edit' : provider,
          );
          if (command == 'get_detail') return oldReply.future;
          expect(command, mutation.command);
          throw SourinCoreException('HTTP 403', 'network');
        };
        final oldRequest = SourinApi.getDetail(provider, 'held-before-edit');
        final oldRejected = expectLater(
          oldRequest,
          throwsA(isA<SourinCoreException>()),
        );
        await expectLater(
          mutation.apply(provider),
          throwsA(isA<SourinCoreException>()),
        );
        final afterFailure = health.snapshot(provider).requests.toList();
        oldReply.completeError(SourinCoreException('HTTP 403', 'network'));
        await oldRejected;
        await health.flush();

        expect(afterFailure, hasLength(1));
        expect(afterFailure.single.failure!.httpStatus, 444);
        final retained = health.snapshot(provider).requests;
        expect(retained, hasLength(2));
        expect(
          retained
              .singleWhere((r) => r.operation == SourceOperation.home)
              .failure!
              .httpStatus,
          444,
        );
        expect(
          retained
              .singleWhere((r) => r.operation == SourceOperation.detail)
              .failure!
              .httpStatus,
          403,
        );
      },
    );
  }

  test('JS unchanged update and zero config writes retain health', () async {
    const provider = 'fixture-js-unchanged';
    final health = SourceHealthStore.instance;
    await health.observe(
      provider,
      SourceOperation.home,
      failure: const SourceFailure(httpStatus: 444),
    );
    SourinCore.debugCallAsyncTransport = (command, args) async {
      expect(args!['id'], provider);
      if (command == 'update_plugin_from_source') return {'updated': false};
      expect(command, 'plugin_config_set');
      return 0;
    };
    final unchanged = await SourinApi.updatePluginFromSource(provider);
    final afterUpdate = health.snapshot(provider).requests.toList();
    final written = await SourinApi.pluginConfigSet(provider, {});
    expect(unchanged.updated, isFalse);
    expect(written, 0);
    expect(afterUpdate, hasLength(1));
    expect(health.snapshot(provider).requests, hasLength(1));
    expect(health.snapshot(provider).latestFailure!.failure!.httpStatus, 444);
  });

  test('history eviction does not cancel an in-flight retry ticket', () async {
    const provider = 'bounded-retry';
    const resource = 'oldest-known-item';
    final retryKey = sha256
        .convert(
          utf8.encode(
            jsonEncode([provider, SourceOperation.detail.name, resource]),
          ),
        )
        .toString();
    await DiskCache.write(SourceHealthStore.fileName, {
      'schema': 1,
      'records': List.generate(
        2048,
        (i) => {
          'providerId': provider,
          'operation': 'detail',
          'requestKey': i == 0
              ? retryKey
              : i.toRadixString(16).padLeft(64, '0'),
          'checkedAt': i + 1,
          'succeeded': true,
        },
      ),
    });
    final fresh = SourceHealthStore(clock: () => DateTime(2026, 11, 21));
    try {
      await fresh.load();
      final response = Completer<int>();
      final retry = fresh.track(
        provider,
        SourceOperation.detail,
        () => response.future,
        resource: resource,
      );
      await fresh.track(
        provider,
        SourceOperation.detail,
        () async => 2,
        resource: 'new-resource-triggering-eviction',
      );
      final afterEviction = fresh.snapshot(provider).requests.toList();
      response.complete(3);
      expect(await retry, 3);
      await fresh.flush();
      expect(afterEviction, hasLength(2048));
      expect(afterEviction.where((r) => r.requestKey == retryKey), isEmpty);
      final updated = fresh.snapshot(provider).requests;
      expect(updated, hasLength(2048));
      final current = updated.where((r) => r.requestKey == retryKey);
      expect(
        current,
        hasLength(1),
        reason: 'eviction is not request cancellation',
      );
      expect(current.single.checkedAt, DateTime(2026, 11, 21));
      expect(current.single.succeeded, isTrue);
    } finally {
      fresh.dispose();
    }
  });

  test(
    'activeFailure suppresses cross-operation historical failures after recovery window while keeping same-batch and same-operation failures',
    () async {
      var now = DateTime(2026, 12, 23, 12, 0);
      final timed = SourceHealthStore(clock: () => now);
      try {
        await timed.load();
        await expectLater(
          timed.track<void>(
            'recovery-source',
            SourceOperation.resolve,
            () async => throw SourinCoreException('HTTP 444', 'network'),
            resource: 'ep-1',
          ),
          throwsA(isA<SourinCoreException>()),
        );
        // Same-batch different-operation success (within 5 min): keep surfacing.
        now = now.add(const Duration(seconds: 3));
        await timed.track<void>(
          'recovery-source',
          SourceOperation.search,
          () async {},
        );
        expect(timed.snapshot('recovery-source').activeFailure, isNotNull);

        // Later cross-operation success (after 5 min): suppress card red alert.
        now = now.add(const Duration(minutes: 10));
        await timed.track<void>(
          'recovery-source',
          SourceOperation.search,
          () async {},
        );
        final snap = timed.snapshot('recovery-source');
        expect(snap.activeFailure, isNull);
        expect(snap.latestFailure?.operation, SourceOperation.resolve);

        // Failure older than 24h is marked stale.
        now = now.add(const Duration(hours: 25));
        expect(timed.isFailureStale(snap.latestFailure!), isTrue);

        // Manual clear removes all records for the provider.
        timed.clearProvider('recovery-source');
        expect(timed.snapshot('recovery-source').requests, isEmpty);
      } finally {
        await timed.flush();
        timed.dispose();
      }
    },
  );

  test('proxy configuration changes invalidate affected provider health records', () async {
    SourinCore.debugCallAsyncTransport = (command, args) async => true;
    await SourceHealthStore.instance.load();
    await expectLater(
      SourceHealthStore.instance.track<void>(
        'proxy-src-a',
        SourceOperation.categories,
        () async => throw SourinCoreException('HTTP 444', 'network'),
      ),
      throwsA(isA<SourinCoreException>()),
    );
    await expectLater(
      SourceHealthStore.instance.track<void>(
        'proxy-src-b',
        SourceOperation.categories,
        () async => throw SourinCoreException('HTTP 444', 'network'),
      ),
      throwsA(isA<SourinCoreException>()),
    );

    await SourinApi.clearProxyConfig('proxy-src-a');
    expect(SourceHealthStore.instance.snapshot('proxy-src-a').requests, isEmpty);
    expect(SourceHealthStore.instance.snapshot('proxy-src-b').latestFailure, isNotNull);

    await SourinApi.clearProxyConfig(SourinApi.globalProxyProvider);
    expect(SourceHealthStore.instance.snapshot('proxy-src-b').requests, isEmpty);
  });
}

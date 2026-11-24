import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_health.dart';

// Dart/FFI envelope and real diagnostic persistence only; not product acceptance.
void main() {
  late Directory scratch;
  late SourceHealthStore store;
  const provider = 'former-managed-now-unmanaged';
  final oldTag = 'tvbox-vod-v1:${'a' * 64}';
  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('unmanaged-invalidation-');
    DiskCache.debugResetForTest(scratch.path);
    store = SourceHealthStore();
    await store.load();
  });
  tearDown(() async {
    SourinCore.debugCallAsyncTransport = null;
    await store.flush();
    store.dispose();
    DiskCache.debugResetForTest();
    await scratch.delete(recursive: true);
  });

  test(
    'unversioned stored result stays invalid after unmanaged reload',
    () async {
      await store.observe(
        provider,
        SourceOperation.home,
        healthLease: HealthLease(provider, oldTag),
      );
      void accept() => store.setCurrentConfigurations(
        [(id: provider, managed: false, tag: null)],
        retryAllowed: {provider: true},
      );
      accept();
      await store.observe(provider, SourceOperation.list);
      expect(store.snapshot(provider).requests, hasLength(1));
      store.invalidateProvider(provider);
      accept();
      expect(
        store.snapshot(provider).requests,
        isEmpty,
        reason: 'A configuration reload must not revive invalidated unversioned health.',
      );
      expect(store.historySnapshot(provider).requests.single.configTag, oldTag);
    },
  );

  test('late stream observation retains its original issue ticket', () async {
    await store.observe(
      provider,
      SourceOperation.home,
      healthLease: HealthLease(provider, oldTag),
    );
    void accept() => store.setCurrentConfigurations(
      [(id: provider, managed: false, tag: null)],
      retryAllowed: {provider: true},
    );
    accept();
    final ticket = store.issueTicket();
    try {
      store.invalidateProvider(provider);
      accept();
      await store.observe(
        provider,
        SourceOperation.search,
        issueTicket: ticket,
      );
      expect(
        store.snapshot(provider).requests,
        isEmpty,
        reason: 'A late stream callback still belongs to the request issued before invalidation.',
      );
      expect(store.historySnapshot(provider).requests.single.configTag, oldTag);
      await store.observe(
        provider,
        SourceOperation.categories,
        issueTicket: ticket,
        healthLease: HealthLease(provider, oldTag),
      );
      expect(
        store.historySnapshot(provider).requests,
        hasLength(2),
        reason: 'A tagged reply retains its immutable historical owner.',
      );
      final freshTicket = store.issueTicket();
      try {
        await store.observe(
          provider,
          SourceOperation.search,
          issueTicket: freshTicket,
        );
        expect(
          store.snapshot(provider).requests.single.operation,
          SourceOperation.search,
        );
      } finally {
        store.releaseTicket(freshTicket);
      }
    } finally {
      store.releaseTicket(ticket);
    }
  });

  for (final failed in [false, true]) {
    test(
      'late unversioned ${failed ? 'failure' : 'success'} cannot cross invalidation with tagged history',
      () async {
        await store.observe(
          provider,
          SourceOperation.home,
          healthLease: HealthLease(provider, oldTag),
        );
        void accept() => store.setCurrentConfigurations(
          [(id: provider, managed: false, tag: null)],
          retryAllowed: {provider: true},
        );
        accept();
        final reply = Completer<dynamic>();
        SourinCore.debugCallAsyncTransport = (_, args) {
          expect(args!['with_health_lease'], isTrue);
          return reply.future;
        };
        var leaseObserved = false;
        final pending = store.track<dynamic>(
          provider,
          SourceOperation.list,
          () => SourinCore.callAsync('get_list', {'provider': provider}),
          onHealthLease: (lease) {
            leaseObserved = true;
            expect(lease, isNull);
          },
        );
        final completionCheck = failed
            ? expectLater(pending, throwsA(isA<SourinCoreException>()))
            : expectLater(pending, completion(isEmpty));
        store.invalidateProvider(provider);
        accept();
        reply.complete({
          '_sourin_health': 1,
          'health_lease': null,
          if (failed) 'error': 'HTTP 503',
          if (failed) 'kind': 'network',
          if (!failed) 'data': <Object>[],
        });
        await completionCheck;
        expect(leaseObserved, isTrue);
        expect(
          store.snapshot(provider).requests,
          isEmpty,
          reason: 'A reply issued before invalidation is not current health.',
        );
        expect(
          store.historySnapshot(provider).requests.single.configTag,
          oldTag,
        );
        await store.flush();
        final disk = await DiskCache.read(SourceHealthStore.fileName);
        final records = (disk!.data as Map)['records'] as List;
        expect(records, hasLength(1));
        expect((records.single as Map)['configTag'], oldTag);
      },
    );
  }
}

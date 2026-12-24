import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_health.dart';

// Production health store, FFI envelope decoding, and disk persistence.
// These component checks do not replace packaged Windows UI acceptance.
void main() {
  const provider = 'configuration-roundtrip';
  final tagA = 'tvbox-vod-v1:${'a' * 64}';
  final tagB = 'tvbox-vod-v1:${'b' * 64}';
  late Directory scratch;
  late SourceHealthStore store;

  void accept(String tag) => store.setCurrentConfigurations(
    [(id: provider, managed: true, tag: tag)],
    retryAllowed: {provider: true},
  );

  Map<String, Object?> reply(String tag, {bool failed = false}) => {
    '_sourin_health': 1,
    'health_lease': {'provider_id': provider, 'config_tag': tag},
    if (failed) 'error': 'HTTP 503',
    if (failed) 'kind': 'network',
    if (!failed) 'data': <Object>[],
  };

  Future<dynamic> request() => store.track<dynamic>(
    provider,
    SourceOperation.categories,
    () => SourinCore.callAsync('get_categories', {'provider': provider}),
  );

  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('health-roundtrip-');
    DiskCache.debugResetForTest(scratch.path);
    store = SourceHealthStore();
    await store.load();
    accept(tagA);
  });
  tearDown(() async {
    SourinCore.debugCallAsyncTransport = null;
    await store.flush();
    store.dispose();
    DiskCache.debugResetForTest();
    await scratch.delete(recursive: true);
  });

  for (final acknowledged in [false, true]) {
    for (final stream in [false, true]) {
      for (final failed in [false, true]) {
        test(
          '${stream ? 'stream' : 'request'} ${failed ? 'failure' : 'success'} '
          'issued before ${acknowledged ? 'acknowledged' : 'observed'} A B A '
          'does not replace retained A health',
          () async {
            final operation = stream
                ? SourceOperation.search
                : SourceOperation.categories;
            await store.observe(
              provider,
              operation,
              healthLease: HealthLease(provider, tagA),
              failure: failed ? null : const SourceFailure(httpStatus: 403),
            );
            final retained = store.snapshot(provider).requests.single;
            final oldReply = Completer<dynamic>();
            SourinCore.debugCallAsyncTransport = (_, __) => oldReply.future;
            final ticket = stream ? store.issueTicket() : null;
            Future<void>? completionCheck;
            if (!stream) {
              completionCheck = expectLater(
                request(),
                failed
                    ? throwsA(isA<SourinCoreException>())
                    : completion(isEmpty),
              );
            }
            try {
              if (acknowledged) store.invalidateProvider(provider);
              accept(tagB);
              if (acknowledged) store.invalidateProvider(provider);
              accept(tagA);
              expect(store.snapshot(provider).requests.single, same(retained));

              if (stream) {
                await store.observe(
                  provider,
                  operation,
                  healthLease: HealthLease(provider, tagA),
                  issueTicket: ticket,
                  failure: failed ? const SourceFailure(httpStatus: 503) : null,
                );
              } else {
                oldReply.complete(reply(tagA, failed: failed));
                await completionCheck;
              }
              expect(
                store.snapshot(provider).requests.single,
                same(retained),
                reason: 'Returning to an equivalent config cannot revive its old pending request.',
              );
              await store.flush();
              final saved = await DiskCache.read(SourceHealthStore.fileName);
              final rows = (saved!.data as Map)['records'] as List;
              expect(rows.single, retained.toJson());
            } finally {
              if (ticket != null) store.releaseTicket(ticket);
              if (!stream && !oldReply.isCompleted) {
                oldReply.complete(reply(tagA, failed: failed));
                await completionCheck;
              }
            }

            // A newly issued request still updates the restored configuration.
            if (stream) {
              final current = store.issueTicket();
              try {
                await store.observe(
                  provider,
                  operation,
                  healthLease: HealthLease(provider, tagA),
                  issueTicket: current,
                );
              } finally {
                store.releaseTicket(current);
              }
            } else {
              SourinCore.debugCallAsyncTransport = (_, __) async => reply(tagA);
              await request();
            }
            final fresh = store.snapshot(provider).requests.single;
            expect(fresh, isNot(same(retained)));
            expect(fresh.succeeded, isTrue);
            expect(store.debugActiveTicketCount, 0);
          },
        );
      }
    }
  }

  test('an unchanged list reload accepts an already issued A result', () async {
    final pending = Completer<dynamic>();
    SourinCore.debugCallAsyncTransport = (_, __) => pending.future;
    final work = request();
    accept(tagA);
    pending.complete(reply(tagA));
    await work;
    expect(store.snapshot(provider).requests.single.succeeded, isTrue);
  });

  test(
    'a real B lease is kept when the request began under A metadata',
    () async {
      final pending = Completer<dynamic>();
      SourinCore.debugCallAsyncTransport = (_, __) => pending.future;
      final work = request();
      store.invalidateProvider(provider);
      accept(tagB);
      pending.complete(reply(tagB));
      await work;
      expect(store.snapshot(provider).requests.single.configTag, tagB);
      expect(store.snapshot(provider).requests.single.succeeded, isTrue);
      store.invalidateProvider(provider);
      accept(tagB);
      expect(store.snapshot(provider).requests.single.succeeded, isTrue);
    },
  );

  test('stream B result is kept across an acknowledged replacement', () async {
    final ticket = store.issueTicket();
    try {
      store.invalidateProvider(provider);
      accept(tagB);
      await store.observe(
        provider,
        SourceOperation.search,
        healthLease: HealthLease(provider, tagB),
        issueTicket: ticket,
      );
      expect(store.snapshot(provider).requests.single.configTag, tagB);
    } finally {
      store.releaseTicket(ticket);
    }
    expect(store.debugActiveTicketCount, 0);
  });

  test('a routed request checks the actual native lease owner', () async {
    final pending = Completer<dynamic>();
    SourinCore.debugCallAsyncTransport = (_, __) => pending.future;
    final work = store.track<dynamic>(
      'routing-alias',
      SourceOperation.detail,
      () => SourinCore.callAsync('get_detail', {'provider': 'routing-alias'}),
    );
    store.invalidateProvider(provider);
    accept(tagB);
    store.invalidateProvider(provider);
    accept(tagA);
    pending.complete(reply(tagA));
    await work;
    expect(store.snapshot(provider).requests, isEmpty);
    expect(store.historySnapshot('routing-alias').requests, isEmpty);
    expect(store.debugActiveTicketCount, 0);
  });
}

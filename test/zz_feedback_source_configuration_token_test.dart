import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_health.dart';

// Unit-level configuration gates only. No native/network/product claims.
void main() {
  late Directory directory;
  late SourceHealthStore store;
  final tagA = 'tvbox-vod-v1:${'a' * 64}';
  final tagB = 'tvbox-vod-v1:${'b' * 64}';
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('configuration-token-');
    DiskCache.debugResetForTest(directory.path);
    store = SourceHealthStore();
    await store.load();
  });
  tearDown(() async {
    await store.flush();
    store.dispose();
    DiskCache.debugResetForTest();
    await directory.delete(recursive: true);
  });

  void accept({
    String? tag,
    bool managed = true,
    bool allowed = true,
    int? ticket,
  }) => store.setCurrentConfigurations(
    [(id: 'p', managed: managed, tag: tag ?? tagA)],
    reloadTicket: ticket,
    retryAllowed: {'p': allowed},
  );

  test('same config preserves token; config and eligibility ABA do not', () {
    expect(store.captureConfiguration('p'), isNull);
    accept();
    final original = store.captureConfiguration('p')!;
    expect(original.matchesLease(HealthLease('p', tagA)), isTrue);
    expect(original.matchesLease(HealthLease('other', tagA)), isFalse);
    expect(original.matchesLease(null), isFalse);
    accept();
    expect(identical(store.captureConfiguration('p'), original), isTrue);
    accept(tag: tagB);
    accept();
    expect(store.isConfigurationCurrent(original), isFalse);
    final enabled = store.captureConfiguration('p')!;
    accept(allowed: false);
    expect(store.captureConfiguration('p')!.retryAllowed, isFalse);
    accept();
    expect(store.isConfigurationCurrent(enabled), isFalse);
  });

  for (final managed in [false, true]) {
    test(
      'invalidation rejects a previously issued list for managed=$managed',
      () {
        accept(managed: managed);
        final original = store.captureConfiguration('p')!;
        final oldReload = store.beginConfigurationReload();
        store.invalidateProvider('p');
        accept(managed: managed, ticket: oldReload);
        expect(store.captureConfiguration('p'), isNull);
        expect(store.isConfigurationCurrent(original), isFalse);
        accept(managed: managed);
        expect(store.captureConfiguration('p'), isNotNull);
        expect(store.isConfigurationCurrent(original), isFalse);
      },
    );
  }

  test(
    'out of order enabled list cannot replace accepted disabled authority',
    () {
      accept();
      final oldEnabledReply = store.beginConfigurationReload();
      final newDisabledReply = store.beginConfigurationReload();
      accept(allowed: false, ticket: newDisabledReply);
      final disabled = store.captureConfiguration('p')!;
      accept(allowed: true, ticket: oldEnabledReply);
      expect(identical(store.captureConfiguration('p'), disabled), isTrue);
      expect(disabled.retryAllowed, isFalse);
    },
  );

  test(
    'deletion and data directory round trip never revive old token',
    () async {
      accept();
      final deleted = store.captureConfiguration('p')!;
      store.setCurrentConfigurations(const []);
      expect(store.captureConfiguration('p'), isNull);
      accept();
      expect(store.isConfigurationCurrent(deleted), isFalse);
      final beforeDirectoryChange = store.captureConfiguration('p')!;
      DiskCache.debugResetForTest('${directory.path}/other');
      expect(store.isConfigurationCurrent(beforeDirectoryChange), isFalse);
      await store.load();
      DiskCache.debugResetForTest(directory.path);
      await store.load();
      accept();
      expect(store.isConfigurationCurrent(beforeDirectoryChange), isFalse);
    },
  );
}

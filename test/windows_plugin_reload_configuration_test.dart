import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_health.dart';
import 'package:sourin_spike/core/sourin_api.dart';

// The public reload and content APIs use their production configuration gate.
// Only the asynchronous native transport is replaced; packaged Windows checks
// separately exercise the original reload button and real JS rank bridge.
void main() {
  const owner = 'owned-rank-plugin';
  const remote = 'owned-http-source';
  final store = SourceHealthStore.instance;
  late Completer<dynamic> oldRank;
  late Completer<dynamic> oldList;
  late bool failReload;
  late int reloads;
  late int loadedCount;
  late bool holdRank;
  late List<String> calls;

  Map<String, Object?> page(String title, String provider) => {
    'items': [
      {'id': '$provider:item', 'title': title},
    ],
    'page': 1,
    'total': 1,
    'hasMore': false,
  };

  Map<String, Object?> rankReply(String title, {bool failed = false}) => {
    '_sourin_health': 1,
    'health_lease': null,
    if (failed) 'error': 'old HTTP 503',
    if (failed) 'kind': 'network',
    if (!failed) 'data': page(title, owner),
  };

  setUp(() async {
    DiskCache.debugResetForTest();
    await store.load();
    DiskCache.debugResetForTest('');
    await store.load();
    oldRank = Completer<dynamic>();
    oldList = Completer<dynamic>();
    failReload = false;
    reloads = 0;
    loadedCount = 1;
    holdRank = true;
    calls = [];
    SourinCore.debugCallAsyncTransport = (command, args) async {
      calls.add(command);
      switch (command) {
        case 'list_providers':
          return [
            {
              'id': owner,
              'name': '榜单脚本',
              'kind': 'js',
              'enabled': true,
              'capabilities': {'vod': true},
            },
            {
              'id': remote,
              'name': '独立 HTTP 源',
              'kind': 'http',
              'enabled': true,
              'capabilities': {'vod': true},
            },
          ];
        case 'reload_plugins':
          reloads++;
          if (failReload) throw StateError('reload rejected');
          return loadedCount;
        case 'get_rank':
          return holdRank ? oldRank.future : rankReply('当前榜单');
        case 'get_list':
          return oldList.future;
        default:
          throw StateError('Unexpected command: $command');
      }
    };
    await SourinApi.listProviders();
  });

  tearDown(() async {
    SourinCore.debugCallAsyncTransport = null;
    await store.flush();
    DiskCache.debugResetForTest();
    await store.load();
  });

  for (final count in [1, 2]) {
    for (final failed in [false, true]) {
      test('reload $count rejects old rank ${failed ? 'failure' : 'success'}', () async {
        final result = SourinApi.getRank(owner, 'owned-rank').then<Object>(
          (value) => value,
          onError: (Object error) => error,
        );
        for (var i = 0; i < count; i++) {
          expect(await SourinApi.reloadPlugins(), 1);
          await SourinApi.listProviders();
        }
        oldRank.complete(rankReply('旧榜单', failed: failed));
        expect(await result, isA<SourinCoreException>().having(
          (error) => error.kind, 'kind', 'source_changed'));
        expect(store.snapshot(owner).requests, isEmpty);
        expect(store.debugActiveTicketCount, 0);
        expect(reloads, count);
        holdRank = false;
        final current = await SourinApi.getRank(owner, 'owned-rank');
        expect(current.items.single.title, '当前榜单');
        expect(store.snapshot(owner).requests.single.succeeded, isTrue);
      });
    }
  }

  test('failed reload keeps the original rank request valid', () async {
    final result = SourinApi.getRank(owner, 'owned-rank');
    failReload = true;
    await expectLater(SourinApi.reloadPlugins(), throwsStateError);
    oldRank.complete(rankReply('原榜单'));
    expect((await result).items.single.title, '原榜单');
    expect(store.snapshot(owner).requests.single.succeeded, isTrue);
    expect(reloads, 1);
  });

  test('successful zero-plugin reload still rejects removed plugin work', () async {
    final result = SourinApi.getRank(owner, 'owned-rank').then<Object>(
      (value) => value,
      onError: (Object error) => error,
    );
    loadedCount = 0;
    expect(await SourinApi.reloadPlugins(), 0);
    oldRank.complete(rankReply('已移除榜单'));
    expect(await result, isA<SourinCoreException>().having(
      (error) => error.kind, 'kind', 'source_changed'));
    expect(store.snapshot(owner).requests, isEmpty);
  });

  test('JS reload does not discard an independent HTTP request', () async {
    final result = SourinApi.getList(remote, 'category');
    expect(await SourinApi.reloadPlugins(), 1);
    await SourinApi.listProviders();
    oldList.complete(page('独立内容', remote));
    expect((await result).items.single.title, '独立内容');
    expect(store.snapshot(remote).requests.single.succeeded, isTrue);
    expect(calls.where((call) => call == 'reload_plugins'), hasLength(1));
  });
}

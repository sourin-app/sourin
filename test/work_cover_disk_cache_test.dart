import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/clip_download.dart';
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/follow_page.dart';
import 'package:sourin_spike/ui/settings/data_manage_page.dart';
import 'package:sourin_spike/ui/widgets/compact_shelf_card.dart';
import 'package:sourin_spike/ui/widgets/my_shelf.dart';
import 'package:sourin_spike/ui/widgets/poster_card.dart';

import 'support/library_load_fixture.dart';
import 'support/snapshot_cover_fixture.dart';

const _first = 'https://img.example/one.jpg';
const _second = 'https://img.example/two.jpg';
const _broken = 'https://img.example/broken.jpg';
const _title = '山海之间';
const _pack = '《山海之间》 [2024] 4K 蓝光国语中字全集';

void main() {
  late Directory scratch;
  late File cacheFile;

  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('sourin-work-covers-');
    DiskCache.debugResetForTest(scratch.path);
    cacheFile = File(
      '${scratch.path}${Platform.pathSeparator}${WorkCoverCache.fileName}',
    );
    WorkCoverCache.debugClear();
    UiPrefs.debugResetForTest(<String, String>{});
  });

  tearDown(() async {
    SourinCore.debugCallAsyncTransport = null;
    Device.overrideKind(null);
    ClipDownloader.debugSetDataDir(null);
    WorkCoverCache.debugClear();
    await WorkCoverCache.clear(removeDisk: false);
    DiskCache.debugResetForTest();
    await scratch.delete(recursive: true);
  });

  test('重启后按原生 ID 或同名跨源命中，保留独立的聚合键与集数版本', () async {
    WorkCoverCache.remember(
      provider: 'catalog',
      id: 'child::42',
      title: _title,
      year: '2024',
      cover: _first,
    );
    expect(
      WorkCoverCache.normalizeTitle(_pack),
      isNot(WorkCoverCache.normalizeTitle(_title)),
    );
    expect(await cacheFile.exists(), isFalse);
    await WorkCoverCache.flush();
    expect(await cacheFile.exists(), isTrue);
    expect(WorkCoverCache.stats.entryCount, 1);
    expect(WorkCoverCache.stats.urlCount, 1);
    final updated = WorkCoverCache.stats.updatedAt;
    expect(updated, isNotNull);
    await WorkCoverCache.clear(removeDisk: false);
    expect(WorkCoverCache.stats.entryCount, 0);
    await WorkCoverCache.hydrate();
    expect(WorkCoverCache.stats.updatedAt, updated);
    expect(WorkCoverCache.lookup(provider: 'catalog', id: 'child::42'), _first);
    expect(
      WorkCoverCache.lookup(provider: 'disk', id: 'other', title: _pack),
      _first,
    );
    expect(WorkCoverCache.lookup(title: '山海之间【1080P】【全24集】【中英双字】'), _first);
    for (final title in [
      '山海之间 第二季',
      '山海之间 S02',
      '山海之间剧场版',
      '山海之间 导演剪辑版',
      '山海之间 (2025)',
    ]) {
      expect(WorkCoverCache.lookup(title: title), isNull, reason: title);
      expect(
        WorkCoverCache.lookup(
          provider: 'catalog',
          id: 'child::42',
          title: title,
        ),
        isNull,
      );
    }
    expect(WorkCoverCache.lookup(title: _pack, year: '2025'), isNull);
    expect(WorkCoverCache.lookup(title: _title, year: '2023'), isNull);
    WorkCoverCache.remember(title: _title, year: '2026', cover: _second);
    expect(
      WorkCoverCache.lookup(title: _title),
      isNull,
      reason: '年份不明时不猜测翻拍版本',
    );
    expect(WorkCoverCache.lookupAll(title: _title, year: '2024'), [_first]);
    expect(WorkCoverCache.lookupAll(title: _title, year: '2026'), [_second]);
    WorkCoverCache.remember(title: '1917', cover: _second);
    expect(WorkCoverCache.lookup(title: '1917 4K'), _second);
  });

  test('按来源优先，候选去重、上限四条，读写均不修改调用方列表', () async {
    WorkCoverCache.remember(
      provider: 'a',
      id: '1',
      title: _title,
      cover: _first,
    );
    WorkCoverCache.remember(
      provider: 'b',
      id: '2',
      title: _pack,
      cover: _second,
    );
    expect(WorkCoverCache.lookupAll(provider: 'a', id: '1', title: _title), [
      _first,
      _second,
    ]);
    for (var index = 0; index < 7; index++) {
      WorkCoverCache.remember(
        title: '候选',
        cover: 'https://img.example/$index.jpg',
      );
    }
    WorkCoverCache.remember(title: '候选', cover: 'https://img.example/6.jpg');
    WorkCoverCache.lookupAll(title: '候选').clear();
    await WorkCoverCache.flush();
    WorkCoverCache.debugClear();
    await WorkCoverCache.hydrate();
    expect(WorkCoverCache.lookupAll(title: '候选'), [
      for (final n in [6, 5, 4, 3]) 'https://img.example/$n.jpg',
    ]);
    expect(WorkCoverCache.stats.urlCount, 6);
  });

  test('原生键与片名索引共享 512 项，读取提升 LRU 并在下次写盘后保留', () async {
    void insert(int index) => WorkCoverCache.remember(
      provider: 'fixture',
      id: 'id$index',
      title: '作品号$index',
      cover: 'https://img.example/$index.jpg',
    );
    for (var index = 0; index < 512; index++) {
      insert(index);
    }
    expect(WorkCoverCache.lookup(title: '作品号0'), isNotNull);
    insert(512);
    expect(WorkCoverCache.stats.entryCount, 512);
    expect(WorkCoverCache.lookup(provider: 'fixture', id: 'id1'), isNull);
    expect(WorkCoverCache.lookup(title: '作品号1'), isNull);
    await WorkCoverCache.flush();
    final data = await readLibraryDisk(WorkCoverCache.fileName);
    expect(data['entryCount'], 512);
    expect(data['entries'], hasLength(512));
    WorkCoverCache.debugClear();
    await WorkCoverCache.hydrate();
    expect(WorkCoverCache.lookup(title: '作品号2'), isNotNull);
    await WorkCoverCache.flush();
    WorkCoverCache.debugClear();
    await WorkCoverCache.hydrate();
    insert(513);
    expect(WorkCoverCache.lookup(title: '作品号0'), isNotNull);
    expect(WorkCoverCache.lookup(title: '作品号2'), isNotNull);
    expect(WorkCoverCache.lookup(title: '作品号3'), isNull);
  });

  test('每条记录独立到期，读取不延期、损坏行不影响有效行', () async {
    var now = DateTime(2026, 1, 1);
    WorkCoverCache.debugNow = () => now;
    WorkCoverCache.remember(title: '旧记录', cover: _first);
    now = now.add(const Duration(days: 29));
    WorkCoverCache.remember(title: '新记录', cover: _second);
    expect(WorkCoverCache.lookup(title: '旧记录'), _first);
    await WorkCoverCache.flush();
    final data = await readLibraryDisk(WorkCoverCache.fileName);
    (data['entries'] as List).addAll([
      null,
      42,
      {'urls': 'bad'},
      {'updatedAt': 'bad'},
    ]);
    await DiskCache.write(WorkCoverCache.fileName, data);
    now = now.add(const Duration(days: 1));
    await WorkCoverCache.clear(removeDisk: false);
    await WorkCoverCache.hydrate();
    expect(WorkCoverCache.lookup(title: '旧记录'), isNull);
    expect(WorkCoverCache.lookup(title: '新记录'), _second);
    expect(WorkCoverCache.stats.entryCount, 1);
    now = now.add(const Duration(days: 29));
    expect(WorkCoverCache.lookup(title: '新记录'), isNull);
    await WorkCoverCache.flush();
    expect(await cacheFile.exists(), isFalse);
  });

  test('无效、含凭据、本地地址、代理会话及不透明分享 ID 不落盘', () async {
    for (final url in [
      '',
      'not-a-url',
      'data:image/png;base64,xx',
      'file:///private/cover.jpg',
      'https://user:pass@images.example/p.jpg',
      'https://images.example/p.jpg?token=private',
      'https://images.example/p.jpg?x-signature=private',
      'https://images.example/p.jpg?%74oken=private',
      'https://images.example/p.jpg@Cookie=private',
      'https://images.example/p.jpg#private',
      'http://localhost:8080/private',
      'http://127.0.0.1:8080/private',
      'http://[::1]/private',
      'http://${[192, 168, 0, 2].join('.')}/private',
      'https://img.example:99999/private',
    ]) {
      WorkCoverCache.remember(title: '无效', cover: url);
    }
    expect(WorkCoverCache.lookup(title: '无效'), isNull);
    WorkCoverCache.remember(title: '本地图', cover: '/private/thumbnail.png');
    WorkCoverCache.remember(
      provider: 'p',
      id: 'https://share.example/?code=private',
      title: _title,
      cover: '$_first?w=240',
    );
    WorkCoverCache.remember(
      provider: 'p',
      id: 'x',
      title: '旧代理',
      cover: snapshotOldCover,
    );
    SourinCore.debugCallAsyncTransport = SnapshotCoverTransport().call;
    await WorkCoverCache.flush();
    final disk = await cacheFile.readAsString();
    for (final unsafe in [
      'private',
      '127.0.0.1',
      'Referer',
      'User-Agent',
      'share.example',
      'old-session',
    ]) {
      expect(disk, isNot(contains(unsafe)));
    }
    await WorkCoverCache.clear(removeDisk: false);
    SourinCore.debugCallAsyncTransport = null;
    await WorkCoverCache.hydrate();
    expect(WorkCoverCache.lookup(title: _title), '$_first?w=240');
    expect(WorkCoverCache.stats.entryCount, 1);
  });

  test('代理地址只写入可公开的原图，不在磁盘保留本次会话地址', () async {
    SourinCore.debugCallAsyncTransport = (command, args) async => {
      'items': [
        for (final item in args!['items'] as List)
          {
            ...item as Map,
            'cover': command == 'covers_to_durable' ? _first : snapshotNewCover,
          },
      ],
    };
    WorkCoverCache.remember(
      provider: 'fixture',
      id: '123',
      title: _title,
      cover: snapshotOldCover,
    );
    await WorkCoverCache.flush();
    final disk = await cacheFile.readAsString();
    expect(disk, contains(_first));
    expect(disk, isNot(contains(snapshotOldCover)));
    expect(WorkCoverCache.lookup(title: _title), snapshotOldCover);
    await WorkCoverCache.clear(removeDisk: false);
    await WorkCoverCache.hydrate();
    expect(WorkCoverCache.lookup(title: _title), snapshotNewCover);
  });

  test('延迟写入合并短时间内的更新，清理会取消待写入项且不触碰其他快照', () async {
    WorkCoverCache.remember(title: _title, cover: _first);
    WorkCoverCache.remember(title: _title, cover: _second);
    expect(await cacheFile.exists(), isFalse);
    await snapshotEventually(() => cacheFile.exists());
    expect(
      (await readLibraryDisk(WorkCoverCache.fileName))['entries'],
      hasLength(1),
    );
    await DiskCache.write('other.json', {'ok': true});
    WorkCoverCache.remember(title: '待写入', cover: _first);
    await WorkCoverCache.clear();
    await WorkCoverCache.flush();
    expect(await cacheFile.exists(), isFalse);
    expect(WorkCoverCache.stats.entryCount, 0);
    expect((await DiskCache.read('other.json'))?.data, {'ok': true});
  });

  test('磁盘慢读与启动后的新写入合并，同一作品优先保留新图', () async {
    WorkCoverCache.remember(title: _title, cover: _first);
    await WorkCoverCache.flush();
    await WorkCoverCache.clear(removeDisk: false);
    final gate = SnapshotDiskGate(cacheFile.path, holdRead: true);
    await snapshotGatedIO(gate, () async {
      expect(WorkCoverCache.lookup(title: _title), isNull);
      await gate.entered.future.timeout(const Duration(seconds: 5));
      WorkCoverCache.remember(title: _title, cover: _second);
      final saved = WorkCoverCache.flush();
      gate.unblock();
      await saved;
      expect(WorkCoverCache.lookupAll(title: _title), [_second, _first]);
    });
    WorkCoverCache.debugClear();
    await WorkCoverCache.hydrate();
    expect(WorkCoverCache.lookupAll(title: _title), [_second, _first]);
  });

  test('切换数据目录不串读写，A → B → A 时舍弃旧读取结果', () async {
    WorkCoverCache.remember(title: _title, cover: _first);
    await WorkCoverCache.flush();
    final other = await scratch.createTemp('other-');
    WorkCoverCache.debugClear();
    final gate = SnapshotDiskGate(cacheFile.path, holdRead: true);
    await snapshotGatedIO(gate, () async {
      final stale = WorkCoverCache.hydrate();
      await gate.entered.future.timeout(const Duration(seconds: 5));
      DiskCache.init(other.path);
      expect(WorkCoverCache.lookup(title: _title), isNull);
      WorkCoverCache.remember(title: _title, cover: _second);
      await WorkCoverCache.flush();
      DiskCache.init(scratch.path);
      gate.unblock();
      await stale;
      expect(WorkCoverCache.stats.entryCount, 0);
      await WorkCoverCache.hydrate();
      expect(WorkCoverCache.lookup(title: _title), _first);
      DiskCache.init(other.path);
      await WorkCoverCache.hydrate();
      expect(WorkCoverCache.lookup(title: _title), _second);
    });
  });

  test('清除缓存时已开始的磁盘读取不能恢复旧数据', () async {
    WorkCoverCache.remember(title: _title, cover: _first);
    await WorkCoverCache.flush();
    WorkCoverCache.debugClear();
    final gate = SnapshotDiskGate(cacheFile.path, holdRead: true);
    await snapshotGatedIO(gate, () async {
      final pending = WorkCoverCache.hydrate();
      await gate.entered.future.timeout(const Duration(seconds: 5));
      await WorkCoverCache.clear();
      gate.unblock();
      await pending;
      expect(WorkCoverCache.stats.entryCount, 0);
      expect(await cacheFile.exists(), isFalse);
    });
  });

  test('清理时在途写入先结束，再删除；旧快照不会回写', () async {
    final gate = SnapshotDiskGate(cacheFile.path, oldWriteMarker: _first);
    await snapshotGatedIO(gate, () async {
      WorkCoverCache.remember(title: _title, cover: _first);
      final write = WorkCoverCache.flush();
      await gate.entered.future.timeout(const Duration(seconds: 5));
      final cleared = WorkCoverCache.clear();
      gate.unblock();
      await Future.wait([write, cleared]);
      expect(await cacheFile.exists(), isFalse);
      expect(WorkCoverCache.lookup(title: _title), isNull);
    });
  });

  testWidgets('数据管理页显示有效条目数，确认后清除磁盘及内存', (tester) async {
    ClipDownloader.debugSetDataDir(scratch.path);
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      WorkCoverCache.remember(title: _title, cover: _first);
      expect(await cacheFile.exists(), isFalse);
      await tester.pumpWidget(libraryLoadHost(const DataManagePage()));
      Future<void> scanUntil(bool Function() done) async {
        await snapshotEventually(() async {
          await tester.pump(const Duration(milliseconds: 60));
          return done();
        });
      }

      await scanUntil(() => find.text('封面缓存').evaluate().isNotEmpty);
      expect(find.textContaining('共 1 项。用于补全'), findsOneWidget);
      await tester.tap(find.text('清理').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('清理「封面缓存」'), findsOneWidget);
      await tester.tap(find.text('清理').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await scanUntil(
        () =>
            !cacheFile.existsSync() &&
            find.text('数据目录共占用').evaluate().isNotEmpty &&
            find.text('封面缓存').evaluate().isEmpty,
      );
    });
    expect(WorkCoverCache.stats.entryCount, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('追更、历史及首页书架将同名候选传给海报，空主图直接使用首选图', (tester) async {
    DiskCache.debugResetForTest();
    Device.overrideKind(DeviceKind.touchOnly);
    const data = LibraryReadData(
      favorites: [],
      following: [
        Favorite(
          key: 'p:1',
          provider: 'p',
          nativeId: '1',
          title: _pack,
          cover: _broken,
          following: true,
        ),
      ],
      history: [
        Progress(
          key: 'p:2',
          provider: 'p',
          nativeId: '2',
          title: _pack,
          position: 20,
          duration: 40,
        ),
      ],
      historyCount: 1,
    );
    SourinCore.debugCallAsyncTransport = LibraryReadFixture(data).call;
    WorkCoverCache.remember(title: _title, year: '2024', cover: _first);
    WorkCoverCache.remember(title: _title, year: '2024', cover: _second);
    await tester.pumpWidget(libraryLoadHost(const FollowPage()));
    await pumpLibrary(tester);
    PosterCard current() {
      final compact = find.byType(CompactShelfCard).hitTestable();
      if (compact.evaluate().isNotEmpty) {
        return tester.widget<PosterCard>(
          find.descendant(
            of: compact.first,
            matching: find.byType(PosterCard),
          ),
        );
      }
      return tester.widget<PosterCard>(
        find.byType(PosterCard).hitTestable().first,
      );
    }
    expect(current().cover, _broken);
    expect(current().fallbackCovers, [_second, _first]);
    await tester.tap(find.text('历史 1'));
    await tester.pumpAndSettle();
    expect(current().cover, _second);
    expect(current().fallbackCovers, contains(_first));
    final shelfKey = GlobalKey<MyShelfState>();
    await tester.pumpWidget(
      libraryLoadHost(SingleChildScrollView(child: MyShelf(key: shelfKey))),
    );
    await pumpLibrary(tester);
    shelfKey.currentState!.debugSetData(
      following: data.following,
      history: data.history,
      tab: ShelfTab.following,
    );
    await tester.pump();
    expect(current().cover, _broken);
    expect(current().fallbackCovers, [_second, _first]);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}

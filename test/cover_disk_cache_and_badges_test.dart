import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/cover_disk_cache.dart';
import 'package:sourin_spike/core/media_badge_formatter.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/ui/widgets/cover_image.dart';

class _AllowLocalHttpOverrides extends HttpOverrides {}

// 1x1 opaque red PNG (valid non-transparent image for sentinel check).
final Uint8List _opaquePngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

void main() {
  group('CoverDiskCache', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('cover_disk_cache_test_');
      CoverDiskCache.debugResetForTest(dir: tempDir, maxBytes: 1024);
    });

    tearDown(() async {
      CoverDiskCache.debugResetForTest();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('stores, reads, updates, and clears cover bytes on disk', () async {
      final cache = CoverDiskCache.instance;
      const url = 'https://img9.doubanio.com/view/photo/l_ratio_poster/p1.jpg';
      expect(await cache.get(url), isNull);

      final payload = Uint8List.fromList([1, 2, 3, 4, 5, 6]);
      await cache.put(url, payload);
      expect(cache.entryCount, 1);
      expect(cache.currentBytes, payload.length);

      final hit = await cache.get(url);
      expect(hit, equals(payload));

      await cache.clear();
      expect(cache.entryCount, 0);
      expect(cache.currentBytes, 0);
      expect(await cache.get(url), isNull);
    });

    test('evicts least recently used entries when exceeding maxBytes', () async {
      CoverDiskCache.debugResetForTest(dir: tempDir, maxBytes: 20);
      final cache = CoverDiskCache.instance;
      final tenBytesA = Uint8List.fromList(List<int>.filled(10, 1));
      final tenBytesB = Uint8List.fromList(List<int>.filled(10, 2));
      final tenBytesC = Uint8List.fromList(List<int>.filled(10, 3));

      await cache.put('https://cdn.example.com/a.jpg', tenBytesA);
      await cache.put('https://cdn.example.com/b.jpg', tenBytesB);
      // Access A so B becomes least recently used.
      expect(await cache.get('https://cdn.example.com/a.jpg'), equals(tenBytesA));

      await cache.put('https://cdn.example.com/c.jpg', tenBytesC);

      expect(cache.currentBytes, lessThanOrEqualTo(20));
      expect(await cache.get('https://cdn.example.com/b.jpg'), isNull);
      expect(await cache.get('https://cdn.example.com/a.jpg'), equals(tenBytesA));
      expect(await cache.get('https://cdn.example.com/c.jpg'), equals(tenBytesC));
    });

    test('uses stable proxy-cover:<k> cache key across loopback proxy ports and tokens', () async {
      const proxyA = 'http://127.0.0.1:51234/s/token-session-1?k=0123456789abcdef';
      const proxyB = 'http://127.0.0.1:62345/s/token-session-2?k=0123456789abcdef';
      const proxyLocalhost = 'http://localhost:9999/s/token-session-3?k=0123456789abcdef';
      const proxyOtherKey = 'http://127.0.0.1:62345/s/token-session-2?k=fedcba9876543210';
      const proxyNoKeyA = 'http://127.0.0.1:51234/s/token-session-1';
      const proxyNoKeyB = 'http://127.0.0.1:62345/s/token-session-2';
      const remoteWithKeyA = 'https://img.example.com/s/a.jpg?k=0123456789abcdef';
      const remoteWithKeyB = 'https://img.example.com/s/b.jpg?k=0123456789abcdef';

      expect(
        CoverDiskCache.cacheKeyInputForUrl(proxyA),
        'proxy-cover:0123456789abcdef',
      );
      expect(CoverDiskCache.keyForUrl(proxyA), CoverDiskCache.keyForUrl(proxyB));
      expect(CoverDiskCache.keyForUrl(proxyA), CoverDiskCache.keyForUrl(proxyLocalhost));
      expect(CoverDiskCache.keyForUrl(proxyA), isNot(CoverDiskCache.keyForUrl(proxyOtherKey)));
      expect(CoverDiskCache.keyForUrl(proxyNoKeyA), isNot(CoverDiskCache.keyForUrl(proxyNoKeyB)));
      expect(CoverDiskCache.keyForUrl(remoteWithKeyA), isNot(CoverDiskCache.keyForUrl(remoteWithKeyB)));

      final payload = Uint8List.fromList([7, 8, 9, 10]);
      await CoverDiskCache.instance.put(proxyA, payload);
      expect(await CoverDiskCache.instance.get(proxyB), equals(payload));
      expect(await CoverDiskCache.instance.get(proxyLocalhost), equals(payload));
    });
  });

  group('Douban fallback chain & host concurrency limiter', () {
    test('builds raw -> l_ratio_poster -> m_ratio_poster fallback chain', () {
      const rawUrl =
          'https://img9.doubanio.com/view/photo/raw/public/p12345.jpg';
      expect(
        doubanCoverFallbackUrls(rawUrl),
        equals(const <String>[
          'https://img9.doubanio.com/view/photo/raw/public/p12345.jpg',
          'https://img9.doubanio.com/view/photo/l_ratio_poster/public/p12345.jpg',
          'https://img9.doubanio.com/view/photo/m_ratio_poster/public/p12345.jpg',
        ]),
      );

      const lUrl =
          'https://img2.doubanio.com/view/photo/l_ratio_poster/public/p12345.jpg';
      expect(
        doubanCoverFallbackUrls(lUrl),
        equals(const <String>[
          'https://img2.doubanio.com/view/photo/l_ratio_poster/public/p12345.jpg',
          'https://img2.doubanio.com/view/photo/m_ratio_poster/public/p12345.jpg',
        ]),
      );

      const otherUrl = 'https://cdn.example.com/poster/raw/1.jpg';
      expect(doubanCoverFallbackUrls(otherUrl), equals(const <String>[otherUrl]));
    });

    test('bounds concurrent tasks per host without blocking other hosts', () async {
      final limiter = CoverHostConcurrencyLimiter(maxPerHost: 2);
      var activeA = 0;
      var peakA = 0;
      final gates = List<Completer<void>>.generate(4, (_) => Completer<void>());

      final futures = <Future<void>>[
        for (var i = 0; i < 4; i++)
          limiter.run('img9.doubanio.com', () async {
            activeA++;
            if (activeA > peakA) peakA = activeA;
            await gates[i].future;
            activeA--;
          }),
      ];

      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(peakA, 2);
      expect(limiter.inFlightForHost('img9.doubanio.com'), 2);
      expect(limiter.queuedForHost('img9.doubanio.com'), 2);

      // Different host executes immediately.
      var otherRan = false;
      await limiter.run('img2.doubanio.com', () async {
        otherRan = true;
      });
      expect(otherRan, isTrue);

      for (final g in gates) {
        g.complete();
      }
      await Future.wait(futures);
      expect(limiter.inFlightForHost('img9.doubanio.com'), 0);
    });

    test('uses higher loopback concurrency limit so local proxy covers do not queue behind remote limit', () async {
      final limiter = CoverHostConcurrencyLimiter(
        maxPerHost: 2,
        maxPerLoopbackHost: 12,
      );
      var activeLoopback = 0;
      var peakLoopback = 0;
      final gates = List<Completer<void>>.generate(10, (_) => Completer<void>());

      final futures = <Future<void>>[
        for (var i = 0; i < 10; i++)
          limiter.run('127.0.0.1', () async {
            activeLoopback++;
            if (activeLoopback > peakLoopback) peakLoopback = activeLoopback;
            await gates[i].future;
            activeLoopback--;
          }),
      ];

      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(peakLoopback, 10);
      expect(limiter.inFlightForHost('127.0.0.1'), 10);
      expect(limiter.queuedForHost('127.0.0.1'), 0);
      expect(CoverHostConcurrencyLimiter.shared.limitForHost('127.0.0.1'), kCoverLoopbackConcurrencyLimit);
      expect(CoverHostConcurrencyLimiter.shared.limitForHost('localhost'), kCoverLoopbackConcurrencyLimit);
      expect(CoverHostConcurrencyLimiter.shared.limitForHost('::1'), kCoverLoopbackConcurrencyLimit);
      expect(CoverHostConcurrencyLimiter.shared.limitForHost('img9.doubanio.com'), kCoverHostConcurrencyLimit);

      for (final g in gates) {
        g.complete();
      }
      await Future.wait(futures);
      expect(limiter.inFlightForHost('127.0.0.1'), 0);
    });

    testWidgets('coverImage serves subsequent loads from CoverDiskCache', (
      tester,
    ) async {
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = _AllowLocalHttpOverrides();
      final tempDir = Directory.systemTemp.createTempSync(
        'cover_image_cache_hit_',
      );
      CoverDiskCache.debugResetForTest(dir: tempDir);
      late HttpServer server;
      var hits = 0;
      await tester.runAsync(() async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          hits++;
          req.response.persistentConnection = false;
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType('image', 'png');
          req.response.add(_opaquePngBytes);
          await req.response.close();
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await server.close(force: true);
        HttpOverrides.global = previousOverrides;
        CoverDiskCache.debugResetForTest();
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final url = 'http://127.0.0.1:${server.port}/poster.png';
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Builder(
            builder: (context) =>
                coverImage(context, url: url, layoutWidth: 80),
          ),
        ),
      );
      for (var i = 0; i < 50; i++) {
        final cached = await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return CoverDiskCache.instance.get(url);
        });
        await tester.pump();
        if (hits >= 1 && cached != null) break;
      }
      expect(hits, 1);
      expect(
        await tester.runAsync(() => CoverDiskCache.instance.get(url)),
        isNotNull,
      );

      // Evict in-memory imageCache and rebuild; should hit disk cache with no new HTTP request.
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Builder(
            builder: (context) =>
                coverImage(context, url: url, layoutWidth: 80),
          ),
        ),
      );
      for (var i = 0; i < 15; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(hits, 1);
    });
  });

  group('formatMediaStatusBadge', () {
    test('formats movies, completed series, ongoing episodes, and variety shows', () {
      expect(
        formatMediaStatusBadge(
          const MediaItem(id: '1', title: '流浪地球', note: '8.3'),
          sectionTitle: '热门电影',
        ),
        '电影',
      );
      expect(
        formatMediaStatusBadge(
          const MediaItem(id: '2', title: '沙丘', category: '电影'),
        ),
        '电影',
      );
      expect(
        formatMediaStatusBadge(
          const MediaItem(id: '3', title: '剧集A', note: '全24集'),
        ),
        '已完结 · 全24集',
      );
      expect(
        formatMediaStatusBadge(
          const MediaItem(id: '4', title: '剧集B', note: '36集全'),
        ),
        '已完结 · 全36集',
      );
      expect(
        formatMediaStatusBadge(
          const MediaItem(id: '5', title: '剧集C', note: '全剧集'),
        ),
        '已完结',
      );
      expect(
        formatMediaStatusBadge(
          const MediaItem(id: '6', title: '剧集D', note: '更新至12集'),
        ),
        '更新至12集',
      );
      expect(
        formatMediaStatusBadge(
          const MediaItem(id: '7', title: '剧集E', note: '更至8'),
        ),
        '更新至8集',
      );
      expect(
        formatMediaStatusBadge(
          const MediaItem(id: '8', title: '剧集F', note: '更新至13/30集，平台VIP更新说明'),
        ),
        '更新至13/30集',
      );
      expect(
        formatMediaStatusBadge(
          const MediaItem(id: '9', title: '剧集G', note: '更新至16集/全24集'),
        ),
        '更新至16/24集',
      );
      expect(
        formatMediaStatusBadge(
          const MediaItem(id: '10', title: '综艺A', note: '更新至第8期'),
        ),
        '更新至第8期',
      );
      expect(
        formatMediaStatusBadge(
          const MediaItem(id: '11', title: '综艺B', note: '更新至20261214期'),
        ),
        '更新至20261214期',
      );
      expect(
        formatMediaStatusBadge(
          const MediaItem(id: '12', title: '综艺C', note: '全12期'),
        ),
        '已完结 · 全12期',
      );
    });

    test('filters out pure ratings, year/region strings, and ambiguous notes', () {
      for (final note in const <String>[
        '8.5',
        '8.5分',
        '豆瓣9.1',
        '2026 / 中国大陆 / 剧情',
        '2025',
        '更新至31/30集',
        '更新至0/30集',
        '共30集',
        '第2集 · 剩余5分钟',
        '02',
      ]) {
        expect(
          formatMediaStatusBadge(MediaItem(id: 'x', title: '样本', note: note)),
          isNull,
          reason: 'Expected null badge for note="$note"',
        );
      }
    });
  });
}

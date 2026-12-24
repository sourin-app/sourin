import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/home_cinema_view.dart';

class _RealHttpOverrides extends HttpOverrides {}

Future<List<int>> _pngBytes(int width, int height) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const Color(0xff204060), ui.BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List();
  } finally {
    image.dispose();
    picture.dispose();
  }
}

void main() {
  testWidgets(
    'HomeCinemaView aligns wide and portrait hero backdrops upward to avoid head clipping',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(tester.view.reset);

      final previousHttp = HttpOverrides.current;
      HttpOverrides.global = _RealHttpOverrides();
      addTearDown(() => HttpOverrides.global = previousHttp);

      late HttpServer server;
      late List<int> widePng;
      late List<int> portraitPng;
      await tester.runAsync(() async {
        widePng = await _pngBytes(320, 180);
        portraitPng = await _pngBytes(120, 180);
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          request.response.persistentConnection = false;
          request.response.headers.contentType = ContentType('image', 'png');
          final bytes =
              request.uri.path == '/wide' ? widePng : portraitPng;
          request.response.add(bytes);
          await request.response.close();
        });
      });
      addTearDown(() => server.close(force: true));

      final coverUrl = 'http://127.0.0.1:${server.port}/portrait';
      final wideUrl = 'http://127.0.0.1:${server.port}/wide';
      final item = MediaItem(
        id: 'douban:101',
        title: '疾速追杀',
        cover: coverUrl,
        year: '2026',
      );
      const section = Section(
        id: 'hot-movies',
        title: '热门电影',
        source: SectionSource(type: 'rank', rankId: 'movie_hot'),
      );
      final theme = AppTheme.themeFor(Brightness.dark);

      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) => AppThemeHost(data: theme, child: child!),
          home: Scaffold(
            body: HomeCinemaView(
              enabledSources: const [
                ProviderManifest(
                  id: 'douban',
                  name: '豆瓣推荐',
                  capabilities: Capabilities(catalogOnly: true),
                ),
              ],
              currentSource: 'douban',
              groups: const [
                ProviderGroup(
                  provider: 'douban',
                  providerName: '豆瓣推荐',
                  sections: [section],
                ),
              ],
              itemsOf: (_, __) => [item],
              isSectionLoading: (_, __) => false,
              onRefresh: () async {},
              onPickSourceAndPlay: (_) {},
              autoRotateInterval: Duration.zero,
              random: math.Random(1),
              fetchHeroBackdrop: (_) async => wideUrl,
            ),
          ),
        ),
      );

      final hero = find.byKey(const ValueKey('home-cinema-hero'));
      final watch = Stopwatch()..start();
      while (watch.elapsed < const Duration(seconds: 4)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        final images = tester
            .widgetList<Image>(
              find.descendant(of: hero, matching: find.byType(Image)),
            )
            .toList();
        if (PaintingBinding.instance.imageCache.pendingImageCount == 0 &&
            images.any((img) => img.alignment == const Alignment(0, -0.6))) {
          break;
        }
      }
      await tester.pump(const Duration(milliseconds: 400));

      final heroImages = tester
          .widgetList<Image>(
            find.descendant(of: hero, matching: find.byType(Image)),
          )
          .toList();

      expect(
        heroImages.any(
          (img) =>
              img.fit == BoxFit.cover &&
              img.alignment == const Alignment(0, -0.6),
        ),
        isTrue,
        reason: 'Wide hero backdrop should use upward Alignment(0, -0.6)',
      );
      expect(
        heroImages.any(
          (img) =>
              img.fit == BoxFit.cover &&
              img.alignment == const Alignment(0, -0.45),
        ),
        isTrue,
        reason: 'Portrait blurred hero backdrop should use upward Alignment(0, -0.45)',
      );
      expect(tester.takeException(), isNull);
    },
  );
}

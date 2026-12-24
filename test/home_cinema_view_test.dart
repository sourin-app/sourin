import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show PointerDeviceKind;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide Page;
import 'package:sourin_spike/core/device.dart';
import 'package:sourin_spike/core/ffi.dart' show SourinCore;
import 'package:sourin_spike/core/home_mode.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/sourin_api.dart'
    show SourinApi, WorkCoverCache;
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/design/icons/app_icons.dart';
import 'package:sourin_spike/shell.dart' show AppTab;
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/shell_layouts/bottom_bar_layout.dart';
import 'package:sourin_spike/ui/shell_layouts/miuix_shell_navigation.dart';
import 'package:sourin_spike/ui/home_page.dart';
import 'package:sourin_spike/ui/system_ui.dart';
import 'package:sourin_spike/ui/tokens.dart';
import 'package:sourin_spike/ui/widgets/home_cinema_view.dart';
import 'package:sourin_spike/ui/widgets/my_shelf.dart';
import 'package:sourin_spike/ui/widgets/poster_card.dart';

class _TestRealHttp extends HttpOverrides {}

const _sources = <ProviderManifest>[
  ProviderManifest(
    id: 'douban',
    name: '豆瓣推荐',
    capabilities: Capabilities(catalogOnly: true),
  ),
  ProviderManifest(
    id: 'srca',
    name: '星辰影视',
  ),
];

const _secHotMovies = Section(
  id: 'hot-movies',
  title: '热门电影',
  source: SectionSource(type: 'rank', rankId: 'movie_hot'),
);

const _secHotSeries = Section(
  id: 'hot-series',
  title: '热播剧集',
  source: SectionSource(type: 'category', categoryId: 'series'),
);

const _secHotAnime = Section(
  id: 'hot-anime',
  title: '热门动漫',
  source: SectionSource(type: 'category', categoryId: 'anime'),
);

const _secCustomLive = Section(
  id: 'custom-live',
  title: '正在直播',
  source: SectionSource(type: 'custom', key: 'live'),
);

const _secSrcaNew = Section(
  id: 'srca-new',
  title: '最新上线',
  source: SectionSource(type: 'category', categoryId: 'new'),
);

const _groups = <ProviderGroup>[
  ProviderGroup(
    provider: 'douban',
    providerName: '豆瓣推荐',
    sections: [_secHotMovies, _secHotSeries, _secHotAnime, _secCustomLive],
  ),
  ProviderGroup(
    provider: 'srca',
    providerName: '星辰影视',
    sections: [_secSrcaNew],
  ),
];

const _movie1 = MediaItem(
  id: 'douban:m1',
  title: '流浪地球三',
  year: '2026',
  note: '更新至 1 集',
  category: '科幻',
  badges: ['9.1 分', '4K HDR'],
);

const _movie2 = MediaItem(
  id: 'douban:m2',
  title: '长安三万里',
  year: '2025',
  note: '全 1 集',
  category: '动画',
  badges: ['8.8 分', '杜比视界'],
);

const _series1 = MediaItem(
  id: 'douban:s1',
  title: '繁花似锦',
  year: '2026',
  note: '更新至 16 集',
  category: '剧情',
  badges: ['8.7 分'],
);

const _anime1 = MediaItem(
  id: 'douban:a1',
  title: '灵笼二',
  year: '2026',
  note: '更新至 12 话',
  category: '动画',
  badges: ['9.0 分'],
);

const _srcaItem1 = MediaItem(
  id: 'srca:n1',
  title: '深海迷航',
  year: '2026',
  note: '更新至 8 集',
  category: '冒险',
  badges: ['8.5 分'],
);

final _itemsByKey = <String, List<MediaItem>>{
  'douban::hot-movies': const [_movie1, _movie2],
  'douban::hot-series': const [_series1],
  'douban::hot-anime': const [_anime1],
  'srca::srca-new': const [_srcaItem1],
};

List<MediaItem> _defaultItemsOf(String provider, String sectionId) =>
    _itemsByKey['$provider::$sectionId'] ?? const <MediaItem>[];

Widget _buildHost({
  required Brightness brightness,
  required Widget child,
}) {
  final theme = AppTheme.themeFor(brightness);
  return MaterialApp(
    theme: theme,
    builder: (_, body) => AppThemeHost(data: theme, child: body!),
    home: Scaffold(body: child),
  );
}

Future<List<int>> _backdropPng(int width) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const Color(0xff28688c), ui.BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, 180);
  try {
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    return png!.buffer.asUint8List();
  } finally {
    image.dispose();
    picture.dispose();
  }
}

Future<void> _waitForImage(
  WidgetTester t,
  bool Function() ready,
  String reason,
) async {
  final watch = Stopwatch()..start();
  while (!ready() && watch.elapsed < const Duration(seconds: 4)) {
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    await t.pump(const Duration(milliseconds: 30));
  }
  expect(ready(), isTrue, reason: reason);
}

MediaItem _currentHero(WidgetTester t, List<MediaItem> items) {
  final titles = t.widgetList<Text>(
    find.descendant(
      of: find.byKey(const ValueKey('home-cinema-hero')),
      matching: find.byType(Text),
    ),
  ).map((text) => text.data).toSet();
  return items.singleWhere((item) => titles.contains(item.title));
}

void main() {
  testWidgets('浅色主题影院大图状态栏与导航栏分别保持对比度', (t) async {
    Device.overrideKind(DeviceKind.touchOnly);
    addTearDown(() => Device.overrideKind(null));
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(402, 874);
    t.view.padding = const FakeViewPadding(top: 62, bottom: 34);
    t.view.viewPadding = t.view.padding;
    addTearDown(t.view.reset);
    await t.pumpWidget(_buildHost(
      brightness: Brightness.light,
      child: HomeCinemaView(
        enabledSources: _sources,
        currentSource: 'douban',
        groups: _groups,
        itemsOf: _defaultItemsOf,
        isSectionLoading: (_, __) => false,
        onRefresh: () async {},
        onPickSourceAndPlay: (_) {},
        autoRotateInterval: Duration.zero,
      ),
    ));
    await t.pumpAndSettle();
    final region = t.widget<SystemBarRegion>(find.descendant(
      of: find.byType(HomeCinemaView),
      matching: find.byType(SystemBarRegion),
    ));
    expect(region.brightness, Brightness.dark);
    expect(region.navigationBrightness, Brightness.light);
  });

  testWidgets(
    'iPhone 18 Pro 影院首页避让安全区，轮播横滑且海报呈 3 列多行网格',
    (t) async {
      t.view.devicePixelRatio = 3;
      t.view.physicalSize = const Size(1206, 2622);
      t.view.padding = const FakeViewPadding(top: 186, bottom: 102);
      t.view.viewPadding = t.view.padding;
      addTearDown(t.view.reset);
      final items = [
        for (var i = 0; i < 12; i++)
          MediaItem(id: 'douban:$i', title: '电影 $i'),
      ];
      final picked = <MediaItem>[];
      final home = HomeCinemaView(
        enabledSources: _sources,
        currentSource: 'douban',
        groups: _groups,
        itemsOf: (_, section) => section == 'hot-movies' ? items : const [],
        isSectionLoading: (_, __) => false,
        onRefresh: () async {},
        onPickSourceAndPlay: picked.add,
        autoRotateInterval: Duration.zero,
        random: math.Random(7),
      );
      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: Builder(
            builder: (context) => BottomBarShellLayout(
              nav: MiuixShellNavigation(
                current: AppTab.home,
                unread: 0,
                onSelect: (_) {},
              ),
            ).build(
              context: context,
              current: AppTab.home,
              onSelect: (_) {},
              body: SafeArea(bottom: false, child: home),
              tabs: AppTab.values,
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final hero = find.byKey(const Key('home-cinema-hero'));
      final nav = find.byKey(const Key('shell-navigation-bar'));
      expect(t.getRect(hero).top, 62);
      expect(t.getRect(nav).bottom, 830);
      final first = _currentHero(t, items);
      await t.drag(hero, const Offset(-220, 0));
      await t.pumpAndSettle();
      final second = _currentHero(t, items);
      expect(second.id, isNot(first.id));
      await t.tap(hero);
      expect(picked.single.id, second.id);
      final poster0 = find.byKey(const Key('home-cinema-poster-hot-movies-douban:0'));
      final poster1 = find.byKey(const Key('home-cinema-poster-hot-movies-douban:1'));
      final poster2 = find.byKey(const Key('home-cinema-poster-hot-movies-douban:2'));
      final poster3 = find.byKey(const Key('home-cinema-poster-hot-movies-douban:3'));
      final before = t.getRect(poster1);
      expect(before.top, lessThan(t.getRect(nav).top));
      // 402dp 窄屏下 3 列网格：前 3 张同行，第 4 张换到下一行，且总计最多 9 张（3 行）。
      expect(t.getRect(poster0).top, closeTo(before.top, 0.5));
      expect(t.getRect(poster2).top, closeTo(before.top, 0.5));
      expect(t.getRect(poster3).top, greaterThan(t.getRect(poster0).bottom));
      expect(
        find.byKey(const Key('home-cinema-poster-hot-movies-douban:8')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('home-cinema-poster-hot-movies-douban:9')),
        findsNothing,
      );
      expect(_currentHero(t, items).id, second.id);
      await t.tap(poster1);
      expect(picked.last.id, items[1].id);
      await t.tap(find.byKey(const Key('home-cinema-cat-hot-movies')));
      await t.pumpAndSettle();
      await t.flingFrom(const Offset(200, 700), const Offset(0, -600), 6000);
      await t.pumpAndSettle();
      final last = find.text(items.last.title).last;
      expect(t.getRect(last).bottom, lessThanOrEqualTo(t.getRect(nav).top));
      expect(t.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  group('HomeCinemaView layout & theme matrix', () {
    final viewports = <({String label, Size size})>[
      (label: 'desktop 1280x900', size: const Size(1280, 900)),
      (label: 'mobile 430x844', size: const Size(430, 844)),
    ];
    final themes = <Brightness>[Brightness.dark, Brightness.light];

    for (final vp in viewports) {
      for (final brightness in themes) {
        testWidgets(
          'renders cleanly without overflow on ${vp.label} (${brightness.name})',
          (t) async {
            t.view.devicePixelRatio = 1;
            t.view.physicalSize = vp.size;
            addTearDown(t.view.reset);

            final errors = <FlutterErrorDetails>[];
            final oldOnError = FlutterError.onError;
            FlutterError.onError = errors.add;
            addTearDown(() => FlutterError.onError = oldOnError);

            await t.pumpWidget(
              _buildHost(
                brightness: brightness,
                child: HomeCinemaView(
                  enabledSources: _sources,
                  currentSource: 'douban',
                  groups: _groups,
                  itemsOf: _defaultItemsOf,
                  isSectionLoading: (_, __) => false,
                  onSelectSource: (_) {},
                  onRefresh: () async {},
                  onPickSourceAndPlay: (_) {},
                  onBrowse: (_, __, ___) {},
                  autoRotateInterval: Duration.zero,
                  random: math.Random(7),
                  modeSwitchButton: const SizedBox(
                    width: 36,
                    height: 36,
                    child: Icon(AppIcons.tune, size: 18),
                  ),
                ),
              ),
            );
            await t.pumpAndSettle();

            expect(errors, isEmpty);
            expect(t.takeException(), isNull);
            expect(find.byKey(const ValueKey('home-cinema-hero')), findsOneWidget);
            expect(
              find.byKey(const ValueKey('home-cinema-cat-bar')),
              findsOneWidget,
            );
            // Simplified hero: no play button, favorite button, or counter;
            // hover-only prev/next + progress controls stay hidden until hovered.
            expect(find.byKey(const ValueKey('home-cinema-hero-play')), findsNothing);
            expect(find.byKey(const ValueKey('home-cinema-hero-fav')), findsNothing);
            final hoverControls = t.widget<AnimatedOpacity>(
              find.byKey(const ValueKey('home-cinema-hero-hover-controls')),
            );
            expect(hoverControls.opacity, 0.0);
            expect(find.textContaining(' / '), findsNothing);
            // Custom section must be skipped from category bar and content.
            expect(find.text('正在直播'), findsNothing);
            // Elevated hero height while leaving room for category bar below.
            final heroRect = t.getRect(
              find.byKey(const ValueKey('home-cinema-hero')),
            );
            final catRect = t.getRect(
              find.byKey(const ValueKey('home-cinema-cat-bar')),
            );
            final expectedHeight = vp.size.width <= 720
                ? (vp.size.height * 0.46).clamp(320.0, 440.0)
                : (vp.size.height * 0.56).clamp(440.0, 620.0);
            expect(heroRect.height, closeTo(expectedHeight, 0.5));
            expect(catRect.bottom, lessThan(vp.size.height));
          },
        );
      }
    }
  });

  testWidgets(
    'hovering lower poster cards does not switch the top cinema hero',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);

      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: _groups,
            itemsOf: _defaultItemsOf,
            isSectionLoading: (_, __) => false,
            onSelectSource: (_) {},
            onRefresh: () async {},
            onPickSourceAndPlay: (_) {},
            autoRotateInterval: Duration.zero,
            random: math.Random(1),
          ),
        ),
      );
      await t.pumpAndSettle();

      final heroFinder = find.byKey(const ValueKey('home-cinema-hero'));
      final initialTitle = <String>['流浪地球三', '长安三万里', '繁花似锦', '灵笼二']
          .firstWhere(
            (title) => find
                .descendant(of: heroFinder, matching: find.text(title))
                .evaluate()
                .isNotEmpty,
          );

      final targetPosterKey = initialTitle == '长安三万里'
          ? const ValueKey('home-cinema-poster-hot-movies-douban:m1')
          : const ValueKey('home-cinema-poster-hot-movies-douban:m2');
      final targetPoster = find.byKey(targetPosterKey);
      expect(targetPoster, findsOneWidget);

      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await t.pump();
      await mouse.moveTo(t.getCenter(targetPoster));
      await t.pumpAndSettle();

      expect(
        find.descendant(of: heroFinder, matching: find.text(initialTitle)),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'tapping anywhere on the hero stage and poster card both invoke onPickSourceAndPlay',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);

      final picked = <MediaItem>[];
      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: _groups,
            itemsOf: _defaultItemsOf,
            isSectionLoading: (_, __) => false,
            onSelectSource: (_) {},
            onRefresh: () async {},
            onPickSourceAndPlay: picked.add,
            autoRotateInterval: Duration.zero,
            random: math.Random(1),
          ),
        ),
      );
      await t.pumpAndSettle();

      await t.tap(find.byKey(const ValueKey('home-cinema-hero')));
      await t.pump();
      expect(picked.length, 1);

      final secondPoster = find.byKey(
        const ValueKey('home-cinema-poster-hot-movies-douban:m2'),
      );
      await t.tap(secondPoster);
      await t.pump();
      expect(picked.length, 2);
      expect(picked.last.id, 'douban:m2');
    },
  );

  testWidgets(
    'category pills filter to a single-category grid and restore rails on 全部',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);

      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: _groups,
            itemsOf: _defaultItemsOf,
            isSectionLoading: (_, __) => false,
            onSelectSource: (_) {},
            onRefresh: () async {},
            onPickSourceAndPlay: (_) {},
          ),
        ),
      );
      await t.pumpAndSettle();

      expect(find.byType(SliverGrid), findsNothing);
      expect(
        find.byKey(const ValueKey('home-cinema-poster-hot-movies-douban:m1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('home-cinema-poster-hot-series-douban:s1')),
        findsOneWidget,
      );

      await t.tap(find.byKey(const ValueKey('home-cinema-cat-hot-series')));
      await t.pumpAndSettle();

      expect(find.byType(SliverGrid), findsOneWidget);
      expect(
        find.byKey(const ValueKey('home-cinema-poster-hot-series-douban:s1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('home-cinema-poster-hot-movies-douban:m1')),
        findsNothing,
      );

      await t.tap(find.byKey(const ValueKey('home-cinema-cat-__all__')));
      await t.pumpAndSettle();

      expect(find.byType(SliverGrid), findsNothing);
      expect(
        find.byKey(const ValueKey('home-cinema-poster-hot-movies-douban:m1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('home-cinema-poster-hot-series-douban:s1')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'browse all and refresh buttons invoke callbacks without top source bar',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);

      var currentSource = 'douban';
      final selectedSources = <String>[];
      final browseCalls = <({String provider, String title, String type})>[];
      var refreshCount = 0;

      late StateSetter hostSetState;
      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: StatefulBuilder(
            builder: (context, setState) {
              hostSetState = setState;
              return HomeCinemaView(
                enabledSources: _sources,
                currentSource: currentSource,
                groups: _groups,
                itemsOf: _defaultItemsOf,
                isSectionLoading: (_, __) => false,
                autoRotateInterval: Duration.zero,
                onSelectSource: (id) {
                  selectedSources.add(id);
                  hostSetState(() => currentSource = id);
                },
                onRefresh: () async {
                  refreshCount++;
                },
                onPickSourceAndPlay: (_) {},
                onBrowse: (provider, title, src) {
                  browseCalls.add((
                    provider: provider,
                    title: title,
                    type: src.type,
                  ));
                },
              );
            },
          ),
        ),
      );
      await t.pumpAndSettle();

      // Browse all button on first section.
      await t.tap(find.byKey(const ValueKey('home-cinema-browse-hot-movies')));
      await t.pump();
      expect(browseCalls, [
        (provider: 'douban', title: '热门电影', type: 'rank'),
      ]);

      // Refresh button.
      await t.tap(find.byKey(const ValueKey('home-cinema-refresh')));
      await t.pump();
      expect(refreshCount, 1);

      // Top source switch bar is removed in cinema view.
      expect(find.text('星辰影视'), findsNothing);
      expect(selectedSources, isEmpty);
      final heroFinder = find.byKey(const ValueKey('home-cinema-hero'));
      expect(heroFinder, findsOneWidget);
    },
  );

  testWidgets(
    'rotates silently across >8 multi-category items without cap and loops from start',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);

      final manyItems = <String, List<MediaItem>>{
        'douban::hot-movies': [
          for (var i = 1; i <= 5; i++)
            MediaItem(id: 'douban:m$i', title: '电影作品$i', year: '2026'),
        ],
        'douban::hot-series': [
          for (var i = 1; i <= 4; i++)
            MediaItem(id: 'douban:s$i', title: '剧集作品$i', year: '2026'),
        ],
        'douban::hot-anime': [
          for (var i = 1; i <= 3; i++)
            MediaItem(id: 'douban:a$i', title: '动漫作品$i', year: '2026'),
        ],
      };
      final allTitles = manyItems.values.expand((l) => l.map((e) => e.title)).toList();
      expect(allTitles.length, 12);

      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: _groups,
            itemsOf: (p, s) => manyItems['$p::$s'] ?? const <MediaItem>[],
            isSectionLoading: (_, __) => false,
            onRefresh: () async {},
            onPickSourceAndPlay: (_) {},
            autoRotateInterval: const Duration(seconds: 8),
            random: math.Random(42),
          ),
        ),
      );
      await t.pumpAndSettle();

      final heroFinder = find.byKey(const ValueKey('home-cinema-hero'));
      String currentHeroTitle() => allTitles.firstWhere(
            (title) => find
                .descendant(of: heroFinder, matching: find.text(title))
                .evaluate()
                .isNotEmpty,
          );

      final sequence = <String>[currentHeroTitle()];
      for (var step = 0; step < 12; step++) {
        await t.pump(const Duration(seconds: 8));
        await t.pumpAndSettle();
        sequence.add(currentHeroTitle());
      }

      // First 12 entries cover all 12 items (exceeds old cap of 8) across all 3 categories.
      expect(sequence.take(12).toSet(), allTitles.toSet());
      // 13th entry loops back to the start of the round.
      expect(sequence[12], sequence[0]);
    },
  );

  testWidgets(
    'preloads wide frames past consecutive misses and keeps rotation, drags and taps in sync',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);
      final previousHttp = HttpOverrides.current;
      HttpOverrides.global = _TestRealHttp();
      addTearDown(() => HttpOverrides.global = previousHttp);

      const widths = {1: 320, 9: 352, 10: 384};
      final images = <int, List<int>>{};
      final served = <int>{};
      late HttpServer server;
      await t.runAsync(() async {
        for (final entry in widths.entries) {
          images[entry.key] = await _backdropPng(entry.value);
        }
        images[4] = images[1]!.sublist(0, 32);
        images[5] = await _backdropPng(120);
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          final slot = int.parse(request.uri.pathSegments.single);
          request.response.persistentConnection = false;
          request.response.headers.contentType = ContentType('image', 'png');
          request.response.add(images[slot]!);
          await request.response.close();
          served.add(slot);
        });
      });
      addTearDown(() => server.close(force: true));

      const interval = Duration(seconds: 30);
      final items = [
        for (var i = 1; i <= 10; i++) MediaItem(id: 'douban:$i', title: '推荐作品$i'),
      ];
      // Bind responses on first lookup so the gap survives any shuffle order.
      final slots = <String, int>{};
      final picked = <MediaItem>[];
      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: _groups,
            itemsOf: (_, section) => switch (section) {
              'hot-movies' => items.sublist(0, 5),
              'hot-series' => items.sublist(5),
              _ => const [],
            },
            isSectionLoading: (_, __) => false,
            onRefresh: () async {},
            onPickSourceAndPlay: picked.add,
            autoRotateInterval: interval,
            random: math.Random(17),
            fetchHeroBackdrop: (id) async {
              final slot = slots.putIfAbsent('douban:$id', () => slots.length + 1);
              if (slot == 3) throw const HttpException('Backdrop unavailable');
              if (!images.containsKey(slot)) return null;
              return 'http://127.0.0.1:${server.port}/$slot';
            },
          ),
        ),
      );

      final hero = find.byKey(const ValueKey('home-cinema-hero'));
      final frames = find.descendant(of: hero, matching: find.byType(RawImage));
      await _waitForImage(
        t,
        () => served.containsAll(images.keys) &&
            PaintingBinding.instance.imageCache.pendingImageCount == 0 &&
            t.widgetList<RawImage>(frames).any((frame) => frame.image != null),
        'The current frame and both upcoming wide frames must load before rotation',
      );
      await t.pumpAndSettle();

      Future<String> checkHero() async {
        final item = _currentHero(t, items);
        final width = widths[slots[item.id]];
        expect(width, isNotNull, reason: 'Unexpected hero ${item.id}');
        expect(
          t.widgetList<RawImage>(frames).map((frame) => frame.image?.width),
          contains(width),
          reason: 'The decoded frame must match ${item.title}',
        );
        final before = picked.length;
        await t.tap(hero);
        await t.pump();
        expect(picked, hasLength(before + 1));
        expect(picked.last.id, item.id);
        return item.id;
      }

      final round = [await checkHero()];
      for (var step = 0; step < widths.length; step++) {
        await t.pump(interval);
        await t.pumpAndSettle();
        round.add(await checkHero());
      }
      expect(round.take(3).toSet(), {
        for (final entry in slots.entries)
          if (widths.containsKey(entry.value)) entry.key,
      });
      expect(round.last, round.first);

      await t.drag(hero, const Offset(240, 0));
      await t.pumpAndSettle();
      expect(await checkHero(), round[2]);
      await t.drag(hero, const Offset(-240, 0));
      await t.pump();
      await t.drag(hero, const Offset(-240, 0));
      await t.pumpAndSettle();
      expect(await checkHero(), round[1]);

      await t.tap(find.byKey(const ValueKey('home-cinema-cat-hot-series')));
      await t.pumpAndSettle();
      for (final item in items.skip(5)) {
        expect(
          find.byKey(ValueKey('home-cinema-poster-hot-series-${item.id}')),
          findsOneWidget,
        );
      }
      expect(t.takeException(), isNull);
    },
  );

  for (final source in const ['douban', 'srca']) {
    testWidgets('keeps rotating without usable backdrops for $source', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);
      final items = [
        for (var i = 1; i <= 3; i++) MediaItem(id: '$source:$i', title: '无横图作品$i'),
      ];
      final sectionId = source == 'douban' ? 'hot-movies' : 'srca-new';
      final requested = <String>{};
      final picked = <MediaItem>[];
      const interval = Duration(seconds: 8);
      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: source,
            groups: _groups,
            itemsOf: (_, section) => section == sectionId ? items : const [],
            isSectionLoading: (_, __) => false,
            onRefresh: () async {},
            onPickSourceAndPlay: picked.add,
            autoRotateInterval: interval,
            random: math.Random(4),
            fetchHeroBackdrop: (id) async {
              requested.add(id);
              return null;
            },
          ),
        ),
      );
      await t.pumpAndSettle();

      final hero = find.byKey(const ValueKey('home-cinema-hero'));
      final first = _currentHero(t, items);
      await t.pump(interval);
      await t.pumpAndSettle();
      expect(_currentHero(t, items).id, isNot(first.id));
      await t.drag(hero, const Offset(240, 0));
      await t.pumpAndSettle();
      expect(_currentHero(t, items).id, first.id);
      await t.tap(hero);
      await t.pump();
      expect(picked.single.id, first.id);
      expect(requested, source == 'douban' ? {'1', '2', '3'} : isEmpty);
    });
  }

  testWidgets(
    'hover prev/next buttons step bidirectionally across wide frames, reject 4:3 images, and still step without backdrops',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);
      final previousHttp = HttpOverrides.current;
      HttpOverrides.global = _TestRealHttp();
      addTearDown(() => HttpOverrides.global = previousHttp);

      final images = <int, List<int>>{};
      final served = <int>{};
      late HttpServer server;
      await t.runAsync(() async {
        images[1] = await _backdropPng(320); // 16:9 wide
        images[2] = await _backdropPng(240); // 4:3 non-wide (must be rejected)
        images[3] = await _backdropPng(120); // portrait (must be rejected)
        images[4] = await _backdropPng(368); // wide
        images[5] = await _backdropPng(400); // wide
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          final slot = int.parse(request.uri.pathSegments.single);
          request.response.persistentConnection = false;
          request.response.headers.contentType = ContentType('image', 'png');
          request.response.add(images[slot]!);
          await request.response.close();
          served.add(slot);
        });
      });
      addTearDown(() => server.close(force: true));

      final items = [
        for (var i = 1; i <= 6; i++) MediaItem(id: 'douban:$i', title: '按钮测试$i'),
      ];
      final slots = <String, int>{};
      final picked = <MediaItem>[];
      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: _groups,
            itemsOf: (_, section) => section == 'hot-movies' ? items : const [],
            isSectionLoading: (_, __) => false,
            onRefresh: () async {},
            onPickSourceAndPlay: picked.add,
            autoRotateInterval: Duration.zero,
            random: math.Random(9),
            fetchHeroBackdrop: (id) async {
              final slot = slots.putIfAbsent('douban:$id', () => slots.length + 1);
              if (!images.containsKey(slot)) return null;
              return 'http://127.0.0.1:${server.port}/$slot';
            },
          ),
        ),
      );

      final hero = find.byKey(const ValueKey('home-cinema-hero'));
      final frames = find.descendant(of: hero, matching: find.byType(RawImage));
      await _waitForImage(
        t,
        () => served.containsAll(images.keys) &&
            PaintingBinding.instance.imageCache.pendingImageCount == 0 &&
            t.widgetList<RawImage>(frames).any((frame) => frame.image != null),
        'Wide backdrops must decode while rejecting 4:3 and portrait images',
      );
      await t.pumpAndSettle();

      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(t.getCenter(hero));
      await t.pumpAndSettle();

      final prevBtn = find.byKey(const ValueKey('home-cinema-hero-prev'));
      final nextBtn = find.byKey(const ValueKey('home-cinema-hero-next'));
      const wideWidths = {1: 320, 4: 368, 5: 400};

      String assertWideHero() {
        final item = _currentHero(t, items);
        final expectedWidth = wideWidths[slots[item.id]];
        expect(expectedWidth, isNotNull, reason: 'Unexpected non-wide ${item.id}');
        expect(
          t.widgetList<RawImage>(frames).map((frame) => frame.image?.width),
          contains(expectedWidth),
        );
        return item.id;
      }

      final first = assertWideHero();
      await t.tap(nextBtn);
      await t.pumpAndSettle();
      final second = assertWideHero();
      expect(second, isNot(first));

      await t.tap(nextBtn);
      await t.pumpAndSettle();
      final third = assertWideHero();
      expect({first, second, third}, hasLength(3));

      // Wrap forward back to first, then step left across index 0 to third.
      await t.tap(nextBtn);
      await t.pumpAndSettle();
      expect(assertWideHero(), first);

      await t.tap(prevBtn);
      await t.pumpAndSettle();
      expect(assertWideHero(), third);

      await t.tap(prevBtn);
      await t.pumpAndSettle();
      expect(assertWideHero(), second);

      await t.tapAt(t.getTopLeft(hero) + const Offset(40, 40));
      await t.pump();
      expect(picked.single.id, second);

      // Verify all-miss queue still responds to both < and > buttons.
      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            key: const ValueKey('all-miss-hover-buttons'),
            enabledSources: _sources,
            currentSource: 'douban',
            groups: _groups,
            itemsOf: (_, section) =>
                section == 'hot-movies' ? items.take(3).toList() : const [],
            isSectionLoading: (_, __) => false,
            onRefresh: () async {},
            onPickSourceAndPlay: (_) {},
            autoRotateInterval: Duration.zero,
            random: math.Random(5),
            fetchHeroBackdrop: (_) async => null,
          ),
        ),
      );
      await t.pumpAndSettle();
      await mouse.moveTo(t.getCenter(hero));
      await t.pumpAndSettle();
      final fallbackFirst = _currentHero(t, items.take(3).toList()).id;
      await t.tap(nextBtn);
      await t.pumpAndSettle();
      final fallbackSecond = _currentHero(t, items.take(3).toList()).id;
      expect(fallbackSecond, isNot(fallbackFirst));
      await t.tap(prevBtn);
      await t.pumpAndSettle();
      expect(_currentHero(t, items.take(3).toList()).id, fallbackFirst);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'probes past >10 consecutive misses on step and clears awaitingStep when no other wide hero exists',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);
      final previousHttp = HttpOverrides.current;
      HttpOverrides.global = _TestRealHttp();
      addTearDown(() => HttpOverrides.global = previousHttp);

      final images = <int, List<int>>{};
      final served = <int>{};
      late HttpServer server;
      await t.runAsync(() async {
        images[1] = await _backdropPng(320);
        images[13] = await _backdropPng(368);
        images[2] = await _backdropPng(352);
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          final slot = int.parse(request.uri.pathSegments.single);
          request.response.persistentConnection = false;
          request.response.headers.contentType = ContentType('image', 'png');
          request.response.add(images[slot]!);
          await request.response.close();
          served.add(slot);
        });
      });
      addTearDown(() => server.close(force: true));

      final items = [
        for (var i = 1; i <= 14; i++) MediaItem(id: 'douban:$i', title: '长队列$i'),
      ];
      final slots = <String, int>{};
      final slot13Gate = Completer<String?>();
      final picked = <MediaItem>[];
      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: _groups,
            itemsOf: (_, section) => section == 'hot-movies' ? items : const [],
            isSectionLoading: (_, __) => false,
            onRefresh: () async {},
            onPickSourceAndPlay: picked.add,
            autoRotateInterval: Duration.zero,
            random: math.Random(13),
            fetchHeroBackdrop: (id) async {
              final slot = slots.putIfAbsent('douban:$id', () => slots.length + 1);
              if (slot == 1) return 'http://127.0.0.1:${server.port}/1';
              if (slot == 13) return slot13Gate.future;
              return null;
            },
          ),
        ),
      );

      final hero = find.byKey(const ValueKey('home-cinema-hero'));
      final frames = find.descendant(of: hero, matching: find.byType(RawImage));
      await _waitForImage(
        t,
        () => served.contains(1) &&
            slots.length == 10 &&
            t.widgetList<RawImage>(frames).any((f) => f.image?.width == 320),
        'Startup should stop after 10 attempts with slot 1 loaded',
      );
      await t.pumpAndSettle();

      final slot1Item = _currentHero(t, items);
      expect(slots[slot1Item.id], 1);

      // Step forward: must stay on slot 1 while probing slots 11..13.
      await t.drag(hero, const Offset(-240, 0));
      await t.pump();
      await t.pump(const Duration(milliseconds: 50));
      expect(_currentHero(t, items).id, slot1Item.id);
      await t.tap(hero);
      await t.pump();
      expect(picked.single.id, slot1Item.id);

      // Release slot 13 -> hero advances to slot 13 once decoded.
      slot13Gate.complete('http://127.0.0.1:${server.port}/13');
      await _waitForImage(
        t,
        () => served.contains(13) &&
            t.widgetList<RawImage>(frames).any((f) => f.image?.width == 368),
        'Hero should switch to slot 13 once decoded',
      );
      await t.pumpAndSettle();
      final slot13Item = _currentHero(t, items);
      expect(slots[slot13Item.id], 13);
      await t.tap(hero);
      await t.pump();
      expect(picked.last.id, slot13Item.id);

      // Single-wide-hero queue: stepping clears awaitingStep cleanly when nothing can be fetched,
      // so later cooldown recovery adds slot 2 without an unexpected unsolicited jump.
      var now = DateTime(2026, 12, 15, 12, 0, 0);
      var allowSlot2 = false;
      final smallItems = items.take(3).toList();
      final smallSlots = <String, int>{};
      served.clear();
      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            key: const ValueKey('single-wide-no-latch'),
            enabledSources: _sources,
            currentSource: 'douban',
            groups: _groups,
            itemsOf: (_, section) =>
                section == 'hot-movies' ? smallItems : const [],
            isSectionLoading: (_, __) => false,
            onRefresh: () async {},
            onPickSourceAndPlay: (_) {},
            autoRotateInterval: Duration.zero,
            random: math.Random(2),
            clock: () => now,
            fetchHeroBackdrop: (id) async {
              final slot = smallSlots.putIfAbsent(
                'douban:$id',
                () => smallSlots.length + 1,
              );
              if (slot == 1) return 'http://127.0.0.1:${server.port}/1';
              if (slot == 2 && allowSlot2) {
                return 'http://127.0.0.1:${server.port}/2';
              }
              return null;
            },
          ),
        ),
      );
      await _waitForImage(
        t,
        () => smallSlots.length == 3 &&
            t.widgetList<RawImage>(frames).any((f) => f.image?.width == 320),
        'Slot 1 should load while slots 2 and 3 miss',
      );
      await t.pumpAndSettle();
      final onlyWide = _currentHero(t, smallItems);
      expect(smallSlots[onlyWide.id], 1);

      // Drag when slots 2 and 3 are in cooldown: stays on slot 1 and clears awaitingStep.
      await t.drag(hero, const Offset(-240, 0));
      await t.pumpAndSettle();
      expect(_currentHero(t, smallItems).id, onlyWide.id);

      // After cooldown expires, slot 2 recovers in background without an unexpected jump.
      allowSlot2 = true;
      now = now.add(const Duration(seconds: 61));
      await t.pump(const Duration(seconds: 61));
      await _waitForImage(
        t,
        () => served.contains(2) &&
            PaintingBinding.instance.imageCache.pendingImageCount == 0,
        'Slot 2 should retry and decode after 60s cooldown',
      );
      await t.pumpAndSettle();
      expect(_currentHero(t, smallItems).id, onlyWide.id);

      // Now stepping switches immediately to recovered slot 2.
      await t.drag(hero, const Offset(-240, 0));
      await t.pumpAndSettle();
      expect(smallSlots[_currentHero(t, smallItems).id], 2);
      expect(
        t.widgetList<RawImage>(frames).map((f) => f.image?.width),
        contains(352),
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'recovers after cooldown without rotate timer and demotes runtime backdrop render failures',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);
      final previousHttp = HttpOverrides.current;
      HttpOverrides.global = _TestRealHttp();
      addTearDown(() => HttpOverrides.global = previousHttp);

      final images = <int, List<int>>{};
      var failSlot1Http = false;
      var slot1FailedHits = 0;
      late HttpServer server;
      await t.runAsync(() async {
        images[1] = await _backdropPng(320);
        images[2] = await _backdropPng(352);
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          final slot = int.parse(request.uri.pathSegments.single);
          request.response.persistentConnection = false;
          if (slot == 1 && failSlot1Http) {
            slot1FailedHits++;
            request.response.statusCode = 503;
            await request.response.close();
            return;
          }
          request.response.headers.contentType = ContentType('image', 'png');
          request.response.add(images[slot]!);
          await request.response.close();
        });
      });
      addTearDown(() => server.close(force: true));

      var now = DateTime(2026, 12, 15, 14, 0, 0);
      var failFetch = true;
      var fetchCalls = 0;
      final items = [
        const MediaItem(id: 'douban:101', title: '恢复作品A'),
        const MediaItem(id: 'douban:102', title: '恢复作品B'),
      ];
      final slots = <String, int>{};

      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: _groups,
            itemsOf: (_, section) => section == 'hot-movies' ? items : const [],
            isSectionLoading: (_, __) => false,
            onRefresh: () async {},
            onPickSourceAndPlay: (_) {},
            autoRotateInterval: Duration.zero,
            random: math.Random(3),
            clock: () => now,
            fetchHeroBackdrop: (id) async {
              fetchCalls++;
              final slot = slots.putIfAbsent('douban:$id', () => slots.length + 1);
              if (failFetch) {
                throw const HttpException('temporary 503');
              }
              return 'http://127.0.0.1:${server.port}/$slot';
            },
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(fetchCalls, 2);

      // Before cooldown ends, no retry occurs.
      now = now.add(const Duration(seconds: 30));
      await t.pump(const Duration(seconds: 30));
      expect(fetchCalls, 2);

      // After cooldown expires, retry timer automatically recovers both wide frames.
      failFetch = false;
      now = now.add(const Duration(seconds: 31));
      await t.pump(const Duration(seconds: 31));
      final hero = find.byKey(const ValueKey('home-cinema-hero'));
      final frames = find.descendant(of: hero, matching: find.byType(RawImage));
      await _waitForImage(
        t,
        () => fetchCalls >= 4 &&
            PaintingBinding.instance.imageCache.pendingImageCount == 0 &&
            t.widgetList<RawImage>(frames).any((f) => f.image?.width == 320),
        'Cooldown retry timer should recover wide backdrops automatically',
      );
      await t.pumpAndSettle();

      // Step to slot 2, evict cache, fail slot 1 with HTTP 503, then step to slot 1 ->
      // runtime onBackdropFailed must demote slot 1 and switch back to slot 2.
      await t.drag(hero, const Offset(-240, 0));
      await t.pumpAndSettle();
      expect(slots[_currentHero(t, items).id], 2);

      failSlot1Http = true;
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();

      await t.drag(hero, const Offset(-240, 0));
      await t.pump();
      await _waitForImage(
        t,
        () {
          if (slot1FailedHits == 0) return false;
          final titles = t
              .widgetList<Text>(
                find.descendant(of: hero, matching: find.byType(Text)),
              )
              .map((text) => text.data)
              .toSet();
          final slot1Title = items
              .singleWhere((item) => slots[item.id] == 1)
              .title;
          final slot2Title = items
              .singleWhere((item) => slots[item.id] == 2)
              .title;
          return !titles.contains(slot1Title) &&
              titles.contains(slot2Title) &&
              t.widgetList<RawImage>(frames).any((f) => f.image?.width == 352);
        },
        'Runtime backdrop render failure must fall back to the other wide hero',
      );
      await t.pumpAndSettle();
      expect(slot1FailedHits, greaterThan(0));
      expect(slots[_currentHero(t, items).id], 2);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'cancels and isolates stale backdrop responses across source switches',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);
      final previousHttp = HttpOverrides.current;
      HttpOverrides.global = _TestRealHttp();
      addTearDown(() => HttpOverrides.global = previousHttp);

      final imageBytes = await t.runAsync(() => _backdropPng(320));
      var httpHits = 0;
      late HttpServer server;
      await t.runAsync(() async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          httpHits++;
          request.response.persistentConnection = false;
          request.response.headers.contentType = ContentType('image', 'png');
          request.response.add(imageBytes!);
          await request.response.close();
        });
      });
      addTearDown(() => server.close(force: true));

      const doubanItems = [
        MediaItem(id: 'douban:501', title: '豆瓣源作品'),
      ];
      const srcaItems = [
        MediaItem(id: 'srca:901', title: '星辰源作品'),
      ];
      final firstLookup = Completer<String?>();
      var lookupCount = 0;
      var currentSource = 'douban';
      late StateSetter hostSetState;

      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: StatefulBuilder(
            builder: (context, setState) {
              hostSetState = setState;
              return HomeCinemaView(
                enabledSources: _sources,
                currentSource: currentSource,
                groups: _groups,
                itemsOf: (provider, section) {
                  if (provider == 'douban' && section == 'hot-movies') {
                    return doubanItems;
                  }
                  if (provider == 'srca' && section == 'srca-new') {
                    return srcaItems;
                  }
                  return const [];
                },
                isSectionLoading: (_, __) => false,
                onRefresh: () async {},
                onPickSourceAndPlay: (_) {},
                autoRotateInterval: Duration.zero,
                random: math.Random(1),
                fetchHeroBackdrop: (id) {
                  lookupCount++;
                  if (lookupCount == 1) return firstLookup.future;
                  return Future<String?>.value(
                    'http://127.0.0.1:${server.port}/fresh',
                  );
                },
              );
            },
          ),
        ),
      );
      await t.pump();
      expect(lookupCount, 1);

      // Switch to srca while douban lookup is still in flight.
      hostSetState(() => currentSource = 'srca');
      await t.pumpAndSettle();
      expect(_currentHero(t, srcaItems).id, 'srca:901');

      // Complete stale douban request -> must be ignored without decoding or polluting srca.
      firstLookup.complete('http://127.0.0.1:${server.port}/stale');
      await t.pumpAndSettle();
      expect(httpHits, 0);
      expect(_currentHero(t, srcaItems).id, 'srca:901');

      // Switch back to douban -> fresh lookup must run and decode cleanly.
      hostSetState(() => currentSource = 'douban');
      await t.pump();
      final hero = find.byKey(const ValueKey('home-cinema-hero'));
      final frames = find.descendant(of: hero, matching: find.byType(RawImage));
      await _waitForImage(
        t,
        () => lookupCount == 2 &&
            httpHits == 1 &&
            t.widgetList<RawImage>(frames).any((f) => f.image?.width == 320),
        'Returning to douban must start a fresh backdrop load',
      );
      await t.pumpAndSettle();
      expect(_currentHero(t, doubanItems).id, 'douban:501');
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'prioritizes valid watch history categories, excludes watched title and catalog/disabled sources, and merges incremental items',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);

      final itemsByKey = <String, List<MediaItem>>{
        'douban::hot-movies': const [
          MediaItem(id: 'douban:m1', title: '流浪地球三', year: '2026'),
          MediaItem(id: 'douban:m2', title: '长安三万里', year: '2025'),
        ],
        'douban::hot-series': const [
          MediaItem(id: 'douban:s1', title: '繁花似锦', year: '2026'),
          MediaItem(id: 'douban:s2', title: '三体剧版', year: '2025'),
        ],
        'douban::hot-anime': const [
          MediaItem(id: 'douban:a1', title: '灵笼二', year: '2026'),
        ],
      };

      // Valid history from enabled non-catalog source 'srca':
      // 1) movie '流浪地球三' (matches hot-movies and should be excluded itself)
      // 2) series episode '第3集' (matches hot-series)
      // Invalid entries (disabled source & catalogOnly douban) must be ignored (so hot-anime is excluded).
      const history = <HistoryEntry>[
        HistoryEntry(
          key: 'srca:m1',
          provider: 'srca',
          nativeId: 'm1',
          title: '流浪地球三',
          episodeTitle: '正片',
        ),
        HistoryEntry(
          key: 'srca:s9',
          provider: 'srca',
          nativeId: 's9',
          title: '庆余年',
          episodeTitle: '第3集',
        ),
        HistoryEntry(
          key: 'disabled-src:a9',
          provider: 'disabled-src',
          nativeId: 'a9',
          title: '鬼灭之刃动漫',
          episodeTitle: '第1话',
        ),
        HistoryEntry(
          key: 'douban:a1',
          provider: 'douban',
          nativeId: 'a1',
          title: '灵笼二',
          episodeTitle: '动漫第2话',
        ),
      ];

      var revision = 0;
      late StateSetter hostSetState;
      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: StatefulBuilder(
            builder: (context, setState) {
              hostSetState = setState;
              return HomeCinemaView(
                key: const ValueKey('cinema-history-test'),
                enabledSources: _sources,
                currentSource: 'douban',
                groups: _groups,
                itemsOf: (p, s) => itemsByKey['$p::$s'] ?? const <MediaItem>[],
                isSectionLoading: (_, __) => revision < 0,
                watchHistory: history,
                onRefresh: () async {},
                onPickSourceAndPlay: (_) {},
                autoRotateInterval: const Duration(seconds: 8),
                random: math.Random(11),
              );
            },
          ),
        ),
      );
      await t.pumpAndSettle();

      final heroFinder = find.byKey(const ValueKey('home-cinema-hero'));
      final allKnownTitles = ['流浪地球三', '长安三万里', '繁花似锦', '三体剧版', '灵笼二', '新增热剧'];
      String currentHeroTitle() => allKnownTitles.firstWhere(
            (title) => find
                .descendant(of: heroFinder, matching: find.text(title))
                .evaluate()
                .isNotEmpty,
          );

      // Recommendation label must indicate history-based category recommendation.
      final labelWidget = t.widget<Text>(
        find.descendant(
          of: find.byKey(const ValueKey('home-cinema-hero-recommend-label')),
          matching: find.byType(Text),
        ),
      );
      expect(labelWidget.data, startsWith('观影推荐 · '));

      final seenFirstRound = <String>{currentHeroTitle()};
      for (var i = 0; i < 2; i++) {
        await t.pump(const Duration(seconds: 8));
        await t.pumpAndSettle();
        seenFirstRound.add(currentHeroTitle());
      }

      // Only matched categories (hot-movies + hot-series) excluding watched '流浪地球三' and unmatched '灵笼二'.
      expect(seenFirstRound, {'长安三万里', '繁花似锦', '三体剧版'});

      // Incrementally arrive a new item in hot-series; it must be merged into unplayed queue without interrupting current item.
      final beforeMerge = currentHeroTitle();
      hostSetState(() {
        revision++;
        itemsByKey['douban::hot-series'] = const [
          MediaItem(id: 'douban:s1', title: '繁花似锦', year: '2026'),
          MediaItem(id: 'douban:s2', title: '三体剧版', year: '2025'),
          MediaItem(id: 'douban:s3', title: '新增热剧', year: '2026'),
        ];
      });
      await t.pumpAndSettle();
      expect(currentHeroTitle(), beforeMerge);

      final seenAfterMerge = <String>{beforeMerge};
      for (var i = 0; i < 4; i++) {
        await t.pump(const Duration(seconds: 8));
        await t.pumpAndSettle();
        seenAfterMerge.add(currentHeroTitle());
      }
      expect(seenAfterMerge, contains('新增热剧'));
    },
  );

  testWidgets(
    'light and dark hero scrims stay compact in bottom-left and bottom seam without washing out upper artwork',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);

      for (final brightness in const [Brightness.light, Brightness.dark]) {
        await t.pumpWidget(
          _buildHost(
            brightness: brightness,
            child: HomeCinemaView(
              enabledSources: _sources,
              currentSource: 'douban',
              groups: _groups,
              itemsOf: _defaultItemsOf,
              isSectionLoading: (_, __) => false,
              onRefresh: () async {},
              onPickSourceAndPlay: (_) {},
              autoRotateInterval: Duration.zero,
              random: math.Random(1),
            ),
          ),
        );
        await t.pumpAndSettle();

        final heroRect = t.getRect(
          find.byKey(const ValueKey('home-cinema-hero')),
        );
        final leftScrimFinder = find.byKey(
          const ValueKey('home-cinema-hero-left-scrim'),
        );
        final bottomScrimFinder = find.byKey(
          const ValueKey('home-cinema-hero-bottom-scrim'),
        );
        expect(leftScrimFinder, findsOneWidget);
        expect(bottomScrimFinder, findsOneWidget);

        final leftRect = t.getRect(leftScrimFinder);
        final bottomRect = t.getRect(bottomScrimFinder);

        final isLight = brightness == Brightness.light;
        // Left scrim fills the entire hero stage with a RadialGradient so zero rectangular edges appear.
        expect(leftRect, heroRect);
        expect(
          bottomRect.height / heroRect.height,
          closeTo(isLight ? 0.32 : 0.36, 0.02),
        );

        final leftDecor = t
            .widget<DecoratedBox>(
              find.descendant(
                of: leftScrimFinder,
                matching: find.byType(DecoratedBox),
              ),
            )
            .decoration as BoxDecoration;
        final leftGradient = leftDecor.gradient! as RadialGradient;
        expect(leftGradient.center, const Alignment(-0.88, 0.96));
        expect(leftGradient.radius, closeTo(isLight ? 0.88 : 1.05, 0.001));
        expect(leftGradient.stops, const [0.0, 0.38, 0.70, 1.0]);
        expect(leftGradient.colors.last.a, closeTo(0.0, 0.001));
        if (isLight) {
          expect(leftGradient.colors.first.a, lessThanOrEqualTo(0.55));
        }

        final bottomDecor = t
            .widget<DecoratedBox>(
              find.descendant(
                of: bottomScrimFinder,
                matching: find.byType(DecoratedBox),
              ),
            )
            .decoration as BoxDecoration;
        final bottomGradient = bottomDecor.gradient! as LinearGradient;
        expect(bottomGradient.stops, const [0.0, 0.26, 0.56, 0.82, 1.0]);
        expect(bottomGradient.colors.first.a, closeTo(0.0, 0.001));
        expect(bottomGradient.colors.last.a, closeTo(1.0, 0.001));
      }
    },
  );

  testWidgets(
    'deduplicates rating note between pill and subtitle, remembers covers in WorkCoverCache, and hides failed side poster without blank box',
    (t) async {
      WorkCoverCache.debugClear();
      addTearDown(WorkCoverCache.debugClear);

      final previousHttp = HttpOverrides.current;
      HttpOverrides.global = _TestRealHttp();
      addTearDown(() => HttpOverrides.global = previousHttp);

      late HttpServer server;
      await t.runAsync(() async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          request.response.persistentConnection = false;
          if (request.uri.path == '/fail.png') {
            request.response.statusCode = 503;
          } else {
            request.response.headers.contentType = ContentType('image', 'png');
            request.response.add(
              base64Decode(
                'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAD0lEQVR4nGNg+M8AQhAKABvyA/1tVLjHAAAAAElFTkSuQmCC',
              ),
            );
          }
          await request.response.close();
        });
      });
      addTearDown(() => server.close(force: true));

      final failUrl = 'http://127.0.0.1:${server.port}/fail.png';
      final okUrl = 'http://127.0.0.1:${server.port}/ok.png';

      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);

      final wallE = MediaItem(
        id: 'douban:w1',
        title: '机器人总动员',
        note: '评分: 9.3',
        cover: failUrl,
      );
      final cachedMovie = MediaItem(
        id: 'douban:w2',
        title: '星际穿越',
        note: '评分: 9.4',
        cover: okUrl,
      );
      const highScoreGroups = [
        ProviderGroup(
          provider: 'douban',
          providerName: '豆瓣高分',
          sections: [
            Section(
              id: 'top',
              title: '豆瓣高分',
              source: SectionSource(type: 'rank', rankId: 'top'),
            ),
          ],
        ),
      ];

      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.light,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: highScoreGroups,
            itemsOf: (p, s) => s == 'top' ? [wallE] : const [],
            isSectionLoading: (_, __) => false,
            onRefresh: () async {},
            onPickSourceAndPlay: (_) {},
            autoRotateInterval: Duration.zero,
            random: math.Random(1),
          ),
        ),
      );
      await t.pump();

      // WorkCoverCache remembers valid covers rendered in cinema view.
      expect(
        WorkCoverCache.lookup(
          provider: 'douban',
          id: 'w1',
          title: '机器人总动员',
        ),
        failUrl,
      );

      // Rating note appears once in the pill and is not repeated in subtitle.
      final heroFinder = find.byKey(const ValueKey('home-cinema-hero'));
      expect(
        find.descendant(of: heroFinder, matching: find.text('评分: 9.3')),
        findsOneWidget,
      );

      // Before image loads, side poster must not show a visible shadowed blank box.
      const sidePosterKey = ValueKey(
        'home-cinema-hero-side-poster:douban:w1',
      );
      final initialOpacity = t.widget<AnimatedOpacity>(
        find.descendant(
          of: find.byKey(sidePosterKey),
          matching: find.byType(AnimatedOpacity),
        ),
      );
      expect(initialOpacity.opacity, 0.0);

      // Once image fails (503), side poster collapses to SizedBox.shrink().
      await _waitForImage(
        t,
        () => find
            .descendant(
              of: find.byKey(sidePosterKey),
              matching: find.byType(Container),
            )
            .evaluate()
            .isEmpty,
        'Failed side poster must collapse to SizedBox.shrink()',
      );

      // Valid cover renders and fades in cleanly.
      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.light,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: highScoreGroups,
            itemsOf: (p, s) => s == 'top' ? [cachedMovie] : const [],
            isSectionLoading: (_, __) => false,
            onRefresh: () async {},
            onPickSourceAndPlay: (_) {},
            autoRotateInterval: Duration.zero,
            random: math.Random(1),
          ),
        ),
      );
      const okSidePosterKey = ValueKey(
        'home-cinema-hero-side-poster:douban:w2',
      );
      await _waitForImage(
        t,
        () {
          final finder = find.descendant(
            of: find.byKey(okSidePosterKey),
            matching: find.byType(AnimatedOpacity),
          );
          if (finder.evaluate().isEmpty) return false;
          return t.widget<AnimatedOpacity>(finder).opacity == 1.0;
        },
        'Loaded side poster must fade in to opacity 1.0',
      );

      expect(
        WorkCoverCache.lookup(provider: 'douban', id: 'w2', title: '星际穿越'),
        okUrl,
      );
    },
  );

  testWidgets(
    'hero recommendation fallback follows priority: following -> favorite -> history -> catalog',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);

      final itemsByKey = <String, List<MediaItem>>{
        'douban::hot-movies': const [
          MediaItem(id: 'douban:m1', title: '流浪地球三', year: '2026'),
        ],
        'douban::hot-series': const [
          MediaItem(id: 'douban:s1', title: '繁花似锦', year: '2026'),
        ],
        'douban::hot-anime': const [
          MediaItem(id: 'douban:a1', title: '灵笼二', year: '2026'),
        ],
      };

      const following = <Favorite>[
        Favorite(
          key: 'srca:a9',
          provider: 'srca',
          nativeId: 'a9',
          title: '鬼灭之刃',
          kind: 'anime',
          following: true,
        ),
      ];
      const favorites = <Favorite>[
        Favorite(
          key: 'srca:s9',
          provider: 'srca',
          nativeId: 's9',
          title: '庆余年',
          kind: 'series',
          favorited: true,
        ),
      ];
      const history = <HistoryEntry>[
        HistoryEntry(
          key: 'srca:m9',
          provider: 'srca',
          nativeId: 'm9',
          title: '独行月球',
          episodeTitle: '正片',
        ),
      ];

      String readRecommendLabel() {
        final labelFinder = find.byKey(
          const ValueKey('home-cinema-hero-recommend-label'),
        );
        return t
            .widget<Text>(
              find.descendant(of: labelFinder, matching: find.byType(Text)),
            )
            .data!;
      }

      // 1) All three present -> following wins (hot-anime).
      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: _groups,
            itemsOf: (p, s) => itemsByKey['$p::$s'] ?? const <MediaItem>[],
            isSectionLoading: (_, __) => false,
            followingItems: following,
            favoriteItems: favorites,
            watchHistory: history,
            onRefresh: () async {},
            onPickSourceAndPlay: (_) {},
            autoRotateInterval: Duration.zero,
            random: math.Random(1),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(readRecommendLabel(), '追更推荐 · 热门动漫');
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('home-cinema-hero')),
          matching: find.text('灵笼二'),
        ),
        findsOneWidget,
      );

      // 2) No valid following -> favorite wins (hot-series).
      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: _groups,
            itemsOf: (p, s) => itemsByKey['$p::$s'] ?? const <MediaItem>[],
            isSectionLoading: (_, __) => false,
            followingItems: const [
              Favorite(
                key: 'disabled-src:a9',
                provider: 'disabled-src',
                nativeId: 'a9',
                title: '失效追更',
                kind: 'anime',
                following: true,
              ),
            ],
            favoriteItems: favorites,
            watchHistory: history,
            onRefresh: () async {},
            onPickSourceAndPlay: (_) {},
            autoRotateInterval: Duration.zero,
            random: math.Random(1),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(readRecommendLabel(), '收藏推荐 · 热播剧集');
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('home-cinema-hero')),
          matching: find.text('繁花似锦'),
        ),
        findsOneWidget,
      );

      // 3) No valid following/favorite -> history wins (hot-movies).
      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: _groups,
            itemsOf: (p, s) => itemsByKey['$p::$s'] ?? const <MediaItem>[],
            isSectionLoading: (_, __) => false,
            followingItems: const [],
            favoriteItems: const [],
            watchHistory: history,
            onRefresh: () async {},
            onPickSourceAndPlay: (_) {},
            autoRotateInterval: Duration.zero,
            random: math.Random(1),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(readRecommendLabel(), '观影推荐 · 热门电影');
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('home-cinema-hero')),
          matching: find.text('流浪地球三'),
        ),
        findsOneWidget,
      );

      // 4) None present -> fallback to default Douban catalog section title.
      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: _groups,
            itemsOf: (p, s) => itemsByKey['$p::$s'] ?? const <MediaItem>[],
            isSectionLoading: (_, __) => false,
            onRefresh: () async {},
            onPickSourceAndPlay: (_) {},
            autoRotateInterval: Duration.zero,
            random: math.Random(1),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(
        readRecommendLabel(),
        anyOf('热门电影', '热门剧集', '热门动漫'),
      );
    },
  );

  testWidgets(
    'refreshEpoch change resets hero queue, index and rotation timer immediately',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);

      final items = <MediaItem>[
        for (var i = 1; i <= 6; i++)
          MediaItem(
            id: 'douban:h$i',
            title: '焦点大片$i',
            note: '9.$i',
          ),
      ];
      final itemsByKey = <String, List<MediaItem>>{
        'douban::hot-movies': items,
      };
      final fixedClock = DateTime(2026, 12, 18, 10, 0);

      String currentHeroTitle() {
        final heroStage = find.byKey(
          const ValueKey('home-cinema-hero'),
        );
        for (final item in items) {
          final finder = find.descendant(
            of: heroStage,
            matching: find.text(item.title),
          );
          if (finder.evaluate().isNotEmpty) return item.title;
        }
        return '';
      }

      Widget buildView(int epoch) => _buildHost(
        brightness: Brightness.dark,
        child: HomeCinemaView(
          enabledSources: _sources,
          currentSource: 'douban',
          groups: _groups,
          itemsOf: (p, s) => itemsByKey['$p::$s'] ?? const <MediaItem>[],
          isSectionLoading: (_, __) => false,
          onRefresh: () async {},
          onPickSourceAndPlay: (_) {},
          autoRotateInterval: const Duration(seconds: 10),
          clock: () => fixedClock,
          refreshEpoch: epoch,
        ),
      );

      await t.pumpWidget(buildView(0));
      await t.pumpAndSettle();
      final initialHero = currentHeroTitle();
      expect(initialHero, isNotEmpty);

      // 经过 7 秒（尚未到达 10 秒轮播点）后触发 refreshEpoch 变更
      await t.pump(const Duration(seconds: 7));
      await t.pumpWidget(buildView(1));
      await t.pumpAndSettle();

      final refreshedHero = currentHeroTitle();
      expect(refreshedHero, isNotEmpty);
      expect(
        refreshedHero,
        isNot(initialHero),
        reason: 'refreshEpoch 变更后 Hero 队列应立即重建并切换到新作品',
      );

      // 计时器已重置为完整的 10 秒：再过 5 秒仍停留在新队首，累计到 10 秒后才自动切下一张
      await t.pump(const Duration(seconds: 5));
      expect(currentHeroTitle(), refreshedHero);

      await t.pump(const Duration(seconds: 6));
      await t.pumpAndSettle();
      expect(currentHeroTitle(), isNot(refreshedHero));
    },
  );

  for (final width in const [360.0, 390.0]) {
    testWidgets(
      '手机窄屏 ${width.toInt()}dp 首页 all 模式分区排 3 列最多 3 行 9 张网格且无横向海报 ListView',
      (t) async {
        Device.overrideKind(DeviceKind.touchOnly);
        addTearDown(() => Device.overrideKind(null));
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = Size(width, 900);
        addTearDown(t.view.reset);

        final errors = <FlutterErrorDetails>[];
        final oldOnError = FlutterError.onError;
        FlutterError.onError = errors.add;
        addTearDown(() => FlutterError.onError = oldOnError);

        final items = [
          for (var i = 0; i < 12; i++)
            MediaItem(
              id: 'douban:m$i',
              title: '科幻星际漫游记第$i部',
              note: i.isEven ? '更新至 12 集' : '已完结·全24集',
              badges: const ['9.2 分'],
            ),
        ];
        final picked = <MediaItem>[];

        await t.pumpWidget(
          _buildHost(
            brightness: Brightness.dark,
            child: HomeCinemaView(
              enabledSources: _sources,
              currentSource: 'douban',
              groups: const [
                ProviderGroup(
                  provider: 'douban',
                  providerName: '豆瓣',
                  sections: [_secHotMovies],
                ),
              ],
              itemsOf: (_, section) =>
                  section == 'hot-movies' ? items : const [],
              isSectionLoading: (_, __) => false,
              onRefresh: () async {},
              onPickSourceAndPlay: picked.add,
              autoRotateInterval: Duration.zero,
              random: math.Random(3),
            ),
          ),
        );
        await t.pumpAndSettle();

        expect(errors, isEmpty);
        expect(t.takeException(), isNull);
        expect(find.byType(SliverGrid), findsNothing);

        // 确认没有用于海报卡片的横向 ListView（仅分类条保留横向 ListView）。
        final posterCard = find.byKey(
          const Key('home-cinema-poster-hot-movies-douban:m0'),
        );
        expect(posterCard, findsOneWidget);
        final horizontalListAncestors = find.ancestor(
          of: posterCard,
          matching: find.byWidgetPredicate(
            (w) => w is ListView && w.scrollDirection == Axis.horizontal,
          ),
        );
        expect(horizontalListAncestors, findsNothing);

        // 3 列 × 最多 3 行 = 最多 9 张，第 10 张（index 9）被截断。
        for (var i = 0; i < 9; i++) {
          expect(
            find.byKey(Key('home-cinema-poster-hot-movies-douban:m$i')),
            findsOneWidget,
          );
        }
        for (var i = 9; i < 12; i++) {
          expect(
            find.byKey(Key('home-cinema-poster-hot-movies-douban:m$i')),
            findsNothing,
          );
        }

        // 第一行 3 列同行且在视口宽度内，第二行在其下方。
        final r0 = t.getRect(
          find.byKey(const Key('home-cinema-poster-hot-movies-douban:m0')),
        );
        final r1 = t.getRect(
          find.byKey(const Key('home-cinema-poster-hot-movies-douban:m1')),
        );
        final r2 = t.getRect(
          find.byKey(const Key('home-cinema-poster-hot-movies-douban:m2')),
        );
        final r3 = t.getRect(
          find.byKey(const Key('home-cinema-poster-hot-movies-douban:m3')),
        );
        final r6 = t.getRect(
          find.byKey(const Key('home-cinema-poster-hot-movies-douban:m6')),
        );
        expect(r0.top, closeTo(r1.top, 0.5));
        expect(r1.top, closeTo(r2.top, 0.5));
        expect(r0.left, lessThan(r1.left));
        expect(r1.left, lessThan(r2.left));
        expect(r2.right, lessThanOrEqualTo(width));
        expect(r3.top, greaterThan(r0.bottom));
        expect(r6.top, greaterThan(r3.bottom));
        // 单卡保持 2:3 比例与合理窄屏宽度。
        final expectedCell = Layout.cellWidthFor(width, 3);
        expect(r0.width, closeTo(expectedCell, 1.0));
        final coverRect = t.getRect(
          find
              .descendant(
                of: posterCard,
                matching: find.byType(AspectRatio),
              )
              .first,
        );
        expect(
          coverRect.width / coverRect.height,
          closeTo(AppMetrics.posterAspect, 0.02),
        );

        await t.tap(posterCard);
        await t.pump();
        expect(picked.single.id, 'douban:m0');
      },
    );
  }

  testWidgets(
    'PC 宽屏 1280dp 首页 all 模式分区排多列最多 2 行静态网格且无溢出',
    (t) async {
      Device.overrideKind(DeviceKind.desktop);
      addTearDown(() => Device.overrideKind(null));
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 1200);
      addTearDown(t.view.reset);

      final errors = <FlutterErrorDetails>[];
      final oldOnError = FlutterError.onError;
      FlutterError.onError = errors.add;
      addTearDown(() => FlutterError.onError = oldOnError);

      final items = [
        for (var i = 0; i < 20; i++)
          MediaItem(
            id: 'douban:w$i',
            title: '桌面宽屏作品$i',
            note: '更新至 ${i + 1} 集',
            badges: const ['8.9 分'],
          ),
      ];

      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: const [
              ProviderGroup(
                provider: 'douban',
                providerName: '豆瓣',
                sections: [_secHotMovies],
              ),
            ],
            itemsOf: (_, section) =>
                section == 'hot-movies' ? items : const [],
            isSectionLoading: (_, __) => false,
            onRefresh: () async {},
            onPickSourceAndPlay: (_) {},
            autoRotateInterval: Duration.zero,
            random: math.Random(1),
          ),
        ),
      );
      await t.pumpAndSettle();

      expect(errors, isEmpty);
      expect(t.takeException(), isNull);
      expect(find.byType(SliverGrid), findsNothing);

      // 1280dp 下 sectionHorizontal = 24 + 24 = 48，可用宽 = 1184，gap = 16，minCellWide = 152 => 7 列，最多 2 行 = 14 张。
      final expectedCols = ((1280.0 - 96.0 + Sp.x4) / (Layout.minCellWide + Sp.x4))
          .floor()
          .clamp(Layout.minColumns, Layout.maxColumns);
      expect(expectedCols, greaterThanOrEqualTo(6));
      final maxVisible = expectedCols * 2;

      final firstCard = find.byKey(
        const Key('home-cinema-poster-hot-movies-douban:w0'),
      );
      expect(firstCard, findsOneWidget);
      expect(
        find.ancestor(
          of: firstCard,
          matching: find.byWidgetPredicate(
            (w) => w is ListView && w.scrollDirection == Axis.horizontal,
          ),
        ),
        findsNothing,
      );

      for (var i = 0; i < maxVisible; i++) {
        expect(
          find.byKey(Key('home-cinema-poster-hot-movies-douban:w$i')),
          findsOneWidget,
        );
      }
      expect(
        find.byKey(Key('home-cinema-poster-hot-movies-douban:w$maxVisible')),
        findsNothing,
      );

      final firstRowStart = t.getRect(firstCard);
      final firstRowEnd = t.getRect(
        find.byKey(Key('home-cinema-poster-hot-movies-douban:w${expectedCols - 1}')),
      );
      final secondRowStart = t.getRect(
        find.byKey(Key('home-cinema-poster-hot-movies-douban:w$expectedCols')),
      );
      expect(firstRowStart.top, closeTo(firstRowEnd.top, 0.5));
      expect(secondRowStart.top, greaterThan(firstRowStart.bottom));
      expect(t.widgetList<PosterCard>(find.byType(PosterCard)).length, maxVisible);
    },
  );

  testWidgets(
    'TV 端首页 all 模式分区保留 SourinHorizontalRail 横向 ListView 轨道',
    (t) async {
      Device.overrideKind(DeviceKind.tv);
      addTearDown(() => Device.overrideKind(null));
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);

      final items = [
        for (var i = 0; i < 12; i++)
          MediaItem(id: 'douban:tv$i', title: '电视节目$i'),
      ];

      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: const [
              ProviderGroup(
                provider: 'douban',
                providerName: '豆瓣',
                sections: [_secHotMovies],
              ),
            ],
            itemsOf: (_, section) =>
                section == 'hot-movies' ? items : const [],
            isSectionLoading: (_, __) => false,
            onRefresh: () async {},
            onPickSourceAndPlay: (_) {},
            autoRotateInterval: Duration.zero,
            isTv: true,
            random: math.Random(1),
          ),
        ),
      );
      await t.pumpAndSettle();

      final firstCard = find.byKey(
        const Key('home-cinema-poster-hot-movies-douban:tv0'),
      );
      expect(firstCard, findsOneWidget);
      expect(
        find.ancestor(
          of: firstCard,
          matching: find.byWidgetPredicate(
            (w) => w is ListView && w.scrollDirection == Axis.horizontal,
          ),
        ),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    '经典模式 HomePage._Rail 在 360dp 手机端排 3 列最多 3 行静态网格且支持榜单序号无溢出',
    (t) async {
      Device.overrideKind(DeviceKind.touchOnly);
      HomeModeStore.resetForTest(HomeLayoutMode.classic);
      UiPrefs.debugResetForTest({UiPrefs.homeSourceKey: 'fixture'});
      homeListCache.clear();
      debugShelfLoadOverride = () async =>
          (const <Favorite>[], const <Favorite>[], const <Progress>[]);
      debugShelfPreloadOverride = () async => null;
      SourinCore.debugCallAsyncTransport = (command, _) async {
        switch (command) {
          case 'list_providers':
            return [
              {
                'id': 'fixture',
                'name': '测试源',
                'kind': 'tvbox',
                'enabled': true,
                'capabilities': {'vod': true},
              },
            ];
          case 'list_all_progress':
            return <dynamic>[];
          case 'repair_library_covers':
            return 0;
          case 'source_discovery_status':
            return <String, dynamic>{};
          default:
            return <dynamic>[];
        }
      };
      final items = [
        for (var i = 0; i < 12; i++)
          MediaItem(
            id: 'fixture:r$i',
            title: '经典榜单电影$i',
            note: '更新至 ${i + 1} 集',
            badges: const ['9.0 分'],
          ),
      ];
      SourinApi.debugHomeFetcher = () async => const [
        ProviderGroup(
          provider: 'fixture',
          providerName: '测试源',
          sections: [
            Section(
              id: 'rank-hot',
              title: '热门榜',
              source: SectionSource(type: 'rank', rankId: 'hot'),
            ),
          ],
        ),
      ];
      SourinApi.debugSetListFetchers(
        getRank: (_, __, {int page = 1}) async => Page<MediaItem>(items: items),
      );

      addTearDown(() async {
        await t.pumpWidget(const SizedBox.shrink());
        await t.pump();
        HomeModeStore.resetForTest();
        UiPrefs.debugResetForTest();
        homeListCache.clear();
        debugShelfLoadOverride = null;
        debugShelfPreloadOverride = null;
        SourinCore.debugCallAsyncTransport = null;
        SourinApi.debugHomeFetcher = null;
        SourinApi.debugSetListFetchers();
        Device.overrideKind(null);
      });

      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(360, 1200);
      addTearDown(t.view.reset);

      final errors = <FlutterErrorDetails>[];
      final oldOnError = FlutterError.onError;
      FlutterError.onError = errors.add;
      addTearDown(() => FlutterError.onError = oldOnError);

      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: const HomePage(),
        ),
      );
      await t.pumpAndSettle();

      expect(errors, isEmpty);
      expect(t.takeException(), isNull);
      expect(find.byType(PosterCard), findsNWidgets(9));
      expect(find.text('经典榜单电影0'), findsOneWidget);
      expect(find.text('经典榜单电影8'), findsOneWidget);
      expect(find.text('经典榜单电影9'), findsNothing);
      expect(find.text('1'), findsOneWidget);

      final c0 = t.getRect(find.byType(PosterCard).at(0));
      final c1 = t.getRect(find.byType(PosterCard).at(1));
      final c2 = t.getRect(find.byType(PosterCard).at(2));
      final c3 = t.getRect(find.byType(PosterCard).at(3));
      expect(c0.top, closeTo(c1.top, 0.5));
      expect(c1.top, closeTo(c2.top, 0.5));
      expect(c2.right, lessThanOrEqualTo(360));
      expect(c3.top, greaterThan(c0.bottom));
      expect(
        find.ancestor(
          of: find.byType(PosterCard).first,
          matching: find.byWidgetPredicate(
            (w) => w is ListView && w.scrollDirection == Axis.horizontal,
          ),
        ),
        findsNothing,
      );
    },
  );

  testWidgets(
    '窗口连续缩放时同档位内 Hero 背景 ResizeImage key 不变且全部启用 gaplessPlayback',
    (t) async {
      Device.overrideKind(DeviceKind.desktop);
      addTearDown(() => Device.overrideKind(null));
      t.view.devicePixelRatio = 1.0;
      t.view.physicalSize = const Size(1200, 800);
      addTearDown(t.view.reset);

      final previousHttp = HttpOverrides.current;
      HttpOverrides.global = _TestRealHttp();
      addTearDown(() => HttpOverrides.global = previousHttp);

      late HttpServer server;
      late List<int> widePng;
      late List<int> coverPng;
      await t.runAsync(() async {
        widePng = await _backdropPng(320);
        coverPng = await _backdropPng(120);
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          req.response.persistentConnection = false;
          req.response.headers.contentType = ContentType('image', 'png');
          req.response.add(req.uri.path == '/wide' ? widePng : coverPng);
          await req.response.close();
        });
      });
      addTearDown(() => server.close(force: true));

      final coverUrl = 'http://127.0.0.1:${server.port}/cover';
      final wideUrl = 'http://127.0.0.1:${server.port}/wide';
      final item = MediaItem(
        id: 'douban:10801',
        title: '星海长歌',
        cover: coverUrl,
        year: '2026',
      );

      await t.pumpWidget(
        _buildHost(
          brightness: Brightness.dark,
          child: HomeCinemaView(
            enabledSources: _sources,
            currentSource: 'douban',
            groups: const [
              ProviderGroup(
                provider: 'douban',
                providerName: '豆瓣推荐',
                sections: [_secHotMovies],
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
      );

      final hero = find.byKey(const ValueKey('home-cinema-hero'));
      List<Image> readHeroImages() => t
          .widgetList<Image>(
            find.descendant(of: hero, matching: find.byType(Image)),
          )
          .toList();

      await _waitForImage(
        t,
        () =>
            PaintingBinding.instance.imageCache.pendingImageCount == 0 &&
            readHeroImages().any(
              (img) => img.alignment == const Alignment(0, -0.6),
            ),
        '宽幅 Hero 剧照必须在初始 1200x800 尺寸完成解码',
      );
      await t.pump(const Duration(milliseconds: 350));

      ResizeImage wideProviderOf(List<Image> imgs) =>
          imgs
                  .singleWhere(
                    (img) => img.alignment == const Alignment(0, -0.6),
                  )
                  .image
              as ResizeImage;

      ResizeImage blurProviderOf(List<Image> imgs) =>
          imgs
                  .singleWhere(
                    (img) => img.alignment == const Alignment(0, -0.45),
                  )
                  .image
              as ResizeImage;

      final imgs1200 = readHeroImages();
      expect(imgs1200, isNotEmpty);
      expect(
        imgs1200.every((img) => img.gaplessPlayback),
        isTrue,
        reason: '所有 Hero Image 必须启用 gaplessPlayback 防止跨档位切换闪空',
      );
      final wide1200 = wideProviderOf(imgs1200);
      final blur1200 = blurProviderOf(imgs1200);
      final wideKey1200 = await wide1200.obtainKey(ImageConfiguration.empty);
      final blurKey1200 = await blur1200.obtainKey(ImageConfiguration.empty);
      expect(wide1200.width, 1440);
      expect(wide1200.height, isNull);
      expect(blur1200.width, 480);
      expect(blur1200.height, isNull);

      // 同档位微调：1200x800 -> 1240x820（仍在 1440 物理像素档位内）
      t.view.physicalSize = const Size(1240, 820);
      await t.pump();
      final imgs1240 = readHeroImages();
      expect(imgs1240.every((img) => img.gaplessPlayback), isTrue);
      final wide1240 = wideProviderOf(imgs1240);
      final blur1240 = blurProviderOf(imgs1240);
      expect(wide1240, equals(wide1200));
      expect(
        await wide1240.obtainKey(ImageConfiguration.empty),
        equals(wideKey1200),
      );
      expect(
        await blur1240.obtainKey(ImageConfiguration.empty),
        equals(blurKey1200),
      );

      // 跨档位放大：1240x820 -> 1920x1080（升入 1920 档位，模糊层仍固定 480）
      t.view.physicalSize = const Size(1920, 1080);
      await t.pump();
      await _waitForImage(
        t,
        () => PaintingBinding.instance.imageCache.pendingImageCount == 0,
        '跨档位 1920 宽幅图片解码完成并结清连接定时器',
      );
      final imgs1920 = readHeroImages();
      expect(imgs1920.every((img) => img.gaplessPlayback), isTrue);
      final wide1920 = wideProviderOf(imgs1920);
      final blur1920 = blurProviderOf(imgs1920);
      expect(wide1920.width, 1920);
      expect(wide1920.height, isNull);
      expect(
        await blur1920.obtainKey(ImageConfiguration.empty),
        equals(blurKey1200),
        reason: '28px 高斯模糊层跨窗口尺寸保持固定 480px 解码 key 不重解',
      );

      // 极端窄窗检验：stageWidth <= heroHeight 时也不翻转到 cacheHeight
      expect(
        HomeCinemaView.quantizeHeroDecodeLogicalWidth(420, 500, 1.0),
        960.0,
      );
      expect(t.takeException(), isNull);
    },
  );
}

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/sourin_api.dart' show WorkCoverCache;
import 'package:sourin_spike/design/icons/app_icons.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/home_cinema_view.dart';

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

void main() {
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
      Future<void> waitUntil(bool Function() ready, String reason) async {
        final watch = Stopwatch()..start();
        while (!ready() && watch.elapsed < const Duration(seconds: 4)) {
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await t.pump(const Duration(milliseconds: 30));
        }
        expect(ready(), isTrue, reason: reason);
      }

      await waitUntil(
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
      await waitUntil(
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
}

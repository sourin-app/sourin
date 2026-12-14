import 'dart:ui' show PointerDeviceKind;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/design/icons/app_icons.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/widgets/home_cinema_view.dart';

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
    sections: [_secHotMovies, _secHotSeries, _secCustomLive],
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
                  onToggleFavorite: (_) {},
                  favoriteIds: const {'douban:m1'},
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
            expect(
              find.byKey(const ValueKey('home-cinema-hero-play')),
              findsOneWidget,
            );
            // Custom section must be skipped from category bar and content.
            expect(find.text('正在直播'), findsNothing);
            // Hero leaves room on first viewport for category bar below.
            final heroRect = t.getRect(
              find.byKey(const ValueKey('home-cinema-hero')),
            );
            final catRect = t.getRect(
              find.byKey(const ValueKey('home-cinema-cat-bar')),
            );
            expect(heroRect.height, inInclusiveRange(290.0, 400.0));
            expect(catRect.bottom, lessThan(vp.size.height));
          },
        );
      }
    }
  });

  testWidgets(
    'hero shows first item by default and switches immediately on poster hover',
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

      final heroFinder = find.byKey(const ValueKey('home-cinema-hero'));
      expect(
        find.descendant(of: heroFinder, matching: find.text('流浪地球三')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: heroFinder, matching: find.text('1 / 3')),
        findsOneWidget,
      );

      final secondPoster = find.byKey(
        const ValueKey('home-cinema-poster-hot-movies-douban:m2'),
      );
      expect(secondPoster, findsOneWidget);

      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await t.pump();
      await mouse.moveTo(t.getCenter(secondPoster));
      await t.pumpAndSettle();

      expect(
        find.descendant(of: heroFinder, matching: find.text('长安三万里')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: heroFinder, matching: find.text('2 / 3')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'hero play button and poster card tap both invoke onPickSourceAndPlay',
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
          ),
        ),
      );
      await t.pumpAndSettle();

      await t.tap(find.byKey(const ValueKey('home-cinema-hero-play')));
      await t.pump();
      expect(picked.map((e) => e.id), ['douban:m1']);

      final secondPoster = find.byKey(
        const ValueKey('home-cinema-poster-hot-movies-douban:m2'),
      );
      await t.tap(secondPoster);
      await t.pump();
      expect(picked.map((e) => e.id), ['douban:m1', 'douban:m2']);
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
    'source switch, browse all, and hero favorite button invoke callbacks',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 900);
      addTearDown(t.view.reset);

      var currentSource = 'douban';
      final favoriteIds = <String>{};
      final selectedSources = <String>[];
      final browseCalls = <({String provider, String title, String type})>[];
      final toggledFavorites = <String>[];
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
                favoriteIds: Set<String>.from(favoriteIds),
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
                onToggleFavorite: (item) {
                  toggledFavorites.add(item.id);
                  hostSetState(() {
                    if (!favoriteIds.add(item.id)) {
                      favoriteIds.remove(item.id);
                    }
                  });
                },
              );
            },
          ),
        ),
      );
      await t.pumpAndSettle();

      // Favorite toggle on hero.
      final favBtn = find.byKey(const ValueKey('home-cinema-hero-fav'));
      expect(
        find.descendant(of: favBtn, matching: find.byIcon(AppIcons.star_border)),
        findsOneWidget,
      );
      await t.tap(favBtn);
      await t.pumpAndSettle();
      expect(toggledFavorites, ['douban:m1']);
      expect(
        find.descendant(of: favBtn, matching: find.byIcon(AppIcons.star)),
        findsOneWidget,
      );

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

      // Switch source -> hero resets to new source's first item.
      await t.tap(find.text('星辰影视'));
      await t.pumpAndSettle();
      expect(selectedSources, ['srca']);
      final heroFinder = find.byKey(const ValueKey('home-cinema-hero'));
      expect(
        find.descendant(of: heroFinder, matching: find.text('深海迷航')),
        findsOneWidget,
      );
    },
  );
}

import 'dart:async';
import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier, debugPrint;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/playback_entry_snapshot.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/media_session.dart';
import 'package:sourin_spike/ui/widgets/detail_raw_meta.dart';
import 'package:sourin_spike/ui/widgets/line_quality_builder.dart';

// Real DetailPage parent updates and original source/episode transport. There
// is no injected State, native player, external network or playback operation.
const _provider = 'owned-detail-source-sync';
const _sources = <Map<String, dynamic>>[
  {'code': 'line-a', 'title': 'line-a', 'count': 2},
  {'code': 'line-b', 'title': 'line-b', 'count': 2},
  {'code': 'line-c', 'title': 'line-c', 'count': 1},
];

bool _numberedEpisodes = false;
int _largeCatalogueSize = 0;

List<Map<String, dynamic>> _episodes(String work) => _largeCatalogueSize > 0
    ? List.generate(_largeCatalogueSize, (index) => {
        'id': '$work:line-a:${index + 1}',
        'title': '第${index + 1}集',
        'flag': 'line-a',
      })
    : [
  {'id': '$work:line-a:1', 'title': _numberedEpisodes ? '第1集' : '$work line-a 正片', 'flag': 'line-a'},
  {'id': '$work:line-a:2', 'title': _numberedEpisodes ? '第2集' : '$work line-a 国语', 'flag': 'line-a'},
  {'id': '$work:line-b:1', 'title': _numberedEpisodes ? '第01集' : '$work line-b 英语', 'flag': 'line-b'},
  {'id': '$work:line-b:2', 'title': _numberedEpisodes ? '第02集' : '$work line-b 中字', 'flag': 'line-b'},
  {'id': '$work:line-c:1', 'title': _numberedEpisodes ? '第01集' : '$work line-c 1080P', 'flag': 'line-c'},
];

Future<void> _advance(WidgetTester tester) async {
  for (var index = 0; index < 15; index++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  final previousTransport = SourinCore.debugCallAsyncTransport;
  final calls = <String>[];
  final played = <Object>[];
  final pickedLines = <String>[];
  final held = <String, Completer<Object?>>{};
  final consumed = <String>{};
  var noSources = false;
  var nestedSources = false;
  var flatEpisodeLines = false;
  var expectedPreference = '';
  var detailRequests = 0;
  var failFavoritesOnce = false;
  var detailOwnsCatalogue = false;
  var detailLineCount = 2;
  String? detailFailure;

  setUp(() {
    _numberedEpisodes = false;
    _largeCatalogueSize = 0;
    calls.clear();
    played.clear();
    pickedLines.clear();
    held.clear();
    consumed.clear();
    noSources = false;
    nestedSources = false;
    flatEpisodeLines = false;
    expectedPreference = '';
    detailRequests = 0;
    failFavoritesOnce = false;
    detailOwnsCatalogue = false;
    detailLineCount = 2;
    detailFailure = null;
    LineQualityBuilder.debugProbeRunner = null;
    LineQualityBuilder.debugClearCache();
    UiPrefs.debugResetForTest({});
    SourinCore.debugCallAsyncTransport = (command, args) async {
      final work = (args?['id'] ?? 'work').toString();
      switch (command) {
        case 'get_detail':
          detailRequests++;
          final failure = detailFailure;
          if (failure != null) {
            detailFailure = null;
            throw SourinCoreException(failure, 'network');
          }
          return {
            'id': '$_provider:$work',
            'title': 'Owned $work',
            'description': 'Owned source selection fixture.',
            // 多行徽章使续播标签出现后实际挤压选集视口，而非仅填满海报旁的空白。
            if (_largeCatalogueSize > 0)
              'badges': ['连载中', '每周更新', '动画', '中文字幕'],
            if (detailOwnsCatalogue)
              'meta': {'episode_catalogue_in_detail': true},
            'episodes': noSources
                ? [
                    {'id': '$work:single:1', 'title': '$work 单线路一'},
                    {'id': '$work:single:2', 'title': '$work 单线路二'},
                  ]
                : _episodes(work),
            'sources': detailOwnsCatalogue
                ? [{'code': 'line-a', 'title': 'line-a', 'count': detailLineCount}]
                : flatEpisodeLines
                ? [{'code': 'default', 'title': 'Windows catalogue', 'count': 5}]
                : noSources
                ? <Object>[]
                : nestedSources
                ? [
                    {'code': 'group', 'title': 'Group', 'nested': _sources},
                  ]
                : _sources,
          };
        case 'get_episodes':
          final source =
              (args?['sourceCode'] ?? args?['source_code'] ?? '').toString();
          final key = '$work:$source';
          calls.add(key);
          if (held.containsKey(key)) {
            consumed.add(key);
            return await held[key]!.future;
          }
          return _episodes(work)
              .where((episode) => flatEpisodeLines && source == 'default' || episode['flag'] == source)
              .toList();
        case 'get_progress':
          return null;
        case 'list_favorites':
          if (failFavoritesOnce) {
            failFavoritesOnce = false;
            throw SourinCoreException('Controlled initialization failure', 'network');
          }
          return <Object>[];
        case 'list_providers':
          return <Object>[];
        default:
          throw SourinCoreException('Unexpected fixture command: $command', 'other');
      }
    };
  });

  tearDown(() {
    for (final entry in held.entries) {
      if (!entry.value.isCompleted) {
        entry.value.complete(<Object>[]);
      }
    }
    SourinCore.debugCallAsyncTransport = previousTransport;
    LineQualityBuilder.debugProbeRunner = null;
    LineQualityBuilder.debugClearCache();
    UiPrefs.debugResetForTest();
  });

  Future<void> mount(
    WidgetTester tester,
    String? episode, {
    String work = 'work',
    ValueListenable<MediaPlaybackProgress?>? progress,
    PlaybackEntrySnapshot? entry,
    void Function(MediaDetail)? onLoaded,
    Size size = const Size(860, 904),
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    final theme = AppTheme.themeFor(Brightness.light);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (_, child) => AppThemeHost(data: theme, child: child!),
        home: Scaffold(
          body: DetailPage(
            // Matches MediaPage's actual per-provider/per-work remount key.
            key: ValueKey('detail:$_provider:$work'),
            provider: _provider,
            id: work,
            embedded: true,
            compactHeader: true,
            currentEpisodeId: episode,
            playbackProgress: progress,
            entrySnapshot: entry,
            onLoaded: onLoaded,
            onPlay: played.add,
            onPickLine: pickedLines.add,
          ),
        ),
      ),
    );
    await _advance(tester);
  }

  void expectSilent() {
    expect(played, isEmpty);
    expect(pickedLines, isEmpty);
    expect(UiPrefs.sourcePref(_provider, 'work'), expectedPreference);
  }

  bool episodeActive(WidgetTester tester, String title) {
    final button = find.ancestor(
      of: find.text(title),
      matching: find.byWidgetPredicate(
        (widget) => widget.runtimeType.toString() == '_EpisodeButton',
      ),
    );
    expect(button, findsOneWidget);
    // Read the actual rendered button's active flag, without a State adapter.
    // ignore: avoid_dynamic_calls
    return (tester.widget(button) as dynamic).active as bool;
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await _advance(tester);
    tester.view.reset();
  }

  testWidgets('detail shows the original business code and explicit retry clears it', (tester) async {
    detailFailure = '星芽上游拒绝请求（code=2010007），请稍后重试';
    try {
      await mount(tester, 'work:line-a:1');
      expect(find.text('源返回错误码 2010007'), findsOneWidget);
      expect(find.text('本次网络请求未完成'), findsNothing);
      expect(detailRequests, 1);
      await tester.tap(find.text('重试'));
      await _advance(tester);
      expect(detailRequests, 2);
      expect(find.text('源返回错误码 2010007'), findsNothing);
      expect(find.text('Owned work'), findsOneWidget);
      expect(episodeActive(tester, 'work line-a 正片'), isTrue);
      expectSilent();
      expect(tester.takeException(), isNull);
    } finally {
      await finish(tester);
    }
  });

  testWidgets('episode changes and automatic reveal keep private IDs out of logs', (tester) async {
    const work = 'synthetic-private-share';
    const size = Size(360, 620);
    _largeCatalogueSize = 30;
    final previousPrinter = debugPrint;
    var leaked = 0;
    debugPrint = (message, {wrapWidth}) {
      if (message?.contains('$work:line-a:') ?? false) leaked++;
    };
    try {
      await mount(tester, '$work:line-a:1', work: work, size: size);
      final poster = find.byKey(const ValueKey('detail-cover-art-placeholder'));
      expect(tester.getSize(poster), const Size(88, 132));
      expect(tester.takeException(), isNull);
      expect(find.text('第30集').hitTestable(), findsNothing);
      await mount(tester, '$work:line-a:30', work: work, size: size);
      expect(episodeActive(tester, '第30集'), isTrue);
      expect(find.text('第30集').hitTestable(), findsOneWidget);
      expect(leaked, 0);
      expectSilent();
      expect(tester.takeException(), isNull);
    } finally {
      debugPrint = previousPrinter;
      await finish(tester);
    }
  });

  for (final count in [30, 120]) {
    testWidgets('selected episode stays fully visible after progress and resize ($count)', (tester) async {
      _largeCatalogueSize = count;
      final progress = ValueNotifier<MediaPlaybackProgress?>(null);
      final button = find.byWidgetPredicate((widget) =>
          widget.runtimeType.toString() == '_EpisodeButton' &&
          // ignore: avoid_dynamic_calls
          (widget as dynamic).title == '第${count}集');
      Finder scroller() => find.ancestor(of: button, matching: find.byType(Scrollable));
      void expectFullyVisible() {
        expect(button, findsOneWidget);
        final item = tester.getRect(button);
        final viewport = tester.getRect(scroller());
        expect(item.top, greaterThanOrEqualTo(viewport.top - .5));
        expect(item.bottom, lessThanOrEqualTo(viewport.bottom + .5));
      }
      MediaPlaybackProgress observe(int seconds) => MediaPlaybackProgress(
        provider: _provider, id: 'work', generation: 1, sourceCode: 'line-a',
        episodeId: 'work:line-a:$count', episodeTitle: '第${count}集',
        position: Duration(seconds: seconds), duration: const Duration(minutes: 30),
      );
      try {
        await mount(tester, 'work:line-a:$count', progress: progress, size: const Size(360, 720));
        expectFullyVisible();
        final initialViewport = tester.getRect(scroller());
        progress.value = observe(9);
        await _advance(tester);
        expect(find.byKey(const ValueKey('detail-info-resume')), findsOneWidget);
        expect(tester.getRect(scroller()).height, lessThan(initialViewport.height));
        expectFullyVisible();
        tester.view.physicalSize = const Size(360, 660);
        await _advance(tester);
        expectFullyVisible();
        final position = tester.state<ScrollableState>(scroller()).position;
        position.jumpTo(0);
        await _advance(tester);
        progress.value = observe(10);
        await _advance(tester);
        expect(position.pixels, 0, reason: 'Position ticks must preserve manual browsing.');
        expectSilent();
        expect(tester.takeException(), isNull);
      } finally {
        await finish(tester);
        progress.dispose();
      }
    });
  }

  PlaybackEntrySnapshot snapshot({String provider = _provider, String work = 'work'}) =>
      PlaybackEntrySnapshot(
        provider: provider,
        id: work,
        detail: MediaDetail.fromJson({
          'id': '$provider:$work', 'title': 'Entry $work',
          'episodes': _episodes(work), 'sources': _sources,
        }),
        sourceCode: 'line-b',
        catalogueSource: 'line-b',
        catalogue: _episodes(work).where((e) => e['flag'] == 'line-b')
            .map(Episode.fromJson).toList(),
      );

  testWidgets('entry catalogue is reused once, later source changes fetch fresh data', (tester) async {
    try {
      await mount(tester, 'work:line-b:2', entry: snapshot());
      expect(detailRequests, 0);
      expect(calls, isEmpty);
      expect(find.text('Entry work'), findsOneWidget);
      expect(episodeActive(tester, 'work line-b 中字'), isTrue);
      for (final code in ['line-a', 'line-b']) {
        final option = find.descendant(of: find.byType(DetailSourcePicker), matching: find.text(code));
        await tester.ensureVisible(option);
        await tester.tap(option);
        await _advance(tester);
      }
      expect(calls, ['work:line-a', 'work:line-b']);
      expect(tester.takeException(), isNull);
    } finally {
      await finish(tester);
    }
  });

  for (final count in [2, 3]) {
    testWidgets('detail catalogue is reused only when its line count matches ($count)', (tester) async {
      detailOwnsCatalogue = true;
      detailLineCount = count;
      held['work:line-a'] = Completer<Object?>()..complete([
        ..._episodes('work').where((episode) => episode['flag'] == 'line-a'),
        {'id': 'work:line-a:3', 'title': 'New directory item', 'flag': 'line-a'},
      ]);
      try {
        await mount(tester, 'work:line-a:2');
        expect(detailRequests, 1);
        expect(episodeActive(tester, 'work line-a 国语'), isTrue);
        if (count == 2) {
          expect(calls, isEmpty);
          expect(find.text('New directory item'), findsNothing);
        } else {
          expect(calls, ['work:line-a']);
          expect(find.text('New directory item'), findsOneWidget);
        }
      } finally {
        await finish(tester);
      }
    });
  }

  testWidgets('player reporting the initial episode cannot rescan the detail catalogue', (tester) async {
    detailOwnsCatalogue = true;
    held['work:line-a'] = Completer<Object?>()..complete([
      ..._episodes('work').where((episode) => episode['flag'] == 'line-a'),
      {'id': 'work:line-a:3', 'title': 'Second scan only', 'flag': 'line-a'},
    ]);
    final progress = ValueNotifier<MediaPlaybackProgress?>(null);
    try {
      await mount(tester, null, progress: progress, onLoaded: (_) {
        progress.value = const MediaPlaybackProgress(
          provider: _provider,
          id: 'work',
          generation: 1,
          sourceCode: 'line-a',
          episodeId: 'work:line-a:2',
          episodeTitle: 'work line-a 国语',
          position: Duration.zero,
          duration: Duration.zero,
        );
      });
      expect(detailRequests, 1);
      expect(calls, isEmpty);
      expect(find.text('2 集'), findsOneWidget);
      expect(find.text('Second scan only'), findsNothing);
      expect(tester.takeException(), isNull);
    } finally {
      await finish(tester);
      progress.dispose();
    }
  });

  for (final wrongProvider in [false, true]) {
    testWidgets('entry snapshot rejects another ${wrongProvider ? 'provider' : 'work'}', (tester) async {
      try {
        await mount(tester, 'work:line-b:2', entry: snapshot(
          provider: wrongProvider ? 'other-provider' : _provider,
          work: wrongProvider ? 'work' : 'other-work',
        ));
        expect(detailRequests, 1);
        expect(calls, ['work:line-b']);
        expect(find.text('Owned work'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await finish(tester);
      }
    });
  }

  testWidgets('retry consumes fresh detail after the entry snapshot was used', (tester) async {
    failFavoritesOnce = true;
    try {
      await mount(tester, 'work:line-b:2', entry: snapshot());
      expect(detailRequests, 0);
      expect(calls, isEmpty);
      final retry = find.text('重试');
      expect(retry, findsOneWidget);
      await tester.ensureVisible(retry);
      await tester.tap(retry);
      await _advance(tester);
      expect(detailRequests, 1);
      expect(calls, ['work:line-b']);
      expect(find.text('Owned work'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      await finish(tester);
    }
  });

  testWidgets('initial player episode chooses its declared source before preferences', (tester) async {
    expectedPreference = 'line-a';
    UiPrefs.debugResetForTest({'dsh.srcpref.$_provider:work': 'line-a'});
    try {
      await mount(tester, 'work:line-b:2');
      expect(tester.widget<DetailSourcePicker>(find.byType(DetailSourcePicker)).active, 'line-b');
      expect(find.text('work line-b 中字').hitTestable(), findsOneWidget);
      expect(episodeActive(tester, 'work line-b 中字'), isTrue);
      expect(episodeActive(tester, 'work line-b 英语'), isFalse);
      expect(find.text('work line-a 正片'), findsNothing);
      expect(calls, ['work:line-b']);
      expectSilent();
      expect(tester.takeException(), isNull);
    } finally {
      await finish(tester);
    }
  });

  testWidgets(
    'Windows: clicking a source refreshes episodes and resumes the same episode',
    (tester) async {
      _numberedEpisodes = true;
      final progress = ValueNotifier<MediaPlaybackProgress?>(
        const MediaPlaybackProgress(
          provider: _provider,
          id: 'work',
          generation: 1,
          episodeId: 'work:line-a:2',
          episodeTitle: '第2集',
          position: Duration(seconds: 91),
          duration: Duration(minutes: 30),
        ),
      );
      try {
        await mount(tester, 'work:line-a:2', progress: progress);
        final option = find.descendant(
          of: find.byType(DetailSourcePicker),
          matching: find.text('line-b'),
        );
        await tester.ensureVisible(option);
        await tester.tap(option);
        await _advance(tester);
        expect(calls, contains('work:line-b'));
        expect(find.text('第02集').hitTestable(), findsOneWidget);
        expect(
          played,
          hasLength(1),
          reason: 'The original source control must send the refreshed episode to the player.',
        );
        final request = played.single as PlayRequestData;
        expect(request.sourceCode, 'line-b');
        expect(request.episodeId, 'work:line-b:2');
        expect(request.resumeFrom, const Duration(seconds: 91));
        expect(request.episodes.map((e) => e.flag).toSet(), {'line-b'});
        expect(tester.takeException(), isNull);
      } finally {
        await finish(tester);
        progress.dispose();
      }
    },
  );

  testWidgets(
    'Windows: a newer source selects the nearest episode and ignores a late response',
    (tester) async {
      _numberedEpisodes = true;
      final delayed = Completer<Object?>();
      try {
        await mount(tester, 'work:line-a:2');
        held['work:line-b'] = delayed;
        held['work:line-c'] = Completer<Object?>()..complete([
          {'id': 'work:line-c:9', 'title': '第9集', 'flag': 'line-c'},
          {'id': 'work:line-c:1', 'title': '第01集', 'flag': 'line-c'},
          {'id': 'work:line-c:3', 'title': '第3集', 'flag': 'line-c'},
        ]);
        for (final code in ['line-b', 'line-c']) {
          final option = find.descendant(
            of: find.byType(DetailSourcePicker),
            matching: find.text(code),
          );
          await tester.ensureVisible(option);
          await tester.tap(option);
          await _advance(tester);
        }
        delayed.complete(
          _episodes('work').where((e) => e['flag'] == 'line-b').toList(),
        );
        await _advance(tester);
        expect(
          tester
              .widget<DetailSourcePicker>(find.byType(DetailSourcePicker))
              .active,
          'line-c',
        );
        expect(find.text('第01集').hitTestable(), findsOneWidget);
        expect(played, hasLength(1));
        final request = played.single as PlayRequestData;
        expect(request.sourceCode, 'line-c');
        expect(request.episodeId, 'work:line-c:1');
        expect(request.episodeIndex, 1);
        expect(tester.takeException(), isNull);
      } finally {
        if (!delayed.isCompleted) delayed.complete(<Object>[]);
        await finish(tester);
      }
    },
  );

  testWidgets('Windows: a new session on the same episode restores its source after a missing line', (tester) async {
    _numberedEpisodes = true;
    held['work:line-c'] = Completer<Object?>()..complete(<Object>[]);
    final progress = ValueNotifier<MediaPlaybackProgress?>(
      const MediaPlaybackProgress(provider: _provider, id: 'work', generation: 1,
        episodeId: 'work:line-b:2', episodeTitle: '第02集',
        position: Duration(seconds: 91), duration: Duration(minutes: 30)),
    );
    try {
      await mount(tester, 'work:line-b:2', progress: progress);
      final option = find.descendant(of: find.byType(DetailSourcePicker), matching: find.text('line-c'));
      await tester.ensureVisible(option);
      await tester.tap(option);
      await _advance(tester);
      expect(tester.widget<DetailSourcePicker>(find.byType(DetailSourcePicker)).active, 'line-c');
      progress.value = const MediaPlaybackProgress(provider: _provider, id: 'work', generation: 2,
        episodeId: 'work:line-b:2', episodeTitle: '第02集',
        position: Duration(seconds: 93), duration: Duration(minutes: 30));
      await _advance(tester);
      expect(tester.widget<DetailSourcePicker>(find.byType(DetailSourcePicker)).active, 'line-b');
      expect(find.text('第02集').hitTestable(), findsWidgets);
      expect(episodeActive(tester, '第02集'), isTrue);
      expect(played, isEmpty);
      expect(tester.takeException(), isNull);
    } finally {
      await finish(tester);
      progress.dispose();
    }
  });

  testWidgets('Windows: requested source observations preserve missing selection and reject stale progress', (tester) async {
    _numberedEpisodes = true;
    MediaPlaybackProgress observe(int generation, String source, int position) =>
      MediaPlaybackProgress(provider: _provider, id: 'work', generation: generation,
        sourceCode: source, episodeId: 'work:line-b:2', episodeTitle: '第02集',
        position: Duration(seconds: position), duration: const Duration(minutes: 30));
    final progress = ValueNotifier<MediaPlaybackProgress?>(observe(1, 'line-b', 91));
    String? source(WidgetTester tester) => tester.widget<DetailSourcePicker>(find.byType(DetailSourcePicker)).active;
    try {
      await mount(tester, 'work:line-b:2', progress: progress);
      progress.value = observe(2, 'line-c', 92);
      await _advance(tester);
      expect(source(tester), 'line-c');
      expect(find.text('第01集').hitTestable(), findsWidgets);
      progress.value = observe(1, 'line-b', 94);
      await _advance(tester);
      expect(source(tester), 'line-c');
      progress.value = observe(3, 'line-b', 95);
      await _advance(tester);
      expect(source(tester), 'line-b');
      expect(episodeActive(tester, '第02集'), isTrue);
      final requests = calls.length;
      progress.value = observe(3, 'line-b', 96);
      await _advance(tester);
      expect(calls, hasLength(requests), reason: 'Position updates must not reload the catalogue.');
      expectSilent();
      expect(tester.takeException(), isNull);
    } finally {
      await finish(tester);
      progress.dispose();
    }
  });

  testWidgets('Windows: default catalogue episode lines follow same-episode recovery without refetch', (tester) async {
    flatEpisodeLines = true;
    _numberedEpisodes = true;
    MediaPlaybackProgress observe(int generation, String source) =>
      MediaPlaybackProgress(provider: _provider, id: 'work', generation: generation,
        sourceCode: source, episodeId: 'work:line-b:2', episodeTitle: '第02集',
        position: const Duration(seconds: 91), duration: const Duration(minutes: 30));
    final progress = ValueNotifier<MediaPlaybackProgress?>(observe(1, 'line-b'));
    String? source() => tester.widget<DetailSourcePicker>(find.byType(DetailSourcePicker)).active;
    try {
      await mount(tester, 'work:line-b:2', progress: progress);
      expect(source(), 'line-b');
      final option = find.descendant(of: find.byType(DetailSourcePicker), matching: find.text('line-c'));
      await tester.ensureVisible(option);
      await tester.tap(option);
      await _advance(tester);
      expect(source(), 'line-c');
      expect(pickedLines, ['line-c']);
      final before = calls.length;
      progress.value = observe(2, 'line-b');
      await _advance(tester);
      expect(source(), 'line-b');
      expect(episodeActive(tester, '第02集'), isTrue);
      expect(calls, hasLength(before), reason: 'These are episode flags under default, not provider source codes.');
      progress.value = observe(1, 'line-c');
      await _advance(tester);
      expect(source(), 'line-b');
      expect(played, isEmpty);
      expect(tester.takeException(), isNull);
    } finally {
      await finish(tester);
      progress.dispose();
    }
  });

  testWidgets('line-a to line-b to line-c follows source and current episode without restarting play', (tester) async {
    try {
      await mount(tester, 'work:line-a:1');
      final titleBefore = tester.getTopLeft(find.text('Owned work'));
      await mount(tester, 'work:line-b:2');
      expect(tester.widget<DetailSourcePicker>(find.byType(DetailSourcePicker)).active, 'line-b');
      expect(find.text('work line-b 中字').hitTestable(), findsOneWidget);
      await mount(tester, 'work:line-c:1');
      expect(tester.widget<DetailSourcePicker>(find.byType(DetailSourcePicker)).active, 'line-c');
      expect(find.text('work line-c 1080P').hitTestable(), findsOneWidget);
      expect(episodeActive(tester, 'work line-c 1080P'), isTrue);
      expect(find.text('work line-b 中字'), findsNothing);
      expect(calls, ['work:line-a', 'work:line-b', 'work:line-c']);
      expect(tester.getTopLeft(find.text('Owned work')), titleBefore);
      expectSilent();
      expect(tester.takeException(), isNull);
    } finally {
      await finish(tester);
    }
  });

  testWidgets('late line-b response cannot replace the newer line-c source or episode', (tester) async {
    final delayed = Completer<Object?>();
    try {
      await mount(tester, 'work:line-a:1');
      held['work:line-b'] = delayed;
      await mount(tester, 'work:line-b:2');
      expect(consumed, contains('work:line-b'));
      await mount(tester, 'work:line-c:1');
      expect(find.text('work line-c 1080P').hitTestable(), findsOneWidget);
      expect(episodeActive(tester, 'work line-c 1080P'), isTrue);
      delayed.complete(_episodes('work').where((ep) => ep['flag'] == 'line-b').toList());
      await _advance(tester);
      expect(tester.widget<DetailSourcePicker>(find.byType(DetailSourcePicker)).active, 'line-c');
      expect(find.text('work line-c 1080P').hitTestable(), findsOneWidget);
      expect(find.text('work line-b 中字'), findsNothing);
      expectSilent();
      expect(tester.takeException(), isNull);
    } finally {
      if (!delayed.isCompleted) delayed.complete(<Object>[]);
      await finish(tester);
    }
  });

  testWidgets('unknown reported episode preserves the selected source without guessing a request', (tester) async {
    try {
      await mount(tester, 'work:line-a:1');
      await mount(tester, 'not-in-this-work');
      expect(tester.widget<DetailSourcePicker>(find.byType(DetailSourcePicker)).active, 'line-a');
      expect(calls, ['work:line-a']);
      expect(find.text('work line-a 正片'), findsOneWidget);
      expect(episodeActive(tester, 'work line-a 正片'), isFalse);
      expect(episodeActive(tester, 'work line-a 国语'), isFalse);
      expectSilent();
      expect(tester.takeException(), isNull);
    } finally {
      await finish(tester);
    }
  });

  testWidgets('late line-b failure cannot finish a newer line-c episode load', (tester) async {
    final oldRequest = Completer<Object?>();
    final newRequest = Completer<Object?>();
    try {
      await mount(tester, 'work:line-a:1');
      held['work:line-b'] = oldRequest;
      held['work:line-c'] = newRequest;
      await mount(tester, 'work:line-b:2');
      expect(consumed, contains('work:line-b'));
      await mount(tester, 'work:line-c:1');
      expect(consumed, contains('work:line-c'));
      oldRequest.completeError(StateError('Owned old-line rejection'));
      await _advance(tester);
      // While the authoritative line-c request is pending, the old list must not
      // reappear because the obsolete line-b request cleared its loading flag.
      expect(find.text('work line-a 正片'), findsNothing);
      expect(find.text('work line-b 中字'), findsNothing);
      expect(find.byWidgetPredicate(
        (widget) => widget.runtimeType.toString() == '_EpsSkeleton',
      ), findsOneWidget,
          reason: 'Only the current request may clear the loading indicator.');
      expect(tester.takeException(), isNull);
      newRequest.complete(_episodes('work').where((ep) => ep['flag'] == 'line-c').toList());
      await _advance(tester);
      expect(tester.widget<DetailSourcePicker>(find.byType(DetailSourcePicker)).active, 'line-c');
      expect(find.text('work line-c 1080P').hitTestable(), findsOneWidget);
      expect(episodeActive(tester, 'work line-c 1080P'), isTrue);
      expectSilent();
      expect(tester.takeException(), isNull);
    } finally {
      if (!oldRequest.isCompleted) oldRequest.complete(<Object>[]);
      if (!newRequest.isCompleted) newRequest.complete(<Object>[]);
      await finish(tester);
    }
  });

  testWidgets('empty source tree keeps authoritative unflagged detail episodes', (tester) async {
    noSources = true;
    try {
      await mount(tester, 'work:single:1');
      await mount(tester, 'work:single:2');
      expect(find.byType(DetailSourcePicker), findsNothing);
      expect(find.text('work 单线路一'), findsOneWidget);
      expect(find.text('work 单线路二').hitTestable(), findsOneWidget);
      expect(episodeActive(tester, 'work 单线路二'), isTrue);
      expect(calls, isEmpty);
      expectSilent();
      expect(tester.takeException(), isNull);
    } finally {
      await finish(tester);
    }
  });

  testWidgets('failed current source request keeps its known catalogue episodes', (tester) async {
    final delayed = Completer<Object?>();
    try {
      await mount(tester, 'work:line-a:1');
      held['work:line-b'] = delayed;
      await mount(tester, 'work:line-b:2');
      expect(consumed, contains('work:line-b'));
      delayed.completeError(StateError('Owned current-line rejection'));
      await _advance(tester);
      expect(tester.widget<DetailSourcePicker>(find.byType(DetailSourcePicker)).active, 'line-b');
      expect(find.text('work line-a 正片'), findsNothing);
      expect(find.text('work line-b 中字').hitTestable(), findsOneWidget);
      expect(episodeActive(tester, 'work line-b 中字'), isTrue);
      expectSilent();
      expect(tester.takeException(), isNull);
    } finally {
      if (!delayed.isCompleted) delayed.complete(<Object>[]);
      await finish(tester);
    }
  });

  testWidgets('per-work remount rejects a previous work pending episode result', (tester) async {
    final delayed = Completer<Object?>();
    held['first:line-a'] = delayed;
    try {
      await mount(tester, 'first:line-a:1', work: 'first');
      expect(consumed, contains('first:line-a'));
      await mount(tester, 'second:line-a:2', work: 'second');
      delayed.complete(_episodes('first').where((ep) => ep['flag'] == 'line-a').toList());
      await _advance(tester);
      expect(find.text('Owned second'), findsOneWidget);
      expect(find.text('second line-a 国语').hitTestable(), findsOneWidget);
      expect(find.text('first line-a 正片'), findsNothing);
      expect(calls, ['first:line-a', 'second:line-a']);
      expect(played, isEmpty);
      expect(pickedLines, isEmpty);
      expect(tester.takeException(), isNull);
    } finally {
      if (!delayed.isCompleted) delayed.complete(<Object>[]);
      await finish(tester);
    }
  });

  testWidgets('player source lookup follows the declared nested source code', (tester) async {
    nestedSources = true;
    try {
      await mount(tester, 'work:line-b:2');
      expect(tester.widget<DetailSourcePicker>(find.byType(DetailSourcePicker)).active, 'line-b');
      expect(find.text('work line-b 中字').hitTestable(), findsOneWidget);
      expect(calls, ['work:line-b']);
      expectSilent();
      expect(tester.takeException(), isNull);
    } finally {
      await finish(tester);
    }
  });

  testWidgets('playing detail ignores failed source quality snapshots and never auto-switches', (tester) async {
    LineQualityBuilder.debugProbeRunner = (_, _, _) async => const {
      'line-a': (height: 0, declared: false, latencyMs: 120, failed: true),
      'line-b': (height: 1080, declared: false, latencyMs: 60, failed: false),
      'line-c': (height: 720, declared: false, latencyMs: 80, failed: false),
    };
    try {
      await mount(tester, 'work:line-a:1');
      LineQualityBuilder.recordFailed(
        provider: _provider,
        contentId: 'work',
        episode: const Episode(
          id: 'work:line-a:1',
          title: 'work line-a 正片',
          flag: 'line-a',
        ),
      );
      await _advance(tester);
      expect(
        tester.widget<DetailSourcePicker>(find.byType(DetailSourcePicker)).active,
        'line-a',
      );
      expect(calls, ['work:line-a']);
      expect(find.textContaining('已切换到'), findsNothing);
      expectSilent();
      expect(tester.takeException(), isNull);
    } finally {
      await finish(tester);
    }
  });

  testWidgets('standalone detail stops after trying failed sources once and never flashes on auto-switch', (tester) async {
    _numberedEpisodes = true;
    LineQualityBuilder.debugProbeRunner = (_, _, _) async => const {
      'line-a': (height: 0, declared: false, latencyMs: 100, failed: true),
      'line-b': (height: 1080, declared: false, latencyMs: 60, failed: false),
      'line-c': (height: 0, declared: false, latencyMs: 90, failed: true),
    };
    try {
      await mount(tester, null);
      expect(
        tester.widget<DetailSourcePicker>(find.byType(DetailSourcePicker)).active,
        'line-b',
      );
      expect(find.textContaining('已切换到'), findsNothing);
      expect(calls, ['work:line-a', 'work:line-b']);

      // 备用源也失败后，所有候选均已失败或尝试过，不应再发生切换循环
      LineQualityBuilder.recordFailed(
        provider: _provider,
        contentId: 'work',
        episode: const Episode(
          id: 'work:line-b:1',
          title: '第01集',
          flag: 'line-b',
        ),
      );
      await _advance(tester);
      expect(
        tester.widget<DetailSourcePicker>(find.byType(DetailSourcePicker)).active,
        'line-b',
      );
      expect(calls, ['work:line-a', 'work:line-b']);
      expect(find.textContaining('已切换到'), findsNothing);
      expect(tester.takeException(), isNull);
    } finally {
      await finish(tester);
    }
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/player_page.dart';

void main() {
  group('extractAutoSwitchedLineFlag', () {
    test(
      'extracts actual line flag from full-width and ascii auto-switch labels',
      () {
        expect(extractAutoSwitchedLineFlag('自建4K（自动换线）'), '自建4K');
        expect(extractAutoSwitchedLineFlag('  极速4K (自动换线)  '), '极速4K');
        expect(extractAutoSwitchedLineFlag('自建4K'), isNull);
        expect(extractAutoSwitchedLineFlag('（自动换线）'), isNull);
        expect(extractAutoSwitchedLineFlag('自动换线'), isNull);
        expect(extractAutoSwitchedLineFlag(null), isNull);
      },
    );

    test(
      'matches the same episode on the auto-switched line via pickEpisodeForLineSwitch',
      () {
        final episodes = <Episode>[
          const Episode(id: 'hd-9', title: '9', flag: '自建蓝光'),
          const Episode(id: 'hd-10', title: '10', flag: '自建蓝光'),
          const Episode(id: 'uhd-9', title: '9', flag: '自建4K'),
          const Episode(id: 'uhd-10', title: '10', flag: '自建4K'),
        ];

        final flag = extractAutoSwitchedLineFlag('自建4K（自动换线）');
        expect(flag, '自建4K');

        final switched = pickEpisodeForLineSwitch(
          currentEpisode: episodes[1],
          episodes: episodes,
          targetFlag: flag!,
          fallbackToFirst: false,
        );
        expect(switched, isNotNull);
        expect(switched!.id, 'uhd-10');
        expect(switched.flag, '自建4K');
      },
    );
  });

  group('DetailPage progress line recovery', () {
    tearDown(() {
      SourinCore.debugCallAsyncTransport = null;
      UiPrefs.debugResetForTest();
    });

    testWidgets(
      'selects the line matching progress.episodeId even when default first line has same episode title',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        UiPrefs.debugResetForTest({});
        String? playedEpisodeId;

        SourinCore.debugCallAsyncTransport = (command, args) async {
          switch (command) {
            case 'get_detail':
              return <String, Object?>{
                'id': 'mock-src:1001',
                'title': '测试修仙剧',
                'description': '多线路同名集进度恢复验证',
                'kind': 'series',
                'sources': <Map<String, Object?>>[
                  {'code': '自建蓝光', 'title': '自建蓝光', 'count': 2},
                  {'code': '自建4K', 'title': '自建4K', 'count': 2},
                ],
                'episodes': <Map<String, Object?>>[
                  {'id': 'hd-9', 'title': '第9集', 'flag': '自建蓝光'},
                  {'id': 'hd-10', 'title': '第10集', 'flag': '自建蓝光'},
                  {'id': 'uhd-9', 'title': '第9集', 'flag': '自建4K'},
                  {'id': 'uhd-10', 'title': '第10集', 'flag': '自建4K'},
                ],
              };
            case 'get_progress':
              return <String, Object?>{
                'key': 'mock-src:1001',
                'provider': 'mock-src',
                'native_id': '1001',
                'title': '测试修仙剧',
                'episode_id': 'uhd-10',
                'episode_title': '第10集',
                'position': 120,
                'duration': 1200,
                'finished': false,
                'updated_at': 1798000000000,
              };
            case 'get_sources':
              return <Map<String, Object?>>[
                {'code': '自建蓝光', 'title': '自建蓝光', 'count': 2},
                {'code': '自建4K', 'title': '自建4K', 'count': 2},
              ];
            case 'list_favorites':
              return const <Object?>[];
            case 'list_providers':
              return const <Object?>[];
            case 'probe_line_qualities':
              return const <String, Object?>{};
            case 'get_episodes':
              final sourceCode =
                  (args?['sourceCode'] ?? args?['source_code'] ?? '').toString();
              if (sourceCode == '自建4K') {
                return <Map<String, Object?>>[
                  {'id': 'uhd-9', 'title': '第9集', 'flag': '自建4K'},
                  {'id': 'uhd-10', 'title': '第10集', 'flag': '自建4K'},
                ];
              }
              return <Map<String, Object?>>[
                {'id': 'hd-9', 'title': '第9集', 'flag': '自建蓝光'},
                {'id': 'hd-10', 'title': '第10集', 'flag': '自建蓝光'},
              ];
            default:
              return const <String, Object?>{};
          }
        };

        final theme = AppTheme.themeFor(Brightness.dark);
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: theme,
            builder: (_, child) => AppThemeHost(
              data: theme,
              child: child ?? const SizedBox(),
            ),
            home: Scaffold(
              body: DetailPage(
                provider: 'mock-src',
                id: '1001',
                onPlay: (req) {
                  playedEpisodeId = req.episodeId;
                },
              ),
            ),
          ),
        );

        await tester.pumpAndSettle();

        final ep10 = find.text('第10集').last;
        await tester.ensureVisible(ep10);
        await tester.tap(ep10);
        await tester.pump();
        expect(playedEpisodeId, 'uhd-10');
      },
    );
  });
}

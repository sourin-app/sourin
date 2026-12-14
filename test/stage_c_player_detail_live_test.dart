import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' as mui;

import 'package:sourin_spike/core/douban_autoplay_resolver.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/ui/app_scaffold.dart' show AppThemeHost;
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/live_page.dart';
import 'package:sourin_spike/ui/widgets/work_source_detail_page.dart';

void _claim(WidgetTester tester) {
  while (tester.takeException() != null) {}
}

Widget _host(
  Widget child, {
  Brightness brightness = Brightness.dark,
  Size size = const Size(1080, 800),
}) {
  final theme = AppTheme.themeFor(brightness);
  return MediaQuery(
    data: MediaQueryData(size: size),
    child: mui.MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      builder: (_, c) => AppThemeHost(data: theme, child: c ?? const SizedBox()),
      home: mui.Scaffold(body: mui.Material(child: child)),
    ),
  );
}

StreamCandidate _stream({
  required String url,
  String? label,
  String? quality,
  String format = 'hls',
}) {
  return StreamCandidate(
    url: url,
    format: format,
    label: label,
    quality: quality,
  );
}

void main() {
  setUp(() {
    WorkCoverCache.debugClear();
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    DoubanAutoPlayResolver.debugResetRunners();
    WorkSourceDetailPage.debugResetRunners();
  });

  tearDown(() {
    WorkCoverCache.debugClear();
    WorkSourceDetailPage.debugResetRunners();
    DoubanAutoPlayResolver.debugResetRunners();
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
  });

  group('阶段 C · 直播清晰度易读映射与线路去重', () {
    test('将原始技术标签与码率映射为清晰可读画质档位', () {
      expect(
        formatLiveQualityLabel(
          _stream(url: 'https://live.example/1.m3u8', label: 'hls-AL（8000kbps）'),
        ),
        '1080P 原画',
      );
      expect(
        formatLiveQualityLabel(
          _stream(
            url: 'https://live.example/2.m3u8',
            label: '蓝光8M · 8000kbps · hls-AL',
          ),
        ),
        '1080P 原画',
      );
      expect(
        formatLiveQualityLabel(
          _stream(url: 'https://live.example/3.m3u8', quality: '4K超清'),
        ),
        '4K',
      );
      expect(
        formatLiveQualityLabel(
          _stream(url: 'https://live.example/4.m3u8', quality: '2K 1440p'),
        ),
        '2K',
      );
      expect(
        formatLiveQualityLabel(
          _stream(url: 'https://live.example/5.flv', label: 'flv · 4000kbps'),
        ),
        '1080P',
      );
      expect(
        formatLiveQualityLabel(
          _stream(url: 'https://live.example/6.m3u8', label: '超清 720p'),
        ),
        '720P',
      );
      expect(
        formatLiveQualityLabel(
          _stream(url: 'https://live.example/7.m3u8', label: '540p'),
        ),
        '540P',
      );
      expect(
        formatLiveQualityLabel(
          _stream(url: 'https://live.example/8.m3u8', label: '480p'),
        ),
        '480P',
      );
      expect(
        formatLiveQualityLabel(
          _stream(url: 'https://live.example/9.m3u8', label: '流畅'),
        ),
        '流畅',
      );
      expect(
        formatLiveQualityLabel(
          _stream(url: 'https://live.example/10.m3u8', label: '纯音频'),
        ),
        '音频',
      );
      for (final raw in const ['FLV', 'HLS', 'M3U8']) {
        final mapped = formatLiveQualityLabel(
          _stream(url: 'https://live.example/$raw.m3u8', label: raw),
        );
        expect(mapped, '标清');
        expect(mapped.toLowerCase(), isNot(contains('flv')));
        expect(mapped.toLowerCase(), isNot(contains('hls')));
        expect(mapped.toLowerCase(), isNot(contains('m3u8')));
      }
    });

    test('同档多线自动追加线路序号且保留真实切流 URL 并过滤不可播流', () {
      final options = buildLiveQualityOptions([
        _stream(
          url: 'https://cdn-a.example/al.m3u8',
          label: 'hls-AL（8000kbps）',
        ),
        _stream(
          url: 'https://cdn-b.example/al.m3u8',
          label: '蓝光8M · 8000kbps · hls-AL',
        ),
        _stream(
          url: 'https://cdn-c.example/hd.m3u8',
          label: '超清 720p',
        ),
        _stream(url: '', label: '4K'),
      ]);

      expect(options.length, 3);
      expect(options[0].label, '1080P 原画 · 线路 1');
      expect(options[0].value, 'https://cdn-a.example/al.m3u8');
      expect(options[1].label, '1080P 原画 · 线路 2');
      expect(options[1].value, 'https://cdn-b.example/al.m3u8');
      expect(options[2].label, '720P');
      expect(options[2].value, 'https://cdn-c.example/hd.m3u8');
    });
  });

  group('阶段 C · 上游缺链接故障归因与切源失败上下文', () {
    test('Sou4K 与上游 check-links 缺链接归因为源站问题且剥离裸 JSON', () {
      final samples = <String>[
        '源站网盘链接已失效或无法解析（夸克网盘）',
        '源站「Sou4K」未提供可点网盘链接',
        '上游 check-links 没解出可点链接',
        'sou4k check-links failed: {"code":200,"data":{"links":[]},"disk_type":"quark","msg":"empty"}',
      ];

      for (final raw in samples) {
        final display = PlaybackErrorText.forDisplay(raw);
        expect(display, isNotEmpty);
        expect(display, isNot(contains('{"code"')));
        expect(display, isNot(contains('"disk_type"')));

        final failure = PlaybackErrorText.classify(raw);
        expect(failure.kind, PlaybackFailureKind.remoteMediaFailure);
        expect(failure.owner, PlaybackFailureOwner.remote);
        expect(failure.canRetry, isFalse);
        expect(failure.canSwitchSource, isTrue);
      }
    });

    test('formatSwitchFailureContext 明确标出失败的目标源与当前保留的旧源', () {
      final cross = formatSwitchFailureContext(
        targetProviderName: 'Sou4K',
        currentProviderName: '虎牙片库',
        workTitle: '测试影片',
        episodeTitle: '第 1 集',
        lineFlag: '夸克',
      );
      expect(cross, contains('切换至「Sou4K」失败（当前仍为「虎牙片库」）'));
      expect(cross, contains('测试影片'));
      expect(cross, contains('第 1 集'));
      expect(cross, contains('夸克'));

      final same = formatSwitchFailureContext(
        targetProviderName: 'Sou4K',
        currentProviderName: 'Sou4K',
        workTitle: '测试影片',
      );
      expect(same, '切换至「Sou4K」失败 · 测试影片');
    });
  });

  group('阶段 C · 封面缓存回填与详情页氛围背景', () {
    test('WorkCoverCache 优先按 provider:id 命中，缺失时按归一化标题回填且忽略空值', () {
      WorkCoverCache.remember(
        provider: 'csp-alpha',
        id: '101',
        title: '《测试剧集》：第一季',
        cover: 'https://img.example/cover-a.jpg',
      );
      WorkCoverCache.remember(
        provider: 'csp-alpha',
        id: '101',
        title: '测试剧集 第一季',
        cover: '   ',
      );

      expect(
        WorkCoverCache.lookup(provider: 'csp-alpha', id: '101'),
        'https://img.example/cover-a.jpg',
      );
      expect(
        WorkCoverCache.lookup(
          provider: 'csp-beta',
          id: '999',
          title: '测试剧集 第一季',
        ),
        'https://img.example/cover-a.jpg',
      );
      expect(
        WorkCoverCache.firstNonEmpty(['', '  ', 'https://img.example/ok.jpg']),
        'https://img.example/ok.jpg',
      );
    });

    testWidgets('DetailPage 嵌入式详情在有封面/无封面及深浅主题下渲染氛围背景且不丢失 fallbackCover', (
      tester,
    ) async {
      for (final brightness in const [Brightness.dark, Brightness.light]) {
        final key = GlobalKey<State<DetailPage>>();
        await tester.pumpWidget(
          _host(
            SizedBox(
              width: 420,
              height: 820,
              child: DetailPage(
                key: key,
                provider: 'csp-alpha',
                id: 'work-1',
                fallbackCover: 'https://img.example/fallback-poster.jpg',
                embedded: true,
              ),
            ),
            brightness: brightness,
          ),
        );
        _claim(tester);

        // ignore: avoid_dynamic_calls
        (key.currentState! as dynamic).debugSetDetail(
          const MediaDetail(id: 'work-1', title: '测试影片', cover: ''),
        );
        await tester.pump();
        _claim(tester);

        expect(
          find.byKey(const ValueKey<String>('detail-ambient-backdrop')),
          findsOneWidget,
        );
        expect(find.byType(ImageFiltered), findsOneWidget);
        expect(
          WorkCoverCache.lookup(provider: 'csp-alpha', id: 'work-1'),
          'https://img.example/fallback-poster.jpg',
        );

        // 无封面且无回退时，仍展示柔和中性渐变背景，不额外挂载 Image。
        WorkCoverCache.debugClear();
        final noCoverKey = GlobalKey<State<DetailPage>>();
        await tester.pumpWidget(
          _host(
            SizedBox(
              width: 420,
              height: 820,
              child: DetailPage(
                key: noCoverKey,
                provider: 'csp-alpha',
                id: 'work-no-cover',
                embedded: true,
              ),
            ),
            brightness: brightness,
          ),
        );
        _claim(tester);
        // ignore: avoid_dynamic_calls
        (noCoverKey.currentState! as dynamic).debugSetDetail(
          const MediaDetail(id: 'work-no-cover', title: '无封面影片', cover: ''),
        );
        await tester.pump();
        _claim(tester);

        expect(
          find.byKey(const ValueKey<String>('detail-ambient-backdrop')),
          findsOneWidget,
        );
        expect(find.byType(Image), findsNothing);
      }
    });

    testWidgets('WorkSourceDetailPage 封面为空时从 WorkCoverCache 回填并渲染氛围背景，播放时透传封面', (
      tester,
    ) async {
      WorkCoverCache.remember(
        title: '缓存封面剧集',
        cover: 'https://img.example/cached-poster.jpg',
      );
      final played = <DoubanAutoPlayMatch>[];
      final resolver = DoubanAutoPlayResolver(
        detailRunner: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: '缓存封面剧集',
          cover: '',
          episodes: const [
            Episode(id: 'ep-1', title: '第 1 集', index: 1),
          ],
        ),
      );
      await tester.pumpWidget(
        _host(
          WorkSourceDetailPage(
            item: const MediaItem(
              id: 'csp-alpha:100',
              provider: 'csp-alpha',
              title: '缓存封面剧集',
              cover: '',
            ),
            preferProvider: 'csp-alpha',
            preferProviderName: '主源',
            resolver: resolver,
            historyRunner: ({limit = 100}) async => const [],
            favoritesRunner: () async => const [],
            providerNameRunner: (id) async => id == 'csp-alpha' ? '主源' : id,
            searchRunner: (keyword, onEvent) async {
              onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
            },
            onPlayEpisode: played.add,
          ),
          brightness: Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      _claim(tester);

      expect(
        find.byKey(const ValueKey<String>('work-detail-ambient-backdrop')),
        findsOneWidget,
      );

      await tester.tap(find.text('立即播放'));
      await tester.pump();
      expect(played, hasLength(1));
      expect(played.single.cover, 'https://img.example/cached-poster.jpg');
    });
  });
}

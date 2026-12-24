import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide Page;
import 'package:sourin_spike/core/app_log.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/douban_autoplay_resolver.dart';
import 'package:sourin_spike/core/ffi.dart';
import 'package:sourin_spike/core/source_origin_display.dart';
import 'package:sourin_spike/core/sourin_api.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/app_scaffold.dart';
import 'package:sourin_spike/ui/app_theme.dart';
import 'package:sourin_spike/ui/detail_page.dart';
import 'package:sourin_spike/ui/player_page.dart' show playerLoadingForTest;
import 'package:sourin_spike/ui/settings/about_page.dart';
import 'package:sourin_spike/ui/widgets/app_toast.dart';
import 'package:sourin_spike/ui/widgets/settings_kit.dart';
import 'package:sourin_spike/ui/widgets/detail_raw_meta.dart';
import 'package:sourin_spike/ui/widgets/line_quality_builder.dart';
import 'package:sourin_spike/ui/widgets/work_source_detail_page.dart';

Widget _host(
  Widget child, {
  Brightness brightness = Brightness.dark,
  Size size = const Size(1080, 800),
}) {
  final theme = AppTheme.themeFor(brightness);
  return MediaQuery(
    data: MediaQueryData(size: size),
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      builder: (_, c) => AppThemeHost(
        data: theme,
        child: AppToaster(child: c ?? const SizedBox()),
      ),
      home: child,
    ),
  );
}

void main() {
  final previousTransport = SourinCore.debugCallAsyncTransport;
  final previousLogDir = AppLog.debugLogDirOverride;
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('sourin_batch3_test_');
    AppLog.debugClear();
    AppLog.debugLogDirOverride = tempDir.path;
    WorkCoverCache.debugClear();
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    UiPrefs.debugResetForTest();
    SourceQualityCache.debugReset();
    EntryQualityCache.debugReset();
    DoubanAutoPlayResolver.debugResetRunners();
    WorkSourceDetailPage.debugResetRunners();
    LineQualityBuilder.debugProbeRunner = null;
    LineQualityBuilder.debugClearCache();
    SourinCore.debugCallAsyncTransport = previousTransport;
  });

  tearDown(() async {
    await UiPrefs.flush();
    await LineQualityBuilder.debugFlushDiskCache();
    await AppLog.flush();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    SourinCore.debugCallAsyncTransport = previousTransport;
    LineQualityBuilder.debugProbeRunner = null;
    LineQualityBuilder.debugClearCache();
    WorkSourceDetailPage.debugResetRunners();
    DoubanAutoPlayResolver.debugResetRunners();
    EntryQualityCache.debugReset();
    SourceQualityCache.debugReset();
    UiPrefs.debugResetForTest();
    SourceOriginRegistry.debugReset();
    SourceAvailabilityStore.clear();
    WorkCoverCache.debugClear();
    DiskCache.debugResetForTest();
    AppLog.debugClear();
    AppLog.debugSetEnabled(true);
    AppLog.debugLogDirOverride = previousLogDir;
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('1. 条目、作品及线路排序跨重开完整恢复', () async {
    await UiPrefs.load(tempDir.path);

    UiPrefs.setSourcePref('csp-self', 'work-205', 'line_4k');
    UiPrefs.setWorkSourcePref(
      '《凡人修仙传》',
      provider: 'csp-self',
      mediaId: 'csp-self:work-205',
      lineCode: 'line_4k',
    );

    UiPrefs.rememberPlaybackOrder('lines:csp-self|work-205', [
      'line_4k',
      'line_hd',
    ]);
    await UiPrefs.flush();

    final prefsFile = File(
      '${tempDir.path}${Platform.pathSeparator}ui-prefs.json',
    );
    expect(prefsFile.existsSync(), isTrue);
    final rawOnDisk =
        jsonDecode(prefsFile.readAsStringSync()) as Map<String, dynamic>;
    expect(rawOnDisk['dsh.srcpref.csp-self:work-205'], 'line_4k');
    expect(rawOnDisk.containsKey('dsh.workpref.凡人修仙传'), isTrue);

    // 模拟几秒后划掉后台进程重开软件
    UiPrefs.debugResetForTest();
    expect(UiPrefs.sourcePref('csp-self', 'work-205'), isEmpty);
    expect(UiPrefs.workSourcePref('凡人修仙传'), isNull);

    await UiPrefs.load(tempDir.path);
    expect(UiPrefs.sourcePref('csp-self', 'work-205'), 'line_4k');
    final restored = UiPrefs.workSourcePref('凡人修仙传');
    expect(restored, isNotNull);
    expect(restored!.provider, 'csp-self');
    expect(restored.mediaId, 'work-205');
    expect(restored.lineCode, 'line_4k');
    expect(UiPrefs.sourcePref('csp-self', 'csp-self:work-205'), 'line_4k');
    expect(
      UiPrefs.playbackOrder('lines:csp-self|work-205', [
        'line_hd',
        'line_4k',
        'new',
      ]),
      ['line_4k', 'line_hd', 'new'],
    );
  });

  testWidgets(
    '2. LineQualityBuilder 有效画质持久化到 DiskCache，冷启动重开秒出 4K/1080P 标签不重跑全量探测',
    (tester) async {
      DiskCache.init(tempDir.path);
      LineQualityBuilder.debugSimulateColdRestart();

      var probeCalls = 0;
      LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) async {
        probeCalls++;
        return const {
          'line_hd': (
            height: 1080,
            declared: false,
            latencyMs: 55,
            failed: false,
          ),
          'line_4k': (
            height: 2160,
            declared: true,
            latencyMs: 95,
            failed: false,
          ),
        };
      };

      const episodes = [
        Episode(id: 'ep-hd-1', title: '第1集', flag: 'line_hd'),
        Episode(id: 'ep-4k-1', title: '第1集', flag: 'line_4k'),
      ];

      await tester.runAsync(() async {
        final snap = await LineQualityBuilder.probeSameEpisode(
          provider: 'csp-persist',
          contentId: '9001',
          episodes: episodes,
          current: episodes.first,
        );
        expect(snap.label('line_4k'), '最高 4K');
        expect(snap.label('line_hd'), '1080P');
        await LineQualityBuilder.debugFlushDiskCache();
      });
      expect(probeCalls, 1);

      final diskFile = File(
        '${tempDir.path}${Platform.pathSeparator}$kLineQualityDiskCacheName',
      );
      expect(diskFile.existsSync(), isTrue);
      expect(diskFile.readAsStringSync(), isNot(contains('ep-4k-1')));

      // 模拟冷启动：清空全部内存测速缓存，且拔掉底层探测 runner
      LineQualityBuilder.debugSimulateColdRestart();
      LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) async {
        probeCalls++;
        return const {};
      };

      await tester.runAsync(() async {
        final restored = await LineQualityBuilder.probeSameEpisode(
          provider: 'csp-persist',
          contentId: '9001',
          episodes: episodes,
          current: episodes.first,
        );
        expect(restored.label('line_4k'), '最高 4K');
        expect(restored.label('line_hd'), '1080P');
      });
      // 磁盘缓存直接命中，不再重新发起远程探测
      expect(probeCalls, 1);
    },
  );

  testWidgets(
    '3. WorkSourceDetailPage 与 DetailPage 共享选源选线记忆、禁止测速覆盖切回线路 1，无记忆时优先选覆盖历史集号（205 集）的线路',
    (tester) async {
      List<Episode> buildEps(String prefix, int count, String flag) => [
        for (var i = 1; i <= count; i++)
          Episode(id: '$prefix-$i', title: '第$i集', index: i, flag: flag),
      ];

      final epsShort = buildEps('short', 40, 'line1');
      final epsFull4k = buildEps('full4k', 205, 'line3');

      LineQualityBuilder.debugProbeRunner = (provider, contentId, lines) async {
        // 模拟线路 1 快速返回 1080P，而线路 3（4K 慢源）超时未返回读数
        return const {
          'line1': (
            height: 1080,
            declared: false,
            latencyMs: 45,
            failed: false,
          ),
        };
      };

      final resolver = DoubanAutoPlayResolver(
        detailRunner: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: '凡人修仙传',
          sources: const [
            PlaySource(code: 'line1', title: '自建蓝光', count: 40),
            PlaySource(code: 'line3', title: '自建4K', count: 205),
          ],
          episodes: [...epsShort, ...epsFull4k],
        ),
      );

      // (A) 用户在 WorkSourceDetailPage 手动点选二号源与线路 3
      const hits = <SearchHit>[
        (
          provider: 'src-one',
          providerName: '一号源',
          item: MediaItem(id: 'src-one:10', title: '凡人修仙传', note: '更新至40集'),
        ),
        (
          provider: 'src-two',
          providerName: '二号4K源',
          item: MediaItem(id: 'src-two:20', title: '凡人修仙传', note: '更新至205集'),
        ),
      ];

      await tester.pumpWidget(
        _host(
          WorkSourceDetailPage(
            key: const ValueKey<String>('wd-session-1'),
            item: const MediaItem(
              id: 'csp-douban:fanren',
              provider: 'csp-douban',
              title: '凡人修仙传',
            ),
            initialHits: hits,
            resolver: resolver,
            historyRunner: ({limit = 100}) async => const [],
            favoritesRunner: () async => const [],
            providerNameRunner: (id) async => id == 'src-two' ? '二号4K源' : '一号源',
            onPlayEpisode: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('work-detail-source-src-two')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('work-detail-line-src:line3')),
      );
      await tester.pumpAndSettle();

      expect(UiPrefs.sourcePref('src-two', '20'), 'line3');
      expect(UiPrefs.workSourcePref('凡人修仙传')?.provider, 'src-two');
      expect(UiPrefs.workSourcePref('凡人修仙传')?.lineCode, 'line3');

      // (B) 重开 WorkSourceDetailPage：即使 line1 测出 1080P、line3 超时，也必须锁定恢复二号源 + line3（205 集）
      await tester.pumpWidget(
        _host(
          WorkSourceDetailPage(
            key: const ValueKey<String>('wd-session-2'),
            item: const MediaItem(
              id: 'csp-douban:fanren',
              provider: 'csp-douban',
              title: '凡人修仙传',
            ),
            initialHits: hits,
            resolver: resolver,
            historyRunner: ({limit = 100}) async => const [],
            favoritesRunner: () async => const [],
            providerNameRunner: (id) async => id == 'src-two' ? '二号4K源' : '一号源',
            onPlayEpisode: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('共 205 集'), findsOneWidget);

      // (C) 从追更页进入单源 DetailPage（即使清空单条目 sourcePref，仅保留跨页 workSourcePref，且后台探测对 line3 返回慢源探测失败）
      UiPrefs.setSourcePref('src-two', '20', '');
      UiPrefs.setWorkSourcePref(
        '凡人修仙传',
        provider: 'src-two',
        mediaId: '20',
        lineCode: 'line3',
      );
      LineQualityBuilder.debugClearCache();
      LineQualityBuilder.debugProbeRunner = (_, _, _) async => const {
        'line1': (height: 1080, declared: false, latencyMs: 40, failed: false),
        'line3': (height: 0, declared: false, latencyMs: 8000, failed: true),
      };

      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'get_detail':
            return {
              'id': 'src-two:20',
              'title': '凡人修仙传',
              'description': '修仙长篇巨制',
              'sources': [
                {'code': 'line1', 'title': '自建蓝光', 'count': 40},
                {'code': 'line3', 'title': '自建4K', 'count': 205},
              ],
              'episodes': [
                for (final e in [...epsShort, ...epsFull4k])
                  {'id': e.id, 'title': e.title, 'flag': e.flag},
              ],
            };
          case 'get_episodes':
            final code = args?['source_code']?.toString() ?? 'line1';
            final list = code == 'line3' ? epsFull4k : epsShort;
            return [
              for (final e in list)
                {'id': e.id, 'title': e.title, 'flag': e.flag},
            ];
          case 'list_favorites':
            return <Object>[];
          case 'get_progress':
            return null;
          case 'list_providers':
            return [
              {'id': 'src-two', 'name': '二号4K源', 'enabled': true},
            ];
          default:
            return null;
        }
      };

      await tester.pumpWidget(
        _host(const DetailPage(provider: 'src-two', id: '20')),
      );
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      // 严格尊重记忆线路 line3，绝不因后台探测超时/失败自动切回 line1，且 205 集多集线路不误显「无效」
      final picker = tester.widget<DetailSourcePicker>(
        find.byType(DetailSourcePicker),
      );
      expect(picker.active, 'line3');
      expect(find.textContaining('无效'), findsNothing);

      final resumed = <DoubanAutoPlayMatch>[];
      // (D) 无显式记忆偏好，但观看历史在第 205 集时，自动跳过仅 40 集的残缺线路 1，默认选中 205 集的 line3
      UiPrefs.debugResetForTest();
      await tester.pumpWidget(
        _host(
          WorkSourceDetailPage(
            key: const ValueKey<String>('wd-history-205'),
            item: const MediaItem(
              id: 'src-two:20',
              provider: 'src-two',
              title: '凡人修仙传',
            ),
            preferProvider: 'src-two',
            resolver: resolver,
            historyRunner: ({limit = 100}) async => const [
              HistoryEntry(
                key: 'other-src:99',
                provider: 'other-src',
                nativeId: '99',
                title: '凡人修仙传',
                episodeTitle: '第205集',
                position: 600,
                duration: 1500,
                watchedAt: 9999,
              ),
            ],
            progressRunner: (_, _) async => const Progress(
              key: 'other-src:99:ep205',
              provider: 'other-src',
              nativeId: '99',
              title: '凡人修仙传',
              episodeId: 'short-1', // 不同源的 ID 碰撞不得覆盖真正的集号
              episodeTitle: 'EP205',
              position: 600,
              duration: 1500,
            ),
            favoritesRunner: () async => const [],
            providerNameRunner: (_) async => '二号4K源',
            searchRunner: (_, onEvent) async {
              onEvent(const SearchStreamEvent(kind: SearchEventKind.done));
            },
            onPlayEpisode: resumed.add,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('共 205 集'), findsOneWidget);
      expect(find.text('继续观看 EP205'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('work-detail-primary-play')));
      await tester.pump();
      expect(resumed.single.episodeId, 'full4k-205');
      expect(resumed.single.episodeIndex, 204);
      expect(resumed.single.sourceCode, 'line3');
      expect(resumed.single.resumePosition, 600);
      expect(resumed.single.fromHistory, isTrue);
    },
  );

  testWidgets(
    '4. 多集慢源（PlaySource.count 未填但含多集）预探测失败不标无效，起播 recordDecoded 后立即刷新有效 4K',
    (tester) async {
      LineQualityBuilder.debugProbeRunner = (_, _, _) async => const {
        'line_bluray': (
          height: 0,
          declared: false,
          latencyMs: 4200,
          failed: true,
        ),
        'line_4k': (height: 0, declared: false, latencyMs: 5100, failed: true),
      };

      final episodes = <Episode>[
        for (var i = 1; i <= 5; i++)
          Episode(id: 'b-$i', title: '第$i集', index: i, flag: 'line_bluray'),
        for (var i = 1; i <= 5; i++)
          Episode(id: 'k-$i', title: '第$i集', index: i, flag: 'line_4k'),
      ];

      // 故意不填 PlaySource.count（默认 0），覆盖后端未下发 count 的真实采集站场景
      final resolver = DoubanAutoPlayResolver(
        detailRunner: (provider, id) async => MediaDetail(
          id: '$provider:$id',
          title: '剑来',
          sources: const [
            PlaySource(code: 'line_bluray', title: '自建蓝光'),
            PlaySource(code: 'line_4k', title: '自建4K'),
          ],
          episodes: episodes,
        ),
      );

      await tester.pumpWidget(
        _host(
          WorkSourceDetailPage(
            item: const MediaItem(
              id: 'csp-slow4k:88',
              provider: 'csp-slow4k',
              title: '剑来',
              note: '更新至5集',
            ),
            preferProvider: 'csp-slow4k',
            initialHits: const [
              (
                provider: 'csp-slow4k',
                providerName: '慢速4K源',
                item: MediaItem(
                  id: 'csp-slow4k:88',
                  title: '剑来',
                  note: '更新至5集',
                ),
              ),
            ],
            resolver: resolver,
            historyRunner: ({limit = 100}) async => const [],
            favoritesRunner: () async => const [],
            providerNameRunner: (_) async => '慢速4K源',
            onPlayEpisode: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 多集源后台预探测失败不得把源卡片或线路 pill 标为「无效」
      expect(find.textContaining('无效'), findsNothing);
      expect(EntryQualityCache.recordOf('csp-slow4k', '88'), isNull);

      // 模拟用户在播放器点击自建4K起播成功，首帧解码出 3840x1600
      LineQualityBuilder.recordDecoded(
        provider: 'csp-slow4k',
        contentId: '88',
        episode: episodes[5], // k-1 (flag: line_4k)
        height: 1600,
        width: 3840,
        lineCode: 'line_4k',
      );
      await tester.pumpAndSettle();

      expect(find.text('自建4K · 4K'), findsOneWidget);
      expect(EntryQualityCache.recordOf('csp-slow4k', '88')?.badgeLabel, '4K');
    },
  );

  test('诊断日志标题与磁盘截断残行均脱敏', () async {
    const header =
        'diagnostic https://media.invalid/private-path\nAuthorization: Bearer synthetic-value';
    final log = await AppLog.todayFile();
    await log.writeAsString('Cookie: synthetic-value');
    for (final report in [
      AppLog.exportText(header: header),
      await AppLog.exportTextWithDiskLogs(header: header, maxTailBytes: 15),
    ]) {
      expect(report, contains('diagnostic'));
      expect(report, isNot(contains('private-path')));
      expect(report, isNot(contains('synthetic-value')));
    }
  });

  testWidgets('5. 关于页与播放器慢加载面板支持一键复制诊断日志到剪贴板并弹 Toast', (tester) async {
    late Completer<void> copied;
    String? copiedText;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            final args = call.arguments as Map<dynamic, dynamic>;
            copiedText = args['text']?.toString();
            copied.complete();
            return null;
          }
          if (call.method == 'Clipboard.getData') {
            return <String, dynamic>{'text': copiedText};
          }
          return null;
        });

    AppLog.debugSetEnabled(false);
    await tester.runAsync(() async {
      final log = await AppLog.todayFile();
      await log.writeAsString(
        '[core] probe-ok https://media.invalid/private-path?key=fixture\n'
        'Cookie: first=one; second=fixture\n',
      );
    });
    AppLog.write('PLAY', '诊断测试标记：slow-4k-handshake-probe');

    await tester.pumpWidget(_host(const AboutSettingsPage()));
    await tester.pump(const Duration(milliseconds: 100));

    final aboutCopyRow = find.byKey(
      const ValueKey<String>('about-copy-diagnostic-log'),
    );
    expect(aboutCopyRow, findsOneWidget);
    expect(find.text('复制诊断日志'), findsOneWidget);
    expect(find.text('复制近期运行与播放诊断信息，可直接粘贴反馈'), findsOneWidget);

    await tester.ensureVisible(aboutCopyRow);
    final row = tester.widget<SettingsEntryRow>(aboutCopyRow);
    await tester.runAsync(() async {
      copied = Completer<void>();
      row.onTap();
      await copied.future.timeout(const Duration(seconds: 3));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(copiedText, isNotNull);
    expect(copiedText, contains('Sourin 诊断日志'));
    expect(copiedText, contains('slow-4k-handshake-probe'));
    expect(copiedText, contains('probe-ok'));
    expect(copiedText, isNot(contains('private-path')));
    expect(copiedText, isNot(contains('fixture')));
    expect(copiedText, isNot(contains('设备 ID')));
    expect(find.text('已复制诊断日志，可直接粘贴发送'), findsOneWidget);

    // 验证播放器慢加载状态面板（[换源] [复制日志] [返回]）渲染与触发
    var slowCopyTapped = 0;
    await tester.pumpWidget(
      _host(
        playerLoadingForTest(
          touchOnly: true,
          fullscreen: false,
          label: '正在解析播放地址…',
          contextLabel: '凡人修仙传 · 第205集',
          onSwitchSource: () {},
          onCopyLog: () => slowCopyTapped++,
          onBack: () {},
        ),
      ),
    );
    await tester.pump();

    final slowCopyBtn = find.byKey(
      const ValueKey<String>('player-slow-loading-copy-log'),
    );
    expect(slowCopyBtn, findsOneWidget);
    expect(find.text('复制日志'), findsOneWidget);
    await tester.tap(slowCopyBtn);
    await tester.pump();
    expect(slowCopyTapped, 1);
  });

  testWidgets(
    '6. DetailPage 存在偏好记忆 720P 线路与旧顺序时，实测出 4K 后列表将 4K 排最前且选中项仍保持原记忆线路',
    (tester) async {
      UiPrefs.setSourcePref('src-detail', '303', 'line_720');
      UiPrefs.rememberPlaybackOrder('lines:src-detail|303', [
        'line_720',
        'line_1080',
        'line_4k',
      ]);

      LineQualityBuilder.debugProbeRunner = (_, _, _) async => const {
        'line_720': (height: 720, declared: false, latencyMs: 50, failed: false),
        'line_1080': (height: 1080, declared: false, latencyMs: 70, failed: false),
        'line_4k': (height: 2160, declared: false, latencyMs: 95, failed: false),
      };

      const episodes = [
        {'id': 'ep-720-1', 'title': '第1集', 'flag': 'line_720'},
        {'id': 'ep-1080-1', 'title': '第1集', 'flag': 'line_1080'},
        {'id': 'ep-4k-1', 'title': '第1集', 'flag': 'line_4k'},
      ];

      SourinCore.debugCallAsyncTransport = (command, args) async {
        switch (command) {
          case 'get_detail':
            return {
              'id': 'src-detail:303',
              'title': '沙丘2',
              'description': '测试作品',
              'sources': [
                {'code': 'line_720', 'title': '超级无敌4k', 'count': 1},
                {'code': 'line_1080', 'title': '独家4k', 'count': 1},
                {'code': 'line_4k', 'title': '真蓝光4K', 'count': 1},
              ],
              'episodes': episodes,
            };
          case 'get_episodes':
            final code = args?['source_code']?.toString() ?? 'line_720';
            return episodes.where((e) => e['flag'] == code).toList();
          case 'list_favorites':
            return <Object>[];
          case 'get_progress':
            return null;
          case 'list_providers':
            return [
              {'id': 'src-detail', 'name': '详情测试源', 'enabled': true},
            ];
          default:
            return null;
        }
      };

      await tester.pumpWidget(
        _host(const DetailPage(provider: 'src-detail', id: '303')),
      );
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      final picker = tester.widget<DetailSourcePicker>(
        find.byType(DetailSourcePicker),
      );
      // 选中项保持偏好记忆的 720P 线路不乱跳
      expect(picker.active, 'line_720');
      // 展示顺序按实测画质重排：4K > 1080P > 720P
      expect(
        picker.sources.map((s) => s.code).toList(),
        ['line_4k', 'line_1080', 'line_720'],
      );
      expect(tester.takeException(), isNull);
    },
  );
}

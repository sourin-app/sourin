import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sourin_spike/core/disk_cache.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/playback_resume.dart';
import 'package:sourin_spike/core/ui_prefs.dart';
import 'package:sourin_spike/ui/player/playback_attempt_status.dart';
import 'package:sourin_spike/ui/player_page.dart';
import 'package:sourin_spike/ui/widgets/line_quality_builder.dart';

void main() {
  test('倒序目录重开按最新进度选中线路 3 第 205 集，不按数组下标', () {
    const episodes = [
      Episode(id: 'three-205', title: '第205集', flag: '线路3'),
      Episode(id: 'three-1', title: '第1集', flag: '线路3'),
    ];
    const history = [
      Progress(key: '1', provider: 'p', nativeId: 'w', title: '作品', episodeId: 'three-1', updatedAt: 5),
      Progress(key: '2', provider: 'p', nativeId: 'w', title: '作品', episodeId: 'three-205', updatedAt: 9),
    ];
    expect(latestCatalogueIndex(episodes, history), 0);
    expect(latestCatalogueIndex(episodes.reversed.toList(), history), 1);
    expect(latestCatalogueIndex([episodes.first, episodes.first], history), -1);
  });
  const first = Episode(id: 'one', title: '第1集', flag: 'A');
  const second = Episode(id: 'new', title: '第02集', flag: 'A');
  const other = Episode(id: 'other', title: '第2集', flag: 'B');
  const oldAddress = 'tvbox-line:1:https://old.invalid/show/2/hd.mp4';
  const replacement = Episode(
    id: 'tvbox-line:1:https://new.invalid/show/2/hd.mp4',
    title: '第02集',
    flag: '高清',
  );
  const progress = Progress(
    key: 'saved', provider: 'cms', nativeId: 'show', title: '剧集',
    episodeId: oldAddress, episodeTitle: '第2集', position: 30, duration: 96,
  );
  ({Episode episode, Duration position})? redirected({
    List<Episode> episodes = const [other, replacement, first],
    List<Progress> history = const [progress],
    String remembered = '',
  }) => refreshedHistoryEpisode(
    provider: 'cms', contentId: 'show', episodeId: oldAddress,
    history: history, episodes: episodes, rememberedLine: remembered,
  );

  const played = Episode(id: oldAddress, title: '第2集', flag: '高清');
  void restore({
    List<Episode> episodes = const [played, other],
    String? sourceCode = '高清',
    String? failedLine = 'B',
  }) => restorePlayableLinePreference(
    provider: 'cms', contentId: 'show', episodes: episodes, episodeIndex: 0,
    episodeId: oldAddress, sourceCode: sourceCode, failedLine: failedLine,
  );

  test('故障线返回后恢复高清偏好，重新加载偏好并换址仍续播到 30 秒', () async {
    final root = await Directory.systemTemp.createTemp('sourin-line-');
    UiPrefs.debugResetForTest();
    addTearDown(() async {
      UiPrefs.debugResetForTest();
      await root.delete(recursive: true);
    });
    await UiPrefs.load(root.path);
    UiPrefs.setSourcePref('cms', 'show', 'B');
    expect(redirected(remembered: UiPrefs.sourcePref('cms', 'show')), isNull);
    restore();
    await UiPrefs.flush();
    UiPrefs.debugResetForTest();
    await UiPrefs.load(root.path);
    final remembered = UiPrefs.sourcePref('cms', 'show');
    expect(remembered, '高清');
    expect(redirected(remembered: remembered)?.position, const Duration(seconds: 30));
  });

  test('不改写后选偏好、未知故障线路或分集身份冲突的偏好', () {
    UiPrefs.debugResetForTest();
    addTearDown(UiPrefs.debugResetForTest);
    UiPrefs.setSourcePref('cms', 'show', '标清');
    restore();
    expect(UiPrefs.sourcePref('cms', 'show'), '标清');
    UiPrefs.setSourcePref('cms', 'show', 'B');
    restore(failedLine: null);
    restore(sourceCode: '标清');
    restore(episodes: []);
    restore(episodes: [other, played]);
    restore(episodes: [played, played]);
    restore(episodes: const [Episode(id: oldAddress, title: '第2集')]);
    expect(UiPrefs.sourcePref('cms', 'show'), 'B');
  });

  test('无缓存历史换址后复用同线路同一资源第 2 集的 30 秒进度', () {
    expect(redirected(), (episode: replacement, position: const Duration(seconds: 30)));
    expect(redirected(remembered: '高清')?.episode, same(replacement));
    expect(redirected(remembered: '标清'), isNull);
    expect(redirected(history: []), isNull);
    expect(redirected(history: [progress, progress]), isNull);
    for (final field in ['provider', 'native_id', 'episode_id']) {
      final different = Progress.fromJson({...progress.toJson(), field: 'other'});
      expect(redirected(history: [different]), isNull);
    }
    final finished = Progress.fromJson({...progress.toJson(), 'finished': true});
    expect(redirected(history: [finished])?.position, Duration.zero);
  });

  test('无缓存历史拒绝跨线、换集、资源变化、重复地址及同集多候选', () {
    for (final id in [
      'tvbox-line:2:https://new.invalid/show/2/hd.mp4',
      'tvbox-line:1:https://new.invalid/show/2/sd.mp4',
      'tvbox-line:1:https://new.invalid/show/2/hd.mp4?item=other',
      'https://new.invalid/show/2/hd.mp4',
    ]) {
      expect(redirected(episodes: [Episode(id: id, title: '第2集', flag: '高清')]), isNull);
    }
    expect(redirected(episodes: [replacement, replacement]), isNull);
    expect(redirected(episodes: const [
      replacement, Episode(id: 'different', title: 'EP02', flag: '高清'),
    ]), isNull);
    expect(redirected(episodes: [
      Episode(id: replacement.id, title: '第1集', flag: '高清'),
    ]), isNull);
  });

  Episode? resolve(List<Episode> episodes, {String? title = '第2集'}) =>
      refreshedCacheEpisode(
        episodeId: 'old',
        requireUniqueNumber: false,
        title: title,
        lineId: 'A',
        episodes: episodes,
      );

  test('旧第2集地址失效后，仅选择原线路唯一同集，忽略原下标与目录顺序', () {
    expect(resolve([first, second, other]), same(second));
    expect(resolve([other, second, first], title: 'EP02'), same(second));
    expect(resolve([second, other, first], title: '02'), same(second));
  });

  test('缓存未命中后首份目录仍核对原集，旧连接先失败或后失败均拦截缺集和歧义', () async {
    final root = await Directory.systemTemp.createTemp('sourin-catalogue-');
    DiskCache.debugResetForTest(root.path);
    addTearDown(() async {
      DiskCache.debugResetForTest();
      await root.delete(recursive: true);
    });
    expect(await PlaybackResumeMetadata.recordIdentity(
      sourceId: progress.provider, contentId: progress.nativeId,
      episodeId: oldAddress, lineId: '高清', episodeOrder: 2,
    ), isTrue);
    final identity = (await PlaybackResumeMetadata.lookup(
      sourceId: progress.provider, contentId: progress.nativeId,
      selectedEpisodeId: oldAddress, progress: [progress],
    ))!;
    final attempt = PlaybackAttemptStatus();
    CachedPlaybackIdentity? awaiting({String provider = 'cms', String id = 'show',
        String episode = oldAddress, int session = 0}) => cacheIdentityAwaitingCatalogue(
      identity: identity, provider: provider, contentId: id, episodeId: episode,
      hasFrame: attempt.hasFrame, session: session,
    );
    const missing = [
      Episode(id: '1', title: '第1集', flag: '高清'),
      Episode(id: '3', title: '第3集', flag: '高清'),
      other,
    ];
    for (final failedFirst in [false, true]) {
      final token = attempt.begin(phase: PlaybackAttemptPhase.firstFrame,
          now: Duration.zero, contextLabel: '第2集');
      if (failedFirst) attempt.fail(token);
      final hint = awaiting()!;
      Episode? target(List<Episode> episodes) => refreshedCacheEpisode(
        episodeId: hint.episodeId, title: hint.episodeTitle, lineId: hint.lineId,
        requireUniqueNumber: false, episodes: episodes,
      );
      expect(target(missing), isNull);
      expect(target([...missing, replacement, const Episode(
        id: 'duplicate', title: 'EP02', flag: '高清',
      )]), isNull);
      expect(target([...missing, replacement]), same(replacement));
      expect(target([...missing, played]), same(played));
      attempt.cancel();
      attempt.fail(token);
      expect(attempt.phase, PlaybackAttemptPhase.cancelled);
    }
    expect(awaiting(session: 1), isNull);
    expect(awaiting(episode: 'other'), isNull);
    expect(awaiting(id: 'other'), isNull);
    expect(awaiting(provider: 'other'), isNull);
    final token = attempt.begin(phase: PlaybackAttemptPhase.firstFrame,
        now: Duration.zero, contextLabel: '第2集');
    attempt.firstFrame(token, const Duration(milliseconds: 1));
    expect(awaiting(), isNull);
    DiskCache.debugResetForTest();
    attempt.begin(phase: PlaybackAttemptPhase.resolving,
        now: Duration.zero, contextLabel: '第2集');
    expect(awaiting(), isNull);
  });

  test('历史入口换址，画质排序前后均自动续播高清第2集并恢复旧进度', () async {
    final root = await Directory.systemTemp.createTemp('sourin-refresh-');
    DiskCache.debugResetForTest(root.path);
    addTearDown(() async {
      DiskCache.debugResetForTest();
      await root.delete(recursive: true);
    });
    const hd = '高清 540P';
    const sd = '标清 360P';
    const failed = '故障 503';
    const oldId = 'tvbox-line:1:http://127.0.0.1/old/2/540.mp4';
    const next = Episode(
      id: 'tvbox-line:1:http://127.0.0.1/1/2/540.mp4',
      title: '第2集',
      flag: hd,
    );
    const saved = Progress(
      key: 'history',
      provider: 'flower-b',
      nativeId: '201',
      title: '花园',
      episodeTitle: '第2集',
      episodeId: oldId,
      position: 10,
      duration: 96,
    );
    final recorded = await PlaybackResumeMetadata.recordIdentity(
      sourceId: saved.provider,
      contentId: saved.nativeId,
      episodeId: oldId,
      lineId: hd,
      episodeOrder: 2,
    );
    expect(recorded, isTrue);
    final identity = (await PlaybackResumeMetadata.lookup(
      sourceId: saved.provider,
      contentId: saved.nativeId,
      selectedEpisodeId: oldId,
      progress: [saved],
    ))!;
    const readings = LineQualitySnapshot({
      sd: (height: 360, declared: false, latencyMs: 8, failed: false),
      hd: (height: 540, declared: false, latencyMs: 12, failed: false),
      failed: (height: 0, declared: false, latencyMs: 1, failed: true),
    });
    const lines = {
      sd: [Episode(id: 'http://127.0.0.1/1/2/360.mp4', title: '第2集', flag: sd)],
      hd: [
        Episode(id: 'tvbox-line:1:http://127.0.0.1/1/1/540.mp4', title: '第1集', flag: hd),
        next,
      ],
      failed: [Episode(id: 'tvbox-line:2:http://127.0.0.1/503', title: '第2集', flag: failed)],
    };
    final sorted = readings.sorted(lines.keys, (flag) => flag);
    expect(sorted, [hd, sd, failed]);
    Episode? automaticTarget(List<Episode> episodes) => automaticHistoryReplacement(
      identity: identity,
      replacement: refreshedCacheEpisode(
        episodeId: identity.episodeId,
        requireUniqueNumber: false,
        title: identity.episodeTitle,
        lineId: identity.lineId,
        episodes: episodes,
      ),
    );
    for (final flags in [lines.keys, sorted]) {
      final catalogue = [for (final flag in flags) ...lines[flag]!];
      final target = automaticTarget(catalogue);
      expect(target, same(next));
      expect(refreshedCachePosition(
        progress: saved,
        provider: identity.sourceId,
        contentId: identity.contentId,
        episodeId: identity.episodeId,
        target: target!,
      ), const Duration(seconds: 10));
      expect(automaticTarget([...catalogue, next]), isNull);
    }
    expect(automaticTarget(lines[sd]!), isNull);
    expect(automaticHistoryReplacement(identity: null, replacement: next), isNull);
    DiskCache.debugResetForTest();
    expect(automaticTarget([next]), isNull);
  });

  test('同一地址仅在原线路保留，拒绝重复或被重新分配给其他集的地址', () {
    const old = Episode(id: 'old', title: '第2集', flag: 'A');
    const elsewhere = Episode(id: 'old', title: '第2集', flag: 'B');
    const conflict = Episode(id: 'old', title: '第1集', flag: 'A');
    expect(resolve([elsewhere, first, old]), same(old));
    expect(resolve([old, old]), isNull);
    expect(resolve([conflict, second]), isNull);
    expect(resolve([elsewhere, first]), isNull);
  });

  test('缺集、重复集号、空地址、重复地址、跨季和不明确的标题必须手动选集', () {
    const duplicate = Episode(id: 'duplicate', title: 'EP2', flag: 'A');
    const shared = Episode(id: 'new', title: '第3集', flag: 'A');
    const empty = Episode(id: '', title: '第2集', flag: 'A');
    const season = Episode(id: 's2', title: 'S02E02', flag: 'A');
    expect(resolve([]), isNull);
    expect(resolve([first, other]), isNull);
    expect(resolve([first, second, duplicate]), isNull);
    expect(refreshedCacheEpisode(
      episodeId: second.id,
      requireUniqueNumber: true,
      title: second.title,
      lineId: 'A',
      episodes: [first, second, duplicate],
    ), isNull);
    expect(resolve([second, shared]), isNull);
    expect(resolve([empty]), isNull);
    expect(resolve([season], title: 'S01E02'), isNull);
    expect(resolve([season], title: 'S02E02'), same(season));
    for (final title in [null, '', '预告2', '第2集上', '第2-3集', '2024']) {
      expect(resolve([first, second], title: title), isNull);
    }
  });

  test('只复用同源同作品原地址同集的未完结有效进度', () {
    Duration? position({
      String provider = 'cms',
      String content = 'work',
      String id = 'old',
      String? title = '第2集',
      int seconds = 48,
      bool finished = false,
    }) => refreshedCachePosition(
      provider: 'cms',
      contentId: 'work',
      episodeId: 'old',
      target: second,
      progress: Progress(
        key: 'key',
        provider: provider,
        nativeId: content,
        episodeId: id,
        episodeTitle: title,
        title: '剧集',
        position: seconds,
        duration: 100,
        finished: finished,
      ),
    );
    expect(position(), const Duration(seconds: 48));
    expect(position(provider: 'other'), isNull);
    expect(position(content: 'other'), isNull);
    expect(position(id: 'new'), isNull);
    expect(position(title: '第1集'), isNull);
    expect(position(title: null), isNull);
    expect(position(seconds: 0), isNull);
    expect(position(seconds: 90), isNull);
    expect(position(finished: true), isNull);
  });

  testWidgets('无法确认同集时仅提示重新选集，无重试或插件故障提示', (tester) async {
    var selections = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: PlayerErrorCardForProbe(
          episodeUpdated: true,
          selectEpisode: true,
          onRetry: () => selections++,
          onBack: () {},
        ),
      ),
    ));
    expect(find.text('无法确认原线路上的剧集，请重新选集。'), findsOneWidget);
    expect(find.text('插件侧问题'), findsNothing);
    expect(find.text('重试'), findsNothing);
    await tester.tap(find.text('重新选集'));
    expect(selections, 1);
  });

  test('单集无集号作品上游换址或换画质标签时允许续播并保留进度', () {
    const oldUrl = 'https://cdn-old.invalid/20250307/movie_a/index.m3u8';
    const newEp = Episode(
      id: 'https://cdn-new.invalid/20251230/movie_a/video/index.m3u8',
      title: '4K',
      flag: 'line-a',
    );
    const otherLineEp = Episode(
      id: 'https://cdn-other.invalid/20251230/movie_a/video/index.m3u8',
      title: 'HD',
      flag: 'line-b',
    );
    const savedMovie = Progress(
      key: 'movie-1',
      provider: 'plugin-vod',
      nativeId: '/play/949720',
      title: '测试电影',
      episodeId: oldUrl,
      episodeTitle: 'HD中字',
      position: 14,
      duration: 7467,
    );

    // 同线路换址 + 画质从 HD中字 变为 4K
    final sameLine = refreshedHistoryEpisode(
      provider: 'plugin-vod',
      contentId: '/play/949720',
      episodeId: oldUrl,
      history: const [savedMovie],
      episodes: const [newEp, otherLineEp],
      rememberedLine: 'line-a',
    );
    expect(sameLine, (episode: newEp, position: const Duration(seconds: 14)));

    // 记住线路已下线但全片仅剩唯一无集号单集
    final soleFallback = refreshedHistoryEpisode(
      provider: 'plugin-vod',
      contentId: '/play/949720',
      episodeId: oldUrl,
      history: const [savedMovie],
      episodes: const [otherLineEp],
      rememberedLine: 'line-removed',
    );
    expect(soleFallback, (episode: otherLineEp, position: const Duration(seconds: 14)));

    // 完结或临近片尾 10 秒内不复用旧进度
    final finishedMovie = Progress.fromJson({...savedMovie.toJson(), 'finished': true});
    expect(
      refreshedHistoryEpisode(
        provider: 'plugin-vod',
        contentId: '/play/949720',
        episodeId: oldUrl,
        history: [finishedMovie],
        episodes: const [newEp],
        rememberedLine: 'line-a',
      ),
      (episode: newEp, position: Duration.zero),
    );
    final nearEndMovie = Progress.fromJson({...savedMovie.toJson(), 'position': 7460});
    expect(
      refreshedHistoryEpisode(
        provider: 'plugin-vod',
        contentId: '/play/949720',
        episodeId: oldUrl,
        history: [nearEndMovie],
        episodes: const [newEp],
        rememberedLine: 'line-a',
      ),
      (episode: newEp, position: Duration.zero),
    );

    // 拒绝边界：多条历史、带集号历史、带集号目标、无记住线路且多候选
    const extraHistory = Progress(
      key: 'movie-2',
      provider: 'plugin-vod',
      nativeId: '/play/949720',
      title: '测试电影',
      episodeId: 'https://cdn-old.invalid/other/index.m3u8',
      episodeTitle: '花絮',
      position: 5,
      duration: 120,
    );
    expect(
      refreshedHistoryEpisode(
        provider: 'plugin-vod',
        contentId: '/play/949720',
        episodeId: oldUrl,
        history: const [savedMovie, extraHistory],
        episodes: const [newEp],
        rememberedLine: 'line-a',
      ),
      isNull,
    );
    const numberedSaved = Progress(
      key: 'ep-14',
      provider: 'plugin-vod',
      nativeId: '/play/949720',
      title: '测试剧集',
      episodeId: 'episode-fourteen',
      episodeTitle: 'Episode 14',
      position: 14,
      duration: 120,
    );
    expect(
      refreshedHistoryEpisode(
        provider: 'plugin-vod',
        contentId: '/play/949720',
        episodeId: 'episode-fourteen',
        history: const [numberedSaved],
        episodes: const [Episode(id: 'actual-replacement', title: 'Actual Episode B', flag: 'line-b')],
        rememberedLine: '',
      ),
      isNull,
    );
    expect(
      refreshedHistoryEpisode(
        provider: 'plugin-vod',
        contentId: '/play/949720',
        episodeId: oldUrl,
        history: const [savedMovie],
        episodes: const [Episode(id: 'https://cdn-new.invalid/ep1.m3u8', title: '第1集', flag: 'line-a')],
        rememberedLine: 'line-a',
      ),
      isNull,
    );
    expect(
      refreshedHistoryEpisode(
        provider: 'plugin-vod',
        contentId: '/play/949720',
        episodeId: oldUrl,
        history: const [savedMovie],
        episodes: const [newEp, otherLineEp],
        rememberedLine: '',
      ),
      isNull,
    );
  });

  test('非 tvbox-line 直链连续剧上游换链时按同线路同集号唯一续播', () {
    const oldEpUrl = 'https://cdn-old.invalid/drama/ep05/index.m3u8';
    const ep1 = Episode(id: 'https://cdn-new.invalid/drama/a1/index.m3u8', title: '第01集', flag: 'line-a');
    const ep5 = Episode(id: 'https://cdn-new.invalid/drama/a5/index.m3u8', title: '第05集', flag: 'line-a');
    const ep5OtherLine = Episode(id: 'https://cdn-new.invalid/drama/b5/index.m3u8', title: '第5集', flag: 'line-b');
    const savedEp = Progress(
      key: 'drama-5',
      provider: 'plugin-vod',
      nativeId: '/play/1001',
      title: '测试连续剧',
      episodeId: oldEpUrl,
      episodeTitle: '第5集',
      position: 42,
      duration: 2400,
    );

    expect(
      refreshedHistoryEpisode(
        provider: 'plugin-vod',
        contentId: '/play/1001',
        episodeId: oldEpUrl,
        history: const [savedEp],
        episodes: const [ep1, ep5, ep5OtherLine],
        rememberedLine: 'line-a',
      ),
      (episode: ep5, position: const Duration(seconds: 42)),
    );

    // 未记住线路但全目录仅单条线路存在该集号
    expect(
      refreshedHistoryEpisode(
        provider: 'plugin-vod',
        contentId: '/play/1001',
        episodeId: oldEpUrl,
        history: const [savedEp],
        episodes: const [ep1, ep5],
        rememberedLine: '',
      ),
      (episode: ep5, position: const Duration(seconds: 42)),
    );

    // 未记住线路且多条线路存在该集号时拒绝猜测
    expect(
      refreshedHistoryEpisode(
        provider: 'plugin-vod',
        contentId: '/play/1001',
        episodeId: oldEpUrl,
        history: const [savedEp],
        episodes: const [ep1, ep5, ep5OtherLine],
        rememberedLine: '',
      ),
      isNull,
    );

    // 非 HTTP 固定符号 ID 不走直链连续剧换址匹配
    final nonUrlSaved = Progress.fromJson({...savedEp.toJson(), 'episode_id': 'episode-five'});
    expect(
      refreshedHistoryEpisode(
        provider: 'plugin-vod',
        contentId: '/play/1001',
        episodeId: 'episode-five',
        history: [nonUrlSaved],
        episodes: const [ep1, ep5],
        rememberedLine: 'line-a',
      ),
      isNull,
    );
  });
}
